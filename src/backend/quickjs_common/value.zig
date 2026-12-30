//! Shared uniform value methods exposed by QuickJS backend structs.

const std = @import("std");
const value_shims = @import("value_shims.zig");

pub fn create(
    comptime c: type,
    comptime exception: type,
    comptime datetime: type,
    comptime collections: type,
    comptime dataview: type,
    comptime utf16: type,
    comptime exec: type,
    comptime is_array_native_bool: bool,
    comptime is_constructor_bool: bool,
    comptime same_value_bool: bool,
) type {
    const qjs = c.qjs;
    const Value = qjs.JSValue;
    const Context = ?*qjs.JSContext;
    const shims = value_shims.create(c, datetime, collections, dataview);

    return struct {
        // ---- Sentinel value getters ----

        pub fn undefinedValue() Value {
            return c.JS_UNDEFINED;
        }

        pub fn nullValue() Value {
            return c.JS_NULL;
        }

        pub inline fn hasRefCount(val: Value) bool {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag")) {
                return val.tag < 0;
            }
            return true;
        }

        inline fn refCountPtr(val: Value) ?*c_int {
            if (comptime !(@typeInfo(Value) == .@"struct" and @hasField(Value, "tag") and @hasField(Value, "u"))) return null;
            const ptr = val.u.ptr orelse return null;
            return @ptrFromInt(@intFromPtr(ptr) - @sizeOf(c_int));
        }

        pub inline fn dupValue(ctx: Context, val: Value) Value {
            if (!hasRefCount(val)) return val;
            if (refCountPtr(val)) |rc_ptr| {
                rc_ptr.* += 1;
                return val;
            }
            return c.jsbay_qjs_JS_DupValue(ctx, val);
        }

        pub inline fn freeValue(ctx: Context, val: Value) void {
            if (!hasRefCount(val)) return;
            if (refCountPtr(val)) |rc_ptr| {
                if (rc_ptr.* > 1) {
                    rc_ptr.* -= 1;
                    return;
                }
                if (comptime @hasDecl(qjs, "__JS_FreeValue")) {
                    rc_ptr.* -= 1;
                    qjs.__JS_FreeValue(ctx, val);
                    return;
                }
                if (comptime @hasDecl(qjs, "JS_FreeValue")) {
                    qjs.JS_FreeValue(ctx, val);
                    return;
                }
            }
            c.jsbay_qjs_JS_FreeValue(ctx, val);
        }

        pub inline fn tryFreeNonFinal(val: Value) bool {
            if (!hasRefCount(val)) return true;
            if (refCountPtr(val)) |rc_ptr| {
                if (rc_ptr.* > 1) {
                    rc_ptr.* -= 1;
                    return true;
                }
                return false;
            }
            return c.jsbay_qjs_try_release_non_final(val) != 0;
        }

        pub fn isFunction(ctx: Context, val: Value) bool {
            return c.jsbay_qjs_JS_IsFunction(ctx, val) != 0;
        }

        // ---- Type predicates ----

        pub inline fn isUndefined(_: Context, val: Value) bool {
            return c.jsIsUndefined(val);
        }

        pub inline fn isNull(_: Context, val: Value) bool {
            return c.jsIsNull(val);
        }

        pub inline fn isBool(_: Context, val: Value) bool {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag")) return val.tag == qjs.JS_TAG_BOOL;
            return c.jsbay_qjs_JS_IsBool(val) != 0;
        }

        pub inline fn isNumber(_: Context, val: Value) bool {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag")) return val.tag == qjs.JS_TAG_INT or val.tag == qjs.JS_TAG_FLOAT64;
            return c.jsbay_qjs_JS_IsNumber(val) != 0;
        }

        pub inline fn isString(_: Context, val: Value) bool {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag")) return val.tag == qjs.JS_TAG_STRING or val.tag == qjs.JS_TAG_STRING_ROPE;
            return c.jsbay_qjs_JS_IsString(val) != 0;
        }

        pub inline fn isSymbol(_: Context, val: Value) bool {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag")) return val.tag == qjs.JS_TAG_SYMBOL;
            return c.jsbay_qjs_JS_IsSymbol(val) != 0;
        }

        pub inline fn isObjectVal(_: Context, val: Value) bool {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag")) return val.tag == qjs.JS_TAG_OBJECT;
            return c.jsbay_qjs_JS_IsObject(val) != 0;
        }

        pub const isArray = if (is_array_native_bool) struct {
            fn call(_: Context, val: Value) bool {
                return qjs.JS_IsArray(val);
            }
        }.call else struct {
            fn call(ctx: Context, val: Value) bool {
                // Check only the object's native class ID cached in the C wrapper. It neither resolves Proxy targets nor creates a pending exception.
                return c.jsbay_qjs_JS_IsArrayObject(ctx, val) != 0;
            }
        }.call;

        // ---- Type extraction ----

        pub fn toBool(ctx: Context, val: Value) ?bool {
            const r = qjs.JS_ToBool(ctx, val);
            if (r < 0) return null;
            return r != 0;
        }

        pub fn toInt32(ctx: Context, val: Value) ?i32 {
            var result: i32 = 0;
            if (qjs.JS_ToInt32(ctx, &result, val) != 0) return null;
            return result;
        }

        pub fn toFloat64(ctx: Context, val: Value) ?f64 {
            var result: f64 = 0;
            if (qjs.JS_ToFloat64(ctx, &result, val) != 0) return null;
            return result;
        }

        // ---- Value creation ----

        pub inline fn newBoolVal(ctx: Context, val: bool) Value {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag")) {
                const raw: i32 = @intFromBool(val);
                const u: qjs.JSValueUnion = if (comptime @hasField(qjs.JSValueUnion, "int32"))
                    .{ .int32 = raw }
                else
                    .{ .uint64 = @as(u32, @bitCast(raw)) };
                return .{ .u = u, .tag = qjs.JS_TAG_BOOL };
            }
            return c.jsbay_qjs_JS_NewBool(ctx, if (val) 1 else 0);
        }

        pub inline fn newInt32Val(ctx: Context, val: i32) Value {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag")) {
                const u: qjs.JSValueUnion = if (comptime @hasField(qjs.JSValueUnion, "int32"))
                    .{ .int32 = val }
                else
                    .{ .uint64 = @as(u32, @bitCast(val)) };
                return .{ .u = u, .tag = qjs.JS_TAG_INT };
            }
            return c.jsbay_qjs_JS_NewInt32(ctx, val);
        }

        pub inline fn newFloat64Val(ctx: Context, val: f64) Value {
            if (comptime @typeInfo(Value) == .@"struct" and @hasField(Value, "tag") and @hasField(qjs.JSValueUnion, "int32")) {
                return .{ .u = .{ .float64 = val }, .tag = qjs.JS_TAG_FLOAT64 };
            }
            return c.jsbay_qjs_JS_NewFloat64(ctx, val);
        }

        pub fn newStringVal(ctx: Context, str: []const u8) Value {
            // Length is part of the API, so an embedded 0x00 is payload. A zero length returns the empty string without reading the pointer.
            return qjs.JS_NewStringLen(ctx, str.ptr, str.len);
        }

        pub const newStringValUtf16 = utf16.newStringVal;

        pub fn newNullVal(_: Context) Value {
            return c.JS_NULL;
        }

        pub fn newUndefinedVal(_: Context) Value {
            return c.JS_UNDEFINED;
        }

        // ---- Property access ----

        pub fn getPropertyVal(ctx: Context, obj: Value, key: [*:0]const u8) ?Value {
            const val = qjs.JS_GetPropertyStr(ctx, obj, key);
            if (c.jsIsException(val)) {
                c.jsbay_qjs_JS_FreeValue(ctx, val);
                return null;
            }
            if (c.jsIsUndefined(val)) {
                return null;
            }
            return val;
        }

        pub fn hasProperty(ctx: Context, obj: Value, key: [*:0]const u8) bool {
            const val = qjs.JS_GetPropertyStr(ctx, obj, key);
            if (c.jsIsException(val)) {
                c.jsbay_qjs_JS_FreeValue(ctx, val);
                return false;
            }
            const has = !c.jsIsUndefined(val);
            c.jsbay_qjs_JS_FreeValue(ctx, val);
            return has;
        }

        // ---- Array access ----

        pub fn getIndex(ctx: Context, arr: Value, idx: u32) ?Value {
            const val = qjs.JS_GetPropertyUint32(ctx, arr, idx);
            if (c.jsIsException(val)) {
                c.jsbay_qjs_JS_FreeValue(ctx, val);
                return null;
            }
            if (c.jsIsUndefined(val)) {
                return null;
            }
            return val;
        }

        pub fn getLength(ctx: Context, obj: Value) ?u32 {
            const len_val = qjs.JS_GetPropertyStr(ctx, obj, "length");
            if (c.jsIsException(len_val) or c.jsIsUndefined(len_val)) {
                c.jsbay_qjs_JS_FreeValue(ctx, len_val);
                return null;
            }
            var d: f64 = 0;
            if (qjs.JS_ToFloat64(ctx, &d, len_val) != 0) {
                c.jsbay_qjs_JS_FreeValue(ctx, len_val);
                return null;
            }
            c.jsbay_qjs_JS_FreeValue(ctx, len_val);
            const tr = @trunc(d);
            if (!std.math.isFinite(tr) or tr < 0 or tr > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return null;
            return @intFromFloat(tr);
        }

        // ---- Function call ----

        pub fn callFunction(ctx: Context, func: Value, this: Value, args: []const Value) ?Value {
            if (!exec.enterJs(ctx)) return null;
            defer exec.leaveJs(ctx);
            exec.syncStackTopForJs(ctx);
            const result = qjs.JS_Call(ctx, func, this, @intCast(args.len), @constCast(args.ptr));
            if (c.jsIsException(result)) {
                c.jsbay_qjs_JS_FreeValue(ctx, result);
                return null;
            }
            return result;
        }

        // ---- JSON ----

        pub fn jsonParseVal(ctx: Context, json: []const u8) ?Value {
            // QuickJS JSON lexer may read one byte past buf_len; defensively NUL-terminate.
            const buf = std.heap.c_allocator.dupeSentinel(u8, json, 0) catch return null;
            defer std.heap.c_allocator.free(buf);
            const result = qjs.JS_ParseJSON(ctx, buf.ptr, buf.len, "<native>");
            if (c.jsIsException(result)) {
                c.jsbay_qjs_JS_FreeValue(ctx, result);
                const pending = qjs.JS_GetException(ctx);
                if (!c.jsIsNull(pending)) c.jsbay_qjs_JS_FreeValue(ctx, pending);
                return null;
            }
            return result;
        }

        pub fn jsonStringifyVal(ctx: Context, val: Value) ?[]const u8 {
            return exception.jsonStringify(ctx, val);
        }

        pub fn valueToStringAlloc(allocator: std.mem.Allocator, ctx: Context, val: Value) ?[]u8 {
            return exception.valueToStringAlloc(allocator, ctx, val);
        }

        pub const valueToUtf16Alloc = utf16.valueToAlloc;

        pub fn valueToStringVal(ctx: Context, val: Value) ?[]const u8 {
            return valueToStringAlloc(std.heap.c_allocator, ctx, val);
        }

        // ---- ArrayBuffer / TypedArray (used by value.zig) ----

        pub fn isArrayBufferVal(ctx: Context, val: Value) bool {
            return c.JS_IsArrayBuffer(ctx, val);
        }

        pub fn isTypedArrayVal(ctx: Context, val: Value) bool {
            return c.JS_GetTypedArrayType(ctx, val) >= 0;
        }

        /// Return the byte slice of an ArrayBuffer (not a TypedArray). Returns null if the value is not an ArrayBuffer or is detached. The pointer is valid until the ArrayBuffer is detached or freed.
        pub fn getArrayBufferSliceVal(ctx: Context, val: Value) ?[]u8 {
            _ = ctx;
            var ptr: ?[*]u8 = null;
            var size: usize = 0;
            if (c.jsbay_qjs_ab_slice(val, &ptr, &size) != c.QJS_BUF_LIVE) return null;
            if (size == 0) return @as([*]u8, @ptrFromInt(@alignOf(u8)))[0..0];
            const base = ptr orelse return null;
            return base[0..size];
        }

        /// For a TypedArray, return the underlying bytes (byte_offset..byte_length) into its backing ArrayBuffer as a slice. Returns null if not a TypedArray or if detached/out-of-bounds.
        pub fn getTypedArrayBytesVal(ctx: Context, val: Value) ?struct { bytes: []u8, element_size: usize, kind: c_int } {
            _ = ctx;
            var ptr: ?[*]u8 = null;
            var size: usize = 0;
            var bpe: usize = 0;
            var kind: c_int = -1;
            if (c.jsbay_qjs_ta_slice(val, &ptr, &size, &bpe, &kind) != c.QJS_BUF_LIVE) return null;
            const bytes = if (size == 0) @as([*]u8, @ptrFromInt(@alignOf(u8)))[0..0] else blk: {
                const base = ptr orelse return null;
                break :blk base[0..size];
            };
            return .{ .bytes = bytes, .element_size = bpe, .kind = kind };
        }

        /// Create a new ArrayBuffer by copying `data` into JS-owned memory.
        pub fn newArrayBufferCopyVal(ctx: Context, data: []const u8) Value {
            return c.JS_NewArrayBufferCopy(ctx, data.ptr, data.len);
        }

        /// Create a fixed ArrayBuffer that views external memory. `realloc_func` is called with size 0 when QuickJS releases the buffer.
        pub fn newArrayBufferNoCopyVal(
            ctx: Context,
            data: []u8,
            realloc_func: ?*const c.JSReallocArrayBufferDataFunc,
            opaque_ptr: ?*anyopaque,
        ) Value {
            return c.JS_NewArrayBuffer(ctx, data.ptr, data.len, 0, realloc_func, opaque_ptr, false);
        }

        /// Create a TypedArray of the given kind wrapping `ab` (an ArrayBuffer).
        pub fn newTypedArrayFromBufferVal(ctx: Context, kind: c_int, ab: Value) Value {
            var argv = [_]qjs.JSValue{ ab, c.JS_UNDEFINED, c.JS_UNDEFINED };
            return c.JS_NewTypedArray(ctx, 3, &argv, kind);
        }

        // ---- Public exception predicates and shims re-exposed on the backend struct ----

        pub fn jsIsException(val: qjs.JSValue) bool {
            return c.jsIsException(val);
        }

        pub fn jsIsUndefined(val: qjs.JSValue) bool {
            return c.jsIsUndefined(val);
        }

        pub fn jsIsNull(val: qjs.JSValue) bool {
            return c.jsIsNull(val);
        }

        pub fn jsIsObject(val: qjs.JSValue) bool {
            return c.jsIsObject(val);
        }

        pub fn getAndFormatException(ctx: Context) ?[]const u8 {
            return exception.getAndFormatException(ctx);
        }

        pub fn jsonStringify(ctx: Context, val: qjs.JSValue) ?[]const u8 {
            return exception.jsonStringify(ctx, val);
        }

        pub fn valueToString(ctx: Context, val: qjs.JSValue) ?[]const u8 {
            return exception.valueToString(ctx, val);
        }

        pub const isDate = shims.isDate;
        pub const toDateMs = shims.toDateMs;
        pub const newDate = shims.newDate;
        pub const isBigInt = shims.isBigInt;
        pub const toBigIntI64 = shims.toBigIntI64;
        pub const toBigIntU64 = shims.toBigIntU64;
        pub const newBigIntI64 = shims.newBigIntI64;
        pub const newBigIntU64 = shims.newBigIntU64;
        pub const isMap = shims.isMap;
        pub const isSet = shims.isSet;
        pub const mapSetToJson = shims.mapSetToJson;
        pub const newMapFromJson = shims.newMapFromJson;
        pub const newSetFromJson = shims.newSetFromJson;
        pub const mapSize = shims.mapSize;
        pub const setSize = shims.setSize;
        pub const newMap = shims.newMap;
        pub const newSet = shims.newSet;
        pub const mapSet = shims.mapSet;
        pub const setAdd = shims.setAdd;
        pub const isDataView = shims.isDataView;
        pub const BackendDataViewInfo = shims.BackendDataViewInfo;
        pub const dataViewInfo = shims.dataViewInfo;
        pub const newDataViewFromBuffer = shims.newDataViewFromBuffer;
        pub const MapForEachFn = shims.MapForEachFn;
        pub const SetForEachFn = shims.SetForEachFn;
        pub const mapForEach = shims.mapForEach;
        pub const setForEach = shims.setForEach;

        fn dropPending(ctx: Context) void {
            const pending = qjs.JS_GetException(ctx);
            c.jsbay_qjs_JS_FreeValue(ctx, pending);
        }

        /// ES IsConstructor. Reads the function's constructor bit; does not call it.
        pub fn isConstructor(ctx: Context, val: Value) bool {
            if (is_constructor_bool) return qjs.JS_IsConstructor(ctx, val);
            return qjs.JS_IsConstructor(ctx, val) != 0;
        }

        pub fn sameValue(ctx: Context, a: Value, b: Value) bool {
            if (same_value_bool) return qjs.JS_IsSameValue(ctx, a, b);
            return qjs.JS_SameValue(ctx, a, b) != 0;
        }

        /// `new Array(len)`. Index holes stay absent and read back as `undefined`. Caller owns the returned value. Null on exception.
        pub fn newArray(ctx: Context, len: u32) ?Value {
            const arr = qjs.JS_NewArray(ctx);
            if (c.jsIsException(arr)) {
                c.jsbay_qjs_JS_FreeValue(ctx, arr);
                dropPending(ctx);
                return null;
            }
            if (len != 0) {
                const length = c.jsbay_qjs_JS_NewFloat64(ctx, @floatFromInt(len));
                if (qjs.JS_SetPropertyStr(ctx, arr, "length", length) < 0) {
                    c.jsbay_qjs_JS_FreeValue(ctx, arr);
                    dropPending(ctx);
                    return null;
                }
            }
            return arr;
        }

        /// Own element, or `undefined` for a hole. Never collapses a hole to `null`. Caller owns the returned value. Null only when the get throws.
        pub fn arrayGet(ctx: Context, arr: Value, index: u32) ?Value {
            const val = qjs.JS_GetPropertyUint32(ctx, arr, index);
            if (c.jsIsException(val)) {
                c.jsbay_qjs_JS_FreeValue(ctx, val);
                dropPending(ctx);
                return null;
            }
            return val;
        }

        /// Set `arr[index] = val`. Does not consume `val`.
        pub fn arraySet(ctx: Context, arr: Value, index: u32, val: Value) bool {
            const duped = c.jsbay_qjs_JS_DupValue(ctx, val);
            const rc = qjs.JS_SetPropertyUint32(ctx, arr, index, duped);
            if (rc < 0) {
                dropPending(ctx);
                return false;
            }
            return true;
        }

        /// `arr.length = 0`, which drops every element.
        pub fn arrayClear(ctx: Context, arr: Value) bool {
            const n = c.jsbay_qjs_JS_NewInt32(ctx, 0);
            const rc = qjs.JS_SetPropertyStr(ctx, arr, "length", n);
            if (rc < 0) {
                dropPending(ctx);
                return false;
            }
            return true;
        }

        /// Data descriptor `{ value, writable, enumerable: true, configurable: true }`. Does not consume `val`.
        pub fn defineDataProperty(ctx: Context, obj: Value, key: [*:0]const u8, val: Value, writable: bool) bool {
            const base = qjs.JS_PROP_CONFIGURABLE | qjs.JS_PROP_ENUMERABLE;
            const flags = if (writable) base | qjs.JS_PROP_WRITABLE else base;
            const duped = c.jsbay_qjs_JS_DupValue(ctx, val);
            const rc = qjs.JS_DefinePropertyValueStr(ctx, obj, key, duped, flags);
            if (rc < 0) {
                dropPending(ctx);
                return false;
            }
            return rc > 0;
        }
    };
}
