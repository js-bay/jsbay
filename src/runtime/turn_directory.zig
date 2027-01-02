//! Dense route-indexed generation-fenced Turn gate in static .bss storage without extra cross-module wrapper structs.
//!
//! Arbitrary signed 32-bit instance identifiers map wait-free to dense route slots via a seqlock-bracketed open-addressing table, while static slot gates serve as both reference counter and condition wakeup coordinate across generation lifetimes without use-after-free when engine state or runtimes are destroyed.

const std = @import("std");
const sync = @import("wake_loop");
const backend = @import("../backend.zig");
const instance_map = @import("instance_map.zig");
const engine_thread = @import("owner_admission.zig");

const ActiveEngine = backend.ActiveEngine;

pub const SLOTS_CAP: usize = if (@import("builtin").os.tag == .freestanding) 16 else 8192;
pub const DIRECT_CAP: usize = SLOTS_CAP;
pub const NO_ROUTE: u16 = std.math.maxInt(u16);

const HASH_CAP: usize = if (@import("builtin").os.tag == .freestanding) 32 else 16384;
const HASH_MASK: usize = HASH_CAP - 1;
const BUCKET_EMPTY: u64 = 0;
const BUCKET_TOMB: u64 = 1;

const REFS_MASK: u64 = 0x00FF_FFFF;
const MAX_REFS: u64 = 0x00FF_FFFE;
pub const BIT_FAST_READY: u64 = 1 << 24;
pub const BIT_CLOSING: u64 = 1 << 25;
pub const BIT_EXCLUSIVE: u64 = 1 << 27;
const BIT_WAITER: u64 = 1 << 28;
const EPOCH_SHIFT: u6 = 29;
const EPOCH_UNIT: u64 = 1 << EPOCH_SHIFT;
const EPOCH_MASK: u64 = ~((@as(u64, 1) << EPOCH_SHIFT) - 1);

const FAST_ELIGIBLE_MASK: u64 = BIT_FAST_READY | BIT_CLOSING | BIT_EXCLUSIVE;

const SlotFlags = packed struct(u32) {
    exclusive_depth: u24 = 0,
    restore_fast_on_leave: bool = false,
    _pad: u7 = 0,
};

const Slot = struct {
    gate: @import("../platform/atomic64.zig").Value(u64) align(64) = @import("../platform/atomic64.zig").Value(u64).init(0),
    inst: ?*instance_map.EngineInstance = null,
    state: ?*engine_thread.InstanceThreadState = null,
    ctx: ActiveEngine.Context = undefined,
    qjs_exec_state: ?*anyopaque = null,
    generation: u64 = 0,
    owner_tid: u64 = 0,
    instance_id: i32 = 0,
    flags: SlotFlags = .{},
};

comptime {
    if (@sizeOf(Slot) != 64) @compileError("turn_directory.Slot must fit in one 64-byte cache line");
}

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

var slots: [SLOTS_CAP]Slot align(64) = @splat(.{});
var hash_seq: @import("../platform/atomic64.zig").Value(u64) align(64) = @import("../platform/atomic64.zig").Value(u64).init(0);
var hash_buckets: [HASH_CAP]@import("../platform/atomic64.zig").Value(u64) align(64) = @splat(@import("../platform/atomic64.zig").Value(u64).init(BUCKET_EMPTY));
var hash_live_count: usize = 0;
var hash_tomb_count: usize = 0;
var rehash_scratch: [SLOTS_CAP]struct { id: i32, route_id: u16 } = undefined;
var free_route_ids: [SLOTS_CAP]u16 = @splat(0);
var free_route_count: usize = 0;
var next_fresh_route_id: usize = 0;
var pub_mu: sync.Mutex = .{};
var pub_cond: sync.Condition = .init;

inline fn mixId(id: i32) usize {
    var x: u32 = @bitCast(id);
    x ^= x >> 16;
    x *%= 0x85ebca6b;
    x ^= x >> 13;
    x *%= 0xc2b2ae35;
    x ^= x >> 16;
    return @intCast(x);
}

inline fn packBucket(id: i32, route_id: u16) u64 {
    return (@as(u64, @as(u32, @bitCast(id))) << 32) | (@as(u64, route_id) + 2);
}

fn lookupRouteLocked(id: i32) ?u16 {
    const key_hi: u32 = @bitCast(id);
    var idx = mixId(id) & HASH_MASK;
    var step: usize = 0;
    while (step < HASH_CAP) : ({
        step += 1;
        idx = (idx + 1) & HASH_MASK;
    }) {
        const b = hash_buckets[idx].load(.monotonic);
        if (b == BUCKET_EMPTY) return null;
        if (b != BUCKET_TOMB and @as(u32, @truncate(b >> 32)) == key_hi) {
            return @intCast((b & 0xFFFF) - 2);
        }
    }
    return null;
}

inline fn lookupRouteWaitFree(id: i32) ?u16 {
    const seq1 = hash_seq.load(.acquire);
    if ((seq1 & 1) != 0) return null;
    const key_hi: u32 = @bitCast(id);
    var idx = mixId(id) & HASH_MASK;
    var step: usize = 0;
    while (step < HASH_CAP) : ({
        step += 1;
        idx = (idx + 1) & HASH_MASK;
    }) {
        const b = hash_buckets[idx].load(.acquire);
        if (b == BUCKET_EMPTY) break;
        if (b != BUCKET_TOMB and @as(u32, @truncate(b >> 32)) == key_hi) {
            const seq2 = hash_seq.load(.acquire);
            if (seq1 != seq2) return null;
            const route_plus_two: usize = @intCast(b & 0xFFFF);
            if (route_plus_two >= 2 and route_plus_two - 2 < SLOTS_CAP) {
                return @intCast(route_plus_two - 2);
            }
            return null;
        }
    }
    return null;
}

fn hashRehashLocked() void {
    const seq = hash_seq.load(.monotonic);
    hash_seq.store(seq + 1, .seq_cst);
    var n: usize = 0;
    for (&hash_buckets) |*cell| {
        const b = cell.load(.monotonic);
        if (b >= 2) {
            rehash_scratch[n] = .{
                .id = @bitCast(@as(u32, @truncate(b >> 32))),
                .route_id = @intCast((b & 0xFFFF) - 2),
            };
            n += 1;
        }
        cell.store(BUCKET_EMPTY, .monotonic);
    }
    for (rehash_scratch[0..n]) |item| {
        var idx = mixId(item.id) & HASH_MASK;
        while (hash_buckets[idx].load(.monotonic) != BUCKET_EMPTY) {
            idx = (idx + 1) & HASH_MASK;
        }
        hash_buckets[idx].store(packBucket(item.id, item.route_id), .release);
    }
    hash_live_count = n;
    hash_tomb_count = 0;
    hash_seq.store(seq + 2, .release);
}

fn hashInsertLocked(id: i32, route_id: u16) void {
    if (hash_live_count + hash_tomb_count >= (HASH_CAP * 3) / 4) {
        hashRehashLocked();
    }
    const seq = hash_seq.load(.monotonic);
    hash_seq.store(seq + 1, .seq_cst);
    var first_tomb: ?usize = null;
    const key_hi: u32 = @bitCast(id);
    var idx = mixId(id) & HASH_MASK;
    var step: usize = 0;
    while (step < HASH_CAP) : ({
        step += 1;
        idx = (idx + 1) & HASH_MASK;
    }) {
        const b = hash_buckets[idx].load(.monotonic);
        if (b == BUCKET_EMPTY) {
            const target = first_tomb orelse idx;
            if (first_tomb != null) hash_tomb_count -= 1;
            hash_buckets[target].store(packBucket(id, route_id), .release);
            hash_live_count += 1;
            hash_seq.store(seq + 2, .release);
            return;
        }
        if (b == BUCKET_TOMB) {
            if (first_tomb == null) first_tomb = idx;
            continue;
        }
        if (@as(u32, @truncate(b >> 32)) == key_hi) {
            hash_buckets[idx].store(packBucket(id, route_id), .release);
            hash_seq.store(seq + 2, .release);
            return;
        }
    }
    if (first_tomb) |target| {
        hash_tomb_count -= 1;
        hash_buckets[target].store(packBucket(id, route_id), .release);
        hash_live_count += 1;
    }
    hash_seq.store(seq + 2, .release);
}

fn hashRemoveLocked(id: i32) void {
    const seq = hash_seq.load(.monotonic);
    hash_seq.store(seq + 1, .seq_cst);
    const key_hi: u32 = @bitCast(id);
    var idx = mixId(id) & HASH_MASK;
    var step: usize = 0;
    while (step < HASH_CAP) : ({
        step += 1;
        idx = (idx + 1) & HASH_MASK;
    }) {
        const b = hash_buckets[idx].load(.monotonic);
        if (b == BUCKET_EMPTY) break;
        if (b != BUCKET_TOMB and @as(u32, @truncate(b >> 32)) == key_hi) {
            hash_buckets[idx].store(BUCKET_TOMB, .release);
            if (hash_live_count > 0) hash_live_count -= 1;
            hash_tomb_count += 1;
            break;
        }
    }
    hash_seq.store(seq + 2, .release);
    if (hash_tomb_count > HASH_CAP / 4) {
        hashRehashLocked();
    }
}

fn acquireRouteIdLocked() ?u16 {
    if (free_route_count > 0) {
        free_route_count -= 1;
        return free_route_ids[free_route_count];
    }
    if (next_fresh_route_id >= SLOTS_CAP) return null;
    const id: u16 = @intCast(next_fresh_route_id);
    next_fresh_route_id += 1;
    return id;
}

fn releaseRouteIdLocked(id: i32, route_id: u16) void {
    hashRemoveLocked(id);
    if (free_route_count < SLOTS_CAP) {
        free_route_ids[free_route_count] = route_id;
        free_route_count += 1;
    }
}

fn ensureRouteLocked(id: i32, generation: u64) ?u16 {
    if (lookupRouteLocked(id)) |existing| {
        const slot = &slots[existing];
        if (slot.generation == generation) return existing;
        const g = slot.gate.load(.acquire);
        const idle_stale = (g & (REFS_MASK | BIT_FAST_READY | BIT_EXCLUSIVE)) == 0 and slot.flags.exclusive_depth == 0;
        if (slot.generation == 0 or idle_stale) {
            const next_epoch = (g +% EPOCH_UNIT) & EPOCH_MASK;
            slot.instance_id = id;
            slot.inst = null;
            slot.state = null;
            slot.ctx = undefined;
            slot.qjs_exec_state = null;
            slot.owner_tid = 0;
            slot.flags.restore_fast_on_leave = false;
            slot.generation = generation;
            slot.gate.store(next_epoch, .release);
            return existing;
        }
        return null;
    }
    const route_id = acquireRouteIdLocked() orelse return null;
    const slot = &slots[route_id];
    const cur = slot.gate.load(.acquire);
    const next_epoch = (cur +% EPOCH_UNIT) & EPOCH_MASK;
    slot.instance_id = id;
    slot.inst = null;
    slot.state = null;
    slot.ctx = undefined;
    slot.qjs_exec_state = null;
    slot.generation = generation;
    slot.owner_tid = 0;
    slot.flags = .{};
    slot.gate.store(next_epoch, .release);
    hashInsertLocked(id, route_id);
    return route_id;
}

pub const RouteReservation = struct {
    id: u16,
    created: bool,
};

/// Track ownership so failed shard creation preserves any route already in use by an admitted turn.
pub fn reserveRouteForInstance(id: i32, generation: u64) ?RouteReservation {
    if (generation == 0) return null;
    pub_mu.lock();
    defer pub_mu.unlock();
    const existing = lookupRouteLocked(id);
    const created = if (existing) |route| slots[route].generation != generation else true;
    return .{ .id = ensureRouteLocked(id, generation) orelse return null, .created = created };
}

/// A live instance can acquire an exclusive turn or publish fast metadata while shard allocation is in progress.
pub fn discardUnusedRoute(id: i32, generation: u64) void {
    pub_mu.lock();
    defer pub_mu.unlock();
    const route_id = lookupRouteLocked(id) orelse return;
    const slot = &slots[route_id];
    if (slot.generation != generation or slot.inst != null or slot.flags.exclusive_depth != 0) return;
    if ((slot.gate.load(.acquire) & (REFS_MASK | BIT_FAST_READY | BIT_EXCLUSIVE)) != 0) return;
    clearRouteLocked(id, route_id);
}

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
        !inst.isResetInProgressAtomic() and
        inst.monoCtx() != null and
        inst.generation == generation and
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
    if (owner_tid == 0) return;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        if (qjs_exec_state == null) return;
    }
    const generation = inst.generation;
    pub_mu.lock();
    defer pub_mu.unlock();
    if ((inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or
        inst.isResetInProgressAtomic() or
        inst.monoCtx() == null or
        inst.generation != state.generation or
        state.exclusive_eval.load(.seq_cst))
    {
        return;
    }

    const route_id = ensureRouteLocked(id, generation) orelse return;
    const slot = &slots[route_id];
    const cur = slot.gate.load(.acquire);
    if (slot.generation == generation and (cur & BIT_FAST_READY) != 0) return;
    if (slot.generation == generation and (cur & BIT_CLOSING) != 0) return;
    if ((cur & REFS_MASK) != 0) return;
    if (slot.generation == generation and (cur & BIT_EXCLUSIVE) != 0) {
        slot.instance_id = id;
        slot.inst = inst;
        slot.state = state;
        slot.ctx = ctx;
        slot.qjs_exec_state = qjs_exec_state;
        slot.owner_tid = owner_tid;
        slot.flags.restore_fast_on_leave = true;
        return;
    }

    slot.instance_id = id;
    slot.inst = inst;
    slot.state = state;
    slot.ctx = ctx;
    slot.qjs_exec_state = qjs_exec_state;
    slot.generation = generation;
    slot.owner_tid = owner_tid;
    slot.flags.restore_fast_on_leave = false;

    const next_epoch = (cur +% EPOCH_UNIT) & EPOCH_MASK;
    slot.gate.store(next_epoch | BIT_FAST_READY, .release);
}

/// Acquire a pinned fast Turn lease directly via a dense pre-resolved route identifier.
pub inline fn acquireFastTurnByRoute(route_id: u16, expected_id: i32, expected_tid: u64) ?FastTurnLease {
    if (route_id >= SLOTS_CAP) return null;
    const slot = &slots[route_id];
    var g = slot.gate.load(.acquire);
    while (true) {
        if ((g & FAST_ELIGIBLE_MASK) != BIT_FAST_READY or (g & REFS_MASK) >= MAX_REFS) return null;
        if (slot.gate.cmpxchgWeak(g, g + 1, .acquire, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        break;
    }

    if (slot.instance_id != expected_id) {
        releaseSlotRaw(slot);
        return null;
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
        inst.isResetInProgressAtomic() or
        inst.generation != gen or
        inst.loop.hasFailedFast() or
        state.deferred_eval_destroy.load(.acquire))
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

/// Acquire a pinned fast Turn lease on the owner thread for any instance identifier without touching instance_map, g_mu, queue_mu, or external_eval_mu.
pub inline fn acquireFastTurn(id: i32, expected_tid: u64) ?FastTurnLease {
    const route_id = lookupRouteWaitFree(id) orelse return null;
    return acquireFastTurnByRoute(route_id, id, expected_tid);
}

/// Immediately close fast Turn admission when teardown begins for this generation.
pub fn setClosing(id: i32, generation: u64) void {
    pub_mu.lock();
    defer pub_mu.unlock();
    const route_id = lookupRouteLocked(id) orelse return;
    const slot = &slots[route_id];
    if (slot.generation != generation) return;
    slot.flags.restore_fast_on_leave = false;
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
    pub_mu.lock();
    defer pub_mu.unlock();
    const route_id = lookupRouteLocked(id) orelse return;
    const slot = &slots[route_id];
    if (slot.generation != generation) return;
    slot.flags.restore_fast_on_leave = false;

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

    clearRouteLocked(id, route_id);
}

/// Atomically disable fast-turn admission and drain active fast leases before freeing or replacing the backend context.
///
/// Leaves BIT_FAST_READY cleared until updateContext publishes a valid replacement context.
pub fn invalidateFastContext(id: i32, generation: u64) void {
    pub_mu.lock();
    defer pub_mu.unlock();
    const route_id = lookupRouteLocked(id) orelse return;
    const slot = &slots[route_id];
    if (slot.instance_id != id or slot.generation != generation) return;
    slot.flags.restore_fast_on_leave = false;
    var g = slot.gate.load(.acquire);
    while ((g & BIT_FAST_READY) != 0) {
        if (slot.gate.cmpxchgWeak(g, g & ~BIT_FAST_READY, .acq_rel, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        break;
    }
    waitRefsZeroLocked(slot, generation);
    if (slot.instance_id != id or slot.generation != generation) return;
    slot.ctx = undefined;
}

/// Publish a newly allocated replacement context and re-enable fast-turn admission if the slot is otherwise eligible.
pub fn updateContext(id: i32, generation: u64, new_ctx: ActiveEngine.Context) void {
    pub_mu.lock();
    defer pub_mu.unlock();
    const route_id = lookupRouteLocked(id) orelse return;
    const slot = &slots[route_id];
    if (slot.instance_id != id or slot.generation != generation) return;
    slot.ctx = new_ctx;
    const cur = slot.gate.load(.acquire);
    if ((cur & (BIT_CLOSING | BIT_EXCLUSIVE | REFS_MASK)) == 0 and
        slot.inst != null and
        slot.state != null and
        (slot.inst.?.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_TEARDOWN) == 0 and
        slot.inst.?.generation == generation and
        !slot.state.?.exclusive_eval.load(.seq_cst))
    {
        const next_epoch = (cur +% EPOCH_UNIT) & EPOCH_MASK;
        slot.gate.store(next_epoch | BIT_FAST_READY, .release);
    }
}

fn clearRouteLocked(id: i32, route_id: u16) void {
    const slot = &slots[route_id];
    slot.instance_id = 0;
    slot.inst = null;
    slot.state = null;
    slot.ctx = undefined;
    slot.qjs_exec_state = null;
    slot.generation = 0;
    slot.owner_tid = 0;
    slot.flags = .{};
    const cur = slot.gate.load(.acquire);
    const next_epoch = (cur +% EPOCH_UNIT) & EPOCH_MASK;
    slot.gate.store(next_epoch, .release);
    releaseRouteIdLocked(id, route_id);
}

/// Wait for non-same-thread fast Turn leases before exclusive teardown or foreign pre-start evaluation touches the context.
pub fn enterExclusiveWait(id: i32, generation: u64, same_thread_allowed_tid: ?u64) bool {
    pub_mu.lock();
    defer pub_mu.unlock();
    const existing = lookupRouteLocked(id);
    const route_id = existing orelse (ensureRouteLocked(id, generation) orelse return false);
    const slot = &slots[route_id];
    if (slot.generation != generation) {
        if (slot.generation != 0 or (slot.gate.load(.acquire) & REFS_MASK) != 0) return false;
        const cur = slot.gate.load(.acquire);
        const next_epoch = (cur +% EPOCH_UNIT) & EPOCH_MASK;
        slot.instance_id = id;
        slot.inst = null;
        slot.state = null;
        slot.ctx = undefined;
        slot.qjs_exec_state = null;
        slot.owner_tid = 0;
        slot.flags = .{ .exclusive_depth = 1, .restore_fast_on_leave = false };
        slot.generation = generation;
        slot.gate.store(next_epoch | BIT_EXCLUSIVE, .release);
        return true;
    }
    if (same_thread_allowed_tid) |tid| {
        if (slot.owner_tid == tid and (slot.gate.load(.acquire) & REFS_MASK) != 0) return false;
    }

    var g = slot.gate.load(.acquire);
    if (slot.flags.exclusive_depth == std.math.maxInt(u24)) return false;
    if (slot.flags.exclusive_depth == 0) {
        slot.flags.restore_fast_on_leave = (g & BIT_FAST_READY) != 0;
    }
    slot.flags.exclusive_depth += 1;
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
    pub_mu.lock();
    defer pub_mu.unlock();
    const route_id = lookupRouteLocked(id) orelse return;
    const slot = &slots[route_id];
    if (slot.generation != generation) return;
    if (slot.flags.exclusive_depth > 0) slot.flags.exclusive_depth -= 1;
    if (slot.flags.exclusive_depth != 0) return;

    const want_restore = slot.flags.restore_fast_on_leave;
    slot.flags.restore_fast_on_leave = false;
    var g = slot.gate.load(.acquire);
    const can_restore = want_restore and
        (g & BIT_CLOSING) == 0 and
        slot.owner_tid != 0 and
        canRestoreFast(slot, generation);
    while (true) {
        const next = if (can_restore) (g & ~BIT_EXCLUSIVE) | BIT_FAST_READY else g & ~BIT_EXCLUSIVE;
        if (slot.gate.cmpxchgWeak(g, next, .acq_rel, .monotonic)) |cur| {
            g = cur;
            continue;
        }
        if (!can_restore and slot.inst == null and (next & REFS_MASK) == 0) {
            clearRouteLocked(id, route_id);
        }
        return;
    }
}

pub fn inspectStateForTesting(id: i32) struct { gate: u64, generation: u64, exclusive_depth: u32, restore_fast_on_leave: bool } {
    pub_mu.lock();
    defer pub_mu.unlock();
    const route_id = lookupRouteLocked(id) orelse return .{ .gate = 0, .generation = 0, .exclusive_depth = 0, .restore_fast_on_leave = false };
    const slot = &slots[route_id];
    return .{
        .gate = slot.gate.load(.acquire),
        .generation = slot.generation,
        .exclusive_depth = slot.flags.exclusive_depth,
        .restore_fast_on_leave = slot.flags.restore_fast_on_leave,
    };
}
