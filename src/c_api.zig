//! C API export layer for foreign consumers (Swift, JNI, NAPI).
//!
//! The public typed C ABI uses length-delimited UTF-8 and owned Value handles.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine.zig");
const types = @import("types.zig");
const value_mod = @import("value/root.zig");
const backend = @import("backend.zig");
const cache_mod = @import("script/cache.zig");
const runtime_control = @import("runtime/runtime_control.zig");
const engine_thread = @import("runtime/engine_thread.zig");
const inspector_mod = @import("inspector/root.zig");
const api_value = @import("abi/api_value.zig");
const packed_api_value = @import("abi/packed_api_value.zig");
const typed_eval = @import("script/typed_eval.zig");
const api_backend = @import("abi/api_backend.zig");
const api_bind = @import("abi/api_bind.zig");
const typed_bytecode = @import("script/typed_bytecode.zig");
const native_sync = @import("js_event_loop").native_sync;
const host_wake = @import("js_event_loop").host_wake;
const submission = @import("runtime/submission.zig");
const instance_registry = @import("runtime/instance_map.zig");
const api_async = @import("abi/api_async.zig");
const value_buffers = @import("value/buffers.zig");
const interrupt_control = @import("abi/interrupt_control.zig");
const generation_scope = @import("abi/generation_scope.zig");
const property_keys = @import("abi/property_keys.zig");
const local_scope = @import("abi/local_scope.zig");
const fused_calls = @import("abi/fused_calls.zig");

const ActiveEngine = backend.ActiveEngine;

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
    backend: BackendC = .quickjs_ng,
    flags: u32 = 0,
};

/// Which `-Dbackend` was compiled into this linked library.
pub export fn jsbay_library_backend() c_int {
    return @backingInt(backend.libraryBackendC());
}

/// Fill capability bits for this linked build. No instance required.
pub export fn jsbay_library_capabilities(out_caps: ?*EngineCapabilitiesC) bool {
    const out = out_caps orelse return false;
    const caller_size = out.struct_size;
    if (caller_size < 4) return false;
    var filled = EngineCapabilitiesC{
        .struct_size = caller_size,
        .backend = backend.libraryBackendC(),
        .flags = backend.libraryCapabilityFlags(),
    };
    const copy_len = @min(caller_size, @sizeOf(EngineCapabilitiesC));
    const src: [*]const u8 = @ptrCast(&filled);
    const dst: [*]u8 = @ptrCast(out);
    @memset(dst[0..caller_size], 0);
    @memcpy(dst[0..copy_len], src[0..copy_len]);
    out.struct_size = caller_size;
    return true;
}

/// Fill capabilities for the selected instance. Any thread; refuses missing or tearing-down instances.
pub export fn jsbay_engine_capabilities(instance_id: c_int, out_caps: ?*EngineCapabilitiesC) bool {
    const out = out_caps orelse return false;
    const caller_size = out.struct_size;
    if (caller_size < @sizeOf(u32)) return false;
    const lease = instance_registry.beginControlPlane(@intCast(instance_id)) orelse return false;
    defer lease.end();
    const tag = lease.inst.backendTag();
    const filled = EngineCapabilitiesC{
        .struct_size = caller_size,
        .backend = backend.backendToC(tag),
        .flags = backend.capabilityFlagsForInstance(tag, lease.inst.isPrimaryBackend(), lease.inst.execution_policy == .cooperative),
    };
    const copy_len = @min(caller_size, @sizeOf(EngineCapabilitiesC));
    const src: [*]const u8 = @ptrCast(&filled);
    const dst: [*]u8 = @ptrCast(out);
    @memset(dst[0..caller_size], 0);
    @memcpy(dst[0..copy_len], src[0..copy_len]);
    out.struct_size = caller_size;
    return true;
}

const multi_pack = @import("multi_pack.zig");

pub const EngineCreateOptionsC = extern struct {
    struct_size: u32,
    backend: BackendC = .primary,
    log_handler: ?types.LogHandler = null,
    log_user_data: ?*anyopaque = null,
    /// Create-time heap cap in bytes (Hermes MaxHeapSize). Ignored by other backends when zero.
    max_heap_size: u64 = 0,
    execution_policy: c_int = 0,
};

/// Packed backends in this artifact (create-time select candidates). Writes up to `cap` tags into `out` when non-NULL; always returns the packed count (required capacity). Callers must clamp iteration to `min(returned, cap)`.
pub export fn jsbay_available_backends(out_backends: ?[*]BackendC, cap: usize) usize {
    var buf: [8]multi_pack.Backend = undefined;
    const n = multi_pack.availableBackends(&buf);
    if (out_backends) |out| {
        const write_n = @min(n, cap);
        var i: usize = 0;
        while (i < write_n) : (i += 1) {
            out[i] = backend.backendToC(buf[i]);
        }
    }
    return n;
}

pub fn ensureValueRegistry() void {
    _ = api_value.ensureInitialized(std.heap.c_allocator);
    api_bind.ensureInitialized(std.heap.c_allocator);
}

pub const EngineCreateResultC = extern struct {
    struct_size: u32,
    flags: u32,
    generation: u64,
};

const CREATE_FLAG_SYNCHRONOUS: u32 = 1 << 0;

pub export fn jsbay_engine_create_ex(
    instance_id: c_int,
    options_arg: ?*const EngineCreateOptionsC,
    limits_arg: ?*const ResourceLimitsC,
    create_flags: u32,
    out_result_arg: ?*EngineCreateResultC,
) c_int {
    const out_result = out_result_arg orelse return API_INVALID_ARGUMENT;
    if (out_result.struct_size < @sizeOf(EngineCreateResultC)) return API_INVALID_ARGUMENT;
    if ((create_flags & ~CREATE_FLAG_SYNCHRONOUS) != 0) return API_INVALID_ARGUMENT;
    out_result.flags = 0;
    out_result.generation = 0;

    var requested = backend.active_backend;
    var log_handler: ?types.LogHandler = null;
    var log_user_data: ?*anyopaque = null;
    var max_heap_size: usize = 0;
    var exec_policy: types.ExecutionPolicy = .interruptible;
    if (options_arg) |options| {
        if (options.struct_size < 8) return API_INVALID_ARGUMENT;
        requested = backend.backendFromC(@backingInt(options.backend)) orelse return API_INVALID_ARGUMENT;
        if (!backend.isPacked(requested)) return API_UNSUPPORTED;
        if (options.struct_size >= @offsetOf(EngineCreateOptionsC, "log_handler") + @sizeOf(?types.LogHandler)) log_handler = options.log_handler;
        if (options.struct_size >= @offsetOf(EngineCreateOptionsC, "log_user_data") + @sizeOf(?*anyopaque)) log_user_data = options.log_user_data;
        if (options.struct_size >= @offsetOf(EngineCreateOptionsC, "max_heap_size") + @sizeOf(u64)) max_heap_size = @intCast(options.max_heap_size);
        if (options.struct_size >= @offsetOf(EngineCreateOptionsC, "execution_policy") + @sizeOf(c_int)) {
            exec_policy = switch (options.execution_policy) {
                0 => .interruptible,
                1 => .cooperative,
                else => return API_INVALID_ARGUMENT,
            };
        }
    }
    const limits = limitsFromC(limits_arg) orelse return API_INVALID_ARGUMENT;
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id);
    var config = cApiEngineConfig(log_handler, log_user_data, limits);
    config.max_heap_size = max_heap_size;
    config.execution_policy = exec_policy;
    config.synchronous_mode = (create_flags & CREATE_FLAG_SYNCHRONOUS) != 0;

    const created_gen = engine.createWithBackendGeneration(id, config, requested) catch |err| {
        return switch (err) {
            error.OutOfMemory, error.ResourceInitFailed, error.ExecutionCpuInitFailed => API_OUT_OF_MEMORY,
            error.BackendNotPacked => API_UNSUPPORTED,
            error.InstanceAlreadyExists, error.RuntimeInitFailed, error.ContextInitFailed, error.InstanceInsertFailed, error.TeardownWorkerStartFailed => API_INVALID_ARGUMENT,
        };
    };
    if (requested == backend.active_backend) {
        if (!runtime_control.init(id)) {
            engine.destroyGeneration(id, created_gen);
            return API_INVALID_ARGUMENT;
        }
    }
    ensureValueRegistry();
    if (!api_value.noteCreatedForGeneration(id, created_gen)) {
        engine.destroyGeneration(id, created_gen);
        return API_INVALID_ARGUMENT;
    }
    out_result.flags = create_flags;
    out_result.generation = created_gen;
    if (log_handler) |lh| lh(id, .info, "jsbay create ok", log_user_data);
    return API_OK;
}

/// Create-time engine select. `backend == .primary` (0) selects the pack primary. Any packed backend (including non-primary) creates an instance; non-packed tags fail. Non-primary packed instances support create/eval/destroy plus the typed Value surface wired through packed_api_value; bytecode cache and bind/inspector remain primary-only.
pub export fn jsbay_engine_create_with_options(
    instance_id: c_int,
    options_arg: ?*const EngineCreateOptionsC,
) bool {
    const options = options_arg orelse return false;
    if (options.struct_size < @sizeOf(u32)) return false;
    if (options.struct_size < 8) return false;

    const raw_backend: c_int = @backingInt(options.backend);
    const requested = backend.backendFromC(raw_backend) orelse return false;
    if (!backend.isPacked(requested)) return false;

    const log_handler: ?types.LogHandler = if (options.struct_size >= @offsetOf(EngineCreateOptionsC, "log_handler") + @sizeOf(?types.LogHandler))
        options.log_handler
    else
        null;
    const log_user_data: ?*anyopaque = if (options.struct_size >= @offsetOf(EngineCreateOptionsC, "log_user_data") + @sizeOf(?*anyopaque))
        options.log_user_data
    else
        null;

    if (host_wake.isNotifying()) return false;
    const id: i32 = @intCast(instance_id);
    var config = cApiEngineConfig(log_handler, log_user_data, resource_limits.Limits{});
    if (options.struct_size >= @offsetOf(EngineCreateOptionsC, "max_heap_size") + @sizeOf(u64)) {
        config.max_heap_size = @intCast(options.max_heap_size);
    }
    if (options.struct_size >= @offsetOf(EngineCreateOptionsC, "execution_policy") + @sizeOf(c_int)) {
        config.execution_policy = switch (options.execution_policy) {
            0 => .interruptible,
            1 => .cooperative,
            else => return false,
        };
    }
    const created_gen = engine.createWithBackendGeneration(id, config, requested) catch |err| {
        if (log_handler) |lh| switch (err) {
            error.OutOfMemory => lh(id, .err, "engine creation failed: out of memory", log_user_data),
            error.BackendNotPacked => lh(id, .err, "engine creation failed: backend not packed", log_user_data),
            error.ContextInitFailed => lh(id, .err, "engine creation failed: context init failed", log_user_data),
            error.ExecutionCpuInitFailed => lh(id, .err, "engine creation failed: cpu init failed", log_user_data),
            error.InstanceAlreadyExists => lh(id, .err, "engine creation failed: instance already exists", log_user_data),
            error.InstanceInsertFailed => lh(id, .err, "engine creation failed: instance insert failed", log_user_data),
            error.ResourceInitFailed => lh(id, .err, "engine creation failed: resource init failed", log_user_data),
            error.RuntimeInitFailed => lh(id, .err, "engine creation failed: runtime init failed", log_user_data),
            error.TeardownWorkerStartFailed => lh(id, .err, "engine creation failed: teardown worker start failed", log_user_data),
        };
        return false;
    };
    // runtime_control is mono-only; packed-alt skips it inside createWithBackend.
    if (requested == backend.active_backend) {
        if (!runtime_control.init(id)) {
            engine.destroyGeneration(id, created_gen);
            return false;
        }
    }
    ensureValueRegistry();
    if (!api_value.noteCreatedForGeneration(id, created_gen)) {
        engine.destroyGeneration(id, created_gen);
        return false;
    }
    if (log_handler) |lh| lh(id, .info, "jsbay create ok", log_user_data);
    return true;
}

test "c_api: available_backends matches packed bits" {
    const n = jsbay_available_backends(null, 0);
    try std.testing.expectEqual(multi_pack.packedCount(), n);
    try std.testing.expect(n >= 1);

    var buf: [8]BackendC = undefined;
    const written = jsbay_available_backends(&buf, buf.len);
    try std.testing.expectEqual(n, written);
    var i: usize = 0;
    while (i < written) : (i += 1) {
        const tag = backend.backendFromC(@backingInt(buf[i])) orelse return error.BadBackendTag;
        try std.testing.expect(backend.isPacked(tag));
        try std.testing.expect(buf[i] != .primary);
    }

    // Cap smaller than packed count still returns full count.
    if (n >= 1) {
        var one: [1]BackendC = undefined;
        const reported = jsbay_available_backends(&one, 1);
        try std.testing.expectEqual(n, reported);
        try std.testing.expect(one[0] != .primary);
    }
}

test "c_api: create_with_options non-primary packed create eval destroy" {
    // When multi-pack includes a non-primary engine, create/eval/destroy must work (Apple NG+JSC).
    var buf: [8]BackendC = undefined;
    const n = jsbay_available_backends(&buf, buf.len);
    const primary = backend.libraryBackendC();
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (buf[i] == primary) continue;
        const id = @import("tests/test_helpers.zig").nextInstanceId();
        var opts = EngineCreateOptionsC{
            .struct_size = @sizeOf(EngineCreateOptionsC),
            .backend = buf[i],
        };
        try std.testing.expect(jsbay_engine_create_with_options(id, &opts));
        defer jsbay_engine_destroy(id);
        const tag = backend.backendFromC(@backingInt(buf[i])).?;
        const ev = engine.evalScript(id, "1+1", "<c-api-alt>");
        defer {
            if (ev.result) |s| std.heap.c_allocator.free(@constCast(s));
            if (ev.err_is_heap) {
                if (ev.err) |e| std.heap.c_allocator.free(@constCast(e));
            }
        }
        try std.testing.expect(ev.err == null);
        try std.testing.expectEqualStrings("2", ev.result.?);
        _ = tag;
    }
    // Single-pack Linux: loop body skipped; dual pack (Apple NG+JSC) exercises create/eval/destroy here.
}

test "c_api: packed-alt typed evaluate + retain/release (real non-primary when packed)" {
    var buf: [8]BackendC = undefined;
    const n = jsbay_available_backends(&buf, buf.len);
    const primary = backend.libraryBackendC();
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (buf[i] == primary) continue;
        const id = @import("tests/test_helpers.zig").nextInstanceId();
        var opts = EngineCreateOptionsC{
            .struct_size = @sizeOf(EngineCreateOptionsC),
            .backend = buf[i],
        };
        try std.testing.expect(jsbay_engine_create_with_options(id, &opts));
        defer jsbay_engine_destroy(id);
        var value: u64 = 0;
        var exception: u64 = 0;
        const source = "40+2";
        const filename = "<alt-eval>";
        try std.testing.expectEqual(API_OK, jsbay_engine_evaluate(id, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, null, &value, &exception));
        defer _ = jsbay_value_release(value);
        try std.testing.expectEqual(@as(u64, 0), exception);
        try std.testing.expect(packed_api_value.isPackedHandle(value));
        var retained: u64 = 0;
        try std.testing.expectEqual(API_OK, jsbay_value_retain(value, &retained));
        try std.testing.expectEqual(API_OK, jsbay_value_release(retained));
    }
}

const TestPackedAltInstance = struct {
    id: i32,
    const NoteCreatedFn = *const fn (i32, ?*anyopaque) bool;

    fn create() !TestPackedAltInstance {
        return createWith(std.heap.c_allocator, registerValueOwner, null);
    }

    fn registerValueOwner(id: i32, _: ?*anyopaque) bool {
        return api_value.noteCreated(id);
    }

    fn createWith(allocator: std.mem.Allocator, note_created: NoteCreatedFn, note_created_context: ?*anyopaque) !TestPackedAltInstance {
        const helpers = @import("tests/test_helpers.zig");
        const instance_map = @import("runtime/instance_map.zig");
        const event_loop = @import("js_event_loop");
        const timers = @import("runtime/timers.zig");
        const backend_dispatch = @import("backend_dispatch.zig");
        const id = helpers.nextInstanceId();
        const tag = backend.active_backend;

        const loop = event_loop.Driver.create(allocator) catch return error.LoopCreateFailed;

        const handles = backend_dispatch.createPacked(tag) orelse {
            loop.destroy();
            return error.CreatePackedFailed;
        };

        backend_dispatch.finishCreate(tag, handles, id, 256 * 1024);
        const instance = allocator.create(instance_map.EngineInstance) catch {
            backend_dispatch.destroyPacked(tag, handles);
            loop.destroy();
            return error.Oom;
        };

        const resources = @import("runtime/resource_limits.zig").Budget.create(allocator, .{}) orelse {
            backend_dispatch.destroyPacked(tag, handles);
            loop.destroy();
            allocator.destroy(instance);
            return error.BudgetFailed;
        };

        instance.* = .{
            .allocator = allocator,
            .resources = resources,
            .execution_cpu = null,
            .instance_id = id,
            .engine_handles = .{ .packed_alt = .{ .tag = tag, .runtime_addr = handles.runtime_addr, .ctx_addr = handles.ctx_addr } },
            .loop = loop,
            .timers = timers.TimerRegistry.init(),
        };

        if (!instance_map.insert(instance)) {
            backend_dispatch.destroyPacked(tag, handles);
            loop.destroy();
            resources.deinit();
            instance.deinitSynchronization();
            allocator.destroy(instance);
            return error.InsertFailed;
        }
        errdefer if (instance_map.getInstance(id) != null) jsbay_engine_destroy(id);

        ensureValueRegistry();
        try std.testing.expect(note_created(id, note_created_context));
        return .{ .id = id };
    }

    fn deinit(self: TestPackedAltInstance) void {
        const instance_map = @import("runtime/instance_map.zig");
        if (instance_map.getInstance(self.id) != null) jsbay_engine_destroy(self.id);
    }
};

test "c_api: packed-alt fixture destroys instance when value registration fails" {
    if (comptime backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    const instance_map = @import("runtime/instance_map.zig");
    const RejectedRegistration = struct {
        id: ?i32 = null,

        fn reject(id: i32, context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.id = id;
            return false;
        }
    };

    var rejected = RejectedRegistration{};
    const result = TestPackedAltInstance.createWith(std.testing.allocator, RejectedRegistration.reject, &rejected);
    try std.testing.expectError(error.TestUnexpectedResult, result);
    const id = rejected.id orelse return error.RegistrationNotAttempted;
    defer if (instance_map.getInstance(id) != null) jsbay_engine_destroy(id);
    try std.testing.expect(instance_map.getInstance(id) == null);
    try std.testing.expect(!api_value.hasOwner(id));
}

test "c_api: forced packed_alt evaluate, retain/release, loop UNSUPPORTED, and destroy stale" {
    if (comptime backend.isSpikeBackend(backend.active_backend) or backend.isJsvmBackend(backend.active_backend)) return error.SkipZigTest;
    var fixture = try TestPackedAltInstance.create();
    defer fixture.deinit();
    const id = fixture.id;

    var empty_opts = EvalOptions{
        .struct_size = @sizeOf(EvalOptions),
        .cache_dir = .{ .data = null, .len = 0 },
        .cache_version = .{ .data = null, .len = 0 },
        .out_cache_hit = null,
    };
    var value: u64 = 0;
    var exception: u64 = 0;
    try std.testing.expectEqual(API_OK, jsbay_engine_evaluate(id, .{ .data = "40+2", .len = 4 }, .{ .data = "<forced-alt>", .len = 12 }, &empty_opts, &value, &exception));
    try std.testing.expectEqual(@as(u64, 0), exception);
    try std.testing.expect(packed_api_value.isPackedHandle(value));

    var retained: u64 = 0;
    try std.testing.expectEqual(API_OK, jsbay_value_retain(value, &retained));
    try std.testing.expectEqual(API_OK, jsbay_value_release(retained));

    var fn_out: u64 = 0;
    const unsupported_cb = struct {
        fn run(_: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, _: *u64, _: *u64) callconv(.c) c_int {
            return API_OK;
        }
    }.run;
    try std.testing.expectEqual(API_UNSUPPORTED, jsbay_engine_bind_local(id, .{ .data = "host", .len = 4 }, &unsupported_cb, null, null, &fn_out, &exception));
    try std.testing.expectEqual(API_UNSUPPORTED, jsbay_engine_attach_loop(id, &noopLoopSchedule, &noopLoopCancel, null));
    try std.testing.expectEqual(API_UNSUPPORTED, jsbay_engine_detach_loop(id));
    try std.testing.expectEqual(API_UNSUPPORTED, jsbay_engine_run_loop(id));

    jsbay_engine_destroy(id);
    try std.testing.expectEqual(API_STALE_VALUE, jsbay_value_retain(value, &retained));
    try std.testing.expectEqual(API_STALE_VALUE, jsbay_value_release(value));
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
    pub const threadId = testThreadId;
    pub const threadPost = testThreadPost;
    pub const threadWait = testThreadWait;
    pub const threadBarrier = testThreadBarrier;
    pub const threadRun = testThreadRun;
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

const resource_limits = @import("runtime/resource_limits.zig");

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
    instance_id: c_int,
    generation: u64,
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

fn limitsFromC(limits: ?*const ResourceLimitsC) ?resource_limits.Limits {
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

/// Fill `out` with process-wide build identity. See `include/jsbay.h`.
pub export fn jsbay_engine_version(out: ?*VersionInfo) bool {
    const info = out orelse return false;
    // Do not touch fields when struct_size is too small: a C caller may have allocated only the prefix.
    if (info.struct_size < @sizeOf(VersionInfo)) return false;
    info.version = version_z.ptr;
    info.commit = commit_z.ptr;
    info.backend = backend_z.ptr;
    return true;
}

pub export fn jsbay_engine_create(
    instance_id: c_int,
    log_handler: ?types.LogHandler,
    log_user_data: ?*anyopaque,
) bool {
    return jsbay_engine_create_with_limits(instance_id, log_handler, log_user_data, null);
}

pub export fn jsbay_engine_create_with_limits(
    instance_id: c_int,
    log_handler: ?types.LogHandler,
    log_user_data: ?*anyopaque,
    limits: ?*const ResourceLimitsC,
) bool {
    if (host_wake.isNotifying()) return false;
    const parsed = limitsFromC(limits) orelse return false;
    const id: i32 = @intCast(instance_id);
    const created_gen = engine.createGeneration(id, cApiEngineConfig(log_handler, log_user_data, parsed)) orelse return false;
    if (!runtime_control.init(id)) {
        engine.destroyGeneration(id, created_gen);
        return false;
    }
    ensureValueRegistry();
    if (!api_value.noteCreatedForGeneration(id, created_gen)) {
        engine.destroyGeneration(id, created_gen);
        return false;
    }
    if (log_handler) |lh| lh(id, .info, "jsbay create ok", log_user_data);
    return true;
}

const LocalScopeAnchorProbe = struct {
    instance_id: c_int,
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
        self.nested_status = jsbay_engine_with_local_scope(self.instance_id, nestedCallback, self);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            self.anchor_before = backend.ActiveEngineModule.debugStackAnchorSp(engine.getContext(self.instance_id) orelse null);
        }
        self.type_status = jsbay_local_type(scope, value_mod.HyperValue.undefinedValue().raw, &self.kind);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            self.anchor_after = backend.ActiveEngineModule.debugStackAnchorSp(engine.getContext(self.instance_id) orelse null);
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
    const id = @import("tests/test_helpers.zig").nextInstanceId();
    try std.testing.expect(jsbay_engine_create(id, null, null));
    defer jsbay_engine_destroy(id);

    var probe = LocalScopeAnchorProbe{ .instance_id = id };
    try std.testing.expectEqual(API_OK, jsbay_engine_with_local_scope(id, LocalScopeAnchorProbe.callback, &probe));
    try std.testing.expect(probe.called);
    try std.testing.expectEqual(API_OK, probe.nested_status);
    try std.testing.expect(probe.nested_called);
    try std.testing.expectEqual(API_OK, probe.type_status);
    try std.testing.expectEqual(@as(c_int, 0), probe.kind);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        try std.testing.expect(probe.anchor_before != 0);
        try std.testing.expectEqual(probe.anchor_before, probe.anchor_after);
    }
}

test "c_api: engine creation keeps recursion below native stack limits" {
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;
    const id = @import("tests/test_helpers.zig").nextInstanceId();
    try std.testing.expect(jsbay_engine_create(id, null, null));
    defer jsbay_engine_destroy(id);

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

pub export fn jsbay_engine_destroy(instance_id: c_int) void {
    const id: i32 = @intCast(instance_id);
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return;
    if (destroySignalsActive(id)) return;
    // Choose the instance lifetime and close its public admission before touching any ID-indexed host state.
    const generation = instance_registry.closeAdmissionAndGetGeneration(id) orelse return;
    notifyDestroyAdmissionHookForTesting(id);
    notifyDestroyStageHookForTesting(id, .before_detach);
    notifyDestroyStageHookForTesting(id, .before_wake_drop);

    const signals = instance_registry.beginTeardownSignals(id, generation) orelse {
        engine.destroyForGeneration(id, generation);
        return;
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

        // Preserve destroy-then-terminate behavior while keeping detach and wake removal bound to the selected generation.
        const owner = api_value.isOwner(id);
        const has_owner = api_value.hasOwner(id);
        const has_context = engine.getContext(id) != null;
        if (owner) {
            engine.detachLoop(id);
            notifyDestroyStageHookForTesting(id, .after_detach);
        }
        if (owner or has_owner or has_context) {
            host_wake.drop(id);
            notifyDestroyStageHookForTesting(id, .after_wake_drop);
            // A native callback may be asleep on a condition while teardown waits for it to unwind.
            native_sync.cancelForInstance(id);
        }
    }
    engine.destroyForGeneration(id, generation);
}

/// Listen for a DevTools connection. `port` 0 picks an ephemeral port. On success, `out_port` receives the bound port when it is non-NULL. A connected client sends Debugger.enable to arm `debugger;` statements. Returns false when the instance is missing or an inspector is already up.
pub export fn jsbay_engine_inspector_start(instance_id: c_int, port: u16, out_port: ?*u16) bool {
    const id: i32 = @intCast(instance_id);
    if (!api_value.isOwner(id)) return false;
    if (engine.getContext(id) == null) return false;
    const handle = inspector_mod.start(id, .{ .port = port }) catch return false;
    if (out_port) |slot| slot.* = inspector_mod.boundPort(handle);
    return true;
}

/// Close the inspector for this instance. Safe if none is running.
pub export fn jsbay_engine_inspector_stop(instance_id: c_int) void {
    if (!api_value.isOwner(@intCast(instance_id))) return;
    inspector_mod.dropInstance(@intCast(instance_id));
}

pub const LoopTask = *const fn (?*anyopaque) callconv(.c) void;
pub const LoopSchedule = *const fn (?*anyopaque, u64, LoopTask, ?*anyopaque) callconv(.c) bool;
pub const LoopCancel = *const fn (?*anyopaque) callconv(.c) void;

pub export fn jsbay_engine_attach_loop(instance_id: c_int, schedule: ?LoopSchedule, cancel: ?LoopCancel, user_data: ?*anyopaque) c_int {
    const id: i32 = @intCast(instance_id);
    if (schedule == null or cancel == null) return API_INVALID_ARGUMENT;
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    if (engine.getContext(id) == null or @import("runtime/instance_map.zig").isTeardownPending(id)) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    engine.attachLoop(id, .{ .context = user_data, .schedule = schedule.?, .cancel = cancel.? }) catch |err| {
        if (err == error.ScheduleFailed) {
            @import("runtime/engine_events.zig").fireLoopFailed(id);
            return API_LOOP_FAILED;
        }
        return API_INVALID_ARGUMENT;
    };
    return API_OK;
}

pub export fn jsbay_engine_detach_loop(instance_id: c_int) c_int {
    const id: i32 = @intCast(instance_id);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    if (engine.getContext(id) == null) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    engine.detachLoop(id);
    return API_OK;
}

pub export fn jsbay_engine_loop_status(instance_id: c_int) c_int {
    const id: i32 = @intCast(instance_id);
    const inst = @import("runtime/instance_map.zig").getInstance(id) orelse return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    // LOOP_FAILED events are emitted from attach/run failure paths to avoid per-poll spam.
    return if (inst.loop.lastError() != null) API_LOOP_FAILED else API_OK;
}

pub export fn jsbay_engine_run_loop(instance_id: c_int) c_int {
    const id: i32 = @intCast(instance_id);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    if (engine.getContext(id) == null or @import("runtime/instance_map.zig").isTeardownPending(id)) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    const inst = @import("runtime/instance_map.zig").getInstance(id) orelse return API_INSTANCE_NOT_FOUND;
    if (inst.loop.lastError() != null) return API_LOOP_FAILED;
    if (inst.loop.isAttached()) return API_INVALID_ARGUMENT;
    engine.runEventLoopChecked(id) catch |err| {
        if (err == error.ScheduleFailed) {
            @import("runtime/engine_events.zig").fireLoopFailed(id);
            return API_LOOP_FAILED;
        }
        return API_INVALID_ARGUMENT;
    };
    return API_OK;
}

pub export fn jsbay_engine_stop_loop(instance_id: c_int) bool {
    // Control-plane lease: refuse teardown_pending and keep Driver alive until this returns. requestStop only touches Driver state (no Host callbacks); still operate outside the registry mutex.
    const lease = @import("runtime/instance_map.zig").beginControlPlane(@intCast(instance_id)) orelse return false;
    defer lease.end();
    lease.ptrs.loop.requestStop();
    return true;
}

/// Thread-safe keep-alive pause. Soft-cancels a pending platform schedule (Host.cancel must remain reusable) without detaching or clearing timers/tasks/VM state.
pub export fn jsbay_engine_suspend(instance_id: c_int) bool {
    // Control-plane lease refuses teardown; never hold the instance-map mutex across Host.cancel.
    const lease = @import("runtime/instance_map.zig").beginControlPlane(@intCast(instance_id)) orelse return false;
    defer lease.end();
    lease.ptrs.loop.suspendScheduling();
    return true;
}

/// Thread-safe resume after `jsbay_engine_suspend`. Re-schedules attached work for monotonic catch-up; does not recreate the engine.
pub export fn jsbay_engine_resume(instance_id: c_int) bool {
    // Resume may call Host.schedule; the lease keeps Driver alive outside the registry mutex.
    const lease = @import("runtime/instance_map.zig").beginControlPlane(@intCast(instance_id)) orelse return false;
    defer lease.end();
    lease.ptrs.loop.resumeScheduling();
    return true;
}

/// Thread-safe. Returns false when the instance is missing, teardown-pending, or not suspended.
pub export fn jsbay_engine_is_suspended(instance_id: c_int) bool {
    const lease = @import("runtime/instance_map.zig").beginControlPlane(@intCast(instance_id)) orelse return false;
    defer lease.end();
    return lease.ptrs.loop.isSuspended();
}

fn testSetWakeHandler(instance_id: c_int, handler: ?host_wake.Handler, user_data: ?*anyopaque) c_int {
    if (host_wake.isNotifying()) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id);
    if (@import("runtime/instance_map.zig").isTeardownPending(id) or engine.getContext(id) == null) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    host_wake.set(id, handler, user_data) catch return API_OUT_OF_MEMORY;
    return API_OK;
}

pub const jsbay_engine_request_interrupt = interrupt_control.jsbay_engine_request_interrupt;
pub const jsbay_engine_request_interrupt_for_generation = interrupt_control.jsbay_engine_request_interrupt_for_generation;

pub export fn jsbay_engine_cancel(instance_id: c_int, generation: u64) bool {
    const id: i32 = @intCast(instance_id);
    const lease = @import("runtime/instance_map.zig").beginControlPlane(id) orelse return false;
    defer lease.end();
    if (lease.inst.generation != generation) return false;
    const accepted = runtime_control.requestShutdownCancel(id);
    if (accepted) {
        native_sync.cancelForInstance(id);
        api_async.cancelGeneration(types.InstanceId.fromInt(id), generation);
    }
    return accepted;
}

/// Clear a previously requested interrupt before evaluating more JavaScript.
pub export fn jsbay_engine_clear_interrupt(instance_id: c_int) bool {
    if (!api_value.isOwner(@intCast(instance_id))) return false;
    return runtime_control.clearInterrupt(@intCast(instance_id));
}

/// Arm a relative execution limit without blocking the caller. Zero disables the limit. Deadlines expire automatically and do not latch a sticky interrupt flag, unlike request_interrupt. The backend interrupt handler owns enforcement.
pub export fn jsbay_engine_set_execution_time_limit(instance_id: c_int, millis: u64) bool {
    const id: i32 = @intCast(instance_id);
    if (!api_value.isOwner(id)) return false;
    const accepted = runtime_control.setExecutionTimeLimit(id, millis);
    if (accepted) if (runtime_control.executionDeadlineMillis(id)) |deadline| {
        native_sync.tightenDeadlinesForInstance(id, deadline);
    };
    return accepted;
}

pub export fn jsbay_engine_set_execution_budget(instance_id: c_int, millis: u64) bool {
    const id: i32 = @intCast(instance_id);
    if (!api_value.isOwner(id)) return false;
    return runtime_control.setExecutionBudget(id, millis);
}

/// Thread-safe generation-scoped shutdown deadline. A successful begin also tightens native synchronous waits that were already in progress.
pub export fn jsbay_engine_begin_shutdown(instance_id: c_int, generation: u64, millis: u64) bool {
    const id: i32 = @intCast(instance_id);
    const lease = @import("runtime/instance_map.zig").beginControlPlane(id) orelse return false;
    defer lease.end();
    if (lease.inst.generation != generation) return false;
    const accepted = runtime_control.beginShutdown(id, millis);
    if (accepted) if (runtime_control.effectiveExecutionDeadlineMillis(id)) |deadline| {
        native_sync.tightenDeadlinesForInstance(id, deadline);
    };
    return accepted;
}

/// Thread-safe generation-scoped status query. Returns false without modifying out when the generation is stale or the instance is unavailable.
pub export fn jsbay_engine_shutdown_status(instance_id: c_int, generation: u64, out: ?*ShutdownStatusC) bool {
    const destination = out orelse return false;
    const id: i32 = @intCast(instance_id);
    const lease = @import("runtime/instance_map.zig").beginControlPlane(id) orelse return false;
    defer lease.end();
    if (lease.inst.generation != generation) return false;
    const status = runtime_control.shutdownStatus(id) orelse return false;
    destination.* = .{ .phase = @backingInt(status.phase), .remaining_ms = status.remaining_ms };
    return true;
}

fn acceptsPublicSubmission(instance_id: i32, generation: u64) bool {
    return instance_registry.withInstanceReturn(instance_id, struct {
        expected_generation: u64,

        pub fn call(self: @This(), inst: *instance_registry.EngineInstance) ?bool {
            return inst.generation == self.expected_generation and
                inst.isPrimaryBackend() and
                !inst.teardown_pending and
                !inst.task_admission_closed;
        }
    }{ .expected_generation = generation }) orelse false;
}

pub export fn jsbay_engine_post_script(instance_id: c_int, generation: u64, source_arg: Utf8, filename_arg: Utf8, callback: ?submission.Callback, user_data: ?*anyopaque) bool {
    const source = checkedUtf8(source_arg) orelse return false;
    const filename = checkedUtf8(filename_arg) orelse return false;
    if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return false;
    const id: i32 = @intCast(instance_id);
    if (!acceptsPublicSubmission(id, generation)) return false;
    return submission.postScript(id, generation, source, filename, callback, user_data);
}

pub export fn jsbay_engine_post_fence(instance_id: c_int, generation: u64, seal_shutdown: bool, callback: ?submission.Callback, user_data: ?*anyopaque) bool {
    const id: i32 = @intCast(instance_id);
    if (!acceptsPublicSubmission(id, generation)) return false;
    return submission.postFence(id, generation, seal_shutdown, callback, user_data);
}

/// Cap the runtime's heap at `bytes` (0 = unlimited). QuickJS enforces it via JS_SetMemoryLimit. JSC has no public heap-cap API and returns false (same contract as `runtime_control.setMemoryLimit` / the C header).
pub export fn jsbay_engine_set_memory_limit(instance_id: c_int, bytes: u64) bool {
    if (!api_value.isOwner(@intCast(instance_id))) return false;
    return runtime_control.setMemoryLimit(@intCast(instance_id), bytes);
}

pub export fn jsbay_engine_set_resource_limits(instance_id: c_int, limits: ?*const ResourceLimitsC) bool {
    const id: i32 = @intCast(instance_id);
    if (!api_value.isOwner(id)) return false;
    const parsed = limitsFromC(limits) orelse return false;
    // limitsFromC(null) yields defaults; set requires an explicit struct.
    if (limits == null) return false;
    const inst = @import("runtime/instance_map.zig").getInstance(id) orelse return false;
    inst.resources.setLimits(parsed);
    return true;
}

pub export fn jsbay_engine_get_resource_usage(instance_id: c_int, out: ?*ResourceUsageC) bool {
    const id: i32 = @intCast(instance_id);
    if (!api_value.isOwner(id)) return false;
    const slot = out orelse return false;
    if (slot.struct_size < @sizeOf(ResourceUsageC)) return false;
    const inst = @import("runtime/instance_map.zig").getInstance(id) orelse return false;
    const snap = inst.resources.usage();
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
    return true;
}

pub export fn jsbay_resource_global_usage(out: ?*ResourceGlobalUsageC) bool {
    const slot = out orelse return false;
    if (slot.struct_size < resource_global_usage_legacy_size) return false;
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
    return true;
}

/// Any thread. Future admissions only; does not drop live reservations. Does not auto-flip on suspend/resume.
pub export fn jsbay_engine_set_admission_class(instance_id: c_int, cls: c_int) bool {
    const class: resource_limits.AdmissionClass = switch (cls) {
        @backingInt(AdmissionClassC.foreground) => .foreground,
        @backingInt(AdmissionClassC.background) => .background,
        else => return false,
    };
    const lease = @import("runtime/instance_map.zig").beginControlPlane(@intCast(instance_id)) orelse return false;
    defer lease.end();
    lease.inst.resources.setAdmissionClass(class);
    return true;
}

pub export fn jsbay_engine_get_admission_class(instance_id: c_int, out: ?*AdmissionClassC) bool {
    const slot = out orelse return false;
    const lease = @import("runtime/instance_map.zig").beginControlPlane(@intCast(instance_id)) orelse return false;
    defer lease.end();
    slot.* = switch (lease.inst.resources.admissionClass()) {
        .foreground => .foreground,
        .background => .background,
    };
    return true;
}

/// Any thread. Returns total live instances; writes up to `cap` ids when `out_ids` is non-null.
pub export fn jsbay_engine_list(out_ids: ?[*]c_int, cap: usize) usize {
    const instance_map = @import("runtime/instance_map.zig");
    if (out_ids) |buf| return instance_map.listIds(@ptrCast(buf), cap);
    return instance_map.listIds(null, 0);
}

/// Any thread. Control-plane lease refuses teardown_pending and keeps Driver alive for the scalar copy.
pub export fn jsbay_engine_snapshot(instance_id: c_int, out: ?*InstanceSnapshotC) bool {
    const slot = out orelse return false;
    if (slot.struct_size < @sizeOf(InstanceSnapshotC)) return false;
    const instance_map = @import("runtime/instance_map.zig");
    const lease = instance_map.beginControlPlane(@intCast(instance_id)) orelse return false;
    defer lease.end();
    const inst = lease.inst;
    const ctrl = lease.ptrs.loop.controlSnapshot();
    // bit2 teardown_pending is intentionally unused: beginControlPlane refuses teardown, so it is never observable here.
    const flags = ctrl.flags;

    inst.task_mutex.lock();
    const script_queued = inst.task_queue.items.items.len;
    inst.task_mutex.unlock();

    inst.native_task_queue.mutex.lock();
    const native_queued = inst.native_task_queue.items.items.len;
    inst.native_task_queue.mutex.unlock();

    // Timer HashMap put/remove/cancelAll mutate under the instance-map registry mutex (withInstance). Sample under that lock.
    const timers_reg = instance_map.withInstanceReturn(@as(i32, @intCast(instance_id)), struct {
        pub fn call(_: @This(), sample: *instance_map.EngineInstance) ?usize {
            return sample.timers.entries.count();
        }
    }{}) orelse 0;
    const usage = inst.resources.usage();
    const owner_tid = api_value.ownerThreadId(@intCast(instance_id)) orelse 0;
    const class: AdmissionClassC = switch (inst.resources.admissionClass()) {
        .foreground => .foreground,
        .background => .background,
    };

    slot.* = .{
        .struct_size = @sizeOf(InstanceSnapshotC),
        .instance_id = instance_id,
        .generation = inst.generation,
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
    return true;
}

pub export fn jsbay_engine_is_destroyed(instance_id: c_int, generation: u64) bool {
    return @import("runtime/instance_map.zig").isDestroyed(@intCast(instance_id), generation);
}

/// Owner-thread memory snapshot. Fills zeros first; false when missing, wrong thread, or null out.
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

pub export fn jsbay_engine_get_memory_usage(instance_id: c_int, out_usage: ?*MemoryUsageC) bool {
    const out = out_usage orelse return false;
    const id: i32 = @intCast(instance_id);
    if (!api_value.isOwner(id)) return false;
    const caller_size = out.struct_size;
    if (caller_size < 4) return false;
    const snap = runtime_control.getMemoryUsage(id) orelse return false;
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
    return true;
}

/// Owner-thread forced GC. Returns false when missing or wrong thread.
pub export fn jsbay_engine_run_gc(instance_id: c_int) bool {
    const id: i32 = @intCast(instance_id);
    if (engine_thread.isBufferBorrowActive(id)) return false;
    if (!api_value.isOwner(id)) return false;
    return runtime_control.runGc(id);
}

/// Generation-scoped asynchronous GC request posted to the engine event loop. Redundant requests are debounced.
pub export fn jsbay_engine_post_gc(instance_id: c_int, generation: u64) bool {
    const id: i32 = @intCast(instance_id);
    _ = submission.postGc(id, generation) catch |err| switch (err) {
        error.InstanceNotFound,
        error.StaleGeneration,
        error.ShutdownInProgress,
        error.OutOfMemory,
        error.QueueRejected,
        => return false,
    };
    return true;
}

const engine_events = @import("runtime/engine_events.zig");

/// Owner-thread telemetry handler registration. Pass null handler to clear.
pub export fn jsbay_engine_set_event_handler(
    instance_id: c_int,
    handler: ?types.EngineEventHandler,
    user_data: ?*anyopaque,
) bool {
    const id: i32 = @intCast(instance_id);
    if (!api_value.isOwner(id)) return false;
    if (@import("runtime/instance_map.zig").getInstance(id) == null) return false;
    return engine_events.setHandler(id, handler, user_data);
}

/// Owner-thread typed asynchronous-error observer registration.
pub export fn jsbay_engine_set_error_observer(
    instance_id: c_int,
    observer: ?types.ErrorObserver,
    user_data: ?*anyopaque,
) c_int {
    const id: i32 = @intCast(instance_id);
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (@import("runtime/instance_map.zig").isTeardownPending(id) or !api_value.hasOwner(id)) return API_INSTANCE_NOT_FOUND;
    if (!api_value.isOwner(id)) return API_WRONG_THREAD;
    const lease = engine_thread.beginEval(id);
    if (!lease.allowed) {
        if (lease.failure == .out_of_memory) return API_OUT_OF_MEMORY;
        return if (@import("runtime/instance_map.zig").isTeardownPending(id) or !api_value.hasOwner(id)) API_INSTANCE_NOT_FOUND else API_WRONG_THREAD;
    }
    defer engine.finishEvalEntry(id, lease);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    if (@import("runtime/instance_map.zig").getInstance(id)) |inst| {
        if (inst.loop.lastError() != null) return API_LOOP_FAILED;
    } else return API_INSTANCE_NOT_FOUND;
    return switch (@import("runtime/promise.zig").setErrorObserver(id, observer, user_data)) {
        .applied => API_OK,
        .out_of_memory => API_OUT_OF_MEMORY,
        .unsupported => API_UNSUPPORTED,
    };
}

fn maybeFireInterrupted(id: i32) void {
    if (runtime_control.isInterruptRequested(id)) {
        engine_events.fireInterrupted(id, 0, "interrupt requested");
        return;
    }
    if (runtime_control.remainingEffectiveExecutionLimitMillis(id)) |remaining| {
        if (remaining == 0) engine_events.fireInterrupted(id, 0, "execution time limit");
    }
}

fn maybeFireMemoryLimit(id: i32, status: c_int) void {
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

fn checkedUtf8(value: Utf8) ?[]const u8 {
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

const API_OK: c_int = 0;
const API_EXCEPTION: c_int = 1;
const API_INVALID_ARGUMENT: c_int = 2;
const API_WRONG_THREAD: c_int = 3;
const API_INSTANCE_NOT_FOUND: c_int = 4;
const API_STALE_VALUE: c_int = 5;
const API_OUT_OF_MEMORY: c_int = 6;
const API_UNSUPPORTED: c_int = 7;
const API_LOOP_FAILED: c_int = 8;

const value_operation = @import("abi/value_operation.zig").Operations(Bytes, .{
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

const beginApiOp = value_operation.beginApiOp;

const beginCleanupApiOp = value_operation.beginCleanupApiOp;
const beginGenerationScopeOp = value_operation.beginGenerationScopeOp;

const apiContext = value_operation.apiContext;

/// Resolve a public handle while keeping the runtime admitted for the whole operation.  A handle lookup alone is not sufficient: a callback may ask to destroy its engine and otherwise leave the remainder of this API call with a freed context.
const ValueOp = value_operation.ValueOp;

const beginValueOp = value_operation.beginValueOp;

const PinnedValue = value_operation.PinnedValue;

const pinValue = value_operation.pinValue;

const duplicateForConsume = value_operation.duplicateForConsume;

const apiStore = value_operation.apiStore;

const apiStoreOp = value_operation.apiStoreOp;

const apiStoreScalarOp = value_operation.apiStoreScalarOp;

const drainApiJobs = value_operation.drainApiJobs;

const discardBackendResult = value_operation.discardBackendResult;

const discardBytesResult = value_operation.discardBytesResult;

const discardTypedBytecodeResult = value_operation.discardTypedBytecodeResult;

pub export fn jsbay_value_retain(value: u64, out_value: *u64) c_int {
    out_value.* = 0;
    const val = value_mod.HyperValue{ .raw = value };
    if (val.isEmpty()) return API_STALE_VALUE;
    if (val.isPrimitive()) {
        out_value.* = value;
        return API_OK;
    }
    _ = api_value.ensureInitialized(std.heap.c_allocator);
    if (!val.isHandle() and packed_api_value.isPackedHandle(value)) {
        const instance_id = packed_api_value.instanceFor(value) orelse return API_STALE_VALUE;
        if (!api_value.isOwner(instance_id)) return API_WRONG_THREAD;
        const entry = packed_api_value.get(value) orelse return API_STALE_VALUE;
        var op = switch (beginPackedCleanupOp(entry.instance_id, entry.tag, entry.ctx_addr)) {
            .status => |status| return status,
            .ok => |ok| ok,
        };
        defer op.deinit();
        out_value.* = packed_api_value.retain(value) orelse return API_OUT_OF_MEMORY;
        return API_OK;
    }
    const h = api_value.decodeHandleRef(value) orelse return API_STALE_VALUE;
    const route = api_value.fastRouteForRef(h.ref) orelse return API_STALE_VALUE;
    if (!value_operation.hasAdmissionTestHooks()) {
        if (value_operation.tryRunFastValueRetainRef(route.instance_id, route.turn_route_id, h, out_value)) |status| return status;
    }
    var op = switch (beginCleanupApiOp(route.instance_id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    if (op.shard) |shard| {
        out_value.* = api_value.retainRefInShard(shard, op.ctx, h.ref) orelse return API_OUT_OF_MEMORY;
        return API_OK;
    }
    out_value.* = api_value.retain(value) orelse return API_OUT_OF_MEMORY;
    return API_OK;
}

pub export fn jsbay_value_release(value: u64) c_int {
    const val = value_mod.HyperValue{ .raw = value };
    if (val.isEmpty()) return API_STALE_VALUE;
    if (val.isPrimitive()) return API_OK;
    _ = api_value.ensureInitialized(std.heap.c_allocator);
    if (!val.isHandle()) {
        if (host_string_values.take(value)) |entry| {
            std.heap.c_allocator.free(entry.bytes);
            return API_OK;
        }
        if (packed_api_value.isPackedHandle(value)) {
            const instance_id = packed_api_value.instanceFor(value) orelse return API_STALE_VALUE;
            if (!api_value.isOwner(instance_id)) return API_WRONG_THREAD;
            const entry = packed_api_value.get(value) orelse return API_STALE_VALUE;
            var op = switch (beginPackedCleanupOp(entry.instance_id, entry.tag, entry.ctx_addr)) {
                .status => |status| return status,
                .ok => |ok| ok,
            };
            defer op.deinit();
            return if (packed_api_value.release(value)) API_OK else API_STALE_VALUE;
        }
        return API_STALE_VALUE;
    }
    const h = api_value.decodeHandleRef(value) orelse return API_STALE_VALUE;
    const route = api_value.fastRouteForRef(h.ref) orelse return API_STALE_VALUE;
    if (!value_operation.hasAdmissionTestHooks()) {
        if (value_operation.tryRunFastValueReleaseRef(route.instance_id, route.turn_route_id, h)) |status| return status;
    }
    var op = switch (beginCleanupApiOp(route.instance_id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    if (op.shard) |shard| {
        return if (api_value.releaseRefInShard(shard, op.ctx, h.ref)) API_OK else API_STALE_VALUE;
    }
    return if (api_value.release(value)) API_OK else API_STALE_VALUE;
}

pub const BytesDeallocatorFn = ?*const fn (user_data: ?*anyopaque, bytes: ?*anyopaque, len: usize) callconv(.c) void;

// Shared validation and output-storage helpers for C value operations.
fn noEmbeddedNul(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) == null;
}

/// Host-owned UTF-8 result storage; packed-alt evaluation publishes typed packed_api_value handles.
const host_string_values = struct {
    var mutex: @import("zev").Mutex = .{};
    var map = std.AutoHashMap(u64, Entry).init(std.heap.c_allocator);
    var next: u64 = 1;
    var active_count = std.atomic.Value(usize).init(0);

    const Entry = struct {
        instance_id: i32,
        bytes: []u8,
    };

    fn put(instance_id: i32, text_bytes: []const u8) ?u64 {
        const owned = std.heap.c_allocator.dupe(u8, text_bytes) catch return null;
        mutex.lock();
        defer mutex.unlock();
        if (next == 0 or next > std.math.maxInt(i64)) {
            std.heap.c_allocator.free(owned);
            return null;
        }
        const handle = next;
        next += 1;
        map.put(handle, .{ .instance_id = instance_id, .bytes = owned }) catch {
            std.heap.c_allocator.free(owned);
            return null;
        };
        _ = active_count.fetchAdd(1, .release);
        return handle;
    }

    fn take(handle: u64) ?Entry {
        if (active_count.load(.acquire) == 0) return null;
        mutex.lock();
        defer mutex.unlock();
        const kv = map.fetchRemove(handle) orelse return null;
        _ = active_count.fetchSub(1, .release);
        return kv.value;
    }

    fn get(handle: u64) ?Entry {
        if (active_count.load(.acquire) == 0) return null;
        mutex.lock();
        defer mutex.unlock();
        return map.get(handle);
    }

    fn dropInstance(instance_id: i32) void {
        if (active_count.load(.acquire) == 0) return;
        mutex.lock();
        defer mutex.unlock();
        var to_free = std.ArrayList(u64).empty;
        defer to_free.deinit(std.heap.c_allocator);
        var it = map.iterator();
        while (it.next()) |item| {
            if (item.value_ptr.instance_id == instance_id) {
                to_free.append(std.heap.c_allocator, item.key_ptr.*) catch {};
            }
        }
        for (to_free.items) |h| {
            if (map.fetchRemove(h)) |kv| {
                _ = active_count.fetchSub(1, .release);
                std.heap.c_allocator.free(kv.value.bytes);
            }
        }
    }
};

const packedHandlesOf = value_operation.packedHandlesOf;

const PackedJsOp = value_operation.PackedJsOp;

/// Admission lease for packed-alt value ops that may execute JavaScript (mirrors beginApiOp / beginValueOp).
const PackedJsOpResult = value_operation.PackedJsOpResult;

const beginPackedJsOpMode = value_operation.beginPackedJsOpMode;

const beginPackedJsOp = value_operation.beginPackedJsOp;

const beginPackedCleanupOp = value_operation.beginPackedCleanupOp;

pub const ValueScopeCallback = ?*const fn (?*anyopaque) callconv(.c) void;

pub export fn jsbay_engine_with_generation_scope(
    instance_id: c_int,
    generation: u64,
    callback: ValueScopeCallback,
    user_data: ?*anyopaque,
) c_int {
    return generation_scope.run(value_operation, API_INVALID_ARGUMENT, API_INSTANCE_NOT_FOUND, API_OK, instance_id, generation, callback, user_data);
}

pub const jsbay_engine_destroy_generation = generation_scope.jsbay_engine_destroy_generation;

const PackedValueOp = value_operation.PackedValueOp;

/// Pin a packed handle's backend value for the op lifetime (mirrors beginValueOp for primary).
const beginPackedValueOp = value_operation.beginPackedValueOp;

const drainPackedJobs = value_operation.drainPackedJobs;

const discardPackedEvalResult = value_operation.discardPackedEvalResult;

const discardPackedBytesResult = value_operation.discardPackedBytesResult;

const discardPackedBoolResult = value_operation.discardPackedBoolResult;

const packedTagOf = value_operation.packedTagOf;

const packedNewFromResult = value_operation.packedNewFromResult;

const packedStore = value_operation.packedStore;

const packedPublish = value_operation.packedPublish;

const packedPublishBool = value_operation.packedPublishBool;

const packedPublishBytes = value_operation.packedPublishBytes;

const packedDupBytes = value_operation.packedDupBytes;

const packedInstanceReady = value_operation.packedInstanceReady;

fn isPackedOperand(handle: u64) bool {
    const val = value_mod.HyperValue{ .raw = handle };
    return packed_api_value.isPackedHandle(handle) or val.isSso();
}

threadlocal var evaluate_lookup_test_hook: ?*const fn (i32) void = null;

test "c_api: evaluate rejects an instance replaced before admission" {
    const id = @import("tests/test_helpers.zig").nextInstanceId();
    try std.testing.expect(jsbay_engine_create(id, null, null));
    const Probe = struct {
        var recreated = false;
        fn destroyOnWorker(instance_id: i32) void {
            jsbay_engine_destroy(instance_id);
        }
        fn replace(instance_id: i32) void {
            const worker = std.Thread.spawn(.{}, destroyOnWorker, .{instance_id}) catch unreachable;
            worker.join();
            recreated = jsbay_engine_create(instance_id, null, null);
        }
    };
    Probe.recreated = false;
    evaluate_lookup_test_hook = Probe.replace;
    defer evaluate_lookup_test_hook = null;
    defer if (Probe.recreated) jsbay_engine_destroy(id);
    var value: u64 = 0;
    var exception: u64 = 0;
    const status = jsbay_engine_evaluate(id, .{ .data = "1", .len = 1 }, .{ .data = "test", .len = 4 }, null, &value, &exception);
    if (status == API_OK) _ = jsbay_value_release(value);
    try std.testing.expect(Probe.recreated);
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, status);
}

fn evaluatePackedAlt(inst: *@import("runtime/instance_map.zig").EngineInstance, lease: engine_thread.EvalLease, source: []const u8, filename: []const u8, cache_requested: bool, out_value: *u64, out_exception: *u64) c_int {
    const instance_id = inst.instance_id;
    defer engine.finishEvalEntry(instance_id, lease);
    if (cache_requested) return API_UNSUPPORTED;
    if (inst.loop.lastError() != null) return API_LOOP_FAILED;
    const alt = inst.engine_handles.packed_alt;
    const tag = alt.tag;
    const handles: @import("backend_dispatch.zig").Handles = .{ .runtime_addr = alt.runtime_addr, .ctx_addr = alt.ctx_addr };
    var execution = @import("runtime/js_scheduler.zig").beginExecution(instance_id) orelse return API_INSTANCE_NOT_FOUND;
    @import("inspector/debugger.zig").noteScript(instance_id, filename, source);
    @import("inspector/debugger.zig").clearExceptionHold(instance_id);
    const result = @import("backend_dispatch.zig").evalValuePacked(tag, handles, source, filename);
    @import("runtime/js_scheduler.zig").checkpointInstanceAfterExecution(&execution);
    if (@import("runtime/instance_map.zig").isTeardownPending(instance_id)) {
        if (result.value) |v| @import("backend_dispatch.zig").timerFreeValue(tag, handles.ctx_addr, v.slice());
        if (result.exception) |e| @import("backend_dispatch.zig").timerFreeValue(tag, handles.ctx_addr, e.slice());
        return API_INSTANCE_NOT_FOUND;
    }
    if (result.out_of_memory) {
        if (result.value) |v| @import("backend_dispatch.zig").timerFreeValue(tag, handles.ctx_addr, v.slice());
        if (result.exception) |e| @import("backend_dispatch.zig").timerFreeValue(tag, handles.ctx_addr, e.slice());
        return API_OUT_OF_MEMORY;
    }
    if (result.exception) |exc| {
        const stored = packedStore(instance_id, tag, handles.ctx_addr, exc, out_exception);
        return if (stored == API_OK) 1 else stored;
    }
    if (result.value) |value| return packedStore(instance_id, tag, handles.ctx_addr, value, out_value);
    return API_OUT_OF_MEMORY;
}

pub export fn jsbay_engine_evaluate(instance_id_raw: c_int, source_arg: Utf8, filename_arg: Utf8, options: ?*const EvalOptions, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const source = checkedUtf8(source_arg) orelse return API_INVALID_ARGUMENT;
    const filename = checkedUtf8(filename_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return API_INVALID_ARGUMENT;
    var cache_dir: []const u8 = "";
    var cache_version: []const u8 = "";
    if (options) |opts| {
        if (opts.struct_size < @sizeOf(EvalOptions)) return API_INVALID_ARGUMENT;
        if (opts.out_cache_hit) |hit| hit.* = false;
        cache_dir = checkedUtf8(opts.cache_dir) orelse return API_INVALID_ARGUMENT;
        cache_version = checkedUtf8(opts.cache_version) orelse return API_INVALID_ARGUMENT;
        if (!noEmbeddedNul(cache_dir) or !noEmbeddedNul(cache_version)) return API_INVALID_ARGUMENT;
        if ((cache_dir.len == 0) != (cache_version.len == 0)) return API_INVALID_ARGUMENT;
    }
    const id: i32 = @intCast(instance_id_raw);
    const instance_map = @import("runtime/instance_map.zig");
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    const generation = instance_map.captureGeneration(id) orelse return API_INSTANCE_NOT_FOUND;
    if (builtin.is_test) if (evaluate_lookup_test_hook) |hook| hook(id);
    if (!api_value.isOwner(id)) {
        return if (instance_map.captureGeneration(id) == generation) API_WRONG_THREAD else API_INSTANCE_NOT_FOUND;
    }
    const lease = engine_thread.beginEvalForGeneration(id, generation);
    if (!lease.allowed) {
        if (instance_map.captureGeneration(id) != generation) return API_INSTANCE_NOT_FOUND;
        return switch (lease.failure) {
            .none => API_WRONG_THREAD,
            .out_of_memory => API_OUT_OF_MEMORY,
        };
    }
    const inst = instance_map.getInstance(id) orelse {
        engine.finishEvalEntry(id, lease);
        return API_INSTANCE_NOT_FOUND;
    };
    if (inst.engine_handles == .packed_alt) {
        return evaluatePackedAlt(inst, lease, source, filename, cache_dir.len != 0, out_value, out_exception);
    }
    var op = switch (value_operation.beginAdmittedApiOp(inst, lease, true)) {
        .status => |status| return status,
        .ok => |value| value,
    };
    defer op.deinit();
    @import("inspector/debugger.zig").clearExceptionHold(id);
    const result = typed_eval.evaluateForInstanceNoDrain(op.ctx, inst, source, filename, cache_dir, cache_version);
    if (!drainApiJobs(&op)) {
        if (result.value) |value| ActiveEngine.freeValue(op.ctx, value);
        if (result.exception) |exception| ActiveEngine.freeValue(op.ctx, exception);
        return API_INSTANCE_NOT_FOUND;
    }
    if (options) |opts| {
        if (opts.out_cache_hit) |hit| hit.* = result.cache_hit;
    }
    if (result.out_of_memory) {
        maybeFireMemoryLimit(id, API_OUT_OF_MEMORY);
        return API_OUT_OF_MEMORY;
    }
    if (result.exception) |exception| {
        // Time-limit / requestInterrupt both surface as JS exceptions; memory-limit OOM may also.
        maybeFireInterrupted(id);
        const stored = apiStore(id, exception, out_exception);
        return if (stored == API_OK) 1 else stored;
    }
    if (result.value) |value| return apiStore(id, value, out_value);
    maybeFireMemoryLimit(id, API_OUT_OF_MEMORY);
    return API_OUT_OF_MEMORY;
}
test "c_api: inspector startup preserves backend source collection policy" {
    const testing = std.testing;
    const debugger = @import("inspector/debugger.zig");
    const id = @import("tests/test_helpers.zig").nextInstanceId();
    try testing.expect(jsbay_engine_create(id, null, null));
    defer jsbay_engine_destroy(id);
    if (comptime !@import("build_options").inspector or !backend.supportsSourceJournal(backend.active_backend)) return error.SkipZigTest;
    var port: u16 = 0;
    if (comptime !@import("build_options").inspector_transport) {
        try testing.expect(!jsbay_engine_inspector_start(id, 0, &port));
        try testing.expectEqual(@as(u16, 0), port);
        const result = engine.evalScript(id, "42", "inspector-without-http.js");
        defer @import("tests/test_helpers.zig").freeEvalResult(result);
        try testing.expect(result.err == null);
        try testing.expectEqualStrings("42", result.result.?);
        try testing.expectEqual(@as(u64, 0), debugger.scriptIdForUrl(id, "inspector-without-http.js"));
        return;
    }
    try testing.expect(jsbay_engine_inspector_start(id, 0, &port));
    defer jsbay_engine_inspector_stop(id);
    try testing.expect(port != 0);
    const source = "globalThis.inspectorStartSource = 1;";
    const filename = "inspector-start-source.js";
    var value: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(API_OK, jsbay_engine_evaluate(id, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, null, &value, &exception));
    defer _ = jsbay_value_release(value);
    try testing.expectEqual(@as(u64, 0), exception);
    const script_id = debugger.scriptIdForUrl(id, filename);
    if (comptime backend.supportsDebugger(backend.active_backend)) {
        try testing.expect(script_id != 0);
        try testing.expectEqual(@as(u64, 0), debugger.handlerInstallThreadId(id));
    }
    try testing.expect(script_id != 0);
    const script = debugger.scriptById(id, script_id) orelse return error.MissingDebuggerSource;
    defer debugger.freeScriptInfo(script);
    try testing.expectEqualStrings(source, script.source);
}

test "c_api: evaluation and cache preserve inspector source contract" {
    const testing = std.testing;
    const debugger = @import("inspector/debugger.zig");
    const instance_map = @import("runtime/instance_map.zig");
    const id = @import("tests/test_helpers.zig").nextInstanceId();
    try testing.expect(jsbay_engine_create(id, null, null));
    defer jsbay_engine_destroy(id);
    const instance = instance_map.getInstance(id) orelse return error.MissingEngine;
    const inspector_enabled = @import("build_options").inspector;
    var attached = false;
    if (comptime inspector_enabled) {
        if (comptime !backend.supportsSourceJournal(backend.active_backend)) return error.SkipZigTest;
        if (comptime backend.active_backend != .quickjs) {
            try testing.expect(debugger.attach(id, @ptrCast(@constCast(instance.monoRuntime().?))));
            attached = true;
        }
    } else {
        try testing.expect(!debugger.attach(id, @ptrCast(@constCast(instance.monoRuntime().?))));
    }
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const directory = try temp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const requested_filename = "c-api-inspector-source.js";
    const source_url = "c-api-cache-source-url.js";
    const source = "globalThis.apiDebugRuns=(globalThis.apiDebugRuns||0)+1;apiDebugRuns\n//# sourceURL=c-api-cache-source-url.js\n<!-- ignored\n--> ignored\n";
    const effective_filename = source_url;
    var hit = false;
    var options = EvalOptions{
        .struct_size = @sizeOf(EvalOptions),
        .cache_dir = .{ .data = directory.ptr, .len = directory.len },
        .cache_version = .{ .data = "v1", .len = 2 },
        .out_cache_hit = &hit,
    };
    try testing.expectEqual(@as(u32, 0), debugger.scriptIdForUrl(id, effective_filename));
    try testing.expectEqual(@as(u32, 0), debugger.scriptIdForUrl(id, requested_filename));
    for (0..3) |index| {
        if (comptime inspector_enabled and backend.active_backend == .quickjs) {
            if (index == 1) {
                try testing.expect(debugger.attach(id, @ptrCast(@constCast(instance.monoRuntime().?))));
                attached = true;
            }
        }
        var value: u64 = 0;
        var exception: u64 = 0;
        hit = false;
        try testing.expectEqual(API_OK, jsbay_engine_evaluate(id, .{ .data = source.ptr, .len = source.len }, .{ .data = requested_filename.ptr, .len = requested_filename.len }, if (index < 2) &options else null, &value, &exception));
        defer _ = jsbay_value_release(value);
        try testing.expectEqual(@as(u64, 0), exception);
        try testing.expectEqual(@import("build_options").bytecode_cache and backend.isQuickJsApiBackend(backend.active_backend) and index == 1, hit);
        const script_id = debugger.scriptIdForUrl(id, effective_filename);
        if (comptime inspector_enabled) {
            if (!attached) {
                try testing.expectEqual(@as(u32, 0), script_id);
                continue;
            }
            try testing.expect(script_id != 0);
            const script = debugger.scriptById(id, script_id) orelse return error.MissingDebuggerSource;
            defer debugger.freeScriptInfo(script);
            try testing.expectEqualStrings(source, script.source);
            try testing.expectEqualStrings(effective_filename, script.url);
            try testing.expectEqual(@as(u32, 0), debugger.scriptIdForUrl(id, requested_filename));
        } else {
            try testing.expectEqual(@as(u32, 0), script_id);
        }
        var runs: f64 = 0;
        const ReadNum = struct {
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
        var rn = ReadNum{ .handle = value, .out = &runs };
        try testing.expectEqual(API_OK, jsbay_engine_with_turn(id, ReadNum.run, &rn));
        try testing.expectEqual(@as(f64, @floatFromInt(index + 1)), runs);
    }
}

fn valueNewJsonInternal(instance_id_raw: c_int, input_arg: Utf8, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const input = checkedUtf8(input_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(input)) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    if (packedTagOf(id) != null) {
        const ready = switch (packedInstanceReady(id)) {
            .status => |status| return status,
            .ok => |ok| ok,
        };
        var packed_js = switch (beginPackedJsOp(id, ready.tag, ready.ctx_addr)) {
            .status => |status| return status,
            .ok => |ok| ok,
        };
        defer packed_js.deinit();
        const result = @import("backend_dispatch.zig").valueNewJson(packed_js.allocator, ready.tag, ready.ctx_addr, input);
        if (!drainPackedJobs(&packed_js)) {
            discardPackedEvalResult(ready.tag, ready.ctx_addr, result);
            return API_INSTANCE_NOT_FOUND;
        }
        return packedPublish(id, ready.tag, ready.ctx_addr, result, out_value, out_exception);
    }
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |value| value,
    };
    defer op.deinit();
    const result = api_backend.parseJson(op.allocator, op.ctx, input);
    if (!drainApiJobs(&op)) {
        discardBackendResult(op.ctx, result);
        return API_INSTANCE_NOT_FOUND;
    }
    return switch (result) {
        .ok => |val| apiStore(id, val, out_value),
        .exception => |exception| {
            const stored = apiStore(id, exception, out_exception);
            return if (stored == API_OK) 1 else stored;
        },
        .out_of_memory => API_OUT_OF_MEMORY,
    };
}
fn valueNewErrorInternal(instance_id_raw: c_int, message_arg: Utf8, out_value: *u64) c_int {
    out_value.* = 0;
    const message = checkedUtf8(message_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(message)) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    if (packedTagOf(id) != null) {
        const ready = switch (packedInstanceReady(id)) {
            .status => |status| return status,
            .ok => |ok| ok,
        };
        var packed_js = switch (beginPackedJsOp(id, ready.tag, ready.ctx_addr)) {
            .status => |status| return status,
            .ok => |ok| ok,
        };
        defer packed_js.deinit();
        const result = @import("backend_dispatch.zig").valueNewError(ready.tag, ready.ctx_addr, message);
        if (!drainPackedJobs(&packed_js)) {
            discardPackedEvalResult(ready.tag, ready.ctx_addr, result);
            return API_INSTANCE_NOT_FOUND;
        }
        return packedNewFromResult(id, result, ready.tag, ready.ctx_addr, out_value);
    }
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |value| value,
    };
    defer op.deinit();
    const result = api_backend.newError(op.ctx, message);
    return switch (result) {
        .ok => |val| apiStore(id, val, out_value),
        .exception => |exception| {
            // Constructors report an internal failure as a non-exception status; no out_exception exists on this API surface.
            ActiveEngine.freeValue(op.ctx, exception);
            return API_OUT_OF_MEMORY;
        },
        .out_of_memory => API_OUT_OF_MEMORY,
    };
}
pub export fn jsbay_free_utf16(text: Utf16Buffer) void {
    if (text.data) |data| std.heap.c_allocator.free(data[0..text.len]);
}
pub export fn jsbay_free_bytes(bytes: Bytes) void {
    if (bytes.data) |data| std.heap.c_allocator.free(data[0..bytes.len]);
}

test "c_api: local_set key allocation failure clears outputs cleanly" {
    const id = @import("tests/test_helpers.zig").nextInstanceId();
    try std.testing.expect(jsbay_engine_create(id, null, null));
    defer jsbay_engine_destroy(id);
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
    try std.testing.expectEqual(API_OK, jsbay_engine_with_turn(id, Ctx.run, &ctx));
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
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return;
    const id = @import("tests/test_helpers.zig").nextInstanceId();
    const m = backend.ActiveEngineModule;
    bind_oom_finalize_count.store(0, .seq_cst);
    try std.testing.expect(jsbay_engine_create(id, null, null));
    defer jsbay_engine_destroy(id);
    try std.testing.expect(jsbay_engine_set_memory_limit(id, 1));
    defer _ = jsbay_engine_set_memory_limit(id, 0);
    var held: [128]u64 = @splat(0);
    var count: usize = 0;
    while (count < held.len) : (count += 1) {
        var out: u64 = 99;
        var exception: u64 = 98;
        var name: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&name, "bind_oom_{d}", .{count});
        const status = jsbay_engine_bind_local(id, .{ .data = text.ptr, .len = text.len }, &bindOomCallback, null, &bindOomFinalize, &out, &exception);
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
        try std.testing.expect(jsbay_engine_set_memory_limit(id, 0));
        var recovered: u64 = 0;
        exception = 0;
        try std.testing.expectEqual(API_OK, jsbay_engine_evaluate(id, .{ .data = "6*7", .len = 3 }, .{ .data = "bind.js", .len = 7 }, null, &recovered, &exception));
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
        try std.testing.expectEqual(API_OK, jsbay_engine_with_turn(id, ReadRecovered.run, &rr));
        try std.testing.expectEqual(@as(f64, 42), number);
        try std.testing.expectEqual(API_OK, jsbay_value_release(recovered));
        return;
    }
    return error.NoOom;
}

fn engineBindInternal(instance_id_raw: c_int, name_arg: Utf8, callback: ?api_bind.Callback, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, out_function: *u64, out_exception: *u64) c_int {
    out_function.* = 0;
    out_exception.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !noEmbeddedNul(name)) return API_INVALID_ARGUMENT;
    const cb = callback orelse return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    var op = switch (beginApiOp(id)) {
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

pub export fn jsbay_engine_bind_local(instance_id_raw: c_int, name_arg: Utf8, callback: ?api_bind.LocalCallback, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, out_function: *u64, out_exception: *u64) c_int {
    out_function.* = 0;
    out_exception.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !noEmbeddedNul(name)) return API_INVALID_ARGUMENT;
    const cb = callback orelse return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const installed = api_bind.installLocal(op.allocator, id, op.ctx, name, cb, user_data, finalize);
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

pub export fn jsbay_engine_bind_local_f64(instance_id_raw: c_int, name_arg: Utf8, callback: ?api_bind.LocalF64Callback, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, out_function: *u64, out_exception: *u64) c_int {
    out_function.* = 0;
    out_exception.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !noEmbeddedNul(name)) return API_INVALID_ARGUMENT;
    const cb = callback orelse return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const installed = api_bind.installLocalF64(op.allocator, id, op.ctx, name, cb, user_data, finalize);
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

fn runScopeOrTurn(instance_id: c_int, as_turn: bool, callback: ?local_scope.LocalScopeCallback, user_data: ?*anyopaque) c_int {
    const cb = callback orelse return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    var op = switch (beginCleanupApiOp(id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    return if (as_turn)
        value_operation.runWithTurn(&op, cb, user_data)
    else
        value_operation.runWithLocalScope(&op, cb, user_data);
}

pub export fn jsbay_engine_with_local_scope(instance_id: c_int, callback: ?local_scope.LocalScopeCallback, user_data: ?*anyopaque) c_int {
    if (!value_operation.hasAdmissionTestHooks()) {
        const cb = callback orelse return API_INVALID_ARGUMENT;
        if (value_operation.tryRunFastScopeOrTurn(@intCast(instance_id), false, cb, user_data)) |status| {
            return status;
        }
    }
    return runScopeOrTurn(instance_id, false, callback, user_data);
}

pub export fn jsbay_engine_with_turn(instance_id: c_int, callback: ?local_scope.LocalScopeCallback, user_data: ?*anyopaque) c_int {
    if (!value_operation.hasAdmissionTestHooks()) {
        const cb = callback orelse return API_INVALID_ARGUMENT;
        if (value_operation.tryRunFastScopeOrTurn(@intCast(instance_id), true, cb, user_data)) |status| {
            return status;
        }
    }
    return runScopeOrTurn(instance_id, true, callback, user_data);
}

fn mapScopeError(err: local_scope.ScopeError) c_int {
    return switch (err) {
        error.Exception => API_EXCEPTION,
        error.InvalidArgument => API_INVALID_ARGUMENT,
        error.WrongThread => API_WRONG_THREAD,
        error.InstanceNotFound => API_INSTANCE_NOT_FOUND,
        error.StaleValue => API_STALE_VALUE,
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.Unsupported => API_UNSUPPORTED,
        error.LoopFailed => API_LOOP_FAILED,
    };
}

pub export fn jsbay_scope_mark(scope: u64, out_mark: *u64) c_int {
    local_scope.scopeMark(scope, out_mark) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_scope_rewind(scope: u64, mark: u64) c_int {
    local_scope.scopeRewind(scope, mark) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_scope_escape(scope: u64, value: u64, out_escaped: *u64) c_int {
    local_scope.scopeEscape(scope, value, out_escaped) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_import(scope: u64, value: u64, out_local: *u64) c_int {
    local_scope.localImport(scope, value, out_local) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_retain(scope: u64, value: u64, out_value: *u64) c_int {
    local_scope.localRetain(scope, value, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_global(scope: u64, out_global: *u64) c_int {
    local_scope.localGlobal(scope, out_global) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_evaluate(scope: u64, source_arg: Utf8, filename_arg: Utf8, options: ?*const EvalOptions, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const source = checkedUtf8(source_arg) orelse return API_INVALID_ARGUMENT;
    const filename = checkedUtf8(filename_arg) orelse return API_INVALID_ARGUMENT;
    var cache_dir: []const u8 = "";
    var cache_version: []const u8 = "";
    var out_cache_hit: ?*bool = null;
    if (options) |opts| {
        if (opts.struct_size < @sizeOf(EvalOptions)) return API_INVALID_ARGUMENT;
        if (opts.out_cache_hit) |hit| hit.* = false;
        out_cache_hit = opts.out_cache_hit;
        cache_dir = checkedUtf8(opts.cache_dir) orelse return API_INVALID_ARGUMENT;
        cache_version = checkedUtf8(opts.cache_version) orelse return API_INVALID_ARGUMENT;
    }
    local_scope.localEvaluate(scope, source, filename, cache_dir, cache_version, out_cache_hit, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_object(scope: u64, out_object: *u64) c_int {
    local_scope.localNewObject(scope, out_object) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_array(scope: u64, out_array: *u64) c_int {
    local_scope.localNewArray(scope, out_array) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_string(scope: u64, input_arg: Utf8, out_local: *u64) c_int {
    out_local.* = 0;
    const bytes = checkedUtf8(input_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localNewString(scope, bytes, out_local) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_string_utf16(scope: u64, input: Utf16, out_local: *u64) c_int {
    local_scope.localNewStringUtf16(scope, input.data, input.len, out_local) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_error(scope: u64, message_arg: Utf8, out_local: *u64) c_int {
    out_local.* = 0;
    const msg = checkedUtf8(message_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localNewError(scope, msg, out_local) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_type(scope: u64, value: u64, out_kind: *c_int) c_int {
    local_scope.localType(scope, value, out_kind) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_bool(scope: u64, value: u64, out_value: *bool) c_int {
    local_scope.localToBool(scope, value, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_number(scope: u64, value: u64, out_value: *f64) c_int {
    local_scope.localToNumber(scope, value, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_utf8_into(scope: u64, value: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    local_scope.localToUtf8Into(scope, value, dst, capacity, out_len, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_utf16(scope: u64, value: u64, out_text: *Utf16Buffer, out_exception: *u64) c_int {
    local_scope.localToUtf16(std.heap.c_allocator, scope, value, &out_text.data, &out_text.len, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_key_create(instance_id_raw: c_int, name_arg: Utf8, out_key: *u64) c_int {
    out_key.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(name)) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    var op = switch (beginCleanupApiOp(id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const inst = op.inst orelse return API_INSTANCE_NOT_FOUND;
    const table = property_keys.ensureTableForInstance(inst) orelse return API_OUT_OF_MEMORY;
    out_key.* = property_keys.createKey(table, op.ctx, name) catch |err| switch (err) {
        error.Unsupported => return API_UNSUPPORTED,
        error.OutOfMemory => return API_OUT_OF_MEMORY,
    };
    return API_OK;
}

pub export fn jsbay_key_release(key: u64) c_int {
    const meta = property_keys.resolveMetadata(key) orelse return API_STALE_VALUE;
    var op = switch (beginCleanupApiOp(meta.instance_id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const inst = op.inst orelse return API_INSTANCE_NOT_FOUND;
    const table = property_keys.tableFromOpaque(inst.property_keys) orelse return API_STALE_VALUE;
    return if (property_keys.releaseInTable(table, op.ctx, key)) API_OK else API_STALE_VALUE;
}

pub export fn jsbay_local_get_key(scope: u64, object: u64, key: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localGetKey(scope, object, key, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_set_key(scope: u64, object: u64, key: u64, value: u64, out_exception: *u64) c_int {
    local_scope.localSetKey(scope, object, key, value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_has_key(scope: u64, object: u64, key: u64, out_has: *bool, out_exception: *u64) c_int {
    local_scope.localHasKey(scope, object, key, out_has, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_delete_key(scope: u64, object: u64, key: u64, out_deleted: *bool, out_exception: *u64) c_int {
    local_scope.localDeleteKey(scope, object, key, out_deleted, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_get(scope: u64, object: u64, key_arg: Utf8, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const key = checkedUtf8(key_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localGet(scope, object, key, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_set(scope: u64, object: u64, key_arg: Utf8, value: u64, out_exception: *u64) c_int {
    out_exception.* = 0;
    const key = checkedUtf8(key_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localSet(scope, object, key, value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_has(scope: u64, object: u64, key_arg: Utf8, out_has: *bool, out_exception: *u64) c_int {
    out_has.* = false;
    out_exception.* = 0;
    const key = checkedUtf8(key_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localHas(scope, object, key, out_has, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_delete(scope: u64, object: u64, key_arg: Utf8, out_deleted: *bool, out_exception: *u64) c_int {
    out_deleted.* = false;
    out_exception.* = 0;
    const key = checkedUtf8(key_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localDelete(scope, object, key, out_deleted, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_keys(scope: u64, object: u64, out_array: *u64, out_exception: *u64) c_int {
    local_scope.localKeys(scope, object, out_array, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_instance_of(scope: u64, value: u64, constructor: u64, out_result: *bool, out_exception: *u64) c_int {
    local_scope.localInstanceOf(scope, value, constructor, out_result, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_get_index(scope: u64, object: u64, index: u32, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localGetIndex(scope, object, index, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_set_index(scope: u64, object: u64, index: u32, value: u64, out_exception: *u64) c_int {
    local_scope.localSetIndex(scope, object, index, value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call(scope: u64, function: u64, this_value: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCall(scope, function, this_value, args, argc, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_with_flags(scope: u64, function: u64, this_value: u64, args: ?[*]const u64, argc: usize, call_flags: u32, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallWithBehaviorFlags(scope, function, this_value, args, argc, call_flags, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_0(scope: u64, function: u64, this_value: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(0, scope, function, this_value, .{}, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_1(scope: u64, function: u64, this_value: u64, a0: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(1, scope, function, this_value, .{a0}, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_2(scope: u64, function: u64, this_value: u64, a0: u64, a1: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(2, scope, function, this_value, .{ a0, a1 }, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_3(scope: u64, function: u64, this_value: u64, a0: u64, a1: u64, a2: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(3, scope, function, this_value, .{ a0, a1, a2 }, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_4(scope: u64, function: u64, this_value: u64, a0: u64, a1: u64, a2: u64, a3: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(4, scope, function, this_value, .{ a0, a1, a2, a3 }, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_construct(scope: u64, function: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localConstruct(scope, function, args, argc, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_json(scope: u64, input_arg: Utf8, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const input = checkedUtf8(input_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localNewJson(scope, input, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_json_into(scope: u64, value: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    local_scope.localToJsonInto(scope, value, dst, capacity, out_len, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_array_buffer(scope: u64, data: ?[*]const u8, len: usize, out_value: *u64) c_int {
    local_scope.localNewArrayBuffer(scope, data, len, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_array_buffer_no_copy(
    scope: u64,
    bytes: ?*anyopaque,
    len: usize,
    deallocator: BytesDeallocatorFn,
    user_data: ?*anyopaque,
    out_value: *u64,
) c_int {
    local_scope.localNewArrayBufferNoCopy(scope, bytes, len, deallocator, user_data, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_copy_buffer_into(scope: u64, value: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    local_scope.localCopyBufferInto(scope, value, dst, capacity, out_len, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_record_call_f64(
    scope: u64,
    function: u64,
    this_value: u64,
    keys: ?[*]const u64,
    values: ?[*]const f64,
    field_count: usize,
    call_flags: u32,
    out_value: *f64,
    out_exception: *u64,
) c_int {
    fused_calls.localRecordCallF64(scope, function, this_value, keys, values, field_count, call_flags, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_record_call_many_f64(
    scope: u64,
    function: u64,
    this_value: u64,
    keys: ?[*]const u64,
    field_count: usize,
    values: ?[*]const f64,
    run_count: usize,
    f64_stride: usize,
    call_flags: u32,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    fused_calls.localRecordCallManyF64(scope, function, this_value, keys, field_count, values, run_count, f64_stride, call_flags, out_last, out_completed, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_many_f64(
    scope: u64,
    function: u64,
    this_value: u64,
    args: ?[*]const f64,
    call_count: usize,
    argc_per_call: usize,
    call_flags: u32,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    fused_calls.localCallManyF64(scope, function, this_value, args, call_count, argc_per_call, call_flags, out_last, out_completed, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_with_buffer_bytes(scope: u64, value: u64, callback: local_scope.LocalBufferBorrowFn, user_data: ?*anyopaque, out_exception: *u64) c_int {
    return local_scope.localWithBufferBytes(scope, value, callback, user_data, out_exception) catch |err| return mapScopeError(err);
}

pub const NativeSyncStart = *const fn (i32, ?*anyopaque, u64, u64, usize, ?[*]const u64) callconv(.c) void;

const SyncBinding = struct {
    start: NativeSyncStart,
    user_data: ?*anyopaque,
    finalize: ?api_bind.Finalize,
    timeout_ms: u64,
};

fn syncBindingFinalize(data: ?*anyopaque) callconv(.c) void {
    const binding: *SyncBinding = @ptrCast(@alignCast(data orelse return));
    if (binding.finalize) |finalize| finalize(binding.user_data);
    std.heap.c_allocator.destroy(binding);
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

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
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
        if (ActiveEngine.jsIsException(val)) return API_OUT_OF_MEMORY;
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

fn syncTrampoline(instance_id: i32, data: ?*anyopaque, this_value: u64, argc: usize, args: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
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
    if (shutdown_cancelled or runtime_control.isInterruptRequested(instance_id) or runtime_control.isStopRequested(instance_id)) {
        native_sync.cancel(started.id);
    } else {
        binding.start(instance_id, binding.user_data, started.id, this_value, argc, args);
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
pub export fn jsbay_engine_bind_sync(instance_id_raw: c_int, name_arg: Utf8, start: ?NativeSyncStart, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, timeout_ms: u64, out_function: *u64, out_exception: *u64) c_int {
    out_function.* = 0;
    out_exception.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !noEmbeddedNul(name) or timeout_ms == 0) return API_INVALID_ARGUMENT;
    const start_fn = start orelse return API_INVALID_ARGUMENT;
    const binding = std.heap.c_allocator.create(SyncBinding) catch return API_OUT_OF_MEMORY;
    binding.* = .{ .start = start_fn, .user_data = user_data, .finalize = finalize, .timeout_ms = timeout_ms };
    const status = engineBindInternal(instance_id_raw, name_arg, &syncTrampoline, binding, &syncBindingFinalize, out_function, out_exception);
    if (status != API_OK) std.heap.c_allocator.destroy(binding);
    return status;
}

pub const SyncPayloadKindC = enum(c_int) {
    utf8_string = 0,
    bytes = 1,
    json = 2,
    _,
};

/// Typed data-only completion. Safe on a non-owner thread. Never enters a VM. Kind is required (no JSON-only alias).
pub export fn jsbay_sync_complete(request_id: u64, outcome_status: c_int, kind_raw: c_int, data_arg: Utf8) c_int {
    const data = checkedUtf8(data_arg) orelse return API_INVALID_ARGUMENT;
    const kind: native_sync.PayloadKind = switch (kind_raw) {
        @backingInt(SyncPayloadKindC.utf8_string) => .utf8_string,
        @backingInt(SyncPayloadKindC.bytes) => .bytes,
        @backingInt(SyncPayloadKindC.json) => .json,
        else => return API_INVALID_ARGUMENT,
    };
    const outcome: native_sync.Outcome = switch (outcome_status) {
        API_OK => .ok,
        API_EXCEPTION => .exception,
        else => return API_INVALID_ARGUMENT,
    };
    // UTF8_STRING and JSON always require valid UTF-8. BYTES+OK is opaque; EXCEPTION is always a UTF-8 error message.
    const needs_utf8 = kind != .bytes or outcome == .exception;
    if (needs_utf8 and !std.unicode.utf8ValidateSlice(data)) return API_INVALID_ARGUMENT;
    return switch (native_sync.complete(request_id, outcome, kind, data)) {
        .ok => API_OK,
        .stale => API_STALE_VALUE,
        .out_of_memory => API_OUT_OF_MEMORY,
    };
}

pub const AsyncPayloadKindC = enum(c_int) {
    utf8_string = 0,
    bytes = 1,
    json = 2,
    undefined = 3,
    _,
};

/// Create a Promise associated with one native completion request. Owner thread only.
pub export fn jsbay_promise_create(instance_id_raw: c_int, out_request_id: ?*u64, out_promise: ?*u64, out_exception: ?*u64) c_int {
    if (out_request_id) |request| request.* = 0;
    if (out_promise) |value| value.* = 0;
    if (out_exception) |exception| exception.* = 0;
    const request_id = out_request_id orelse return API_INVALID_ARGUMENT;
    const promise_handle = out_promise orelse return API_INVALID_ARGUMENT;
    if (out_exception == null) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    if (packedTagOf(id) != null) return API_UNSUPPORTED;
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |value| value,
    };
    defer op.deinit();
    switch (api_async.create(types.InstanceId.fromInt(id))) {
        .status => |status| return status,
        .ok => |created| {
            request_id.* = created.request_id;
            promise_handle.* = created.promise;
            return API_OK;
        },
    }
}

/// Settle a pending native Promise with an owner-thread Value. The value is borrowed.
pub export fn jsbay_promise_settle(request_id: u64, outcome_status: c_int, value: u64) c_int {
    const outcome: api_async.Outcome = switch (outcome_status) {
        API_OK => .ok,
        API_EXCEPTION => .exception,
        else => return API_INVALID_ARGUMENT,
    };
    const instance_id = api_async.instanceFor(request_id) orelse return API_STALE_VALUE;
    var op = switch (beginApiOp(instance_id.toInt())) {
        .status => |status| return status,
        .ok => |value_op| value_op,
    };
    defer op.deinit();
    if (packed_api_value.isPackedHandle(value)) return API_INVALID_ARGUMENT;
    return api_async.settle(request_id, outcome, value);
}

/// Copy a typed result and queue its Promise settlement on the owning JavaScript thread. Safe on any thread.
pub export fn jsbay_async_complete(request_id: u64, outcome_status: c_int, kind_raw: c_int, data_arg: Utf8) c_int {
    const data = checkedUtf8(data_arg) orelse return API_INVALID_ARGUMENT;
    const outcome: api_async.Outcome = switch (outcome_status) {
        API_OK => .ok,
        API_EXCEPTION => .exception,
        else => return API_INVALID_ARGUMENT,
    };
    const kind: api_async.PayloadKind = switch (kind_raw) {
        @backingInt(AsyncPayloadKindC.utf8_string) => .utf8_string,
        @backingInt(AsyncPayloadKindC.bytes) => .bytes,
        @backingInt(AsyncPayloadKindC.json) => .json,
        @backingInt(AsyncPayloadKindC.undefined) => .undefined,
        else => return API_INVALID_ARGUMENT,
    };
    return api_async.complete(request_id, outcome, kind, data);
}

/// Queue rejection with a neutral cancellation Error. Safe on any thread.
pub export fn jsbay_async_cancel(request_id: u64) c_int {
    return api_async.cancel(request_id);
}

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

pub export fn jsbay_engine_compile_bytecode(
    instance_id: c_int,
    source_arg: Utf8,
    filename_arg: Utf8,
    out_bytes: *Bytes,
    out_exception: *u64,
) c_int {
    out_bytes.* = .{ .data = null, .len = 0 };
    out_exception.* = 0;
    const source = checkedUtf8(source_arg) orelse return API_INVALID_ARGUMENT;
    const filename = checkedUtf8(filename_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id);
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const result = typed_bytecode.compile(op.ctx, source, filename);
    if (!drainApiJobs(&op)) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_INSTANCE_NOT_FOUND;
    }
    if (result.out_of_memory) return API_OUT_OF_MEMORY;
    if (result.unsupported) return API_UNSUPPORTED;
    if (result.invalid_argument) return API_INVALID_ARGUMENT;
    if (result.exception) |exception| {
        const stored = apiStore(id, exception, out_exception);
        return if (stored == API_OK) API_EXCEPTION else stored;
    }
    const bytes = result.bytes orelse return API_OUT_OF_MEMORY;
    out_bytes.* = .{ .data = bytes.ptr, .len = bytes.len };
    return API_OK;
}

pub export fn jsbay_engine_run_bytecode(
    instance_id: c_int,
    bytes: ?[*]const u8,
    bytes_len: usize,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const input: []const u8 = if (bytes) |ptr| ptr[0..bytes_len] else if (bytes_len == 0) "" else return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id);
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const result = typed_bytecode.run(op.ctx, input);
    if (!drainApiJobs(&op)) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_INSTANCE_NOT_FOUND;
    }
    if (result.out_of_memory) return API_OUT_OF_MEMORY;
    if (result.unsupported) return API_UNSUPPORTED;
    if (result.invalid_argument) return API_INVALID_ARGUMENT;
    if (result.exception) |exception| {
        const stored = apiStore(id, exception, out_exception);
        return if (stored == API_OK) API_EXCEPTION else stored;
    }
    return apiStore(id, result.value orelse return API_OUT_OF_MEMORY, out_value);
}

// ---------------------------------------------------------------------------
// Engine thread, host callbacks, and pointer+length eval.
// ---------------------------------------------------------------------------

fn bytesOf(ptr: [*]const u8, len: usize) []const u8 {
    if (len == 0) return "";
    return ptr[0..len];
}

fn testThreadId(instance_id: c_int) u64 {
    return engine_thread.threadId(@intCast(instance_id));
}

fn testThreadPost(
    instance_id: c_int,
    src: [*]const u8,
    src_len: usize,
    filename: [*]const u8,
    filename_len: usize,
) u64 {
    return engine_thread.postScript(
        @intCast(instance_id),
        bytesOf(src, src_len),
        bytesOf(filename, filename_len),
    );
}

fn testThreadWait(
    instance_id: c_int,
    job_id: u64,
    timeout_ms: u64,
    out_result: *?[*:0]u8,
    out_error: *?[*:0]u8,
) c_int {
    return engine_thread.waitJob(@intCast(instance_id), job_id, timeout_ms, out_result, out_error);
}

fn testThreadBarrier(instance_id: c_int, timeout_ms: u64) c_int {
    return engine_thread.barrier(@intCast(instance_id), timeout_ms);
}

fn testThreadRun(
    instance_id: c_int,
    src: [*]const u8,
    src_len: usize,
    filename: [*]const u8,
    filename_len: usize,
    timeout_ms: u64,
    out_result: *?[*:0]u8,
    out_error: *?[*:0]u8,
) c_int {
    return engine_thread.runScript(
        @intCast(instance_id),
        bytesOf(src, src_len),
        bytesOf(filename, filename_len),
        timeout_ms,
        out_result,
        out_error,
    );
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
