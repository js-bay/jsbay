//! C API export layer for foreign consumers (Swift, JNI, NAPI).
//!
//! The public typed C ABI uses length-delimited UTF-8 and owned Value handles.

const std = @import("std");
pub const builtin = @import("builtin");
pub const engine = @import("engine.zig");
pub const types = @import("types.zig");
pub const value_mod = @import("value/root.zig");
pub const backend = @import("backend.zig");
const cache_mod = @import("script/cache.zig");
pub const runtime_control = @import("runtime/runtime_control.zig");
pub const engine_thread = @import("runtime/owner_admission.zig");
const inspector_mod = @import("inspector/root.zig");
pub const api_value = @import("abi/api_value.zig");
pub const typed_eval = @import("script/typed_eval.zig");
pub const api_backend = @import("abi/api_backend.zig");
pub const api_bind = @import("abi/api_bind.zig");
pub const typed_bytecode = @import("script/typed_bytecode.zig");
pub const native_sync = @import("js_event_loop").native_sync;
pub const host_wake = @import("js_event_loop").host_wake;
pub const submission = @import("runtime/submission.zig");
pub const instance_registry = @import("runtime/instance_map.zig");
pub const api_async = @import("abi/api_async.zig");
const value_buffers = @import("value/buffers.zig");
pub const interrupt_control = @import("abi/interrupt_control.zig");
pub const generation_scope = @import("abi/generation_scope.zig");
pub const engine_handle = @import("abi/engine_handle.zig");
pub const property_keys = @import("abi/property_keys.zig");
pub const local_scope = @import("abi/local_scope.zig");
pub const fused_calls = @import("abi/fused_calls.zig");

pub const ActiveEngine = backend.ActiveEngine;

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

fn destroySignalsActive(instance_id: i32) bool {
    var frame = destroy_signal_top;
    while (frame) |current| : (frame = current.previous) {
        if (current.instance_id == instance_id) return true;
    }
    return false;
}

fn setDestroyAdmissionHookForTesting(hook: ?*const fn (i32, ?*anyopaque) void, context: ?*anyopaque) void {
    if (!builtin.is_test) return;
    destroy_admission_hook_context_for_testing = context;
    destroy_admission_hook_for_testing = hook;
}

fn notifyDestroyAdmissionHookForTesting(instance_id: i32) void {
    if (!builtin.is_test) return;
    if (destroy_admission_hook_for_testing) |hook| hook(instance_id, destroy_admission_hook_context_for_testing);
}

fn setDestroyStageHookForTesting(hook: ?*const fn (i32, DestroyStageForTesting, ?*anyopaque) void, context: ?*anyopaque) void {
    if (!builtin.is_test) return;
    destroy_stage_hook_context_for_testing = context;
    destroy_stage_hook_for_testing = hook;
}

fn notifyDestroyStageHookForTesting(instance_id: i32, stage: DestroyStageForTesting) void {
    if (!builtin.is_test) return;
    if (destroy_stage_hook_for_testing) |hook| hook(instance_id, stage, destroy_stage_hook_context_for_testing);
}

// ---- Library identity (compile-time -Dbackend; no instance) ----

pub const BackendC = backend.BackendC;
pub const CapabilityFlags = backend.CapabilityFlags;

pub const EngineCapabilitiesC = extern struct {
    struct_size: u32,
    flags: u32 = 0,
};

/// Which `-Dbackend` was compiled into this linked library.
pub export fn jsbay_library_backend() c_int {
    return @backingInt(backend.libraryBackendC());
}

/// Fill capability bits for this linked build. No instance required.
pub export fn jsbay_library_capabilities(out_caps: ?*EngineCapabilitiesC) c_int {
    const out = out_caps orelse return API_INVALID_ARGUMENT;
    const caller_size = out.struct_size;
    if (caller_size < 4) return API_INVALID_ARGUMENT;
    var filled = EngineCapabilitiesC{
        .struct_size = caller_size,
        .flags = backend.libraryCapabilityFlags(),
    };
    const copy_len = @min(caller_size, @sizeOf(EngineCapabilitiesC));
    const src: [*]const u8 = @ptrCast(&filled);
    const dst: [*]u8 = @ptrCast(out);
    @memset(dst[0..caller_size], 0);
    @memcpy(dst[0..copy_len], src[0..copy_len]);
    out.struct_size = caller_size;
    return API_OK;
}

/// Fill capabilities for the selected instance. Any thread; refuses missing or tearing-down instances.
pub export fn jsbay_engine_capabilities(engine_raw: u64, out_caps: ?*EngineCapabilitiesC) c_int {
    const out = out_caps orelse return API_INVALID_ARGUMENT;
    const caller_size = out.struct_size;
    if (caller_size < @sizeOf(u32)) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const lease = instance_registry.beginControlPlane(decoded.id) orelse return API_INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    const tag = lease.inst.backendTag();
    const filled = EngineCapabilitiesC{
        .struct_size = caller_size,
        .flags = backend.capabilityFlagsForInstance(tag, lease.inst.execution_policy == .cooperative),
    };
    const copy_len = @min(caller_size, @sizeOf(EngineCapabilitiesC));
    const src: [*]const u8 = @ptrCast(&filled);
    const dst: [*]u8 = @ptrCast(out);
    @memset(dst[0..caller_size], 0);
    @memcpy(dst[0..copy_len], src[0..copy_len]);
    out.struct_size = caller_size;
    return API_OK;
}

pub const EngineOptionsC = extern struct {
    struct_size: u32,
    log_handler: ?types.LogHandler = null,
    log_user_data: ?*anyopaque = null,
    limits: ?*const ResourceLimitsC = null,
    /// Create-time heap cap in bytes (Hermes MaxHeapSize). Ignored by other backends when zero.
    max_heap_size: u64 = 0,
    execution_policy: c_int = 0,
};

pub const abi_allocator: std.mem.Allocator = std.heap.c_allocator;

pub fn ensureValueRegistry() void {
    _ = api_value.ensureInitialized(abi_allocator);
    _ = property_keys.ensureInitialized(abi_allocator);
    api_bind.ensureInitialized(abi_allocator);
}

pub export fn jsbay_engine_create(
    options_arg: ?*const EngineOptionsC,
    out_engine_arg: ?*u64,
) c_int {
    const out_engine = out_engine_arg orelse return API_INVALID_ARGUMENT;
    out_engine.* = engine_handle.INVALID;

    var log_handler: ?types.LogHandler = null;
    var log_user_data: ?*anyopaque = null;
    var limits_arg: ?*const ResourceLimitsC = null;
    var max_heap_size: usize = 0;
    var exec_policy: types.ExecutionPolicy = .interruptible;
    if (options_arg) |options| {
        if (options.struct_size != @sizeOf(EngineOptionsC)) return API_INVALID_ARGUMENT;
        log_handler = options.log_handler;
        log_user_data = options.log_user_data;
        limits_arg = options.limits;
        max_heap_size = std.math.cast(usize, options.max_heap_size) orelse return API_INVALID_ARGUMENT;
        exec_policy = switch (options.execution_policy) {
            0 => .interruptible,
            1 => .cooperative,
            else => return API_INVALID_ARGUMENT,
        };
    }
    const limits = limitsFromC(limits_arg) orelse return API_INVALID_ARGUMENT;
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const id = engine_handle.allocateInstanceId() orelse return API_OUT_OF_MEMORY;
    var config = cApiEngineConfig(log_handler, log_user_data, limits);
    config.max_heap_size = max_heap_size;
    config.execution_policy = exec_policy;

    ensureValueRegistry();
    const created_gen = engine.createWithInitialization(id, config, api_value.Publication) catch |err| {
        return switch (err) {
            error.OutOfMemory, error.ResourceInitFailed, error.ExecutionCpuInitFailed => API_OUT_OF_MEMORY,
            error.InstanceAlreadyExists, error.RuntimeInitFailed, error.InstanceInsertFailed, error.TeardownWorkerStartFailed => API_INVALID_ARGUMENT,
            error.ContextInitFailed => API_INVALID_ARGUMENT,
        };
    };
    const handle = engine_handle.encode(id, created_gen);
    out_engine.* = handle;
    if (log_handler) |lh| lh(handle, .info, "jsbay create ok", log_user_data);
    return API_OK;
}

pub const ShutdownStatusC = extern struct {
    phase: c_int,
    remaining_ms: u64,
};

const sync_start_observer = if (builtin.is_test) struct {
    const Observer = *const fn (?*anyopaque) void;

    var before_register: ?Observer = null;
    var after_register: ?Observer = null;
    var context: ?*anyopaque = null;

    fn set(before: ?Observer, after: ?Observer, observer_context: ?*anyopaque) void {
        before_register = before;
        after_register = after;
        context = observer_context;
    }

    fn notifyBeforeRegister() void {
        if (before_register) |observer| observer(context);
    }

    fn notifyAfterRegister() void {
        if (after_register) |observer| observer(context);
    }
} else struct {
    fn notifyBeforeRegister() void {}
    fn notifyAfterRegister() void {}
};

/// Test-only C-string helpers support Zig regression suites. Production imports receive an empty namespace and only expose the typed execution API.
pub const test_only = if (builtin.is_test) struct {
    pub const advance = testAdvance;
    pub const setWakeHandler = testSetWakeHandler;
    pub const evalCStringUtf8 = testEvalCStringUtf8;
    pub const evalCString = testEvalCString;
    pub const evalCStringBytes = testEvalCStringBytes;
    pub const evalCStringFile = testEvalCStringFile;
    pub const evalCStringCached = testEvalCStringCached;
    pub const freeCString = testFreeCString;
    pub const threadEvalCString = testThreadEvalCString;
    pub const dispatchCString = testDispatchCString;
    pub const failNextKeyAllocation = api_backend.failNextKeyAllocationForTesting;
    pub const setSyncStartObservers = sync_start_observer.set;
    pub const setDestroyAdmissionHook = setDestroyAdmissionHookForTesting;
    pub const DestroyStage = DestroyStageForTesting;
    pub const setDestroyStageHook = setDestroyStageHookForTesting;
} else struct {};

// QuickJS measures this budget against the native stack pointer, so it must stay below common host thread stack sizes.
const C_API_ENGINE_MAX_STACK_SIZE: usize = 1 * 1024 * 1024;

pub const resource_limits = @import("runtime/resource_limits.zig");

pub const ResourceLimitsC = extern struct {
    struct_size: u32,
    max_timers: usize,
    max_tsfn_handles: usize,
    max_pending_calls: usize,
    max_pending_bytes: usize,
    max_pending_tasks: usize,
};

pub const ResourceUsageC = extern struct {
    struct_size: u32,
    timers: usize,
    tsfn_handles: usize,
    pending_calls: usize,
    native_tasks: usize,
    script_tasks: usize,
    pending_bytes: usize,
    max_timers: usize,
    max_tsfn_handles: usize,
    max_pending_calls: usize,
    max_pending_bytes: usize,
    max_pending_tasks: usize,
};

pub const ResourceGlobalUsageC = extern struct {
    struct_size: u32,
    timers: usize,
    tsfn_handles: usize,
    pending_calls: usize,
    native_tasks: usize,
    script_tasks: usize,
    pending_bytes: usize,
    max_timers: usize,
    max_tsfn_handles: usize,
    max_pending_calls: usize,
    max_native_tasks: usize,
    max_script_tasks: usize,
    max_pending_bytes: usize,
    fg_headroom_timers: usize = 0,
    fg_headroom_tsfn_handles: usize = 0,
    fg_headroom_pending_calls: usize = 0,
    fg_headroom_native_tasks: usize = 0,
    fg_headroom_script_tasks: usize = 0,
    fg_headroom_pending_bytes: usize = 0,
    bg_effective_max_timers: usize = 0,
    bg_effective_max_tsfn_handles: usize = 0,
    bg_effective_max_pending_calls: usize = 0,
    bg_effective_max_native_tasks: usize = 0,
    bg_effective_max_script_tasks: usize = 0,
    bg_effective_max_pending_bytes: usize = 0,
};

/// Legacy C layout ended at max_pending_bytes (before FG headroom fields).
pub const resource_global_usage_legacy_size = @offsetOf(ResourceGlobalUsageC, "fg_headroom_timers");

pub const AdmissionClassC = enum(c_int) {
    foreground = 0,
    background = 1,
    _,
};

pub const InstanceSnapshotC = extern struct {
    struct_size: u32,
    engine: u64,
    owner_thread_id: u64,
    loop_mode: u8,
    flags: u8,
    admission_class: AdmissionClassC,
    timers_reserved: usize,
    timers_registered: usize,
    script_tasks_queued: usize,
    native_tasks_queued: usize,
    pending_bytes: usize,
    max_timers: usize,
    max_pending_tasks: usize,
    max_pending_bytes: usize,
};

pub fn limitsFromC(limits: ?*const ResourceLimitsC) ?resource_limits.Limits {
    const l = limits orelse return resource_limits.Limits{};
    if (l.struct_size < @sizeOf(ResourceLimitsC)) return null;
    return .{
        .max_timers = l.max_timers,
        .max_tsfn_handles = l.max_tsfn_handles,
        .max_pending_calls = l.max_pending_calls,
        .max_pending_bytes = l.max_pending_bytes,
        .max_pending_tasks = l.max_pending_tasks,
    };
}

fn cApiEngineConfig(
    log_handler: ?types.LogHandler,
    log_user_data: ?*anyopaque,
    limits: resource_limits.Limits,
) types.EngineConfig {
    return .{
        .log_handler = log_handler,
        .log_user_data = log_user_data,
        .max_stack_size = C_API_ENGINE_MAX_STACK_SIZE,
        .resource_limits = limits,
    };
}

// ---- Lifecycle ----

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

    // Clear context-bound state before replacing the context.
    @import("runtime/timers.zig").cancelAll(inst);
    api_bind.dropInstance(id);
    @import("abi/property_keys.zig").dropInstance(id);
    api_value.resetShardForInstance(inst) catch |err| return switch (err) {
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.Failed => API_INVALID_ARGUMENT,
    };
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
    if (inst.timers.entries.count() != 0) @import("runtime/timers.zig").cancelAll(inst);
    api_value.resetShardForInstance(inst) catch |err| return switch (err) {
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.Failed => API_INVALID_ARGUMENT,
    };
    const c = backend.ActiveEngineModule.c_api;
    if (c.jsbay_qjs_reset_globals(ctx, inst.global_snapshot_atoms, inst.global_snapshot_len) != 0) return API_OUT_OF_MEMORY;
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

const LocalScopeAnchorProbe = struct {
    engine: u64,
    internal_id: i32,
    called: bool = false,
    type_status: c_int = -1,
    nested_status: c_int = -1,
    nested_called: bool = false,
    kind: c_int = -1,
    anchor_before: usize = 0,
    anchor_after: usize = 0,

    fn callback(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *LocalScopeAnchorProbe = @ptrCast(@alignCast(user_data.?));
        self.called = true;
        self.nested_status = jsbay_engine_with_local_scope(self.engine, nestedCallback, self);
        if (comptime backend.active_traits.uses_quickjs_c_api) {
            self.anchor_before = backend.ActiveEngineModule.debugStackAnchorSp(engine.getContext(self.internal_id) orelse null);
        }
        self.type_status = jsbay_local_type(scope, value_mod.HyperValue.undefinedValue().raw, &self.kind);
        if (comptime backend.active_traits.uses_quickjs_c_api) {
            self.anchor_after = backend.ActiveEngineModule.debugStackAnchorSp(engine.getContext(self.internal_id) orelse null);
        }
        return API_OK;
    }

    fn nestedCallback(_: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *LocalScopeAnchorProbe = @ptrCast(@alignCast(user_data.?));
        self.nested_called = true;
        return API_OK;
    }
};

test "c_api: local scope batches local calls without moving the stack anchor" {
    var eng: u64 = 0;
    try std.testing.expectEqual(API_OK, jsbay_engine_create(null, &eng));
    defer _ = jsbay_engine_destroy(eng);
    const decoded = engine_handle.decode(eng).?;

    var probe = LocalScopeAnchorProbe{ .engine = eng, .internal_id = decoded.id };
    try std.testing.expectEqual(API_OK, jsbay_engine_with_local_scope(eng, LocalScopeAnchorProbe.callback, &probe));
    try std.testing.expect(probe.called);
    try std.testing.expectEqual(API_OK, probe.nested_status);
    try std.testing.expect(probe.nested_called);
    try std.testing.expectEqual(API_OK, probe.type_status);
    try std.testing.expectEqual(@as(c_int, 0), probe.kind);
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        try std.testing.expect(probe.anchor_before != 0);
        try std.testing.expectEqual(probe.anchor_before, probe.anchor_after);
    }
}

test "c_api: engine creation keeps recursion below native stack limits" {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    var eng: u64 = 0;
    try std.testing.expectEqual(API_OK, jsbay_engine_create(null, &eng));
    defer _ = jsbay_engine_destroy(eng);
    const id = engine_handle.decode(eng).?.id;

    var stack_error: ?[*:0]const u8 = null;
    const recursive_result = testEvalCString(
        id,
        "(function recurse(){ return recurse(); })()",
        "<c-api-stack>",
        &stack_error,
    );
    defer if (recursive_result) |result| testFreeCString(result);
    defer if (stack_error) |message| testFreeCString(message);
    try std.testing.expect(recursive_result == null);
    const message = stack_error orelse return error.ExpectedStackOverflow;
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(message), "stack") != null);

    var recovery_error: ?[*:0]const u8 = null;
    const recovery_result = testEvalCString(id, "40+2", "<c-api-recovery>", &recovery_error);
    defer if (recovery_result) |result| testFreeCString(result);
    defer if (recovery_error) |error_message| testFreeCString(error_message);
    try std.testing.expect(recovery_error == null);
    const result = recovery_result orelse return error.ExpectedRecoveryResult;
    try std.testing.expectEqualStrings("42", std.mem.span(result));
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

pub const LoopTask = *const fn (?*anyopaque) callconv(.c) void;
pub const LoopSchedule = *const fn (?*anyopaque, u64, LoopTask, ?*anyopaque) callconv(.c) bool;
pub const LoopCancel = *const fn (?*anyopaque) callconv(.c) void;

const c_api_loop = @import("c_api_loop.zig");
pub const jsbay_engine_request_interrupt = c_api_loop.jsbay_engine_request_interrupt;
pub const MemoryUsageC = c_api_loop.MemoryUsageC;
pub const engine_events = c_api_loop.engine_events;
pub const testSetWakeHandler = c_api_loop.testSetWakeHandler;
pub const jsbay_engine_attach_loop = c_api_loop.jsbay_engine_attach_loop;
pub const jsbay_engine_detach_loop = c_api_loop.jsbay_engine_detach_loop;
pub const jsbay_engine_loop_status = c_api_loop.jsbay_engine_loop_status;
pub const jsbay_engine_run_loop = c_api_loop.jsbay_engine_run_loop;
pub const jsbay_engine_stop_loop = c_api_loop.jsbay_engine_stop_loop;
pub const jsbay_engine_suspend = c_api_loop.jsbay_engine_suspend;
pub const jsbay_engine_resume = c_api_loop.jsbay_engine_resume;
pub const jsbay_engine_is_suspended = c_api_loop.jsbay_engine_is_suspended;
pub const jsbay_engine_cancel = c_api_loop.jsbay_engine_cancel;
pub const jsbay_engine_clear_interrupt = c_api_loop.jsbay_engine_clear_interrupt;
pub const jsbay_engine_set_execution_time_limit = c_api_loop.jsbay_engine_set_execution_time_limit;
pub const jsbay_engine_set_execution_budget = c_api_loop.jsbay_engine_set_execution_budget;
pub const jsbay_engine_begin_shutdown = c_api_loop.jsbay_engine_begin_shutdown;
pub const jsbay_engine_shutdown_status = c_api_loop.jsbay_engine_shutdown_status;
pub const jsbay_engine_post_script = c_api_loop.jsbay_engine_post_script;
pub const jsbay_engine_post_fence = c_api_loop.jsbay_engine_post_fence;
pub const jsbay_engine_set_memory_limit = c_api_loop.jsbay_engine_set_memory_limit;
pub const jsbay_engine_set_resource_limits = c_api_loop.jsbay_engine_set_resource_limits;
pub const jsbay_engine_get_resource_usage = c_api_loop.jsbay_engine_get_resource_usage;
pub const jsbay_resource_global_usage = c_api_loop.jsbay_resource_global_usage;
pub const jsbay_engine_set_admission_class = c_api_loop.jsbay_engine_set_admission_class;
pub const jsbay_engine_get_admission_class = c_api_loop.jsbay_engine_get_admission_class;
pub const jsbay_engine_list = c_api_loop.jsbay_engine_list;
pub const jsbay_engine_snapshot = c_api_loop.jsbay_engine_snapshot;
pub const jsbay_engine_is_destroyed = c_api_loop.jsbay_engine_is_destroyed;
pub const jsbay_engine_get_memory_usage = c_api_loop.jsbay_engine_get_memory_usage;
pub const jsbay_engine_run_gc = c_api_loop.jsbay_engine_run_gc;
pub const jsbay_engine_post_gc = c_api_loop.jsbay_engine_post_gc;
pub const jsbay_engine_set_event_handler = c_api_loop.jsbay_engine_set_event_handler;
pub const jsbay_engine_set_error_observer = c_api_loop.jsbay_engine_set_error_observer;
comptime {
    _ = c_api_loop;
}

pub fn maybeFireInterrupted(id: i32) void {
    if (runtime_control.isInterruptRequested(id)) {
        engine_events.fireInterrupted(id, 0, "interrupt requested");
        return;
    }
    if (runtime_control.remainingEffectiveExecutionLimitMillis(id)) |remaining| {
        if (remaining == 0) engine_events.fireInterrupted(id, 0, "execution time limit");
    }
}

pub fn maybeFireMemoryLimit(id: i32, status: c_int) void {
    const usage = runtime_control.getMemoryUsage(id) orelse return;
    if (usage.malloc_limit == 0) return;
    engine_events.fireMemoryLimit(id, usage.malloc_limit, @intCast(status));
}

// ---- Evaluation ----

/// Copy an `EvalResult` into the malloc'd C-string contract used by `testEvalCString`. The caller frees both strings with `testFreeCString`.
fn publishEvalResult(result: types.EvalResult, out_error: ?*?[*:0]const u8) ?[*:0]const u8 {
    if (out_error) |ep| ep.* = null;
    if (result.err) |err_slice| {
        if (out_error) |ep| {
            ep.* = sliceToCString(err_slice);
        }
        if (result.err_is_heap) {
            std.heap.c_allocator.free(@constCast(err_slice));
        }
        return null;
    }

    if (result.result) |res_slice| {
        const cstr = sliceToCString(res_slice);
        std.heap.c_allocator.free(@constCast(res_slice));
        return cstr;
    }

    return null;
}

fn publishCachedEvalResult(result: cache_mod.CachedEvalResult, out_error: ?*?[*:0]const u8) ?[*:0]const u8 {
    return publishEvalResult(.{ .result = result.result, .err = result.err, .err_is_heap = result.err_is_heap }, out_error);
}

fn scriptBytes(script: [*]const u8, script_len: usize) []const u8 {
    if (script_len == 0) return "";
    return script[0..script_len];
}

pub const Utf8 = @import("abi/string_types.zig").Utf8;
pub const Utf16 = @import("abi/string_types.zig").Utf16;
pub const Utf16Buffer = @import("abi/string_types.zig").Utf16Buffer;
pub const Bytes = @import("abi/string_types.zig").Bytes;

pub const EvalOptions = extern struct {
    struct_size: u32,
    cache_dir: Utf8,
    cache_version: Utf8,
    out_cache_hit: ?*bool,
};

pub fn checkedUtf8(value: Utf8) ?[]const u8 {
    if (value.data) |data| return data[0..value.len];
    return if (value.len == 0) "" else null;
}

fn invalidEvalArguments(out_error: ?*?[*:0]const u8, message: []const u8) ?[*:0]const u8 {
    if (out_error) |slot| slot.* = sliceToCString(message);
    return null;
}

/// The canonical C evaluation entry point. `options` is optional; when it enables caching, cache directory and cache version must be supplied together.
fn testEvalCStringUtf8(
    instance_id: c_int,
    source_arg: Utf8,
    filename_arg: Utf8,
    options: ?*const EvalOptions,
    out_error: ?*?[*:0]const u8,
) ?[*:0]const u8 {
    if (out_error) |slot| slot.* = null;
    const source = checkedUtf8(source_arg) orelse return invalidEvalArguments(out_error, "source.data is null with non-zero length");
    const filename = checkedUtf8(filename_arg) orelse return invalidEvalArguments(out_error, "filename.data is null with non-zero length");

    if (options) |opts| {
        if (opts.out_cache_hit) |hit| hit.* = false;
        if (opts.struct_size < @sizeOf(EvalOptions)) return invalidEvalArguments(out_error, "eval options struct_size is too small");
        const cache_dir = checkedUtf8(opts.cache_dir) orelse return invalidEvalArguments(out_error, "cache_dir.data is null with non-zero length");
        const cache_version = checkedUtf8(opts.cache_version) orelse return invalidEvalArguments(out_error, "cache_version.data is null with non-zero length");
        const cache_enabled = cache_dir.len != 0 or cache_version.len != 0;
        if (cache_enabled and (cache_dir.len == 0 or cache_version.len == 0)) return invalidEvalArguments(out_error, "cache_dir and cache_version must both be non-empty");
        if (cache_enabled) {
            const result = cache_mod.evalCached(@intCast(instance_id), source, filename, cache_dir, cache_version);
            if (opts.out_cache_hit) |hit| hit.* = result.cache_hit;
            return publishCachedEvalResult(result, out_error);
        }
    }
    return publishEvalResult(engine.evalScript(@intCast(instance_id), source, filename), out_error);
}

/// Evaluate a script and return the result as a null-terminated C string. On success: returns the result string (caller must free with `testFreeCString`). On error: returns null and writes the error message to `out_error` (also must be freed). If both result and error are null, the script returned undefined/void.
fn testEvalCString(
    instance_id: c_int,
    script: [*:0]const u8,
    filename: [*:0]const u8,
    out_error: ?*?[*:0]const u8,
) callconv(.c) ?[*:0]const u8 {
    return testEvalCStringUtf8(instance_id, .{ .data = script, .len = std.mem.len(script) }, .{ .data = filename, .len = std.mem.len(filename) }, null, out_error);
}

/// Evaluate a pointer+length script buffer. `script` need not be NUL-terminated; only `script_len` bytes are the program. `filename` is a display name. Result contract matches `testEvalCString` (free with `testFreeCString`).
fn testEvalCStringBytes(
    instance_id: c_int,
    script: [*]const u8,
    script_len: usize,
    filename: [*:0]const u8,
    out_error: ?*?[*:0]const u8,
) ?[*:0]const u8 {
    return testEvalCStringUtf8(instance_id, .{ .data = script, .len = script_len }, .{ .data = filename, .len = std.mem.len(filename) }, null, out_error);
}

/// Evaluate the script stored at a filesystem path via `engine.evalFile`. Result contract matches `testEvalCString` (free with `testFreeCString`).
fn testEvalCStringFile(
    instance_id: c_int,
    path: [*:0]const u8,
    out_error: ?*?[*:0]const u8,
) ?[*:0]const u8 {
    const result = engine.evalFile(@intCast(instance_id), std.mem.span(path));
    return publishEvalResult(result, out_error);
}

/// Evaluate `script` (a named engine-level script such as an asset bundle) via the engine-side bytecode cache at `cache_dir`.
///
/// Compiles once, persists `<version>-<sha256(script)>.bc` under `cache_dir`, and replays the bytes on later calls — skipping re-parse. Deterministic (named) scripts only: content-addressed, so anything with per-call-variant content would never hit and only bloat the dir.
///
/// On any cache/compile failure it degrades to a plain eval, so enabling this can never break cold start. `out_cache_hit` reports whether the cached variant ran (for telemetry); `out_error` carries the eval error message, same contract as `testEvalCString`.
fn testEvalCStringCached(
    instance_id: c_int,
    script: [*]const u8,
    script_len: usize,
    filename: [*:0]const u8,
    cache_dir: [*]const u8,
    cache_dir_len: usize,
    version: [*]const u8,
    version_len: usize,
    out_error: ?*?[*:0]const u8,
    out_cache_hit: ?*bool,
) callconv(.c) ?[*:0]const u8 {
    var options = EvalOptions{ .struct_size = @sizeOf(EvalOptions), .cache_dir = .{ .data = cache_dir, .len = cache_dir_len }, .cache_version = .{ .data = version, .len = version_len }, .out_cache_hit = out_cache_hit };
    return testEvalCStringUtf8(instance_id, .{ .data = script, .len = script_len }, .{ .data = filename, .len = std.mem.len(filename) }, &options, out_error);
}

// ---- Memory ----

/// Free a string returned by `testEvalCString`, `testEvalCStringBytes`, or `testEvalCStringFile`.
fn testFreeCString(s: ?[*:0]const u8) callconv(.c) void {
    if (s) |ptr| {
        // Recover the full sentinel-terminated slice from the pointer
        const slice = std.mem.span(ptr);
        // Free the allocation (len + 1 for sentinel)
        std.heap.c_allocator.free(@constCast(slice[0 .. slice.len + 1]));
    }
}

fn testAdvance(instance_id: c_int, now_ms: i64) i64 {
    const id: i32 = @intCast(instance_id);
    if (!api_value.isOwner(id)) return -1;
    return engine.testing.advance(id, now_ms);
}

pub const abi_status = @import("abi/status.zig");
pub const API_OK: c_int = abi_status.API_OK;
pub const API_EXCEPTION: c_int = abi_status.API_EXCEPTION;
pub const API_INVALID_ARGUMENT: c_int = abi_status.API_INVALID_ARGUMENT;
pub const API_WRONG_THREAD: c_int = abi_status.API_WRONG_THREAD;
pub const API_INSTANCE_NOT_FOUND: c_int = abi_status.API_INSTANCE_NOT_FOUND;
pub const API_STALE_VALUE: c_int = abi_status.API_STALE_VALUE;
pub const API_OUT_OF_MEMORY: c_int = abi_status.API_OUT_OF_MEMORY;
pub const API_UNSUPPORTED: c_int = abi_status.API_UNSUPPORTED;
pub const API_LOOP_FAILED: c_int = abi_status.API_LOOP_FAILED;

pub const value_operation = @import("abi/value_operation.zig").Operations(Bytes, .{
    .API_OK = API_OK,
    .API_EXCEPTION = API_EXCEPTION,
    .API_INVALID_ARGUMENT = API_INVALID_ARGUMENT,
    .API_WRONG_THREAD = API_WRONG_THREAD,
    .API_INSTANCE_NOT_FOUND = API_INSTANCE_NOT_FOUND,
    .API_STALE_VALUE = API_STALE_VALUE,
    .API_OUT_OF_MEMORY = API_OUT_OF_MEMORY,
    .API_UNSUPPORTED = API_UNSUPPORTED,
    .API_LOOP_FAILED = API_LOOP_FAILED,
});

const ApiOp = value_operation.ApiOp;

const ApiOpResult = value_operation.ApiOpResult;

const beginApiOpMode = value_operation.beginApiOpMode;

pub const beginApiOp = value_operation.beginApiOp;
pub const beginApiOpForGeneration = value_operation.beginApiOpForGeneration;

pub const beginCleanupApiOp = value_operation.beginCleanupApiOp;
pub const beginCleanupApiOpForGeneration = value_operation.beginCleanupApiOpForGeneration;
pub const beginReleaseApiOp = value_operation.beginReleaseApiOp;
pub const beginReleaseApiOpForGeneration = value_operation.beginReleaseApiOpForGeneration;
const beginGenerationScopeOp = value_operation.beginGenerationScopeOp;

const apiContext = value_operation.apiContext;

/// Resolve a public handle while keeping the runtime admitted for the whole operation.  A handle lookup alone is not sufficient: a callback may ask to destroy its engine and otherwise leave the remainder of this API call with a freed context.
const ValueOp = value_operation.ValueOp;

const beginValueOp = value_operation.beginValueOp;

const PinnedValue = value_operation.PinnedValue;

const pinValue = value_operation.pinValue;

const duplicateForConsume = value_operation.duplicateForConsume;

pub const apiStore = value_operation.apiStore;

const apiStoreOp = value_operation.apiStoreOp;

const apiStoreScalarOp = value_operation.apiStoreScalarOp;

pub const drainApiJobs = value_operation.drainApiJobs;

pub const discardBackendResult = value_operation.discardBackendResult;

const discardBytesResult = value_operation.discardBytesResult;

pub const discardTypedBytecodeResult = value_operation.discardTypedBytecodeResult;

const c_api_value = @import("c_api_value.zig");
pub const BytesDeallocatorFn = c_api_value.BytesDeallocatorFn;
pub const jsbay_value_retain = c_api_value.jsbay_value_retain;
pub const jsbay_value_release = c_api_value.jsbay_value_release;
pub const jsbay_engine_with_access = c_api_value.jsbay_engine_with_access;
pub const jsbay_engine_evaluate = c_api_value.jsbay_engine_evaluate;
pub const jsbay_free_utf16 = c_api_value.jsbay_free_utf16;
pub const jsbay_free_bytes = c_api_value.jsbay_free_bytes;
pub const noEmbeddedNul = c_api_value.noEmbeddedNul;
pub const valueNewJsonInternal = c_api_value.valueNewJsonInternal;
pub const valueNewErrorInternal = c_api_value.valueNewErrorInternal;
comptime {
    _ = c_api_value;
}

test "c_api: local_set key allocation failure clears outputs cleanly" {
    var eng: u64 = 0;
    try std.testing.expectEqual(API_OK, jsbay_engine_create(null, &eng));
    defer _ = jsbay_engine_destroy(eng);
    const Ctx = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var object: u64 = 0;
            var exception: u64 = 99;
            std.testing.expectEqual(API_OK, jsbay_local_new_object(scope, &object)) catch |e| {
                self.err = e;
                return API_OK;
            };
            test_only.failNextKeyAllocation();
            const val = value_mod.HyperValue.fromInt32(1).raw;
            std.testing.expectEqual(API_OUT_OF_MEMORY, jsbay_local_set(scope, object, .{ .data = "x", .len = 1 }, val, &exception)) catch |e| {
                self.err = e;
                return API_OK;
            };
            std.testing.expectEqual(@as(u64, 0), exception) catch |e| {
                self.err = e;
                return API_OK;
            };
            return API_OK;
        }
    };
    var ctx = Ctx{};
    try std.testing.expectEqual(API_OK, jsbay_engine_with_turn(eng, Ctx.run, &ctx));
    if (ctx.err) |e| return e;
}

fn noopLoopSchedule(_: ?*anyopaque, _: u64, _: LoopTask, _: ?*anyopaque) callconv(.c) bool {
    return false;
}

fn noopLoopCancel(_: ?*anyopaque) callconv(.c) void {}

fn bindOomCallback(_: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    return API_OK;
}

var bind_oom_finalize_count = std.atomic.Value(u32).init(0);

fn bindOomFinalize(_: ?*anyopaque) callconv(.c) void {
    _ = bind_oom_finalize_count.fetchAdd(1, .seq_cst);
}

test "c_api: bind_local OOM clears the pending QuickJS exception" {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return;
    var eng: u64 = 0;
    const m = backend.ActiveEngineModule;
    bind_oom_finalize_count.store(0, .seq_cst);
    try std.testing.expectEqual(API_OK, jsbay_engine_create(null, &eng));
    defer _ = jsbay_engine_destroy(eng);
    const id = engine_handle.decode(eng).?.id;
    try std.testing.expectEqual(API_OK, jsbay_engine_set_memory_limit(eng, 1));
    defer _ = jsbay_engine_set_memory_limit(eng, 0);
    var held: [128]u64 = @splat(0);
    var count: usize = 0;
    while (count < held.len) : (count += 1) {
        var out: u64 = 99;
        var exception: u64 = 98;
        var name: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&name, "bind_oom_{d}", .{count});
        const status = jsbay_engine_bind_local(eng, .{ .data = text.ptr, .len = text.len }, &bindOomCallback, null, &bindOomFinalize, &out, &exception);
        if (status == API_OK) {
            held[count] = out;
            continue;
        }
        try std.testing.expectEqual(API_OUT_OF_MEMORY, status);
        try std.testing.expect(out == 0 and exception == 0);
        try std.testing.expectEqual(@as(u32, 0), bind_oom_finalize_count.load(.seq_cst));
        const ctx = engine.getContext(id) orelse return error.NoContext;
        if (@TypeOf(m.qjs.JS_HasException(ctx)) == bool) {
            try std.testing.expect(!m.qjs.JS_HasException(ctx));
        } else {
            try std.testing.expect(m.qjs.JS_HasException(ctx) == 0);
        }
        for (held[0..count]) |value| try std.testing.expectEqual(API_OK, jsbay_value_release(value));
        try std.testing.expectEqual(API_OK, jsbay_engine_set_memory_limit(eng, 0));
        var recovered: u64 = 0;
        exception = 0;
        try std.testing.expectEqual(API_OK, jsbay_engine_evaluate(eng, .{ .data = "6*7", .len = 3 }, .{ .data = "bind.js", .len = 7 }, null, &recovered, &exception));
        try std.testing.expect(recovered != 0 and exception == 0);
        var number: f64 = 0;
        const ReadRecovered = struct {
            handle: u64,
            out: *f64,
            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const s: *@This() = @ptrCast(@alignCast(raw.?));
                var lv: u64 = 0;
                const imp_st = jsbay_local_import(scope, s.handle, &lv);
                if (imp_st != API_OK) return imp_st;
                return jsbay_local_to_number(scope, lv, s.out);
            }
        };
        var rr = ReadRecovered{ .handle = recovered, .out = &number };
        try std.testing.expectEqual(API_OK, jsbay_engine_with_turn(eng, ReadRecovered.run, &rr));
        try std.testing.expectEqual(@as(f64, 42), number);
        try std.testing.expectEqual(API_OK, jsbay_value_release(recovered));
        return;
    }
    return error.NoOom;
}

pub fn engineBindInternal(instance_id_raw: c_int, name_arg: Utf8, callback: ?api_bind.Callback, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, out_function: *u64, out_exception: *u64) c_int {
    return engineBindInternalForGeneration(instance_id_raw, null, name_arg, callback, user_data, finalize, out_function, out_exception);
}

pub fn engineBindInternalForGeneration(instance_id_raw: c_int, expected_generation: ?u64, name_arg: Utf8, callback: ?api_bind.Callback, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, out_function: *u64, out_exception: *u64) c_int {
    out_function.* = 0;
    out_exception.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !noEmbeddedNul(name)) return API_INVALID_ARGUMENT;
    const cb = callback orelse return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    var op = switch (if (expected_generation) |gen| beginApiOpForGeneration(id, gen) else beginApiOp(id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const installed = api_bind.install(op.allocator, id, op.ctx, name, cb, user_data, finalize);
    switch (installed) {
        .out_of_memory => return API_OUT_OF_MEMORY,
        .exception => |exception| {
            const stored = apiStore(id, exception, out_exception);
            return if (stored == API_OK) 1 else stored;
        },
        .installed => |ok| {
            const stored = apiStore(id, ok.function, out_function);
            if (stored == API_OK) api_bind.commit(ok.binding) else api_bind.abort(ok.binding);
            return stored;
        },
    }
}

const c_api_bind_async = @import("c_api_bind_async.zig");
pub const AsyncPayloadKindC = c_api_bind_async.AsyncPayloadKindC;
pub const SyncPayloadKindC = c_api_bind_async.SyncPayloadKindC;
pub const mapScopeError = c_api_bind_async.mapScopeError;
pub const jsbay_engine_bind_local = c_api_bind_async.jsbay_engine_bind_local;
pub const jsbay_engine_bind_local_f64 = c_api_bind_async.jsbay_engine_bind_local_f64;
pub const jsbay_engine_with_local_scope = c_api_bind_async.jsbay_engine_with_local_scope;
pub const jsbay_engine_with_turn = c_api_bind_async.jsbay_engine_with_turn;
pub const jsbay_scope_mark = c_api_bind_async.jsbay_scope_mark;
pub const jsbay_scope_rewind = c_api_bind_async.jsbay_scope_rewind;
comptime {
    _ = c_api_bind_async;
}

const c_api_local = @import("c_api_local.zig");
pub const jsbay_scope_escape = c_api_local.jsbay_scope_escape;
pub const jsbay_local_import = c_api_local.jsbay_local_import;
pub const jsbay_local_retain = c_api_local.jsbay_local_retain;
pub const jsbay_local_global = c_api_local.jsbay_local_global;
pub const jsbay_local_evaluate = c_api_local.jsbay_local_evaluate;
pub const jsbay_local_new_object = c_api_local.jsbay_local_new_object;
pub const jsbay_local_new_array = c_api_local.jsbay_local_new_array;
pub const jsbay_local_new_string = c_api_local.jsbay_local_new_string;
pub const jsbay_local_new_string_utf16 = c_api_local.jsbay_local_new_string_utf16;
pub const jsbay_local_new_error = c_api_local.jsbay_local_new_error;
pub const jsbay_local_type = c_api_local.jsbay_local_type;
pub const jsbay_local_to_bool = c_api_local.jsbay_local_to_bool;
pub const jsbay_local_to_number = c_api_local.jsbay_local_to_number;
pub const jsbay_local_to_utf8_into = c_api_local.jsbay_local_to_utf8_into;
pub const jsbay_local_to_utf16 = c_api_local.jsbay_local_to_utf16;
pub const jsbay_key_create = c_api_local.jsbay_key_create;
pub const jsbay_key_release = c_api_local.jsbay_key_release;
pub const jsbay_local_get_key = c_api_local.jsbay_local_get_key;
pub const jsbay_local_set_key = c_api_local.jsbay_local_set_key;
pub const jsbay_local_has_key = c_api_local.jsbay_local_has_key;
pub const jsbay_local_delete_key = c_api_local.jsbay_local_delete_key;
pub const jsbay_local_get = c_api_local.jsbay_local_get;
pub const jsbay_local_set = c_api_local.jsbay_local_set;
pub const jsbay_local_has = c_api_local.jsbay_local_has;
pub const jsbay_local_delete = c_api_local.jsbay_local_delete;
pub const jsbay_local_keys = c_api_local.jsbay_local_keys;
pub const jsbay_local_instance_of = c_api_local.jsbay_local_instance_of;
pub const jsbay_local_get_index = c_api_local.jsbay_local_get_index;
pub const jsbay_local_set_index = c_api_local.jsbay_local_set_index;
pub const jsbay_local_call = c_api_local.jsbay_local_call;
pub const jsbay_local_call_with_flags = c_api_local.jsbay_local_call_with_flags;
pub const jsbay_local_call_0 = c_api_local.jsbay_local_call_0;
pub const jsbay_local_call_1 = c_api_local.jsbay_local_call_1;
pub const jsbay_local_call_2 = c_api_local.jsbay_local_call_2;
pub const jsbay_local_call_3 = c_api_local.jsbay_local_call_3;
pub const jsbay_local_call_4 = c_api_local.jsbay_local_call_4;
pub const jsbay_local_construct = c_api_local.jsbay_local_construct;
pub const jsbay_local_new_json = c_api_local.jsbay_local_new_json;
pub const jsbay_local_to_json_into = c_api_local.jsbay_local_to_json_into;
pub const jsbay_local_new_array_buffer = c_api_local.jsbay_local_new_array_buffer;
pub const jsbay_local_new_array_buffer_no_copy = c_api_local.jsbay_local_new_array_buffer_no_copy;
pub const jsbay_local_copy_buffer_into = c_api_local.jsbay_local_copy_buffer_into;
pub const jsbay_local_record_call_f64 = c_api_local.jsbay_local_record_call_f64;
pub const jsbay_local_record_call_many_f64 = c_api_local.jsbay_local_record_call_many_f64;
pub const jsbay_local_call_many_f64 = c_api_local.jsbay_local_call_many_f64;
pub const jsbay_local_with_buffer_bytes = c_api_local.jsbay_local_with_buffer_bytes;
comptime {
    _ = c_api_local;
}

pub const NativeSyncStart = *const fn (u64, ?*anyopaque, u64, u64, usize, ?[*]const u64) callconv(.c) void;

pub const SyncBinding = struct {
    start: NativeSyncStart,
    user_data: ?*anyopaque,
    finalize: ?api_bind.Finalize,
    timeout_ms: u64,
};

pub fn syncBindingFinalize(data: ?*anyopaque) callconv(.c) void {
    const binding: *SyncBinding = @ptrCast(@alignCast(data orelse return));
    if (binding.finalize) |finalize| finalize(binding.user_data);
    abi_allocator.destroy(binding);
}

fn syncError(instance_id: i32, message: []const u8, out_exception: *u64) c_int {
    const status = valueNewErrorInternal(instance_id, .{ .data = message.ptr, .len = message.len }, out_exception);
    return if (status == API_OK) API_EXCEPTION else status;
}

fn syncNewStringFromPayload(instance_id: i32, payload: []const u8, out_value: *u64) c_int {
    out_value.* = 0;
    var op = switch (beginApiOp(instance_id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    // UTF-8 already validated on the completer thread for STRING / EXCEPTION paths.
    const result = api_backend.newString(op.ctx, payload);
    return switch (result) {
        .ok => |val| apiStore(instance_id, val, out_value),
        .exception => |exception| {
            ActiveEngine.freeValue(op.ctx, exception);
            return API_OUT_OF_MEMORY;
        },
        .out_of_memory => API_OUT_OF_MEMORY,
    };
}

fn syncAdoptOrCopyArrayBuffer(instance_id: i32, payload: []u8, out_value: *u64) c_int {
    out_value.* = 0;
    var op = switch (beginApiOp(instance_id)) {
        .status => |status| {
            std.heap.c_allocator.free(payload);
            return status;
        },
        .ok => |ok| ok,
    };
    defer op.deinit();

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const buffers = switch (comptime backend.active_backend) {
            .quickjs => @import("backend/quickjs/buffers.zig"),
            .quickjs_ng => @import("backend/quickjs_ng/buffers.zig"),
            .jsc, .escargot, .hermes, .jsvm, .v8 => unreachable,
        };
        const freer = struct {
            fn f(_: ?*anyopaque, bytes: [*]u8, len: usize) callconv(.c) void {
                std.heap.c_allocator.free(bytes[0..len]);
            }
        }.f;
        const val = buffers.qjsNewArrayBufferFromBytes(op.ctx, payload.ptr, payload.len, freer, null);
        if (ActiveEngine.jsIsException(val)) {
            const exc = backend.ActiveEngineModule.qjs.JS_GetException(op.ctx);
            ActiveEngine.freeValue(op.ctx, exc);
            return API_OUT_OF_MEMORY;
        }
        return apiStore(instance_id, val, out_value);
    }

    const result = api_backend.newArrayBuffer(op.ctx, payload);
    std.heap.c_allocator.free(payload);
    return switch (result) {
        .ok => |val| apiStore(instance_id, val, out_value),
        .exception => |exception| {
            ActiveEngine.freeValue(op.ctx, exception);
            return API_OUT_OF_MEMORY;
        },
        .out_of_memory => API_OUT_OF_MEMORY,
    };
}

pub fn syncTrampoline(instance_id: i32, data: ?*anyopaque, this_value: u64, argc: usize, args: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const binding: *SyncBinding = @ptrCast(@alignCast(data orelse return API_INSTANCE_NOT_FOUND));
    // This covers the host start callback and the native wait. A host may receive queued work while here, but a reentrant tick must not execute it.
    var sync_wait = @import("runtime/js_scheduler.zig").beginSyncWait(instance_id) orelse return API_INSTANCE_NOT_FOUND;
    defer sync_wait.end();
    sync_start_observer.notifyBeforeRegister();
    const started = native_sync.start(instance_id) orelse return API_OUT_OF_MEMORY;
    defer native_sync.finish(started.id, started.request);
    sync_start_observer.notifyAfterRegister();

    const started_at: u64 = @intCast(@import("platform/io.zig").monotonicMilliseconds());
    var deadline = std.math.add(u64, started_at, binding.timeout_ms) catch std.math.maxInt(u64);
    if (runtime_control.effectiveExecutionDeadlineMillis(instance_id)) |execution_deadline| deadline = @min(deadline, execution_deadline);
    native_sync.tightenDeadline(started.request, deadline);

    // The host start callback receives borrowed JS handles only while it is running. It may complete inline, but must otherwise hand only the ID to its system completion path.
    const shutdown_cancelled = if (runtime_control.shutdownStatus(instance_id)) |shutdown| shutdown.phase == .cancelled else true;
    // Destroy closes admission before scanning requests. A registration that missed the scan must cancel itself.
    if (instance_registry.isTeardownPending(instance_id) or shutdown_cancelled or runtime_control.isInterruptRequested(instance_id) or runtime_control.isStopRequested(instance_id)) {
        native_sync.cancel(started.id);
    } else {
        binding.start(engine_handle.handleForInstance(instance_id), binding.user_data, started.id, this_value, argc, args);
    }

    // A start callback can arm a shorter execution budget. Re-snapshot its absolute deadline after it returns, then tighten the request before waiting; a completion arriving after that deadline cannot win.
    if (runtime_control.effectiveExecutionDeadlineMillis(instance_id)) |execution_deadline| {
        deadline = @min(deadline, execution_deadline);
        native_sync.tightenDeadline(started.request, deadline);
    }
    const completed = native_sync.wait(started.request);
    switch (completed.outcome) {
        .ok, .exception => {
            const payload = native_sync.takePayload(started.request) orelse return syncError(instance_id, "native sync completion omitted payload", out_exception);
            switch (completed.kind) {
                .json => {
                    const utf8 = Utf8{ .data = payload.ptr, .len = payload.len };
                    var parsed: u64 = 0;
                    var parse_exception: u64 = 0;
                    const parsed_status = valueNewJsonInternal(instance_id, utf8, &parsed, &parse_exception);
                    std.heap.c_allocator.free(payload);
                    if (parsed_status != API_OK) {
                        out_exception.* = parse_exception;
                        return if (parsed_status == API_EXCEPTION) API_EXCEPTION else parsed_status;
                    }
                    if (completed.outcome == .ok) {
                        out_value.* = parsed;
                        return API_OK;
                    }
                    out_exception.* = parsed;
                    return API_EXCEPTION;
                },
                .utf8_string => {
                    if (completed.outcome == .exception) {
                        const status = syncError(instance_id, payload, out_exception);
                        std.heap.c_allocator.free(payload);
                        return status;
                    }
                    const status = syncNewStringFromPayload(instance_id, payload, out_value);
                    std.heap.c_allocator.free(payload);
                    return if (status == API_OK) API_OK else status;
                },
                .bytes => {
                    if (completed.outcome == .exception) {
                        const status = syncError(instance_id, payload, out_exception);
                        std.heap.c_allocator.free(payload);
                        return status;
                    }
                    // BYTES OK: prefer adopt (one engine-owned buffer) on QuickJS backends.
                    return syncAdoptOrCopyArrayBuffer(instance_id, payload, out_value);
                },
            }
        },
        .timeout => return syncError(instance_id, "native sync operation timed out", out_exception),
        .cancelled => return syncError(instance_id, "native sync operation cancelled", out_exception),
    }
}

/// Publish a native operation that synchronously waits for a data-only completion. See include/jsbay_sync.h for the cross-thread contract.
pub const jsbay_engine_bind_sync = c_api_bind_async.jsbay_engine_bind_sync;
pub const jsbay_sync_complete = c_api_bind_async.jsbay_sync_complete;
pub const jsbay_promise_create = c_api_bind_async.jsbay_promise_create;
pub const jsbay_promise_settle = c_api_bind_async.jsbay_promise_settle;
pub const jsbay_async_complete = c_api_bind_async.jsbay_async_complete;
pub const jsbay_async_cancel = c_api_bind_async.jsbay_async_cancel;

// ---- Event loop (optional, for platforms that need it) ----

fn testThreadRun_event_loop_once(instance_id: c_int) void {
    engine.runEventLoopOnce(@intCast(instance_id));
}

fn testThreadRun_event_loop(instance_id: c_int) void {
    engine.runEventLoop(@intCast(instance_id));
}

pub fn jsbay_engine_stop_event_loop(instance_id: c_int) void {
    engine.stopEventLoop(@intCast(instance_id));
}

fn testDispatchCString(instance_id: c_int, script: [*:0]const u8) bool {
    return engine.dispatchTask(@intCast(instance_id), script);
}

// ---- Internal helpers ----

fn sliceToCString(slice: []const u8) ?[*:0]const u8 {
    const z = std.heap.c_allocator.allocSentinel(u8, slice.len, 0) catch return null;
    @memcpy(z, slice);
    return z.ptr;
}

// ===========================================================================
// bytecode.zig
// ===========================================================================

const c_api_bytecode = @import("c_api_bytecode.zig");
pub const jsbay_engine_compile_bytecode = c_api_bytecode.jsbay_engine_compile_bytecode;
pub const jsbay_engine_run_bytecode = c_api_bytecode.jsbay_engine_run_bytecode;
comptime {
    _ = c_api_bytecode;
}

// ---------------------------------------------------------------------------
// Engine thread, host callbacks, and pointer+length eval.
// ---------------------------------------------------------------------------

fn bytesOf(ptr: [*]const u8, len: usize) []const u8 {
    if (len == 0) return "";
    return ptr[0..len];
}

fn testThreadEvalCString(
    instance_id: c_int,
    src: [*]const u8,
    src_len: usize,
    filename: [*]const u8,
    filename_len: usize,
    out_result: *?[*:0]u8,
    out_error: *?[*:0]u8,
) c_int {
    return engine_thread.evalBytes(
        abi_allocator,
        @intCast(instance_id),
        bytesOf(src, src_len),
        bytesOf(filename, filename_len),
        out_result,
        out_error,
    );
}

// Test-only intentional native fault. Exported ONLY when built with `-Dfault-injection=true`. Never part of the published product ABI. See tests/process-isolation/ and docs/host-isolation.md.
comptime {
    if (@import("build_options").fault_injection) {
        const fault = struct {
            fn trigger(kind: c_int) callconv(.c) void {
                switch (kind) {
                    // 1: hard segfault via low-address store (kills same-process hosts).
                    1 => {
                        const p: *volatile u8 = @ptrFromInt(1);
                        p.* = 0x41;
                    },
                    // 2: Zig panic (typically abort / noreturn trap).
                    2 => std.debug.panic("jsbay intentional fault injection", .{}),
                    // 0 / default: process abort.
                    else => std.process.abort(),
                }
            }
        };
        @export(&fault.trigger, .{ .name = "jsbay_test_trigger_native_fault" });
    }
}
