//! setTimeout / setInterval / clearTimeout / clearInterval + queueMicrotask polyfill for V8.
const std = @import("std");
const async_stack = @import("../../inspector/async_stack.zig");
const timers_mod = @import("../../runtime/timers.zig");
const c_api = @import("c_api.zig");
const value_mod = @import("value.zig");

const Context = value_mod.Context;
const Value = value_mod.Value;

const queue_microtask_polyfill =
    \\(function(){if(typeof globalThis.queueMicrotask==='function')return;var then=Promise.prototype.then;var resolved=Promise.resolve();return function(report){globalThis.queueMicrotask=function(callback){if(typeof callback!=='function')throw new TypeError('queueMicrotask callback must be a function');then.call(resolved,function(){try{callback();}catch(error){report(error);}});};};})()
;

fn instanceIdFromCtx(ctx: Context) i32 {
    const p = c_api.v8_context_get_opaque(ctx) orelse return 0;
    return @bitCast(@as(u32, @truncate(@intFromPtr(p))));
}

fn bindGlobal(ctx: Context, name: [*:0]const u8, fn_ptr: c_api.NativeFn) void {
    const fn_val = value_mod.makeFunction(ctx, std.mem.span(name), fn_ptr, null);
    if (fn_val == null) return;
    const global = value_mod.getGlobalObject(ctx);
    defer value_mod.freeValue(ctx, global);
    _ = c_api.v8_set_property(ctx, global, name, fn_val);
    value_mod.freeValue(ctx, fn_val);
}

fn createTimer(ctx: Context, args: ?[*]const Value, argc: usize, is_interval: bool) Value {
    if (argc < 1 or args == null or !value_mod.isFunction(ctx, args.?[0])) {
        c_api.v8_throw(ctx, "Expected function");
        return null;
    }
    var delay_ms: u64 = 0;
    if (argc >= 2) {
        const d = value_mod.toFloat64(ctx, args.?[1]) orelse return null;
        delay_ms = timers_mod.normalizeDelay(d);
    }
    const id = instanceIdFromCtx(ctx);
    const callback = value_mod.dupValue(ctx, args.?[0]);
    if (callback == null) {
        c_api.v8_throw(ctx, "Timer allocation failed");
        return null;
    }
    const trace = async_stack.capture(id);
    const timer_id = timers_mod.schedule(id, ctx, callback, delay_ms, is_interval, trace) orelse {
        value_mod.freeValue(ctx, callback);
        if (trace) |captured| async_stack.freeTrace(captured);
        c_api.v8_throw(ctx, "Timer allocation failed");
        return null;
    };
    return value_mod.newInt32Val(ctx, timer_id);
}

fn jsSetTimeout(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    return createTimer(ctx, args, argc, false);
}
fn jsSetInterval(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    return createTimer(ctx, args, argc, true);
}
fn jsClearTimer(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    const c = ctx orelse return null;
    if (argc < 1 or args == null) return value_mod.undefinedValue();
    const number = value_mod.toFloat64(c, args.?[0]) orelse return null;
    if (!std.math.isFinite(number) or number < @as(f64, @floatFromInt(std.math.minInt(i32))) or number > @as(f64, @floatFromInt(std.math.maxInt(i32)))) {
        return value_mod.undefinedValue();
    }
    const timer_id: i32 = @intFromFloat(@trunc(number));
    timers_mod.cancel(instanceIdFromCtx(c), timer_id);
    return value_mod.undefinedValue();
}

fn jsReportUncaughtMicrotask(ctx: ?*c_api.Context, _: Value, args: ?[*]const Value, argc: usize, _: ?*anyopaque) callconv(.c) Value {
    const c = ctx orelse return null;
    if (argc > 0 and args != null) {
        const alloc = c_api.contextAllocator(c);
        if (value_mod.valueToStringAlloc(alloc, c, args.?[0])) |message| {
            defer alloc.free(message);
            @import("../../inspector/root.zig").exceptions.reportUncaught(c_api.contextInstanceId(c), message, "");
        }
    }
    return value_mod.undefinedValue();
}

pub fn registerTimers(ctx: Context) void {
    bindGlobal(ctx, "setTimeout", jsSetTimeout);
    bindGlobal(ctx, "setInterval", jsSetInterval);
    bindGlobal(ctx, "clearTimeout", jsClearTimer);
    bindGlobal(ctx, "clearInterval", jsClearTimer);

    const installed = value_mod.evalValue(ctx, queue_microtask_polyfill, "<timers>");
    if (installed.err_text) |e| c_api.c_mem.free(e);
    if (installed.exception) |ex| value_mod.freeValue(ctx, ex);
    if (installed.value) |fn_val| {
        defer value_mod.freeValue(ctx, fn_val);
        if (value_mod.isFunction(ctx, fn_val)) {
            const report_fn = value_mod.makeFunction(ctx, "reportUncaughtMicrotask", jsReportUncaughtMicrotask, null);
            if (report_fn != null) {
                defer value_mod.freeValue(ctx, report_fn);
                const args = [_]Value{report_fn};
                if (value_mod.callFunction(ctx, fn_val, value_mod.undefinedValue(), &args)) |r| {
                    value_mod.freeValue(ctx, r);
                }
            }
        }
    }
}
