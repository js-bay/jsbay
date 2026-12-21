//! Prepared execution plans: validate structure and retain backend keys once, compact instructions, and dispatch specialized shape kernels cleanly on host turns.

const std = @import("std");
const sync = @import("zev");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const property_keys = @import("property_keys.zig");
const local_scope = @import("local_scope.zig");
const exec_mod = @import("prepared_plan_exec.zig");
const fused_mod = @import("fused_calls.zig");

const ActiveEngine = backend.ActiveEngine;
const ph = local_scope.plan_host;
const BatchOp = local_scope.BatchOp;
const BatchReg = ph.BatchReg;

pub const PARAM_F64_TAG: u64 = 0xFFF9_0001_0000_0000;
pub const PARAM_LOCAL_TAG: u64 = 0xFFF9_0002_0000_0000;
const PARAM_TAG_MASK: u64 = 0xFFFF_FFFF_0000_0000;
pub const MAX_PARAM_INDEX: usize = 64;
pub const MAX_RECORD_FIELDS: usize = 16;
pub const MAX_CALL_MANY_ARGC: usize = 8;

pub const localRecordCallF64 = fused_mod.localRecordCallF64;
pub const localCallManyF64 = fused_mod.localCallManyF64;

pub const LAST_USE_TARGET: u8 = 1 << 0;
pub const LAST_USE_THIS_OR_VAL: u8 = 1 << 1;

pub const OperandKind = enum(u8) {
    none,
    reg,
    param_f64,
    param_local,
    constant,
};

pub const CompactOperand = packed struct(u32) {
    kind: OperandKind = .none,
    _pad: u8 = 0,
    index: u16 = 0,
};

pub const CompiledOp = struct {
    opcode: u8,
    argc: u8,
    flags: u8,
    last_use_mask: u8 = 0,
    aux: u32,
    dst_reg: u16,
    out_slot: u16,
    key_idx: u16,
    has_key: bool,
    target: CompactOperand = .{},
    this_or_val: CompactOperand = .{},
    args: [4]CompactOperand = .{ .{}, .{}, .{}, .{} },
};

pub const PlanKernel = enum(u8) {
    generic,
    record_call_f64,
    call_f64,
    get_key_call_f64,
    set_key_call_f64,
};

pub const PreparedKey = struct {
    raw_handle: u64,
    qjs_atom: u32 = 0,
    jsc_str: usize = 0,
};

pub const Plan = struct {
    instance_id: i32,
    generation: u64,
    owner_thread_id: u64,
    allocator: std.mem.Allocator,
    inst: *instance_map.EngineInstance,
    ctx: ActiveEngine.Context,
    keys_released: bool = false,
    destroy_requested: bool = false,
    active_execs: u32 = 0,
    next: ?*Plan = null,
    prev: ?*Plan = null,
    keys: []PreparedKey,
    constants: []u64,
    ops: []CompiledOp,
    reg_count: u16,
    out_locals_needed: u32,
    local_param_count: u16,
    f64_param_count: u16,
    fused_record_call: bool,
    kernel: PlanKernel,
};

var plan_list_mu: sync.Mutex = .{};

fn retainPreparedKey(ctx: ActiveEngine.Context, bk: property_keys.BackendKey, raw_handle: u64) PreparedKey {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const atom = backend.ActiveEngineModule.qjs.JS_DupAtom(ctx, @intCast(bk.atom));
        return .{ .raw_handle = raw_handle, .qjs_atom = @intCast(atom) };
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const s: m.jsc.JSStringRef = @ptrFromInt(bk.jsc_str);
        return .{ .raw_handle = raw_handle, .jsc_str = @intFromPtr(m.jsc.JSStringRetain(s)) };
    }
    return .{ .raw_handle = raw_handle };
}

fn freePreparedKey(ctx: ActiveEngine.Context, pk: PreparedKey) void {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        if (pk.qjs_atom != 0) backend.ActiveEngineModule.qjs.JS_FreeAtom(ctx, @intCast(pk.qjs_atom));
        return;
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        if (pk.jsc_str != 0) @import("../backend/jsc.zig").jsc.JSStringRelease(@ptrFromInt(pk.jsc_str));
    }
}

fn releasePlanKeysLocked(plan: *Plan) void {
    if (plan.keys_released) return;
    for (plan.keys) |pk| freePreparedKey(plan.ctx, pk);
    plan.keys_released = true;
}

fn unlinkPlanLocked(plan: *Plan) void {
    const head_ptr: *?*Plan = @ptrCast(@alignCast(&plan.inst.prepared_plans_head));
    if (plan.prev) |p| p.next = plan.next else if (head_ptr.* == plan) head_ptr.* = plan.next;
    if (plan.next) |n| n.prev = plan.prev;
    plan.prev = null;
    plan.next = null;
}

pub fn dropInstance(instance_id: i32) void {
    const inst = instance_map.getInstance(instance_id) orelse return;
    plan_list_mu.lock();
    defer plan_list_mu.unlock();
    const head_ptr: *?*Plan = @ptrCast(@alignCast(&inst.prepared_plans_head));
    var cur = head_ptr.*;
    head_ptr.* = null;
    while (cur) |plan| {
        const nxt = plan.next;
        plan.prev = null;
        plan.next = null;
        releasePlanKeysLocked(plan);
        cur = nxt;
    }
}

fn appendConstant(allocator: std.mem.Allocator, constants: *std.ArrayList(u64), raw: u64) PrepareError!u16 {
    for (constants.items, 0..) |existing, idx| {
        if (existing == raw) return @intCast(idx);
    }
    const idx = std.math.cast(u16, constants.items.len) orelse return error.OutOfMemory;
    constants.append(allocator, raw) catch return error.OutOfMemory;
    return idx;
}

fn compileOperand(
    allocator: std.mem.Allocator,
    constants: *std.ArrayList(u64),
    raw: u64,
    is_reg: bool,
    reg_count: *u16,
    max_local_p: *u16,
    max_f64_p: *u16,
) PrepareError!CompactOperand {
    if (is_reg) {
        if (raw >= BatchOp.DISCARD_REG or raw >= 4096) return error.InvalidArgument;
        const idx: u16 = @intCast(raw);
        if (idx + 1 > reg_count.*) reg_count.* = idx + 1;
        return .{ .kind = .reg, .index = idx };
    }
    if ((raw & PARAM_TAG_MASK) == PARAM_F64_TAG) {
        const idx: u32 = @truncate(raw);
        if (idx >= MAX_PARAM_INDEX) return error.InvalidArgument;
        const idx16: u16 = @intCast(idx);
        if (idx16 + 1 > max_f64_p.*) max_f64_p.* = idx16 + 1;
        return .{ .kind = .param_f64, .index = idx16 };
    }
    if ((raw & PARAM_TAG_MASK) == PARAM_LOCAL_TAG) {
        const idx: u32 = @truncate(raw);
        if (idx >= MAX_PARAM_INDEX) return error.InvalidArgument;
        const idx16: u16 = @intCast(idx);
        if (idx16 + 1 > max_local_p.*) max_local_p.* = idx16 + 1;
        return .{ .kind = .param_local, .index = idx16 };
    }
    if (raw == 0 or ph.decodeLocalSlot(raw) != null) return error.InvalidArgument;
    const c_idx = try appendConstant(allocator, constants, raw);
    return .{ .kind = .constant, .index = c_idx };
}

fn computeLiveness(allocator: std.mem.Allocator, ops: []CompiledOp, reg_count: u16) PrepareError!void {
    if (reg_count == 0 or ops.len == 0) return;
    var stack_used: [256]bool = @splat(false);
    var heap_used: ?[]bool = null;
    const used_after: []bool = if (reg_count <= 256)
        stack_used[0..reg_count]
    else blk: {
        const buf = allocator.alloc(bool, reg_count) catch return error.OutOfMemory;
        @memset(buf, false);
        heap_used = buf;
        break :blk buf;
    };
    defer if (heap_used) |buf| allocator.free(buf);

    var idx = ops.len;
    while (idx > 0) {
        idx -= 1;
        const op = &ops[idx];
        const writes_dst = op.dst_reg != BatchOp.DISCARD_REG and
            op.opcode != BatchOp.OP_NOP and
            op.opcode != BatchOp.OP_SET_KEY and
            op.opcode != BatchOp.OP_SET_INDEX;
        if (writes_dst) {
            used_after[op.dst_reg] = false;
        }
        var mask: u8 = 0;
        if (op.opcode == BatchOp.OP_CALL or op.opcode == BatchOp.OP_CALL_KEY) {
            var ai: usize = op.argc;
            while (ai > 0) {
                ai -= 1;
                const arg = op.args[ai];
                if (arg.kind == .reg and !used_after[arg.index]) {
                    used_after[arg.index] = true;
                    mask |= @as(u8, 1) << @intCast(2 + ai);
                }
            }
        }
        if (op.this_or_val.kind == .reg and !used_after[op.this_or_val.index]) {
            used_after[op.this_or_val.index] = true;
            mask |= LAST_USE_THIS_OR_VAL;
        }
        if (op.target.kind == .reg and !used_after[op.target.index]) {
            used_after[op.target.index] = true;
            mask |= LAST_USE_TARGET;
        }
        op.last_use_mask = mask;
    }
}

fn detectFusedRecordCall(ops: []const CompiledOp) bool {
    if (ops.len < 2 or ops.len - 2 > MAX_RECORD_FIELDS) return false;
    const first = ops[0];
    if (first.opcode != BatchOp.OP_NEW_OBJECT or first.dst_reg == BatchOp.DISCARD_REG) return false;
    if ((first.flags & BatchOp.FLAG_OUT_LOCAL) != 0) return false;
    const obj_reg = first.dst_reg;
    var i: usize = 1;
    while (i + 1 < ops.len) : (i += 1) {
        const op = ops[i];
        if (op.opcode != BatchOp.OP_SET_KEY or op.dst_reg != BatchOp.DISCARD_REG) return false;
        if ((op.flags & BatchOp.FLAG_OUT_LOCAL) != 0) return false;
        if (op.target.kind != .reg or op.target.index != obj_reg) return false;
        if (op.this_or_val.kind == .reg) return false;
    }
    const last = ops[ops.len - 1];
    if (last.opcode != BatchOp.OP_CALL and last.opcode != BatchOp.OP_CALL_KEY) return false;
    if (last.argc != 1 or last.dst_reg != BatchOp.DISCARD_REG) return false;
    if (last.args[0].kind != .reg or last.args[0].index != obj_reg) return false;
    if (last.target.kind == .reg or last.this_or_val.kind == .reg) return false;
    return true;
}

fn argsAreNonReg(op: CompiledOp) bool {
    for (op.args[0..op.argc]) |a| if (a.kind == .reg) return false;
    return true;
}

fn detectPlanKernel(ops: []const CompiledOp) PlanKernel {
    if (detectFusedRecordCall(ops)) return .record_call_f64;
    if (ops.len == 1) {
        const op = ops[0];
        if ((op.opcode == BatchOp.OP_CALL or op.opcode == BatchOp.OP_CALL_KEY) and
            (op.flags & BatchOp.FLAG_OUT_LOCAL) == 0 and
            op.target.kind != .reg and
            op.this_or_val.kind != .reg and
            argsAreNonReg(op))
        {
            return .call_f64;
        }
    }
    if (ops.len == 2) {
        const op0 = ops[0];
        const op1 = ops[1];
        if ((op0.flags & BatchOp.FLAG_OUT_LOCAL) == 0 and (op1.flags & BatchOp.FLAG_OUT_LOCAL) == 0) {
            if (op0.opcode == BatchOp.OP_GET_KEY and op0.dst_reg != BatchOp.DISCARD_REG and
                op0.target.kind != .reg and
                op1.opcode == BatchOp.OP_CALL and
                op1.target.kind == .reg and op1.target.index == op0.dst_reg and
                op1.this_or_val.kind != .reg and
                argsAreNonReg(op1))
            {
                return .get_key_call_f64;
            }
            if (op0.opcode == BatchOp.OP_SET_KEY and op0.dst_reg == BatchOp.DISCARD_REG and
                op0.target.kind != .reg and op0.this_or_val.kind != .reg and
                (op1.opcode == BatchOp.OP_CALL or op1.opcode == BatchOp.OP_CALL_KEY) and
                op1.target.kind != .reg and op1.this_or_val.kind != .reg and
                argsAreNonReg(op1))
            {
                return .set_key_call_f64;
            }
        }
    }
    return .generic;
}

pub const PrepareError = error{ InvalidArgument, InstanceNotFound, StaleValue, OutOfMemory, Unsupported };

fn statusFromPrepareError(err: PrepareError) c_int {
    return switch (err) {
        error.InvalidArgument => 2,
        error.InstanceNotFound => 4,
        error.StaleValue => 5,
        error.OutOfMemory => 6,
        error.Unsupported => 7,
    };
}

pub fn prepareWithAllocator(
    allocator: std.mem.Allocator,
    instance_id: i32,
    raw_ops: []const BatchOp,
    plan_flags: u32,
) PrepareError!*Plan {
    if (plan_flags != 0 or raw_ops.len == 0) return error.InvalidArgument;
    const inst = instance_map.getInstance(instance_id) orelse return error.InstanceNotFound;
    if (!inst.isPrimaryBackend()) return error.Unsupported;
    if (inst.isTeardownPendingAtomic()) return error.InstanceNotFound;
    const ctx = inst.monoCtx() orelse return error.InstanceNotFound;
    const key_table = property_keys.tableFromOpaque(inst.property_keys);
    const tid: u64 = @intCast(std.Thread.getCurrentId());

    const compiled = allocator.alloc(CompiledOp, raw_ops.len) catch return error.OutOfMemory;
    errdefer allocator.free(compiled);

    var keys_list: std.ArrayList(PreparedKey) = .empty;
    defer keys_list.deinit(allocator);
    errdefer for (keys_list.items) |pk| freePreparedKey(ctx, pk);

    var constants_list: std.ArrayList(u64) = .empty;
    defer constants_list.deinit(allocator);

    var reg_count: u16 = 0;
    var out_locals_needed: u32 = 0;
    var max_local_p: u16 = 0;
    var max_f64_p: u16 = 0;

    for (raw_ops, 0..) |op, idx| {
        const allowed_flags: u8 = if (op.opcode == BatchOp.OP_CALL) (BatchOp.FLAG_OUT_LOCAL | BatchOp.FLAG_SLOPPY_THIS) else BatchOp.FLAG_OUT_LOCAL;
        if ((op.flags & ~allowed_flags) != 0) return error.InvalidArgument;
        if (op.opcode > BatchOp.OP_CALL_KEY) return error.InvalidArgument;
        if ((op.opcode == BatchOp.OP_CALL or op.opcode == BatchOp.OP_CALL_KEY) and op.argc > 4) return error.InvalidArgument;
        if (op.opcode == BatchOp.OP_NOP and (op.flags & BatchOp.FLAG_OUT_LOCAL) != 0) return error.InvalidArgument;
        if ((op.opcode == BatchOp.OP_SET_KEY or op.opcode == BatchOp.OP_SET_INDEX) and (op.flags & BatchOp.FLAG_OUT_LOCAL) != 0) return error.InvalidArgument;
        if (op.dst_reg != BatchOp.DISCARD_REG) {
            if (op.dst_reg >= 4096) return error.InvalidArgument;
            if (op.dst_reg + 1 > reg_count) reg_count = op.dst_reg + 1;
        }
        if ((op.flags & BatchOp.FLAG_OUT_LOCAL) != 0) {
            const needed: u32 = @as(u32, op.out_slot) + 1;
            if (needed > out_locals_needed) out_locals_needed = needed;
        }

        var key_idx: u16 = 0;
        var has_key = false;
        if (op.opcode == BatchOp.OP_GET_KEY or op.opcode == BatchOp.OP_SET_KEY or op.opcode == BatchOp.OP_CALL_KEY) {
            const kt = key_table orelse return error.StaleValue;
            var found_idx: ?u16 = null;
            for (keys_list.items, 0..) |pk, ki| {
                if (pk.raw_handle == op.key) {
                    found_idx = @intCast(ki);
                    break;
                }
            }
            if (found_idx) |fi| {
                key_idx = fi;
            } else {
                const pin = property_keys.pinInTable(kt, op.key) orelse return error.StaleValue;
                defer pin.unpin(ctx);
                const pk = retainPreparedKey(ctx, pin.backend_key, op.key);
                key_idx = std.math.cast(u16, keys_list.items.len) orelse {
                    freePreparedKey(ctx, pk);
                    return error.OutOfMemory;
                };
                keys_list.append(allocator, pk) catch {
                    freePreparedKey(ctx, pk);
                    return error.OutOfMemory;
                };
            }
            has_key = true;
        }

        var c_op = CompiledOp{
            .opcode = op.opcode,
            .argc = op.argc,
            .flags = op.flags,
            .aux = op.aux,
            .dst_reg = op.dst_reg,
            .out_slot = op.out_slot,
            .key_idx = key_idx,
            .has_key = has_key,
        };
        if (op.opcode >= BatchOp.OP_GET_KEY) {
            c_op.target = try compileOperand(allocator, &constants_list, op.target, (op.reg_mask & BatchOp.REG_TARGET) != 0, &reg_count, &max_local_p, &max_f64_p);
        }
        if (op.opcode == BatchOp.OP_SET_KEY or op.opcode == BatchOp.OP_SET_INDEX or op.opcode == BatchOp.OP_CALL) {
            c_op.this_or_val = try compileOperand(allocator, &constants_list, op.this_or_val, (op.reg_mask & BatchOp.REG_THIS) != 0, &reg_count, &max_local_p, &max_f64_p);
        }
        if (op.opcode == BatchOp.OP_CALL or op.opcode == BatchOp.OP_CALL_KEY) {
            var ai: usize = 0;
            while (ai < op.argc) : (ai += 1) {
                const bit: u8 = @as(u8, 1) << @intCast(2 + ai);
                c_op.args[ai] = try compileOperand(allocator, &constants_list, op.args[ai], (op.reg_mask & bit) != 0, &reg_count, &max_local_p, &max_f64_p);
            }
        }
        compiled[idx] = c_op;
    }

    try computeLiveness(allocator, compiled, reg_count);

    const kernel = detectPlanKernel(compiled);

    const keys_owned = allocator.dupe(PreparedKey, keys_list.items) catch return error.OutOfMemory;
    keys_list.clearRetainingCapacity();
    errdefer {
        for (keys_owned) |pk| freePreparedKey(ctx, pk);
        allocator.free(keys_owned);
    }

    const constants_owned: []u64 = if (constants_list.items.len == 0)
        &.{}
    else
        allocator.dupe(u64, constants_list.items) catch return error.OutOfMemory;
    errdefer if (constants_owned.len != 0) allocator.free(constants_owned);

    const plan = allocator.create(Plan) catch return error.OutOfMemory;
    errdefer allocator.destroy(plan);
    plan.* = .{
        .instance_id = instance_id,
        .generation = inst.generation,
        .owner_thread_id = tid,
        .allocator = allocator,
        .inst = inst,
        .ctx = ctx,
        .keys = keys_owned,
        .constants = constants_owned,
        .ops = compiled,
        .reg_count = reg_count,
        .out_locals_needed = out_locals_needed,
        .local_param_count = max_local_p,
        .f64_param_count = max_f64_p,
        .fused_record_call = kernel == .record_call_f64,
        .kernel = kernel,
    };

    plan_list_mu.lock();
    if (inst.isTeardownPendingAtomic() or inst.generation != plan.generation) {
        plan_list_mu.unlock();
        return error.InstanceNotFound;
    }
    const head_ptr: *?*Plan = @ptrCast(@alignCast(&inst.prepared_plans_head));
    plan.next = head_ptr.*;
    if (head_ptr.*) |h| h.prev = plan;
    head_ptr.* = plan;
    plan_list_mu.unlock();
    return plan;
}

pub fn prepare(instance_id: i32, raw_ops: []const BatchOp, plan_flags: u32, out_plan: *?*Plan) c_int {
    out_plan.* = null;
    if (plan_flags != 0 or raw_ops.len == 0) return 2;
    const inst = instance_map.getInstance(instance_id) orelse return 4;
    out_plan.* = prepareWithAllocator(inst.allocator, instance_id, raw_ops, plan_flags) catch |err| return statusFromPrepareError(err);
    return 0;
}

fn freePlanStruct(plan: *Plan) void {
    const alloc = plan.allocator;
    alloc.free(plan.keys);
    if (plan.constants.len != 0) alloc.free(plan.constants);
    alloc.free(plan.ops);
    alloc.destroy(plan);
}

pub fn retainPlanForExec(plan: *Plan, instance_id: i32, generation: u64) bool {
    plan_list_mu.lock();
    defer plan_list_mu.unlock();
    if (plan.keys_released or plan.destroy_requested or plan.instance_id != instance_id or plan.generation != generation) return false;
    plan.active_execs += 1;
    return true;
}

pub fn releasePlanFromExec(plan: *Plan) void {
    var should_free = false;
    plan_list_mu.lock();
    std.debug.assert(plan.active_execs > 0);
    plan.active_execs -= 1;
    if (plan.destroy_requested and plan.active_execs == 0) {
        if (!plan.keys_released) releasePlanKeysLocked(plan);
        should_free = true;
    }
    plan_list_mu.unlock();
    if (should_free) freePlanStruct(plan);
}

pub fn destroy(plan_opt: ?*Plan) void {
    const plan = plan_opt orelse return;
    var should_free = false;
    plan_list_mu.lock();
    if (!plan.keys_released) {
        unlinkPlanLocked(plan);
    }
    plan.destroy_requested = true;
    if (plan.active_execs == 0) {
        if (!plan.keys_released) releasePlanKeysLocked(plan);
        should_free = true;
    }
    plan_list_mu.unlock();
    if (should_free) freePlanStruct(plan);
}

pub inline fn backendValueFromF64(ctx: ActiveEngine.Context, v: f64) ActiveEngine.Value {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            return .{ .u = .{ .float64 = v }, .tag = m.qjs.JS_TAG_FLOAT64 };
        }
        return m.qjs.JS_NewFloat64(ctx, v);
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const jsc_val = @import("../backend/jsc/value.zig");
        if (comptime @sizeOf(usize) == 8) if (jsc_val.hasVerifiedNanBox()) return jsc_val.nanBoxDouble(v);
        return @import("../backend/jsc.zig").jsc.JSValueMakeNumber(@ptrCast(ctx), v);
    }
    unreachable;
}

pub inline fn backendValueToF64(ctx: ActiveEngine.Context, raw: ActiveEngine.Value, out: *f64) c_int {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (raw.tag == m.qjs.JS_TAG_INT) {
                out.* = @floatFromInt(ph.qjsInt32FromVal(raw));
                return 0;
            }
            if (raw.tag == m.qjs.JS_TAG_FLOAT64) {
                out.* = raw.u.float64;
                return 0;
            }
            return 2;
        }
    } else if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const jsc_val = @import("../backend/jsc/value.zig");
        if ((comptime @sizeOf(usize) == 8) and jsc_val.hasVerifiedNanBox()) {
            if (jsc_val.decodeVerifiedPrimitive(raw)) |prim| switch (prim) {
                .int32 => |i| {
                    out.* = @floatFromInt(i);
                    return 0;
                },
                .float64 => |d| {
                    out.* = d;
                    return 0;
                },
                else => return 2,
            };
            return 2;
        }
    }
    if (!ActiveEngine.isNumber(ctx, raw)) return 2;
    out.* = ActiveEngine.toFloat64(ctx, raw) orelse return 2;
    return 0;
}

pub inline fn isUndefinedConstant(constants: []const u64, opnd: CompactOperand) bool {
    return opnd.kind == .constant and constants[opnd.index] == 0xFFFA_0000_0000_0000;
}

pub inline fn resolveCompiledOperand(
    frame: *ph.LocalFrame,
    regs: []const BatchReg,
    constants: []const u64,
    opnd: CompactOperand,
    local_params: []const u64,
    f64_params: []const f64,
    out_val: *ActiveEngine.Value,
    out_is_obj: *bool,
    out_needs_free: *bool,
) c_int {
    return switch (opnd.kind) {
        .reg => ph.resolveBatchFast(frame, regs, true, opnd.index, out_val, out_is_obj, out_needs_free),
        .param_f64 => blk: {
            out_val.* = backendValueFromF64(frame.ctx, f64_params[opnd.index]);
            out_is_obj.* = false;
            out_needs_free.* = false;
            break :blk 0;
        },
        .param_local => ph.resolveBatchFast(frame, regs, false, local_params[opnd.index], out_val, out_is_obj, out_needs_free),
        .constant => ph.resolveBatchFast(frame, regs, false, constants[opnd.index], out_val, out_is_obj, out_needs_free),
        .none => 2,
    };
}

pub fn validateAndEnterPlan(
    scope: u64,
    plan_opt: ?*Plan,
    local_params_ptr: ?[*]const u64,
    local_param_count: usize,
    f64_params_ptr: ?[*]const f64,
    f64_param_count: usize,
    out_locals_len: usize,
    out_completed: ?*usize,
    out_exception: *u64,
) union(enum) { ok: struct { frame: *ph.LocalFrame, plan: *Plan, op_flags: u32, lp: []const u64, fp: []const f64 }, err: c_int } {
    out_exception.* = 0;
    if (out_completed) |c| c.* = 0;
    const plan = plan_opt orelse return .{ .err = 2 };
    if (local_params_ptr == null and local_param_count != 0) return .{ .err = 2 };
    if (f64_params_ptr == null and f64_param_count != 0) return .{ .err = 2 };
    const frame = ph.findActiveScope(scope) orelse return .{ .err = 5 };
    var op_flags: u32 = 0;
    const status = ph.checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return .{ .err = status };
    if (!retainPlanForExec(plan, frame.instance_id, frame.engine_generation)) return .{ .err = 5 };
    if (local_param_count < plan.local_param_count or f64_param_count < plan.f64_param_count or out_locals_len < plan.out_locals_needed) {
        releasePlanFromExec(plan);
        return .{ .err = 2 };
    }
    const lp = if (local_param_count == 0) &[_]u64{} else local_params_ptr.?[0..local_param_count];
    const fp = if (f64_param_count == 0) &[_]f64{} else f64_params_ptr.?[0..f64_param_count];
    return .{ .ok = .{ .frame = frame, .plan = plan, .op_flags = op_flags, .lp = lp, .fp = fp } };
}

pub fn execPlan(
    scope: u64,
    plan_opt: ?*Plan,
    local_params_ptr: ?[*]const u64,
    local_param_count: usize,
    f64_params_ptr: ?[*]const f64,
    f64_param_count: usize,
    out_locals_ptr: ?[*]u64,
    out_locals_len: usize,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    if (out_locals_ptr == null and out_locals_len != 0) {
        out_exception.* = 0;
        if (out_completed) |c| c.* = 0;
        return 2;
    }
    const entered = switch (validateAndEnterPlan(scope, plan_opt, local_params_ptr, local_param_count, f64_params_ptr, f64_param_count, out_locals_len, out_completed, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer releasePlanFromExec(entered.plan);
    var empty_locals = [_]u64{};
    const out_locals = if (out_locals_ptr) |p| p[0..out_locals_len] else &empty_locals;
    return exec_mod.execPlanGeneric(entered.frame, entered.op_flags, entered.plan, entered.lp, entered.fp, out_locals, null, out_completed, out_exception);
}

pub fn execPlanF64(
    scope: u64,
    plan_opt: ?*Plan,
    local_params_ptr: ?[*]const u64,
    local_param_count: usize,
    f64_params_ptr: ?[*]const f64,
    f64_param_count: usize,
    out_value: *f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    out_value.* = 0;
    const entered = switch (validateAndEnterPlan(scope, plan_opt, local_params_ptr, local_param_count, f64_params_ptr, f64_param_count, 0, out_completed, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer releasePlanFromExec(entered.plan);
    return switch (entered.plan.kernel) {
        .record_call_f64 => fused_mod.execFusedRecordPlanF64(entered.frame, entered.op_flags, entered.plan, entered.lp, entered.fp, out_value, out_completed, out_exception),
        .call_f64 => fused_mod.execFusedCallPlanF64(entered.frame, entered.op_flags, entered.plan, entered.lp, entered.fp, out_value, out_completed, out_exception),
        .get_key_call_f64 => fused_mod.execFusedGetKeyCallPlanF64(entered.frame, entered.op_flags, entered.plan, entered.lp, entered.fp, out_value, out_completed, out_exception),
        .set_key_call_f64 => fused_mod.execFusedSetKeyCallPlanF64(entered.frame, entered.op_flags, entered.plan, entered.lp, entered.fp, out_value, out_completed, out_exception),
        .generic => blk: {
            var empty_locals = [_]u64{};
            break :blk exec_mod.execPlanGeneric(entered.frame, entered.op_flags, entered.plan, entered.lp, entered.fp, &empty_locals, out_value, out_completed, out_exception);
        },
    };
}

pub fn execPlanManyF64(
    scope: u64,
    plan_opt: ?*Plan,
    local_params_ptr: ?[*]const u64,
    local_param_count: usize,
    f64_params_ptr: ?[*]const f64,
    run_count: usize,
    f64_stride: usize,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    return fused_mod.execPlanManyF64(scope, plan_opt, local_params_ptr, local_param_count, f64_params_ptr, run_count, f64_stride, out_last, out_completed, out_exception);
}
