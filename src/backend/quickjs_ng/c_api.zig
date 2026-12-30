//! QuickJS C-API surface: translated header, externs, type constants, sentinel JSValues, and tag-only predicates that every other submodule depends on.
//!
//! This is the ONLY place that imports the translated `quickjs.h`. Other quickjs/* submodules pull symbols through here.

const std = @import("std");
const sync = @import("wake_loop");

// Translated from vendor/quickjs-ng/quickjs.h by the build script.
pub const qjs = @import("qjs");
pub extern fn JS_NewStringUTF16(ctx: ?*qjs.JSContext, buf: [*]const u16, len: usize) qjs.JSValue;
pub extern fn JS_ToCStringLenUTF16(ctx: ?*qjs.JSContext, out_len: *usize, val: qjs.JSValue) ?[*]const u16;
pub extern fn JS_FreeCStringUTF16(ctx: ?*qjs.JSContext, ptr: ?[*]const u16) void;

// ---- Wrapper functions (inline functions exposed via qjs_wrapper.c) ----
pub extern fn jsbay_qjs_JS_NewString(ctx: ?*qjs.JSContext, str: [*:0]const u8) qjs.JSValue;
pub extern fn jsbay_qjs_JS_NewBool(ctx: ?*qjs.JSContext, val: c_int) qjs.JSValue;
pub extern fn jsbay_qjs_JS_NewInt32(ctx: ?*qjs.JSContext, val: i32) qjs.JSValue;
pub extern fn jsbay_qjs_JS_NewFloat64(ctx: ?*qjs.JSContext, val: f64) qjs.JSValue;
pub extern fn jsbay_qjs_JS_NewCFunction(ctx: ?*qjs.JSContext, func: ?*const fn (?*qjs.JSContext, qjs.JSValue, c_int, [*c]qjs.JSValue) callconv(.c) qjs.JSValue, name: [*:0]const u8, length: c_int) qjs.JSValue;
pub extern fn jsbay_qjs_JS_NewCFunctionMagic(ctx: ?*qjs.JSContext, func: ?*const fn (?*qjs.JSContext, qjs.JSValue, c_int, [*c]qjs.JSValue, c_int) callconv(.c) qjs.JSValue, name: [*:0]const u8, length: c_int, cproto: c_int, magic: c_int) qjs.JSValue;
pub extern fn jsbay_qjs_JS_NewCFunctionData(ctx: ?*qjs.JSContext, func: ?*const fn (?*qjs.JSContext, qjs.JSValue, c_int, [*c]qjs.JSValue, c_int, [*c]qjs.JSValue) callconv(.c) qjs.JSValue, name: [*:0]const u8, length: c_int, data: qjs.JSValue) qjs.JSValue;
pub extern fn jsbay_qjs_JS_IsFunction(ctx: ?*qjs.JSContext, val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_JS_ToCString(ctx: ?*qjs.JSContext, val: qjs.JSValue) ?[*:0]const u8;
pub extern fn jsbay_qjs_JS_DupValue(ctx: ?*qjs.JSContext, val: qjs.JSValue) qjs.JSValue;
pub extern fn jsbay_qjs_JS_FreeValue(ctx: ?*qjs.JSContext, val: qjs.JSValue) void;
pub extern fn jsbay_qjs_try_release_non_final(val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_JS_FreeCString(ctx: ?*qjs.JSContext, ptr: ?[*:0]const u8) void;
pub extern fn jsbay_qjs_JS_IsBool(val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_JS_IsNumber(val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_JS_IsString(val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_JS_IsSymbol(val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_JS_IsObject(val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_new_utf8_string(ctx: ?*qjs.JSContext, ptr: [*]const u8, len: usize, out_invalid: *c_int) qjs.JSValue;
pub extern fn jsbay_qjs_copy_utf8_into(val: qjs.JSValue, dst: ?[*]u8, cap: usize, out_len: *usize) c_int;
pub extern fn jsbay_qjs_free_inline_slots(ctx: ?*qjs.JSContext, vals: [*]const qjs.JSValue, flags: [*]u8, start: usize, end: usize) void;
pub extern fn jsbay_qjs_snapshot_globals(ctx: ?*qjs.JSContext, out_atoms: *?[*]u32, out_len: *usize) c_int;
pub extern fn jsbay_qjs_free_global_snapshot(ctx: ?*qjs.JSContext, atoms: ?[*]u32, len: usize) void;
pub extern fn jsbay_qjs_reset_globals(ctx: ?*qjs.JSContext, snap_atoms: ?[*]const u32, snap_len: usize) c_int;

// ---- ArrayBuffer / TypedArray externs ----
// These are regular (non-inline) functions exported by quickjs.c, so they can be declared directly as extern without a wrapper. size == 0 frees ptr and returns null. A non-zero size asks for a resize; returning null leaves ptr valid and reports failure.
pub const JSReallocArrayBufferDataFunc = fn (rt: ?*qjs.JSRuntime, opaque_ptr: ?*anyopaque, ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque;

pub extern fn jsbay_qjs_JS_NewArrayBuffer(
    ctx: ?*qjs.JSContext,
    buf: [*c]u8,
    len: usize,
    max_len: usize,
    realloc_func: ?*const JSReallocArrayBufferDataFunc,
    opaque_ptr: ?*anyopaque,
    is_shared: c_int,
) qjs.JSValue;
pub fn JS_NewArrayBuffer(
    ctx: ?*qjs.JSContext,
    buf: [*c]u8,
    len: usize,
    max_len: usize,
    realloc_func: ?*const JSReallocArrayBufferDataFunc,
    opaque_ptr: ?*anyopaque,
    is_shared: bool,
) qjs.JSValue {
    return jsbay_qjs_JS_NewArrayBuffer(ctx, buf, len, max_len, realloc_func, opaque_ptr, @intFromBool(is_shared));
}
pub extern fn JS_NewArrayBufferCopy(ctx: ?*qjs.JSContext, buf: [*c]const u8, len: usize) qjs.JSValue;
pub extern fn JS_GetArrayBuffer(ctx: ?*qjs.JSContext, psize: *usize, obj: qjs.JSValue) [*c]u8;
pub extern fn jsbay_qjs_JS_IsArrayBuffer(ctx: ?*qjs.JSContext, obj: qjs.JSValue) c_int;
pub const QJS_BUF_NOT_BUFFER: c_int = 0;
pub const QJS_BUF_LIVE: c_int = 1;
pub const QJS_BUF_DETACHED: c_int = 2;
pub const QJS_BUF_OOB: c_int = 3;
pub extern fn jsbay_qjs_buffer_window(val: qjs.JSValue, out_ptr: *?[*]u8, out_len: *usize) c_int;
pub extern fn jsbay_qjs_ab_slice(val: qjs.JSValue, out_ptr: *?[*]u8, out_len: *usize) c_int;
pub extern fn jsbay_qjs_ta_slice(val: qjs.JSValue, out_ptr: *?[*]u8, out_len: *usize, out_bpe: *usize, out_kind: *c_int) c_int;
pub extern fn jsbay_qjs_dv_info(val: qjs.JSValue, out_ab_ptr: *?[*]u8, out_ab_len: *usize, out_off: *usize, out_len: *usize) c_int;
pub fn JS_IsArrayBuffer(ctx: ?*qjs.JSContext, obj: qjs.JSValue) bool {
    return jsbay_qjs_JS_IsArrayBuffer(ctx, obj) != 0;
}
pub extern fn jsbay_qjs_JS_IsProxy(ctx: ?*qjs.JSContext, val: qjs.JSValue) c_int;
pub fn JS_IsProxy(ctx: ?*qjs.JSContext, val: qjs.JSValue) bool {
    return jsbay_qjs_JS_IsProxy(ctx, val) != 0;
}
pub extern fn JS_NewTypedArray(
    ctx: ?*qjs.JSContext,
    argc: c_int,
    argv: [*c]qjs.JSValue,
    array_type: c_int,
) qjs.JSValue;
pub extern fn JS_GetTypedArrayBuffer(
    ctx: ?*qjs.JSContext,
    obj: qjs.JSValue,
    pbyte_offset: ?*usize,
    pbyte_length: ?*usize,
    pbytes_per_element: ?*usize,
) qjs.JSValue;
pub extern fn JS_GetDataViewBuffer(
    ctx: ?*qjs.JSContext,
    obj: qjs.JSValue,
    pbyte_offset: ?*usize,
    pbyte_length: ?*usize,
) qjs.JSValue;
pub extern fn JS_IsDataView(obj: qjs.JSValue) bool;
pub extern fn jsbay_qjs_JS_GetTypedArrayType(ctx: ?*qjs.JSContext, obj: qjs.JSValue) c_int;
pub fn JS_GetTypedArrayType(ctx: ?*qjs.JSContext, obj: qjs.JSValue) c_int {
    return jsbay_qjs_JS_GetTypedArrayType(ctx, obj);
}

// Matches JSTypedArrayEnum in quickjs.h
pub const QJS_TYPED_ARRAY_UINT8C: c_int = 0;
pub const QJS_TYPED_ARRAY_INT8: c_int = 1;
pub const QJS_TYPED_ARRAY_UINT8: c_int = 2;
pub const QJS_TYPED_ARRAY_INT16: c_int = 3;
pub const QJS_TYPED_ARRAY_UINT16: c_int = 4;
pub const QJS_TYPED_ARRAY_INT32: c_int = 5;
pub const QJS_TYPED_ARRAY_UINT32: c_int = 6;
pub const QJS_TYPED_ARRAY_BIG_INT64: c_int = 7;
pub const QJS_TYPED_ARRAY_BIG_UINT64: c_int = 8;
pub const QJS_TYPED_ARRAY_FLOAT16: c_int = 9;
pub const QJS_TYPED_ARRAY_FLOAT32: c_int = 10;
pub const QJS_TYPED_ARRAY_FLOAT64: c_int = 11;

// ---- Date / BigInt / instanceof externs (used by datetime + collections) ----
pub extern fn jsbay_qjs_JS_NewDate(ctx: ?*qjs.JSContext, epoch_ms: f64) qjs.JSValue;
pub const JS_NewDate = jsbay_qjs_JS_NewDate;
pub extern fn jsbay_qjs_JS_IsDate(ctx: ?*qjs.JSContext, val: qjs.JSValue) c_int;
pub fn JS_IsDate(ctx: ?*qjs.JSContext, val: qjs.JSValue) bool {
    return jsbay_qjs_JS_IsDate(ctx, val) != 0;
}
pub extern fn jsbay_qjs_JS_NewClassID(rt: ?*qjs.JSRuntime, pclass_id: *qjs.JSClassID) qjs.JSClassID;
extern fn jsbay_qjs_JS_IsRegisteredClass(rt: ?*qjs.JSRuntime, class_id: qjs.JSClassID) c_int;

var class_id_mutex: sync.Mutex = .{};
var class_id_next: qjs.JSClassID = 0;

/// quickjs-ng counts class ids per runtime, but every class here keeps its id in a process-wide cell. A cell therefore has to hold the same id in every runtime; otherwise two cells can land on one id in a runtime that registers both, and the second `JS_NewClass` is rejected. The first sight of a class in a runtime also moves that runtime's own counter past the shared ids.
pub fn JS_NewClassID(rt: ?*qjs.JSRuntime, pclass_id: *qjs.JSClassID) qjs.JSClassID {
    class_id_mutex.lock();
    defer class_id_mutex.unlock();
    if (pclass_id.* == 0) {
        if (class_id_next == 0) {
            _ = jsbay_qjs_JS_NewClassID(rt, pclass_id);
        } else {
            pclass_id.* = class_id_next;
        }
        class_id_next = pclass_id.* + 1;
    }
    if (jsbay_qjs_JS_IsRegisteredClass(rt, pclass_id.*) == 0) {
        var probe: qjs.JSClassID = 0;
        while (jsbay_qjs_JS_NewClassID(rt, &probe) < class_id_next) probe = 0;
    }
    return pclass_id.*;
}
pub extern fn jsbay_qjs_JS_IsPromise(ctx: ?*qjs.JSContext, val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_JS_NewSymbol(ctx: ?*qjs.JSContext, description: [*:0]const u8, is_global: c_int) qjs.JSValue;
pub extern fn jsbay_qjs_JS_GetPropertyValue(ctx: ?*qjs.JSContext, obj: qjs.JSValue, key: qjs.JSValue) qjs.JSValue;
pub extern fn jsbay_qjs_JS_SetPropertyValue(ctx: ?*qjs.JSContext, obj: qjs.JSValue, key: qjs.JSValue, val: qjs.JSValue, flags: c_int) c_int;
pub extern fn JS_NewBigInt64(ctx: ?*qjs.JSContext, v: i64) qjs.JSValue;
pub extern fn JS_NewBigUint64(ctx: ?*qjs.JSContext, v: u64) qjs.JSValue;
pub extern fn JS_ToBigInt64(ctx: ?*qjs.JSContext, pres: *i64, val: qjs.JSValue) c_int;
pub extern fn jsbay_qjs_JS_ToBigUint64(ctx: ?*qjs.JSContext, pres: *u64, val: qjs.JSValue) c_int;
pub const JS_ToBigUint64 = jsbay_qjs_JS_ToBigUint64;
pub extern fn JS_IsInstanceOf(ctx: ?*qjs.JSContext, val: qjs.JSValue, obj: qjs.JSValue) c_int;

// ---- Sentinel JSValue constants ----
// Manually define JS value constants since @cImport's zeroInit can't handle the union member.
pub const is_nan_boxing = @typeInfo(qjs.JSValue) != .@"struct";

pub inline fn jsValueTag(val: qjs.JSValue) i64 {
    if (comptime is_nan_boxing) {
        return @as(i32, @bitCast(@as(u32, @truncate(val >> 32))));
    } else {
        return val.tag;
    }
}

pub inline fn jsValuePtr(val: qjs.JSValue) ?*anyopaque {
    if (comptime is_nan_boxing) {
        return @ptrFromInt(@as(usize, @truncate(val)));
    } else {
        return val.u.ptr;
    }
}

pub fn mkval(tag: i64) qjs.JSValue {
    if (comptime is_nan_boxing) {
        const hi: u64 = @as(u32, @bitCast(@as(i32, @intCast(tag))));
        return hi << 32;
    } else {
        const u: qjs.JSValueUnion = .{ .int32 = 0 };
        return .{ .u = u, .tag = tag };
    }
}
pub const JS_UNDEFINED = mkval(qjs.JS_TAG_UNDEFINED);
pub const JS_NULL = mkval(qjs.JS_TAG_NULL);
pub const JS_EXCEPTION = mkval(qjs.JS_TAG_EXCEPTION);

// ---- Tag-only predicates ----
// These do not call into QuickJS — they only inspect the JSValue tag — so we keep them on the C-API floor where every other submodule can grab them without acquiring a back-edge to QuickJsBackend.

pub fn jsIsException(val: qjs.JSValue) bool {
    return jsValueTag(val) == qjs.JS_TAG_EXCEPTION;
}

pub fn jsIsUndefined(val: qjs.JSValue) bool {
    return jsValueTag(val) == qjs.JS_TAG_UNDEFINED;
}

pub fn jsIsNull(val: qjs.JSValue) bool {
    return jsValueTag(val) == qjs.JS_TAG_NULL;
}

pub fn jsIsObject(val: qjs.JSValue) bool {
    return jsValueTag(val) == qjs.JS_TAG_OBJECT;
}

pub extern fn jsbay_qjs_clear_pending_jobs(rt: ?*qjs.JSRuntime) void;
