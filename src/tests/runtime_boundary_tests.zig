//! Public ABI lifecycle boundaries for retained Values.

const std = @import("std");
const backend = @import("../backend.zig");
const testing = std.testing;

const c_api = @import("../c_api.zig");
const dispatch = @import("../runtime/dispatch.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const engine = @import("../engine.zig");
const engine_thread = @import("../runtime/owner_admission.zig");
const submission = @import("../runtime/submission.zig");
const helpers = @import("test_helpers.zig");
const io = @import("../platform/io.zig");

const ok: c_int = 0;
const instance_not_found: c_int = 4;

fn utf8(text: []const u8) c_api.Utf8 {
    return .{ .data = text.ptr, .len = text.len };
}

fn evaluate(id: u64, source: []const u8) !u64 {
    var value: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(ok, c_api.jsbay_engine_evaluate(id, utf8(source), utf8("runtime-boundary.js"), null, &value, &exception));
    try testing.expectEqual(@as(u64, 0), exception);
    return value;
}

fn seal(id: u64) !void {
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_begin_shutdown(id, 60_000));
    try testing.expect(runtime_control.sealShutdown(helpers.internalId(id)));
}

const InspectorDestroyGateProbe = struct {
    id: i32,
    old_generation: u64,
    before_claim: std.atomic.Value(bool) = .init(false),
    resume_stale_destroy: std.atomic.Value(bool) = .init(false),

    fn pauseBeforeClaim(instance_id: i32, generation: ?u64, raw: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        std.debug.assert(instance_id == self.id);
        if (generation == null or generation.? != self.old_generation) return;
        self.before_claim.store(true, .seq_cst);
        while (!self.resume_stale_destroy.load(.seq_cst)) std.Thread.yield() catch {};
    }

    fn staleDestroy(self: *@This()) void {
        engine.destroyRuntimeForGeneration(self.id, self.old_generation);
    }
};

fn waitForFlag(flag: *const std.atomic.Value(bool), timeout_ms: i64) bool {
    const deadline = io.monotonicMilliseconds() + timeout_ms;
    while (!flag.load(.seq_cst)) {
        if (io.monotonicMilliseconds() >= deadline) return false;
        std.Thread.yield() catch {};
    }
    return true;
}

test "runtime boundary: sealed primary values reject call getter and JSON without executing" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var side_effects: usize = 0;
    const Probe = struct {
        fn callback(_: u64, user_data: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
            const count: *usize = @ptrCast(@alignCast(user_data orelse unreachable));
            count.* += 1;
            out_exception.* = 0;
            out_value.* = 0;
            return ok;
        }
    };
    var binding: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(ok, c_api.jsbay_engine_bind_local(id, utf8("boundaryMark"), Probe.callback, @ptrCast(&side_effects), null, &binding, &exception));
    defer _ = c_api.jsbay_value_release(binding);

    const function = try evaluate(id, "(() => { boundaryMark(); return 1; })");
    defer _ = c_api.jsbay_value_release(function);
    const object = try evaluate(id, "({ get blocked() { boundaryMark(); return 1; }, toJSON() { boundaryMark(); return 'x'; } })");
    defer _ = c_api.jsbay_value_release(object);
    try seal(id);

    const noopTurn = struct {
        fn run(_: u64, _: ?*anyopaque) callconv(.c) c_int {
            return ok;
        }
    }.run;
    try testing.expectEqual(instance_not_found, c_api.jsbay_engine_with_turn(id, noopTurn, null));
    try testing.expectEqual(@as(usize, 0), side_effects);

    var value: u64 = 0;
    try testing.expectEqual(instance_not_found, c_api.jsbay_engine_evaluate(id, utf8("boundaryMark()"), utf8("sealed.js"), null, &value, &exception));
    try testing.expectEqual(@as(u64, 0), value);
    try testing.expectEqual(@as(usize, 0), side_effects);
}

test "runtime boundary: sealed retained values retain and release" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    const value = try evaluate(id, "1");
    var retained: u64 = 0;
    try testing.expectEqual(ok, c_api.jsbay_value_retain(value, &retained));
    try seal(id);
    var retained_after_seal: u64 = 0;
    try testing.expectEqual(ok, c_api.jsbay_value_retain(value, &retained_after_seal));
    try testing.expectEqual(ok, c_api.jsbay_value_release(retained_after_seal));
    try testing.expectEqual(ok, c_api.jsbay_value_release(retained));
    try testing.expectEqual(ok, c_api.jsbay_value_release(value));
}

test "runtime boundary: stale deferred destroy cannot target a reused id during eval" {
    const id = try helpers.createHandle();
    const old_token = dispatch.captureInstanceToken(helpers.internalId(id)) orelse return error.MissingOldToken;
    _ = c_api.jsbay_engine_destroy(id);

    try testing.expect(engine.create(helpers.internalId(id), .{}));
    const id_recreated = helpers.handleForInstance(helpers.internalId(id));
    defer engine.destroy(helpers.internalId(id));
    const new_token = dispatch.captureInstanceToken(helpers.internalId(id)) orelse return error.MissingNewToken;
    try testing.expect(new_token.generation != old_token.generation);

    const lease = engine_thread.beginEvalForGeneration(helpers.internalId(id_recreated), new_token.generation);
    try testing.expect(lease.allowed);
    engine.destroyForGeneration(helpers.internalId(id), old_token.generation);
    engine.finishEvalEntry(helpers.internalId(id_recreated), lease);

    try testing.expect(engine.getContext(helpers.internalId(id)) != null);
    try testing.expect(!@import("../runtime/instance_map.zig").isTeardownPending(helpers.internalId(id)));
}

test "runtime boundary: stale Inspector destroy cannot block a reused generation" {
    const id = try helpers.createHandle();
    const old_token = dispatch.captureInstanceToken(helpers.internalId(id)) orelse return error.MissingOldToken;
    _ = c_api.jsbay_engine_destroy(id);

    try testing.expect(engine.create(helpers.internalId(id), .{}));
    const id_recreated = helpers.handleForInstance(helpers.internalId(id));
    const new_token = dispatch.captureInstanceToken(helpers.internalId(id)) orelse return error.MissingNewToken;
    try testing.expect(new_token.generation != old_token.generation);

    var probe = InspectorDestroyGateProbe{ .id = helpers.internalId(id), .old_generation = old_token.generation };
    engine.setBeforeTeardownClaimHookForTesting(InspectorDestroyGateProbe.pauseBeforeClaim, @ptrCast(&probe));
    var stale_destroy_thread: ?std.Thread = null;
    var stale_destroy_joined = false;
    defer {
        probe.resume_stale_destroy.store(true, .seq_cst);
        if (stale_destroy_thread) |thread| {
            if (!stale_destroy_joined) thread.join();
        }
        engine.setBeforeTeardownClaimHookForTesting(null, null);
        if (engine.getContext(helpers.internalId(id)) != null) engine.destroyRuntimeForGeneration(helpers.internalId(id_recreated), new_token.generation);
    }

    stale_destroy_thread = try std.Thread.spawn(.{}, InspectorDestroyGateProbe.staleDestroy, .{&probe});
    if (!waitForFlag(&probe.before_claim, 3_000)) return error.StaleDestroyDidNotReachClaim;

    engine.destroy(helpers.internalId(id));
    try testing.expect(engine.getContext(helpers.internalId(id)) == null);
    probe.resume_stale_destroy.store(true, .seq_cst);
    stale_destroy_thread.?.join();
    stale_destroy_joined = true;
    engine.setBeforeTeardownClaimHookForTesting(null, null);

    try testing.expect(engine.getContext(helpers.internalId(id)) == null);
}

test "runtime boundary: API checkpoint retains the outer execution deadline" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_execution_budget(id, 10_000));

    const Probe = struct {
        instance_id: u64,
        deadlines: [2]u64 = .{ 0, 0 },
        calls: usize = 0,

        fn callback(_: u64, user_data: ?*anyopaque, this_value: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(user_data orelse unreachable));
            self.deadlines[self.calls] = runtime_control.effectiveExecutionDeadlineMillis(helpers.internalId(self.instance_id)) orelse 0;
            self.calls += 1;
            if (self.calls == 1) _ = c_api.jsbay_engine_set_execution_budget(self.instance_id, 100_000);
            out_exception.* = 0;
            out_value.* = this_value;
            return ok;
        }
    };
    var probe = Probe{ .instance_id = id };
    var binding: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(ok, c_api.jsbay_engine_bind_local(id, utf8("captureDeadline"), Probe.callback, @ptrCast(&probe), null, &binding, &exception));
    defer _ = c_api.jsbay_value_release(binding);

    const result = try evaluate(id, "captureDeadline(); Promise.resolve().then(captureDeadline);");
    defer _ = c_api.jsbay_value_release(result);
    try testing.expectEqual(@as(usize, 2), probe.calls);
    try testing.expect(probe.deadlines[0] != 0);
    try testing.expectEqual(probe.deadlines[0], probe.deadlines[1]);
}

test "runtime boundary: queued checkpoint retains the outer execution deadline" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_execution_budget(id, 10_000));
    const token = dispatch.captureInstanceToken(helpers.internalId(id)) orelse return error.MissingToken;

    const Probe = struct {
        instance_id: u64,
        deadlines: [2]u64 = .{ 0, 0 },
        calls: usize = 0,

        fn callback(_: u64, user_data: ?*anyopaque, this_value: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(user_data orelse unreachable));
            self.deadlines[self.calls] = runtime_control.effectiveExecutionDeadlineMillis(helpers.internalId(self.instance_id)) orelse 0;
            self.calls += 1;
            if (self.calls == 1) _ = c_api.jsbay_engine_set_execution_budget(self.instance_id, 100_000);
            out_exception.* = 0;
            out_value.* = this_value;
            return ok;
        }
    };
    var probe = Probe{ .instance_id = id };
    var binding: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(ok, c_api.jsbay_engine_bind_local(id, utf8("captureQueuedDeadline"), Probe.callback, @ptrCast(&probe), null, &binding, &exception));
    defer _ = c_api.jsbay_value_release(binding);

    try testing.expect(submission.postScript(helpers.internalId(id), token.generation, "captureQueuedDeadline(); Promise.resolve().then(captureQueuedDeadline);", "runtime-boundary-queued.js", null, null));
    try testing.expect(dispatch.tickInstance(helpers.internalId(id)) >= 1);
    try testing.expectEqual(@as(usize, 2), probe.calls);
    try testing.expect(probe.deadlines[0] != 0);
    try testing.expectEqual(probe.deadlines[0], probe.deadlines[1]);
}

test "runtime boundary: QuickJS checkpoint does not renew an expired evaluation budget" {
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;
    var id: u64 = 0;
    try testing.expectEqual(ok, c_api.jsbay_engine_create(null, &id));
    defer _ = c_api.jsbay_engine_destroy(id);

    const normal = try evaluate(id, "globalThis.__budget_checkpoint_seen=0; queueMicrotask(()=>{globalThis.__budget_checkpoint_seen=1}); 7");
    defer _ = c_api.jsbay_value_release(normal);
    const evalNumber = struct {
        fn call(eng_id: u64, src: []const u8) !f64 {
            const Ctx = struct {
                src: []const u8,
                num: f64 = -1,
                fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                    const s: *@This() = @ptrCast(@alignCast(raw.?));
                    var v: u64 = 0;
                    var e: u64 = 0;
                    if (c_api.jsbay_local_evaluate(scope, utf8(s.src), utf8("runtime-boundary.js"), null, &v, &e) != ok) return 2;
                    return c_api.jsbay_local_to_number(scope, v, &s.num);
                }
            };
            var c = Ctx{ .src = src };
            try testing.expectEqual(ok, c_api.jsbay_engine_with_turn(eng_id, Ctx.run, &c));
            return c.num;
        }
    }.call;
    try testing.expectEqual(@as(f64, 1), try evalNumber(id, "globalThis.__budget_checkpoint_seen"));

    try testing.expectEqual(ok, c_api.jsbay_engine_set_execution_budget(id, 30));
    const expire_source = "globalThis.__budget_checkpoint_seen=0; queueMicrotask(()=>{globalThis.__budget_checkpoint_seen=1}); while(true){}";
    var result: u64 = 0;
    var exception: u64 = 0;
    const status = c_api.jsbay_engine_evaluate(id, utf8(expire_source), utf8("runtime-boundary-timeout.js"), null, &result, &exception);
    try testing.expectEqual(@as(c_int, 1), status);
    try testing.expect(result == 0 and exception != 0);
    _ = c_api.jsbay_value_release(exception);
    try testing.expectEqual(@as(f64, 0), try evalNumber(id, "globalThis.__budget_checkpoint_seen"));
}
