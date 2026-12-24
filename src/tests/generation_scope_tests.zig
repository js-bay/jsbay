const std = @import("std");
const c_api = @import("../c_api.zig");
const helpers = @import("test_helpers.zig");
const api_value = @import("../abi/api_value.zig");
const instance_map = @import("../runtime/instance_map.zig");
const value_operation = @import("../abi/value_operation.zig");
const engine_handle = @import("../abi/engine_handle.zig");

const api_ok: c_int = 0;
const api_instance_not_found: c_int = 4;

const AccessProbe = struct {
    called: bool = false,

    fn callback(user_data: ?*anyopaque) callconv(.c) void {
        const self: *AccessProbe = @ptrCast(@alignCast(user_data.?));
        self.called = true;
    }
};

test "c_api: with_access and destroy refuse a destroyed handle" {
    const first = try helpers.createHandle();
    var live_probe = AccessProbe{};
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_with_access(first, AccessProbe.callback, &live_probe));
    try std.testing.expect(live_probe.called);

    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_destroy(first));
    const second = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(second);
    try std.testing.expect(first != second);

    var stale_probe = AccessProbe{};
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_with_access(first, AccessProbe.callback, &stale_probe));
    try std.testing.expect(!stale_probe.called);
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_destroy(first));
    var after_stale_destroy: c_api.InstanceSnapshotC = undefined;
    after_stale_destroy.struct_size = @sizeOf(c_api.InstanceSnapshotC);
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_snapshot(second, &after_stale_destroy));
    try std.testing.expectEqual(second, after_stale_destroy.engine);
}

test "c_api: stale handle with_access rejects when another thread creates a new engine" {
    const CreateReplacement = struct {
        eng: u64 = 0,
        fn run(self: *@This()) void {
            _ = c_api.jsbay_engine_create(null, &self.eng);
        }
    };
    const first = try helpers.createHandle();
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_destroy(first));

    var replacement = CreateReplacement{};
    const thread = try std.Thread.spawn(.{}, CreateReplacement.run, .{&replacement});
    thread.join();
    try std.testing.expect(replacement.eng != 0);
    defer _ = c_api.jsbay_engine_destroy(replacement.eng);

    var probe = AccessProbe{};
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_with_access(first, AccessProbe.callback, &probe));
    try std.testing.expect(!probe.called);
}

test "c_api: with_access reports teardown when owner admission races teardown" {
    const TeardownAtOwnerCheck = struct {
        id: i32,
        generation: u64,
        called: bool = false,
        marked: bool = false,

        fn run(user_data: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            self.called = true;
            self.marked = instance_map.markTeardownPendingForGeneration(self.id, self.generation);
            if (self.marked) api_value.dropInstance(self.id);
        }
    };
    const eng = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(eng);
    const decoded = engine_handle.decode(eng).?;

    var race = TeardownAtOwnerCheck{ .id = decoded.id, .generation = decoded.generation };
    value_operation.setBeforeOwnerCheckHookForTesting(TeardownAtOwnerCheck.run, &race);
    defer value_operation.setBeforeOwnerCheckHookForTesting(null, null);
    var probe = AccessProbe{};
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_with_access(eng, AccessProbe.callback, &probe));
    try std.testing.expect(race.called);
    try std.testing.expect(race.marked);
    try std.testing.expect(!probe.called);
}

test "c_api: stale mono handle is rejected before backend entry" {
    const ReplaceAtOwnerCheck = struct {
        eng: u64,
        replacement: u64 = 0,
        called: bool = false,

        fn run(user_data: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            self.called = true;
            _ = c_api.jsbay_engine_destroy(self.eng);
            _ = c_api.jsbay_engine_create(null, &self.replacement);
        }
    };
    const BackendEntryProbe = struct {
        called: bool = false,
        fn run(user_data: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            self.called = true;
        }
    };
    const eng = try helpers.createHandle();
    var race = ReplaceAtOwnerCheck{ .eng = eng };
    defer if (race.replacement != 0) {
        _ = c_api.jsbay_engine_destroy(race.replacement);
    } else {
        _ = c_api.jsbay_engine_destroy(eng);
    };
    var backend_probe = BackendEntryProbe{};
    value_operation.setBeforeOwnerCheckHookForTesting(ReplaceAtOwnerCheck.run, &race);
    defer value_operation.setBeforeOwnerCheckHookForTesting(null, null);
    value_operation.setBeforeBackendEnterHookForTesting(BackendEntryProbe.run, &backend_probe);
    defer value_operation.setBeforeBackendEnterHookForTesting(null, null);

    var probe = AccessProbe{};
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_with_access(eng, AccessProbe.callback, &probe));
    try std.testing.expect(race.called);
    try std.testing.expect(race.replacement != 0);
    try std.testing.expect(!backend_probe.called);
    try std.testing.expect(!probe.called);
}
