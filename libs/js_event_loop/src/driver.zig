const std = @import("std");
const builtin = @import("builtin");
const wake_loop = @import("wake_loop");

extern "c" fn jsbay_platform_current_thread_id() u64;

fn currentThreadId() u64 {
    if (comptime builtin.os.tag == .freestanding) return jsbay_platform_current_thread_id();
    return @intCast(std.Thread.getCurrentId());
}
const Scheduler = @import("scheduler.zig").Scheduler;

/// Owns native waiting, timer readiness, and browser-style task turns for one JavaScript environment.
pub const Driver = struct {
    pub const testing = DriverTesting;
    allocator: std.mem.Allocator,
    loop: ?*wake_loop.Loop = null,
    scheduler: Scheduler = .{},
    state_mutex: wake_loop.Mutex = .{},
    mode: Mode = .idle,
    stop_requested: bool = false,
    /// When true, keep VM/timer/task state but do not run turns or schedule the Host.
    /// Orthogonal to `mode`: attached+suspended is the Hide/Show keep-alive shape.
    suspended: bool = false,
    attached: ?Attached = null,
    binding_epoch: u64 = 0,
    /// The thread draining Host requests, including the final cancel during teardown.
    host_reconciling: ?u64 = null,
    desired: Desired = .none,
    /// Published before schedule so a callback can consume it even before schedule returns.
    armed_at: ?u64 = null,
    host_ops_cv: wake_loop.Condition = .init,
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fail_flag_target: ?*std.atomic.Value(u32) = null,
    fail_flag_bit: u32 = 0,
    last_error: ?Error = null,
    /// Max Notifier+Timer callbacks per turn passed to `wake_loop.Loop.dispatch`. `null` = unlimited.
    dispatch_budget: ?usize = null,
    /// Optional time cap for one native dispatch turn (`Loop.nowMs` from turn start). `null` = no limit.
    dispatch_time_budget_ms: ?u64 = null,
    /// Absolute ms for an installed Loop virtual clock. Tests set via `testing.setNow` (strict), `testing.clampNow` / `testing.advance` (clamp); production leaves it null so `Loop` uses the system monotonic clock.
    loop_clock_ms: ?u64 = null,

    const Mode = enum { idle, running, attached, detaching };

    const Desired = union(enum) {
        none,
        schedule_at: u64,
        /// A resume can queue a deadline behind a required soft cancel.
        cancel: ?u64,
    };

    const Attached = struct {
        host: Host,
        drive: *const fn (?*anyopaque) void,
        context: ?*anyopaque,
    };

    pub const Error = error{ AlreadyRunning, Attached, ScheduleFailed };

    pub const Hooks = struct {
        context: ?*anyopaque,
        before_turn: ?*const fn (?*anyopaque) bool = null,
        prepare: ?*const fn (?*anyopaque, u64) bool = null,
        finish_turn: ?*const fn (?*anyopaque) void = null,
        run_one_task: *const fn (?*anyopaque, Scheduler.TaskSource, u64) bool,
        checkpoint: *const fn (?*anyopaque) void,
        finish_task: ?*const fn (?*anyopaque) void = null,
        next_task_deadline: *const fn (?*anyopaque) ?u64,
        should_stop: ?*const fn (?*anyopaque) bool = null,
    };

    /// A platform event loop schedules `task` once after `delay_ms`. It replaces an earlier unexecuted task.
    /// `cancel` is soft: drop the pending task only; the Host must stay reusable for later `schedule` (suspend/resume). Hard teardown belongs to detach/destroy on the SDK side.
    /// Both `schedule` and `cancel` may run from any thread.
    /// The Host may free `context` after `detach` returns. Host callbacks must leave teardown to the platform owner outside the callback.
    pub const Host = struct {
        context: ?*anyopaque,
        schedule: *const fn (?*anyopaque, u64, *const fn (?*anyopaque) callconv(.c) void, ?*anyopaque) callconv(.c) bool,
        cancel: *const fn (?*anyopaque) callconv(.c) void,
    };

    pub fn create(allocator: std.mem.Allocator) !*Driver {
        const self = try allocator.create(Driver);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .loop = null };
        return self;
    }

    pub inline fn existingLoop(self: *const Driver) ?*wake_loop.Loop {
        return @atomicLoad(?*wake_loop.Loop, &self.loop, .acquire);
    }

    pub fn ensureLoop(self: *Driver) !*wake_loop.Loop {
        if (self.existingLoop()) |l| return l;
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return self.ensureLoopLocked();
    }

    fn ensureLoopLocked(self: *Driver) !*wake_loop.Loop {
        if (self.loop) |l| return l;
        const created = try wake_loop.Loop.create(self.allocator);
        if (self.loop_clock_ms != null) created.setClock(self, readLoopClock);
        @atomicStore(?*wake_loop.Loop, &self.loop, created, .release);
        return created;
    }

    /// The caller must first detach an attached driver and stop all threads using this driver.
    pub fn destroy(self: *Driver) void {
        self.detach();
        if (self.loop) |l| {
            l.setClock(null, null);
            l.destroy();
            self.loop = null;
        }
        self.loop_clock_ms = null;
        self.host_ops_cv.deinit();
        self.state_mutex.deinit();
        self.allocator.destroy(self);
    }

    pub fn now(self: *const Driver) u64 {
        if (self.loop_clock_ms) |ms| return ms;
        if (self.existingLoop()) |l| return l.nowMs();
        return wake_loop.monotonicMs();
    }

    /// Install or refresh the Loop virtual clock from `loop_clock_ms`. No-op while unset (system clock).
    fn syncLoopClock(self: *Driver) void {
        const l = self.existingLoop() orelse return;
        if (self.loop_clock_ms != null) {
            l.setClock(self, readLoopClock);
        } else {
            l.setClock(null, null);
        }
    }

    fn readLoopClock(context: ?*anyopaque) u64 {
        const self: *Driver = @ptrCast(@alignCast(context.?));
        return self.loop_clock_ms.?;
    }

    /// Test/host-tick clamp: never moves the virtual clock backwards (`@max`).
    fn advanceLoopClock(self: *Driver, now_ms: u64) void {
        self.loop_clock_ms = if (self.loop_clock_ms) |current| @max(current, now_ms) else now_ms;
        self.syncLoopClock();
    }

    pub fn isAttached(self: *Driver) bool {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return self.mode == .attached;
    }

    pub fn lastError(self: *Driver) ?Error {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return self.last_error;
    }

    pub fn setFailFlag(self: *Driver, target: *std.atomic.Value(u32), bit: u32) void {
        self.fail_flag_target = target;
        self.fail_flag_bit = bit;
        if (self.failed.load(.acquire)) _ = target.fetchOr(bit, .release);
    }

    pub inline fn hasFailedFast(self: *const Driver) bool {
        return self.failed.load(.acquire);
    }

    /// Runs one complete browser turn and returns an absolute deadline, zero for immediately ready work, or null while idle.
    fn runOnce(self: *Driver, hooks: Hooks) ?u64 {
        if (self.hasFailure()) return null;
        if (self.isSuspended()) return null;
        // Returning false skips the turn and reports no pending work; host must wake when turns become possible again.
        if (hooks.before_turn) |before| if (!before(hooks.context)) return null;
        if (self.shouldStop(hooks)) return null;

        const current = self.now();

        const Adapter = struct {
            hooks: Hooks,
            now: u64,
            driver: *Driver,
            prepared: bool = false,
            fn prepare(context: ?*anyopaque) void {
                const self_adapter: *@This() = @ptrCast(@alignCast(context.?));
                self_adapter.prepared = if (self_adapter.hooks.prepare) |hook| hook(self_adapter.hooks.context, self_adapter.now) else true;
                if (!self_adapter.prepared) return;
                if (self_adapter.driver.existingLoop()) |l| {
                    l.dispatch(.{
                        .max_callbacks = self_adapter.driver.dispatch_budget,
                        .max_ms = self_adapter.driver.dispatch_time_budget_ms,
                    });
                }
            }
            fn task(context: ?*anyopaque, source: Scheduler.TaskSource) bool {
                const self_adapter: *@This() = @ptrCast(@alignCast(context.?));
                if (!self_adapter.prepared) return false;
                return self_adapter.hooks.run_one_task(self_adapter.hooks.context, source, self_adapter.now);
            }
            fn checkpoint(context: ?*anyopaque) void {
                const self_adapter: *@This() = @ptrCast(@alignCast(context.?));
                self_adapter.hooks.checkpoint(self_adapter.hooks.context);
            }
            fn finish(context: ?*anyopaque) void {
                const self_adapter: *@This() = @ptrCast(@alignCast(context.?));
                if (self_adapter.hooks.finish_task) |hook| hook(self_adapter.hooks.context);
            }
        };
        var adapter = Adapter{ .hooks = hooks, .now = current, .driver = self };
        _ = self.scheduler.runTurn(.{
            .context = &adapter,
            .prepare_native_events = Adapter.prepare,
            .run_one_task = Adapter.task,
            .checkpoint = Adapter.checkpoint,
            .finish_task = Adapter.finish,
        });
        if (adapter.prepared) if (hooks.finish_turn) |finish| finish(hooks.context);
        return self.nextDeadline(hooks);
    }

    /// Blocks the current thread until stopped. It cannot run while attached to a platform loop.
    pub fn run(self: *Driver, hooks: Hooks) Error!void {
        const l = try self.beginRun();
        defer self.endRun(l);
        while (true) {
            const seen = l.wakeGeneration();
            if (self.shouldStop(hooks)) break;
            if (self.isSuspended()) {
                _ = l.waitForWake(seen, null);
                continue;
            }
            const next = self.runOnce(hooks);
            if (self.shouldStop(hooks)) break;
            if (self.isSuspended()) continue;
            const current = self.now();
            const timeout = if (next) |deadline| if (deadline == 0 or deadline <= current) 0 else deadline - current else null;
            // Match Loop.run: a virtual clock must not translate virtual delays into real sleeps.
            if (self.loop_clock_ms != null and (timeout == null or timeout.? > 0)) {
                _ = l.waitForWake(seen, null);
                continue;
            }
            _ = l.waitForWake(seen, timeout);
        }
    }

    /// Runs until the timeout expires, preserving the same self-contained waiting behavior as `run`.
    pub fn runFor(self: *Driver, hooks: Hooks, timeout_ms: u64) Error!void {
        const deadline = std.math.add(u64, self.now(), timeout_ms) catch std.math.maxInt(u64);
        const l = try self.beginRun();
        defer self.endRun(l);
        var first_turn = true;
        while (true) {
            const seen = l.wakeGeneration();
            if (self.shouldStop(hooks)) break;
            if (!first_turn and self.now() >= deadline) break;
            first_turn = false;
            if (self.isSuspended()) {
                const current = self.now();
                if (current >= deadline) break;
                if (self.loop_clock_ms != null) {
                    _ = l.waitForWake(seen, null);
                } else {
                    _ = l.waitForWake(seen, deadline - current);
                }
                continue;
            }
            const next = self.runOnce(hooks);
            const current = self.now();
            if (self.shouldStop(hooks) or current >= deadline) break;
            if (self.isSuspended()) continue;
            const own = if (next) |candidate| if (candidate == 0 or candidate <= current) 0 else candidate - current else null;
            const remaining = deadline - current;
            const timeout = if (own) |delay| @min(delay, remaining) else remaining;
            if (self.loop_clock_ms != null and timeout > 0) {
                _ = l.waitForWake(seen, null);
                continue;
            }
            _ = l.waitForWake(seen, timeout);
        }
    }

    /// Ends the active blocking run, or the next one when none is active; the run that ends consumes the request, and `attach` discards one made before it. While attached it stops platform driving until `detach` and a later `attach`, and `detach` discards it.
    pub fn requestStop(self: *Driver) void {
        self.state_mutex.lock();
        self.stop_requested = true;
        self.state_mutex.unlock();
        self.wake();
    }

    /// Pause JS scheduling without detaching the Host or clearing timers/tasks/VM state.
    /// Safe from any thread. An in-flight turn finishes; new turns and Host schedules stay gated until `resumeScheduling`.
    /// Soft-cancels a pending Host schedule via `Host.cancel` (must remain reusable). Does not wait out an active sync wait — the wait itself is not torn, and completions may still wake the owner.
    pub fn suspendScheduling(self: *Driver) void {
        self.state_mutex.lock();
        self.suspended = true;
        self.clearSchedules(self.armed_at != null);
        _ = self.reconcileHost(null);
        // Wake blocking `run`/`runFor` waiters so they observe the suspended gate instead of sleeping on a timer deadline.
        if (self.existingLoop()) |l| l.wake();
    }

    /// Resume scheduling after `suspendScheduling`. Safe from any thread.
    /// Does not clear timers, tasks, binds, or globals. Re-schedules an attached Host immediately so overdue work catch-up uses real monotonic time.
    pub fn resumeScheduling(self: *Driver) void {
        self.state_mutex.lock();
        const was_suspended = self.suspended;
        self.suspended = false;
        // Attached Hide/Show: a stop_loop while suspended must not leave scheduleAttached permanently no-op (attached zombie). Resume wins and clears the stop latch.
        if (was_suspended and self.mode == .attached) self.stop_requested = false;
        self.state_mutex.unlock();
        if (!was_suspended) return;
        self.wake();
    }

    pub fn isSuspended(self: *Driver) bool {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return self.suspended;
    }

    /// Scalar control-plane view for multi-instance ops dashboards. Best-effort across locks; lengths are not included here.
    pub const ControlSnapshot = struct {
        mode: u8,
        flags: u8,
    };

    /// bit0 suspended · bit1 attached · bit3 loop_failed · bit4 sync_wait (bit2 reserved; teardown is refused by the lease, not reported here).
    pub fn controlSnapshot(self: *Driver) ControlSnapshot {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        var flags: u8 = 0;
        if (self.suspended) flags |= 0b0000_0001;
        if (self.attached != null) flags |= 0b0000_0010;
        if (self.last_error != null) flags |= 0b0000_1000;
        if (self.scheduler.sync_wait_depth.load(.acquire) != 0) flags |= 0b0001_0000;
        const mode: u8 = switch (self.mode) {
            .idle => 0,
            .running => 1,
            .attached, .detaching => 2,
        };
        return .{ .mode = mode, .flags = flags };
    }

    /// Wakes a blocking driver or schedules one attached platform callback. Calls may come from any thread.
    /// While suspended, only the wait primitive is woken; the Host is not scheduled until `resumeScheduling`.
    pub fn wake(self: *Driver) void {
        if (self.existingLoop()) |l| l.wake();
        self.scheduleAttached(0);
    }

    /// After wake_loop already coalesced/woke (or skipped an in-run owner wake), only nudge an attached host. Avoids a second `Waiter.signal` that would undo pending coalesce.
    pub fn nudgeHost(self: *Driver) void {
        self.scheduleAttached(0);
    }

    /// Attaches the driver to a platform-owned owner thread. The platform invokes `drive`, whose implementation calls `runAttached` while its engine lease is held.
    /// Host.schedule runs outside `state_mutex` (same hygiene as wake/resume): Hosts may re-enter via JNI / CFRunLoop / TSFN.
    pub fn attach(self: *Driver, host: Host, drive: *const fn (?*anyopaque) void, context: ?*anyopaque) Error!void {
        self.state_mutex.lock();
        if (self.mode == .running) {
            self.state_mutex.unlock();
            return error.AlreadyRunning;
        }
        if (self.mode != .idle) {
            self.state_mutex.unlock();
            return error.Attached;
        }
        self.last_error = null;
        self.failed.store(false, .release);
        if (self.fail_flag_target) |target| _ = target.fetchAnd(~self.fail_flag_bit, .release);
        self.stop_requested = false;
        self.binding_epoch += 1;
        self.mode = .attached;
        self.attached = .{ .host = host, .drive = drive, .context = context };
        if (!self.suspended) self.desired = .{ .schedule_at = 0 };
        if (!self.reconcileHost(self.binding_epoch)) return error.ScheduleFailed;
    }

    /// Must run on the platform owner thread. It never blocks and schedules the next needed platform callback itself.
    pub fn runAttached(self: *Driver, hooks: Hooks) void {
        self.state_mutex.lock();
        const usable = self.mode == .attached and self.last_error == null and !self.suspended;
        const epoch = self.binding_epoch;
        self.state_mutex.unlock();
        if (!usable) return;
        const next = self.runOnce(hooks) orelse return;
        self.state_mutex.lock();
        if (self.binding_epoch != epoch) {
            self.state_mutex.unlock();
            return;
        }
        self.scheduleLocked(next);
    }

    /// Must be called by the platform owner after it has excluded further callbacks.
    /// A Host callback cannot detach its own binding because teardown must wait for that callback to return.
    pub fn detach(self: *Driver) void {
        self.state_mutex.lock();
        if (self.host_reconciling == currentThreadId()) {
            @panic("Cannot detach a driver from its own Host callback");
        }
        if (self.mode == .detaching) {
            self.waitForDetach();
        } else if (self.mode == .attached) {
            self.closeBinding();
        }
        self.state_mutex.unlock();
    }

    fn waitForDetach(self: *Driver) void {
        const epoch = self.binding_epoch;
        while (self.mode == .detaching and self.binding_epoch == epoch) self.host_ops_cv.wait(&self.state_mutex);
    }

    /// Requires state_mutex and an attached binding. Keep the slot exclusive through the final cancel.
    fn closeBinding(self: *Driver) void {
        const host = self.attached.?.host;
        self.binding_epoch += 1;
        self.mode = .detaching;
        self.attached = null;
        self.stop_requested = false;
        // A schedule still inside the Host needs its own soft cancel before final teardown.
        self.clearSchedules(self.host_reconciling != null and self.armed_at != null);
        while (self.host_reconciling != null) self.host_ops_cv.wait(&self.state_mutex);
        self.host_reconciling = currentThreadId();
        self.state_mutex.unlock();
        host.cancel(host.context);
        self.state_mutex.lock();
        self.host_reconciling = null;
        self.mode = .idle;
        self.host_ops_cv.broadcast();
    }

    fn beginRun(self: *Driver) Error!*wake_loop.Loop {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        if (self.last_error != null) return error.ScheduleFailed;
        if (self.mode == .attached or self.mode == .detaching) return error.Attached;
        if (self.mode == .running) return error.AlreadyRunning;
        if (self.scheduler.isTurnActive() or !self.scheduler.allowsQueuedWork()) return error.AlreadyRunning;
        const l = self.ensureLoopLocked() catch return error.ScheduleFailed;
        // Keep Loop.run_state aligned so owner wake-skip covers the whole blocking run,
        // including gaps between turns while waitForWake is active on this thread.
        if (!l.enterDrive()) return error.AlreadyRunning;
        self.mode = .running;
        return l;
    }
    fn endRun(self: *Driver, l: *wake_loop.Loop) void {
        l.leaveDrive();
        self.state_mutex.lock();
        self.mode = .idle;
        self.stop_requested = false;
        self.state_mutex.unlock();
    }
    fn shouldStop(self: *Driver, hooks: Hooks) bool {
        self.state_mutex.lock();
        const requested = self.stop_requested;
        const mode = self.mode;
        const failed = self.last_error != null;
        self.state_mutex.unlock();
        if (failed) return true;
        if (requested and mode != .idle) return true;
        return if (hooks.should_stop) |stop| stop(hooks.context) else false;
    }
    fn hasFailure(self: *Driver) bool {
        return self.hasFailedFast();
    }
    fn nextDeadline(self: *Driver, hooks: Hooks) ?u64 {
        // Sample host first: hooks may notify/start timers. Then re-read native so a
        // same-turn pending Notifier reports deadline 0.
        const host = hooks.next_task_deadline(hooks.context);
        const native: ?u64 = if (self.existingLoop()) |l| switch (l.nextWake()) {
            .ready => 0,
            .at => |at| at,
            .idle => null,
        } else null;
        if (native) |deadline| if (deadline == 0) return 0;
        if (host) |deadline| if (deadline == 0) return 0;
        if (native) |left| if (host) |right| return @min(left, right) else return left;
        return host;
    }
    fn scheduleAttached(self: *Driver, deadline: u64) void {
        self.state_mutex.lock();
        self.scheduleLocked(deadline);
    }

    /// Requires state_mutex and releases it before returning. Zero is earlier than every timer deadline.
    fn scheduleLocked(self: *Driver, deadline: u64) void {
        if (self.mode != .attached or self.last_error != null or self.suspended or self.stop_requested) {
            self.state_mutex.unlock();
            return;
        }
        if (self.armed_at) |armed| {
            if (armed <= deadline) {
                self.state_mutex.unlock();
                return;
            }
        }
        self.desired = switch (self.desired) {
            .none => .{ .schedule_at = deadline },
            .schedule_at => |pending| .{ .schedule_at = @min(pending, deadline) },
            .cancel => |pending| .{ .cancel = @min(pending orelse deadline, deadline) },
        };
        _ = self.reconcileHost(null);
    }

    /// A queued cancel must survive repeated suspends and callbacks that consume pending wakes.
    fn clearSchedules(self: *Driver, cancel: bool) void {
        self.armed_at = null;
        self.desired = if (cancel or self.desired == .cancel) .{ .cancel = null } else .none;
    }

    /// Enter with state_mutex held and return unlocked. Producers only merge requests while another thread owns the Host.
    fn reconcileHost(self: *Driver, attach_epoch: ?u64) bool {
        defer self.state_mutex.unlock();
        if (self.host_reconciling != null or self.desired == .none) return true;
        const host = self.attached.?.host;
        self.host_reconciling = currentThreadId();
        var accepted = true;
        while (self.desired != .none) {
            const action = self.desired;
            self.desired = .none;
            switch (action) {
                .none => unreachable,
                .cancel => |next| {
                    if (next) |deadline| self.desired = .{ .schedule_at = deadline };
                    self.state_mutex.unlock();
                    host.cancel(host.context);
                    self.state_mutex.lock();
                },
                .schedule_at => |deadline| {
                    if (self.stop_requested) continue;
                    self.armed_at = deadline;
                    self.state_mutex.unlock();
                    const delay = if (deadline == 0) 0 else deadline -| self.now();
                    const ok = host.schedule(host.context, delay, attachedTrampoline, self);
                    self.state_mutex.lock();
                    if (!ok) {
                        accepted = false;
                        self.armed_at = null;
                        if (self.mode == .attached) {
                            self.last_error = error.ScheduleFailed;
                            self.failed.store(true, .release);
                            if (self.fail_flag_target) |target| _ = target.fetchOr(self.fail_flag_bit, .release);
                            self.desired = .none;
                        }
                    }
                },
            }
        }
        self.host_reconciling = null;
        self.host_ops_cv.broadcast();
        if (!accepted and attach_epoch != null) {
            if (attach_epoch == self.binding_epoch) {
                self.closeBinding();
            } else {
                self.waitForDetach();
            }
        }
        return accepted;
    }

    fn attachedTrampoline(context: ?*anyopaque) callconv(.c) void {
        const self: *Driver = @ptrCast(@alignCast(context.?));
        self.state_mutex.lock();
        const attached = self.attached;
        const suspended = self.suspended;
        self.clearSchedules(false);
        self.state_mutex.unlock();
        if (suspended) return;
        if (attached) |entry| entry.drive(entry.context);
    }

    /// Engine adapters may advance one already-owned turn without receiving a deadline or clock input.
    pub const integration = struct {
        pub fn runOne(driver: *Driver, hooks: Hooks) void {
            _ = driver.runOnce(hooks);
        }
    };
};

/// A one-shot native timer owned by a Driver.
pub const Timer = struct {
    raw: wake_loop.Timer = .{},
    last_deadline_ms: u64 = 0,
    driver: ?*Driver = null,
    context: ?*anyopaque = null,
    callback: ?*const fn (?*anyopaque, *Timer) void = null,
    pending_open: bool = false,

    pub fn init(self: *Timer, driver: *Driver, context: ?*anyopaque, callback: *const fn (?*anyopaque, *Timer) void) void {
        self.driver = driver;
        self.last_deadline_ms = 0;
        self.context = context;
        self.callback = callback;
        if (driver.ensureLoop() catch null) |l| {
            self.pending_open = false;
            self.raw.open(l, self, onTimer);
        } else {
            self.pending_open = true;
        }
    }
    fn ensureOpen(self: *Timer) !void {
        if (!self.pending_open) return;
        const driver = self.driver orelse return error.Closed;
        const l = try driver.ensureLoop();
        self.raw.open(l, self, onTimer);
        self.pending_open = false;
    }
    pub fn reserve(self: *Timer) !void {
        try self.ensureOpen();
        try self.raw.reserve();
    }
    /// Arm the underlying timer without invoking `Host.schedule`. Callers holding an external lock must call `Driver.nudgeHost()` after releasing that lock.
    pub fn startAtNoNudge(self: *Timer, deadline_ms: u64) !void {
        try self.ensureOpen();
        try self.raw.startAt(deadline_ms);
        self.last_deadline_ms = deadline_ms;
    }
    pub fn startAt(self: *Timer, deadline_ms: u64) !void {
        try self.startAtNoNudge(deadline_ms);
        if (self.driver) |driver| driver.nudgeHost();
    }
    pub fn startAfter(self: *Timer, delay_ms: u64) !void {
        try self.ensureOpen();
        try self.raw.startAfter(delay_ms);
        self.last_deadline_ms = @constCast(&self.raw).deadlineMs() orelse self.last_deadline_ms;
        if (self.driver) |driver| driver.nudgeHost();
    }
    pub fn cancel(self: *Timer) bool {
        const cancelled = self.raw.cancel();
        // wake_loop cancel does not wake; recompute deadlines for blockers and attached hosts.
        if (cancelled) if (self.driver) |driver| driver.wake();
        return cancelled;
    }
    pub fn close(self: *Timer) void {
        self.pending_open = false;
        self.raw.close();
        self.driver = null;
    }
    pub fn isActive(self: *Timer) bool {
        return self.raw.isActive();
    }
    /// Returns the active deadline or the last armed deadline after dispatch. The caller must own the timer.
    pub fn deadline(self: *const Timer) u64 {
        return @constCast(&self.raw).deadlineMs() orelse self.last_deadline_ms;
    }
    fn onTimer(context: ?*anyopaque, _: *wake_loop.Timer) void {
        const self: *Timer = @ptrCast(@alignCast(context.?));
        if (self.callback) |callback| callback(self.context, self);
    }
};

/// A coalescing native notification owned by a Driver.
pub const Notifier = struct {
    const StateClosed: u8 = 0;
    const StatePendingOpen: u8 = 1;
    const StateOpened: u8 = 2;

    raw: wake_loop.Notifier = .{},
    driver: ?*Driver = null,
    context: ?*anyopaque = null,
    callback: ?*const fn (?*anyopaque, *Notifier) void = null,
    open_mutex: wake_loop.Mutex = .{},
    open_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(StateClosed),

    pub fn init(self: *Notifier, driver: *Driver, context: ?*anyopaque, callback: ?*const fn (?*anyopaque, *Notifier) void) void {
        self.open_mutex.lock();
        defer self.open_mutex.unlock();
        self.driver = driver;
        self.context = context;
        self.callback = callback;
        if (driver.ensureLoop() catch null) |l| {
            self.raw.open(l, self, onNotifier);
            self.open_state.store(StateOpened, .release);
        } else {
            self.open_state.store(StatePendingOpen, .release);
        }
    }
    pub fn notify(self: *Notifier) bool {
        var state = self.open_state.load(.acquire);
        if (state == StatePendingOpen) {
            self.open_mutex.lock();
            state = self.open_state.load(.acquire);
            if (state == StatePendingOpen) {
                if (self.driver) |driver| {
                    if (driver.ensureLoop() catch null) |l| {
                        self.raw.open(l, self, onNotifier);
                        self.open_state.store(StateOpened, .release);
                        state = StateOpened;
                    }
                }
            }
            self.open_mutex.unlock();
        }
        if (state != StateOpened) return false;
        const notified = self.raw.notify();
        // wake_loop already coalesced and woke (or skipped an in-run owner wake).
        if (notified) if (self.driver) |driver| driver.nudgeHost();
        return notified;
    }
    pub fn close(self: *Notifier) void {
        self.open_mutex.lock();
        defer self.open_mutex.unlock();
        self.open_state.store(StateClosed, .release);
        self.raw.close();
        self.driver = null;
    }
    fn onNotifier(context: ?*anyopaque, _: *wake_loop.Notifier) void {
        const self: *Notifier = @ptrCast(@alignCast(context.?));
        if (self.callback) |callback| callback(self.context, self);
    }
};

const DriverTesting = if (builtin.is_test) struct {
    /// Test entry layers:
    /// - **L0** `runOnce` / `advance`: gated production turn path. Only L0 may be explore/exhaust *dispatch* acts.
    /// - **L1** `setNow` (strict) / `clampNow` (@max): clock-only, no dispatch. Explore may use L1 for pure clock acts.
    /// - **L2** `dispatchEventsUngated`: bypasses the full turn/prepare gate. Escape hatch only — never an explore act.
    ///
    /// L0 runs one complete gated turn and returns its internal deadline for assertions. Gated native delivery must use L0.
    pub fn runOnce(driver: *Driver, hooks: Driver.Hooks) ?u64 {
        return driver.runOnce(hooks);
    }

    /// L1: install/advance the Loop virtual clock without a turn. First install OK; `now == current` OK; `now < current` → `error.ClockRewind` (no silent undo-by-rewind).
    pub fn setNow(driver: *Driver, now: u64) error{ClockRewind}!void {
        if (driver.loop_clock_ms) |current| {
            if (now < current) return error.ClockRewind;
        }
        driver.loop_clock_ms = now;
        driver.syncLoopClock();
    }

    /// L1: intentional silent `@max` clock merge (stale host timestamps / multi-source). No turn.
    pub fn clampNow(driver: *Driver, now: u64) void {
        driver.advanceLoopClock(now);
    }

    /// L0: push clock with **clamp** (host-tick / stale-timestamp product contract), then one gated turn. Does not `ClockRewind` — use `setNow` when harness needs a strict install.
    pub fn advance(driver: *Driver, hooks: Driver.Hooks, now: u64) ?u64 {
        driver.advanceLoopClock(now);
        return driver.runOnce(hooks);
    }

    /// L2: clamp-push clock then `Loop.dispatch`, bypassing Scheduler/Driver turn gates. Full bypass set: suspend, SyncWait, hasFailure, before_turn, shouldStop/stop latch, turn_active, execution_depth / checkpoint (allowsQueuedWork). Clock push uses clamp, not `setNow` strict — so callers like `resource_limit(..., 0)` do not hit `ClockRewind`. Never use as an explore/exhaust act.
    pub fn dispatchEventsUngated(driver: *Driver, now: u64) void {
        driver.advanceLoopClock(now);
        if (driver.existingLoop()) |l| {
            l.dispatch(.{
                .max_callbacks = driver.dispatch_budget,
                .max_ms = driver.dispatch_time_budget_ms,
            });
        }
    }

    /// Removed: old name silently bypassed gates. Use L0 (`advance`/`runOnce`) or L2 (`dispatchEventsUngated`).
    pub const dispatchEvents = @compileError("use testing.advance/runOnce (L0) or testing.dispatchEventsUngated (L2 escape)");
} else struct {};

pub const testing = DriverTesting;
