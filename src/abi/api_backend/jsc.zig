//! JavaScriptCore adapters for raw Value operations, including buffer window resolution and pristine intrinsic calls.

const std = @import("std");
const builtin = @import("builtin");
const backend = @import("../../backend.zig");
const backend_native = backend.native;
const simd_utf = @import("simd_utf");
const ActiveEngine = backend.ActiveEngine;
const common_mod = @import("common.zig");
const BoolResult = common_mod.BoolResult;
const BorrowedBufferResult = common_mod.BorrowedBufferResult;
const BytesIntoResult = common_mod.BytesIntoResult;
const BytesResult = common_mod.BytesResult;
const Result = common_mod.Result;

pub const JscBufferWindow = struct {
    buffer: backend_native.jsc.jsc.JSObjectRef,
    source: backend_native.jsc.jsc.JSObjectRef,
    byte_offset: usize,
    byte_length: usize,
};

pub const JscWindowResult = union(enum) {
    ok: JscBufferWindow,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

pub fn jscResolveBufferWindow(ctx: ActiveEngine.Context, value: ActiveEngine.Value) JscWindowResult {
    const m = backend_native.jsc;
    const intrinsics = backend_native.jsc_value;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const effective = backend_native.jsc_common.liftValue(ctx_ref, value);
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

pub fn jscCopyViaTempTypedArray(ctx: ActiveEngine.Context, window: JscBufferWindow, dst_out: []u8) union(enum) { ok, exception: ActiveEngine.Value, out_of_memory, invalid_argument } {
    const m = backend_native.jsc;
    const intrinsics = backend_native.jsc_value;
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

pub fn jscCopyBufferAlloc(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = backend_native.jsc;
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

pub fn jscCopyBufferInto(ctx: ActiveEngine.Context, value: ActiveEngine.Value, known_obj: bool, known_ab: bool, dst: ?[*]u8, capacity: usize, out_len: *usize) BytesIntoResult {
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const effective = if (known_obj or known_ab) value else backend_native.jsc_common.liftValue(ctx_ref, value);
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

pub fn jscAcquireBorrowedBuffer(ctx: ActiveEngine.Context, value: ActiveEngine.Value, known_obj: bool) BorrowedBufferResult {
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const effective = if (known_obj) value else backend_native.jsc_common.liftValue(ctx_ref, value);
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

pub fn jscBufferExceptionWindow(ctx: ActiveEngine.Context, exception: backend_native.jsc.jsc.JSValueRef) JscWindowResult {
    const m = backend_native.jsc;
    const thrown = exception orelse return .out_of_memory;
    if (m.jsc.JSValueIsObject(@ptrCast(ctx), thrown)) {
        const type_error_prototype = backend_native.jsc_value.typeErrorPrototype(@ptrCast(ctx));
        if (type_error_prototype) |prototype| {
            if (m.jsc.JSValueIsStrictEqual(@ptrCast(ctx), m.jsc.JSObjectGetPrototype(@ptrCast(ctx), @constCast(thrown)), prototype)) return .invalid_argument;
        }
    }
    return .{ .exception = ActiveEngine.dupValue(ctx, thrown) };
}

pub fn jscBufferExceptionBorrow(ctx: ActiveEngine.Context, exception: backend_native.jsc.jsc.JSValueRef) BorrowedBufferResult {
    return switch (jscBufferExceptionWindow(ctx, exception)) {
        .ok => unreachable,
        .exception => |e| .{ .exception = e },
        .out_of_memory => .out_of_memory,
        .invalid_argument => .invalid_argument,
    };
}

pub fn jscGet(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: []const u8) Result {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    var exception: m.jsc.JSValueRef = null;
    const target = m.jsc.JSValueToObject(ctx_ref, common.liftValue(ctx_ref, object), &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (target == null) return .out_of_memory;
    const name = backend_native.jsc_common.jsStringFromSlice(key) orelse return .out_of_memory;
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

pub fn jscCall(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, function: ActiveEngine.Value, this_value: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const common = backend_native.jsc_common;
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
    const call_fn = backend_native.jsc_value.functionCall(ctx) orelse return .out_of_memory;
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

pub fn jscSet(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: []const u8, value: ActiveEngine.Value) Result {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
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
    const name = backend_native.jsc_common.jsStringFromSlice(key) orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(name);
    m.jsc.JSObjectSetProperty(ctx_ref, target, name, common.liftValue(ctx_ref, value), 0, &exception);
    // `set` consumes the duplicate supplied by the public API.  JSC property assignment does not consume a JSValueProtect reference itself.
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    return .{ .ok = ActiveEngine.undefinedValue() };
}

pub fn jscTypeError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const made = jscNewError(ctx, message);
    const error_value = switch (made) {
        .ok => |value| value,
        .exception => |e| return .{ .exception = e },
        .out_of_memory => return .out_of_memory,
    };
    // The pristine TypeError.prototype keeps `name` and `instanceof` correct even when page code has replaced the global TypeError.
    if (backend_native.jsc_value.typeErrorPrototype(@ptrCast(ctx))) |prototype| {
        m.jsc.JSObjectSetPrototype(ctx_ref, @ptrCast(@constCast(error_value)), prototype);
    }
    return .{ .exception = error_value };
}

pub fn jscObjectIntrinsics(ctx: ActiveEngine.Context) ?backend_native.jsc_object_intrinsics.Intrinsics {
    return backend_native.jsc_object_intrinsics.get(@ptrCast(ctx));
}

/// Invoke a captured helper. Every helper is a plain function, so `this` is unused.
pub fn jscCallIntrinsic(ctx: ActiveEngine.Context, function: backend_native.jsc.jsc.JSObjectRef, args: []const backend_native.jsc.jsc.JSValueRef) Result {
    const m = backend_native.jsc;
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

pub fn jscBoolResult(ctx: ActiveEngine.Context, result: Result) BoolResult {
    const m = backend_native.jsc;
    switch (result) {
        .exception => |exception| return .{ .exception = exception },
        .ok => |value| {
            defer ActiveEngine.freeValue(ctx, value);
            return .{ .ok = m.jsc.JSValueToBoolean(@ptrCast(ctx), value) };
        },
        .out_of_memory => return .out_of_memory,
    }
}

pub fn jscKeyValue(ctx: ActiveEngine.Context, key: []const u8) ?backend_native.jsc.jsc.JSValueRef {
    const m = backend_native.jsc;
    const text = backend_native.jsc_common.jsStringFromSlice(key) orelse return null;
    defer m.jsc.JSStringRelease(text);
    return m.jsc.JSValueMakeString(@ptrCast(ctx), text);
}

pub fn jscConstruct(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, function: ActiveEngine.Value, args: []const ActiveEngine.Value) Result {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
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

pub fn jscHas(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: []const u8) BoolResult {
    const common = backend_native.jsc_common;
    const intrinsics = jscObjectIntrinsics(ctx) orelse return .out_of_memory;
    const key_value = jscKeyValue(ctx, key) orelse return .out_of_memory;
    const args = [_]backend_native.jsc.jsc.JSValueRef{ common.liftValue(@ptrCast(ctx), object), key_value };
    return jscBoolResult(ctx, jscCallIntrinsic(ctx, intrinsics.has, &args));
}

pub fn jscDelete(ctx: ActiveEngine.Context, object: ActiveEngine.Value, key: []const u8) BoolResult {
    const common = backend_native.jsc_common;
    const intrinsics = jscObjectIntrinsics(ctx) orelse return .out_of_memory;
    const key_value = jscKeyValue(ctx, key) orelse return .out_of_memory;
    const args = [_]backend_native.jsc.jsc.JSValueRef{ common.liftValue(@ptrCast(ctx), object), key_value };
    return jscBoolResult(ctx, jscCallIntrinsic(ctx, intrinsics.delete, &args));
}

pub fn jscKeys(ctx: ActiveEngine.Context, object: ActiveEngine.Value) Result {
    const common = backend_native.jsc_common;
    const intrinsics = jscObjectIntrinsics(ctx) orelse return .out_of_memory;
    const args = [_]backend_native.jsc.jsc.JSValueRef{common.liftValue(@ptrCast(ctx), object)};
    return jscCallIntrinsic(ctx, intrinsics.keys, &args);
}

pub fn jscInstanceOf(ctx: ActiveEngine.Context, value: ActiveEngine.Value, constructor: ActiveEngine.Value) BoolResult {
    const common = backend_native.jsc_common;
    const intrinsics = jscObjectIntrinsics(ctx) orelse return .out_of_memory;
    const args = [_]backend_native.jsc.jsc.JSValueRef{ common.liftValue(@ptrCast(ctx), value), common.liftValue(@ptrCast(ctx), constructor) };
    return jscBoolResult(ctx, jscCallIntrinsic(ctx, intrinsics.instance_of, &args));
}

pub fn jscParseJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, input: []const u8, comptime protect: bool, known_ascii_no_nul: bool) Result {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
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

pub fn jscNewError(ctx: ActiveEngine.Context, message: []const u8) Result {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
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

pub fn jscNewString(ctx: ActiveEngine.Context, input: []const u8) Result {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const text = common.jsStringFromSlice(input) orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(text);
    const value = m.jsc.JSValueMakeString(ctx_ref, text);
    if (value == null) return .out_of_memory;
    m.jsc.JSValueProtect(ctx_ref, value);
    return .{ .ok = value };
}

pub fn jscToUtf8(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    var exception: m.jsc.JSValueRef = null;
    const string = m.jsc.JSValueToStringCopy(ctx_ref, backend_native.jsc_common.liftValue(ctx_ref, value), &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    const text = string orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(text);
    return .{ .ok = backend_native.jsc_common.jsStringToOwnedAlloc(allocator, text) orelse return .out_of_memory };
}

pub fn jscCreateJsonString(ctx: ActiveEngine.Context, value: ActiveEngine.Value) union(enum) {
    ok: backend_native.jsc.jsc.JSStringRef,
    invalid_argument,
    out_of_memory,
    exception: backend_native.jsc.jsc.JSValueRef,
} {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
    const jsc_val = backend_native.jsc_value;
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

pub fn jscToJson(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value) BytesResult {
    const m = backend_native.jsc;
    const text = switch (jscCreateJsonString(ctx, value)) {
        .ok => |s| s,
        .invalid_argument => return .invalid_argument,
        .out_of_memory => return .out_of_memory,
        .exception => |e| return .{ .exception = e },
    };
    defer m.jsc.JSStringRelease(text);
    return .{ .ok = backend_native.jsc_common.jsStringToOwnedAlloc(allocator, text) orelse return .out_of_memory };
}

pub fn jscToJsonInto(
    cache_allocator: ?std.mem.Allocator,
    ctx: ActiveEngine.Context,
    value: ActiveEngine.Value,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_cached: *?[]u8,
) BytesIntoResult {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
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
