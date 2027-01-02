//! JS Bay: Cross-engine JS runtime abstraction layer.
//!
//! Provides a unified API for embedding JavaScript engines (QuickJS, QuickJS-NG, JavaScriptCore, Escargot, Hermes, JSVM, and V8) with an event loop, timers, and console support. Host apps build on top of this.

const std = @import("std");
const builtin = @import("builtin");

fn freestandingLogFn(
    comptime _: std.log.Level,
    comptime _: @EnumLiteral(),
    comptime _: []const u8,
    _: anytype,
) void {}

pub const std_options: std.Options = if (builtin.os.tag == .freestanding) .{
    .page_size_min = 4096,
    .page_size_max = 4096,
    .logFn = freestandingLogFn,
} else .{};

extern "c" fn jsbay_platform_panic(msg_ptr: [*]const u8, msg_len: usize) noreturn;

fn freestandingPanic(msg: []const u8, _: ?usize) noreturn {
    jsbay_platform_panic(msg.ptr, msg.len);
}

pub const panic = if (builtin.os.tag == .freestanding)
    std.debug.FullPanic(freestandingPanic)
else switch (builtin.zig_backend) {
    .stage2_loongarch, .stage2_powerpc, .stage2_riscv64 => std.debug.simple_panic,
    else => std.debug.FullPanic(std.debug.defaultPanic),
};

const backend_mod = @import("backend.zig");

pub const types = @import("types.zig");
pub const value = @import("value/root.zig");
const c_api_impl = @import("c_api.zig");
pub const backend = backend_mod;
// Generic host->JS dispatch helpers. The driver owns execution; this surface only submits or cancels work.
const dispatch_impl = @import("runtime/dispatch.zig");
pub const dispatch = struct {
    pub const NativeTask = dispatch_impl.NativeTask;
    pub const InstanceToken = dispatch_impl.InstanceToken;
    pub const DispatchArg = dispatch_impl.DispatchArg;
    pub const postTask = dispatch_impl.postTask;
    pub const captureInstanceToken = dispatch_impl.captureInstanceToken;
    pub const postTaskWithToken = dispatch_impl.postTaskWithToken;
    pub const callGlobalRetained = dispatch_impl.callGlobalRetained;
    pub const callGlobalRetainedArgs = dispatch_impl.callGlobalRetainedArgs;
    pub const emitGlobal = dispatch_impl.emitGlobal;
    pub const releaseTasksForOwner = dispatch_impl.releaseTasksForOwner;
    pub const isRunningTaskForOwner = dispatch_impl.isRunningTaskForOwner;
};
// Stable host-facing bridge helpers layered on top of dispatch.
pub const host = @import("runtime/host.zig");
// Backend-neutral retained callback/listener support.
pub const listeners = @import("runtime/listeners.zig");
// Typed reference lifecycle (Local/Global/Weak/Scope/StackFrameScope).
pub const reference = @import("value/reference.zig");
// Zero-C-ABI typed Zig local scope surface backed directly by LocalFrame.
pub const scope = @import("zig_scope.zig");
// Promise creation / resolution from native code (async boundary helpers).
pub const promise = @import("runtime/promise.zig");
// External values: wrap a raw native pointer as an opaque JS value.
pub const external = @import("value/external.zig");
// Pre-interned property keys (atoms) for fast repeated property access.
pub const atoms = @import("value/atoms.zig");
// Structured JS error inspection/creation (typed errors, stack, name, message).
pub const errors = @import("value/errors.zig");
// Bytecode cache (QuickJS): compile once, serialize, run later.
pub const bytecode = @import("script/bytecode.zig");
// ThreadsafeFunction: call a pinned JS function from any thread. The driver delivers queued calls.
const tsfn_impl = @import("runtime/tsfn.zig");
pub const tsfn = struct {
    pub const TsfnHandle = tsfn_impl.TsfnHandle;
    pub const acquire = tsfn_impl.acquire;
    pub const call = tsfn_impl.call;
    pub const release = tsfn_impl.release;
};
// Runtime control: interrupt, execution time limit, GC, memory usage.
pub const runtime_control = @import("runtime/runtime_control.zig");
// Zero-copy ArrayBuffer / Uint8Array over a native-owned byte slice.
pub const buffers = @import("value/buffers.zig");
// CommonJS-style require() over the same ModuleLoader ABI as ES modules.
pub const cjs = @import("script/cjs.zig");
// Attach native finalizer callbacks to arbitrary JS objects.
pub const weakcb = @import("value/weakcb.zig");
// Host-side Symbol and Symbol.for. Unique symbols compare unequal; registry symbols match JS Symbol.for(key).
pub const symbol = @import("value/symbol.zig");
// Arbitrary-name host property trap.
pub const host_object = @import("value/host_object.zig");
// QuickJS-only embedding helpers used by consumers that host QuickJS directly.
pub const quickjs_host = if (backend_mod.active_traits.uses_quickjs_c_api) @import("backend/quickjs/host.zig") else struct {};
/// Raw QuickJS C declarations for the selected QuickJS-family backend.
///
/// This is intentionally unavailable on JSC builds: `qjs` is an empty type there, so attempting to use a QuickJS declaration fails at compile time.
pub const qjs = if (backend_mod.active_traits.uses_quickjs_c_api)
    backend_mod.ActiveEngineModule.qjs
else
    struct {};
// Backend-agnostic callable host object support. Each backend file mirrors the public surface (HandleData / create / createWithMethods / setMethod / setStringProp / setIntProp / getOpaque / getClassId) so cross-backend consumer code can stay unchanged.
pub const native_handle = switch (backend_mod.active_backend) {
    .quickjs, .quickjs_ng => @import("value/native_handle.zig"),
    .jsc => @import("backend/jsc/native_handle.zig"),
    .v8 => @import("backend/v8/native_handle.zig"),
    .jsvm => @import("backend/jsvm/native_handle.zig"),
    .escargot, .hermes => struct {},
};
// Chrome DevTools Protocol inspector: start/stop an attach-ready debugger endpoint glued to the transport + console tap machinery.
pub const inspector = @import("inspector/root.zig");
// JSC-only: expose JavaScriptCore's built-in WebKit Inspector so Safari's Develop menu can attach with full breakpoint/stepping. Under QJS this is a struct{} placeholder — the parallel CDP inspector above handles QJS.
pub const jsc_remote_inspector = if (backend_mod.active_traits.supports_jsc_remote_inspector)
    @import("backend/jsc/remote_inspector.zig")
else
    struct {};
// Block the JS thread until a JS Promise settles, pumping microtasks + timers.
pub const async_bridge = @import("runtime/async_bridge.zig");
// Branchless bit-matrix router using hardware ctz instructions for single-cycle dispatch.
pub const bit_matrix = @import("runtime/bit_matrix.zig");
// SIMD-accelerated Unicode transcoding and validation.
pub const simd_utf = @import("simd_utf");
/// Stable Zig access to the installed typed C ABI.  Keep implementation-only helpers in c_api.zig private to the package: importing this module must not expose test-only string-evaluation or fault-injection helpers.
pub const c_api = struct {
    pub const Utf8 = c_api_impl.Utf8;
    pub const Utf16 = c_api_impl.Utf16;
    pub const Utf16Buffer = c_api_impl.Utf16Buffer;
    pub const Bytes = c_api_impl.Bytes;
    pub const EvalOptions = c_api_impl.EvalOptions;
    pub const VersionInfo = c_api_impl.VersionInfo;
    pub const BackendC = c_api_impl.BackendC;
    pub const CapabilityFlags = c_api_impl.CapabilityFlags;
    pub const EngineCapabilitiesC = c_api_impl.EngineCapabilitiesC;
    pub const MemoryUsageC = c_api_impl.MemoryUsageC;
    pub const Callback = @import("abi/api_bind.zig").Callback;
    pub const Finalize = @import("abi/api_bind.zig").Finalize;
    pub const NativeSyncStart = c_api_impl.NativeSyncStart;
    pub const LoopTask = c_api_impl.LoopTask;
    pub const LoopSchedule = c_api_impl.LoopSchedule;
    pub const LoopCancel = c_api_impl.LoopCancel;
    pub const LogHandler = @import("types.zig").LogHandler;
    pub const bridge_atoms = @import("abi/bridge_atoms.zig");

    pub const ResourceLimitsC = c_api_impl.ResourceLimitsC;
    pub const ResourceUsageC = c_api_impl.ResourceUsageC;
    pub const ResourceGlobalUsageC = c_api_impl.ResourceGlobalUsageC;
    pub const AdmissionClassC = c_api_impl.AdmissionClassC;
    pub const InstanceSnapshotC = c_api_impl.InstanceSnapshotC;
    pub const SyncPayloadKindC = c_api_impl.SyncPayloadKindC;
    pub const jsbay_engine_version = c_api_impl.jsbay_engine_version;
    pub const jsbay_engine_create = c_api_impl.jsbay_engine_create;
    pub const jsbay_engine_destroy = c_api_impl.jsbay_engine_destroy;
    pub const jsbay_engine_with_access = c_api_impl.jsbay_engine_with_access;
    pub const EngineAccessCallback = c_api_impl.EngineAccessCallback;
    pub const jsbay_engine_set_resource_limits = c_api_impl.jsbay_engine_set_resource_limits;
    pub const jsbay_engine_get_resource_usage = c_api_impl.jsbay_engine_get_resource_usage;
    pub const jsbay_resource_global_usage = c_api_impl.jsbay_resource_global_usage;
    pub const jsbay_engine_get_memory_usage = c_api_impl.jsbay_engine_get_memory_usage;
    pub const jsbay_engine_run_gc = c_api_impl.jsbay_engine_run_gc;
    pub const jsbay_engine_set_event_handler = c_api_impl.jsbay_engine_set_event_handler;
    pub const jsbay_engine_set_error_observer = c_api_impl.jsbay_engine_set_error_observer;
    pub const jsbay_library_backend = c_api_impl.jsbay_library_backend;
    pub const jsbay_library_capabilities = c_api_impl.jsbay_library_capabilities;
    pub const jsbay_engine_capabilities = c_api_impl.jsbay_engine_capabilities;
    pub const EngineOptionsC = c_api_impl.EngineOptionsC;
    pub const jsbay_engine_request_interrupt = c_api_impl.jsbay_engine_request_interrupt;
    pub const jsbay_engine_clear_interrupt = c_api_impl.jsbay_engine_clear_interrupt;
    pub const jsbay_engine_set_execution_time_limit = c_api_impl.jsbay_engine_set_execution_time_limit;
    pub const jsbay_engine_set_execution_budget = c_api_impl.jsbay_engine_set_execution_budget;
    pub const jsbay_engine_begin_shutdown = c_api_impl.jsbay_engine_begin_shutdown;
    pub const jsbay_engine_shutdown_status = c_api_impl.jsbay_engine_shutdown_status;
    pub const jsbay_engine_post_script = c_api_impl.jsbay_engine_post_script;
    pub const jsbay_engine_post_fence = c_api_impl.jsbay_engine_post_fence;
    pub const jsbay_engine_post_gc = c_api_impl.jsbay_engine_post_gc;
    pub const jsbay_engine_set_memory_limit = c_api_impl.jsbay_engine_set_memory_limit;
    pub const jsbay_engine_evaluate = c_api_impl.jsbay_engine_evaluate;
    pub const jsbay_engine_bind_sync = c_api_impl.jsbay_engine_bind_sync;
    pub const jsbay_sync_complete = c_api_impl.jsbay_sync_complete;
    pub const jsbay_engine_attach_loop = c_api_impl.jsbay_engine_attach_loop;
    pub const jsbay_engine_detach_loop = c_api_impl.jsbay_engine_detach_loop;
    pub const jsbay_engine_loop_status = c_api_impl.jsbay_engine_loop_status;
    pub const jsbay_engine_run_loop = c_api_impl.jsbay_engine_run_loop;
    pub const jsbay_engine_stop_loop = c_api_impl.jsbay_engine_stop_loop;
    pub const jsbay_engine_suspend = c_api_impl.jsbay_engine_suspend;
    pub const jsbay_engine_resume = c_api_impl.jsbay_engine_resume;
    pub const jsbay_engine_is_suspended = c_api_impl.jsbay_engine_is_suspended;
    pub const jsbay_engine_set_admission_class = c_api_impl.jsbay_engine_set_admission_class;
    pub const jsbay_engine_get_admission_class = c_api_impl.jsbay_engine_get_admission_class;
    pub const jsbay_engine_list = c_api_impl.jsbay_engine_list;
    pub const jsbay_engine_snapshot = c_api_impl.jsbay_engine_snapshot;
    pub const jsbay_engine_is_destroyed = c_api_impl.jsbay_engine_is_destroyed;
    pub const jsbay_engine_inspector_start = c_api_impl.jsbay_engine_inspector_start;
    pub const jsbay_engine_inspector_stop = c_api_impl.jsbay_engine_inspector_stop;
    pub const jsbay_engine_compile_bytecode = c_api_impl.jsbay_engine_compile_bytecode;
    pub const jsbay_engine_run_bytecode = c_api_impl.jsbay_engine_run_bytecode;

    pub const jsbay_value_retain = c_api_impl.jsbay_value_retain;
    pub const jsbay_value_release = c_api_impl.jsbay_value_release;
    pub const jsbay_free_utf16 = c_api_impl.jsbay_free_utf16;
    pub const jsbay_free_bytes = c_api_impl.jsbay_free_bytes;

    pub const jsbay_engine_with_turn = c_api_impl.jsbay_engine_with_turn;
    pub const jsbay_engine_with_local_scope = c_api_impl.jsbay_engine_with_local_scope;
    pub const jsbay_scope_mark = c_api_impl.jsbay_scope_mark;
    pub const jsbay_scope_rewind = c_api_impl.jsbay_scope_rewind;
    pub const jsbay_scope_escape = c_api_impl.jsbay_scope_escape;
    pub const jsbay_local_import = c_api_impl.jsbay_local_import;
    pub const jsbay_local_retain = c_api_impl.jsbay_local_retain;
    pub const jsbay_local_global = c_api_impl.jsbay_local_global;
    pub const jsbay_local_evaluate = c_api_impl.jsbay_local_evaluate;
    pub const jsbay_local_new_object = c_api_impl.jsbay_local_new_object;
    pub const jsbay_local_new_array = c_api_impl.jsbay_local_new_array;
    pub const jsbay_local_new_string = c_api_impl.jsbay_local_new_string;
    pub const jsbay_local_new_string_utf16 = c_api_impl.jsbay_local_new_string_utf16;
    pub const jsbay_local_new_error = c_api_impl.jsbay_local_new_error;
    pub const jsbay_local_type = c_api_impl.jsbay_local_type;
    pub const jsbay_local_to_bool = c_api_impl.jsbay_local_to_bool;
    pub const jsbay_local_to_number = c_api_impl.jsbay_local_to_number;
    pub const jsbay_local_to_utf8_into = c_api_impl.jsbay_local_to_utf8_into;
    pub const jsbay_local_to_utf16 = c_api_impl.jsbay_local_to_utf16;
    pub const jsbay_key_create = c_api_impl.jsbay_key_create;
    pub const jsbay_key_release = c_api_impl.jsbay_key_release;
    pub const jsbay_local_get_key = c_api_impl.jsbay_local_get_key;
    pub const jsbay_local_set_key = c_api_impl.jsbay_local_set_key;
    pub const jsbay_local_has_key = c_api_impl.jsbay_local_has_key;
    pub const jsbay_local_delete_key = c_api_impl.jsbay_local_delete_key;
    pub const jsbay_local_get = c_api_impl.jsbay_local_get;
    pub const jsbay_local_set = c_api_impl.jsbay_local_set;
    pub const jsbay_local_has = c_api_impl.jsbay_local_has;
    pub const jsbay_local_delete = c_api_impl.jsbay_local_delete;
    pub const jsbay_local_keys = c_api_impl.jsbay_local_keys;
    pub const jsbay_local_instance_of = c_api_impl.jsbay_local_instance_of;
    pub const jsbay_local_get_index = c_api_impl.jsbay_local_get_index;
    pub const jsbay_local_set_index = c_api_impl.jsbay_local_set_index;
    pub const jsbay_local_call = c_api_impl.jsbay_local_call;
    pub const jsbay_local_call_with_flags = c_api_impl.jsbay_local_call_with_flags;
    pub const jsbay_local_call_0 = c_api_impl.jsbay_local_call_0;
    pub const jsbay_local_call_1 = c_api_impl.jsbay_local_call_1;
    pub const jsbay_local_call_2 = c_api_impl.jsbay_local_call_2;
    pub const jsbay_local_call_3 = c_api_impl.jsbay_local_call_3;
    pub const jsbay_local_call_4 = c_api_impl.jsbay_local_call_4;
    pub const jsbay_local_construct = c_api_impl.jsbay_local_construct;
    pub const jsbay_local_new_json = c_api_impl.jsbay_local_new_json;
    pub const jsbay_local_to_json_into = c_api_impl.jsbay_local_to_json_into;
    pub const jsbay_local_new_array_buffer = c_api_impl.jsbay_local_new_array_buffer;
    pub const jsbay_local_new_array_buffer_no_copy = c_api_impl.jsbay_local_new_array_buffer_no_copy;
    pub const jsbay_local_copy_buffer_into = c_api_impl.jsbay_local_copy_buffer_into;
    pub const jsbay_local_record_call_f64 = c_api_impl.jsbay_local_record_call_f64;
    pub const jsbay_local_record_call_many_f64 = c_api_impl.jsbay_local_record_call_many_f64;
    pub const jsbay_local_call_many_f64 = c_api_impl.jsbay_local_call_many_f64;
    pub const jsbay_local_with_buffer_bytes = c_api_impl.jsbay_local_with_buffer_bytes;
    pub const jsbay_engine_bind_local = c_api_impl.jsbay_engine_bind_local;
    pub const jsbay_engine_bind_local_f64 = c_api_impl.jsbay_engine_bind_local_f64;
    pub const jsbay_engine_cancel = c_api_impl.jsbay_engine_cancel;
    pub const jsbay_promise_create = c_api_impl.jsbay_promise_create;
    pub const jsbay_promise_settle = c_api_impl.jsbay_promise_settle;
    pub const jsbay_async_complete = c_api_impl.jsbay_async_complete;
    pub const jsbay_async_cancel = c_api_impl.jsbay_async_cancel;
};

// Force export C API symbols in static/shared library builds
comptime {
    _ = c_api_impl;
    _ = @import("abi/interrupt_control.zig");
    _ = @import("abi/generation_scope.zig");
    _ = &c_api_impl.jsbay_free_utf16;
    _ = &c_api_impl.jsbay_free_bytes;
    _ = &c_api_impl.jsbay_engine_with_turn;
    _ = &c_api_impl.jsbay_engine_with_local_scope;
    _ = &c_api_impl.jsbay_scope_mark;
    _ = &c_api_impl.jsbay_scope_rewind;
    _ = &c_api_impl.jsbay_scope_escape;
    _ = &c_api_impl.jsbay_local_import;
    _ = &c_api_impl.jsbay_local_retain;
    _ = &c_api_impl.jsbay_local_global;
    _ = &c_api_impl.jsbay_local_evaluate;
    _ = &c_api_impl.jsbay_local_new_object;
    _ = &c_api_impl.jsbay_local_new_array;
    _ = &c_api_impl.jsbay_local_new_string;
    _ = &c_api_impl.jsbay_local_new_string_utf16;
    _ = &c_api_impl.jsbay_local_new_error;
    _ = &c_api_impl.jsbay_local_type;
    _ = &c_api_impl.jsbay_local_to_bool;
    _ = &c_api_impl.jsbay_local_to_number;
    _ = &c_api_impl.jsbay_local_to_utf8_into;
    _ = &c_api_impl.jsbay_local_to_utf16;
    _ = &c_api_impl.jsbay_key_create;
    _ = &c_api_impl.jsbay_key_release;
    _ = &c_api_impl.jsbay_local_get_key;
    _ = &c_api_impl.jsbay_local_set_key;
    _ = &c_api_impl.jsbay_local_has_key;
    _ = &c_api_impl.jsbay_local_delete_key;
    _ = &c_api_impl.jsbay_local_get;
    _ = &c_api_impl.jsbay_local_set;
    _ = &c_api_impl.jsbay_local_has;
    _ = &c_api_impl.jsbay_local_delete;
    _ = &c_api_impl.jsbay_local_keys;
    _ = &c_api_impl.jsbay_local_instance_of;
    _ = &c_api_impl.jsbay_local_get_index;
    _ = &c_api_impl.jsbay_local_set_index;
    _ = &c_api_impl.jsbay_local_call;
    _ = &c_api_impl.jsbay_local_call_with_flags;
    _ = &c_api_impl.jsbay_local_call_0;
    _ = &c_api_impl.jsbay_local_call_1;
    _ = &c_api_impl.jsbay_local_call_2;
    _ = &c_api_impl.jsbay_local_call_3;
    _ = &c_api_impl.jsbay_local_call_4;
    _ = &c_api_impl.jsbay_local_construct;
    _ = &c_api_impl.jsbay_local_new_json;
    _ = &c_api_impl.jsbay_local_to_json_into;
    _ = &c_api_impl.jsbay_local_new_array_buffer;
    _ = &c_api_impl.jsbay_local_new_array_buffer_no_copy;
    _ = &c_api_impl.jsbay_local_copy_buffer_into;
    _ = &c_api_impl.jsbay_local_record_call_f64;
    _ = &c_api_impl.jsbay_local_record_call_many_f64;
    _ = &c_api_impl.jsbay_local_call_many_f64;
    _ = &c_api_impl.jsbay_local_with_buffer_bytes;
    _ = &c_api_impl.jsbay_engine_bind_local;
}

// Pull in the test aggregator so `zig build test` discovers the suites under src/tests/.
comptime {
    if (@import("builtin").is_test) {
        _ = @import("tests/all_tests.zig");
    }
}

test "public C ABI exposes UTF-16 types" {
    const input: c_api.Utf16 = .{ .data = null, .len = 0 };
    const output: c_api.Utf16Buffer = .{ .data = null, .len = 0 };
    try @import("std").testing.expectEqual(@as(usize, 0), input.len);
    try @import("std").testing.expectEqual(@as(usize, 0), output.len);
}
