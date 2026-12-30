//! JSVM value helpers via native C bridge matching ActiveEngine contracts.

const std = @import("std");
const c_api = @import("c_api.zig");
const lifecycle = @import("lifecycle.zig");

pub const Context = lifecycle.Context;
pub const Value = c_api.Value;

const null_sentinel: Value = @ptrFromInt(2);

pub fn undefinedValue() Value {
    return null;
}

pub fn nullValue() Value {
    return null_sentinel;
}

pub fn dupValue(ctx: Context, v: Value) Value {
    if (v == null) return null;
    return c_api.jsvm_dup(ctx, v);
}

pub fn freeValue(ctx: Context, v: Value) void {
    if (v == null) return;
    c_api.jsvm_free_value(ctx, v);
}

pub fn isUndefined(ctx: Context, v: Value) bool {
    if (v == null) return true;
    return c_api.jsvm_is_undefined(ctx, v);
}

pub fn isNull(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_null(ctx, v);
}

pub fn isBool(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_bool(ctx, v);
}

pub fn isNumber(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_number(ctx, v);
}

pub fn isString(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_string(ctx, v);
}

pub fn isSymbol(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_symbol(ctx, v);
}

pub fn isObjectVal(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_object(ctx, v);
}

pub fn isArray(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_array(ctx, v);
}

pub fn isFunction(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_function(ctx, v);
}

pub fn isConstructor(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_constructor(ctx, v);
}

pub fn sameValue(ctx: Context, a: Value, b: Value) bool {
    return c_api.jsvm_same_value(ctx, a, b);
}

pub fn strictEqual(ctx: Context, a: Value, b: Value) bool {
    return c_api.jsvm_strict_equal(ctx, a, b);
}

pub fn toBool(ctx: Context, v: Value) ?bool {
    // `undefinedValue()` is the null pointer; `Boolean(undefined) === false`.
    if (v == null) return false;
    return c_api.jsvm_to_bool(ctx, v);
}

pub fn toInt32(ctx: Context, v: Value) ?i32 {
    // `ToInt32(undefined) === 0`.
    if (v == null) return 0;
    var out: i32 = 0;
    if (!c_api.jsvm_to_int32(ctx, v, &out)) return null;
    return out;
}

pub fn toFloat64(ctx: Context, v: Value) ?f64 {
    // `Number(undefined) === NaN`.
    if (v == null) return std.math.nan(f64);
    var out: f64 = 0;
    if (!c_api.jsvm_to_float64(ctx, v, &out)) return null;
    return out;
}

pub fn newBoolVal(ctx: Context, v: bool) Value {
    return c_api.jsvm_new_bool(ctx, v);
}

pub fn newInt32Val(ctx: Context, v: i32) Value {
    return c_api.jsvm_new_int32(ctx, v);
}

pub fn newFloat64Val(ctx: Context, v: f64) Value {
    return c_api.jsvm_new_float64(ctx, v);
}

pub fn newStringVal(ctx: Context, s: []const u8) Value {
    const ptr: [*]const u8 = if (s.len > 0) s.ptr else @as([*]const u8, @ptrCast(""));
    return c_api.jsvm_new_string(ctx, ptr, s.len);
}

pub fn newStringValUtf16(ctx: Context, s: []const u16) Value {
    const dummy = [_]u16{0};
    const ptr: [*]const u16 = if (s.len > 0) s.ptr else &dummy;
    return c_api.jsvm_new_string_utf16(ctx, ptr, s.len);
}

pub fn newNullVal(_: Context) Value {
    return null_sentinel;
}

pub fn newUndefinedVal(_: Context) Value {
    return c_api.jsvm_undefined();
}

pub fn newObject(ctx: Context) Value {
    return c_api.jsvm_new_object(ctx);
}

pub fn newArray(ctx: Context, len: u32) ?Value {
    const v = c_api.jsvm_new_array(ctx, len);
    return if (v == null) null else v;
}

pub fn getGlobalObject(ctx: Context) Value {
    return c_api.jsvm_get_global(ctx);
}

pub fn getPropertyVal(ctx: Context, obj: Value, key: [*:0]const u8) ?Value {
    const v = c_api.jsvm_get_property(ctx, obj, key);
    if (v == null) return null;
    if (c_api.jsvm_is_undefined(ctx, v)) {
        c_api.jsvm_free_value(ctx, v);
        return null;
    }
    return v.?;
}

pub fn hasProperty(ctx: Context, obj: Value, key: [*:0]const u8) bool {
    return c_api.jsvm_has_property(ctx, obj, key);
}

pub fn setPropertyStr(ctx: Context, obj: Value, key: [*:0]const u8, val: Value) void {
    _ = c_api.jsvm_set_property(ctx, obj, key, val);
    c_api.jsvm_free_value(ctx, val);
}

pub fn getIndex(ctx: Context, obj: Value, index: u32) ?Value {
    const v = c_api.jsvm_get_index(ctx, obj, index);
    if (v == null) return null;
    if (c_api.jsvm_is_undefined(ctx, v)) {
        c_api.jsvm_free_value(ctx, v);
        return null;
    }
    return v.?;
}

pub fn getIndexKeepUndefined(ctx: Context, obj: Value, index: u32) ?Value {
    const v = c_api.jsvm_get_index(ctx, obj, index);
    return if (v == null) null else v;
}

pub fn setIndex(ctx: Context, obj: Value, index: u32, val: Value) bool {
    return c_api.jsvm_set_index(ctx, obj, index, val);
}

pub fn setLength(ctx: Context, obj: Value, length: u32) bool {
    return c_api.jsvm_set_length(ctx, obj, length);
}

pub fn defineDataProperty(ctx: Context, obj: Value, key: [*:0]const u8, val: Value, writable: bool) bool {
    return c_api.jsvm_define_data_property(ctx, obj, key, val, writable);
}

pub fn newSymbol(ctx: Context, desc: []const u8) ?Value {
    const ptr: [*]const u8 = if (desc.len > 0) desc.ptr else @as([*]const u8, @ptrCast(""));
    const v = c_api.jsvm_new_symbol(ctx, ptr, desc.len);
    return if (v == null) null else v;
}

pub fn symbolFor(ctx: Context, key: []const u8) ?Value {
    const v = c_api.jsvm_symbol_for(ctx, if (key.len > 0) key.ptr else null, key.len);
    return if (v == null) null else v;
}

pub fn getLength(ctx: Context, obj: Value) ?u32 {
    if (obj == null) return null;
    if (c_api.jsvm_is_null(ctx, obj) or c_api.jsvm_is_undefined(ctx, obj)) return null;
    if (!c_api.jsvm_is_object(ctx, obj) and !c_api.jsvm_is_string(ctx, obj)) return null;
    var out_len: u32 = 0;
    if (!c_api.jsvm_get_length(ctx, obj, &out_len)) return null;
    return out_len;
}

pub fn callFunction(ctx: Context, fn_val: Value, this_val: Value, args: []const Value) ?Value {
    var err: ?[*:0]u8 = null;
    var err_len: usize = 0;
    const v = c_api.jsvm_call(ctx, fn_val, this_val, if (args.len > 0) args.ptr else null, args.len, &err, &err_len);
    if (err) |e| {
        c_api.jsvm_free_bytes(@ptrCast(e));
        return null;
    }
    return if (v == null) null else v;
}

pub fn callFunctionNoArgs(ctx: Context, fn_val: Value) ?[]const u8 {
    var err: ?[*:0]u8 = null;
    var err_len: usize = 0;
    const this_val = c_api.jsvm_get_global(ctx);
    defer c_api.jsvm_free_value(ctx, this_val);
    const result = c_api.jsvm_call(ctx, fn_val, this_val, null, 0, &err, &err_len);
    defer if (result != null) c_api.jsvm_free_value(ctx, result);
    if (err) |e| {
        const ptr: ?[*]u8 = @ptrCast(e);
        return lifecycle.takeOwnedMallocBytes(ptr, err_len) orelse "JavaScript error";
    }
    return null;
}

pub fn jsonParseVal(ctx: Context, input: []const u8) ?Value {
    const ptr: [*]const u8 = if (input.len > 0) input.ptr else @as([*]const u8, @ptrCast(""));
    const v = c_api.jsvm_json_parse(ctx, ptr, input.len);
    return if (v == null) null else v;
}

pub fn jsonStringifyVal(ctx: Context, v: Value) ?[]u8 {
    var len: usize = 0;
    const p = c_api.jsvm_json_stringify(ctx, v, &len) orelse return null;
    return lifecycle.takeOwnedMallocBytes(p, len);
}

pub fn valueToStringAlloc(allocator: std.mem.Allocator, ctx: Context, v: Value) ?[]u8 {
    var len: usize = 0;
    const p = c_api.jsvm_value_to_utf8_n(ctx, v, &len) orelse return null;
    defer c_api.jsvm_free_bytes(@ptrCast(p));
    return allocator.dupe(u8, p[0..len]) catch null;
}

pub fn valueToUtf16Alloc(allocator: std.mem.Allocator, ctx: Context, v: Value) ?[]u16 {
    var len: usize = 0;
    const p = c_api.jsvm_value_to_utf16_n(ctx, v, &len) orelse return null;
    defer c_api.jsvm_free_bytes(@ptrCast(p));
    return allocator.dupe(u16, p[0..len]) catch null;
}

pub fn valueToStringVal(ctx: Context, v: Value) ?[]const u8 {
    var len: usize = 0;
    const p = c_api.jsvm_value_to_utf8_n(ctx, v, &len) orelse return null;
    return lifecycle.takeOwnedMallocBytes(p, len);
}

pub fn isArrayBufferVal(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_array_buffer(ctx, v);
}

pub fn isTypedArrayVal(ctx: Context, v: Value) bool {
    return c_api.jsvm_is_typed_array(ctx, v);
}

pub fn getArrayBufferSliceVal(ctx: Context, v: Value) ?[]u8 {
    var len: usize = 0;
    const ptr = c_api.jsvm_array_buffer_data(ctx, v, &len) orelse return null;
    return ptr[0..len];
}

pub fn getTypedArrayBytesVal(ctx: Context, v: Value) ?struct { bytes: []u8, byte_offset: usize, byte_length: usize, kind: c_int } {
    var off: usize = 0;
    var len: usize = 0;
    var kind: c_int = -1;
    const ptr = c_api.jsvm_typed_array_data(ctx, v, &off, &len, &kind) orelse return null;
    return .{ .bytes = ptr[0..len], .byte_offset = off, .byte_length = len, .kind = kind };
}

pub fn newArrayBufferCopyVal(ctx: Context, bytes: []const u8) Value {
    const ptr: [*]const u8 = if (bytes.len > 0) bytes.ptr else @as([*]const u8, @ptrCast(""));
    return c_api.jsvm_new_array_buffer_copy(ctx, ptr, bytes.len);
}

pub fn newArrayBufferNoCopyVal(ctx: Context, bytes: []u8, finalizer: ?*const fn (?*anyopaque) callconv(.c) void, user_data: ?*anyopaque) Value {
    var empty_byte: [1]u8 = .{0};
    const ptr: [*]u8 = if (bytes.len > 0) bytes.ptr else @ptrCast(&empty_byte);
    return c_api.jsvm_new_array_buffer_no_copy(ctx, ptr, bytes.len, finalizer, user_data);
}

pub fn newTypedArrayFromBufferVal(ctx: Context, ab: Value, kind: c_int, byte_offset: usize, length: usize) Value {
    return c_api.jsvm_new_typed_array(ctx, ab, kind, byte_offset, length);
}

pub fn evalValue(ctx: Context, source: []const u8, filename: []const u8) struct { value: Value, exception: Value, err_text: ?[]u8 } {
    const src_ptr: [*]const u8 = if (source.len > 0) source.ptr else @as([*]const u8, @ptrCast(""));
    const fname_ptr: [*]const u8 = if (filename.len > 0) filename.ptr else @as([*]const u8, @ptrCast(""));
    const r = c_api.jsvm_eval_value(ctx, src_ptr, source.len, fname_ptr, filename.len);
    if (r.exception != null or r.err != null) {
        const err_text = lifecycle.takeOwnedMallocBytes(r.err, r.err_len);
        return .{ .value = null, .exception = r.exception, .err_text = err_text };
    }
    return .{ .value = r.value, .exception = null, .err_text = null };
}

pub fn makeFunction(ctx: Context, name: []const u8, fn_ptr: c_api.NativeFn, user_data: ?*anyopaque) Value {
    var buf: [256]u8 = undefined;
    if (name.len >= buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return c_api.jsvm_make_function_ex(ctx, @ptrCast(&buf), fn_ptr, user_data, null);
}
