//! Fused zero-marshaling host numeric record and call batches (`recordCallF64`, `recordCallManyF64`, `callManyF64`).

const std = @import("std");
const backend_native = @import("../backend.zig").native;
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const api_backend = @import("api_backend.zig");
const property_keys = @import("property_keys.zig");
const local_scope = @import("local_scope.zig");
const hyper_value = @import("js_value.zig");

const ActiveEngine = backend.ActiveEngine;
const ph = local_scope.plan_host;
const ScopeError = local_scope.ScopeError;

pub const MAX_RECORD_FIELDS: usize = 16;
pub const MAX_CALL_MANY_ARGC: usize = 8;

noinline fn checkStepAbortSlow(
    frame: *ph.LocalFrame,
    cur_flags: u32,
    completed: usize,
    out_completed: ?*usize,
    out_exception: *u64,
) ?ScopeError {
    @branchHint(.cold);
    if (frame.reclaiming or (cur_flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or frame.inst.generation != frame.engine_generation) {
        if (out_completed) |c| c.* = completed;
        return error.InstanceNotFound;
    }
    if (frame.in_turn) {
        const ts = frame.turn_state orelse {
            if (out_completed) |c| c.* = completed;
            return error.InstanceNotFound;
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

inline fn checkStepAbort(
    frame: *ph.LocalFrame,
    completed: usize,
    out_completed: ?*usize,
    out_exception: *u64,
) ?ScopeError {
    const cur_flags = frame.inst.op_flags.load(.acquire);
    if (cur_flags == 0 and !frame.reclaiming and frame.inst.generation == frame.engine_generation) {
        if (!frame.in_turn) return null;
        if (frame.turn_state) |ts| {
            if (!ts.terminated) return null;
        }
    }
    return checkStepAbortSlow(frame, cur_flags, completed, out_completed, out_exception);
}

inline fn checkStepAbortHoisted(
    frame: *ph.LocalFrame,
    inst: *const instance_map.EngineInstance,
    engine_gen: u64,
    in_turn: bool,
    ts: ?*local_scope.TurnState,
    completed: usize,
    out_completed: ?*usize,
    out_exception: *u64,
) ?ScopeError {
    const cur_flags = inst.op_flags.load(.acquire);
    if (cur_flags == 0 and !frame.reclaiming and inst.generation == engine_gen) {
        if (!in_turn) return null;
        if (ts) |turn_s| {
            if (!turn_s.terminated) return null;
        }
    }
    return checkStepAbortSlow(frame, cur_flags, completed, out_completed, out_exception);
}

const AbortBridgeCtx = struct {
    frame: *ph.LocalFrame,
    run_i: usize,
    out_completed: ?*usize,
};

fn bridgeAbortCheck(raw: ?*anyopaque) callconv(.c) bool {
    const ctx: *const AbortBridgeCtx = @ptrCast(@alignCast(raw orelse return true));
    const cur_flags = ctx.frame.inst.op_flags.load(.acquire);
    if (ctx.frame.reclaiming or (cur_flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or ctx.frame.inst.generation != ctx.frame.engine_generation) {
        if (ctx.out_completed) |c| c.* = ctx.run_i;
        return true;
    }
    if (ctx.frame.in_turn) {
        const ts = ctx.frame.turn_state orelse {
            if (ctx.out_completed) |c| c.* = ctx.run_i;
            return true;
        };
        if (ts.terminated) {
            if (ctx.out_completed) |c| c.* = ctx.run_i;
            return true;
        }
        if ((cur_flags & instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
            if (ts.control_state) |ctrl| if (runtime_control.shouldAbortFast(ctrl)) {
                if (ctx.out_completed) |c| c.* = ctx.run_i;
                return true;
            };
        }
    }
    return false;
}

inline fn finishBridgeF64Result(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    status: c_int,
    val: f64,
    exc: ActiveEngine.Value,
    run_i: usize,
    out_completed: ?*usize,
    out_value: ?*f64,
    out_exception: *u64,
) ScopeError!void {
    switch (status) {
        0 => {
            if (out_value) |dst| dst.* = val;
            return;
        },
        1 => {
            if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
            op_exec.abortEarly();
            return error.OutOfMemory;
        },
        2 => {
            op_exec.abortEarly();
            return error.InvalidArgument;
        },
        4 => {
            if (checkStepAbort(frame, run_i, out_completed, out_exception)) |abort_err| return abort_err;
            return error.InstanceNotFound;
        },
        else => {
            op_exec.abortEarly();
            return error.OutOfMemory;
        },
    }
}

inline fn qjsFreeValueFast(ctx: ActiveEngine.Context, val: ActiveEngine.Value) void {
    const m = backend.ActiveEngineModule;
    if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag")) {
        // In QuickJS and QuickJS-NG, all reference-counted tags are strictly negative (JS_TAG_FIRST..=-1).
        if (val.tag >= 0) return;
    }
    ActiveEngine.freeValue(ctx, val);
}

inline fn backendValueFromF64Bulk(ctx: ActiveEngine.Context, v: f64) ActiveEngine.Value {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            return .{ .u = .{ .float64 = v }, .tag = m.qjs.JS_TAG_FLOAT64 };
        }
        return m.qjs.JS_NewFloat64(ctx, v);
    }
    return backendValueFromF64(ctx, v);
}

inline fn backendValueFromF64(ctx: ActiveEngine.Context, v: f64) ActiveEngine.Value {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64") and @hasField(m.qjs.JSValueUnion, "int32")) {
            if (v >= -2147483648.0 and v <= 2147483647.0) {
                const i: i32 = @intFromFloat(v);
                if (@as(f64, @floatFromInt(i)) == v and @as(u64, @bitCast(v)) != @as(u64, @bitCast(@as(f64, -0.0)))) {
                    return .{ .u = .{ .int32 = i }, .tag = m.qjs.JS_TAG_INT };
                }
            }
            return .{ .u = .{ .float64 = v }, .tag = m.qjs.JS_TAG_FLOAT64 };
        }
        return m.qjs.JS_NewFloat64(ctx, v);
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const jsc_val = backend_native.jsc_value;
        if (comptime @sizeOf(usize) == 8) if (jsc_val.hasVerifiedNanBox()) return jsc_val.nanBoxDouble(v);
        return backend_native.jsc.jsc.JSValueMakeNumber(@ptrCast(ctx), v);
    }
    if (comptime backend.active_backend == .escargot) {
        return ActiveEngine.newFloat64Val(ctx, v);
    }
    if (comptime backend.isHermesBackend(backend.active_backend)) {
        return backend_native.hermes.hermes_new_float64(ctx, v);
    }
    unreachable;
}

inline fn backendValueToF64(ctx: ActiveEngine.Context, raw: ActiveEngine.Value, out: *f64) ScopeError!void {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (raw.tag == m.qjs.JS_TAG_INT) {
                out.* = @floatFromInt(ph.qjsInt32FromVal(raw));
                return;
            }
            if (raw.tag == m.qjs.JS_TAG_FLOAT64) {
                out.* = raw.u.float64;
                return;
            }
            return error.InvalidArgument;
        }
    } else if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const jsc_val = backend_native.jsc_value;
        if ((comptime @sizeOf(usize) == 8) and jsc_val.hasVerifiedNanBox()) {
            if (jsc_val.decodeVerifiedPrimitive(raw)) |prim| switch (prim) {
                .int32 => |i| {
                    out.* = @floatFromInt(i);
                    return;
                },
                .float64 => |d| {
                    out.* = d;
                    return;
                },
                else => return error.InvalidArgument,
            };
            return error.InvalidArgument;
        }
    }
    if (!ActiveEngine.isNumber(ctx, raw)) return error.InvalidArgument;
    out.* = ActiveEngine.toFloat64(ctx, raw) orelse return error.InvalidArgument;
}

const JscCallDispatch = struct {
    const m_jsc = if (backend.isJscApiBackend(backend.active_backend)) backend_native.jsc else struct {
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
) ScopeError!JscCallDispatch {
    if (comptime !backend.isJscApiBackend(backend.active_backend)) return .{};
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    if (!fn_op.is_obj and (fn_op.val == null or !m.jsc.JSValueIsObject(ctx_ref, fn_op.val))) {
        return ph.finishTypeError(frame, op_exec, "value is not callable", out_exception);
    }
    const fn_obj: m.jsc.JSObjectRef = @ptrCast(@constCast(fn_op.val));
    if (sloppy_this and (this_is_undef or (!this_op.is_obj and (this_op.val == null or m.jsc.JSValueIsUndefined(ctx_ref, this_op.val))))) {
        return .{ .fn_obj = fn_obj, .direct_this = null, .use_call_fn = false };
    }
    if (!this_is_undef and (this_op.is_obj or (this_op.val != null and m.jsc.JSValueIsObject(ctx_ref, this_op.val)))) {
        return .{ .fn_obj = fn_obj, .direct_this = @ptrCast(@constCast(this_op.val)), .use_call_fn = false };
    }
    return .{ .fn_obj = fn_obj, .direct_this = null, .use_call_fn = true };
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
) ScopeError!void {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const argv_ptr: ?[*]m.qjs.JSValue = if (arg_vals.len == 0) null else @ptrCast(@constCast(arg_vals.ptr));
        const raw = m.qjs.JS_Call(frame.ctx, fn_val, this_val, @intCast(arg_vals.len), argv_ptr);
        if (m.c_api.jsIsException(raw)) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
        defer qjsFreeValueFast(frame.ctx, raw);
        if (out_value) |dst| return backendValueToF64(frame.ctx, raw, dst);
        return;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = backend_native.jsc;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        var ret: m.jsc.JSValueRef = null;
        if (!jsc_dispatch.use_call_fn) {
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, jsc_dispatch.fn_obj, jsc_dispatch.direct_this, arg_vals.len, if (arg_vals.len == 0) null else arg_vals.ptr, &exc);
        } else {
            const call_fn = frame.getJscCallFn() orelse return error.OutOfMemory;
            var s_args: [1 + MAX_CALL_MANY_ARGC]m.jsc.JSValueRef = undefined;
            s_args[0] = this_val;
            for (arg_vals, 0..) |a, ai| s_args[1 + ai] = a;
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, jsc_dispatch.fn_obj, 1 + arg_vals.len, &s_args, &exc);
        }
        if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
        if (out_value) |dst| return backendValueToF64(frame.ctx, ret, dst);
        return;
    }
    if (comptime backend.active_backend == .escargot) {
        const c = backend_native.escargot;
        const r = c.escargot_call_result(frame.ctx, fn_val, this_val, if (arg_vals.len == 0) null else arg_vals.ptr, arg_vals.len);
        if (r.exception != null) return ph.finishBatchOpFailure(frame, op_exec, r.exception, null, out_exception);
        // A successful undefined result is a retained undefined value; two null pointers mean the bridge could not allocate.
        if (r.value == null) return error.OutOfMemory;
        defer ActiveEngine.freeValue(frame.ctx, r.value);
        if (out_value) |dst| {
            if (r.value == null or ActiveEngine.isUndefined(frame.ctx, r.value)) return error.InvalidArgument;
            return backendValueToF64(frame.ctx, r.value, dst);
        }
        return;
    }
    if (comptime backend.isHermesBackend(backend.active_backend)) {
        const hc = backend_native.hermes;
        const r = hc.hermes_call_result(frame.ctx, fn_val, this_val, if (arg_vals.len == 0) null else arg_vals.ptr, arg_vals.len);
        if (r.exception != null) return ph.finishBatchOpFailure(frame, op_exec, r.exception, null, out_exception);
        if (r.value == null) return error.OutOfMemory;
        defer ActiveEngine.freeValue(frame.ctx, r.value);
        if (out_value) |dst| {
            if (ActiveEngine.isUndefined(frame.ctx, r.value)) return error.InvalidArgument;
            return backendValueToF64(frame.ctx, r.value, dst);
        }
        return;
    }
    return error.Unsupported;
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
) ScopeError!void {
    const obj = blk: {
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            break :blk switch (api_backend.newObject(frame.ctx)) {
                .ok => |v| v,
                .exception => |e| return ph.finishBatchOpFailure(frame, op_exec, e, null, out_exception),
                .out_of_memory => return error.OutOfMemory,
            };
        }
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            break :blk backend_native.jsc.jsc.JSObjectMake(@ptrCast(frame.ctx), null, null) orelse return error.OutOfMemory;
        }
        if (comptime backend.active_backend == .escargot) {
            break :blk ActiveEngine.newObject(frame.ctx) orelse return error.OutOfMemory;
        }
        if (comptime backend.isHermesBackend(backend.active_backend)) {
            break :blk backend_native.hermes.hermes_new_object(frame.ctx) orelse return error.OutOfMemory;
        }
        return error.Unsupported;
    };
    defer if (comptime backend.isQuickJsApiBackend(backend.active_backend) or backend.active_backend == .escargot or backend.isHermesBackend(backend.active_backend)) ActiveEngine.freeValue(frame.ctx, obj);

    for (pins, 0..) |pin, fi| {
        if (fi > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |abort_err| return abort_err;
        const val = backendValueFromF64(frame.ctx, row_values[fi]);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            if (m.qjs.JS_SetProperty(frame.ctx, obj, @intCast(pin.backend_key.atom), val) < 0) {
                return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), null, out_exception);
            }
        } else if (comptime backend.active_backend == .escargot) {
            if (val == null) return error.OutOfMemory;
            defer ActiveEngine.freeValue(frame.ctx, val);
            const c = backend_native.escargot;
            const key_ptr: ?[*]const u8 = if (pin.backend_key.ptr) |kp| @ptrCast(kp) else null;
            const key_len: usize = pin.backend_key.atom;
            const r = c.escargot_set_property_n_result(frame.ctx, obj, key_ptr, key_len, val);
            if (r.exception != null) return ph.finishBatchOpFailure(frame, op_exec, r.exception, null, out_exception);
            if (r.value == null and r.exception == null) return error.OutOfMemory;
            ActiveEngine.freeValue(frame.ctx, r.value);
        } else if (comptime backend.isHermesBackend(backend.active_backend)) {
            if (val == null) return error.OutOfMemory;
            defer ActiveEngine.freeValue(frame.ctx, val);
            const hc = backend_native.hermes;
            const r = hc.hermes_set_atom_result(frame.ctx, obj, pin.backend_key.ptr, val);
            if (r.exception != null) return ph.finishBatchOpFailure(frame, op_exec, r.exception, null, out_exception);
            if (r.value == null) return error.OutOfMemory;
            ActiveEngine.freeValue(frame.ctx, r.value);
        } else {
            const m = backend_native.jsc;
            var exc: m.jsc.JSValueRef = null;
            m.jsc.JSObjectSetProperty(@ptrCast(frame.ctx), @ptrCast(@constCast(obj)), @ptrFromInt(pin.backend_key.jsc_str), val, 0, &exc);
            if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
        }
    }
    if (pins.len > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |abort_err| return abort_err;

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
) ScopeError!void {
    var done: usize = 0;
    return localRecordCallManyF64(scope, fn_local, this_local, keys_ptr, field_count, values_ptr, 1, field_count, call_flags, out_value, &done, out_exception);
}

noinline fn qjsRecordCallManyF64Loop(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    fn_val: ActiveEngine.Value,
    this_val: ActiveEngine.Value,
    raw_atoms: []const backend.ActiveEngineModule.qjs.JSAtom,
    values_ptr: ?[*]const f64,
    run_count: usize,
    f64_stride: usize,
    obj_proto: ?ActiveEngine.Value,
    has_proto_key_init: bool,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) ScopeError!void {
    const m = backend.ActiveEngineModule;
    const ctx = frame.ctx;
    const field_count = raw_atoms.len;
    const use_bulk_f64 = run_count > 1;
    const inst = frame.inst;
    const engine_gen = frame.engine_generation;
    const in_turn = frame.in_turn;
    const ts = if (in_turn) frame.turn_state else null;
    var has_proto_key = has_proto_key_init;
    var run_i: usize = 0;
    while (run_i < run_count) : (run_i += 1) {
        if (run_i > 0) {
            const cur_flags = inst.op_flags.load(.acquire);
            const blocked = cur_flags != 0 or frame.reclaiming or inst.generation != engine_gen or (if (in_turn) (if (ts) |t_s| t_s.terminated else true) else false);
            if (blocked) {
                @branchHint(.cold);
                if (checkStepAbortSlow(frame, cur_flags, run_i, out_completed, out_exception)) |abort_err| return abort_err;
            }
            if (!has_proto_key and field_count > 0) {
                if (obj_proto) |proto| {
                    for (0..field_count) |fi| {
                        const hp = m.qjs.JS_HasProperty(ctx, proto, raw_atoms[fi]);
                        if (hp != 0) {
                            if (hp < 0) ActiveEngine.freeValue(ctx, m.qjs.JS_GetException(ctx));
                            has_proto_key = true;
                            break;
                        }
                    }
                } else {
                    has_proto_key = true;
                }
            }
        }
        const obj = m.qjs.JS_NewObject(ctx);
        if (m.c_api.jsIsException(obj)) {
            @branchHint(.cold);
            if (out_completed) |c| c.* = run_i;
            return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(ctx), obj, out_exception);
        }
        defer ActiveEngine.freeValue(ctx, obj);

        const base = run_i * f64_stride;
        if (!has_proto_key) {
            for (0..field_count) |fi| {
                const val = if (use_bulk_f64)
                    backendValueFromF64Bulk(ctx, values_ptr.?[base + fi])
                else
                    backendValueFromF64(ctx, values_ptr.?[base + fi]);
                if (m.qjs.JS_DefinePropertyValue(ctx, obj, raw_atoms[fi], val, m.qjs.JS_PROP_C_W_E) < 0) {
                    @branchHint(.cold);
                    if (out_completed) |c| c.* = run_i;
                    return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(ctx), null, out_exception);
                }
            }
        } else {
            for (0..field_count) |fi| {
                if (fi > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |abort_err| return abort_err;
                const val = backendValueFromF64(ctx, values_ptr.?[base + fi]);
                if (m.qjs.JS_SetProperty(ctx, obj, raw_atoms[fi], val) < 0) {
                    @branchHint(.cold);
                    if (out_completed) |c| c.* = run_i;
                    return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(ctx), null, out_exception);
                }
            }
            if (field_count > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |abort_err| return abort_err;
        }

        var arg_obj = obj;
        const raw = m.qjs.JS_Call(ctx, fn_val, this_val, 1, &arg_obj);
        if (m.c_api.jsIsException(raw)) {
            @branchHint(.cold);
            if (out_completed) |c| c.* = run_i;
            return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(ctx), raw, out_exception);
        }
        if (run_i + 1 == run_count) {
            defer qjsFreeValueFast(ctx, raw);
            if (out_last) |dst| {
                backendValueToF64(ctx, raw, dst) catch |err| {
                    if (err == error.InvalidArgument) {
                        if (!op_exec.finishOkOrTeardown()) {
                            if (out_completed) |c| c.* = run_i + 1;
                            return error.InstanceNotFound;
                        }
                    }
                    if (out_completed) |c| c.* = run_i;
                    return err;
                };
            }
        } else {
            qjsFreeValueFast(ctx, raw);
        }
    }
    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = run_count;
        return error.InstanceNotFound;
    }
    if (out_completed) |c| c.* = run_count;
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
) ScopeError!void {
    out_exception.* = 0;
    if (out_last) |o| o.* = 0;
    if (out_completed) |c| c.* = 0;
    if ((call_flags & ~local_scope.CALL_FLAG_SLOPPY_THIS) != 0) return error.InvalidArgument;
    if (field_count > MAX_RECORD_FIELDS or f64_stride < field_count) return error.InvalidArgument;
    if (field_count != 0 and keys_ptr == null) return error.InvalidArgument;
    const total_vals = std.math.mul(usize, run_count, f64_stride) catch return error.InvalidArgument;
    if (run_count != 0 and field_count != 0 and (values_ptr == null or total_vals == 0)) return error.InvalidArgument;

    const frame = ph.findActiveScope(scope) orelse return error.StaleValue;
    const op_flags = try ph.checkScopeOperationalWithFlags(frame);
    if (run_count == 0) return;
    const kt = if (field_count == 0) null else (property_keys.tableForInst(frame.inst) orelse return error.StaleValue);
    const fn_op = switch (ph.resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer ph.freeOperand(frame.ctx, fn_op);
    const this_is_undef = this_local == hyper_value.VAL_UNDEFINED.raw;
    const this_op: ph.ResolvedOperand = if (this_is_undef)
        .{ .val = ph.defaultUndefinedBackendValue(frame.ctx) }
    else switch (ph.resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer if (!this_is_undef) ph.freeOperand(frame.ctx, this_op);

    var pins: [MAX_RECORD_FIELDS]property_keys.KeyPin = undefined;
    var pinned: usize = 0;
    defer while (pinned > 0) {
        pinned -= 1;
        pins[pinned].unpin(frame.ctx);
    };
    while (pinned < field_count) : (pinned += 1) {
        pins[pinned] = property_keys.pinInTable(kt.?, keys_ptr.?[pinned]) orelse return error.StaleValue;
    }

    var op_exec = try ph.OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();

    const sloppy = (call_flags & local_scope.CALL_FLAG_SLOPPY_THIS) != 0;
    const jsc_dispatch = try resolveJscCallDispatch(frame, &op_exec, fn_op, this_op, this_is_undef, sloppy, out_exception);

    if (comptime backend.isV8Backend(backend.active_backend) or backend.isJsvmBackend(backend.active_backend)) {
        var raw_keys: [MAX_RECORD_FIELDS]?*anyopaque = undefined;
        for (pins[0..field_count], 0..) |pin, ki| raw_keys[ki] = pin.backend_key.ptr;
        var run_i: usize = 0;
        while (run_i < run_count) : (run_i += 1) {
            if (run_i > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |abort_err| return abort_err;
            const row_vals = if (field_count == 0) &[_]f64{} else values_ptr.?[run_i * f64_stride ..][0..field_count];
            const dst = if (run_i + 1 == run_count) out_last else null;
            var abort_ctx = AbortBridgeCtx{ .frame = frame, .run_i = run_i, .out_completed = out_completed };
            const r = if (comptime backend.isV8Backend(backend.active_backend))
                backend_native.v8.v8_record_call_f64_result(
                    frame.ctx,
                    fn_op.val,
                    this_op.val,
                    if (field_count == 0) null else &raw_keys,
                    if (field_count == 0) null else row_vals.ptr,
                    field_count,
                    &bridgeAbortCheck,
                    &abort_ctx,
                    dst != null,
                )
            else
                backend_native.jsvm.jsvm_record_call_f64_result(
                    frame.ctx,
                    fn_op.val,
                    this_op.val,
                    if (field_count == 0) null else &raw_keys,
                    if (field_count == 0) null else row_vals.ptr,
                    field_count,
                    &bridgeAbortCheck,
                    &abort_ctx,
                    dst != null,
                );
            finishBridgeF64Result(frame, &op_exec, r.status, r.value, r.exception, run_i, out_completed, dst, out_exception) catch |err| {
                if (out_completed) |c| c.* = run_i;
                return err;
            };
        }
        if (!op_exec.finishOkOrTeardown()) {
            if (out_completed) |c| c.* = run_count;
            return error.InstanceNotFound;
        }
        if (out_completed) |c| c.* = run_count;
        return;
    }

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const ctx = frame.ctx;
        var raw_atoms: [MAX_RECORD_FIELDS]m.qjs.JSAtom = undefined;
        for (pins[0..field_count], 0..) |pin, ki| raw_atoms[ki] = @intCast(pin.backend_key.atom);

        // Check whether Object.prototype defines any of the record keys; when none exist,
        // JS_DefinePropertyValue skips prototype-chain walks and cannot trigger JS setters.
        // Keep a reference to Object.prototype so subsequent rows revalidate after JS runs.
        var has_proto_key = false;
        var obj_proto: ?ActiveEngine.Value = null;
        defer if (obj_proto) |p| qjsFreeValueFast(ctx, p);
        if (field_count > 0) {
            const proto = m.qjs.JS_GetClassProto(ctx, 1); // JS_CLASS_OBJECT
            if (!m.c_api.jsIsException(proto)) {
                obj_proto = proto;
                for (0..field_count) |fi| {
                    const hp = m.qjs.JS_HasProperty(ctx, proto, raw_atoms[fi]);
                    if (hp != 0) {
                        if (hp < 0) ActiveEngine.freeValue(ctx, m.qjs.JS_GetException(ctx));
                        has_proto_key = true;
                        break;
                    }
                }
            } else {
                ActiveEngine.freeValue(ctx, m.qjs.JS_GetException(ctx));
                has_proto_key = true;
            }
        }

        return qjsRecordCallManyF64Loop(frame, &op_exec, fn_op.val, this_op.val, raw_atoms[0..field_count], values_ptr, run_count, f64_stride, obj_proto, has_proto_key, out_last, out_completed, out_exception);
    }

    const active_pins = pins[0..field_count];
    var run_i: usize = 0;
    while (run_i < run_count) : (run_i += 1) {
        if (run_i > 0) if (checkStepAbort(frame, run_i, out_completed, out_exception)) |abort_err| return abort_err;
        const row_vals = if (field_count == 0) &[_]f64{} else values_ptr.?[run_i * f64_stride ..][0..field_count];
        const dst = if (run_i + 1 == run_count) out_last else null;
        buildAndCallRecordRow(frame, &op_exec, fn_op.val, this_op.val, jsc_dispatch, active_pins, row_vals, run_i, out_completed, dst, out_exception) catch |err| {
            if (err == error.InvalidArgument and dst != null) {
                if (!op_exec.finishOkOrTeardown()) {
                    if (out_completed) |c| c.* = run_i + 1;
                    return error.InstanceNotFound;
                }
            }
            if (out_completed) |c| c.* = run_i;
            return err;
        };
    }

    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = run_count;
        return error.InstanceNotFound;
    }
    if (out_completed) |c| c.* = run_count;
}

noinline fn qjsCallManyF64Loop(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    fn_val: ActiveEngine.Value,
    this_val: ActiveEngine.Value,
    args_ptr: ?[*]const f64,
    call_count: usize,
    argc_per_call: usize,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) ScopeError!void {
    const m = backend.ActiveEngineModule;
    const ctx = frame.ctx;
    const argc_c: c_int = @intCast(argc_per_call);
    const use_bulk_f64 = call_count > 1;
    const inst = frame.inst;
    const engine_gen = frame.engine_generation;
    const in_turn = frame.in_turn;
    const ts = if (in_turn) frame.turn_state else null;
    var arg_vals: [MAX_CALL_MANY_ARGC]m.qjs.JSValue = undefined;
    const argv_ptr: ?[*]m.qjs.JSValue = if (argc_per_call == 0) null else &arg_vals;
    const last_i = call_count - 1;
    var call_i: usize = 0;
    var cur_args = args_ptr;
    while (call_i < last_i) : (call_i += 1) {
        if (call_i > 0) {
            const cur_flags = inst.op_flags.load(.acquire);
            const blocked = cur_flags != 0 or frame.reclaiming or inst.generation != engine_gen or (if (in_turn) (if (ts) |t_s| t_s.terminated else true) else false);
            if (blocked) {
                @branchHint(.cold);
                if (checkStepAbortSlow(frame, cur_flags, call_i, out_completed, out_exception)) |abort_err| return abort_err;
            }
        }
        if (cur_args) |ap| {
            for (0..argc_per_call) |ai| {
                arg_vals[ai] = backendValueFromF64Bulk(ctx, ap[ai]);
            }
            cur_args = ap + argc_per_call;
        }
        const raw = m.qjs.JS_Call(ctx, fn_val, this_val, argc_c, argv_ptr);
        if (m.c_api.jsIsException(raw)) {
            @branchHint(.cold);
            if (out_completed) |c| c.* = call_i;
            return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(ctx), raw, out_exception);
        }
        qjsFreeValueFast(ctx, raw);
    }
    if (last_i > 0) if (checkStepAbortHoisted(frame, inst, engine_gen, in_turn, ts, last_i, out_completed, out_exception)) |abort_err| return abort_err;
    {
        if (cur_args) |ap| {
            for (0..argc_per_call) |ai| {
                arg_vals[ai] = if (use_bulk_f64)
                    backendValueFromF64Bulk(ctx, ap[ai])
                else
                    backendValueFromF64(ctx, ap[ai]);
            }
        }
        const raw = m.qjs.JS_Call(ctx, fn_val, this_val, argc_c, argv_ptr);
        if (m.c_api.jsIsException(raw)) {
            @branchHint(.cold);
            if (out_completed) |c| c.* = last_i;
            return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(ctx), raw, out_exception);
        }
        defer qjsFreeValueFast(ctx, raw);
        if (out_last) |dst| {
            backendValueToF64(ctx, raw, dst) catch |err| {
                if (err == error.InvalidArgument) {
                    if (!op_exec.finishOkOrTeardown()) {
                        if (out_completed) |c| c.* = call_count;
                        return error.InstanceNotFound;
                    }
                }
                if (out_completed) |c| c.* = last_i;
                return err;
            };
        }
    }
    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = call_count;
        return error.InstanceNotFound;
    }
    if (out_completed) |c| c.* = call_count;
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
) ScopeError!void {
    out_exception.* = 0;
    if (out_last) |o| o.* = 0;
    if (out_completed) |c| c.* = 0;
    if ((call_flags & ~local_scope.CALL_FLAG_SLOPPY_THIS) != 0) return error.InvalidArgument;
    if (argc_per_call > MAX_CALL_MANY_ARGC) return error.InvalidArgument;
    _ = std.math.mul(usize, call_count, argc_per_call) catch return error.InvalidArgument;
    if (call_count != 0 and argc_per_call != 0 and args_ptr == null) return error.InvalidArgument;

    const frame = ph.findActiveScope(scope) orelse return error.StaleValue;
    const op_flags = try ph.checkScopeOperationalWithFlags(frame);
    if (call_count == 0) return;
    const fn_op = switch (ph.resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer ph.freeOperand(frame.ctx, fn_op);
    const this_is_undef = this_local == hyper_value.VAL_UNDEFINED.raw;
    const this_op: ph.ResolvedOperand = if (this_is_undef)
        .{ .val = ph.defaultUndefinedBackendValue(frame.ctx) }
    else switch (ph.resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer if (!this_is_undef) ph.freeOperand(frame.ctx, this_op);

    var op_exec = try ph.OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();

    const sloppy = (call_flags & local_scope.CALL_FLAG_SLOPPY_THIS) != 0;
    const jsc_dispatch = try resolveJscCallDispatch(frame, &op_exec, fn_op, this_op, this_is_undef, sloppy, out_exception);

    if (comptime backend.isV8Backend(backend.active_backend) or backend.isJsvmBackend(backend.active_backend)) {
        var call_i: usize = 0;
        while (call_i < call_count) : (call_i += 1) {
            if (call_i > 0) if (checkStepAbort(frame, call_i, out_completed, out_exception)) |abort_err| return abort_err;
            const base = call_i * argc_per_call;
            const dst = if (call_i + 1 == call_count) out_last else null;
            const args_slice_ptr: ?[*]const f64 = if (argc_per_call == 0) null else args_ptr.? + base;
            const r = if (comptime backend.isV8Backend(backend.active_backend))
                backend_native.v8.v8_call_f64_result(frame.ctx, fn_op.val, this_op.val, args_slice_ptr, argc_per_call, dst != null)
            else
                backend_native.jsvm.jsvm_call_f64_result(frame.ctx, fn_op.val, this_op.val, args_slice_ptr, argc_per_call, dst != null);
            finishBridgeF64Result(frame, &op_exec, r.status, r.value, r.exception, call_i, out_completed, dst, out_exception) catch |err| {
                if (out_completed) |c| c.* = call_i;
                return err;
            };
        }
        if (!op_exec.finishOkOrTeardown()) {
            if (out_completed) |c| c.* = call_count;
            return error.InstanceNotFound;
        }
        if (out_completed) |c| c.* = call_count;
        return;
    }

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return qjsCallManyF64Loop(frame, &op_exec, fn_op.val, this_op.val, args_ptr, call_count, argc_per_call, out_last, out_completed, out_exception);
    }

    const owns_arg_handles = comptime (backend.active_backend == .escargot or backend.isHermesBackend(backend.active_backend));
    var call_i: usize = 0;
    while (call_i < call_count) : (call_i += 1) {
        if (call_i > 0) if (checkStepAbort(frame, call_i, out_completed, out_exception)) |abort_err| return abort_err;
        const base = call_i * argc_per_call;
        var arg_vals: [MAX_CALL_MANY_ARGC]ActiveEngine.Value = undefined;
        var created_args: usize = 0;
        defer if (comptime owns_arg_handles) {
            for (0..created_args) |ai| ActiveEngine.freeValue(frame.ctx, arg_vals[ai]);
        };
        for (0..argc_per_call) |ai| {
            const v = backendValueFromF64(frame.ctx, args_ptr.?[base + ai]);
            if (comptime owns_arg_handles) {
                if (v == null) {
                    if (out_completed) |c| c.* = call_i;
                    return error.OutOfMemory;
                }
            }
            arg_vals[ai] = v;
            created_args = ai + 1;
        }
        const dst = if (call_i + 1 == call_count) out_last else null;
        callAndExtractOptionalF64(frame, &op_exec, fn_op.val, this_op.val, jsc_dispatch, arg_vals[0..argc_per_call], dst, out_exception) catch |err| {
            if (err == error.InvalidArgument and dst != null) {
                if (!op_exec.finishOkOrTeardown()) {
                    if (out_completed) |c| c.* = call_i + 1;
                    return error.InstanceNotFound;
                }
            }
            if (out_completed) |c| c.* = call_i;
            return err;
        };
    }

    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = call_count;
        return error.InstanceNotFound;
    }
    if (out_completed) |c| c.* = call_count;
}
