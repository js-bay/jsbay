const std = @import("std");
const t = std.testing;
const c = @import("../c_api.zig");
const engine = @import("../engine.zig");
const backend = @import("../backend.zig");
const map = @import("../runtime/instance_map.zig");
const ref_admission = @import("../runtime/ref_admission.zig");
const helpers = @import("test_helpers.zig");

const pending: c_int = 1;
const complete: c_int = 2;
const invalid: c_int = 3;
const wrong_thread: c_int = 4;
const stale: c_int = 5;

const FinalizerGate = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
};

const Probe = struct {
    id: i32,
    generation: u64,
    owner: std.Thread.Id,
    calls: std.atomic.Value(usize) = .init(0),
    on_owner: std.atomic.Value(bool) = .init(false),
    reenter: bool = false,
    reenter_status: c_int = -1,
    finalizer_gate: ?*FinalizerGate = null,
    destroy_from_callback: bool = false,
    vm_frees_during_callback: usize = std.math.maxInt(usize),
    reenter_legacy_destroy: bool = false,
    legacy_reentry_returns: std.atomic.Value(usize) = .init(0),

    fn finalize(raw: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        self.on_owner.store(self.owner == std.Thread.getCurrentId(), .seq_cst);
        if (self.finalizer_gate) |gate| {
            gate.entered.store(true, .seq_cst);
            while (!gate.release.load(.seq_cst)) std.Thread.yield() catch {};
        }
        if (self.reenter_legacy_destroy) {
            c.jsbay_engine_destroy(self.id);
            _ = self.legacy_reentry_returns.fetchAdd(1, .seq_cst);
        }
        if (self.reenter) self.reenter_status = c.jsbay_engine_drain_destroy(self.id, self.generation);
    }

    fn callback(instance_id: i32, raw: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out: *u64, exception: *u64) callconv(.c) c_int {
        const self: *Probe = @ptrCast(@alignCast(raw.?));
        out.* = 0;
        exception.* = 0;
        if (self.destroy_from_callback) {
            if (c.jsbay_value_undefined(instance_id, out) != 0) return 2;
            c.jsbay_engine_destroy(instance_id);
            self.vm_frees_during_callback = engine.testing.vm_free_calls.load(.seq_cst);
            return 0;
        }
        return 2;
    }
};

fn createProbe(id: i32, probe: *Probe) !void {
    try t.expect(c.jsbay_engine_create(id, null, null));
    probe.* = .{ .id = id, .generation = map.captureGeneration(id).?, .owner = std.Thread.getCurrentId() };
    var function: u64 = 0;
    var exception: u64 = 0;
    const name = "ownerDestroyProbe";
    try t.expectEqual(@as(c_int, 0), c.jsbay_engine_bind(id, .{ .data = name.ptr, .len = name.len }, Probe.callback, probe, Probe.finalize, &function, &exception));
    try t.expect(function != 0 and exception == 0);
    try t.expectEqual(@as(c_int, 0), c.jsbay_value_release(function));
    engine.testing.resetOwnerDestroyCounters();
}

fn expectReleased(probe: *Probe) !void {
    try t.expectEqual(@as(usize, 1), probe.calls.load(.seq_cst));
    try t.expect(probe.on_owner.load(.seq_cst));
    try t.expect(c.jsbay_engine_is_destroyed(probe.id, probe.generation));
    try t.expectEqual(@as(usize, 1), engine.testing.vm_free_calls.load(.seq_cst));
    try t.expectEqual(@as(usize, 1), engine.testing.context_free_calls.load(.seq_cst));
    try t.expectEqual(probe.owner, engine.testing.last_vm_free_tid.load(.seq_cst));
}

fn waitFor(flag: *const std.atomic.Value(bool)) !void {
    var spins: usize = 0;
    while (!flag.load(.seq_cst)) : (spins += 1) {
        if (spins == 10_000_000) return error.InterleaveTimedOut;
        std.Thread.yield() catch {};
    }
}

const Request = struct {
    id: i32,
    generation: u64,
    status: c_int = -1,
    drain_status: c_int = -1,
    fn run(self: *Request) void {
        self.status = c.jsbay_engine_request_destroy(self.id, self.generation);
        self.drain_status = c.jsbay_engine_drain_destroy(self.id, self.generation);
    }
};

test "owner destroy: foreign request returns pending without a pumping creator" {
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    defer engine.destroy(id);
    var request = Request{ .id = id, .generation = probe.generation };
    const worker = try std.Thread.spawn(.{}, Request.run, .{&request});
    worker.join();
    try t.expectEqual(pending, request.status);
    try t.expectEqual(wrong_thread, request.drain_status);
    try t.expectEqual(@as(usize, 0), probe.calls.load(.seq_cst));
    try t.expectEqual(@as(usize, 0), engine.testing.vm_free_calls.load(.seq_cst));
    for (0..10) |_| try t.expectEqual(pending, c.jsbay_engine_destroy_status(id, probe.generation));
    try t.expect(!c.jsbay_engine_is_destroyed(id, probe.generation));
    var value: u64 = 99;
    try t.expectEqual(@as(c_int, 4), c.jsbay_value_new_number(id, 42, &value));
    try t.expectEqual(@as(u64, 0), value);
    try t.expectEqual(complete, c.jsbay_engine_drain_destroy(id, probe.generation));
    try expectReleased(&probe);
    try t.expectEqual(complete, c.jsbay_engine_drain_destroy(id, probe.generation));
    try t.expectEqual(complete, c.jsbay_engine_request_destroy(id, probe.generation));
}

test "owner destroy: concurrent duplicate requests coalesce without duplicate finalizers" {
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    defer engine.destroy(id);
    var requests: [8]Request = undefined;
    var workers: [8]std.Thread = undefined;
    var started: usize = 0;
    defer for (workers[0..started]) |worker| worker.join();
    for (&requests, &workers) |*request, *worker| {
        request.* = .{ .id = id, .generation = probe.generation };
        worker.* = try std.Thread.spawn(.{}, Request.run, .{request});
        started += 1;
    }
    for (workers) |worker| worker.join();
    started = 0;
    for (requests) |request| {
        try t.expectEqual(pending, request.status);
        try t.expectEqual(wrong_thread, request.drain_status);
    }
    try t.expectEqual(complete, c.jsbay_engine_drain_destroy(id, probe.generation));
    try expectReleased(&probe);
}

test "owner destroy: callback requests defer cleanup until an explicit owner drain" {
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    defer engine.destroy(id);
    const Scope = struct {
        probe: *Probe,
        requested: c_int = -1,
        drained: c_int = -1,
        fn run(raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.requested = c.jsbay_engine_request_destroy(self.probe.id, self.probe.generation);
            self.drained = c.jsbay_engine_drain_destroy(self.probe.id, self.probe.generation);
        }
    };
    var scope = Scope{ .probe = &probe };
    try t.expectEqual(@as(c_int, 0), c.jsbay_engine_with_value_scope(id, Scope.run, &scope));
    try t.expectEqual(pending, scope.requested);
    try t.expectEqual(pending, scope.drained);
    try t.expectEqual(@as(usize, 0), probe.calls.load(.seq_cst));
    try t.expectEqual(@as(usize, 0), engine.testing.vm_free_calls.load(.seq_cst));
    try t.expectEqual(complete, c.jsbay_engine_drain_destroy(id, probe.generation));
    try expectReleased(&probe);
}

test "owner destroy: stale tokens cannot close a replacement instance" {
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    defer engine.destroy(id);
    const old = probe.generation;
    try t.expectEqual(invalid, c.jsbay_engine_request_destroy(id, 0));
    try t.expectEqual(pending, c.jsbay_engine_request_destroy(id, old));
    try t.expectEqual(complete, c.jsbay_engine_drain_destroy(id, old));
    try expectReleased(&probe);
    try t.expect(c.jsbay_engine_create(id, null, null));
    try t.expect(map.captureGeneration(id).? != old);
    try t.expectEqual(stale, c.jsbay_engine_request_destroy(id, old));
    try t.expectEqual(stale, c.jsbay_engine_drain_destroy(id, old));
    try t.expectEqual(complete, c.jsbay_engine_destroy_status(id, old));
    try helpers.expectEvalEquals(id, "40+2", "42");
}

test "owner destroy: control leases and legacy foreign calls cannot steal pending cleanup" {
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    defer engine.destroy(id);
    const lease = map.beginControlPlane(id).?;
    var request = Request{ .id = id, .generation = probe.generation };
    const worker = try std.Thread.spawn(.{}, Request.run, .{&request});
    worker.join();
    const held_status = c.jsbay_engine_drain_destroy(id, probe.generation);
    lease.end();
    try t.expectEqual(pending, held_status);
    try t.expectEqual(@as(usize, 0), probe.calls.load(.seq_cst));
    var finalizer_gate = FinalizerGate{};
    probe.finalizer_gate = &finalizer_gate;
    const Wait = struct {
        entered: std.atomic.Value(bool) = .init(false),
        fn hook(_: i32, _: u64, raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.entered.store(true, .seq_cst);
        }
    };
    var wait = Wait{};
    engine.setBeforeOwnerDestroyWaitHookForTesting(Wait.hook, &wait);
    defer engine.setBeforeOwnerDestroyWaitHookForTesting(null, null);
    const Legacy = struct {
        id: i32,
        done: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            c.jsbay_engine_destroy(self.id);
            self.done.store(true, .seq_cst);
        }
    };
    var legacy_done = std.atomic.Value(bool).init(false);
    var legacy_state = Legacy{ .id = id, .done = &legacy_done };
    const legacy = try std.Thread.spawn(.{}, Legacy.run, .{&legacy_state});
    try waitFor(&wait.entered);
    try t.expect(!legacy_done.load(.seq_cst));

    const Releaser = struct {
        gate: *FinalizerGate,
        legacy_done: *std.atomic.Value(bool),
        returned_before_teardown: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            while (!self.gate.entered.load(.seq_cst)) std.Thread.yield() catch {};
            self.returned_before_teardown.store(self.legacy_done.load(.seq_cst), .seq_cst);
            self.gate.release.store(true, .seq_cst);
        }
    };
    var returned_before_teardown = std.atomic.Value(bool).init(false);
    var releaser_state = Releaser{ .gate = &finalizer_gate, .legacy_done = &legacy_done, .returned_before_teardown = &returned_before_teardown };
    const releaser = try std.Thread.spawn(.{}, Releaser.run, .{&releaser_state});
    try t.expectEqual(@as(usize, 0), probe.calls.load(.seq_cst));
    try t.expectEqual(pending, c.jsbay_engine_destroy_status(id, probe.generation));
    try t.expectEqual(complete, c.jsbay_engine_drain_destroy(id, probe.generation));
    legacy.join();
    releaser.join();
    try t.expect(!returned_before_teardown.load(.seq_cst));
    try expectReleased(&probe);
}

test "owner destroy: finalizer reentry observes pending without recursion" {
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    defer engine.destroy(id);
    probe.reenter = true;
    try t.expectEqual(pending, c.jsbay_engine_request_destroy(id, probe.generation));
    try t.expectEqual(complete, c.jsbay_engine_drain_destroy(id, probe.generation));
    try t.expectEqual(pending, probe.reenter_status);
    try expectReleased(&probe);
}

test "owner destroy: native callback teardown cannot free its live result" {
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    defer engine.destroy(id);
    const Callback = struct {
        probe: *Probe,
        value_status: c_int = -1,
        requested: c_int = -1,
        drained: c_int = -1,
        finalized_in_callback: usize = 99,
        fn run(instance_id: i32, raw: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out: *u64, exception: *u64) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            exception.* = 0;
            self.value_status = c.jsbay_value_new_number(instance_id, 42, out);
            self.requested = c.jsbay_engine_request_destroy(instance_id, self.probe.generation);
            self.drained = c.jsbay_engine_drain_destroy(instance_id, self.probe.generation);
            self.finalized_in_callback = self.probe.calls.load(.seq_cst);
            return self.value_status;
        }
    };
    var callback = Callback{ .probe = &probe };
    const name = "requestDestroyFromNative";
    var function: u64 = 0;
    var exception: u64 = 0;
    try t.expectEqual(@as(c_int, 0), c.jsbay_engine_bind(id, .{ .data = name.ptr, .len = name.len }, Callback.run, &callback, null, &function, &exception));
    try t.expectEqual(@as(c_int, 0), c.jsbay_value_release(function));
    const result = engine.evalScript(id, "requestDestroyFromNative()", "<owner-destroy-native>");
    defer helpers.freeEvalResult(result);
    try t.expectEqual(@as(c_int, 0), callback.value_status);
    try t.expectEqual(pending, callback.requested);
    try t.expectEqual(pending, callback.drained);
    try t.expectEqual(@as(usize, 0), callback.finalized_in_callback);
    try t.expectEqual(@as(usize, 0), probe.calls.load(.seq_cst));
    try t.expectEqual(pending, c.jsbay_engine_destroy_status(id, probe.generation));
    try t.expectEqual(complete, c.jsbay_engine_drain_destroy(id, probe.generation));
    try expectReleased(&probe);
}

test "owner destroy: Escargot legacy destroy from a host callback defers VM release until callback unwind" {
    if (!backend.isEscargotBackend(backend.active_backend)) return error.SkipZigTest;
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    probe.destroy_from_callback = true;
    try helpers.expectEvalEquals(id, "ownerDestroyProbe(); 42", "42");
    try t.expectEqual(@as(usize, 0), probe.vm_frees_during_callback);
    try expectReleased(&probe);
}

test "owner destroy: a reference lease on another instance does not defer creator cleanup" {
    const first_id = helpers.nextInstanceId();
    const second_id = helpers.nextInstanceId();
    try t.expect(engine.create(first_id, .{}));
    defer engine.destroy(first_id);
    try t.expect(engine.create(second_id, .{}));
    defer engine.destroy(second_id);

    const first = map.getInstance(first_id) orelse return error.MissingInstance;
    first.dispatch_mutex.lock();
    first.js_teardown_in_progress = true;
    first.dispatch_mutex.unlock();
    const second_ref = map.beginRefOp(second_id, null) orelse return error.MissingReferenceLease;
    try t.expect(engine.finishOwnerThreadJsTeardown(first_id));
    map.completeOwnerThreadJsTeardown(first);
    try t.expect(first.js_teardown_done.load(.acquire));
    try t.expect(ref_admission.hasOwnerThreadRefOps(second_id));
    _ = second_ref.end();
    try t.expect(!ref_admission.hasOwnerThreadRefOps(second_id));
}

test "owner destroy: legacy destroy from the creator cleanup finalizer cannot wait on itself" {
    const id = helpers.nextInstanceId();
    var probe: Probe = undefined;
    try createProbe(id, &probe);
    probe.reenter_legacy_destroy = true;
    const instance = map.getInstance(id) orelse return error.MissingInstance;
    instance.dispatch_mutex.lock();
    instance.js_teardown_in_progress = true;
    instance.dispatch_mutex.unlock();
    try t.expect(engine.finishOwnerThreadJsTeardown(id));
    map.completeOwnerThreadJsTeardown(instance);
    engine.destroy(id);
    try t.expectEqual(@as(usize, 1), probe.legacy_reentry_returns.load(.seq_cst));
    try expectReleased(&probe);
}
