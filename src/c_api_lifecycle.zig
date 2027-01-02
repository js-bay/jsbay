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

var fail_next_reset_context_alloc_for_testing: bool = false;

pub fn failNextResetContextAllocForTesting() void {
    if (!builtin.is_test) return;
    fail_next_reset_context_alloc_for_testing = true;
}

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

const ResetGuardFrame = struct {
    instance_id: i32,
    previous: ?*ResetGuardFrame,
};

threadlocal var reset_guard_top: ?*ResetGuardFrame = null;

pub fn isResetActive(instance_id: i32) bool {
    var frame = reset_guard_top;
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

/// Shared reentrancy and ownership gate for warm context/global reset APIs.
///
/// Rejects calls from non-owner threads, during teardown, or inside any active access frame, eval/turn/local-scope/task callback, wake notification, or buffer borrow.
fn validateResetPreconditions(inst: *@import("runtime/instance_map.zig").EngineInstance, id: i32) c_int {
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    if (inst.isTeardownPendingAtomic()) return API_INSTANCE_NOT_FOUND;
    if (destroySignalsActive(id)) return API_INVALID_ARGUMENT;
    if (isResetActive(id) or inst.isResetInProgressAtomic()) return API_INVALID_ARGUMENT;
    if (engine_thread.isEvalActiveOnCurrentThread(id)) return API_INVALID_ARGUMENT;
    if (c_api.value_operation.hasActiveAccessFrame(id)) return API_INVALID_ARGUMENT;
    if (@import("runtime/dispatch.zig").isRunningTaskForInstance(id)) return API_INVALID_ARGUMENT;
    if (engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (local_scope.currentTurnForInstance(inst) != null) return API_INVALID_ARGUMENT;
    if (inst.loop.scheduler.isTurnActive() or !inst.loop.scheduler.allowsQueuedWork()) return API_INVALID_ARGUMENT;
    return API_OK;
}

/// Reset an engine's JavaScript context (global object, bindings, retained values, timers) in-place on its warm runtime.
///
/// Owner-thread only, outside active access scopes/turns/local scopes/buffer borrows. Currently supported on QuickJS backends.
pub export fn jsbay_engine_reset_context(engine_raw: u64) c_int {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return API_UNSUPPORTED;
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    const inst = lease.inst;
    if (inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    const gate = validateResetPreconditions(inst, id);
    if (gate != API_OK) return gate;

    const runtime = inst.engine_handles.runtime;
    const old_ctx = inst.engine_handles.ctx;
    if (runtime == null or old_ctx == null) return API_INSTANCE_NOT_FOUND;

    var reset_frame = ResetGuardFrame{ .instance_id = id, .previous = reset_guard_top };
    reset_guard_top = &reset_frame;
    instance_registry.setResetInProgressLocked(inst, true);
    defer {
        instance_registry.setResetInProgressLocked(inst, false);
        reset_guard_top = reset_frame.previous;
    }

    const turn_directory = @import("runtime/turn_directory.zig");
    // Invalidate and drain fast-turn metadata before freeing or mutating context-bound state so no subsequent fast-turn admission can ever observe the retired old_ctx.
    turn_directory.invalidateFastContext(id, inst.generation);

    // Release all context-bound per-instance resources via the shared teardown helper while old_ctx is still valid, before replacing the context.
    engine.releaseContextBoundResources(id, inst, true);

    inst.engine_handles.ctx = null;
    // freeContext drops rejection registrations. Keep them across a warm context reset, but discard queued rejection values from the previous context.
    const saved_rejections = backend.ActiveEngineModule.exception.saveRejectionRegistrations(id);
    backend.ActiveEngineModule.exception.dropQueuedRejections(old_ctx);
    ActiveEngine.freeContext(old_ctx);
    const new_ctx = blk: {
        if (builtin.is_test and fail_next_reset_context_alloc_for_testing) {
            fail_next_reset_context_alloc_for_testing = false;
            break :blk null;
        }
        break :blk ActiveEngine.newContext(runtime);
    } orelse {
        // The old context is already gone. Close task admission so no later submission can be queued against a context-less instance; destroy still works because it looks the instance up by generation.
        inst.task_admission_closed = true;
        inst.native_task_queue.mutex.lock();
        inst.native_task_queue.closed = true;
        inst.native_task_queue.mutex.unlock();
        turn_directory.setClosing(id, inst.generation);
        return API_OUT_OF_MEMORY;
    };
    backend.ActiveEngineModule.exception.restoreRejectionRegistrations(id, saved_rejections);
    ActiveEngine.setContextOpaque(new_ctx, @ptrFromInt(@as(usize, @intCast(@as(u32, @bitCast(id))))));
    ActiveEngine.registerConsole(new_ctx);
    ActiveEngine.registerTimers(new_ctx);
    inst.has_weakref_intrinsics = backend.ActiveEngineModule.weak.captureWeakRefIntrinsics(
        new_ctx,
        &inst.weakref_ctor,
        &inst.weakref_deref,
    );
    inst.engine_handles.ctx = new_ctx;
    turn_directory.updateContext(id, inst.generation, new_ctx);
    return API_OK;
}

/// Snapshot the current set of own properties on globalThis so jsbay_engine_reset_globals can later delete any user-added globals in microseconds without rebuilding JS intrinsics.
///
/// Owner-thread only, outside active access scopes/turns/local scopes/buffer borrows. Supported on QuickJS backends.
pub export fn jsbay_engine_snapshot_globals(engine_raw: u64) c_int {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return API_UNSUPPORTED;
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    const inst = lease.inst;
    if (inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    const gate = validateResetPreconditions(inst, id);
    if (gate != API_OK) return gate;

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

fn pendingJobs(pending: anytype) bool {
    return if (@TypeOf(pending) == bool) pending else pending != 0;
}

/// Fast warm-context global reset: deletes any own properties added to globalThis since jsbay_engine_snapshot_globals, cancels pending timers/async promises/jobs, and revokes retained values without destroying JS intrinsics.
///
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
    const gate = validateResetPreconditions(inst, id);
    if (gate != API_OK) return gate;

    const ctx = inst.engine_handles.ctx orelse return API_INSTANCE_NOT_FOUND;
    var reset_frame = ResetGuardFrame{ .instance_id = id, .previous = reset_guard_top };
    reset_guard_top = &reset_frame;
    instance_registry.setResetInProgressLocked(inst, true);
    defer {
        instance_registry.setResetInProgressLocked(inst, false);
        reset_guard_top = reset_frame.previous;
    }

    engine.cancelQueuedSubmissions(id, inst);
    const c = backend.ActiveEngineModule.c_api;
    if (inst.engine_handles.runtime) |rt| c.jsbay_qjs_clear_pending_jobs(rt);
    if (comptime @import("build_options").inspector) @import("inspector/async_stack.zig").dropQueuedJobs(id);
    backend.ActiveEngineModule.exception.dropQueuedRejections(ctx);
    @import("abi/api_async.zig").cancelForInstance(@import("types.zig").InstanceId.fromInt(id));
    if (inst.timers.entries.count() != 0) @import("runtime/timers.zig").cancelAll(inst);
    @import("backend/console_timers.zig").deinitInstance(id);
    api_value.resetShardForInstance(inst);
    const rc = c.jsbay_qjs_reset_globals(ctx, inst.global_snapshot_atoms, inst.global_snapshot_len);
    // Releasing deleted globals, timers, and retained handles can free FinalizationRegistry targets whose cleanup callbacks belong to the previous request. QuickJS-NG queues those callbacks when the target is freed, while QuickJS queues them during GC, so collect and discard jobs until none remain. Discarding a job can free more targets and queue more callbacks, and a host finalizer can queue a deferred rejection, so drop queued rejections again afterwards while keeping tracker and observer registrations.
    if (inst.engine_handles.runtime) |rt| {
        var quiet_collections: u8 = 0;
        while (quiet_collections < 2) {
            if (pendingJobs(c.qjs.JS_IsJobPending(rt))) {
                c.jsbay_qjs_clear_pending_jobs(rt);
                quiet_collections = 0;
                continue;
            }
            ActiveEngine.runGc(rt);
            if (pendingJobs(c.qjs.JS_IsJobPending(rt))) {
                quiet_collections = 0;
            } else {
                quiet_collections += 1;
            }
        }
        if (comptime @import("build_options").inspector) @import("inspector/async_stack.zig").dropQueuedJobs(id);
    }
    backend.ActiveEngineModule.exception.dropQueuedRejections(ctx);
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
    if (destroySignalsActive(id) or isResetActive(id)) return API_INVALID_ARGUMENT;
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
    if (isResetActive(id)) return API_INVALID_ARGUMENT;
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
