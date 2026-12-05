const std = @import("std");

var buffer: [192]u8 = undefined;
var length: usize = 0;
var function_id: u32 = 0;
var trace_buffer: [96]u8 = undefined;
var trace_length: usize = 0;
var combined: [192]u8 = undefined;

pub fn reset() void {
    length = 0;
    function_id = 0;
    trace_length = 0;
}

pub fn enterFunction(next_function_id: u32) void {
    function_id = next_function_id;
}

pub fn recordInstruction(error_name: []const u8, instruction_id: u32, command: u32) void {
    if (length != 0)
        return;
    const rendered = std.fmt.bufPrint(
        &buffer,
        "{s} at function {d}, instruction {d}, command {d}",
        .{ error_name, function_id, instruction_id, command },
    ) catch return;
    length = rendered.len;
}

pub fn recordBlock(error_name: []const u8, block_id: u32) void {
    if (length != 0)
        return;
    const rendered = std.fmt.bufPrint(
        &buffer,
        "{s} at function {d}, block {d}",
        .{ error_name, function_id, block_id },
    ) catch return;
    length = rendered.len;
}

pub fn recordPhase(error_name: []const u8, phase: []const u8) void {
    if (length != 0)
        return;
    const rendered = std.fmt.bufPrint(
        &buffer,
        "{s} at function {d} during {s}",
        .{ error_name, function_id, phase },
    ) catch return;
    length = rendered.len;
}

/// A static require names a module that is neither in the package nor a host module.
pub fn recordModuleNotInPackage(path: []const u8) void {
    if (length != 0)
        return;
    const prefix = "ModuleNotInPackage: require(\"";
    const suffix = "\"): module not in package";
    const ellipsis = "...";
    // A long module name is shortened so the message still fits and still names the module.
    const room = buffer.len - prefix.len - suffix.len - ellipsis.len;
    const shown = if (path.len > room) path[0..room] else path;
    const marker = if (path.len > room) ellipsis else "";
    const rendered = std.fmt.bufPrint(&buffer, "{s}{s}{s}{s}", .{ prefix, shown, marker, suffix }) catch return;
    length = rendered.len;
}

pub fn message() []const u8 {
    return buffer[0..length];
}

pub fn trace(phase: []const u8) void {
    const rendered = std.fmt.bufPrint(&trace_buffer, "fn {d} {s}", .{ function_id, phase }) catch return;
    trace_length = rendered.len;
}

pub fn published(error_name: []const u8) []const u8 {
    const base: []const u8 = if (length != 0) buffer[0..length] else error_name;
    if (trace_length == 0)
        return base;
    return std.fmt.bufPrint(&combined, "{s} | {s}", .{ base, trace_buffer[0..trace_length] }) catch base;
}
