//! Generic host-to-JS dispatch helpers.
//!
//! Consumers should keep protocol semantics outside the engine, but common work like resolving a global function, creating JS argument values, invoking it, and draining pending jobs belongs here.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("wake_loop");
const backend = @import("../backend.zig");
const tsfn = @import("tsfn.zig");
const instance_map = @import("instance_map.zig");
const js_scheduler = @import("js_scheduler.zig");
const resource_limits = @import("resource_limits.zig");

const ActiveEngine = backend.ActiveEngine;

// ---------------------------------------------------------------------------
// Native task queue — lets any thread enqueue a Zig closure that the Driver runs on the instance's owning JS thread. Used by the inspector to marshal Runtime.evaluate work from a WebSocket reader thread onto the JS thread.
//
// Admission takes the instance registry lock before the instance native-task queue mutex. The task snapshot is taken under those locks, but run/cancel/complete callbacks always execute after both have been released.
// ---------------------------------------------------------------------------

pub const NativeTask = struct {
    // Set only by admission; its reservation survives detached task snapshots.
    resources: ?*resource_limits.Budget = null,
    /// The public submission queue uses script_task so hosts can account for copied source separately from arbitrary native work.
    resource_kind: resource_limits.Kind = .native_task,
    resource_bytes: usize = 0,
    /// Called while the instance admission lock is held, before resource reservation. It must not invoke JS or wait.
    admission_check: ?*const fn (?*anyopaque) bool = null,
    /// Called only after this task has been appended while the instance admission lock is still held. It must not invoke JS or wait.
    on_admitted: ?*const fn (?*anyopaque) void = null,
    ctx: ?*anyopaque,
    run: *const fn (?*anyopaque) void,
    cancel: ?*const fn (?*anyopaque) void = null,
    complete: ?*const fn (?*anyopaque) void = null,
    completion_ctx: ?*anyopaque = null,
    owner: ?*anyopaque = null,
    thread_id_slot: ?*@import("../platform/atomic64.zig").Value(u64) = null,
    /// Explicit Inspector control work that may inspect or resume a paused JS stack. `drainPausedDebuggerControl` is the only path permitted to run these while an ordinary JS execution is paused.
    debugger_control: bool = false,
};

/// Identity of one published engine lifetime. Capture before starting async work, then use `postTaskWithToken` for its completion so an old completion cannot be delivered to a new instance that reused the numeric id.
pub const InstanceToken = extern struct {
    instance_id: i32,
    generation: u64,
};

/// A script submission reserves its copied payload budget before allocating source bytes. The control lease keeps the instance alive until the reservation is either released or committed into the native task queue.
pub const TaskReservation = struct {
    lease: ?instance_map.ControlLease,
    resources: ?*resource_limits.Budget,
    kind: resource_limits.Kind,
    bytes: usize,

    pub fn deinit(self: *TaskReservation) void {
        if (self.resources) |resources| {
            resources.release(self.kind, self.bytes);
            self.resources = null;
        }
        if (self.lease) |lease| {
            lease.end();
            self.lease = null;
        }
    }
};
pub const NativeTaskQueue = struct {
    mutex: sync.Mutex align(64) = .{},
    items: std.ArrayList(NativeTask) = .empty,
    head: usize = 0,
    closed: bool = false,

    pub fn pendingLen(self: *const NativeTaskQueue) usize {
        return self.items.items.len - self.head;
    }

    pub fn pendingSlice(self: *NativeTaskQueue) []NativeTask {
        return self.items.items[self.head..];
    }

    fn compact(self: *NativeTaskQueue) void {
        if (self.head == 0) return;
        const n = self.pendingLen();
        if (n == 0) {
            self.items.clearRetainingCapacity();
            self.head = 0;
            return;
        }
        var write: usize = 0;
        while (write < n) : (write += 1) {
            self.items.items[write] = self.items.items[self.head + write];
        }
        self.items.shrinkRetainingCapacity(n);
        self.head = 0;
    }

    pub fn push(self: *NativeTaskQueue, allocator: std.mem.Allocator, task: NativeTask) !void {
        if (self.head > 0 and self.head == self.items.items.len) {
            self.items.clearRetainingCapacity();
            self.head = 0;
        }
        try self.items.append(allocator, task);
    }

    pub fn popFront(self: *NativeTaskQueue) ?NativeTask {
        if (self.head >= self.items.items.len) return null;
        const task = self.items.items[self.head];
        self.head += 1;
        if (self.head == self.items.items.len) {
            self.items.clearRetainingCapacity();
            self.head = 0;
        } else if (self.head >= 64 and self.head >= self.items.items.len / 2) {
            self.compact();
        }
        return task;
    }

    /// Remove the first matching pending task with one stable compress (keeps FIFO of the rest).
    pub fn takeFirst(self: *NativeTaskQueue, comptime pred: fn (NativeTask) bool) ?NativeTask {
        self.compact();
        const items = self.items.items;
        var idx: ?usize = null;
        for (items, 0..) |task, i| {
            if (pred(task)) {
                idx = i;
                break;
            }
        }
        const remove_at = idx orelse return null;
        const found = items[remove_at];
        var write: usize = 0;
        for (items, 0..) |task, i| {
            if (i == remove_at) continue;
            items[write] = task;
            write += 1;
        }
        self.items.shrinkRetainingCapacity(write);
        return found;
    }

    /// Runtime-predicate variant — used when the match key is not comptime-known.
    pub fn takeFirstMatch(self: *NativeTaskQueue, ctx: *anyopaque, pred: *const fn (*anyopaque, NativeTask) bool) ?NativeTask {
        self.compact();
        const items = self.items.items;
        var idx: ?usize = null;
        for (items, 0..) |task, i| {
            if (pred(ctx, task)) {
                idx = i;
                break;
            }
        }
        const remove_at = idx orelse return null;
        const found = items[remove_at];
        var write: usize = 0;
        for (items, 0..) |task, i| {
            if (i == remove_at) continue;
            items[write] = task;
            write += 1;
        }
        self.items.shrinkRetainingCapacity(write);
        return found;
    }

    pub fn takeAll(self: *NativeTaskQueue) std.ArrayList(NativeTask) {
        self.compact();
        const pending = self.items;
        self.items = .empty;
        self.head = 0;
        return pending;
    }
};

var post_checked_hook: ?*const fn (?*anyopaque) void = null;
var post_checked_hook_ctx: ?*anyopaque = null;
var fail_next_queue_allocation_for_testing = false;
/// Marks a synchronous engine callback as work owned by a subsystem. Use this around native callbacks that can re-enter lifecycle APIs without first passing through `drainTasks`.
pub const TaskOwnerFrame = struct {
    instance_id: i32,
    owner: ?*anyopaque,
    parent: ?*TaskOwnerFrame,
    deferred_destroy_generation: ?u64 = null,
    deferred_destroy: ?*const fn (i32, u64) void = null,
};
threadlocal var active_task_owner_frame: ?*TaskOwnerFrame = null;

pub fn enterTaskOwnerFrame(frame: *TaskOwnerFrame, instance_id: i32, owner: ?*anyopaque) void {
    frame.* = .{
        .instance_id = instance_id,
        .owner = owner,
        .parent = active_task_owner_frame,
        .deferred_destroy_generation = null,
        .deferred_destroy = null,
    };
    active_task_owner_frame = frame;
}

pub const DeferredDestroyAction = struct {
    instance_id: i32,
    generation: u64,
    func: *const fn (i32, u64) void,
};

const TeardownQueue = struct {
    var mu: sync.Mutex = .{};
    var cv: sync.Condition = .init;
    var cv_not_full: sync.Condition = .init;
    var thread: ?std.Thread = null;
    var initialized: bool = false;
    var queue: [32]DeferredDestroyAction = undefined;
    var head: usize = 0;
    var tail: usize = 0;
    var count: usize = 0;

    const freestanding_hooks = if (@import("builtin").os.tag == .freestanding) struct {
        extern "c" fn jsbay_platform_spawn_teardown_worker(entry: *const fn (?*anyopaque) callconv(.c) void) c_int;
        fn workerEntry(_: ?*anyopaque) callconv(.c) void {
            worker();
        }
    } else struct {};

    fn worker() void {
        while (true) {
            mu.lock();
            while (count == 0) {
                cv.wait(&mu);
            }
            const action = queue[head];
            head = (head + 1) % queue.len;
            count -= 1;
            cv_not_full.signal();
            mu.unlock();

            action.func(action.instance_id, action.generation);
        }
    }

    fn tryStartLocked() bool {
        if (initialized) return true;
        if (comptime @import("builtin").os.tag == .freestanding) {
            if (freestanding_hooks.jsbay_platform_spawn_teardown_worker(&freestanding_hooks.workerEntry) == 0) {
                return false;
            }
            initialized = true;
            return true;
        }
        const t = std.Thread.spawn(.{}, worker, .{}) catch return false;
        t.detach();
        thread = t;
        initialized = true;
        return true;
    }

    pub fn ensureStarted() bool {
        mu.lock();
        defer mu.unlock();
        const started = tryStartLocked();
        if (started and count > 0) cv.signal();
        return started;
    }

    pub fn push(action: DeferredDestroyAction) void {
        mu.lock();
        defer mu.unlock();
        const started = tryStartLocked();
        for (0..count) |i| {
            const idx = (head + i) % queue.len;
            if (queue[idx].instance_id == action.instance_id and queue[idx].generation == action.generation) {
                if (started) cv.signal();
                return;
            }
        }
        if (started) {
            while (count >= queue.len) {
                cv_not_full.wait(&mu);
            }
        } else if (count >= queue.len) {
            // Worker startup failed and queue is saturated; never execute synchronously on the callback thread.
            return;
        }
        queue[tail] = action;
        tail = (tail + 1) % queue.len;
        count += 1;
        if (started) cv.signal();
    }
};

/// Pre-start the asynchronous teardown worker during fallible initialization (e.g. inspector startup).
pub fn ensureTeardownWorkerStarted() bool {
    return TeardownQueue.ensureStarted();
}

pub fn handOffDeferredDestroy(action: DeferredDestroyAction) void {
    TeardownQueue.push(action);
}

pub fn leaveTaskOwnerFrameDeferred(frame: *TaskOwnerFrame) ?DeferredDestroyAction {
    std.debug.assert(active_task_owner_frame == frame);
    active_task_owner_frame = frame.parent;
    if (frame.deferred_destroy) |destroy| {
        return .{
            .instance_id = frame.instance_id,
            .generation = frame.deferred_destroy_generation.?,
            .func = destroy,
        };
    }
    return null;
}

pub fn leaveTaskOwnerFrame(frame: *TaskOwnerFrame) void {
    if (leaveTaskOwnerFrameDeferred(frame)) |action| {
        action.func(action.instance_id, action.generation);
    }
}

/// Defer instance destruction until the outermost active owner callback for this instance has returned, without allocating or queueing work that can be rejected.
pub fn deferDestroyForCurrentTask(instance_id: i32, generation: u64, destroy: *const fn (i32, u64) void) bool {
    var outermost: ?*TaskOwnerFrame = null;
    var frame = active_task_owner_frame;
    while (frame) |current| : (frame = current.parent) {
        if (current.instance_id == instance_id) outermost = current;
    }
    const target = outermost orelse return false;
    if (target.deferred_destroy) |existing| {
        std.debug.assert(existing == destroy and target.deferred_destroy_generation.? == generation);
        return true;
    }
    target.deferred_destroy_generation = generation;
    target.deferred_destroy = destroy;
    return true;
}

pub fn isRunningTaskForOwner(owner: *anyopaque) bool {
    var frame = active_task_owner_frame;
    while (frame) |current| : (frame = current.parent) {
        if (current.owner == owner) return true;
    }
    return false;
}

pub fn isRunningTaskForInstance(instance_id: i32) bool {
    var frame = active_task_owner_frame;
    while (frame) |current| : (frame = current.parent) {
        if (current.instance_id == instance_id) return true;
    }
    return false;
}

pub fn setPostCheckedHookForTesting(hook: ?*const fn (?*anyopaque) void, ctx: ?*anyopaque) void {
    if (!builtin.is_test) return;
    post_checked_hook = hook;
    post_checked_hook_ctx = ctx;
}

pub fn failNextQueueAllocationForTesting() void {
    if (!builtin.is_test) return;
    fail_next_queue_allocation_for_testing = true;
}

fn runPostCheckedHookForTesting() void {
    const hook = post_checked_hook;
    const ctx = post_checked_hook_ctx;
    if (hook) |callback| callback(ctx);
}

/// Wake the instance's event loop so a blocked owner thread drains the task, then notify the foreign host. Neither step runs under a registry or queue lock because both can re-enter host code.
pub fn wakeInstance(instance_id: i32) void {
    const token = captureInstanceToken(instance_id) orelse return;
    wakeInstanceWithToken(token);
}

/// Pin the admitted generation across both notifications so teardown cannot recycle the id between them.
pub fn wakeInstanceWithToken(token: InstanceToken) void {
    const Pin = struct {
        generation: u64,
        pub fn call(self: @This(), inst: *instance_map.EngineInstance) ?*instance_map.EngineInstance {
            if (inst.generation != self.generation or inst.lifecycle != .live or inst.task_admission_closed) return null;
            inst.dispatch_mutex.lock();
            inst.active_control_ops += 1;
            inst.dispatch_mutex.unlock();
            return inst;
        }
    };
    const inst = instance_map.withInstanceReturn(token.instance_id, Pin{ .generation = token.generation }) orelse return;
    defer instance_map.endControlPlane(inst);
    inst.loop.wake();
    @import("js_event_loop").host_wake.notify(token.instance_id);
}

/// Enqueue a native closure to run on the owning JS thread. Safe to call from any thread. The Driver drains tasks in FIFO order.
///
/// New work requires live admission even without a generation token. Only previously admitted tasks may drain after closure.
pub fn postTask(instance_id: i32, task: NativeTask) bool {
    return postTaskCheckedDetailed(instance_id, null, task) == .ok;
}

pub fn captureInstanceToken(instance_id: i32) ?InstanceToken {
    const generation = instance_map.captureGeneration(instance_id) orelse return null;
    return .{ .instance_id = instance_id, .generation = generation };
}

/// Post an asynchronous result only if it still belongs to the same published instance lifetime captured before the operation began.
pub const PostTaskResult = enum { ok, closed, rejected };

pub fn postTaskWithTokenDetailed(token: InstanceToken, task: NativeTask) PostTaskResult {
    return postTaskCheckedDetailed(token.instance_id, token.generation, task);
}

pub fn postTaskWithToken(token: InstanceToken, task: NativeTask) bool {
    return postTaskWithTokenDetailed(token, task) == .ok;
}

/// Reserve payload accounting before a caller copies source bytes. The later commit rechecks admission while holding the instance registry lock.
pub fn reserveTaskWithToken(token: InstanceToken, kind: resource_limits.Kind, bytes: usize) ?TaskReservation {
    const lease = instance_map.beginControlPlane(token.instance_id) orelse return null;
    var reservation = TaskReservation{ .lease = lease, .resources = null, .kind = kind, .bytes = bytes };
    const accepted = instance_map.withInstanceReturn(token.instance_id, struct {
        lease_inst: *instance_map.EngineInstance,
        generation: u64,
        kind: resource_limits.Kind,
        bytes: usize,
        pub fn call(self: @This(), inst: *instance_map.EngineInstance) ?bool {
            if (inst != self.lease_inst or inst.task_admission_closed or inst.teardown_pending or inst.isResetInProgressAtomic() or inst.monoCtx() == null or inst.generation != self.generation) return false;
            inst.native_task_queue.mutex.lock();
            defer inst.native_task_queue.mutex.unlock();
            if (inst.native_task_queue.closed) return false;
            if (!inst.resources.reserve(self.kind, self.bytes)) return false;
            return true;
        }
    }{ .lease_inst = lease.inst, .generation = token.generation, .kind = kind, .bytes = bytes }) orelse false;
    if (!accepted) {
        reservation.deinit();
        return null;
    }
    reservation.resources = lease.inst.resources;
    return reservation;
}

/// Append a previously reserved task. The reservation remains owned by the caller when this returns false.
pub fn postReservedTaskWithToken(token: InstanceToken, reservation: *TaskReservation, task: NativeTask) bool {
    const lease = reservation.lease orelse return false;
    if (reservation.resources == null) return false;
    if (task.resource_kind != reservation.kind or task.resource_bytes != reservation.bytes) return false;
    const Commit = struct {
        lease_inst: *instance_map.EngineInstance,
        generation: u64,
        reservation: *TaskReservation,
        task: NativeTask,
        pub fn call(self: @This(), inst: *instance_map.EngineInstance) ?bool {
            if (inst != self.lease_inst or inst.task_admission_closed or inst.teardown_pending or inst.isResetInProgressAtomic() or inst.monoCtx() == null or inst.generation != self.generation) return false;
            if (self.task.admission_check) |check| {
                if (!check(self.task.ctx)) return false;
            }
            runPostCheckedHookForTesting();
            if (fail_next_queue_allocation_for_testing) {
                fail_next_queue_allocation_for_testing = false;
                return false;
            }
            inst.native_task_queue.mutex.lock();
            defer inst.native_task_queue.mutex.unlock();
            if (inst.native_task_queue.closed) return false;
            var admitted_task = self.task;
            admitted_task.resources = self.reservation.resources;
            inst.native_task_queue.push(inst.allocator, admitted_task) catch return false;
            self.reservation.resources = null;
            if (admitted_task.on_admitted) |on_admitted| on_admitted(admitted_task.ctx);
            return true;
        }
    };
    const accepted = instance_map.withInstanceReturn(token.instance_id, Commit{
        .lease_inst = lease.inst,
        .generation = token.generation,
        .reservation = reservation,
        .task = task,
    }) orelse false;
    if (accepted) {
        lease.end();
        reservation.lease = null;
        wakeInstanceWithToken(token);
    }
    return accepted;
}

fn postTaskCheckedDetailed(instance_id: i32, expected_generation: ?u64, task: NativeTask) PostTaskResult {
    const Post = struct {
        task: NativeTask,
        expected_generation: ?u64,
        admitted_token: *InstanceToken,
        pub fn call(self: @This(), inst: *instance_map.EngineInstance) ?PostTaskResult {
            if (inst.lifecycle != .live or inst.task_admission_closed or inst.isResetInProgressAtomic() or inst.monoCtx() == null) return .closed;
            if (self.expected_generation) |generation| {
                if (inst.generation != generation) return .closed;
            }
            if (self.task.admission_check) |check| {
                if (!check(self.task.ctx)) return .closed;
            }
            runPostCheckedHookForTesting();
            if (fail_next_queue_allocation_for_testing) {
                fail_next_queue_allocation_for_testing = false;
                return .rejected;
            }
            inst.native_task_queue.mutex.lock();
            defer inst.native_task_queue.mutex.unlock();
            if (inst.native_task_queue.closed) return .closed;
            if (!inst.resources.reserve(self.task.resource_kind, self.task.resource_bytes)) return .rejected;
            var admitted_task = self.task;
            admitted_task.resources = inst.resources;
            inst.native_task_queue.push(inst.allocator, admitted_task) catch {
                inst.resources.release(self.task.resource_kind, self.task.resource_bytes);
                return .rejected;
            };
            if (admitted_task.on_admitted) |on_admitted| on_admitted(admitted_task.ctx);
            self.admitted_token.* = .{ .instance_id = inst.instance_id, .generation = inst.generation };
            return .ok;
        }
    };
    var token: InstanceToken = undefined;
    const result = instance_map.withInstanceReturn(instance_id, Post{
        .task = task,
        .expected_generation = expected_generation,
        .admitted_token = &token,
    }) orelse return .closed;
    if (result != .ok) return result;

    wakeInstanceWithToken(token);
    return .ok;
}

/// Drop any pending tasks for this instance. Called during engine teardown (and by tests that want a clean slate). Safe to call with no queue allocated.
pub fn releaseAllTasksForInstance(instance_id: i32) void {
    const Taken = struct { pending: std.ArrayList(NativeTask), allocator: std.mem.Allocator };
    var taken = instance_map.withInstanceReturn(instance_id, struct {
        pub fn call(_: @This(), inst: *instance_map.EngineInstance) ?Taken {
            inst.native_task_queue.mutex.lock();
            defer inst.native_task_queue.mutex.unlock();
            const pending = inst.native_task_queue.takeAll();
            return .{ .pending = pending, .allocator = inst.allocator };
        }
    }{}) orelse return;
    defer taken.pending.deinit(taken.allocator);
    for (taken.pending.items) |task| {
        defer if (task.resources) |resources| resources.release(task.resource_kind, task.resource_bytes);
        if (task.cancel) |cancel| cancel(task.ctx);
        if (task.complete) |complete| complete(task.completion_ctx);
    }
}

/// Atomically stop task admission and remove queued work before an engine context is torn down. `postTask` checks admission while holding the instance registry lock, so it cannot add work after this returns.
pub fn closeInstanceTasks(instance_id: i32) bool {
    var pending: std.ArrayList(NativeTask) = .empty;
    var alloc: ?std.mem.Allocator = null;
    const Close = struct {
        pending: *std.ArrayList(NativeTask),
        alloc: *?std.mem.Allocator,
        pub fn call(self: @This(), inst: *instance_map.EngineInstance) ?bool {
            inst.task_admission_closed = true;
            inst.native_task_queue.mutex.lock();
            defer inst.native_task_queue.mutex.unlock();
            inst.native_task_queue.closed = true;
            self.pending.* = inst.native_task_queue.takeAll();
            self.alloc.* = inst.allocator;
            return true;
        }
    };
    const found = instance_map.withInstanceReturn(instance_id, Close{ .pending = &pending, .alloc = &alloc }) orelse false;
    if (!found) {
        return true;
    }
    for (pending.items) |task| {
        defer if (task.resources) |resources| resources.release(task.resource_kind, task.resource_bytes);
        if (task.cancel) |cancel| cancel(task.ctx);
        if (task.complete) |complete| complete(task.completion_ctx);
    }
    var to_free = pending;
    if (alloc) |a| to_free.deinit(a);
    return true;
}

pub fn waitForInstanceTasks(instance_id: i32) void {
    instance_map.waitForDispatchTasks(instance_id);
}

/// Cancel tasks belonging to one subsystem while preserving unrelated work queued for the same engine instance.
pub fn releaseTasksForOwner(instance_id: i32, owner: *anyopaque) void {
    while (true) {
        const task = instance_map.withInstanceReturn(instance_id, struct {
            owner: *anyopaque,
            pub fn call(self: @This(), inst: *instance_map.EngineInstance) ?NativeTask {
                inst.native_task_queue.mutex.lock();
                defer inst.native_task_queue.mutex.unlock();
                const Ctx = struct {
                    owner: *anyopaque,
                    fn pred(ctx: *anyopaque, task: NativeTask) bool {
                        const self_ctx: *@This() = @ptrCast(@alignCast(ctx));
                        return task.owner == self_ctx.owner;
                    }
                };
                var ctx_val: Ctx = .{ .owner = self.owner };
                return inst.native_task_queue.takeFirstMatch(@ptrCast(&ctx_val), Ctx.pred);
            }
        }{ .owner = owner }) orelse return;
        defer if (task.resources) |resources| resources.release(task.resource_kind, task.resource_bytes);
        if (task.cancel) |cancel| cancel(task.ctx);
        if (task.complete) |complete| complete(task.completion_ctx);
    }
}

pub const TaskCompletion = struct {
    instance_lease: *instance_map.EngineInstance,
    task: NativeTask,
    queued: ?@import("js_scheduler.zig").Task = null,
    deferred_destroy: ?DeferredDestroyAction = null,
    active: bool = true,

    pub fn finish(self: *TaskCompletion) void {
        if (!self.active) return;
        self.active = false;
        const deferred = self.deferred_destroy;
        self.deferred_destroy = null;
        if (self.queued) |*queued| queued.endBudget();
        if (self.task.complete) |complete| complete(self.task.completion_ctx);
        if (self.task.resources) |resources| resources.release(self.task.resource_kind, self.task.resource_bytes);
        instance_map.endDispatchTask(self.instance_lease);
        if (deferred) |action| action.func(action.instance_id, action.generation);
    }
};

/// Run one pending native task. Its completion and instance lease remain active until the enclosing turn has completed its microtask checkpoint.
pub fn runOneTask(instance_id: i32, completion: *?TaskCompletion) bool {
    const instance_lease = instance_map.beginDispatchTask(instance_id) orelse return false;
    var queued = @import("js_scheduler.zig").beginQueuedTask(instance_id) orelse {
        instance_map.endDispatchTask(instance_lease);
        return false;
    };
    const task = instance_map.withInstanceReturn(instance_id, struct {
        pub fn call(_: @This(), inst: *instance_map.EngineInstance) ?NativeTask {
            inst.native_task_queue.mutex.lock();
            defer inst.native_task_queue.mutex.unlock();
            return inst.native_task_queue.popFront();
        }
    }{}) orelse {
        _ = queued.end();
        instance_map.endDispatchTask(instance_lease);
        return false;
    };
    if (task.thread_id_slot) |slot| slot.store(@import("../platform/io.zig").currentThreadId(), .seq_cst);
    var owner_frame: TaskOwnerFrame = undefined;
    enterTaskOwnerFrame(&owner_frame, instance_id, task.owner);
    task.run(task.ctx);
    const deferred_destroy = leaveTaskOwnerFrameDeferred(&owner_frame);
    _ = queued.endScheduler();
    completion.* = .{
        .instance_lease = instance_lease,
        .task = task,
        .queued = queued,
        .deferred_destroy = deferred_destroy,
    };
    return true;
}

/// Run only Inspector control tasks while the debugger has paused an ordinary JavaScript execution. This deliberately does not touch TSFN work, timers, application dispatch, or the backend microtask queue. Non-control tasks remain in their original queue order for the next normal owner turn.
pub fn drainPausedDebuggerControl(instance_id: i32) usize {
    const engine_thread = @import("owner_admission.zig");
    const eval_lease = engine_thread.beginEval(instance_id);
    defer @import("../engine.zig").finishEvalEntry(instance_id, eval_lease);
    if (!eval_lease.allowed) return 0;

    var control = @import("js_scheduler.zig").beginDebuggerControl(instance_id) orelse return 0;
    defer control.end();
    const instance_lease = instance_map.beginDispatchTask(instance_id) orelse return 0;
    defer instance_map.endDispatchTask(instance_lease);

    var executed: usize = 0;
    while (true) {
        const task = instance_map.withInstanceReturn(instance_id, struct {
            pub fn call(_: @This(), inst: *instance_map.EngineInstance) ?NativeTask {
                inst.native_task_queue.mutex.lock();
                defer inst.native_task_queue.mutex.unlock();
                return inst.native_task_queue.takeFirst(struct {
                    fn pred(task: NativeTask) bool {
                        return task.debugger_control;
                    }
                }.pred);
            }
        }{}) orelse return executed;
        defer if (task.resources) |resources| resources.release(task.resource_kind, task.resource_bytes);
        if (task.thread_id_slot) |slot| slot.store(@import("../platform/io.zig").currentThreadId(), .seq_cst);
        {
            var owner_frame: TaskOwnerFrame = undefined;
            enterTaskOwnerFrame(&owner_frame, instance_id, task.owner);
            task.run(task.ctx);
            leaveTaskOwnerFrame(&owner_frame);
        }
        if (task.complete) |complete| complete(task.completion_ctx);
        executed += 1;
    }
}

pub const DispatchArg = union(enum) {
    string: []const u8,
    int32: i32,
    bool: bool,
};

/// Return only owned arguments. A failed QuickJS conversion also leaves an exception in the context.
pub fn createArgument(ctx: ActiveEngine.Context, arg: DispatchArg) ?ActiveEngine.Value {
    const value = switch (arg) {
        .string => |s| ActiveEngine.newStringVal(ctx, s),
        .int32 => |v| ActiveEngine.newInt32Val(ctx, v),
        .bool => |v| ActiveEngine.newBoolVal(ctx, v),
    };
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        if (ActiveEngine.jsIsException(value)) {
            backend.ActiveEngineModule.exception.clearPendingException(ctx);
            return null;
        }
    } else if (value == null) return null;
    return value;
}

pub fn callGlobalRetained(
    ctx: ActiveEngine.Context,
    name: [*:0]const u8,
    args: []const ActiveEngine.Value,
) ?ActiveEngine.Value {
    var execution = js_scheduler.beginContextExecution(ctx);
    if (!execution.admitted) return null;
    defer execution.end();
    return callGlobalInExecution(&execution, name, args);
}

fn callGlobalInExecution(
    execution: *const js_scheduler.ContextExecution,
    name: [*:0]const u8,
    args: []const ActiveEngine.Value,
) ?ActiveEngine.Value {
    const ctx = execution.ctx;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);

    const func = ActiveEngine.getPropertyVal(ctx, global, name) orelse return null;
    defer ActiveEngine.freeValue(ctx, func);

    if (!ActiveEngine.isFunction(ctx, func)) return null;

    const result = ActiveEngine.callFunction(ctx, func, global, args);
    if (execution.isClosing()) {
        if (result) |value| ActiveEngine.freeValue(ctx, value);
        return null;
    }
    return result;
}

pub fn callGlobalRetainedArgs(
    ctx: ActiveEngine.Context,
    name: [*:0]const u8,
    args: []const DispatchArg,
) ?ActiveEngine.Value {
    var execution = js_scheduler.beginContextExecution(ctx);
    if (!execution.admitted) return null;
    defer execution.end();
    return callGlobalArgsInExecution(&execution, name, args);
}

fn callGlobalArgsInExecution(
    execution: *const js_scheduler.ContextExecution,
    name: [*:0]const u8,
    args: []const DispatchArg,
) ?ActiveEngine.Value {
    const ctx = execution.ctx;
    var stack_args: [8]ActiveEngine.Value = undefined;
    const needs_heap = args.len > stack_args.len;
    const js_args = if (needs_heap)
        execution.scratchAllocator().alloc(ActiveEngine.Value, args.len) catch return null
    else
        stack_args[0..args.len];
    defer if (needs_heap) execution.scratchAllocator().free(js_args);

    var initialized: usize = 0;
    defer for (js_args[0..initialized]) |arg| {
        ActiveEngine.freeValue(ctx, arg);
    };
    for (args) |arg| {
        js_args[initialized] = createArgument(ctx, arg) orelse return null;
        initialized += 1;
    }

    return callGlobalInExecution(execution, name, js_args);
}

pub fn emitGlobal(
    ctx: ActiveEngine.Context,
    name: [*:0]const u8,
    args: []const DispatchArg,
) bool {
    var execution = js_scheduler.beginContextExecution(ctx);
    if (!execution.admitted) return false;
    defer execution.end();
    const result = callGlobalArgsInExecution(&execution, name, args) orelse return false;
    ActiveEngine.freeValue(ctx, result);
    execution.checkpoint();
    return !execution.isClosing();
}

/// Internal per-instance turn hook used by the engine Driver. It drains native dispatch and TSFN work while preserving the scheduler's task and microtask boundaries.
///
/// Returns the total number of async calls dispatched. Idempotent and safe to call when there is nothing pending.
pub fn tickInstance(instance_id: i32) usize {
    var deferred_destroy: ?DeferredDestroyAction = null;
    defer if (deferred_destroy) |action| action.func(action.instance_id, action.generation);
    const engine_thread = @import("owner_admission.zig");
    const eval_lease = engine_thread.beginEval(instance_id);
    defer @import("../engine.zig").finishEvalEntry(instance_id, eval_lease);
    if (!eval_lease.allowed) return 0;
    if (!@import("js_scheduler.zig").allowsQueuedWork(instance_id)) return 0;
    var tick_frame: TaskOwnerFrame = undefined;
    enterTaskOwnerFrame(&tick_frame, instance_id, null);
    defer deferred_destroy = leaveTaskOwnerFrameDeferred(&tick_frame);
    var turn = DispatchTurn{ .instance_id = instance_id };
    _ = @import("js_scheduler.zig").runTurn(instance_id, .{
        .context = &turn,
        .prepare_native_events = DispatchTurn.prepareNativeEvents,
        .run_one_task = DispatchTurn.runOneSource,
        .checkpoint = DispatchTurn.checkpoint,
        .finish_task = DispatchTurn.finishTask,
    });
    // Session-close cleanup originates on transport threads. A failed task queue allocation must not leave the backend async hook armed forever, so every owner tick also consumes the persistent reconciliation bit.
    if (comptime @import("build_options").inspector) {
        @import("../inspector/root.zig").debugger_cdp.reconcilePendingAsyncDepthOnOwner(instance_id);
    }
    return @intFromBool(turn.ran);
}

const DispatchTurn = struct {
    instance_id: i32,
    ran: bool = false,
    task_budget_armed: bool = false,
    completion: ?TaskCompletion = null,

    fn self(context: ?*anyopaque) *DispatchTurn {
        return @ptrCast(@alignCast(context.?));
    }
    fn prepareNativeEvents(_: ?*anyopaque) void {}
    fn runOneSource(context: ?*anyopaque, source: @import("js_event_loop").Scheduler.TaskSource) bool {
        const turn = self(context);
        const budget_armed = @import("runtime_control.zig").beginExecutionBudget(turn.instance_id);
        turn.ran = switch (source) {
            .native_dispatch => runOneTask(turn.instance_id, &turn.completion),
            .tsfn => tsfn.runOne(turn.instance_id),
            .host_script, .timer => false,
        };
        if (turn.ran) {
            turn.task_budget_armed = budget_armed;
        } else if (budget_armed) @import("runtime_control.zig").endExecutionBudget(turn.instance_id);
        return turn.ran;
    }
    fn checkpoint(context: ?*anyopaque) void {
        const turn = self(context);
        @import("js_scheduler.zig").checkpointInstance(turn.instance_id);
    }
    fn finishTask(context: ?*anyopaque) void {
        const turn = self(context);
        if (turn.task_budget_armed) {
            turn.task_budget_armed = false;
            @import("runtime_control.zig").endExecutionBudget(turn.instance_id);
        }
        if (turn.completion) |*completion| completion.finish();
    }
};
