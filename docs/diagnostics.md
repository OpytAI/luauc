# Diagnostics

luauc reports two kinds of errors: compile errors and run-time errors. Each error names the source
line. Each error also names the function, variable, field, or module that caused it, when luauc
has that information.

## Compile errors

The host raises a compile error with this text:

```text
compile failed (<stage>): <diagnostic>
```

| Stage | Meaning |
| --- | --- |
| `request` | The compile request is empty or malformed. The host built it wrongly. |
| `parse` | Luau rejected the source. |
| `lower` | The backend rejected the program. |
| `link` | The linker could not join the program and the runtime pack. |
| `limit` | The program or the request exceeds a limit. |
| `context` | The compiler context handle or its stored profile is not valid. |

The JavaScript host also sets `error.stage`, `error.status` (the numeric status of
`docs/compiler-abi.md`), and `error.diagnostic` (the text without the prefix).

A diagnostic has these parts:

```text
<module>:<line>: <sentence> (<IR command> in function '<name>'). <fault> [<error name>: <ids>]
```

- `<module>:<line>` is the source position. When the line of the instruction is not known, the line
  is the line where the function is defined.
- `<sentence>` says what is wrong in the words of a Luau author.
- `<IR command>` is the Luau IR command that the backend could not compile, for example `TABLE_LEN`.
- `<fault>` is present when the program is valid and luauc is at fault or limited.
- The bracket holds the internal error name and the IR ids. It is for luauc developers.

Examples:

```text
main.luau:2: Expected identifier when parsing expression, got '='
main.luau:3: require("k/fs_read"): module not in package [ModuleNotInPackage]
main.luau:12: luauc cannot compile this code yet: a table length (#t) or a table.insert append (TABLE_LEN in function 'build_options'). This is a fault or limit of luauc, not an error in the program [UnsupportedControlFlow: function 1, instruction 48]
lib.luau: the compiled form of this module is 9000000 bytes and the compile budget is 4194304 bytes [ResourceLimit: compile_budget_bytes]
```

A limit error states the limit and the value. An error name that has no sentence of its own is
reported as an internal luauc error.

The renderer is `compiler/model/diagnostics.zig`. Add a sentence there when you add an error name.

## Run-time errors

A run-time error starts with the module and line of the function that failed. Luau type errors
name the operand:

```text
main.luau:5: attempt to call a nil value (field 'keys' of 'table')
main.luau:5: attempt to call a nil value (global 'undefined_function')
main.luau:5: attempt to concatenate string with nil (local 'order_id')
main.luau:5: attempt to index nil with 'data' (upvalue 'user_details')
main.luau:5: attempt to call missing method 'save' of table (local 'order')
main.luau:5: invalid 'for' limit (number expected, got nil) (local 'count')
main.luau:5: cannot assign global 'reply' (globals are read-only; declare it with local)
main.luau:5: attempt to modify a readonly table (field 'name')
```

The name is one of `local`, `global`, `upvalue`, `field`, and `method`. A field shows the name of
its table when that is known.

### How a name is resolved

Luau patch `third_party/luau/patches/0028-runtime-operand-names.patch` resolves the name. It works
in the style of Lua 5.1 `getobjname`: it finds the bytecode instruction that last wrote the
register and reads the name from that instruction.

Compiled code has no bytecode program counter at run time. It publishes the source line of the
active frame. So the patch resolves a name per source line:

1. Take each bytecode instruction on the line that uses the register in the failing role (call,
   index, arithmetic, concatenation, comparison, length, iteration).
2. Resolve the name of the register at each of those instructions.
3. Use the name only when all of them agree.

The interpreter uses the same rule. Compiled code and the interpreter report the same text.

A value has no name when it is the result of a call or of an operator, or when two uses on one
line disagree. The error then has no suffix. It never has a wrong name.

A local that Luau folds away as a constant has no register and no name. For example,
`local limit = nil` followed by a use of `limit` reports no name.

### Debug data in the artifact

Compiled code carries a debug blob for these messages: the bytecode, one source line for each
bytecode word, the local names, the upvalue names, and the function names. The layout is in
`runtime/include/aot_runtime_v1.h` (`LuaucRuntimeProgramV1::debug`).

The blob is packed. The runtime unpacks it once, when it builds the first error message that needs
a name. Code that raises no error does not read it. The blob adds about 1% to 5% to the artifact.

The frontend records local and upvalue names at Luau debug level 1. The generated code does not
change.

### Internal errors

An error that starts with `luauc internal error` reports a state that correct compiled code never
reaches:

```text
main.luau:7: luauc internal error in function 'step': prepared call rejected callee closure shape. This is a fault of luauc, not an error in the program
```

Report such an error as a luauc bug. The program is not at fault.

## Tests

| Test | What it checks |
| --- | --- |
| `//hosts/js:diagnostics_test` | Compile and run-time messages: stage, module, line, and name. Each run-time row also runs in the pinned interpreter and must give the same text. |
| `//compiler/model:diagnostics_test` | The compile diagnostic renderer. |
| `//tools:ir_coverage_test` | The IR command name table matches the pinned Luau IR. |
