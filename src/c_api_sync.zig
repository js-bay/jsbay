//! Synchronous native host-bridge binding and trampoline helpers for the C ABI.
const std = @import("std");
const c_api = @import("c_api_common.zig");
const c_api_value = @import("c_api_value.zig");
const backend = c_api.backend;
const ActiveEngine = c_api.ActiveEngine;
const api_backend = c_api.api_backend;
const api_bind = c_api.api_bind;
const runtime_control = c_api.runtime_control;
const instance_registry = c_api.instance_registry;
const native_sync = c_api.native_sync;
const engine_handle = c_api.engine_handle;
const Utf8 = c_api.Utf8;
const abi_allocator = c_api.abi_allocator;
const beginApiOp = c_api.beginApiOp;
const apiStore = c_api.apiStore;
const valueNewJsonInternal = c_api_value.valueNewJsonInternal;
const valueNewErrorInternal = c_api_value.valueNewErrorInternal;
const API_OK = c_api.API_OK;
const API_EXCEPTION = c_api.API_EXCEPTION;
const API_INVALID_ARGUMENT = c_api.API_INVALID_ARGUMENT;
const API_INSTANCE_NOT_FOUND = c_api.API_INSTANCE_NOT_FOUND;
const API_OUT_OF_MEMORY = c_api.API_OUT_OF_MEMORY;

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
            abi_allocator.free(payload);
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
                abi_allocator.free(bytes[0..len]);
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
    abi_allocator.free(payload);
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
    c_api.sync_start_observer.notifyBeforeRegister();
    const started = native_sync.start(instance_id) orelse return API_OUT_OF_MEMORY;
    defer native_sync.finish(started.id, started.request);
    c_api.sync_start_observer.notifyAfterRegister();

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
                    abi_allocator.free(payload);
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
                        abi_allocator.free(payload);
                        return status;
                    }
                    const status = syncNewStringFromPayload(instance_id, payload, out_value);
                    abi_allocator.free(payload);
                    return if (status == API_OK) API_OK else status;
                },
                .bytes => {
                    if (completed.outcome == .exception) {
                        const status = syncError(instance_id, payload, out_exception);
                        abi_allocator.free(payload);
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
