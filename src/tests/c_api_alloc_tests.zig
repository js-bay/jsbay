//! Tests for C API capabilities queries and OOM / thread-reuse error paths.
const std = @import("std");
const testing = std.testing;

const c_api = @import("../c_api.zig");
const backend = @import("../backend.zig");
const helpers = @import("test_helpers.zig");
const instance_map = @import("../runtime/instance_map.zig");
const engine_thread_mod = @import("../runtime/engine_thread.zig");
const build_options = @import("build_options");

fn noopTurn(_: u64, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}

test "c_api: turn API reports out of memory when engine thread state allocation fails" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    engine_thread_mod.failNextStateAllocationForTesting();
    try testing.expectEqual(@as(c_int, 6), c_api.jsbay_engine_with_turn(id, noopTurn, null));
}

test "c_api: evaluate reports out of memory when engine thread state allocation fails" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    engine_thread_mod.failNextStateAllocationForTesting();
    var value: u64 = 99;
    var exception: u64 = 99;
    try testing.expectEqual(@as(c_int, 6), c_api.jsbay_engine_evaluate(id, .{ .data = "42", .len = 2 }, .{ .data = "allocation.js", .len = 13 }, null, &value, &exception));
    try testing.expectEqual(@as(u64, 0), value);
    try testing.expectEqual(@as(u64, 0), exception);
}

const EscargotCreateDestroyProbe = struct {
    instance_id: i32,
    success: std.atomic.Value(bool) = .init(true),

    fn run(self: *@This()) void {
        for (0..24) |_| {
            if (!c_api.jsbay_engine_create(self.instance_id, null, null)) {
                self.success.store(false, .seq_cst);
                return;
            }
            c_api.jsbay_engine_destroy(self.instance_id);
        }
    }
};

test "c_api: Escargot reuses thread state across repeated engine lifetimes" {
    if (comptime backend.active_backend != .escargot) return error.SkipZigTest;

    var probe = EscargotCreateDestroyProbe{ .instance_id = helpers.nextInstanceId() };
    const worker = try std.Thread.spawn(.{}, EscargotCreateDestroyProbe.run, .{&probe});
    worker.join();
    try testing.expect(probe.success.load(.seq_cst));
}
