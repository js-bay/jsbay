const std = @import("std");
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const generation_scope = @import("../abi/generation_scope.zig");
const instance_map = @import("../runtime/instance_map.zig");
const helpers = @import("test_helpers.zig");

const FailedLoopHost = struct {
    fn schedule(_: ?*anyopaque, _: u64, _: *const fn (?*anyopaque) callconv(.c) void, _: ?*anyopaque) callconv(.c) bool {
        return false;
    }

    fn cancel(_: ?*anyopaque) callconv(.c) void {}
};

const GenerationScopeProbe = struct {
    called: bool = false,

    fn callback(user_data: ?*anyopaque) callconv(.c) void {
        const self: *GenerationScopeProbe = @ptrCast(@alignCast(user_data.?));
        self.called = true;
    }
};

test "with_access remains available after loop failure" {
    var eng: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    _ = c_api.jsbay_engine_attach_loop(eng, FailedLoopHost.schedule, FailedLoopHost.cancel, null);
    const src = "setTimeout(() => {}, 1); 1";
    const fname = "loop-fail.js";
    var val: u64 = 0;
    var exc: u64 = 0;
    _ = c_api.jsbay_engine_evaluate(eng, .{ .data = src.ptr, .len = src.len }, .{ .data = fname.ptr, .len = fname.len }, null, &val, &exc);
    if (val != 0) _ = c_api.jsbay_value_release(val);
    if (exc != 0) _ = c_api.jsbay_value_release(exc);
    try std.testing.expectEqual(@as(c_int, 8), c_api.jsbay_engine_loop_status(eng));

    var probe = GenerationScopeProbe{};
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_access(eng, GenerationScopeProbe.callback, &probe));
    try std.testing.expect(probe.called);
}
