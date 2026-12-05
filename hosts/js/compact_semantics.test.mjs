import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { compilePackage, instantiateArtifact, invoke } from "./host.mjs";

const runfile = name => readFileSync(join(process.env.RUNFILES_DIR, process.env[name]));
const compiler = runfile("LUAUC_COMPILER_WASM");
const profile = runfile("LUAUC_EMBED_PROFILE");
const pack = runfile("LUAUC_EMBED_PACK");

{
  const source = `
return function(value, text)
    local _, whitespaceEnd = text:find("^%s*", value)
    return whitespaceEnd, tostring(_)
end
`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const [text, start, expectedEnd] of [
    ["xmlns:a=\"value\"", 8, 7],
    ["x  =\"value\"", 2, 3],
    ["x=\"value\"", 2, 1],
  ]) {
    const result = invoke(instance, start, text);
    assert.equal(result.status, 0, JSON.stringify(result));
    assert.equal(result.number, expectedEnd, `${text} at ${start}: ${JSON.stringify(result)}`);
    assert.equal(result.text, String(start), `${text} at ${start}: ${JSON.stringify(result)}`);
  }
}

{
  const source = `
return function(value, text)
    local nameEnd = text:find("[%s=/>]", value)
    local _, whitespaceEnd = text:find("^%s*", nameEnd)
    local nextIndex = whitespaceEnd + 1
    return nextIndex, text:sub(nextIndex, nextIndex)
end
`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const [text, start, expectedIndex, expectedCharacter] of [
    ["xmlns:a=\"value\"", 1, 8, "="],
    ["name =\"value\"", 1, 6, "="],
  ]) {
    const result = invoke(instance, start, text);
    assert.equal(result.status, 0, JSON.stringify(result));
    assert.equal(result.number, expectedIndex, `${text}: ${JSON.stringify(result)}`);
    assert.equal(result.text, expectedCharacter, `${text}: ${JSON.stringify(result)}`);
  }
}

{
  const source = `
return function(value, text)
    local _, firstEnd = text:find("^%s*", value)
    local nextIndex = text:find("[%s=/>]", firstEnd + 1)
    local _, secondEnd = text:find("^%s*", nextIndex)
    return secondEnd, tostring(firstEnd)
end
`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const result = invoke(instantiateArtifact(compilation.artifact), 7, "<p:sld xmlns:a=\"hi\"/>");
  assert.equal(result.status, 0, JSON.stringify(result));
  assert.equal(result.number, 14, JSON.stringify(result));
  assert.equal(result.text, "7", JSON.stringify(result));
}

{
  const callbacks = Array.from({ length: 16 }, (_, index) => `function() return ${index} end`).join(",");
  const source = `
local callbacks = {${callbacks}}
return function(value, text)
    local start = 7
    local _, firstEnd = text:find("^%s*", start)
    start = firstEnd + 1
    local nameEnd = text:find("[%s=/>]", start)
    local name = text:sub(start, nameEnd - 1)
    start = nameEnd
    local _, secondEnd = text:find("^%s*", start)
    start = secondEnd + 1
    return start + callbacks[value + 1](), name .. text:sub(start, start)
end
`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const result = invoke(instantiateArtifact(compilation.artifact), 0, "<p:sld x=\"value\"/>");
  assert.equal(result.status, 0, JSON.stringify(result));
  assert.equal(result.number, 9, JSON.stringify(result));
  assert.equal(result.text, "x=", JSON.stringify(result));
}

for (const coverageLevel of [0, 2]) {
  const source = `
return function(value, text)
    local effects = { count = 0 }
    local function effect()
        effects.count += 1
        return 11
    end
    local methods = {
        used = function(input) return input + 3 end,
        unused = function() return function() error("unreachable") end end,
        effect = effect(),
    }
    local alias = methods
    local result = alias.used(value)
    assert(effects.count == 1 and methods.effect == 11)
    local exposed = {
        used = function() return 7 end,
        unused = function() return 13 end,
    }
    local function inspect(record)
        local count = 0
        for key, callback in pairs(record) do count += callback() end
        return count
    end
    assert(inspect(exposed) == 20)
    local rebound = { used = function() return 17 end }
    local saved = rebound
    rebound = exposed
    assert(saved.used() == 17 and rebound.unused() == 13)
    local duplicate = { unused = function() return 1 end, unused = function() return 2 end }
    assert(duplicate.unused() == 2)
    coroutine.yield("gc-boundary")
    return result, text
end
`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }],
    "main", { coverageLevel });
  const instance = instantiateArtifact(compilation.artifact);
  for (const value of [7, -11, 0]) {
    const result = invoke(instance, value, "fields");
    assert.equal(result.status, 0, JSON.stringify(result));
    assert.equal(result.resultStatus, 0, JSON.stringify(result));
    assert.equal(result.error, false);
    assert.equal(result.number, value + 3);
    assert.equal(result.text, "fields");
  }
}

for (const coverageLevel of [0, 2]) {
  const source = `
local function make()
    return { ["literal:key"] = "seed", flag = false, absent = nil, negative = -0.0, count = 11 }
end
return function(value, text)
    local first, second = make(), make()
    assert(first ~= second and first["literal:key"] == "seed" and first.flag == false)
    assert(first.absent == nil and 1 / first.negative == -math.huge and first.count == 11)
    first["literal:key"], first.count, first.absent = text, value, true
    table.freeze(first)
    coroutine.yield("gc-boundary")
    assert(second["literal:key"] == "seed" and second.count == 11 and second.absent == nil)
    local order = { value = "" }
    local function effect(label)
        order.value ..= label
        return label
    end
    local duplicate = { ["same"] = 1, same = effect("a"), ["same"] = 3, other = effect("b") }
    assert(order.value == "ab" and duplicate.same == 3 and duplicate.other == "b")
    local constant = { ["same"] = 1, same = 2, ["same"] = nil, flag = true }
    assert(constant.same == nil and constant.flag)
    local key = "same"
    local dynamic = { ["same"] = 1, [key] = effect("c"), same = 4 }
    assert(order.value == "abc" and dynamic.same == 4)
    local mixed = { 7, ["literal:key"] = 8, 9 }
    assert(mixed[1] == 7 and mixed[2] == 9 and mixed["literal:key"] == 8)
    return first.count, first["literal:key"]
end
`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }],
    "main", { coverageLevel });
  const instance = instantiateArtifact(compilation.artifact);
  for (const value of [7, -11, 0]) {
    const result = invoke(instance, value, "templates");
    assert.equal(result.status, 0, JSON.stringify(result));
    assert.equal(result.resultStatus, 0, JSON.stringify(result));
    assert.equal(result.error, false);
    assert.equal(result.number, value);
    assert.equal(result.text, "templates");
  }
}

for (const paddingCount of [0, 8]) {
  const sizes = [];
  for (const count of [16, 48]) {
    const padding = Array.from({ length: paddingCount }, () => "function() return 0 end").join(", ");
    const steps = Array.from({ length: count }, () => `
        if lhs < rhs then total += #box end
        if lhs == rhs then total += box:size() end
    `).join("\n");
    const operations = `
local padding = { ${padding} }
return function(lhs, rhs, box)
    local total = #padding
    ${steps}
    return total
end
`;
    const source = `
local operations = require("operations")
return function(value, text)
    local box = {1, 2, 3, size = function() return 5 end}
    assert(operations(value, value + 1, box) == ${count * 3 + paddingCount})
    assert(operations(value, value - 1, box) == ${paddingCount})
    return operations(value, value, box), text
end
`;
    const compilation = await compilePackage(compiler, profile, pack, [
      { name: "operations", source: operations }, { name: "main", source },
    ]);
    sizes.push(compilation.artifact.length);
    const result = invoke(instantiateArtifact(compilation.artifact), 7, "controls");
    assert.equal(result.status, 0, JSON.stringify(result));
    assert.equal(result.resultStatus, 0, JSON.stringify(result));
    assert.equal(result.error, false);
    assert.equal(result.number, count * 5 + paddingCount);
    assert.equal(result.text, "controls");
  }
  if (paddingCount === 8)
    assert.ok(sizes[1] - sizes[0] < 32 * 300, `compact control growth: ${sizes.join(", ")}`);
  console.log(`semantic controls padding=${paddingCount}: ${sizes.join(", ")} bytes`);
}

for (const paddingCount of [0, 8]) {
  const padding = Array.from({ length: paddingCount }, () => "function() return 0 end").join(", ");
  const source = `
local padding = { ${padding} }
local function compare(lhs, rhs, eq, lt, le)
    assert((lhs == rhs) == eq and (lhs ~= rhs) == not eq)
    assert((lhs < rhs) == lt and (lhs <= rhs) == le)
    if lhs == rhs then assert(eq) else assert(not eq) end
    if lhs ~= rhs then assert(not eq) else assert(eq) end
    if lhs < rhs then assert(lt) else assert(not lt) end
    if lhs <= rhs then assert(le) else assert(not le) end
    if not (lhs < rhs) then assert(not lt) else assert(lt) end
    if not (lhs <= rhs) then assert(not le) else assert(le) end
end
local function negate(value) return -value end
local function length(value) return #value end
local function call(value, amount) return value:measure(amount) end
return function(value, text)
    compare(value, value, true, false, true)
    compare(value, value + 1, false, true, true)
    compare(value + 1, value, false, false, false)
    compare(text, text .. "z", false, true, true)
    local nan = 0 / 0
    compare(nan, value, false, false, false)
    local equality = function(lhs, rhs) return lhs.value == rhs.value end
    local less = function(lhs, rhs) return lhs.value < rhs.value end
    local metatable = {
        __eq = equality,
        __lt = less,
        __unm = function(item) return -item.value end,
        __len = function(item) return item.value + 20 end,
    }
    local first = setmetatable({value = value}, metatable)
    local same = setmetatable({value = value}, metatable)
    local greater = setmetatable({value = value + 1}, metatable)
    compare(first, same, true, false, true)
    compare(first, greater, false, true, true)
    metatable.__le = function(lhs, rhs) return lhs.value <= rhs.value end
    compare(first, greater, false, true, true)
    assert(negate(first) == -value and negate(tostring(value)) == -value)
    assert(length(first) == value + 20 and length(text) == 3 and length({1, 2, 3}) == 3)
    local function measure(self, amount)
        coroutine.yield("gc-boundary")
        return self.value + amount
    end
    local inherited = setmetatable({value = value}, {__index = {measure = measure}})
    local dynamic = setmetatable({value = value}, {__index = function() return measure end})
    assert(call(inherited, 3) == value + 3 and call(dynamic, 4) == value + 4)
    assert(not pcall(function() return call({}, 0) end))
    assert(not pcall(function() return length(false) end))
    assert(not pcall(function() return negate({}) end))
    assert(not pcall(function() return first < 1 end))
    assert(not (first == value) and nil == nil and true ~= false)
    return value + #padding, text:sub(1, 2)
end
`;
  const split = source.indexOf("return function(value, text)");
  const operations = source.slice(0, split) + "return {compare = compare, negate = negate, length = length, call = call}";
  const main = `local padding = {${padding}}
local operations = require("operations")
local compare, negate, length, call = operations.compare, operations.negate, operations.length, operations.call
` + source.slice(split);
  const compilation = await compilePackage(compiler, profile, pack, [
    { name: "operations", source: operations },
    { name: "main", source: main },
  ]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const value of [-7, 0, 13]) {
    const result = invoke(instance, value, "abc");
    assert.equal(result.status, 0, JSON.stringify(result));
    assert.equal(result.resultStatus, 0, JSON.stringify(result));
    assert.equal(result.error, false);
    assert.equal(result.number, value + paddingCount);
    assert.equal(result.text, "ab");
  }
}

for (const paddingCount of [0, 8]) {
  const padding = Array.from({ length: paddingCount }, () => "function() return 0 end").join(", ");
  const source = `local padding = { ${padding} }\n` + runfile("LUAUC_NUMERIC_FLOOR_DIVISION").toString()
    .replace("value // divisor", "value // divisor + #padding");
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const [value, text] of [[7, "3"], [-7, "3"], [7, "-3"], [-7, "-3"], [0, "3"]]) {
    const result = invoke(instance, value, text);
    assert.equal(result.status, 0, JSON.stringify(result));
    assert.equal(result.resultStatus, 0);
    assert.equal(result.error, false);
    assert.equal(result.number, Math.floor(value / Number(text)) + paddingCount);
    assert.equal(result.text, text);
  }
}

for (const paddingCount of [0, 8]) {
  const sizes = [];
  for (const count of [16, 64]) {
    const padding = Array.from({ length: paddingCount }, (_, index) => `function() return ${index} end`).join(", ");
    const steps = Array.from({ length: count }, () => `
        box[key] = box[key] + 1
        box.value = box.value + 2
        box[1] = box[1] + 3
    `).join("\n");
    const source = `
local padding = { ${padding} }
return function(value, text)
    setfenv(1, setmetatable({}, { __index = getfenv() }))
    local observed = {}
    local box = setmetatable({}, {
        __index = function(_, key) return observed[key] or 0 end,
        __newindex = function(_, key, item) observed[key] = item end,
    })
    local key = text
    ${steps}
    coroutine.yield("gc-boundary")
    local arithmetic = setmetatable({}, {
        __add = function(_, amount) return amount + 11 end,
    })
    local frozen = table.freeze({ value = 1 })
    local writable = pcall(function() frozen.value = 2 end)
    local valid = pcall(function() return box[nil].missing end)
    assert(not writable and not valid)
    compact_global = value
    local globalValue = compact_global
    compact_global = nil
    local vectorValue = vector.create(2, 3, 4)
    return box[key] + box.value + box[1] + (arithmetic + value)
        + ("4" + globalValue) + vectorValue.x + #padding, text
end
`;
    const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
    assert.ok(WebAssembly.validate(compilation.artifact));
    sizes.push(compilation.artifact.length);
    const instance = instantiateArtifact(compilation.artifact);
    for (const value of [-7, 0, 13]) {
      const result = invoke(instance, value, "dynamic");
      assert.equal(result.status, 0, JSON.stringify({ paddingCount, count, value, result }));
      assert.equal(result.resultStatus, 0);
      assert.equal(result.error, false);
      assert.equal(result.number, count * 6 + value * 2 + 17 + paddingCount);
      assert.equal(result.text, "dynamic");
    }
  }
  if (paddingCount === 8)
    assert.ok(sizes[1] - sizes[0] < 48 * 300, `compact operation growth: ${sizes.join(", ")}`);
  console.log(`semantic operations padding=${paddingCount}: ${sizes.join(", ")} bytes`);
}

for (const paddingCount of [0, 8]) {
  const padding = Array.from({ length: paddingCount }, (_, index) => `function() return ${index} end`).join(", ");
  const source = `
local padding = { ${padding} }
local function hook(seed: vec2)
    local unit: vec2 = seed.Unit
    coroutine.yield("gc-boundary")
    return seed:Mark({ 0 }) + unit:Mark({ 0 })
end
return function(value, text)
    return hook(embed.vec2(value)) + #padding, text
end
`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const value of [-7, 0, 13]) {
    const result = invoke(instance, value, "typed hooks");
    assert.equal(result.status, 0, JSON.stringify(result));
    assert.equal(result.resultStatus, 0);
    assert.equal(result.error, false);
    assert.equal(result.text, "typed hooks");
    assert.equal(result.number, Math.trunc(value + Math.sign(value) / Math.sqrt(2) + paddingCount));
  }
}

// table.insert(t, a .. b) appends a CONCAT result. Luau constant propagation removes the insert's
// own LOAD_TVALUE because the argument register already holds the CONCAT TValue. The append must
// still lower when the IR has a NOP in that slot.
for (const [label, body, expected] of [
  ["ipairs value", `for _, oid in ipairs(ids) do table.insert(b, "#" .. oid) end`, "#a,#b,#c"],
  ["pairs value", `for _, oid in pairs(ids) do table.insert(b, oid .. "#") end`, "a#,b#,c#"],
  ["ipairs key", `for k, _ in ipairs(ids) do table.insert(b, text .. k) end`, "t1,t2,t3"],
  ["numeric for", `for i = 1, value do table.insert(b, "#" .. ids[i] .. "!") end`, "#a!,#b!,#c!"],
  // A LOADK argument reaches the append as LOAD_TVALUE K with no register read.
  ["string literal", `table.insert(b, "x")`, "x"],
  ["literal in loop", `for _ in ipairs(ids) do table.insert(b, "x") end`, "x,x,x"],
  ["folded concat", `local p = "q" for _ in ipairs(ids) do table.insert(b, "#" .. p) end`, "#q,#q,#q"],
  // ipairs with one loop variable sets the ipairs bit with a variable count of one.
  ["one-variable ipairs", `for k in ipairs(ids) do table.insert(b, ids[k] .. k) end`, "a1,b2,c3"],
]) {
  const source = `
return function(value, text)
    local ids = { "a", "b", "c" }
    local b = {}
    ${body}
    return #b, table.concat(b, ",")
end
`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const result = invoke(instantiateArtifact(compilation.artifact), 3, "t");
  assert.equal(result.status, 0, `${label}: ${JSON.stringify(result)}`);
  assert.equal(result.text, expected, `${label}: ${JSON.stringify(result)}`);
  assert.equal(result.number, expected.split(",").length, `${label}: ${JSON.stringify(result)}`);
}


// table.insert(t, k) on a table built from a non-empty literal. After SETLIST the optimizer keeps
// a LOAD_POINTER of the table between CHECK_SAFE_ENV and the append, so the constant-append path
// must look past it to find the guard. Expected results come from the pinned Luau interpreter.
for (const [label, source, expectedNumber, expectedText] of [
  ["literal table, constant", "return function(n, text)\n    local t = { \"a\", \"b\" }\n    table.insert(t, \"c\")\n    return #t, t[3]\nend\n", 3, "c"],
  ["empty table, constant", "return function(n, text)\n    local t = {}\n    table.insert(t, \"c\")\n    return #t, t[1]\nend\n", 1, "c"],
  ["literal table, register value", "return function(n, text)\n    local t = { \"a\", \"b\" }\n    local x = tostring(3)\n    table.insert(t, x)\n    return #t, t[3]\nend\n", 3, "3"],
  ["literal table, length index", "return function(n, text)\n    local t = { \"a\", \"b\" }\n    t[#t + 1] = \"c\"\n    return #t, t[3]\nend\n", 3, "c"],
  ["literal table, two constants", "return function(n, text)\n    local t = { \"a\", \"b\" } table.insert(t, \"c\") table.insert(t, \"d\") return #t, t[4]\nend\n", 4, "d"],
  ["literal table, number constant", "return function(n, text)\n    local t = { 1, 2 } table.insert(t, 9) return #t, tostring(t[3])\nend\n", 3, "9"],
  ["literal table, boolean constant", "return function(n, text)\n    local t = { \"a\" } table.insert(t, true) return #t, tostring(t[2])\nend\n", 2, "true"],
  ["literal table, constant in a loop", "return function(n, text)\n    local t = { \"a\" } for i = 1, 3 do table.insert(t, \"x\") end return #t, table.concat(t, \",\")\nend\n", 4, "a,x,x,x"],
  ["hash literal, constant", "return function(n, text)\n    local t = { k = 1 } table.insert(t, \"c\") return #t, t[1]\nend\n", 1, "c"],
  ["frozen literal, readonly error", "return function(n, text)\n    local t = table.freeze({ \"a\" }) local ok = pcall(table.insert, t, \"c\") return #t, tostring(ok)\nend\n", 1, "false"],
  ["literal table passed to a function", "return function(n, text)\n    local t = { \"a\", \"b\" } local function f(u) table.insert(u, \"c\") return #u end return f(t), t[3]\nend\n", 3, "c"],
]) {
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const result = invoke(instantiateArtifact(compilation.artifact), 3, "t");
  assert.equal(result.status, 0, `${label}: ${JSON.stringify(result)}`);
  assert.equal(result.number, expectedNumber, `${label}: ${JSON.stringify(result)}`);
  assert.equal(result.text, expectedText, `${label}: ${JSON.stringify(result)}`);
}


// table.insert(t, v) where v is a collectable value that the optimizer forwarded: a fresh table
// (NEW_TABLE or DUP_TABLE) is stored with STORE_SPLIT_TVALUE and keeps its barrier, and an array
// literal is reloaded with a known-tag LOAD_TVALUE. Each row is (input, text, number, text) from the
// pinned Luau interpreter.
for (const [label, source, expected] of [
  ["literal", "return function(n, text)\n    local t = {} table.insert(t, {a = 1}) return #t, text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 1, "beta"], [-4, "gamma", 1, "gamma"]]],
  ["local", "return function(n, text)\n    local t = {} local v = {a = 1} table.insert(t, v) return #t, text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 1, "beta"], [-4, "gamma", 1, "gamma"]]],
  ["field", "return function(n, text)\n    local t = {} table.insert(t, {a = 1}) return t[1].a, text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 1, "beta"], [-4, "gamma", 1, "gamma"]]],
  ["string", "return function(n, text)\n    local t = {} table.insert(t, \"x\") return #t, text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 1, "beta"], [-4, "gamma", 1, "gamma"]]],
  ["index", "return function(n, text)\n    local t = {} t[#t + 1] = {a = 1} return #t, text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 1, "beta"], [-4, "gamma", 1, "gamma"]]],
  ["loop", "return function(n, text)\n    local t = {} for i = 1, 3 do table.insert(t, {id = i, price = i * 2}) end return #t, tostring(t[3].price)\nend\n", [[1, "alpha", 3, "6"], [7, "beta", 3, "6"], [-4, "gamma", 3, "6"]]],
  ["if", "return function(n, text)\n    local t = {} if text ~= \"\" then table.insert(t, {a = n}) end return #t, tostring(t[1].a)\nend\n", [[1, "alpha", 1, "1"], [7, "beta", 1, "7"], [-4, "gamma", 1, "-4"]]],
  ["empty", "return function(n, text)\n    local t = {} table.insert(t, {}) table.insert(t, {1, 2}) return #t, tostring(#t[2])\nend\n", [[1, "alpha", 2, "2"], [7, "beta", 2, "2"], [-4, "gamma", 2, "2"]]],
  ["func", "return function(n, text)\n    local t = {} table.insert(t, function() return 7 end) return t[1](), text\nend\n", [[1, "alpha", 7, "alpha"], [7, "beta", 7, "beta"], [-4, "gamma", 7, "gamma"]]],
  ["nested", "return function(n, text)\n    local t = {} table.insert(t, {item_id = \"i\" .. n, opts = {text}}) return #t, t[1].opts[1]\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 1, "beta"], [-4, "gamma", 1, "gamma"]]],
  ["literal tbl", "return function(n, text)\n    local t = {{a = 0}} table.insert(t, {a = 1}) return #t, tostring(t[2].a)\nend\n", [[1, "alpha", 2, "1"], [7, "beta", 2, "1"], [-4, "gamma", 2, "1"]]],
  ["bool computed", "return function(n, text)\n    local t = {} table.insert(t, n > 1) return #t, tostring(t[1])\nend\n", [[1, "alpha", 1, "false"], [7, "beta", 1, "true"], [-4, "gamma", 1, "false"]]],
  ["nil", "return function(n, text)\n    local t = {} table.insert(t, nil) return #t, text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["num computed", "return function(n, text)\n    local t = {} table.insert(t, n * 2) return t[1], text\nend\n", [[1, "alpha", 2, "alpha"], [7, "beta", 14, "beta"], [-4, "gamma", -8, "gamma"]]],
  ["closure upval", "return function(n, text)\n    local t = {} table.insert(t, function() return n end) return t[1](), text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 7, "beta"], [-4, "gamma", -4, "gamma"]]],
  ["table from call", "return function(n, text)\n    local function mk2() return {x = n} end local t = {} table.insert(t, mk2()) return t[1].x, text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 7, "beta"], [-4, "gamma", -4, "gamma"]]],
  ["table reused", "return function(n, text)\n    local t = {} local v = {a = 1} table.insert(t, v) table.insert(t, v) v.a = 5 return #t, tostring(t[1].a + t[2].a)\nend\n", [[1, "alpha", 2, "10"], [7, "beta", 2, "10"], [-4, "gamma", 2, "10"]]],
  ["self", "return function(n, text)\n    local t = {} table.insert(t, t) return #t, tostring(t[1] == t)\nend\n", [[1, "alpha", 1, "true"], [7, "beta", 1, "true"], [-4, "gamma", 1, "true"]]],
  ["gc many", "return function(n, text)\n    local t = {} for i = 1, 3000 do table.insert(t, {i = i, s = \"v\" .. i}) end return #t, t[3000].s\nend\n", [[1, "alpha", 3000, "v3000"], [7, "beta", 3000, "v3000"], [-4, "gamma", 3000, "v3000"]]],
  ["else", "return function(n, text)\n    local t = {} if n > 100 then table.insert(t, {a = 1}) else table.insert(t, {b = 2}) end return #t, tostring(t[1].b)\nend\n", [[1, "alpha", 1, "2"], [7, "beta", 1, "2"], [-4, "gamma", 1, "2"]]],
  ["while", "return function(n, text)\n    local t = {} local i = 0 while i < 4 do i = i + 1 table.insert(t, {i}) end return #t, tostring(t[4][1])\nend\n", [[1, "alpha", 4, "4"], [7, "beta", 4, "4"], [-4, "gamma", 4, "4"]]],
  ["buffer", "return function(n, text)\n    local t = {} table.insert(t, buffer.create(4)) return buffer.len(t[1]), text\nend\n", [[1, "alpha", 4, "alpha"], [7, "beta", 4, "beta"], [-4, "gamma", 4, "gamma"]]],
  ["vector", "return function(n, text)\n    local t = {} table.insert(t, vector.create(1, 2, 3)) return t[1].x, text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 1, "beta"], [-4, "gamma", 1, "gamma"]]],
  ["string computed", "return function(n, text)\n    local t = {} table.insert(t, text:upper()) return #t, t[1]\nend\n", [[1, "alpha", 1, "ALPHA"], [7, "beta", 1, "BETA"], [-4, "gamma", 1, "GAMMA"]]],
  ["upvalue table", "return function(n, text)\n    local t = {} local function add(v) table.insert(t, {v = v}) end add(1) add(2) return #t, tostring(t[2].v)\nend\n", [[1, "alpha", 2, "2"], [7, "beta", 2, "2"], [-4, "gamma", 2, "2"]]],
]) {
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const [value, text, expectedNumber, expectedText] of expected) {
    const result = invoke(instance, value, text);
    assert.equal(result.status, 0, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.number, expectedNumber, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.text, expectedText, `${label}: ${JSON.stringify(result)}`);
  }
}

// string.len of a constant string. The optimizer drops the string CHECK_TAG because the register
// was loaded from a string constant. Expected values come from the pinned Luau interpreter.
for (const [label, source, expected] of [
  ["const", "return function(n, text)\n    return string.len(\"500ml\"), text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 5, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["cmp", "return function(n, text)\n    local c = \"500ml\" return (string.len(text) > string.len(c)) and 1 or 0, text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["arg", "return function(n, text)\n    return string.len(text), text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 4, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["hash", "return function(n, text)\n    local c = \"500ml\" return #c, text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 5, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["method", "return function(n, text)\n    return (\"500ml\"):len(), text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 5, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["empty", "return function(n, text)\n    return string.len(\"\"), text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["loop", "return function(n, text)\n    local s = 0 for i = 1, 3 do s = s + string.len(\"ab\") end return s, text\nend\n", [[1, "alpha", 6, "alpha"], [7, "beta", 6, "beta"], [-4, "gamma", 6, "gamma"]]],
  ["two", "return function(n, text)\n    return string.len(\"ab\") + string.len(\"cde\"), text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 5, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["if", "return function(n, text)\n    if string.len(\"abc\") > 2 then return 1, text end return 0, text\nend\n", [[1, "alpha", 1, "alpha"], [7, "beta", 1, "beta"], [-4, "gamma", 1, "gamma"]]],
  ["reassign", "return function(n, text)\n    local c = \"500ml\" c = text return string.len(c), text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 4, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["concat", "return function(n, text)\n    return string.len(\"a\" .. text), text\nend\n", [[1, "alpha", 6, "alpha"], [7, "beta", 5, "beta"], [-4, "gamma", 6, "gamma"]]],
  ["other builtins", "return function(n, text)\n    return string.byte(\"A\") + #string.rep(\"ab\", 2), string.upper(\"x\") .. string.sub(\"hello\", 2, 3) .. string.char(66)\nend\n", [[1, "alpha", 69, "XelB"], [7, "beta", 69, "XelB"], [-4, "gamma", 69, "XelB"]]],
  ["long", "return function(n, text)\n    local s = \"0123456789\" return string.len(s) * string.len(s), text\nend\n", [[1, "alpha", 100, "alpha"], [7, "beta", 100, "beta"], [-4, "gamma", 100, "gamma"]]],
  ["escape", "return function(n, text)\n    return string.len(\"a\\\\0b\\\\n\"), text\nend\n", [[1, "alpha", 6, "alpha"], [7, "beta", 6, "beta"], [-4, "gamma", 6, "gamma"]]],
  ["number arg", "return function(n, text)\n    return string.len(12345), text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 5, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["nonstring", "return function(n, text)\n    local ok = pcall(string.len, nil) return ok and 1 or 0, text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["after yieldless call", "return function(n, text)\n    local c = \"500ml\" local x = tostring(n) return string.len(c) + string.len(x), text\nend\n", [[1, "alpha", 6, "alpha"], [7, "beta", 6, "beta"], [-4, "gamma", 7, "gamma"]]],
]) {
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const [value, text, expectedNumber, expectedText] of expected) {
    const result = invoke(instance, value, text);
    assert.equal(result.status, 0, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.number, expectedNumber, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.text, expectedText, `${label}: ${JSON.stringify(result)}`);
  }
}

// A function in code after an always-taken return. Luau gives the dead function a bytecode id
// and omits it from the proto graph, so bytecode ids are not dense. Expected values come from the
// pinned Luau interpreter.
for (const [label, source, expected] of [
  ["do", "return function(n, text)\n    do return 0, text end local function f() end f() return 1, text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["const if", "return function(n, text)\n    local h = 10 if h <= 24 then return 0, text end local function f() end f() return 1, text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["inner if", "return function(n, text)\n    local h = 10 if h <= 24 then return 0, text end if text == \"yes\" then local function f() end f() end return 1, text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["uncalled", "return function(n, text)\n    local h = 10 if h <= 24 then return 0, text end local function f() end return 1, text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["dynamic", "return function(n, text)\n    if n <= 24 then return 0, text end local function f() end f() return 1, text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["dead nested", "return function(n, text)\n    do return 0, text end local function f() local function g() return 2 end return g() end return f(), text\nend\n", [[1, "alpha", 0, "alpha"], [7, "beta", 0, "beta"], [-4, "gamma", 0, "gamma"]]],
  ["dead closure upval", "return function(n, text)\n    local k = 5 do return k, text end local function f() return k end return f(), text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 5, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["while true", "return function(n, text)\n    while true do return 3, text end local function f() end f() return 1, text\nend\n", [[1, "alpha", 3, "alpha"], [7, "beta", 3, "beta"], [-4, "gamma", 3, "gamma"]]],
  ["dead then live fn", "return function(n, text)\n    local function live() return 4 end do return live(), text end local function f() end f() return 1, text\nend\n", [[1, "alpha", 4, "alpha"], [7, "beta", 4, "beta"], [-4, "gamma", 4, "gamma"]]],
  ["live after", "return function(n, text)\n    local function g() return 9 end if false then local function f() return 1 end return f(), text end return g(), text\nend\n", [[1, "alpha", 9, "alpha"], [7, "beta", 9, "beta"], [-4, "gamma", 9, "gamma"]]],
  ["dead calls live", "return function(n, text)\n    local function g() return 9 end local r = g() do return r, text end local function f() return g() end return f(), text\nend\n", [[1, "alpha", 9, "alpha"], [7, "beta", 9, "beta"], [-4, "gamma", 9, "gamma"]]],
  ["error dead", "return function(n, text)\n    do return 2, text end local function f() error(\"x\") end f() return 1, text\nend\n", [[1, "alpha", 2, "alpha"], [7, "beta", 2, "beta"], [-4, "gamma", 2, "gamma"]]],
  ["method dead", "return function(n, text)\n    local o = {} function o.m() return 5 end do return o.m(), text end function o.dead() return 6 end return o.dead(), text\nend\n", [[1, "alpha", 5, "alpha"], [7, "beta", 5, "beta"], [-4, "gamma", 5, "gamma"]]],
  ["many dead", "return function(n, text)\n    if true then return 7, text end local function a() end local function b() a() end local function c() b() end c() return 1, text\nend\n", [[1, "alpha", 7, "alpha"], [7, "beta", 7, "beta"], [-4, "gamma", 7, "gamma"]]],
  ["feedback call", "return function(n, text)\n    local function id(x) return x end local s = 0 for i = 1, 5 do s = s + id(i) end do return s, text end local function f() end f() return 1, text\nend\n", [[1, "alpha", 15, "alpha"], [7, "beta", 15, "beta"], [-4, "gamma", 15, "gamma"]]],
]) {
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const instance = instantiateArtifact(compilation.artifact);
  for (const [value, text, expectedNumber, expectedText] of expected) {
    const result = invoke(instance, value, text);
    assert.equal(result.status, 0, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.number, expectedNumber, `${label}: ${JSON.stringify(result)}`);
    assert.equal(result.text, expectedText, `${label}: ${JSON.stringify(result)}`);
  }
}


// The repros of the second ReAgent evidence round, invoked with (30, "yes") as recorded there.
for (const [label, body, expectedNumber] of [
  ["table.insert of a table literal", `local t = {} table.insert(t, {a = 1}) return #t, text`, 1],
  ["table.insert of a local table", `local t = {} local v = {a = 1} table.insert(t, v) return #t, text`, 1],
  ["table.insert then field read", `local t = {} table.insert(t, {a = 1}) return t[1].a, text`, 1],
  ["table.insert of a string", `local t = {} table.insert(t, "x") return #t, text`, 1],
  ["length index of a table", `local t = {} t[#t + 1] = {a = 1} return #t, text`, 1],
  ["table value in a loop", `local t = {} for i = 1, 3 do table.insert(t, {id = i}) end return t[3].id, text`, 3],
  ["table value in an if", `local t = {} if text == "yes" then table.insert(t, {a = n}) end return t[1].a, text`, 30],
  ["string.len of a constant", `return string.len("500ml"), text`, 5],
  ["string.len compare", `local c = "500ml" return (string.len(text) > string.len(c)) and 1 or 0, text`, 0],
  ["string.len of an argument", `return string.len(text), text`, 3],
  ["length of a constant string", `local c = "500ml" return #c, text`, 5],
  ["len method of a constant", `return ("500ml"):len(), text`, 5],
  ["dead function after do return", `do return 0, text end local function f() end f() return 1, text`, 0],
  ["dead function after constant if", `local h = 10 if h <= 24 then return 0, text end local function f() end f() return 1, text`, 0],
  ["dead function in an inner if", `local h = 10 if h <= 24 then return 0, text end if text == "yes" then local function f() end f() end return 1, text`, 0],
  ["dead function never called", `local h = 10 if h <= 24 then return 0, text end local function f() end return 1, text`, 0],
  ["live function after dynamic if", `if n <= 24 then return 0, text end local function f() end f() return 1, text`, 1],
  ["numeric for with a constant nil limit", `local ok, message = pcall(function() local limit = nil for i = 1, limit do end end) return ok and 1 or 0, text`, 0],
]) {
  const source = `return function(n, text)\n    ${body}\nend\n`;
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const result = invoke(instantiateArtifact(compilation.artifact), 30, "yes");
  assert.equal(result.status, 0, `${label}: ${JSON.stringify(result)}`);
  assert.equal(result.number, expectedNumber, `${label}: ${JSON.stringify(result)}`);
  assert.equal(result.text, "yes", `${label}: ${JSON.stringify(result)}`);
}
