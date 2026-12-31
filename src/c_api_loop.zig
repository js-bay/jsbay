//! Event loop, runtime control, submission queue, resource limits, and observability C ABI exports.
const std = @import("std");
const c_api = @import("c_api_common.zig");
const engine = c_api.engine;
const types = c_api.types;
const runtime_control = c_api.runtime_control;
const engine_thread = c_api.engine_thread;
const api_value = c_api.api_value;
const native_sync = c_api.native_sync;
const host_wake = c_api.host_wake;
const submission = c_api.submission;
const instance_registry = c_api.instance_registry;
const turn_directory = @import("runtime/turn_directory.zig");
const api_async = c_api.api_async;
const interrupt_control = c_api.interrupt_control;
const engine_handle = c_api.engine_handle;
const ShutdownStatusC = c_api.ShutdownStatusC;
const resource_limits = c_api.resource_limits;
const ResourceLimitsC = c_api.ResourceLimitsC;
const ResourceUsageC = c_api.ResourceUsageC;
const ResourceGlobalUsageC = c_api.ResourceGlobalUsageC;
const resource_global_usage_legacy_size = c_api.resource_global_usage_legacy_size;
const AdmissionClassC = c_api.AdmissionClassC;
const InstanceSnapshotC = c_api.InstanceSnapshotC;
const limitsFromC = c_api.limitsFromC;
const LoopSchedule = c_api.LoopSchedule;
const LoopCancel = c_api.LoopCancel;
const Utf8 = c_api.Utf8;
const checkedUtf8 = c_api.checkedUtf8;
const API_OK = c_api.API_OK;
const API_INVALID_ARGUMENT = c_api.API_INVALID_ARGUMENT;
const API_WRONG_THREAD = c_api.API_WRONG_THREAD;
const API_INSTANCE_NOT_FOUND = c_api.API_INSTANCE_NOT_FOUND;
const API_OUT_OF_MEMORY = c_api.API_OUT_OF_MEMORY;
const API_UNSUPPORTED = c_api.API_UNSUPPORTED;
const API_LOOP_FAILED = c_api.API_LOOP_FAILED;
const noEmbeddedNul = c_api.noEmbeddedNul;
const beginReleaseApiOp = c_api.beginReleaseApiOp;
const beginReleaseApiOpForGeneration = c_api.beginReleaseApiOpForGeneration;

pub export fn jsbay_engine_attach_loop(engine_raw: u64, schedule: ?LoopSchedule, cancel: ?LoopCancel, user_data: ?*anyopaque) c_int {
    if (schedule == null or cancel == null) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (instance_registry.generationOf(id) != decoded.generation or instance_registry.isTeardownPending(id) or !api_value.hasOwner(id)) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return if (instance_registry.generationOf(id) != decoded.generation) API_INSTANCE_NOT_FOUND else API_WRONG_THREAD;
    const lease = engine_thread.beginEvalForGeneration(id, decoded.generation);
    if (!lease.allowed) {
        if (lease.failure == .out_of_memory) return API_OUT_OF_MEMORY;
        return if (instance_registry.generationOf(id) != decoded.generation or instance_registry.isTeardownPending(id)) API_INSTANCE_NOT_FOUND else API_WRONG_THREAD;
    }
    defer engine.finishEvalEntry(id, lease);
    engine.attachLoop(id, .{ .context = user_data, .schedule = schedule.?, .cancel = cancel.? }) catch |err| {
        if (err == error.ScheduleFailed) {
            @import("runtime/engine_events.zig").fireLoopFailed(id);
            return API_LOOP_FAILED;
        }
        if (err == error.InstanceNotFound) return API_INSTANCE_NOT_FOUND;
        return API_INVALID_ARGUMENT;
    };
    return API_OK;
}

pub const test_only = if (@import("builtin").is_test) struct {
    pub var after_detach_admission: ?*const fn (?*anyopaque) void = null;
    pub var context: ?*anyopaque = null;
} else struct {};

pub export fn jsbay_engine_detach_loop(engine_raw: u64) c_int {
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (instance_registry.generationOf(id) != decoded.generation or !api_value.hasOwner(id)) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return if (instance_registry.generationOf(id) != decoded.generation) API_INSTANCE_NOT_FOUND else API_WRONG_THREAD;
    const lease = engine_thread.beginEvalForGeneration(id, decoded.generation);
    if (!lease.allowed) {
        if (lease.failure == .out_of_memory) return API_OUT_OF_MEMORY;
        return if (instance_registry.generationOf(id) != decoded.generation or instance_registry.isTeardownPending(id)) API_INSTANCE_NOT_FOUND else API_WRONG_THREAD;
    }
    defer engine.finishEvalEntry(id, lease);
    if (@import("builtin").is_test) {
        if (test_only.after_detach_admission) |hook| hook(test_only.context);
    }
    // The generation-scoped eval lease keeps the driver alive even if destroy has closed control admission.
    const ptrs = instance_registry.getPtrs(id) orelse return API_INSTANCE_NOT_FOUND;
    ptrs.loop.detach();
    return API_OK;
}

pub export fn jsbay_engine_loop_status(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(decoded.id)) return API_WRONG_THREAD;
    // LOOP_FAILED events are emitted from attach/run failure paths to avoid per-poll spam.
    return if (lease.ptrs.loop.lastError() != null) API_LOOP_FAILED else API_OK;
}

pub export fn jsbay_engine_run_loop(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    {
        const lease = instance_registry.beginControlPlane(id) orelse return API_INSTANCE_NOT_FOUND;
        defer lease.end();
        if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
        if (!api_value.isOwner(id)) return API_WRONG_THREAD;
        if (lease.ptrs.loop.lastError() != null) return API_LOOP_FAILED;
        if (lease.ptrs.loop.isAttached()) return API_INVALID_ARGUMENT;
    }
    engine.runEventLoopCheckedForGeneration(id, decoded.generation) catch |err| {
        if (err == error.ScheduleFailed) {
            @import("runtime/engine_events.zig").fireLoopFailed(id);
            return API_LOOP_FAILED;
        }
        return if (instance_registry.generationOf(id) != decoded.generation or instance_registry.isTeardownPending(id)) API_INSTANCE_NOT_FOUND else API_INVALID_ARGUMENT;
    };
    return API_OK;
}

pub export fn jsbay_engine_stop_loop(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    // Control-plane lease: refuse teardown_pending and keep Driver alive until this returns.
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    lease.ptrs.loop.requestStop();
    return API_OK;
}

/// Thread-safe keep-alive pause. Soft-cancels a pending platform schedule (Host.cancel must remain reusable) without detaching or clearing timers/tasks/VM state.
pub export fn jsbay_engine_suspend(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    lease.ptrs.loop.suspendScheduling();
    return API_OK;
}

/// Thread-safe resume after `jsbay_engine_suspend`. Re-schedules attached work for monotonic catch-up; does not recreate the engine.
pub export fn jsbay_engine_resume(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    lease.ptrs.loop.resumeScheduling();
    return API_OK;
}

/// Thread-safe. Writes suspension state to *out_suspended.
pub export fn jsbay_engine_is_suspended(engine_raw: u64, out_suspended: ?*bool) c_int {
    const slot = out_suspended orelse return API_INVALID_ARGUMENT;
    slot.* = false;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    slot.* = lease.ptrs.loop.isSuspended();
    return API_OK;
}

pub fn testSetWakeHandler(instance_id: c_int, handler: ?host_wake.Handler, user_data: ?*anyopaque) c_int {
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id);
    if (instance_registry.isTeardownPending(id) or engine.getContext(id) == null) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    host_wake.set(id, handler, user_data) catch return API_OUT_OF_MEMORY;
    return API_OK;
}

pub const jsbay_engine_request_interrupt = interrupt_control.jsbay_engine_request_interrupt;

pub export fn jsbay_engine_cancel(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    const lease = instance_registry.beginControlPlane(id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const accepted = runtime_control.requestShutdownCancel(id);
    if (!accepted) return API_INSTANCE_NOT_FOUND;
    native_sync.cancelForInstance(id);
    api_async.cancelGeneration(types.InstanceId.fromInt(id), decoded.generation);
    return API_OK;
}

/// Clear a previously requested interrupt before evaluating more JavaScript.
pub export fn jsbay_engine_clear_interrupt(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    if (turn_directory.acquireFastTurn(decoded.id, engine_thread.currentThreadIdFast())) |fast_lease| {
        defer fast_lease.release();
        if (fast_lease.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
        if (runtime_control.tryClearInterruptFast(fast_lease.inst)) return API_OK;
    }
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    return if (runtime_control.clearInterrupt(id)) API_OK else API_INSTANCE_NOT_FOUND;
}

/// Arm a relative execution limit without blocking the caller. Zero disables the limit.
pub export fn jsbay_engine_set_execution_time_limit(engine_raw: u64, millis: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    if (turn_directory.acquireFastTurn(decoded.id, engine_thread.currentThreadIdFast())) |fast_lease| {
        defer fast_lease.release();
        if (fast_lease.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
        if (runtime_control.trySetExecutionTimeLimitFast(fast_lease.inst, millis)) |deadline| {
            native_sync.tightenDeadlinesForInstance(decoded.id, deadline);
            return API_OK;
        }
    }
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    switch (runtime_control.setExecutionTimeLimitStatus(id, millis)) {
        .ok => {},
        .unsupported => return API_UNSUPPORTED,
        .not_found => return API_INSTANCE_NOT_FOUND,
    }
    if (runtime_control.executionDeadlineMillis(id)) |deadline| {
        native_sync.tightenDeadlinesForInstance(id, deadline);
    }
    return API_OK;
}

pub export fn jsbay_engine_set_execution_budget(engine_raw: u64, millis: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    switch (runtime_control.setExecutionBudgetStatus(id, millis)) {
        .ok => {},
        .unsupported => return API_UNSUPPORTED,
        .not_found => return API_INSTANCE_NOT_FOUND,
    }
    return API_OK;
}

/// Thread-safe shutdown deadline. A successful begin also tightens native synchronous waits that were already in progress.
pub export fn jsbay_engine_begin_shutdown(engine_raw: u64, millis: u64) c_int {
    if (millis == 0) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    const lease = instance_registry.beginControlPlane(id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const accepted = runtime_control.beginShutdown(id, millis);
    if (!accepted) return API_INVALID_ARGUMENT;
    if (runtime_control.effectiveExecutionDeadlineMillis(id)) |deadline| {
        native_sync.tightenDeadlinesForInstance(id, deadline);
    }
    return API_OK;
}

/// Thread-safe shutdown status query.
pub export fn jsbay_engine_shutdown_status(engine_raw: u64, out: ?*ShutdownStatusC) c_int {
    const destination = out orelse return API_INVALID_ARGUMENT;
    destination.* = .{ .phase = 0, .remaining_ms = 0 };
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    const lease = instance_registry.beginControlPlane(id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const status = runtime_control.shutdownStatus(id) orelse return API_INSTANCE_NOT_FOUND;
    destination.* = .{ .phase = @backingInt(status.phase), .remaining_ms = status.remaining_ms };
    return API_OK;
}

pub fn acceptsPublicSubmission(instance_id: i32, generation: u64) bool {
    return instance_registry.withInstanceReturn(instance_id, struct {
        expected_generation: u64,

        pub fn call(self: @This(), inst: *instance_registry.EngineInstance) ?bool {
            return inst.generation == self.expected_generation and
                !inst.teardown_pending and
                !inst.task_admission_closed and
                !inst.isResetInProgressAtomic() and
                inst.monoCtx() != null;
        }
    }{ .expected_generation = generation }) orelse false;
}

pub export fn jsbay_engine_post_script(engine_raw: u64, source_arg: Utf8, filename_arg: Utf8, callback: ?submission.Callback, user_data: ?*anyopaque) c_int {
    const source = checkedUtf8(source_arg) orelse return API_INVALID_ARGUMENT;
    const filename = checkedUtf8(filename_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    if (!acceptsPublicSubmission(decoded.id, decoded.generation)) return API_INSTANCE_NOT_FOUND;
    submission.postScriptChecked(decoded.id, decoded.generation, source, filename, callback, user_data) catch |err| return switch (err) {
        error.ShutdownInProgress => API_INSTANCE_NOT_FOUND,
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.QueueRejected => if (!acceptsPublicSubmission(decoded.id, decoded.generation)) API_INSTANCE_NOT_FOUND else API_OUT_OF_MEMORY,
    };
    return API_OK;
}

pub export fn jsbay_engine_post_fence(engine_raw: u64, seal_shutdown: bool, callback: ?submission.Callback, user_data: ?*anyopaque) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    if (!acceptsPublicSubmission(decoded.id, decoded.generation)) return API_INSTANCE_NOT_FOUND;
    submission.postFenceChecked(decoded.id, decoded.generation, seal_shutdown, callback, user_data) catch |err| return switch (err) {
        error.ShutdownInProgress => API_INSTANCE_NOT_FOUND,
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.QueueRejected => if (!acceptsPublicSubmission(decoded.id, decoded.generation)) API_INSTANCE_NOT_FOUND else API_OUT_OF_MEMORY,
    };
    return API_OK;
}

/// Cap the runtime's heap at `bytes` (0 = unlimited). QuickJS enforces it via JS_SetMemoryLimit. Backends without a heap-cap API return JSBAY_UNSUPPORTED.
pub export fn jsbay_engine_set_memory_limit(engine_raw: u64, bytes: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    return if (runtime_control.setMemoryLimit(id, bytes)) API_OK else API_UNSUPPORTED;
}

pub export fn jsbay_engine_set_resource_limits(engine_raw: u64, limits: ?*const ResourceLimitsC) c_int {
    // limitsFromC(null) yields defaults; set requires an explicit struct.
    if (limits == null) return API_INVALID_ARGUMENT;
    const parsed = limitsFromC(limits) orelse return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(decoded.id)) return API_WRONG_THREAD;
    lease.inst.resources.setLimits(parsed);
    return API_OK;
}

pub export fn jsbay_engine_get_resource_usage(engine_raw: u64, out: ?*ResourceUsageC) c_int {
    const slot = out orelse return API_INVALID_ARGUMENT;
    if (slot.struct_size < @sizeOf(ResourceUsageC)) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(decoded.id)) return API_WRONG_THREAD;
    const snap = lease.inst.resources.usage();
    slot.* = .{
        .struct_size = @sizeOf(ResourceUsageC),
        .timers = snap.counts[@backingInt(resource_limits.Kind.timer)],
        .tsfn_handles = snap.counts[@backingInt(resource_limits.Kind.tsfn_handle)],
        .pending_calls = snap.counts[@backingInt(resource_limits.Kind.tsfn_call)],
        .native_tasks = snap.counts[@backingInt(resource_limits.Kind.native_task)],
        .script_tasks = snap.counts[@backingInt(resource_limits.Kind.script_task)],
        .pending_bytes = snap.bytes,
        .max_timers = snap.limits.max_timers,
        .max_tsfn_handles = snap.limits.max_tsfn_handles,
        .max_pending_calls = snap.limits.max_pending_calls,
        .max_pending_bytes = snap.limits.max_pending_bytes,
        .max_pending_tasks = snap.limits.max_pending_tasks,
    };
    return API_OK;
}

pub export fn jsbay_resource_global_usage(out: ?*ResourceGlobalUsageC) c_int {
    const slot = out orelse return API_INVALID_ARGUMENT;
    if (slot.struct_size < resource_global_usage_legacy_size) return API_INVALID_ARGUMENT;
    const snap = resource_limits.globalUsage();
    const want_headroom = slot.struct_size >= @sizeOf(ResourceGlobalUsageC);
    const written_size: u32 = if (want_headroom) @sizeOf(ResourceGlobalUsageC) else @intCast(resource_global_usage_legacy_size);
    // Fill legacy fields first (always).
    slot.timers = snap.counts[@backingInt(resource_limits.Kind.timer)];
    slot.tsfn_handles = snap.counts[@backingInt(resource_limits.Kind.tsfn_handle)];
    slot.pending_calls = snap.counts[@backingInt(resource_limits.Kind.tsfn_call)];
    slot.native_tasks = snap.counts[@backingInt(resource_limits.Kind.native_task)];
    slot.script_tasks = snap.counts[@backingInt(resource_limits.Kind.script_task)];
    slot.pending_bytes = snap.bytes;
    slot.max_timers = snap.caps[@backingInt(resource_limits.Kind.timer)];
    slot.max_tsfn_handles = snap.caps[@backingInt(resource_limits.Kind.tsfn_handle)];
    slot.max_pending_calls = snap.caps[@backingInt(resource_limits.Kind.tsfn_call)];
    slot.max_native_tasks = snap.caps[@backingInt(resource_limits.Kind.native_task)];
    slot.max_script_tasks = snap.caps[@backingInt(resource_limits.Kind.script_task)];
    slot.max_pending_bytes = snap.byte_cap;
    if (want_headroom) {
        slot.fg_headroom_timers = snap.fg_headrooms[@backingInt(resource_limits.Kind.timer)];
        slot.fg_headroom_tsfn_handles = snap.fg_headrooms[@backingInt(resource_limits.Kind.tsfn_handle)];
        slot.fg_headroom_pending_calls = snap.fg_headrooms[@backingInt(resource_limits.Kind.tsfn_call)];
        slot.fg_headroom_native_tasks = snap.fg_headrooms[@backingInt(resource_limits.Kind.native_task)];
        slot.fg_headroom_script_tasks = snap.fg_headrooms[@backingInt(resource_limits.Kind.script_task)];
        slot.fg_headroom_pending_bytes = snap.fg_byte_headroom;
        slot.bg_effective_max_timers = snap.bg_effective_caps[@backingInt(resource_limits.Kind.timer)];
        slot.bg_effective_max_tsfn_handles = snap.bg_effective_caps[@backingInt(resource_limits.Kind.tsfn_handle)];
        slot.bg_effective_max_pending_calls = snap.bg_effective_caps[@backingInt(resource_limits.Kind.tsfn_call)];
        slot.bg_effective_max_native_tasks = snap.bg_effective_caps[@backingInt(resource_limits.Kind.native_task)];
        slot.bg_effective_max_script_tasks = snap.bg_effective_caps[@backingInt(resource_limits.Kind.script_task)];
        slot.bg_effective_max_pending_bytes = snap.bg_effective_byte_cap;
    }
    slot.struct_size = written_size;
    return API_OK;
}

/// Any thread. Future admissions only; does not drop live reservations. Does not auto-flip on suspend/resume.
pub export fn jsbay_engine_set_admission_class(engine_raw: u64, cls: c_int) c_int {
    const class: resource_limits.AdmissionClass = switch (cls) {
        @backingInt(AdmissionClassC.foreground) => .foreground,
        @backingInt(AdmissionClassC.background) => .background,
        else => return API_INVALID_ARGUMENT,
    };
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    lease.inst.resources.setAdmissionClass(class);
    return API_OK;
}

pub export fn jsbay_engine_get_admission_class(engine_raw: u64, out: ?*AdmissionClassC) c_int {
    const slot = out orelse return API_INVALID_ARGUMENT;
    slot.* = .foreground;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    slot.* = switch (lease.inst.resources.admissionClass()) {
        .foreground => .foreground,
        .background => .background,
    };
    return API_OK;
}

/// Any thread. Writes up to `cap` live handles into `out_engines` and stores the total live count in `out_count`.
pub export fn jsbay_engine_list(out_engines: ?[*]u64, cap: usize, out_count: ?*usize) c_int {
    const count_slot = out_count orelse return API_INVALID_ARGUMENT;
    count_slot.* = 0;
    if (cap > 0 and out_engines == null) return API_INVALID_ARGUMENT;
    count_slot.* = instance_registry.listHandles(out_engines, cap);
    return API_OK;
}

/// Any thread. Control-plane lease refuses teardown_pending and keeps Driver alive for the scalar copy.
pub export fn jsbay_engine_snapshot(engine_raw: u64, out: ?*InstanceSnapshotC) c_int {
    const slot = out orelse return API_INVALID_ARGUMENT;
    if (slot.struct_size < @sizeOf(InstanceSnapshotC)) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const inst = lease.inst;
    const ctrl = lease.ptrs.loop.controlSnapshot();
    // bit2 teardown_pending is intentionally unused: beginControlPlane refuses teardown, so it is never observable here.
    const flags = ctrl.flags;

    inst.task_mutex.lock();
    const script_queued = inst.task_queue.pendingLen();
    inst.task_mutex.unlock();

    inst.native_task_queue.mutex.lock();
    const native_queued = inst.native_task_queue.pendingLen();
    inst.native_task_queue.mutex.unlock();

    // Timer HashMap put/remove/cancelAll mutate under the instance-map registry mutex (withInstance). Sample under that lock.
    const timers_reg = instance_registry.withInstanceReturn(decoded.id, struct {
        pub fn call(_: @This(), sample: *instance_registry.EngineInstance) ?usize {
            return sample.timers.entries.count();
        }
    }{}) orelse 0;
    const usage = inst.resources.usage();
    const owner_tid = api_value.ownerThreadId(decoded.id) orelse 0;
    const class: AdmissionClassC = switch (inst.resources.admissionClass()) {
        .foreground => .foreground,
        .background => .background,
    };

    slot.* = .{
        .struct_size = @sizeOf(InstanceSnapshotC),
        .engine = engine_raw,
        .owner_thread_id = owner_tid,
        .loop_mode = ctrl.mode,
        .flags = flags,
        .admission_class = class,
        .timers_reserved = usage.counts[@backingInt(resource_limits.Kind.timer)],
        .timers_registered = timers_reg,
        .script_tasks_queued = script_queued,
        .native_tasks_queued = native_queued,
        .pending_bytes = usage.bytes,
        .max_timers = usage.limits.max_timers,
        .max_pending_tasks = usage.limits.max_pending_tasks,
        .max_pending_bytes = usage.limits.max_pending_bytes,
    };
    return API_OK;
}

pub export fn jsbay_engine_is_destroyed(engine_raw: u64, out_destroyed: ?*bool) c_int {
    const slot = out_destroyed orelse return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse {
        slot.* = true;
        return API_OK;
    };
    slot.* = instance_registry.isDestroyed(decoded.id, decoded.generation);
    return API_OK;
}

/// Owner-thread memory snapshot. Fills zeros first.
pub const MemoryUsageC = extern struct {
    struct_size: u32,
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

pub export fn jsbay_engine_get_memory_usage(engine_raw: u64, out_usage: ?*MemoryUsageC) c_int {
    const out = out_usage orelse return API_INVALID_ARGUMENT;
    const caller_size = out.struct_size;
    if (caller_size < @sizeOf(MemoryUsageC)) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    const snap = runtime_control.getMemoryUsage(id) orelse return API_INSTANCE_NOT_FOUND;
    var filled = MemoryUsageC{
        .struct_size = caller_size,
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
    const copy_len = @min(caller_size, @sizeOf(MemoryUsageC));
    const src: [*]const u8 = @ptrCast(&filled);
    const dst: [*]u8 = @ptrCast(out);
    @memset(dst[0..caller_size], 0);
    @memcpy(dst[0..copy_len], src[0..copy_len]);
    out.struct_size = caller_size;
    return API_OK;
}

/// Owner-thread forced GC. Uses an eval admission lease so concurrent off-thread destroy waits while re-entrant finalizer teardown defers cleanly.
pub export fn jsbay_engine_run_gc(engine_raw: u64) c_int {
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    var op = switch (beginReleaseApiOpForGeneration(id, decoded.generation)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    if (op.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    return if (runtime_control.runGc(id)) API_OK else API_INSTANCE_NOT_FOUND;
}

/// Asynchronous GC request posted to the engine event loop. Redundant requests are debounced.
pub export fn jsbay_engine_post_gc(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    _ = submission.postGc(decoded.id, decoded.generation) catch |err| return switch (err) {
        error.InstanceNotFound, error.StaleGeneration, error.ShutdownInProgress => API_INSTANCE_NOT_FOUND,
        error.OutOfMemory, error.QueueRejected => API_OUT_OF_MEMORY,
    };
    return API_OK;
}

pub const engine_events = @import("runtime/engine_events.zig");

/// Owner-thread telemetry handler registration. Pass null handler to clear.
pub export fn jsbay_engine_set_event_handler(
    engine_raw: u64,
    handler: ?types.EngineEventHandler,
    user_data: ?*anyopaque,
) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    return if (engine_events.setHandler(id, handler, user_data)) API_OK else API_INSTANCE_NOT_FOUND;
}

/// Owner-thread typed asynchronous-error observer registration.
pub export fn jsbay_engine_set_error_observer(
    engine_raw: u64,
    observer: ?types.ErrorObserver,
    user_data: ?*anyopaque,
) c_int {
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (instance_registry.generationOf(id) != decoded.generation or instance_registry.isTeardownPending(id) or !api_value.hasOwner(id)) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return if (instance_registry.generationOf(id) != decoded.generation) API_INSTANCE_NOT_FOUND else API_WRONG_THREAD;
    const lease = engine_thread.beginEvalForGeneration(id, decoded.generation);
    if (!lease.allowed) {
        if (lease.failure == .out_of_memory) return API_OUT_OF_MEMORY;
        return if (instance_registry.generationOf(id) != decoded.generation or instance_registry.isTeardownPending(id) or !api_value.hasOwner(id)) API_INSTANCE_NOT_FOUND else API_WRONG_THREAD;
    }
    defer engine.finishEvalEntry(id, lease);
    if (@import("runtime/instance_map.zig").getInstance(id)) |inst| {
        if (inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
        if (inst.loop.lastError() != null) return API_LOOP_FAILED;
    } else return API_INSTANCE_NOT_FOUND;
    return switch (@import("runtime/promise.zig").setErrorObserver(id, observer, user_data)) {
        .applied => API_OK,
        .out_of_memory => API_OUT_OF_MEMORY,
        .unsupported => API_UNSUPPORTED,
    };
}
