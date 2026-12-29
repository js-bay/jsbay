//! Host shutdown races for the typical embedder pattern:
//! stop_loop → run_loop returns → inspector_stop → release values → destroy,
//! plus destroy-then-immediate-reuse / second-destroy waits, and post-destroy API inertia.
//!
//! These tests exercise the public C ABI on the owner thread (and one foreign stopper/
//! destroyer) so they match what embedded hosts actually call.

const std = @import("std");
const testing = std.testing;
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const helpers = @import("test_helpers.zig");
const wake_loop = @import("wake_loop");
const io = @import("../platform/io.zig");

const API_OK: c_int = 0;
const API_INSTANCE_NOT_FOUND: c_int = 4;
const API_STALE_VALUE: c_int = 5;

const Api = struct {
    fn eval(id: u64, source: []const u8) !void {
        var value: u64 = 0;
        var exception: u64 = 0;
        try testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(
            id,
            .{ .data = source.ptr, .len = source.len },
            .{ .data = "shutdown-race.js".ptr, .len = "shutdown-race.js".len },
            null,
            &value,
            &exception,
        ));
        defer {
            if (value != 0) _ = c_api.jsbay_value_release(value);
            if (exception != 0) _ = c_api.jsbay_value_release(exception);
        }
    }

    fn bind(id: u64, name: []const u8, callback: *const fn (u64, ?*anyopaque, u64, usize, ?[*]const u64, *u64, *u64) callconv(.c) c_int, userdata: ?*anyopaque) !void {
        var function: u64 = 0;
        var exception: u64 = 0;
        try testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(
            id,
            .{ .data = name.ptr, .len = name.len },
            callback,
            userdata,
            null,
            &function,
            &exception,
        ));
        defer _ = c_api.jsbay_value_release(function);
        try testing.expectEqual(@as(u64, 0), exception);
    }
};

const StopProbe = struct {
    id: u64,
    calls: std.atomic.Value(usize) = .init(0),

    fn stop(_: u64, userdata: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
        const self: *StopProbe = @ptrCast(@alignCast(userdata.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        out_exception.* = 0;
        _ = c_api.jsbay_engine_stop_loop(self.id);
        out_value.* = 0xFFFA000000000000;
        return 0;
    }
};

const DestroyFromHost = struct {
    id: u64,
    entered: std.atomic.Value(bool) = .init(false),
    returned: std.atomic.Value(bool) = .init(false),

    fn destroy(_: u64, userdata: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
        const self: *DestroyFromHost = @ptrCast(@alignCast(userdata.?));
        self.entered.store(true, .seq_cst);
        out_value.* = 0;
        out_exception.* = 0;
        _ = c_api.jsbay_engine_destroy(self.id);
        self.returned.store(true, .seq_cst);
        return 0;
    }
};

fn spinUntil(flag: *const std.atomic.Value(bool), timeout_ms: i64) bool {
    const start = io.monotonicMilliseconds();
    while (!flag.load(.seq_cst)) {
        if (io.monotonicMilliseconds() - start >= timeout_ms) return false;
        std.Thread.yield() catch {};
    }
    return true;
}

test "shutdown race: ordered stop → run returns → inspector_stop → release → destroy" {
    const id = try helpers.createHandle();

    var held: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(
        id,
        .{ .data = "({ keep: 1 })".ptr, .len = "({ keep: 1 })".len },
        .{ .data = "hold.js".ptr, .len = "hold.js".len },
        null,
        &held,
        &exception,
    ));
    try testing.expect(held != 0);
    try testing.expectEqual(@as(u64, 0), exception);

    const inspector_enabled = @import("build_options").inspector and @import("build_options").inspector_transport;
    if (comptime inspector_enabled) {
        var port: u16 = 0;
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_inspector_start(id, 0, &port));
        try testing.expect(port != 0);
    }

    var stop = StopProbe{ .id = id };
    try Api.bind(id, "__shutdownStop", StopProbe.stop, &stop);
    try Api.eval(id, "setTimeout(__shutdownStop, 1)");

    try testing.expectEqual(API_OK, c_api.jsbay_engine_run_loop(id));
    try testing.expectEqual(@as(usize, 1), stop.calls.load(.seq_cst));

    if (comptime inspector_enabled) {
        _ = c_api.jsbay_engine_inspector_stop(id);
    }

    try testing.expectEqual(API_OK, c_api.jsbay_value_release(held));
    held = 0;

    _ = c_api.jsbay_engine_destroy(id);

    // Post-destroy inertia: control plane and owner APIs must not touch a freed runtime.
    try testing.expect(c_api.jsbay_engine_stop_loop(id) != 0);
    try testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_run_loop(id));
    var dead_value: u64 = 0;
    var dead_exception: u64 = 0;
    try testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_evaluate(
        id,
        .{ .data = "1".ptr, .len = 1 },
        .{ .data = "dead.js".ptr, .len = "dead.js".len },
        null,
        &dead_value,
        &dead_exception,
    ));
    try testing.expectEqual(@as(u64, 0), dead_value);
    try testing.expect(engine.getContext(helpers.internalId(id)) == null);
}

test "shutdown race: foreign stop_loop ends run_loop then destroy is clean" {
    const id = try helpers.createHandle();

    const Ready = struct {
        ready: wake_loop.Waiter = .init,
        seen: std.atomic.Value(bool) = .init(false),

        fn ping(_: u64, userdata: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.seen.store(true, .seq_cst);
            self.ready.signal();
            out_exception.* = 0;
            out_value.* = 0xFFFA000000000000;
            return 0;
        }
    };
    var probe: Ready = .{};
    defer probe.ready.deinit();
    try Api.bind(id, "__shutdownReady", Ready.ping, &probe);
    try Api.eval(id, "setInterval(__shutdownReady, 1)");

    const ForeignStop = struct {
        fn run(instance: u64, state: *Ready) void {
            const gen = state.ready.generation();
            while (!state.seen.load(.seq_cst)) {
                if (!state.ready.waitUntilChange(gen, 5_000)) return;
            }
            _ = c_api.jsbay_engine_stop_loop(instance);
        }
    };
    const foreign = try std.Thread.spawn(.{}, ForeignStop.run, .{ id, &probe });
    defer foreign.join();

    try testing.expectEqual(API_OK, c_api.jsbay_engine_run_loop(id));
    try testing.expect(probe.seen.load(.seq_cst));

    _ = c_api.jsbay_engine_destroy(id);
    try testing.expect(engine.getContext(helpers.internalId(id)) == null);
    try testing.expect(c_api.jsbay_engine_stop_loop(id) != 0);
}

test "shutdown race: foreign C destroy while run_loop active waits until runtime is gone" {
    // destroy is thread-safe and must join: host-style "destroy then terminate" relies on
    // the caller observing a finished teardown before killing the owner thread.
    const id = try helpers.createHandle();

    const Entered = struct {
        entered: std.atomic.Value(bool) = .init(false),

        fn tick(_: u64, userdata: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.entered.store(true, .seq_cst);
            out_exception.* = 0;
            out_value.* = 0xFFFA000000000000;
            return 0;
        }
    };
    var entered: Entered = .{};
    try Api.bind(id, "__loopTick", Entered.tick, &entered);
    try Api.eval(id, "setInterval(__loopTick, 1)");

    var destroy_done = std.atomic.Value(bool).init(false);
    const Destroyer = struct {
        fn run(instance: u64, gate: *Entered, done: *std.atomic.Value(bool)) void {
            _ = spinUntil(&gate.entered, 5_000);
            _ = c_api.jsbay_engine_destroy(instance);
            done.store(true, .seq_cst);
        }
    };
    const destroyer = try std.Thread.spawn(.{}, Destroyer.run, .{ id, &entered, &destroy_done });

    const status = c_api.jsbay_engine_run_loop(id);

    if (!spinUntil(&destroy_done, 5_000)) {
        std.debug.print("foreign C destroy did not return after waking run_loop\n", .{});
        std.process.exit(1);
    }
    destroyer.join();

    try testing.expectEqual(API_OK, status);
    try testing.expect(entered.entered.load(.seq_cst));
    try testing.expect(engine.getContext(helpers.internalId(id)) == null);
    try testing.expect(c_api.jsbay_engine_stop_loop(id) != 0);
    // Idempotent after teardown finished.
    _ = c_api.jsbay_engine_destroy(id);
}

test "shutdown race: held value survives until release-or-destroy; release after destroy is stale" {
    const id = try helpers.createHandle();

    var held: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(
        id,
        .{ .data = "'pin'".ptr, .len = "'pin'".len },
        .{ .data = "pin.js".ptr, .len = "pin.js".len },
        null,
        &held,
        &exception,
    ));
    try testing.expect(held != 0);

    // Destroy while the host still holds the handle. dropInstance frees the backend value;
    // a late release must not UAF (STALE once the handle table is cleared, or INSTANCE_NOT_FOUND
    // if teardown admission closed before dropInstance finished).
    _ = c_api.jsbay_engine_destroy(id);
    try testing.expect(engine.getContext(helpers.internalId(id)) == null);

    const release_status = c_api.jsbay_value_release(held);
    try testing.expect(release_status == API_STALE_VALUE or release_status == API_INSTANCE_NOT_FOUND);
}

test "shutdown race: deferred callback destroy; foreign C destroy waits until gone" {
    // Control thread destroy must join deferred owner-callback teardown before terminate.
    const id = try helpers.createHandle();

    var dying: DestroyFromHost = .{ .id = id };
    try Api.bind(id, "__destroyNow", DestroyFromHost.destroy, &dying);
    try Api.eval(id, "setTimeout(__destroyNow, 0)");

    const SecondDestroy = struct {
        started: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), instance: u64, gate: *DestroyFromHost) void {
            if (!spinUntil(&gate.entered, 5_000)) return;
            self.started.store(true, .seq_cst);
            _ = c_api.jsbay_engine_destroy(instance);
            self.done.store(true, .seq_cst);
        }
    };
    var second: SecondDestroy = .{};
    const foreign = try std.Thread.spawn(.{}, SecondDestroy.run, .{ &second, id, &dying });

    try testing.expectEqual(API_OK, c_api.jsbay_engine_run_loop(id));
    try testing.expect(dying.entered.load(.seq_cst));
    try testing.expect(dying.returned.load(.seq_cst));

    if (!spinUntil(&second.done, 5_000)) {
        std.debug.print("second C destroy did not wait out deferred teardown\n", .{});
        std.process.exit(1);
    }
    foreign.join();

    try testing.expect(second.started.load(.seq_cst));
    try testing.expect(engine.getContext(helpers.internalId(id)) == null);
    // Recreate must succeed after teardown finished.
    const id_again = try helpers.createHandle();
    _ = c_api.jsbay_engine_destroy(id_again);
}

test "shutdown race: admitted C detach finishes host cancellation after admission closes" {
    const hooks = @import("../c_api_loop.zig").test_only;
    const Probe = struct {
        handle: u64,
        admitted: std.atomic.Value(bool) = .init(false),
        closed: std.atomic.Value(bool) = .init(false),
        returned: std.atomic.Value(bool) = .init(false),
        cancelled: std.atomic.Value(bool) = .init(false),
        destroy_status: c_int = -1,

        fn schedule(_: ?*anyopaque, _: u64, _: *const fn (?*anyopaque) callconv(.c) void, _: ?*anyopaque) callconv(.c) bool {
            return true;
        }

        fn cancel(raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.cancelled.store(true, .release);
        }

        fn pause(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.admitted.store(true, .release);
            if (!spinUntil(&self.closed, 5_000)) @panic("destroy did not close admission");
        }

        fn close(_: i32, raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.closed.store(true, .release);
            if (!spinUntil(&self.returned, 5_000)) @panic("detach did not return");
        }

        fn destroy(self: *@This()) void {
            if (!spinUntil(&self.admitted, 5_000)) @panic("detach did not acquire its lease");
            self.destroy_status = c_api.jsbay_engine_destroy(self.handle);
        }
    };
    var probe = Probe{ .handle = try helpers.createHandle() };
    errdefer _ = c_api.jsbay_engine_destroy(probe.handle);
    try testing.expectEqual(API_OK, c_api.jsbay_engine_attach_loop(probe.handle, Probe.schedule, Probe.cancel, &probe));
    hooks.context = &probe;
    hooks.after_detach_admission = Probe.pause;
    defer {
        hooks.after_detach_admission = null;
        hooks.context = null;
    }
    c_api.test_only.setDestroyAdmissionHook(Probe.close, &probe);
    defer c_api.test_only.setDestroyAdmissionHook(null, null);
    const destroyer = try std.Thread.spawn(.{}, Probe.destroy, .{&probe});
    const status = c_api.jsbay_engine_detach_loop(probe.handle);
    const cancelled_on_return = probe.cancelled.load(.acquire);
    probe.returned.store(true, .release);
    destroyer.join();
    try testing.expectEqual(API_OK, probe.destroy_status);
    try testing.expectEqual(API_OK, status);
    try testing.expect(cancelled_on_return);
}

test "shutdown race: destroy cancels a native wait registered after the first signal" {
    const Probe = struct {
        started: ?c_api.native_sync.Started = null,

        fn register(id: i32, _: ?u64, context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.started = c_api.native_sync.start(id);
        }
    };
    const handle = try helpers.createHandle();
    var probe: Probe = .{};
    engine.setBeforeTeardownClaimHookForTesting(Probe.register, &probe);
    defer engine.setBeforeTeardownClaimHookForTesting(null, null);
    try testing.expectEqual(API_OK, c_api.jsbay_engine_destroy(handle));
    const started = probe.started orelse return error.MissingNativeWait;
    defer c_api.native_sync.finish(started.id, started.request);
    try testing.expectEqual(c_api.native_sync.Outcome.cancelled, started.request.outcome.?);
}

test "shutdown race: destroy on a never-created id is a finite no-op" {
    const missing: u64 = 0xdead_beef;
    try testing.expectEqual(@as(c_int, 4), c_api.jsbay_engine_destroy(missing));
    try testing.expectEqual(@as(c_int, 4), c_api.jsbay_engine_destroy(missing));
    try testing.expect(c_api.jsbay_engine_stop_loop(missing) != 0);
}

test "shutdown race: destroy from timer callback leaves stop/run inert before host terminate" {
    const id = try helpers.createHandle();

    var dying: DestroyFromHost = .{ .id = id };
    try Api.bind(id, "__die", DestroyFromHost.destroy, &dying);
    try Api.eval(id, "setTimeout(__die, 0)");

    try testing.expectEqual(API_OK, c_api.jsbay_engine_run_loop(id));
    try testing.expect(dying.returned.load(.seq_cst));
    try testing.expect(engine.getContext(helpers.internalId(id)) == null);

    // Host may Worker.terminate() immediately after observing destroy return from the
    // owner thread's run_loop. Control plane must already be inert.
    try testing.expect(c_api.jsbay_engine_stop_loop(id) != 0);
    try testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_run_loop(id));
    try testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_loop_status(id));
}
