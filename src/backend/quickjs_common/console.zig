//! Shared `console.*` callbacks bound onto the global object by `lifecycle.registerConsole`. One C function handles every method; the per-method kind is QuickJS's "magic" integer.
//!
//! `log_handler` still receives one joined string. The console tap also sees the raw JS values, the CDP type, and a borrowed debug stack so the inspector can emit one RemoteObject per argument.

const std = @import("std");
const types = @import("../../types.zig");
const console_format = @import("../console_format.zig");
const console_log = @import("../console_log.zig");
const console_timers = @import("../console_timers.zig");

pub const Mode = enum { normal, time, time_end, assert };

/// One row is both the QuickJS magic integer and the CDP console type. `lifecycle.registerConsole` binds `js_name`; `kindFromMagic` looks up `magic`. `cdp_type` is not derived from the method name: `group` is `"startGroup"`, and `time` is empty because `console.time` emits no console event.
pub const ConsoleBinding = struct {
    js_name: [*:0]const u8,
    magic: c_int,
    level: types.LogLevel,
    cdp_type: []const u8,
    mode: Mode,
};

pub const console_bindings = [_]ConsoleBinding{
    .{ .js_name = "log", .magic = 0, .level = .debug, .cdp_type = "log", .mode = .normal },
    .{ .js_name = "debug", .magic = 4, .level = .debug, .cdp_type = "debug", .mode = .normal },
    .{ .js_name = "info", .magic = 1, .level = .info, .cdp_type = "info", .mode = .normal },
    .{ .js_name = "warn", .magic = 2, .level = .warn, .cdp_type = "warning", .mode = .normal },
    .{ .js_name = "error", .magic = 3, .level = .err, .cdp_type = "error", .mode = .normal },
    .{ .js_name = "dir", .magic = 5, .level = .debug, .cdp_type = "dir", .mode = .normal },
    .{ .js_name = "table", .magic = 6, .level = .debug, .cdp_type = "table", .mode = .normal },
    .{ .js_name = "trace", .magic = 7, .level = .debug, .cdp_type = "trace", .mode = .normal },
    .{ .js_name = "assert", .magic = 8, .level = .err, .cdp_type = "assert", .mode = .assert },
    .{ .js_name = "group", .magic = 9, .level = .debug, .cdp_type = "startGroup", .mode = .normal },
    .{ .js_name = "groupCollapsed", .magic = 10, .level = .debug, .cdp_type = "startGroupCollapsed", .mode = .normal },
    .{ .js_name = "groupEnd", .magic = 11, .level = .debug, .cdp_type = "endGroup", .mode = .normal },
    .{ .js_name = "time", .magic = 12, .level = .debug, .cdp_type = "", .mode = .time },
    .{ .js_name = "timeEnd", .magic = 13, .level = .debug, .cdp_type = "timeEnd", .mode = .time_end },
};

const Kind = struct {
    level: types.LogLevel,
    cdp_type: []const u8,
    mode: Mode,
};

const default_timer_label = "default";

fn kindFromMagic(magic: c_int) Kind {
    for (console_bindings) |binding| {
        if (binding.magic == magic) {
            return .{
                .level = binding.level,
                .cdp_type = binding.cdp_type,
                .mode = binding.mode,
            };
        }
    }
    return .{ .level = .debug, .cdp_type = "log", .mode = .normal };
}

fn appendPart(buf: *std.ArrayList(u8), part: []const u8) void {
    buf.ensureUnusedCapacity(std.heap.c_allocator, part.len) catch return;
    buf.appendSliceAssumeCapacity(part);
}

pub fn create(comptime c: type, comptime exception: type) type {
    const qjs = c.qjs;
    const diagnostic = @import("../../inspector/backends/quickjs_console.zig").create(c);

    return struct {
        pub const ConsoleBinding = @import("console.zig").ConsoleBinding;
        pub const console_bindings = @import("console.zig").console_bindings;

        fn instanceIdFromCtx(ctx: ?*qjs.JSContext) i32 {
            const ptr = qjs.JS_GetContextOpaque(ctx);
            return @bitCast(@as(u32, @truncate(@intFromPtr(ptr))));
        }

        fn drainPendingException(ctx: ?*qjs.JSContext) void {
            const pending = qjs.JS_HasException(ctx);
            const has = if (@TypeOf(pending) == bool) pending else pending != 0;
            if (!has) return;
            const exc = qjs.JS_GetException(ctx);
            if (!c.jsIsNull(exc)) c.jsbay_qjs_JS_FreeValue(ctx, exc);
        }

        fn argLabel(ctx: ?*qjs.JSContext, argc: c_int, argv: [*c]qjs.JSValue) ?[]u8 {
            if (argc <= 0 or argv == null) return std.heap.c_allocator.dupe(u8, default_timer_label) catch null;
            if (exception.valueToString(ctx, argv[0])) |s| {
                const copy = std.heap.c_allocator.dupe(u8, s) catch {
                    std.heap.c_allocator.free(@constCast(s));
                    return null;
                };
                std.heap.c_allocator.free(@constCast(s));
                return copy;
            }
            drainPendingException(ctx);
            return std.heap.c_allocator.dupe(u8, default_timer_label) catch null;
        }

        fn appendJoined(ctx: ?*qjs.JSContext, buf: *std.ArrayList(u8), argc: c_int, argv: [*c]qjs.JSValue) void {
            if (argc <= 0 or argv == null) return;
            var i: c_int = 0;
            while (i < argc) : (i += 1) {
                if (i > 0) appendPart(buf, " ");
                const val = argv[@intCast(i)];
                if (c.jsIsObject(val)) {
                    if (exception.jsonStringify(ctx, val)) |s| {
                        appendPart(buf, s);
                        std.heap.c_allocator.free(@constCast(s));
                    } else {
                        drainPendingException(ctx);
                        appendPart(buf, "[object Object]");
                    }
                } else if (exception.valueToString(ctx, val)) |s| {
                    appendPart(buf, s);
                    std.heap.c_allocator.free(@constCast(s));
                } else {
                    drainPendingException(ctx);
                }
            }
        }

        fn publish(
            ctx: ?*qjs.JSContext,
            argc: c_int,
            argv: [*c]qjs.JSValue,
            level: types.LogLevel,
            cdp_type: []const u8,
            c_msg: [*:0]const u8,
        ) void {
            const id = instanceIdFromCtx(ctx);
            console_log.deliver(id, level, c_msg);
            diagnostic.publishDiagnostic(id, ctx, argc, argv, level, cdp_type, c_msg);
        }

        pub fn jsConsoleLog(ctx: ?*qjs.JSContext, _this: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue, magic: c_int) callconv(.c) qjs.JSValue {
            _ = _this;
            const kind = kindFromMagic(magic);
            const id = instanceIdFromCtx(ctx);

            switch (kind.mode) {
                .time => {
                    const label = argLabel(ctx, argc, argv) orelse return c.JS_UNDEFINED;
                    defer std.heap.c_allocator.free(label);
                    console_timers.remember(id, label);
                    return c.JS_UNDEFINED;
                },
                .time_end => {
                    const label = argLabel(ctx, argc, argv) orelse return c.JS_UNDEFINED;
                    defer std.heap.c_allocator.free(label);
                    const text = if (console_timers.take(id, label)) |start|
                        std.fmt.allocPrint(std.heap.c_allocator, "{s}: {d} ms", .{ label, @max(@import("../../platform/io.zig").monotonicMilliseconds() - start, 0) }) catch return c.JS_UNDEFINED
                    else
                        std.fmt.allocPrint(std.heap.c_allocator, "Timer '{s}' does not exist", .{label}) catch return c.JS_UNDEFINED;
                    defer std.heap.c_allocator.free(text);
                    const text_z = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch return c.JS_UNDEFINED;
                    defer std.heap.c_allocator.free(text_z);
                    const js_text = c.jsbay_qjs_JS_NewString(ctx, text_z.ptr);
                    if (c.jsIsException(js_text)) {
                        c.jsbay_qjs_JS_FreeValue(ctx, qjs.JS_GetException(ctx));
                        return c.JS_UNDEFINED;
                    }
                    defer c.jsbay_qjs_JS_FreeValue(ctx, js_text);
                    var one = [_]qjs.JSValue{js_text};
                    publish(ctx, 1, &one, kind.level, kind.cdp_type, text_z.ptr);
                    return c.JS_UNDEFINED;
                },
                .assert => {
                    if (argc > 0) {
                        const cond = qjs.JS_ToBool(ctx, argv[0]);
                        if (cond < 0) return c.JS_EXCEPTION;
                        if (cond > 0) return c.JS_UNDEFINED;
                    }
                    if (argc <= 1) {
                        const text = "console.assert";
                        const js_text = c.jsbay_qjs_JS_NewString(ctx, text);
                        if (c.jsIsException(js_text)) {
                            c.jsbay_qjs_JS_FreeValue(ctx, qjs.JS_GetException(ctx));
                            return c.JS_UNDEFINED;
                        }
                        defer c.jsbay_qjs_JS_FreeValue(ctx, js_text);
                        var one = [_]qjs.JSValue{js_text};
                        publish(ctx, 1, &one, kind.level, kind.cdp_type, "console.assert");
                        return c.JS_UNDEFINED;
                    }
                    var buf: std.ArrayList(u8) = .empty;
                    defer buf.deinit(std.heap.c_allocator);
                    appendJoined(ctx, &buf, argc - 1, argv + 1);
                    const c_msg = console_format.finishMessage(std.heap.c_allocator, &buf) catch return c.JS_UNDEFINED;
                    defer std.heap.c_allocator.free(c_msg);
                    publish(ctx, argc - 1, argv + 1, kind.level, kind.cdp_type, c_msg.ptr);
                    return c.JS_UNDEFINED;
                },
                .normal => {},
            }

            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(std.heap.c_allocator);
            appendJoined(ctx, &buf, argc, argv);
            const c_msg = console_format.finishMessage(std.heap.c_allocator, &buf) catch return c.JS_UNDEFINED;
            defer std.heap.c_allocator.free(c_msg);
            publish(ctx, argc, argv, kind.level, kind.cdp_type, c_msg.ptr);
            return c.JS_UNDEFINED;
        }
    };
}
