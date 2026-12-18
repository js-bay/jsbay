//! Direct generation-fenced Turn gate in static .bss storage without extra cross-module wrapper structs.
//!
//! Slots live in statically allocated memory so atomic gate bits serve as both reference counter and condition wakeup coordinate across generation lifetimes without use-after-free when engine state or runtimes are destroyed.

const std = @import("std");
const sync = @import("zev");
const backend = @import("../backend.zig");
const instance_map = @import("instance_map.zig");
const engine_thread = @import("engine_thread.zig");

const ActiveEngine = backend.ActiveEngine;

pub const DIRECT_CAP: usize = 8192;

const REFS_MASK: u64 = 0x00FF_FFFF;
const MAX_REFS: u64 = 0x00FF_FFFE;
pub const BIT_FAST_READY: u64 = 1 << 24;
pub const BIT_CLOSING: u64 = 1 << 25;
pub const BIT_THREAD_ACTIVE: u64 = 1 << 26;
pub const BIT_EXCLUSIVE: u64 = 1 << 27;
const BIT_WAITER: u64 = 1 << 28;
const EPOCH_SHIFT: u6 = 29;
const EPOCH_UNIT: u64 = 1 << EPOCH_SHIFT;
const EPOCH_MASK: u64 = ~((@as(u64, 1) << EPOCH_SHIFT) - 1);

const FAST_ELIGIBLE_MASK: u64 = BIT_FAST_READY | BIT_CLOSING | BIT_THREAD_ACTIVE | BIT_EXCLUSIVE;

const Slot = struct {
    gate: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    inst: ?*instance_map.EngineInstance = null,
    state: ?*engine_thread.InstanceThreadState = null,
    ctx: ActiveEngine.Context = undefined,
    qjs_exec_state: ?*anyopaque = null,
    generation: u64 = 0,
    owner_tid: u64 = 0,
    exclusive_depth: u32 = 0,
    restore_fast_on_leave: bool = false,
};

pub const FastTurnLease = struct {
    slot: *Slot,
    inst: *instance_map.EngineInstance,
    state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    qjs_exec_state: ?*anyopaque,
    generation: u64,

    pub inline fn release(self: FastTurnLease) void {
        releaseSlotRaw(self.slot);
    }
};

var slots: [DIRECT_CAP]Slot align(64) = @splat(.{});
var pub_mu: sync.Mutex = .{};
var pub_cond: sync.Condition = .init;

inline fn releaseSlotRaw(slot: *Slot) void {
    const old = slot.gate.fetchSub(1, .acq_rel);
    if ((old & BIT_WAITER) != 0 and (old & REFS_MASK) == 1) {
        wakeWaitersSlow(slot);
    }
}

noinline fn wakeWaitersSlow(slot: *Slot) void {
    pub_mu.lock();
    defer pub_mu.unlock();
    var cur = slot.gate.load(.acquire);
    while ((cur & REFS_MASK) == 0 and (cur & BIT_WAITER) != 0) {
        if (slot.gate.cmpxchgWeak(cur, cur & ~BIT_WAITER, .acq_rel, .monotonic)) |actual| {
            cur = actual;
        } else {
            break;
        }
    }
    pub_cond.broadcast();
}

fn waitRefsZeroLocked(slot: *Slot, generation: u64) void {
    while (slot.generation == generation) {
        var g = slot.gate.load(.acquire);
        if ((g & REFS_MASK) == 0) return;
        if ((g & BIT_WAITER) == 0) {
            if (slot.gate.cmpxchgWeak(g, g | BIT_WAITER, .acq_rel, .monotonic)) |actual| {
                g = actual;
                continue;
            }
        }
        pub_cond.wait(&pub_mu);
    }
}

fn canRestoreFast(slot: *const Slot, generation: u64) bool {
    const inst = slot.inst orelse return false;
    const state = slot.state orelse return false;
    return (inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_TEARDOWN) == 0 and
        inst.generation == generation and
        !state.started.load(.seq_cst) and
        !state.running.load(.seq_cst) and
        !state.exclusive_eval.load(.seq_cst);
}

/// Publish direct fast-path metadata for an admitted pre-start primary-backend instance once its state and context are ready.
pub fn noteFastReady(
    id: i32,
    inst: *instance_map.EngineInstance,
    state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    qjs_exec_state: ?*anyopaque,
    owner_tid: u64,
) void {
    if (id < 0 or id >= DIRECT_CAP or owner_tid == 0) return;
    if (!inst.isPrimaryBackend()) return;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        if (qjs_exec_state == null) return;
    }
    const slot = &slots[@intCast(id)];
    const generation = inst.generation;
    pub_mu.lock();
    defer pub_mu.unlock();
    if ((inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or
        inst.generation != state.generation or
        state.started.load(.seq_cst) or
        state.running.load(.seq_cst) or
        state.exclusive_eval.load(.seq_cst))
    {
        return;
    }

    const cur = slot.gate.load(.acquire);
    if (slot.generation == generation and (cur & BIT_FAST_READY) != 0) return;
    if (slot.generation == generation and (cur & (BIT_CLOSING | BIT_THREAD_ACTIVE)) != 0) return;
    if ((cur & REFS_MASK) != 0) return;
    if (slot.generation == generation and (cur & BIT_EXCLUSIVE) != 0) {
        slot.inst = inst;
        slot.state = state;
        slot.ctx = ctx;
        slot.qjs_exec_state = qjs_exec_state;
        slot.owner_tid = owner_tid;
        slot.restore_fast_on_leave = true;
        return;
    }

    slot.inst = inst;
    slot.state = state;
    slot.ctx = ctx;
    slot.qjs_exec_state = qjs_exec_state;
    slot.generation = generation;
    slot.owner_tid = owner_tid;
    slot.restore_fast_on_leave = false;

    const next_epoch = (cur + EPOCH_UNIT) & EPOCH_MASK;
    slot.gate.store(next_epoch | BIT_FAST_READY, .release);
}

/// Acquire a pinned fast Turn lease on the owner thread without touching instance_map, g_mu, queue_mu, or external_eval_mu.
pub inline fn acquireFastTurn(id: i32, expected_tid: u64) ?FastTurnLease {
    if (id < 0 or id >= DIRECT_CAP) return null;
    const slot = &slots[@intCast(id)];
    var g = slot.gate.load(.acquire);
    while (true) {
        if ((g & FAST_ELIGIBLE_MASK) != BIT_FAST_READY or (g & REFS_MASK) >= MAX_REFS) return null;
        if (slot.gate.cmpxchgWeak(g, g + 1, .acquire, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        break;
    }

    const inst = slot.inst orelse {
        releaseSlotRaw(slot);
        return null;
    };
    const state = slot.state orelse {
        releaseSlotRaw(slot);
        return null;
    };
    const gen = slot.generation;
    if (slot.owner_tid != expected_tid or
        (inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or
        inst.generation != gen or
        inst.loop.hasFailedFast() or
        state.deferred_eval_destroy.load(.acquire) or
        state.started.load(.acquire) or
        state.running.load(.acquire))
    {
        releaseSlotRaw(slot);
        return null;
    }
    return .{
        .slot = slot,
        .inst = inst,
        .state = state,
        .ctx = slot.ctx,
        .qjs_exec_state = slot.qjs_exec_state,
        .generation = gen,
    };
}

/// Immediately close fast Turn admission when teardown begins for this generation.
pub fn setClosing(id: i32, generation: u64) void {
    if (id < 0 or id >= DIRECT_CAP) return;
    const slot = &slots[@intCast(id)];
    pub_mu.lock();
    defer pub_mu.unlock();
    if (slot.generation != generation) return;
    slot.restore_fast_on_leave = false;
    var g = slot.gate.load(.acquire);
    while (true) {
        const next = (g & ~BIT_FAST_READY) | BIT_CLOSING;
        if (slot.gate.cmpxchgWeak(g, next, .acq_rel, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        return;
    }
}

/// Drain any active fast Turn leases for this generation and retire the slot before freeing InstanceThreadState or EngineInstance.
pub fn waitAndClearOnDestroy(id: i32, generation: u64) void {
    if (id < 0 or id >= DIRECT_CAP) return;
    const slot = &slots[@intCast(id)];
    pub_mu.lock();
    defer pub_mu.unlock();
    if (slot.generation != generation) return;
    slot.restore_fast_on_leave = false;

    var g = slot.gate.load(.acquire);
    while (true) {
        const next = (g & ~BIT_FAST_READY) | BIT_CLOSING;
        if (slot.gate.cmpxchgWeak(g, next, .acq_rel, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        break;
    }

    waitRefsZeroLocked(slot, generation);
    if (slot.generation != generation) return;

    slot.inst = null;
    slot.state = null;
    slot.ctx = undefined;
    slot.qjs_exec_state = null;
    slot.generation = 0;
    slot.owner_tid = 0;
    slot.exclusive_depth = 0;
    slot.restore_fast_on_leave = false;
    const cur = slot.gate.load(.acquire);
    const next_epoch = (cur + EPOCH_UNIT) & EPOCH_MASK;
    slot.gate.store(next_epoch, .release);
}

/// Prevent new fast Turn leases (even before initial slow publish) and wait until any existing fast Turn leases finish before starting an engine thread.
pub fn enterThreadActiveWait(id: i32, generation: u64) void {
    if (id < 0 or id >= DIRECT_CAP) return;
    const slot = &slots[@intCast(id)];
    pub_mu.lock();
    defer pub_mu.unlock();
    slot.restore_fast_on_leave = false;

    if (slot.generation != generation) {
        if ((slot.gate.load(.acquire) & REFS_MASK) != 0) return;
        const cur = slot.gate.load(.acquire);
        const next_epoch = (cur + EPOCH_UNIT) & EPOCH_MASK;
        slot.inst = null;
        slot.state = null;
        slot.ctx = undefined;
        slot.qjs_exec_state = null;
        slot.owner_tid = 0;
        slot.exclusive_depth = 0;
        slot.generation = generation;
        slot.gate.store(next_epoch | BIT_THREAD_ACTIVE, .release);
        return;
    }

    var g = slot.gate.load(.acquire);
    while (true) {
        const next = (g & ~BIT_FAST_READY) | BIT_THREAD_ACTIVE;
        if (slot.gate.cmpxchgWeak(g, next, .acq_rel, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        break;
    }
    waitRefsZeroLocked(slot, generation);
}

/// Re-allow lazy fast-turn publication after an engine thread fails to start or stops cleanly.
pub fn leaveThreadActive(id: i32, generation: u64) void {
    if (id < 0 or id >= DIRECT_CAP) return;
    const slot = &slots[@intCast(id)];
    pub_mu.lock();
    defer pub_mu.unlock();
    if (slot.generation != generation) return;
    slot.restore_fast_on_leave = false;

    var g = slot.gate.load(.acquire);
    while (true) {
        const next = g & ~(BIT_THREAD_ACTIVE | BIT_FAST_READY);
        if (slot.gate.cmpxchgWeak(g, next, .acq_rel, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        return;
    }
}

/// Wait for non-same-thread fast Turn leases before exclusive teardown or foreign pre-start evaluation touches the context.
pub fn enterExclusiveWait(id: i32, generation: u64, same_thread_allowed_tid: ?u64) bool {
    if (id < 0 or id >= DIRECT_CAP) return false;
    const slot = &slots[@intCast(id)];
    pub_mu.lock();
    defer pub_mu.unlock();
    if (slot.generation != generation) {
        if (slot.generation != 0 or (slot.gate.load(.acquire) & REFS_MASK) != 0) return false;
        const cur = slot.gate.load(.acquire);
        const next_epoch = (cur + EPOCH_UNIT) & EPOCH_MASK;
        slot.inst = null;
        slot.state = null;
        slot.ctx = undefined;
        slot.qjs_exec_state = null;
        slot.owner_tid = 0;
        slot.restore_fast_on_leave = false;
        slot.exclusive_depth = 1;
        slot.generation = generation;
        slot.gate.store(next_epoch | BIT_EXCLUSIVE, .release);
        return true;
    }
    if (same_thread_allowed_tid) |tid| {
        if (slot.owner_tid == tid and (slot.gate.load(.acquire) & REFS_MASK) != 0) return false;
    }

    var g = slot.gate.load(.acquire);
    if (slot.exclusive_depth == 0) {
        slot.restore_fast_on_leave = (g & BIT_FAST_READY) != 0;
    }
    slot.exclusive_depth += 1;
    while (true) {
        const next = (g & ~BIT_FAST_READY) | BIT_EXCLUSIVE;
        if (slot.gate.cmpxchgWeak(g, next, .acq_rel, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        break;
    }
    waitRefsZeroLocked(slot, generation);
    return slot.generation == generation;
}

/// Release the exclusive gate bit when exclusive teardown or foreign evaluation ends.
pub fn leaveExclusive(id: i32, generation: u64) void {
    if (id < 0 or id >= DIRECT_CAP) return;
    const slot = &slots[@intCast(id)];
    pub_mu.lock();
    defer pub_mu.unlock();
    if (slot.generation != generation) return;
    if (slot.exclusive_depth > 0) slot.exclusive_depth -= 1;
    if (slot.exclusive_depth != 0) return;

    const want_restore = slot.restore_fast_on_leave;
    slot.restore_fast_on_leave = false;
    var g = slot.gate.load(.acquire);
    const can_restore = want_restore and
        (g & (BIT_CLOSING | BIT_THREAD_ACTIVE)) == 0 and
        slot.owner_tid != 0 and
        canRestoreFast(slot, generation);
    while (true) {
        const next = if (can_restore) (g & ~BIT_EXCLUSIVE) | BIT_FAST_READY else g & ~BIT_EXCLUSIVE;
        if (slot.gate.cmpxchgWeak(g, next, .acq_rel, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        return;
    }
}

pub fn inspectStateForTesting(id: i32) struct { gate: u64, generation: u64, exclusive_depth: u32, restore_fast_on_leave: bool } {
    const slot = &slots[@intCast(id)];
    pub_mu.lock();
    defer pub_mu.unlock();
    return .{
        .gate = slot.gate.load(.acquire),
        .generation = slot.generation,
        .exclusive_depth = slot.exclusive_depth,
        .restore_fast_on_leave = slot.restore_fast_on_leave,
    };
}
