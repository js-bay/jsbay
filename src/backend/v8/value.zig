//! V8 value helpers via native C++ bridge.
const std = @import("std");
const c_api = @import("c_api.zig");
const lifecycle = @import("lifecycle.zig");

pub const Context = lifecycle.Context;
pub const Value = c_api.Value;

pub fn undefinedValue() Value {
    return null;
}
pub fn nullValue() Value {
    return c_api.v8_null();
}
pub fn dupValue(ctx: Context, v: Value) Value {
    if (v == null) return null;
    return c_api.v8_dup(ctx, v);
}
pub fn freeValue(ctx: Context, v: Value) void {
    if (v == null) return;
    c_api.v8_free_value(ctx, v);
}
pub fn isUndefined(_: Context, v: Value) bool {
    if (v == null) return true;
    return c_api.v8_is_undefined(v);
}
pub fn isNull(_: Context, v: Value) bool {
    return c_api.v8_is_null(v);
}
pub fn isBool(_: Context, v: Value) bool {
    return c_api.v8_is_bool(v);
}
pub fn isNumber(_: Context, v: Value) bool {
    return c_api.v8_is_number(v);
}
pub fn isString(_: Context, v: Value) bool {
    return c_api.v8_is_string(v);
}
pub fn isSymbol(_: Context, v: Value) bool {
    return c_api.v8_is_symbol(v);
}
pub fn isObjectVal(_: Context, v: Value) bool {
    return c_api.v8_is_object(v);
}
pub fn isArray(ctx: Context, v: Value) bool {
    return c_api.v8_is_array(ctx, v);
}
pub fn isFunction(ctx: Context, v: Value) bool {
    return c_api.v8_is_function(ctx, v);
}
pub fn isConstructor(ctx: Context, v: Value) bool {
    return c_api.v8_is_constructor(ctx, v);
}
pub fn sameValue(ctx: Context, a: Value, b: Value) bool {
    return c_api.v8_same_value(ctx, a, b);
}
pub fn strictEqual(ctx: Context, a: Value, b: Value) bool {
    return c_api.v8_strict_equal(ctx, a, b);
}
pub fn toBool(ctx: Context, v: Value) ?bool {
    // `undefinedValue()` is the null pointer; `Boolean(undefined) === false`.
    if (v == null) return false;
    return c_api.v8_to_bool(ctx, v);
}
pub fn toInt32(ctx: Context, v: Value) ?i32 {
    // `ToInt32(undefined) === 0`.
    if (v == null) return 0;
    var out: i32 = 0;
    if (!c_api.v8_to_int32(ctx, v, &out)) return null;
    return out;
}
pub fn toFloat64(ctx: Context, v: Value) ?f64 {
    // `Number(undefined) === NaN`.
    if (v == null) return std.math.nan(f64);
    var out: f64 = 0;
    if (!c_api.v8_to_float64(ctx, v, &out)) return null;
    return out;
}
pub fn newBoolVal(ctx: Context, v: bool) Value {
    return c_api.v8_new_bool(ctx, v);
}
pub fn newInt32Val(ctx: Context, v: i32) Value {
    return c_api.v8_new_int32(ctx, v);
}
pub fn newFloat64Val(ctx: Context, v: f64) Value {
    return c_api.v8_new_float64(ctx, v);
}
pub fn newStringVal(ctx: Context, s: []const u8) Value {
    return c_api.v8_new_string(ctx, s.ptr, s.len);
}
pub fn newStringValUtf16(ctx: Context, s: []const u16) Value {
    return c_api.v8_new_string_utf16(ctx, s.ptr, s.len);
}
pub fn newNullVal(_: Context) Value {
    return c_api.v8_null();
}
pub fn newUndefinedVal(_: Context) Value {
    return c_api.v8_undefined();
}
pub fn newObject(ctx: Context) Value {
    return c_api.v8_new_object(ctx);
}
pub fn newArray(ctx: Context, len: u32) ?Value {
    const v = c_api.v8_new_array(ctx, len);
    return if (v == null) null else v;
}
pub fn getGlobalObject(ctx: Context) Value {
    return c_api.v8_get_global(ctx);
}
pub fn getPropertyVal(ctx: Context, obj: Value, key: [*:0]const u8) ?Value {
    const v = c_api.v8_get_property(ctx, obj, key);
    if (v == null) return null;
    if (c_api.v8_is_undefined(v)) {
        c_api.v8_free_value(ctx, v);
        return null;
    }
    return v;
}
pub fn hasProperty(ctx: Context, obj: Value, key: [*:0]const u8) bool {
    return c_api.v8_has_property(ctx, obj, key);
}
pub fn setPropertyStr(ctx: Context, obj: Value, key: [*:0]const u8, val: Value) void {
    _ = c_api.v8_set_property(ctx, obj, key, val);
    c_api.v8_free_value(ctx, val);
}
pub fn getIndex(ctx: Context, obj: Value, index: u32) ?Value {
    const v = c_api.v8_get_index(ctx, obj, index);
    if (v == null) return null;
    if (c_api.v8_is_undefined(v)) {
        c_api.v8_free_value(ctx, v);
        return null;
    }
    return v;
}
pub fn getIndexKeepUndefined(ctx: Context, obj: Value, index: u32) ?Value {
    const v = c_api.v8_get_index(ctx, obj, index);
    if (v == null) return null;
    return v;
}
pub fn setIndex(ctx: Context, obj: Value, index: u32, val: Value) bool {
    return c_api.v8_set_index(ctx, obj, index, val);
}
pub fn setLength(ctx: Context, obj: Value, length: u32) bool {
    return c_api.v8_set_length(ctx, obj, length);
}
pub fn defineDataProperty(ctx: Context, obj: Value, key: [*:0]const u8, val: Value, writable: bool) bool {
    return c_api.v8_define_data_property(ctx, obj, key, val, writable);
}
pub fn newSymbol(ctx: Context, desc: []const u8) ?Value {
    const ptr: [*]const u8 = if (desc.len > 0) desc.ptr else @as([*]const u8, @ptrCast(""));
    const v = c_api.v8_new_symbol(ctx, ptr, desc.len);
    return if (v == null) null else v;
}
pub fn symbolFor(ctx: Context, key: []const u8) ?Value {
    const v = c_api.v8_symbol_for(ctx, if (key.len > 0) key.ptr else null, key.len);
    return if (v == null) null else v;
}
pub fn getLength(ctx: Context, obj: Value) ?u32 {
    if (obj == null) return null;
    if (c_api.v8_is_null(obj) or c_api.v8_is_undefined(obj)) return null;
    if (!c_api.v8_is_object(obj) and !c_api.v8_is_string(obj)) return null;
    var len: u32 = 0;
    if (!c_api.v8_get_length(ctx, obj, &len)) return null;
    return len;
}
pub fn callFunction(ctx: Context, fn_val: Value, this_val: Value, args: []const Value) ?Value {
    var err: ?[*:0]u8 = null;
    const v = c_api.v8_call(ctx, fn_val, this_val, if (args.len > 0) args.ptr else null, args.len, &err);
    if (err) |e| {
        std.c.free(e);
        return null;
    }
    return v;
}
pub fn callFunctionNoArgs(ctx: Context, fn_val: Value) ?[]const u8 {
    var err: ?[*:0]u8 = null;
    const this_val = c_api.v8_get_global(ctx);
    defer c_api.v8_free_value(ctx, this_val);
    const result = c_api.v8_call(ctx, fn_val, this_val, null, 0, &err);
    defer if (result != null) c_api.v8_free_value(ctx, result);
    if (err) |e| {
        return c_api.cStringToOwned(e) orelse "JavaScript error";
    }
    return null;
}
pub fn jsonParseVal(ctx: Context, input: []const u8) ?Value {
    const v = c_api.v8_json_parse(ctx, input.ptr, input.len);
    return if (v == null) null else v;
}
pub fn jsonStringifyVal(ctx: Context, v: Value) ?[]u8 {
    const p = c_api.v8_json_stringify(ctx, v) orelse return null;
    return c_api.cStringToOwned(p);
}
pub fn valueToStringAlloc(allocator: std.mem.Allocator, ctx: Context, v: Value) ?[]u8 {
    var len: usize = 0;
    const p = c_api.v8_value_to_utf8_n(ctx, v, &len) orelse return null;
    const owned = allocator.dupe(u8, p[0..len]) catch {
        std.c.free(p);
        return null;
    };
    std.c.free(p);
    return owned;
}
pub fn valueToUtf16Alloc(allocator: std.mem.Allocator, ctx: Context, v: Value) ?[]u16 {
    var len: usize = 0;
    const ptr = c_api.v8_value_to_utf16_n(ctx, v, &len) orelse return null;
    defer std.c.free(ptr);
    return allocator.dupe(u16, ptr[0..len]) catch null;
}
pub fn valueToStringVal(ctx: Context, v: Value) ?[]const u8 {
    return valueToStringAlloc(c_api.c_mem, ctx, v);
}
pub fn isArrayBufferVal(ctx: Context, v: Value) bool {
    return c_api.v8_is_array_buffer(ctx, v);
}
pub fn isTypedArrayVal(ctx: Context, v: Value) bool {
    return c_api.v8_is_typed_array(ctx, v);
}
pub fn getArrayBufferSliceVal(ctx: Context, v: Value) ?[]u8 {
    var len: usize = 0;
    const ptr = c_api.v8_array_buffer_data(ctx, v, &len) orelse return null;
    return ptr[0..len];
}
pub fn getTypedArrayBytesVal(ctx: Context, v: Value) ?struct { bytes: []u8, byte_offset: usize, byte_length: usize, kind: c_int } {
    var off: usize = 0;
    var len: usize = 0;
    var kind: c_int = -1;
    const ptr = c_api.v8_typed_array_data(ctx, v, &off, &len, &kind) orelse return null;
    return .{ .bytes = ptr[0..len], .byte_offset = off, .byte_length = len, .kind = kind };
}
pub fn newArrayBufferCopyVal(ctx: Context, bytes: []const u8) Value {
    return c_api.v8_new_array_buffer_copy(ctx, bytes.ptr, bytes.len);
}
pub fn newArrayBufferNoCopyVal(ctx: Context, bytes: []u8, finalizer: ?*const fn (?*anyopaque) callconv(.c) void, user_data: ?*anyopaque) Value {
    return c_api.v8_new_array_buffer_no_copy(ctx, bytes.ptr, bytes.len, finalizer, user_data);
}
pub fn newTypedArrayFromBufferVal(ctx: Context, ab: Value, kind: c_int, byte_offset: usize, length: usize) Value {
    return c_api.v8_new_typed_array(ctx, ab, kind, byte_offset, length);
}

pub fn evalValue(ctx: Context, source: []const u8, filename: []const u8) struct { value: Value, exception: Value, err_text: ?[]u8 } {
    const r = c_api.v8_eval_value(ctx, source.ptr, source.len, filename.ptr, filename.len);
    if (r.err) |e| {
        const span = std.mem.span(e);
        const err_text = if (span.len == 0) blk: {
            c_api.v8_value_result_free_err(r);
            break :blk c_api.c_mem.dupe(u8, "Error") catch null;
        } else blk: {
            break :blk @as([*]u8, @ptrCast(e))[0..span.len];
        };
        return .{ .value = null, .exception = r.value, .err_text = err_text };
    }
    return .{ .value = r.value, .exception = null, .err_text = null };
}

pub fn makeFunction(ctx: Context, name: []const u8, fn_ptr: c_api.NativeFn, user_data: ?*anyopaque) Value {
    var buf: [256]u8 = undefined;
    if (name.len >= buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return c_api.v8_make_function(ctx, @ptrCast(&buf), fn_ptr, user_data);
}
