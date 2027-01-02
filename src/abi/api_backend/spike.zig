//! Escargot, Hermes, JSVM, and V8 adapters for raw Value operations over their native C bridges.

const std = @import("std");
const builtin = @import("builtin");
const backend = @import("../../backend.zig");
const backend_native = backend.native;
const simd_utf = @import("simd_utf");
const ActiveEngine = backend.ActiveEngine;
const common_mod = @import("common.zig");
const copyValidatedUtf8 = common_mod.copyValidatedUtf8;
const BoolResult = common_mod.BoolResult;
const BytesIntoResult = common_mod.BytesIntoResult;
const BytesResult = common_mod.BytesResult;
const Result = common_mod.Result;

/// JSON.stringify through the pristine intrinsic, copied into the caller buffer; when the buffer is too small the serialized bytes are cached for the retry.
pub fn escargotToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const c = backend_native.escargot;
    const json_val = switch (escargotOp(c.escargot_json_stringify_result(ctx, value))) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |val| val,
    };
    defer ActiveEngine.freeValue(ctx, json_val);
    // stringify returns undefined for undefined, functions, and symbols.
    if (ActiveEngine.isUndefined(ctx, json_val)) return .invalid_argument;
    var len: usize = 0;
    const ptr = c.escargot_value_to_utf8_n(ctx, json_val, &len) orelse return .out_of_memory;
    defer std.c.free(ptr);
    switch (copyValidatedUtf8(dst, capacity, out_len, ptr[0..len])) {
        .ok => return .ok,
        .invalid_argument => return .invalid_argument,
        .buffer_too_small => {
            if (cache_allocator) |alloc| {
                if (len > 0) {
                    out_cached.* = alloc.dupe(u8, ptr[0..len]) catch return .out_of_memory;
                }
            }
            return .buffer_too_small;
        },
    }
}

pub fn hermesToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const hc = backend_native.hermes;
    const op = hermesOp(hc.hermes_json_stringify_result(ctx, value));
    const json_val = switch (op) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |val| val,
    };
    defer ActiveEngine.freeValue(ctx, json_val);
    if (ActiveEngine.isUndefined(ctx, json_val)) return .invalid_argument;
    const copy = backend_native.hermes_local_ops.stringCopyUtf8Into;
    const rc = copy(ctx, json_val, dst, capacity, out_len);
    if (rc == 0) return .ok;
    if (rc == 2) {
        if (cache_allocator) |alloc| {
            if (out_len.* > 0) {
                const buf = alloc.alloc(u8, out_len.*) catch return .out_of_memory;
                var retry_len: usize = 0;
                const retry_rc = copy(ctx, json_val, buf.ptr, buf.len, &retry_len);
                if (retry_rc == 0 and retry_len == buf.len) {
                    out_cached.* = buf;
                } else {
                    alloc.free(buf);
                    return if (retry_rc == 6) .out_of_memory else .invalid_argument;
                }
            }
        }
        return .buffer_too_small;
    }
    return if (rc == 6) .out_of_memory else .invalid_argument;
}

pub fn escargotOp(result: backend_native.escargot.OpResult) Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}

pub fn escargotBoolOp(result: backend_native.escargot.BoolOpResult) BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.oom) return .out_of_memory;
    return .{ .ok = result.value };
}

pub fn escargotConstruct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = backend_native.escargot;
    const r = c.escargot_construct(ctx, function, if (args.len == 0) null else args.ptr, args.len);
    return escargotOp(r);
}

pub fn escargotHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = backend_native.escargot;
    return escargotBoolOp(c.escargot_has_in(ctx, object, key.ptr));
}

pub fn escargotDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = backend_native.escargot;
    return escargotBoolOp(c.escargot_delete_property(ctx, object, key.ptr));
}

pub fn escargotKeyBytes(backend_key: @import("../property_keys.zig").BackendKey) struct { ptr: ?[*]const u8, len: usize } {
    const ptr: ?[*]const u8 = if (backend_key.ptr) |p| @ptrCast(p) else null;
    return .{ .ptr = ptr, .len = backend_key.atom };
}

pub fn escargotDeleteKey(ctx: ActiveEngine.Context, object: ActiveEngine.Value, backend_key: @import("../property_keys.zig").BackendKey) BoolResult {
    const c = backend_native.escargot;
    const key = escargotKeyBytes(backend_key);
    return escargotBoolOp(c.escargot_delete_property_n_result(ctx, object, key.ptr, key.len));
}

pub fn escargotKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const c = backend_native.escargot;
    return escargotOp(c.escargot_own_keys(ctx, object));
}

pub fn escargotInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const c = backend_native.escargot;
    return escargotBoolOp(c.escargot_instance_of(ctx, value, constructor));
}

pub fn hermesCall(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = backend_native.hermes;
    return hermesOp(c.hermes_call_result(ctx, function, this_value, if (args.len > 0) args.ptr else null, args.len));
}

pub fn escargotCall(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = backend_native.escargot;
    return escargotOp(c.escargot_call_result(ctx, function, this_value, if (args.len > 0) args.ptr else null, args.len));
}

pub fn hermesNewTypeError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const c = backend_native.hermes;
    const v = c.hermes_new_error(ctx, 1, message.ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}

pub fn hermesNewError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const c = backend_native.hermes;
    const v = c.hermes_new_error(ctx, 0, message.ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}

pub fn escargotNewError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const c = backend_native.escargot;
    const v = c.escargot_new_error(ctx, 0, message.ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}

pub fn escargotNewTypeError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const c = backend_native.escargot;
    // Kind 1 is TypeError (see escargot_new_error). ErrorObjectRef::create uses the intrinsic prototype, so a page-replaced globalThis.TypeError does not change the result.
    const v = c.escargot_new_error(ctx, 1, message.ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}

pub fn spikeToUtf8(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, comptime which: enum { escargot, hermes, jsvm, v8 }, value: ActiveEngine.Value) BytesResult {
    const op = switch (which) {
        .escargot => escargotOp(backend_native.escargot.escargot_value_to_string_result(ctx, value)),
        .hermes => hermesOp(backend_native.hermes.hermes_value_to_string_result(ctx, value)),
        .jsvm => jsvmOp(backend_native.jsvm.jsvm_value_to_string_result(ctx, value)),
        .v8 => v8Op(backend_native.v8.v8_value_to_string_result(ctx, value)),
    };
    switch (op) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |str_val| {
            defer ActiveEngine.freeValue(ctx, str_val);
            const bytes = ActiveEngine.valueToStringAlloc(allocator, ctx, str_val) orelse return .out_of_memory;
            return .{ .ok = bytes };
        },
    }
}

pub fn spikeToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    comptime which: enum { jsvm, v8 },
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const op = switch (which) {
        .jsvm => jsvmOp(backend_native.jsvm.jsvm_json_stringify_result(ctx, value)),
        .v8 => v8Op(backend_native.v8.v8_json_stringify_result(ctx, value)),
    };
    const json_val = switch (op) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |val| val,
    };
    defer ActiveEngine.freeValue(ctx, json_val);
    if (ActiveEngine.isUndefined(ctx, json_val)) return .invalid_argument;
    const rc = switch (which) {
        .jsvm => backend_native.jsvm.jsvm_string_copy_utf8_into(ctx, json_val, dst, capacity, out_len),
        .v8 => backend_native.v8.v8_string_copy_utf8_into(ctx, json_val, dst, capacity, out_len),
    };
    // Match `jsbay_status_t` codes returned by `jsvm_string_copy_utf8_into` / `v8_string_copy_utf8_into`.
    //
    // `JSBAY_INVALID_ARGUMENT` (2) is overloaded by both bridges to report an undersized buffer.
    const status_ok: c_int = 0;
    const status_buffer_too_small: c_int = 2; // jsbay_status_t.JSBAY_INVALID_ARGUMENT
    const status_out_of_memory: c_int = 6; // jsbay_status_t.JSBAY_OUT_OF_MEMORY
    if (rc == status_ok) return .ok;
    if (rc == status_buffer_too_small) {
        if (cache_allocator) |alloc| {
            if (out_len.* > 0) {
                if (alloc.alloc(u8, out_len.*)) |buf| {
                    var retry_len: usize = 0;
                    const retry_rc = switch (which) {
                        .jsvm => backend_native.jsvm.jsvm_string_copy_utf8_into(ctx, json_val, buf.ptr, buf.len, &retry_len),
                        .v8 => backend_native.v8.v8_string_copy_utf8_into(ctx, json_val, buf.ptr, buf.len, &retry_len),
                    };
                    if (retry_rc == status_ok and retry_len == buf.len) {
                        out_cached.* = buf;
                    } else {
                        alloc.free(buf);
                    }
                } else |_| {}
            }
        }
        return .buffer_too_small;
    }
    return if (rc == status_out_of_memory) .out_of_memory else .invalid_argument;
}

pub fn spikeToJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value, comptime which: enum { escargot, hermes, jsvm, v8 }) BytesResult {
    const op = switch (which) {
        .escargot => escargotOp(backend_native.escargot.escargot_json_stringify_result(ctx, value)),
        .hermes => hermesOp(backend_native.hermes.hermes_json_stringify_result(ctx, value)),
        .jsvm => jsvmOp(backend_native.jsvm.jsvm_json_stringify_result(ctx, value)),
        .v8 => v8Op(backend_native.v8.v8_json_stringify_result(ctx, value)),
    };
    const json_val = switch (op) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |val| val,
    };
    defer ActiveEngine.freeValue(ctx, json_val);
    if (ActiveEngine.isUndefined(ctx, json_val)) return .invalid_argument;
    // Convert the JSON string Value to owned UTF-8 bytes.
    return switch (which) {
        .escargot => spikeToUtf8(allocator, ctx, .escargot, json_val),
        .hermes => spikeToUtf8(allocator, ctx, .hermes, json_val),
        .jsvm => spikeToUtf8(allocator, ctx, .jsvm, json_val),
        .v8 => spikeToUtf8(allocator, ctx, .v8, json_val),
    };
}

pub fn hermesOp(result: backend_native.hermes.OpResult) Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}
pub fn hermesBoolOp(result: backend_native.hermes.BoolOpResult) BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.oom) return .out_of_memory;
    return .{ .ok = result.value };
}
pub fn hermesConstruct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = backend_native.hermes;
    return hermesOp(c.hermes_construct(ctx, function, if (args.len == 0) null else args.ptr, args.len));
}
pub fn hermesHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = backend_native.hermes;
    return hermesBoolOp(c.hermes_has_in(ctx, object, key.ptr));
}
pub fn hermesDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = backend_native.hermes;
    return hermesBoolOp(c.hermes_delete_property(ctx, object, key.ptr));
}
pub fn hermesKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const c = backend_native.hermes;
    return hermesOp(c.hermes_own_keys(ctx, object));
}
pub fn hermesInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const c = backend_native.hermes;
    return hermesBoolOp(c.hermes_instance_of(ctx, value, constructor));
}
pub fn jsvmCall(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = backend_native.jsvm;
    return jsvmOp(c.jsvm_call_result(ctx, function, this_value, if (args.len > 0) args.ptr else null, args.len));
}
pub fn jsvmNewError(ctx: ActiveEngine.Context, kind: c_int, message: []const u8) Result {
    const c = backend_native.jsvm;
    const ptr: [*]const u8 = if (message.len > 0) message.ptr else @as([*]const u8, @ptrCast(""));
    const v = c.jsvm_new_error(ctx, kind, ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}
pub fn jsvmOp(result: backend_native.jsvm.OpResultC) Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}
pub fn jsvmBoolOp(result: backend_native.jsvm.BoolOpResultC) BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    return .{ .ok = result.value };
}
pub fn jsvmConstruct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = backend_native.jsvm;
    return jsvmOp(c.jsvm_construct(ctx, function, if (args.len == 0) null else args.ptr, args.len));
}
pub fn jsvmHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = backend_native.jsvm;
    return jsvmBoolOp(c.jsvm_has_in(ctx, object, key.ptr));
}
pub fn jsvmDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = backend_native.jsvm;
    return jsvmBoolOp(c.jsvm_delete_property(ctx, object, key.ptr));
}
pub fn jsvmKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const c = backend_native.jsvm;
    return jsvmOp(c.jsvm_own_keys(ctx, object));
}
pub fn jsvmInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const c = backend_native.jsvm;
    return jsvmBoolOp(c.jsvm_instance_of(ctx, value, constructor));
}

pub fn v8Call(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = backend_native.v8;
    return v8Op(c.v8_call_result(ctx, function, this_value, if (args.len > 0) args.ptr else null, args.len));
}
pub fn v8NewError(ctx: ActiveEngine.Context, kind: c_int, message: []const u8) Result {
    const c = backend_native.v8;
    const ptr: [*]const u8 = if (message.len > 0) message.ptr else @as([*]const u8, @ptrCast(""));
    const v = c.v8_new_error(ctx, kind, ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}
pub fn v8Op(result: backend_native.v8.OpResult) Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}
pub fn v8BoolOp(result: backend_native.v8.BoolOpResult) BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    return .{ .ok = result.value };
}
pub fn v8Construct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = backend_native.v8;
    return v8Op(c.v8_construct(ctx, function, if (args.len == 0) null else args.ptr, args.len));
}
pub fn v8Has(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = backend_native.v8;
    return v8BoolOp(c.v8_has_in(ctx, object, key.ptr));
}
pub fn v8Delete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = backend_native.v8;
    return v8BoolOp(c.v8_delete_property(ctx, object, key.ptr));
}
pub fn v8Keys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const c = backend_native.v8;
    return v8Op(c.v8_own_keys(ctx, object));
}
pub fn v8InstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const c = backend_native.v8;
    return v8BoolOp(c.v8_instance_of(ctx, value, constructor));
}
