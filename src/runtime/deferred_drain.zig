//! Deferred drain hook registry used when teardown defers runtime cleanup.
const std = @import("std");
const sync = @import("wake_loop");
const instance_map = @import("instance_map.zig");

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
