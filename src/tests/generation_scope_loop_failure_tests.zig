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

test "value_release and key_release succeed inside and outside with_access after loop failure" {
    var eng: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    var val_in_access: u64 = 0;
    var val_standalone: u64 = 0;
    var exc: u64 = 0;
    const obj_src = "({ a: 1 })";
    const fname = "loop-fail-release.js";
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(eng, .{ .data = obj_src.ptr, .len = obj_src.len }, .{ .data = fname.ptr, .len = fname.len }, null, &val_in_access, &exc));
    try std.testing.expect(val_in_access != 0);
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(eng, .{ .data = obj_src.ptr, .len = obj_src.len }, .{ .data = fname.ptr, .len = fname.len }, null, &val_standalone, &exc));
    try std.testing.expect(val_standalone != 0);

    var key_in_access: u64 = 0;
    var key_standalone: u64 = 0;
    const kname = "prop";
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_key_create(eng, .{ .data = kname.ptr, .len = kname.len }, &key_in_access));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_key_create(eng, .{ .data = kname.ptr, .len = kname.len }, &key_standalone));

    _ = c_api.jsbay_engine_attach_loop(eng, FailedLoopHost.schedule, FailedLoopHost.cancel, null);
    const timer_src = "setTimeout(() => {}, 1); 1";
    var tval: u64 = 0;
    _ = c_api.jsbay_engine_evaluate(eng, .{ .data = timer_src.ptr, .len = timer_src.len }, .{ .data = fname.ptr, .len = fname.len }, null, &tval, &exc);
    if (tval != 0) _ = c_api.jsbay_value_release(tval);
    if (exc != 0) _ = c_api.jsbay_value_release(exc);
    try std.testing.expectEqual(@as(c_int, 8), c_api.jsbay_engine_loop_status(eng));

    const TurnProbe = struct {
        called: bool = false,
        fn run(_: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.called = true;
            return 0;
        }
    };
    var turn_probe = TurnProbe{};
    try std.testing.expectEqual(@as(c_int, 8), c_api.jsbay_engine_with_turn(eng, TurnProbe.run, &turn_probe));
    try std.testing.expect(!turn_probe.called);

    const ReleaseProbe = struct {
        val: u64,
        key: u64,
        val_status: c_int = -1,
        val_second_status: c_int = -1,
        key_status: c_int = -1,
        key_second_status: c_int = -1,

        fn run(ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.val_status = c_api.jsbay_value_release(self.val);
            self.val_second_status = c_api.jsbay_value_release(self.val);
            self.key_status = c_api.jsbay_key_release(self.key);
            self.key_second_status = c_api.jsbay_key_release(self.key);
        }
    };
    var rel_probe = ReleaseProbe{ .val = val_in_access, .key = key_in_access };
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_access(eng, ReleaseProbe.run, &rel_probe));
    try std.testing.expectEqual(@as(c_int, 0), rel_probe.val_status);
    try std.testing.expectEqual(@as(c_int, 5), rel_probe.val_second_status);
    try std.testing.expectEqual(@as(c_int, 0), rel_probe.key_status);
    try std.testing.expectEqual(@as(c_int, 5), rel_probe.key_second_status);

    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_release(val_standalone));
    try std.testing.expectEqual(@as(c_int, 5), c_api.jsbay_value_release(val_standalone));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_key_release(key_standalone));
    try std.testing.expectEqual(@as(c_int, 5), c_api.jsbay_key_release(key_standalone));
}
