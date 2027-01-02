//! QuickJS and QuickJS-NG adapters for raw Value operations.

const std = @import("std");
const builtin = @import("builtin");
const backend = @import("../../backend.zig");
const backend_native = backend.native;
const simd_utf = @import("simd_utf");
const ActiveEngine = backend.ActiveEngine;
const common_mod = @import("common.zig");
const copyValidatedUtf8 = common_mod.copyValidatedUtf8;
const BoolResult = common_mod.BoolResult;
const BufferSliceResult = common_mod.BufferSliceResult;
const BytesIntoResult = common_mod.BytesIntoResult;
const BytesResult = common_mod.BytesResult;
const Result = common_mod.Result;

pub fn qjsConstructorResult(ctx: ActiveEngine.Context, value: ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    if (m.c_api.jsIsException(value)) {
        // Constructors without an out_exception cannot expose a live throw value. Consume it so no pending exception poisons the next call.
        ActiveEngine.freeValue(ctx, value);
        const exception = m.qjs.JS_GetException(ctx);
        ActiveEngine.freeValue(ctx, exception);
        return .out_of_memory;
    }
    return .{ .ok = value };
}

/// Typed string construction keeps JSC's UTF-16 allocation failure distinct from an empty JavaScript string and never publishes a QJS exception tag.
pub fn qjsBufferSlice(ctx: ActiveEngine.Context, value: ActiveEngine.Value) BufferSliceResult {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        var ptr: ?[*]u8 = null;
        var size: usize = 0;
        if (m.c_api.jsbay_qjs_buffer_window(value, &ptr, &size) != m.c_api.QJS_BUF_LIVE) {
            return .invalid_argument;
        }
        if (size == 0) return .{ .ok = @as([*]const u8, @ptrFromInt(@alignOf(u8)))[0..0] };
        const raw = ptr orelse return .invalid_argument;
        return .{ .ok = raw[0..size] };
    }
    if (ActiveEngine.getArrayBufferSliceVal(ctx, value)) |bytes| return .{ .ok = bytes };
    const source: []const u8 = if (ActiveEngine.getTypedArrayBytesVal(ctx, value)) |view|
        view.bytes
    else if (ActiveEngine.dataViewInfo(ctx, value)) |view|
        view.bytes[view.byte_offset .. view.byte_offset + view.byte_length]
    else
        return .invalid_argument;
    return .{ .ok = source };
}

pub fn qjsGet(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) Result {
    const m = backend.ActiveEngineModule;
    const value = m.qjs.JS_GetPropertyStr(ctx, object, key.ptr);
    if (m.c_api.jsIsException(value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    return .{ .ok = value };
}

pub fn qjsCall(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    const argc = std.math.cast(c_int, args.len) orelse return .out_of_memory;
    const value = m.qjs.JS_Call(ctx, function, this_value, argc, @constCast(args.ptr));
    if (m.c_api.jsIsException(value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    return .{ .ok = value };
}

pub fn qjsSet(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8, value: ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    if (m.qjs.JS_SetPropertyStr(ctx, object, key.ptr, value) < 0) return .{ .exception = m.qjs.JS_GetException(ctx) };
    return .{ .ok = ActiveEngine.undefinedValue() };
}

pub fn qjsPendingException(ctx: ActiveEngine.Context) ActiveEngine.Value {
    return backend.ActiveEngineModule.qjs.JS_GetException(ctx);
}

pub fn qjsTypeError(ctx: ActiveEngine.Context, message: [*:0]const u8) ActiveEngine.Value {
    const m = backend.ActiveEngineModule;
    _ = m.qjs.JS_ThrowTypeError(ctx, "%s", message);
    return qjsPendingException(ctx);
}

/// Atom creation fails only on allocation failure. The engine leaves its out-of-memory error pending; consume it so the next call starts clean.
pub fn qjsKeyAtom(ctx: ActiveEngine.Context, key: [:0]const u8) ?u32 {
    const m = backend.ActiveEngineModule;
    const atom = m.qjs.JS_NewAtomLen(ctx, key.ptr, key.len);
    if (atom != 0) return atom;
    m.qjs.JS_FreeValue(ctx, qjsPendingException(ctx));
    return null;
}

pub fn qjsConstruct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    const argc = std.math.cast(c_int, args.len) orelse return .out_of_memory;
    const value = m.qjs.JS_CallConstructor(ctx, function, argc, @constCast(args.ptr));
    if (m.c_api.jsIsException(value)) return .{ .exception = qjsPendingException(ctx) };
    return .{ .ok = value };
}

pub fn qjsHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const m = backend.ActiveEngineModule;
    // JS_HasProperty reports false for primitives; the `in` operator throws.
    if (m.c_api.jsbay_qjs_JS_IsObject(object) == 0) return .{ .exception = qjsTypeError(ctx, "cannot use 'in' operator to search for a key in a non-object") };
    const atom = qjsKeyAtom(ctx, key) orelse return .out_of_memory;
    defer m.qjs.JS_FreeAtom(ctx, atom);
    const found = m.qjs.JS_HasProperty(ctx, object, atom);
    if (found < 0) return .{ .exception = qjsPendingException(ctx) };
    return .{ .ok = found != 0 };
}

pub fn qjsDeleteAtom(ctx: ActiveEngine.Context, object: ActiveEngine.Value, atom: backend.ActiveEngineModule.qjs.JSAtom) BoolResult {
    const m = backend.ActiveEngineModule;
    const target = m.qjs.JS_ToObject(ctx, object);
    if (m.c_api.jsIsException(target)) return .{ .exception = qjsPendingException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, target);
    // Flags 0 selects non-strict semantics: refusal is false, not a TypeError.
    const deleted = m.qjs.JS_DeleteProperty(ctx, target, atom, 0);
    if (deleted < 0) return .{ .exception = qjsPendingException(ctx) };
    return .{ .ok = deleted != 0 };
}

pub fn qjsDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const m = backend.ActiveEngineModule;
    const atom = qjsKeyAtom(ctx, key) orelse return .out_of_memory;
    defer m.qjs.JS_FreeAtom(ctx, atom);
    return qjsDeleteAtom(ctx, object, atom);
}

pub fn qjsKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    const target = m.qjs.JS_ToObject(ctx, object);
    if (m.c_api.jsIsException(target)) return .{ .exception = qjsPendingException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, target);
    var table: [*c]m.qjs.JSPropertyEnum = null;
    var count: u32 = 0;
    if (m.qjs.JS_GetOwnPropertyNames(ctx, &table, &count, target, m.qjs.JS_GPN_STRING_MASK | m.qjs.JS_GPN_ENUM_ONLY) < 0) {
        return .{ .exception = qjsPendingException(ctx) };
    }
    defer m.qjs.JS_FreePropertyEnum(ctx, table, count);
    const array = m.qjs.JS_NewArray(ctx);
    if (m.c_api.jsIsException(array)) return .{ .exception = qjsPendingException(ctx) };
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const name = m.qjs.JS_AtomToString(ctx, table[index].atom);
        if (m.c_api.jsIsException(name)) {
            m.qjs.JS_FreeValue(ctx, array);
            return .{ .exception = qjsPendingException(ctx) };
        }
        // Define rather than assign so Object.keys' CreateDataProperty is matched and a page-installed Array.prototype setter never runs. JS_DefinePropertyValueUint32 consumes `name` on success and failure.
        if (m.qjs.JS_DefinePropertyValueUint32(ctx, array, index, name, m.qjs.JS_PROP_C_W_E | m.qjs.JS_PROP_THROW) < 0) {
            m.qjs.JS_FreeValue(ctx, array);
            return .{ .exception = qjsPendingException(ctx) };
        }
    }
    return .{ .ok = array };
}

pub fn qjsInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const m = backend.ActiveEngineModule;
    const result = m.JS_IsInstanceOf(ctx, value, constructor);
    if (result < 0) return .{ .exception = qjsPendingException(ctx) };
    return .{ .ok = result != 0 };
}

pub fn qjsParseJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, input: []const u8) Result {
    const m = backend.ActiveEngineModule;
    var stack_buf: [1024]u8 = undefined;
    if (input.len < stack_buf.len) {
        if (input.len > 0) @memcpy(stack_buf[0..input.len], input);
        stack_buf[input.len] = 0;
        const value = m.qjs.JS_ParseJSON(ctx, stack_buf[0..input.len :0].ptr, input.len, "<json>");
        if (m.c_api.jsIsException(value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
        return .{ .ok = value };
    }
    const bytes = allocator.dupeSentinel(u8, input, 0) catch return .out_of_memory;
    defer allocator.free(bytes);
    const value = m.qjs.JS_ParseJSON(ctx, bytes.ptr, bytes.len, "<json>");
    if (m.c_api.jsIsException(value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    return .{ .ok = value };
}

pub fn qjsNewError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const m = backend.ActiveEngineModule;
    const error_value = m.qjs.JS_NewError(ctx);
    if (m.c_api.jsIsException(error_value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    const text = m.qjs.JS_NewStringLen(ctx, message.ptr, message.len);
    if (m.c_api.jsIsException(text)) {
        m.qjs.JS_FreeValue(ctx, error_value);
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    // Define an own data property: assignment may invoke a poisoned Error.prototype.message setter and leave a pending exception behind.
    const flags = m.qjs.JS_PROP_WRITABLE | m.qjs.JS_PROP_CONFIGURABLE;
    if (m.qjs.JS_DefinePropertyValueStr(ctx, error_value, "message", text, flags) < 0) {
        m.qjs.JS_FreeValue(ctx, error_value);
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    return .{ .ok = error_value };
}

pub fn qjsBytes(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = backend.ActiveEngineModule;
    var len: usize = 0;
    const text = m.qjs.JS_ToCStringLen(ctx, &len, value) orelse return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeCString(ctx, text);
    const bytes = allocator.dupe(u8, text[0..len]) catch return .out_of_memory;
    return .{ .ok = bytes };
}

pub fn qjsToUtf8(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    return qjsBytes(allocator, ctx, value);
}

pub fn qjsToJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = backend.ActiveEngineModule;
    const json = m.qjs.JS_JSONStringify(ctx, value, m.c_api.JS_UNDEFINED, m.c_api.JS_UNDEFINED);
    if (m.c_api.jsIsException(json)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, json);
    if (m.c_api.jsIsUndefined(json)) return .invalid_argument;
    return qjsBytes(allocator, ctx, json);
}

pub fn cacheQjsJsonRetry(
    cache_allocator: ?std.mem.Allocator,
    out_len: usize,
    out_cached: *?[]u8,
    ctx: anytype,
) void {
    const alloc = cache_allocator orelse return;
    if (out_len == 0) return;
    const buf = alloc.alloc(u8, out_len) catch return;
    var retry_len: usize = 0;
    if (ctx.copy(buf, &retry_len) and retry_len == buf.len) {
        out_cached.* = buf;
    } else {
        alloc.free(buf);
    }
}

pub fn qjsToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const m = backend.ActiveEngineModule;
    const json = m.qjs.JS_JSONStringify(ctx, value, m.c_api.JS_UNDEFINED, m.c_api.JS_UNDEFINED);
    if (m.c_api.jsIsException(json)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, json);
    if (m.c_api.jsIsUndefined(json)) return .invalid_argument;
    const ascii_rc = m.c_api.jsbay_qjs_copy_utf8_into(json, dst, capacity, out_len);
    if (ascii_rc == 0) return .ok;
    if (ascii_rc == 2) {
        const AsciiCopier = struct {
            val: ActiveEngine.Value,
            pub inline fn copy(self: @This(), buf: []u8, retry_len: *usize) bool {
                return m.c_api.jsbay_qjs_copy_utf8_into(self.val, buf.ptr, buf.len, retry_len) == 0;
            }
        };
        cacheQjsJsonRetry(cache_allocator, out_len.*, out_cached, AsciiCopier{ .val = json });
        return .buffer_too_small;
    }
    var len: usize = 0;
    const text = m.qjs.JS_ToCStringLen(ctx, &len, json) orelse return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeCString(ctx, text);
    return switch (copyValidatedUtf8(dst, capacity, out_len, text[0..len])) {
        .ok => .ok,
        .buffer_too_small => blk: {
            const SliceCopier = struct {
                src: []const u8,
                pub inline fn copy(self: @This(), buf: []u8, retry_len: *usize) bool {
                    return copyValidatedUtf8(buf.ptr, buf.len, retry_len, self.src) == .ok;
                }
            };
            cacheQjsJsonRetry(cache_allocator, out_len.*, out_cached, SliceCopier{ .src = text[0..len] });
            break :blk .buffer_too_small;
        },
        .invalid_argument => .invalid_argument,
    };
}
