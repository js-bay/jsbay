//! Generic prepared plan executor loop and compiled instruction dispatch.

const std = @import("std");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const api_backend = @import("api_backend.zig");
const local_scope = @import("local_scope.zig");
const plan_mod = @import("prepared_plan.zig");
const hyper_value = @import("hyper_value");

const ActiveEngine = backend.ActiveEngine;
const ph = local_scope.plan_host;
const BatchOp = local_scope.BatchOp;
const BatchReg = ph.BatchReg;

pub fn execPlanGeneric(
    frame: *ph.LocalFrame,
    op_flags: u32,
    plan: *const plan_mod.Plan,
    lp: []const u64,
    fp: []const f64,
    out_locals: []u64,
    out_last_f64: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    var regs_written = false;
    var empty_regs = [_]BatchReg{};
    var stack_regs: [ph.INLINE_BATCH_REGS]BatchReg = undefined;
    var heap_regs: ?[]BatchReg = null;
    const regs: []BatchReg = if (plan.reg_count == 0)
        &empty_regs
    else if (plan.reg_count <= ph.INLINE_BATCH_REGS) blk: {
        for (stack_regs[0..plan.reg_count]) |*r| r.flags = 0;
        break :blk stack_regs[0..plan.reg_count];
    } else blk: {
        const buf = frame.allocator.alloc(BatchReg, plan.reg_count) catch return 6;
        for (buf) |*r| r.flags = 0;
        heap_regs = buf;
        break :blk buf;
    };
    defer {
        if (regs_written) ph.freeBatchRegsSlow(frame.ctx, regs);
        if (heap_regs) |buf| frame.allocator.free(buf);
    }

    var op_exec = switch (ph.OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    const prev_batch_pinned = frame.pinned_ceil;
    if (frame.pinned_ceil < frame.cursor) frame.pinned_ceil = frame.cursor;
    defer frame.pinned_ceil = @min(prev_batch_pinned, frame.cursor);

    for (plan.ops, 0..) |*cop, idx| {
        if (idx > 0 and cop.opcode >= BatchOp.OP_GET_KEY) {
            const cur_flags = frame.inst.op_flags.load(.acquire);
            if (frame.reclaiming or (cur_flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or frame.inst.generation != frame.engine_generation) {
                if (out_completed) |c| c.* = idx;
                return 4;
            }
            if (frame.in_turn) {
                const ts = frame.turn_state orelse {
                    if (out_completed) |c| c.* = idx;
                    return 4;
                };
                if (ts.terminated) {
                    if (out_completed) |c| c.* = idx;
                    return ph.OpExecution.beginTurnTerminatedSlow(frame, ts, out_exception);
                }
                if ((cur_flags & instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
                    if (ts.control_state) |ctrl| if (runtime_control.shouldAbortFast(ctrl)) {
                        if (out_completed) |c| c.* = idx;
                        return ph.OpExecution.beginTurnAbortedSlow(frame, ts, out_exception);
                    };
                }
            }
        }
        const is_final_f64 = (out_last_f64 != null) and (idx + 1 == plan.ops.len);
        const step_rc = execCompiledOp(frame, &op_exec, regs, &regs_written, plan.keys, plan.constants, cop, lp, fp, out_locals, if (is_final_f64) out_last_f64 else null, out_exception);
        if (step_rc != 0) {
            if (out_completed) |c| c.* = idx;
            return step_rc;
        }
    }

    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = plan.ops.len;
        return 4;
    }
    if (out_completed) |c| c.* = plan.ops.len;
    return 0;
}

inline fn finishCompiledProduced(
    frame: *ph.LocalFrame,
    regs: []BatchReg,
    regs_written: *bool,
    cop: *const plan_mod.CompiledOp,
    out_locals: []u64,
    out_f64: ?*f64,
    raw: ActiveEngine.Value,
    comptime known_obj: bool,
) c_int {
    if (out_f64) |dst| {
        const rc = plan_mod.backendValueToF64(frame.ctx, raw, dst);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) ActiveEngine.freeValue(frame.ctx, raw);
        return rc;
    }
    var dummy = BatchOp{ .opcode = cop.opcode, .argc = cop.argc, .flags = cop.flags, .dst_reg = cop.dst_reg, .out_slot = cop.out_slot };
    return ph.finishBatchProducedValueWithKind(frame, regs, regs_written, &dummy, out_locals, raw, false, known_obj);
}

pub inline fn execCompiledOp(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    regs: []BatchReg,
    regs_written: *bool,
    keys: []const plan_mod.PreparedKey,
    constants: []const u64,
    cop: *const plan_mod.CompiledOp,
    lp: []const u64,
    fp: []const f64,
    out_locals: []u64,
    out_f64: ?*f64,
    out_exception: *u64,
) c_int {
    switch (cop.opcode) {
        BatchOp.OP_NOP => return 0,
        BatchOp.OP_NEW_OBJECT => {
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                return switch (api_backend.newObject(frame.ctx)) {
                    .ok => |v| finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, v, true),
                    .exception => |e| ph.finishBatchOpFailure(frame, op_exec, e, null, out_exception),
                    .out_of_memory => 6,
                };
            }
            const m = @import("../backend/jsc.zig");
            const obj = m.jsc.JSObjectMake(@ptrCast(frame.ctx), null, null) orelse return 6;
            return finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, obj, true);
        },
        BatchOp.OP_NEW_ARRAY => {
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                return switch (api_backend.newArray(frame.ctx, 0)) {
                    .ok => |v| finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, v, true),
                    .exception => |e| ph.finishBatchOpFailure(frame, op_exec, e, null, out_exception),
                    .out_of_memory => 6,
                };
            }
            const m = @import("../backend/jsc.zig");
            var exc: m.jsc.JSValueRef = null;
            const arr = m.jsc.JSObjectMakeArray(@ptrCast(frame.ctx), 0, null, &exc) orelse return 6;
            if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
            return finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, arr, true);
        },
        BatchOp.OP_GET_KEY, BatchOp.OP_GET_INDEX => {
            var obj_val: ActiveEngine.Value = undefined;
            var obj_is_obj = false;
            var obj_free = false;
            const rc = plan_mod.resolveCompiledOperand(frame, regs, constants, cop.target, lp, fp, &obj_val, &obj_is_obj, &obj_free);
            if (rc != 0) return rc;
            defer if (obj_free) ActiveEngine.freeValue(frame.ctx, obj_val);
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                const m = backend.ActiveEngineModule;
                const raw = if (cop.opcode == BatchOp.OP_GET_KEY)
                    m.qjs.JS_GetProperty(frame.ctx, obj_val, @intCast(keys[cop.key_idx].qjs_atom))
                else
                    m.qjs.JS_GetPropertyUint32(frame.ctx, obj_val, cop.aux);
                if (m.c_api.jsIsException(raw)) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
                return finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, raw, false);
            }
            const m = @import("../backend/jsc.zig");
            const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
            var exc: m.jsc.JSValueRef = null;
            const target: m.jsc.JSObjectRef = if (obj_is_obj) @ptrCast(@constCast(obj_val)) else switch (ph.jscCoerceObject(frame, op_exec, obj_val, out_exception)) {
                .ok => |obj| obj,
                .status => |st| return st,
            };
            const raw = if (cop.opcode == BatchOp.OP_GET_KEY)
                m.jsc.JSObjectGetProperty(ctx_ref, target, @ptrFromInt(keys[cop.key_idx].jsc_str), &exc)
            else
                m.jsc.JSObjectGetPropertyAtIndex(ctx_ref, target, cop.aux, &exc);
            if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
            return finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, raw orelse return 6, false);
        },
        BatchOp.OP_SET_KEY, BatchOp.OP_SET_INDEX => {
            var obj_val: ActiveEngine.Value = undefined;
            var obj_is_obj = false;
            var obj_free = false;
            var rc = plan_mod.resolveCompiledOperand(frame, regs, constants, cop.target, lp, fp, &obj_val, &obj_is_obj, &obj_free);
            if (rc != 0) return rc;
            defer if (obj_free) ActiveEngine.freeValue(frame.ctx, obj_val);
            var val_v: ActiveEngine.Value = undefined;
            var val_is_obj = false;
            var val_free = false;
            var moved_owned = false;
            if ((cop.last_use_mask & plan_mod.LAST_USE_THIS_OR_VAL) != 0 and
                cop.this_or_val.kind == .reg and
                !(cop.target.kind == .reg and cop.target.index == cop.this_or_val.index))
            {
                const slot = &regs[cop.this_or_val.index];
                if ((slot.flags & (ph.BATCH_REG_LIVE | ph.BATCH_REG_OWNED)) == (ph.BATCH_REG_LIVE | ph.BATCH_REG_OWNED)) {
                    val_v = slot.val;
                    slot.flags = 0;
                    moved_owned = true;
                }
            }
            if (!moved_owned) {
                rc = plan_mod.resolveCompiledOperand(frame, regs, constants, cop.this_or_val, lp, fp, &val_v, &val_is_obj, &val_free);
                if (rc != 0) return rc;
            }
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                const m = backend.ActiveEngineModule;
                const consumed = if (moved_owned or val_free) val_v else ActiveEngine.dupValue(frame.ctx, val_v);
                const set_rc = if (cop.opcode == BatchOp.OP_SET_KEY)
                    m.qjs.JS_SetProperty(frame.ctx, obj_val, @intCast(keys[cop.key_idx].qjs_atom), consumed)
                else
                    m.qjs.JS_SetPropertyUint32(frame.ctx, obj_val, cop.aux, consumed);
                if (set_rc < 0) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), null, out_exception);
                return 0;
            }
            defer if (moved_owned or val_free) ActiveEngine.freeValue(frame.ctx, val_v);
            const m = @import("../backend/jsc.zig");
            const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
            var exc: m.jsc.JSValueRef = null;
            const target: m.jsc.JSObjectRef = if (obj_is_obj) @ptrCast(@constCast(obj_val)) else switch (ph.jscCoerceObject(frame, op_exec, obj_val, out_exception)) {
                .ok => |obj| obj,
                .status => |st| return st,
            };
            if (cop.opcode == BatchOp.OP_SET_KEY) {
                m.jsc.JSObjectSetProperty(ctx_ref, target, @ptrFromInt(keys[cop.key_idx].jsc_str), val_v, 0, &exc);
            } else {
                m.jsc.JSObjectSetPropertyAtIndex(ctx_ref, target, cop.aux, val_v, &exc);
            }
            if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
            return 0;
        },
        BatchOp.OP_CALL, BatchOp.OP_CALL_KEY => return execCompiledCallOp(frame, op_exec, regs, regs_written, keys, constants, cop, lp, fp, out_locals, out_f64, out_exception),
        else => return 2,
    }
}

noinline fn execCompiledCallOp(
    frame: *ph.LocalFrame,
    op_exec: *ph.OpExecution,
    regs: []BatchReg,
    regs_written: *bool,
    keys: []const plan_mod.PreparedKey,
    constants: []const u64,
    cop: *const plan_mod.CompiledOp,
    lp: []const u64,
    fp: []const f64,
    out_locals: []u64,
    out_f64: ?*f64,
    out_exception: *u64,
) c_int {
    const argc: usize = cop.argc;
    var arg_vals: [4]ActiveEngine.Value = undefined;
    var free_mask: u8 = 0;
    defer if (free_mask != 0) {
        var fi: usize = 0;
        while (fi < argc) : (fi += 1) if ((free_mask & (@as(u8, 1) << @intCast(fi))) != 0) ActiveEngine.freeValue(frame.ctx, arg_vals[fi]);
    };
    var ai: usize = 0;
    while (ai < argc) : (ai += 1) {
        var a_obj = false;
        var a_free = false;
        const rc = plan_mod.resolveCompiledOperand(frame, regs, constants, cop.args[ai], lp, fp, &arg_vals[ai], &a_obj, &a_free);
        if (rc != 0) return rc;
        if (a_free) free_mask |= @as(u8, 1) << @intCast(ai);
    }

    var t_val: ActiveEngine.Value = undefined;
    var t_obj = false;
    var t_free = false;
    var rc = plan_mod.resolveCompiledOperand(frame, regs, constants, cop.target, lp, fp, &t_val, &t_obj, &t_free);
    if (rc != 0) return rc;
    defer if (t_free) ActiveEngine.freeValue(frame.ctx, t_val);

    if (cop.opcode == BatchOp.OP_CALL_KEY) {
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            const fn_val = m.qjs.JS_GetProperty(frame.ctx, t_val, @intCast(keys[cop.key_idx].qjs_atom));
            if (m.c_api.jsIsException(fn_val)) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), fn_val, out_exception);
            defer m.c_api.jsbay_qjs_JS_FreeValue(frame.ctx, fn_val);
            const raw = m.qjs.JS_Call(frame.ctx, fn_val, t_val, @intCast(argc), if (argc == 0) null else @ptrCast(@constCast(&arg_vals)));
            if (m.c_api.jsIsException(raw)) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
            return finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, raw, false);
        }
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        const target_obj: m.jsc.JSObjectRef = if (t_obj) @ptrCast(@constCast(t_val)) else switch (ph.jscCoerceObject(frame, op_exec, t_val, out_exception)) {
            .ok => |obj| obj,
            .status => |st| return st,
        };
        const fn_val = m.jsc.JSObjectGetProperty(ctx_ref, target_obj, @ptrFromInt(keys[cop.key_idx].jsc_str), &exc);
        if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
        if (fn_val == null or !m.jsc.JSValueIsObject(ctx_ref, fn_val)) return ph.finishTypeError(frame, op_exec, "value is not callable", out_exception);
        const ret = m.jsc.JSObjectCallAsFunction(ctx_ref, @ptrCast(@constCast(fn_val)), target_obj, argc, if (argc == 0) null else &arg_vals, &exc);
        if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
        return finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, ret, false);
    }

    const this_is_undef = plan_mod.isUndefinedConstant(constants, cop.this_or_val);
    var this_val = ph.defaultUndefinedBackendValue(frame.ctx);
    var this_obj = false;
    var this_free = false;
    if (!this_is_undef) {
        rc = plan_mod.resolveCompiledOperand(frame, regs, constants, cop.this_or_val, lp, fp, &this_val, &this_obj, &this_free);
        if (rc != 0) return rc;
    }
    defer if (this_free) ActiveEngine.freeValue(frame.ctx, this_val);

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const raw = m.qjs.JS_Call(frame.ctx, t_val, this_val, @intCast(argc), if (argc == 0) null else @ptrCast(@constCast(&arg_vals)));
        if (m.c_api.jsIsException(raw)) return ph.finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
        return finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, raw, false);
    }
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    if (!t_obj and (t_val == null or !m.jsc.JSValueIsObject(ctx_ref, t_val))) return ph.finishTypeError(frame, op_exec, "value is not callable", out_exception);
    const fn_obj: m.jsc.JSObjectRef = @ptrCast(@constCast(t_val));
    const sloppy_this = (cop.flags & BatchOp.FLAG_SLOPPY_THIS) != 0;
    var exc: m.jsc.JSValueRef = null;
    var ret: m.jsc.JSValueRef = null;
    if (sloppy_this and (this_is_undef or (!this_obj and (this_val == null or m.jsc.JSValueIsUndefined(ctx_ref, this_val))))) {
        ret = m.jsc.JSObjectCallAsFunction(ctx_ref, fn_obj, null, argc, if (argc == 0) null else &arg_vals, &exc);
    } else if (!this_is_undef and (this_obj or (this_val != null and m.jsc.JSValueIsObject(ctx_ref, this_val)))) {
        ret = m.jsc.JSObjectCallAsFunction(ctx_ref, fn_obj, @ptrCast(@constCast(this_val)), argc, if (argc == 0) null else &arg_vals, &exc);
    } else {
        const call_fn = frame.getJscCallFn() orelse return 6;
        var s_args: [5]m.jsc.JSValueRef = undefined;
        s_args[0] = this_val;
        for (arg_vals[0..argc], 0..) |a, ai2| s_args[1 + ai2] = a;
        ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, fn_obj, 1 + argc, &s_args, &exc);
    }
    if (exc != null) return ph.finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
    return finishCompiledProduced(frame, regs, regs_written, cop, out_locals, out_f64, ret, false);
}
