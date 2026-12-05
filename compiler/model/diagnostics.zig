const std = @import("std");

// Compile diagnostics.
//
// A diagnostic has these parts, in this order:
//   <module>:<line>: <sentence> (<IR command> in function '<name>'). <whose fault> [<error name>: <ids>]
// The sentence is for the author of the program. The bracket at the end is for luauc developers.
// The module, line and function name come from the frontend snapshot of the function that the
// backend is compiling.

const text_capacity = 640;

var buffer: [text_capacity]u8 = undefined;
var length: usize = 0;
var function_id: u32 = 0;
var has_function = false;
var function_line: u32 = 0;
var source_buffer: [96]u8 = undefined;
var source_length: usize = 0;
var name_buffer: [64]u8 = undefined;
var name_length: usize = 0;
var trace_buffer: [96]u8 = undefined;
var trace_length: usize = 0;
var combined: [text_capacity + 160]u8 = undefined;

/// Luau IR command names, indexed by the command value (conformance/maps/ir_command_forms.json).
/// tools/ir_coverage.test.mjs checks that this table matches that map.
pub const ir_command_names = [_][]const u8{
    "NOP", "LOAD_TAG", "LOAD_POINTER", "LOAD_DOUBLE", "LOAD_INT", "LOAD_INT64", "LOAD_FLOAT", "LOAD_TVALUE",
    "LOAD_ENV", "GET_ARR_ADDR", "GET_SLOT_NODE_ADDR", "GET_HASH_NODE_ADDR", "GET_CLOSURE_UPVAL_ADDR",
    "STORE_TAG", "STORE_EXTRA", "STORE_POINTER", "STORE_DOUBLE", "STORE_INT", "STORE_INT64", "STORE_VECTOR",
    "STORE_TVALUE", "STORE_SPLIT_TVALUE", "ADD_INT", "SUB_INT", "ADD_INT64", "SUB_INT64", "MUL_INT64",
    "DIV_INT64", "IDIV_INT64", "UDIV_INT64", "REM_INT64", "UREM_INT64", "MOD_INT64", "CHECK_DIV_INT64",
    "SEXTI8_INT", "SEXTI16_INT", "ADD_NUM", "SUB_NUM", "MUL_NUM", "DIV_NUM", "IDIV_NUM", "MOD_NUM",
    "MULADD_NUM", "MIN_NUM", "MAX_NUM", "UNM_NUM", "FLOOR_NUM", "CEIL_NUM", "ROUND_NUM", "SQRT_NUM",
    "ABS_NUM", "SIGN_NUM", "ADD_FLOAT", "SUB_FLOAT", "MUL_FLOAT", "DIV_FLOAT", "MIN_FLOAT", "MAX_FLOAT",
    "UNM_FLOAT", "FLOOR_FLOAT", "CEIL_FLOAT", "SQRT_FLOAT", "ABS_FLOAT", "SIGN_FLOAT", "SELECT_NUM",
    "SELECT_INT64", "SELECT_VEC", "SELECT_IF_TRUTHY", "ADD_VEC", "SUB_VEC", "MUL_VEC", "DIV_VEC", "IDIV_VEC",
    "MULADD_VEC", "UNM_VEC", "MIN_VEC", "MAX_VEC", "FLOOR_VEC", "CEIL_VEC", "ABS_VEC", "DOT_VEC",
    "EXTRACT_VEC", "NOT_ANY", "CMP_ANY", "CMP_INT", "CMP_INT64", "CMP_TAG", "CMP_SPLIT_TVALUE", "JUMP",
    "JUMP_IF_TRUTHY", "JUMP_IF_FALSY", "JUMP_EQ_TAG", "JUMP_CMP_INT", "JUMP_EQ_POINTER", "JUMP_CMP_NUM",
    "JUMP_CMP_FLOAT", "JUMP_FORN_LOOP_COND", "JUMP_SLOT_MATCH", "TABLE_LEN", "STRING_LEN", "NEW_TABLE",
    "DUP_TABLE", "TABLE_SETNUM", "TRY_NUM_TO_INDEX", "TRY_CALL_FASTGETTM", "NEW_USERDATA", "INT_TO_NUM",
    "INT64_TO_NUM", "UINT_TO_NUM", "UINT_TO_FLOAT", "NUM_TO_INT", "NUM_TO_INT64", "NUM_TO_UINT",
    "FLOAT_TO_NUM", "NUM_TO_FLOAT", "FLOAT_TO_VEC", "TAG_VECTOR", "TRUNCATE_UINT", "ADJUST_STACK_TO_REG",
    "ADJUST_STACK_TO_TOP", "FASTCALL", "INVOKE_FASTCALL", "CHECK_FASTCALL_RES", "DO_ARITH", "DO_LEN",
    "GET_TABLE", "SET_TABLE", "GET_CACHED_IMPORT", "CONCAT", "GET_UPVALUE", "SET_UPVALUE", "CHECK_TAG",
    "CHECK_TRUTHY", "CHECK_READONLY", "CHECK_NO_METATABLE", "CHECK_SAFE_ENV", "CHECK_ARRAY_SIZE",
    "CHECK_SLOT_MATCH", "CHECK_NODE_NO_NEXT", "CHECK_NODE_VALUE", "CHECK_BUFFER_LEN", "CHECK_USERDATA_TAG",
    "CHECK_CMP_NUM", "CHECK_CMP_INT", "CHECK_CMP_INT64", "INTERRUPT", "CHECK_GC", "BARRIER_OBJ",
    "BARRIER_TABLE_BACK", "BARRIER_TABLE_FORWARD", "SET_SAVEDPC", "CLOSE_UPVALS", "CAPTURE", "SETLIST",
    "CALL", "RETURN", "FORGLOOP", "FORGLOOP_FALLBACK", "FORGPREP_XNEXT_FALLBACK", "COVERAGE",
    "FALLBACK_GETGLOBAL", "FALLBACK_SETGLOBAL", "FALLBACK_GETTABLEKS", "FALLBACK_SETTABLEKS",
    "FALLBACK_NAMECALL", "FALLBACK_PREPVARARGS", "FALLBACK_GETVARARGS", "NEWCLOSURE", "FALLBACK_DUPCLOSURE",
    "FALLBACK_FORGPREP", "SUBSTITUTE", "MARK_USED", "MARK_DEAD", "BITAND_INT64", "BITXOR_INT64",
    "BITOR_INT64", "BITNOT_INT64", "BITLSHIFT_INT64", "BITRSHIFT_INT64", "BITARSHIFT_INT64",
    "BITLROTATE_INT64", "BITRROTATE_INT64", "BITCOUNTLZ_INT64", "BITCOUNTRZ_INT64", "BYTESWAP_INT64",
    "BITAND_UINT", "BITXOR_UINT", "BITOR_UINT", "BITNOT_UINT", "BITLSHIFT_UINT", "BITRSHIFT_UINT",
    "BITARSHIFT_UINT", "BITLROTATE_UINT", "BITRROTATE_UINT", "BITCOUNTLZ_UINT", "BITCOUNTRZ_UINT",
    "BYTESWAP_UINT", "INVOKE_LIBM", "GET_TYPE", "GET_TYPEOF", "FINDUPVAL", "BUFFER_READI8", "BUFFER_READU8",
    "BUFFER_WRITEI8", "BUFFER_READI16", "BUFFER_READU16", "BUFFER_WRITEI16", "BUFFER_READI32",
    "BUFFER_WRITEI32", "BUFFER_READF32", "BUFFER_WRITEF32", "BUFFER_READF64", "BUFFER_WRITEF64",
    "BUFFER_READI64", "BUFFER_WRITEI64", "JUMP_CMP_PROTOID",
};

pub fn commandName(command: u32) []const u8 {
    return if (command < ir_command_names.len) ir_command_names[command] else "an unknown IR command";
}

pub fn reset() void {
    length = 0;
    function_id = 0;
    has_function = false;
    function_line = 0;
    source_length = 0;
    name_length = 0;
    trace_length = 0;
}

fn copyText(destination: []u8, text: []const u8) usize {
    const count = @min(destination.len, text.len);
    @memcpy(destination[0..count], text[0..count]);
    return count;
}

pub fn enterFunction(next_function_id: u32) void {
    function_id = next_function_id;
    has_function = true;
    function_line = 0;
    name_length = 0;
}

/// Sets the function that later records belong to. `source` is the chunk name without the leading
/// '@', for example "main.luau". `name` is the debug name, or null for an anonymous function.
pub fn enterNamedFunction(next_function_id: u32, source: ?[]const u8, name: ?[]const u8, line_defined: u32) void {
    function_id = next_function_id;
    has_function = true;
    function_line = line_defined;
    source_length = if (source) |text| copyText(&source_buffer, text) else 0;
    name_length = if (name) |text| copyText(&name_buffer, text) else 0;
}

/// Sets the module for errors that have no function, for example a missing module.
pub fn enterModule(source: []const u8) void {
    source_length = copyText(&source_buffer, source);
}

const Writer = struct {
    bytes: []u8,
    used: usize = 0,

    fn print(self: *Writer, comptime format: []const u8, arguments: anytype) void {
        const rendered = std.fmt.bufPrint(self.bytes[self.used..], format, arguments) catch {
            // Keep what fits. A cut message is better than no message.
            self.used = self.bytes.len;
            return;
        };
        self.used += rendered.len;
    }
};

fn writeLocation(writer: *Writer, line: u32) void {
    const shown = if (line != 0) line else function_line;
    if (source_length != 0 and shown != 0)
        writer.print("{s}:{d}: ", .{ source_buffer[0..source_length], shown })
    else if (source_length != 0)
        writer.print("{s}: ", .{source_buffer[0..source_length]});
}

fn writeFunction(writer: *Writer) void {
    if (!has_function)
        return;
    if (name_length != 0)
        writer.print("function '{s}'", .{name_buffer[0..name_length]})
    else if (function_line > 1)
        writer.print("the function defined at line {d}", .{function_line})
    else
        writer.print("the main chunk", .{});
}

/// What the construct is, in the words of a Luau author. Null when the command name says enough.
fn commandHint(command: u32) ?[]const u8 {
    return switch (command) {
        98 => "a table length (#t) or a table.insert append",
        99 => "a string length (#s or string.len)",
        100, 101 => "a table constructor",
        102 => "a table.insert append",
        88...96 => "a branch or loop",
        97 => "a table field access",
        else => {
            const name = commandName(command);
            if (std.mem.startsWith(u8, name, "FALLBACK_")) return "a generic (slow path) operation";
            if (std.mem.startsWith(u8, name, "BUFFER_")) return "a buffer access";
            if (std.mem.startsWith(u8, name, "INVOKE_") or std.mem.eql(u8, name, "FASTCALL") or
                std.mem.eql(u8, name, "CHECK_FASTCALL_RES")) return "a builtin function call";
            if (std.mem.eql(u8, name, "CALL")) return "a function call";
            if (std.mem.startsWith(u8, name, "FORG")) return "a generic for loop";
            if (std.mem.endsWith(u8, name, "_NUM") or std.mem.endsWith(u8, name, "_INT") or
                std.mem.endsWith(u8, name, "_FLOAT")) return "an arithmetic or numeric operation";
            if (std.mem.startsWith(u8, name, "CHECK_")) return "a run-time type or shape guard";
            if (std.mem.startsWith(u8, name, "GET_") or std.mem.startsWith(u8, name, "SET_") or
                std.mem.startsWith(u8, name, "STORE_") or std.mem.startsWith(u8, name, "LOAD_")) return "a value load or store";
            return null;
        },
    };
}

const Explanation = struct {
    /// What went wrong.
    sentence: []const u8,
    /// True when the program is valid and luauc is at fault or limited.
    compiler_side: bool,
};

/// A sentence for each error name. An error name that is not listed is an internal fault.
pub fn explain(error_name: []const u8) Explanation {
    const Entry = struct { name: []const u8, sentence: []const u8, compiler_side: bool };
    const entries = [_]Entry{
        .{ .name = "UnsupportedControlFlow", .sentence = "luauc cannot compile this code yet", .compiler_side = true },
        .{ .name = "UnsupportedCommand", .sentence = "luauc cannot compile this operation yet", .compiler_side = true },
        .{ .name = "UnsupportedOperand", .sentence = "luauc cannot compile this operand yet", .compiler_side = true },
        .{ .name = "UnsupportedCondition", .sentence = "luauc cannot compile this comparison yet", .compiler_side = true },
        .{ .name = "UnsupportedVariadicFunction", .sentence = "luauc cannot compile this variadic function yet", .compiler_side = true },
        .{ .name = "ResourceLimit", .sentence = "the program exceeds a luauc compile limit", .compiler_side = false },
        .{ .name = "OutOfMemory", .sentence = "the compiler ran out of memory", .compiler_side = false },
        .{ .name = "ModuleNotInPackage", .sentence = "a required module is not in the package", .compiler_side = false },
        .{ .name = "HostModuleCollision", .sentence = "a module in the package has the same name as a host module", .compiler_side = false },
        .{ .name = "InvalidEntryModule", .sentence = "the entry module is not in the package", .compiler_side = false },
        .{ .name = "InvalidArgument", .sentence = "the compile request is empty or malformed", .compiler_side = false },
        .{ .name = "InvalidContext", .sentence = "the compiler context handle is not valid", .compiler_side = false },
        .{ .name = "InvalidStoredProfile", .sentence = "the runtime profile stored in the compiler context is damaged", .compiler_side = false },
        .{ .name = "InvalidHostModuleList", .sentence = "the host module list of the runtime profile is malformed", .compiler_side = false },
        .{ .name = "RuntimeProfileMismatch", .sentence = "the compile request was built for a different runtime profile than the compiler context holds", .compiler_side = false },
        .{ .name = "RuntimePackMismatch", .sentence = "the compile request was built for a different runtime pack than the compiler context holds", .compiler_side = false },
        .{ .name = "CompilerContractMismatch", .sentence = "the compile request was built for a different build of the luauc compiler", .compiler_side = false },
        .{ .name = "InvalidModuleName", .sentence = "a module name in the compile request is empty or not valid", .compiler_side = false },
        .{ .name = "InvalidSourceName", .sentence = "a module source name in the compile request is empty or not valid", .compiler_side = false },
        .{ .name = "InvalidUtf", .sentence = "a module name in the compile request is not valid UTF-8", .compiler_side = false },
        .{ .name = "InvalidInlinePlan", .sentence = "an inline plan in the compile request names a function or call site that does not exist", .compiler_side = false },
        .{ .name = "InvalidContentDigest", .sentence = "a module digest in the compile request does not match the module source", .compiler_side = false },
        .{ .name = "InvalidManifestDigest", .sentence = "the manifest digest in the compile request does not match the modules", .compiler_side = false },
        .{ .name = "InvalidRequestDigest", .sentence = "the request digest does not match the compile request", .compiler_side = false },
        .{ .name = "NonCanonicalModuleOrder", .sentence = "the modules in the compile request are not sorted by name", .compiler_side = false },
        .{ .name = "UnsupportedVersion", .sentence = "the input uses a format version that this luauc build does not read", .compiler_side = false },
        .{ .name = "MissingRuntimeSymbol", .sentence = "the runtime pack does not export a function that the compiled program needs", .compiler_side = true },
        .{ .name = "MissingRuntimeArena", .sentence = "the runtime pack does not reserve memory for the compiled program", .compiler_side = true },
        .{ .name = "UndefinedSymbol", .sentence = "the compiled program refers to a symbol that nothing defines", .compiler_side = true },
        .{ .name = "DuplicateSymbol", .sentence = "the compiled program and the runtime pack both define the same symbol", .compiler_side = true },
        .{ .name = "ArenaOverflow", .sentence = "the program needs more static data than the runtime pack reserves", .compiler_side = false },
        .{ .name = "TableOverflow", .sentence = "the program has more functions than the runtime pack reserves table entries for", .compiler_side = false },
        .{ .name = "TooManyFunctions", .sentence = "the program has more functions than one WebAssembly object can hold", .compiler_side = false },
        .{ .name = "FunctionOutOfBounds", .sentence = "the requested function is not in the frontend snapshot", .compiler_side = true },
    };
    for (entries) |entry|
        if (std.mem.eql(u8, entry.name, error_name))
            return .{ .sentence = entry.sentence, .compiler_side = entry.compiler_side };
    return .{ .sentence = "internal luauc error", .compiler_side = true };
}

fn known(error_name: []const u8) bool {
    return !std.mem.eql(u8, explain(error_name).sentence, "internal luauc error");
}

pub const Stage = enum { request, link, other };

/// The sentence for a bare error name from a stage outside the backend. An error name without a
/// sentence of its own gets the sentence of its stage.
pub fn describeStage(stage: Stage, error_name: []const u8, out: []u8) []const u8 {
    if (known(error_name) or stage == .other)
        return describe(error_name, out);
    var writer = Writer{ .bytes = out };
    switch (stage) {
        .request => writer.print("the compile request is malformed. The host that built the request is at fault, not the program [{s}]", .{error_name}),
        .link => writer.print("luauc could not link the compiled program with the runtime pack. This is a fault of luauc or of the runtime pack, not an error in the program [{s}]", .{error_name}),
        .other => unreachable,
    }
    return out[0..writer.used];
}

fn writeFault(writer: *Writer, explanation: Explanation) void {
    if (explanation.compiler_side)
        writer.print(". This is a fault or limit of luauc, not an error in the program", .{});
}

/// Records a failure at one IR instruction. `line` is the source line, or 0 when it is unknown.
pub fn recordInstruction(error_name: []const u8, instruction_id: u32, command: u32, line: u32) void {
    if (length != 0)
        return;
    const explanation = explain(error_name);
    var writer = Writer{ .bytes = &buffer };
    writeLocation(&writer, line);
    writer.print("{s}", .{explanation.sentence});
    if (commandHint(command)) |hint|
        writer.print("{s}{s}", .{ if (std.mem.startsWith(u8, explanation.sentence, "internal")) " while compiling " else ": ", hint });
    writer.print(" ({s} in ", .{commandName(command)});
    writeFunction(&writer);
    writer.print(")", .{});
    writeFault(&writer, explanation);
    writer.print(" [{s}: function {d}, instruction {d}]", .{ error_name, function_id, instruction_id });
    length = writer.used;
}

/// Records a failure in one IR block. `line` is the source line of the block start, or 0.
pub fn recordBlock(error_name: []const u8, block_id: u32, line: u32) void {
    if (length != 0)
        return;
    const explanation = explain(error_name);
    var writer = Writer{ .bytes = &buffer };
    writeLocation(&writer, line);
    writer.print("{s} (in ", .{explanation.sentence});
    writeFunction(&writer);
    writer.print(")", .{});
    writeFault(&writer, explanation);
    writer.print(" [{s}: function {d}, block {d}]", .{ error_name, function_id, block_id });
    length = writer.used;
}

/// Records a failure in a compiler phase, for example "continuation plan".
pub fn recordPhase(error_name: []const u8, phase: []const u8) void {
    if (length != 0)
        return;
    const explanation = explain(error_name);
    var writer = Writer{ .bytes = &buffer };
    writeLocation(&writer, 0);
    writer.print("{s}", .{explanation.sentence});
    if (has_function) {
        writer.print(" (in ", .{});
        writeFunction(&writer);
        writer.print(")", .{});
    }
    writeFault(&writer, explanation);
    if (has_function)
        writer.print(" [{s}: function {d}, during {s}]", .{ error_name, function_id, phase })
    else
        writer.print(" [{s}: during {s}]", .{ error_name, phase });
    length = writer.used;
}

/// Records a complete sentence that needs no explanation table, for example a limit with its
/// value. The location of the current function is put in front.
pub fn recordMessage(error_name: []const u8, comptime format: []const u8, arguments: anytype) void {
    recordMessageAt(error_name, 0, format, arguments);
}

/// The same as recordMessage, with a source line.
pub fn recordMessageAt(error_name: []const u8, line: u32, comptime format: []const u8, arguments: anytype) void {
    if (length != 0)
        return;
    var writer = Writer{ .bytes = &buffer };
    writeLocation(&writer, line);
    writer.print(format, arguments);
    if (has_function) {
        writer.print(" (in ", .{});
        writeFunction(&writer);
        writer.print(")", .{});
    }
    if (has_function)
        writer.print(" [{s}: function {d}]", .{ error_name, function_id })
    else
        writer.print(" [{s}]", .{error_name});
    length = writer.used;
}

/// A static require names a module that is neither in the package nor a host module.
pub fn recordModuleNotInPackage(path: []const u8, line: u32) void {
    if (length != 0)
        return;
    var writer = Writer{ .bytes = &buffer };
    writeLocation(&writer, line);
    // A long module name is shortened so the message still fits and still names the module.
    const shown = path[0..@min(path.len, 160)];
    const marker: []const u8 = if (path.len > shown.len) "..." else "";
    writer.print("require(\"{s}{s}\"): module not in package [ModuleNotInPackage]", .{ shown, marker });
    length = writer.used;
}

pub fn message() []const u8 {
    return buffer[0..length];
}

/// Notes the step the compiler is in. It is shown only when an error has no record of its own.
pub fn trace(phase: []const u8) void {
    trace_length = copyText(&trace_buffer, phase);
}

/// The diagnostic for an error. When no record exists, the error name is explained and the
/// current function and the last traced step are added.
pub fn published(error_name: []const u8) []const u8 {
    if (length != 0)
        return buffer[0..length];
    const explanation = explain(error_name);
    var writer = Writer{ .bytes = &combined };
    writeLocation(&writer, 0);
    writer.print("{s}", .{explanation.sentence});
    if (has_function) {
        writer.print(" (in ", .{});
        writeFunction(&writer);
        writer.print(")", .{});
    }
    writeFault(&writer, explanation);
    writer.print(" [{s}", .{error_name});
    if (has_function)
        writer.print(": function {d}", .{function_id});
    if (trace_length != 0)
        writer.print("{s} last step: {s}", .{ if (has_function) "," else ":", trace_buffer[0..trace_length] });
    writer.print("]", .{});
    return combined[0..writer.used];
}

/// The sentence for a bare error name, for callers outside the backend (request, link).
pub fn describe(error_name: []const u8, out: []u8) []const u8 {
    const explanation = explain(error_name);
    var writer = Writer{ .bytes = out };
    writer.print("{s}", .{explanation.sentence});
    writeFault(&writer, explanation);
    writer.print(" [{s}]", .{error_name});
    return out[0..writer.used];
}

test "an instruction failure names the module, line, construct, command and function" {
    reset();
    enterNamedFunction(1, "main.luau", "build_options", 3);
    recordInstruction("UnsupportedControlFlow", 48, 98, 12);
    try std.testing.expectEqualStrings(
        "main.luau:12: luauc cannot compile this code yet: a table length (#t) or a table.insert append " ++
            "(TABLE_LEN in function 'build_options'). This is a fault or limit of luauc, not an error in the program " ++
            "[UnsupportedControlFlow: function 1, instruction 48]",
        published("UnsupportedControlFlow"),
    );
}

test "an unknown line falls back to the line of the function, and an anonymous function has no name" {
    reset();
    enterNamedFunction(2, "lib.luau", null, 7);
    recordInstruction("InvalidOperandType", 5, 88, 0);
    try std.testing.expectEqualStrings(
        "lib.luau:7: internal luauc error while compiling a branch or loop " ++
            "(JUMP in the function defined at line 7). This is a fault or limit of luauc, not an error in the program " ++
            "[InvalidOperandType: function 2, instruction 5]",
        published("InvalidOperandType"),
    );
}

test "a bare error name becomes a sentence with the function and the last step" {
    reset();
    enterNamedFunction(0, "main.luau", null, 1);
    trace("plan dom");
    try std.testing.expectEqualStrings(
        "main.luau:1: internal luauc error (in the main chunk). This is a fault or limit of luauc, not an error in the program " ++
            "[InvalidProto: function 0, last step: plan dom]",
        published("InvalidProto"),
    );
    reset();
    try std.testing.expectEqualStrings("the program exceeds a luauc compile limit [ResourceLimit]", published("ResourceLimit"));
}

test "a block failure, a phase failure and a limit message carry the location" {
    reset();
    enterNamedFunction(4, "main.luau", "step", 20);
    recordBlock("UnsupportedCommand", 9, 22);
    try std.testing.expectEqualStrings(
        "main.luau:22: luauc cannot compile this operation yet (in function 'step'). " ++
            "This is a fault or limit of luauc, not an error in the program [UnsupportedCommand: function 4, block 9]",
        message(),
    );
    reset();
    enterNamedFunction(4, "main.luau", "step", 20);
    recordMessage("ResourceLimit", "this function compiles to {d} bytes of WebAssembly and the limit is {d} bytes", .{ 9000000, 7654321 });
    try std.testing.expectEqualStrings(
        "main.luau:20: this function compiles to 9000000 bytes of WebAssembly and the limit is 7654321 bytes " ++
            "(in function 'step') [ResourceLimit: function 4]",
        message(),
    );
}

test "a missing module names the module and the line of the require" {
    reset();
    enterNamedFunction(0, "main.luau", null, 1);
    recordModuleNotInPackage("k/fs_read", 3);
    try std.testing.expectEqualStrings("main.luau:3: require(\"k/fs_read\"): module not in package [ModuleNotInPackage]", message());
}

test "request and link errors say who is at fault" {
    var out: [320]u8 = undefined;
    try std.testing.expectEqualStrings(
        "the compile request was built for a different runtime profile than the compiler context holds [RuntimeProfileMismatch]",
        describeStage(.request, "RuntimeProfileMismatch", &out),
    );
    try std.testing.expectEqualStrings(
        "the compile request is malformed. The host that built the request is at fault, not the program [InvalidMagic]",
        describeStage(.request, "InvalidMagic", &out),
    );
    try std.testing.expectEqualStrings(
        "luauc could not link the compiled program with the runtime pack. This is a fault of luauc or of the runtime pack, not an error in the program [InvalidRelocation]",
        describeStage(.link, "InvalidRelocation", &out),
    );
}

test "a long message is cut, never dropped" {
    reset();
    enterNamedFunction(0, "main.luau", null, 1);
    recordModuleNotInPackage("x" ** 4000, 2);
    try std.testing.expect(std.mem.indexOf(u8, message(), "...\"): module not in package") != null);
    try std.testing.expectEqualStrings("TABLE_LEN", commandName(98));
    try std.testing.expectEqualStrings("an unknown IR command", commandName(9999));
}
