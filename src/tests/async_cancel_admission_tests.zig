//! Async cancellation admission retry contract tests.

const std = @import("std");
const testing = std.testing;
const c_api = @import("../c_api.zig");
const helpers = @import("test_helpers.zig");
const dispatch = @import("../runtime/dispatch.zig");

fn createPromise(id: u64) !struct { request: u64, promise: u64 } {
    var request: u64 = 0;
    var promise: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_promise_create(id, &request, &promise, &exception));
    try testing.expect(request != 0 and promise != 0 and exception == 0);
    return .{ .request = request, .promise = promise };
}

fn installPromise(id: u64, promise: u64, name: []const u8) !void {
    const Ctx = struct {
        promise: u64,
        name: []const u8,
        status: c_int = 0,
        exception: u64 = 0,
        fn turn(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var global: u64 = 0;
            var local_promise: u64 = 0;
            self.status = c_api.jsbay_local_global(scope, &global);
            if (self.status != 0) return 0;
            self.status = c_api.jsbay_local_import(scope, self.promise, &local_promise);
            if (self.status != 0) return 0;
            self.status = c_api.jsbay_local_set(scope, global, .{ .data = self.name.ptr, .len = self.name.len }, local_promise, &self.exception);
            return 0;
        }
    };
    var ctx = Ctx{ .promise = promise, .name = name };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.turn, &ctx));
    try testing.expectEqual(@as(c_int, 0), ctx.status);
    try testing.expectEqual(@as(u64, 0), ctx.exception);
}

fn advance(id: i32) void {
    _ = c_api.test_only.advance(id, 0);
}

test "async promise: failed cancellation admission leaves the request retryable" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var usage: c_api.ResourceUsageC = undefined;
    usage.struct_size = @sizeOf(c_api.ResourceUsageC);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_resource_usage(id, &usage));
    const pending_calls_baseline = usage.pending_calls;
    const created = try createPromise(id);
    defer _ = c_api.jsbay_value_release(created.promise);
    try installPromise(id, created.promise, "asyncCancelRetry");
    try helpers.evalOk(helpers.internalId(id), "globalThis.asyncCancelRetryCount=0; asyncCancelRetry.catch(()=>asyncCancelRetryCount++);");

    usage = undefined;
    usage.struct_size = @sizeOf(c_api.ResourceUsageC);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_resource_usage(id, &usage));
    try testing.expectEqual(pending_calls_baseline + 1, usage.pending_calls);

    dispatch.failNextQueueAllocationForTesting();
    try testing.expectEqual(@as(c_int, 6), c_api.jsbay_async_cancel(created.request));
    usage = undefined;
    usage.struct_size = @sizeOf(c_api.ResourceUsageC);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_resource_usage(id, &usage));
    try testing.expectEqual(pending_calls_baseline + 1, usage.pending_calls);

    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_async_cancel(created.request));
    try testing.expectEqual(@as(c_int, 5), c_api.jsbay_async_cancel(created.request));
    advance(helpers.internalId(id));
    try helpers.expectEvalEquals(helpers.internalId(id), "String(asyncCancelRetryCount)", "1");
    usage = undefined;
    usage.struct_size = @sizeOf(c_api.ResourceUsageC);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_resource_usage(id, &usage));
    try testing.expectEqual(pending_calls_baseline, usage.pending_calls);
}
