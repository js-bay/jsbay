//! Fused zero-marshaling host numeric record and call batches (`recordCallF64`, `recordCallManyF64`, `callManyF64`).

const std = @import("std");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const api_backend = @import("api_backend.zig");
const property_keys = @import("property_keys.zig");
const local_scope = @import("local_scope.zig");
const hyper_value = @import("hyper_value");

const ActiveEngine = backend.ActiveEngine;
const ph = local_scope.plan_host;

pub const MAX_RECORD_FIELDS: usize = 16;
pub const MAX_CALL_MANY_ARGC: usize = 8;

inline fn checkStepAbort(
    frame: *ph.LocalFrame,
    completed: usize,
    out_completed: ?*usize,
    out_exception: *u64,
) ?c_int {
    const cur_flags = frame.inst.op_flags.load(.acquire);
    if (frame.reclaiming or (cur_flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or frame.inst.generation != frame.engine_generation) {
        if (out_completed) |c| c.* = completed;
        return 4;
    }
    if (frame.in_turn) {
        const ts = frame.turn_state orelse {
            if (out_completed) |c| c.* = completed;
            return 4;
        };
        if (ts.terminated) {
            if (out_completed) |c| c.* = completed;
            return ph.OpExecution.beginTurnTerminatedSlow(frame, ts, out_exception);
        }
        if ((cur_flags & instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
            if (ts.control_state) |ctrl| if (runtime_control.shouldAbortFast(ctrl)) {
                if (out_completed) |c| c.* = completed;
                return ph.OpExecution.beginTurnAbortedSlow(frame, ts, out_exception);
            };
        }
    }
    return null;
}

inline fn backendValueFromF64(ctx: ActiveEngine.Context, v: f64) ActiveEngine.Value {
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

inline fn backendValueToF64(ctx: ActiveEngine.Context, raw: ActiveEngine.Value, out: *f64) c_int {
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

const JscCallDispatch = struct {
    const m_jsc = if (backend.isJscApiBackend(backend.active_backend)) @import("../backend/jsc.zig") else struct {
        pub const jsc = struct {
            pub const JSObjectRef = ?*anyopaque;
        };
    };
    fn_obj: m_jsc.jsc.JSObjectRef = null,
    direct_this: m_jsc.jsc.JSObjectRef = null,
    use_call_fn: bool = false,
};

fn resolveJscCallDispatch(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    fn_op: ph.ResolvedOperand,
    this_op: ph.ResolvedOperand,
    this_is_undef: bool,
    sloppy_this: bool,
    out_exception: *u64,
) union(enum) { ok: JscCallDispatch, err: c_int } {
    if (comptime !backend.isJscApiBackend(backend.active_backend)) return .{ .ok = .{} };
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    if (!fn_op.is_obj and (fn_op.val == null or !m.jsc.JSValueIsObject(ctx_ref, fn_op.val))) {
        return .{ .err = ph.finishTypeError(frame, op_exec, "value is not callable", out_exception) };
    }
    const fn_obj: m.jsc.JSObjectRef = @ptrCast(@constCast(fn_op.val));
    if (sloppy_this and (this_is_undef or (!this_op.is_obj and (this_op.val == null or m.jsc.JSValueIsUndefined(ctx_ref, this_op.val))))) {
        return .{ .ok = .{ .fn_obj = fn_obj, .direct_this = null, .use_call_fn = false } };
    }
    if (!this_is_undef and (this_op.is_obj or (this_op.val != null and m.jsc.JSValueIsObject(ctx_ref, this_op.val)))) {
        return .{ .ok = .{ .fn_obj = fn_obj, .direct_this = @ptrCast(@constCast(this_op.val)), .use_call_fn = false } };
    }
    return .{ .ok = .{ .fn_obj = fn_obj, .direct_this = null, .use_call_fn = true } };
}

inline fn callAndExtractOptionalF64(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    fn_val: ActiveEngine.Value,
    this_val: ActiveEngine.Value,
    jsc_dispatch: JscCallDispatch,
    arg_vals: []const ActiveEngine.Value,
    out_value: ?*f64,
    out_exception: *u64,
) c_int {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const argv_ptr: ?[*]m.qjs.JSValue = if (arg_vals.len == 0) null else @ptrCast(@constCast(arg_vals.ptr));
        const raw = m.qjs.JS_Call(frame.ctx, fn_val, this_val, @intCast(arg_vals.len), argv_ptr);
        if (m.c_api.jsIsException(raw)) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
        defer ActiveEngine.freeValue(frame.ctx, raw);
        if (out_value) |dst| return backendValueToF64(frame.ctx, raw, dst);
        return 0;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        var ret: m.jsc.JSValueRef = null;
        if (!jsc_dispatch.use_call_fn) {
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, jsc_dispatch.fn_obj, jsc_dispatch.direct_this, arg_vals.len, if (arg_vals.len == 0) null else arg_vals.ptr, &exc);
        } else {
            const call_fn = frame.getJscCallFn() orelse return 6;
            var s_args: [1 + MAX_CALL_MANY_ARGC]m.jsc.JSValueRef = undefined;
            s_args[0] = this_val;
            for (arg_vals, 0..) |a, ai| s_args[1 + ai] = a;
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, jsc_dispatch.fn_obj, 1 + arg_vals.len, &s_args, &exc);
        }
        if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
        if (out_value) |dst| return backendValueToF64(frame.ctx, ret, dst);
        return 0;
    }
    return 7;
}

inline fn buildAndCallRecordRow(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    fn_val: ActiveEngine.Value,
    this_val: ActiveEngine.Value,
    jsc_dispatch: JscCallDispatch,
    pins: []const property_keys.KeyPin,
    row_values: []const f64,
    run_i: usize,
    out_completed: ?*usize,
    out_value: ?*f64,
    out_exception: *u64,
) c_int {
    const obj = blk: {
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            break :blk switch (api_backend.newObject(frame.ctx)) {
                .ok => |v| v,
                .exception => |e| return ph.finishBatchOpFailure(frame, op_exec, e, null, out_exception),
                .out_of_memory => return 6,
            };
        }
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            break :blk @import("../backend/jsc.zig").jsc.JSObjectMake(@ptrCast(frame.ctx), null, null) orelse return 6;
        }
        return 7;
    };
    defer if (comptime backend.isQuickJsApiBackend(backend.active_backend)) ActiveEngine.freeValue(frame.ctx, obj);

    for (pins, 0..) |pin, fi| {
        if (fi > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |st| return st;
        const val = backendValueFromF64(frame.ctx, row_values[fi]);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            if (m.qjs.JS_SetProperty(frame.ctx, obj, @intCast(pin.backend_key.atom), val) < 0) {
                return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), null, out_exception);
            }
        } else {
            const m = @import("../backend/jsc.zig");
            var exc: m.jsc.JSValueRef = null;
            m.jsc.JSObjectSetProperty(@ptrCast(frame.ctx), @ptrCast(@constCast(obj)), @ptrFromInt(pin.backend_key.jsc_str), val, 0, &exc);
            if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
        }
    }
    if (pins.len > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |st| return st;

    const args_buf = [_]ActiveEngine.Value{obj};
    return callAndExtractOptionalF64(frame, op_exec, fn_val, this_val, jsc_dispatch, &args_buf, out_value, out_exception);
}

pub fn localRecordCallF64(
    scope: u64,
    fn_local: u64,
    this_local: u64,
    keys_ptr: ?[*]const u64,
    values_ptr: ?[*]const f64,
    field_count: usize,
    call_flags: u32,
    out_value: *f64,
    out_exception: *u64,
) c_int {
    var done: usize = 0;
    return localRecordCallManyF64(scope, fn_local, this_local, keys_ptr, field_count, values_ptr, 1, field_count, call_flags, out_value, &done, out_exception);
}

pub fn localRecordCallManyF64(
    scope: u64,
    fn_local: u64,
    this_local: u64,
    keys_ptr: ?[*]const u64,
    field_count: usize,
    values_ptr: ?[*]const f64,
    run_count: usize,
    f64_stride: usize,
    call_flags: u32,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    out_exception.* = 0;
    if (out_last) |o| o.* = 0;
    if (out_completed) |c| c.* = 0;
    if ((call_flags & ~local_scope.CALL_FLAG_SLOPPY_THIS) != 0) return 2;
    if (field_count > MAX_RECORD_FIELDS or f64_stride < field_count) return 2;
    if (field_count != 0 and keys_ptr == null) return 2;
    const total_vals = std.math.mul(usize, run_count, f64_stride) catch return 2;
    if (run_count != 0 and field_count != 0 and (values_ptr == null or total_vals == 0)) return 2;
    if (run_count == 0) return 0;

    const frame = ph.findActiveScope(scope) orelse return 5;
    var op_flags: u32 = 0;
    const status = ph.checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return status;
    const kt = if (field_count == 0) null else (property_keys.tableFromOpaque(frame.inst.property_keys) orelse return 5);
    const fn_op = switch (ph.resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer ph.freeOperand(frame.ctx, fn_op);
    const this_is_undef = this_local == hyper_value.VAL_UNDEFINED.raw;
    const this_op: ph.ResolvedOperand = if (this_is_undef)
        .{ .val = ph.defaultUndefinedBackendValue(frame.ctx) }
    else switch (ph.resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer if (!this_is_undef) ph.freeOperand(frame.ctx, this_op);

    var pins: [MAX_RECORD_FIELDS]property_keys.KeyPin = undefined;
    var pinned: usize = 0;
    defer while (pinned > 0) {
        pinned -= 1;
        pins[pinned].unpin(frame.ctx);
    };
    while (pinned < field_count) : (pinned += 1) {
        pins[pinned] = property_keys.pinInTable(kt.?, keys_ptr.?[pinned]) orelse return 5;
    }

    var op_exec = switch (ph.OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    const sloppy = (call_flags & local_scope.CALL_FLAG_SLOPPY_THIS) != 0;
    const jsc_dispatch = switch (resolveJscCallDispatch(frame, &op_exec, fn_op, this_op, this_is_undef, sloppy, out_exception)) {
        .ok => |d| d,
        .err => |st| return st,
    };

    const active_pins = pins[0..field_count];
    var run_i: usize = 0;
    while (run_i < run_count) : (run_i += 1) {
        if (run_i > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |st| return st;
        const row_vals = if (field_count == 0) &[_]f64{} else values_ptr.?[run_i * f64_stride ..][0..field_count];
        const dst = if (run_i + 1 == run_count) out_last else null;
        const rc = buildAndCallRecordRow(frame, &op_exec, fn_op.val, this_op.val, jsc_dispatch, active_pins, row_vals, run_i, out_completed, dst, out_exception);
        if (rc != 0) {
            if (out_completed) |c| c.* = run_i;
            return rc;
        }
    }

    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = run_count;
        return 4;
    }
    if (out_completed) |c| c.* = run_count;
    return 0;
}

pub fn localCallManyF64(
    scope: u64,
    fn_local: u64,
    this_local: u64,
    args_ptr: ?[*]const f64,
    call_count: usize,
    argc_per_call: usize,
    call_flags: u32,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    out_exception.* = 0;
    if (out_last) |o| o.* = 0;
    if (out_completed) |c| c.* = 0;
    if ((call_flags & ~local_scope.CALL_FLAG_SLOPPY_THIS) != 0) return 2;
    if (argc_per_call > MAX_CALL_MANY_ARGC) return 2;
    _ = std.math.mul(usize, call_count, argc_per_call) catch return 2;
    if (call_count != 0 and argc_per_call != 0 and args_ptr == null) return 2;
    if (call_count == 0) return 0;

    const frame = ph.findActiveScope(scope) orelse return 5;
    var op_flags: u32 = 0;
    const status = ph.checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return status;
    const fn_op = switch (ph.resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer ph.freeOperand(frame.ctx, fn_op);
    const this_is_undef = this_local == hyper_value.VAL_UNDEFINED.raw;
    const this_op: ph.ResolvedOperand = if (this_is_undef)
        .{ .val = ph.defaultUndefinedBackendValue(frame.ctx) }
    else switch (ph.resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer if (!this_is_undef) ph.freeOperand(frame.ctx, this_op);

    var op_exec = switch (ph.OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    const sloppy = (call_flags & local_scope.CALL_FLAG_SLOPPY_THIS) != 0;
    const jsc_dispatch = switch (resolveJscCallDispatch(frame, &op_exec, fn_op, this_op, this_is_undef, sloppy, out_exception)) {
        .ok => |d| d,
        .err => |st| return st,
    };

    var call_i: usize = 0;
    while (call_i < call_count) : (call_i += 1) {
        if (call_i > 0) if (checkStepAbort(frame, call_i, out_completed, out_exception)) |st| return st;
        const base = call_i * argc_per_call;
        var arg_vals: [MAX_CALL_MANY_ARGC]ActiveEngine.Value = undefined;
        for (0..argc_per_call) |ai| {
            arg_vals[ai] = backendValueFromF64(frame.ctx, args_ptr.?[base + ai]);
        }
        const dst = if (call_i + 1 == call_count) out_last else null;
        const rc = callAndExtractOptionalF64(frame, &op_exec, fn_op.val, this_op.val, jsc_dispatch, arg_vals[0..argc_per_call], dst, out_exception);
        if (rc != 0) {
            if (out_completed) |c| c.* = call_i;
            return rc;
        }
    }

    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = call_count;
        return 4;
    }
    if (out_completed) |c| c.* = call_count;
    return 0;
}
