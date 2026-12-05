import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { compilePackage, instantiateArtifact, invoke } from "./host.mjs";

const runfile = name => readFileSync(join(process.env.RUNFILES_DIR, process.env[name]));
const compiler = runfile("LUAUC_COMPILER_WASM");
const profile = runfile("LUAUC_EMBED_PROFILE");
const pack = runfile("LUAUC_EMBED_PACK");

for (const count of [8, 96]) {
  for (const suspend of [false, true]) {
    const branches = Array.from({ length: count }, (_, index) => `
        if (value + iteration) % 97 == ${index} then
            total += step(${index + 1})
        else
            total -= 1
        end
    `).join("\n");
    const source = `
local function step(amount)
    ${suspend ? 'coroutine.yield("gc-boundary")' : ""}
    return amount * 2
end
return function(value, text)
    local total = 0
    for iteration = 1, 3 do
        ${branches}
    end
    local success, result = pcall(function()
        if value == 13 then error("branch error") end
        return total + value
    end)
    if not success then return total - value, text end
    return result, text
end
`;
    const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
    assert.ok(WebAssembly.validate(compilation.artifact));
    const instance = instantiateArtifact(compilation.artifact);
    for (const value of [-7, 0, 13, 96]) {
      let total = 0;
      for (let iteration = 1; iteration <= 3; iteration++) {
        const selected = ((value + iteration) % 97 + 97) % 97;
        total += selected < count ? (selected + 1) * 2 - count + 1 : -count;
      }
      const result = invoke(instance, value, "structured control");
      assert.equal(result.status, 0);
      assert.equal(result.resultStatus, 0);
      assert.equal(result.error, false);
      assert.equal(result.number, total + (value === 13 ? -value : value));
      assert.equal(result.text, "structured control");
    }
    console.log(`control flow count=${count} suspend=${suspend}: ${compilation.artifact.length} bytes`);
  }
}


// A coroutine resumes compiled code at a call continuation. The continuation runs the rest of the
// block and then dispatches to the block's successors. Straight-line planning folds a numeric loop
// body into its header arm, and a specialized block owns its fallback. Those successors must still
// have dispatcher arms, or the resume falls out of the dispatcher (INTERNAL_ERROR). Expected
// results come from the pinned Luau interpreter.
for (const [label, source, expectedNumber, expectedText] of [
  ["numeric for, store after resume", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local out = {}\n        for i = 1, 3 do\n            local a = coroutine.yield(i)\n            out[i] = a\n        end\n        return #out\n    end)\n    co()\n    co(\"a\")\n    co(\"b\")\n    return co(\"c\"), text\nend\n", 3, null],
  ["while loop, accumulate after resume", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local i, total = 1, 0\n        while i <= 3 do\n            local a = coroutine.yield(i)\n            total = total + #a\n            i = i + 1\n        end\n        return total\n    end)\n    co()\n    co(\"a\")\n    co(\"bb\")\n    return co(\"ccc\"), text\nend\n", 6, null],
  ["numeric for in a local function", "return function(n, text)\n    local function body()\n        local total = 0\n        for i = 1, 3 do\n            local a = coroutine.yield(i)\n            total = total + #a\n        end\n        return total\n    end\n    local co = coroutine.wrap(body)\n    co()\n    co(\"a\")\n    co(\"bb\")\n    return co(\"ccc\"), text\nend\n", 6, null],
  ["numeric for, helper yields", "return function(n, text)\n    local function helper()\n        return coroutine.yield(\"ask\")\n    end\n    local co = coroutine.wrap(function()\n        local total = 0\n        for i = 1, 3 do\n            total = total + #helper()\n        end\n        return total\n    end)\n    co()\n    co(\"a\")\n    co(\"bb\")\n    return co(\"ccc\"), text\nend\n", 6, null],
  ["ipairs loop", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local total = 0\n        for _, p in ipairs({ 1, 2, 3 }) do\n            local a = coroutine.yield(p)\n            total = total + #a\n        end\n        return total\n    end)\n    co()\n    co(\"a\")\n    co(\"bb\")\n    return co(\"ccc\"), text\nend\n", 6, null],
  ["numeric for, yield result discarded", "return function(n, text)\n    local co = coroutine.wrap(function()\n        for i = 1, 3 do\n            coroutine.yield(i)\n        end\n        return 3\n    end)\n    co()\n    co(\"a\")\n    co(\"b\")\n    return co(\"c\"), text\nend\n", 3, null],
  ["straight line", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local a = coroutine.yield(1)\n        return #a\n    end)\n    co()\n    return co(\"abc\"), text\nend\n", 3, null],
  ["nested numeric loops", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local acc = {}\n        for i = 1, 3 do\n            for j = 1, 2 do\n                local a = coroutine.yield(i * 10 + j)\n                acc[#acc + 1] = a .. i .. j\n            end\n        end\n        return #acc, table.concat(acc, \",\")\n    end)\n    local count, out\n    local v = co()\n    local k = 0\n    while true do\n        k = k + 1\n        local a, b = co(string.char(96 + k))\n        if b then count, out = a, b break end\n    end\n    return count, out\nend\n", 6, "a11,b12,c21,d22,e31,f32"],
  ["repeat until", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local i, s = 0, \"\"\n        repeat\n            i = i + 1\n            s = s .. coroutine.yield(i)\n        until i >= 4\n        return #s, s\n    end)\n    co()\n    co(\"w\") co(\"x\") co(\"y\")\n    return co(\"z\")\nend\n", 4, "wxyz"],
  ["negative step", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local out = {}\n        for i = 9, 1, -3 do\n            out[#out + 1] = i .. coroutine.yield(i)\n        end\n        return #out, table.concat(out, \",\")\n    end)\n    co()\n    co(\"a\") co(\"b\")\n    return co(\"c\")\nend\n", 3, "9a,6b,3c"],
  ["break after resume", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local seen = 0\n        for i = 1, 100 do\n            local a = coroutine.yield(i)\n            if a == \"stop\" then break end\n            seen = seen + 1\n        end\n        return seen, \"done\"\n    end)\n    co()\n    co(\"go\") co(\"go\")\n    return co(\"stop\")\nend\n", 2, "done"],
  ["store fallback after resume", "return function(n, text)\n    local log = {}\n    local co = coroutine.wrap(function()\n        local out = {}\n        for i = 1, 3 do\n            local a = coroutine.yield(i)\n            if i == 2 then\n                setmetatable(out, { __newindex = function(t, k, v) log[#log + 1] = k .. \"=\" .. v; rawset(t, k, v) end })\n            end\n            out[i + 10] = a\n        end\n        return #log, table.concat(log, \",\")\n    end)\n    co()\n    co(\"a\") co(\"b\")\n    return co(\"c\")\nend\n", 2, "12=b,13=c"],
  ["two yields per iteration", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local s = 0\n        for i = 1, 3 do\n            local a = coroutine.yield(\"first\")\n            local b = coroutine.yield(\"second\")\n            s = s + #a * i + #b\n        end\n        return s, text\n    end)\n    co()\n    for _ = 1, 5 do co(\"xy\") end\n    return co(\"xyz\")\nend\n", 19, null],
  ["pairs loop", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local keys = {}\n        local t = { a = 1, b = 2, c = 3 }\n        local total = 0\n        for k, v in pairs(t) do\n            local m = coroutine.yield(k)\n            total = total + v * m\n        end\n        return total, text\n    end)\n    co()\n    co(1) co(1)\n    return co(1)\nend\n", 6, null],
  ["pcall around the loop", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local ok, r = pcall(function()\n            local out = {}\n            for i = 1, 3 do\n                out[i] = coroutine.yield(i)\n            end\n            return #out\n        end)\n        return ok and r or -1, tostring(ok)\n    end)\n    co()\n    co(\"a\") co(\"b\")\n    return co(\"c\")\nend\n", 3, "true"],
  ["while loop, index across resume", "return function(n, text)\n    local co = coroutine.wrap(function()\n        local i, limit, acc = 1, 4, 0\n        while i <= limit do\n            local v = coroutine.yield(i)\n            acc = acc + i * v\n            i = i + 1\n        end\n        return acc, text\n    end)\n    co()\n    co(10) co(20) co(30)\n    return co(40)\nend\n", 300, null],
]) {
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const [value, text] of [[1, "alpha"], [7, "beta"], [-4, "gamma"]]) {
    const result = invoke(instance, value, text);
    assert.equal(result.status, 0, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.error, false, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.number, expectedNumber, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.text, expectedText ?? text, `${label}: ${JSON.stringify(result)}`);
  }
}
