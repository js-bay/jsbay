//! Public C API tests for UTF-16 string input and output.

const std = @import("std");
const testing = std.testing;
const c_api = @import("../c_api.zig");
const helpers = @import("test_helpers.zig");

test "quickjs-ng: UTF-16 widening OOM clears its pending exception" {
    const backend = @import("../backend.zig");
    if (backend.active_backend != .quickjs_ng) return error.SkipZigTest;
    const qjs = backend.ActiveEngineModule.qjs;
    const c = backend.ActiveEngineModule.c_api;
    const value_mod = @import("../backend/quickjs_ng/value.zig");

    const rt = qjs.JS_NewRuntime() orelse return error.NoRuntime;
    defer qjs.JS_FreeRuntime(rt);
    const ctx = qjs.JS_NewContext(rt) orelse return error.NoContext;
    defer qjs.JS_FreeContext(ctx);
    const string = qjs.JS_NewStringLen(ctx, "a sufficiently long ASCII string", 32);
    defer c.jsbay_qjs_JS_FreeValue(ctx, string);

    qjs.JS_SetMemoryLimit(rt, 1);
    defer qjs.JS_SetMemoryLimit(rt, std.math.maxInt(usize));
    try testing.expect(value_mod.valueToUtf16Alloc(testing.allocator, ctx, string) == null);

    const pending = qjs.JS_GetException(ctx);
    try testing.expectEqual(qjs.JS_TAG_UNINITIALIZED, pending.tag);
}

test "c_api: local UTF-16 string input and output preserve code units" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const Ctx = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const expected = [_]u16{ 'A', 0, 0xD83D, 0xDE00, 0xD800, 'Z' };
            var value: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_string_utf16(scope, .{
                .data = &expected,
                .len = expected.len,
            }, &value)) catch |e| {
                self.err = e;
                return 0;
            };

            var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
            var exception: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_utf16(scope, value, &output, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            defer c_api.jsbay_free_utf16(output);
            testing.expectEqual(@as(u64, 0), exception) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqualSlices(u16, &expected, output.data.?[0..output.len]) catch |e| {
                self.err = e;
                return 0;
            };

            var utf8_buf: [64]u8 = undefined;
            var utf8_len: usize = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_utf8_into(scope, value, &utf8_buf, utf8_buf.len, &utf8_len, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqualStrings("A\x00\u{1F600}\u{FFFD}Z", utf8_buf[0..utf8_len]) catch |e| {
                self.err = e;
                return 0;
            };
            return 0;
        }
    };
    var ctx = Ctx{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    if (ctx.err) |e| return e;
}

test "c_api: local UTF-16 string input accepts empty strings and rejects invalid pointers" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const Ctx = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var value: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_string_utf16(scope, .{ .data = null, .len = 0 }, &value)) catch |e| {
                self.err = e;
                return 0;
            };

            var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
            var exception: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_utf16(scope, value, &output, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            defer c_api.jsbay_free_utf16(output);
            testing.expectEqual(@as(u64, 0), exception) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(usize, 0), output.len) catch |e| {
                self.err = e;
                return 0;
            };

            var invalid_value: u64 = 99;
            testing.expectEqual(@as(c_int, 2), c_api.jsbay_local_new_string_utf16(scope, .{ .data = null, .len = 1 }, &invalid_value)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(u64, 0), invalid_value) catch |e| {
                self.err = e;
                return 0;
            };
            return 0;
        }
    };
    var ctx = Ctx{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    if (ctx.err) |e| return e;
}

test "c_api: UTF-8 and SSO local strings can be read as UTF-16" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const Ctx = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var exception: u64 = 0;
            var value: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_string(scope, .{ .data = "A\u{1F600}", .len = 5 }, &value)) catch |e| {
                self.err = e;
                return 0;
            };
            var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_utf16(scope, value, &output, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            defer c_api.jsbay_free_utf16(output);
            testing.expectEqualSlices(u16, &[_]u16{ 'A', 0xD83D, 0xDE00 }, output.data.?[0..output.len]) catch |e| {
                self.err = e;
                return 0;
            };

            var sso: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_string(scope, .{ .data = "ok", .len = 2 }, &sso)) catch |e| {
                self.err = e;
                return 0;
            };
            var sso_output = c_api.Utf16Buffer{ .data = null, .len = 0 };
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_utf16(scope, sso, &sso_output, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            defer c_api.jsbay_free_utf16(sso_output);
            testing.expectEqualSlices(u16, &[_]u16{ 'o', 'k' }, sso_output.data.?[0..sso_output.len]) catch |e| {
                self.err = e;
                return 0;
            };
            return 0;
        }
    };
    var ctx = Ctx{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    if (ctx.err) |e| return e;
}

test "c_api: local UTF-16 output preserves toString exceptions" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const Ctx = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var object: u64 = 0;
            var exception: u64 = 0;
            const source = "({toString(){throw 'utf16-error'}})";
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_evaluate(scope, .{ .data = source.ptr, .len = source.len }, .{ .data = "<utf16-test>", .len = 12 }, null, &object, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(u64, 0), exception) catch |e| {
                self.err = e;
                return 0;
            };

            var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
            testing.expectEqual(@as(c_int, 1), c_api.jsbay_local_to_utf16(scope, object, &output, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expect(output.data == null) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expect(exception != 0) catch |e| {
                self.err = e;
                return 0;
            };
            var exc_text = c_api.Utf16Buffer{ .data = null, .len = 0 };
            var nested: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_utf16(scope, exception, &exc_text, &nested)) catch |e| {
                self.err = e;
                return 0;
            };
            defer c_api.jsbay_free_utf16(exc_text);
            testing.expectEqual(@as(u64, 0), nested) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqualSlices(u16, &[_]u16{ 'u', 't', 'f', '1', '6', '-', 'e', 'r', 'r', 'o', 'r' }, exc_text.data.?[0..exc_text.len]) catch |e| {
                self.err = e;
                return 0;
            };
            return 0;
        }
    };
    var ctx = Ctx{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    if (ctx.err) |e| return e;
}

test "local UTF-16 conversion uses the supplied allocator" {
    const local_scope = @import("../abi/local_scope.zig");
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const Ctx = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var sso: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_string(scope, .{ .data = "hello", .len = 5 }, &sso)) catch |e| {
                self.err = e;
                return 0;
            };
            var out_data: ?[*]u16 = null;
            var out_len: usize = 0;
            var exception: u64 = 0;
            var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
            testing.expectError(error.OutOfMemory, local_scope.localToUtf16(failing.allocator(), scope, sso, &out_data, &out_len, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expect(out_data == null and out_len == 0 and exception == 0) catch |e| {
                self.err = e;
                return 0;
            };
            local_scope.localToUtf16(testing.allocator, scope, sso, &out_data, &out_len, &exception) catch |e| {
                self.err = e;
                return 0;
            };
            defer testing.allocator.free(out_data.?[0..out_len]);
            testing.expectEqualSlices(u16, &[_]u16{ 'h', 'e', 'l', 'l', 'o' }, out_data.?[0..out_len]) catch |e| {
                self.err = e;
                return 0;
            };

            const expected = [_]u16{ 'a', 0xd800, 'z' };
            var engine_value: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_string_utf16(scope, .{ .data = &expected, .len = expected.len }, &engine_value)) catch |e| {
                self.err = e;
                return 0;
            };
            var eng_data: ?[*]u16 = null;
            var eng_len: usize = 0;
            var engine_failure = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
            testing.expectError(error.OutOfMemory, local_scope.localToUtf16(engine_failure.allocator(), scope, engine_value, &eng_data, &eng_len, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expect(eng_data == null and eng_len == 0 and exception == 0) catch |e| {
                self.err = e;
                return 0;
            };
            local_scope.localToUtf16(testing.allocator, scope, engine_value, &eng_data, &eng_len, &exception) catch |e| {
                self.err = e;
                return 0;
            };
            defer testing.allocator.free(eng_data.?[0..eng_len]);
            testing.expectEqualSlices(u16, &expected, eng_data.?[0..eng_len]) catch |e| {
                self.err = e;
                return 0;
            };

            const long_utf8 = "alpha_beta_\xCF\x80_\xF0\x9F\x9A\x80";
            const expected_long = [_]u16{ 'a', 'l', 'p', 'h', 'a', '_', 'b', 'e', 't', 'a', '_', 0x03C0, '_', 0xD83D, 0xDE80 };
            var long_val: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_string(scope, .{ .data = long_utf8.ptr, .len = long_utf8.len }, &long_val)) catch |e| {
                self.err = e;
                return 0;
            };
            var long_data: ?[*]u16 = null;
            var long_len: usize = 0;
            local_scope.localToUtf16(testing.allocator, scope, long_val, &long_data, &long_len, &exception) catch |e| {
                self.err = e;
                return 0;
            };
            defer testing.allocator.free(long_data.?[0..long_len]);
            testing.expectEqualSlices(u16, &expected_long, long_data.?[0..long_len]) catch |e| {
                self.err = e;
                return 0;
            };
            var c_utf16 = c_api.Utf16Buffer{ .data = null, .len = 0 };
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_utf16(scope, long_val, &c_utf16, &exception)) catch |e| {
                self.err = e;
                return 0;
            };
            defer c_api.jsbay_free_utf16(c_utf16);
            testing.expectEqualSlices(u16, &expected_long, c_utf16.data.?[0..c_utf16.len]) catch |e| {
                self.err = e;
                return 0;
            };
            return 0;
        }
    };
    var ctx = Ctx{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    if (ctx.err) |e| return e;
}
