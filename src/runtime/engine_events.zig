//! Best-effort engine telemetry events for host reporting.
//!
//! Each engine instance owns its telemetry slot inside `EngineInstance`, so no process-global map or allocator is needed and teardown clears the slot before the instance is destroyed. Handlers run outside all locks; replacing or removing a handler waits for admitted callbacks to finish. Handlers must not call engine/Value APIs.

const std = @import("std");
const sync = @import("wake_loop");
const types = @import("../types.zig");
const instance_map = @import("instance_map.zig");

const AdmittedEvent = struct {
    slot: *instance_map.EventSlot,
    engine: u64,
    handler: types.EngineEventHandler,
    user_data: ?*anyopaque,
};

var events_mutex: sync.Mutex = .{};
var events_changed: sync.Condition = .init;
threadlocal var firing_depth: usize = 0;

pub inline fn isFiring() bool {
    return firing_depth != 0;
}

pub fn setHandler(instance_id: i32, handler: ?types.EngineEventHandler, user_data: ?*anyopaque) bool {
    if (isFiring()) return false;
    const lease = instance_map.beginControlPlane(instance_id) orelse return false;
    defer instance_map.endControlPlane(lease.inst);

    const slot = &lease.inst.event_slot;
    events_mutex.lock();
    defer events_mutex.unlock();
    while (true) {
        slot.handler = null;
        if (slot.active != 0) {
            events_changed.wait(&events_mutex);
            continue;
        }
        slot.handler = handler;
        slot.user_data = if (handler != null) user_data else null;
        break;
    }
    return true;
}

pub fn clear(instance_id: i32) void {
    if (isFiring()) return;
    const inst = instance_map.getInstance(instance_id) orelse return;
    const slot = &inst.event_slot;
    events_mutex.lock();
    defer events_mutex.unlock();
    while (true) {
        slot.handler = null;
        if (slot.active != 0) {
            events_changed.wait(&events_mutex);
            continue;
        }
        slot.user_data = null;
        break;
    }
}

pub fn fire(
    instance_id: i32,
    kind: types.EngineEventKind,
    status: i32,
    detail: u64,
    message: ?[*:0]const u8,
) void {
    const admitted = instance_map.withInstanceReturn(instance_id, struct {
        pub fn call(_: @This(), inst: *instance_map.EngineInstance) ?AdmittedEvent {
            events_mutex.lock();
            defer events_mutex.unlock();
            const handler = inst.event_slot.handler orelse return null;
            inst.event_slot.active += 1;
            return .{
                .slot = &inst.event_slot,
                .engine = inst.handle(),
                .handler = handler,
                .user_data = inst.event_slot.user_data,
            };
        }
    }{}) orelse return;

    firing_depth += 1;
    defer {
        firing_depth -= 1;
        events_mutex.lock();
        admitted.slot.active -= 1;
        if (admitted.slot.active == 0) events_changed.broadcast();
        events_mutex.unlock();
    }

    var event = types.EngineEvent{
        .struct_size = @sizeOf(types.EngineEvent),
        .kind = kind,
        .engine = admitted.engine,
        .status = status,
        .detail = detail,
        .message = message,
    };
    admitted.handler(&event, admitted.user_data);
}

pub fn fireLog(instance_id: i32, message: ?[*:0]const u8) void {
    fire(instance_id, .log, 0, 0, message);
}

pub fn fireInterrupted(instance_id: i32, detail: u64, message: ?[*:0]const u8) void {
    fire(instance_id, .execution_interrupted, 1, detail, message); // status EXCEPTION = 1
}

pub fn fireMemoryLimit(instance_id: i32, detail: u64, status: i32) void {
    fire(instance_id, .memory_limit, status, detail, "memory limit");
}

pub fn fireLoopFailed(instance_id: i32) void {
    fire(instance_id, .loop_failed, 8, 0, "loop failed"); // LOOP_FAILED = 8
}
