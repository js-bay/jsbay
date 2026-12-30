const std = @import("std");
const c = @import("c_api.zig");
const qjs = c.qjs;

const Context = ?*qjs.JSContext;
const Value = qjs.JSValue;

pub fn newStringVal(ctx: Context, str: []const u16) Value {
    return c.JS_NewStringUTF16(ctx, str.ptr, str.len);
}

pub fn valueToAlloc(allocator: std.mem.Allocator, ctx: Context, val: Value) ?[]u16 {
    var len: usize = 0;
    const ptr = c.JS_ToCStringLenUTF16(ctx, &len, val) orelse {
        const pending = qjs.JS_GetException(ctx);
        if (c.jsValueTag(pending) != qjs.JS_TAG_UNINITIALIZED and !c.jsIsNull(pending)) {
            c.jsbay_qjs_JS_FreeValue(ctx, pending);
        }
        return null;
    };
    defer c.JS_FreeCStringUTF16(ctx, ptr);
    return allocator.dupe(u16, ptr[0..len]) catch null;
}
