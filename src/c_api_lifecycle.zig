//! Engine lifecycle, warm context reset, version identity, and inspector C ABI exports.
const std = @import("std");
const c_api = @import("c_api_common.zig");
const builtin = c_api.builtin;
const engine = c_api.engine;
const backend = c_api.backend;
const ActiveEngine = c_api.ActiveEngine;
const engine_thread = c_api.engine_thread;
const api_value = c_api.api_value;
const api_bind = c_api.api_bind;
const native_sync = c_api.native_sync;
const host_wake = c_api.host_wake;
const instance_registry = c_api.instance_registry;
const engine_handle = c_api.engine_handle;
const local_scope = c_api.local_scope;
const inspector_mod = @import("inspector/root.zig");
const API_OK = c_api.API_OK;
const API_INVALID_ARGUMENT = c_api.API_INVALID_ARGUMENT;
const API_WRONG_THREAD = c_api.API_WRONG_THREAD;
const API_INSTANCE_NOT_FOUND = c_api.API_INSTANCE_NOT_FOUND;
const API_OUT_OF_MEMORY = c_api.API_OUT_OF_MEMORY;
const API_UNSUPPORTED = c_api.API_UNSUPPORTED;

var destroy_admission_hook_for_testing: ?*const fn (i32, ?*anyopaque) void = null;
var destroy_admission_hook_context_for_testing: ?*anyopaque = null;

pub const DestroyStageForTesting = enum { before_detach, after_detach, before_wake_drop, after_wake_drop };
var destroy_stage_hook_for_testing: ?*const fn (i32, DestroyStageForTesting, ?*anyopaque) void = null;
var destroy_stage_hook_context_for_testing: ?*anyopaque = null;

const DestroySignalFrame = struct {
    instance_id: i32,
    previous: ?*DestroySignalFrame,
};

threadlocal var destroy_signal_top: ?*DestroySignalFrame = null;

pub fn destroySignalsActive(instance_id: i32) bool {
    var frame = destroy_signal_top;
    while (frame) |current| : (frame = current.previous) {
        if (current.instance_id == instance_id) return true;
    }
    return false;
}

pub fn setDestroyAdmissionHookForTesting(hook: ?*const fn (i32, ?*anyopaque) void, context: ?*anyopaque) void {
    if (!builtin.is_test) return;
    destroy_admission_hook_context_for_testing = context;
    destroy_admission_hook_for_testing = hook;
}

fn notifyDestroyAdmissionHookForTesting(instance_id: i32) void {
    if (!builtin.is_test) return;
    if (destroy_admission_hook_for_testing) |hook| hook(instance_id, destroy_admission_hook_context_for_testing);
}

pub fn setDestroyStageHookForTesting(hook: ?*const fn (i32, DestroyStageForTesting, ?*anyopaque) void, context: ?*anyopaque) void {
    if (!builtin.is_test) return;
    destroy_stage_hook_context_for_testing = context;
    destroy_stage_hook_for_testing = hook;
}

fn notifyDestroyStageHookForTesting(instance_id: i32, stage: DestroyStageForTesting) void {
    if (!builtin.is_test) return;
    if (destroy_stage_hook_for_testing) |hook| hook(instance_id, stage, destroy_stage_hook_context_for_testing);
}

// ---- Library identity (compile-time -Dbackend; no instance) ----

pub const VersionInfo = extern struct {
    struct_size: u32,
    version: ?[*:0]const u8 = null,
    commit: ?[*:0]const u8 = null,
    backend: ?[*:0]const u8 = null,
};

const version_z: [:0]const u8 = @import("build_options").package_version ++ "\x00";
const commit_z: [:0]const u8 = @import("build_options").git_commit ++ "\x00";
const backend_z: [:0]const u8 = @import("build_options").backend_name ++ "\x00";

/// Reset an engine's JavaScript context (global object, bindings, retained values, timers) in-place on its warm runtime.
/// Owner-thread only, outside active turns/local scopes/buffer borrows. Currently supported on QuickJS backends.
pub export fn jsbay_engine_reset_context(engine_raw: u64) c_int {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return API_UNSUPPORTED;
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    const inst = lease.inst;
    if (inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    if (inst.isTeardownPendingAtomic()) return API_INSTANCE_NOT_FOUND;
    if (engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (local_scope.currentTurnForInstance(inst) != null) return API_INVALID_ARGUMENT;
    if (inst.loop.scheduler.isTurnActive() or !inst.loop.scheduler.allowsQueuedWork()) return API_INVALID_ARGUMENT;

    const runtime = inst.engine_handles.runtime;
    const old_ctx = inst.engine_handles.ctx;
    if (runtime == null or old_ctx == null) return API_INSTANCE_NOT_FOUND;

    // Discard any pending microtasks on the warm runtime while the old context is still valid,
    // then clear context-bound state before replacing the context.
    backend.ActiveEngineModule.c_api.jsbay_qjs_clear_pending_jobs(runtime);
    @import("runtime/timers.zig").cancelAll(inst);
    api_bind.dropInstance(id);
    @import("abi/property_keys.zig").dropInstance(id);
    api_value.resetShardForInstance(inst) catch |err| return switch (err) {
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.Failed => API_INVALID_ARGUMENT,
    };
    @import("script/cjs.zig").uninstall(id);
    @import("runtime/ref_admission.zig").forceResetBookkeeping(&inst.ref_bookkeeping);
    @import("backend/console_timers.zig").deinitInstance(id);

    if (inst.global_snapshot_atoms) |atoms| {
        backend.ActiveEngineModule.c_api.jsbay_qjs_free_global_snapshot(old_ctx, atoms, inst.global_snapshot_len);
        inst.global_snapshot_atoms = null;
        inst.global_snapshot_len = 0;
    }

    ActiveEngine.freeContext(old_ctx);
    const new_ctx = ActiveEngine.newContext(runtime) orelse {
        inst.engine_handles.ctx = null;
        return API_OUT_OF_MEMORY;
    };
    ActiveEngine.setContextOpaque(new_ctx, @ptrFromInt(@as(usize, @intCast(@as(u32, @bitCast(id))))));
    ActiveEngine.registerConsole(new_ctx);
    ActiveEngine.registerTimers(new_ctx);
    inst.engine_handles.ctx = new_ctx;
    @import("runtime/turn_directory.zig").updateContext(id, inst.generation, new_ctx);
    return API_OK;
}

/// Snapshot the current set of own properties on globalThis so jsbay_engine_reset_globals can later delete any user-added globals in microseconds without rebuilding JS intrinsics.
/// Owner-thread only, outside active turns/local scopes/buffer borrows. Supported on QuickJS backends.
pub export fn jsbay_engine_snapshot_globals(engine_raw: u64) c_int {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return API_UNSUPPORTED;
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    const inst = lease.inst;
    if (inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    if (inst.isTeardownPendingAtomic()) return API_INSTANCE_NOT_FOUND;
    if (engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (local_scope.currentTurnForInstance(inst) != null) return API_INVALID_ARGUMENT;
    if (inst.loop.scheduler.isTurnActive() or !inst.loop.scheduler.allowsQueuedWork()) return API_INVALID_ARGUMENT;

    const ctx = inst.engine_handles.ctx orelse return API_INSTANCE_NOT_FOUND;
    const c = backend.ActiveEngineModule.c_api;
    var atoms: ?[*]u32 = null;
    var len: usize = 0;
    if (c.jsbay_qjs_snapshot_globals(ctx, &atoms, &len) != 0) return API_OUT_OF_MEMORY;
    if (inst.global_snapshot_atoms) |old_atoms| {
        c.jsbay_qjs_free_global_snapshot(ctx, old_atoms, inst.global_snapshot_len);
    }
    inst.global_snapshot_atoms = atoms;
    inst.global_snapshot_len = len;
    return API_OK;
}

/// Fast warm-context global reset: deletes any own properties added to globalThis since jsbay_engine_snapshot_globals, cancels pending timers, and revokes retained values without destroying JS intrinsics.
/// Note: does not revert mutations to built-in prototypes (e.g. Object.prototype); use jsbay_engine_reset_context for full intrinsic isolation against untrusted scripts.
pub export fn jsbay_engine_reset_globals(engine_raw: u64) c_int {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return API_UNSUPPORTED;
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    const inst = lease.inst;
    if (inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    if (inst.isTeardownPendingAtomic()) return API_INSTANCE_NOT_FOUND;
    if (engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (local_scope.currentTurnForInstance(inst) != null) return API_INVALID_ARGUMENT;
    if (inst.loop.scheduler.isTurnActive() or !inst.loop.scheduler.allowsQueuedWork()) return API_INVALID_ARGUMENT;

    const ctx = inst.engine_handles.ctx orelse return API_INSTANCE_NOT_FOUND;
    const c = backend.ActiveEngineModule.c_api;
    if (inst.engine_handles.runtime) |rt| c.jsbay_qjs_clear_pending_jobs(rt);
    if (inst.timers.entries.count() != 0) @import("runtime/timers.zig").cancelAll(inst);
    api_value.resetShardForInstance(inst) catch |err| return switch (err) {
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.Failed => API_INVALID_ARGUMENT,
    };
    const rc = c.jsbay_qjs_reset_globals(ctx, inst.global_snapshot_atoms, inst.global_snapshot_len);
    if (rc == -1) return API_OUT_OF_MEMORY;
    if (rc != 0) return API_INVALID_ARGUMENT;
    return API_OK;
}

/// Fill `out` with process-wide build identity. See `include/jsbay.h`.
pub export fn jsbay_engine_version(out: ?*VersionInfo) c_int {
    const info = out orelse return API_INVALID_ARGUMENT;
    // Do not touch fields when struct_size is too small: a C caller may have allocated only the prefix.
    if (info.struct_size < @sizeOf(VersionInfo)) return API_INVALID_ARGUMENT;
    info.version = version_z.ptr;
    info.commit = commit_z.ptr;
    info.backend = backend_z.ptr;
    return API_OK;
}

pub export fn jsbay_engine_destroy(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    const generation = decoded.generation;
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (destroySignalsActive(id)) return API_INVALID_ARGUMENT;
    // Choose the instance lifetime and close its public admission before touching any ID-indexed host state.
    switch (instance_registry.closeAdmissionForGeneration(id, generation)) {
        .not_found => return API_INSTANCE_NOT_FOUND,
        .already_closing => {
            if (!api_value.isOwner(id) and !engine_thread.isTeardownOwnerThread(id, generation)) {
                engine_thread.waitGenerationGone(id, generation);
            }
            return API_INSTANCE_NOT_FOUND;
        },
        .closed_now => {},
    }
    notifyDestroyAdmissionHookForTesting(id);
    notifyDestroyStageHookForTesting(id, .before_detach);
    notifyDestroyStageHookForTesting(id, .before_wake_drop);

    const signals = instance_registry.beginTeardownSignals(id, generation) orelse {
        engine.destroyForGeneration(id, generation);
        return API_OK;
    };
    {
        var frame = DestroySignalFrame{
            .instance_id = id,
            .previous = destroy_signal_top,
        };
        destroy_signal_top = &frame;
        defer {
            destroy_signal_top = frame.previous;
            signals.end();
        }

        // Deferred destroy must detach the owner's loop and silence host notifications before returning to the callback.
        if (api_value.isOwner(id)) {
            signals.ptrs.loop.detach();
            notifyDestroyStageHookForTesting(id, .after_detach);
        }
        host_wake.drop(id);
        notifyDestroyStageHookForTesting(id, .after_wake_drop);
        native_sync.cancelForInstance(id);
    }
    engine.destroyForGeneration(id, generation);
    engine_handle.releaseInstanceId(id);
    return API_OK;
}

/// Listen for a DevTools connection. `port` 0 picks an ephemeral port. On success, `out_port` receives the bound port when it is non-NULL.
pub export fn jsbay_engine_inspector_start(engine_raw: u64, port: u16, out_port: ?*u16) c_int {
    if (out_port) |slot| slot.* = 0;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    if (lease.inst.monoCtx() == null) return API_INSTANCE_NOT_FOUND;
    const handle = inspector_mod.start(id, .{ .port = port }) catch |err| return switch (err) {
        error.UnsupportedFeature => API_UNSUPPORTED,
        error.UnsupportedPlatform => API_UNSUPPORTED,
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.InstanceNotFound => API_INSTANCE_NOT_FOUND,
        error.AlreadyStarted, error.EngineThreadViolation, error.TransportStartFailed => API_INVALID_ARGUMENT,
    };
    if (out_port) |slot| slot.* = inspector_mod.boundPort(handle);
    return API_OK;
}

/// Close the inspector for this instance. Safe if none is running.
pub export fn jsbay_engine_inspector_stop(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    inspector_mod.dropInstance(id);
    return API_OK;
}
