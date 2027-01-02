//! Regression tests covering V8 weak lifetimes, budget termination reset, code cache validation, dynamic import TLA, null property traps, and native handle export.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const engine = @import("../engine.zig");
const external = @import("../value/external.zig");
const weakcb = @import("../value/weakcb.zig");
const types = @import("../types.zig");
const host_value = @import("../abi/host_value.zig");
const engine_thread = @import("../runtime/owner_admission.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const promise_mod = @import("../runtime/promise.zig");
const typed_eval = @import("../script/typed_eval.zig");
const cache = @import("../script/cache.zig");
const helpers = @import("test_helpers.zig");
const native_handle = @import("../root.zig").native_handle;
const ActiveEngine = backend.ActiveEngine;

const IdentityDropProbe = struct {
    dropped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn finalize(raw: ?*anyopaque) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return));
        self.dropped.store(true, .seq_cst);
    }
};

fn assignWeakIdentityBuffer(ctx: ActiveEngine.Context, slice: []u8, probe: *IdentityDropProbe) !u64 {
    const ab = ActiveEngine.newArrayBufferNoCopyVal(ctx, slice, IdentityDropProbe.finalize, probe);
    if (ab == null) return error.OutOfMemory;
    defer ActiveEngine.freeValue(ctx, ab);
    return backend.EngineModule(.v8).c_api.v8_object_identity(ctx, ab);
}

test "v8 regression: promise resolver create-and-drop survives repeated GC" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const lease = engine_thread.beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try testing.expect(lease.allowed);

    for (0..64) |_| {
        var d = promise_mod.create(id) orelse return error.OutOfMemory;
        d.deinit();
        engine.runGc(id);
    }
}

test "v8 regression: unpinned object identity weak entry releases ArrayBuffer on GC" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const lease = engine_thread.beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try testing.expect(lease.allowed);
    const ctx = engine.getContext(id) orelse return error.MissingContext;

    var buf: [64]u8 = undefined;
    @memset(&buf, 0xAB);
    var probe = IdentityDropProbe{};
    const obj_id = try assignWeakIdentityBuffer(ctx, &buf, &probe);
    try testing.expect(obj_id != 0);

    for (0..6) |_| {
        if (probe.dropped.load(.acquire)) break;
        engine.runGc(id);
    }
    try testing.expect(probe.dropped.load(.acquire));
}

test "v8 regression: expired execution budget does not poison subsequent evaluations" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    try testing.expect(runtime_control.setExecutionBudget(id, 30));
    const timed_out = engine.evalScript(id, "while (true) {}", "<budget-loop>");
    try testing.expect(timed_out.err != null);
    helpers.freeEvalResult(timed_out);

    // Keep the execution budget enabled so the next call verifies outer-budget termination cleared without disarming the budget.
    const follow_up = engine.evalScript(id, "1 + 1", "<follow-up>");
    defer helpers.freeEvalResult(follow_up);
    try testing.expect(follow_up.err == null);
    try testing.expectEqualStrings("2", follow_up.result orelse return error.ExpectedResult);
}

test "v8 regression: clearInterrupt does not disarm an active execution time limit" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ClearHookProbe = struct {
        instance_id: i32,
        entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        clear_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        aborted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        clear_ok: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn hostWaitClear(_: i32, raw: ?*anyopaque, _: u32, _: ?[*]const host_value.HostValue, out: *host_value.HostValue) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return 1));
            self.entered.store(true, .seq_cst);
            while (!self.clear_done.load(.seq_cst) and !self.aborted.load(.seq_cst)) std.Thread.yield() catch {};
            host_value.clear(out);
            return 0;
        }

        fn workerRun(self: *@This()) void {
            while (!self.entered.load(.seq_cst) and !self.aborted.load(.seq_cst)) std.Thread.yield() catch {};
            if (self.aborted.load(.seq_cst)) return;
            self.clear_ok.store(runtime_control.clearInterrupt(self.instance_id), .seq_cst);
            self.clear_done.store(true, .seq_cst);
        }
    };

    var probe = ClearHookProbe{ .instance_id = id };
    try testing.expect(engine_thread.hostInstall(id, "__v8WaitClear", ClearHookProbe.hostWaitClear, &probe));
    const thr = try std.Thread.spawn(.{}, ClearHookProbe.workerRun, .{&probe});
    var joined = false;
    defer if (!joined) {
        probe.aborted.store(true, .seq_cst);
        thr.join();
    };
    try testing.expect(runtime_control.setExecutionTimeLimit(id, 60));
    const timed_out = engine.evalScript(id, "__v8WaitClear(); while (true) {}", "<deadline-after-clear>");
    probe.aborted.store(true, .seq_cst);
    thr.join();
    joined = true;
    defer helpers.freeEvalResult(timed_out);
    try testing.expect(probe.entered.load(.seq_cst));
    try testing.expect(probe.clear_ok.load(.seq_cst));
    try testing.expect(timed_out.err != null);
    try testing.expect(std.mem.indexOf(u8, timed_out.err.?, "terminated") != null);
}

test "v8 regression: deferred finalizer drains for instance id zero" {
    try testing.expect(engine.create(0, .{}));
    defer engine.destroy(0);

    const ctx = engine.getContext(0) orelse return error.MissingContext;
    const Probe = struct {
        ran: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn onFinalize(raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return));
            self.ran.store(true, .seq_cst);
        }
    };
    var probe = Probe{};
    {
        const obj = ActiveEngine.newObject(ctx);
        defer ActiveEngine.freeValue(ctx, obj);
        try testing.expect(weakcb.attachDeferredFinalizer(0, obj, &probe, Probe.onFinalize));
    }
    for (0..8) |_| {
        if (probe.ran.load(.seq_cst)) break;
        engine.runGc(0);
        ActiveEngine.processPendingJobs(ctx);
    }
    try testing.expect(probe.ran.load(.seq_cst));
}

test "v8 regression: unaligned external pointer round-trips without corrupting alignment tags" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const unaligned: *anyopaque = @ptrFromInt(3);
    const ext = external.newExternal(id, unaligned, null) orelse return error.NewExternalFailed;
    defer ActiveEngine.freeValue(ctx, ext);
    const got = external.getExternal(id, ext) orelse return error.GetReturnedNull;
    try testing.expectEqual(@intFromPtr(unaligned), @intFromPtr(got));
}

test "v8 regression: corrupted cached payload rejects cache cleanly without double side effects" {
    if (!@import("build_options").bytecode_cache) return error.SkipZigTest;

    const source = "globalThis.__v8SideEffect = (globalThis.__v8SideEffect || 0) + 1; globalThis.__v8SideEffect";
    const filename = "side-effect.js";

    const producer_id = helpers.nextInstanceId();
    try testing.expect(engine.create(producer_id, .{}));
    const producer_lease = engine_thread.beginEval(producer_id);
    const producer_ctx = engine.getContext(producer_id) orelse {
        engine.finishEvalEntry(producer_id, producer_lease);
        engine.destroy(producer_id);
        return error.MissingContext;
    };
    const v8_bc = @import("../backend/v8/bytecode.zig");
    const compiled = v8_bc.v8CompileBytecode(producer_ctx, source, filename);
    engine.finishEvalEntry(producer_id, producer_lease);
    const real_bytes = compiled.bytes orelse {
        engine.destroy(producer_id);
        return error.CompileFailed;
    };
    const corrupt = try testing.allocator.dupe(u8, real_bytes);
    std.c.free(real_bytes.ptr);
    defer testing.allocator.free(corrupt);
    engine.destroy(producer_id);

    // Keep the valid JBV8 header and CachedDataVersionTag, corrupting V8's serialized magic/checksum header so a cold Isolate rejects CachedData before running source.
    const payload_off = 20 + filename.len + source.len;
    try testing.expect(corrupt.len > payload_off + 12);
    corrupt[payload_off + 0] ^= 0xFF;
    corrupt[payload_off + 4] ^= 0xFF;

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const lease = engine_thread.beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try testing.expect(lease.allowed);
    const ctx = engine.getContext(id) orelse return error.MissingContext;

    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDirPath(testing.io, "v8cache");
    const directory = try temp.dir.realPathFileAlloc(testing.io, "v8cache", testing.allocator);
    defer testing.allocator.free(directory);

    const src_hash = cache.sha256Hex(source);
    defer std.heap.c_allocator.free(src_hash);
    const name_hash = cache.sha256Hex(filename);
    defer std.heap.c_allocator.free(name_hash);
    const path = cache.cachePath(std.heap.c_allocator, directory, "v1", src_hash, name_hash) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.free(path);
    cache.writeBytes(path, corrupt);

    const first = typed_eval.evaluate(ctx, source, filename, directory, "v1");
    try testing.expect(!first.out_of_memory and first.exception == null and !first.cache_hit);
    const v1 = first.value orelse return error.ExpectedValue;
    defer ActiveEngine.freeValue(ctx, v1);
    try testing.expectEqual(@as(f64, 1), ActiveEngine.toFloat64(ctx, v1).?);

    const second = typed_eval.evaluate(ctx, source, filename, directory, "v1");
    try testing.expect(!second.out_of_memory and second.exception == null and second.cache_hit);
    const v2 = second.value orelse return error.ExpectedValue;
    defer ActiveEngine.freeValue(ctx, v2);
    try testing.expectEqual(@as(f64, 2), ActiveEngine.toFloat64(ctx, v2).?);
}

const DynTlaLoader = struct {
    fn resolve(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) ?[*:0]u8 {
        return null;
    }
    fn load(_: ?*anyopaque, canonical_id: [*:0]const u8, out: *types.ModuleLoadResult) callconv(.c) bool {
        const spec = std.mem.span(canonical_id);
        const mod_ok = "export const value = await new Promise((resolve) => Promise.resolve().then(() => resolve(99)));";
        const mod_fail = "await Promise.reject(new Error('tla-fail'));";
        if (std.mem.eql(u8, spec, "tla-ok")) {
            out.* = .{ .source = mod_ok.ptr, .source_len = mod_ok.len };
            return true;
        }
        if (std.mem.eql(u8, spec, "tla-fail")) {
            out.* = .{ .source = mod_fail.ptr, .source_len = mod_fail.len };
            return true;
        }
        return false;
    }
    const vtable: types.ModuleLoaderVTable = .{
        .resolve = resolve,
        .load = load,
    };
};

test "v8 regression: dynamic import waits for top-level await settlement" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const lease = engine_thread.beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try testing.expect(lease.allowed);

    const loader: types.ModuleLoader = .{ .user_data = null, .vtable = &DynTlaLoader.vtable };
    backend.EngineModule(.v8).installModuleLoader(ctx, &loader);
    defer backend.EngineModule(.v8).uninstallModuleLoader(ctx);

    const r1 = engine.evalScript(
        id,
        "import('tla-ok').then(m => { globalThis.__tlaVal = m.value; });" ++
            "import('tla-fail').catch(e => { globalThis.__tlaErr = String(e && e.message || e); });",
        "<dyn-tla>",
    );
    try testing.expect(r1.err == null);
    helpers.freeEvalResult(r1);
    ActiveEngine.processPendingJobs(ctx);

    const check_ok = engine.evalScript(id, "globalThis.__tlaVal", "<tla-ok-check>");
    defer helpers.freeEvalResult(check_ok);
    try testing.expect(check_ok.err == null);
    try testing.expectEqualStrings("99", check_ok.result orelse return error.ExpectedTlaValue);

    const check_err = engine.evalScript(id, "globalThis.__tlaErr", "<tla-err-check>");
    defer helpers.freeEvalResult(check_err);
    try testing.expect(check_err.err == null);
    try testing.expect(std.mem.indexOf(u8, check_err.result orelse "", "tla-fail") != null);
}

test "v8 regression: property get and set on null or undefined return JS TypeError instead of OOM" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const lease = engine_thread.beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try testing.expect(lease.allowed);
    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const v8_c = backend.EngineModule(.v8).c_api;

    inline for (.{ ActiveEngine.nullValue(), ActiveEngine.undefinedValue() }) |target| {
        const g = v8_c.v8_get_property_result(ctx, target, "foo");
        try testing.expect(g.value == null);
        try testing.expect(g.exception != null);
        if (g.exception) |exc| ActiveEngine.freeValue(ctx, exc);

        const val = ActiveEngine.newInt32Val(ctx, 1);
        defer ActiveEngine.freeValue(ctx, val);
        const s = v8_c.v8_set_property_result(ctx, target, "foo", val);
        try testing.expect(s.value == null);
        try testing.expect(s.exception != null);
        if (s.exception) |exc| ActiveEngine.freeValue(ctx, exc);
    }
}

const NativeHandleTestProbe = struct {
    magic: u32 = 0x12345678,
    finalized: bool = false,

    fn finalize(raw: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return));
        self.finalized = true;
    }

    fn callMe(ctx: native_handle.Context, _: native_handle.Value, _: []const native_handle.Value) native_handle.Value {
        return ActiveEngine.newInt32Val(ctx, 77);
    }

    fn ping(ctx: native_handle.Context, _: native_handle.Value, _: []const native_handle.Value) native_handle.Value {
        return ActiveEngine.newInt32Val(ctx, 88);
    }
};

test "v8 regression: root.native_handle export creates handle and invokes method" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = testing.allocator }));
    defer engine.destroy(id);

    const lease = engine_thread.beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try testing.expect(lease.allowed);
    const ctx = engine.getContext(id) orelse return error.MissingContext;

    var probe = NativeHandleTestProbe{};
    {
        const handle = native_handle.createWithMethods(ctx, .{
            .ptr = &probe,
            .call_fn = NativeHandleTestProbe.callMe,
            .finalize_fn = NativeHandleTestProbe.finalize,
        }, &.{.{ .name = "ping", .method = NativeHandleTestProbe.ping }});
        try testing.expect(handle != null);
        defer ActiveEngine.freeValue(ctx, handle);
        try testing.expect(native_handle.getOpaque(ctx, handle) != null);

        const global = ActiveEngine.getGlobalObject(ctx);
        defer ActiveEngine.freeValue(ctx, global);
        try testing.expect(ActiveEngine.setProperty(ctx, global, "__nh", handle));
        const res = engine.evalScript(id, "__nh() + __nh.ping()", "<nh>");
        defer helpers.freeEvalResult(res);
        try testing.expect(res.err == null);
        try testing.expectEqualStrings("165", res.result orelse return error.ExpectedSum);
        _ = ActiveEngine.evalDiscardingResult(ctx, "delete globalThis.__nh;", "<nh-cleanup>");
    }
    for (0..6) |_| {
        if (probe.finalized) break;
        engine.runGc(id);
    }
    try testing.expect(probe.finalized);
}

test "v8 regression: Rooted re-roots live values after unroot to zero and rejects collected objects" {
    const reference = @import("../value/reference.zig");
    const v8_c = @import("../backend/v8/c_api.zig");
    const Probe = struct {
        fn onCollect(ptr: ?*anyopaque) callconv(.c) void {
            const flag: *bool = @ptrCast(@alignCast(ptr.?));
            flag.* = true;
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;

    try helpers.evalOk(id, "globalThis.__rr = { marker: 7 };");
    var collected = false;
    var rooted: reference.Rooted = undefined;
    {
        const global = ActiveEngine.getGlobalObject(ctx);
        defer ActiveEngine.freeValue(ctx, global);
        const obj = ActiveEngine.getPropertyVal(ctx, global, "__rr") orelse return error.MissingProp;
        defer ActiveEngine.freeValue(ctx, obj);
        try testing.expect(v8_c.v8_weak_attach_finalizer(ctx, obj, &collected, Probe.onCollect));
        rooted = reference.Rooted.init(id, obj);
        rooted.root();
        rooted.unroot();
    }
    defer rooted.deinit();

    try testing.expect(rooted.isEmpty());
    try testing.expect(!collected);

    // Re-rooting after count drops to zero must recover the still-live object from its weak identity.
    rooted.root();
    try testing.expect(!rooted.isEmpty());

    try helpers.evalOk(id, "delete globalThis.__rr;");
    for (0..6) |_| engine.runGc(id);
    try testing.expect(!collected);

    rooted.unroot();
    try testing.expect(rooted.isEmpty());
    for (0..6) |_| {
        if (collected) break;
        engine.runGc(id);
    }
    try testing.expect(collected);

    // Once collected, re-rooting must stay empty rather than resurrecting a stale wrapper.
    rooted.root();
    try testing.expect(rooted.isEmpty());
}

test "v8 regression: invalid NativeResult.data_view bounds fail cleanly without aborting" {
    const value_mod = @import("../value/root.zig");
    const Handlers = struct {
        var backing: [4]u8 = .{ 1, 2, 3, 4 };
        fn badOffset(_: i32, _: value_mod.NativeArgs) value_mod.NativeResult {
            return .{ .data_view = .{
                .buffer = .{ .bytes = &backing, .free_after_copy = false },
                .byte_offset = 5,
                .byte_length = 1,
            } };
        }
        fn badLength(_: i32, _: value_mod.NativeArgs) value_mod.NativeResult {
            return .{ .data_view = .{
                .buffer = .{ .bytes = &backing, .free_after_copy = false },
                .byte_offset = 2,
                .byte_length = 4,
            } };
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    value_mod.registerFunction(id, null, "badDvOff", &Handlers.badOffset);
    value_mod.registerFunction(id, null, "badDvLen", &Handlers.badLength);

    try helpers.expectEvalEquals(
        id,
        "(() => { try { badDvOff(); return 'ok'; } catch (e) { return e.name; } })()",
        "RangeError",
    );
    try helpers.expectEvalEquals(
        id,
        "(() => { try { badDvLen(); return 'ok'; } catch (e) { return e.name; } })()",
        "RangeError",
    );
}

test "v8 regression: caught dynamic import throw does not trigger unhandled rejection" {
    const LoaderCtx = struct {
        source: []const u8,
        fn resolve(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) ?[*:0]u8 {
            return null;
        }
        fn load(ud: ?*anyopaque, canonical: [*:0]const u8, out: *types.ModuleLoadResult) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            if (!std.mem.eql(u8, std.mem.span(canonical), "bad")) return false;
            out.* = .{ .source = self.source.ptr, .source_len = self.source.len };
            return true;
        }
    };
    const vtable: types.ModuleLoaderVTable = .{
        .resolve = LoaderCtx.resolve,
        .load = LoaderCtx.load,
    };
    const Tracker = struct {
        unhandled: u32 = 0,
        fn onReject(_: i32, handled: bool, _: [*]const u8, _: usize, userdata: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (!handled) self.unhandled += 1;
        }
    };

    var lctx = LoaderCtx{ .source = "throw new Error('dyn-boom');" };
    const loader = types.ModuleLoader{ .vtable = &vtable, .user_data = &lctx };
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .module_loader = &loader }));
    defer engine.destroy(id);

    var tracker = Tracker{};
    try testing.expect(promise_mod.setRejectionTracker(id, &Tracker.onReject, &tracker));
    defer _ = promise_mod.setRejectionTracker(id, null, null);

    try helpers.evalOk(
        id,
        "globalThis.__dynRes = 'pending'; import('bad').then(() => { globalThis.__dynRes = 'ok'; }, (e) => { globalThis.__dynRes = 'caught:' + e.message; });",
    );
    const ctx = engine.getContext(id) orelse return error.MissingContext;
    ActiveEngine.processPendingJobs(ctx);
    engine.runEventLoopOnce(id);
    ActiveEngine.processPendingJobs(ctx);

    try helpers.expectEvalEquals(id, "globalThis.__dynRes", "caught:dyn-boom");
    try testing.expectEqual(@as(u32, 0), tracker.unhandled);
}

test "v8 regression: callFunction with more than eight arguments forwards all arguments" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const f_val = blk: {
        const er = ActiveEngine.evalValue(ctx, "(function(...xs) { return xs.length + ':' + xs[0] + ':' + xs[9]; })", "fn.js");
        if (er.err_text) |t| std.heap.c_allocator.free(t);
        if (er.exception != null) ActiveEngine.freeValue(ctx, er.exception);
        break :blk er.value;
    };
    defer ActiveEngine.freeValue(ctx, f_val);
    try testing.expect(f_val != null);

    var args: [10]ActiveEngine.Value = undefined;
    for (&args, 0..) |*slot, i| slot.* = ActiveEngine.newInt32Val(ctx, @intCast(i + 1));
    defer for (args) |a| ActiveEngine.freeValue(ctx, a);

    const ret = ActiveEngine.callFunction(ctx, f_val, ActiveEngine.newUndefinedVal(ctx), &args) orelse return error.CallFailed;
    defer ActiveEngine.freeValue(ctx, ret);
    const s = ActiveEngine.valueToString(ctx, ret) orelse return error.ToUtf8Failed;
    defer std.heap.c_allocator.free(s);
    try testing.expectEqualStrings("10:1:10", s);
}

test "v8 regression: host object indexed property traps forward canonical indices and keys" {
    const host_object = @import("../value/host_object.zig");
    const State = struct {
        slot0: f64 = 17,
        foo: f64 = 5,
        const keys = [_][]const u8{ "foo", "0" };

        fn get(_: i32, ud: ?*anyopaque, name: []const u8, out: *host_value.HostValue) ?[*:0]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            if (std.mem.eql(u8, name, "0")) {
                out.* = .{ .tag = host_value.tag_number, .reserved = 0, .number = self.slot0, .ptr = null, .len = 0 };
            } else if (std.mem.eql(u8, name, "foo")) {
                out.* = .{ .tag = host_value.tag_number, .reserved = 0, .number = self.foo, .ptr = null, .len = 0 };
            } else {
                host_value.clear(out);
            }
            return null;
        }

        fn set(_: i32, ud: ?*anyopaque, name: []const u8, val: host_value.HostValue) ?[*:0]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            if (val.tag != host_value.tag_number) return "expected number";
            if (std.mem.eql(u8, name, "0")) {
                self.slot0 = val.number;
            } else if (std.mem.eql(u8, name, "foo")) {
                self.foo = val.number;
            } else {
                return "unknown key";
            }
            return null;
        }

        fn names(_: i32, _: ?*anyopaque, out_names: *[]const []const u8) void {
            out_names.* = &keys;
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    var state = State{};
    const ho = host_object.create(id, &state, .{
        .get = &State.get,
        .set = &State.set,
        .get_property_names = &State.names,
    }) orelse return error.CreateHostObjectFailed;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    ActiveEngine.setPropertyStr(ctx, global, "ho", ho);

    try helpers.expectEvalEquals(
        id,
        "(() => { const a = ho[0]; const b = ho['0']; const has0 = (0 in ho) && ('0' in ho); ho[0] = 42; const keys = Object.keys(ho).join(','); return `${a}:${b}:${has0}:${ho['0']}:${ho.foo}:${keys}`; })()",
        "17:17:true:42:5:0,foo",
    );
    try testing.expectEqual(@as(f64, 42), state.slot0);
}

test "v8 regression: host object enumeration ignores Array.prototype setters" {
    const host_object = @import("../value/host_object.zig");
    const State = struct {
        const keys = [_][]const u8{ "foo", "0" };
        fn get(_: i32, _: ?*anyopaque, name: []const u8, out: *host_value.HostValue) ?[*:0]const u8 {
            out.* = .{ .tag = host_value.tag_number, .reserved = 0, .number = if (std.mem.eql(u8, name, "0")) 1 else 2, .ptr = null, .len = 0 };
            return null;
        }
        fn names(_: i32, _: ?*anyopaque, out_names: *[]const []const u8) void {
            out_names.* = &keys;
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    var state = State{};
    const ho = host_object.create(id, &state, .{
        .get = &State.get,
        .get_property_names = &State.names,
    }) orelse return error.CreateHostObjectFailed;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    ActiveEngine.setPropertyStr(ctx, global, "ho", ho);

    try helpers.expectEvalEquals(
        id,
        "(() => { Object.defineProperty(Array.prototype, 0, { configurable: true, set() { throw new Error('setter-fired'); } }); try { return Object.keys(ho).join(',') + '|' + Reflect.ownKeys(ho).join(','); } finally { delete Array.prototype[0]; } })()",
        "0,foo|0,foo",
    );
}

test "v8 regression: NativeArgs.mapToJson ignores Array.prototype setters" {
    const value_mod = @import("../value/root.zig");
    const Handler = struct {
        fn stringifyMap(_: i32, args: value_mod.NativeArgs) value_mod.NativeResult {
            const json = args.mapToJson(0) orelse return .{ .err = std.heap.c_allocator.dupe(u8, "mapToJson failed") catch "" };
            return .{ .string = json };
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    value_mod.registerFunction(id, null, "mapToJsonHost", &Handler.stringifyMap);
    try helpers.expectEvalEquals(
        id,
        "(() => { Object.defineProperty(Array.prototype, 0, { configurable: true, set() { throw new Error('setter-fired'); } }); try { return mapToJsonHost(new Map([['a', 1], ['b', 2]])); } finally { delete Array.prototype[0]; } })()",
        "[[\"a\",1],[\"b\",2]]",
    );
}

const CountingAllocator = struct {
    allocs: usize = 0,
    child: std.mem.Allocator,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "v8 regression: console formatting routes scratch storage through the instance allocator" {
    var counting = CountingAllocator{ .child = std.testing.allocator };
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = counting.allocator() }));
    defer engine.destroy(id);

    try helpers.evalOk(id, "1 + 1");
    const before_console = counting.allocs;
    try helpers.evalOk(id, "console.log('console-alloc-probe', { nested: 123 }, 'extra-part-padding-0123456789');");
    try testing.expect(counting.allocs > before_console);
}

test "v8 regression: CJS cache callback uses instance allocator for scratch strings" {
    const cjs = @import("../script/cjs/adapter.zig");
    const EmptyLoader = struct {
        fn resolve(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) ?[*:0]u8 {
            return null;
        }
        fn load(_: ?*anyopaque, _: [*:0]const u8, _: *types.ModuleLoadResult) callconv(.c) bool {
            return false;
        }
    };
    const vtable: types.ModuleLoaderVTable = .{
        .resolve = EmptyLoader.resolve,
        .load = EmptyLoader.load,
    };
    const loader = types.ModuleLoader{ .vtable = &vtable, .user_data = null };
    var counting = CountingAllocator{ .child = std.testing.allocator };
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = counting.allocator() }));
    defer engine.destroy(id);
    try testing.expect(cjs.install(id, &loader));

    const before_cb = counting.allocs;
    try helpers.expectEvalEquals(
        id,
        "__jsbay_cjsCache('module.exports = { v: 77 };', require, 'mod-a.js', '').v",
        "77",
    );
    try testing.expect(counting.allocs > before_cb);
}

test "v8 regression: BigInt overflow returns null instead of truncating" {
    const value_mod = @import("../value/root.zig");
    const Handler = struct {
        fn checkI64(_: i32, args: value_mod.NativeArgs) value_mod.NativeResult {
            if (args.toBigIntI64(0)) |v| {
                return .{ .big_int_i64 = v };
            }
            return .null_val;
        }
        fn checkU64(_: i32, args: value_mod.NativeArgs) value_mod.NativeResult {
            if (args.toBigIntU64(0)) |v| {
                return .{ .big_int_u64 = v };
            }
            return .null_val;
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    value_mod.registerFunction(id, null, "checkBiI64", &Handler.checkI64);
    value_mod.registerFunction(id, null, "checkBiU64", &Handler.checkU64);

    try helpers.expectEvalEquals(
        id,
        "(() => JSON.stringify([checkBiI64(9223372036854775808n) === null, checkBiI64(-9223372036854775809n) === null, checkBiI64(9223372036854775807n) === 9223372036854775807n, checkBiI64(-9223372036854775808n) === -9223372036854775808n, checkBiU64(18446744073709551616n) === null, checkBiU64(-1n) === null, checkBiU64(18446744073709551615n) === 18446744073709551615n]))()",
        "[true,true,true,true,true,true,true]",
    );
}

test "v8 regression: importModule uses instance allocator for specifier scratch storage" {
    const ModLoader = struct {
        fn resolve(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) ?[*:0]u8 {
            return null;
        }
        fn load(_: ?*anyopaque, canonical: [*:0]const u8, out: *types.ModuleLoadResult) callconv(.c) bool {
            if (!std.mem.eql(u8, std.mem.span(canonical), "mod-entry-spec")) return false;
            const src = "globalThis.__imp_ok = 88;";
            out.* = .{ .source = src.ptr, .source_len = src.len };
            return true;
        }
    };
    const vtable: types.ModuleLoaderVTable = .{
        .resolve = ModLoader.resolve,
        .load = ModLoader.load,
    };
    const loader = types.ModuleLoader{ .vtable = &vtable, .user_data = null };
    var counting = CountingAllocator{ .child = std.testing.allocator };
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = counting.allocator(), .module_loader = &loader }));
    defer engine.destroy(id);

    const before_imp = counting.allocs;
    const imp = engine.importModule(id, "mod-entry-spec");
    defer helpers.freeEvalResult(imp);
    try testing.expect(imp.err == null);
    try testing.expect(counting.allocs > before_imp);
    try helpers.expectEvalEquals(id, "globalThis.__imp_ok", "88");
}

test "v8 regression: callResult, call, and construct treat undefined callee as TypeError" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const v8c = backend.EngineModule(.v8).c_api;

    const call_res = v8c.v8_call_result(ctx, null, null, null, 0);
    defer if (call_res.value != null) ActiveEngine.freeValue(ctx, call_res.value);
    defer if (call_res.exception != null) ActiveEngine.freeValue(ctx, call_res.exception);
    try testing.expect(call_res.value == null);
    try testing.expect(call_res.exception != null);
    const call_exc_str = ActiveEngine.valueToStringAlloc(testing.allocator, ctx, call_res.exception) orelse return error.OutOfMemory;
    defer testing.allocator.free(call_exc_str);
    try testing.expect(std.mem.startsWith(u8, call_exc_str, "TypeError:"));

    const ctor_res = v8c.v8_construct(ctx, null, null, 0);
    defer if (ctor_res.value != null) ActiveEngine.freeValue(ctx, ctor_res.value);
    defer if (ctor_res.exception != null) ActiveEngine.freeValue(ctx, ctor_res.exception);
    try testing.expect(ctor_res.value == null);
    try testing.expect(ctor_res.exception != null);
    const ctor_exc_str = ActiveEngine.valueToStringAlloc(testing.allocator, ctx, ctor_res.exception) orelse return error.OutOfMemory;
    defer testing.allocator.free(ctor_exc_str);
    try testing.expect(std.mem.startsWith(u8, ctor_exc_str, "TypeError:"));

    var err_ptr: ?[*:0]u8 = null;
    const call_val = v8c.v8_call(ctx, null, null, null, 0, &err_ptr);
    if (call_val != null) ActiveEngine.freeValue(ctx, call_val);
    try testing.expect(call_val == null);
    try testing.expect(err_ptr != null);
    defer std.c.free(err_ptr.?);
    try testing.expectEqualStrings("not a function", std.mem.span(err_ptr.?));
}

test "v8 regression: reentrant catch inside rejection reason toString cancels unhandled report" {
    const Tracker = struct {
        unhandled: u32 = 0,
        fn onReject(_: i32, handled: bool, _: [*]const u8, _: usize, userdata: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (!handled) self.unhandled += 1;
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    var tracker = Tracker{};
    try testing.expect(promise_mod.setRejectionTracker(id, &Tracker.onReject, &tracker));
    defer _ = promise_mod.setRejectionTracker(id, null, null);

    try helpers.evalOk(
        id,
        \\let rej;
        \\globalThis.__reentrantCaught = false;
        \\globalThis.__toStringCalls = 0;
        \\let ref;
        \\const reason = {
        \\    toString() {
        \\        globalThis.__toStringCalls += 1;
        \\        ref.catch(() => { globalThis.__reentrantCaught = true; });
        \\        return "reentrant-handled";
        \\    }
        \\};
        \\ref = new Promise((_, r) => { rej = r; });
        \\rej(reason);
        ,
    );
    const ctx = engine.getContext(id) orelse return error.MissingContext;
    ActiveEngine.processPendingJobs(ctx);
    engine.runEventLoopOnce(id);
    ActiveEngine.processPendingJobs(ctx);

    try helpers.expectEvalEquals(id, "globalThis.__reentrantCaught && globalThis.__toStringCalls >= 1", "true");
    try testing.expectEqual(@as(u32, 0), tracker.unhandled);
}

test "v8 regression: heap memory usage keeps used heap within total reserved allocation" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    try helpers.evalOk(id, "globalThis.__mem = Array.from({ length: 4096 }, (_, i) => ({ i }));");
    const snap = runtime_control.getMemoryUsage(id) orelse return error.MissingUsage;
    try testing.expect(snap.memory_used_size > 0);
    try testing.expect(snap.malloc_size >= snap.memory_used_size);
}

test "v8 regression: tracker callback catching sibling pending promise cancels unhandled report" {
    const Tracker = struct {
        unhandled: u32 = 0,
        fn onReject(id: i32, handled: bool, _: [*]const u8, _: usize, userdata: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (!handled) {
                self.unhandled += 1;
                helpers.evalOk(id, "if (globalThis.__sib2) { globalThis.__sib2.catch(() => {}); globalThis.__sib2 = null; }") catch {};
            }
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    var tracker = Tracker{};
    try testing.expect(promise_mod.setRejectionTracker(id, &Tracker.onReject, &tracker));
    defer _ = promise_mod.setRejectionTracker(id, null, null);

    try helpers.evalOk(id, "Promise.reject('first'); globalThis.__sib2 = Promise.reject('second');");
    const ctx = engine.getContext(id) orelse return error.MissingContext;
    ActiveEngine.processPendingJobs(ctx);
    engine.runEventLoopOnce(id);
    ActiveEngine.processPendingJobs(ctx);

    try testing.expectEqual(@as(u32, 1), tracker.unhandled);
}

test "v8 regression: arrayLength returns null on throwing or non-convertible length" {
    const value_mod = @import("../value/root.zig");
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const cases = [_]struct { expr: []const u8, expected: ?u32 }{
        .{ .expr = "({ get length() { throw new Error('len-boom'); } })", .expected = null },
        .{ .expr = "({ length: Symbol('bad') })", .expected = null },
        .{ .expr = "({ length: NaN })", .expected = null },
        .{ .expr = "({ length: -1 })", .expected = null },
        .{ .expr = "({})", .expected = null },
        .{ .expr = "({ length: 0 })", .expected = 0 },
        .{ .expr = "[10, 20, 30]", .expected = 3 },
    };
    for (cases) |c| {
        const er = ActiveEngine.evalValue(ctx, c.expr, "len.js");
        if (er.err_text) |t| std.heap.c_allocator.free(t);
        if (er.exception != null) ActiveEngine.freeValue(ctx, er.exception);
        defer if (er.value != null) ActiveEngine.freeValue(ctx, er.value);
        try testing.expectEqual(c.expected, value_mod.arrayLength(id, er.value));
    }
}

test "v8 regression: jsonStringifyResult treats null-backed undefined as invalid_argument" {
    const api_backend = @import("../abi/api_backend.zig");
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const res = api_backend.toJson(testing.allocator, ctx, ActiveEngine.undefinedValue());
    switch (res) {
        .invalid_argument => {},
        .ok => |bytes| {
            testing.allocator.free(bytes);
            return error.UnexpectedOk;
        },
        .exception => |exc| {
            ActiveEngine.freeValue(ctx, exc);
            return error.UnexpectedException;
        },
        .out_of_memory => return error.UnexpectedOutOfMemory,
    }
}

test "v8 regression: dynamic import preserves original SyntaxError across repeated imports" {
    const LoaderCtx = struct {
        fn resolve(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) ?[*:0]u8 {
            return null;
        }
        fn load(_: ?*anyopaque, canonical: [*:0]const u8, out: *types.ModuleLoadResult) callconv(.c) bool {
            if (!std.mem.eql(u8, std.mem.span(canonical), "bad-syntax")) return false;
            const src = "const x = ;";
            out.* = .{ .source = src.ptr, .source_len = src.len };
            return true;
        }
    };
    const vtable: types.ModuleLoaderVTable = .{
        .resolve = LoaderCtx.resolve,
        .load = LoaderCtx.load,
    };
    const loader = types.ModuleLoader{ .vtable = &vtable, .user_data = null };
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .module_loader = &loader }));
    defer engine.destroy(id);

    try helpers.evalOk(
        id,
        \\globalThis.__res = 'pending';
        \\(async () => {
        \\  let e1, e2;
        \\  try { await import('bad-syntax'); } catch (e) { e1 = e; }
        \\  try { await import('bad-syntax'); } catch (e) { e2 = e; }
        \\  globalThis.__res = `${e1.name}:${e2.name}:${e1 === e2}`;
        \\})();
        ,
    );
    const ctx = engine.getContext(id) orelse return error.MissingContext;
    ActiveEngine.processPendingJobs(ctx);
    engine.runEventLoopOnce(id);
    ActiveEngine.processPendingJobs(ctx);

    try helpers.expectEvalEquals(id, "globalThis.__res", "SyntaxError:SyntaxError:true");
}

test "v8 regression: v8_new_string rejects lengths above V8 max without silent truncation" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const v8c = backend.EngineModule(.v8).c_api;
    const oversized = v8c.v8_new_string(ctx, "x", @as(usize, 1) << 30);
    if (oversized != null) ActiveEngine.freeValue(ctx, oversized);
    try testing.expect(oversized == null);
}

test "v8 regression: inspector inbound queue closes session on overflow" {
    // The V8 inspector bridge is compiled only when the inspector build option is enabled.
    if (comptime !@import("build_options").inspector) return error.SkipZigTest;
    const v8c = backend.EngineModule(.v8).c_api;
    const Probe = struct {
        closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        closed_sid: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        fn emit(_: u64, _: [*]const u8, _: usize, _: u64, _: ?*anyopaque) callconv(.c) bool {
            return true;
        }
        fn close(sid: u64, ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.closed_sid.store(sid, .seq_cst);
            self.closed.store(true, .seq_cst);
        }
        fn enqueue(_: *const fn (?*anyopaque) callconv(.c) void, _: *const fn (?*anyopaque) callconv(.c) void, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) bool {
            return true;
        }
        fn parse(_: [*]const u8, _: usize, _: v8c.InspectorInfoSink, _: ?*anyopaque) callconv(.c) bool {
            return true;
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    const ctx = engine.getContext(id) orelse return error.MissingContext;

    var probe = Probe{};
    const insp = v8c.v8_inspector_start(ctx, id, Probe.emit, Probe.close, Probe.enqueue, &probe, Probe.parse, 0, 0) orelse return error.InspectorStartFailed;
    defer v8c.v8_inspector_stop(insp);

    try testing.expect(v8c.v8_inspector_session_open(insp, 77));
    const msg = "{\"id\":1,\"method\":\"Runtime.enable\"}";
    for (0..257) |_| {
        _ = v8c.v8_inspector_message(insp, 77, msg.ptr, msg.len);
    }

    var spins: usize = 0;
    while (!probe.closed.load(.seq_cst) and spins < 200) : (spins += 1) {
        @import("../platform/io.zig").sleepMs(5);
    }
    try testing.expect(probe.closed.load(.seq_cst));
    try testing.expectEqual(@as(u64, 77), probe.closed_sid.load(.seq_cst));
    try testing.expect(!v8c.v8_inspector_message(insp, 77, msg.ptr, msg.len));

    probe.closed.store(false, .seq_cst);
    probe.closed_sid.store(0, .seq_cst);
    const bounded = v8c.v8_inspector_start(ctx, id, Probe.emit, Probe.close, Probe.enqueue, &probe, Probe.parse, 64, 32) orelse return error.InspectorStartFailed;
    defer v8c.v8_inspector_stop(bounded);
    try testing.expect(v8c.v8_inspector_session_open(bounded, 88));
    try testing.expect(v8c.v8_inspector_session_open(bounded, 89));
    try testing.expect(v8c.v8_inspector_message(bounded, 88, msg.ptr, msg.len));
    // A second session cannot exceed the inspector-wide byte budget even with an empty per-session backlog.
    try testing.expect(v8c.v8_inspector_message(bounded, 89, msg.ptr, msg.len));
    spins = 0;
    while (!probe.closed.load(.seq_cst) and spins < 200) : (spins += 1) {
        @import("../platform/io.zig").sleepMs(5);
    }
    try testing.expect(probe.closed.load(.seq_cst));
    try testing.expectEqual(@as(u64, 89), probe.closed_sid.load(.seq_cst));
    try testing.expect(!v8c.v8_inspector_message(bounded, 89, msg.ptr, msg.len));
}

test "v8 regression: host object setter keeps non-string objects untyped without coercion" {
    const host_object = @import("../value/host_object.zig");
    const State = struct {
        last_tag: u32 = 255,
        fn set(_: i32, ud: ?*anyopaque, _: []const u8, val: host_value.HostValue) ?[*:0]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.last_tag = val.tag;
            if (val.tag != host_value.tag_string) return "expected string";
            return null;
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.MissingContext;
    var state = State{};
    const ho = host_object.create(id, &state, .{ .set = &State.set }) orelse return error.OutOfMemory;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    ActiveEngine.setPropertyStr(ctx, global, "hoStr", ho);
    ActiveEngine.freeValue(ctx, ho);

    try helpers.expectEvalEquals(
        id,
        "(() => { globalThis.__coerced = false; let r1 = false, r2 = false; try { hoStr.k = {}; } catch (_) { r1 = true; } try { hoStr.k = { toString() { globalThis.__coerced = true; throw new Error('boom'); } }; } catch (_) { r2 = true; } hoStr.k = 'ok'; return JSON.stringify([r1, r2, globalThis.__coerced]); })()",
        "[true,true,false]",
    );
    try testing.expectEqual(host_value.tag_string, state.last_tag);
}

test "v8 regression: inspector outbound queue enforces total byte cap across sessions through delivery" {
    // The V8 inspector bridge is compiled only when the inspector build option is enabled.
    if (comptime !@import("build_options").inspector) return error.SkipZigTest;
    const v8c = backend.EngineModule(.v8).c_api;
    const OutProbe = struct {
        drain_fn: ?*const fn (?*anyopaque) callconv(.c) void = null,
        drain_data: ?*anyopaque = null,
        emits: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        last_sid: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        last_token: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        closed_sid: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

        fn emit(sid: u64, _: [*]const u8, _: usize, token: u64, ud: ?*anyopaque) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.last_sid.store(sid, .seq_cst);
            self.last_token.store(token, .seq_cst);
            _ = self.emits.fetchAdd(1, .seq_cst);
            return true;
        }
        fn close(sid: u64, ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.closed_sid.store(sid, .seq_cst);
            self.closed.store(true, .seq_cst);
        }
        fn enqueue(run: *const fn (?*anyopaque) callconv(.c) void, _: *const fn (?*anyopaque) callconv(.c) void, task_data: ?*anyopaque, ud: ?*anyopaque) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.drain_fn = run;
            self.drain_data = task_data;
            return true;
        }
        fn parse(json_ptr: [*]const u8, len: usize, sink: v8c.InspectorInfoSink, ud: ?*anyopaque) callconv(.c) bool {
            const slice = json_ptr[0..len];
            var info = std.mem.zeroes(v8c.InspectorMessageInfo);
            if (std.mem.indexOf(u8, slice, "\"id\":1") != null) {
                info.id = 1;
                info.flags = 1;
            }
            if (std.mem.indexOf(u8, slice, "\"result\"") != null) {
                info.flags |= 2;
            }
            sink(ud, &info);
            return true;
        }
        fn drain(self: *@This()) void {
            if (self.drain_fn) |f| {
                const d = self.drain_data;
                self.drain_fn = null;
                self.drain_data = null;
                f(d);
            }
        }
    };

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    const ctx = engine.getContext(id) orelse return error.MissingContext;

    var probe = OutProbe{};
    const insp = v8c.v8_inspector_start(ctx, id, OutProbe.emit, OutProbe.close, OutProbe.enqueue, &probe, OutProbe.parse, 160, 80) orelse return error.InspectorStartFailed;
    defer v8c.v8_inspector_stop(insp);
    v8c.v8_inspector_set_delivery_observer(insp, true);

    try testing.expect(v8c.v8_inspector_session_open(insp, 1));
    try testing.expect(v8c.v8_inspector_session_open(insp, 2));
    try testing.expect(v8c.v8_inspector_session_open(insp, 3));

    const req = "{\"id\":1,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'\"}}";
    try testing.expect(v8c.v8_inspector_message(insp, 1, req.ptr, req.len));
    probe.drain();

    var spins: usize = 0;
    while (probe.emits.load(.seq_cst) < 1 and spins < 200) : (spins += 1) {
        @import("../platform/io.zig").sleepMs(5);
    }
    try testing.expectEqual(@as(u32, 1), probe.emits.load(.seq_cst));
    const held_token = probe.last_token.load(.seq_cst);
    try testing.expect(held_token != 0);

    try testing.expect(v8c.v8_inspector_message(insp, 2, req.ptr, req.len));
    probe.drain();

    spins = 0;
    while (!probe.closed.load(.seq_cst) and spins < 200) : (spins += 1) {
        @import("../platform/io.zig").sleepMs(5);
    }
    try testing.expect(probe.closed.load(.seq_cst));
    try testing.expectEqual(@as(u64, 2), probe.closed_sid.load(.seq_cst));

    v8c.v8_inspector_delivery_complete(insp, 1, held_token);
    probe.closed.store(false, .seq_cst);
    try testing.expect(v8c.v8_inspector_message(insp, 3, req.ptr, req.len));
    probe.drain();

    spins = 0;
    while (probe.emits.load(.seq_cst) < 2 and spins < 200) : (spins += 1) {
        @import("../platform/io.zig").sleepMs(5);
    }
    try testing.expectEqual(@as(u32, 2), probe.emits.load(.seq_cst));
    try testing.expectEqual(@as(u64, 3), probe.last_sid.load(.seq_cst));
    try testing.expect(!probe.closed.load(.seq_cst));
}
