//! Raw Value operations for the public opaque-Value ABI.  Unlike the older convenience helpers, these preserve an arbitrary JavaScript throw value.

const std = @import("std");
const builtin = @import("builtin");
const backend = @import("../backend.zig");
const EvalResult = @import("../types.zig").EvalResult;
const ActiveEngine = backend.ActiveEngine;

/// Copy any backend exception into caller-owned storage without taking ownership of `result`. A null exception message signals allocation failure.
pub fn consumeEvalResult(allocator: std.mem.Allocator, result: EvalResult) union(enum) {
    completed,
    exception: ?[]u8,
} {
    const message = result.err orelse return .completed;
    const detail = if (message.len == 0) "script exception" else message;
    return .{ .exception = allocator.dupe(u8, detail) catch null };
}

pub const Result = union(enum) {
    ok: ActiveEngine.Value,
    exception: ActiveEngine.Value,
    out_of_memory,
};

/// Predicate-style operations report their boolean separately from a thrown JavaScript value, so `false` is never confused with an exception.
pub const BoolResult = union(enum) {
    ok: bool,
    exception: ActiveEngine.Value,
    out_of_memory,
};

/// Conversion results deliberately keep a thrown JavaScript value separate from allocation failure.  The older convenience helpers flatten both to null and drain exceptions, which is unsuitable for the typed C ABI.
pub const BytesResult = union(enum) {
    ok: []u8,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

pub const BufferSliceResult = union(enum) {
    ok: []const u8,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

pub const BorrowedBuffer = struct {
    bytes: []const u8,
    jsc_guard_obj: ?*anyopaque = null,

    pub fn deinit(self: *BorrowedBuffer, ctx: ActiveEngine.Context) void {
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            if (self.jsc_guard_obj) |raw_obj| {
                const m = @import("../backend/jsc.zig");
                const obj: m.jsc.JSObjectRef = @ptrCast(raw_obj);
                m.jsc.JSValueUnprotect(@ptrCast(ctx), obj);
                self.jsc_guard_obj = null;
            }
        }
    }
};

pub const BorrowedBufferResult = union(enum) {
    ok: BorrowedBuffer,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

pub const BytesIntoResult = union(enum) {
    ok,
    buffer_too_small,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

inline fn isAsciiOnly(bytes: []const u8) bool {
    var i: usize = 0;
    if (bytes.len >= 16) {
        const Vec = @Vector(16, u8);
        if (@reduce(.Or, @as(Vec, bytes[0..16].*)) >= 0x80) return false;
        i = 16;
        while (i + 64 <= bytes.len) {
            const limit = @min(i + 1024, bytes.len);
            var a0: Vec = @splat(0);
            var a1: Vec = @splat(0);
            var a2: Vec = @splat(0);
            var a3: Vec = @splat(0);
            while (i + 64 <= limit) : (i += 64) {
                a0 |= bytes[i..][0..16].*;
                a1 |= bytes[i + 16 ..][0..16].*;
                a2 |= bytes[i + 32 ..][0..16].*;
                a3 |= bytes[i + 48 ..][0..16].*;
            }
            if (@reduce(.Or, (a0 | a1) | (a2 | a3)) >= 0x80) return false;
        }
        var acc: Vec = @splat(0);
        while (i + 16 <= bytes.len) : (i += 16) {
            acc |= bytes[i..][0..16].*;
        }
        if (@reduce(.Or, acc) >= 0x80) return false;
    }
    var tail: u8 = 0;
    while (i < bytes.len) : (i += 1) tail |= bytes[i];
    return tail < 0x80;
}

/// Validate or transcode QuickJS WTF-8/UTF-8 bytes into caller buffer without heap allocation. Always sets `out_len.*` when input is valid UTF-8/WTF-8.
pub fn copyValidatedUtf8(dst: ?[*]u8, capacity: usize, out_len: *usize, src: []const u8) enum { ok, buffer_too_small, invalid_argument } {
    if (isAsciiOnly(src) or std.unicode.utf8ValidateSlice(src)) {
        out_len.* = src.len;
        const out_ptr = dst orelse return .buffer_too_small;
        if (capacity < src.len) return .buffer_too_small;
        if (src.len > 0) @memcpy(out_ptr[0..src.len], src);
        return .ok;
    }
    _ = std.unicode.Wtf8View.init(src) catch return .invalid_argument;
    out_len.* = src.len;
    const out_ptr = dst orelse return .buffer_too_small;
    if (capacity < src.len) return .buffer_too_small;
    if (src.len > 0) std.unicode.wtf8ToUtf8Lossy(out_ptr[0..src.len], src) catch return .invalid_argument;
    return .ok;
}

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
                const m = @import("../backend/jsc.zig");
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

/// JSON.stringify through the pristine intrinsic, copied into the caller buffer; when the buffer is too small the serialized bytes are cached for the retry.
fn escargotToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const c = @import("../backend/escargot/c_api.zig");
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

fn hermesToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const hc = @import("../backend/hermes/c_api.zig");
    const op = hermesOp(hc.hermes_json_stringify_result(ctx, value));
    const json_val = switch (op) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |val| val,
    };
    defer ActiveEngine.freeValue(ctx, json_val);
    if (ActiveEngine.isUndefined(ctx, json_val)) return .invalid_argument;
    const copy = @import("../backend/hermes/local_ops.zig").stringCopyUtf8Into;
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

pub fn get(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsGet(ctx, object, key),
        .jsc => jscGet(ctx, object, key[0..key.len]),
        // Exception-preserving property reads (getter throws must not collapse to OOM).
        .escargot => escargotOp(@import("../backend/escargot/c_api.zig").escargot_get_property_result(ctx, object, key.ptr)),
        .hermes => hermesOp(@import("../backend/hermes/c_api.zig").hermes_get_property_result(ctx, object, key.ptr)),
        .jsvm => jsvmOp(@import("../backend/jsvm/c_api.zig").jsvm_get_property_result(ctx, object, key.ptr)),
        .v8 => v8Op(@import("../backend/v8/c_api.zig").v8_get_property_result(ctx, object, key.ptr)),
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
            const c = @import("../backend/escargot/c_api.zig");
            const r = c.escargot_set_property_result(ctx, object, key.ptr, value);
            // Consume value like setPropertyStr (bridge copies into the engine).
            ActiveEngine.freeValue(ctx, value);
            break :blk escargotOp(r);
        },
        .hermes => blk: {
            const c = @import("../backend/hermes/c_api.zig");
            const r = c.hermes_set_property_result(ctx, object, key.ptr, value);
            ActiveEngine.freeValue(ctx, value);
            break :blk hermesOp(r);
        },
        .jsvm => blk: {
            const c = @import("../backend/jsvm/c_api.zig");
            const r = c.jsvm_set_property_result(ctx, object, key.ptr, value);
            ActiveEngine.freeValue(ctx, value);
            break :blk jsvmOp(r);
        },
        .v8 => blk: {
            const c = @import("../backend/v8/c_api.zig");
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
            const m = @import("../backend/jsc.zig");
            const common = @import("../backend/jsc/common.zig");
            const intrinsics = jscObjectIntrinsics(ctx) orelse break :blk .out_of_memory;
            const key_val: m.jsc.JSValueRef = @ptrFromInt(backend_key.jsc_val);
            const args = [_]m.jsc.JSValueRef{ common.liftValue(@ptrCast(ctx), object), key_val };
            break :blk jscBoolResult(ctx, jscCallIntrinsic(ctx, intrinsics.delete, &args));
        },
        .jsvm => jsvmBoolOp(@import("../backend/jsvm/c_api.zig").jsvm_delete_key_result(ctx, object, backend_key.ptr)),
        .v8 => v8BoolOp(@import("../backend/v8/c_api.zig").v8_delete_key_result(ctx, object, backend_key.ptr)),
        .escargot => escargotDeleteKey(ctx, object, backend_key),
        .hermes => hermesBoolOp(@import("../backend/hermes/c_api.zig").hermes_delete_atom_result(ctx, object, backend_key.ptr)),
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
            const c = @import("../backend/escargot/c_api.zig");
            break :blk c.escargot_json_parse_result(ctx, input.ptr, input.len);
        }),
        .hermes => hermesOp(blk: {
            const c = @import("../backend/hermes/c_api.zig");
            break :blk c.hermes_json_parse_result(ctx, input.ptr, input.len);
        }),
        .jsvm => jsvmOp(blk: {
            const c = @import("../backend/jsvm/c_api.zig");
            break :blk c.jsvm_json_parse_result(ctx, input.ptr, input.len);
        }),
        .v8 => v8Op(blk: {
            const c = @import("../backend/v8/c_api.zig");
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

/// Typed string construction keeps JSC's UTF-16 allocation failure distinct from an empty JavaScript string.
var fail_next_constructor_for_testing = false;

/// Test-only allocation fault seam for the typed constructor status contract. It is deliberately not a C export.
pub fn failNextConstructorForTesting() void {
    if (builtin.is_test) fail_next_constructor_for_testing = true;
}

pub fn peekConstructorFaultForTesting() bool {
    return builtin.is_test and fail_next_constructor_for_testing;
}

pub fn consumeConstructorFault() bool {
    if (!builtin.is_test or !fail_next_constructor_for_testing) return false;
    fail_next_constructor_for_testing = false;
    return true;
}

var fail_next_key_allocation_for_testing = false;

/// Test-only fault seam for the next property-key copy inside property ops.
pub fn failNextKeyAllocationForTesting() void {
    if (builtin.is_test) fail_next_key_allocation_for_testing = true;
}

pub fn consumeKeyFault() bool {
    if (!builtin.is_test or !fail_next_key_allocation_for_testing) return false;
    fail_next_key_allocation_for_testing = false;
    return true;
}

fn qjsConstructorResult(ctx: ActiveEngine.Context, value: ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    if (m.c_api.jsIsException(value)) {
        // Constructors without an out_exception cannot expose a live throw value. Consume it so no pending exception poisons the next call.
        ActiveEngine.freeValue(ctx, value);
        const exception = m.qjs.JS_GetException(ctx);
        ActiveEngine.freeValue(ctx, exception);
        return .out_of_memory;
    }
    return .{ .ok = value };
}

/// Typed string construction keeps JSC's UTF-16 allocation failure distinct from an empty JavaScript string and never publishes a QJS exception tag.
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
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const c = backend.ActiveEngineModule.c_api;
        const v = c.jsbay_qjs_new_ascii_string(ctx, input.ptr, input.len);
        return qjsConstructorResult(ctx, v);
    }
    if (comptime backend.isV8Backend(backend.active_backend)) {
        const c = @import("../backend/v8/c_api.zig");
        const v = c.v8_new_ascii_string(ctx, input.ptr, input.len);
        return if (v == null) .out_of_memory else .{ .ok = v };
    }
    if (comptime backend.isJsvmBackend(backend.active_backend)) {
        const c = @import("../backend/jsvm/c_api.zig");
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
        if (fail_next_constructor_for_testing) {
            if (!std.unicode.utf8ValidateSlice(input)) return .invalid_argument;
            fail_next_constructor_for_testing = false;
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

fn qjsBufferSlice(ctx: ActiveEngine.Context, value: ActiveEngine.Value) BufferSliceResult {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        var ptr: ?[*]u8 = null;
        var size: usize = 0;
        if (m.c_api.jsbay_qjs_buffer_window(value, &ptr, &size) != m.c_api.QJS_BUF_LIVE) {
            return .invalid_argument;
        }
        if (size == 0) return .{ .ok = @as([*]const u8, @ptrFromInt(@alignOf(u8)))[0..0] };
        const raw = ptr orelse return .invalid_argument;
        return .{ .ok = raw[0..size] };
    }
    if (ActiveEngine.getArrayBufferSliceVal(ctx, value)) |bytes| return .{ .ok = bytes };
    const source: []const u8 = if (ActiveEngine.getTypedArrayBytesVal(ctx, value)) |view|
        view.bytes
    else if (ActiveEngine.dataViewInfo(ctx, value)) |view|
        view.bytes[view.byte_offset .. view.byte_offset + view.byte_length]
    else
        return .invalid_argument;
    return .{ .ok = source };
}

const JscBufferWindow = struct {
    buffer: @import("../backend/jsc.zig").jsc.JSObjectRef,
    source: @import("../backend/jsc.zig").jsc.JSObjectRef,
    byte_offset: usize,
    byte_length: usize,
};

const JscWindowResult = union(enum) {
    ok: JscBufferWindow,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

fn jscResolveBufferWindow(ctx: ActiveEngine.Context, value: ActiveEngine.Value) JscWindowResult {
    const m = @import("../backend/jsc.zig");
    const intrinsics = @import("../backend/jsc/value.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const effective = @import("../backend/jsc/common.zig").liftValue(ctx_ref, value);
    if (!m.jsc.JSValueIsObject(ctx_ref, effective)) return .invalid_argument;

    var exception: m.jsc.JSValueRef = null;
    const kind = m.jsc.JSValueGetTypedArrayType(ctx_ref, effective, &exception);
    if (exception != null) return jscBufferExceptionWindow(ctx, exception);

    var buffer: m.jsc.JSObjectRef = undefined;
    var byte_offset: usize = 0;
    var byte_length: usize = 0;
    if (kind == m.jsc.kJSTypedArrayTypeArrayBuffer) {
        buffer = @constCast(effective);
        byte_length = m.jsc.JSObjectGetArrayBufferByteLength(ctx_ref, buffer, &exception);
        if (exception != null) return jscBufferExceptionWindow(ctx, exception);
    } else {
        buffer = m.jsc.JSObjectGetTypedArrayBuffer(ctx_ref, @constCast(effective), &exception);
        if (exception != null) return jscBufferExceptionWindow(ctx, exception);
        if (buffer == null) return .invalid_argument;

        const validator = if (kind == m.jsc.kJSTypedArrayTypeNone)
            intrinsics.dataViewByteLengthGetter(@ptrCast(ctx))
        else
            intrinsics.typedArrayValues(@ptrCast(ctx));
        const validate = validator orelse return .out_of_memory;
        const validation_result = m.jsc.JSObjectCallAsFunction(ctx_ref, validate, @constCast(effective), 0, null, &exception);
        if (exception != null) return jscBufferExceptionWindow(ctx, exception);
        if (validation_result == null) return .out_of_memory;

        byte_offset = m.jsc.JSObjectGetTypedArrayByteOffset(ctx_ref, @constCast(effective), &exception);
        if (exception != null) return jscBufferExceptionWindow(ctx, exception);
        byte_length = m.jsc.JSObjectGetTypedArrayByteLength(ctx_ref, @constCast(effective), &exception);
        if (exception != null) return jscBufferExceptionWindow(ctx, exception);
    }
    m.jsc.JSValueProtect(ctx_ref, buffer);
    errdefer m.jsc.JSValueUnprotect(ctx_ref, buffer);

    exception = null;
    const source = m.jsc.JSObjectMakeTypedArrayWithArrayBufferAndOffset(ctx_ref, @intCast(m.jsc.kJSTypedArrayTypeUint8Array), buffer, byte_offset, byte_length, &exception);
    if (source == null or exception != null) {
        m.jsc.JSValueUnprotect(ctx_ref, buffer);
        return jscBufferExceptionWindow(ctx, exception);
    }
    m.jsc.JSValueProtect(ctx_ref, source);
    return .{ .ok = .{
        .buffer = buffer,
        .source = source,
        .byte_offset = byte_offset,
        .byte_length = byte_length,
    } };
}

fn jscCopyViaTempTypedArray(ctx: ActiveEngine.Context, window: JscBufferWindow, dst_out: []u8) union(enum) { ok, exception: ActiveEngine.Value, out_of_memory, invalid_argument } {
    const m = @import("../backend/jsc.zig");
    const intrinsics = @import("../backend/jsc/value.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    var exception: m.jsc.JSValueRef = null;
    if (intrinsics.acquireCopyScratch(ctx, window.byte_length)) |scratch| {
        defer scratch.release();
        const args = [_]m.jsc.JSValueRef{window.source};
        const set_result = m.jsc.JSObjectCallAsFunction(ctx_ref, scratch.set_fn, scratch.dest_ta, args.len, &args, &exception);
        if (exception != null or set_result == null) {
            return if (exception != null) switch (jscBufferExceptionWindow(ctx, exception)) {
                .ok => unreachable,
                .exception => |e| .{ .exception = e },
                .out_of_memory => .out_of_memory,
                .invalid_argument => .invalid_argument,
            } else .out_of_memory;
        }
        @memcpy(dst_out, scratch.dest_ptr[0..window.byte_length]);
        return .ok;
    }

    const destination = m.jsc.JSObjectMakeTypedArray(ctx_ref, @intCast(m.jsc.kJSTypedArrayTypeUint8Array), window.byte_length, &exception);
    if (destination == null or exception != null) {
        return switch (jscBufferExceptionWindow(ctx, exception)) {
            .ok => unreachable,
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
            .invalid_argument => .invalid_argument,
        };
    }
    m.jsc.JSValueProtect(ctx_ref, destination);
    defer m.jsc.JSValueUnprotect(ctx_ref, destination);

    const set_fn = intrinsics.typedArraySet(@ptrCast(ctx)) orelse return .out_of_memory;
    const args = [_]m.jsc.JSValueRef{window.source};
    exception = null;
    const set_result = m.jsc.JSObjectCallAsFunction(ctx_ref, set_fn, destination, args.len, &args, &exception);
    if (exception != null or set_result == null) {
        return if (exception != null) switch (jscBufferExceptionWindow(ctx, exception)) {
            .ok => unreachable,
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
            .invalid_argument => .invalid_argument,
        } else .out_of_memory;
    }

    exception = null;
    const copied_len = m.jsc.JSObjectGetTypedArrayByteLength(ctx_ref, destination, &exception);
    if (exception != null or copied_len != window.byte_length) {
        return if (exception != null) switch (jscBufferExceptionWindow(ctx, exception)) {
            .ok => unreachable,
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
            .invalid_argument => .invalid_argument,
        } else .out_of_memory;
    }
    const ptr = m.jsc.JSObjectGetTypedArrayBytesPtr(ctx_ref, destination, &exception);
    if (exception != null or (ptr == null and copied_len != 0)) {
        return if (exception != null) switch (jscBufferExceptionWindow(ctx, exception)) {
            .ok => unreachable,
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
            .invalid_argument => .invalid_argument,
        } else .out_of_memory;
    }
    if (copied_len > 0) @memcpy(dst_out, @as([*]const u8, @ptrCast(ptr.?))[0..copied_len]);
    return .ok;
}

fn jscCopyBufferAlloc(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const window = switch (jscResolveBufferWindow(ctx, value)) {
        .ok => |w| w,
        .exception => |exc| return .{ .exception = exc },
        .out_of_memory => return .out_of_memory,
        .invalid_argument => return .invalid_argument,
    };
    defer {
        m.jsc.JSValueUnprotect(ctx_ref, window.source);
        m.jsc.JSValueUnprotect(ctx_ref, window.buffer);
    }
    const out = allocator.alloc(u8, window.byte_length) catch return .out_of_memory;
    errdefer allocator.free(out);
    if (window.byte_length > 0) {
        switch (jscCopyViaTempTypedArray(ctx, window, out)) {
            .ok => {},
            .exception => |exc| {
                allocator.free(out);
                return .{ .exception = exc };
            },
            .out_of_memory => {
                allocator.free(out);
                return .out_of_memory;
            },
            .invalid_argument => {
                allocator.free(out);
                return .invalid_argument;
            },
        }
    }
    return .{ .ok = out };
}

fn jscCopyBufferInto(ctx: ActiveEngine.Context, value: ActiveEngine.Value, known_obj: bool, known_ab: bool, dst: ?[*]u8, capacity: usize, out_len: *usize) BytesIntoResult {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const effective = if (known_obj or known_ab) value else @import("../backend/jsc/common.zig").liftValue(ctx_ref, value);
    if (!known_obj and !known_ab and !m.jsc.JSValueIsObject(ctx_ref, effective)) return .invalid_argument;

    var exception: m.jsc.JSValueRef = null;
    const kind = if (known_ab) @as(c_uint, @intCast(m.jsc.kJSTypedArrayTypeArrayBuffer)) else m.jsc.JSValueGetTypedArrayType(ctx_ref, effective, &exception);
    if (exception != null) {
        return switch (jscBufferExceptionWindow(ctx, exception)) {
            .ok => unreachable,
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
            .invalid_argument => .invalid_argument,
        };
    }

    // Fast path for non-empty live ArrayBuffers: skips redundant protect/unprotect on buffer and allocates only the source view so destination remains transferable.
    if (kind == m.jsc.kJSTypedArrayTypeArrayBuffer) {
        const buffer: m.jsc.JSObjectRef = @constCast(effective);
        const ab_len = m.jsc.JSObjectGetArrayBufferByteLength(ctx_ref, buffer, &exception);
        if (exception != null) {
            return switch (jscBufferExceptionWindow(ctx, exception)) {
                .ok => unreachable,
                .exception => |e| .{ .exception = e },
                .out_of_memory => .out_of_memory,
                .invalid_argument => .invalid_argument,
            };
        }
        if (ab_len > 0) {
            out_len.* = ab_len;
            const out_ptr = dst orelse return .buffer_too_small;
            if (capacity < ab_len) return .buffer_too_small;
            const source = m.jsc.JSObjectMakeTypedArrayWithArrayBufferAndOffset(ctx_ref, @intCast(m.jsc.kJSTypedArrayTypeUint8Array), buffer, 0, ab_len, &exception);
            if (source == null or exception != null) {
                return switch (jscBufferExceptionWindow(ctx, exception)) {
                    .ok => unreachable,
                    .exception => |e| .{ .exception = e },
                    .out_of_memory => .out_of_memory,
                    .invalid_argument => .invalid_argument,
                };
            }
            // Keep `source` on C stack across synchronous `TypedArray.prototype.set` so JSC conservative stack scanning retains it without JSValueProtect/Unprotect hash churn.
            return switch (jscCopyViaTempTypedArray(ctx, .{
                .buffer = buffer,
                .source = source,
                .byte_offset = 0,
                .byte_length = ab_len,
            }, out_ptr[0..ab_len])) {
                .ok => .ok,
                .exception => |exc| .{ .exception = exc },
                .out_of_memory => .out_of_memory,
                .invalid_argument => .invalid_argument,
            };
        }
    }

    const window = switch (jscResolveBufferWindow(ctx, value)) {
        .ok => |w| w,
        .exception => |exc| return .{ .exception = exc },
        .out_of_memory => return .out_of_memory,
        .invalid_argument => return .invalid_argument,
    };
    defer {
        m.jsc.JSValueUnprotect(ctx_ref, window.source);
        m.jsc.JSValueUnprotect(ctx_ref, window.buffer);
    }
    out_len.* = window.byte_length;
    const out_ptr = dst orelse return .buffer_too_small;
    if (capacity < window.byte_length) return .buffer_too_small;
    if (window.byte_length == 0) return .ok;

    return switch (jscCopyViaTempTypedArray(ctx, window, out_ptr[0..window.byte_length])) {
        .ok => .ok,
        .exception => |exc| .{ .exception = exc },
        .out_of_memory => .out_of_memory,
        .invalid_argument => .invalid_argument,
    };
}

fn jscAcquireBorrowedBuffer(ctx: ActiveEngine.Context, value: ActiveEngine.Value, known_obj: bool) BorrowedBufferResult {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const effective = if (known_obj) value else @import("../backend/jsc/common.zig").liftValue(ctx_ref, value);
    if (!known_obj and !m.jsc.JSValueIsObject(ctx_ref, effective)) return .invalid_argument;

    var exception: m.jsc.JSValueRef = null;
    const kind = m.jsc.JSValueGetTypedArrayType(ctx_ref, effective, &exception);
    if (exception != null) return jscBufferExceptionBorrow(ctx, exception);

    // Direct non-empty live ArrayBuffers avoid intermediate TypedArray creation and rely on BufferBorrowGuard (no re-entrant JS/GC/teardown) for lifetime safety during the callback.
    if (kind == m.jsc.kJSTypedArrayTypeArrayBuffer) {
        const buffer: m.jsc.JSObjectRef = @constCast(effective);
        const ab_len = m.jsc.JSObjectGetArrayBufferByteLength(ctx_ref, buffer, &exception);
        if (exception != null) return jscBufferExceptionBorrow(ctx, exception);
        if (ab_len > 0) {
            const ptr = m.jsc.JSObjectGetArrayBufferBytesPtr(ctx_ref, buffer, &exception);
            if (exception != null) return jscBufferExceptionBorrow(ctx, exception);
            const raw = ptr orelse return .out_of_memory;
            return .{ .ok = .{
                .bytes = @as([*]const u8, @ptrCast(raw))[0..ab_len],
                .jsc_guard_obj = null,
            } };
        }
    }

    const window = switch (jscResolveBufferWindow(ctx, value)) {
        .ok => |w| w,
        .exception => |exc| return .{ .exception = exc },
        .out_of_memory => return .out_of_memory,
        .invalid_argument => return .invalid_argument,
    };
    m.jsc.JSValueUnprotect(ctx_ref, window.source);
    var buffer_kept = false;
    defer if (!buffer_kept) m.jsc.JSValueUnprotect(ctx_ref, window.buffer);

    if (window.byte_length == 0) return .{ .ok = .{ .bytes = &.{} } };

    // Validate backing length before acquiring the transient data pointer so no JSC API calls run while the raw pointer is exposed.
    const total_len = m.jsc.JSObjectGetArrayBufferByteLength(ctx_ref, window.buffer, &exception);
    if (exception != null) return jscBufferExceptionBorrow(ctx, exception);
    if (window.byte_offset > total_len or window.byte_length > total_len - window.byte_offset) return .invalid_argument;

    const ptr = m.jsc.JSObjectGetArrayBufferBytesPtr(ctx_ref, window.buffer, &exception);
    if (exception != null) return jscBufferExceptionBorrow(ctx, exception);
    const raw = ptr orelse return .out_of_memory;
    buffer_kept = true;
    return .{ .ok = .{
        .bytes = @as([*]const u8, @ptrCast(raw))[window.byte_offset .. window.byte_offset + window.byte_length],
        .jsc_guard_obj = @ptrCast(window.buffer),
    } };
}

fn jscBufferExceptionWindow(ctx: ActiveEngine.Context, exception: @import("../backend/jsc.zig").jsc.JSValueRef) JscWindowResult {
    const m = @import("../backend/jsc.zig");
    const thrown = exception orelse return .out_of_memory;
    if (m.jsc.JSValueIsObject(@ptrCast(ctx), thrown)) {
        const type_error_prototype = @import("../backend/jsc/value.zig").typeErrorPrototype(@ptrCast(ctx));
        if (type_error_prototype) |prototype| {
            if (m.jsc.JSValueIsStrictEqual(@ptrCast(ctx), m.jsc.JSObjectGetPrototype(@ptrCast(ctx), @constCast(thrown)), prototype)) return .invalid_argument;
        }
    }
    return .{ .exception = ActiveEngine.dupValue(ctx, thrown) };
}

fn jscBufferExceptionBorrow(ctx: ActiveEngine.Context, exception: @import("../backend/jsc.zig").jsc.JSValueRef) BorrowedBufferResult {
    return switch (jscBufferExceptionWindow(ctx, exception)) {
        .ok => unreachable,
        .exception => |e| .{ .exception = e },
        .out_of_memory => .out_of_memory,
        .invalid_argument => .invalid_argument,
    };
}

fn qjsGet(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) Result {
    const m = backend.ActiveEngineModule;
    const value = m.qjs.JS_GetPropertyStr(ctx, object, key.ptr);
    if (m.c_api.jsIsException(value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    return .{ .ok = value };
}

fn qjsCall(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    const argc = std.math.cast(c_int, args.len) orelse return .out_of_memory;
    const value = m.qjs.JS_Call(ctx, function, this_value, argc, @constCast(args.ptr));
    if (m.c_api.jsIsException(value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    return .{ .ok = value };
}

fn qjsSet(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8, value: ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    if (m.qjs.JS_SetPropertyStr(ctx, object, key.ptr, value) < 0) return .{ .exception = m.qjs.JS_GetException(ctx) };
    return .{ .ok = ActiveEngine.undefinedValue() };
}

fn qjsPendingException(ctx: ActiveEngine.Context) ActiveEngine.Value {
    return backend.ActiveEngineModule.qjs.JS_GetException(ctx);
}

fn qjsTypeError(ctx: ActiveEngine.Context, message: [*:0]const u8) ActiveEngine.Value {
    const m = backend.ActiveEngineModule;
    _ = m.qjs.JS_ThrowTypeError(ctx, "%s", message);
    return qjsPendingException(ctx);
}

/// Atom creation fails only on allocation failure. The engine leaves its out-of-memory error pending; consume it so the next call starts clean.
fn qjsKeyAtom(ctx: ActiveEngine.Context, key: [:0]const u8) ?u32 {
    const m = backend.ActiveEngineModule;
    const atom = m.qjs.JS_NewAtomLen(ctx, key.ptr, key.len);
    if (atom != 0) return atom;
    m.qjs.JS_FreeValue(ctx, qjsPendingException(ctx));
    return null;
}

fn qjsConstruct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    const argc = std.math.cast(c_int, args.len) orelse return .out_of_memory;
    const value = m.qjs.JS_CallConstructor(ctx, function, argc, @constCast(args.ptr));
    if (m.c_api.jsIsException(value)) return .{ .exception = qjsPendingException(ctx) };
    return .{ .ok = value };
}

fn qjsHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const m = backend.ActiveEngineModule;
    // JS_HasProperty reports false for primitives; the `in` operator throws.
    if (m.c_api.jsbay_qjs_JS_IsObject(object) == 0) return .{ .exception = qjsTypeError(ctx, "cannot use 'in' operator to search for a key in a non-object") };
    const atom = qjsKeyAtom(ctx, key) orelse return .out_of_memory;
    defer m.qjs.JS_FreeAtom(ctx, atom);
    const found = m.qjs.JS_HasProperty(ctx, object, atom);
    if (found < 0) return .{ .exception = qjsPendingException(ctx) };
    return .{ .ok = found != 0 };
}

fn qjsDeleteAtom(ctx: ActiveEngine.Context, object: ActiveEngine.Value, atom: backend.ActiveEngineModule.qjs.JSAtom) BoolResult {
    const m = backend.ActiveEngineModule;
    const target = m.qjs.JS_ToObject(ctx, object);
    if (m.c_api.jsIsException(target)) return .{ .exception = qjsPendingException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, target);
    // Flags 0 selects non-strict semantics: refusal is false, not a TypeError.
    const deleted = m.qjs.JS_DeleteProperty(ctx, target, atom, 0);
    if (deleted < 0) return .{ .exception = qjsPendingException(ctx) };
    return .{ .ok = deleted != 0 };
}

fn qjsDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const m = backend.ActiveEngineModule;
    const atom = qjsKeyAtom(ctx, key) orelse return .out_of_memory;
    defer m.qjs.JS_FreeAtom(ctx, atom);
    return qjsDeleteAtom(ctx, object, atom);
}

fn qjsKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const m = backend.ActiveEngineModule;
    const target = m.qjs.JS_ToObject(ctx, object);
    if (m.c_api.jsIsException(target)) return .{ .exception = qjsPendingException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, target);
    var table: [*c]m.qjs.JSPropertyEnum = null;
    var count: u32 = 0;
    if (m.qjs.JS_GetOwnPropertyNames(ctx, &table, &count, target, m.qjs.JS_GPN_STRING_MASK | m.qjs.JS_GPN_ENUM_ONLY) < 0) {
        return .{ .exception = qjsPendingException(ctx) };
    }
    defer m.qjs.JS_FreePropertyEnum(ctx, table, count);
    const array = m.qjs.JS_NewArray(ctx);
    if (m.c_api.jsIsException(array)) return .{ .exception = qjsPendingException(ctx) };
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const name = m.qjs.JS_AtomToString(ctx, table[index].atom);
        if (m.c_api.jsIsException(name)) {
            m.qjs.JS_FreeValue(ctx, array);
            return .{ .exception = qjsPendingException(ctx) };
        }
        // Define rather than assign so Object.keys' CreateDataProperty is matched and a page-installed Array.prototype setter never runs. JS_DefinePropertyValueUint32 consumes `name` on success and failure.
        if (m.qjs.JS_DefinePropertyValueUint32(ctx, array, index, name, m.qjs.JS_PROP_C_W_E | m.qjs.JS_PROP_THROW) < 0) {
            m.qjs.JS_FreeValue(ctx, array);
            return .{ .exception = qjsPendingException(ctx) };
        }
    }
    return .{ .ok = array };
}

fn qjsInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const m = backend.ActiveEngineModule;
    const result = m.JS_IsInstanceOf(ctx, value, constructor);
    if (result < 0) return .{ .exception = qjsPendingException(ctx) };
    return .{ .ok = result != 0 };
}

fn qjsParseJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, input: []const u8) Result {
    const m = backend.ActiveEngineModule;
    var stack_buf: [1024]u8 = undefined;
    if (input.len < stack_buf.len) {
        if (input.len > 0) @memcpy(stack_buf[0..input.len], input);
        stack_buf[input.len] = 0;
        const value = m.qjs.JS_ParseJSON(ctx, stack_buf[0..input.len :0].ptr, input.len, "<json>");
        if (m.c_api.jsIsException(value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
        return .{ .ok = value };
    }
    const bytes = allocator.dupeSentinel(u8, input, 0) catch return .out_of_memory;
    defer allocator.free(bytes);
    const value = m.qjs.JS_ParseJSON(ctx, bytes.ptr, bytes.len, "<json>");
    if (m.c_api.jsIsException(value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    return .{ .ok = value };
}

fn qjsNewError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const m = backend.ActiveEngineModule;
    const error_value = m.qjs.JS_NewError(ctx);
    if (m.c_api.jsIsException(error_value)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    const text = m.qjs.JS_NewStringLen(ctx, message.ptr, message.len);
    if (m.c_api.jsIsException(text)) {
        m.qjs.JS_FreeValue(ctx, error_value);
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    // Define an own data property: assignment may invoke a poisoned Error.prototype.message setter and leave a pending exception behind.
    const flags = m.qjs.JS_PROP_WRITABLE | m.qjs.JS_PROP_CONFIGURABLE;
    if (m.qjs.JS_DefinePropertyValueStr(ctx, error_value, "message", text, flags) < 0) {
        m.qjs.JS_FreeValue(ctx, error_value);
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    return .{ .ok = error_value };
}

fn qjsBytes(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = backend.ActiveEngineModule;
    var len: usize = 0;
    const text = m.qjs.JS_ToCStringLen(ctx, &len, value) orelse return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeCString(ctx, text);
    const bytes = allocator.dupe(u8, text[0..len]) catch return .out_of_memory;
    return .{ .ok = bytes };
}

fn qjsToUtf8(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    return qjsBytes(allocator, ctx, value);
}

fn qjsToJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = backend.ActiveEngineModule;
    const json = m.qjs.JS_JSONStringify(ctx, value, m.c_api.JS_UNDEFINED, m.c_api.JS_UNDEFINED);
    if (m.c_api.jsIsException(json)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, json);
    if (m.c_api.jsIsUndefined(json)) return .invalid_argument;
    return qjsBytes(allocator, ctx, json);
}

fn cacheQjsJsonRetry(
    cache_allocator: ?std.mem.Allocator,
    out_len: usize,
    out_cached: *?[]u8,
    ctx: anytype,
) void {
    const alloc = cache_allocator orelse return;
    if (out_len == 0) return;
    const buf = alloc.alloc(u8, out_len) catch return;
    var retry_len: usize = 0;
    if (ctx.copy(buf, &retry_len) and retry_len == buf.len) {
        out_cached.* = buf;
    } else {
        alloc.free(buf);
    }
}

fn qjsToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const m = backend.ActiveEngineModule;
    const json = m.qjs.JS_JSONStringify(ctx, value, m.c_api.JS_UNDEFINED, m.c_api.JS_UNDEFINED);
    if (m.c_api.jsIsException(json)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, json);
    if (m.c_api.jsIsUndefined(json)) return .invalid_argument;
    const ascii_rc = m.c_api.jsbay_qjs_copy_utf8_into(json, dst, capacity, out_len);
    if (ascii_rc == 0) return .ok;
    if (ascii_rc == 2) {
        const AsciiCopier = struct {
            val: ActiveEngine.Value,
            pub inline fn copy(self: @This(), buf: []u8, retry_len: *usize) bool {
                return m.c_api.jsbay_qjs_copy_utf8_into(self.val, buf.ptr, buf.len, retry_len) == 0;
            }
        };
        cacheQjsJsonRetry(cache_allocator, out_len.*, out_cached, AsciiCopier{ .val = json });
        return .buffer_too_small;
    }
    var len: usize = 0;
    const text = m.qjs.JS_ToCStringLen(ctx, &len, json) orelse return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeCString(ctx, text);
    return switch (copyValidatedUtf8(dst, capacity, out_len, text[0..len])) {
        .ok => .ok,
        .buffer_too_small => blk: {
            const SliceCopier = struct {
                src: []const u8,
                pub inline fn copy(self: @This(), buf: []u8, retry_len: *usize) bool {
                    return copyValidatedUtf8(buf.ptr, buf.len, retry_len, self.src) == .ok;
                }
            };
            cacheQjsJsonRetry(cache_allocator, out_len.*, out_cached, SliceCopier{ .src = text[0..len] });
            break :blk .buffer_too_small;
        },
        .invalid_argument => .invalid_argument,
    };
}

fn jscGet(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: []const u8) Result {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    var exception: m.jsc.JSValueRef = null;
    const target = m.jsc.JSValueToObject(ctx_ref, common.liftValue(ctx_ref, object), &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (target == null) return .out_of_memory;
    const name = @import("../backend/jsc/common.zig").jsStringFromSlice(key) orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(name);
    const value = m.jsc.JSObjectGetProperty(ctx_ref, target, name, &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (value == null) return .out_of_memory;
    m.jsc.JSValueProtect(ctx_ref, value);
    return .{ .ok = value };
}

fn jscCall(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const common = @import("../backend/jsc/common.zig");
    const lifted_function = common.liftValue(ctx_ref, function);
    if (!m.jsc.JSValueIsObject(ctx_ref, lifted_function)) {
        // Ask JSC itself for the ECMAScript TypeError.  Boxing first keeps undefined/null valid JSC values and avoids passing a primitive to JSObjectCallAsFunction, which requires an object pointer.
        var type_error: m.jsc.JSValueRef = null;
        const boxed = m.jsc.JSValueToObject(ctx_ref, lifted_function, &type_error);
        if (type_error != null) {
            m.jsc.JSValueProtect(ctx_ref, type_error);
            return .{ .exception = type_error };
        }
        if (boxed == null) return .out_of_memory;
        _ = m.jsc.JSObjectCallAsFunction(ctx_ref, boxed, m.jsc.JSContextGetGlobalObject(ctx_ref), 0, null, &type_error);
        if (type_error != null) {
            m.jsc.JSValueProtect(ctx_ref, type_error);
            return .{ .exception = type_error };
        }
        // A boxed primitive cannot be callable, but keep an owned fallback for an implementation that does not populate `type_error`.
        const error_result = jscNewError(ctx, "value is not callable");
        return switch (error_result) {
            .ok => |value| .{ .exception = value },
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
        };
    }
    const target: m.jsc.JSObjectRef = @ptrCast(@constCast(lifted_function));
    const lifted_this = common.liftValue(ctx_ref, this_value);
    var exception: m.jsc.JSValueRef = null;
    const inline_cap = 8;
    if (m.jsc.JSValueIsObject(ctx_ref, lifted_this)) {
        var stack_args: [inline_cap]m.jsc.JSValueRef = undefined;
        var heap_args = std.ArrayList(m.jsc.JSValueRef).empty;
        defer heap_args.deinit(allocator);
        const call_args: []const m.jsc.JSValueRef = if (args.len <= inline_cap) blk: {
            for (args, 0..) |arg, idx| stack_args[idx] = common.liftValue(ctx_ref, arg);
            break :blk stack_args[0..args.len];
        } else blk: {
            heap_args.ensureTotalCapacityPrecise(allocator, args.len) catch return .out_of_memory;
            for (args) |arg| heap_args.appendAssumeCapacity(common.liftValue(ctx_ref, arg));
            break :blk heap_args.items;
        };
        const value = m.jsc.JSObjectCallAsFunction(ctx_ref, target, @ptrCast(@constCast(lifted_this)), call_args.len, call_args.ptr, &exception);
        if (exception != null) {
            m.jsc.JSValueProtect(ctx_ref, exception);
            return .{ .exception = exception };
        }
        if (value == null) return .out_of_memory;
        m.jsc.JSValueProtect(ctx_ref, value);
        return .{ .ok = value };
    }
    const call_fn = @import("../backend/jsc/value.zig").functionCall(ctx) orelse return .out_of_memory;
    // Pristine Function.prototype.call forwards primitive/null/undefined `this` directly without constructing a temporary JS array.
    const call_inline_cap = inline_cap + 1;
    var stack_call_args: [call_inline_cap]m.jsc.JSValueRef = undefined;
    var heap_call_args = std.ArrayList(m.jsc.JSValueRef).empty;
    defer heap_call_args.deinit(allocator);
    const call_args: []const m.jsc.JSValueRef = if (args.len <= inline_cap) blk: {
        stack_call_args[0] = lifted_this;
        for (args, 0..) |arg, idx| stack_call_args[idx + 1] = common.liftValue(ctx_ref, arg);
        break :blk stack_call_args[0 .. args.len + 1];
    } else blk: {
        heap_call_args.ensureTotalCapacityPrecise(allocator, args.len + 1) catch return .out_of_memory;
        heap_call_args.appendAssumeCapacity(lifted_this);
        for (args) |arg| heap_call_args.appendAssumeCapacity(common.liftValue(ctx_ref, arg));
        break :blk heap_call_args.items;
    };
    const value = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, target, call_args.len, call_args.ptr, &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (value == null) return .out_of_memory;
    m.jsc.JSValueProtect(ctx_ref, value);
    return .{ .ok = value };
}

fn jscSet(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: []const u8, value: ActiveEngine.Value) Result {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    // `set` consumes its value on every path, including a non-object target.
    defer ActiveEngine.freeValue(ctx, value);
    var exception: m.jsc.JSValueRef = null;
    const target = m.jsc.JSValueToObject(ctx_ref, common.liftValue(ctx_ref, object), &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (target == null) return .out_of_memory;
    const name = @import("../backend/jsc/common.zig").jsStringFromSlice(key) orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(name);
    m.jsc.JSObjectSetProperty(ctx_ref, target, name, common.liftValue(ctx_ref, value), 0, &exception);
    // `set` consumes the duplicate supplied by the public API.  JSC property assignment does not consume a JSValueProtect reference itself.
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    return .{ .ok = ActiveEngine.undefinedValue() };
}

fn jscTypeError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const made = jscNewError(ctx, message);
    const error_value = switch (made) {
        .ok => |value| value,
        .exception => |e| return .{ .exception = e },
        .out_of_memory => return .out_of_memory,
    };
    // The pristine TypeError.prototype keeps `name` and `instanceof` correct even when page code has replaced the global TypeError.
    if (@import("../backend/jsc/value.zig").typeErrorPrototype(@ptrCast(ctx))) |prototype| {
        m.jsc.JSObjectSetPrototype(ctx_ref, @ptrCast(@constCast(error_value)), prototype);
    }
    return .{ .exception = error_value };
}

fn jscObjectIntrinsics(ctx: ActiveEngine.Context) ?@import("../backend/jsc/object_intrinsics.zig").Intrinsics {
    return @import("../backend/jsc/object_intrinsics.zig").get(@ptrCast(ctx));
}

/// Invoke a captured helper. Every helper is a plain function, so `this` is unused.
fn jscCallIntrinsic(ctx: ActiveEngine.Context, function: @import("../backend/jsc.zig").jsc.JSObjectRef, args: []const @import("../backend/jsc.zig").jsc.JSValueRef) Result {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    var exception: m.jsc.JSValueRef = null;
    const value = m.jsc.JSObjectCallAsFunction(ctx_ref, function, null, args.len, args.ptr, &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (value == null) return .out_of_memory;
    m.jsc.JSValueProtect(ctx_ref, value);
    return .{ .ok = value };
}

fn jscBoolResult(ctx: ActiveEngine.Context, result: Result) BoolResult {
    const m = @import("../backend/jsc.zig");
    switch (result) {
        .exception => |exception| return .{ .exception = exception },
        .ok => |value| {
            defer ActiveEngine.freeValue(ctx, value);
            return .{ .ok = m.jsc.JSValueToBoolean(@ptrCast(ctx), value) };
        },
        .out_of_memory => return .out_of_memory,
    }
}

fn jscKeyValue(ctx: ActiveEngine.Context, key: []const u8) ?@import("../backend/jsc.zig").jsc.JSValueRef {
    const m = @import("../backend/jsc.zig");
    const text = @import("../backend/jsc/common.zig").jsStringFromSlice(key) orelse return null;
    defer m.jsc.JSStringRelease(text);
    return m.jsc.JSValueMakeString(@ptrCast(ctx), text);
}

fn jscConstruct(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const lifted_function = common.liftValue(ctx_ref, function);
    // JSObjectCallAsConstructor returns null without an exception for a non-constructor, and requires an object pointer.
    if (!m.jsc.JSValueIsObject(ctx_ref, lifted_function) or !m.jsc.JSObjectIsConstructor(ctx_ref, @ptrCast(@constCast(lifted_function)))) {
        return jscTypeError(ctx, "value is not a constructor");
    }
    const inline_cap = 8;
    var stack_args: [inline_cap]m.jsc.JSValueRef = undefined;
    var heap_args = std.ArrayList(m.jsc.JSValueRef).empty;
    defer heap_args.deinit(allocator);
    const call_args: []const m.jsc.JSValueRef = if (args.len <= inline_cap) blk: {
        for (args, 0..) |arg, idx| stack_args[idx] = common.liftValue(ctx_ref, arg);
        break :blk stack_args[0..args.len];
    } else blk: {
        heap_args.ensureTotalCapacityPrecise(allocator, args.len) catch return .out_of_memory;
        for (args) |arg| heap_args.appendAssumeCapacity(common.liftValue(ctx_ref, arg));
        break :blk heap_args.items;
    };
    var exception: m.jsc.JSValueRef = null;
    const value = m.jsc.JSObjectCallAsConstructor(ctx_ref, @ptrCast(@constCast(lifted_function)), call_args.len, call_args.ptr, &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (value == null) return .out_of_memory;
    m.jsc.JSValueProtect(ctx_ref, value);
    return .{ .ok = value };
}

fn jscHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: []const u8) BoolResult {
    const common = @import("../backend/jsc/common.zig");
    const intrinsics = jscObjectIntrinsics(ctx) orelse return .out_of_memory;
    const key_value = jscKeyValue(ctx, key) orelse return .out_of_memory;
    const args = [_]@import("../backend/jsc.zig").jsc.JSValueRef{ common.liftValue(@ptrCast(ctx), object), key_value };
    return jscBoolResult(ctx, jscCallIntrinsic(ctx, intrinsics.has, &args));
}

fn jscDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: []const u8) BoolResult {
    const common = @import("../backend/jsc/common.zig");
    const intrinsics = jscObjectIntrinsics(ctx) orelse return .out_of_memory;
    const key_value = jscKeyValue(ctx, key) orelse return .out_of_memory;
    const args = [_]@import("../backend/jsc.zig").jsc.JSValueRef{ common.liftValue(@ptrCast(ctx), object), key_value };
    return jscBoolResult(ctx, jscCallIntrinsic(ctx, intrinsics.delete, &args));
}

fn jscKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const common = @import("../backend/jsc/common.zig");
    const intrinsics = jscObjectIntrinsics(ctx) orelse return .out_of_memory;
    const args = [_]@import("../backend/jsc.zig").jsc.JSValueRef{common.liftValue(@ptrCast(ctx), object)};
    return jscCallIntrinsic(ctx, intrinsics.keys, &args);
}

fn jscInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const common = @import("../backend/jsc/common.zig");
    const intrinsics = jscObjectIntrinsics(ctx) orelse return .out_of_memory;
    const args = [_]@import("../backend/jsc.zig").jsc.JSValueRef{ common.liftValue(@ptrCast(ctx), value), common.liftValue(@ptrCast(ctx), constructor) };
    return jscBoolResult(ctx, jscCallIntrinsic(ctx, intrinsics.instance_of, &args));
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

fn jscParseJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, input: []const u8, comptime protect: bool, known_ascii_no_nul: bool) Result {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const text = if (known_ascii_no_nul) common.jsStringFromKnownAsciiNoNulWithAllocator(allocator, input) else common.jsStringFromSliceWithAllocator(allocator, input);
    const resolved_text = text orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(resolved_text);
    const value = m.jsc.JSValueMakeFromJSONString(ctx_ref, resolved_text);
    if (value == null) {
        const error_result = jscNewError(ctx, "invalid JSON");
        return switch (error_result) {
            .ok => |exception| .{ .exception = exception },
            .exception => |e| .{ .exception = e },
            .out_of_memory => .out_of_memory,
        };
    }
    if (protect) m.jsc.JSValueProtect(ctx_ref, value);
    return .{ .ok = value };
}

fn jscNewError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const text = common.jsStringFromSlice(message) orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(text);
    const argument = m.jsc.JSValueMakeString(ctx_ref, text) orelse return .out_of_memory;
    var args = [_]m.jsc.JSValueRef{argument};
    var exception: m.jsc.JSValueRef = null;
    const value = m.jsc.JSObjectMakeError(ctx_ref, 1, &args, &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (value == null) return .out_of_memory;
    m.jsc.JSValueProtect(ctx_ref, value);
    return .{ .ok = value };
}

fn jscNewString(ctx: ActiveEngine.Context, input: []const u8) Result {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const text = common.jsStringFromSlice(input) orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(text);
    const value = m.jsc.JSValueMakeString(ctx_ref, text);
    if (value == null) return .out_of_memory;
    m.jsc.JSValueProtect(ctx_ref, value);
    return .{ .ok = value };
}

fn jscToUtf8(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    var exception: m.jsc.JSValueRef = null;
    const string = m.jsc.JSValueToStringCopy(ctx_ref, @import("../backend/jsc/common.zig").liftValue(ctx_ref, value), &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    const text = string orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(text);
    return .{ .ok = @import("../backend/jsc/common.zig").jsStringToOwnedAlloc(allocator, text) orelse return .out_of_memory };
}

fn jscCreateJsonString(ctx: ActiveEngine.Context, value: ActiveEngine.Value) union(enum) {
    ok: @import("../backend/jsc.zig").jsc.JSStringRef,
    invalid_argument,
    out_of_memory,
    exception: @import("../backend/jsc.zig").jsc.JSValueRef,
} {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const jsc_val = @import("../backend/jsc/value.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const lifted = common.liftValue(ctx_ref, value);
    var exception: m.jsc.JSValueRef = null;
    if (jsc_val.jsonStringifyFn(ctx)) |stringify_fn| {
        const args = [_]m.jsc.JSValueRef{lifted};
        const json_val = m.jsc.JSObjectCallAsFunction(ctx_ref, stringify_fn, null, 1, &args, &exception);
        if (exception != null) {
            m.jsc.JSValueProtect(ctx_ref, exception);
            return .{ .exception = exception };
        }
        if (json_val == null or m.jsc.JSValueIsUndefined(ctx_ref, json_val)) return .invalid_argument;
        const text = m.jsc.JSValueToStringCopy(ctx_ref, json_val, &exception);
        if (exception != null) {
            m.jsc.JSValueProtect(ctx_ref, exception);
            return .{ .exception = exception };
        }
        return .{ .ok = text orelse return .out_of_memory };
    }
    const result = m.jsc.JSValueCreateJSONString(ctx_ref, lifted, 0, &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    return .{ .ok = result orelse return .invalid_argument };
}

fn jscToJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = @import("../backend/jsc.zig");
    const text = switch (jscCreateJsonString(ctx, value)) {
        .ok => |s| s,
        .invalid_argument => return .invalid_argument,
        .out_of_memory => return .out_of_memory,
        .exception => |e| return .{ .exception = e },
    };
    defer m.jsc.JSStringRelease(text);
    return .{ .ok = @import("../backend/jsc/common.zig").jsStringToOwnedAlloc(allocator, text) orelse return .out_of_memory };
}

fn jscToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const text = switch (jscCreateJsonString(ctx, value)) {
        .ok => |s| s,
        .invalid_argument => return .invalid_argument,
        .out_of_memory => return .out_of_memory,
        .exception => |e| return .{ .exception = e },
    };
    defer m.jsc.JSStringRelease(text);
    if (dst) |out_ptr| {
        const unit_len = m.jsc.JSStringGetLength(text);
        if (unit_len > 0 and capacity > 0 and unit_len <= (capacity - 1) / 3) {
            const written = m.jsc.JSStringGetUTF8CString(text, out_ptr, capacity);
            if (written > 0) {
                out_len.* = written - 1;
                return .ok;
            }
        }
    }
    if (common.jsStringToUtf8Into(text, dst, capacity, out_len)) return .ok;
    if (cache_allocator) |alloc| {
        if (out_len.* > 0) {
            if (alloc.alloc(u8, out_len.*)) |buf| {
                var retry_len: usize = 0;
                if (common.jsStringToUtf8Into(text, buf.ptr, buf.len, &retry_len) and retry_len == buf.len) {
                    out_cached.* = buf;
                } else {
                    alloc.free(buf);
                }
            } else |_| {}
        }
    }
    return .buffer_too_small;
}

fn escargotOp(result: @import("../backend/escargot/c_api.zig").OpResult) Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}

fn escargotBoolOp(result: @import("../backend/escargot/c_api.zig").BoolOpResult) BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.oom) return .out_of_memory;
    return .{ .ok = result.value };
}

fn escargotConstruct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = @import("../backend/escargot/c_api.zig");
    const r = c.escargot_construct(ctx, function, if (args.len == 0) null else args.ptr, args.len);
    return escargotOp(r);
}

fn escargotHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = @import("../backend/escargot/c_api.zig");
    return escargotBoolOp(c.escargot_has_in(ctx, object, key.ptr));
}

fn escargotDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = @import("../backend/escargot/c_api.zig");
    return escargotBoolOp(c.escargot_delete_property(ctx, object, key.ptr));
}

fn escargotKeyBytes(backend_key: @import("property_keys.zig").BackendKey) struct { ptr: ?[*]const u8, len: usize } {
    const ptr: ?[*]const u8 = if (backend_key.ptr) |p| @ptrCast(p) else null;
    return .{ .ptr = ptr, .len = backend_key.atom };
}

fn escargotDeleteKey(ctx: ActiveEngine.Context, object: ActiveEngine.Value, backend_key: @import("property_keys.zig").BackendKey) BoolResult {
    const c = @import("../backend/escargot/c_api.zig");
    const key = escargotKeyBytes(backend_key);
    return escargotBoolOp(c.escargot_delete_property_n_result(ctx, object, key.ptr, key.len));
}

fn escargotKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const c = @import("../backend/escargot/c_api.zig");
    return escargotOp(c.escargot_own_keys(ctx, object));
}

fn escargotInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const c = @import("../backend/escargot/c_api.zig");
    return escargotBoolOp(c.escargot_instance_of(ctx, value, constructor));
}

fn hermesCall(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = @import("../backend/hermes/c_api.zig");
    return hermesOp(c.hermes_call_result(ctx, function, this_value, if (args.len > 0) args.ptr else null, args.len));
}

fn escargotCall(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = @import("../backend/escargot/c_api.zig");
    return escargotOp(c.escargot_call_result(ctx, function, this_value, if (args.len > 0) args.ptr else null, args.len));
}

fn hermesNewTypeError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const c = @import("../backend/hermes/c_api.zig");
    const v = c.hermes_new_error(ctx, 1, message.ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}

fn hermesNewError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const c = @import("../backend/hermes/c_api.zig");
    const v = c.hermes_new_error(ctx, 0, message.ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}

fn escargotNewError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const c = @import("../backend/escargot/c_api.zig");
    const v = c.escargot_new_error(ctx, 0, message.ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}

fn escargotNewTypeError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const c = @import("../backend/escargot/c_api.zig");
    // Kind 1 is TypeError (see escargot_new_error). ErrorObjectRef::create uses the intrinsic prototype, so a page-replaced globalThis.TypeError does not change the result.
    const v = c.escargot_new_error(ctx, 1, message.ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}

fn spikeToUtf8(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, comptime which: enum { escargot, hermes, jsvm, v8 }, value: ActiveEngine.Value) BytesResult {
    const op = switch (which) {
        .escargot => escargotOp(@import("../backend/escargot/c_api.zig").escargot_value_to_string_result(ctx, value)),
        .hermes => hermesOp(@import("../backend/hermes/c_api.zig").hermes_value_to_string_result(ctx, value)),
        .jsvm => jsvmOp(@import("../backend/jsvm/c_api.zig").jsvm_value_to_string_result(ctx, value)),
        .v8 => v8Op(@import("../backend/v8/c_api.zig").v8_value_to_string_result(ctx, value)),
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

fn spikeToJsonInto(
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
        .jsvm => jsvmOp(@import("../backend/jsvm/c_api.zig").jsvm_json_stringify_result(ctx, value)),
        .v8 => v8Op(@import("../backend/v8/c_api.zig").v8_json_stringify_result(ctx, value)),
    };
    const json_val = switch (op) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |val| val,
    };
    defer ActiveEngine.freeValue(ctx, json_val);
    if (ActiveEngine.isUndefined(ctx, json_val)) return .invalid_argument;
    const rc = switch (which) {
        .jsvm => @import("../backend/jsvm/c_api.zig").jsvm_string_copy_utf8_into(ctx, json_val, dst, capacity, out_len),
        .v8 => @import("../backend/v8/c_api.zig").v8_string_copy_utf8_into(ctx, json_val, dst, capacity, out_len),
    };
    // Match `jsbay_status_t` codes returned by `jsvm_string_copy_utf8_into` / `v8_string_copy_utf8_into`.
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
                        .jsvm => @import("../backend/jsvm/c_api.zig").jsvm_string_copy_utf8_into(ctx, json_val, buf.ptr, buf.len, &retry_len),
                        .v8 => @import("../backend/v8/c_api.zig").v8_string_copy_utf8_into(ctx, json_val, buf.ptr, buf.len, &retry_len),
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

fn spikeToJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value, comptime which: enum { escargot, hermes, jsvm, v8 }) BytesResult {
    const op = switch (which) {
        .escargot => escargotOp(@import("../backend/escargot/c_api.zig").escargot_json_stringify_result(ctx, value)),
        .hermes => hermesOp(@import("../backend/hermes/c_api.zig").hermes_json_stringify_result(ctx, value)),
        .jsvm => jsvmOp(@import("../backend/jsvm/c_api.zig").jsvm_json_stringify_result(ctx, value)),
        .v8 => v8Op(@import("../backend/v8/c_api.zig").v8_json_stringify_result(ctx, value)),
    };
    const json_val = switch (op) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |val| val,
    };
    defer ActiveEngine.freeValue(ctx, json_val);
    if (ActiveEngine.isUndefined(ctx, json_val)) return .invalid_argument;
    // Convert the JSON string Value to owned UTF-8 bytes.
    return toUtf8(allocator, ctx, json_val);
}

fn hermesOp(result: @import("../backend/hermes/c_api.zig").OpResult) Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}
fn hermesBoolOp(result: @import("../backend/hermes/c_api.zig").BoolOpResult) BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.oom) return .out_of_memory;
    return .{ .ok = result.value };
}
fn hermesConstruct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = @import("../backend/hermes/c_api.zig");
    return hermesOp(c.hermes_construct(ctx, function, if (args.len == 0) null else args.ptr, args.len));
}
fn hermesHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = @import("../backend/hermes/c_api.zig");
    return hermesBoolOp(c.hermes_has_in(ctx, object, key.ptr));
}
fn hermesDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = @import("../backend/hermes/c_api.zig");
    return hermesBoolOp(c.hermes_delete_property(ctx, object, key.ptr));
}
fn hermesKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const c = @import("../backend/hermes/c_api.zig");
    return hermesOp(c.hermes_own_keys(ctx, object));
}
fn hermesInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const c = @import("../backend/hermes/c_api.zig");
    return hermesBoolOp(c.hermes_instance_of(ctx, value, constructor));
}
fn jsvmCall(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = @import("../backend/jsvm/c_api.zig");
    return jsvmOp(c.jsvm_call_result(ctx, function, this_value, if (args.len > 0) args.ptr else null, args.len));
}
fn jsvmNewError(ctx: ActiveEngine.Context, kind: c_int, message: []const u8) Result {
    const c = @import("../backend/jsvm/c_api.zig");
    const ptr: [*]const u8 = if (message.len > 0) message.ptr else @as([*]const u8, @ptrCast(""));
    const v = c.jsvm_new_error(ctx, kind, ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}
fn jsvmOp(result: @import("../backend/jsvm/c_api.zig").OpResultC) Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}
fn jsvmBoolOp(result: @import("../backend/jsvm/c_api.zig").BoolOpResultC) BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    return .{ .ok = result.value };
}
fn jsvmConstruct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = @import("../backend/jsvm/c_api.zig");
    return jsvmOp(c.jsvm_construct(ctx, function, if (args.len == 0) null else args.ptr, args.len));
}
fn jsvmHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = @import("../backend/jsvm/c_api.zig");
    return jsvmBoolOp(c.jsvm_has_in(ctx, object, key.ptr));
}
fn jsvmDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = @import("../backend/jsvm/c_api.zig");
    return jsvmBoolOp(c.jsvm_delete_property(ctx, object, key.ptr));
}
fn jsvmKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const c = @import("../backend/jsvm/c_api.zig");
    return jsvmOp(c.jsvm_own_keys(ctx, object));
}
fn jsvmInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const c = @import("../backend/jsvm/c_api.zig");
    return jsvmBoolOp(c.jsvm_instance_of(ctx, value, constructor));
}

fn v8Call(ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = @import("../backend/v8/c_api.zig");
    return v8Op(c.v8_call_result(ctx, function, this_value, if (args.len > 0) args.ptr else null, args.len));
}
fn v8NewError(ctx: ActiveEngine.Context, kind: c_int, message: []const u8) Result {
    const c = @import("../backend/v8/c_api.zig");
    const ptr: [*]const u8 = if (message.len > 0) message.ptr else @as([*]const u8, @ptrCast(""));
    const v = c.v8_new_error(ctx, kind, ptr, message.len);
    return if (v == null) .out_of_memory else .{ .ok = v };
}
fn v8Op(result: @import("../backend/v8/c_api.zig").OpResult) Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}
fn v8BoolOp(result: @import("../backend/v8/c_api.zig").BoolOpResult) BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    return .{ .ok = result.value };
}
fn v8Construct(ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const c = @import("../backend/v8/c_api.zig");
    return v8Op(c.v8_construct(ctx, function, if (args.len == 0) null else args.ptr, args.len));
}
fn v8Has(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = @import("../backend/v8/c_api.zig");
    return v8BoolOp(c.v8_has_in(ctx, object, key.ptr));
}
fn v8Delete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: [:0]const u8) BoolResult {
    const c = @import("../backend/v8/c_api.zig");
    return v8BoolOp(c.v8_delete_property(ctx, object, key.ptr));
}
fn v8Keys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const c = @import("../backend/v8/c_api.zig");
    return v8Op(c.v8_own_keys(ctx, object));
}
fn v8InstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const c = @import("../backend/v8/c_api.zig");
    return v8BoolOp(c.v8_instance_of(ctx, value, constructor));
}
