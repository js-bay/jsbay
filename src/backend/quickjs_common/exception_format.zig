//! Shared exception extraction and JSON / toString helpers for QuickJS API backends.

const std = @import("std");

pub fn create(comptime c: type) type {
    const qjs = c.qjs;

    return struct {
        fn hasPendingException(ctx: ?*qjs.JSContext) bool {
            const pending = qjs.JS_HasException(ctx);
            return if (@TypeOf(pending) == bool) pending else pending != 0;
        }

        fn drainPendingException(ctx: ?*qjs.JSContext) void {
            if (!hasPendingException(ctx)) return;
            const pending = qjs.JS_GetException(ctx);
            if (!c.jsIsNull(pending)) c.jsbay_qjs_JS_FreeValue(ctx, pending);
        }

        fn appendCStringLen(ctx: ?*qjs.JSContext, buf: *std.ArrayList(u8), val: qjs.JSValue) bool {
            var len: usize = 0;
            const ptr = qjs.JS_ToCStringLen(ctx, &len, val) orelse {
                drainPendingException(ctx);
                return false;
            };
            defer qjs.JS_FreeCString(ctx, ptr);
            buf.appendSlice(std.heap.c_allocator, ptr[0..len]) catch return false;
            return true;
        }

        fn matchingStackHeaderLength(stack: []const u8, description: []const u8) ?usize {
            if (std.mem.startsWith(u8, stack, description) and (stack.len == description.len or stack[description.len] == '\n' or stack[description.len] == '\r')) return description.len;
            const newline = std.mem.indexOfScalar(u8, stack, '\n') orelse return null;
            if (!std.mem.startsWith(u8, stack[newline + 1 ..], "    at ")) return null;
            const header = std.mem.trimEnd(u8, stack[0..newline], "\r");
            const header_name_end = std.mem.indexOfScalar(u8, header, ':') orelse header.len;
            const description_name_end = std.mem.indexOfScalar(u8, description, ':') orelse description.len;
            const native_names = .{ "Error", "EvalError", "RangeError", "ReferenceError", "SyntaxError", "TypeError", "URIError", "InternalError", "AggregateError", "SuppressedError" };
            inline for (native_names) |name| if (std.mem.eql(u8, description[0..description_name_end], name)) return null;
            if (!std.mem.eql(u8, header[header_name_end..], description[description_name_end..])) return null;
            // Generated stacks capture the native name before application code can rename the error.
            inline for (native_names) |name| if (std.mem.eql(u8, header[0..header_name_end], name)) return newline;
            return null;
        }

        /// Drain and format the pending exception from `ctx`. Caller owns the c_allocator slice.
        pub fn getAndFormatException(ctx: ?*qjs.JSContext) ?[]const u8 {
            const exc = qjs.JS_GetException(ctx);
            defer c.jsbay_qjs_JS_FreeValue(ctx, exc);
            return formatExceptionValue(ctx, exc);
        }

        /// Format an exception value owned by the caller without consuming it.
        pub fn formatExceptionValue(ctx: ?*qjs.JSContext, exc: qjs.JSValue) ?[]const u8 {
            var buf: std.ArrayList(u8) = .empty;
            // toOwnedSlice hands the list buffer to the caller. deinit is then a no-op.
            defer buf.deinit(std.heap.c_allocator);

            if (!appendCStringLen(ctx, &buf, exc)) {
                buf.appendSlice(std.heap.c_allocator, "JavaScript error") catch {};
            }

            const stack = qjs.JS_GetPropertyStr(ctx, exc, "stack");
            if (c.jsIsException(stack)) {
                drainPendingException(ctx);
            } else if (!c.jsIsUndefined(stack) and !c.jsIsNull(stack)) {
                var stack_text: std.ArrayList(u8) = .empty;
                defer stack_text.deinit(std.heap.c_allocator);
                if (appendCStringLen(ctx, &stack_text, stack)) {
                    if (matchingStackHeaderLength(stack_text.items, buf.items)) |header_length| {
                        buf.appendSlice(std.heap.c_allocator, stack_text.items[header_length..]) catch {};
                    } else {
                        buf.append(std.heap.c_allocator, '\n') catch {};
                        buf.appendSlice(std.heap.c_allocator, stack_text.items) catch {};
                    }
                }
            }
            c.jsbay_qjs_JS_FreeValue(ctx, stack);

            if (buf.items.len == 0) return null;
            // Diagnostics cross SDK boundaries that require valid UTF-8. Lone UTF-16 surrogates become replacement characters.
            std.unicode.wtf8ToUtf8Lossy(buf.items, buf.items) catch return null;
            return buf.toOwnedSlice(std.heap.c_allocator) catch null;
        }

        pub fn jsonStringify(ctx: ?*qjs.JSContext, val: qjs.JSValue) ?[]const u8 {
            const json = qjs.JS_JSONStringify(ctx, val, c.JS_UNDEFINED, c.JS_UNDEFINED);
            if (c.jsIsException(json)) {
                drainPendingException(ctx);
                c.jsbay_qjs_JS_FreeValue(ctx, json);
                return null;
            }
            var len: usize = 0;
            const ptr = qjs.JS_ToCStringLen(ctx, &len, json) orelse {
                drainPendingException(ctx);
                c.jsbay_qjs_JS_FreeValue(ctx, json);
                return null;
            };
            defer qjs.JS_FreeCString(ctx, ptr);
            defer c.jsbay_qjs_JS_FreeValue(ctx, json);
            return std.heap.c_allocator.dupe(u8, ptr[0..len]) catch null;
        }

        pub fn valueToStringAlloc(allocator: std.mem.Allocator, ctx: ?*qjs.JSContext, val: qjs.JSValue) ?[]u8 {
            var len: usize = 0;
            const ptr = qjs.JS_ToCStringLen(ctx, &len, val) orelse {
                drainPendingException(ctx);
                return null;
            };
            defer qjs.JS_FreeCString(ctx, ptr);
            return allocator.dupe(u8, ptr[0..len]) catch null;
        }

        pub fn valueToString(ctx: ?*qjs.JSContext, val: qjs.JSValue) ?[]const u8 {
            return valueToStringAlloc(std.heap.c_allocator, ctx, val);
        }
    };
}
