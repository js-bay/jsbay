//! Host function binding, scope entry, synchronous bridge, and async Promise C ABI exports.
const std = @import("std");
const process_allocator = @import("runtime/process_allocator.zig");
const c_api = @import("c_api.zig");
const types = c_api.types;
const api_bind = c_api.api_bind;
const native_sync = c_api.native_sync;
const api_async = c_api.api_async;
const engine_handle = c_api.engine_handle;
const local_scope = c_api.local_scope;
const Utf8 = c_api.Utf8;
const checkedUtf8 = c_api.checkedUtf8;
const API_OK = c_api.API_OK;
const API_EXCEPTION = c_api.API_EXCEPTION;
const API_INVALID_ARGUMENT = c_api.API_INVALID_ARGUMENT;
const API_WRONG_THREAD = c_api.API_WRONG_THREAD;
const API_INSTANCE_NOT_FOUND = c_api.API_INSTANCE_NOT_FOUND;
const API_STALE_VALUE = c_api.API_STALE_VALUE;
const API_OUT_OF_MEMORY = c_api.API_OUT_OF_MEMORY;
const API_UNSUPPORTED = c_api.API_UNSUPPORTED;
const API_LOOP_FAILED = c_api.API_LOOP_FAILED;
const value_operation = c_api.value_operation;
const beginApiOp = c_api.beginApiOp;
const beginApiOpForGeneration = c_api.beginApiOpForGeneration;
const beginCleanupApiOpForGeneration = c_api.beginCleanupApiOpForGeneration;
const apiStore = c_api.apiStore;
const noEmbeddedNul = c_api.noEmbeddedNul;
const engineBindInternalForGeneration = c_api.engineBindInternalForGeneration;
const NativeSyncStart = c_api.NativeSyncStart;
const SyncBinding = c_api.SyncBinding;
const syncBindingFinalize = c_api.syncBindingFinalize;
const syncTrampoline = c_api.syncTrampoline;

pub export fn jsbay_engine_bind_local(engine_raw: u64, name_arg: Utf8, callback: ?api_bind.LocalCallback, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, out_function: *u64, out_exception: *u64) c_int {
    out_function.* = 0;
    out_exception.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !noEmbeddedNul(name)) return API_INVALID_ARGUMENT;
    const cb = callback orelse return API_INVALID_ARGUMENT;
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    var op = switch (beginApiOpForGeneration(id, decoded.generation)) {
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

pub export fn jsbay_engine_bind_local_f64(engine_raw: u64, name_arg: Utf8, callback: ?api_bind.LocalF64Callback, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, out_function: *u64, out_exception: *u64) c_int {
    out_function.* = 0;
    out_exception.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !noEmbeddedNul(name)) return API_INVALID_ARGUMENT;
    const cb = callback orelse return API_INVALID_ARGUMENT;
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    var op = switch (beginApiOpForGeneration(id, decoded.generation)) {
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

pub fn runScopeOrTurn(engine_raw: u64, as_turn: bool, callback: ?local_scope.LocalScopeCallback, user_data: ?*anyopaque) c_int {
    const cb = callback orelse return API_INVALID_ARGUMENT;
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    var op = switch (beginCleanupApiOpForGeneration(id, decoded.generation)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    if (op.generation != decoded.generation) return API_INSTANCE_NOT_FOUND;
    return if (as_turn)
        value_operation.runWithTurn(&op, cb, user_data)
    else
        value_operation.runWithLocalScope(&op, cb, user_data);
}

pub export fn jsbay_engine_with_local_scope(engine_raw: u64, callback: ?local_scope.LocalScopeCallback, user_data: ?*anyopaque) c_int {
    if (!value_operation.hasAdmissionTestHooks()) {
        const cb = callback orelse return API_INVALID_ARGUMENT;
        const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
        if (value_operation.tryRunFastScopeOrTurnForGeneration(decoded.id, decoded.generation, false, cb, user_data)) |status| {
            return status;
        }
    }
    return runScopeOrTurn(engine_raw, false, callback, user_data);
}

pub export fn jsbay_engine_with_turn(engine_raw: u64, callback: ?local_scope.LocalScopeCallback, user_data: ?*anyopaque) c_int {
    if (!value_operation.hasAdmissionTestHooks()) {
        const cb = callback orelse return API_INVALID_ARGUMENT;
        const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
        if (value_operation.tryRunFastScopeOrTurnForGeneration(decoded.id, decoded.generation, true, cb, user_data)) |status| {
            return status;
        }
    }
    return runScopeOrTurn(engine_raw, true, callback, user_data);
}

pub fn mapScopeError(err: local_scope.ScopeError) c_int {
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

pub export fn jsbay_engine_bind_sync(engine_raw: u64, name_arg: Utf8, start: ?NativeSyncStart, user_data: ?*anyopaque, finalize: ?api_bind.Finalize, timeout_ms: u64, out_function: *u64, out_exception: *u64) c_int {
    out_function.* = 0;
    out_exception.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !noEmbeddedNul(name) or timeout_ms == 0) return API_INVALID_ARGUMENT;
    const start_fn = start orelse return API_INVALID_ARGUMENT;
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const binding = process_allocator.allocator.create(SyncBinding) catch return API_OUT_OF_MEMORY;
    binding.* = .{ .start = start_fn, .user_data = user_data, .finalize = finalize, .timeout_ms = timeout_ms };
    const status = engineBindInternalForGeneration(@intCast(decoded.id), decoded.generation, name_arg, &syncTrampoline, binding, &syncBindingFinalize, out_function, out_exception);
    if (status != API_OK) process_allocator.allocator.destroy(binding);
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
pub export fn jsbay_promise_create(engine_raw: u64, out_request_id: ?*u64, out_promise: ?*u64, out_exception: ?*u64) c_int {
    if (out_request_id) |request| request.* = 0;
    if (out_promise) |value| value.* = 0;
    if (out_exception) |exception| exception.* = 0;
    const request_id = out_request_id orelse return API_INVALID_ARGUMENT;
    const promise_handle = out_promise orelse return API_INVALID_ARGUMENT;
    if (out_exception == null) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    var op = switch (beginApiOpForGeneration(id, decoded.generation)) {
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
