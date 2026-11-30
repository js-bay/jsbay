const std = @import("std");
const c = @import("c_api.zig");
const qjs = c.qjs;

const Context = ?*qjs.JSContext;
const Value = qjs.JSValue;

pub fn newStringVal(ctx: Context, str: []const u16) Value {
    return c.jsbay_qjs_NewStringUTF16(ctx, str.ptr, str.len);
}

pub fn valueToAlloc(allocator: std.mem.Allocator, ctx: Context, val: Value) ?[]u16 {
    if (c.jsbay_qjs_JS_IsString(val) == 0) return null;
    const string = qjs.JS_ToString(ctx, val);
    if (c.jsIsException(string)) {
        const pending = qjs.JS_GetException(ctx);
        if (!c.jsIsNull(pending)) c.jsbay_qjs_JS_FreeValue(ctx, pending);
        return null;
    }
    defer c.jsbay_qjs_JS_FreeValue(ctx, string);
    var len: usize = 0;
    const query = c.jsbay_qjs_CopyStringUTF16(string, null, 0, &len);
    if (query < 0) return null;
    const output = allocator.alloc(u16, len) catch return null;
    const copied = c.jsbay_qjs_CopyStringUTF16(string, output.ptr, output.len, &len);
    if (copied != 0) {
        allocator.free(output);
        return null;
    }
    return output;
}
