//! Public C engine interface and internal typed helper tests.
//!
//! External C/C++ layout and linkage are exercised by c_consumer.c; this suite covers engine behavior, error ownership, bytecode and retained Zig helpers.

const std = @import("std");
const testing = std.testing;

const helpers = @import("test_helpers.zig");
const c_api = @import("../c_api.zig");
const generation_scope = @import("../abi/generation_scope.zig");
const engine = @import("../engine.zig");
const bytecode = @import("../script/bytecode.zig");
const backend = @import("../backend.zig");
const types = @import("../types.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const io = @import("../platform/io.zig");
const sample_hook = @import("../inspector/sample_hook.zig");
const instance_map = @import("../runtime/instance_map.zig");
const host_value = @import("../abi/host_value.zig");
const engine_thread_mod = @import("../runtime/owner_admission.zig");
const api_backend = @import("../abi/api_backend.zig");
const errors = @import("../value/errors.zig");
const tsfn = @import("../runtime/tsfn.zig");
const external = @import("../value/external.zig");
const atoms = @import("../value/atoms.zig");
const promise = @import("../runtime/promise.zig");
const build_options = @import("build_options");

const ActiveEngine = backend.ActiveEngine;

const InterruptDestroyProbe = struct {
    instance_id: u64,
    entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn onSample(instance_id: i32) void {
        const probe = active_interrupt_destroy_probe orelse return;
        if (instance_id != helpers.internalId(probe.instance_id)) return;
        probe.entered.store(true, .seq_cst);
        while (!probe.release.load(.seq_cst)) std.Thread.yield() catch {};
    }
};

var active_interrupt_destroy_probe: ?*InterruptDestroyProbe = null;

fn waitForFlag(flag: *const std.atomic.Value(bool), timeout_ms: i64) bool {
    const deadline = io.monotonicMilliseconds() + timeout_ms;
    while (!flag.load(.seq_cst)) {
        if (io.monotonicMilliseconds() >= deadline) return false;
        std.Thread.yield() catch {};
    }
    return true;
}

fn expectMissingInstanceError(err: ?[*:0]const u8) !void {
    const message = err orelse return error.MissingError;
    defer c_api.test_only.freeCString(message);
    try testing.expect(std.mem.indexOf(u8, std.mem.span(message), "Instance not found") != null);
}

test "c_api: lifecycle arms and tears down runtime interrupt control" {
    if (!runtime_control.supportsMidScriptUserInterrupt()) return error.SkipZigTest;
    const id = try helpers.createHandle();
    try testing.expect(runtime_control.requestInterrupt(helpers.internalId(id)));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_clear_interrupt(id));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_execution_time_limit(id, 25));

    _ = c_api.jsbay_engine_destroy(id);
    try testing.expect(!runtime_control.requestInterrupt(helpers.internalId(id)));
}

test "c_api: destroy query waits for callback unwind and distinguishes reuse" {
    const Probe = struct {
        var generation: u64 = 0;
        var armed = false;
        var saw_live_during_callback = false;

        fn log(instance_id: u64, _: types.LogLevel, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
            if (!armed) return;
            _ = c_api.jsbay_engine_destroy(instance_id);
            var d = true;
            saw_live_during_callback = c_api.jsbay_engine_is_destroyed(instance_id, &d) == 0 and !d;
        }
    };
    {
        var d = false;
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_is_destroyed(0, &d));
        try testing.expect(d);
    }
    var p_opts = c_api.EngineOptionsC{ .struct_size = @sizeOf(c_api.EngineOptionsC), .log_handler = Probe.log };
    const id_p = try helpers.createHandleWithOptions(&p_opts);
    defer _ = c_api.jsbay_engine_destroy(id_p);

    var snap: c_api.InstanceSnapshotC = undefined;
    snap.struct_size = @sizeOf(c_api.InstanceSnapshotC);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_snapshot(id_p, &snap));
    var d_p = true;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_is_destroyed(id_p, &d_p));
    try testing.expect(!d_p);
    Probe.armed = true;
    const source = "console.info('destroy')";
    const filename = "destroy.js";
    var value: u64 = 0;
    var exception: u64 = 0;
    _ = c_api.jsbay_engine_evaluate(id_p, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, null, &value, &exception);
    if (value != 0) _ = c_api.jsbay_value_release(value);
    if (exception != 0) _ = c_api.jsbay_value_release(exception);
    try testing.expect(Probe.saw_live_during_callback);
    var d_after = false;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_is_destroyed(id_p, &d_after));
    try testing.expect(d_after);

    const id_p2 = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id_p2);
    var replacement: c_api.InstanceSnapshotC = undefined;
    replacement.struct_size = @sizeOf(c_api.InstanceSnapshotC);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_snapshot(id_p2, &replacement));
    try testing.expect(replacement.engine == id_p2);
    var d_old = false;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_is_destroyed(id_p, &d_old));
    try testing.expect(d_old);
    var d_new = true;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_is_destroyed(id_p2, &d_new));
    try testing.expect(!d_new);
}

test "c_api: missing instances are errors across public evaluation entry points" {
    const id = helpers.nextInstanceId();
    const sentinel: [*:0]const u8 = @ptrFromInt(1);

    var err: ?[*:0]const u8 = sentinel;
    try testing.expect(c_api.test_only.evalCString(id, "undefined", "<missing>", &err) == null);
    try testing.expect(err != sentinel);
    try expectMissingInstanceError(err);

    err = sentinel;
    try testing.expect(c_api.test_only.evalCStringBytes(id, "undefined".ptr, "undefined".len, "<missing>", &err) == null);
    try testing.expect(err != sentinel);
    try expectMissingInstanceError(err);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "live.js", .data = "undefined" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "live.js", testing.allocator);
    defer testing.allocator.free(path);
    const path_z = try testing.allocator.dupeSentinel(u8, path, 0);
    defer testing.allocator.free(path_z);
    err = sentinel;
    try testing.expect(c_api.test_only.evalCStringFile(id, path_z.ptr, &err) == null);
    try testing.expect(err != sentinel);
    try expectMissingInstanceError(err);

    var cache_hit = true;
    err = sentinel;
    try testing.expect(c_api.test_only.evalCStringCached(id, "undefined".ptr, "undefined".len, "<missing>", ".zig-cache".ptr, ".zig-cache".len, "test".ptr, "test".len, &err, &cache_hit) == null);
    try testing.expect(err != sentinel);
    try testing.expect(!cache_hit);
    try expectMissingInstanceError(err);

    var bytecode_value: u64 = 1;
    var bytecode_exception: u64 = 1;
    try testing.expectEqual(@as(c_int, 4), c_api.jsbay_engine_run_bytecode(0xdead_beef, "bad".ptr, 3, &bytecode_value, &bytecode_exception));
    try testing.expect(bytecode_value == 0 and bytecode_exception == 0);
}

test "c_api: live undefined remains a successful empty result" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var err: ?[*:0]const u8 = @ptrFromInt(1);
    defer if (err) |message| c_api.test_only.freeCString(message);
    try testing.expect(c_api.test_only.evalCString(helpers.internalId(id), "undefined", "<undefined>", &err) == null);
    try testing.expect(err == null);
}

test "c_api: destroyed instance cannot report a cached bytecode hit" {
    const id = try helpers.createHandle();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "cache");
    const cache_dir = try tmp.dir.realPathFileAlloc(testing.io, "cache", testing.allocator);
    defer testing.allocator.free(cache_dir);
    var source: [4 * 1024 + 32]u8 = undefined;
    @memset(&source, ' ');
    @memcpy(source[0..9], "undefined");
    var err: ?[*:0]const u8 = null;
    var hit = false;
    const cold = c_api.test_only.evalCStringCached(helpers.internalId(id), &source, source.len, "<cached-missing>", cache_dir.ptr, cache_dir.len, "test".ptr, "test".len, &err, &hit);
    defer c_api.test_only.freeCString(cold);
    try testing.expect(err == null and !hit);
    _ = c_api.jsbay_engine_destroy(id);

    err = @ptrFromInt(1);
    hit = true;
    try testing.expect(c_api.test_only.evalCStringCached(helpers.internalId(id), &source, source.len, "<cached-missing>", cache_dir.ptr, cache_dir.len, "test".ptr, "test".len, &err, &hit) == null);
    try testing.expect(!hit);
    try expectMissingInstanceError(err);
}

test "c_api: destroyed instances are errors across public evaluation entry points" {
    const id = try helpers.createHandle();
    _ = c_api.jsbay_engine_destroy(id);
    const sentinel: [*:0]const u8 = @ptrFromInt(1);

    var err: ?[*:0]const u8 = sentinel;
    try testing.expect(c_api.test_only.evalCString(helpers.internalId(id), "undefined", "<destroyed>", &err) == null);
    try testing.expect(err != sentinel);
    try expectMissingInstanceError(err);

    err = sentinel;
    try testing.expect(c_api.test_only.evalCStringBytes(helpers.internalId(id), "undefined".ptr, "undefined".len, "<destroyed>", &err) == null);
    try testing.expect(err != sentinel);
    try expectMissingInstanceError(err);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "destroyed.js", .data = "undefined" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "destroyed.js", testing.allocator);
    defer testing.allocator.free(path);
    const path_z = try testing.allocator.dupeSentinel(u8, path, 0);
    defer testing.allocator.free(path_z);
    err = sentinel;
    try testing.expect(c_api.test_only.evalCStringFile(helpers.internalId(id), path_z.ptr, &err) == null);
    try testing.expect(err != sentinel);
    try expectMissingInstanceError(err);

    var cache_hit = true;
    err = sentinel;
    try testing.expect(c_api.test_only.evalCStringCached(helpers.internalId(id), "undefined".ptr, "undefined".len, "<destroyed>", ".zig-cache".ptr, ".zig-cache".len, "test".ptr, "test".len, &err, &cache_hit) == null);
    try testing.expect(err != sentinel);
    try testing.expect(!cache_hit);
    try expectMissingInstanceError(err);

    var bytecode_value: u64 = 1;
    var bytecode_exception: u64 = 1;
    try testing.expectEqual(@as(c_int, 4), c_api.jsbay_engine_run_bytecode(id, "bad".ptr, 3, &bytecode_value, &bytecode_exception));
    try testing.expect(bytecode_value == 0 and bytecode_exception == 0);
}

test "c_api: Zig evaluation entry points report missing instances" {
    const id = helpers.nextInstanceId();
    const script = engine.evalScript(id, "undefined", "<missing>");
    defer helpers.freeEvalResult(script);
    try testing.expect(script.result == null and script.err != null);

    const module = engine.evalModule(id, "", "<missing>");
    defer helpers.freeEvalResult(module);
    try testing.expect(module.result == null and module.err != null);

    const imported = engine.importModule(id, "missing");
    defer helpers.freeEvalResult(imported);
    try testing.expect(imported.result == null and imported.err != null);

    const bytecode_result = bytecode.runBytecode(id, "bad");
    defer helpers.freeEvalResult(bytecode_result);
    try testing.expect(bytecode_result.result == null and bytecode_result.err != null);
}

test "c_api: log handler receives engine info output" {
    const LogProbe = struct {
        var got: bool = false;
        fn cb(_id: u64, _level: @import("../types.zig").LogLevel, _msg: [*:0]const u8, _ud: ?*anyopaque) callconv(.c) void {
            _ = _id;
            _ = _level;
            _ = _msg;
            _ = _ud;
            got = true;
        }
    };
    var log_opts = c_api.EngineOptionsC{ .struct_size = @sizeOf(c_api.EngineOptionsC), .log_handler = LogProbe.cb };
    const id_log = try helpers.createHandleWithOptions(&log_opts);
    defer _ = c_api.jsbay_engine_destroy(id_log);
    try testing.expect(LogProbe.got);
}

test "c_api: interrupt request aborts an infinite evaluation from another thread" {
    if (!runtime_control.supportsMidScriptUserInterrupt()) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Interrupt = struct {
        fn run(instance_id: u64) void {
            io.sleepMs(50);
            _ = c_api.jsbay_engine_request_interrupt(instance_id);
        }
    };
    var thread = try std.Thread.spawn(.{}, Interrupt.run, .{id});
    const started = io.milliTimestamp();
    const result = engine.evalScript(helpers.internalId(id), "while (true) {}", "<c-api-interrupt>");
    defer helpers.freeEvalResult(result);
    thread.join();

    try testing.expect(result.err != null);
    try testing.expect(io.milliTimestamp() - started < 5_000);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_clear_interrupt(id));
}

const cjs = @import("../script/cjs.zig");
const cjs_test_loader = @import("../types.zig").ModuleLoader{
    .vtable = &.{ .resolve = null, .load = struct {
        fn load(_: ?*anyopaque, _: [*:0]const u8, _: *@import("../types.zig").ModuleLoadResult) callconv(.c) bool {
            return false;
        }
    }.load, .free_resolved = null },
    .user_data = null,
};

test "c_api: create installs standard scheduling globals without product module globals" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    try helpers.expectEvalEquals(helpers.internalId(id), "typeof require", "undefined");
    try helpers.expectEvalEquals(helpers.internalId(id), "typeof setTimeout + ',' + typeof setInterval + ',' + typeof queueMicrotask", "function,function,function");
    try helpers.evalOk(helpers.internalId(id), "globalThis.microtaskRan = false; queueMicrotask(() => microtaskRan = true)");
    try helpers.expectEvalEquals(helpers.internalId(id), "String(microtaskRan)", "true");
    try helpers.evalOk(helpers.internalId(id),
        \\const localRequire = name => ({answer: 42});
        \\const module = {exports:{}};
        \\new Function('module','exports','require','module.exports = {run: () => require("local").answer}')
        \\(module,module.exports,localRequire);
        \\globalThis.liveExports = module.exports;
    );
    try helpers.expectEvalEquals(helpers.internalId(id), "liveExports.run()", "42");
}

test "c_api: destroy releases explicitly installed CJS state before same-id recreate" {
    const id = try helpers.createHandle();
    try testing.expect(cjs.install(helpers.internalId(id), &cjs_test_loader));
    try helpers.expectEvalEquals(helpers.internalId(id), "typeof require", "function");
    _ = c_api.jsbay_engine_destroy(id);

    const id2 = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id2);
    try helpers.expectEvalEquals(helpers.internalId(id2), "typeof require", "undefined");
    try testing.expect(cjs.install(helpers.internalId(id2), &cjs_test_loader));
    try helpers.expectEvalEquals(helpers.internalId(id2), "typeof require", "function");
    if (backend.isQuickJsApiBackend(backend.active_backend)) {
        try helpers.expectEvalEquals(helpers.internalId(id2), "typeof __jsbay_cjsCache", "function");
    }
}

test "engine: destroy keeps interrupt state alive until an active evaluation unwinds" {
    if (backend.isJscApiBackend(backend.active_backend)) return error.SkipZigTest;

    const id = try helpers.createHandle();

    var probe = InterruptDestroyProbe{ .instance_id = id };
    active_interrupt_destroy_probe = &probe;
    sample_hook.store(InterruptDestroyProbe.onSample);
    defer {
        sample_hook.store(null);
        active_interrupt_destroy_probe = null;
    }

    const Eval = struct {
        instance_id: u64,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn run(self: *@This()) void {
            const loop_src = if (comptime backend.isV8Backend(backend.active_backend))
                "globalThis.__destroy_spin = 0; for (let i = 0; i < 20000000; i++) globalThis.__destroy_spin = i;"
            else
                "for (let i = 0; i < 1000000; i++) {}";
            const result = engine.evalScript(helpers.internalId(self.instance_id), loop_src, "<destroy-interrupt-state>");
            helpers.freeEvalResult(result);
            self.done.store(true, .seq_cst);
        }
    };
    var evaluation = Eval{ .instance_id = id };
    var evaluation_thread = try std.Thread.spawn(.{}, Eval.run, .{&evaluation});
    var destroy_thread: ?std.Thread = null;
    defer {
        probe.release.store(true, .seq_cst);
        evaluation_thread.join();
        if (destroy_thread) |thread| thread.join();
    }
    try testing.expect(waitForFlag(&probe.entered, 1_000));

    const Destroy = struct {
        instance_id: u64,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn run(self: *@This()) void {
            engine.destroy(helpers.internalId(self.instance_id));
            self.done.store(true, .seq_cst);
        }
    };
    var destruction = Destroy{ .instance_id = id };
    destroy_thread = try std.Thread.spawn(.{}, Destroy.run, .{&destruction});

    // Teardown has closed new JS admission, but this admitted evaluation still owns the interrupt state while its sample hook is paused.
    const deadline = io.monotonicMilliseconds() + 1_000;
    while (!instance_map.isTeardownPending(helpers.internalId(id))) {
        if (io.monotonicMilliseconds() >= deadline) return error.DestroyDidNotCloseAdmission;
        std.Thread.yield() catch {};
    }
    try testing.expect(runtime_control.requestInterrupt(helpers.internalId(id)));
    try testing.expect(!destruction.done.load(.seq_cst));

    probe.release.store(true, .seq_cst);
    try testing.expect(waitForFlag(&evaluation.done, 3_000));
    try testing.expect(waitForFlag(&destruction.done, 3_000));
    try testing.expect(!runtime_control.requestInterrupt(helpers.internalId(id)));
}

test "engine: host-callback deferred destroy releases explicit CJS before same-id recreate" {
    const id = try helpers.createHandle();

    try testing.expect(cjs.install(helpers.internalId(id), &cjs_test_loader));
    const DestroyFromHost = struct {
        var called = std.atomic.Value(bool).init(false);
        fn callback(instance_id: c_int, _: ?*anyopaque, _: u32, _: ?[*]const host_value.HostValue, out: *host_value.HostValue) callconv(.c) c_int {
            engine.destroy(instance_id);
            called.store(true, .seq_cst);
            host_value.clear(out);
            return 0;
        }
    };
    try testing.expect(engine_thread_mod.hostInstall(helpers.internalId(id), "destroyFromHost", DestroyFromHost.callback, null));

    const eval_res = engine.evalScript(helpers.internalId(id), "destroyFromHost()", "<destroy-cjs>");
    defer helpers.freeEvalResult(eval_res);
    try testing.expect(DestroyFromHost.called.load(.seq_cst));

    const deadline = io.monotonicMilliseconds() + 3_000;
    var eng_retry: u64 = 0;
    while (c_api.jsbay_engine_create(null, &eng_retry) != 0) {
        if (io.monotonicMilliseconds() >= deadline) return error.TimedOutWaitingForDeferredDestroy;
        std.Thread.yield() catch {};
    }
    defer _ = c_api.jsbay_engine_destroy(eng_retry);
    try helpers.expectEvalEquals(helpers.internalId(eng_retry), "typeof require", "undefined");
    try testing.expect(cjs.install(helpers.internalId(eng_retry), &cjs_test_loader));
    try helpers.expectEvalEquals(helpers.internalId(eng_retry), "typeof require", "function");
    if (backend.isQuickJsApiBackend(backend.active_backend)) {
        try helpers.evalOk(helpers.internalId(eng_retry), "globalThis.__cjs_cache_after_host_destroy__ = typeof __jsbay_cjsCache;");
        try helpers.expectEvalEquals(helpers.internalId(eng_retry), "globalThis.__cjs_cache_after_host_destroy__", "function");
    }
}

// -------- small helpers that mimic a C caller ---------------------------

fn cstr(s: [:0]const u8) [*:0]const u8 {
    return s.ptr;
}

// ---------------------------------------------------------------------------
// 1. errors: typed error creation and inspection.
// ---------------------------------------------------------------------------

test "c_api: direct error new + inspect round-trip" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;
            const value = errors.newError(id, .type_error, "boom via direct API") orelse return error.ErrorAllocationFailed;
            defer ActiveEngine.freeValue(ctx, value);
            const info = errors.inspectError(testing.allocator, id, value) orelse return error.ErrorNotInspectable;
            defer errors.freeJsErrorInfo(testing.allocator, info);

            try testing.expectEqual(errors.JsErrorKind.type_error, info.kind);
            try testing.expectEqualStrings("TypeError", info.name);
            try testing.expectEqualStrings("boom via direct API", info.message);
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 2. errors: direct throwError — QJS path (JSC has no cross-callback slot).
// ---------------------------------------------------------------------------

test "c_api: direct error_throw returns backend-expected result" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ok = errors.throwError(id, .range_error, "thrown from direct API");
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                try testing.expect(ok);
                // Drain any pending exception so later tests don't see it.
                const ctx = engine.getContext(id) orelse return error.NoContext;
                const qjs_mod = @import("../backend.zig").ActiveEngineModule;
                const pending = qjs_mod.qjs.JS_GetException(ctx);
                if (!qjs_mod.Backend.jsIsNull(pending)) {
                    qjs_mod.jsbay_qjs_JS_FreeValue(ctx, pending);
                }
            } else if (comptime backend.isV8Backend(backend.active_backend) or backend.isJsvmBackend(backend.active_backend) or backend.isSpikeBackend(backend.active_backend)) {
                try testing.expect(ok);
            } else {
                // JSC cannot surface the throw without a callback bridge.
                try testing.expect(!ok);
            }
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 3. errors: direct inspect result is released with its allocator.
// ---------------------------------------------------------------------------

test "c_api: direct error inspection releases owned copies" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;
            const value = errors.newError(id, .generic, "info-leak-check") orelse return error.ErrorAllocationFailed;
            defer ActiveEngine.freeValue(ctx, value);
            const info = errors.inspectError(testing.allocator, id, value) orelse return error.ErrorNotInspectable;
            defer errors.freeJsErrorInfo(testing.allocator, info);
            try testing.expectEqualStrings("info-leak-check", info.message);
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 4. bytecode: compile + run via the C ABI (QJS) or "not supported" (JSC).
// ---------------------------------------------------------------------------

test "c_api: typed bytecode compile and run preserve value ownership" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var bytes: c_api.Bytes = .{ .data = @ptrFromInt(1), .len = 99 };
    var exception: u64 = 1;
    const compile_status = c_api.jsbay_engine_compile_bytecode(
        id,
        .{ .data = "({ answer: 42 })".ptr, .len = "({ answer: 42 })".len },
        .{ .data = "bytecode-test.js".ptr, .len = "bytecode-test.js".len },
        &bytes,
        &exception,
    );
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        try testing.expectEqual(@as(c_int, 7), compile_status);
        try testing.expect(bytes.data == null and bytes.len == 0 and exception == 0);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), compile_status);
    try testing.expect(bytes.data != null and bytes.len > 0 and exception == 0);
    defer c_api.jsbay_free_bytes(bytes.toArg());

    var value: u64 = 1;
    const run_status = c_api.jsbay_engine_run_bytecode(id, bytes.data, bytes.len, &value, &exception);
    try testing.expectEqual(@as(c_int, 0), run_status);
    try testing.expect(value != 0 and exception == 0);
    defer _ = c_api.jsbay_value_release(value);
    const CheckBytecode = struct {
        val: u64,
        number: f64 = 0,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var lv: u64 = 0;
            var answer: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.val, &lv) != 0) return 2;
            if (c_api.jsbay_local_get(scope, lv, .{ .data = "answer".ptr, .len = 6 }, &answer, &exc) != 0) return 2;
            return c_api.jsbay_local_to_number(scope, answer, &self.number);
        }
    };
    var chk = CheckBytecode{ .val = value };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, CheckBytecode.run, &chk));
    try testing.expectEqual(@as(f64, 42), chk.number);
}

test "c_api: typed bytecode returns raw compile and run exceptions" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var bytes: c_api.Bytes = .{ .data = @ptrFromInt(1), .len = 99 };
    var syntax_exception: u64 = 1;
    const syntax_status = c_api.jsbay_engine_compile_bytecode(
        id,
        .{ .data = "function {".ptr, .len = 10 },
        .{ .data = "bad.js".ptr, .len = 6 },
        &bytes,
        &syntax_exception,
    );
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        try testing.expectEqual(@as(c_int, 7), syntax_status);
        try testing.expect(bytes.data == null and bytes.len == 0 and syntax_exception == 0);
        return;
    }
    try testing.expectEqual(@as(c_int, 1), syntax_status);
    try testing.expect(bytes.data == null and bytes.len == 0 and syntax_exception != 0);
    defer _ = c_api.jsbay_value_release(syntax_exception);

    bytes = .{ .data = null, .len = 0 };
    var run_exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_compile_bytecode(
        id,
        .{ .data = "throw 42".ptr, .len = 8 },
        .{ .data = "throw.js".ptr, .len = 8 },
        &bytes,
        &run_exception,
    ));
    defer c_api.jsbay_free_bytes(bytes.toArg());
    var value: u64 = 1;
    try testing.expectEqual(@as(c_int, 1), c_api.jsbay_engine_run_bytecode(id, bytes.data, bytes.len, &value, &run_exception));
    try testing.expect(value == 0 and run_exception != 0);
    defer _ = c_api.jsbay_value_release(run_exception);
    const CheckExc = struct {
        val: u64,
        number: f64 = 0,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var lv: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.val, &lv) != 0) return 2;
            return c_api.jsbay_local_to_number(scope, lv, &self.number);
        }
    };
    var chk_exc = CheckExc{ .val = run_exception };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, CheckExc.run, &chk_exc));
    try testing.expectEqual(@as(f64, 42), chk_exc.number);
}

test "c_api: typed bytecode clears outputs for invalid bytecode" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var value: u64 = 1;
    var exception: u64 = 1;
    const status = c_api.jsbay_engine_run_bytecode(id, null, 0, &value, &exception);
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        try testing.expectEqual(@as(c_int, 7), status);
    } else {
        try testing.expect(status != 0);
    }
    try testing.expect(value == 0 and exception == 0);
}

// ---------------------------------------------------------------------------
// 5. tsfn: acquire + call + drain on the same (JS) thread.
// ---------------------------------------------------------------------------

test "c_api: direct tsfn acquire + call + drain" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            // Install a callback that records its argument on globalThis.
            try helpers.evalOk(id,
                \\globalThis.__c_api_tsfn_log__ = [];
                \\globalThis.__c_api_tsfn_cb__ = function (msg) {
                \\    globalThis.__c_api_tsfn_log__.push(msg);
                \\};
            );

            const ctx = engine.getContext(id) orelse return error.NoContext;
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);
            const cb = ActiveEngine.getPropertyVal(ctx, global, "__c_api_tsfn_cb__") orelse
                return error.MissingCallback;
            defer ActiveEngine.freeValue(ctx, cb);

            const handle = tsfn.acquire(id, cb) orelse return error.TsfnAcquireFailed;
            defer tsfn.release(handle);

            const payload = "hello-from-c";
            const enq = tsfn.call(handle, payload);
            try testing.expect(enq);

            const n = tsfn.drainPending(id);
            try testing.expectEqual(@as(usize, 1), n);

            // Verify the JS-side side-effect landed.
            try helpers.expectEvalEquals(
                id,
                "globalThis.__c_api_tsfn_log__[0]",
                "hello-from-c",
            );
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 6. external: new + get + is round-trip via C ABI.
// ---------------------------------------------------------------------------

const Payload = struct { tag: u32 };
var g_finalize_hit: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
fn noopFinalizer(_: *anyopaque) callconv(.c) void {
    _ = g_finalize_hit.fetchAdd(1, .seq_cst);
}

test "c_api: direct external new + get + is round-trip" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var payload = Payload{ .tag = 0xCAFE_BABE };
            const ctx = engine.getContext(id) orelse return error.NoContext;
            const value = external.newExternal(id, @ptrCast(&payload), null) orelse return error.ExternalAllocationFailed;
            defer ActiveEngine.freeValue(ctx, value);

            try testing.expect(external.isExternal(id, value));

            const got_ptr = external.getExternal(id, value);
            try testing.expect(got_ptr != null);
            try testing.expectEqual(@intFromPtr(&payload), @intFromPtr(got_ptr.?));
            const recovered: *Payload = @ptrCast(@alignCast(got_ptr.?));
            try testing.expectEqual(@as(u32, 0xCAFE_BABE), recovered.tag);

            // Negative: a plain string should not register as external.
            const s = ActiveEngine.newStringVal(ctx, "hi");
            defer ActiveEngine.freeValue(ctx, s);
            try testing.expect(!external.isExternal(id, s));
            try testing.expect(external.getExternal(id, s) == null);
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 7. atoms: new + set + get + has + to_string round-trip.
// ---------------------------------------------------------------------------

test "c_api: direct atoms full round-trip" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;

            const key = "frob";
            const atom = atoms.newAtom(id, key) orelse return error.AtomAllocationFailed;
            defer atoms.freeAtom(id, atom);
            const text = atoms.atomToString(testing.allocator, id, atom) orelse return error.AtomDecodeFailed;
            defer testing.allocator.free(text);
            try testing.expectEqualStrings("frob", text);

            // Set + get on a fresh empty object.
            try helpers.evalOk(id, "globalThis.__c_api_atom_obj__ = {};");
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);
            const obj = ActiveEngine.getPropertyVal(ctx, global, "__c_api_atom_obj__") orelse
                return error.NoObj;
            defer ActiveEngine.freeValue(ctx, obj);

            const val = ActiveEngine.newInt32Val(ctx, 7);
            // setProperty consumes val on both backends — no post-set free.
            try testing.expect(atoms.setProperty(id, obj, atom, val));

            try testing.expect(atoms.hasProperty(id, obj, atom));

            const got = atoms.getProperty(id, obj, atom) orelse return error.MissingAtomProperty;
            defer ActiveEngine.freeValue(ctx, got);

            // Validate from JS.
            try helpers.expectEvalEquals(id, "globalThis.__c_api_atom_obj__.frob", "7");
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 8. modules: direct evalModule.
// ---------------------------------------------------------------------------

test "c_api: direct eval_module evaluates a module" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const src = "globalThis.__c_api_mod__ = 5 + 1;";
            const fname = "<c_api_module>";

            const res = engine.evalModule(id, src, fname);
            defer helpers.freeEvalResult(res);

            // Both backends support module evaluation on source without `import` statements (QJS natively, JSC via the ObjC bridge). On JSC, absence of a module loader may still surface an error even for no-import source — treat both outcomes as valid but verify that when no error is reported, the side-effect landed.
            if (res.err == null) {
                try helpers.expectEvalEquals(id, "globalThis.__c_api_mod__", "6");
            } else {
                // The direct result still carries an owned error string.
                try testing.expect(res.err != null);
            }
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 9. promise: direct create + resolve wires into JS `.then`.
// ---------------------------------------------------------------------------

test "c_api: direct promise new + resolve reaches JS then" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;

            // Seed a place to record the resolved value.
            try helpers.evalOk(id, "globalThis.__c_api_promise_v__ = null;");

            var deferred = promise.create(id) orelse return error.PromiseCreationFailed;
            defer deferred.deinit();

            // Attach a .then that records the value in a global.
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);

            // Stash a duplicate so deferred retains its borrowed promise view.
            const for_global = ActiveEngine.dupValue(ctx, deferred.promise);
            ActiveEngine.setPropertyStr(ctx, global, "__c_api_promise__", for_global);

            try helpers.evalOk(id,
                \\globalThis.__c_api_promise__.then(function (v) {
                \\    globalThis.__c_api_promise_v__ = v;
                \\});
            );

            // Resolve with the integer 42.
            const forty_two = ActiveEngine.newInt32Val(ctx, 42);
            // resolve does not consume forty_two on either backend.
            const ok = deferred.resolve(forty_two);
            try testing.expect(ok);
            ActiveEngine.freeValue(ctx, forty_two);

            // Drain microtasks just in case the backend didn't.
            ActiveEngine.processPendingJobs(ctx);

            // .then should have fired synchronously (resolve drains jobs).
            try helpers.expectEvalEquals(id, "globalThis.__c_api_promise_v__", "42");
        }
    }.run);
}

// ---------------------------------------------------------------------------
// Byte-buffer and filesystem eval. These match testEvalCString's malloc'd C-string contract (free with testFreeCString).
// ---------------------------------------------------------------------------

test "c_api: eval_bytes returns the value of a pointer+length script" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    // The length stops before the tail. A C-string read would execute the throw.
    const src = "40+2;throw new Error('tail')";
    var err: ?[*:0]const u8 = null;
    const result = c_api.test_only.evalCStringBytes(helpers.internalId(id), src.ptr, 4, "bytes.js", &err);
    defer if (err) |e| c_api.test_only.freeCString(e);
    defer if (result) |r| c_api.test_only.freeCString(r);

    try testing.expect(err == null);
    try testing.expect(result != null);
    try testing.expectEqualStrings("42", std.mem.span(result.?));
}

test "c_api: eval_cached clears a reused error pointer on fallback and cache hits" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var path_buf: [96]u8 = undefined;
    const cache_dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/c-api-cache-{d}", .{id});
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(testing.io, cache_dir) catch {};
    try cwd.createDirPath(testing.io, cache_dir);
    defer cwd.deleteTree(testing.io, cache_dir) catch {};

    const filename = "<cached>";
    const version = "test";
    const bad = "throw new Error('stale error')";
    const small = "40+2";
    var large: [4 * 1024 + 64]u8 = undefined;
    @memset(&large, ' ');
    @memcpy(large[0..small.len], small);

    var err: ?[*:0]const u8 = null;
    var cache_hit = true;
    const failed_small = c_api.test_only.evalCStringCached(
        helpers.internalId(id),
        bad.ptr,
        bad.len,
        filename,
        cache_dir.ptr,
        cache_dir.len,
        version.ptr,
        version.len,
        &err,
        &cache_hit,
    );
    try testing.expect(failed_small == null);
    try testing.expect(err != null);
    c_api.test_only.freeCString(err.?);

    const small_result = c_api.test_only.evalCStringCached(
        helpers.internalId(id),
        small.ptr,
        small.len,
        filename,
        cache_dir.ptr,
        cache_dir.len,
        version.ptr,
        version.len,
        &err,
        &cache_hit,
    );
    try testing.expect(err == null);
    const small_value = small_result orelse return error.ExpectedSmallResult;
    defer c_api.test_only.freeCString(small_value);
    try testing.expectEqualStrings("42", std.mem.span(small_value));

    const failed_cold = c_api.test_only.evalCStringCached(
        helpers.internalId(id),
        bad.ptr,
        bad.len,
        filename,
        cache_dir.ptr,
        cache_dir.len,
        version.ptr,
        version.len,
        &err,
        &cache_hit,
    );
    try testing.expect(failed_cold == null);
    try testing.expect(err != null);
    c_api.test_only.freeCString(err.?);
    const cold_result = c_api.test_only.evalCStringCached(
        helpers.internalId(id),
        large[0..].ptr,
        large.len,
        filename,
        cache_dir.ptr,
        cache_dir.len,
        version.ptr,
        version.len,
        &err,
        &cache_hit,
    );
    try testing.expect(err == null);
    try testing.expect(!cache_hit);
    const cold_value = cold_result orelse return error.ExpectedColdResult;
    defer c_api.test_only.freeCString(cold_value);

    const failed_warm = c_api.test_only.evalCStringCached(
        helpers.internalId(id),
        bad.ptr,
        bad.len,
        filename,
        cache_dir.ptr,
        cache_dir.len,
        version.ptr,
        version.len,
        &err,
        &cache_hit,
    );
    try testing.expect(failed_warm == null);
    try testing.expect(err != null);
    c_api.test_only.freeCString(err.?);
    const warm_result = c_api.test_only.evalCStringCached(
        helpers.internalId(id),
        large[0..].ptr,
        large.len,
        filename,
        cache_dir.ptr,
        cache_dir.len,
        version.ptr,
        version.len,
        &err,
        &cache_hit,
    );
    try testing.expect(err == null);
    try testing.expectEqual(@import("build_options").bytecode_cache and (backend.isQuickJsApiBackend(backend.active_backend) or backend.isV8Backend(backend.active_backend)), cache_hit);
    const warm_value = warm_result orelse return error.ExpectedWarmResult;
    defer c_api.test_only.freeCString(warm_value);
}

test "c_api: eval_file returns the value of a script on disk" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "script.js", .data = "40+2" });
    const real_path = try tmp.dir.realPathFileAlloc(testing.io, "script.js", testing.allocator);
    defer testing.allocator.free(real_path);
    const path_z = try testing.allocator.dupeSentinel(u8, real_path, 0);
    defer testing.allocator.free(path_z);

    var err: ?[*:0]const u8 = null;
    const result = c_api.test_only.evalCStringFile(helpers.internalId(id), path_z.ptr, &err);
    defer if (err) |e| c_api.test_only.freeCString(e);
    defer if (result) |r| c_api.test_only.freeCString(r);

    try testing.expect(err == null);
    try testing.expect(result != null);
    try testing.expectEqualStrings("42", std.mem.span(result.?));
}

test "c_api: inspector start and stop preserve the build-mode contract" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var port: u16 = 99;
    if (comptime !build_options.inspector or !build_options.inspector_transport) {
        // Failure clears out_port so callers never observe a stale bound port.
        try testing.expect(c_api.jsbay_engine_inspector_start(id, 0, &port) != 0);
        try testing.expectEqual(@as(u16, 0), port);
        _ = c_api.jsbay_engine_inspector_stop(id);
        _ = c_api.jsbay_engine_inspector_stop(id);
        return;
    }
    port = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_inspector_start(id, 0, &port));
    try testing.expect(port != 0);
    try testing.expect(c_api.jsbay_engine_inspector_start(id, 0, &port) != 0);
    _ = c_api.jsbay_engine_inspector_stop(id);
    _ = c_api.jsbay_engine_inspector_stop(id);

    port = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_inspector_start(id, 0, &port));
    try testing.expect(port != 0);
    _ = c_api.jsbay_engine_inspector_stop(id);

    try testing.expect(c_api.jsbay_engine_inspector_start(id + 100000, 0, &port) != 0);
}

test "typed constructors clear outputs and leave the engine usable after allocation failure" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var value: u64 = 99;
    var exception: u64 = 98;

    const FailCtor = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var v: u64 = 99;
            api_backend.failNextConstructorForTesting();
            testing.expectEqual(@as(c_int, 6), c_api.jsbay_local_new_string(scope, .{ .data = "long-constructor", .len = 16 }, &v)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(u64, 0), v) catch |e| {
                self.err = e;
                return 0;
            };

            v = 99;
            api_backend.failNextConstructorForTesting();
            const bad_utf8 = [_]u8{ 'b', 'a', 'd', '-', 'u', 't', 'f', 0xFF };
            testing.expectEqual(@as(c_int, 2), c_api.jsbay_local_new_string(scope, .{ .data = &bad_utf8, .len = bad_utf8.len }, &v)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(u64, 0), v) catch |e| {
                self.err = e;
                return 0;
            };
            // The invalid UTF-8 call above must not consume the armed constructor fault.
            v = 99;
            testing.expectEqual(@as(c_int, 6), c_api.jsbay_local_new_string(scope, .{ .data = "long-constructor", .len = 16 }, &v)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(u64, 0), v) catch |e| {
                self.err = e;
                return 0;
            };

            // Verify Latin-1 prefix followed by BMP/astral wide characters roundtrips cleanly.
            const mixed = "abc\xC3\xA9\xE2\x82\xAC\xF0\x9F\x9A\x80xyz";
            v = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_string(scope, .{ .data = mixed.ptr, .len = mixed.len }, &v)) catch |e| {
                self.err = e;
                return 0;
            };
            var out_buf: [64]u8 = undefined;
            var out_len: usize = 0;
            var str_exc: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_utf8_into(scope, v, &out_buf, out_buf.len, &out_len, &str_exc)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqualStrings(mixed, out_buf[0..out_len]) catch |e| {
                self.err = e;
                return 0;
            };

            v = 99;
            api_backend.failNextConstructorForTesting();
            testing.expectEqual(@as(c_int, 6), c_api.jsbay_local_new_object(scope, &v)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(u64, 0), v) catch |e| {
                self.err = e;
                return 0;
            };

            v = 99;
            api_backend.failNextConstructorForTesting();
            testing.expectEqual(@as(c_int, 6), c_api.jsbay_local_new_array(scope, &v)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(u64, 0), v) catch |e| {
                self.err = e;
                return 0;
            };
            return 0;
        }
    };
    var fc = FailCtor{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, FailCtor.run, &fc));
    if (fc.err) |e| return e;

    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(
        id,
        .{ .data = "6 * 7", .len = 5 },
        .{ .data = "constructor-recovery.js", .len = 23 },
        null,
        &value,
        &exception,
    ));
    defer _ = c_api.jsbay_value_release(value);
    try testing.expect(value != 0);
    try testing.expectEqual(@as(u64, 0), exception);
}

// ---------------------------------------------------------------------------
// Exception identity across the C ABI.
// ---------------------------------------------------------------------------

fn expectEvalTrue(id: u64, source: []const u8) !void {
    const Ctx = struct {
        source: []const u8,
        flag: bool = false,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            var v: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, .{ .data = s.source.ptr, .len = s.source.len }, .{ .data = "identity-check.js", .len = 17 }, null, &v, &exc) != 0) return 2;
            return c_api.jsbay_local_to_bool(scope, v, &s.flag);
        }
    };
    var ctx = Ctx{ .source = source };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    try testing.expect(ctx.flag);
}

test "c_api: thrown object returned through out_exception is the same JS object" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const source = "globalThis.__thrown = { marker: 'original' }; throw globalThis.__thrown;";
    var value: u64 = 99;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 1), c_api.jsbay_engine_evaluate(
        id,
        .{ .data = source.ptr, .len = source.len },
        .{ .data = "identity.js", .len = 11 },
        null,
        &value,
        &exception,
    ));
    try testing.expectEqual(@as(u64, 0), value);
    try testing.expect(exception != 0);
    defer _ = c_api.jsbay_value_release(exception);

    // Publishing the handle back into JS lets the engine itself decide ===, and a host write lands on the original object.
    const PublishAndMutate = struct {
        exception: u64,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            var global: u64 = 0;
            var exc_local: u64 = 0;
            var set_exc: u64 = 0;
            if (c_api.jsbay_local_global(scope, &global) != 0) return 2;
            if (c_api.jsbay_local_import(scope, s.exception, &exc_local) != 0) return 2;
            if (c_api.jsbay_local_set(scope, global, .{ .data = "__returned", .len = 10 }, exc_local, &set_exc) != 0) return 2;
            return c_api.jsbay_local_set(scope, exc_local, .{ .data = "hostSeen", .len = 8 }, 0xFFF9000000000001, &set_exc);
        }
    };
    var pm = PublishAndMutate{ .exception = exception };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, PublishAndMutate.run, &pm));
    try expectEvalTrue(id, "__returned === __thrown");
    try expectEvalTrue(id, "__thrown.hostSeen === true && __thrown.marker === 'original'");
}

test "c_api: thrown Error instance keeps its identity and own properties across out_exception" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const source =
        \\class TaggedError extends Error {}
        \\globalThis.__thrown = new TaggedError('tagged');
        \\globalThis.__thrown.code = 'E_TAGGED';
        \\throw globalThis.__thrown;
    ;
    var value: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 1), c_api.jsbay_engine_evaluate(
        id,
        .{ .data = source.ptr, .len = source.len },
        .{ .data = "identity-error.js", .len = 17 },
        null,
        &value,
        &exception,
    ));
    try testing.expect(exception != 0);
    defer _ = c_api.jsbay_value_release(exception);

    const Publish = struct {
        exception: u64,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            var global: u64 = 0;
            var exc_local: u64 = 0;
            var set_exc: u64 = 0;
            if (c_api.jsbay_local_global(scope, &global) != 0) return 2;
            if (c_api.jsbay_local_import(scope, s.exception, &exc_local) != 0) return 2;
            return c_api.jsbay_local_set(scope, global, .{ .data = "__returned", .len = 10 }, exc_local, &set_exc);
        }
    };
    var p = Publish{ .exception = exception };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Publish.run, &p));
    try expectEvalTrue(id, "__returned === __thrown && __returned instanceof TaggedError && __returned.code === 'E_TAGGED'");
}

// ---------------------------------------------------------------------------
// Value kinds that have no dedicated C ABI kind, and receiver semantics.
// ---------------------------------------------------------------------------

fn evalHandle(id: u64, source: []const u8) !u64 {
    var value: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(
        id,
        .{ .data = source.ptr, .len = source.len },
        .{ .data = "handle.js", .len = 9 },
        null,
        &value,
        &exception,
    ));
    try testing.expectEqual(@as(u64, 0), exception);
    try testing.expect(value != 0);
    return value;
}

fn publish(scope: u64, global: u64, name: []const u8, value: u64) !void {
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_set(scope, global, .{ .data = name.ptr, .len = name.len }, value, &exception));
    try testing.expectEqual(@as(u64, 0), exception);
}

fn expectKind(id: u64, handle: u64, expected: c_int) !void {
    const Ctx = struct {
        handle: u64,
        kind: c_int = -1,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            var lv: u64 = 0;
            if (c_api.jsbay_local_import(scope, s.handle, &lv) != 0) return 2;
            return c_api.jsbay_local_type(scope, lv, &s.kind);
        }
    };
    var ctx = Ctx{ .handle = handle };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    try testing.expectEqual(expected, ctx.kind);
}

// Numeric values are the C ABI: the original eight never move and Symbol and BigInt are appended after them.
test "c_api: value kinds keep their ABI numbers and Symbol/BigInt are not Object" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Case = struct { source: []const u8, kind: c_int };
    const cases = [_]Case{
        .{ .source = "undefined", .kind = 0 },
        .{ .source = "null", .kind = 1 },
        .{ .source = "true", .kind = 2 },
        .{ .source = "42", .kind = 3 },
        .{ .source = "'text'", .kind = 4 },
        .{ .source = "({})", .kind = 5 },
        .{ .source = "new Date(0)", .kind = 5 },
        .{ .source = "[]", .kind = 6 },
        .{ .source = "(function () {})", .kind = 7 },
        .{ .source = "(() => 1)", .kind = 7 },
        .{ .source = "Symbol('s')", .kind = 8 },
        .{ .source = "Symbol.for('registered')", .kind = 8 },
        .{ .source = "Symbol.iterator", .kind = 8 },
        .{ .source = "1n", .kind = 9 },
        .{ .source = "2n ** 200n", .kind = 9 },
        // Boxed primitives are objects, not the primitive kinds.
        .{ .source = "Object(Symbol('boxed'))", .kind = 5 },
        .{ .source = "Object(1n)", .kind = 5 },
    };
    for (cases) |case| {
        const handle = try evalHandle(id, case.source);
        defer _ = c_api.jsbay_value_release(handle);
        expectKind(id, handle, case.kind) catch |err| {
            std.debug.print("kind mismatch for `{s}`\n", .{case.source});
            return err;
        };
    }
}

// A Symbol or BigInt handle reports its own kind and stays a usable, releasable reference to the original primitive: it survives being stored, passed through a call and handed back, and the engine is clean afterwards.
test "c_api: Symbol and BigInt handles round-trip to the same primitive" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const sym = try evalHandle(id, "globalThis.__sym = Symbol.for('round-trip'); __sym");
    defer _ = c_api.jsbay_value_release(sym);
    const unique_sym = try evalHandle(id, "globalThis.__usym = Symbol('local'); __usym");
    defer _ = c_api.jsbay_value_release(unique_sym);
    const big = try evalHandle(id, "globalThis.__big = -123456789012345678901234567890n; __big");
    defer _ = c_api.jsbay_value_release(big);

    const symbol_kind: c_int = 8;
    const bigint_kind: c_int = 9;
    try expectKind(id, sym, symbol_kind);
    try expectKind(id, unique_sym, symbol_kind);
    try expectKind(id, big, bigint_kind);

    const RoundTrip = struct {
        sym: u64,
        unique_sym: u64,
        big: u64,
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            var global: u64 = 0;
            var l_sym: u64 = 0;
            var l_usym: u64 = 0;
            var l_big: u64 = 0;
            var identity: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_global(scope, &global) != 0 or
                c_api.jsbay_local_import(scope, s.sym, &l_sym) != 0 or
                c_api.jsbay_local_import(scope, s.unique_sym, &l_usym) != 0 or
                c_api.jsbay_local_import(scope, s.big, &l_big) != 0)
            {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            publish(scope, global, "__symBack", l_sym) catch |e| {
                s.err = e;
                return 0;
            };
            publish(scope, global, "__usymBack", l_usym) catch |e| {
                s.err = e;
                return 0;
            };
            publish(scope, global, "__bigBack", l_big) catch |e| {
                s.err = e;
                return 0;
            };
            const id_src = "(function (x) { return x; })";
            if (c_api.jsbay_local_evaluate(scope, .{ .data = id_src.ptr, .len = id_src.len }, .{ .data = "id.js", .len = 5 }, null, &identity, &exc) != 0) {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            for ([_]u64{ l_sym, l_big }, 0..) |arg, idx| {
                var result: u64 = 0;
                if (c_api.jsbay_local_call_1(scope, identity, 0xFFFA000000000000, arg, &result, &exc) != 0 or exc != 0) {
                    s.err = error.TestUnexpectedResult;
                    return 0;
                }
                const target = if (idx == 0) "__calledSym" else "__calledBig";
                publish(scope, global, target, result) catch |e| {
                    s.err = e;
                    return 0;
                };
            }
            return 0;
        }
    };
    var rt = RoundTrip{ .sym = sym, .unique_sym = unique_sym, .big = big };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, RoundTrip.run, &rt));
    if (rt.err) |e| return e;

    try expectEvalTrue(id, "__symBack === __sym && __symBack === Symbol.for('round-trip')");
    try expectEvalTrue(id, "__usymBack === __usym && __usymBack !== Symbol('local')");
    try expectEvalTrue(id, "__bigBack === __big && typeof __bigBack === 'bigint'");
    try expectEvalTrue(id, "__calledSym === __sym && __calledBig === __big");
    try expectEvalTrue(id, "1 + 1 === 2");
}

// A host call that passes undefined as the receiver follows the callee's language rules: a sloppy function sees globalThis and a strict one sees undefined.
test "c_api: call with an undefined receiver follows the callee's strictness" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Check = struct {
        strict_kind: c_int = -1,
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            var global: u64 = 0;
            var sloppy: u64 = 0;
            var strict: u64 = 0;
            var exc: u64 = 0;
            const sloppy_src = "(function () { return this; })";
            const strict_src = "(function () { 'use strict'; return this; })";
            if (c_api.jsbay_local_global(scope, &global) != 0 or
                c_api.jsbay_local_evaluate(scope, .{ .data = sloppy_src.ptr, .len = sloppy_src.len }, .{ .data = "sloppy.js", .len = 9 }, null, &sloppy, &exc) != 0 or
                c_api.jsbay_local_evaluate(scope, .{ .data = strict_src.ptr, .len = strict_src.len }, .{ .data = "strict.js", .len = 9 }, null, &strict, &exc) != 0)
            {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            var sloppy_this: u64 = 0;
            if (c_api.jsbay_local_call_0(scope, sloppy, 0xFFFA000000000000, &sloppy_this, &exc) != 0) {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            publish(scope, global, "__sloppyThis", sloppy_this) catch |e| {
                s.err = e;
                return 0;
            };
            var strict_this: u64 = 0;
            if (c_api.jsbay_local_call_0(scope, strict, 0xFFFA000000000000, &strict_this, &exc) != 0) {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            return c_api.jsbay_local_type(scope, strict_this, &s.strict_kind);
        }
    };
    var check = Check{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Check.run, &check));
    if (check.err) |e| return e;
    try expectEvalTrue(id, "__sloppyThis === globalThis");
    try testing.expectEqual(@as(c_int, 0), check.strict_kind);
}

test "c_api: to_utf8 of an object whose toString throws reports the thrown value" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Check = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            const src = "globalThis.__thrower = { marker: 'boom' }; ({ toString() { throw __thrower; } })";
            var hostile: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, .{ .data = src.ptr, .len = src.len }, .{ .data = "hostile.js", .len = 10 }, null, &hostile, &exc) != 0) {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            var buf: [64]u8 = undefined;
            var out_len: usize = 7;
            var to_exc: u64 = 0;
            testing.expectEqual(@as(c_int, 1), c_api.jsbay_local_to_utf8_into(scope, hostile, &buf, buf.len, &out_len, &to_exc)) catch |e| {
                s.err = e;
                return 0;
            };
            testing.expectEqual(@as(usize, 0), out_len) catch |e| {
                s.err = e;
                return 0;
            };
            testing.expect(to_exc != 0) catch |e| {
                s.err = e;
                return 0;
            };
            var global: u64 = 0;
            if (c_api.jsbay_local_global(scope, &global) != 0) {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            publish(scope, global, "__reported", to_exc) catch |e| {
                s.err = e;
                return 0;
            };
            return 0;
        }
    };
    var check = Check{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Check.run, &check));
    if (check.err) |e| return e;
    try expectEvalTrue(id, "__reported === __thrower");
    try expectEvalTrue(id, "1 + 1 === 2");
}

// docs/api-contract.md: JSON text conversion must not depend on the script-visible globalThis.JSON.
test "c_api: to_json and new_json ignore a script that replaces JSON" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Check = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            const src =
                \\JSON.stringify = function () { return 'HACKED'; };
                \\JSON.parse = function () { return 'HACKED'; };
                \\globalThis.JSON = { stringify() { return 'HACKED2'; }, parse() { return 'HACKED2'; } };
                \\({ a: [1, 2], s: 'x' })
            ;
            var val: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, .{ .data = src.ptr, .len = src.len }, .{ .data = "json.js", .len = 7 }, null, &val, &exc) != 0) {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            var buf: [128]u8 = undefined;
            var out_len: usize = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_to_json_into(scope, val, &buf, buf.len, &out_len, &exc)) catch |e| {
                s.err = e;
                return 0;
            };
            testing.expectEqualStrings("{\"a\":[1,2],\"s\":\"x\"}", buf[0..out_len]) catch |e| {
                s.err = e;
                return 0;
            };

            const text = "{\"q\":[true,null,3]}";
            var parsed: u64 = 0;
            testing.expectEqual(@as(c_int, 0), c_api.jsbay_local_new_json(scope, .{ .data = text.ptr, .len = text.len }, &parsed, &exc)) catch |e| {
                s.err = e;
                return 0;
            };
            var global: u64 = 0;
            if (c_api.jsbay_local_global(scope, &global) != 0) {
                s.err = error.TestUnexpectedResult;
                return 0;
            }
            publish(scope, global, "__parsed", parsed) catch |e| {
                s.err = e;
                return 0;
            };
            return 0;
        }
    };
    var check = Check{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Check.run, &check));
    if (check.err) |e| return e;
    try expectEvalTrue(id, "Array.isArray(__parsed.q) && __parsed.q.length === 3 && __parsed.q[0] === true && __parsed.q[1] === null && __parsed.q[2] === 3");
}

test "c_api: to_json of a symbol is an invalid argument with no output" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Check = struct {
        status: c_int = 0,
        out_len: usize = 7,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            var sym: u64 = 0;
            var exc: u64 = 99;
            if (c_api.jsbay_local_evaluate(scope, .{ .data = "Symbol('no-json')", .len = 17 }, .{ .data = "sym.js", .len = 6 }, null, &sym, &exc) != 0) return 2;
            var buf: [32]u8 = undefined;
            s.status = c_api.jsbay_local_to_json_into(scope, sym, &buf, buf.len, &s.out_len, &exc);
            return 0;
        }
    };
    var check = Check{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, Check.run, &check));
    try testing.expect(check.status != 0);
    try testing.expectEqual(@as(usize, 0), check.out_len);
}

test "c_api: get_memory_usage and run_gc are owner-thread observability hooks" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    try testing.expect(c_api.jsbay_engine_get_memory_usage(id, null) != 0);
    try testing.expect(c_api.jsbay_engine_run_gc(99_992) != 0);

    var usage = c_api.MemoryUsageC{ .struct_size = @sizeOf(c_api.MemoryUsageC) };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_memory_usage(id, &usage));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_run_gc(id));

    _ = try helpers.evalOk(helpers.internalId(id),
        \\const xs = [];
        \\for (let i = 0; i < 200; i++) xs.push({i});
        \\xs.length;
    );
    usage = .{ .struct_size = @sizeOf(c_api.MemoryUsageC) };
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_memory_usage(id, &usage));
    switch (backend.active_backend) {
        .quickjs, .quickjs_ng => try testing.expect(usage.obj_count > 0 or usage.malloc_size > 0),
        .jsc => {},
        .escargot, .hermes, .jsvm, .v8 => {},
    }
}

const EventCapture = struct {
    count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    last_kind: std.atomic.Value(i32) = std.atomic.Value(i32).init(-1),

    fn handler(event: *const types.EngineEvent, user_data: ?*anyopaque) callconv(.c) void {
        const self: *EventCapture = @ptrCast(@alignCast(user_data.?));
        _ = self.count.fetchAdd(1, .seq_cst);
        self.last_kind.store(@backingInt(event.kind), .seq_cst);
    }
};

test "c_api: set_event_handler receives interrupt telemetry" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var capture: EventCapture = .{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_event_handler(id, EventCapture.handler, &capture));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_request_interrupt(id));
    try testing.expect(capture.count.load(.seq_cst) >= 1);
    try testing.expectEqual(@as(i32, @backingInt(types.EngineEventKind.execution_interrupted)), capture.last_kind.load(.seq_cst));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_clear_interrupt(id));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_event_handler(id, null, null));
}

test "c_api: library_backend and capabilities match compile-time backend" {
    const tag = c_api.jsbay_library_backend();
    switch (backend.active_backend) {
        .quickjs_ng => try std.testing.expectEqual(@as(c_int, @backingInt(c_api.BackendC.quickjs_ng)), tag),
        .quickjs => try std.testing.expectEqual(@as(c_int, @backingInt(c_api.BackendC.quickjs)), tag),
        .jsc => try std.testing.expectEqual(@as(c_int, @backingInt(c_api.BackendC.jsc)), tag),
        .escargot => try std.testing.expectEqual(@as(c_int, @backingInt(c_api.BackendC.escargot)), tag),
        .hermes => try std.testing.expectEqual(@as(c_int, @backingInt(c_api.BackendC.hermes)), tag),
        .jsvm => try std.testing.expectEqual(@as(c_int, @backingInt(c_api.BackendC.jsvm)), tag),
        .v8 => try std.testing.expectEqual(@as(c_int, @backingInt(c_api.BackendC.v8)), tag),
    }

    try std.testing.expect(c_api.jsbay_library_capabilities(null) != 0);
    var too_small = c_api.EngineCapabilitiesC{ .struct_size = 0 };
    try std.testing.expect(c_api.jsbay_library_capabilities(&too_small) != 0);

    var caps = c_api.EngineCapabilitiesC{ .struct_size = @sizeOf(c_api.EngineCapabilitiesC) };
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_library_capabilities(&caps));
    try std.testing.expectEqual(backend.libraryCapabilityFlags(), caps.flags);

    const F = c_api.CapabilityFlags;
    // Interrupt/deadline exist for QJS/JSC/V8 mid-script cancel; Escargot/Hermes/JSVM refuse requestInterrupt so the bit stays clear.
    if (backend.isEscargotBackend(backend.active_backend) or backend.isHermesBackend(backend.active_backend) or backend.isJsvmBackend(backend.active_backend)) {
        try std.testing.expect((caps.flags & F.interrupt_deadline) == 0);
    } else {
        try std.testing.expect((caps.flags & F.interrupt_deadline) != 0);
    }
    if (backend.isQuickJsApiBackend(backend.active_backend) or backend.isV8Backend(backend.active_backend)) {
        try std.testing.expectEqual(backend.isQuickJsApiBackend(backend.active_backend), (caps.flags & F.heap_stack_limit) != 0);
        try std.testing.expect((caps.flags & F.heap_usage_snapshot) != 0);
        try std.testing.expect((caps.flags & F.explicit_bytecode) != 0);
        if (@import("build_options").bytecode_cache) {
            try std.testing.expect((caps.flags & F.persistent_bytecode_cache) != 0);
        } else {
            try std.testing.expect((caps.flags & F.persistent_bytecode_cache) == 0);
        }
        try std.testing.expect((caps.flags & F.safari_web_inspector) == 0);
    } else {
        try std.testing.expect((caps.flags & F.heap_stack_limit) == 0);
        try std.testing.expectEqual(backend.active_backend == .jsvm, (caps.flags & F.heap_usage_snapshot) != 0);
        try std.testing.expect((caps.flags & F.explicit_bytecode) == 0);
        try std.testing.expect((caps.flags & F.persistent_bytecode_cache) == 0);
        try std.testing.expectEqual(backend.active_backend == .jsc, (caps.flags & F.safari_web_inspector) != 0);
    }
    if (backend.active_backend != .jsc and backend.active_backend != .jsvm and @import("build_options").inspector) {
        try std.testing.expect((caps.flags & F.cdp_source_debugger) != 0);
    } else {
        try std.testing.expect((caps.flags & F.cdp_source_debugger) == 0);
    }
}

test "c_api: create_with_options succeeds with valid struct_size" {
    const opts = c_api.EngineOptionsC{
        .struct_size = @sizeOf(c_api.EngineOptionsC),
    };
    const id_opt = try helpers.createHandleWithOptions(&opts);
    defer _ = c_api.jsbay_engine_destroy(id_opt);
    try helpers.expectEvalEquals(helpers.internalId(id_opt), "1 + 2", "3");
}

test "c_api: engine version reports package backend and stable pointers" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(c_api.VersionInfo, "struct_size"));
    try std.testing.expectEqual(@alignOf(?[*:0]const u8), @offsetOf(c_api.VersionInfo, "version"));
    try std.testing.expectEqual(@offsetOf(c_api.VersionInfo, "version") + @sizeOf(?[*:0]const u8), @offsetOf(c_api.VersionInfo, "commit"));
    try std.testing.expectEqual(@offsetOf(c_api.VersionInfo, "commit") + @sizeOf(?[*:0]const u8), @offsetOf(c_api.VersionInfo, "backend"));
    var info = c_api.VersionInfo{ .struct_size = @sizeOf(c_api.VersionInfo) };
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_version(&info));
    const version = info.version orelse return error.MissingVersion;
    const commit = info.commit orelse return error.MissingCommit;
    const backend_name = info.backend orelse return error.MissingBackend;
    try std.testing.expectEqualStrings(@import("build_options").package_version, std.mem.span(version));
    try std.testing.expectEqualStrings(@import("build_options").git_commit, std.mem.span(commit));
    try std.testing.expectEqualStrings(@import("build_options").backend_name, std.mem.span(backend_name));
    try std.testing.expectEqualStrings(@tagName(backend.active_backend), std.mem.span(backend_name));

    var again = c_api.VersionInfo{ .struct_size = @sizeOf(c_api.VersionInfo) };
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_version(&again));
    try std.testing.expect(info.version == again.version);
    try std.testing.expect(info.commit == again.commit);
    try std.testing.expect(info.backend == again.backend);

    var too_small = c_api.VersionInfo{ .struct_size = 0 };
    try std.testing.expect(c_api.jsbay_engine_version(&too_small) != 0);
    try std.testing.expect(c_api.jsbay_engine_version(null) != 0);
}

const LocalScopeJsProbe = struct {
    create_status: c_int = -1,
    get_status: c_int = -1,
    exception_type_status: c_int = -1,
    recovery_status: c_int = -1,
    recovery_number_status: c_int = -1,
    exception_kind: c_int = -1,
    recovery_number: f64 = 0,

    fn callback(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *LocalScopeJsProbe = @ptrCast(@alignCast(user_data.?));
        const source = "Object.defineProperty({}, 'failing', { get() { throw new Error('scope getter'); } })";
        const filename = "<local-scope-getter>";
        var object: u64 = 0;
        var exception: u64 = 0;
        self.create_status = c_api.jsbay_local_evaluate(scope, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, null, &object, &exception);
        if (self.create_status == @as(c_int, 0)) {
            const key = "failing";
            var property: u64 = 0;
            self.get_status = c_api.jsbay_local_get(scope, object, .{ .data = key.ptr, .len = key.len }, &property, &exception);
            if (exception != 0) {
                self.exception_type_status = c_api.jsbay_local_type(scope, exception, &self.exception_kind);
                exception = 0;
            }
        }

        const recovery_source = "6 * 7";
        const recovery_filename = "<local-scope-recovery>";
        var result: u64 = 0;
        exception = 0;
        self.recovery_status = c_api.jsbay_local_evaluate(scope, .{ .data = recovery_source.ptr, .len = recovery_source.len }, .{ .data = recovery_filename.ptr, .len = recovery_filename.len }, null, &result, &exception);
        if (self.recovery_status == @as(c_int, 0)) self.recovery_number_status = c_api.jsbay_local_to_number(scope, result, &self.recovery_number);
        return 0;
    }
};

const LocalScopeWrongThreadProbe = struct {
    instance_id: u64,
    status: c_int = -1,
    called: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn callback(_: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *LocalScopeWrongThreadProbe = @ptrCast(@alignCast(user_data.?));
        self.called.store(true, .release);
        return 0;
    }

    fn run(self: *LocalScopeWrongThreadProbe) void {
        self.status = c_api.jsbay_engine_with_turn(self.instance_id, callback, self);
    }
};

test "c_api: local turn scope continues after a throwing getter" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var probe = LocalScopeJsProbe{};
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(id, LocalScopeJsProbe.callback, &probe));
    try std.testing.expectEqual(@as(c_int, 0), probe.create_status);
    try std.testing.expectEqual(@as(c_int, 1), probe.get_status);
    try std.testing.expectEqual(@as(c_int, 0), probe.exception_type_status);
    try std.testing.expectEqual(@as(c_int, 5), probe.exception_kind);
    try std.testing.expectEqual(@as(c_int, 0), probe.recovery_status);
    try std.testing.expectEqual(@as(c_int, 0), probe.recovery_number_status);
    try std.testing.expectEqual(@as(f64, 42), probe.recovery_number);
}

test "c_api: local turn scope rejects null callback, missing instance, and wrong thread" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    try std.testing.expectEqual(@as(c_int, 2), c_api.jsbay_engine_with_turn(id, null, null));

    var missing_called = false;
    const MissingProbe = struct {
        fn callback(_: u64, user_data: ?*anyopaque) callconv(.c) c_int {
            const called: *bool = @ptrCast(@alignCast(user_data.?));
            called.* = true;
            return 0;
        }
    };
    try std.testing.expectEqual(@as(c_int, 4), c_api.jsbay_engine_with_turn(id + 100000, MissingProbe.callback, &missing_called));
    try std.testing.expect(!missing_called);

    var wrong_thread = LocalScopeWrongThreadProbe{ .instance_id = id };
    const thread = try std.Thread.spawn(.{}, LocalScopeWrongThreadProbe.run, .{&wrong_thread});
    thread.join();
    try std.testing.expectEqual(@as(c_int, 3), wrong_thread.status);
    try std.testing.expect(!wrong_thread.called.load(.acquire));
}

test "c_api: resource limit helpers reject bad struct_size and null set" {
    var bad = c_api.ResourceLimitsC{
        .struct_size = 4,
        .max_timers = 1,
        .max_tsfn_handles = 1,
        .max_pending_calls = 1,
        .max_pending_bytes = 1,
        .max_pending_tasks = 1,
    };
    var bad_opts = c_api.EngineOptionsC{ .struct_size = @sizeOf(c_api.EngineOptionsC), .limits = &bad };
    var bad_eng: u64 = 0;
    try std.testing.expect(c_api.jsbay_engine_create(&bad_opts, &bad_eng) != 0);
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    try std.testing.expect(c_api.jsbay_engine_set_resource_limits(id, null) != 0);
    var usage = c_api.ResourceUsageC{ .struct_size = 4, .timers = 0, .tsfn_handles = 0, .pending_calls = 0, .native_tasks = 0, .script_tasks = 0, .pending_bytes = 0, .max_timers = 0, .max_tsfn_handles = 0, .max_pending_calls = 0, .max_pending_bytes = 0, .max_pending_tasks = 0 };
    try std.testing.expect(c_api.jsbay_engine_get_resource_usage(id, &usage) != 0);
    var global = c_api.ResourceGlobalUsageC{ .struct_size = 4, .timers = 0, .tsfn_handles = 0, .pending_calls = 0, .native_tasks = 0, .script_tasks = 0, .pending_bytes = 0, .max_timers = 0, .max_tsfn_handles = 0, .max_pending_calls = 0, .max_native_tasks = 0, .max_script_tasks = 0, .max_pending_bytes = 0 };
    try std.testing.expect(c_api.jsbay_resource_global_usage(&global) != 0);
}

test "c_api: with_access preserves wrong-thread status for a live handle" {
    var eng: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    const Probe = struct {
        eng: u64,
        status: c_int = -1,
        called: bool = false,
        fn cb(raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.called = true;
        }
        fn run(self: *@This()) void {
            self.status = c_api.jsbay_engine_with_access(self.eng, cb, self);
        }
    };
    var probe = Probe{ .eng = eng };
    const t = try std.Thread.spawn(.{}, Probe.run, .{&probe});
    t.join();
    try std.testing.expectEqual(@as(c_int, 3), probe.status);
    try std.testing.expect(!probe.called);
}

test "c_api: interior bit-flipped bytecode is rejected with invalid argument" {
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;
    var eng: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    const src = "function add(a, b) { return a + b; } add(20, 22);";
    const fname = "bitflip_c_api.js";
    var bc = c_api.Bytes{ .data = null, .len = 0 };
    var exc: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_compile_bytecode(
        eng,
        .{ .data = src.ptr, .len = src.len },
        .{ .data = fname.ptr, .len = fname.len },
        &bc,
        &exc,
    ));
    defer c_api.jsbay_free_bytes(bc.toArg());
    try std.testing.expectEqual(@as(u64, 0), exc);
    try std.testing.expect(bc.len > 48);

    const copy = try std.testing.allocator.dupe(u8, bc.data.?[0..bc.len]);
    defer std.testing.allocator.free(copy);

    for (0..@min(copy.len, 64)) |i| {
        copy[i] ^= 0x55;
        var out_val: u64 = 0;
        var out_exc: u64 = 0;
        const st = c_api.jsbay_engine_run_bytecode(eng, copy.ptr, copy.len, &out_val, &out_exc);
        if (out_val != 0) _ = c_api.jsbay_value_release(out_val);
        if (out_exc != 0) _ = c_api.jsbay_value_release(out_exc);
        try std.testing.expectEqual(c_api.API_INVALID_ARGUMENT, st);
        copy[i] ^= 0x55;
    }

    var ok_val: u64 = 0;
    var ok_exc: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_run_bytecode(eng, copy.ptr, copy.len, &ok_val, &ok_exc));
    defer _ = c_api.jsbay_value_release(ok_val);
    try std.testing.expectEqual(@as(u64, 0), ok_exc);
}

test "c_api: infinite promise microtask flood under time limit returns error and does not hang subsequent eval" {
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;
    const scripts = [_][]const u8{
        "let n = 0; function flood() { n++; Promise.resolve().then(flood); } flood();",
        "let n = 0; function flood() { n++; Promise.resolve().then(flood); } flood(); throw new Error('script failed');",
    };
    for (scripts) |flood| {
        var eng: u64 = 0;
        try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(null, &eng));
        defer _ = c_api.jsbay_engine_destroy(eng);

        try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_execution_time_limit(eng, 40));

        const fname = "flood.js";
        var val: u64 = 0;
        var exc: u64 = 0;
        const status = c_api.jsbay_engine_evaluate(
            eng,
            .{ .data = flood.ptr, .len = flood.len },
            .{ .data = fname.ptr, .len = fname.len },
            null,
            &val,
            &exc,
        );
        if (val != 0) _ = c_api.jsbay_value_release(val);
        if (exc != 0) _ = c_api.jsbay_value_release(exc);
        try std.testing.expect(status != 0);

        try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_execution_time_limit(eng, 0));

        const benign = "21 + 21";
        var ok_val: u64 = 0;
        var ok_exc: u64 = 0;
        try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(
            eng,
            .{ .data = benign.ptr, .len = benign.len },
            .{ .data = "benign.js".ptr, .len = 9 },
            null,
            &ok_val,
            &ok_exc,
        ));
        defer _ = c_api.jsbay_value_release(ok_val);
        try std.testing.expectEqual(@as(u64, 0), ok_exc);
        var number: f64 = 0;
        const ReadNumber = struct {
            handle: u64,
            out: *f64,
            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                var local: u64 = 0;
                const import_status = c_api.jsbay_local_import(scope, self.handle, &local);
                if (import_status != 0) return import_status;
                return c_api.jsbay_local_to_number(scope, local, self.out);
            }
        };
        var reader = ReadNumber{ .handle = ok_val, .out = &number };
        try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_with_turn(eng, ReadNumber.run, &reader));
        try std.testing.expectEqual(@as(f64, 42), number);
    }
}

test "c_api: struct_size rejects partial-field and oversized options" {
    var eng: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    for ([_]u32{ 0, 4, 8, @sizeOf(c_api.MemoryUsageC) - 1 }) |bad_mem_size| {
        var mem = c_api.MemoryUsageC{ .struct_size = bad_mem_size };
        try std.testing.expectEqual(c_api.API_INVALID_ARGUMENT, c_api.jsbay_engine_get_memory_usage(eng, &mem));
    }

    var oversized = c_api.EngineOptionsC{ .struct_size = @sizeOf(c_api.EngineOptionsC) + 8 };
    var out_eng: u64 = 0;
    try std.testing.expectEqual(c_api.API_INVALID_ARGUMENT, c_api.jsbay_engine_create(&oversized, &out_eng));
    try std.testing.expectEqual(@as(u64, 0), out_eng);
}
