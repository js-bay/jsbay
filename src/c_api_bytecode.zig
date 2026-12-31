//! Bytecode compilation and execution C ABI exports.
const std = @import("std");
const c_api = @import("c_api_common.zig");
const backend = c_api.backend;
const ActiveEngine = c_api.ActiveEngine;
const maybeFireInterrupted = c_api.maybeFireInterrupted;
const typed_bytecode = c_api.typed_bytecode;
const engine_handle = c_api.engine_handle;
const Utf8 = c_api.Utf8;
const Bytes = c_api.Bytes;
const checkedUtf8 = c_api.checkedUtf8;
const API_OK = c_api.API_OK;
const API_EXCEPTION = c_api.API_EXCEPTION;
const API_INVALID_ARGUMENT = c_api.API_INVALID_ARGUMENT;
const API_INSTANCE_NOT_FOUND = c_api.API_INSTANCE_NOT_FOUND;
const API_OUT_OF_MEMORY = c_api.API_OUT_OF_MEMORY;
const API_UNSUPPORTED = c_api.API_UNSUPPORTED;
const beginApiOpForGeneration = c_api.beginApiOpForGeneration;
const apiStore = c_api.apiStore;
const drainApiJobs = c_api.drainApiJobs;
const discardTypedBytecodeResult = c_api.discardTypedBytecodeResult;
const noEmbeddedNul = c_api.noEmbeddedNul;

pub export fn jsbay_engine_compile_bytecode(
    engine_raw: u64,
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
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    var op = switch (beginApiOpForGeneration(id, decoded.generation)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const result = typed_bytecode.compile(op.ctx, source, filename);
    if (!drainApiJobs(&op)) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_INSTANCE_NOT_FOUND;
    }
    if (result.out_of_memory) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_OUT_OF_MEMORY;
    }
    if (result.unsupported) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_UNSUPPORTED;
    }
    if (result.invalid_argument) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_INVALID_ARGUMENT;
    }
    if (result.exception) |exception| {
        const stored = apiStore(id, exception, out_exception);
        return if (stored == API_OK) API_EXCEPTION else stored;
    }
    const bytes = result.bytes orelse return API_OUT_OF_MEMORY;
    out_bytes.* = .{ .data = bytes.ptr, .len = bytes.len };
    return API_OK;
}

pub export fn jsbay_engine_run_bytecode(
    engine_raw: u64,
    bytes: ?[*]const u8,
    bytes_len: usize,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const input: []const u8 = if (bytes) |ptr| ptr[0..bytes_len] else if (bytes_len == 0) "" else return API_INVALID_ARGUMENT;
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    var op = switch (beginApiOpForGeneration(id, decoded.generation)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const result = typed_bytecode.run(op.ctx, input);
    _ = backend.takePendingJobDrainInterrupted(op.ctx);
    const drained = drainApiJobs(&op);
    const drain_interrupted = backend.takePendingJobDrainInterrupted(op.ctx);
    if (!drained) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_INSTANCE_NOT_FOUND;
    }
    if (result.out_of_memory) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_OUT_OF_MEMORY;
    }
    if (result.unsupported) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_UNSUPPORTED;
    }
    if (result.invalid_argument) {
        discardTypedBytecodeResult(op.ctx, result);
        return API_INVALID_ARGUMENT;
    }
    if (result.exception) |exception| {
        const stored = apiStore(id, exception, out_exception);
        return if (stored == API_OK) API_EXCEPTION else stored;
    }
    if (drain_interrupted) {
        if (result.value) |value| ActiveEngine.freeValue(op.ctx, value);
        maybeFireInterrupted(id);
        const exc = backend.newInterruptedError(op.ctx);
        const stored = apiStore(id, exc, out_exception);
        return if (stored == API_OK) API_EXCEPTION else stored;
    }
    return apiStore(id, result.value orelse return API_OUT_OF_MEMORY, out_value);
}
