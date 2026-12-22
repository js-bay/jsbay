//! console.{log,debug,info,warn,error} for the V8 backend.
const std = @import("std");
const types = @import("../../types.zig");
const console_tap = @import("../../inspector/console_tap.zig");
const instance_map = @import("../../runtime/instance_map.zig");
const console_format = @import("../console_format.zig");
const console_log = @import("../console_log.zig");
const c_api = @import("c_api.zig");
const value_mod = @import("value.zig");

const Context = value_mod.Context;
const Value = value_mod.Value;

fn appendPart(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), part: []const u8) !void {
    try buf.ensureUnusedCapacity(alloc, part.len);
    buf.appendSliceAssumeCapacity(part);
}

fn instanceIdFromCtx(ctx: Context) i32 {
    if (c_api.v8_context_get_opaque(ctx)) |p| {
        return @bitCast(@as(u32, @truncate(@intFromPtr(p))));
    }
    return instance_map.findByContextAddr(@intFromPtr(ctx)) orelse 0;
}

fn instanceAllocator(id: i32) std.mem.Allocator {
    if (instance_map.getInstance(id)) |inst| return inst.allocator;
    return c_api.c_mem;
}

fn consoleImpl(ctx: ?*c_api.Context, args: ?[*]const Value, argc: usize, level: types.LogLevel) Value {
    const c = ctx orelse return null;
    const id = instanceIdFromCtx(c);
    const alloc = instanceAllocator(id);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    var i: usize = 0;
    while (i < argc) : (i += 1) {
        if (i > 0) appendPart(alloc, &buf, " ") catch return value_mod.undefinedValue();
        const val = args.?[i];
        if (c_api.v8_is_object(val) and !c_api.v8_is_string(val)) {
            if (c_api.v8_json_stringify(c, val)) |p| {
                defer std.c.free(p);
                appendPart(alloc, &buf, std.mem.span(p)) catch return value_mod.undefinedValue();
            } else {
                appendPart(alloc, &buf, "[object Object]") catch return value_mod.undefinedValue();
            }
        } else if (value_mod.valueToStringAlloc(alloc, c, val)) |s| {
            defer alloc.free(s);
            appendPart(alloc, &buf, s) catch return value_mod.undefinedValue();
        }
    }

    const c_msg = console_format.finishMessage(alloc, &buf) catch return value_mod.undefinedValue();
    defer alloc.free(c_msg);

    console_log.deliver(id, level, c_msg.ptr);
    console_tap.fire(id, level, c_msg.ptr);
    c_api.v8_inspector_console(c, args, argc, @backingInt(level));
    return value_mod.undefinedValue();
}

fn jsLog(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    return consoleImpl(ctx, args, argc, .debug);
}
fn jsDebug(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    return consoleImpl(ctx, args, argc, .debug);
}
fn jsInfo(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    return consoleImpl(ctx, args, argc, .info);
}
fn jsWarn(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    return consoleImpl(ctx, args, argc, .warn);
}
fn jsError(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    return consoleImpl(ctx, args, argc, .err);
}

fn bindMethod(ctx: Context, console: Value, name: []const u8, fn_ptr: c_api.NativeFn) void {
    const fn_val = value_mod.makeFunction(ctx, name, fn_ptr, null) orelse return;
    defer value_mod.freeValue(ctx, fn_val);
    var buf: [32]u8 = undefined;
    if (name.len >= buf.len) return;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    _ = c_api.v8_set_property(ctx, console, @ptrCast(&buf), fn_val);
}

pub fn registerConsole(ctx: Context) void {
    const console = value_mod.newObject(ctx) orelse return;
    defer value_mod.freeValue(ctx, console);
    bindMethod(ctx, console, "log", jsLog);
    bindMethod(ctx, console, "debug", jsDebug);
    bindMethod(ctx, console, "info", jsInfo);
    bindMethod(ctx, console, "warn", jsWarn);
    bindMethod(ctx, console, "error", jsError);
    const global = value_mod.getGlobalObject(ctx);
    if (global == null) return;
    defer value_mod.freeValue(ctx, global);
    _ = c_api.v8_set_property(ctx, global, "console", console);
}
