const std = @import("std");
const jsc = @import("../jsc.zig").jsc;
const common = @import("common.zig");

const Context = jsc.JSContextRef;
const Value = jsc.JSValueRef;

pub fn newStringVal(ctx: Context, str: []const u16) Value {
    const js_str = common.jsStringFromUtf16(str) orelse return null;
    defer jsc.JSStringRelease(js_str);
    const val = jsc.JSValueMakeString(ctx, js_str);
    if (val != null) jsc.JSValueProtect(ctx, val);
    return val;
}

pub fn valueToAlloc(allocator: std.mem.Allocator, ctx: Context, val: Value) ?[]u16 {
    if (val == null) return null;
    const string = jsc.JSValueToStringCopy(ctx, val, null) orelse return null;
    defer jsc.JSStringRelease(string);
    const len = jsc.JSStringGetLength(string);
    const chars = jsc.JSStringGetCharactersPtr(string);
    if (len == 0) return allocator.alloc(u16, 0) catch null;
    if (chars == null) return null;
    return allocator.dupe(u16, chars[0..len]) catch null;
}
