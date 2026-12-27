const std = @import("std");
const io = @import("../platform/io.zig");
const admission = @import("owner_admission.zig");
const engine = @import("../engine.zig");
const backend = @import("../backend.zig");
const instance_map = @import("instance_map.zig");

/// Snapshot of runtime memory consumption. Fields not reported by a backend default to zero.
pub const MemoryUsage = extern struct {
    malloc_count: u64 = 0,
    malloc_size: u64 = 0,
    malloc_limit: u64 = 0,
    memory_used_count: u64 = 0,
    memory_used_size: u64 = 0,
    atom_count: u64 = 0,
    atom_size: u64 = 0,
    obj_count: u64 = 0,
    obj_size: u64 = 0,
    shape_count: u64 = 0,
};

/// Force a GC pass on the engine's owning thread. Returns false if evaluation admission fails.
pub fn runGc(instance_id: i32) bool {
    const lease = admission.beginEval(instance_id);
    defer engine.finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return false;
    const inst = instance_map.getInstance(instance_id) orelse return false;
    collect(inst);
    return true;
}

fn collect(inst: *instance_map.EngineInstance) void {
    switch (backend.active_backend) {
        .quickjs, .quickjs_ng => {
            const qjs_mod = @import("../backend.zig").ActiveEngineModule;
            qjs_mod.qjsRunGc(inst.engine_handles.runtime);
        },
        .jsc => {
            const jsc_mod = @import("../backend/jsc.zig");
            jsc_mod.jscRunGc(@ptrCast(inst.engine_handles.ctx));
        },
        .escargot => {
            if (comptime backend.isEscargotBackend(backend.active_backend)) {
                @import("../backend/escargot.zig").EscargotBackend.runGc(inst.engine_handles.runtime);
            }
        },
        .hermes => {
            if (comptime backend.isHermesBackend(backend.active_backend)) {
                @import("../backend/hermes.zig").HermesBackend.runGc(inst.engine_handles.runtime);
            }
        },
        .jsvm => {
            if (comptime backend.isJsvmBackend(backend.active_backend)) {
                @import("../backend/jsvm.zig").JsvmBackend.runGc(inst.engine_handles.runtime);
            }
        },
        .v8 => {
            if (comptime backend.isV8Backend(backend.active_backend)) {
                @import("../backend/v8.zig").V8Backend.runGc(inst.engine_handles.runtime);
            }
        },
    }
}

/// Cap the QuickJS-managed heap of this runtime at `bytes` (0 = unlimited). This does not cap allocations outside QuickJS, so it is not a process-RSS limit. Must be called on the engine's owning thread before the script it should bound runs. QuickJS: enforced via `JS_SetMemoryLimit` (GC is triggered on the next allocation past the cap). JSC: no public C API exists, so this operation is unsupported and returns false. Returns false when the instance was never created.
pub fn setMemoryLimit(instance_id: i32, bytes: u64) bool {
    const lease = instance_map.beginControlPlane(instance_id) orelse return false;
    defer lease.end();
    const inst = lease.inst;
    // The comptime switch keeps QuickJS calls out of JSC builds.
    switch (backend.active_backend) {
        .quickjs, .quickjs_ng => {
            const qjs_mod = @import("../backend.zig").ActiveEngineModule;
            const capped: usize = std.math.cast(usize, bytes) orelse std.math.maxInt(usize);
            qjs_mod.qjsSetMemoryLimit(inst.engine_handles.runtime, capped);
            return true;
        },
        .jsc, .escargot, .hermes, .jsvm, .v8 => return false,
    }
}

/// Coalesce requests until the next idle collection on this instance.
pub fn requestIdleGc(instance_id: i32) bool {
    const lease = instance_map.beginControlPlane(instance_id) orelse return false;
    defer lease.end();
    const inst = lease.inst;
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    inst.idle_gc.pending = true;
    return true;
}

/// Run a pending collection on the engine's owning thread after cooldown. Release the control lease before waiting for eval admission.
pub fn noteIdle(instance_id: i32) bool {
    const generation = blk: {
        const control = instance_map.beginControlPlane(instance_id) orelse return false;
        defer control.end();
        const inst = control.inst;
        inst.dispatch_mutex.lock();
        defer inst.dispatch_mutex.unlock();
        if (!inst.idle_gc.pending or monotonicMs() < inst.idle_gc.cooldown_until_ms) return true;
        break :blk inst.generation;
    };

    const lease = admission.beginEvalForGeneration(instance_id, generation);
    defer engine.finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return false;
    const inst = instance_map.getInstance(instance_id) orelse return false;
    if (takeIdleRequest(inst)) collect(inst);
    return true;
}

/// Recheck after admission because another idle turn may have consumed the request.
fn takeIdleRequest(inst: *instance_map.EngineInstance) bool {
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    const slot = &inst.idle_gc;
    const now = monotonicMs();
    if (!slot.pending or now < slot.cooldown_until_ms) return false;
    slot.pending = false;
    slot.collections += 1;
    slot.cooldown_until_ms = now +| idle_cooldown_ms;
    return true;
}

/// Count collections for the current live instance only.
pub fn idleCollectionCount(instance_id: i32) u64 {
    const lease = instance_map.beginControlPlane(instance_id) orelse return 0;
    defer lease.end();
    const inst = lease.inst;
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    return inst.idle_gc.collections;
}

const idle_cooldown_ms: u64 = 5_000;

fn monotonicMs() u64 {
    const now = io.monotonicMilliseconds();
    if (now <= 0) return 0;
    return @intCast(now);
}

/// Snapshot memory usage. Returns null if the instance was never created. Backends that don't expose memory stats populate zeros.
pub fn getMemoryUsage(instance_id: i32) ?MemoryUsage {
    const lease = instance_map.beginControlPlane(instance_id) orelse return null;
    defer lease.end();
    const inst = lease.inst;
    switch (backend.active_backend) {
        .quickjs, .quickjs_ng => {
            const qjs_mod = @import("../backend.zig").ActiveEngineModule;
            const snap = qjs_mod.qjsMemoryUsage(inst.engine_handles.runtime);
            return .{
                .malloc_count = snap.malloc_count,
                .malloc_size = snap.malloc_size,
                .malloc_limit = snap.malloc_limit,
                .memory_used_count = snap.memory_used_count,
                .memory_used_size = snap.memory_used_size,
                .atom_count = snap.atom_count,
                .atom_size = snap.atom_size,
                .obj_count = snap.obj_count,
                .obj_size = snap.obj_size,
                .shape_count = snap.shape_count,
            };
        },
        .jsc => return .{},
        .escargot => {
            if (comptime backend.isEscargotBackend(backend.active_backend)) {
                const esc = @import("../backend/escargot/c_api.zig");
                const heap: u64 = esc.escargot_runtime_heap_size(inst.engine_handles.runtime);
                const total: u64 = esc.escargot_runtime_total_size(inst.engine_handles.runtime);
                return .{
                    .malloc_size = total,
                    .memory_used_size = heap,
                };
            }
            return .{};
        },
        .hermes => {
            if (comptime backend.isHermesBackend(backend.active_backend)) {
                const hermes = @import("../backend/hermes/c_api.zig");
                return .{
                    .malloc_size = hermes.hermes_runtime_allocated_bytes(inst.engine_handles.runtime),
                    .memory_used_size = hermes.hermes_runtime_heap_size(inst.engine_handles.runtime),
                };
            }
            return .{};
        },
        .jsvm => {
            if (comptime backend.isJsvmBackend(backend.active_backend)) {
                if (@import("../backend/jsvm.zig").JsvmBackend.heapStats(inst.engine_handles.runtime)) |st| {
                    return .{
                        .malloc_size = st.total,
                        .memory_used_size = st.used,
                    };
                }
            }
            return .{};
        },
        .v8 => {
            if (comptime backend.isV8Backend(backend.active_backend)) {
                const v8c = @import("../backend/v8/c_api.zig");
                var allocated: u64 = 0;
                var heap_size: u64 = 0;
                var malloc_bytes: u64 = 0;
                v8c.v8_runtime_memory_usage(inst.engine_handles.runtime, &allocated, &heap_size, &malloc_bytes);
                return .{
                    .malloc_size = heap_size + malloc_bytes,
                    .memory_used_size = allocated,
                };
            }
            return .{};
        },
    }
}
