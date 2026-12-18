//! DataView support (see src/value/root.zig).
//!
//! DataView identity and window metadata come from the patched native C API.

/// Each native API namespace gets its own types, callbacks, and mutable storage. Engine-bound collaborators remain explicit arguments.
pub fn create(comptime c: type, comptime nativeIsDataView: fn (?*c.qjs.JSContext, c.qjs.JSValue) bool) type {
    return struct {
        const qjs = c.qjs;

        pub const QjsDataViewInfo = struct {
            bytes: []u8,
            byte_offset: usize,
            byte_length: usize,
        };

        fn qjsDataViewCtor(ctx: ?*qjs.JSContext) qjs.JSValue {
            const global = qjs.JS_GetGlobalObject(ctx);
            defer c.jsbay_qjs_JS_FreeValue(ctx, global);
            return qjs.JS_GetPropertyStr(ctx, global, "DataView");
        }

        /// True when `val` has QuickJS's native DataView class.
        pub fn qjsIsDataView(ctx: ?*qjs.JSContext, val: qjs.JSValue) bool {
            return nativeIsDataView(ctx, val);
        }

        /// Extract native DataView metadata. The returned slice covers the full backing ArrayBuffer.
        pub fn qjsDataViewInfo(ctx: ?*qjs.JSContext, val: qjs.JSValue) ?QjsDataViewInfo {
            _ = ctx;
            var ab_ptr: ?[*]u8 = null;
            var ab_len: usize = 0;
            var off: usize = 0;
            var len: usize = 0;
            if (c.jsbay_qjs_dv_info(val, &ab_ptr, &ab_len, &off, &len) != c.QJS_BUF_LIVE) return null;
            const bytes = if (ab_len == 0) @as([*]u8, @ptrFromInt(@alignOf(u8)))[0..0] else blk: {
                const base = ab_ptr orelse return null;
                break :blk base[0..ab_len];
            };
            return .{ .bytes = bytes, .byte_offset = off, .byte_length = len };
        }

        /// Construct `new DataView(ab, byte_offset, byte_length)`. Returns JS_EXCEPTION on failure (e.g. the buffer is smaller than requested).
        pub fn qjsNewDataView(
            ctx: ?*qjs.JSContext,
            ab: qjs.JSValue,
            byte_offset: usize,
            byte_length: usize,
        ) qjs.JSValue {
            const ctor = qjsDataViewCtor(ctx);
            defer c.jsbay_qjs_JS_FreeValue(ctx, ctor);
            if (c.jsIsException(ctor) or c.jsIsUndefined(ctor)) return c.JS_EXCEPTION;
            var argv = [_]qjs.JSValue{
                ab,
                c.jsbay_qjs_JS_NewFloat64(ctx, @floatFromInt(byte_offset)),
                c.jsbay_qjs_JS_NewFloat64(ctx, @floatFromInt(byte_length)),
            };
            return qjs.JS_CallConstructor(ctx, ctor, 3, &argv);
        }
    };
}
