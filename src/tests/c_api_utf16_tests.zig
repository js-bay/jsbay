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

test "c_api: packed non-primary backend preserves UTF-16 code units" {
    var backends: [8]c_api.BackendC = undefined;
    const backend_count = c_api.jsbay_available_backends(&backends, backends.len);
    const primary = c_api.jsbay_library_backend();
    var tested_non_primary = false;
    var i: usize = 0;
    while (i < backend_count) : (i += 1) {
        if (@as(c_int, @intCast(@backingInt(backends[i]))) == primary) continue;
        tested_non_primary = true;

        const id = helpers.nextInstanceId();
        var options = c_api.EngineCreateOptionsC{
            .struct_size = @sizeOf(c_api.EngineCreateOptionsC),
            .backend = backends[i],
        };
        try testing.expect(c_api.jsbay_engine_create_with_options(id, &options));
        defer c_api.jsbay_engine_destroy(id);

        const expected = [_]u16{ 'X', 0, 0xD800, 'Y' };
        var value: u64 = 0;
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_new_string_utf16(id, .{
            .data = &expected,
            .len = expected.len,
        }, &value));
        defer _ = c_api.jsbay_value_release(value);

        var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
        var exception: u64 = 0;
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_utf16(value, &output, &exception));
        defer c_api.jsbay_free_utf16(output);
        try testing.expectEqual(@as(u64, 0), exception);
        try testing.expectEqualSlices(u16, &expected, output.data.?[0..output.len]);

        var failed_output = c_api.Utf16Buffer{ .data = null, .len = 0 };
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectEqual(@as(c_int, 6), c_api.utf16_api.toUtf16(failing.allocator(), value, &failed_output, &exception));
        try testing.expect(failed_output.data == null);
        try testing.expectEqual(@as(u64, 0), exception);
        var allocated_output = c_api.Utf16Buffer{ .data = null, .len = 0 };
        try testing.expectEqual(@as(c_int, 0), c_api.utf16_api.toUtf16(testing.allocator, value, &allocated_output, &exception));
        defer c_api.utf16_api.freeUtf16(testing.allocator, allocated_output);
        try testing.expectEqualSlices(u16, &expected, allocated_output.data.?[0..allocated_output.len]);

        const source = "({toString(){throw 'utf16-error'}})";
        var object: u64 = 0;
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(id, .{ .data = source.ptr, .len = source.len }, .{ .data = "<utf16-test>", .len = 12 }, null, &object, &exception));
        defer _ = c_api.jsbay_value_release(object);
        var thrown_output = c_api.Utf16Buffer{ .data = null, .len = 0 };
        try testing.expectEqual(@as(c_int, 1), c_api.jsbay_value_to_utf16(object, &thrown_output, &exception));
        try testing.expect(thrown_output.data == null);
        try testing.expect(exception != 0);
        defer _ = c_api.jsbay_value_release(exception);
        var thrown_text = c_api.Utf16Buffer{ .data = null, .len = 0 };
        var nested_exception: u64 = 0;
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_utf16(exception, &thrown_text, &nested_exception));
        defer c_api.jsbay_free_utf16(thrown_text);
        try testing.expectEqual(@as(u64, 0), nested_exception);
        try testing.expectEqualSlices(u16, &[_]u16{ 'u', 't', 'f', '1', '6', '-', 'e', 'r', 'r', 'o', 'r' }, thrown_text.data.?[0..thrown_text.len]);
    }

    // Single-backend builds have no packed non-primary engine to exercise.
    if (backend_count > 1) try testing.expect(tested_non_primary);
}

test "c_api: UTF-16 string input and output preserve code units" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const expected = [_]u16{ 'A', 0, 0xD83D, 0xDE00, 0xD800, 'Z' };
    var value: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_new_string_utf16(id, .{
        .data = &expected,
        .len = expected.len,
    }, &value));
    defer _ = c_api.jsbay_value_release(value);

    var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_utf16(value, &output, &exception));
    defer c_api.jsbay_free_utf16(output);
    try testing.expectEqual(@as(u64, 0), exception);
    try testing.expectEqualSlices(u16, &expected, output.data.?[0..output.len]);

    var utf8 = c_api.Bytes{ .data = null, .len = 0 };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_utf8(value, &utf8, &exception));
    defer c_api.jsbay_free_bytes(utf8);
    try testing.expectEqualStrings("A\x00😀�Z", utf8.data.?[0..utf8.len]);
}

test "c_api: UTF-16 string input accepts empty strings and rejects invalid pointers" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var value: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_new_string_utf16(id, .{ .data = null, .len = 0 }, &value));
    defer _ = c_api.jsbay_value_release(value);

    var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_utf16(value, &output, &exception));
    defer c_api.jsbay_free_utf16(output);
    try testing.expectEqual(@as(u64, 0), exception);
    try testing.expectEqual(@as(usize, 0), output.len);

    var invalid_value: u64 = 99;
    try testing.expectEqual(@as(c_int, 2), c_api.jsbay_value_new_string_utf16(id, .{ .data = null, .len = 1 }, &invalid_value));
    try testing.expectEqual(@as(u64, 0), invalid_value);
}

test "c_api: UTF-8 and SSO strings can be read as UTF-16" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var exception: u64 = 0;
    var value: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_new_string(id, .{ .data = "A😀", .len = 5 }, &value));
    defer _ = c_api.jsbay_value_release(value);
    var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_utf16(value, &output, &exception));
    defer c_api.jsbay_free_utf16(output);
    try testing.expectEqualSlices(u16, &[_]u16{ 'A', 0xD83D, 0xDE00 }, output.data.?[0..output.len]);

    var sso: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_new_sso_string("ok", 2, &sso));
    defer _ = c_api.jsbay_value_release(sso);
    var sso_output = c_api.Utf16Buffer{ .data = null, .len = 0 };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_utf16(sso, &sso_output, &exception));
    defer c_api.jsbay_free_utf16(sso_output);
    try testing.expectEqualSlices(u16, &[_]u16{ 'o', 'k' }, sso_output.data.?[0..sso_output.len]);
}

test "c_api: UTF-16 output preserves toString exceptions" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var object: u64 = 0;
    var exception: u64 = 0;
    const source = "({toString(){throw 'utf16-error'}})";
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(id, .{ .data = source.ptr, .len = source.len }, .{ .data = "<utf16-test>", .len = 12 }, null, &object, &exception));
    defer _ = c_api.jsbay_value_release(object);
    try testing.expectEqual(@as(u64, 0), exception);

    var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
    try testing.expectEqual(@as(c_int, 1), c_api.jsbay_value_to_utf16(object, &output, &exception));
    try testing.expect(output.data == null);
    try testing.expect(exception != 0);
    defer _ = c_api.jsbay_value_release(exception);
}

test "UTF-16 dispatch rejects malformed value storage" {
    const dispatch = @import("../backend_dispatch.zig");
    try testing.expectError(error.InvalidArgument, dispatch.valueToUtf16(testing.allocator, @import("../backend.zig").active_backend, 0, &.{}));
}

test "UTF-16 constructor rejects unsupported packed backend" {
    const dispatch = @import("../backend_dispatch.zig");
    try testing.expectError(error.InvalidArgument, dispatch.valueNewStringUtf16(.hermes, 0, &.{}));
}

test "UTF-16 conversion uses the supplied allocator" {
    var value: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_new_sso_string("hello", 5, &value));
    var output = c_api.Utf16Buffer{ .data = null, .len = 0 };
    var exception: u64 = 0;
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectEqual(@as(c_int, 6), c_api.utf16_api.toUtf16(failing.allocator(), value, &output, &exception));
    try testing.expect(output.data == null);
    try testing.expectEqual(@as(u64, 0), exception);
    try testing.expectEqual(@as(c_int, 0), c_api.utf16_api.toUtf16(testing.allocator, value, &output, &exception));
    defer c_api.utf16_api.freeUtf16(testing.allocator, output);
    try testing.expectEqualSlices(u16, &[_]u16{ 'h', 'e', 'l', 'l', 'o' }, output.data.?[0..output.len]);

    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    const expected = [_]u16{ 'a', 0xd800, 'z' };
    var engine_value: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_new_string_utf16(id, .{ .data = &expected, .len = expected.len }, &engine_value));
    defer _ = c_api.jsbay_value_release(engine_value);
    var engine_output = c_api.Utf16Buffer{ .data = null, .len = 0 };
    var engine_failure = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectEqual(@as(c_int, 6), c_api.utf16_api.toUtf16(engine_failure.allocator(), engine_value, &engine_output, &exception));
    try testing.expect(engine_output.data == null);
    try testing.expectEqual(@as(u64, 0), exception);
    try testing.expectEqual(@as(c_int, 0), c_api.utf16_api.toUtf16(testing.allocator, engine_value, &engine_output, &exception));
    defer c_api.utf16_api.freeUtf16(testing.allocator, engine_output);
    try testing.expectEqualSlices(u16, &expected, engine_output.data.?[0..engine_output.len]);
}
