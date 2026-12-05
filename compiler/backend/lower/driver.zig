const std = @import("std");
const snapshot_v1 = @import("frontend_snapshot_v1");
const static_package_v1 = @import("luauc_backend_static_package_v1");
const wasm = @import("luauc_wasm_object");
const model = @import("luauc_backend_model");
const FunctionPlan = @import("luauc_backend_plan").FunctionPlan;
const continuation_plan = @import("luauc_backend_continuation_plan");
const abi = @import("luauc_backend_runtime_abi");
const backend_context = @import("luauc_backend_context");
const Context = backend_context.Context;
const continuations = @import("luauc_backend_continuations");
const runtime_imports = @import("luauc_backend_imports");
const diagnostics = @import("luauc_backend_diagnostics");
const admission = @import("luauc_backend_admission");

const StringKeyPool = model.StringKeyPool;
const Error = model.Error;
const ValueSlot = model.ValueSlot;
const generated_symbol = abi.generated_symbol;
const generated_protos_symbol = abi.generated_protos_symbol;
const generated_modules_symbol = abi.generated_modules_symbol;
const generated_program_symbol = abi.generated_program_symbol;
const generated_string_keys_symbol = abi.generated_string_keys_symbol;
const aot_abi_version = abi.aot_abi_version;
const aot_proto_size = abi.aot_proto_size;
const aot_coverage_site_size = abi.aot_coverage_site_size;
const aot_constant_size = abi.aot_constant_size;
const aot_constant_item_size = abi.aot_constant_item_size;
const aot_module_size = abi.aot_module_size;
const aot_program_size = abi.aot_program_size;
const aot_proto_root_flag = abi.aot_proto_root_flag;
const aot_layout_sha256 = abi.aot_layout_sha256;
const status_internal_error = abi.status_internal_error;
const max_lowered_locals = abi.max_lowered_locals;

pub const br_table_page_size: u32 = 256;
// Nested dispatch blocks. The high br_table already holds every label past the first page.
// The frontend allows 32768 blocks, and call continuations add dispatch arms past that.
pub const br_table_case_limit: u32 = 65536;
// Wasm function body cap. A uniform numeric run lowers as a counted loop.
// This bound only applies when a long fallback stays unrolled.
pub const function_body_limit: usize = 8 * 1024 * 1024;
pub const i32_ge_u: u8 = 0x4f;

pub const DispatchMode = enum { flat, paged };

pub fn dispatchMode(case_count: u32, block_plus_cont: u32) Error!DispatchMode {
    if (case_count > br_table_case_limit) {
        diagnostics.recordMessage("ResourceLimit", "this function has {d} basic blocks and resume points and the limit is {d}. Split the function into smaller functions", .{ case_count, br_table_case_limit });
        return Error.ResourceLimit;
    }
    return if (block_plus_cont > br_table_page_size) .paged else .flat;
}

pub fn checkFunctionBodyLimit(len: usize) Error!void {
    if (len > function_body_limit) {
        diagnostics.recordMessage("ResourceLimit", "this function compiles to {d} bytes of WebAssembly and the limit is {d} bytes. Split the function into smaller functions", .{ len, function_body_limit });
        return Error.ResourceLimit;
    }
}

fn markUniformNumericRuns(
    snapshot: snapshot_v1.Snapshot,
    function: snapshot_v1.IrFunction,
    proto: snapshot_v1.Proto,
    plan: *FunctionPlan,
    folded: []bool,
    anchor: []bool,
) Error!void {
    var scan_id: u32 = 0;
    while (scan_id < function.instruction_count) {
        const owner = plan.instructionBlock(scan_id) orelse {
            scan_id += 1;
            continue;
        };
        const owner_block = try snapshot.irBlock(function, owner);
        if (owner_block.isEmpty() or scan_id < owner_block.start or scan_id > owner_block.finish or
            plan.clusterAt(scan_id) != null)
        {
            scan_id += 1;
            continue;
        }
        const scan_instruction = try snapshot.irInstruction(function, scan_id);
        switch (scan_instruction.command) {
            .load_double, .add_num, .sub_num, .mul_num, .div_num => {},
            else => {
                scan_id += 1;
                continue;
            },
        }
        const scan_end = std.math.add(u32, owner_block.finish, 1) catch return Error.ResourceLimit;
        const found = try admission.uniformNumericRun(
            snapshot,
            function,
            proto,
            plan.instruction_use_counts,
            scan_id,
            scan_end,
        );
        if (found == null) {
            scan_id += 1;
            continue;
        }
        const run = found.?;
        var blocked = false;
        var covered = run.start;
        while (covered <= run.finish) : (covered += 1) {
            if (plan.clusterAt(covered) != null) {
                blocked = true;
                break;
            }
        }
        if (blocked) {
            scan_id += 1;
            continue;
        }
        covered = run.start;
        while (covered <= run.finish) : (covered += 1) {
            if (covered != run.accumulator)
                folded[covered] = true;
        }
        if (run.accumulator < anchor.len)
            anchor[run.accumulator] = true;
        scan_id = run.finish + 1;
    }
}

pub fn emitPagedBrTable(
    allocator: std.mem.Allocator,
    body: *wasm.Body,
    dispatch_local: u32,
    labels: []const u32,
    nest: u32,
) Error!void {
    var paged = try allocator.alloc(u32, labels.len);
    defer allocator.free(paged);
    for (labels, 0..) |label, index|
        paged[index] = label + 1;
    const paged_default = nest;
    try body.i32Const(allocator, @intCast(br_table_page_size));
    try body.opcode(allocator, i32_ge_u);
    try body.ifVoid(allocator);
    try body.localGet(allocator, dispatch_local);
    try body.i32Const(allocator, @intCast(br_table_page_size));
    try body.opcode(allocator, 0x6b); // i32.sub
    try body.brTable(allocator, paged[br_table_page_size..], paged_default);
    try body.else_(allocator);
    try body.localGet(allocator, dispatch_local);
    try body.brTable(allocator, paged[0..@min(labels.len, br_table_page_size)], paged_default);
    try body.end(allocator);
}

const use_cross: u8 = 2;
const use_escaped: u8 = 4;

// A command that neither writes a VM register nor calls the runtime.
// Anything else can change a register, so a resident load keeps its wasm local.
fn commandMayWriteRegisters(command: snapshot_v1.IrCommand) bool {
    return switch (command) {
        .nop, .substitute, .mark_used, .mark_dead => false,
        .load_tag, .load_pointer, .load_double, .load_int, .load_int64, .load_float, .load_tvalue, .load_env => false,
        .add_int, .sub_int, .sexti8_int, .sexti16_int => false,
        .add_int64, .sub_int64, .mul_int64, .div_int64, .idiv_int64, .udiv_int64, .rem_int64, .urem_int64, .mod_int64 => false,
        .add_num, .sub_num, .mul_num, .div_num, .idiv_num, .mod_num, .muladd_num, .min_num, .max_num, .unm_num => false,
        .floor_num, .ceil_num, .round_num, .sqrt_num, .abs_num, .sign_num => false,
        .add_float, .sub_float, .mul_float, .div_float, .min_float, .max_float, .unm_float => false,
        .floor_float, .ceil_float, .sqrt_float, .abs_float, .sign_float => false,
        .select_num, .select_int64, .select_vec, .select_if_truthy => false,
        .add_vec, .sub_vec, .mul_vec, .div_vec, .idiv_vec, .muladd_vec, .unm_vec, .min_vec, .max_vec => false,
        .floor_vec, .ceil_vec, .abs_vec, .dot_vec, .extract_vec => false,
        .cmp_int, .cmp_int64, .cmp_tag, .cmp_split_tvalue => false,
        .int_to_num, .int64_to_num, .uint_to_num, .uint_to_float, .num_to_int, .num_to_int64, .num_to_uint => false,
        .float_to_num, .num_to_float, .float_to_vec, .tag_vector, .truncate_uint => false,
        .bitand_int64, .bitxor_int64, .bitor_int64, .bitnot_int64, .bitlshift_int64, .bitrshift_int64 => false,
        .bitarshift_int64, .bitlrotate_int64, .bitrrotate_int64, .bitcountlz_int64, .bitcountrz_int64, .byteswap_int64 => false,
        .bitand_uint, .bitxor_uint, .bitor_uint, .bitnot_uint, .bitlshift_uint, .bitrshift_uint => false,
        .bitarshift_uint, .bitlrotate_uint, .bitrrotate_uint, .bitcountlz_uint, .bitcountrz_uint, .byteswap_uint => false,
        .check_tag, .check_cmp_num, .check_cmp_int, .check_cmp_int64 => false,
        else => true,
    };
}

fn clusterDropsSlots(kind: FunctionPlan.ClusterKind) bool {
    return switch (kind) {
        .constant_truthy, .inline_const_table_get, .inline_array_get, .semantic_table_reload => true,
        .inline_generic_table_set, .literal_field_set, .constant_load, .dup_table => true,
        .table_insert_append, .plain_len, .concat, .table_alloc => true,
        .userdata_alloc, .integer_create, .linearized_pow, .type_name => false,
    };
}

fn residentRegisterOperand(
    snapshot: snapshot_v1.Snapshot,
    function: snapshot_v1.IrFunction,
    instruction_id: u32,
) Error!?u32 {
    const instruction = try snapshot.irInstruction(function, instruction_id);
    // A numeric-run anchor keeps its f64 local. The loop writes that local, and
    // a later reader expects the computed value rather than the first register load.
    switch (instruction.command) {
        .load_tag, .load_int, .load_int64, .load_double, .load_pointer, .load_tvalue => {
            if (instruction.operand_count != 1)
                return null;
        },
        .load_float => {
            if (instruction.operand_count != 2)
                return null;
        },
        else => return null,
    }
    const source = try snapshot.irOperand(instruction, 0);
    if (source.kind != .vm_reg)
        return null;
    return source.value;
}

const LocalPools = struct {
    allocator: std.mem.Allocator,
    locals: *std.ArrayList(wasm.Local),
    next_local: u32 = 16,
    types: std.ArrayList(wasm.ValueType) = .empty,
    release_next: std.ArrayList(u32) = .empty,
    i32s: std.ArrayList(u32) = .empty,
    i64s: std.ArrayList(u32) = .empty,
    f32s: std.ArrayList(u32) = .empty,
    f64s: std.ArrayList(u32) = .empty,

    fn deinit(self: *LocalPools) void {
        self.types.deinit(self.allocator);
        self.release_next.deinit(self.allocator);
        self.i32s.deinit(self.allocator);
        self.i64s.deinit(self.allocator);
        self.f32s.deinit(self.allocator);
        self.f64s.deinit(self.allocator);
    }

    fn pool(self: *LocalPools, value_type: wasm.ValueType) *std.ArrayList(u32) {
        return switch (value_type) {
            .i32 => &self.i32s,
            .i64 => &self.i64s,
            .f32 => &self.f32s,
            .f64 => &self.f64s,
        };
    }

    fn take(self: *LocalPools, value_type: wasm.ValueType) Error!u32 {
        const free = self.pool(value_type);
        if (free.items.len != 0) {
            const index = free.items[free.items.len - 1];
            free.items.len -= 1;
            return index;
        }
        if (self.next_local >= max_lowered_locals) {
            diagnostics.recordMessage("ResourceLimit", "this function needs more than {d} WebAssembly locals. Split the function into smaller functions", .{max_lowered_locals});
            return Error.ResourceLimit;
        }
        const index = self.next_local;
        self.next_local += 1;
        try self.locals.append(self.allocator, .{ .count = 1, .value_type = value_type });
        while (self.types.items.len <= index)
            try self.types.append(self.allocator, value_type);
        self.types.items[index] = value_type;
        return index;
    }

    fn recycle(self: *LocalPools, index: u32) Error!void {
        if (index >= self.types.items.len)
            return Error.ResourceLimit;
        try self.pool(self.types.items[index]).append(self.allocator, index);
    }

    fn schedule(self: *LocalPools, release_head: []u32, index: u32, at: u32) Error!void {
        if (at >= release_head.len)
            return;
        while (self.release_next.items.len <= index)
            try self.release_next.append(self.allocator, snapshot_v1.no_id);
        self.release_next.items[index] = release_head[at];
        release_head[at] = index;
    }

    fn freeReleased(self: *LocalPools, release_head: []u32, instruction_id: u32) Error!void {
        var index = release_head[instruction_id];
        release_head[instruction_id] = snapshot_v1.no_id;
        while (index != snapshot_v1.no_id) {
            const next = if (index < self.release_next.items.len)
                self.release_next.items[index]
            else
                snapshot_v1.no_id;
            if (index < self.release_next.items.len)
                self.release_next.items[index] = snapshot_v1.no_id;
            try self.recycle(index);
            index = next;
        }
    }
};

fn numberValueLocals(
    allocator: std.mem.Allocator,
    snapshot: snapshot_v1.Snapshot,
    function: snapshot_v1.IrFunction,
    plan: *const FunctionPlan,
    slots: []ValueSlot,
    builtin_number_sources: []const u32,
    numeric_anchor: []const bool,
    locals: *std.ArrayList(wasm.Local),
) Error!void {
    const count = function.instruction_count;
    const first_use = try allocator.alloc(u32, count);
    defer allocator.free(first_use);
    @memset(first_use, snapshot_v1.no_id);
    const last_use = try allocator.alloc(u32, count);
    defer allocator.free(last_use);
    @memset(last_use, snapshot_v1.no_id);
    const use_flags = try allocator.alloc(u8, count);
    defer allocator.free(use_flags);
    @memset(use_flags, 0);
    const seen_uses = try allocator.alloc(u32, count);
    defer allocator.free(seen_uses);
    @memset(seen_uses, 0);

    const prior_clobber = try allocator.alloc(u32, count);
    defer allocator.free(prior_clobber);
    var clobber_end: u32 = 0;
    var user_id: u32 = 0;
    while (user_id < count) : (user_id += 1) {
        const instruction = try snapshot.irInstruction(function, user_id);
        prior_clobber[user_id] = clobber_end;
        if (commandMayWriteRegisters(instruction.command) or
            builtin_number_sources[user_id] != std.math.maxInt(u32))
            clobber_end = user_id + 1;
        var operand_index: u32 = 0;
        while (operand_index < instruction.operand_count) : (operand_index += 1) {
            const operand = try snapshot.irOperand(instruction, operand_index);
            if (operand.kind != .instruction or operand.value >= count)
                continue;
            const source = operand.value;
            if (first_use[source] == snapshot_v1.no_id)
                first_use[source] = user_id;
            seen_uses[source] += 1;
            last_use[source] = user_id;
            const source_block = plan.instructionBlock(source);
            const user_block = plan.instructionBlock(user_id);
            if (source_block == null or user_block == null or source_block.? != user_block.?)
                use_flags[source] |= use_cross;
            if (plan.clusterAt(source)) |cluster| {
                if (user_id < cluster.start or user_id > cluster.finish)
                    use_flags[source] |= use_escaped;
            }
        }
    }

    var instruction_id: u32 = 0;
    while (instruction_id < count) : (instruction_id += 1) {
        const cluster = plan.clusterAt(instruction_id) orelse continue;
        if (!clusterDropsSlots(cluster.kind) or (use_flags[instruction_id] & use_escaped) != 0)
            continue;
        slots[instruction_id].shape = .none;
        slots[instruction_id].resident = snapshot_v1.no_id;
    }

    instruction_id = 0;
    while (instruction_id < count) : (instruction_id += 1) {
        if (slots[instruction_id].shape == .none)
            continue;
        if (instruction_id < numeric_anchor.len and numeric_anchor[instruction_id])
            continue;
        const planned_uses = plan.instructionUses(instruction_id) orelse 0;
        const only_user = first_use[instruction_id];
        if (planned_uses == 0 or seen_uses[instruction_id] != planned_uses or
            only_user == snapshot_v1.no_id or only_user <= instruction_id)
            continue;
        if ((use_flags[instruction_id] & use_cross) != 0)
            continue;
        const block = plan.instructionBlock(instruction_id) orelse continue;
        if ((plan.instructionBlock(last_use[instruction_id]) orelse continue) != block)
            continue;
        if (plan.closureContaining(instruction_id) != null)
            continue;
        if (instruction_id < builtin_number_sources.len and
            builtin_number_sources[instruction_id] != std.math.maxInt(u32))
            continue;
        const register = (try residentRegisterOperand(snapshot, function, instruction_id)) orelse continue;
        // Every use sits in this block before the first register write or runtime call.
        if (prior_clobber[last_use[instruction_id]] > instruction_id + 1)
            continue;
        slots[instruction_id].shape = .none;
        slots[instruction_id].resident = register;
        slots[instruction_id].first = snapshot_v1.no_id;
        slots[instruction_id].second = snapshot_v1.no_id;
    }

    // Parameters are 0 and 1. Base through the call scratch occupy 2..15.
    // Instruction results start at 16, and same-block ranges reuse one local.
    try locals.append(allocator, .{ .count = 5, .value_type = .i32 });
    try locals.append(allocator, .{ .count = 9, .value_type = .i32 });
    var pools = LocalPools{ .allocator = allocator, .locals = locals };
    defer pools.deinit();
    const release_head = try allocator.alloc(u32, count + 1);
    defer allocator.free(release_head);
    @memset(release_head, snapshot_v1.no_id);

    instruction_id = 0;
    while (instruction_id < count) : (instruction_id += 1) {
        try pools.freeReleased(release_head, instruction_id);
        const shape = slots[instruction_id].shape;
        if (shape == .none)
            continue;
        const value_type: wasm.ValueType = switch (shape) {
            .none => unreachable,
            .i32, .pointer => .i32,
            .i64, .tvalue => .i64,
            .f32 => .f32,
            .f64 => .f64,
        };
        const parts: u32 = if (shape == .tvalue) 2 else 1;
        const first = try pools.take(value_type);
        const second = if (parts == 2) try pools.take(value_type) else snapshot_v1.no_id;
        slots[instruction_id].first = first;
        slots[instruction_id].second = second;

        const flags = use_flags[instruction_id];
        const block = plan.instructionBlock(instruction_id);
        const last = last_use[instruction_id];
        const backward = first_use[instruction_id] != snapshot_v1.no_id and first_use[instruction_id] < instruction_id;
        const same_block = last == snapshot_v1.no_id or
            (block != null and plan.instructionBlock(last) == block);
        const share = (flags & use_cross) == 0 and !backward and block != null and same_block;
        if (!share)
            continue;
        const end = if (last == snapshot_v1.no_id) instruction_id else last;
        const release_at = std.math.add(u32, end, 1) catch continue;
        if (release_at >= count)
            continue;
        try pools.schedule(release_head, first, release_at);
        if (parts == 2)
            try pools.schedule(release_head, second, release_at);
    }
}

/// The source line where an IR block starts, or 0 when it is unknown.
fn blockSourceLine(snapshot: snapshot_v1.Snapshot, function: snapshot_v1.IrFunction, block_id: u32) u32 {
    const block = snapshot.irBlock(function, block_id) catch return 0;
    if (block.isEmpty())
        return 0;
    return snapshot.instructionSourceLine(function, block.start);
}

/// Tells the diagnostics which function the backend is compiling: module, name and line.
fn enterDiagnosticFunction(snapshot: snapshot_v1.Snapshot, function_id: u32) void {
    const function = snapshot.irFunction(function_id) catch return diagnostics.enterFunction(function_id);
    const proto = snapshot.proto(function.proto_id) catch return diagnostics.enterFunction(function_id);
    diagnostics.enterNamedFunction(
        function_id,
        snapshot.protoSourceName(proto) catch null,
        snapshot.protoDebugName(proto) catch null,
        proto.line_defined,
    );
}

/// True when the dispatcher has an arm for this block.
fn blockHasArm(
    context: anytype,
    block_id: u32,
    block: snapshot_v1.IrBlock,
    straight_inlined: []const bool,
    forced_arms: []const bool,
) Error!bool {
    if (block_id < straight_inlined.len and straight_inlined[block_id])
        return false;
    const forced = block_id < forced_arms.len and forced_arms[block_id];
    const ordinary_fallback = block.kind == .fallback and try context.supportsOrdinaryCallFallback(block);
    const bypassed = !forced and !ordinary_fallback and try admission.isBypassedEmissionBlock(context, block_id, block);
    if (bypassed)
        return false;
    if (block.kind.isCompilable() and !block.isEmpty())
        return true;
    return block.kind == .fallback and try admission.supportsFallback(context, block);
}

fn appendRangeTargets(
    allocator: std.mem.Allocator,
    snapshot: snapshot_v1.Snapshot,
    function: snapshot_v1.IrFunction,
    start: u32,
    finish: u32,
    targets: *std.ArrayList(u32),
) Error!void {
    if (start > finish)
        return;
    var instruction_id = start;
    while (instruction_id <= finish) : (instruction_id += 1) {
        const instruction_value = try snapshot.irInstruction(function, instruction_id);
        var operand_id: u32 = 0;
        while (operand_id < instruction_value.operand_count) : (operand_id += 1) {
            const operand_value = try snapshot.irOperand(instruction_value, operand_id);
            if (operand_value.kind == .block)
                try targets.append(allocator, operand_value.value);
        }
    }
}

/// True when the block can be lowered as an arm of its own. Each value it reads is produced inside
/// the block, and it has nothing that needs a continuation of its own (calls and interrupts get
/// continuations only when planning sees them in an arm).
fn standaloneArmSafe(snapshot: snapshot_v1.Snapshot, function: snapshot_v1.IrFunction, block: snapshot_v1.IrBlock) Error!bool {
    if (block.isEmpty() or block.start > block.finish)
        return false;
    var instruction_id = block.start;
    while (instruction_id <= block.finish) : (instruction_id += 1) {
        const instruction_value = try snapshot.irInstruction(function, instruction_id);
        switch (instruction_value.command) {
            .call, .interrupt, .get_cached_import => return false,
            else => if (instruction_value.command == abi.ir_cmd_forgloop or
                instruction_value.command == abi.ir_cmd_forgloop_fallback)
                return false,
        }
        var operand_id: u32 = 0;
        while (operand_id < instruction_value.operand_count) : (operand_id += 1) {
            const operand_value = try snapshot.irOperand(instruction_value, operand_id);
            if (operand_value.kind == .instruction and
                (operand_value.value < block.start or operand_value.value >= instruction_id))
                return false;
        }
    }
    return true;
}

/// A continuation arm resumes a block in the middle. It emits the rest of the block with the
/// ordinary range emitter, so each branch target leaves through the dispatcher. Straight-line
/// planning drops the arm of a block that is copied into its only predecessor (a direct loop
/// body), and a specialized block owns its fallback. The resumed suffix still dispatches to
/// those blocks, so give each block that a continuation arm can reach an arm of its own.
fn keepContinuationTargets(
    allocator: std.mem.Allocator,
    context: anytype,
    snapshot: snapshot_v1.Snapshot,
    function: snapshot_v1.IrFunction,
    call_continuations: []const model.CallContinuation,
    straight_inlined: []bool,
    forced_arms: []bool,
) Error!void {
    var pending: std.ArrayList(u32) = .empty;
    defer pending.deinit(allocator);
    for (call_continuations) |continuation| {
        switch (continuation.action) {
            .call_suffix => |suffix| try appendRangeTargets(allocator, snapshot, function, suffix.suffix_start, suffix.block_finish, &pending),
            .interrupt_suffix => |suffix| try appendRangeTargets(allocator, snapshot, function, suffix.interrupt_id, suffix.block_finish, &pending),
            .static_require_interrupt => |suffix| try appendRangeTargets(allocator, snapshot, function, suffix.suffix_start, suffix.block_finish, &pending),
            .generic_iteration => |pattern| {
                try pending.append(allocator, pattern.repeat_target);
                try pending.append(allocator, pattern.exit_target);
            },
            .interrupt_block_retry => |retry| try pending.append(allocator, retry.block_id),
        }
    }
    const visited = try allocator.alloc(bool, function.block_count);
    defer allocator.free(visited);
    @memset(visited, false);
    while (pending.pop()) |target| {
        if (target >= function.block_count or visited[target])
            continue;
        visited[target] = true;
        const block = try snapshot.irBlock(function, target);
        if (block.isEmpty() or try blockHasArm(context, target, block, straight_inlined, forced_arms))
            continue;
        // A block that reads values from its owner or needs its own continuation cannot stand alone.
        if (!try standaloneArmSafe(snapshot, function, block))
            continue;
        if (straight_inlined[target]) {
            // Its code stays copied in the predecessor. The extra arm serves the continuation.
            straight_inlined[target] = false;
        } else if (block.kind == .fallback or block.kind.isCompilable()) {
            // A bypassed block is folded into the arm that owns it, for example a fallback or
            // a string comparison. The extra arm serves the continuation.
            forced_arms[target] = true;
        } else {
            continue;
        }
        if (!try blockHasArm(context, target, block, straight_inlined, forced_arms)) {
            forced_arms[target] = false;
            continue;
        }
        // The new arm leaves through the dispatcher too.
        try appendRangeTargets(allocator, snapshot, function, block.start, block.finish, &pending);
    }
}

fn lowerFunction(
    allocator: std.mem.Allocator,
    snapshot: snapshot_v1.Snapshot,
    function_id: u32,
    object: *wasm.Object,
    imports: runtime_imports.RuntimeImports,
    symbol_name: []const u8,
    static_package: ?static_package_v1.Package,
    host_modules: []const []const u8,
    function_id_base: u32,
    proto_id_by_bytecode_id: []const u32,
    string_keys: *StringKeyPool,
    reserved: ?wasm.FunctionRef,
    siblings: []const wasm.FunctionRef,
    sibling_trampoline: ?wasm.FunctionRef,
    fast_lua_call: ?wasm.FunctionRef,
    interrupt_helper: ?wasm.FunctionRef,
    prepare_helper: ?wasm.FunctionRef,
    exchange_helper: ?wasm.FunctionRef,
    line_helper: ?wasm.FunctionRef,
    call_preface: [backend_context.call_preface_count]?wasm.FunctionRef,
    capture_run: [backend_context.max_uniform_capture_run + 1]?wasm.FunctionRef,
    move_reg: ?wasm.FunctionRef,
    scalar_publish: backend_context.ScalarPublish,
    constant_array_helper: ?wasm.FunctionRef,
) Error!wasm.FunctionRef {
    enterDiagnosticFunction(snapshot, function_id);
    diagnostics.trace("lower");
    const function = try snapshot.irFunction(function_id);
    const proto = try snapshot.proto(function.proto_id);
    if (function.variadic != proto.is_vararg)
        return Error.UnsupportedVariadicFunction;

    const entry_block = try snapshot.irBlock(function, function.entry_block);
    if (!entry_block.kind.isCompilable() or entry_block.isEmpty()) {
        var detail: [64]u8 = undefined;
        const phase = std.fmt.bufPrint(&detail, "{s} entry {d}{s}", .{
            @tagName(entry_block.kind),
            function.entry_block,
            if (entry_block.isEmpty()) " empty" else "",
        }) catch "entry";
        diagnostics.recordPhase(@errorName(Error.UnsupportedControlFlow), phase);
        return Error.UnsupportedControlFlow;
    }

    var plan = FunctionPlan.init(allocator, snapshot, function, static_package != null, static_package, host_modules) catch |err| {
        diagnostics.recordPhase(@errorName(err), "function planning");
        return err;
    };
    defer plan.deinit();

    const slots = try allocator.alloc(ValueSlot, function.instruction_count);
    defer allocator.free(slots);
    @memset(slots, .{});
    const instruction_produced = try allocator.alloc(bool, function.instruction_count);
    defer allocator.free(instruction_produced);
    @memset(instruction_produced, false);
    const builtin_number_sources = try allocator.alloc(u32, function.instruction_count);
    defer allocator.free(builtin_number_sources);
    @memset(builtin_number_sources, std.math.maxInt(u32));
    const coverage_site_ids = try allocator.alloc(u32, function.instruction_count);
    defer allocator.free(coverage_site_ids);
    @memset(coverage_site_ids, snapshot_v1.no_id);
    var coverage_site_count: u32 = 0;
    var coverage_instruction_id: u32 = 0;
    while (coverage_instruction_id < function.instruction_count) : (coverage_instruction_id += 1) {
        const instruction_value = try snapshot.irInstruction(function, coverage_instruction_id);
        if (instruction_value.command == .coverage) {
            coverage_site_ids[coverage_instruction_id] = coverage_site_count;
            coverage_site_count = std.math.add(u32, coverage_site_count, 1) catch return Error.ResourceLimit;
        }
    }

    const numeric_folded = try allocator.alloc(bool, function.instruction_count);
    defer allocator.free(numeric_folded);
    @memset(numeric_folded, false);
    const numeric_anchor = try allocator.alloc(bool, function.instruction_count);
    defer allocator.free(numeric_anchor);
    @memset(numeric_anchor, false);
    try markUniformNumericRuns(snapshot, function, proto, &plan, numeric_folded, numeric_anchor);

    var instruction_id: u32 = 0;
    while (instruction_id < function.instruction_count) : (instruction_id += 1) {
        const instruction_value = try snapshot.irInstruction(function, instruction_id);
        var shape = continuations.resultShape(instruction_value.command);
        if (numeric_folded[instruction_id])
            shape = .none;
        slots[instruction_id].shape = shape;
    }
    // Call scratch stays at 7..15. Instruction locals are numbered after planning.
    const call_func_local: u32 = 7;

    var body: wasm.Body = .{};
    defer body.deinit(allocator);
    var context = Context{
        .allocator = allocator,
        .snapshot = snapshot,
        .proto = proto,
        .function = function,
        .plan = &plan,
        .slots = slots,
        .instruction_produced = instruction_produced,
        .builtin_number_sources = builtin_number_sources,
        .coverage_site_ids = coverage_site_ids,
        .body = &body,
        .return_ = imports.return_,
        .interrupt = imports.interrupt,
        .coverage_hit = imports.coverage_hit,
        .do_arith = imports.do_arith,
        .compare_any = imports.compare_any,
        .dupclosure = imports.dupclosure,
        .dupclosure_capture = imports.dupclosure_capture,
        .newclosure_empty = imports.newclosure_empty,
        .newclosure_capture = imports.newclosure_capture,
        .get_upvalue = imports.get_upvalue,
        .set_upvalue = imports.set_upvalue,
        .close_upvalues = imports.close_upvalues,
        .prepare_compiled_call = imports.prepare_compiled_call,
        .finish_compiled_call = imports.finish_compiled_call,
        .generated_type = imports.generated_type,
        .self_function = if (reserved) |ref| ref else try object.pendingFunctionRef(imports.generated_type),
        .sibling_functions = siblings,
        .sibling_trampoline = sibling_trampoline,
        .fast_lua_call = fast_lua_call,
        .interrupt_helper = interrupt_helper,
        .constant_array_helper = constant_array_helper,
        .exchange_helper = exchange_helper,
        .line_helper = line_helper,
        .prepare_helper = prepare_helper,
        .call_preface = call_preface,
        .capture_run = capture_run,
        .move_reg = move_reg,
        .scalar_publish = scalar_publish,
        .planned_function_id = std.math.add(u32, function_id_base, function_id) catch return Error.ResourceLimit,
        .exchange_continuation = imports.exchange_continuation,
        .set_location = imports.set_location,
        .new_table = imports.new_table,
        .new_table_deferred = imports.new_table_deferred,
        .check_gc = imports.check_gc,
        .new_userdata = imports.new_userdata,
        .check_userdata_tag = imports.check_userdata_tag,
        .barrier_object = imports.barrier_object,
        .barrier_table_back = imports.barrier_table_back,
        .set_userdata_metatable = imports.set_userdata_metatable,
        .table_store = imports.table_store,
        .barrier_table_forward = imports.barrier_table_forward,
        .hash_node_addr = imports.hash_node_addr,
        .slot_node_addr = imports.slot_node_addr,
        .node_slot_match = imports.node_slot_match,
        .try_get_tm = imports.try_get_tm,
        .check_node_no_next = imports.check_node_no_next,
        .check_node_value = imports.check_node_value,
        .closure_matches_proto_id = imports.closure_matches_proto_id,
        .check_readonly = imports.check_readonly,
        .load_constant = imports.load_constant,
        .dup_table = imports.dup_table,
        .table_insert_append = imports.table_insert_append,
        .namecall_plain = imports.namecall_plain,
        .set_list = imports.set_list,
        .array_set = imports.array_set,
        .array_get = imports.array_get,
        .table_len = imports.table_len,
        .concat = imports.concat,
        .slice_string = imports.slice_string,
        .sub_string = imports.sub_string,
        .find_string = imports.find_string,
        .match_string = imports.match_string,
        .do_len = imports.do_len,
        .forg_prep = imports.forg_prep,
        .forg_loop = imports.forg_loop,
        .forg_loop_call = imports.forg_loop_call,
        .forg_loop_finish = imports.forg_loop_finish,
        .forgprep_xnext_fallback = imports.forgprep_xnext_fallback,
        .table_set_string = imports.table_set_string,
        .table_get_string = imports.table_get_string,
        .table_set = imports.table_set,
        .table_get = imports.table_get,
        .table_set_number = imports.table_set_number,
        .table_get_number = imports.table_get_number,
        .table_array_set = imports.table_array_set,
        .table_array_get = imports.table_array_get,
        .get_global = imports.get_global,
        .get_global_constant = imports.get_global_constant,
        .set_global = imports.set_global,
        .check_safe_env = imports.check_safe_env,
        .fastcall = imports.fastcall,
        .type_name = imports.type_name,
        .builtin_type_error = imports.builtin_type_error,
        .builtin_number = imports.builtin_number,
        .forn_prepare = imports.forn_prepare,
        .buffer_bounds_error = imports.buffer_bounds_error,
        .libm = imports.libm,
        .prep_varargs = imports.prep_varargs,
        .get_varargs_fixed = imports.get_varargs_fixed,
        .get_varargs_multret = imports.get_varargs_multret,
        .require_static = imports.require_static,
        .host_module_missing = imports.host_module_missing,
        .static_package = static_package,
        .host_modules = host_modules,
        .function_id_base = function_id_base,
        .proto_id_by_bytecode_id = proto_id_by_bytecode_id,
        .base_local = 2,
        .dispatch_local = 3,
        .loop_branch_depth = 1,
        .status_local = 4,
        .continuation_local = 5,
        .table_index_local = 6,
        .call_func_local = call_func_local,
        .call_closure_local = call_func_local + 1,
        .call_proto_local = call_func_local + 2,
        .call_meta_local = call_func_local + 3,
        .call_aux_local = call_func_local + 4,
        .call_cached_closure_local = call_func_local + 5,
        .constant_array_local = call_func_local + 6,
        .live_continuation_local = call_func_local + 7,
        .last_line_local = call_func_local + 8,
        .call_continuations = &.{},
        .continuation_indices = &.{},
        .string_keys = string_keys,
    };
    plan.indexClusters(context) catch |err| {
        diagnostics.recordPhase(@errorName(err), "cluster index");
        return err;
    };
    {
        var folded_id: u32 = 0;
        while (folded_id < numeric_folded.len) : (folded_id += 1) {
            if (numeric_folded[folded_id] and plan.clusterAt(folded_id) != null) {
                diagnostics.trace("num cluster");
                return Error.UnsupportedControlFlow;
            }
        }
    }
    plan.indexBlocks(context) catch |err| {
        diagnostics.recordPhase(@errorName(err), "block index");
        return err;
    };
    continuation_plan.planContinuations(allocator, snapshot, function, proto, &plan) catch |err| {
        diagnostics.recordPhase(@errorName(err), "continuation plan");
        return err;
    };
    context.classifyBuiltinNumberLoads() catch |err| {
        diagnostics.recordPhase(@errorName(err), "value classification");
        return err;
    };
    const call_continuations = continuations.collectCallContinuations(allocator, context) catch |err| {
        diagnostics.recordPhase(@errorName(err), "continuation planning");
        return err;
    };
    defer allocator.free(call_continuations);
    context.call_continuations = call_continuations;
    const continuation_indices = try allocator.alloc(u32, function.instruction_count);
    defer allocator.free(continuation_indices);
    @memset(continuation_indices, snapshot_v1.no_id);
    for (call_continuations, 0..) |continuation, index| {
        if (continuation.instruction_id >= continuation_indices.len or
            continuation_indices[continuation.instruction_id] != snapshot_v1.no_id)
        {
            diagnostics.recordPhase(@errorName(Error.UnsupportedControlFlow), "continuation index");
            return Error.UnsupportedControlFlow;
        }
        continuation_indices[continuation.instruction_id] = std.math.cast(u32, index) orelse
            return Error.ResourceLimit;
    }
    context.continuation_indices = continuation_indices;
    if (call_continuations.len == 0 and context.exchange_continuation != null)
        context.exchange_continuation = null;
    if (call_continuations.len != 0 and context.exchange_continuation == null)
        return Error.UnsupportedCommand;

    var block_id: u32 = 0;
    while (block_id < function.block_count) : (block_id += 1) {
        const block = try snapshot.irBlock(function, block_id);
        const arithmetic_fallback = if (block.kind == .fallback)
            admission.supportsArithmeticFallback(context, block) catch |err| {
                diagnostics.recordBlock(@errorName(err), block_id, blockSourceLine(snapshot, function, block_id));
                return err;
            }
        else
            false;
        if (arithmetic_fallback) {
            if (context.do_arith == null)
                return Error.UnsupportedCommand;
        } else if (block.kind == .fallback) {
            const comparison_fallback = context.supportsComparisonFallback(block) catch |err| {
                diagnostics.recordBlock(@errorName(err), block_id, blockSourceLine(snapshot, function, block_id));
                return err;
            };
            const materialized_fallback = if (!comparison_fallback)
                context.supportsMaterializedComparisonFallback(block) catch |err| {
                    diagnostics.recordBlock(@errorName(err), block_id, blockSourceLine(snapshot, function, block_id));
                    return err;
                }
            else
                false;
            if ((comparison_fallback or materialized_fallback) and context.compare_any == null)
                return Error.UnsupportedCommand;
        }
    }

    var locals: std.ArrayList(wasm.Local) = .empty;
    defer locals.deinit(allocator);
    numberValueLocals(
        allocator,
        snapshot,
        function,
        &plan,
        slots,
        builtin_number_sources,
        numeric_anchor,
        &locals,
    ) catch |err| {
        diagnostics.recordPhase(@errorName(err), "value locals");
        return err;
    };
    body.deinit(allocator);
    body = try wasm.Body.init(allocator, locals.items);

    try context.emitReloadBase();
    try context.emitCacheConstantArray();
    try context.noteElidedStringSubs();
    if (call_continuations.len == 0) {
        try body.i32Const(allocator, @intCast(function.entry_block));
        try body.localSet(allocator, context.dispatch_local);
    } else {
        try context.emitExchangeContinuation(0);
        try body.localTee(allocator, context.continuation_local);
        try body.i32Eqz(allocator);
        try body.ifVoid(allocator);
        try body.i32Const(allocator, @intCast(function.entry_block));
        try body.localSet(allocator, context.dispatch_local);
        try body.else_(allocator);
        try body.localGet(allocator, context.continuation_local);
        try body.i32Const(allocator, @intCast(function.block_count));
        try body.opcode(allocator, 0x6a); // i32.add
        try body.localSet(allocator, context.dispatch_local);
        try body.end(allocator);
    }
    // Outside the dispatcher loop, so loop-branch depths stay the same.
    // A fused preface leaves a non-zero status in status_local and branches here.
    const abort_epilogue = context.interrupt_helper != null;
    if (abort_epilogue)
        try body.block(allocator);
    try body.loop(allocator);

    const straight_inlined = try allocator.alloc(bool, function.block_count);
    defer allocator.free(straight_inlined);
    @memset(straight_inlined, false);
    context.planStraightLine(straight_inlined) catch |err| {
        diagnostics.recordPhase(@errorName(err), "straight line");
        return err;
    };
    // Forced arms belong to blocks that a continuation arm dispatches to (see keepContinuationTargets).
    const forced_arms = try allocator.alloc(bool, function.block_count);
    defer allocator.free(forced_arms);
    @memset(forced_arms, false);
    keepContinuationTargets(allocator, &context, snapshot, function, call_continuations, straight_inlined, forced_arms) catch |err| {
        diagnostics.recordPhase(@errorName(err), "continuation targets");
        return err;
    };
    context.straight_inlined = straight_inlined;

    const DispatchCase = union(enum) { block: u32, continuation: u32 };
    var cases: std.ArrayList(DispatchCase) = .empty;
    defer cases.deinit(allocator);
    var max_dispatch: u32 = 0;
    block_id = 0;
    while (block_id < function.block_count) : (block_id += 1) {
        const block = try snapshot.irBlock(function, block_id);
        const emit_block = blockHasArm(&context, block_id, block, straight_inlined, forced_arms) catch |err| {
            diagnostics.recordBlock(@errorName(err), block_id, blockSourceLine(snapshot, function, block_id));
            return err;
        };
        const straight_inlined_block = block_id < straight_inlined.len and straight_inlined[block_id];
        if (emit_block) {
            try cases.append(allocator, .{ .block = block_id });
            max_dispatch = @max(max_dispatch, block_id);
        } else if (straight_inlined_block) {
            // The arm is copied into its predecessor. Keep the id in range so a stale dispatch returns.
            max_dispatch = @max(max_dispatch, block_id);
        }
    }
    for (call_continuations, 0..) |continuation, index| {
        try cases.append(allocator, .{ .continuation = @intCast(index) });
        max_dispatch = @max(max_dispatch, continuation.dispatch_id);
    }

    const table_len = std.math.add(u32, max_dispatch, 1) catch return Error.ResourceLimit;
    const case_count: u32 = @intCast(cases.items.len);
    const block_plus_cont = std.math.add(u32, function.block_count, @intCast(call_continuations.len)) catch
        return Error.ResourceLimit;
    const mode = dispatchMode(case_count, block_plus_cont) catch |err| {
        diagnostics.recordPhase(@errorName(err), "dispatch");
        return err;
    };
    const nest = case_count + 1;
    var opened: u32 = 0;
    while (opened < nest) : (opened += 1)
        try body.block(allocator);

    var labels = try allocator.alloc(u32, table_len);
    defer allocator.free(labels);
    @memset(labels, nest - 1);
    for (cases.items, 0..) |case, index| {
        const dispatch_id = switch (case) {
            .block => |id| id,
            .continuation => |id| call_continuations[id].dispatch_id,
        };
        labels[dispatch_id] = @intCast(index);
    }

    try body.localGet(allocator, context.dispatch_local);
    if (mode == .paged) {
        // Page if is an extra depth inside the innermost case, so br_table labels are +1.
        try emitPagedBrTable(allocator, &body, context.dispatch_local, labels, nest);
    } else {
        try body.brTable(allocator, labels, nest - 1);
    }

    for (cases.items, 0..) |case, index| {
        try body.end(allocator);
        // Wasmi bills a loop for every straight-line instruction that is not
        // inside an inner if or loop. A block does not start a fuel region, so
        // one dispatch was paying for every arm. local 0 is the lua_State* and
        // is never null, so this if is taken. The parameter stops wasm-opt from
        // folding the test and moving the arm back into the loop's fuel.
        try body.localGet(allocator, 0);
        try body.ifVoid(allocator);
        context.loop_branch_depth = nest - @as(u32, @intCast(index)) - 1 + 1;
        switch (case) {
            .block => |id| {
                const block = try snapshot.irBlock(function, id);
                context.emitBlock(id, block) catch |err| {
                    diagnostics.recordBlock(@errorName(err), id, blockSourceLine(snapshot, function, id));
                    return err;
                };
            },
            .continuation => |id| context.emitCallContinuation(call_continuations[id]) catch |err| {
                diagnostics.recordPhase(@errorName(err), "call continuation");
                return err;
            },
        }
        try body.end(allocator);
    }

    // Reaching the bottom means a malformed/generated dispatch target escaped static validation.
    try context.emitStatusReturn(status_internal_error);
    try body.end(allocator);
    try body.end(allocator);
    if (abort_epilogue) {
        try body.i32Const(allocator, status_internal_error);
        try body.return_(allocator);
        try body.end(allocator);
        try body.localGet(allocator, context.status_local);
    } else {
        try body.i32Const(allocator, status_internal_error);
    }
    try body.finish(allocator);
    try checkFunctionBodyLimit(body.bytes.items.len);

    if (reserved) |ref| {
        try object.setFunctionBody(ref, body);
        return ref;
    }
    return object.defineFunction(symbol_name, imports.generated_type, wasm.symbol.visibility_hidden, body);
}

fn directDispatchTrampoline(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    imports: runtime_imports.RuntimeImports,
    siblings: []const wasm.FunctionRef,
) Error!?wasm.FunctionRef {
    const count = siblings.len;
    if (count <= backend_context.max_inline_direct_siblings or count > backend_context.max_direct_dispatch_arms)
        return null;
    return try backend_context.emitDirectDispatchTrampoline(
        allocator,
        object,
        imports.generated_type,
        siblings,
    );
}

fn packageFastLuaCall(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    imports: runtime_imports.RuntimeImports,
    siblings: []const wasm.FunctionRef,
    trampoline: ?wasm.FunctionRef,
    prepare_helper: ?wasm.FunctionRef,
) Error!?wasm.FunctionRef {
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return null;
    const finish = imports.finish_compiled_call orelse return null;
    const check_gc = imports.check_gc orelse return null;
    return try backend_context.emitFastLuaCall(
        allocator,
        object,
        imports.generated_type,
        trampoline,
        finish,
        check_gc,
        prepare_helper,
    );
}

fn packageFastInterrupt(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    imports: runtime_imports.RuntimeImports,
    siblings: []const wasm.FunctionRef,
) Error!?wasm.FunctionRef {
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return null;
    return try backend_context.emitFastInterrupt(allocator, object, imports.interrupt);
}

fn packageFastExchange(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    siblings: []const wasm.FunctionRef,
) Error!?wasm.FunctionRef {
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return null;
    return try backend_context.emitFastExchange(allocator, object);
}

fn packageFastLine(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    siblings: []const wasm.FunctionRef,
) Error!?wasm.FunctionRef {
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return null;
    return try backend_context.emitFastLine(allocator, object);
}

fn emptyCallPreface() [backend_context.call_preface_count]?wasm.FunctionRef {
    return .{null} ** backend_context.call_preface_count;
}

fn emptyCaptureRuns() [backend_context.max_uniform_capture_run + 1]?wasm.FunctionRef {
    return .{null} ** (backend_context.max_uniform_capture_run + 1);
}

fn packageScalarPublish(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    siblings: []const wasm.FunctionRef,
) Error!backend_context.ScalarPublish {
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return .{};
    return .{
        .boolean = try backend_context.emitPublishBoolean(allocator, object),
        .number = try backend_context.emitPublishNumber(allocator, object),
        .integer = try backend_context.emitPublishInteger(allocator, object),
    };
}

fn packageMoveReg(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    siblings: []const wasm.FunctionRef,
) Error!?wasm.FunctionRef {
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return null;
    return try backend_context.emitMoveReg(allocator, object);
}

fn packageCaptureRuns(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    imports: runtime_imports.RuntimeImports,
    siblings: []const wasm.FunctionRef,
) Error![backend_context.max_uniform_capture_run + 1]?wasm.FunctionRef {
    var helpers = emptyCaptureRuns();
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return helpers;
    const capture = imports.dupclosure_capture orelse return helpers;
    var count: u32 = 2;
    while (count <= backend_context.max_uniform_capture_run) : (count += 1)
        helpers[count] = try backend_context.emitUniformCaptureRun(allocator, object, capture, count);
    return helpers;
}

fn packageCallPreface(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    siblings: []const wasm.FunctionRef,
    interrupt_helper: ?wasm.FunctionRef,
    exchange_helper: ?wasm.FunctionRef,
    line_helper: ?wasm.FunctionRef,
    prepare_helper: ?wasm.FunctionRef,
    fast_lua_call: ?wasm.FunctionRef,
) Error![backend_context.call_preface_count]?wasm.FunctionRef {
    var preface = emptyCallPreface();
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return preface;
    const interrupt = interrupt_helper orelse return preface;
    const exchange = exchange_helper orelse return preface;
    const line = line_helper orelse return preface;
    const fast = fast_lua_call orelse return preface;
    if (prepare_helper == null)
        return preface;
    preface[0] = try backend_context.emitCallPreface(allocator, object, interrupt, line, exchange, fast);
    return preface;
}

fn packagePreparedCall(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    imports: runtime_imports.RuntimeImports,
    siblings: []const wasm.FunctionRef,
    trampoline: ?wasm.FunctionRef,
) Error!?wasm.FunctionRef {
    if (siblings.len <= backend_context.max_inline_direct_siblings)
        return null;
    const prepare = imports.prepare_compiled_call orelse return null;
    const finish = imports.finish_compiled_call orelse return null;
    return try backend_context.emitPreparedCallHelper(
        allocator,
        object,
        imports.generated_type,
        trampoline,
        prepare,
        finish,
    );
}

fn reserveNamedFunction(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    imports: runtime_imports.RuntimeImports,
    global_id: u32,
) Error!wasm.FunctionRef {
    const symbol_name = try std.fmt.allocPrint(allocator, "luauc_runtime_v1_function_{d:0>8}", .{global_id});
    defer allocator.free(symbol_name);
    return object.reserveFunction(symbol_name, imports.generated_type, wasm.symbol.visibility_hidden);
}

/// Maps a Luau bytecode function id to its snapshot proto id. Luau compiles a function in dead
/// code (after an always-taken return) and gives it a bytecode id, but no live proto references
/// it, so the snapshot omits it. Those ids stay `no_id`.
fn buildProtoIdentityMap(allocator: std.mem.Allocator, snapshot: snapshot_v1.Snapshot) Error![]u32 {
    var size: u32 = 0;
    var proto_id: u32 = 0;
    while (proto_id < snapshot.header.proto_count) : (proto_id += 1) {
        const proto = try snapshot.proto(proto_id);
        if (proto.bytecode_id >= snapshot_v1.max_bytecode_functions or proto.fun_id != proto.bytecode_id + 1)
            return Error.InvalidProto;
        size = @max(size, proto.bytecode_id + 1);
    }
    const map = try allocator.alloc(u32, size);
    errdefer allocator.free(map);
    @memset(map, snapshot_v1.no_id);

    proto_id = 0;
    while (proto_id < snapshot.header.proto_count) : (proto_id += 1) {
        const proto = try snapshot.proto(proto_id);
        if (map[proto.bytecode_id] != snapshot_v1.no_id)
            return Error.InvalidProto;
        map[proto.bytecode_id] = proto_id;
    }
    return map;
}

pub fn build(allocator: std.mem.Allocator, snapshot_bytes: []const u8, function_id: u32) Error![]u8 {
    diagnostics.reset();
    diagnostics.enterFunction(function_id);
    const snapshot = try snapshot_v1.parse(snapshot_bytes, snapshot_v1.production_identity);
    try snapshot_v1.validateModel(snapshot);
    if (function_id >= snapshot.header.ir_function_count)
        return Error.FunctionOutOfBounds;
    const proto_id_by_bytecode_id = try buildProtoIdentityMap(allocator, snapshot);
    defer allocator.free(proto_id_by_bytecode_id);

    var needs = runtime_imports.ImportNeeds{};
    {
        const function = try snapshot.irFunction(function_id);
        model.scanImportNeedsFor(snapshot, function, false, &needs, null, &.{}) catch |err| {
            diagnostics.recordPhase(@errorName(err), "runtime import planning");
            return err;
        };
    }
    var object = wasm.Object.init(allocator);
    defer object.deinit();
    var string_keys = StringKeyPool{};
    defer string_keys.deinit(allocator);
    const imports = try runtime_imports.addRuntimeImports(&object, needs);
    _ = try lowerFunction(allocator, snapshot, function_id, &object, imports, generated_symbol, null, &.{}, 0, proto_id_by_bytecode_id, &string_keys, null, &.{}, null, null, null, null, null, null, emptyCallPreface(), emptyCaptureRuns(), null, .{}, null);
    try emitStringKeyData(&object, string_keys);
    return object.emit();
}

pub fn buildPackage(allocator: std.mem.Allocator, snapshot_bytes: []const u8) Error![]u8 {
    diagnostics.reset();
    const snapshot = try snapshot_v1.parse(snapshot_bytes, snapshot_v1.production_identity);
    try snapshot_v1.validateModel(snapshot);
    const proto_id_by_bytecode_id = try buildProtoIdentityMap(allocator, snapshot);
    defer allocator.free(proto_id_by_bytecode_id);

    var needs = runtime_imports.ImportNeeds{};
    var function_id: u32 = 0;
    while (function_id < snapshot.header.ir_function_count) : (function_id += 1) {
        const function = try snapshot.irFunction(function_id);
        try model.scanImportNeedsFor(snapshot, function, false, &needs, null, &.{});
    }

    var object = wasm.Object.init(allocator);
    defer object.deinit();
    var string_keys = StringKeyPool{};
    defer string_keys.deinit(allocator);
    const imports = try runtime_imports.addRuntimeImports(&object, needs);
    const function_refs = try allocator.alloc(wasm.FunctionRef, @intCast(snapshot.header.ir_function_count));
    defer allocator.free(function_refs);
    function_id = 0;
    while (function_id < snapshot.header.ir_function_count) : (function_id += 1)
        function_refs[function_id] = try reserveNamedFunction(allocator, &object, imports, function_id);

    const trampoline = try directDispatchTrampoline(allocator, &object, imports, function_refs);
    const interrupt_helper = try packageFastInterrupt(allocator, &object, imports, function_refs);
    const exchange_helper = try packageFastExchange(allocator, &object, function_refs);
    const line_helper = try packageFastLine(allocator, &object, function_refs);
    const prepare_helper = try packagePreparedCall(allocator, &object, imports, function_refs, trampoline);
    const fast_lua_call = try packageFastLuaCall(allocator, &object, imports, function_refs, trampoline, prepare_helper);
    const call_preface = try packageCallPreface(
        allocator,
        &object,
        function_refs,
        interrupt_helper,
        exchange_helper,
        line_helper,
        prepare_helper,
        fast_lua_call,
    );
    const capture_run = try packageCaptureRuns(allocator, &object, imports, function_refs);
    const move_reg = try packageMoveReg(allocator, &object, function_refs);
    const scalar_publish = try packageScalarPublish(allocator, &object, function_refs);
    const constant_array_helper = if (function_refs.len > backend_context.max_inline_direct_siblings)
        try backend_context.emitConstantArrayHelper(allocator, &object)
    else
        null;
    function_id = 0;
    while (function_id < snapshot.header.ir_function_count) : (function_id += 1) {
        const symbol_name = try std.fmt.allocPrint(allocator, "luauc_runtime_v1_function_{d:0>8}", .{function_id});
        defer allocator.free(symbol_name);
        _ = try lowerFunction(
            allocator,
            snapshot,
            function_id,
            &object,
            imports,
            symbol_name,
            null,
            &.{},
            0,
            proto_id_by_bytecode_id,
            &string_keys,
            function_refs[function_id],
            function_refs,
            trampoline,
            fast_lua_call,
            interrupt_helper,
            prepare_helper,
            exchange_helper,
            line_helper,
            call_preface,
            capture_run,
            move_reg,
            scalar_publish,
            constant_array_helper,
        );
    }
    try emitStringKeyData(&object, string_keys);
    return object.emit();
}

fn emitStringKeyData(object: *wasm.Object, string_keys: StringKeyPool) Error!void {
    if (string_keys.entries.items.len == 0)
        return;
    const data = try object.defineData(
        ".rodata.luauc_runtime_v1_string_keys",
        generated_string_keys_symbol,
        wasm.symbol.visibility_hidden,
        0,
        string_keys.bytes.items,
    );
    if (data.segment_index != 0) {
        diagnostics.recordPhase(@errorName(Error.UnsupportedControlFlow), "string key segment");
        return Error.UnsupportedControlFlow;
    }
}

fn writeU32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

const ProtoConstantSpan = struct {
    constant_offset: u32 = 0,
    constant_count: u32 = 0,
    item_offset: u32 = 0,
    item_count: u32 = 0,
};

const ProtoCoverageSpan = struct {
    byte_offset: u32 = 0,
    site_count: u32 = 0,
    line_count: u32 = 0,
};

const ConstantStringRelocation = struct {
    descriptor_offset: u32,
    string_offset: u32,
};

fn appendProtoConstantMetadata(
    allocator: std.mem.Allocator,
    snapshot: snapshot_v1.Snapshot,
    proto: snapshot_v1.Proto,
    function_id_base: u32,
    constant_bytes: *std.ArrayList(u8),
    item_bytes: *std.ArrayList(u8),
    constant_strings: *StringKeyPool,
    string_relocations: *std.ArrayList(ConstantStringRelocation),
) Error!ProtoConstantSpan {
    if (constant_bytes.items.len > std.math.maxInt(u32) or item_bytes.items.len > std.math.maxInt(u32))
        return Error.ResourceLimit;
    const constant_offset: u32 = @intCast(constant_bytes.items.len);
    const item_offset: u32 = @intCast(item_bytes.items.len);
    var local_item_count: u32 = 0;

    var constant_id: u32 = 0;
    while (constant_id < proto.vm_constant_count) : (constant_id += 1) {
        const constant = try snapshot.vmConstant(proto, constant_id);
        const descriptor_offset_usize = constant_bytes.items.len;
        try constant_bytes.appendNTimes(allocator, 0, aot_constant_size);
        const descriptor = constant_bytes.items[descriptor_offset_usize..][0..aot_constant_size];
        descriptor[0] = @intFromEnum(constant.kind);
        switch (constant.kind) {
            .nil => {},
            .boolean => writeU32(descriptor, 4, constant.payload0),
            .number, .integer => {
                writeU32(descriptor, 4, @truncate(constant.bits0));
                writeU32(descriptor, 8, @truncate(constant.bits0 >> 32));
            },
            .vector => {
                writeU32(descriptor, 4, constant.payload0);
                writeU32(descriptor, 8, constant.payload1);
                writeU32(descriptor, 12, constant.payload2);
            },
            .string => {
                const value = try snapshot.string(constant.payload0);
                const entry = try constant_strings.intern(allocator, value);
                writeU32(descriptor, 8, entry.length);
                try string_relocations.append(allocator, .{
                    .descriptor_offset = @intCast(descriptor_offset_usize + 4),
                    .string_offset = entry.offset,
                });
            },
            .table => {
                writeU32(descriptor, 4, local_item_count);
                writeU32(descriptor, 8, constant.payload1);
                var item_id: u32 = 0;
                while (item_id < constant.payload1) : (item_id += 1) {
                    const item = try snapshot.vmConstantItem(std.math.add(u32, constant.payload0, item_id) catch
                        return Error.ResourceLimit);
                    const item_record_offset = item_bytes.items.len;
                    try item_bytes.appendNTimes(allocator, 0, aot_constant_item_size);
                    const item_record = item_bytes.items[item_record_offset..][0..aot_constant_item_size];
                    writeU32(item_record, 0, item.key);
                    writeU32(item_record, 4, item.value);
                }
                local_item_count = std.math.add(u32, local_item_count, constant.payload1) catch return Error.ResourceLimit;
            },
            .closure => {
                const child_proto_id = constant.closureProtoId() orelse return Error.InvalidOperandType;
                const function_id = std.math.add(u32, function_id_base, child_proto_id) catch
                    return Error.ResourceLimit;
                writeU32(descriptor, 4, function_id);
            },
            .import => {
                // payload0 is this proto's item index. payload1 is the 1..3 name count.
                // The runtime resolves these names into Proto.k at load.
                writeU32(descriptor, 4, local_item_count);
                writeU32(descriptor, 8, constant.payload1);
                var item_id: u32 = 0;
                while (item_id < constant.payload1) : (item_id += 1) {
                    const item = try snapshot.vmConstantItem(std.math.add(u32, constant.payload0, item_id) catch
                        return Error.ResourceLimit);
                    const item_record_offset = item_bytes.items.len;
                    try item_bytes.appendNTimes(allocator, 0, aot_constant_item_size);
                    const item_record = item_bytes.items[item_record_offset..][0..aot_constant_item_size];
                    writeU32(item_record, 0, item.key);
                    writeU32(item_record, 4, item.value);
                }
                local_item_count = std.math.add(u32, local_item_count, constant.payload1) catch return Error.ResourceLimit;
            },
            .class_shape => {},
        }
    }

    return .{
        .constant_offset = constant_offset,
        .constant_count = proto.vm_constant_count,
        .item_offset = item_offset,
        .item_count = local_item_count,
    };
}

fn appendProtoCoverageMetadata(
    allocator: std.mem.Allocator,
    snapshot: snapshot_v1.Snapshot,
    proto: snapshot_v1.Proto,
    bytes: *std.ArrayList(u8),
) Error!ProtoCoverageSpan {
    if (bytes.items.len > std.math.maxInt(u32))
        return Error.ResourceLimit;
    const byte_offset: u32 = @intCast(bytes.items.len);
    const function = try snapshot.irFunction(proto.id);
    if (function.proto_id != proto.id) {
        enterDiagnosticFunction(snapshot, proto.id);
        diagnostics.recordPhase(@errorName(Error.UnsupportedControlFlow), "proto coverage identity");
        return Error.UnsupportedControlFlow;
    }
    var site_count: u32 = 0;
    var line_count: u32 = 0;
    var instruction_id: u32 = 0;
    while (instruction_id < function.instruction_count) : (instruction_id += 1) {
        const instruction_value = try snapshot.irInstruction(function, instruction_id);
        if (instruction_value.command != .coverage)
            continue;
        if (instruction_value.operand_count != 1)
            return Error.InvalidOperandCount;
        const pc_operand = try snapshot.irOperand(instruction_value, 0);
        if (pc_operand.kind != .constant)
            return Error.InvalidOperandType;
        const pc = (try snapshot.irConstant(function, pc_operand.value)).uintValue() orelse
            return Error.InvalidOperandType;
        if (pc >= proto.code_count) {
            enterDiagnosticFunction(snapshot, proto.id);
            diagnostics.recordPhase(@errorName(Error.UnsupportedControlFlow), "coverage pc");
            return Error.UnsupportedControlFlow;
        }
        const line = try snapshot.sourceLine(proto, pc);
        const offset = bytes.items.len;
        try bytes.appendNTimes(allocator, 0, aot_coverage_site_size);
        writeU32(bytes.items[offset..][0..aot_coverage_site_size], 0, line);
        line_count = @max(line_count, std.math.add(u32, line, 1) catch return Error.ResourceLimit);
        site_count = std.math.add(u32, site_count, 1) catch return Error.ResourceLimit;
    }
    return .{ .byte_offset = byte_offset, .site_count = site_count, .line_count = line_count };
}

/// Packs the debug blob. The format is in runtime/include/aot_runtime_v1.h. The search is greedy:
/// a table maps the hash of four bytes to the last position that had them. The output depends
/// only on the input, so a compile stays deterministic.
fn packDebugBlob(allocator: std.mem.Allocator, raw: []const u8) Error![]u8 {
    if (raw.len > 64 * 1024 * 1024)
        return Error.ResourceLimit;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendDebugU32(allocator, &out, abi.aot_debug_packed_magic);
    try appendDebugU32(allocator, &out, @intCast(raw.len));

    const table_bits = 15;
    const no_position = std.math.maxInt(u32);
    const table = try allocator.alloc(u32, 1 << table_bits);
    defer allocator.free(table);
    @memset(table, no_position);

    var position: usize = 0;
    var literal_start: usize = 0;
    while (position + 4 <= raw.len) {
        const key = std.mem.readInt(u32, raw[position..][0..4], .little);
        const slot = (key *% 2654435761) >> (32 - table_bits);
        const candidate = table[slot];
        table[slot] = @intCast(position);
        var length: usize = 0;
        if (candidate != no_position and position - candidate <= 65535) {
            while (length < 131 and position + length < raw.len and raw[candidate + length] == raw[position + length])
                length += 1;
        }
        if (length < 4) {
            position += 1;
            continue;
        }
        try appendDebugLiterals(allocator, &out, raw[literal_start..position]);
        try out.append(allocator, @intCast(0x80 | (length - 4)));
        const distance: u16 = @intCast(position - candidate);
        try out.appendSlice(allocator, &.{ @truncate(distance), @truncate(distance >> 8) });
        position += length;
        literal_start = position;
    }
    try appendDebugLiterals(allocator, &out, raw[literal_start..]);
    return out.toOwnedSlice(allocator);
}

fn appendDebugLiterals(allocator: std.mem.Allocator, out: *std.ArrayList(u8), literals: []const u8) Error!void {
    var rest = literals;
    while (rest.len != 0) {
        const count = @min(rest.len, 128);
        try out.append(allocator, @intCast(count - 1));
        try out.appendSlice(allocator, rest[0..count]);
        rest = rest[count..];
    }
}

fn appendDebugU32(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), value: u32) Error!void {
    var word: [4]u8 = undefined;
    std.mem.writeInt(u32, &word, value, .little);
    try bytes.appendSlice(allocator, &word);
}

fn appendDebugName(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), name: []const u8) Error!u32 {
    const offset = std.math.cast(u32, bytes.items.len) orelse return Error.ResourceLimit;
    // The runtime reads a C string. A name with an embedded NUL is cut there.
    try bytes.appendSlice(allocator, name[0 .. std.mem.indexOfScalar(u8, name, 0) orelse name.len]);
    try bytes.append(allocator, 0);
    return offset;
}

/// Appends the debug record payload of one function: bytecode, a source line for each bytecode
/// word, local names, upvalue names and the function name. The runtime resolves operand names
/// from it when it builds an error message (third_party/luau/patches/0028).
fn appendProtoDebugMetadata(
    allocator: std.mem.Allocator,
    snapshot: snapshot_v1.Snapshot,
    proto: snapshot_v1.Proto,
    global_id: u32,
    bytes: *std.ArrayList(u8),
) Error!void {
    const code_offset = std.math.cast(u32, bytes.items.len) orelse return Error.ResourceLimit;
    var pc: u32 = 0;
    while (pc < proto.code_count) : (pc += 1)
        try appendDebugU32(allocator, bytes, try snapshot.bytecodeWord(proto, pc));
    const lines_offset = std.math.cast(u32, bytes.items.len) orelse return Error.ResourceLimit;
    pc = 0;
    while (pc < proto.code_count) : (pc += 1)
        // A bytecode word without line information gets line 0. No error is ever on line 0.
        try appendDebugU32(allocator, bytes, snapshot.sourceLine(proto, pc) catch 0);

    const locals_offset = std.math.cast(u32, bytes.items.len) orelse return Error.ResourceLimit;
    try bytes.appendNTimes(allocator, 0, std.math.mul(usize, proto.local_count, abi.aot_debug_local_size) catch return Error.ResourceLimit);
    const upvalues_offset = std.math.cast(u32, bytes.items.len) orelse return Error.ResourceLimit;
    try bytes.appendNTimes(allocator, 0, std.math.mul(usize, proto.upvalue_name_count, 4) catch return Error.ResourceLimit);

    var index: u32 = 0;
    while (index < proto.local_count) : (index += 1) {
        const local = try snapshot.protoLocal(proto, index);
        const name = if (local.name_string_id == snapshot_v1.no_id) "" else try snapshot.string(local.name_string_id);
        const name_offset = try appendDebugName(allocator, bytes, name);
        const at = locals_offset + index * abi.aot_debug_local_size;
        writeU32(bytes.items, at, name_offset);
        writeU32(bytes.items, at + 4, local.start_pc);
        writeU32(bytes.items, at + 8, local.end_pc);
        writeU32(bytes.items, at + 12, local.register);
    }
    index = 0;
    while (index < proto.upvalue_name_count) : (index += 1) {
        const name_id = try snapshot.protoUpvalueNameId(proto, index);
        const name = if (name_id == snapshot_v1.no_id) "" else try snapshot.string(name_id);
        writeU32(bytes.items, upvalues_offset + index * 4, try appendDebugName(allocator, bytes, name));
    }
    const name_offset = if (try snapshot.protoDebugName(proto)) |name| try appendDebugName(allocator, bytes, name) else 0;
    while (bytes.items.len % 4 != 0)
        try bytes.append(allocator, 0);

    const record = abi.aot_debug_header_size + global_id * abi.aot_debug_proto_size;
    writeU32(bytes.items, record + 0, code_offset);
    writeU32(bytes.items, record + 4, proto.code_count);
    writeU32(bytes.items, record + 8, lines_offset);
    writeU32(bytes.items, record + 12, locals_offset);
    writeU32(bytes.items, record + 16, proto.local_count);
    writeU32(bytes.items, record + 20, upvalues_offset);
    writeU32(bytes.items, record + 24, proto.upvalue_name_count);
    writeU32(bytes.items, record + 28, name_offset);
    writeU32(bytes.items, record + 32, proto.line_defined);
}

fn emitStaticPackageMetadata(
    allocator: std.mem.Allocator,
    object: *wasm.Object,
    package: static_package_v1.Package,
    function_bases: []const u32,
    function_refs: []const wasm.FunctionRef,
) Error!void {
    const proto_bytes_size = std.math.mul(usize, function_refs.len, aot_proto_size) catch return Error.ResourceLimit;
    var proto_bytes = try allocator.alloc(u8, proto_bytes_size);
    defer allocator.free(proto_bytes);
    @memset(proto_bytes, 0);

    const proto_spans = try allocator.alloc(ProtoConstantSpan, function_refs.len);
    defer allocator.free(proto_spans);
    @memset(proto_spans, .{});
    const coverage_spans = try allocator.alloc(ProtoCoverageSpan, function_refs.len);
    defer allocator.free(coverage_spans);
    @memset(coverage_spans, .{});
    var constant_bytes: std.ArrayList(u8) = .empty;
    defer constant_bytes.deinit(allocator);
    var item_bytes: std.ArrayList(u8) = .empty;
    defer item_bytes.deinit(allocator);
    var coverage_bytes: std.ArrayList(u8) = .empty;
    defer coverage_bytes.deinit(allocator);
    var constant_strings = StringKeyPool{};
    defer constant_strings.deinit(allocator);
    var string_relocations: std.ArrayList(ConstantStringRelocation) = .empty;
    defer string_relocations.deinit(allocator);
    var module_sources = StringKeyPool{};
    defer module_sources.deinit(allocator);
    const module_source_offsets = try allocator.alloc(u32, @intCast(package.module_count));
    defer allocator.free(module_source_offsets);

    const module_bytes_size = std.math.mul(usize, @as(usize, @intCast(package.module_count)), aot_module_size) catch return Error.ResourceLimit;
    var module_bytes = try allocator.alloc(u8, module_bytes_size);
    defer allocator.free(module_bytes);
    @memset(module_bytes, 0);

    // Debug blob (LUAUC_AOT_DEBUG_V1). Only run-time error messages read it.
    var debug_bytes: std.ArrayList(u8) = .empty;
    defer debug_bytes.deinit(allocator);
    const debug_table_size = std.math.add(
        usize,
        abi.aot_debug_header_size,
        std.math.mul(usize, function_refs.len, abi.aot_debug_proto_size) catch return Error.ResourceLimit,
    ) catch return Error.ResourceLimit;
    try debug_bytes.appendNTimes(allocator, 0, debug_table_size);
    writeU32(debug_bytes.items, 0, abi.aot_debug_magic);
    writeU32(debug_bytes.items, 4, @intCast(function_refs.len));

    var module_id: u32 = 0;
    while (module_id < package.module_count) : (module_id += 1) {
        const module = try package.module(module_id);
        const snapshot = try snapshot_v1.parse(module.snapshot, snapshot_v1.production_identity);
        const function_base = function_bases[@intCast(module_id)];

        var local_id: u32 = 0;
        while (local_id < snapshot.header.proto_count) : (local_id += 1) {
            const proto = try snapshot.proto(local_id);
            const global_id = std.math.add(u32, function_base, local_id) catch return Error.ResourceLimit;
            const record_offset = std.math.mul(usize, @as(usize, @intCast(global_id)), aot_proto_size) catch return Error.ResourceLimit;
            const record = proto_bytes[record_offset..][0..aot_proto_size];
            writeU32(record, 0, aot_abi_version);
            writeU32(record, 4, aot_proto_size);
            @memcpy(record[8..40], &aot_layout_sha256);
            writeU32(record, 40, std.math.add(u32, global_id, 1) catch return Error.ResourceLimit);
            writeU32(record, 44, global_id);
            writeU32(record, 48, if (proto.parent_id == snapshot_v1.no_id)
                snapshot_v1.no_id
            else
                std.math.add(u32, function_base, proto.parent_id) catch return Error.ResourceLimit);
            writeU32(record, 52, if (proto.parent_id == snapshot_v1.no_id) aot_proto_root_flag else 0);
            record[56] = proto.num_params;
            record[57] = proto.nups;
            record[58] = @intFromBool(proto.is_vararg);
            record[59] = proto.max_stack_size;
            proto_spans[@intCast(global_id)] = try appendProtoConstantMetadata(
                allocator,
                snapshot,
                proto,
                function_base,
                &constant_bytes,
                &item_bytes,
                &constant_strings,
                &string_relocations,
            );
            writeU32(record, 64, proto.vm_constant_count);
            writeU32(record, 72, proto_spans[@intCast(global_id)].item_count);
            coverage_spans[@intCast(global_id)] = try appendProtoCoverageMetadata(
                allocator,
                snapshot,
                proto,
                &coverage_bytes,
            );
            writeU32(record, 80, coverage_spans[@intCast(global_id)].site_count);
            writeU32(record, 84, coverage_spans[@intCast(global_id)].line_count);
            try appendProtoDebugMetadata(allocator, snapshot, proto, global_id, &debug_bytes);
        }

        const module_record_offset = std.math.mul(usize, @as(usize, @intCast(module_id)), aot_module_size) catch return Error.ResourceLimit;
        const module_record = module_bytes[module_record_offset..][0..aot_module_size];
        writeU32(module_record, 0, aot_abi_version);
        writeU32(module_record, 4, aot_module_size);
        @memcpy(module_record[8..40], &aot_layout_sha256);
        writeU32(module_record, 40, module_id);
        writeU32(module_record, 44, std.math.add(u32, function_base, snapshot.header.root_proto_id) catch return Error.ResourceLimit);
        const source = try module_sources.intern(allocator, module.source_name);
        module_source_offsets[@intCast(module_id)] = source.offset;
        writeU32(module_record, 52, source.length);
    }

    const data_flags = wasm.symbol.visibility_hidden;
    const constant_strings_data = if (constant_strings.entries.items.len != 0)
        try object.defineData(
            ".rodata.luauc_runtime_v1_constant_strings",
            "luauc_runtime_v1_constant_strings",
            data_flags,
            0,
            constant_strings.bytes.items,
        )
    else
        null;
    const constants_data = if (constant_bytes.items.len != 0)
        try object.defineData(
            ".rodata.luauc_runtime_v1_constants",
            "luauc_runtime_v1_constants",
            data_flags,
            2,
            constant_bytes.items,
        )
    else
        null;
    const items_data = if (item_bytes.items.len != 0)
        try object.defineData(
            ".rodata.luauc_runtime_v1_constant_items",
            "luauc_runtime_v1_constant_items",
            data_flags,
            2,
            item_bytes.items,
        )
    else
        null;
    const coverage_data = if (coverage_bytes.items.len != 0)
        try object.defineData(
            ".rodata.luauc_runtime_v1_coverage_sites",
            "luauc_runtime_v1_coverage_sites",
            data_flags,
            2,
            coverage_bytes.items,
        )
    else
        null;
    const protos = try object.defineData(
        ".rodata.luauc_runtime_v1_protos",
        generated_protos_symbol,
        data_flags,
        2,
        proto_bytes,
    );
    const module_source_data = try object.defineData(
        ".rodata.luauc_runtime_v1_module_sources",
        "luauc_runtime_v1_module_sources",
        data_flags,
        0,
        module_sources.bytes.items,
    );
    const modules = try object.defineData(
        ".rodata.luauc_runtime_v1_modules",
        generated_modules_symbol,
        data_flags,
        2,
        module_bytes,
    );

    const packed_debug = try packDebugBlob(allocator, debug_bytes.items);
    defer allocator.free(packed_debug);
    const debug_data = try object.defineData(
        ".rodata.luauc_runtime_v1_debug",
        "luauc_runtime_v1_debug",
        data_flags,
        2,
        packed_debug,
    );

    var program_bytes = [_]u8{0} ** aot_program_size;
    writeU32(&program_bytes, 0, aot_abi_version);
    writeU32(&program_bytes, 4, aot_program_size);
    @memcpy(program_bytes[8..40], &aot_layout_sha256);
    writeU32(&program_bytes, 40, protos.memory_offset);
    writeU32(&program_bytes, 44, @intCast(function_refs.len));
    const entry_module = try package.module(package.entry_module_id);
    const entry_snapshot = try snapshot_v1.parse(entry_module.snapshot, snapshot_v1.production_identity);
    writeU32(
        &program_bytes,
        48,
        std.math.add(u32, function_bases[@intCast(package.entry_module_id)], entry_snapshot.header.root_proto_id) catch return Error.ResourceLimit,
    );
    writeU32(&program_bytes, 56, modules.memory_offset);
    writeU32(&program_bytes, 60, package.module_count);
    writeU32(&program_bytes, 64, package.entry_module_id);
    writeU32(&program_bytes, 68, debug_data.memory_offset);
    writeU32(&program_bytes, 72, @intCast(packed_debug.len));
    const program = try object.defineData(
        ".rodata.luauc_runtime_v1_program",
        generated_program_symbol,
        0,
        2,
        &program_bytes,
    );

    for (function_refs, 0..) |function_ref, global_id| {
        const record_offset = std.math.mul(u32, @intCast(global_id), aot_proto_size) catch return Error.ResourceLimit;
        try object.relocateDataTableIndex(protos, record_offset + 40, function_ref);
        const span = proto_spans[global_id];
        if (span.constant_count != 0)
            try object.relocateDataMemoryAddress(
                protos,
                record_offset + 60,
                constants_data.?,
                std.math.cast(i32, span.constant_offset) orelse return Error.ResourceLimit,
            );
        if (span.item_count != 0)
            try object.relocateDataMemoryAddress(
                protos,
                record_offset + 68,
                items_data.?,
                std.math.cast(i32, span.item_offset) orelse return Error.ResourceLimit,
            );
        const coverage = coverage_spans[global_id];
        if (coverage.site_count != 0)
            try object.relocateDataMemoryAddress(
                protos,
                record_offset + 76,
                coverage_data.?,
                std.math.cast(i32, coverage.byte_offset) orelse return Error.ResourceLimit,
            );
    }
    if (constants_data) |data|
        for (string_relocations.items) |relocation|
            try object.relocateDataMemoryAddress(
                data,
                relocation.descriptor_offset,
                constant_strings_data orelse {
                    diagnostics.recordPhase(@errorName(Error.UnsupportedControlFlow), "constant string relocation");
                    return Error.UnsupportedControlFlow;
                },
                std.math.cast(i32, relocation.string_offset) orelse return Error.ResourceLimit,
            );
    module_id = 0;
    while (module_id < package.module_count) : (module_id += 1) {
        const record_offset = std.math.mul(u32, module_id, aot_module_size) catch return Error.ResourceLimit;
        try object.relocateDataMemoryAddress(
            modules,
            record_offset + 48,
            module_source_data,
            std.math.cast(i32, module_source_offsets[@intCast(module_id)]) orelse return Error.ResourceLimit,
        );
    }
    try object.relocateDataMemoryAddress(program, 40, protos, 0);
    try object.relocateDataMemoryAddress(program, 56, modules, 0);
    try object.relocateDataMemoryAddress(program, 68, debug_data, 0);
}

fn validHostModuleBlobName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/' or name[name.len - 1] == '/' or std.mem.indexOf(u8, name, "..") != null)
        return false;
    for (name) |byte| switch (byte) {
        'a'...'z', '0'...'9', '_', '-', '.', '/' => {},
        else => return false,
    };
    return true;
}

fn parseHostModuleList(allocator: std.mem.Allocator, bytes: []const u8) Error![]const []const u8 {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[0..8], "LUAHC1\x00\x00"))
        return Error.InvalidHostModuleList;
    if (std.mem.readInt(u16, bytes[8..10], .little) != 1 or std.mem.readInt(u16, bytes[10..12], .little) != 16)
        return Error.InvalidHostModuleList;
    const count = std.mem.readInt(u32, bytes[12..16], .little);
    if (count > 64)
        return Error.InvalidHostModuleList;
    if (count == 0) {
        if (bytes.len != 16)
            return Error.InvalidHostModuleList;
        return &.{};
    }
    const names = try allocator.alloc([]const u8, count);
    errdefer allocator.free(names);
    var cursor: usize = 16;
    var previous: ?[]const u8 = null;
    for (names) |*name| {
        if (cursor + 4 > bytes.len)
            return Error.InvalidHostModuleList;
        const length = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
        cursor += 4;
        const finish = std.math.add(usize, cursor, length) catch return Error.InvalidHostModuleList;
        if (length == 0 or finish > bytes.len)
            return Error.InvalidHostModuleList;
        const value = bytes[cursor..finish];
        cursor = finish;
        if (!validHostModuleBlobName(value))
            return Error.InvalidHostModuleList;
        if (previous) |prior| if (std.mem.order(u8, prior, value) != .lt)
            return Error.InvalidHostModuleList;
        previous = value;
        name.* = value;
    }
    if (cursor != bytes.len)
        return Error.InvalidHostModuleList;
    return names;
}

pub fn buildStaticPackage(allocator: std.mem.Allocator, package_bytes: []const u8, host_module_bytes: []const u8) Error![]u8 {
    diagnostics.reset();
    const package = try static_package_v1.parse(package_bytes);
    const host_modules = try parseHostModuleList(allocator, host_module_bytes);
    defer if (host_modules.len != 0) allocator.free(host_modules);
    const function_bases = try allocator.alloc(u32, @intCast(package.module_count));
    defer allocator.free(function_bases);

    var needs = runtime_imports.ImportNeeds{};
    var total_functions: u32 = 0;
    var module_id: u32 = 0;
    while (module_id < package.module_count) : (module_id += 1) {
        const module = try package.module(module_id);
        const snapshot = try snapshot_v1.parse(module.snapshot, snapshot_v1.production_identity);
        try snapshot_v1.validateModel(snapshot);
        function_bases[@intCast(module_id)] = total_functions;
        total_functions = std.math.add(u32, total_functions, snapshot.header.ir_function_count) catch return Error.ResourceLimit;

        var function_id: u32 = 0;
        while (function_id < snapshot.header.ir_function_count) : (function_id += 1) {
            const function = try snapshot.irFunction(function_id);
            enterDiagnosticFunction(snapshot, function_id);
            model.scanImportNeedsFor(snapshot, function, true, &needs, package, host_modules) catch |err| {
                diagnostics.recordPhase(@errorName(err), "runtime import planning");
                return err;
            };
        }
    }
    if (total_functions == 0) {
        diagnostics.recordPhase(@errorName(Error.UnsupportedControlFlow), "empty package");
        return Error.UnsupportedControlFlow;
    }

    var object = wasm.Object.init(allocator);
    defer object.deinit();
    var string_keys = StringKeyPool{};
    defer string_keys.deinit(allocator);
    const imports = try runtime_imports.addRuntimeImports(&object, needs);
    const function_refs = try allocator.alloc(wasm.FunctionRef, @intCast(total_functions));
    defer allocator.free(function_refs);

    module_id = 0;
    while (module_id < package.module_count) : (module_id += 1) {
        const module = try package.module(module_id);
        const snapshot = try snapshot_v1.parse(module.snapshot, snapshot_v1.production_identity);
        const function_base = function_bases[@intCast(module_id)];
        var function_id: u32 = 0;
        while (function_id < snapshot.header.ir_function_count) : (function_id += 1) {
            const global_function_id = std.math.add(u32, function_base, function_id) catch return Error.ResourceLimit;
            function_refs[@intCast(global_function_id)] = try reserveNamedFunction(allocator, &object, imports, global_function_id);
        }
    }

    const trampoline = try directDispatchTrampoline(allocator, &object, imports, function_refs);
    const interrupt_helper = try packageFastInterrupt(allocator, &object, imports, function_refs);
    const exchange_helper = try packageFastExchange(allocator, &object, function_refs);
    const line_helper = try packageFastLine(allocator, &object, function_refs);
    const prepare_helper = try packagePreparedCall(allocator, &object, imports, function_refs, trampoline);
    const fast_lua_call = try packageFastLuaCall(allocator, &object, imports, function_refs, trampoline, prepare_helper);
    const call_preface = try packageCallPreface(
        allocator,
        &object,
        function_refs,
        interrupt_helper,
        exchange_helper,
        line_helper,
        prepare_helper,
        fast_lua_call,
    );
    const capture_run = try packageCaptureRuns(allocator, &object, imports, function_refs);
    const move_reg = try packageMoveReg(allocator, &object, function_refs);
    const scalar_publish = try packageScalarPublish(allocator, &object, function_refs);
    const constant_array_helper = if (function_refs.len > backend_context.max_inline_direct_siblings)
        try backend_context.emitConstantArrayHelper(allocator, &object)
    else
        null;
    module_id = 0;
    while (module_id < package.module_count) : (module_id += 1) {
        const module = try package.module(module_id);
        const snapshot = try snapshot_v1.parse(module.snapshot, snapshot_v1.production_identity);
        const function_base = function_bases[@intCast(module_id)];
        const proto_id_by_bytecode_id = try buildProtoIdentityMap(allocator, snapshot);
        defer allocator.free(proto_id_by_bytecode_id);
        var function_id: u32 = 0;
        while (function_id < snapshot.header.ir_function_count) : (function_id += 1) {
            const global_function_id = std.math.add(u32, function_base, function_id) catch return Error.ResourceLimit;
            const symbol_name = try std.fmt.allocPrint(allocator, "luauc_runtime_v1_function_{d:0>8}", .{global_function_id});
            defer allocator.free(symbol_name);
            _ = try lowerFunction(
                allocator,
                snapshot,
                function_id,
                &object,
                imports,
                symbol_name,
                package,
                host_modules,
                function_base,
                proto_id_by_bytecode_id,
                &string_keys,
                function_refs[@intCast(global_function_id)],
                function_refs,
                trampoline,
                fast_lua_call,
                interrupt_helper,
                prepare_helper,
                exchange_helper,
                line_helper,
                call_preface,
                capture_run,
                move_reg,
                scalar_publish,
                constant_array_helper,
            );
        }
    }
    try emitStringKeyData(&object, string_keys);
    try emitStaticPackageMetadata(allocator, &object, package, function_bases, function_refs);
    return object.emit();
}
