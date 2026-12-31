//! Shared helpers, C ABI structs, and status plumbing used by the c_api_* export modules.
//!
//! The public facade c_api.zig re-exports these declarations; export modules import this file so they never depend on the facade.

const std = @import("std");
pub const builtin = @import("builtin");
pub const engine = @import("engine.zig");
pub const types = @import("types.zig");
pub const value_mod = @import("value/root.zig");
pub const backend = @import("backend.zig");
pub const runtime_control = @import("runtime/runtime_control.zig");
pub const engine_thread = @import("runtime/owner_admission.zig");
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
pub const interrupt_control = @import("abi/interrupt_control.zig");
pub const generation_scope = @import("abi/generation_scope.zig");
pub const engine_handle = @import("abi/engine_handle.zig");
pub const property_keys = @import("abi/property_keys.zig");
pub const local_scope = @import("abi/local_scope.zig");
pub const fused_calls = @import("abi/fused_calls.zig");
pub const ActiveEngine = backend.ActiveEngine;
pub const engine_events = @import("runtime/engine_events.zig");

pub const abi_allocator: std.mem.Allocator = std.heap.c_allocator;

pub fn ensureValueRegistry() void {
    _ = api_value.ensureInitialized(abi_allocator);
    _ = property_keys.ensureInitialized(abi_allocator);
    api_bind.ensureInitialized(abi_allocator);
}

pub const ShutdownStatusC = extern struct {
    phase: c_int,
    remaining_ms: u64,
};

pub const sync_start_observer = if (builtin.is_test) struct {
    const Observer = *const fn (?*anyopaque) void;

    var before_register: ?Observer = null;
    var after_register: ?Observer = null;
    var context: ?*anyopaque = null;

    pub fn set(before: ?Observer, after: ?Observer, observer_context: ?*anyopaque) void {
        before_register = before;
        after_register = after;
        context = observer_context;
    }

    pub fn notifyBeforeRegister() void {
        if (before_register) |observer| observer(context);
    }

    pub fn notifyAfterRegister() void {
        if (after_register) |observer| observer(context);
    }
} else struct {
    pub fn notifyBeforeRegister() void {}
    pub fn notifyAfterRegister() void {}
};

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

pub const LoopTask = *const fn (?*anyopaque) callconv(.c) void;
pub const LoopSchedule = *const fn (?*anyopaque, u64, LoopTask, ?*anyopaque) callconv(.c) bool;
pub const LoopCancel = *const fn (?*anyopaque) callconv(.c) void;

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

pub const Utf8 = @import("abi/string_types.zig").Utf8;
pub const Utf8Field = @import("abi/string_types.zig").Utf8Field;
pub const Utf16 = @import("abi/string_types.zig").Utf16;
pub const Utf16Buffer = @import("abi/string_types.zig").Utf16Buffer;
pub const Bytes = @import("abi/string_types.zig").Bytes;

pub const EvalOptions = extern struct {
    struct_size: u32,
    cache_dir: Utf8Field,
    cache_version: Utf8Field,
    out_cache_hit: ?*bool,
};

pub fn checkedUtf8(value: Utf8) ?[]const u8 {
    if (value.ptr()) |data| return data[0..value.len];
    return if (value.len == 0) "" else null;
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

pub fn noEmbeddedNul(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) == null;
}
