//! Backend value boxing, unboxing, operand resolution, and type-error adaptation.
const std = @import("std");
const backend_native = @import("../backend.zig").native;
const builtin = @import("builtin");
const ls = @import("local_scope.zig");
const backend = ls.backend;
const api_backend = ls.api_backend;
const hyper_value = ls.hyper_value;
const sso_api = ls.sso_api;
const ActiveEngine = ls.ActiveEngine;
const HyperValue = ls.HyperValue;
const INLINE_SLOTS_CAP = ls.INLINE_SLOTS_CAP;
const CHUNK_SHIFT = ls.CHUNK_SHIFT;
const CHUNK_MASK = ls.CHUNK_MASK;
const ScopeError = ls.ScopeError;
const decodeLocalSlot = ls.decodeLocalSlot;
const FLAG_OWNED = ls.FLAG_OWNED;
const FLAG_IS_OBJ = ls.FLAG_IS_OBJ;
const FLAG_IS_STR = ls.FLAG_IS_STR;
const FLAG_JSC_STRING_REF = ls.FLAG_JSC_STRING_REF;
const LocalFrame = ls.LocalFrame;
const isBridgeLocalBackend = ls.isBridgeLocalBackend;
const isHandleLocalBackend = ls.isHandleLocalBackend;
const OpExecution = ls.OpExecution;

pub fn qjsInt32FromVal(raw: ActiveEngine.Value) i32 {
    const m = backend.ActiveEngineModule;
    if (comptime @hasField(m.qjs.JSValueUnion, "int32")) return raw.u.int32;
    return @bitCast(@as(u32, @truncate(raw.u.uint64)));
}

pub fn qjsMkValInt32(tag: i64, val: i32) ActiveEngine.Value {
    const m = backend.ActiveEngineModule;
    if (comptime @hasField(m.qjs.JSValueUnion, "int32")) {
        return .{ .u = .{ .int32 = val }, .tag = tag };
    }
    return .{ .u = .{ .uint64 = @as(u32, @bitCast(val)) }, .tag = tag };
}

pub inline fn boxQjsValue(frame: *LocalFrame, raw_val: ActiveEngine.Value, owned: bool) ?u64 {
    const m = backend.ActiveEngineModule;
    if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
        return switch (raw_val.tag) {
            m.qjs.JS_TAG_UNDEFINED => hyper_value.VAL_UNDEFINED.raw,
            m.qjs.JS_TAG_NULL => hyper_value.VAL_NULL.raw,
            m.qjs.JS_TAG_BOOL => HyperValue.fromBool(qjsInt32FromVal(raw_val) != 0).raw,
            m.qjs.JS_TAG_INT => HyperValue.fromInt32(qjsInt32FromVal(raw_val)).raw,
            m.qjs.JS_TAG_FLOAT64 => HyperValue.fromFloat(raw_val.u.float64).raw,
            else => boxQjsRefValue(frame, raw_val, owned),
        };
    }
    return boxQjsRefValue(frame, raw_val, owned);
}

noinline fn boxQjsRefValue(frame: *LocalFrame, raw_val: ActiveEngine.Value, owned: bool) ?u64 {
    const m = backend.ActiveEngineModule;
    const c = m.c_api;
    if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
        switch (raw_val.tag) {
            m.qjs.JS_TAG_STRING => {
                const v = if (owned) raw_val else c.jsbay_qjs_JS_DupValue(frame.ctx, raw_val);
                return frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_STR);
            },
            m.qjs.JS_TAG_OBJECT => {
                const v = if (owned) raw_val else c.jsbay_qjs_JS_DupValue(frame.ctx, raw_val);
                return frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_OBJ);
            },
            else => {
                const v = if (owned) raw_val else c.jsbay_qjs_JS_DupValue(frame.ctx, raw_val);
                return frame.pushBackendWithFlags(v, FLAG_OWNED);
            },
        }
    }
    if (c.jsIsUndefined(raw_val)) return hyper_value.VAL_UNDEFINED.raw;
    if (c.jsIsNull(raw_val)) return hyper_value.VAL_NULL.raw;
    if (ActiveEngine.isBool(frame.ctx, raw_val)) return HyperValue.fromBool(ActiveEngine.toBool(frame.ctx, raw_val) orelse false).raw;
    if (ActiveEngine.isNumber(frame.ctx, raw_val)) {
        const f = ActiveEngine.toFloat64(frame.ctx, raw_val) orelse 0;
        if (owned) c.jsbay_qjs_JS_FreeValue(frame.ctx, raw_val);
        return HyperValue.fromFloat(f).raw;
    }
    const v = if (owned) raw_val else c.jsbay_qjs_JS_DupValue(frame.ctx, raw_val);
    return frame.pushBackendWithFlags(v, FLAG_OWNED);
}

pub fn boxJscValue(frame: *LocalFrame, raw_val: ActiveEngine.Value) ?u64 {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
    const jsc_val = backend_native.jsc_value;
    if (raw_val == null) return hyper_value.VAL_UNDEFINED.raw;
    if (common.isSentinel(raw_val)) return hyper_value.VAL_NULL.raw;
    if (comptime @sizeOf(usize) == 8) {
        if (jsc_val.hasVerifiedNanBox()) {
            if (jsc_val.decodeVerifiedPrimitive(raw_val)) |prim| return switch (prim) {
                .undefined => hyper_value.VAL_UNDEFINED.raw,
                .null_value => hyper_value.VAL_NULL.raw,
                .boolean => |b| HyperValue.fromBool(b).raw,
                .int32 => |i| HyperValue.fromInt32(i).raw,
                .float64 => |d| HyperValue.fromFloat(d).raw,
            };
        }
    }
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    return switch (m.jsc.JSValueGetType(ctx_ref, raw_val)) {
        m.jsc.kJSTypeUndefined => hyper_value.VAL_UNDEFINED.raw,
        m.jsc.kJSTypeNull => hyper_value.VAL_NULL.raw,
        m.jsc.kJSTypeBoolean => HyperValue.fromBool(m.jsc.JSValueToBoolean(ctx_ref, raw_val)).raw,
        m.jsc.kJSTypeNumber => blk: {
            var exc: m.jsc.JSValueRef = null;
            break :blk HyperValue.fromFloat(m.jsc.JSValueToNumber(ctx_ref, raw_val, &exc)).raw;
        },
        m.jsc.kJSTypeString => frame.pushBackendWithFlags(raw_val, FLAG_IS_STR),
        m.jsc.kJSTypeObject => frame.pushBackendWithFlags(raw_val, FLAG_IS_OBJ),
        else => frame.pushBackendWithFlags(raw_val, 0),
    };
}

pub fn boxBridgeValue(frame: *LocalFrame, raw_val: ActiveEngine.Value, comptime owned: bool) ?u64 {
    if (ActiveEngine.isUndefined(frame.ctx, raw_val)) {
        if (owned) ActiveEngine.freeValue(frame.ctx, raw_val);
        return hyper_value.VAL_UNDEFINED.raw;
    }
    if (ActiveEngine.isNull(frame.ctx, raw_val)) {
        if (owned) ActiveEngine.freeValue(frame.ctx, raw_val);
        return hyper_value.VAL_NULL.raw;
    }
    if (ActiveEngine.isBool(frame.ctx, raw_val)) {
        const b = ActiveEngine.toBool(frame.ctx, raw_val) orelse false;
        if (owned) ActiveEngine.freeValue(frame.ctx, raw_val);
        return HyperValue.fromBool(b).raw;
    }
    if (ActiveEngine.isNumber(frame.ctx, raw_val)) {
        const f = ActiveEngine.toFloat64(frame.ctx, raw_val) orelse 0;
        if (owned) ActiveEngine.freeValue(frame.ctx, raw_val);
        return HyperValue.fromFloat(f).raw;
    }
    const type_flags: u8 = if (ActiveEngine.isString(frame.ctx, raw_val)) FLAG_IS_STR else if (ActiveEngine.isObjectVal(frame.ctx, raw_val)) FLAG_IS_OBJ else 0;
    const flags: u8 = type_flags | (if (owned) FLAG_OWNED else 0);
    return frame.pushBackendWithFlags(raw_val, flags);
}

/// Convert an owned backend return value (JSObjectCallAsFunction / JSObjectGetProperty / QJS JSValue) into a Local without unnecessary boxing or JSC Protect.
pub inline fn captureOwnedBackendResult(frame: *LocalFrame, raw_val: ActiveEngine.Value) ?u64 {
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        return boxQjsValue(frame, raw_val, true);
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        return boxJscValue(frame, raw_val);
    }
    if (comptime isHandleLocalBackend()) {
        return boxBridgeValue(frame, raw_val, true);
    }
    _ = .{ frame, raw_val };
    return null;
}

/// Adopt a value produced by `api_backend` (already refcounted on QuickJS and `JSValueProtect`ed on JSC) into a Local without double-protecting on JSC.
pub fn captureProtectedBackendResult(frame: *LocalFrame, val: ActiveEngine.Value) ?u64 {
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        return boxQjsValue(frame, val, true);
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = backend_native.jsc;
        const common = backend_native.jsc_common;
        if (val == null) return hyper_value.VAL_UNDEFINED.raw;
        if (common.isSentinel(val)) return hyper_value.VAL_NULL.raw;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        return switch (m.jsc.JSValueGetType(ctx_ref, val)) {
            m.jsc.kJSTypeUndefined, m.jsc.kJSTypeNull, m.jsc.kJSTypeBoolean, m.jsc.kJSTypeNumber => blk: {
                defer ActiveEngine.freeValue(frame.ctx, val);
                break :blk boxJscValue(frame, val);
            },
            m.jsc.kJSTypeString => frame.pushBackendWithFlags(val, FLAG_OWNED | FLAG_IS_STR),
            m.jsc.kJSTypeObject => frame.pushBackendWithFlags(val, FLAG_OWNED | FLAG_IS_OBJ),
            else => frame.pushBackendWithFlags(val, FLAG_OWNED),
        };
    }
    if (comptime isHandleLocalBackend()) {
        return boxBridgeValue(frame, val, true);
    }
    _ = .{ frame, val };
    return null;
}

pub inline fn boxBorrowedQjsVmArg(frame: *LocalFrame, raw_val: ActiveEngine.Value) ?u64 {
    const m = backend.ActiveEngineModule;
    const c = m.c_api;
    if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
        return switch (raw_val.tag) {
            m.qjs.JS_TAG_UNDEFINED => hyper_value.VAL_UNDEFINED.raw,
            m.qjs.JS_TAG_NULL => hyper_value.VAL_NULL.raw,
            m.qjs.JS_TAG_BOOL => HyperValue.fromBool(qjsInt32FromVal(raw_val) != 0).raw,
            m.qjs.JS_TAG_INT => HyperValue.fromInt32(qjsInt32FromVal(raw_val)).raw,
            m.qjs.JS_TAG_FLOAT64 => HyperValue.fromFloat(raw_val.u.float64).raw,
            // QuickJS holds caller `this_val` / `argv` rooted on the VM stack until the C callback returns, so borrowing without JS_DupValue/FLAG_OWNED is lifetime-safe while any retain/escape/return still duplicates.
            m.qjs.JS_TAG_STRING => frame.pushBackendWithFlags(raw_val, FLAG_IS_STR),
            m.qjs.JS_TAG_OBJECT => frame.pushBackendWithFlags(raw_val, FLAG_IS_OBJ),
            else => frame.pushBackendWithFlags(raw_val, 0),
        };
    }
    if (c.jsIsUndefined(raw_val)) return hyper_value.VAL_UNDEFINED.raw;
    if (c.jsIsNull(raw_val)) return hyper_value.VAL_NULL.raw;
    if (ActiveEngine.isBool(frame.ctx, raw_val)) return HyperValue.fromBool(ActiveEngine.toBool(frame.ctx, raw_val) orelse false).raw;
    if (ActiveEngine.isNumber(frame.ctx, raw_val)) {
        return HyperValue.fromFloat(ActiveEngine.toFloat64(frame.ctx, raw_val) orelse 0).raw;
    }
    return frame.pushBackendWithFlags(raw_val, 0);
}

/// Convert a borrowed VM value (e.g. callback receiver / argument) into a Local without modifying its VM reference count unless duplicated for heap storage.
pub inline fn boxBorrowedToLocal(frame: *LocalFrame, raw_val: ActiveEngine.Value) ?u64 {
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        return boxBorrowedQjsVmArg(frame, raw_val);
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        return boxJscValue(frame, raw_val);
    }
    if (comptime isHandleLocalBackend()) {
        return boxBridgeValue(frame, raw_val, false);
    }
    _ = .{ frame, raw_val };
    return null;
}

pub fn finishTypeError(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    message: [:0]const u8,
    out_exception: *u64,
) ScopeError {
    const type_err = api_backend.typeError(frame.ctx, message);
    const ok = op_exec.finishOkOrTeardown();
    if (!ok) {
        switch (type_err) {
            .ok => |v| ActiveEngine.freeValue(frame.ctx, v),
            .exception => |v| ActiveEngine.freeValue(frame.ctx, v),
            .out_of_memory => {},
        }
        return error.InstanceNotFound;
    }
    switch (type_err) {
        .exception => |ev| {
            out_exception.* = frame.pushBackendOwned(ev, true) orelse return error.OutOfMemory;
            return error.Exception;
        },
        .ok => |v| {
            ActiveEngine.freeValue(frame.ctx, v);
            return error.OutOfMemory;
        },
        .out_of_memory => return error.OutOfMemory,
    }
}

pub const ResolvedOperand = struct {
    val: ActiveEngine.Value,
    needs_free: bool = false,
    is_obj: bool = false,
    is_str: bool = false,
    is_jsc_string_ref: bool = false,
    pin_frame: ?*LocalFrame = null,
    prev_pinned_ceil: usize = 0,
};

pub const ResolveOperandResult = union(enum) { ok: ResolvedOperand, stale, oom };

pub fn promoteJscStringSlot(owner: *LocalFrame, slot_idx: usize, raw_str_ptr: ActiveEngine.Value) ?ActiveEngine.Value {
    if (comptime !backend.active_traits.uses_jsc_c_api) {
        _ = .{ owner, slot_idx };
        return raw_str_ptr;
    }
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(owner.ctx);
    const js_str: m.jsc.JSStringRef = @ptrFromInt(@intFromPtr(raw_str_ptr));
    const val = m.jsc.JSValueMakeString(ctx_ref, js_str) orelse return null;
    if (slot_idx < INLINE_SLOTS_CAP) {
        const slot_ptr: *volatile ActiveEngine.Value = &owner.inline_vals[slot_idx];
        slot_ptr.* = val;
        owner.inline_flags[slot_idx] = (owner.inline_flags[slot_idx] & ~FLAG_JSC_STRING_REF) | FLAG_IS_STR;
        m.jsc.JSStringRelease(js_str);
        return val;
    }
    m.jsc.JSValueProtect(ctx_ref, val);
    const ovf_idx = slot_idx - INLINE_SLOTS_CAP;
    const chunk = owner.chunks.items[ovf_idx >> CHUNK_SHIFT];
    const off = ovf_idx & CHUNK_MASK;
    chunk.vals[off] = val;
    chunk.flags[off] = (chunk.flags[off] & ~FLAG_JSC_STRING_REF) | FLAG_OWNED | FLAG_IS_STR;
    m.jsc.JSStringRelease(js_str);
    return val;
}

pub inline fn resolveLocalOperandPinned(frame: *LocalFrame, raw: u64) ResolveOperandResult {
    return resolveLocalOperandImpl(frame, raw, true, false);
}

pub inline fn resolveLocalOperandUtf8Pinned(frame: *LocalFrame, raw: u64) ResolveOperandResult {
    return resolveLocalOperandImpl(frame, raw, true, true);
}

pub inline fn resolveLocalOperandImpl(frame: *LocalFrame, raw: u64, pin_slot: bool, comptime allow_jsc_str_ref: bool) ResolveOperandResult {
    if (raw == 0) return .stale;
    if (decodeLocalSlot(raw)) |decoded| {
        const found = frame.resolveSlotFast(decoded) orelse return .stale;
        var val = found.val;
        var flags = found.flags;
        var is_jsc_ref = false;
        if (comptime backend.active_traits.uses_jsc_c_api) {
            if ((flags & FLAG_JSC_STRING_REF) != 0) {
                if (allow_jsc_str_ref) {
                    is_jsc_ref = true;
                } else {
                    val = promoteJscStringSlot(found.owner_frame, found.slot_idx, val) orelse return .oom;
                    flags = (flags & ~FLAG_JSC_STRING_REF) | FLAG_IS_STR;
                }
            }
        }
        var pin_frame: ?*LocalFrame = null;
        var prev_pinned_ceil: usize = 0;
        if (pin_slot) {
            pin_frame = found.owner_frame;
            prev_pinned_ceil = found.owner_frame.pinned_ceil;
            const required_ceil = found.slot_idx + 1;
            if (found.owner_frame.pinned_ceil < required_ceil) {
                found.owner_frame.pinned_ceil = required_ceil;
            }
        }
        return .{ .ok = .{
            .val = val,
            .needs_free = false,
            .is_obj = (flags & FLAG_IS_OBJ) != 0,
            .is_str = is_jsc_ref or (flags & FLAG_IS_STR) != 0,
            .is_jsc_string_ref = is_jsc_ref,
            .pin_frame = pin_frame,
            .prev_pinned_ceil = prev_pinned_ceil,
        } };
    }
    const hv = HyperValue{ .raw = raw };
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (hv.isInt32()) return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32()) } };
            if (hv.isDouble()) {
                const d = hv.asFloat();
                if (d >= -2147483648.0 and d <= 2147483647.0) {
                    const i: i32 = @intFromFloat(d);
                    if (@as(f64, @floatFromInt(i)) == d and @as(u64, @bitCast(d)) != 0x8000_0000_0000_0000) {
                        return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_INT, i) } };
                    }
                }
                return .{ .ok = .{ .val = .{ .u = .{ .float64 = d }, .tag = m.qjs.JS_TAG_FLOAT64 } } };
            }
            if (hv.isUndefined()) return .{ .ok = .{ .val = m.c_api.JS_UNDEFINED } };
            if (hv.isNull()) return .{ .ok = .{ .val = m.c_api.JS_NULL } };
            if (hv.isBool()) return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool())) } };
        }
    } else if (comptime backend.active_traits.uses_jsc_c_api) {
        const jsc_val = backend_native.jsc_value;
        if (comptime @sizeOf(usize) == 8) {
            if (jsc_val.hasVerifiedNanBox()) {
                if (hv.isInt32()) return .{ .ok = .{ .val = jsc_val.nanBoxInt32(hv.asInt32()) } };
                if (hv.isDouble()) return .{ .ok = .{ .val = jsc_val.nanBoxDouble(hv.asFloat()) } };
                if (hv.isUndefined()) return .{ .ok = .{ .val = jsc_val.NANBOX_UNDEFINED } };
                if (hv.isNull()) return .{ .ok = .{ .val = jsc_val.NANBOX_NULL } };
                if (hv.isBool()) return .{ .ok = .{ .val = if (hv.asBool()) jsc_val.NANBOX_TRUE else jsc_val.NANBOX_FALSE } };
            }
        }
    }
    return resolvePrimitiveOperandSlow(frame, raw, pin_slot);
}

pub noinline fn resolvePrimitiveOperandSlow(frame: *LocalFrame, raw: u64, pin_slot: bool) ResolveOperandResult {
    const hv = HyperValue{ .raw = raw };
    if (!hv.isPrimitive()) return .stale;
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (hv.isUndefined()) return .{ .ok = .{ .val = m.c_api.JS_UNDEFINED } };
            if (hv.isNull()) return .{ .ok = .{ .val = m.c_api.JS_NULL } };
            if (hv.isBool()) return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool())) } };
            if (hv.isInt32()) return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32()) } };
            if (hv.isDouble()) return .{ .ok = .{ .val = .{ .u = .{ .float64 = hv.asFloat() }, .tag = m.qjs.JS_TAG_FLOAT64 } } };
        }
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = backend_native.jsc;
        const jsc_val = backend_native.jsc_value;
        if (comptime @sizeOf(usize) == 8) {
            if (jsc_val.hasVerifiedNanBox()) {
                if (hv.isUndefined()) return .{ .ok = .{ .val = jsc_val.NANBOX_UNDEFINED } };
                if (hv.isNull()) return .{ .ok = .{ .val = jsc_val.NANBOX_NULL } };
                if (hv.isBool()) return .{ .ok = .{ .val = if (hv.asBool()) jsc_val.NANBOX_TRUE else jsc_val.NANBOX_FALSE } };
                if (hv.isInt32()) return .{ .ok = .{ .val = jsc_val.nanBoxInt32(hv.asInt32()) } };
                if (hv.isDouble()) return .{ .ok = .{ .val = jsc_val.nanBoxDouble(hv.asFloat()) } };
            }
        }
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        if (hv.isUndefined()) return .{ .ok = .{ .val = m.jsc.JSValueMakeUndefined(ctx_ref) } };
        if (hv.isNull()) return .{ .ok = .{ .val = m.jsc.JSValueMakeNull(ctx_ref) } };
        if (hv.isBool()) return .{ .ok = .{ .val = m.jsc.JSValueMakeBoolean(ctx_ref, hv.asBool()) } };
        if (hv.isInt32()) return .{ .ok = .{ .val = m.jsc.JSValueMakeNumber(ctx_ref, @floatFromInt(hv.asInt32())) } };
        if (hv.isDouble()) return .{ .ok = .{ .val = m.jsc.JSValueMakeNumber(ctx_ref, hv.asFloat()) } };
    }
    if (hv.isUndefined()) return .{ .ok = .{ .val = ActiveEngine.undefinedValue(), .needs_free = false } };
    if (hv.isNull()) return .{ .ok = .{ .val = ActiveEngine.nullValue(), .needs_free = false } };
    if (hv.isBool()) {
        const v = ActiveEngine.newBoolVal(frame.ctx, hv.asBool());
        if (comptime isHandleLocalBackend()) if (v == null) return .oom;
        return .{ .ok = .{ .val = v, .needs_free = comptime isHandleLocalBackend() } };
    }
    if (hv.isInt32()) {
        const v = ActiveEngine.newInt32Val(frame.ctx, hv.asInt32());
        if (comptime isHandleLocalBackend()) if (v == null) return .oom;
        return .{ .ok = .{ .val = v, .needs_free = comptime isHandleLocalBackend() } };
    }
    if (hv.isDouble()) {
        const v = ActiveEngine.newFloat64Val(frame.ctx, hv.asFloat());
        if (comptime isHandleLocalBackend()) if (v == null) return .oom;
        return .{ .ok = .{ .val = v, .needs_free = comptime isHandleLocalBackend() } };
    }
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const slice = sso_api.copyValidatedSso(hv, &sso_buf) orelse return .stale;
        if (comptime backend.active_traits.uses_jsc_c_api) {
            const m = backend_native.jsc;
            const common = backend_native.jsc_common;
            const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
            const js_str = common.jsStringFromSlice(slice) orelse return .oom;
            defer m.jsc.JSStringRelease(js_str);
            const str_val = m.jsc.JSValueMakeString(ctx_ref, js_str) orelse return .oom;
            if (pin_slot) {
                m.jsc.JSValueProtect(ctx_ref, str_val);
                return .{ .ok = .{ .val = str_val, .needs_free = true, .is_str = true } };
            }
            return .{ .ok = .{ .val = str_val, .needs_free = false, .is_str = true } };
        }
        const str_val = ActiveEngine.newStringVal(frame.ctx, slice);
        if (comptime backend.active_traits.uses_quickjs_c_api) {
            const m = backend.ActiveEngineModule;
            if (m.c_api.jsIsException(str_val)) {
                const exc = m.qjs.JS_GetException(frame.ctx);
                ActiveEngine.freeValue(frame.ctx, exc);
                return .oom;
            }
        } else if (comptime isHandleLocalBackend()) {
            if (str_val == null) return .oom;
        }
        return .{ .ok = .{ .val = str_val, .needs_free = true, .is_str = true } };
    }
    return .stale;
}

pub inline fn freeOperand(ctx: ActiveEngine.Context, op: ResolvedOperand) void {
    if (op.pin_frame) |pf| {
        pf.pinned_ceil = op.prev_pinned_ceil;
    }
    if (op.needs_free) ActiveEngine.freeValue(ctx, op.val);
}
