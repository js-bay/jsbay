//! Completion admission must report an expired generation even when the engine is destroyed and replaced.

const std = @import("std");
const c_api = @import("../c_api.zig");
const api_async = @import("../abi/api_async.zig");
const helpers = @import("test_helpers.zig");

test "async promise: generation replacement during admission reports stale for completion and cancellation" {
    const Probe = struct {
        eng: u64,
        replacement: u64 = 0,
        fn replace(_: u64, context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse unreachable));
            api_async.setAfterClaimHookForTesting(null, null);
            _ = c_api.jsbay_engine_destroy(self.eng);
            _ = c_api.jsbay_engine_create(null, &self.replacement);
        }
    };
    for ([_]bool{ false, true }) |cancel| {
        const eng = try helpers.createHandle();
        var request: u64 = 0;
        var value: u64 = 0;
        var exception: u64 = 0;
        try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_promise_create(eng, &request, &value, &exception));
        var probe = Probe{ .eng = eng };
        defer if (probe.replacement != 0) {
            _ = c_api.jsbay_engine_destroy(probe.replacement);
        } else {
            _ = c_api.jsbay_engine_destroy(eng);
        };
        api_async.setAfterClaimHookForTesting(Probe.replace, &probe);
        defer api_async.setAfterClaimHookForTesting(null, null);
        const status = if (cancel)
            c_api.jsbay_async_cancel(request)
        else
            c_api.jsbay_async_complete(request, 0, 0, .{ .data = "late".ptr, .len = 4 });
        try std.testing.expect(probe.replacement != 0);
        try std.testing.expectEqual(@as(c_int, 5), status);
        try helpers.expectEvalEquals(helpers.internalId(probe.replacement), "String(6 * 7)", "42");
        try std.testing.expectEqual(@as(c_int, 5), c_api.jsbay_async_cancel(request));
    }
}
