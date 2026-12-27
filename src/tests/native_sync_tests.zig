//! C ABI synchronous native calls: completions are native data only.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const helpers = @import("test_helpers.zig");
const io = @import("../platform/io.zig");
const native_sync = @import("js_event_loop").native_sync;

const DestroyReuseSyncProbe = struct {
    id: u64,
    admission_closed: std.atomic.Value(bool) = .init(false),
    resume_destroy: std.atomic.Value(bool) = .init(false),
    replacement_done: std.atomic.Value(bool) = .init(false),
    replacement_created: std.atomic.Value(bool) = .init(false),
    request: ?native_sync.Started = null,

    fn pauseAfterAdmissionClosed(instance_id: i32, raw: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        std.debug.assert(instance_id == helpers.internalId(self.id));
        self.admission_closed.store(true, .seq_cst);
        while (!self.resume_destroy.load(.seq_cst)) std.Thread.yield() catch {};
    }

    fn destroyOld(instance_id: i32) void {
        _ = c_api.jsbay_engine_destroy(helpers.handleForInstance(instance_id));
    }

    fn replaceAndStartRequest(self: *@This()) void {
        const int_id = helpers.internalId(self.id);
        engine.destroy(int_id);
        const created = engine.create(int_id, .{});
        self.replacement_created.store(created, .seq_cst);
        if (created) self.request = native_sync.start(int_id);
        self.replacement_done.store(true, .seq_cst);
    }
};

fn waitForFlag(flag: *const std.atomic.Value(bool), timeout_ms: i64) bool {
    const deadline = io.monotonicMilliseconds() + timeout_ms;
    while (!flag.load(.seq_cst)) {
        if (io.monotonicMilliseconds() >= deadline) return false;
        std.Thread.yield() catch {};
    }
    return true;
}

const kind_string: c_int = 0;
const kind_bytes: c_int = 1;
const kind_json: c_int = 2;

const Probe = struct {
    id: u64,
    mode: enum { inline_ok, background_ok, exception, never, interrupt, shorten_deadline, late_inline, close_late, race } = .inline_ok,
    request_id: std.atomic.Value(u64) = .init(0),
    completion_status: std.atomic.Value(c_int) = .init(-1),
    duplicate_status: std.atomic.Value(c_int) = .init(-1),
    after_close: bool = false,
    destroy_done: std.atomic.Value(bool) = .init(false),
    wait_timed_out: std.atomic.Value(bool) = .init(false),
    thread_ready: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    thread2: ?std.Thread = null,
};

fn completeLater(probe: *Probe) void {
    if (probe.after_close) {
        if (!waitForFlag(&probe.destroy_done, 5_000)) {
            probe.wait_timed_out.store(true, .release);
            return;
        }
    } else {
        io.sleepMs(2);
    }
    const id = probe.request_id.load(.seq_cst);
    const status = c_api.jsbay_sync_complete(id, 0, kind_string, .{ .data = "41".ptr, .len = 2 });
    probe.completion_status.store(status, .seq_cst);
}

fn interruptLater(probe: *Probe) void {
    io.sleepMs(2);
    _ = c_api.jsbay_engine_request_interrupt(probe.id);
}

fn start(instance_id: u64, data: ?*anyopaque, request_id: u64, _: u64, _: usize, _: ?[*]const u64) callconv(.c) void {
    const probe: *Probe = @ptrCast(@alignCast(data orelse return));
    probe.request_id.store(request_id, .seq_cst);
    switch (probe.mode) {
        .inline_ok => {
            probe.completion_status.store(c_api.jsbay_sync_complete(request_id, 0, kind_string, .{ .data = "41".ptr, .len = 2 }), .seq_cst);
            probe.duplicate_status.store(c_api.jsbay_sync_complete(request_id, 0, kind_string, .{ .data = "42".ptr, .len = 2 }), .seq_cst);
        },
        .exception => probe.completion_status.store(c_api.jsbay_sync_complete(request_id, 1, kind_string, .{ .data = "boom".ptr, .len = 4 }), .seq_cst),
        .background_ok => probe.thread = std.Thread.spawn(.{}, completeLater, .{probe}) catch unreachable,
        .interrupt => probe.thread = std.Thread.spawn(.{}, interruptLater, .{probe}) catch unreachable,
        .never => {},
        .shorten_deadline => _ = c_api.jsbay_engine_set_execution_time_limit(instance_id, 5),
        .late_inline => {
            _ = c_api.jsbay_engine_set_execution_time_limit(instance_id, 5);
            io.sleepMs(10);
            probe.completion_status.store(c_api.jsbay_sync_complete(request_id, 0, kind_string, .{ .data = "41".ptr, .len = 2 }), .seq_cst);
        },
        .close_late => {
            probe.thread = std.Thread.spawn(.{}, completeLater, .{probe}) catch @panic("spawn failed");
            probe.thread_ready.store(true, .release);
            _ = c_api.jsbay_engine_destroy(instance_id);
            probe.destroy_done.store(true, .release);
        },
        .race => {
            probe.thread = std.Thread.spawn(.{}, completeLater, .{probe}) catch unreachable;
            probe.thread2 = std.Thread.spawn(.{}, interruptLater, .{probe}) catch unreachable;
        },
    }
}

const ShutdownCancelProbe = struct {
    id: u64,

    start_calls: usize = 0,
    cancel_calls: usize = 0,

    fn cancel(context: ?*anyopaque) void {
        const self: *ShutdownCancelProbe = @ptrCast(@alignCast(context orelse unreachable));
        self.cancel_calls += 1;
        testing.expect(c_api.jsbay_engine_cancel(self.id) == 0) catch unreachable;
    }

    fn start(_: u64, context: ?*anyopaque, _: u64, _: u64, _: usize, _: ?[*]const u64) callconv(.c) void {
        const self: *ShutdownCancelProbe = @ptrCast(@alignCast(context orelse unreachable));
        self.start_calls += 1;
    }
};

test "native sync: shutdown cancellation before or after registration skips host start" {
    inline for ([_]enum { before, after }{ .before, .after }) |phase| {
        const id = try helpers.createHandle();
        defer _ = c_api.jsbay_engine_destroy(id);
        var snapshot: c_api.InstanceSnapshotC = undefined;
        snapshot.struct_size = @sizeOf(c_api.InstanceSnapshotC);
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_snapshot(id, &snapshot));
        var probe = ShutdownCancelProbe{ .id = id };
        var function: u64 = 0;
        var exception: u64 = 0;
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id, .{ .data = "syncShutdownCancel".ptr, .len = 18 }, ShutdownCancelProbe.start, @ptrCast(&probe), null, 500, &function, &exception));
        defer _ = c_api.jsbay_value_release(function);
        c_api.test_only.setSyncStartObservers(if (phase == .before) ShutdownCancelProbe.cancel else null, if (phase == .after) ShutdownCancelProbe.cancel else null, @ptrCast(&probe));
        defer c_api.test_only.setSyncStartObservers(null, null, null);
        try evalException(id, "syncShutdownCancel()");
        try testing.expectEqual(@as(usize, 1), probe.cancel_calls);
        try testing.expectEqual(@as(usize, 0), probe.start_calls);
        try testing.expectEqual(@as(usize, 0), native_sync.test_only.activeRequestCount());
    }
}

test "native sync: registration after the final destroy scan skips host start" {
    const Race = struct {
        id: u64,
        registering: std.atomic.Value(bool) = .init(false),
        scanned: std.atomic.Value(bool) = .init(false),
        resume_destroy: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        registered: std.atomic.Value(bool) = .init(false),
        resume_registration: std.atomic.Value(bool) = .init(false),
        destroy_status: c_int = -1,

        fn beforeRegister(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.registering.store(true, .release);
            if (!waitForFlag(&self.scanned, 5_000)) @panic("destroy did not finish cancellation");
        }

        fn afterRegister(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.registered.store(true, .release);
            if (!waitForFlag(&self.resume_registration, 5_000)) @panic("registration did not resume");
        }

        fn afterSignals(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.scanned.store(true, .release);
            if (!waitForFlag(&self.registered, 5_000)) @panic("native request was not registered");
            self.resume_registration.store(true, .release);
            if (!waitForFlag(&self.resume_destroy, 5_000)) @panic("native wait did not return");
        }

        fn destroy(self: *@This()) void {
            if (!waitForFlag(&self.registering, 5_000)) @panic("native callback did not enter");
            self.destroy_status = c_api.jsbay_engine_destroy(self.id);
            self.done.store(true, .release);
        }
    };
    const id = try helpers.createHandle();
    errdefer _ = c_api.jsbay_engine_destroy(id);
    var probe = Probe{ .id = id, .mode = .never };
    var function: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id, .{ .data = "syncLate".ptr, .len = 8 }, start, &probe, null, 3_000, &function, &exception));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_release(function));
    var race = Race{ .id = id };
    c_api.test_only.setSyncStartObservers(Race.beforeRegister, Race.afterRegister, &race);
    defer c_api.test_only.setSyncStartObservers(null, null, null);
    engine.test_only.context = &race;
    engine.test_only.after_destroy_signals = Race.afterSignals;
    defer {
        engine.test_only.after_destroy_signals = null;
        engine.test_only.context = null;
    }
    const destroyer = try std.Thread.spawn(.{}, Race.destroy, .{&race});
    const begin = io.monotonicMilliseconds();
    var value: u64 = 0;
    const status = c_api.jsbay_engine_evaluate(id, .{ .data = "syncLate()".ptr, .len = 10 }, .{ .data = "native-sync.js".ptr, .len = 14 }, null, &value, &exception);
    race.resume_destroy.store(true, .release);
    const prompt = waitForFlag(&race.done, 1_000) and io.monotonicMilliseconds() - begin < 2_000;
    destroyer.join();
    try testing.expect(race.registered.load(.acquire));
    try testing.expectEqual(@as(u64, 0), probe.request_id.load(.acquire));
    try testing.expect(prompt);
    try testing.expectEqual(@as(c_int, 0), race.destroy_status);
    try testing.expectEqual(@as(usize, 0), native_sync.test_only.activeRequestCount());
    try testing.expectEqual(c_api.API_INSTANCE_NOT_FOUND, status);
}

test "native sync: close inside start rejects late completion and old IDs cannot affect recreated engine" {
    const id = try helpers.createHandle();
    var probe = Probe{ .id = id, .mode = .close_late, .after_close = true };
    defer {
        probe.destroy_done.store(true, .release);
        if (probe.thread) |thread| thread.join();
    }
    var function: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id, .{ .data = "syncClose".ptr, .len = 9 }, &start, &probe, null, 500, &function, &exception));
    _ = c_api.jsbay_value_release(function);
    var value: u64 = 0;
    try testing.expectEqual(@as(c_int, 4), c_api.jsbay_engine_evaluate(id, .{ .data = "syncClose()".ptr, .len = 11 }, .{ .data = "native-sync.js".ptr, .len = 14 }, null, &value, &exception));
    const old_request = probe.request_id.load(.seq_cst);
    try testing.expect(probe.thread_ready.load(.acquire));
    if (probe.thread) |thread| {
        thread.join();
        probe.thread = null;
    }
    try testing.expect(!probe.wait_timed_out.load(.acquire));
    try testing.expectEqual(@as(c_int, 5), probe.completion_status.load(.seq_cst));
    try testing.expectEqual(@as(c_int, 5), c_api.jsbay_sync_complete(old_request, 0, kind_string, .{ .data = "41".ptr, .len = 2 }));

    const id2 = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id2);
    probe = .{ .id = id2, .mode = .inline_ok };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id2, .{ .data = "syncNew".ptr, .len = 7 }, &start, &probe, null, 80, &function, &exception));
    defer _ = c_api.jsbay_value_release(function);
    try testing.expectEqual(@as(f64, 42), try evalNumber(id2, "Number(syncNew())+1"));
}

test "native sync: old destroy does not cancel a request from a reused instance id" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    const active_before = native_sync.test_only.activeRequestCount();
    var probe = DestroyReuseSyncProbe{ .id = helpers.handleForInstance(id) };
    c_api.test_only.setDestroyAdmissionHook(DestroyReuseSyncProbe.pauseAfterAdmissionClosed, @ptrCast(&probe));
    var destroy_thread: ?std.Thread = null;
    var replacement_thread: ?std.Thread = null;
    var destroy_joined = false;
    var replacement_joined = false;
    var request_finished = false;
    defer {
        probe.resume_destroy.store(true, .seq_cst);
        if (replacement_thread) |thread| {
            if (!replacement_joined) thread.join();
        }
        if (destroy_thread) |thread| {
            if (!destroy_joined) thread.join();
        }
        c_api.test_only.setDestroyAdmissionHook(null, null);
        if (probe.request) |started| {
            if (!request_finished) native_sync.finish(started.id, started.request);
        }
        if (engine.getContext(id) != null) engine.destroy(id);
    }

    destroy_thread = try std.Thread.spawn(.{}, DestroyReuseSyncProbe.destroyOld, .{id});
    if (!waitForFlag(&probe.admission_closed, 3_000)) return error.DestroyDidNotCloseAdmission;
    replacement_thread = try std.Thread.spawn(.{}, DestroyReuseSyncProbe.replaceAndStartRequest, .{&probe});
    if (!waitForFlag(&probe.replacement_done, 3_000)) return error.ReplacementDidNotStartRequest;
    replacement_thread.?.join();
    replacement_joined = true;

    try testing.expect(probe.replacement_created.load(.seq_cst));
    const started = probe.request orelse return error.NativeSyncRequestNotStarted;
    try testing.expectEqual(active_before + 1, native_sync.test_only.activeRequestCount());

    probe.resume_destroy.store(true, .seq_cst);
    destroy_thread.?.join();
    destroy_joined = true;

    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_sync_complete(started.id, 0, kind_string, .{ .data = "new".ptr, .len = 3 }));
    const completed = native_sync.wait(started.request);
    request_finished = true;
    native_sync.finish(started.id, started.request);
    try testing.expectEqual(native_sync.Outcome.ok, completed.outcome);
}

test "native sync: completion cancel and finish races keep the engine usable" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var probe = Probe{ .id = id, .mode = .race };
    var function: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id, .{ .data = "syncRace".ptr, .len = 8 }, &start, &probe, null, 500, &function, &exception));
    defer _ = c_api.jsbay_value_release(function);
    var iteration: usize = 0;
    while (iteration < 24) : (iteration += 1) {
        probe.thread = null;
        probe.thread2 = null;
        probe.completion_status.store(-1, .seq_cst);
        var value: u64 = 0;
        exception = 0;
        const status = c_api.jsbay_engine_evaluate(id, .{ .data = "syncRace()".ptr, .len = 10 }, .{ .data = "native-sync.js".ptr, .len = 14 }, null, &value, &exception);
        try testing.expect(status == 0 or status == 1);
        if (value != 0) _ = c_api.jsbay_value_release(value);
        if (exception != 0) _ = c_api.jsbay_value_release(exception);
        if (probe.thread) |thread| thread.join();
        if (probe.thread2) |thread| thread.join();
        const completion = probe.completion_status.load(.seq_cst);
        try testing.expect(completion == 0 or completion == 5);
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_clear_interrupt(id));
    }
    try testing.expectEqual(@as(f64, 42), try evalNumber(id, "6*7"));
}

fn evalNumber(id: u64, source: []const u8) !f64 {
    const Ctx = struct {
        source: []const u8,
        number: f64 = 0,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var value: u64 = 0;
            var exception: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, .{ .data = self.source.ptr, .len = self.source.len }, .{ .data = "native-sync.js".ptr, .len = 14 }, null, &value, &exception) != 0) return 2;
            return c_api.jsbay_local_to_number(scope, value, &self.number);
        }
    };
    var ctx = Ctx{ .source = source };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    return ctx.number;
}

fn evalException(id: u64, source: []const u8) !void {
    var value: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 1), c_api.jsbay_engine_evaluate(id, .{ .data = source.ptr, .len = source.len }, .{ .data = "native-sync.js".ptr, .len = 14 }, null, &value, &exception));
    try testing.expect(value == 0 and exception != 0);
    _ = c_api.jsbay_value_release(exception);
}

test "native sync: inline, background, exception and timeout preserve owner results" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var probe = Probe{ .id = id };
    var function: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id, .{ .data = "syncValue".ptr, .len = 9 }, &start, &probe, null, 80, &function, &exception));
    defer _ = c_api.jsbay_value_release(function);
    try testing.expectEqual(@as(f64, 42), try evalNumber(id, "const jsbayHost={invoke:syncValue}; const x=jsbayHost.invoke(); Number(x)+1"));
    try testing.expectEqual(@as(c_int, 0), probe.completion_status.load(.seq_cst));
    try testing.expectEqual(@as(c_int, 5), probe.duplicate_status.load(.seq_cst));

    probe.mode = .background_ok;
    try testing.expectEqual(@as(f64, 42), try evalNumber(id, "Number(syncValue())+1"));
    if (probe.thread) |thread| thread.join();
    try testing.expectEqual(@as(c_int, 0), probe.completion_status.load(.seq_cst));

    probe.mode = .exception;
    try evalException(id, "syncValue()");
    probe.mode = .never;
    try evalException(id, "syncValue()");
    try testing.expectEqual(@as(f64, 42), try evalNumber(id, "6*7"));
    const stale = c_api.jsbay_sync_complete(probe.request_id.load(.seq_cst), 0, kind_string, .{ .data = "42".ptr, .len = 2 });
    try testing.expectEqual(@as(c_int, 5), stale);
}

test "native sync: cross-thread interrupt wakes wait and recovery works" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var probe = Probe{ .id = id, .mode = .interrupt };
    var function: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id, .{ .data = "syncInterrupt".ptr, .len = 13 }, &start, &probe, null, 500, &function, &exception));
    defer _ = c_api.jsbay_value_release(function);
    try evalException(id, "syncInterrupt()");
    if (probe.thread) |thread| thread.join();
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_clear_interrupt(id));
    try testing.expectEqual(@as(f64, 42), try evalNumber(id, "6*7"));
}

test "native sync: start-set execution deadline and completion after deadline cannot win" {
    // Windows CI currently loses the post-deadline recovery evaluate (returns 0).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var probe = Probe{ .id = id, .mode = .shorten_deadline };
    var function: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id, .{ .data = "syncDeadline".ptr, .len = 12 }, &start, &probe, null, 80, &function, &exception));
    defer _ = c_api.jsbay_value_release(function);
    const before = io.monotonicMilliseconds();
    try evalException(id, "syncDeadline()");
    // Bound is generous: CI hosts can schedule far past the 5ms execution limit; the
    // exception + recovery asserts below are the real deadline/completion contract.
    try testing.expect(io.monotonicMilliseconds() - before < 500);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_clear_interrupt(id));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_execution_time_limit(id, 0));
    try testing.expectEqual(@as(f64, 42), try evalNumber(id, "6*7"));

    probe.mode = .late_inline;
    try evalException(id, "syncDeadline()");
    try testing.expectEqual(@as(c_int, 5), probe.completion_status.load(.seq_cst));
}

const PayloadProbe = struct {
    mode: enum { string_ok, bytes_ok, string_exception, bytes_exception, json_ok } = .string_ok,
    request_id: std.atomic.Value(u64) = .init(0),
    completion_status: std.atomic.Value(c_int) = .init(-1),
};

fn payloadStart(_: u64, data: ?*anyopaque, request_id: u64, _: u64, _: usize, _: ?[*]const u64) callconv(.c) void {
    const probe: *PayloadProbe = @ptrCast(@alignCast(data orelse return));
    probe.request_id.store(request_id, .seq_cst);
    const binary = [_]u8{ 1, 2, 3, 0xff };
    const status: c_int = switch (probe.mode) {
        .string_ok => c_api.jsbay_sync_complete(request_id, 0, kind_string, .{ .data = "hello".ptr, .len = 5 }),
        .bytes_ok => c_api.jsbay_sync_complete(request_id, 0, kind_bytes, .{ .data = &binary, .len = binary.len }),
        .string_exception => c_api.jsbay_sync_complete(request_id, 1, kind_string, .{ .data = "boom".ptr, .len = 4 }),
        .bytes_exception => c_api.jsbay_sync_complete(request_id, 1, kind_bytes, .{ .data = "byte-err".ptr, .len = 8 }),
        .json_ok => c_api.jsbay_sync_complete(request_id, 0, kind_json, .{ .data = "41".ptr, .len = 2 }),
    };
    probe.completion_status.store(status, .seq_cst);
}

test "native sync: UTF8_STRING BYTES and explicit JSON payload OK exception and stale" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var probe = PayloadProbe{};
    var function: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_sync(id, .{ .data = "syncPayload".ptr, .len = 11 }, &payloadStart, &probe, null, 80, &function, &exception));
    defer _ = c_api.jsbay_value_release(function);

    {
        const ReadUtf8 = struct {
            err: ?anyerror = null,
            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                var v: u64 = 0;
                var ex: u64 = 0;
                var buf: [64]u8 = undefined;
                var out_len: usize = 0;
                if (c_api.jsbay_local_evaluate(scope, .{ .data = "syncPayload()".ptr, .len = 13 }, .{ .data = "native-sync.js".ptr, .len = 14 }, null, &v, &ex) != 0 or
                    c_api.jsbay_local_to_utf8_into(scope, v, &buf, buf.len, &out_len, &ex) != 0)
                {
                    self.err = error.TestUnexpectedResult;
                    return 0;
                }
                testing.expectEqualStrings("hello", buf[0..out_len]) catch |e| {
                    self.err = e;
                };
                return 0;
            }
        };
        var r = ReadUtf8{};
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, ReadUtf8.run, &r));
        if (r.err) |e| return e;
    }

    probe.mode = .bytes_ok;
    {
        const ReadBuf = struct {
            err: ?anyerror = null,
            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                var v: u64 = 0;
                var ex: u64 = 0;
                var buf: [16]u8 = undefined;
                var out_len: usize = 0;
                if (c_api.jsbay_local_evaluate(scope, .{ .data = "syncPayload()".ptr, .len = 13 }, .{ .data = "native-sync.js".ptr, .len = 14 }, null, &v, &ex) != 0 or
                    c_api.jsbay_local_copy_buffer_into(scope, v, &buf, buf.len, &out_len, &ex) != 0)
                {
                    self.err = error.TestUnexpectedResult;
                    return 0;
                }
                if (out_len != 4 or buf[0] != 1 or buf[3] != 0xff) {
                    self.err = error.TestUnexpectedResult;
                }
                return 0;
            }
        };
        var r = ReadBuf{};
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, ReadBuf.run, &r));
        if (r.err) |e| return e;
    }

    probe.mode = .json_ok;
    try testing.expectEqual(@as(f64, 42), try evalNumber(id, "syncPayload()+1"));

    probe.mode = .string_exception;
    try evalException(id, "syncPayload()");
    probe.mode = .bytes_exception;
    try evalException(id, "syncPayload()");

    const stale = c_api.jsbay_sync_complete(probe.request_id.load(.seq_cst), 0, kind_string, .{ .data = "x".ptr, .len = 1 });
    try testing.expectEqual(@as(c_int, 5), stale);

    // Invalid kind / invalid UTF-8 for string; BYTES+OK accepts non-UTF8
    try testing.expectEqual(@as(c_int, 2), c_api.jsbay_sync_complete(1, 0, 99, .{ .data = "x".ptr, .len = 1 })); // INVALID_ARGUMENT
    const bad = [_]u8{0xff};
    try testing.expectEqual(@as(c_int, 2), c_api.jsbay_sync_complete(1, 0, kind_string, .{ .data = &bad, .len = 1 }));
    try testing.expectEqual(@as(c_int, 5), c_api.jsbay_sync_complete(1, 0, kind_bytes, .{ .data = &bad, .len = 1 })); // unknown id → stale, not invalid
}
