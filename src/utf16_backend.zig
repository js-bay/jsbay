const std = @import("std");
const backend = @import("backend.zig");
const api_backend = @import("abi/api_backend.zig");

pub const Utf16Result = union(enum) { ok: []u16, exception: backend.ActiveEngine.Value, out_of_memory, invalid_argument };

pub fn newStringUtf16(ctx: backend.ActiveEngine.Context, input: []const u16) api_backend.Result {
    if (api_backend.consumeConstructorFault()) return .out_of_memory;
    const value = if (comptime backend.isQuickJsApiBackend(backend.active_backend))
        backend.ActiveEngineModule.value.newStringValUtf16(ctx, input)
    else
        backend.ActiveEngine.newStringValUtf16(ctx, input);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (m.c_api.jsIsException(value)) {
            backend.ActiveEngine.freeValue(ctx, value);
            const exc = m.qjs.JS_GetException(ctx);
            backend.ActiveEngine.freeValue(ctx, exc);
            return .out_of_memory;
        }
    } else if (value == null) return .out_of_memory;
    return .{ .ok = value };
}

pub fn toUtf16(allocator: std.mem.Allocator, ctx: backend.ActiveEngine.Context, value: backend.ActiveEngine.Value) Utf16Result {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng => qjsToUtf16(allocator, ctx, value),
        .jsc => jscToUtf16(allocator, ctx, value),
        .escargot => spikeToUtf16(allocator, ctx, .escargot, value),
        .hermes => spikeToUtf16(allocator, ctx, .hermes, value),
        .jsvm => spikeToUtf16(allocator, ctx, .jsvm, value),
        .v8 => spikeToUtf16(allocator, ctx, .v8, value),
    };
}

fn qjsToUtf16(allocator: std.mem.Allocator, ctx: backend.ActiveEngine.Context, value: backend.ActiveEngine.Value) Utf16Result {
    const m = backend.ActiveEngineModule;
    const string = m.qjs.JS_ToString(ctx, value);
    if (m.c_api.jsIsException(string)) return .{ .exception = m.qjs.JS_GetException(ctx) };
    defer m.qjs.JS_FreeValue(ctx, string);
    const units = valueToAlloc(allocator, ctx, string) orelse return .out_of_memory;
    return .{ .ok = units };
}

fn jscToUtf16(allocator: std.mem.Allocator, ctx: backend.ActiveEngine.Context, value: backend.ActiveEngine.Value) Utf16Result {
    const m = @import("backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    var exception: m.jsc.JSValueRef = null;
    const string = m.jsc.JSValueToStringCopy(ctx_ref, @import("backend/jsc/common.zig").liftValue(ctx_ref, value), &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    const text = string orelse return .out_of_memory;
    defer m.jsc.JSStringRelease(text);
    const len = m.jsc.JSStringGetLength(text);
    const chars = m.jsc.JSStringGetCharactersPtr(text);
    if (len != 0 and chars == null) return .out_of_memory;
    const units = allocator.alloc(u16, len) catch return .out_of_memory;
    if (len != 0) @memcpy(units, chars[0..len]);
    return .{ .ok = units };
}

fn spikeToUtf16(allocator: std.mem.Allocator, ctx: backend.ActiveEngine.Context, comptime which: enum { escargot, hermes, jsvm, v8 }, value: backend.ActiveEngine.Value) Utf16Result {
    const op_result = switch (which) {
        .escargot => @import("backend/escargot/c_api.zig").escargot_value_to_string_result(ctx, value),
        .hermes => @import("backend/hermes/c_api.zig").hermes_value_to_string_result(ctx, value),
        .jsvm => @import("backend/jsvm/c_api.zig").jsvm_value_to_string_result(ctx, value),
        .v8 => @import("backend/v8/c_api.zig").v8_value_to_string_result(ctx, value),
    };
    const op = normalizeValueOp(op_result);
    switch (op) {
        .exception => |exception| return .{ .exception = exception },
        .out_of_memory => return .out_of_memory,
        .ok => |str_val| {
            defer backend.ActiveEngine.freeValue(ctx, str_val);
            return .{ .ok = valueToAlloc(allocator, ctx, str_val) orelse return .out_of_memory };
        },
    }
}

fn valueToAlloc(allocator: std.mem.Allocator, ctx: backend.ActiveEngine.Context, value: backend.ActiveEngine.Value) ?[]u16 {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return backend.ActiveEngineModule.value.valueToUtf16Alloc(allocator, ctx, value);
    }
    return backend.ActiveEngine.valueToUtf16Alloc(allocator, ctx, value);
}

fn normalizeValueOp(result: anytype) union(enum) {
    ok: backend.ActiveEngine.Value,
    exception: backend.ActiveEngine.Value,
    out_of_memory,
} {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}
