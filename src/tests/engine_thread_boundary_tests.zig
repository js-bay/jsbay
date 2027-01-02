//! Boundary and lifecycle tests for engine thread direct eval and replacement.
const std = @import("std");
const testing = std.testing;

const c_api = @import("../c_api.zig");
const backend = @import("../backend.zig");
const engine = @import("../engine.zig");
const host = @import("../runtime/host.zig");
const engine_thread_mod = @import("../runtime/owner_admission.zig");
const host_value = @import("../abi/host_value.zig");
const helpers = @import("test_helpers.zig");
const io = @import("../platform/io.zig");
const instance_map = @import("../runtime/instance_map.zig");

const ActiveEngine = backend.ActiveEngine;
const JsBayHostValue = host_value.HostValue;
const JsBayHostFn = host_value.HostFn;
const host_number: u32 = 1;

fn skipEscargotDestroyDefer() !void {
    if (comptime backend.isEscargotBackend(backend.active_backend)) return error.SkipZigTest;
}

fn spinUntil(flag: *const std.atomic.Value(bool), timeout_ms: i64) bool {
    const deadline = io.monotonicMilliseconds() + timeout_ms;
    while (!flag.load(.seq_cst)) {
        if (io.monotonicMilliseconds() >= deadline) return false;
        std.Thread.yield() catch {};
    }
    return true;
}

fn joinOrExit(thread: std.Thread, done: *const std.atomic.Value(bool), timeout_ms: i64, what: []const u8) void {
    if (!spinUntil(done, timeout_ms)) {
        std.debug.print("{s} did not finish within {d}ms\n", .{ what, timeout_ms });
        std.process.exit(1);
    }
    thread.join();
}

const Live = struct {
    id: i32,
    closed: bool = false,

    fn close(self: *Live) void {
        if (self.closed) return;
        engine.destroy(self.id);
        self.closed = true;
    }
};

fn createInstance(id: i32) !Live {
    try testing.expect(engine.create(id, .{}));
    return .{ .id = id };
}

fn install(id: i32, name: []const u8, func: JsBayHostFn, user: ?*anyopaque) !void {
    try testing.expect(engine_thread_mod.hostInstall(id, name, func, user));
}

const DestroyFromHost = struct {
    destroy_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    callback_returned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn cb(
        instance_id: c_int,
        user: ?*anyopaque,
        _: u32,
        _: ?[*]const JsBayHostValue,
        out: *JsBayHostValue,
    ) callconv(.c) c_int {
        const self: *DestroyFromHost = @ptrCast(@alignCast(user.?));
        self.destroy_entered.store(true, .seq_cst);
        engine.destroy(instance_id);
        out.* = .{
            .tag = host_number,
            .reserved = 0,
            .number = 1,
            .ptr = null,
            .len = 0,
        };
        self.callback_returned.store(true, .seq_cst);
        return 0;
    }
};

const DirectEvalDestroy = struct {
    id: i32,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    result_ok: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *DirectEvalDestroy) void {
        const result = engine.evalScript(self.id, "hostDestroy(); 42", "<direct-destroy-eval>");
        self.result_ok.store(result.err == null and result.result != null and std.mem.eql(u8, result.result.?, "42"), .seq_cst);
        helpers.freeEvalResult(result);
        self.done.store(true, .seq_cst);
    }
};

const FinishEvalDestroyReuseProbe = struct {
    id: i32,
    reached: std.atomic.Value(bool) = .init(false),
    resume_hook: std.atomic.Value(bool) = .init(false),
    replacement_done: std.atomic.Value(bool) = .init(false),
    replacement_created: std.atomic.Value(bool) = .init(false),

    fn pauseAfterLeaseRelease(instance_id: i32, raw: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        std.debug.assert(instance_id == self.id);
        self.reached.store(true, .seq_cst);
        while (!self.resume_hook.load(.seq_cst)) std.Thread.yield() catch {};
    }

    fn destroyAndReplace(self: *@This()) void {
        engine.destroy(self.id);
        self.replacement_created.store(engine.create(self.id, .{}), .seq_cst);
        self.replacement_done.store(true, .seq_cst);
    }
};

test "host: standalone global calls preserve arguments across the stack buffer boundary" {
    try helpers.withBareContext(struct {
        fn run(ctx: ActiveEngine.Context, _: ActiveEngine.Runtime) !void {
            const setup = ActiveEngine.eval(ctx, "globalThis.count = (...args) => args.every((v, i) => v === i) ? args.length : -1", "<host-args>");
            defer helpers.freeEvalResult(setup);
            try testing.expect(setup.err == null);

            var args: [32]host.Arg = undefined;
            for (&args, 0..) |*arg, i| arg.* = .{ .int32 = @intCast(i) };
            const handler = host.global(ctx, "count");
            for ([_]usize{ 8, 9, 32 }) |len| {
                const result = handler.call(args[0..len]) orelse return error.GlobalCallFailed;
                defer ActiveEngine.freeValue(ctx, result);
                try testing.expectEqual(@as(i32, @intCast(len)), ActiveEngine.toInt32(ctx, result) orelse return error.ExpectedInteger);
                try testing.expect(handler.emit(args[0..len]));
            }
        }
    }.run);
}

test "boundary: dispatch global call releases string arguments before callback destroy" {
    try skipEscargotDestroyDefer();
    const id = helpers.nextInstanceId();
    var dying: DestroyFromHost = .{};
    var live = try createInstance(id);
    defer live.close();
    try install(id, "hostDestroy", DestroyFromHost.cb, &dying);
    const ctx = engine.getContext(id) orelse return error.MissingContext;
    const args = @as([9]host.Arg, @splat(.{ .string = "payload" }));
    try testing.expect(host.global(ctx, "hostDestroy").call(&args) == null);
    try testing.expect(dying.callback_returned.load(.seq_cst));
    try testing.expect(engine.getContext(id) == null);
}

test "engine_thread: direct eval callback destroy defers runtime free until eval unwinds" {
    try skipEscargotDestroyDefer();
    const id = helpers.nextInstanceId();
    var live = try createInstance(id);
    var cleanup = true;
    errdefer if (cleanup) live.close();

    var dying = DestroyFromHost{};
    try install(id, "hostDestroy", DestroyFromHost.cb, &dying);
    var direct = DirectEvalDestroy{ .id = id };
    const eval_thread = try std.Thread.spawn(.{}, DirectEvalDestroy.run, .{&direct});
    joinOrExit(eval_thread, &direct.done, 3000, "destroy from direct eval callback did not unwind");
    cleanup = false;
    live.closed = true;

    try testing.expect(dying.destroy_entered.load(.seq_cst));
    try testing.expect(dying.callback_returned.load(.seq_cst));
    try testing.expect(direct.result_ok.load(.seq_cst));
    try testing.expect(engine.getContext(id) == null);
}

test "engine_thread: direct eval deferred destroy preserves a same-id replacement" {
    try skipEscargotDestroyDefer();
    const id = helpers.nextInstanceId();
    var live = try createInstance(id);
    var cleanup = true;
    errdefer if (cleanup) live.close();

    var old_snapshot: c_api.InstanceSnapshotC = undefined;
    old_snapshot.struct_size = @sizeOf(c_api.InstanceSnapshotC);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_snapshot(helpers.handleForInstance(id), &old_snapshot));

    var dying = DestroyFromHost{};
    try install(id, "hostDestroy", DestroyFromHost.cb, &dying);
    var direct = DirectEvalDestroy{ .id = id };
    var probe = FinishEvalDestroyReuseProbe{ .id = id };
    engine.setFinishEvalDestroyHookForTesting(FinishEvalDestroyReuseProbe.pauseAfterLeaseRelease, @ptrCast(&probe));
    defer {
        probe.resume_hook.store(true, .seq_cst);
        engine.setFinishEvalDestroyHookForTesting(null, null);
    }

    const eval_thread = try std.Thread.spawn(.{}, DirectEvalDestroy.run, .{&direct});
    if (!spinUntil(&probe.reached, 3_000)) {
        probe.resume_hook.store(true, .seq_cst);
        joinOrExit(eval_thread, &direct.done, 3_000, "direct eval did not reach deferred destroy handoff");
        return error.DeferredDestroyHandoffNotReached;
    }

    const replace_thread = try std.Thread.spawn(.{}, FinishEvalDestroyReuseProbe.destroyAndReplace, .{&probe});
    joinOrExit(replace_thread, &probe.replacement_done, 3_000, "same-id replacement did not finish");
    try testing.expect(probe.replacement_created.load(.seq_cst));
    const replacement_generation = instance_map.captureGeneration(id) orelse return error.ReplacementMissing;
    const old_handle = @import("../abi/engine_handle.zig").decode(old_snapshot.engine) orelse return error.OldHandleInvalid;
    try testing.expect(replacement_generation != old_handle.generation);

    probe.resume_hook.store(true, .seq_cst);
    joinOrExit(eval_thread, &direct.done, 3_000, "direct eval did not finish after deferred destroy resumed");
    engine.setFinishEvalDestroyHookForTesting(null, null);

    try testing.expect(dying.destroy_entered.load(.seq_cst));
    try testing.expect(dying.callback_returned.load(.seq_cst));
    try testing.expect(direct.result_ok.load(.seq_cst));
    try testing.expect(engine.getContext(id) != null);
    try testing.expectEqual(replacement_generation, instance_map.captureGeneration(id).?);
    engine.destroy(id);
    cleanup = false;
    live.closed = true;
}

test "hostInstall: setter retaining function and throwing cannot invoke a later reused slot" {
    const Probe = struct {
        first_calls: usize = 0,
        second_calls: usize = 0,

        fn first(
            _: c_int,
            user: ?*anyopaque,
            _: u32,
            _: ?[*]const JsBayHostValue,
            out: *JsBayHostValue,
        ) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(user.?));
            self.first_calls += 1;
            out.* = .{ .tag = host_number, .reserved = 0, .number = 111, .ptr = null, .len = 0 };
            return 0;
        }

        fn second(
            _: c_int,
            user: ?*anyopaque,
            _: u32,
            _: ?[*]const JsBayHostValue,
            out: *JsBayHostValue,
        ) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(user.?));
            self.second_calls += 1;
            out.* = .{ .tag = host_number, .reserved = 0, .number = 222, .ptr = null, .len = 0 };
            return 0;
        }
    };

    var probe: Probe = .{};
    const id = helpers.nextInstanceId();
    var live = try createInstance(id);
    defer live.close();

    // Install a global setter that captures the incoming host function, tries invoking it before publication completes, and then throws.
    try helpers.evalOk(id,
        \\globalThis.__leaked = null;
        \\globalThis.__inSetterThrew = false;
        \\Object.defineProperty(globalThis, '__trapHost', {
        \\    configurable: true,
        \\    set: function (fn) {
        \\        globalThis.__leaked = fn;
        \\        try { fn(); } catch (_) { globalThis.__inSetterThrew = true; }
        \\        throw new Error('setter rejected host function');
        \\    },
        \\});
    );

    const trap_installed = engine_thread_mod.hostInstall(id, "__trapHost", Probe.first, &probe);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        try testing.expect(!trap_installed);
        try helpers.expectEvalEquals(id, "String(typeof globalThis.__leaked === 'function' && globalThis.__inSetterThrew === true)", "true");
    } else if (trap_installed) {
        // Spike backends use defineDataProperty, which replaces the accessor without invoking the setter.
        return;
    }

    // A setter may invoke the original callback before publication fails. Later calls must not invoke it again, and must never invoke a replacement that reused its slot.
    const first_calls_after_install = probe.first_calls;

    // A subsequent installation in the same instance must succeed and must not reuse the tombstoned slot.
    try testing.expect(engine_thread_mod.hostInstall(id, "__replacementHost", Probe.second, &probe));
    try helpers.expectEvalEquals(id, "String(__replacementHost())", "222");
    try testing.expectEqual(first_calls_after_install, probe.first_calls);
    try testing.expectEqual(@as(usize, 1), probe.second_calls);

    // Invoking the retained function from the failed installation must fail safely and never dispatch to the replacement callback.
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        try helpers.evalErr(id, "__leaked()");
    } else {
        _ = engine.evalScript(id, "try { __leaked(); } catch (_) {}", "<leaked>");
    }
    try testing.expectEqual(first_calls_after_install, probe.first_calls);
    try testing.expectEqual(@as(usize, 1), probe.second_calls);

    // Destroying the instance releases its tombstones so later instances can install and invoke normally.
    live.close();
    const id2 = helpers.nextInstanceId();
    var live2 = try createInstance(id2);
    defer live2.close();
    try testing.expect(engine_thread_mod.hostInstall(id2, "__freshHost", Probe.second, &probe));
    try helpers.expectEvalEquals(id2, "String(__freshHost())", "222");
    try testing.expectEqual(@as(usize, 2), probe.second_calls);
}
