//! Owner-thread admission, evaluation leases, loop scopes, buffer borrow guards, and teardown gating for engine instances.

const std = @import("std");
const builtin = @import("builtin");

threadlocal var tl_borrow_top: ?*BufferBorrowGuard = null;

pub const BufferBorrowGuard = struct {
    instance_id: i32,
    prev: ?*BufferBorrowGuard = null,

    pub fn enter(self: *BufferBorrowGuard) void {
        self.prev = tl_borrow_top;
        tl_borrow_top = self;
    }

    pub fn exit(self: *BufferBorrowGuard) void {
        tl_borrow_top = self.prev;
    }
};

pub inline fn isBufferBorrowActive(instance_id: i32) bool {
    const top = tl_borrow_top orelse return false;
    return isBufferBorrowActiveSlow(top, instance_id);
}

noinline fn isBufferBorrowActiveSlow(top: *BufferBorrowGuard, instance_id: i32) bool {
    var cur: ?*BufferBorrowGuard = top;
    while (cur) |node| : (cur = node.prev) {
        if (node.instance_id == instance_id) return true;
    }
    return false;
}

const backend = @import("../backend.zig");
const engine = @import("../engine.zig");
const debugger_mod = @import("../inspector/debugger.zig");
const host_value = @import("../abi/host_value.zig");
const instance_map = @import("instance_map.zig");
const sync = @import("zev");
const teardown_gate = @import("teardown_gate.zig");
const destroy_gate = @import("destroy_gate.zig");
const state_admission_hook = @import("state_admission_hook.zig");
const thread_value = @import("engine_thread_value.zig");
const thread_wait = @import("engine_thread_wait.zig");
const turn_directory = @import("turn_directory.zig");

const destroyGate = destroy_gate.destroyGate;
const lockDestroyGate = destroy_gate.lockDestroyGate;
const unlockDestroyGate = destroy_gate.unlockDestroyGate;
pub const destroyGateWaitersForTesting = destroy_gate.destroyGateWaitersForTesting;

pub const status_ok = thread_value.status_ok;
pub const status_timeout = thread_value.status_timeout;
pub const status_destroyed = thread_value.status_destroyed;
pub const status_exception = thread_value.status_exception;
pub const status_invalid = thread_value.status_invalid;
pub const status_out_of_memory = thread_value.status_out_of_memory;
const writeEval = thread_value.writeEval;
const waitBrief = thread_wait.waitBrief;

const DestroyOwner = enum(u8) { none, external };

pub const DestroyGateLease = teardown_gate.DestroyGateLease;
pub const TeardownOwnerLease = teardown_gate.TeardownOwnerLease;
pub const enterTeardownOwner = teardown_gate.enterTeardownOwner;
pub const leaveTeardownOwner = teardown_gate.leaveTeardownOwner;
pub const isTeardownOwnerThread = teardown_gate.isTeardownOwnerThread;
pub const isTeardownOwnerInstance = teardown_gate.isTeardownOwnerInstance;
pub const lockDestroyGateForGeneration = teardown_gate.lockDestroyGateForGeneration;
pub const unlockGenerationDestroyGate = teardown_gate.unlockGenerationDestroyGate;
pub const isDestroying = teardown_gate.isDestroying;
pub const isDestroyingGeneration = teardown_gate.isDestroyingGeneration;
pub const setStateAdmissionHookForTesting = state_admission_hook.setForTesting;

const State = struct {
    instance_id: i32,
    generation: u64,
    queue_mu: sync.Mutex = .{},
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// A direct eval callback requested destruction of this instance. The owning eval entry consumes this after the outermost JS stack unwinds.
    deferred_eval_destroy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Exactly one teardown path owns this State and its runtime. This claim uses no allocation, so OOM cannot strand destroy waiters.
    destroy_owner: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(DestroyOwner.none)),
    release_hook_for_testing: ?*const fn (?*anyopaque) void = null,
    release_hook_data_for_testing: ?*anyopaque = null,
    refs_drain_hook_for_testing: ?*const fn (?*anyopaque) void = null,
    refs_drain_hook_data_for_testing: ?*anyopaque = null,
    /// Serializes evaluations on this instance across host threads.
    external_eval_mu: sync.Mutex = .{},
    external_eval_owner: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    external_eval_depth: u32 = 0,
    exclusive_eval: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Public event-loop calls hold an owner inside a blocking wait. Track their nested scope and owner.
    loop_scope_mu: sync.Mutex = .{},
    loop_scope_wake: sync.Condition = .init,
    loop_scope_depth: usize = 0,
    loop_scope_owner: u64 = 0,
    loop_scope_closing: bool = false,
    wake: sync.Condition = .init,
};

var g_mu: sync.Mutex = .{};
var g_wake: sync.Condition = .init;
var g_states: std.AutoHashMap(i32, *State) = std.AutoHashMap(i32, *State).init(std.heap.c_allocator);

fn claimDestroyOwner(state: *State, owner: DestroyOwner) bool {
    return state.destroy_owner.cmpxchgStrong(
        @backingInt(DestroyOwner.none),
        @backingInt(owner),
        .seq_cst,
        .seq_cst,
    ) == null;
}

threadlocal var tl_current_tid: u64 = 0;

pub inline fn currentThreadIdFast() u64 {
    const cached = tl_current_tid;
    if (cached != 0) return cached;
    const tid: u64 = @intCast(std.Thread.getCurrentId());
    tl_current_tid = tid;
    return tid;
}

fn currentThreadId() u64 {
    return currentThreadIdFast();
}

pub const InstanceThreadState = State;

pub fn leaseStatePtr(lease: EvalLease) ?*State {
    return lease.state;
}

pub fn canUseFastFrame(state: *const State) bool {
    return !state.exclusive_eval.load(.acquire) and !teardownClaimed(state);
}

pub fn threadStateForFastPath(instance_id: i32) ?*State {
    g_mu.lock();
    defer g_mu.unlock();
    return g_states.get(instance_id);
}

fn teardownClaimed(state: *const State) bool {
    return state.destroy_owner.load(.seq_cst) != @backingInt(DestroyOwner.none);
}

fn retain(instance_id: i32) ?*State {
    g_mu.lock();
    defer g_mu.unlock();
    const state = g_states.get(instance_id) orelse return null;
    _ = state.refs.fetchAdd(1, .seq_cst);
    return state;
}

fn release(state: *State) void {
    // Teardown rechecks `refs` while holding queue_mu. Keep the final decrement and its wake under that same lock so it cannot free State while the last releaser is still publishing the zero-ref transition.
    state.queue_mu.lock();
    defer state.queue_mu.unlock();
    const prev = state.refs.fetchSub(1, .seq_cst);
    if (prev == 1) {
        if (state.release_hook_for_testing) |hook| hook(state.release_hook_data_for_testing);
        notifyLocked(state);
    }
}

const StateError = error{ InstanceNotFound, OutOfMemory };

threadlocal var fail_next_state_allocation_for_testing = false;
pub fn failNextStateAllocationForTesting() void {
    if (builtin.is_test) fail_next_state_allocation_for_testing = true;
}

fn ensureState(instance_id: i32, generation: u64) StateError!*State {
    g_mu.lock();
    if (g_states.get(instance_id)) |existing| {
        if (existing.generation == generation) {
            _ = existing.refs.fetchAdd(1, .seq_cst);
            g_mu.unlock();
            return existing;
        }
        _ = g_states.remove(instance_id);
        g_mu.unlock();
        thread_wait.waitRefsDrain(existing, builtin.is_test);
        deinitStateSynchronization(existing);
        std.heap.c_allocator.destroy(existing);
        return ensureState(instance_id, generation);
    }
    if (builtin.is_test and fail_next_state_allocation_for_testing) {
        fail_next_state_allocation_for_testing = false;
        g_mu.unlock();
        return error.OutOfMemory;
    }
    const state = std.heap.c_allocator.create(State) catch {
        g_mu.unlock();
        return error.OutOfMemory;
    };
    state.* = .{
        .instance_id = instance_id,
        .generation = generation,
    };
    g_states.put(instance_id, state) catch {
        g_mu.unlock();
        deinitStateSynchronization(state);
        std.heap.c_allocator.destroy(state);
        return error.OutOfMemory;
    };
    _ = state.refs.fetchAdd(1, .seq_cst);
    g_mu.unlock();
    return state;
}

fn retainOrEnsureState(instance_id: i32) StateError!*State {
    if (retain(instance_id)) |state| {
        if (instance_map.generationOf(instance_id) == state.generation) return state;
        release(state);
    }
    const control = instance_map.beginControlPlane(instance_id) orelse return error.InstanceNotFound;
    defer control.end();
    const gate = destroyGate(instance_id);
    var gate_lease: DestroyGateLease = undefined;
    lockDestroyGate(gate, &gate_lease);
    defer unlockDestroyGate(&gate_lease);
    return ensureState(instance_id, control.inst.generation);
}

fn detach(instance_id: i32) ?*State {
    g_mu.lock();
    defer g_mu.unlock();
    const kv = g_states.fetchRemove(instance_id) orelse return null;
    return kv.value;
}

pub fn setRefsDrainHookForTesting(instance_id: i32, hook: ?*const fn (?*anyopaque) void, data: ?*anyopaque) bool {
    if (!builtin.is_test) return false;
    const state = retain(instance_id) orelse return false;
    defer release(state);
    state.queue_mu.lock();
    state.refs_drain_hook_for_testing = hook;
    state.refs_drain_hook_data_for_testing = data;
    state.queue_mu.unlock();
    return true;
}

pub fn exclusiveEvalForTesting(instance_id: i32) bool {
    if (!builtin.is_test) return false;
    const state = retain(instance_id) orelse return false;
    defer release(state);
    return state.exclusive_eval.load(.seq_cst);
}

/// Static error used when eval is refused. Not heap-owned.
pub const foreign_eval_err: []const u8 = "cannot eval from a thread other than the engine thread";

pub const EvalFailure = enum { none, out_of_memory };

pub const EvalLease = struct {
    allowed: bool = true,
    failure: EvalFailure = .none,
    state: ?*State = null,
    generation: u64 = 0,
    gated: bool = false,
    outermost: bool = false,
    exclusive: bool = false,
    tls_slot: u8 = 0,
    tracked_eval: bool = false,
    turn_exclusive: bool = false,
    turn_exclusive_gen: u64 = 0,
};

pub const FastEvalNode = struct {
    instance_id: i32,
    prev: ?*FastEvalNode,
};

threadlocal var tl_fast_eval_head: ?*FastEvalNode = null;

pub inline fn pushFastEval(node: *FastEvalNode, instance_id: i32) bool {
    const outermost = !isEvalActiveOnCurrentThread(instance_id);
    node.* = .{ .instance_id = instance_id, .prev = tl_fast_eval_head };
    tl_fast_eval_head = node;
    return outermost;
}

pub inline fn popFastEval(node: *FastEvalNode) void {
    tl_fast_eval_head = node.prev;
}

pub inline fn hasFastEvalOnCurrentThread(instance_id: i32) bool {
    var cur = tl_fast_eval_head;
    while (cur) |node| : (cur = node.prev) {
        if (node.instance_id == instance_id) return true;
    }
    return false;
}

const EvalDepth = struct {
    instance_id: i32 = 0,
    depth: u32 = 0,
};

threadlocal var tls_eval_depths: [64]EvalDepth = @splat(.{});
threadlocal var tl_slow_eval_count: u32 = 0;

fn registerEval(instance_id: i32) ?u8 {
    if (tl_slow_eval_count == 0) {
        tls_eval_depths[0] = .{ .instance_id = instance_id, .depth = 1 };
        tl_slow_eval_count = 1;
        return 0;
    }
    var free_slot: ?usize = null;
    for (&tls_eval_depths, 0..) |*entry, index| {
        if (entry.depth != 0 and entry.instance_id == instance_id) {
            entry.depth += 1;
            tl_slow_eval_count += 1;
            return @intCast(index);
        }
        if (entry.depth == 0 and free_slot == null) free_slot = index;
    }
    const index = free_slot orelse return null;
    tls_eval_depths[index] = .{ .instance_id = instance_id, .depth = 1 };
    tl_slow_eval_count += 1;
    return @intCast(index);
}

fn unregisterEval(lease: EvalLease) bool {
    if (!lease.tracked_eval) return false;
    const entry = &tls_eval_depths[lease.tls_slot];
    std.debug.assert(entry.instance_id == lease.state.?.instance_id and entry.depth > 0);
    std.debug.assert(tl_slow_eval_count > 0);
    tl_slow_eval_count -= 1;
    entry.depth -= 1;
    if (entry.depth == 0) {
        entry.instance_id = 0;
        return true;
    }
    return false;
}

/// True while this thread is inside a JS API entry for the given instance, including all nested eval/capture calls. Engine destruction uses this to defer freeing a runtime from inside a native callback.
pub fn isEvalActiveOnCurrentThread(instance_id: i32) bool {
    if (hasFastEvalOnCurrentThread(instance_id)) return true;
    if (tl_slow_eval_count == 0) return false;
    for (tls_eval_depths) |entry| {
        if (entry.depth != 0 and entry.instance_id == instance_id) return true;
    }
    return false;
}

/// Invoke `cb` once per distinct instance with an active eval frame on this thread.
pub fn forEachEvalActiveOnCurrentThread(cb: *const fn (i32) void) void {
    var seen: [64]i32 = undefined;
    var n: usize = 0;
    var fast_cur = tl_fast_eval_head;
    while (fast_cur) |node| : (fast_cur = node.prev) {
        var dup = false;
        for (seen[0..n]) |id| {
            if (id == node.instance_id) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (n < seen.len) {
            seen[n] = node.instance_id;
            n += 1;
        }
        cb(node.instance_id);
    }
    for (tls_eval_depths) |entry| {
        if (entry.depth == 0) continue;
        var dup = false;
        for (seen[0..n]) |id| {
            if (id == entry.instance_id) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (n < seen.len) {
            seen[n] = entry.instance_id;
            n += 1;
        }
        cb(entry.instance_id);
    }
}

/// Mark teardown requested by a native callback inside this thread's eval. The per-instance bit survives nested evals for other instances and is consumed only when the owning outermost lease exits.
pub fn requestDeferredEvalDestroy(instance_id: i32) bool {
    const state = retain(instance_id) orelse return false;
    state.deferred_eval_destroy.store(true, .seq_cst);
    _ = @import("runtime_control.zig").requestStopInterrupt(instance_id);
    state.loop_scope_mu.lock();
    const loop_owner = if (state.loop_scope_depth == 0) null else state.loop_scope_owner;
    state.loop_scope_mu.unlock();
    if (loop_owner) |owner| {
        if (owner == currentThreadId()) {
            engine.stopEventLoop(instance_id);
        } else {
            engine.wakeAsync(instance_id);
        }
    }
    release(state);
    return true;
}

pub const LoopScope = struct {
    state: ?*State = null,
    allowed: bool = false,
};

/// Register the thread currently executing a blocking event-loop call. Scopes nest on the same owner and are released before their enclosing eval lease.
pub fn beginLoopScope(lease: EvalLease) LoopScope {
    if (!lease.allowed) return .{};
    const state = lease.state orelse return .{};
    const owner = currentThreadId();
    state.loop_scope_mu.lock();
    if (state.loop_scope_closing or instance_map.isTeardownPending(state.instance_id)) {
        state.loop_scope_mu.unlock();
        return .{};
    }
    if (state.loop_scope_depth == 0) {
        state.loop_scope_owner = owner;
    } else {
        std.debug.assert(state.loop_scope_owner == owner);
    }
    state.loop_scope_depth += 1;
    state.loop_scope_mu.unlock();
    return .{ .state = state, .allowed = true };
}

pub fn endLoopScope(scope: LoopScope) void {
    if (!scope.allowed) return;
    const state = scope.state orelse return;
    state.loop_scope_mu.lock();
    std.debug.assert(state.loop_scope_depth != 0);
    std.debug.assert(state.loop_scope_owner == currentThreadId());
    state.loop_scope_depth -= 1;
    if (state.loop_scope_depth == 0) state.loop_scope_owner = 0;
    state.loop_scope_wake.broadcast();
    state.loop_scope_mu.unlock();
}

fn closeLoopScopesAndWait(state: *State) void {
    state.loop_scope_mu.lock();
    state.loop_scope_closing = true;
    while (state.loop_scope_depth != 0) {
        state.loop_scope_wake.wait(&state.loop_scope_mu);
    }
    state.loop_scope_mu.unlock();
}

/// Acquire permission to enter a context. Nested evals from the current lease owner remain legal.
pub fn beginEval(instance_id: i32) EvalLease {
    return beginEvalForGeneration(instance_id, null);
}

pub fn beginEvalForGeneration(instance_id: i32, expected_generation: ?u64) EvalLease {
    if (instance_map.isTeardownPending(instance_id)) return .{ .allowed = false };
    const state = retainOrEnsureState(instance_id) catch |err| return switch (err) {
        error.InstanceNotFound => .{ .allowed = false },
        error.OutOfMemory => .{ .allowed = false, .failure = .out_of_memory },
    };

    if (instance_map.generationOf(instance_id) != state.generation) {
        release(state);
        return .{ .allowed = false };
    }
    if (expected_generation) |expected| {
        if (expected != state.generation) {
            release(state);
            return .{ .allowed = false };
        }
    }

    if (instance_map.isTeardownPending(instance_id) or teardownClaimed(state)) {
        release(state);
        return .{ .allowed = false };
    }

    const thread_id = currentThreadId();
    if (state.exclusive_eval.load(.seq_cst)) {
        release(state);
        return .{ .allowed = false };
    }

    const needs_gate = !hasFastEvalOnCurrentThread(instance_id);
    var outermost = false;
    var gated = false;
    var turn_exclusive = false;
    if (needs_gate) {
        if (state.external_eval_owner.load(.seq_cst) == thread_id) {
            state.external_eval_depth += 1;
            gated = true;
        } else {
            // Drain fast turns BEFORE locking external_eval_mu so a fast-turn callback calling evaluate() cannot form an AB-BA deadlock.
            turn_exclusive = turn_directory.enterExclusiveWait(instance_id, state.generation, thread_id);
            state.external_eval_mu.lock();
            if (state.exclusive_eval.load(.seq_cst) or
                teardownClaimed(state) or
                instance_map.isTeardownPending(instance_id))
            {
                state.external_eval_mu.unlock();
                if (turn_exclusive) turn_directory.leaveExclusive(instance_id, state.generation);
                release(state);
                return .{ .allowed = false };
            }
            state.external_eval_owner.store(thread_id, .seq_cst);
            state.external_eval_depth = 1;
            gated = true;
            outermost = true;
        }
    }

    if (instance_map.isTeardownPending(instance_id)) {
        if (gated) {
            state.external_eval_depth -= 1;
            if (outermost) {
                if (turn_exclusive) turn_directory.leaveExclusive(instance_id, state.generation);
                state.external_eval_owner.store(0, .seq_cst);
                state.external_eval_mu.unlock();
            }
        }
        release(state);
        return .{ .allowed = false };
    }

    const tls_slot = registerEval(instance_id) orelse {
        if (gated) {
            state.external_eval_depth -= 1;
            if (outermost) {
                if (turn_exclusive) turn_directory.leaveExclusive(instance_id, state.generation);
                state.external_eval_owner.store(0, .seq_cst);
                state.external_eval_mu.unlock();
            }
        }
        release(state);
        return .{ .allowed = false };
    };
    const lease: EvalLease = .{
        .state = state,
        .generation = state.generation,
        .gated = gated,
        .outermost = outermost,
        .tls_slot = tls_slot,
        .tracked_eval = true,
        .turn_exclusive = turn_exclusive,
        .turn_exclusive_gen = state.generation,
    };
    if (comptime @import("build_options").inspector) {
        if (@import("../inspector/root.zig").state.hasPendingAsyncDepthReconciliation()) {
            @import("../inspector/root.zig").debugger_cdp.reconcilePendingAsyncDepthOnOwner(instance_id);
        }
    }
    return lease;
}

pub fn endEval(lease: EvalLease) void {
    _ = endEvalAndTakeDeferred(lease);
}

/// End a JS entry and report whether it consumed a deferred destroy request after leaving this instance's outermost active eval frame.
pub fn endEvalAndTakeDeferred(lease: EvalLease) ?u64 {
    const state = lease.state orelse return null;
    const removed_from_tls = unregisterEval(lease);
    const outermost_eval = removed_from_tls and !hasFastEvalOnCurrentThread(state.instance_id);
    if (lease.exclusive) {
        state.exclusive_eval.store(false, .seq_cst);
        if (lease.turn_exclusive) turn_directory.leaveExclusive(state.instance_id, lease.turn_exclusive_gen);
        state.external_eval_mu.unlock();
    } else if (lease.gated) {
        state.external_eval_depth -= 1;
        if (lease.outermost) {
            if (lease.turn_exclusive) turn_directory.leaveExclusive(state.instance_id, lease.turn_exclusive_gen);
            state.external_eval_owner.store(0, .seq_cst);
            state.external_eval_mu.unlock();
        }
    }
    const destroy_after_unwind = outermost_eval and state.deferred_eval_destroy.swap(false, .seq_cst);
    const generation = state.generation;
    release(state);
    return if (destroy_after_unwind) generation else null;
}

/// Read-only observation for an admitted lease. Callers use this to avoid scheduling another checkpoint after the same outer evaluation requested deferred teardown.
pub fn deferredDestroyRequested(lease: EvalLease) bool {
    const state = lease.state orelse return false;
    return state.deferred_eval_destroy.load(.seq_cst);
}

pub const TypedEvalEntry = struct {
    instance_id: i32,
    lease: EvalLease,
    result: ?@import("../script/typed_eval.zig").Result,
    execution: ?@import("js_scheduler.zig").Execution = null,

    pub fn finish(self: *TypedEvalEntry) bool {
        if (self.execution) |value| {
            var guard = value;
            @import("js_scheduler.zig").checkpointInstanceAfterExecution(&guard);
        }
        const generation = endEvalAndTakeDeferred(self.lease) orelse return false;
        engine.destroyForGeneration(self.instance_id, generation);
        return true;
    }
};

pub fn beginTypedEval(instance_id: i32, script: []const u8, filename: []const u8) ?TypedEvalEntry {
    if (instance_map.getPtrs(instance_id) == null) return null;
    const lease = beginEval(instance_id);
    if (!lease.allowed) return .{ .instance_id = instance_id, .lease = lease, .result = null };
    const ptrs = instance_map.getPtrs(instance_id) orelse return .{ .instance_id = instance_id, .lease = lease, .result = null };
    @import("../inspector/root.zig").drainRetired(instance_id);
    debugger_mod.noteScript(instance_id, filename, script);
    debugger_mod.clearExceptionHold(instance_id);
    const execution = @import("js_scheduler.zig").beginExecution(instance_id) orelse return .{ .instance_id = instance_id, .lease = lease, .result = null };
    return .{
        .instance_id = instance_id,
        .lease = lease,
        .result = @import("../script/typed_eval.zig").evaluate(ptrs.ctx, script, filename, "", ""),
        .execution = execution,
    };
}

/// Acquire exclusive access before teardown touches JS-owned values.
pub fn beginExclusiveTeardown(instance_id: i32) EvalLease {
    const state = retainOrEnsureState(instance_id) catch return .{};
    if (teardownClaimed(state)) {
        release(state);
        return .{ .allowed = false };
    }
    const thread_id = currentThreadId();
    if (state.external_eval_owner.load(.seq_cst) == thread_id or hasFastEvalOnCurrentThread(instance_id)) {
        return .{ .state = state };
    }

    state.exclusive_eval.store(true, .seq_cst);
    const turn_exclusive = turn_directory.enterExclusiveWait(instance_id, state.generation, null);
    state.external_eval_mu.lock();
    return .{
        .state = state,
        .gated = true,
        .outermost = true,
        .exclusive = true,
        .turn_exclusive = turn_exclusive,
        .turn_exclusive_gen = state.generation,
    };
}

/// `weakcb` installs this so `processPendingJobs` can run deferred finalizers without a container-level import cycle.
var deferred_drain_mu: sync.Mutex = .{};
var deferred_drain: ?*const fn (instance_id: i32, generation: u64) void = null;
var deferred_pending_count = std.atomic.Value(usize).init(0);

pub fn setDeferredDrain(f: *const fn (instance_id: i32, generation: u64) void) void {
    deferred_drain_mu.lock();
    defer deferred_drain_mu.unlock();
    deferred_drain = f;
}

pub fn noteDeferredQueued() void {
    _ = deferred_pending_count.fetchAdd(1, .release);
}

pub fn noteDeferredConsumed() void {
    _ = deferred_pending_count.fetchSub(1, .release);
}

pub fn hasPendingDeferredDrain() bool {
    return deferred_pending_count.load(.acquire) != 0;
}

pub fn runDeferredDrain(instance_id: i32) void {
    if (!hasPendingDeferredDrain()) return;
    const generation = instance_map.generationOf(instance_id) orelse return;
    runDeferredDrainGeneration(instance_id, generation);
}

pub fn runDeferredDrainGeneration(instance_id: i32, generation: u64) void {
    if (!hasPendingDeferredDrain()) return;
    deferred_drain_mu.lock();
    const f = deferred_drain;
    deferred_drain_mu.unlock();
    if (f) |cb| cb(instance_id, generation);
}

pub fn freeRuntimeArmedForGeneration(instance_id: i32, generation: u64) void {
    const previous = teardown_gate.enterGenerationDestroy(instance_id, generation);
    defer teardown_gate.leaveGenerationDestroy(previous);
    if (!engine.tryDestroyRuntimeForGeneration(instance_id, generation)) return;
    // Finalizers may have enqueued deferred work while the runtime was already going away. Drop it; the context is gone, so it must not run JS.
    runDeferredDrainGeneration(instance_id, generation);
}

pub fn evalBytes(
    instance_id: i32,
    src: []const u8,
    filename: []const u8,
    out_result: *?[*:0]u8,
    out_error: *?[*:0]u8,
) c_int {
    out_result.* = null;
    out_error.* = null;
    if (instance_map.getPtrs(instance_id) == null) return status_invalid;
    const result = engine.evalScript(instance_id, src, filename);
    return writeEval(result, out_result, out_error);
}

pub fn hostInstall(
    instance_id: i32,
    name: []const u8,
    func: host_value.HostFn,
    user_data: ?*anyopaque,
) bool {
    if (instance_map.getPtrs(instance_id) == null) return false;
    switch (backend.active_backend) {
        .quickjs, .quickjs_ng => return backend.ActiveEngineModule.host_abi.install(instance_id, name, func, user_data),
        .jsc => return @import("../backend/jsc/host_abi.zig").install(instance_id, name, func, user_data),
        .escargot, .hermes, .jsvm, .v8 => return @import("../abi/spike_host_abi.zig").install(instance_id, name, func, user_data),
    }
}

fn instanceStillLiveGeneration(instance_id: i32, generation: u64) bool {
    if (instance_map.generationOf(instance_id) == generation) return true;
    g_mu.lock();
    defer g_mu.unlock();
    const state = g_states.get(instance_id) orelse return false;
    return state.generation == generation;
}

pub fn waitGenerationGone(instance_id: i32, generation: u64) void {
    while (instanceStillLiveGeneration(instance_id, generation)) {
        g_mu.lock();
        waitBrief(&g_wake, &g_mu);
        g_mu.unlock();
    }
}

/// Wake blocked waiters and drop instance admission state before the event-loop waiter or JS runtime is torn down.
pub fn beforeDestroyGeneration(instance_id: i32, generation: u64) void {
    var gate_lease: DestroyGateLease = undefined;
    if (!lockDestroyGateForGeneration(instance_id, generation, &gate_lease)) return;
    const claim = instance_map.claimTeardownForGeneration(instance_id, generation);
    unlockGenerationDestroyGate(&gate_lease);
    switch (claim) {
        .stale => return,
        .already_claimed => {
            if (!isTeardownOwnerThread(instance_id, generation))
                waitGenerationGone(instance_id, generation);
            return;
        },
        .claimed => beforeDestroyClaimed(instance_id, generation),
    }
}

/// Finish teardown after the instance map has assigned this generation's unique teardown owner.
pub fn beforeDestroyClaimed(instance_id: i32, generation: u64) void {
    if (instance_map.generationOf(instance_id) != generation) return;
    const state = retain(instance_id) orelse {
        var owner_lease: TeardownOwnerLease = undefined;
        enterTeardownOwner(&owner_lease, instance_id, generation);
        defer leaveTeardownOwner(&owner_lease);
        instance_map.waitForControlOps(instance_id);
        turn_directory.waitAndClearOnDestroy(instance_id, generation);
        releaseHostBindings(instance_id);
        freeRuntimeArmedForGeneration(instance_id, generation);
        return;
    };
    if (state.generation != generation) {
        release(state);
        return;
    }
    finishBeforeDestroyClaimed(instance_id, generation, state);
}

fn finishBeforeDestroyClaimed(instance_id: i32, generation: u64, state: *State) void {
    var owner_lease: TeardownOwnerLease = undefined;
    enterTeardownOwner(&owner_lease, instance_id, generation);
    defer leaveTeardownOwner(&owner_lease);
    instance_map.waitForControlOps(instance_id);
    _ = @import("runtime_control.zig").requestTeardownInterrupt(instance_id, generation);
    if (!claimDestroyOwner(state, .external)) {
        release(state);
        waitGenerationGone(instance_id, generation);
        return;
    }
    state.stopping.store(true, .seq_cst);
    engine.wakeAsync(state.instance_id);
    notify(state);
    closeLoopScopesAndWait(state);

    const detached = detach(instance_id);
    release(state);
    const owned = detached orelse {
        waitGenerationGone(instance_id, generation);
        return;
    };
    if (owned != state) {
        waitGenerationGone(instance_id, generation);
        return;
    }
    turn_directory.waitAndClearOnDestroy(instance_id, generation);
    thread_wait.waitRefsDrain(owned, builtin.is_test);
    deinitStateSynchronization(owned);
    std.heap.c_allocator.destroy(owned);
    releaseHostBindings(instance_id);
    freeRuntimeArmedForGeneration(instance_id, generation);
    notifyGlobal();
}

pub fn beforeDestroy(instance_id: i32) void {
    if (instance_map.generationOf(instance_id)) |generation| {
        beforeDestroyGeneration(instance_id, generation);
        return;
    }
    g_mu.lock();
    const state = g_states.get(instance_id) orelse {
        g_mu.unlock();
        return;
    };
    const generation = state.generation;
    g_mu.unlock();
    waitGenerationGone(instance_id, generation);
}

fn releaseHostBindings(instance_id: i32) void {
    switch (backend.active_backend) {
        .quickjs, .quickjs_ng => backend.ActiveEngineModule.host_abi.releaseInstance(instance_id),
        .jsc => @import("../backend/jsc/host_abi.zig").releaseInstance(instance_id),
        .escargot, .hermes, .jsvm, .v8 => @import("../abi/spike_host_abi.zig").releaseInstance(instance_id),
    }
}

/// Called on the loop thread from the instance async callback.
pub fn onLoopAsync(instance_id: i32) void {
    const state = retain(instance_id) orelse return;
    defer release(state);
    state.loop_scope_mu.lock();
    const is_loop_owner = state.loop_scope_depth != 0 and state.loop_scope_owner == currentThreadId();
    state.loop_scope_mu.unlock();
    if (!is_loop_owner) return;
    const deferred_destroy = state.deferred_eval_destroy.load(.seq_cst);
    const shutdown_requested = state.stopping.load(.seq_cst);
    if (deferred_destroy or shutdown_requested) {
        engine.stopEventLoop(instance_id);
    }
}

fn deinitStateSynchronization(state: *State) void {
    state.loop_scope_wake.deinit();
    state.wake.deinit();
    state.loop_scope_mu.deinit();
    state.external_eval_mu.deinit();
    state.queue_mu.deinit();
}

fn notifyLocked(state: *State) void {
    state.wake.broadcast();
}

fn notify(state: *State) void {
    state.queue_mu.lock();
    defer state.queue_mu.unlock();
    notifyLocked(state);
}

fn notifyGlobal() void {
    g_mu.lock();
    defer g_mu.unlock();
    g_wake.broadcast();
}

test "last state release holds the drain mutex through notification" {
    const testing = std.testing;
    const Probe = struct {
        entered: std.atomic.Value(bool) = .init(false),
        continue_release: std.atomic.Value(bool) = .init(false),

        fn pause(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.entered.store(true, .seq_cst);
            while (!self.continue_release.load(.seq_cst)) std.atomic.spinLoopHint();
        }

        fn dropRef(state: *State) void {
            release(state);
        }
    };

    var state = State{
        .instance_id = -1,
        .generation = 0,
    };
    defer deinitStateSynchronization(&state);
    state.refs.store(1, .seq_cst);

    var probe = Probe{};
    state.release_hook_for_testing = &Probe.pause;
    state.release_hook_data_for_testing = &probe;

    var thread: ?std.Thread = try std.Thread.spawn(.{}, Probe.dropRef, .{&state});
    defer if (thread) |release_thread| {
        probe.continue_release.store(true, .seq_cst);
        release_thread.join();
    };
    while (!probe.entered.load(.seq_cst)) std.atomic.spinLoopHint();

    const acquired_drain_mutex = state.queue_mu.tryLock();
    if (acquired_drain_mutex) state.queue_mu.unlock();
    try testing.expect(!acquired_drain_mutex);

    probe.continue_release.store(true, .seq_cst);
    thread.?.join();
    thread = null;
    thread_wait.waitRefsDrain(&state, builtin.is_test);
    try testing.expectEqual(@as(u32, 0), state.refs.load(.seq_cst));
}
