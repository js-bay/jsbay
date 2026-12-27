const std = @import("std");
const c_api = @import("../c_api.zig");
const types = @import("../types.zig");
const helpers = @import("test_helpers.zig");

const EventCapture = struct {
    interrupted: usize = 0,

    fn handler(event: *const types.EngineEvent, raw: ?*anyopaque) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return));
        if (event.kind == .execution_interrupted) self.interrupted += 1;
    }
};

test "c_api: interrupt rejects a destroyed handle" {
    var first: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(null, &first));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_destroy(first));

    var second: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(null, &second));
    defer _ = c_api.jsbay_engine_destroy(second);
    try std.testing.expect(first != second);

    var capture = EventCapture{};
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_event_handler(second, EventCapture.handler, &capture));
    try std.testing.expectEqual(@as(c_int, 4), c_api.jsbay_engine_request_interrupt(first));
    try std.testing.expectEqual(@as(usize, 0), capture.interrupted);

    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_request_interrupt(second));
    try std.testing.expectEqual(@as(usize, 1), capture.interrupted);

    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_clear_interrupt(second));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_event_handler(second, null, null));
}
