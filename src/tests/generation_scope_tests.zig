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

test "c_api: with_turn and with_local_scope reject mismatched generation on warm fast path and nested AccessFrame" {
    const eng = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(eng);

    const ScopeProbe = struct {
        called: bool = false,
        fn run(_: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.called = true;
            return api_ok;
        }
    };

    // Warm the fast-turn directory entry for this live instance.
    var warm_probe = ScopeProbe{};
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_with_turn(eng, ScopeProbe.run, &warm_probe));
    try std.testing.expect(warm_probe.called);

    // Construct a handle with the same lower-32-bit internal id and a different non-zero generation.
    const decoded = engine_handle.decode(eng).?;
    const wrong_gen: u64 = if (decoded.generation == 1) 2 else decoded.generation - 1;
    const stale_handle = engine_handle.encode(decoded.id, wrong_gen);
    try std.testing.expect(stale_handle != 0 and stale_handle != eng);

    var turn_probe = ScopeProbe{};
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_with_turn(stale_handle, ScopeProbe.run, &turn_probe));
    try std.testing.expect(!turn_probe.called);

    var scope_probe = ScopeProbe{};
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_with_local_scope(stale_handle, ScopeProbe.run, &scope_probe));
    try std.testing.expect(!scope_probe.called);

    // Also verify rejection when called inside an active AccessFrame for the live instance.
    const NestedProbe = struct {
        stale: u64,
        turn_status: c_int = -1,
        scope_status: c_int = -1,
        turn_called: bool = false,
        scope_called: bool = false,

        fn run(ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            var tp = ScopeProbe{};
            self.turn_status = c_api.jsbay_engine_with_turn(self.stale, ScopeProbe.run, &tp);
            self.turn_called = tp.called;
            var sp = ScopeProbe{};
            self.scope_status = c_api.jsbay_engine_with_local_scope(self.stale, ScopeProbe.run, &sp);
            self.scope_called = sp.called;
        }
    };
    var nested = NestedProbe{ .stale = stale_handle };
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_with_access(eng, NestedProbe.run, &nested));
    try std.testing.expectEqual(api_instance_not_found, nested.turn_status);
    try std.testing.expectEqual(api_instance_not_found, nested.scope_status);
    try std.testing.expect(!nested.turn_called);
    try std.testing.expect(!nested.scope_called);
}

test "c_api: control-plane queries clear output parameters on failure" {
    var shut = c_api.ShutdownStatusC{ .phase = 99, .remaining_ms = 12345 };
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_shutdown_status(0, &shut));
    try std.testing.expectEqual(@as(c_int, 0), shut.phase);
    try std.testing.expectEqual(@as(u64, 0), shut.remaining_ms);

    var cls: c_api.AdmissionClassC = .background;
    try std.testing.expectEqual(api_instance_not_found, c_api.jsbay_engine_get_admission_class(0, &cls));
    try std.testing.expectEqual(c_api.AdmissionClassC.foreground, cls);

    var count: usize = 77;
    try std.testing.expectEqual(@as(c_int, 2), c_api.jsbay_engine_list(null, 4, &count));
    try std.testing.expectEqual(@as(usize, 0), count);
}

test "c_api: destroy inside warm fast-path with_local_scope defers cleanly without deadlocking" {
    const eng = try helpers.createHandle();

    const Warm = struct {
        fn run(_: u64, _: ?*anyopaque) callconv(.c) c_int {
            return api_ok;
        }
    };
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_with_turn(eng, Warm.run, null));

    const DestroyInScope = struct {
        engine: u64,
        destroy_status: c_int = -1,
        fn run(_: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.destroy_status = c_api.jsbay_engine_destroy(self.engine);
            return api_ok;
        }
    };
    var probe = DestroyInScope{ .engine = eng };
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_with_local_scope(eng, DestroyInScope.run, &probe));
    try std.testing.expectEqual(api_ok, probe.destroy_status);

    var destroyed = false;
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_is_destroyed(eng, &destroyed));
    try std.testing.expect(destroyed);
}

test "c_api: promise_settle accepts retained scalar values without leaking" {
    const eng = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(eng);

    var req_id: u64 = 0;
    var promise_val: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(api_ok, c_api.jsbay_promise_create(eng, &req_id, &promise_val, &exc));
    defer _ = c_api.jsbay_value_release(promise_val);
    try std.testing.expectEqual(@as(u64, 0), exc);

    const RetainScalar = struct {
        out_val: u64 = 0,
        fn run(scope: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            const i32_42: u64 = 0xFFF8_0000_0000_0000 | @as(u64, 42);
            return c_api.jsbay_local_retain(scope, i32_42, &self.out_val);
        }
    };
    var rs = RetainScalar{};
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_with_turn(eng, RetainScalar.run, &rs));
    defer _ = c_api.jsbay_value_release(rs.out_val);
    try std.testing.expect(rs.out_val != 0);

    try std.testing.expectEqual(api_ok, c_api.jsbay_promise_settle(req_id, api_ok, rs.out_val));
}

test "c_api: local_to_utf8_into overwrites cached pending buffer cleanly across distinct non-strings" {
    const eng = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(eng);

    const Probe = struct {
        fn run(scope: u64, _: ?*anyopaque) callconv(.c) c_int {
            var a: u64 = 0;
            var b: u64 = 0;
            var exc: u64 = 0;
            const s1 = "({ toString() { return 'first_value_long'; } })";
            const s2 = "({ toString() { return 'second_value_longer'; } })";
            const st1 = c_api.jsbay_local_evaluate(scope, .{ .data = s1.ptr, .len = s1.len }, .{ .data = "t1", .len = 2 }, null, &a, &exc);
            if (st1 != api_ok) return st1;
            const st2 = c_api.jsbay_local_evaluate(scope, .{ .data = s2.ptr, .len = s2.len }, .{ .data = "t2", .len = 2 }, null, &b, &exc);
            if (st2 != api_ok) return st2;

            var small: [2]u8 = undefined;
            var len1: usize = 0;
            var len2: usize = 0;
            // First non-string with too-small buffer caches pending_utf8_bytes.
            if (c_api.jsbay_local_to_utf8_into(scope, a, &small, small.len, &len1, &exc) != 2) return 1;
            // Second non-string with too-small buffer must free the first cached buffer before caching the second.
            if (c_api.jsbay_local_to_utf8_into(scope, b, &small, small.len, &len2, &exc) != 2) return 1;
            var full: [64]u8 = undefined;
            var out_len: usize = 0;
            const st3 = c_api.jsbay_local_to_utf8_into(scope, b, &full, full.len, &out_len, &exc);
            if (st3 != api_ok) return st3;
            if (!std.mem.eql(u8, full[0..out_len], "second_value_longer")) return 1;
            return api_ok;
        }
    };
    try std.testing.expectEqual(api_ok, c_api.jsbay_engine_with_turn(eng, Probe.run, null));
}
