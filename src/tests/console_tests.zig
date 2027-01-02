//! Tests for console.log / info / warn / error / debug.
//!
//! console.* methods route to the instance's `log_handler` with the correct LogLevel and a pre-formatted message string. These tests install a capturing handler and assert on the messages/levels it receives.

const std = @import("std");
const sync = @import("wake_loop");
const testing = std.testing;

const backend = @import("../backend.zig");
const engine = @import("../engine.zig");
const types = @import("../types.zig");
const helpers = @import("test_helpers.zig");

var reentrant_context_seen = false;
var reentrant_instance_id: i32 = 0;

fn reentrantLog(
    instance_id: u64,
    _: types.LogLevel,
    _: [*:0]const u8,
    _: ?*anyopaque,
) callconv(.c) void {
    reentrant_instance_id = helpers.internalId(instance_id);
    reentrant_context_seen = engine.getContext(helpers.internalId(instance_id)) != null;
}

var self_destroyed_instance_id: i32 = 0;

fn destroyFromLog(
    instance_id: u64,
    _: types.LogLevel,
    _: [*:0]const u8,
    _: ?*anyopaque,
) callconv(.c) void {
    self_destroyed_instance_id = helpers.internalId(instance_id);
    engine.destroy(helpers.internalId(instance_id));
}

// ---------------------------------------------------------------------------
// Log capture.
//
// The captured entries are stored in a process-global because the C ABI log handler can't close over Zig locals. Each test that uses the handler must call `g_log_capture = LogCapture.init()` and `defer g_log_capture.deinit()`.
// ---------------------------------------------------------------------------

const LogCapture = struct {
    messages: std.ArrayList([]u8),
    levels: std.ArrayList(types.LogLevel),
    mutex: sync.Mutex = .{},

    fn init() LogCapture {
        return .{
            .messages = .empty,
            .levels = .empty,
        };
    }

    fn deinit(self: *LogCapture) void {
        for (self.messages.items) |m| std.heap.c_allocator.free(m);
        self.messages.deinit(std.heap.c_allocator);
        self.levels.deinit(std.heap.c_allocator);
        self.mutex.deinit();
    }

    fn count(self: *LogCapture) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.messages.items.len;
    }
};

var g_log_capture: LogCapture = undefined;

fn captureLog(
    instance_id: u64,
    level: types.LogLevel,
    msg: [*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    _ = instance_id;
    _ = user_data;
    g_log_capture.mutex.lock();
    defer g_log_capture.mutex.unlock();
    const s = std.mem.span(msg);
    const owned = std.heap.c_allocator.dupe(u8, s) catch return;
    g_log_capture.messages.append(std.heap.c_allocator, owned) catch {
        std.heap.c_allocator.free(owned);
        return;
    };
    g_log_capture.levels.append(std.heap.c_allocator, level) catch {};
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "console: log routes to handler at debug level" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log('hello')");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expectEqual(types.LogLevel.debug, g_log_capture.levels.items[0]);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "hello") != null);
}

test "console: handler may re-enter the instance registry" {
    reentrant_context_seen = false;
    reentrant_instance_id = 0;
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &reentrantLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log('re-enter')");
    try testing.expectEqual(id, reentrant_instance_id);
    try testing.expect(reentrant_context_seen);
}

test "console: handler may destroy its own instance" {
    self_destroyed_instance_id = 0;
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &destroyFromLog }));

    try helpers.evalOk(id, "console.log('destroy')");
    try testing.expectEqual(id, self_destroyed_instance_id);
    try testing.expect(engine.getContext(id) == null);
}

test "console: duplicate time labels do not replace the live timer" {
    if (!comptime backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;

    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.time('duplicate'); console.time('duplicate'); console.timeEnd('duplicate');");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "duplicate:") != null);
}

test "console: time state is removed before an instance id is reused" {
    if (!comptime backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;

    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    try helpers.evalOk(id, "console.time('stale')");
    engine.destroy(id);

    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);
    try helpers.evalOk(id, "console.timeEnd('stale')");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "does not exist") != null);
}

test "console: timer count is bounded per instance" {
    if (!comptime backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;

    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "for (var i = 0; i < 257; i++) console.time('limit-' + i); console.timeEnd('limit-256')");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "does not exist") != null);
}

test "console: info routes at info level" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.info('informational')");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expectEqual(types.LogLevel.info, g_log_capture.levels.items[0]);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "informational") != null);
}

test "console: warn routes at warn level" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.warn('careful')");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expectEqual(types.LogLevel.warn, g_log_capture.levels.items[0]);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "careful") != null);
}

test "console: error routes at err level" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.error('bad')");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expectEqual(types.LogLevel.err, g_log_capture.levels.items[0]);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "bad") != null);
}

test "console: debug routes at debug level" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.debug('trace')");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expectEqual(types.LogLevel.debug, g_log_capture.levels.items[0]);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "trace") != null);
}

test "console: multiple args are space-joined" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log('a', 'b', 42)");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expectEqualStrings("a b 42", g_log_capture.messages.items[0]);
}

test "console: long and unicode arguments are not truncated" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log('a'.repeat(4096), 'Ω')");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    const message = g_log_capture.messages.items[0];
    try testing.expectEqual(@as(usize, 4096 + " Ω".len), message.len);
    try testing.expect(std.mem.endsWith(u8, message, " Ω"));
}

test "console: object argument is JSON-stringified" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log({x:1})");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "\"x\":1") != null);
}

test "console: array argument is JSON-stringified" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log([1,2,3])");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "[1,2,3]") != null);
}

test "console: null argument renders as 'null'" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log(null)");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "null") != null);
}

test "console: undefined argument renders as 'undefined'" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log(undefined)");
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "undefined") != null);
}

test "console: log without handler does not crash" {
    // No log_handler configured — jsConsoleLog should silently drop the message.
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    try helpers.evalOk(id, "console.log('dropped'); console.info('also dropped'); console.error('ditto');");
    // Reaching here without aborting is success.
    try testing.expect(true);
}

test "console: multiple log calls accumulate in handler" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id,
        \\console.log('one');
        \\console.info('two');
        \\console.warn('three');
        \\console.error('four');
        \\console.debug('five');
    );

    try testing.expectEqual(@as(usize, 5), g_log_capture.count());
    try testing.expectEqual(types.LogLevel.debug, g_log_capture.levels.items[0]);
    try testing.expectEqual(types.LogLevel.info, g_log_capture.levels.items[1]);
    try testing.expectEqual(types.LogLevel.warn, g_log_capture.levels.items[2]);
    try testing.expectEqual(types.LogLevel.err, g_log_capture.levels.items[3]);
    try testing.expectEqual(types.LogLevel.debug, g_log_capture.levels.items[4]);

    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[0], "one") != null);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[1], "two") != null);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[2], "three") != null);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[3], "four") != null);
    try testing.expect(std.mem.indexOf(u8, g_log_capture.messages.items[4], "five") != null);
}

// ---------------------------------------------------------------------------
// Formatting values that cannot be serialized plainly must not poison the engine. The output text is deliberately not asserted.
//
// ---------------------------------------------------------------------------

const hostile_console_args = [_][]const u8{
    "{ a: 1n }",
    "10n",
    "(function () { var o = { name: 'loop' }; o.self = o; return o; })()",
    "[(function () { var a = []; a.push(a); return a; })()]",
    "function namedFn() { return 1; }",
    "(() => 1)",
    "new Error('formatted error')",
    "(function () { var e = new TypeError('with cause'); e.cause = e; return e; })()",
    "{ toJSON: function () { throw new Error('toJSON failed'); } }",
    "{ get boom() { throw new Error('getter failed'); } }",
    "Symbol('tag')",
    "{ [Symbol('key')]: 1, nested: { deep: 2n } }",
    "new Proxy({}, { ownKeys: function () { throw new Error('ownKeys failed'); } })",
};

fn expectConsoleLeavesEngineClean(comptime method: []const u8) !void {
    for (hostile_console_args) |arg| {
        g_log_capture = LogCapture.init();
        defer g_log_capture.deinit();

        const id = helpers.nextInstanceId();
        try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
        defer engine.destroy(id);

        var buf: [512]u8 = undefined;
        // The call itself may legitimately throw into the script for a hostile value; guard it so the eval outcome only reflects exceptions left behind by the host.
        const script = try std.fmt.bufPrint(&buf, "try {{ console." ++ method ++ "({s}); }} catch (e) {{}} 0", .{arg});
        const res = engine.evalScript(id, script, "<console-hostile>");
        defer helpers.freeEvalResult(res);
        if (res.err != null) {
            std.debug.print("console." ++ method ++ " left an eval error for argument `{s}`: {s}\n", .{ arg, res.err.? });
            return error.ConsoleLeftEvalError;
        }

        // At least one log line is produced, even when the formatter has to fall back for a hostile value.
        if (g_log_capture.count() < 1) {
            std.debug.print("console." ++ method ++ " produced no log for argument `{s}`\n", .{arg});
            return error.ConsoleLoggedNothing;
        }

        // No pending exception survives in the runtime itself, not only in what the next evaluation reports.
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const ctx = engine.getContext(id) orelse return error.NoContext;
            const pending = backend.ActiveEngineModule.qjs.JS_HasException(ctx);
            try testing.expect(if (@TypeOf(pending) == bool) !pending else pending == 0);
        }

        // The next evaluation is clean and so are promise jobs.
        try helpers.expectEvalEquals(id, "1 + 1", "2");
        try helpers.evalOk(id, "globalThis.__job = 0; Promise.resolve().then(function () { globalThis.__job = 1; });");
        try helpers.expectEvalEquals(id, "String(globalThis.__job)", "1");
    }
}

test "console: log of unserializable values leaves the engine usable" {
    try expectConsoleLeavesEngineClean("log");
}

test "console: error of unserializable values leaves the engine usable" {
    try expectConsoleLeavesEngineClean("error");
}

// The method set beyond these five differs by backend (the QuickJS family also exposes group, table, time, trace and others; JSC exposes only these), so only the common level methods are required.
test "console: the level methods are functions and the binding can be replaced" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    try helpers.expectEvalEquals(id,
        \\['log', 'info', 'warn', 'error', 'debug'].map(function (m) { return typeof console[m]; }).join(',')
    , "function,function,function,function,function");
    // The global binding itself is writable and configurable, so a script may shadow or delete it without breaking the engine.
    try helpers.expectEvalEquals(id,
        \\(function () {
        \\    var d = Object.getOwnPropertyDescriptor(globalThis, 'console');
        \\    return String(d.writable === true && d.configurable === true);
        \\})()
    , "true");
    try helpers.evalOk(id, "var saved = console; globalThis.console = undefined; globalThis.console = saved;");
    try helpers.expectEvalEquals(id, "typeof console.log", "function");
}

test "console: formatting does not depend on script-visible JSON" {
    g_log_capture = LogCapture.init();
    defer g_log_capture.deinit();

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .log_handler = &captureLog }));
    defer engine.destroy(id);

    try helpers.evalOk(id,
        \\JSON.stringify = function () { return 'HACKED'; };
        \\globalThis.JSON = { stringify: function () { return 'HACKED2'; } };
        \\console.log({ a: 1 });
    );
    try testing.expectEqual(@as(usize, 1), g_log_capture.count());
    const message = g_log_capture.messages.items[0];
    try testing.expect(std.mem.indexOf(u8, message, "\"a\":1") != null);
    try testing.expect(std.mem.indexOf(u8, message, "HACKED") == null);
}

const InspectorDisabled = if (!@import("build_options").inspector and backend.isQuickJsApiBackend(backend.active_backend)) struct {
    fn unexpectedTap(opaque_ptr: ?*anyopaque, _: i32, _: types.LogLevel, _: [*:0]const u8) callconv(.c) void {
        const calls: *usize = @ptrCast(@alignCast(opaque_ptr.?));
        calls.* += 1;
    }

    test "console: disabled Inspector preserves ordinary logs without diagnostic capture" {
        const tap = @import("../inspector/console_tap.zig");
        const probe = @import("debug_cold_probe.zig");
        g_log_capture = LogCapture.init();
        defer g_log_capture.deinit();
        const id = helpers.nextInstanceId();
        try testing.expect(engine.create(id, .{ .log_handler = captureLog }));
        defer engine.destroy(id);
        var tap_calls: usize = 0;
        tap.set(id, &tap_calls, unexpectedTap);
        defer tap.clear(id);
        probe.resetDebugStackCopies();
        try helpers.evalOk(id, "console.log('ordinary'); console.warn('warning')");
        try testing.expectEqual(@as(usize, 2), g_log_capture.count());
        try testing.expectEqual(@as(usize, 0), tap_calls);
        try testing.expectEqual(@as(usize, 0), probe.debugStackCopies());
        const debugger = @import("../inspector/debugger.zig");
        const snapshot = debugger.snapshotScripts(id);
        defer debugger.freeScriptSnapshot(snapshot);
        try testing.expectEqual(@as(usize, 0), snapshot.len);
    }
} else struct {};

comptime {
    _ = InspectorDisabled;
}

test "console: lazy methods satisfy in-operator, preserve replacements, and handle non-extensible console" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    // Property-existence checks must succeed before the first method lookup.
    try helpers.expectEvalEquals(id, "String(('log' in console) && ('warn' in console) && !('__missing_console_prop__' in console) && ('toString' in console))", "true");

    // Replacing one method before accessing another must preserve the replacement.
    try helpers.evalOk(id, "console.log = function () { return 777; };");
    try helpers.expectEvalEquals(id, "String(typeof console.warn === 'function' && console.log() === 777)", "true");

    // Making a fresh engine's console non-extensible before first lookup must not recurse infinitely.
    const id2 = helpers.nextInstanceId();
    try testing.expect(engine.create(id2, .{}));
    defer engine.destroy(id2);
    try helpers.expectEvalEquals(id2, "Object.preventExtensions(console); String(('log' in console) && typeof console.log === 'function')", "true");
}

const console_enumeration_names = if (backend.isQuickJsApiBackend(backend.active_backend))
    "['log','debug','info','warn','error','dir','table','trace','assert','group','groupCollapsed','groupEnd','time','timeEnd']"
else
    "['log','debug','info','warn','error']";

fn checkFreshConsole(script: []const u8) !void {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    const source = try std.fmt.allocPrint(testing.allocator,
        \\(function () {{
        \\  var names = {s};
        \\  function check(ok, message) {{ if (!ok) throw new Error(message); }}
        \\  function same(actual, expected) {{
        \\    check(JSON.stringify(actual) === JSON.stringify(expected), 'expected ' + JSON.stringify(expected) + ', got ' + JSON.stringify(actual));
        \\  }}
        \\  function allMethods(obj) {{
        \\    same(Object.keys(obj), names);
        \\    for (var i = 0; i < names.length; i++) check(typeof obj[names[i]] === 'function', 'missing ' + names[i]);
        \\  }}
        \\  {s}
        \\}})();
    , .{ console_enumeration_names, script });
    defer testing.allocator.free(source);
    try helpers.evalOk(id, source);
}

test "console enumeration: copying and listing preserve initial own methods" {
    const cases = [_][]const u8{
        "allMethods(Object.assign({}, console));",
        "allMethods({ ...console });",
        "same(Object.keys(console), names);",
        "same(Object.getOwnPropertyNames(console), names);",
        "same(Reflect.ownKeys(console), names);",
        \\var d = Object.getOwnPropertyDescriptor(console, 'warn');
        \\check(typeof d.value === 'function' && d.value === console.warn, 'descriptor value');
        \\same([d.writable, d.enumerable, d.configurable], [true, true, true]);
        ,
        \\var all = Object.getOwnPropertyDescriptors(console);
        \\same(Object.keys(all), names);
        \\names.forEach(function (n) {
        \\  check(typeof all[n].value === 'function' && all[n].value.name === n, 'descriptor ' + n);
        \\  same([all[n].writable, all[n].enumerable, all[n].configurable], [true, true, true]);
        \\});
        ,
        \\var found = [];
        \\for (var key in console) found.push(key);
        \\same(found, names);
        ,
        \\var serialized = JSON.parse(JSON.stringify(console, function (key, value) {
        \\  return typeof value === 'function' ? value.name : value;
        \\}));
        \\same(Object.keys(serialized), names);
        \\same(Object.values(serialized), names);
        \\same(JSON.stringify(console), '{}');
        ,
        \\check('log' in console, 'existing method');
        \\check(Object.prototype.hasOwnProperty.call(console, 'error'), 'own method');
        \\check(!Object.prototype.hasOwnProperty.call(console, Symbol('log')), 'symbol is distinct');
        \\check(Object.getPrototypeOf(console) === Object.prototype, 'prototype');
        \\same(Object.prototype.toString.call(console), '[object Object]');
        \\same(console.toString(), '[object Object]');
    };
    for (cases) |case| try checkFreshConsole(case);
}

test "console enumeration: deletion and redefinition before first access" {
    const cases = [_][]const u8{
        \\check(delete console.missing, 'delete missing');
        \\check(delete console.log, 'delete log');
        \\check(!('log' in console), 'deleted method absent');
        \\check(Object.getOwnPropertyDescriptor(console, 'log') === undefined, 'deleted descriptor');
        \\same(Object.keys(console), names.slice(1));
        \\console.log = 42;
        \\same(Object.keys(console), names.slice(1).concat(['log']));
        \\same(console.log, 42);
        ,
        \\Object.defineProperty(console, 'log', { writable: false });
        \\var d = Object.getOwnPropertyDescriptor(console, 'log');
        \\check(typeof d.value === 'function', 'partial redefinition preserves value');
        \\same([d.writable, d.enumerable, d.configurable], [false, true, true]);
        \\check(!Reflect.set(console, 'log', 1), 'read-only assignment');
        \\check(Reflect.defineProperty(console, 'log', { value: 2 }), 'configurable redefinition');
        ,
        \\var calls = 0;
        \\Object.defineProperty(console, 'warn', {
        \\  get: function () { return 123; },
        \\  set: function (v) { calls += v; },
        \\  enumerable: false, configurable: true
        \\});
        \\same(console.warn, 123);
        \\console.warn = 2;
        \\same(calls, 2);
        \\check(Object.keys(console).indexOf('warn') < 0, 'hidden accessor');
        \\check(Object.getOwnPropertyNames(console).indexOf('warn') >= 0, 'accessor name');
        \\check(typeof Object.getOwnPropertyDescriptor(console, 'warn').get === 'function', 'accessor descriptor');
        \\check(delete console.warn, 'delete accessor');
        ,
        \\console.log = function () { return 777; };
        \\console.custom = 9;
        \\var symbol = Symbol('custom');
        \\console[symbol] = 10;
        \\same(console.log(), 777);
        \\same(Object.keys(console), names.concat(['custom']));
        \\check(Reflect.ownKeys(console).indexOf(symbol) >= 0, 'custom symbol');
        \\same(Object.assign({}, console).custom, 9);
        \\same({ ...console }[symbol], 10);
        \\check(delete console.custom && delete console[symbol], 'delete custom properties');
        \\allMethods(console);
        ,
        \\Object.defineProperty(console, 'debug', {
        \\  value: 5, writable: false, enumerable: true, configurable: false
        \\});
        \\check(!Reflect.deleteProperty(console, 'debug'), 'nonconfigurable deletion');
        \\check(!Reflect.defineProperty(console, 'debug', { enumerable: false }), 'nonconfigurable redefinition');
        \\same(console.debug, 5);
    };
    for (cases) |case| try checkFreshConsole(case);
}

test "console enumeration: freezing, sealing, and preventing extensions before first access" {
    const cases = [_][]const u8{
        \\check(Object.freeze(console) === console, 'freeze result');
        \\check(Object.isFrozen(console), 'frozen');
        \\allMethods(console);
        \\names.forEach(function (n) {
        \\  var d = Object.getOwnPropertyDescriptor(console, n);
        \\  same([d.writable, d.enumerable, d.configurable], [false, true, false]);
        \\  check(!Reflect.deleteProperty(console, n), 'frozen deletion');
        \\  check(!Reflect.set(console, n, 1), 'frozen assignment');
        \\});
        \\check(!Reflect.defineProperty(console, 'extra', { value: 1 }), 'frozen addition');
        \\allMethods({ ...console });
        ,
        \\Object.seal(console);
        \\check(Object.isSealed(console) && !Object.isFrozen(console), 'sealed');
        \\allMethods(console);
        \\check(!Reflect.deleteProperty(console, 'log'), 'sealed deletion');
        \\console.log = 3;
        \\same(console.log, 3);
        \\check(!Reflect.set(console, 'extra', 1), 'sealed addition');
        ,
        \\Object.preventExtensions(console);
        \\check(!Reflect.defineProperty(console, 'extra', { value: 1 }), 'nonextensible addition');
        \\check('log' in console, 'nonextensible method exists');
        \\allMethods(console);
        \\var first = console.log;
        \\check(console.log === first, 'stable method identity');
        \\check(delete console.debug, 'delete from nonextensible console');
        \\check(!Reflect.defineProperty(console, 'debug', { value: 1 }), 'cannot recreate deleted method');
        \\console.warn = 4;
        \\same(console.warn, 4);
        ,
        \\Object.preventExtensions(console);
        \\check(Reflect.defineProperty(console, 'log', { enumerable: false }), 'redefine existing method');
        \\check(Object.keys(console).indexOf('log') < 0, 'hidden method');
        \\check(delete console.log, 'delete hidden method');
        ,
        \\console.extra = 1;
        \\Object.freeze(console);
        \\check(Object.isFrozen(console), 'freeze after extension');
        \\same(Object.keys(console), names.concat(['extra']));
        ,
        \\var proto = { inherited: 8 };
        \\Object.setPrototypeOf(console, proto);
        \\check(Object.getPrototypeOf(console) === proto, 'custom prototype');
        \\console.extra = console;
        \\check({ ...console }.extra === console, 'cyclic custom property');
        \\var found = [];
        \\for (var key in console) found.push(key);
        \\same(found, names.concat(['extra', 'inherited']));
    };
    for (cases) |case| try checkFreshConsole(case);
}

const ConsoleAllocationTests = if (backend.isQuickJsApiBackend(backend.active_backend)) struct {
    const m = backend.ActiveEngineModule;
    const qjs = m.qjs;
    const c = m.c_api;

    fn unwrap(comptime T: type) type {
        return switch (@typeInfo(T)) {
            .optional => |info| unwrap(info.child),
            .pointer => |info| unwrap(info.child),
            else => T,
        };
    }
    fn Param(comptime field: []const u8, comptime index: usize) type {
        const info = @typeInfo(unwrap(@FieldType(qjs.JSMallocFunctions, field))).@"fn";
        if (@hasField(@TypeOf(info), "param_types")) return info.param_types[index].?;
        return info.params[index].type.?;
    }

    const Fault = struct {
        enabled: bool = false,
        remaining: usize = 0,
        failed: bool = false,
        live: usize = 0,

        const header = 16;

        fn from(owner: anytype) *Fault {
            if (comptime backend.active_backend == .quickjs) {
                const ms: *qjs.JSMallocState = @ptrCast(@alignCast(owner));
                return @ptrCast(@alignCast(ms.@"opaque".?));
            }
            return @ptrCast(@alignCast(owner.?));
        }

        fn reject(self: *Fault) bool {
            if (!self.enabled or self.failed) return false;
            if (self.remaining == 0) {
                self.failed = true;
                return true;
            }
            self.remaining -= 1;
            return false;
        }

        fn prefix(ptr: anytype) *usize {
            const bytes: [*]u8 = @ptrCast(@constCast(ptr));
            return @ptrCast(@alignCast(bytes - header));
        }

        fn account(owner: anytype, old_size: usize, new_size: usize, added: bool, removed: bool) void {
            if (comptime backend.active_backend == .quickjs) {
                const s: *qjs.JSMallocState = @ptrCast(@alignCast(owner));
                s.malloc_size = s.malloc_size - old_size + new_size;
                if (added) s.malloc_count += 1;
                if (removed) s.malloc_count -= 1;
            }
        }

        fn allocate(owner: anytype, size: usize) ?*anyopaque {
            const self = from(owner);
            if (self.reject()) return null;
            const raw = std.c.malloc(size + header) orelse return null;
            const bytes: [*]u8 = @ptrCast(raw);
            const ptr: *anyopaque = @ptrCast(bytes + header);
            prefix(ptr).* = size;
            self.live += 1;
            account(owner, 0, size, true, false);
            return ptr;
        }

        fn release(owner: anytype, ptr: ?*anyopaque) void {
            const p = ptr orelse return;
            const self = from(owner);
            const base: [*]u8 = @ptrCast(prefix(p));
            account(owner, prefix(p).*, 0, false, true);
            self.live -= 1;
            std.c.free(base);
        }

        fn malloc(owner: Param("js_malloc", 0), size: usize) callconv(.c) ?*anyopaque {
            return allocate(owner, size);
        }
        fn calloc(owner: ?*anyopaque, count: usize, size: usize) callconv(.c) ?*anyopaque {
            const total = std.math.mul(usize, count, size) catch return null;
            const ptr = allocate(owner, total) orelse return null;
            const bytes: [*]u8 = @ptrCast(ptr);
            @memset(bytes[0..total], 0);
            return ptr;
        }
        fn free(owner: Param("js_free", 0), ptr: Param("js_free", 1)) callconv(.c) void {
            release(owner, ptr);
        }
        fn realloc(owner: Param("js_realloc", 0), ptr: Param("js_realloc", 1), size: usize) callconv(.c) ?*anyopaque {
            const p = ptr orelse return if (size == 0) null else allocate(owner, size);
            if (size == 0 and backend.active_backend == .quickjs) {
                release(owner, p);
                return null;
            }
            const self = from(owner);
            if (self.reject()) return null;
            const base: [*]u8 = @ptrCast(prefix(p));
            const old_size = prefix(p).*;
            const raw = std.c.realloc(base, size + header) orelse return null;
            const bytes: [*]u8 = @ptrCast(raw);
            const result: *anyopaque = @ptrCast(bytes + header);
            prefix(result).* = size;
            account(owner, old_size, size, false, false);
            return result;
        }
        fn usable(ptr: Param("js_malloc_usable_size", 0)) callconv(.c) usize {
            const p = ptr orelse return 0;
            return prefix(p).*;
        }

        const functions: qjs.JSMallocFunctions = blk: {
            var f: qjs.JSMallocFunctions = std.mem.zeroes(qjs.JSMallocFunctions);
            f.js_malloc = malloc;
            f.js_free = free;
            f.js_realloc = realloc;
            f.js_malloc_usable_size = usable;
            if (@hasField(qjs.JSMallocFunctions, "js_calloc")) f.js_calloc = calloc;
            break :blk f;
        };
    };

    const Fixture = struct {
        fault: *Fault,
        rt: ?*qjs.JSRuntime,
        ctx: ?*qjs.JSContext,

        fn init(fault: *Fault) !Fixture {
            const rt = qjs.JS_NewRuntime2(&Fault.functions, fault) orelse return error.NoRuntime;
            errdefer qjs.JS_FreeRuntime(rt);
            const ctx = qjs.JS_NewContext(rt) orelse return error.NoContext;
            return .{ .fault = fault, .rt = rt, .ctx = ctx };
        }
        fn deinit(self: *Fixture) void {
            self.fault.enabled = false;
            qjs.JS_FreeContext(self.ctx);
            qjs.JS_FreeRuntime(self.rt);
        }
        fn consoleObject(self: *Fixture) qjs.JSValue {
            const global = qjs.JS_GetGlobalObject(self.ctx);
            defer c.jsbay_qjs_JS_FreeValue(self.ctx, global);
            return qjs.JS_GetPropertyStr(self.ctx, global, "console");
        }
        fn clearException(self: *Fixture) void {
            const pending = qjs.JS_HasException(self.ctx);
            const has = if (@TypeOf(pending) == bool) pending else pending != 0;
            if (has) {
                const exc = qjs.JS_GetException(self.ctx);
                c.jsbay_qjs_JS_FreeValue(self.ctx, exc);
            }
        }
        fn functions(self: *Fixture) i64 {
            var usage: qjs.JSMemoryUsage = undefined;
            qjs.JS_ComputeMemoryUsage(self.rt, &usage);
            return usage.c_func_count;
        }
        fn eval(self: *Fixture, source: [:0]const u8) !void {
            const result = qjs.JS_Eval(self.ctx, source.ptr, source.len, "<console-test>", qjs.JS_EVAL_TYPE_GLOBAL);
            defer c.jsbay_qjs_JS_FreeValue(self.ctx, result);
            if (c.jsIsException(result)) return error.JSException;
        }
    };

    fn exhaustFreeBlocks(f: *Fixture, held: *std.ArrayList(*anyopaque)) !void {
        if (comptime backend.active_backend != .quickjs) return;
        // QuickJS reuses free blocks from its arenas. Consume those blocks so that subsequent allocations must request memory from the test allocator.
        var size: usize = 8;
        while (size <= 512) : (size += 8) {
            while (true) {
                try held.ensureUnusedCapacity(testing.allocator, 1);
                f.fault.remaining = 0;
                f.fault.failed = false;
                f.fault.enabled = true;
                const ptr = qjs.js_malloc_rt(f.rt, size);
                f.fault.enabled = false;
                if (ptr) |p| {
                    held.appendAssumeCapacity(p);
                } else {
                    break;
                }
            }
        }
        f.fault.failed = false;
        f.clearException();
    }

    const Operation = enum { descriptor, enumeration, deletion, definition, nonextensible, registration };

    fn run(self: *Fixture, op: Operation, obj: qjs.JSValue, atom: qjs.JSAtom) c_int {
        switch (op) {
            .descriptor, .nonextensible => {
                var desc: qjs.JSPropertyDescriptor = undefined;
                const result = qjs.JS_GetOwnProperty(self.ctx, &desc, obj, atom);
                if (result > 0) {
                    c.jsbay_qjs_JS_FreeValue(self.ctx, desc.value);
                    c.jsbay_qjs_JS_FreeValue(self.ctx, desc.getter);
                    c.jsbay_qjs_JS_FreeValue(self.ctx, desc.setter);
                }
                return result;
            },
            .enumeration => {
                var tab: [*c]qjs.JSPropertyEnum = null;
                var len: u32 = 0;
                const result = qjs.JS_GetOwnPropertyNames(self.ctx, &tab, &len, obj, qjs.JS_GPN_STRING_MASK | qjs.JS_GPN_ENUM_ONLY);
                if (result < 0) return -1;
                qjs.JS_FreePropertyEnum(self.ctx, tab, len);
                return if (len == 14) 1 else -1;
            },
            .deletion => return qjs.JS_DeleteProperty(self.ctx, obj, atom, 0),
            .definition => return qjs.JS_DefineProperty(self.ctx, obj, atom, c.JS_UNDEFINED, c.JS_UNDEFINED, c.JS_UNDEFINED, qjs.JS_PROP_HAS_VALUE),
            .registration => {
                backend.ActiveEngine.registerConsole(self.ctx);
                const pending = qjs.JS_HasException(self.ctx);
                const has = if (@TypeOf(pending) == bool) pending else pending != 0;
                return if (has) -1 else 1;
            },
        }
    }

    test "console enumeration: console functions remain lazy until first use" {
        var fault: Fault = .{};
        defer std.debug.assert(fault.live == 0);
        {
            var f = try Fixture.init(&fault);
            defer f.deinit();
            backend.ActiveEngine.registerConsole(f.ctx);
            const obj = f.consoleObject();
            defer c.jsbay_qjs_JS_FreeValue(f.ctx, obj);
            const log = qjs.JS_NewAtom(f.ctx, "log");
            try testing.expect(log != 0);
            defer qjs.JS_FreeAtom(f.ctx, log);
            const unknown = qjs.JS_NewAtom(f.ctx, "unknownProperty");
            try testing.expect(unknown != 0);
            defer qjs.JS_FreeAtom(f.ctx, unknown);
            const initial = f.functions();
            try testing.expectEqual(@as(c_int, 1), qjs.JS_HasProperty(f.ctx, obj, log));
            var tab: [*c]qjs.JSPropertyEnum = null;
            var len: u32 = 0;
            try testing.expectEqual(@as(c_int, 0), qjs.JS_GetOwnPropertyNames(f.ctx, &tab, &len, obj, qjs.JS_GPN_STRING_MASK));
            qjs.JS_FreePropertyEnum(f.ctx, tab, len);
            try testing.expectEqual(@as(u32, 14), len);
            try testing.expectEqual(@as(c_int, 1), qjs.JS_DeleteProperty(f.ctx, obj, unknown, 0));
            try testing.expectEqual(initial, f.functions());
            try f.eval("var method = console.log;");
            try testing.expectEqual(initial + 14, f.functions());
            try f.eval(
                \\console.self = console;
                \\Object.defineProperty(console, 'warn', { get: function () { return console; }, configurable: true });
                \\delete globalThis.console;
                \\method = null;
            );
        }
    }

    test "console enumeration: allocation failures roll back and allow retry" {
        for (std.enums.values(Operation)) |op| {
            var failures: usize = 0;
            var completed = false;
            for (0..1000) |index| {
                var fault: Fault = .{};
                var failure = false;
                {
                    var f = try Fixture.init(&fault);
                    defer f.deinit();
                    if (op != .registration) backend.ActiveEngine.registerConsole(f.ctx);
                    const obj = f.consoleObject();
                    defer c.jsbay_qjs_JS_FreeValue(f.ctx, obj);
                    const atom = qjs.JS_NewAtom(f.ctx, "log");
                    try testing.expect(atom != 0);
                    defer qjs.JS_FreeAtom(f.ctx, atom);
                    if (op == .nonextensible) try testing.expectEqual(@as(c_int, 1), qjs.JS_PreventExtensions(f.ctx, obj));
                    var held: std.ArrayList(*anyopaque) = .empty;
                    defer {
                        for (held.items) |ptr| qjs.js_free_rt(f.rt, ptr);
                        held.deinit(testing.allocator);
                    }
                    try exhaustFreeBlocks(&f, &held);
                    const initial = f.functions();

                    fault.remaining = index;
                    fault.enabled = true;
                    const result = run(&f, op, obj, atom);
                    fault.enabled = false;
                    for (held.items) |ptr| qjs.js_free_rt(f.rt, ptr);
                    held.clearRetainingCapacity();
                    failure = fault.failed;
                    if (failure) failures += 1;
                    if (result < 0) f.clearException() else try testing.expect(result > 0);

                    if (op == .registration) {
                        f.clearException();
                        const registered = f.consoleObject();
                        defer c.jsbay_qjs_JS_FreeValue(f.ctx, registered);
                        if (!c.jsIsObject(registered)) backend.ActiveEngine.registerConsole(f.ctx);
                    } else {
                        const after = f.functions();
                        if (result < 0) {
                            // A failure can occur after initialization, for example while collecting enumeration results.
                            try testing.expect(after == initial or after == initial + 14);
                            if (op == .descriptor or op == .nonextensible or op == .deletion) try testing.expectEqual(initial, after);
                        }
                        if (op == .deletion) {
                            if (result < 0) try testing.expect(run(&f, op, obj, atom) > 0);
                            try f.eval("if (Object.prototype.hasOwnProperty.call(console, 'log')) throw new Error('deletion lost');");
                        } else {
                            try testing.expect(run(&f, if (op == .enumeration) .descriptor else op, obj, atom) > 0);
                            try f.eval("if (Object.getOwnPropertyNames(console).length !== 14) throw new Error('missing console properties');");
                        }
                    }
                    try f.eval(
                        \\var names = ['debug','info','warn','error','dir','table','trace','assert','group','groupCollapsed','groupEnd','time','timeEnd'];
                        \\for (var i = 0; i < names.length; i++) {
                        \\  if (typeof console[names[i]] !== 'function') throw new Error('missing ' + names[i]);
                        \\}
                        \\console.cycle = console;
                    );
                }
                try testing.expectEqual(@as(usize, 0), fault.live);
                if (!failure) {
                    completed = true;
                    break;
                }
            }
            try testing.expect(completed);
            try testing.expect(failures > 0);
        }
    }
} else struct {};

comptime {
    _ = ConsoleAllocationTests;
}
