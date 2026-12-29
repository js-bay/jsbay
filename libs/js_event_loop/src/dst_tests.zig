//! Single-threaded deterministic simulation tests (DST) for `Driver` + `Scheduler` + `wake_loop.Loop`.

const std = @import("std");
const js_event_loop = @import("js_event_loop");

const Driver = js_event_loop.Driver;
const Scheduler = js_event_loop.Scheduler;
const Timer = js_event_loop.Timer;
const Notifier = js_event_loop.Notifier;

const max_timers = 4;

const SimHost = struct {
    now_ms: u64 = 10_000,
    pending_fire_at: ?u64 = null,
    task_fn: ?*const fn (?*anyopaque) callconv(.c) void = null,
    task_arg: ?*anyopaque = null,
    schedule_calls: usize = 0,
    cancel_calls: usize = 0,
    deliveries: usize = 0,
    stale_deliveries: usize = 0,
    fail_next_schedule: bool = false,
    driver: ?*Driver = null,

    fn asHost(self: *SimHost) Driver.Host {
        return .{
            .context = self,
            .schedule = schedule,
            .cancel = cancel,
        };
    }

    fn schedule(ctx: ?*anyopaque, delay_ms: u64, cb: *const fn (?*anyopaque) callconv(.c) void, arg: ?*anyopaque) callconv(.c) bool {
        const self: *SimHost = @ptrCast(@alignCast(ctx.?));
        self.schedule_calls += 1;
        if (self.fail_next_schedule) {
            self.fail_next_schedule = false;
            return false;
        }
        self.pending_fire_at = std.math.add(u64, self.now_ms, delay_ms) catch std.math.maxInt(u64);
        self.task_fn = cb;
        self.task_arg = arg;
        return true;
    }

    fn cancel(ctx: ?*anyopaque) callconv(.c) void {
        const self: *SimHost = @ptrCast(@alignCast(ctx.?));
        self.cancel_calls += 1;
        self.pending_fire_at = null;
        self.task_fn = null;
        self.task_arg = null;
    }

    fn deliverIfDue(self: *SimHost) bool {
        const fire_at = self.pending_fire_at orelse return false;
        if (self.now_ms < fire_at) return false;
        const cb = self.task_fn orelse return false;
        const arg = self.task_arg;
        self.pending_fire_at = null;
        self.task_fn = null;
        self.task_arg = null;
        self.deliveries += 1;
        cb(arg);
        return true;
    }

    fn deliverStale(self: *SimHost) void {
        const drv = self.driver orelse return;
        self.stale_deliveries += 1;
        drv.runAttached(SimEngine.hooksFor(drv));
    }
};

const TimerModel = struct {
    raw: Timer = .{},
    open: bool = false,
    armed_deadline: ?u64 = null,
    push_microtask: bool = false,
    fire_count: usize = 0,
};

const SimEngine = struct {
    driver: *Driver,
    host: *SimHost,
    host_script_queued: usize = 0,
    native_dispatch_queued: usize = 0,
    tsfn_queued: usize = 0,
    js_timer_deadlines: [2]?u64 = .{ null, null },
    microtasks_pending: usize = 0,
    microtasks_drained: usize = 0,
    tasks_executed: usize = 0,
    checkpoints_run: usize = 0,
    notifier: Notifier = .{},
    notifier_open: bool = false,
    notifier_fires: usize = 0,
    timers: [max_timers]TimerModel = @splat(.{}),
    stop_flag: bool = false,

    threadlocal var current_engine: ?*SimEngine = null;

    fn hooks(self: *SimEngine) Driver.Hooks {
        current_engine = self;
        return hooksFor(self.driver);
    }

    fn hooksFor(_: *Driver) Driver.Hooks {
        return .{
            .context = null,
            .prepare = prepareHook,
            .run_one_task = runOneTaskHook,
            .checkpoint = checkpointHook,
            .next_task_deadline = nextDeadlineHook,
            .should_stop = shouldStopHook,
        };
    }

    fn drive(ctx: ?*anyopaque) void {
        const self: *SimEngine = @ptrCast(@alignCast(ctx.?));
        if (self.driver.isSuspended()) {
            const before_tasks = self.tasks_executed;
            self.driver.runAttached(self.hooks());
            std.debug.assert(self.tasks_executed == before_tasks);
            return;
        }
        self.driver.runAttached(self.hooks());
    }

    fn prepareHook(_: ?*anyopaque, _: u64) bool {
        const self = current_engine.?;
        std.debug.assert(!self.driver.isSuspended());
        std.debug.assert(self.microtasks_pending == 0);
        return true;
    }

    fn runOneTaskHook(_: ?*anyopaque, source: Scheduler.TaskSource, now_ms: u64) bool {
        const self = current_engine.?;
        // Every prior outer task must have drained all microtasks at its checkpoint before a new macrotask begins.
        std.debug.assert(self.microtasks_pending == 0);
        std.debug.assert(!self.driver.isSuspended());

        const has_work = switch (source) {
            .host_script => self.host_script_queued > 0,
            .native_dispatch => self.native_dispatch_queued > 0,
            .tsfn => self.tsfn_queued > 0,
            .timer => blk: {
                for (self.js_timer_deadlines) |dl| {
                    if (dl) |d| if (d <= now_ms) break :blk true;
                }
                break :blk false;
            },
        };
        if (!has_work) return false;

        var task = self.driver.scheduler.beginQueuedTask() orelse unreachable;
        switch (source) {
            .host_script => self.host_script_queued -= 1,
            .native_dispatch => self.native_dispatch_queued -= 1,
            .tsfn => self.tsfn_queued -= 1,
            .timer => {
                for (&self.js_timer_deadlines) |*slot| {
                    if (slot.*) |d| {
                        if (d <= now_ms) {
                            slot.* = null;
                            break;
                        }
                    }
                }
            },
        }
        self.tasks_executed += 1;
        // Simulate task enqueuing microtasks that must drain in `checkpointHook` before the next task.
        self.microtasks_pending += 2;
        std.debug.assert(self.driver.scheduler.beginQueuedTask() == null);
        std.debug.assert(self.driver.scheduler.beginCheckpoint() == null);
        std.debug.assert(task.end());
        return true;
    }

    fn checkpointHook(_: ?*anyopaque) void {
        const self = current_engine.?;
        var cp = self.driver.scheduler.beginCheckpoint() orelse unreachable;
        defer cp.end();
        self.checkpoints_run += 1;
        std.debug.assert(self.driver.scheduler.beginQueuedTask() == null);
        while (self.microtasks_pending > 0) {
            self.microtasks_pending -= 1;
            self.microtasks_drained += 1;
        }
    }

    fn nextDeadlineHook(_: ?*anyopaque) ?u64 {
        const self = current_engine.?;
        if (self.host_script_queued > 0 or self.native_dispatch_queued > 0 or self.tsfn_queued > 0) return 0;
        var min_dl: ?u64 = null;
        for (self.js_timer_deadlines) |dl| {
            if (dl) |d| min_dl = if (min_dl) |prev| @min(prev, d) else d;
        }
        return min_dl;
    }

    fn shouldStopHook(_: ?*anyopaque) bool {
        return current_engine.?.stop_flag;
    }

    fn onNativeTimer(ctx: ?*anyopaque, timer: *Timer) void {
        const self: *SimEngine = @ptrCast(@alignCast(ctx.?));
        for (&self.timers) |*slot| {
            if (&slot.raw != timer) continue;
            const dl = slot.armed_deadline orelse unreachable;
            std.debug.assert(self.driver.now() >= dl);
            slot.armed_deadline = null;
            slot.fire_count += 1;
            if (slot.push_microtask) self.host_script_queued += 1;
            return;
        }
        unreachable;
    }

    fn onNativeNotifier(ctx: ?*anyopaque, _: *Notifier) void {
        const self: *SimEngine = @ptrCast(@alignCast(ctx.?));
        self.notifier_fires += 1;
        self.tsfn_queued += 1;
    }
};

fn fuzzDriverDst(_: void, smith: *std.testing.Smith) !void {
    const allocator = std.testing.allocator;
    const driver = try Driver.create(allocator);
    defer driver.destroy();

    var host = SimHost{ .driver = driver };
    var engine = SimEngine{ .driver = driver, .host = &host };
    SimEngine.current_engine = &engine;
    defer SimEngine.current_engine = null;

    try Driver.testing.setNow(driver, host.now_ms);
    try driver.attach(host.asHost(), SimEngine.drive, &engine);
    defer {
        for (&engine.timers) |*slot| {
            if (slot.open) slot.raw.close();
        }
        if (engine.notifier_open) engine.notifier.close();
        driver.detach();
    }

    var ops_buf: [160]u8 = undefined;
    const ops_len = smith.slice(&ops_buf);
    var pos: usize = 0;

    while (pos < ops_len) {
        const op = ops_buf[pos] % 11;
        pos += 1;
        const a: u8 = if (pos < ops_len) ops_buf[pos] else 0;
        const b: u8 = if (pos + 1 < ops_len) ops_buf[pos + 1] else 0;
        pos = @min(ops_len, pos + 2);

        switch (op) {
            0 => {
                // Enqueue queued host work by source.
                switch (a % 3) {
                    0 => engine.host_script_queued += 1,
                    1 => engine.native_dispatch_queued += 1,
                    else => engine.tsfn_queued += 1,
                }
                driver.wake();
            },
            1 => {
                // Arm a JS timer deadline slot and nudge the attached host.
                const delay: u64 = b % 20;
                engine.js_timer_deadlines[a % 2] = host.now_ms + delay;
                driver.wake();
            },
            2 => {
                // Arm a native Driver.Timer slot.
                const slot = &engine.timers[a % max_timers];
                if (!slot.open) {
                    slot.raw.init(driver, &engine, SimEngine.onNativeTimer);
                    slot.open = true;
                }
                const delay: u64 = b % 25;
                try slot.raw.startAfter(delay);
                slot.armed_deadline = host.now_ms + delay;
                slot.push_microtask = (a & 0x10) != 0;
            },
            3 => {
                // Cancel or close a native Driver.Timer slot.
                const slot = &engine.timers[a % max_timers];
                if ((a & 0x08) != 0) {
                    slot.raw.close();
                    slot.open = false;
                    slot.armed_deadline = null;
                } else if (slot.open) {
                    const cancelled = slot.raw.cancel();
                    try std.testing.expectEqual(slot.armed_deadline != null, cancelled);
                    slot.armed_deadline = null;
                }
            },
            4 => {
                // Trigger coalescing native Notifier.
                if (!engine.notifier_open) {
                    engine.notifier.init(driver, &engine, SimEngine.onNativeNotifier);
                    engine.notifier_open = true;
                }
                try std.testing.expect(engine.notifier.notify());
            },
            5 => {
                // Advance virtual clock monotonically and deliver any due host callback.
                host.now_ms += (a % 25);
                try Driver.testing.setNow(driver, host.now_ms);
                _ = host.deliverIfDue();
            },
            6 => {
                // Suspend scheduling and verify a stale host callback executes zero JS tasks.
                driver.suspendScheduling();
                const snap = driver.controlSnapshot();
                try std.testing.expect((snap.flags & 0b0000_0001) != 0);
                const before = engine.tasks_executed;
                _ = Driver.testing.runOnce(driver, engine.hooks());
                host.deliverStale();
                try std.testing.expectEqual(before, engine.tasks_executed);
            },
            7 => {
                // Resume scheduling from suspended keep-alive state.
                driver.resumeScheduling();
                try std.testing.expect(!driver.isSuspended());
            },
            8 => {
                // Toggle dispatch_budget between bounded and unlimited turns.
                driver.dispatch_budget = switch (a % 4) {
                    0 => null,
                    1 => 0,
                    2 => 1,
                    else => 3,
                };
            },
            9 => {
                // Deliver scheduled host turn or probe attached run directly.
                if (!host.deliverIfDue()) {
                    _ = Driver.testing.runOnce(driver, engine.hooks());
                }
            },
            10 => {
                // Detach and re-attach host, clearing any prior error/stop state.
                driver.detach();
                try std.testing.expect(!driver.isAttached());
                try driver.attach(host.asHost(), SimEngine.drive, &engine);
                try std.testing.expect(driver.isAttached());
            },
            else => unreachable,
        }

        try std.testing.expectEqual(@as(usize, 0), engine.microtasks_pending);
        try std.testing.expect(driver.scheduler.allowsQueuedWork());
    }

    // Resume before verifying Host.schedule failure rollback: suspended attach intentionally skips scheduling.
    driver.detach();
    driver.resumeScheduling();
    host.fail_next_schedule = true;
    try std.testing.expectError(Driver.Error.ScheduleFailed, driver.attach(host.asHost(), SimEngine.drive, &engine));
    try std.testing.expect(!driver.isAttached());
    host.fail_next_schedule = false;
}

fn seed(comptime body: []const u8) []const u8 {
    const Storage = struct {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, body.len))) ++ body[0..body.len].*;
    };
    return &Storage.bytes;
}

test "fuzz js_event_loop: deterministic Driver+Host simulation enforces checkpoints and suspend invariants" {
    try std.testing.fuzz({}, fuzzDriverDst, .{
        .corpus = &.{
            seed("\x00\x00\x00\x05\x05\x00\x06\x00\x00\x05\x0a\x00\x07\x00\x00\x05\x01\x00"),
            seed("\x02\x00\x02\x08\x01\x00\x05\x03\x00\x09\x00\x00\x03\x08\x00"),
            seed("\x04\x00\x00\x01\x01\x03\x08\x02\x00\x05\x05\x00\x09\x00\x00\x0a\x00\x00"),
        },
    });
}
