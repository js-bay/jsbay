//! Raw Value operations for the public opaque-Value ABI.  Unlike the older convenience helpers, these preserve an arbitrary JavaScript throw value.

const std = @import("std");
const backend_native = @import("../backend.zig").native;
const builtin = @import("builtin");
const backend = @import("../backend.zig");
const simd_utf = @import("simd_utf");
const EvalResult = @import("../types.zig").EvalResult;
const ActiveEngine = backend.ActiveEngine;

const common_mod = @import("api_backend/common.zig");
const quickjs_mod = @import("api_backend/quickjs.zig");
const jsc_mod = @import("api_backend/jsc.zig");
const spike_mod = @import("api_backend/spike.zig");
pub const consumeEvalResult = common_mod.consumeEvalResult;
pub const Result = common_mod.Result;
pub const BoolResult = common_mod.BoolResult;
pub const BytesResult = common_mod.BytesResult;
pub const BufferSliceResult = common_mod.BufferSliceResult;
pub const BorrowedBuffer = common_mod.BorrowedBuffer;
pub const BorrowedBufferResult = common_mod.BorrowedBufferResult;
pub const BytesIntoResult = common_mod.BytesIntoResult;
pub const copyValidatedUtf8 = common_mod.copyValidatedUtf8;
pub const failNextConstructorForTesting = common_mod.failNextConstructorForTesting;
pub const peekConstructorFaultForTesting = common_mod.peekConstructorFaultForTesting;
pub const consumeConstructorFault = common_mod.consumeConstructorFault;
pub const failNextKeyAllocationForTesting = common_mod.failNextKeyAllocationForTesting;
pub const consumeKeyFault = common_mod.consumeKeyFault;
const qjsConstructorResult = quickjs_mod.qjsConstructorResult;
const qjsBufferSlice = quickjs_mod.qjsBufferSlice;
const qjsGet = quickjs_mod.qjsGet;
const qjsCall = quickjs_mod.qjsCall;
const qjsSet = quickjs_mod.qjsSet;
const qjsPendingException = quickjs_mod.qjsPendingException;
const qjsTypeError = quickjs_mod.qjsTypeError;
const qjsKeyAtom = quickjs_mod.qjsKeyAtom;
const qjsConstruct = quickjs_mod.qjsConstruct;
const qjsHas = quickjs_mod.qjsHas;
const qjsDeleteAtom = quickjs_mod.qjsDeleteAtom;
const qjsDelete = quickjs_mod.qjsDelete;
const qjsKeys = quickjs_mod.qjsKeys;
const qjsInstanceOf = quickjs_mod.qjsInstanceOf;
const qjsParseJson = quickjs_mod.qjsParseJson;
const qjsNewError = quickjs_mod.qjsNewError;
const qjsBytes = quickjs_mod.qjsBytes;
const qjsToUtf8 = quickjs_mod.qjsToUtf8;
const qjsToJson = quickjs_mod.qjsToJson;
const cacheQjsJsonRetry = quickjs_mod.cacheQjsJsonRetry;
const qjsToJsonInto = quickjs_mod.qjsToJsonInto;
const JscBufferWindow = jsc_mod.JscBufferWindow;
const JscWindowResult = jsc_mod.JscWindowResult;
const jscResolveBufferWindow = jsc_mod.jscResolveBufferWindow;
const jscCopyViaTempTypedArray = jsc_mod.jscCopyViaTempTypedArray;
const jscCopyBufferAlloc = jsc_mod.jscCopyBufferAlloc;
const jscCopyBufferInto = jsc_mod.jscCopyBufferInto;
const jscAcquireBorrowedBuffer = jsc_mod.jscAcquireBorrowedBuffer;
const jscBufferExceptionWindow = jsc_mod.jscBufferExceptionWindow;
pub const jscBufferExceptionBorrow = jsc_mod.jscBufferExceptionBorrow;
const jscGet = jsc_mod.jscGet;
const jscCall = jsc_mod.jscCall;
const jscSet = jsc_mod.jscSet;
const jscTypeError = jsc_mod.jscTypeError;
const jscObjectIntrinsics = jsc_mod.jscObjectIntrinsics;
const jscCallIntrinsic = jsc_mod.jscCallIntrinsic;
const jscBoolResult = jsc_mod.jscBoolResult;
const jscKeyValue = jsc_mod.jscKeyValue;
const jscConstruct = jsc_mod.jscConstruct;
const jscHas = jsc_mod.jscHas;
const jscDelete = jsc_mod.jscDelete;
const jscKeys = jsc_mod.jscKeys;
const jscInstanceOf = jsc_mod.jscInstanceOf;
const jscParseJson = jsc_mod.jscParseJson;
const jscNewError = jsc_mod.jscNewError;
const jscNewString = jsc_mod.jscNewString;
const jscToUtf8 = jsc_mod.jscToUtf8;
const jscCreateJsonString = jsc_mod.jscCreateJsonString;
const jscToJson = jsc_mod.jscToJson;
const jscToJsonInto = jsc_mod.jscToJsonInto;
const escargotToJsonInto = spike_mod.escargotToJsonInto;
const hermesToJsonInto = spike_mod.hermesToJsonInto;
const escargotOp = spike_mod.escargotOp;
const escargotBoolOp = spike_mod.escargotBoolOp;
const escargotConstruct = spike_mod.escargotConstruct;
const escargotHas = spike_mod.escargotHas;
const escargotDelete = spike_mod.escargotDelete;
const escargotKeyBytes = spike_mod.escargotKeyBytes;
const escargotDeleteKey = spike_mod.escargotDeleteKey;
const escargotKeys = spike_mod.escargotKeys;
const escargotInstanceOf = spike_mod.escargotInstanceOf;
const hermesCall = spike_mod.hermesCall;
const escargotCall = spike_mod.escargotCall;
const hermesNewTypeError = spike_mod.hermesNewTypeError;
const hermesNewError = spike_mod.hermesNewError;
const escargotNewError = spike_mod.escargotNewError;
const escargotNewTypeError = spike_mod.escargotNewTypeError;
const spikeToUtf8 = spike_mod.spikeToUtf8;
const spikeToJsonInto = spike_mod.spikeToJsonInto;
const spikeToJson = spike_mod.spikeToJson;
const hermesOp = spike_mod.hermesOp;
const hermesBoolOp = spike_mod.hermesBoolOp;
const hermesConstruct = spike_mod.hermesConstruct;
const hermesHas = spike_mod.hermesHas;
const hermesDelete = spike_mod.hermesDelete;
const hermesKeys = spike_mod.hermesKeys;
const hermesInstanceOf = spike_mod.hermesInstanceOf;
const jsvmCall = spike_mod.jsvmCall;
const jsvmNewError = spike_mod.jsvmNewError;
const jsvmOp = spike_mod.jsvmOp;
const jsvmBoolOp = spike_mod.jsvmBoolOp;
const jsvmConstruct = spike_mod.jsvmConstruct;
const jsvmHas = spike_mod.jsvmHas;
const jsvmDelete = spike_mod.jsvmDelete;
const jsvmKeys = spike_mod.jsvmKeys;
const jsvmInstanceOf = spike_mod.jsvmInstanceOf;
const v8Call = spike_mod.v8Call;
const v8NewError = spike_mod.v8NewError;
const v8Op = spike_mod.v8Op;
const v8BoolOp = spike_mod.v8BoolOp;
const v8Construct = spike_mod.v8Construct;
const v8Has = spike_mod.v8Has;
const v8Delete = spike_mod.v8Delete;
const v8Keys = spike_mod.v8Keys;
const v8InstanceOf = spike_mod.v8InstanceOf;

pub fn toUtf8(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsToUtf8(allocator, ctx, value),
        .jsc => jscToUtf8(allocator, ctx, value),
        .escargot => spikeToUtf8(allocator, ctx, .escargot, value),
        .hermes => spikeToUtf8(allocator, ctx, .hermes, value),
        .jsvm => spikeToUtf8(allocator, ctx, .jsvm, value),
        .v8 => spikeToUtf8(allocator, ctx, .v8, value),
    };
}

pub fn toJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    // JSON text has no top-level representation for these values.  JSC's native stringify currently yields "null" for undefined, so enforce the public cross-backend contract before invoking backend conversion.
    if (ActiveEngine.isUndefined(ctx, value) or ActiveEngine.isFunction(ctx, value)) return .invalid_argument;
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsToJson(allocator, ctx, value),
        .jsc => jscToJson(allocator, ctx, value),
        .escargot => spikeToJson(allocator, ctx, value, .escargot),
        .hermes => spikeToJson(allocator, ctx, value, .hermes),
        .jsvm => spikeToJson(allocator, ctx, value, .jsvm),
        .v8 => spikeToJson(allocator, ctx, value, .v8),
    };
}

pub fn toJsonInto(ctx: ActiveEngine.Context, value: ActiveEngine.Value, dst: ?[*]u8, capacity: usize, out_len: *usize) BytesIntoResult {
    var unused_cache: ?[]u8 = null;
    return toJsonIntoCached(null, ctx, value, dst, capacity, out_len, &unused_cache);
}

/// Serialize `value` into `dst` if it fits; on `.buffer_too_small` with an allocator, preserve the formatted UTF-8 bytes in `out_cached` so an immediate retry does not re-evaluate `toJSON()` side effects.
pub fn toJsonIntoCached(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    return toJsonIntoCachedWithHint(cache_allocator, ctx, value, false, false, dst, capacity, out_len, out_cached);
}

pub fn toJsonIntoCachedWithHint(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    known_obj: bool,
    known_primitive: bool,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    out_len.* = 0;
    out_cached.* = null;
    if (!known_primitive) {
        if (!known_obj and ActiveEngine.isUndefined(ctx, value)) return .invalid_argument;
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            if (known_obj) {
                const m = backend_native.jsc;
                if (m.jsc.JSObjectIsFunction(@ptrCast(ctx), @ptrCast(@constCast(value)))) return .invalid_argument;
            } else if (ActiveEngine.isFunction(ctx, value)) {
                return .invalid_argument;
            }
        } else if (ActiveEngine.isFunction(ctx, value)) {
            return .invalid_argument;
        }
    }
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsToJsonInto(cache_allocator, ctx, value, dst, capacity, out_len, out_cached),
        .jsc => jscToJsonInto(cache_allocator, ctx, value, dst, capacity, out_len, out_cached),
        .jsvm => spikeToJsonInto(cache_allocator, ctx, value, .jsvm, dst, capacity, out_len, out_cached),
        .v8 => spikeToJsonInto(cache_allocator, ctx, value, .v8, dst, capacity, out_len, out_cached),
        .escargot => escargotToJsonInto(cache_allocator, ctx, value, dst, capacity, out_len, out_cached),
        .hermes => hermesToJsonInto(cache_allocator, ctx, value, dst, capacity, out_len, out_cached),
    };
}

pub fn get(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsGet(ctx, object, key),
        .jsc => jscGet(ctx, object, key[0..key.len]),
        // Exception-preserving property reads (getter throws must not collapse to OOM).
        .escargot => escargotOp(backend_native.escargot.escargot_get_property_result(ctx, object, key.ptr)),
        .hermes => hermesOp(backend_native.hermes.hermes_get_property_result(ctx, object, key.ptr)),
        .jsvm => jsvmOp(backend_native.jsvm.jsvm_get_property_result(ctx, object, key.ptr)),
        .v8 => v8Op(backend_native.v8.v8_get_property_result(ctx, object, key.ptr)),
    };
}

pub fn call(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsCall(ctx, function, this_value, args),
        .jsc => jscCall(allocator, ctx, function, this_value, args),
        .escargot => escargotCall(ctx, function, this_value, args),
        .hermes => hermesCall(ctx, function, this_value, args),
        .jsvm => jsvmCall(ctx, function, this_value, args),
        .v8 => v8Call(ctx, function, this_value, args),
    };
}

/// `value` is consumed by the backend on both success and throw paths.
pub fn set(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8, value: ActiveEngine.Value) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsSet(ctx, object, key, value),
        .jsc => jscSet(ctx, object, key[0..key.len], value),
        .escargot => blk: {
            const c = backend_native.escargot;
            const r = c.escargot_set_property_result(ctx, object, key.ptr, value);
            // Consume value like setPropertyStr (bridge copies into the engine).
            ActiveEngine.freeValue(ctx, value);
            break :blk escargotOp(r);
        },
        .hermes => blk: {
            const c = backend_native.hermes;
            const r = c.hermes_set_property_result(ctx, object, key.ptr, value);
            ActiveEngine.freeValue(ctx, value);
            break :blk hermesOp(r);
        },
        .jsvm => blk: {
            const c = backend_native.jsvm;
            const r = c.jsvm_set_property_result(ctx, object, key.ptr, value);
            ActiveEngine.freeValue(ctx, value);
            break :blk jsvmOp(r);
        },
        .v8 => blk: {
            const c = backend_native.v8;
            const r = c.v8_set_property_result(ctx, object, key.ptr, value);
            ActiveEngine.freeValue(ctx, value);
            break :blk v8Op(r);
        },
    };
}

/// `new function(...args)`. Non-constructors throw a TypeError.
pub fn construct(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsConstruct(ctx, function, args),
        .jsc => jscConstruct(allocator, ctx, function, args),
        .escargot => escargotConstruct(ctx, function, args),
        .hermes => hermesConstruct(ctx, function, args),
        .jsvm => jsvmConstruct(ctx, function, args),
        .v8 => v8Construct(ctx, function, args),
    };
}

/// `key in object`, including the prototype chain. A non-object throws a TypeError.
pub fn has(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsHas(ctx, object, key),
        .jsc => jscHas(ctx, object, key[0..key.len]),
        .escargot => escargotHas(ctx, object, key),
        .hermes => hermesHas(ctx, object, key),
        .jsvm => jsvmHas(ctx, object, key),
        .v8 => v8Has(ctx, object, key),
    };
}

/// Non-strict `delete object[key]`: a non-configurable property yields false, not a throw. `object` goes through ToObject, so only undefined and null throw.
pub fn delete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsDelete(ctx, object, key),
        .jsc => jscDelete(ctx, object, key[0..key.len]),
        .escargot => escargotDelete(ctx, object, key),
        .hermes => hermesDelete(ctx, object, key),
        .jsvm => jsvmDelete(ctx, object, key),
        .v8 => v8Delete(ctx, object, key),
    };
}

pub fn deleteKey(ctx: ActiveEngine.Context, object: ActiveEngine.Value, backend_key: @import("property_keys.zig").BackendKey) BoolResult {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsDeleteAtom(ctx, object, @intCast(backend_key.atom)),
        .jsc => blk: {
            const m = backend_native.jsc;
            const common = backend_native.jsc_common;
            const intrinsics = jscObjectIntrinsics(ctx) orelse break :blk .out_of_memory;
            const key_val: m.jsc.JSValueRef = @ptrFromInt(backend_key.jsc_val);
            const args = [_]m.jsc.JSValueRef{ common.liftValue(@ptrCast(ctx), object), key_val };
            break :blk jscBoolResult(ctx, jscCallIntrinsic(ctx, intrinsics.delete, &args));
        },
        .jsvm => jsvmBoolOp(backend_native.jsvm.jsvm_delete_key_result(ctx, object, backend_key.ptr)),
        .v8 => v8BoolOp(backend_native.v8.v8_delete_key_result(ctx, object, backend_key.ptr)),
        .escargot => escargotDeleteKey(ctx, object, backend_key),
        .hermes => hermesBoolOp(backend_native.hermes.hermes_delete_atom_result(ctx, object, backend_key.ptr)),
    };
}

/// Equivalent to `Object.keys(object)`, returned as a new array.
pub fn keys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsKeys(ctx, object),
        .jsc => jscKeys(ctx, object),
        .escargot => escargotKeys(ctx, object),
        .hermes => hermesKeys(ctx, object),
        .jsvm => jsvmKeys(ctx, object),
        .v8 => v8Keys(ctx, object),
    };
}

/// Build an ECMAScript TypeError exception value wrapped in `Result.exception`.
pub fn typeError(ctx: ActiveEngine.Context, message: [:0]const u8) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => .{ .exception = qjsTypeError(ctx, message.ptr) },
        .jsc => jscTypeError(ctx, message[0..message.len]),
        .escargot => switch (escargotNewTypeError(ctx, message[0..message.len])) {
            .ok => |v| .{ .exception = v },
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
        },
        .hermes => switch (hermesNewTypeError(ctx, message[0..message.len])) {
            .ok => |v| .{ .exception = v },
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
        },
        .jsvm => switch (jsvmNewError(ctx, 1, message[0..message.len])) {
            .ok => |v| .{ .exception = v },
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
        },
        .v8 => switch (v8NewError(ctx, 1, message[0..message.len])) {
            .ok => |v| .{ .exception = v },
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
        },
    };
}

/// `value instanceof constructor`, honoring `Symbol.hasInstance`.
pub fn instanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsInstanceOf(ctx, value, constructor),
        .jsc => jscInstanceOf(ctx, value, constructor),
        .escargot => escargotInstanceOf(ctx, value, constructor),
        .hermes => hermesInstanceOf(ctx, value, constructor),
        .jsvm => jsvmInstanceOf(ctx, value, constructor),
        .v8 => v8InstanceOf(ctx, value, constructor),
    };
}

pub fn parseJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, input: []const u8) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsParseJson(allocator, ctx, input),
        .jsc => jscParseJson(allocator, ctx, input, true, false),
        .escargot => escargotOp(blk: {
            const c = backend_native.escargot;
            break :blk c.escargot_json_parse_result(ctx, input.ptr, input.len);
        }),
        .hermes => hermesOp(blk: {
            const c = backend_native.hermes;
            break :blk c.hermes_json_parse_result(ctx, input.ptr, input.len);
        }),
        .jsvm => jsvmOp(blk: {
            const c = backend_native.jsvm;
            break :blk c.jsvm_json_parse_result(ctx, input.ptr, input.len);
        }),
        .v8 => v8Op(blk: {
            const c = backend_native.v8;
            break :blk c.v8_json_parse_result(ctx, input.ptr, input.len);
        }),
    };
}

pub fn newError(ctx: ActiveEngine.Context, message: []const u8) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsNewError(ctx, message),
        .jsc => jscNewError(ctx, message),
        .escargot => escargotNewError(ctx, message),
        .hermes => hermesNewError(ctx, message),
        .jsvm => jsvmNewError(ctx, 0, message),
        .v8 => v8NewError(ctx, 0, message),
    };
}

pub fn newString(ctx: ActiveEngine.Context, input: []const u8) Result {
    if (consumeConstructorFault()) return .out_of_memory;
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsConstructorResult(ctx, ActiveEngine.newStringVal(ctx, input)),
        .jsc => jscNewString(ctx, input),
        .escargot, .hermes, .jsvm, .v8 => blk: {
            const v = ActiveEngine.newStringVal(ctx, input);
            break :blk if (v == null) .out_of_memory else .{ .ok = v };
        },
    };
}

/// Object construction follows the same no-pending-exception contract as strings. A constructor API has no exception output, so every backend-side allocation failure is reported as OUT_OF_MEMORY with a cleared output.
pub fn newObject(ctx: ActiveEngine.Context) Result {
    if (consumeConstructorFault()) return .out_of_memory;
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsConstructorResult(ctx, ActiveEngine.newObject(ctx)),
        .jsc => if (ActiveEngine.newObject(ctx)) |value| .{ .ok = value } else .out_of_memory,
        .escargot, .hermes, .jsvm, .v8 => if (ActiveEngine.newObject(ctx)) |value| .{ .ok = value } else .out_of_memory,
    };
}

/// `len` is already constrained to a valid native array length by the public caller. Backends which cannot allocate it return OUT_OF_MEMORY and retain no pending exception.
pub fn newArray(ctx: ActiveEngine.Context, len: u32) Result {
    if (consumeConstructorFault()) return .out_of_memory;
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsConstructorResult(ctx, ActiveEngine.newArray(ctx, len) orelse return .out_of_memory),
        .jsc => if (ActiveEngine.newArray(ctx, len)) |value| .{ .ok = value } else .out_of_memory,
        .escargot, .hermes, .jsvm, .v8 => if (ActiveEngine.newArray(ctx, len)) |value| .{ .ok = value } else .out_of_memory,
    };
}

pub fn newArrayBuffer(ctx: ActiveEngine.Context, bytes: []const u8) Result {
    const value = ActiveEngine.newArrayBufferCopyVal(ctx, bytes);
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => blk: {
            const m = backend.ActiveEngineModule;
            if (m.c_api.jsIsException(value)) break :blk .{ .exception = m.qjs.JS_GetException(ctx) };
            break :blk .{ .ok = value };
        },
        .jsc => if (value == null) .out_of_memory else .{ .ok = value },
        .escargot, .hermes, .jsvm, .v8 => if (value == null) .out_of_memory else .{ .ok = value },
    };
}

pub fn newAsciiString(ctx: ActiveEngine.Context, input: []const u8) Result {
    if (consumeConstructorFault()) return .out_of_memory;
    if (comptime backend.isV8Backend(backend.active_backend)) {
        const c = backend_native.v8;
        const v = c.v8_new_ascii_string(ctx, input.ptr, input.len);
        return if (v == null) .out_of_memory else .{ .ok = v };
    }
    if (comptime backend.isJsvmBackend(backend.active_backend)) {
        const c = backend_native.jsvm;
        const v = c.jsvm_new_ascii_string(ctx, input.ptr, input.len);
        return if (v == null) .out_of_memory else .{ .ok = v };
    }
    return newString(ctx, input);
}

pub fn newValidatedUtf8StringQjs(ctx: ActiveEngine.Context, input: []const u8) union(enum) {
    ok: ActiveEngine.Value,
    invalid_argument,
    out_of_memory,
} {
    if (comptime builtin.is_test) {
        if (common_mod.fail_next_constructor_for_testing) {
            if (!std.unicode.utf8ValidateSlice(input)) return .invalid_argument;
            common_mod.fail_next_constructor_for_testing = false;
            return .out_of_memory;
        }
    }
    const c = backend.ActiveEngineModule.c_api;
    var invalid: c_int = 0;
    const v = c.jsbay_qjs_new_utf8_string(ctx, input.ptr, input.len, &invalid);
    if (invalid != 0) return .invalid_argument;
    if (c.jsIsException(v)) {
        // jsbay_qjs_new_utf8_string leaves no pending exception; preserve InvalidArgument precedence over OOM.
        return if (!std.unicode.utf8ValidateSlice(input)) .invalid_argument else .out_of_memory;
    }
    return .{ .ok = v };
}

pub fn acquireBorrowedBuffer(ctx: ActiveEngine.Context, value: ActiveEngine.Value, known_obj: bool) BorrowedBufferResult {
    if (comptime backend.isJscApiBackend(backend.active_backend)) return jscAcquireBorrowedBuffer(ctx, value, known_obj);
    return switch (qjsBufferSlice(ctx, value)) {
        .ok => |bytes| .{ .ok = .{ .bytes = bytes } },
        .exception => |exc| .{ .exception = exc },
        .out_of_memory => .out_of_memory,
        .invalid_argument => .invalid_argument,
    };
}

pub fn copyBuffer(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    if (comptime backend.isJscApiBackend(backend.active_backend)) return jscCopyBufferAlloc(allocator, ctx, value);
    return switch (qjsBufferSlice(ctx, value)) {
        .ok => |source| .{ .ok = allocator.dupe(u8, source) catch return .out_of_memory },
        .exception => |exc| .{ .exception = exc },
        .out_of_memory => .out_of_memory,
        .invalid_argument => .invalid_argument,
    };
}

pub fn copyBufferInto(ctx: ActiveEngine.Context, value: ActiveEngine.Value, dst: ?[*]u8, capacity: usize, out_len: *usize) BytesIntoResult {
    return copyBufferIntoWithKnownObj(ctx, value, false, dst, capacity, out_len);
}

pub fn copyBufferIntoWithKnownObj(ctx: ActiveEngine.Context, value: ActiveEngine.Value, known_obj: bool, dst: ?[*]u8, capacity: usize, out_len: *usize) BytesIntoResult {
    return copyBufferIntoWithHints(ctx, value, known_obj, false, dst, capacity, out_len);
}

pub fn copyBufferIntoWithHints(ctx: ActiveEngine.Context, value: ActiveEngine.Value, known_obj: bool, known_ab: bool, dst: ?[*]u8, capacity: usize, out_len: *usize) BytesIntoResult {
    out_len.* = 0;
    if (comptime backend.isJscApiBackend(backend.active_backend)) return jscCopyBufferInto(ctx, value, known_obj, known_ab, dst, capacity, out_len);
    return switch (qjsBufferSlice(ctx, value)) {
        .ok => |source| blk: {
            out_len.* = source.len;
            const out_ptr = dst orelse break :blk .buffer_too_small;
            if (capacity < source.len) break :blk .buffer_too_small;
            if (source.len > 0) @memcpy(out_ptr[0..source.len], source);
            break :blk .ok;
        },
        .exception => |exc| .{ .exception = exc },
        .out_of_memory => .out_of_memory,
        .invalid_argument => .invalid_argument,
    };
}

pub fn parseJsonLocal(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, input: []const u8) Result {
    return parseJsonLocalClassified(allocator, ctx, input, false);
}

pub fn parseJsonLocalClassified(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, input: []const u8, known_ascii_no_nul: bool) Result {
    return switch (backend.active_backend) {
        .jsc => jscParseJson(allocator, ctx, input, false, known_ascii_no_nul),
        else => parseJson(allocator, ctx, input),
    };
}
