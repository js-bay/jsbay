//! Local call, construct, indexed access, JSON, and ArrayBuffer operations.
const std = @import("std");
const backend_native = @import("../backend.zig").native;
const builtin = @import("builtin");
const ls = @import("local_scope.zig");
const backend = ls.backend;
const engine_thread = ls.engine_thread;
const api_backend = ls.api_backend;
const value_buffers = ls.value_buffers;
const hyper_value = ls.hyper_value;
const ActiveEngine = ls.ActiveEngine;
const HyperValue = ls.HyperValue;
const ScopeError = ls.ScopeError;
const decodeLocalSlot = ls.decodeLocalSlot;
const FLAG_OWNED = ls.FLAG_OWNED;
const FLAG_IS_OBJ = ls.FLAG_IS_OBJ;
const LocalFrame = ls.LocalFrame;
const findActiveScope = ls.findActiveScope;
const checkScopeOperationalWithFlags = ls.checkScopeOperationalWithFlags;
const checkScopeOperational = ls.checkScopeOperational;
const isBridgeLocalBackend = ls.isBridgeLocalBackend;
const isHandleLocalBackend = ls.isHandleLocalBackend;
const finishBackendResult = ls.finishBackendResult;
const escargotOpResult = ls.escargotOpResult;
const BridgeLocalValC = ls.BridgeLocalValC;
const OpExecution = ls.OpExecution;
const qjsMkValInt32 = ls.qjsMkValInt32;
const captureOwnedBackendResult = ls.captureOwnedBackendResult;
const captureProtectedBackendResult = ls.captureProtectedBackendResult;
const finishTypeError = ls.finishTypeError;
const ResolvedOperand = ls.ResolvedOperand;
const resolveLocalOperandPinned = ls.resolveLocalOperandPinned;
const resolveLocalOperandImpl = ls.resolveLocalOperandImpl;
const freeOperand = ls.freeOperand;
const simd_utf = @import("simd_utf");
const resolveLocalToBridgeVal = ls.resolveLocalToBridgeVal;
const finishBridgeLocalResult = ls.finishBridgeLocalResult;
const jscCoerceObject = ls.jscCoerceObject;
const INLINE_ARGS_CAP = ls.INLINE_ARGS_CAP;

pub const ResolvedArgs = struct {
    frame: *LocalFrame,
    argc: usize,
    stack_vals: [INLINE_ARGS_CAP]ActiveEngine.Value = undefined,
    stack_ops: [INLINE_ARGS_CAP]ResolvedOperand = undefined,
    heap_vals: std.ArrayList(ActiveEngine.Value) = .empty,
    heap_ops: std.ArrayList(ResolvedOperand) = .empty,
    resolved_count: usize = 0,

    fn slice(self: *const ResolvedArgs) []const ActiveEngine.Value {
        return if (self.argc <= INLINE_ARGS_CAP) self.stack_vals[0..self.argc] else self.heap_vals.items;
    }

    fn deinit(self: *ResolvedArgs) void {
        if (self.argc <= INLINE_ARGS_CAP) {
            var unwind_idx = self.resolved_count;
            while (unwind_idx > 0) {
                unwind_idx -= 1;
                freeOperand(self.frame.ctx, self.stack_ops[unwind_idx]);
            }
        } else {
            var unwind_idx = self.heap_ops.items.len;
            while (unwind_idx > 0) {
                unwind_idx -= 1;
                freeOperand(self.frame.ctx, self.heap_ops.items[unwind_idx]);
            }
        }
        self.heap_vals.deinit(self.frame.allocator);
        self.heap_ops.deinit(self.frame.allocator);
    }

    fn resolveInto(self: *ResolvedArgs, raw_args_opt: ?[*]const u64) ScopeError!void {
        const raw_args = raw_args_opt orelse return;
        if (self.argc <= INLINE_ARGS_CAP) {
            for (raw_args[0..self.argc], 0..) |raw_arg, idx| {
                const arg_op = switch (resolveLocalOperandPinned(self.frame, raw_arg)) {
                    .ok => |v| v,
                    .stale => return error.StaleValue,
                    .oom => return error.OutOfMemory,
                };
                self.stack_vals[idx] = arg_op.val;
                self.stack_ops[idx] = arg_op;
                self.resolved_count += 1;
            }
        } else {
            for (raw_args[0..self.argc]) |raw_arg| {
                const arg_op = switch (resolveLocalOperandPinned(self.frame, raw_arg)) {
                    .ok => |v| v,
                    .stale => return error.StaleValue,
                    .oom => return error.OutOfMemory,
                };
                self.heap_vals.append(self.frame.allocator, arg_op.val) catch {
                    freeOperand(self.frame.ctx, arg_op);
                    return error.OutOfMemory;
                };
                self.heap_ops.append(self.frame.allocator, arg_op) catch {
                    _ = self.heap_vals.pop();
                    freeOperand(self.frame.ctx, arg_op);
                    return error.OutOfMemory;
                };
                if (comptime @import("builtin").is_test) {
                    if (ls.after_arg_resolved_hook_for_testing) |hook| hook(self.frame.instance_id, self.heap_ops.items.len);
                }
            }
        }
    }
};

pub fn localCallFixed(
    comptime argc: usize,
    scope: u64,
    fn_local: u64,
    this_local: u64,
    args_fixed: [argc]u64,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    const frame = findActiveScope(scope) orelse {
        @branchHint(.cold);
        out_value.* = 0;
        out_exception.* = 0;
        return error.StaleValue;
    };
    const op_flags = checkScopeOperationalWithFlags(frame) catch |err| {
        @branchHint(.cold);
        out_value.* = 0;
        out_exception.* = 0;
        return err;
    };
    return localCallFixedWithFrame(argc, frame, op_flags, fn_local, this_local, args_fixed, out_value, out_exception);
}

pub inline fn resolveFixedArgToJsc(
    frame: *LocalFrame,
    raw_arg: u64,
    out_val: *backend_native.jsc.jsc.JSValueRef,
    s_ops: []ResolvedOperand,
    pin_count: *usize,
) ScopeError!void {
    const jsc_val = backend_native.jsc_value;
    if (comptime @sizeOf(usize) == 8) {
        if (jsc_val.hasVerifiedNanBox() and decodeLocalSlot(raw_arg) == null) {
            const hv = HyperValue{ .raw = raw_arg };
            if (hv.isInt32()) {
                out_val.* = jsc_val.nanBoxInt32(hv.asInt32());
                return;
            }
            if (hv.isDouble()) {
                out_val.* = jsc_val.nanBoxDouble(hv.asFloat());
                return;
            }
            if (hv.isUndefined()) {
                out_val.* = jsc_val.NANBOX_UNDEFINED;
                return;
            }
            if (hv.isNull()) {
                out_val.* = jsc_val.NANBOX_NULL;
                return;
            }
            if (hv.isBool()) {
                out_val.* = if (hv.asBool()) jsc_val.NANBOX_TRUE else jsc_val.NANBOX_FALSE;
                return;
            }
        }
    }
    const arg_op = switch (resolveLocalOperandPinned(frame, raw_arg)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    out_val.* = arg_op.val;
    if (arg_op.pin_frame != null or arg_op.needs_free) {
        s_ops[pin_count.*] = arg_op;
        pin_count.* += 1;
    }
}

pub inline fn resolveFixedArgToBackend(
    frame: *LocalFrame,
    raw_arg: u64,
    out_val: *ActiveEngine.Value,
    arg_ops: []ResolvedOperand,
    pin_count: *usize,
) ScopeError!void {
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (decodeLocalSlot(raw_arg) == null) {
                const hv = HyperValue{ .raw = raw_arg };
                if (hv.isInt32()) {
                    out_val.* = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32());
                    return;
                }
                if (hv.isDouble()) {
                    out_val.* = qjsNumberFromHyperDouble(m, hv.asFloat());
                    return;
                }
                if (hv.isUndefined()) {
                    out_val.* = m.c_api.JS_UNDEFINED;
                    return;
                }
                if (hv.isNull()) {
                    out_val.* = m.c_api.JS_NULL;
                    return;
                }
                if (hv.isBool()) {
                    out_val.* = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool()));
                    return;
                }
            }
        }
    }
    const arg_op = switch (resolveLocalOperandPinned(frame, raw_arg)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    out_val.* = arg_op.val;
    if (arg_op.pin_frame != null or arg_op.needs_free) {
        arg_ops[pin_count.*] = arg_op;
        pin_count.* += 1;
    }
}

pub inline fn defaultUndefinedBackendValue(ctx: ActiveEngine.Context) ActiveEngine.Value {
    if (comptime backend.active_traits.uses_quickjs_c_api) return backend.ActiveEngineModule.c_api.JS_UNDEFINED;
    if (comptime backend.active_traits.uses_jsc_c_api) {
        const jsc_val = backend_native.jsc_value;
        if (comptime @sizeOf(usize) == 8) {
            if (jsc_val.hasVerifiedNanBox()) return jsc_val.NANBOX_UNDEFINED;
        }
        return backend_native.jsc.jsc.JSValueMakeUndefined(@ptrCast(ctx));
    }
    return ActiveEngine.undefinedValue();
}

inline fn qjsNumberFromHyperDouble(comptime m: type, d: f64) m.qjs.JSValue {
    if (d >= -2147483648.0 and d <= 2147483647.0) {
        const i: i32 = @intFromFloat(d);
        if (@as(f64, @floatFromInt(i)) == d and @as(u64, @bitCast(d)) != 0x8000_0000_0000_0000) {
            return qjsMkValInt32(m.qjs.JS_TAG_INT, i);
        }
    }
    return .{ .u = .{ .float64 = d }, .tag = m.qjs.JS_TAG_FLOAT64 };
}

const FastArgResult = enum(u8) { ok, fallback, oom };

noinline fn resolveQjsFastOtherSlow(
    comptime m: type,
    frame: *LocalFrame,
    raw_arg: u64,
    out_val: *m.qjs.JSValue,
    sso_mask: *u8,
    idx: usize,
) FastArgResult {
    @branchHint(.cold);
    const hv = HyperValue{ .raw = raw_arg };
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const bytes = ls.sso_api.copyValidatedSso(hv, &sso_buf) orelse return .fallback;
        const s = m.qjs.JS_NewStringLen(frame.ctx, if (bytes.len == 0) "" else bytes.ptr, bytes.len);
        if (m.c_api.jsIsException(s)) {
            const pending = m.qjs.JS_GetException(frame.ctx);
            m.c_api.jsbay_qjs_JS_FreeValue(frame.ctx, pending);
            return .oom;
        }
        out_val.* = s;
        sso_mask.* |= @as(u8, 1) << @intCast(idx);
        return .ok;
    }
    if (hv.isUndefined()) {
        out_val.* = m.c_api.JS_UNDEFINED;
        return .ok;
    }
    if (hv.isNull()) {
        out_val.* = m.c_api.JS_NULL;
        return .ok;
    }
    if (hv.isBool()) {
        out_val.* = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool()));
        return .ok;
    }
    return .fallback;
}

inline fn resolveQjsFastArg(
    comptime m: type,
    frame: *LocalFrame,
    raw_arg: u64,
    out_val: *m.qjs.JSValue,
    max_ceil: *usize,
    sso_mask: *u8,
    idx: usize,
) FastArgResult {
    const hv = HyperValue{ .raw = raw_arg };
    if (hv.isDouble()) {
        out_val.* = qjsNumberFromHyperDouble(m, hv.asFloat());
        return .ok;
    }
    if (decodeLocalSlot(raw_arg)) |ad| {
        const ah: usize = ad.hint;
        if (ah < ls.INLINE_SLOTS_CAP and ah < frame.cursor and frame.inline_tokens[ah] == ad.token) {
            out_val.* = frame.inline_vals[ah];
            if (ah + 1 > max_ceil.*) max_ceil.* = ah + 1;
            return .ok;
        }
        return .fallback;
    }
    if (hv.isInt32()) {
        out_val.* = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32());
        return .ok;
    }
    return resolveQjsFastOtherSlow(m, frame, raw_arg, out_val, sso_mask, idx);
}

noinline fn freeQjsSsoArgs(comptime m: type, ctx: ActiveEngine.Context, arg_vals: []m.qjs.JSValue, sso_mask: u8) void {
    @branchHint(.cold);
    var mask = sso_mask;
    while (mask != 0) {
        const bit: usize = @ctz(mask);
        mask &= mask - 1;
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, arg_vals[bit]);
    }
}

inline fn tryQjsFastCall(
    comptime fixed_argc: ?usize,
    frame: *LocalFrame,
    op_flags: u32,
    fn_local: u64,
    this_local: u64,
    raw_args: []const u64,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!bool {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return false;
    const m = backend.ActiveEngineModule;
    if (comptime !(@typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64"))) return false;
    const argc: usize = if (fixed_argc) |n| n else raw_args.len;
    if (argc > 8 or this_local != hyper_value.VAL_UNDEFINED.raw or !frame.in_turn) return false;
    if ((op_flags & ls.instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0) return false;
    const ts = frame.turn_state orelse return false;
    if (ts.terminated) return false;
    if ((op_flags & ls.instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
        const ctrl = ts.control_state orelse return false;
        if (ls.runtime_control.shouldAbortFast(ctrl)) return false;
    }
    const fn_dec = decodeLocalSlot(fn_local) orelse return false;
    const fn_hint: usize = fn_dec.hint;
    if (fn_hint >= ls.INLINE_SLOTS_CAP or fn_hint >= frame.cursor or frame.inline_tokens[fn_hint] != fn_dec.token) return false;

    const fn_val = frame.inline_vals[fn_hint];
    const saved_ceil = frame.pinned_ceil;
    var max_ceil = @max(saved_ceil, fn_hint + 1);
    const buf_len: usize = if (fixed_argc) |n| (if (n == 0) 1 else n) else 8;
    var arg_vals: [buf_len]m.qjs.JSValue = undefined;
    var sso_mask: u8 = 0;

    if (comptime fixed_argc) |n| {
        inline for (0..n) |idx| {
            switch (resolveQjsFastArg(m, frame, raw_args[idx], &arg_vals[idx], &max_ceil, &sso_mask, idx)) {
                .ok => {},
                .fallback => {
                    if (sso_mask != 0) freeQjsSsoArgs(m, frame.ctx, &arg_vals, sso_mask);
                    return false;
                },
                .oom => {
                    if (sso_mask != 0) freeQjsSsoArgs(m, frame.ctx, &arg_vals, sso_mask);
                    return error.OutOfMemory;
                },
            }
        }
    } else {
        for (raw_args, 0..) |raw_arg, idx| {
            switch (resolveQjsFastArg(m, frame, raw_arg, &arg_vals[idx], &max_ceil, &sso_mask, idx)) {
                .ok => {},
                .fallback => {
                    if (sso_mask != 0) freeQjsSsoArgs(m, frame.ctx, &arg_vals, sso_mask);
                    return false;
                },
                .oom => {
                    if (sso_mask != 0) freeQjsSsoArgs(m, frame.ctx, &arg_vals, sso_mask);
                    return error.OutOfMemory;
                },
            }
        }
    }

    const need_ceil = max_ceil != saved_ceil;
    if (need_ceil) frame.pinned_ceil = max_ceil;
    if (frame.pending_utf8_bytes != null or frame.pending_json_bytes != null or frame.prev != null) {
        @branchHint(.cold);
        frame.bumpMutationEpoch();
    }
    const argv_ptr: [*c]m.qjs.JSValue = if (argc == 0) null else &arg_vals;
    const raw = m.qjs.JS_Call(frame.ctx, fn_val, m.c_api.JS_UNDEFINED, @intCast(argc), argv_ptr);
    if (need_ceil) frame.pinned_ceil = saved_ceil;
    if (sso_mask != 0) freeQjsSsoArgs(m, frame.ctx, &arg_vals, sso_mask);
    if (m.c_api.jsIsException(raw)) {
        @branchHint(.cold);
        const exc = m.qjs.JS_GetException(frame.ctx);
        if (ts.control_state) |ctrl| {
            if (ls.runtime_control.shouldAbortFast(ctrl)) ts.terminated = true;
        }
        if ((frame.inst.op_flags.load(.acquire) & ls.instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0) {
            ts.terminated = true;
            ts.aborted_err = error.InstanceNotFound;
            ActiveEngine.freeValue(frame.ctx, exc);
            return error.InstanceNotFound;
        }
        out_value.* = 0;
        out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
        return error.Exception;
    }
    if ((frame.inst.op_flags.load(.acquire) & ls.instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0) {
        @branchHint(.cold);
        out_value.* = 0;
        ts.terminated = true;
        ts.aborted_err = error.InstanceNotFound;
        if (raw.tag < 0) ActiveEngine.freeValue(frame.ctx, raw);
        return error.InstanceNotFound;
    }
    out_value.* = captureOwnedBackendResult(frame, raw) orelse {
        @branchHint(.cold);
        out_value.* = 0;
        return error.OutOfMemory;
    };
    return true;
}

pub inline fn localCallFixedWithFrame(
    comptime argc: usize,
    frame: *LocalFrame,
    op_flags: u32,
    fn_local: u64,
    this_local: u64,
    args_fixed: [argc]u64,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    if (try tryQjsFastCall(argc, frame, op_flags, fn_local, this_local, &args_fixed, out_value, out_exception)) return;
    return localCallFixedSlow(argc, frame, op_flags, fn_local, this_local, args_fixed, out_value, out_exception);
}

noinline fn localCallFixedSlow(
    comptime argc: usize,
    frame: *LocalFrame,
    op_flags: u32,
    fn_local: u64,
    this_local: u64,
    args_fixed: [argc]u64,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    @branchHint(.cold);
    out_value.* = 0;

    const fn_op = switch (resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, fn_op);

    if (comptime isBridgeLocalBackend()) {
        return executeBridgeCallSlice(frame, op_flags, fn_op, this_local, &args_fixed, out_value, out_exception);
    }

    const this_is_undef = this_local == hyper_value.VAL_UNDEFINED.raw;
    const this_op: ResolvedOperand = if (this_is_undef)
        .{ .val = defaultUndefinedBackendValue(frame.ctx) }
    else switch (resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer if (!this_is_undef) freeOperand(frame.ctx, this_op);

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const jsc_mod = backend_native.jsc;
        if (this_is_undef or (!this_op.is_obj and (this_op.val == null or !jsc_mod.jsc.JSValueIsObject(@ptrCast(frame.ctx), this_op.val)))) {
            if (comptime argc == 0) {
                const s_args = [_]jsc_mod.jsc.JSValueRef{this_op.val};
                return executeJscCallWithFunctionCallFlags(frame, op_flags, fn_op, &s_args, out_value, out_exception);
            }
            var s_ops: [argc]ResolvedOperand = undefined;
            var s_args: [1 + argc]jsc_mod.jsc.JSValueRef = undefined;
            s_args[0] = this_op.val;
            var pin_count: usize = 0;
            defer {
                var idx = pin_count;
                while (idx > 0) {
                    idx -= 1;
                    freeOperand(frame.ctx, s_ops[idx]);
                }
            }
            inline for (0..argc) |idx| {
                try resolveFixedArgToJsc(frame, args_fixed[idx], &s_args[1 + idx], &s_ops, &pin_count);
            }
            return executeJscCallWithFunctionCallFlags(frame, op_flags, fn_op, &s_args, out_value, out_exception);
        }
    }

    if (comptime argc == 0) {
        return executeLocalCallFlags(frame, op_flags, 0, fn_op, this_op, this_is_undef, &.{}, out_value, out_exception);
    }

    var arg_vals: [argc]ActiveEngine.Value = undefined;
    var arg_ops: [argc]ResolvedOperand = undefined;
    var pin_count: usize = 0;
    defer {
        var idx = pin_count;
        while (idx > 0) {
            idx -= 1;
            freeOperand(frame.ctx, arg_ops[idx]);
        }
    }
    inline for (0..argc) |idx| {
        try resolveFixedArgToBackend(frame, args_fixed[idx], &arg_vals[idx], &arg_ops, &pin_count);
    }
    return executeLocalCallFlags(frame, op_flags, 0, fn_op, this_op, this_is_undef, &arg_vals, out_value, out_exception);
}

pub const CALL_FLAG_SLOPPY_THIS: u32 = 1 << 0;

pub fn localCall(scope: u64, fn_local: u64, this_local: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) ScopeError!void {
    return localCallWithBehaviorFlags(scope, fn_local, this_local, args, argc, 0, out_value, out_exception);
}

pub fn localCallWithBehaviorFlags(scope: u64, fn_local: u64, this_local: u64, args: ?[*]const u64, argc: usize, call_flags: u32, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    if ((call_flags & ~CALL_FLAG_SLOPPY_THIS) != 0) return error.InvalidArgument;
    if (args == null and argc != 0) return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    const op_flags = try checkScopeOperationalWithFlags(frame);
    return localCallWithFrame(frame, op_flags, call_flags, fn_local, this_local, args, argc, out_value, out_exception);
}

pub inline fn localCallWithFrame(frame: *LocalFrame, op_flags: u32, call_flags: u32, fn_local: u64, this_local: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;

    if (argc <= 8) {
        const arg_slice: []const u64 = if (argc == 0 or args == null) &.{} else args.?[0..argc];
        if (try tryQjsFastCall(null, frame, op_flags, fn_local, this_local, arg_slice, out_value, out_exception)) return;
    }

    const fn_op = switch (resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, fn_op);
    if (comptime isBridgeLocalBackend()) {
        const arg_slice: []const u64 = if (argc == 0 or args == null) &.{} else args.?[0..argc];
        return executeBridgeCallSlice(frame, op_flags, fn_op, this_local, arg_slice, out_value, out_exception);
    }

    if (argc > 8) {
        return localCallManySlow(frame, op_flags, call_flags, fn_op, this_local, args, argc, out_value, out_exception);
    }

    const this_is_undef = this_local == hyper_value.VAL_UNDEFINED.raw;
    const sloppy_this = (call_flags & CALL_FLAG_SLOPPY_THIS) != 0;
    const this_op: ResolvedOperand = if (this_is_undef)
        .{ .val = defaultUndefinedBackendValue(frame.ctx) }
    else switch (resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer if (!this_is_undef) freeOperand(frame.ctx, this_op);

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const jsc_mod = backend_native.jsc;
        if ((!sloppy_this and this_is_undef) or (!this_is_undef and !this_op.is_obj and (this_op.val == null or !jsc_mod.jsc.JSValueIsObject(@ptrCast(frame.ctx), this_op.val)))) {
            var s_ops: [8]ResolvedOperand = undefined;
            var s_args: [9]jsc_mod.jsc.JSValueRef = undefined;
            s_args[0] = this_op.val;
            var pin_count: usize = 0;
            defer {
                var idx = pin_count;
                while (idx > 0) {
                    idx -= 1;
                    freeOperand(frame.ctx, s_ops[idx]);
                }
            }
            if (argc > 0) {
                const raw_args = args.?;
                for (raw_args[0..argc], 0..) |raw_arg, idx| {
                    try resolveFixedArgToJsc(frame, raw_arg, &s_args[1 + idx], &s_ops, &pin_count);
                }
            }
            return executeJscCallWithFunctionCallFlags(frame, op_flags, fn_op, s_args[0 .. 1 + argc], out_value, out_exception);
        }
    }

    var arg_vals: [8]ActiveEngine.Value = undefined;
    var arg_ops: [8]ResolvedOperand = undefined;
    var pin_count: usize = 0;
    defer {
        var idx = pin_count;
        while (idx > 0) {
            idx -= 1;
            freeOperand(frame.ctx, arg_ops[idx]);
        }
    }
    if (argc > 0) {
        const raw_args = args.?;
        for (raw_args[0..argc], 0..) |raw_arg, idx| {
            try resolveFixedArgToBackend(frame, raw_arg, &arg_vals[idx], &arg_ops, &pin_count);
        }
    }
    return executeLocalCallFlags(frame, op_flags, call_flags, fn_op, this_op, this_is_undef, arg_vals[0..argc], out_value, out_exception);
}

pub inline fn executeJscCallWithFunctionCallFlags(
    frame: *LocalFrame,
    op_flags: u32,
    fn_op: ResolvedOperand,
    s_args: []const backend_native.jsc.jsc.JSValueRef,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    if (!fn_op.is_obj and !m.jsc.JSValueIsObject(ctx_ref, fn_op.val)) {
        return finishTypeError(frame, &op_exec, "value is not callable", out_exception);
    }
    const target: m.jsc.JSObjectRef = @ptrCast(@constCast(fn_op.val));
    const call_fn = frame.getJscCallFn() orelse return error.OutOfMemory;
    var exc: m.jsc.JSValueRef = null;
    const ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, target, s_args.len, s_args.ptr, &exc);
    if (exc != null) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
    if (exc != null) {
        out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
        return error.Exception;
    }
    if (ret == null) return error.OutOfMemory;
    out_value.* = captureOwnedBackendResult(frame, ret) orelse return error.OutOfMemory;
}

noinline fn localCallManySlow(
    frame: *LocalFrame,
    op_flags: u32,
    call_flags: u32,
    fn_op: ResolvedOperand,
    this_local: u64,
    args: ?[*]const u64,
    argc: usize,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    if (comptime isBridgeLocalBackend()) {
        return executeBridgeCallSlice(frame, op_flags, fn_op, this_local, if (argc == 0 or args == null) &.{} else args.?[0..argc], out_value, out_exception);
    }
    const this_op = switch (resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, this_op);

    var resolved = ResolvedArgs{ .frame = frame, .argc = argc };
    defer resolved.deinit();
    try resolved.resolveInto(args);
    return executeLocalCallFlags(frame, op_flags, call_flags, fn_op, this_op, this_local == hyper_value.VAL_UNDEFINED.raw, resolved.slice(), out_value, out_exception);
}

pub inline fn executeLocalCallFlags(
    frame: *LocalFrame,
    op_flags: u32,
    call_flags: u32,
    fn_op: ResolvedOperand,
    this_op: ResolvedOperand,
    this_is_undef: bool,
    call_args: []const ActiveEngine.Value,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        if (call_args.len > std.math.maxInt(c_int)) return error.InvalidArgument;
        const m = backend.ActiveEngineModule;
        const argv_ptr: [*c]m.qjs.JSValue = if (call_args.len == 0) null else @ptrCast(@constCast(call_args.ptr));
        const raw = m.qjs.JS_Call(frame.ctx, fn_op.val, this_op.val, @intCast(call_args.len), argv_ptr);
        const caught_exc: ?ActiveEngine.Value = if (m.c_api.jsIsException(raw)) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else ActiveEngine.freeValue(frame.ctx, raw);
            return error.InstanceNotFound;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        out_value.* = captureOwnedBackendResult(frame, raw) orelse return error.OutOfMemory;
        return;
    }

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = backend_native.jsc;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        if (!fn_op.is_obj and !m.jsc.JSValueIsObject(ctx_ref, fn_op.val)) {
            return finishTypeError(frame, &op_exec, "value is not callable", out_exception);
        }
        const target: m.jsc.JSObjectRef = @ptrCast(@constCast(fn_op.val));
        const sloppy_this = (call_flags & CALL_FLAG_SLOPPY_THIS) != 0;
        var exc: m.jsc.JSValueRef = null;
        var ret: m.jsc.JSValueRef = null;
        if (this_is_undef and sloppy_this) {
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, target, null, call_args.len, call_args.ptr, &exc);
        } else if (!this_is_undef and (this_op.is_obj or (this_op.val != null and m.jsc.JSValueIsObject(ctx_ref, this_op.val)))) {
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, target, @ptrCast(@constCast(this_op.val)), call_args.len, call_args.ptr, &exc);
        } else {
            const call_fn = frame.getJscCallFn() orelse return error.OutOfMemory;
            if (call_args.len <= 4) {
                var s_args: [5]m.jsc.JSValueRef = undefined;
                s_args[0] = this_op.val;
                for (call_args, 0..) |a, idx| s_args[1 + idx] = a;
                ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, target, 1 + call_args.len, &s_args, &exc);
            } else {
                const call_inline_cap = INLINE_ARGS_CAP + 1;
                var s_args: [call_inline_cap]m.jsc.JSValueRef = undefined;
                var h_args = std.ArrayList(m.jsc.JSValueRef).empty;
                defer h_args.deinit(frame.allocator);
                const eff_args: []const m.jsc.JSValueRef = if (call_args.len <= INLINE_ARGS_CAP) blk: {
                    s_args[0] = this_op.val;
                    @memcpy(s_args[1 .. 1 + call_args.len], call_args);
                    break :blk s_args[0 .. 1 + call_args.len];
                } else blk: {
                    h_args.ensureTotalCapacityPrecise(frame.allocator, call_args.len + 1) catch return error.OutOfMemory;
                    h_args.appendAssumeCapacity(this_op.val);
                    h_args.appendSliceAssumeCapacity(call_args);
                    break :blk h_args.items;
                };
                ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, target, eff_args.len, eff_args.ptr, &exc);
            }
        }
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        if (ret == null) return error.OutOfMemory;
        out_value.* = captureOwnedBackendResult(frame, ret) orelse return error.OutOfMemory;
        return;
    }

    if (comptime backend.active_backend == .escargot) {
        return finishBackendResult(frame, &op_exec, api_backend.call(frame.allocator, frame.ctx, fn_op.val, this_op.val, call_args), out_value, out_exception);
    }
    return error.Unsupported;
}

pub const BridgeResolvedArgs = struct {
    frame: *LocalFrame,
    argc: usize,
    stack_bvs: [INLINE_ARGS_CAP]BridgeLocalValC = undefined,
    stack_ops: [INLINE_ARGS_CAP]ResolvedOperand = undefined,
    stack_count: usize = 0,
    heap_bvs: std.ArrayList(BridgeLocalValC) = .empty,
    heap_ops: std.ArrayList(ResolvedOperand) = .empty,

    fn slice(self: *const BridgeResolvedArgs) []const BridgeLocalValC {
        return if (self.argc <= INLINE_ARGS_CAP) self.stack_bvs[0..self.argc] else self.heap_bvs.items;
    }

    fn deinit(self: *BridgeResolvedArgs) void {
        if (self.argc <= INLINE_ARGS_CAP) {
            var i = self.stack_count;
            while (i > 0) {
                i -= 1;
                freeOperand(self.frame.ctx, self.stack_ops[i]);
            }
        } else {
            var i = self.heap_ops.items.len;
            while (i > 0) {
                i -= 1;
                freeOperand(self.frame.ctx, self.heap_ops.items[i]);
            }
        }
        self.heap_ops.deinit(self.frame.allocator);
        self.heap_bvs.deinit(self.frame.allocator);
    }

    fn resolveSlice(self: *BridgeResolvedArgs, raw_args: []const u64) ScopeError!void {
        if (raw_args.len <= INLINE_ARGS_CAP) {
            for (raw_args, 0..) |raw_arg, idx| {
                var need = false;
                var op: ResolvedOperand = undefined;
                try resolveLocalToBridgeVal(self.frame, raw_arg, &self.stack_bvs[idx], &op, &need);
                if (need) {
                    self.stack_ops[self.stack_count] = op;
                    self.stack_count += 1;
                }
            }
            return;
        }
        self.heap_bvs.ensureTotalCapacityPrecise(self.frame.allocator, raw_args.len) catch return error.OutOfMemory;
        for (raw_args) |raw_arg| {
            var bv: BridgeLocalValC = undefined;
            var op: ResolvedOperand = undefined;
            var need = false;
            try resolveLocalToBridgeVal(self.frame, raw_arg, &bv, &op, &need);
            if (need) {
                self.heap_ops.append(self.frame.allocator, op) catch {
                    freeOperand(self.frame.ctx, op);
                    return error.OutOfMemory;
                };
            }
            self.heap_bvs.appendAssumeCapacity(bv);
            if (comptime @import("builtin").is_test) {
                if (ls.after_arg_resolved_hook_for_testing) |hook| hook(self.frame.instance_id, self.heap_ops.items.len);
            }
        }
    }
};

pub fn executeBridgeCallSlice(
    frame: *LocalFrame,
    op_flags: u32,
    fn_op: ResolvedOperand,
    this_local: u64,
    args_locals: []const u64,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    if (!fn_op.is_obj and !ActiveEngine.isFunction(frame.ctx, fn_op.val)) {
        var err_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
        defer err_exec.abortEarly();
        return finishTypeError(frame, &err_exec, "value is not callable", out_exception);
    }
    var this_bv: BridgeLocalValC = undefined;
    var this_op: ResolvedOperand = undefined;
    var this_free = false;
    try resolveLocalToBridgeVal(frame, this_local, &this_bv, &this_op, &this_free);
    defer if (this_free) freeOperand(frame.ctx, this_op);

    var resolved = BridgeResolvedArgs{ .frame = frame, .argc = args_locals.len };
    defer resolved.deinit();
    try resolved.resolveSlice(args_locals);
    const arg_bvs = resolved.slice();

    var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();
    const res = if (comptime backend.isV8Backend(backend.active_backend))
        backend_native.v8.v8_call_local(frame.ctx, fn_op.val, this_bv, if (arg_bvs.len == 0) null else arg_bvs.ptr, arg_bvs.len)
    else if (comptime backend.isHermesBackend(backend.active_backend))
        backend_native.hermes_local_ops.callLocal(frame.allocator, frame.ctx, fn_op.val, this_bv, if (arg_bvs.len == 0) null else arg_bvs.ptr, arg_bvs.len)
    else
        backend_native.jsvm.jsvm_call_local(frame.ctx, fn_op.val, this_bv, if (arg_bvs.len == 0) null else arg_bvs.ptr, arg_bvs.len);
    return finishBridgeLocalResult(frame, &op_exec, res, out_value, out_exception);
}

pub fn localGetIndex(scope: u64, object_local: u64, index: u32, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    const op_flags = try checkScopeOperationalWithFlags(frame);
    return localGetIndexWithFrame(frame, op_flags, object_local, index, out_value, out_exception);
}

pub inline fn localGetIndexWithFrame(frame: *LocalFrame, op_flags: u32, object_local: u64, index: u32, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    if (comptime isBridgeLocalBackend()) {
        var obj_bv: BridgeLocalValC = undefined;
        var obj_op: ResolvedOperand = undefined;
        var need_free = false;
        try resolveLocalToBridgeVal(frame, object_local, &obj_bv, &obj_op, &need_free);
        defer if (need_free) freeOperand(frame.ctx, obj_op);
        var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
        defer op_exec.abortEarly();
        const res = if (comptime backend.isV8Backend(backend.active_backend))
            backend_native.v8.v8_get_index_local(frame.ctx, obj_bv, index)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            backend_native.hermes_local_ops.getIndexLocal(frame.ctx, obj_bv, index)
        else
            backend_native.jsvm.jsvm_get_index_local(frame.ctx, obj_bv, index);
        return finishBridgeLocalResult(frame, &op_exec, res, out_value, out_exception);
    }
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);

    var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        const raw = m.qjs.JS_GetPropertyUint32(frame.ctx, obj_op.val, index);
        const caught_exc: ?ActiveEngine.Value = if (m.c_api.jsIsException(raw)) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else ActiveEngine.freeValue(frame.ctx, raw);
            return error.InstanceNotFound;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        out_value.* = captureOwnedBackendResult(frame, raw) orelse return error.OutOfMemory;
        return;
    }

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = backend_native.jsc;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else
            try jscCoerceObject(frame, &op_exec, obj_op.val, out_exception);
        const val = m.jsc.JSObjectGetPropertyAtIndex(ctx_ref, target, index, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        if (val == null) return error.OutOfMemory;
        out_value.* = captureOwnedBackendResult(frame, val) orelse return error.OutOfMemory;
        return;
    }
    if (comptime backend.active_backend == .escargot) {
        const c = backend_native.escargot;
        return finishBackendResult(frame, &op_exec, escargotOpResult(c.escargot_get_index_result(frame.ctx, obj_op.val, index)), out_value, out_exception);
    }
    return error.Unsupported;
}

pub fn localSetIndex(scope: u64, object_local: u64, index: u32, value_local: u64, out_exception: *u64) ScopeError!void {
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localSetIndexWithFrame(frame, object_local, index, value_local, out_exception);
}

pub inline fn localSetIndexWithFrame(frame: *LocalFrame, object_local: u64, index: u32, value_local: u64, out_exception: *u64) ScopeError!void {
    out_exception.* = 0;
    if (comptime isBridgeLocalBackend()) {
        var obj_bv: BridgeLocalValC = undefined;
        var obj_op: ResolvedOperand = undefined;
        var obj_free = false;
        try resolveLocalToBridgeVal(frame, object_local, &obj_bv, &obj_op, &obj_free);
        defer if (obj_free) freeOperand(frame.ctx, obj_op);
        var val_bv: BridgeLocalValC = undefined;
        var val_op: ResolvedOperand = undefined;
        var val_free = false;
        try resolveLocalToBridgeVal(frame, value_local, &val_bv, &val_op, &val_free);
        defer if (val_free) freeOperand(frame.ctx, val_op);
        var op_exec = try OpExecution.begin(frame, out_exception);
        defer op_exec.abortEarly();
        const res = if (comptime backend.isV8Backend(backend.active_backend))
            backend_native.v8.v8_set_index_local(frame.ctx, obj_bv, index, val_bv)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            backend_native.hermes_local_ops.setIndexLocal(frame.ctx, obj_bv, index, val_bv)
        else
            backend_native.jsvm.jsvm_set_index_local(frame.ctx, obj_bv, index, val_bv);
        return finishBridgeLocalResult(frame, &op_exec, res, null, out_exception);
    }
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);
    var val_op = switch (resolveLocalOperandPinned(frame, value_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, val_op);

    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        const consumed_val = if (val_op.needs_free) val_op.val else ActiveEngine.dupValue(frame.ctx, val_op.val);
        val_op.needs_free = false;
        const rc = m.qjs.JS_SetPropertyUint32(frame.ctx, obj_op.val, index, consumed_val);
        const caught_exc: ?ActiveEngine.Value = if (rc < 0) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc);
            return error.InstanceNotFound;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        return;
    }

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = backend_native.jsc;
        const set_strict = frame.getJscSetStrict() orelse return error.OutOfMemory;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        const key_val = m.jsc.JSValueMakeNumber(ctx_ref, @floatFromInt(index));
        const call_args = [_]m.jsc.JSValueRef{ obj_op.val, key_val, val_op.val };
        _ = m.jsc.JSObjectCallAsFunction(ctx_ref, set_strict, null, call_args.len, &call_args, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        return;
    }
    if (comptime backend.active_backend == .escargot) {
        const c = backend_native.escargot;
        var dummy: u64 = 0;
        return finishBackendResult(frame, &op_exec, escargotOpResult(c.escargot_set_index_result(frame.ctx, obj_op.val, index, val_op.val)), &dummy, out_exception);
    }
    return error.Unsupported;
}

pub fn localConstruct(scope: u64, fn_local: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    if (args == null and argc != 0) return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const fn_op = switch (resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, fn_op);

    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();

    if (comptime isBridgeLocalBackend()) {
        if ((!fn_op.is_obj and !ActiveEngine.isObjectVal(frame.ctx, fn_op.val)) or !ActiveEngine.isConstructor(frame.ctx, fn_op.val)) {
            return finishTypeError(frame, &op_exec, "value is not a constructor", out_exception);
        }
        var bresolved = BridgeResolvedArgs{ .frame = frame, .argc = argc };
        defer bresolved.deinit();
        if (argc > 0) try bresolved.resolveSlice(args.?[0..argc]);
        const b_args = bresolved.slice();
        const res = if (comptime backend.isV8Backend(backend.active_backend))
            backend_native.v8.v8_construct_local(frame.ctx, fn_op.val, if (b_args.len == 0) null else b_args.ptr, b_args.len)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            backend_native.hermes_local_ops.constructLocal(frame.allocator, frame.ctx, fn_op.val, if (b_args.len == 0) null else b_args.ptr, b_args.len)
        else
            backend_native.jsvm.jsvm_construct_local(frame.ctx, fn_op.val, if (b_args.len == 0) null else b_args.ptr, b_args.len);
        return finishBridgeLocalResult(frame, &op_exec, res, out_value, out_exception);
    }

    var resolved = ResolvedArgs{ .frame = frame, .argc = argc };
    defer resolved.deinit();
    try resolved.resolveInto(args);
    const ctor_args = resolved.slice();

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        if (ctor_args.len > std.math.maxInt(c_int)) return error.InvalidArgument;
        const m = backend.ActiveEngineModule;
        const argv_ptr: [*c]m.qjs.JSValue = @ptrCast(@constCast(if (ctor_args.len == 0) null else ctor_args.ptr));
        const raw = m.qjs.JS_CallConstructor(frame.ctx, fn_op.val, @intCast(ctor_args.len), argv_ptr);
        const caught_exc: ?ActiveEngine.Value = if (m.c_api.jsIsException(raw)) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else ActiveEngine.freeValue(frame.ctx, raw);
            return error.InstanceNotFound;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        out_value.* = captureOwnedBackendResult(frame, raw) orelse return error.OutOfMemory;
        return;
    }

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = backend_native.jsc;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        if ((!fn_op.is_obj and !m.jsc.JSValueIsObject(ctx_ref, fn_op.val)) or !m.jsc.JSObjectIsConstructor(ctx_ref, @ptrCast(@constCast(fn_op.val)))) {
            return finishTypeError(frame, &op_exec, "value is not a constructor", out_exception);
        }
        var exc: m.jsc.JSValueRef = null;
        const ret = m.jsc.JSObjectCallAsConstructor(ctx_ref, @ptrCast(@constCast(fn_op.val)), ctor_args.len, ctor_args.ptr, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        if (ret == null) return error.OutOfMemory;
        out_value.* = captureOwnedBackendResult(frame, ret) orelse return error.OutOfMemory;
        return;
    }
    if (comptime backend.active_backend == .escargot) {
        if ((!fn_op.is_obj and !ActiveEngine.isObjectVal(frame.ctx, fn_op.val)) or !ActiveEngine.isConstructor(frame.ctx, fn_op.val)) {
            return finishTypeError(frame, &op_exec, "value is not a constructor", out_exception);
        }
        return finishBackendResult(frame, &op_exec, api_backend.construct(frame.allocator, frame.ctx, fn_op.val, ctor_args), out_value, out_exception);
    }
    return error.Unsupported;
}

pub fn localNewJson(scope: u64, input: []const u8, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    const is_ascii_no_nul = if (comptime backend.active_traits.uses_jsc_c_api)
        backend_native.jsc_common.isAsciiNoNul(input)
    else
        simd_utf.isAscii(input);
    if (!is_ascii_no_nul and !std.unicode.utf8ValidateSlice(input)) return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    const op_flags = try checkScopeOperationalWithFlags(frame);
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        if (frame.in_turn and (op_flags & ls.instance_map.EngineInstance.OP_FLAG_TEARDOWN) == 0) {
            if (frame.turn_state) |ts| {
                const aborted = (op_flags & ls.instance_map.EngineInstance.OP_FLAG_ABORT) != 0 and
                    (if (ts.control_state) |ctrl| ls.runtime_control.shouldAbortFast(ctrl) else true);
                if (!ts.terminated and !aborted) {
                    const parsed = api_backend.parseJsonLocalClassified(frame.allocator, frame.ctx, input, is_ascii_no_nul);
                    if ((frame.inst.op_flags.load(.acquire) & ls.instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0) {
                        switch (parsed) {
                            .ok => |v| ActiveEngine.freeValue(frame.ctx, v),
                            .exception => |e| ActiveEngine.freeValue(frame.ctx, e),
                            .out_of_memory => {},
                        }
                        return error.InstanceNotFound;
                    }
                    switch (parsed) {
                        .ok => |v| {
                            out_value.* = captureOwnedBackendResult(frame, v) orelse return error.OutOfMemory;
                            return;
                        },
                        .exception => |e| {
                            out_exception.* = captureProtectedBackendResult(frame, e) orelse return error.OutOfMemory;
                            return error.Exception;
                        },
                        .out_of_memory => return error.OutOfMemory,
                    }
                }
            }
        }
    }
    var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();

    const parsed = api_backend.parseJsonLocalClassified(frame.allocator, frame.ctx, input, is_ascii_no_nul);
    if (!op_exec.finishOkOrTeardown()) {
        switch (parsed) {
            .ok => |v| if (comptime !backend.active_traits.uses_jsc_c_api) ActiveEngine.freeValue(frame.ctx, v),
            .exception => |e| ActiveEngine.freeValue(frame.ctx, e),
            .out_of_memory => {},
        }
        return error.InstanceNotFound;
    }
    switch (parsed) {
        .ok => |v| out_value.* = captureOwnedBackendResult(frame, v) orelse return error.OutOfMemory,
        .exception => |e| {
            out_exception.* = captureProtectedBackendResult(frame, e) orelse return error.OutOfMemory;
            return error.Exception;
        },
        .out_of_memory => return error.OutOfMemory,
    }
}

pub fn localToJsonInto(scope: u64, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) ScopeError!void {
    out_len.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localToJsonIntoWithFrame(frame, local_val, dst, capacity, out_len, out_exception);
}

pub inline fn localToJsonIntoWithFrame(frame: *LocalFrame, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) ScopeError!void {
    out_len.* = 0;
    out_exception.* = 0;
    if (local_val == hyper_value.VAL_UNDEFINED.raw) return error.InvalidArgument;
    const val_op = switch (resolveLocalOperandPinned(frame, local_val)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, val_op);

    if (frame.pending_json_bytes) |cached| {
        if (frame.pending_json_local == local_val and frame.pending_json_epoch == frame.mutation_epoch) {
            if (dst) |out_ptr| {
                if (capacity >= cached.len) {
                    if (cached.len > 0) @memcpy(out_ptr[0..cached.len], cached);
                    out_len.* = cached.len;
                    frame.clearPendingJson();
                    return;
                }
            }
            out_len.* = cached.len;
            return error.InvalidArgument;
        }
        frame.clearPendingJson();
    }

    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();

    const known_primitive = val_op.is_str or blk: {
        if (decodeLocalSlot(local_val) != null) break :blk false;
        const hv = HyperValue{ .raw = local_val };
        break :blk hv.isNull() or hv.isBool() or hv.isNumber() or hv.isSso();
    };
    var cached_retry: ?[]u8 = null;
    const res = api_backend.toJsonIntoCachedWithHint(frame.allocator, frame.ctx, val_op.val, val_op.is_obj, known_primitive, dst, capacity, out_len, &cached_retry);
    if (res == .exception) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (cached_retry) |buf| frame.allocator.free(buf);
        if (res == .exception) ActiveEngine.freeValue(frame.ctx, res.exception);
        return error.InstanceNotFound;
    }
    if (res == .buffer_too_small) {
        if (cached_retry) |buf| {
            frame.clearPendingJson();
            frame.pending_json_local = local_val;
            frame.pending_json_epoch = frame.mutation_epoch;
            frame.pending_json_bytes = buf;
            frame.has_cleanup = true;
        }
        return error.InvalidArgument;
    }
    if (cached_retry) |buf| frame.allocator.free(buf);
    switch (res) {
        .ok => {},
        .buffer_too_small, .invalid_argument => return error.InvalidArgument,
        .out_of_memory => return error.OutOfMemory,
        .exception => |e| {
            out_exception.* = captureProtectedBackendResult(frame, e) orelse return error.OutOfMemory;
            return error.Exception;
        },
    }
}

pub fn localNewArrayBuffer(scope: u64, data: ?[*]const u8, len: usize, out_value: *u64) ScopeError!void {
    out_value.* = 0;
    const bytes: []const u8 = if (data) |ptr| ptr[0..len] else if (len == 0) "" else return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    if (comptime backend.active_traits.uses_jsc_c_api) {
        const val = backend_native.jsc_value.newArrayBufferUnprotectedVal(frame.ctx, bytes) orelse return error.OutOfMemory;
        out_value.* = frame.pushBackendWithFlags(val, FLAG_IS_OBJ | ls.FLAG_IS_ARRAY_BUFFER) orelse return error.OutOfMemory;
        return;
    }
    switch (api_backend.newArrayBuffer(frame.ctx, bytes)) {
        .ok => |v| out_value.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_OBJ | ls.FLAG_IS_ARRAY_BUFFER) orelse return error.OutOfMemory,
        .exception => |e| {
            ActiveEngine.freeValue(frame.ctx, e);
            return error.OutOfMemory;
        },
        .out_of_memory => return error.OutOfMemory,
    }
}

pub const LocalBytesDeallocatorFn = ?*const fn (?*anyopaque, ?*anyopaque, usize) callconv(.c) void;
pub const LocalBufferBorrowFn = ?*const fn ([*]const u8, usize, ?*anyopaque) callconv(.c) c_int;

pub fn localNewArrayBufferNoCopy(
    scope: u64,
    bytes: ?*anyopaque,
    len: usize,
    deallocator: LocalBytesDeallocatorFn,
    user_data: ?*anyopaque,
    out_value: *u64,
) ScopeError!void {
    out_value.* = 0;
    if (len == 0) {
        if (deallocator) |dealloc| dealloc(user_data, bytes, 0);
        return localNewArrayBuffer(scope, null, 0, out_value);
    }
    if (bytes == null) {
        if (deallocator) |dealloc| dealloc(user_data, bytes, len);
        return error.InvalidArgument;
    }
    const frame = findActiveScope(scope) orelse {
        if (deallocator) |dealloc| dealloc(user_data, bytes, len);
        return error.StaleValue;
    };
    checkScopeOperational(frame) catch |err| {
        if (deallocator) |dealloc| dealloc(user_data, bytes, len);
        return err;
    };
    const reserved = frame.reserveSlot() orelse {
        if (deallocator) |dealloc| dealloc(user_data, bytes, len);
        return error.OutOfMemory;
    };
    const byte_ptr: [*]u8 = @ptrCast(bytes.?);
    const fin: ?value_buffers.BufferFinalizer = if (deallocator) |d| @ptrCast(d) else null;
    if (value_buffers.newArrayBufferFromBytesInContext(frame.ctx, byte_ptr, len, fin, user_data)) |val| {
        out_value.* = frame.commitReservedSlot(reserved, val, FLAG_OWNED | FLAG_IS_OBJ | ls.FLAG_IS_ARRAY_BUFFER);
        return;
    }
    frame.cancelReservedSlot(reserved);
    return error.OutOfMemory;
}

pub fn localCopyBufferInto(scope: u64, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) ScopeError!void {
    out_len.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localCopyBufferIntoWithFrame(frame, local_val, dst, capacity, out_len, out_exception);
}

pub inline fn localCopyBufferIntoWithFrame(frame: *LocalFrame, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) ScopeError!void {
    out_len.* = 0;
    out_exception.* = 0;
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        if (ls.decodeLocalSlot(local_val)) |decoded| {
            const hint: usize = decoded.hint;
            if (hint < ls.INLINE_SLOTS_CAP and hint < frame.cursor and frame.inline_tokens[hint] == decoded.token) {
                const flags = frame.inline_flags[hint];
                if ((flags & FLAG_IS_OBJ) != 0) {
                    const known_ab = (flags & ls.FLAG_IS_ARRAY_BUFFER) != 0;
                    switch (api_backend.copyBufferIntoWithHints(frame.ctx, frame.inline_vals[hint], true, known_ab, dst, capacity, out_len)) {
                        .ok => return,
                        .buffer_too_small, .invalid_argument => return error.InvalidArgument,
                        .out_of_memory => return error.OutOfMemory,
                        .exception => |e| {
                            if (frame.inst.isTeardownPendingAtomic()) {
                                ActiveEngine.freeValue(frame.ctx, e);
                                return error.InstanceNotFound;
                            }
                            out_exception.* = captureProtectedBackendResult(frame, e) orelse return error.OutOfMemory;
                            return error.Exception;
                        },
                    }
                }
            }
        }
    }
    const val_op = switch (resolveLocalOperandImpl(frame, local_val, false, false)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, val_op);

    switch (api_backend.copyBufferIntoWithKnownObj(frame.ctx, val_op.val, val_op.is_obj, dst, capacity, out_len)) {
        .ok => {},
        .buffer_too_small, .invalid_argument => return error.InvalidArgument,
        .out_of_memory => return error.OutOfMemory,
        .exception => |e| return finishBorrowException(frame, e, out_exception),
    }
}

fn finishBorrowException(frame: *LocalFrame, e: ActiveEngine.Value, out_exception: *u64) ScopeError {
    if (frame.inst.isTeardownPendingAtomic()) {
        ActiveEngine.freeValue(frame.ctx, e);
        return error.InstanceNotFound;
    }
    out_exception.* = captureProtectedBackendResult(frame, e) orelse return error.OutOfMemory;
    return error.Exception;
}

pub fn localWithBufferBytes(scope: u64, local_val: u64, callback: LocalBufferBorrowFn, user_data: ?*anyopaque, out_exception: *u64) ScopeError!c_int {
    out_exception.* = 0;
    const cb = callback orelse return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        if (ls.decodeLocalSlot(local_val)) |decoded| {
            const hint: usize = decoded.hint;
            if (hint < ls.INLINE_SLOTS_CAP and hint < frame.cursor and frame.inline_tokens[hint] == decoded.token) {
                const m = backend.ActiveEngineModule;
                var ptr: ?[*]u8 = null;
                var size: usize = 0;
                if (m.c_api.jsbay_qjs_buffer_window(frame.inline_vals[hint], &ptr, &size) != m.c_api.QJS_BUF_LIVE) {
                    return error.InvalidArgument;
                }
                const out_ptr: [*]const u8 = if (size == 0) @ptrFromInt(@alignOf(u8)) else (ptr orelse return error.InvalidArgument);
                var borrow_guard = engine_thread.BufferBorrowGuard{ .instance_id = frame.instance_id };
                borrow_guard.enter();
                defer borrow_guard.exit();
                const rc = cb(out_ptr, size, user_data);
                if (rc == 1) return error.InvalidArgument;
                return rc;
            }
        }
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        if (ls.decodeLocalSlot(local_val)) |decoded| {
            const hint: usize = decoded.hint;
            if (hint < ls.INLINE_SLOTS_CAP and hint < frame.cursor and frame.inline_tokens[hint] == decoded.token) {
                const m = backend_native.jsc;
                const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
                const val = frame.inline_vals[hint];
                var flags = frame.inline_flags[hint];
                var known_ab = (flags & ls.FLAG_IS_ARRAY_BUFFER) != 0;
                if (!known_ab and (flags & FLAG_IS_OBJ) != 0) {
                    var type_exc: m.jsc.JSValueRef = null;
                    const kind = m.jsc.JSValueGetTypedArrayType(ctx_ref, val, &type_exc);
                    if (type_exc != null) {
                        return switch (api_backend.jscBufferExceptionBorrow(frame.ctx, type_exc)) {
                            .ok => unreachable,
                            .invalid_argument => error.InvalidArgument,
                            .out_of_memory => error.OutOfMemory,
                            .exception => |e| finishBorrowException(frame, e, out_exception),
                        };
                    }
                    if (kind == m.jsc.kJSTypedArrayTypeArrayBuffer) {
                        flags |= ls.FLAG_IS_ARRAY_BUFFER;
                        frame.inline_flags[hint] = flags;
                        known_ab = true;
                    }
                }
                if (known_ab) {
                    const buffer: m.jsc.JSObjectRef = @constCast(val);
                    var exception: m.jsc.JSValueRef = null;
                    const ab_len = m.jsc.JSObjectGetArrayBufferByteLength(ctx_ref, buffer, &exception);
                    if (exception != null) {
                        return switch (api_backend.jscBufferExceptionBorrow(frame.ctx, exception)) {
                            .ok => unreachable,
                            .invalid_argument => error.InvalidArgument,
                            .out_of_memory => error.OutOfMemory,
                            .exception => |e| finishBorrowException(frame, e, out_exception),
                        };
                    }
                    if (ab_len > 0) {
                        const ptr = m.jsc.JSObjectGetArrayBufferBytesPtr(ctx_ref, buffer, &exception);
                        if (exception != null) {
                            return switch (api_backend.jscBufferExceptionBorrow(frame.ctx, exception)) {
                                .ok => unreachable,
                                .invalid_argument => error.InvalidArgument,
                                .out_of_memory => error.OutOfMemory,
                                .exception => |e| finishBorrowException(frame, e, out_exception),
                            };
                        }
                        const raw = ptr orelse return error.OutOfMemory;
                        var borrow_guard = engine_thread.BufferBorrowGuard{ .instance_id = frame.instance_id };
                        borrow_guard.enter();
                        defer borrow_guard.exit();
                        const rc = cb(@as([*]const u8, @ptrCast(raw)), ab_len, user_data);
                        if (rc == 1) return error.InvalidArgument;
                        return rc;
                    }
                }
            }
        }
    }
    const val_op = switch (resolveLocalOperandImpl(frame, local_val, false, false)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, val_op);

    var borrowed = switch (api_backend.acquireBorrowedBuffer(frame.ctx, val_op.val, val_op.is_obj)) {
        .ok => |b| b,
        .invalid_argument => return error.InvalidArgument,
        .out_of_memory => return error.OutOfMemory,
        .exception => |e| return finishBorrowException(frame, e, out_exception),
    };
    defer borrowed.deinit(frame.ctx);
    var borrow_guard = engine_thread.BufferBorrowGuard{ .instance_id = frame.instance_id };
    borrow_guard.enter();
    defer borrow_guard.exit();
    const ptr: [*]const u8 = if (borrowed.bytes.len == 0) @ptrFromInt(@alignOf(u8)) else borrowed.bytes.ptr;
    const rc = cb(ptr, borrowed.bytes.len, user_data);
    if (rc == 1) return error.InvalidArgument;
    return rc;
}
