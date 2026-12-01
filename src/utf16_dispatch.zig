const std = @import("std");
const backend = @import("backend.zig");
const dispatch = @import("backend_dispatch.zig");
const multi_pack = @import("multi_pack.zig");

pub const Utf16ValueResult = error{ OutOfMemory, InvalidArgument }!union(enum) {
    units: []u16,
    exception: dispatch.ErasedValue,
};

pub fn valueToUtf16(allocator: std.mem.Allocator, tag: backend.BackendType, ctx_addr: usize, value_bytes: []const u8) Utf16ValueResult {
    inline for (.{ .quickjs_ng, .quickjs, .jsc }) |candidate| {
        if (candidate == tag) {
            if (comptime multi_pack.isPacked(candidate) or candidate == backend.active_backend) {
                return valueToUtf16Real(candidate, allocator, ctx_addr, value_bytes);
            }
            return error.InvalidArgument;
        }
    }
    return error.InvalidArgument;
}

fn valueToUtf16Real(comptime tag: backend.BackendType, allocator: std.mem.Allocator, ctx_addr: usize, value_bytes: []const u8) Utf16ValueResult {
    const engine = backend.Engine(tag);
    const module = backend.EngineModule(tag);
    if (value_bytes.len != @sizeOf(engine.Value)) return error.InvalidArgument;
    const ctx = dispatch.restorePtr(engine.Context, ctx_addr);
    const value = dispatch.loadValue(engine, value_bytes);
    if (comptime backend.isQuickJsApiBackend(tag)) {
        const string = module.qjs.JS_ToString(ctx, value);
        if (module.c_api.jsIsException(string)) return .{ .exception = dispatch.storeErased(engine, module.qjs.JS_GetException(ctx)) };
        defer module.qjs.JS_FreeValue(ctx, string);
        return .{ .units = valueToAlloc(tag, allocator, ctx, string) orelse return error.OutOfMemory };
    } else if (comptime tag == .jsc) {
        const common = @import("backend/jsc/common.zig");
        const jsc = module.jsc;
        const ctx_ref: jsc.JSContextRef = @ptrCast(ctx);
        var exception: jsc.JSValueRef = null;
        const string = jsc.JSValueToStringCopy(ctx_ref, common.liftValue(ctx_ref, value), &exception);
        if (exception != null) {
            jsc.JSValueProtect(ctx_ref, exception);
            return .{ .exception = dispatch.storeErased(engine, exception) };
        }
        const text = string orelse return error.OutOfMemory;
        defer jsc.JSStringRelease(text);
        const len = jsc.JSStringGetLength(text);
        const chars = jsc.JSStringGetCharactersPtr(text);
        if (len != 0 and chars == null) return error.OutOfMemory;
        const units = allocator.alloc(u16, len) catch return error.OutOfMemory;
        if (len != 0) @memcpy(units, chars[0..len]);
        return .{ .units = units };
    } else {
        @compileError("UTF-16 packed dispatch only supports packed backends");
    }
}

pub fn valueNewStringUtf16(tag: backend.BackendType, ctx_addr: usize, input: []const u16) error{ OutOfMemory, InvalidArgument }!dispatch.ErasedValue {
    inline for (.{ .quickjs_ng, .quickjs, .jsc }) |candidate| {
        if (candidate == tag) {
            if (comptime multi_pack.isPacked(candidate) or candidate == backend.active_backend) {
                return valueNewStringUtf16Real(candidate, ctx_addr, input);
            }
            return error.InvalidArgument;
        }
    }
    return error.InvalidArgument;
}

fn valueNewStringUtf16Real(comptime tag: backend.BackendType, ctx_addr: usize, input: []const u16) error{OutOfMemory}!dispatch.ErasedValue {
    const engine = backend.Engine(tag);
    const module = backend.EngineModule(tag);
    const ctx = dispatch.restorePtr(engine.Context, ctx_addr);
    const value = if (comptime backend.isQuickJsApiBackend(tag))
        module.value.newStringValUtf16(ctx, input)
    else
        engine.newStringValUtf16(ctx, input);
    if (comptime backend.isQuickJsApiBackend(tag)) {
        if (module.c_api.jsIsException(value)) {
            engine.freeValue(ctx, value);
            const exception = module.qjs.JS_GetException(ctx);
            engine.freeValue(ctx, exception);
            return error.OutOfMemory;
        }
    } else if (value == null) return error.OutOfMemory;
    return dispatch.storeErased(engine, value);
}

fn valueToAlloc(comptime tag: backend.BackendType, allocator: std.mem.Allocator, ctx: backend.Engine(tag).Context, value: backend.Engine(tag).Value) ?[]u16 {
    if (comptime backend.isQuickJsApiBackend(tag)) {
        return backend.EngineModule(tag).value.valueToUtf16Alloc(allocator, ctx, value);
    }
    return backend.Engine(tag).valueToUtf16Alloc(allocator, ctx, value);
}
