import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { compilePackage, instantiateArtifact, invoke } from "./host.mjs";

// Every error names the source line and, when luauc knows it, the name or value that caused it.
// The run-time rows are also run by the pinned Luau interpreter. Both must report the same text.

const runfilePath = name => join(process.env.RUNFILES_DIR, process.env[name]);
const compiler = readFileSync(runfilePath("LUAUC_COMPILER_WASM"));
const profile = readFileSync(runfilePath("LUAUC_EMBED_PROFILE"));
const pack = readFileSync(runfilePath("LUAUC_EMBED_PACK"));
const interpreter = runfilePath("LUAUC_PINNED_INTERPRETER");
const scratch = mkdtempSync(join(process.env.TEST_TMPDIR || tmpdir(), "luauc-diagnostics-"));

async function compileError(modules) {
  try {
    await compilePackage(compiler, profile, pack, modules);
  } catch (error) {
    return error;
  }
  throw new Error(`compile did not fail: ${JSON.stringify(modules)}`);
}

// ---- Compile errors: stage, module, line and name.
{
  const error = await compileError([{ name: "main", source: "return function(n, text)\n    local x = = 3\n    return n, text\nend\n" }]);
  assert.equal(error.message, "compile failed (parse): main.luau:2: Expected identifier when parsing expression, got '='");
  assert.equal(error.stage, "parse");
  assert.equal(error.status, 3);
  assert.equal(error.diagnostic, "main.luau:2: Expected identifier when parsing expression, got '='");
}
{
  const source = "local unused = 1\n\nlocal reader = require(\"k/fs_read\")\nreturn function(n, text)\n    return n, text\nend\n";
  const error = await compileError([{ name: "main", source }]);
  assert.equal(error.message, 'compile failed (lower): main.luau:3: require("k/fs_read"): module not in package [ModuleNotInPackage]');
  assert.equal(error.stage, "lower");
}
{
  // The module of the error is named, not the entry module.
  const error = await compileError([
    { name: "lib", source: "local M = {}\nfunction M.broken()\n    return 1 +\nend\nreturn M\n" },
    { name: "main", source: 'local lib = require("lib")\nreturn function(n, text) return n, text end\n' },
  ]);
  assert.match(error.message, /^compile failed \(parse\): lib\.luau:4: /);
}
assert.doesNotMatch((await compileError([{ name: "main", source: "return function(" }])).message, /with \d\/\d/);

// ---- Run-time errors. Each body is line 5 of the function below.
const prelude = [
  "return function(n, text)",
  "    local cfg = { limits = {} }",
  "    local order_id = cfg.order_id",
  "    local user_details = cfg.user",
];
const runtimeRows = [
  ["call a missing library function", "local keys = table.keys(cfg)", "attempt to call a nil value (field 'keys' of 'table')"],
  ["call an undefined global", "undefined_function(n)", "attempt to call a nil value (global 'undefined_function')"],
  ["call a nil local", "order_id(n)", "attempt to call a nil value (local 'order_id')"],
  ["call a nil field", "cfg.limits.check(n)", "attempt to call a nil value (field 'check' of 'limits')"],
  ["call a missing method", "cfg:missing_method()", "attempt to call missing method 'missing_method' of table (local 'cfg')"],
  ["method call on nil", "user_details:save()", "attempt to index nil with 'save' (local 'user_details')"],
  ["concatenate a nil local", 'local s = "order " .. order_id', "attempt to concatenate string with nil (local 'order_id')"],
  ["concatenate a nil field", 'local s = "limit " .. cfg.limits.max', "attempt to concatenate string with nil (field 'max' of 'limits')"],
  ["arithmetic on a nil local", "local x = order_id + 1", "attempt to perform arithmetic (add) on nil and number (local 'order_id')"],
  ["arithmetic on a nil field", "local x = cfg.count * 2", "attempt to perform arithmetic (mul) on nil and number (field 'count' of 'cfg')"],
  ["arithmetic on an undefined global", "local x = missing_total + n", "attempt to perform arithmetic (add) on nil and number (global 'missing_total')"],
  ["arithmetic on a string argument", "local x = text + 1", "attempt to perform arithmetic (add) on string and number (local 'text')"],
  ["unary minus on nil", "local c = -order_id", "attempt to perform arithmetic (unm) on nil (local 'order_id')"],
  ["compare nil with a number", "if order_id < n then return 0, text end", "attempt to compare nil < number (local 'order_id')"],
  ["index a nil local", "local d = user_details.data", "attempt to index nil with 'data' (local 'user_details')"],
  ["index a nil field", "local d = cfg.missing.data", "attempt to index nil with 'data' (field 'missing' of 'cfg')"],
  ["index a deep nil field", "local v = cfg.limits.max.value", "attempt to index nil with 'value' (field 'max' of 'limits')"],
  ["index an undefined global", "local d = missing_table.data", "attempt to index nil with 'data' (global 'missing_table')"],
  ["index nil with a number", "local d = user_details[n]", "attempt to index nil with number (local 'user_details')"],
  ["assign a field of nil", "user_details.name = text", "attempt to index nil with 'name' (local 'user_details')"],
  ["length of nil", "local c = #order_id", "attempt to get length of a nil value (local 'order_id')"],
  ["iterate over nil", "for k, v in order_id do end", "attempt to iterate over a nil value (local 'order_id')"],
  ["numeric for with a nil limit", "for i = 1, order_id do end", "invalid 'for' limit (number expected, got nil) (local 'order_id')"],
  ["index a nil upvalue", "local function f() return user_details.data end f()", "attempt to index nil with 'data' (upvalue 'user_details')"],
  ["call a nil upvalue", "local function f() return order_id() end f()", "attempt to call a nil value (upvalue 'order_id')"],
  ["assign a field of a frozen table", "local frozen = table.freeze({}) frozen.field = 1", "attempt to modify a readonly table (field 'field')"],
  // No single name on the line: the result of a call has no name, and it must not get a wrong one.
  ["concatenate a call result", 'local function none() return nil end local s = none() .. "x"', "attempt to concatenate nil with string"],
  ["compare two different types", "if text < n then return 0, text end", "attempt to compare string < number"],
];

function interpreterError(source) {
  const path = join(scratch, "source.luau");
  writeFileSync(path, source);
  try {
    execFileSync(interpreter, ["--source", path], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
  } catch (error) {
    const line = `${error.stderr ?? ""}`.split("\n").find(entry => entry.includes("source.luau:"));
    if (line) return line.slice(line.indexOf("source.luau:"));
  }
  throw new Error(`the interpreter did not fail: ${source}`);
}

for (const [label, body, expected] of runtimeRows) {
  const source = [...prelude, `    ${body}`, "    return n, text", "end", ""].join("\n");
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const result = invoke(instantiateArtifact(compilation.artifact), 30, "yes");
  assert.equal(result.error, true, `${label}: ${JSON.stringify(result)}`);
  assert.equal(result.text, `main.luau:5: ${expected}`, label);
  assert.equal(interpreterError(source), `source.luau:5: ${expected}`, `${label} (interpreter)`);
}

// An assignment to an undeclared name. The embed profile makes globals read-only. The interpreter
// harness gives each chunk writable globals, so this row has no interpreter result.
{
  const source = [...prelude, '    reply = "x"', "    return n, text", "end", ""].join("\n");
  const compilation = await compilePackage(compiler, profile, pack, [{ name: "main", source }]);
  const result = invoke(instantiateArtifact(compilation.artifact), 30, "yes");
  assert.equal(result.text, "main.luau:5: cannot assign global 'reply' (globals are read-only; declare it with local)");
}

// The error names the module and line of the function that failed, not of the entry module.
{
  const compilation = await compilePackage(compiler, profile, pack, [
    { name: "lib", source: "local M = {}\n\nfunction M.total(order)\n    return order.price * order.quantity\nend\n\nreturn M\n" },
    { name: "main", source: 'local lib = require("lib")\nreturn function(n, text)\n    return lib.total({ price = n }), text\nend\n' },
  ]);
  const result = invoke(instantiateArtifact(compilation.artifact), 30, "yes");
  assert.equal(result.text, "lib.luau:4: attempt to perform arithmetic (mul) on number and nil (field 'quantity' of 'order')");
}

rmSync(scratch, { recursive: true, force: true });
console.log(`diagnostics: ${runtimeRows.length} run-time rows match the interpreter`);
