//! Fused zero-marshaling host super-instructions (`recordCallF64`, `callManyF64`, and fused plan records).

const std = @import("std");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const api_backend = @import("api_backend.zig");
const property_keys = @import("property_keys.zig");
const local_scope = @import("local_scope.zig");
const plan_mod = @import("prepared_plan.zig");
const hyper_value = @import("hyper_value");

const ActiveEngine = backend.ActiveEngine;
const ph = local_scope.plan_host;
const BatchOp = local_scope.BatchOp;
const MAX_RECORD_FIELDS = plan_mod.MAX_RECORD_FIELDS;
const MAX_CALL_MANY_ARGC = plan_mod.MAX_CALL_MANY_ARGC;

fn finishCallF64(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    fn_or_target: ActiveEngine.Value,
    target_is_obj: bool,
    this_val: ActiveEngine.Value,
    this_is_obj: bool,
    this_is_undef: bool,
    sloppy_this: bool,
    call_key: ?plan_mod.PreparedKey,
    obj_val: ActiveEngine.Value,
    out_value: *f64,
    out_exception: *u64,
) c_int {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        var args_buf = [_]m.qjs.JSValue{obj_val};
        const raw = if (call_key) |ck| blk: {
            const fn_val = m.qjs.JS_GetProperty(frame.ctx, fn_or_target, @intCast(ck.qjs_atom));
            if (m.c_api.jsIsException(fn_val)) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), fn_val, out_exception);
            defer m.c_api.jsbay_qjs_JS_FreeValue(frame.ctx, fn_val);
            break :blk m.qjs.JS_Call(frame.ctx, fn_val, fn_or_target, 1, &args_buf);
        } else m.qjs.JS_Call(frame.ctx, fn_or_target, this_val, 1, &args_buf);
        if (m.c_api.jsIsException(raw)) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
        defer ActiveEngine.freeValue(frame.ctx, raw);
        if (!op_exec.finishOkOrTeardown()) return 4;
        return plan_mod.backendValueToF64(frame.ctx, raw, out_value);
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var args_buf = [_]m.jsc.JSValueRef{obj_val};
        var exc: m.jsc.JSValueRef = null;
        var ret: m.jsc.JSValueRef = null;
        if (call_key) |ck| {
            const target_obj: m.jsc.JSObjectRef = if (target_is_obj)
                @ptrCast(@constCast(fn_or_target))
            else switch (ph.jscCoerceObject(frame, op_exec, fn_or_target, out_exception)) {
                .ok => |o| o,
                .status => |st| return st,
            };
            const fn_val = m.jsc.JSObjectGetProperty(ctx_ref, target_obj, @ptrFromInt(ck.jsc_str), &exc);
            if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
            if (fn_val == null or !m.jsc.JSValueIsObject(ctx_ref, fn_val)) return ph.finishTypeError(frame, op_exec, "value is not callable", out_exception);
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, @ptrCast(@constCast(fn_val)), target_obj, 1, &args_buf, &exc);
        } else {
            if (!target_is_obj and (fn_or_target == null or !m.jsc.JSValueIsObject(ctx_ref, fn_or_target))) {
                return ph.finishTypeError(frame, op_exec, "value is not callable", out_exception);
            }
            const fn_obj: m.jsc.JSObjectRef = @ptrCast(@constCast(fn_or_target));
            if (sloppy_this and (this_is_undef or (!this_is_obj and (this_val == null or m.jsc.JSValueIsUndefined(ctx_ref, this_val))))) {
                ret = m.jsc.JSObjectCallAsFunction(ctx_ref, fn_obj, null, 1, &args_buf, &exc);
            } else if (!this_is_undef and (this_is_obj or (this_val != null and m.jsc.JSValueIsObject(ctx_ref, this_val)))) {
                ret = m.jsc.JSObjectCallAsFunction(ctx_ref, fn_obj, @ptrCast(@constCast(this_val)), 1, &args_buf, &exc);
            } else {
                const call_fn = frame.getJscCallFn() orelse return 6;
                var s_args = [_]m.jsc.JSValueRef{ this_val, obj_val };
                ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, fn_obj, 2, &s_args, &exc);
            }
        }
        if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
        if (!op_exec.finishOkOrTeardown()) return 4;
        return plan_mod.backendValueToF64(frame.ctx, ret, out_value);
    }
    return 7;
}

fn resolveFusedOperandPinned(
    frame: *ph.LocalFrame,
    opnd: plan_mod.CompiledOperand,
    lp: []const u64,
    fp: []const f64,
) union(enum) { ok: ph.ResolvedOperand, status: c_int } {
    return switch (opnd.kind) {
        .param_local => switch (ph.resolveLocalOperandPinned(frame, lp[opnd.index])) {
            .ok => |v| .{ .ok = v },
            .stale => .{ .status = 5 },
            .oom => .{ .status = 6 },
        },
        .param_f64, .constant => blk: {
            var v: ActiveEngine.Value = undefined;
            var is_obj = false;
            var needs_free = false;
            const rc = plan_mod.resolveCompiledOperand(frame, &.{}, opnd, lp, fp, &v, &is_obj, &needs_free);
            if (rc != 0) break :blk .{ .status = rc };
            break :blk .{ .ok = .{ .val = v, .is_obj = is_obj, .needs_free = needs_free } };
        },
        .reg, .none => .{ .status = 2 },
    };
}

pub fn execFusedRecordPlanF64(
    frame: *ph.LocalFrame,
    op_flags: u32,
    plan: *const plan_mod.Plan,
    lp: []const u64,
    fp: []const f64,
    out_value: *f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    const ops = plan.ops;
    const last = &ops[ops.len - 1];
    // Pin borrowed local operands and frame slots across setter callbacks until finishCallF64 completes.
    const fn_op = switch (resolveFusedOperandPinned(frame, last.target, lp, fp)) {
        .ok => |v| v,
        .status => |st| return st,
    };
    defer ph.freeOperand(frame.ctx, fn_op);

    const this_is_undef = last.opcode == BatchOp.OP_CALL and last.this_or_val.kind == .constant and last.this_or_val.raw == hyper_value.VAL_UNDEFINED.raw;
    const this_op: ph.ResolvedOperand = if (last.opcode == BatchOp.OP_CALL and !this_is_undef) switch (resolveFusedOperandPinned(frame, last.this_or_val, lp, fp)) {
        .ok => |v| v,
        .status => |st| return st,
    } else .{ .val = ph.defaultUndefinedBackendValue(frame.ctx) };
    defer if (last.opcode == BatchOp.OP_CALL and !this_is_undef) ph.freeOperand(frame.ctx, this_op);

    var op_exec = switch (ph.OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    const prev_batch_pinned = frame.pinned_ceil;
    if (frame.pinned_ceil < frame.cursor) frame.pinned_ceil = frame.cursor;
    defer frame.pinned_ceil = @min(prev_batch_pinned, frame.cursor);

    const obj = blk: {
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            break :blk switch (api_backend.newObject(frame.ctx)) {
                .ok => |v| v,
                .exception => |e| return ph.finishBatchOpFailure(frame, &op_exec, e, null, out_exception),
                .out_of_memory => return 6,
            };
        }
        break :blk @import("../backend/jsc.zig").jsc.JSObjectMake(@ptrCast(frame.ctx), null, null) orelse return 6;
    };
    defer if (comptime backend.isQuickJsApiBackend(backend.active_backend)) ActiveEngine.freeValue(frame.ctx, obj);

    for (ops[1 .. ops.len - 1], 1..) |field_op, step| {
        var val: ActiveEngine.Value = undefined;
        var v_obj = false;
        var v_free = false;
        const rc = plan_mod.resolveCompiledOperand(frame, &.{}, field_op.this_or_val, lp, fp, &val, &v_obj, &v_free);
        if (rc != 0) {
            if (out_completed) |c| c.* = step;
            return rc;
        }
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            const owned_val = if (v_free) val else ActiveEngine.dupValue(frame.ctx, val);
            if (m.qjs.JS_SetProperty(frame.ctx, obj, @intCast(plan.keys[field_op.key_idx].qjs_atom), owned_val) < 0) {
                if (out_completed) |c| c.* = step;
                return ph.finishBatchOpFailure(frame, &op_exec, m.qjs.JS_GetException(frame.ctx), null, out_exception);
            }
        } else {
            defer if (v_free) ActiveEngine.freeValue(frame.ctx, val);
            const m = @import("../backend/jsc.zig");
            var exc: m.jsc.JSValueRef = null;
            m.jsc.JSObjectSetProperty(@ptrCast(frame.ctx), @ptrCast(@constCast(obj)), @ptrFromInt(plan.keys[field_op.key_idx].jsc_str), val, 0, &exc);
            if (exc != null) {
                if (out_completed) |c| c.* = step;
                return ph.finishBatchOpFailure(frame, &op_exec, exc, null, out_exception);
            }
        }
    }

    const call_key = if (last.opcode == BatchOp.OP_CALL_KEY) plan.keys[last.key_idx] else null;
    const status = finishCallF64(frame, &op_exec, fn_op.val, fn_op.is_obj, this_op.val, this_op.is_obj, this_is_undef, (last.flags & BatchOp.FLAG_SLOPPY_THIS) != 0, call_key, obj, out_value, out_exception);
    if (status == 0) {
        if (out_completed) |c| c.* = ops.len;
    } else if (status == 1 or status == 4) {
        if (out_completed) |c| c.* = ops.len - 1;
    }
    return status;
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
    out_value.* = 0;
    out_exception.* = 0;
    if ((call_flags & ~local_scope.CALL_FLAG_SLOPPY_THIS) != 0) return 2;
    if (field_count > MAX_RECORD_FIELDS or (field_count != 0 and (keys_ptr == null or values_ptr == null))) return 2;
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

    const obj = blk: {
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            break :blk switch (api_backend.newObject(frame.ctx)) {
                .ok => |v| v,
                .exception => |e| return ph.finishBatchOpFailure(frame, &op_exec, e, null, out_exception),
                .out_of_memory => return 6,
            };
        }
        break :blk @import("../backend/jsc.zig").jsc.JSObjectMake(@ptrCast(frame.ctx), null, null) orelse return 6;
    };
    defer if (comptime backend.isQuickJsApiBackend(backend.active_backend)) ActiveEngine.freeValue(frame.ctx, obj);

    for (0..field_count) |fi| {
        const val = plan_mod.backendValueFromF64(frame.ctx, values_ptr.?[fi]);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            if (m.qjs.JS_SetProperty(frame.ctx, obj, @intCast(pins[fi].backend_key.atom), val) < 0) {
                return ph.finishBatchOpFailure(frame, &op_exec, m.qjs.JS_GetException(frame.ctx), null, out_exception);
            }
        } else {
            const m = @import("../backend/jsc.zig");
            var exc: m.jsc.JSValueRef = null;
            m.jsc.JSObjectSetProperty(@ptrCast(frame.ctx), @ptrCast(@constCast(obj)), @ptrFromInt(pins[fi].backend_key.jsc_str), val, 0, &exc);
            if (exc != null) return ph.finishBatchOpFailure(frame, &op_exec, exc, null, out_exception);
        }
    }

    return finishCallF64(frame, &op_exec, fn_op.val, fn_op.is_obj, this_op.val, this_op.is_obj, this_is_undef, (call_flags & local_scope.CALL_FLAG_SLOPPY_THIS) != 0, null, obj, out_value, out_exception);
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
    if (call_count == 0) return 0;
    if (argc_per_call != 0 and args_ptr == null) return 2;
    _ = std.math.mul(usize, call_count, argc_per_call) catch return 2;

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

    const m_jsc = if (comptime backend.isJscApiBackend(backend.active_backend)) @import("../backend/jsc.zig") else void;
    const is_jsc = comptime backend.isJscApiBackend(backend.active_backend);
    var jsc_direct_this: if (is_jsc) m_jsc.jsc.JSObjectRef else void = if (is_jsc) null else {};
    var jsc_use_call_fn = false;
    var jsc_fn_obj: if (is_jsc) m_jsc.jsc.JSObjectRef else void = if (is_jsc) null else {};
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const ctx_ref: m_jsc.jsc.JSContextRef = @ptrCast(frame.ctx);
        if (!fn_op.is_obj and (fn_op.val == null or !m_jsc.jsc.JSValueIsObject(ctx_ref, fn_op.val))) {
            return ph.finishTypeError(frame, &op_exec, "value is not callable", out_exception);
        }
        jsc_fn_obj = @ptrCast(@constCast(fn_op.val));
        const sloppy = (call_flags & local_scope.CALL_FLAG_SLOPPY_THIS) != 0;
        if (sloppy and (this_is_undef or (!this_op.is_obj and (this_op.val == null or m_jsc.jsc.JSValueIsUndefined(ctx_ref, this_op.val))))) {
            jsc_direct_this = null;
        } else if (!this_is_undef and (this_op.is_obj or (this_op.val != null and m_jsc.jsc.JSValueIsObject(ctx_ref, this_op.val)))) {
            jsc_direct_this = @ptrCast(@constCast(this_op.val));
        } else {
            jsc_use_call_fn = true;
        }
    }

    var call_i: usize = 0;
    while (call_i < call_count) : (call_i += 1) {
        if (call_i > 0) {
            const cur_flags = frame.inst.op_flags.load(.acquire);
            if (frame.reclaiming or (cur_flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or frame.inst.generation != frame.engine_generation) {
                if (out_completed) |c| c.* = call_i;
                return 4;
            }
            if (frame.in_turn) {
                const ts = frame.turn_state orelse {
                    if (out_completed) |c| c.* = call_i;
                    return 4;
                };
                if (ts.terminated) {
                    if (out_completed) |c| c.* = call_i;
                    return ph.OpExecution.beginTurnTerminatedSlow(frame, ts, out_exception);
                }
                if ((cur_flags & instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
                    if (ts.control_state) |ctrl| if (runtime_control.shouldAbortFast(ctrl)) {
                        if (out_completed) |c| c.* = call_i;
                        return ph.OpExecution.beginTurnAbortedSlow(frame, ts, out_exception);
                    };
                }
            }
        }
        const base = call_i * argc_per_call;
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            var arg_vals: [MAX_CALL_MANY_ARGC]m.qjs.JSValue = undefined;
            for (0..argc_per_call) |ai| arg_vals[ai] = plan_mod.backendValueFromF64(frame.ctx, args_ptr.?[base + ai]);
            const raw = m.qjs.JS_Call(frame.ctx, fn_op.val, this_op.val, @intCast(argc_per_call), if (argc_per_call == 0) null else @ptrCast(&arg_vals));
            if (m.c_api.jsIsException(raw)) {
                if (out_completed) |c| c.* = call_i;
                return ph.finishBatchOpFailure(frame, &op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
            }
            if (call_i + 1 == call_count) if (out_last) |dst| {
                const rc = plan_mod.backendValueToF64(frame.ctx, raw, dst);
                ActiveEngine.freeValue(frame.ctx, raw);
                if (rc != 0) {
                    if (out_completed) |c| c.* = call_i;
                    return rc;
                }
                continue;
            };
            ActiveEngine.freeValue(frame.ctx, raw);
        } else if (comptime backend.isJscApiBackend(backend.active_backend)) {
            const ctx_ref: m_jsc.jsc.JSContextRef = @ptrCast(frame.ctx);
            var exc: m_jsc.jsc.JSValueRef = null;
            var ret: m_jsc.jsc.JSValueRef = null;
            if (!jsc_use_call_fn) {
                var arg_vals: [MAX_CALL_MANY_ARGC]m_jsc.jsc.JSValueRef = undefined;
                for (0..argc_per_call) |ai| arg_vals[ai] = plan_mod.backendValueFromF64(frame.ctx, args_ptr.?[base + ai]);
                ret = m_jsc.jsc.JSObjectCallAsFunction(ctx_ref, jsc_fn_obj, jsc_direct_this, argc_per_call, if (argc_per_call == 0) null else &arg_vals, &exc);
            } else {
                const call_fn = frame.getJscCallFn() orelse return 6;
                var s_args: [1 + MAX_CALL_MANY_ARGC]m_jsc.jsc.JSValueRef = undefined;
                s_args[0] = this_op.val;
                for (0..argc_per_call) |ai| s_args[1 + ai] = plan_mod.backendValueFromF64(frame.ctx, args_ptr.?[base + ai]);
                ret = m_jsc.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, jsc_fn_obj, 1 + argc_per_call, &s_args, &exc);
            }
            if (exc != null) {
                if (out_completed) |c| c.* = call_i;
                return ph.finishBatchOpFailure(frame, &op_exec, exc, null, out_exception);
            }
            if (call_i + 1 == call_count) if (out_last) |dst| {
                const rc = plan_mod.backendValueToF64(frame.ctx, ret, dst);
                if (rc != 0) {
                    if (out_completed) |c| c.* = call_i;
                    return rc;
                }
            };
        } else return 7;
    }

    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = call_count;
        return 4;
    }
    if (out_completed) |c| c.* = call_count;
    return 0;
}
