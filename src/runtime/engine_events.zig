//! Best-effort engine telemetry events for host reporting.
//!
//! Handlers run outside all locks; replacing or removing a handler waits for admitted callbacks to finish. Handlers must not call engine/Value APIs.

const std = @import("std");
const platform_io = @import("../platform/io.zig");
const sync = @import("wake_loop");
const types = @import("../types.zig");
const instance_map = @import("instance_map.zig");

const InstanceMeta = struct {
    engine: u64,
    generation: u64,
};

const Slot = struct {
    engine: u64,
    generation: u64,
    handler: ?types.EngineEventHandler,
    user_data: ?*anyopaque,
    active: usize = 0,
};

var events_mutex: sync.Mutex = .{};
var events_changed: sync.Condition = .init;
var slots = std.AutoHashMap(i32, *Slot).init(platform_io.backingAllocator());
var slot_pool: std.heap.MemoryPool(Slot) = .empty;
threadlocal var firing_depth: usize = 0;

pub inline fn isFiring() bool {
    return firing_depth != 0;
}

fn lookupMeta(instance_id: i32) ?InstanceMeta {
    return instance_map.withInstanceReturn(instance_id, struct {
        pub fn call(_: @This(), inst: *instance_map.EngineInstance) ?InstanceMeta {
            return .{ .engine = inst.handle(), .generation = inst.generation };
        }
    }{});
}

pub fn setHandler(instance_id: i32, handler: ?types.EngineEventHandler, user_data: ?*anyopaque) bool {
    if (isFiring()) return false;
    const meta = lookupMeta(instance_id) orelse return false;
    events_mutex.lock();
    while (true) {
        if (slots.get(instance_id)) |slot| {
            slot.handler = null;
            if (slot.active != 0) {
                events_changed.wait(&events_mutex);
                continue;
            }
            if (handler == null) {
                _ = slots.remove(instance_id);
                slot_pool.destroy(slot);
            } else {
                slot.engine = meta.engine;
                slot.generation = meta.generation;
                slot.handler = handler;
                slot.user_data = user_data;
            }
            break;
        }
        if (handler != null) {
            const slot = slot_pool.create(platform_io.backingAllocator()) catch {
                events_mutex.unlock();
                return false;
            };
            slot.* = .{
                .engine = meta.engine,
                .generation = meta.generation,
                .handler = handler,
                .user_data = user_data,
            };
            slots.put(instance_id, slot) catch {
                slot_pool.destroy(slot);
                events_mutex.unlock();
                return false;
            };
        }
        break;
    }
    events_mutex.unlock();
    return true;
}

pub fn clear(instance_id: i32) void {
    if (isFiring()) return;
    events_mutex.lock();
    while (slots.get(instance_id)) |slot| {
        slot.handler = null;
        if (slot.active != 0) {
            events_changed.wait(&events_mutex);
            continue;
        }
        _ = slots.remove(instance_id);
        slot_pool.destroy(slot);
        break;
    }
    events_mutex.unlock();
}

pub fn fire(
    instance_id: i32,
    kind: types.EngineEventKind,
    status: i32,
    detail: u64,
    message: ?[*:0]const u8,
) void {
    events_mutex.lock();
    const has_handler = if (slots.get(instance_id)) |slot| slot.handler != null else false;
    events_mutex.unlock();
    if (!has_handler) return;

    const meta = lookupMeta(instance_id) orelse return;

    events_mutex.lock();
    const slot = slots.get(instance_id) orelse {
        events_mutex.unlock();
        return;
    };
    const handler = slot.handler orelse {
        events_mutex.unlock();
        return;
    };
    if (slot.generation != meta.generation) {
        events_mutex.unlock();
        return;
    }
    slot.active += 1;
    const engine = slot.engine;
    const user_data = slot.user_data;
    events_mutex.unlock();

    firing_depth += 1;
    defer {
        firing_depth -= 1;
        events_mutex.lock();
        slot.active -= 1;
        if (slot.active == 0) events_changed.broadcast();
        events_mutex.unlock();
    }

    var event = types.EngineEvent{
        .struct_size = @sizeOf(types.EngineEvent),
        .kind = kind,
        .engine = engine,
        .status = status,
        .detail = detail,
        .message = message,
    };
    handler(&event, user_data);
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
