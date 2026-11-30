//! Host promise-rejection tracker.
//!
//! QuickJS reports a rejection only after the current microtask drain, so a synchronous `.catch` (or a `.catch` attached by an earlier microtask in the same drain) is silent. A rejection nobody caught is reported once. Attaching `.catch` afterwards reports handled=true.
//!
//! JSC's public C API has no JS_SetHostPromiseRejectionTracker equivalent. `promise.setRejectionTracker` returns false there and these tests return without asserting. There is no fake tracker.

const std = @import("std");
const io = @import("../platform/io.zig");
const testing = std.testing;
const backend = @import("../backend.zig");
const types = @import("../types.zig");

const engine = @import("../engine.zig");
const promise = @import("../runtime/promise.zig");
const helpers = @import("test_helpers.zig");
const c_api = @import("../c_api.zig");
const api_value = @import("../abi/api_value.zig");
const value_api = @import("../value/root.zig");
const runtime_control = @import("../runtime/runtime_control.zig");

const max_events = 4;
const max_reason = 96;

const RejectionLog = struct {
    count: u32 = 0,
    handled: [max_events]bool = @splat(false),
    reason: [max_events][max_reason]u8 = @splat(@as([max_reason]u8, @splat(0))),
    reason_len: [max_events]u8 = @splat(0),

    fn text(self: *const RejectionLog, index: usize) []const u8 {
        return self.reason[index][0..self.reason_len[index]];
    }
};

fn onRejection(
    _: i32,
    handled: bool,
    reason_ptr: [*]const u8,
    reason_len: usize,
    userdata: ?*anyopaque,
) callconv(.c) void {
    const log: *RejectionLog = @ptrCast(@alignCast(userdata orelse return));
    if (log.count >= max_events) return;
    const i = log.count;
    log.handled[i] = handled;
    const n = @min(reason_len, max_reason);
    if (n > 0) @memcpy(log.reason[i][0..n], reason_ptr[0..n]);
    log.reason_len[i] = @intCast(n);
    log.count += 1;
}

fn install(id: i32, log: *RejectionLog) bool {
    return promise.setRejectionTracker(id, &onRejection, log);
}

const ErrorLog = struct {
    count: u32 = 0,
    kind: types.ErrorKind = .async_uncaught,
    borrowed_promise: u64 = 0,
    borrowed_value: u64 = 0,
    promise: u64 = 0,
    value: u64 = 0,

    fn handler(event: *const types.ErrorEvent, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ErrorLog = @ptrCast(@alignCast(userdata orelse return));
        self.count += 1;
        self.kind = event.kind;
        self.borrowed_promise = event.promise;
        self.borrowed_value = event.value;
        if (event.promise != 0) _ = c_api.jsbay_value_retain(event.promise, &self.promise);
        _ = c_api.jsbay_value_retain(event.value, &self.value);
    }
};

const InterruptAfterFirstError = struct {
    count: u32 = 0,

    fn handler(event: *const types.ErrorEvent, userdata: ?*anyopaque) callconv(.c) void {
        const self: *InterruptAfterFirstError = @ptrCast(@alignCast(userdata orelse return));
        self.count += 1;
        if (self.count == 1) _ = c_api.jsbay_engine_request_interrupt(event.instance_id);
    }
};

const EventCount = struct {
    count: u32 = 0,

    fn handler(_: *const types.ErrorEvent, userdata: ?*anyopaque) callconv(.c) void {
        const self: *EventCount = @ptrCast(@alignCast(userdata orelse return));
        self.count += 1;
    }
};

const LegacyInterruptAfterFirst = struct {
    count: u32 = 0,

    fn handler(instance_id: i32, _: bool, _: [*]const u8, _: usize, userdata: ?*anyopaque) callconv(.c) void {
        const self: *LegacyInterruptAfterFirst = @ptrCast(@alignCast(userdata orelse return));
        self.count += 1;
        if (self.count == 1) _ = c_api.jsbay_engine_request_interrupt(instance_id);
    }
};

const UnregisterOnRejection = struct {
    count: u32 = 0,
    handled: [max_events]bool = @splat(false),
    reason: [max_events][max_reason]u8 = @splat(@as([max_reason]u8, @splat(0))),
    reason_len: [max_events]u8 = @splat(0),

    fn handler(instance_id: i32, is_handled: bool, reason_ptr: [*]const u8, reason_len: usize, userdata: ?*anyopaque) callconv(.c) void {
        const self: *UnregisterOnRejection = @ptrCast(@alignCast(userdata orelse return));
        if (self.count < max_events) {
            const index = self.count;
            self.handled[index] = is_handled;
            const n = @min(reason_len, max_reason);
            if (n > 0) @memcpy(self.reason[index][0..n], reason_ptr[0..n]);
            self.reason_len[index] = @intCast(n);
        }
        self.count += 1;
        _ = promise.setRejectionTracker(instance_id, null, null);
    }

    fn text(self: *const UnregisterOnRejection, index: usize) []const u8 {
        return self.reason[index][0..self.reason_len[index]];
    }
};

test "error observer: retains rejection handles and reports late handling" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var log = ErrorLog{};
    const registered = c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, &log);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    defer _ = c_api.jsbay_engine_set_error_observer(id, null, null);

    try helpers.evalOk(id, "globalThis.__observer_reason = { marker: 17 }; globalThis.__observer_promise = Promise.reject(globalThis.__observer_reason);");
    try testing.expectEqual(@as(u32, 1), log.count);
    try testing.expectEqual(types.ErrorKind.unhandled_rejection, log.kind);
    try testing.expect(log.promise != 0);
    try testing.expect(log.value != 0);
    try testing.expect(api_value.instanceFor(log.borrowed_promise) == null);
    try testing.expect(api_value.instanceFor(log.borrowed_value) == null);
    try testing.expect(api_value.instanceFor(log.promise) != null);
    try testing.expect(api_value.instanceFor(log.value) != null);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_release(log.promise));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_release(log.value));

    try helpers.evalOk(id, "globalThis.__observer_promise.catch(function () {});");
    try testing.expectEqual(@as(u32, 2), log.count);
    try testing.expectEqual(types.ErrorKind.rejection_handled, log.kind);
    try testing.expect(log.promise != 0);
    try testing.expect(log.value != 0);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_release(log.promise));
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_release(log.value));
}

test "Hermes error observers use each instance allocator and stay isolated" {
    if (comptime !backend.isHermesBackend(backend.active_backend)) return error.SkipZigTest;

    const instance_map = @import("../runtime/instance_map.zig");
    const hermes_exception = @import("../backend/hermes/exception.zig");
    const id_a = helpers.nextInstanceId();
    const id_b = helpers.nextInstanceId();
    var allocator_a = testing.FailingAllocator.init(testing.allocator, .{});
    var allocator_b = testing.FailingAllocator.init(testing.allocator, .{});

    try testing.expect(engine.create(id_a, .{ .allocator = allocator_a.allocator() }));
    defer engine.destroy(id_a);
    try testing.expect(engine.create(id_b, .{ .allocator = allocator_b.allocator() }));
    defer engine.destroy(id_b);

    var log_a = EventCount{};
    var log_b = EventCount{};
    allocator_a.fail_index = allocator_a.alloc_index;
    const registered_a = hermes_exception.setErrorObserver(engine.getContext(id_a), id_a, &EventCount.handler, &log_a);
    try testing.expect(registered_a);
    allocator_a.fail_index = std.math.maxInt(usize);

    allocator_b.fail_index = allocator_b.alloc_index;
    const registered_b = hermes_exception.setErrorObserver(engine.getContext(id_b), id_b, &EventCount.handler, &log_b);
    try testing.expect(registered_b);
    allocator_b.fail_index = std.math.maxInt(usize);

    const inst_a = instance_map.getInstance(id_a) orelse return error.MissingFirstInstance;
    const inst_b = instance_map.getInstance(id_b) orelse return error.MissingSecondInstance;
    try testing.expect(inst_a.error_observer.? == &EventCount.handler);
    try testing.expect(inst_a.error_observer_userdata == &log_a);
    try testing.expect(inst_b.error_observer.? == &EventCount.handler);
    try testing.expect(inst_b.error_observer_userdata == &log_b);

    try helpers.evalOk(id_a, "Promise.reject({ marker: 'a' });");
    try testing.expectEqual(@as(u32, 1), log_a.count);
    try testing.expectEqual(@as(u32, 0), log_b.count);
    try helpers.evalOk(id_b, "Promise.reject({ marker: 'b' });");
    try testing.expectEqual(@as(u32, 1), log_a.count);
    try testing.expectEqual(@as(u32, 1), log_b.count);

    try testing.expect(hermes_exception.setErrorObserver(engine.getContext(id_a), id_a, null, null));
    try testing.expect(inst_a.error_observer == null);
    try testing.expect(inst_a.error_observer_userdata == null);
}

test "secondary QuickJS instance: observer and Inspector support boundaries" {
    if (backend.active_backend != .jsc) return error.SkipZigTest;

    var available: [8]c_api.BackendC = undefined;
    const count = c_api.jsbay_available_backends(&available, available.len);
    var exercised: usize = 0;
    for (available[0..count]) |tag| {
        const selected = backend.backendFromC(@backingInt(tag)) orelse return error.InvalidBackendTag;
        if (!backend.isQuickJsApiBackend(selected)) continue;

        const id = helpers.nextInstanceId();
        var options = c_api.EngineCreateOptionsC{
            .struct_size = @sizeOf(c_api.EngineCreateOptionsC),
            .backend = tag,
        };
        try testing.expect(c_api.jsbay_engine_create_with_options(id, &options));
        defer c_api.jsbay_engine_destroy(id);

        var log = ErrorLog{};
        try testing.expectEqual(@as(c_int, 7), c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, &log));
        try helpers.evalOk(id, "Promise.reject({ marker: 17 })");
        try testing.expectEqual(@as(u32, 0), log.count);

        var bound_port: u16 = 0xA55A;
        const started = c_api.jsbay_engine_inspector_start(id, 0, &bound_port);
        if (started) c_api.jsbay_engine_inspector_stop(id);
        try testing.expect(!started);
        try testing.expectEqual(@as(u16, 0xA55A), bound_port);
        try testing.expect(!c_api.jsbay_engine_inspector_start(id, 0, &bound_port));
        try testing.expectEqual(@as(u16, 0xA55A), bound_port);
        exercised += 1;
    }
    if (exercised == 0) return error.SkipZigTest;
}

test "error observer: same-turn catch stays quiet and unregister suppresses future reports" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var log = ErrorLog{};
    const registered = c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, &log);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    try helpers.evalOk(id, "Promise.reject({ quiet: true }).catch(function () {});");
    try testing.expectEqual(@as(u32, 0), log.count);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_error_observer(id, null, null));
    try helpers.evalOk(id, "Promise.reject({ ignored: true });");
    try testing.expectEqual(@as(u32, 0), log.count);
}

test "error observer: timer throw keeps the original object" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var log = ErrorLog{};
    const registered = c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, &log);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    defer _ = c_api.jsbay_engine_set_error_observer(id, null, null);

    try helpers.evalOk(id, "setTimeout(function () { throw { marker: 73 }; }, 0);");
    var attempts: u32 = 0;
    while (attempts < 200 and log.count == 0) : (attempts += 1) {
        engine.runEventLoopOnce(id);
        if (log.count == 0) io.sleepMs(1);
    }
    try testing.expectEqual(@as(u32, 1), log.count);
    try testing.expectEqual(types.ErrorKind.async_uncaught, log.kind);
    try testing.expectEqual(@as(u64, 0), log.promise);
    var marker: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_get(log.value, .{ .data = "marker".ptr, .len = "marker".len }, &marker, &exception));
    defer _ = c_api.jsbay_value_release(marker);
    var number: f64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_number(marker, &number));
    try testing.expectEqual(@as(f64, 73), number);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_release(log.value));
}

test "error observer: queueMicrotask throw keeps the original object" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var log = ErrorLog{};
    const registered = c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, &log);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    defer _ = c_api.jsbay_engine_set_error_observer(id, null, null);

    try helpers.evalOk(id, "queueMicrotask(function () { throw { marker: 91 }; });");
    try testing.expectEqual(@as(u32, 1), log.count);
    try testing.expectEqual(types.ErrorKind.async_uncaught, log.kind);
    try testing.expectEqual(@as(u64, 0), log.promise);
    var marker: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_get(log.value, .{ .data = "marker".ptr, .len = "marker".len }, &marker, &exception));
    defer _ = c_api.jsbay_value_release(marker);
    var number: f64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_to_number(marker, &number));
    try testing.expectEqual(@as(f64, 91), number);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_value_release(log.value));
}

test "error observer: synchronous evaluation and interrupted timer stay quiet" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var log = ErrorLog{};
    const registered = c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, &log);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    defer _ = c_api.jsbay_engine_set_error_observer(id, null, null);

    try helpers.evalErr(id, "throw { marker: 101 };");
    try testing.expectEqual(@as(u32, 0), log.count);
    try helpers.evalOk(id, "setTimeout(function () { throw { marker: 102 }; }, 0);");
    const interrupt_accepted = c_api.jsbay_engine_request_interrupt(id);
    if (comptime backend.isHermesBackend(backend.active_backend) or backend.isEscargotBackend(backend.active_backend)) {
        // Documented spike contract: requestInterrupt returns false and does not set the mid-script bit.
        //
        // A host-defer bit still pauses typed observer reports for this turn.
        try testing.expect(!interrupt_accepted);
    } else {
        try testing.expect(interrupt_accepted);
    }
    engine.runEventLoopOnce(id);
    try testing.expectEqual(@as(u32, 0), log.count);
    try testing.expect(c_api.jsbay_engine_clear_interrupt(id));
}

test "error observer: execution budget cancellation stays quiet for timers and microtasks" {
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;
    inline for (.{ "setTimeout", "queueMicrotask" }) |schedule| {
        const id = helpers.nextInstanceId();
        try testing.expect(c_api.jsbay_engine_create(id, null, null));
        defer c_api.jsbay_engine_destroy(id);
        var log = EventCount{};
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_error_observer(id, EventCount.handler, &log));
        try helpers.evalOk(id, "globalThis.__budget_started = false; globalThis.__budget_finished = false;");
        try testing.expect(c_api.jsbay_engine_set_execution_budget(id, 10));
        // A finite wall-clock loop can end after the owner is descheduled before its next bytecode interrupt poll. Only budget cancellation may end this workload.
        const source: []const u8 = schedule ++ "(function () { globalThis.__budget_started = true; while (true) {} globalThis.__budget_finished = true; }, 0);";
        var value: u64 = 0;
        var exception: u64 = 0;
        defer {
            if (value != 0) _ = c_api.jsbay_value_release(value);
            if (exception != 0) _ = c_api.jsbay_value_release(exception);
        }
        const filename: []const u8 = "budget-error-observer.js";
        const status = c_api.jsbay_engine_evaluate(id, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, null, &value, &exception);
        try testing.expect(status == 0 or status == 1);
        if (comptime std.mem.eql(u8, schedule, "setTimeout")) engine.runEventLoopOnce(id);
        try testing.expect(c_api.jsbay_engine_set_execution_budget(id, 0));
        try helpers.expectEvalEquals(id, "__budget_started + ',' + __budget_finished", "true,false");
        try testing.expectEqual(@as(u32, 0), log.count);
        try helpers.evalOk(id, "queueMicrotask(function () { throw { marker: 121 }; });");
        try testing.expectEqual(@as(u32, 1), log.count);
    }
}

test "error observer: budget-interrupted rejections stay pending until a recovery catch" {
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var log = EventCount{};
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_error_observer(id, EventCount.handler, &log));
    try helpers.evalOk(id,
        \\setTimeout(function () {
        \\  globalThis.__budget_promise = Promise.reject({ marker: 122 });
        \\  queueMicrotask(function () { const end = Date.now() + 100; while (Date.now() < end) {} });
        \\}, 0);
    );
    try testing.expect(c_api.jsbay_engine_set_execution_budget(id, 10));
    engine.runEventLoopOnce(id);
    try testing.expectEqual(@as(u32, 0), log.count);
    try testing.expect(c_api.jsbay_engine_set_execution_budget(id, 0));
    try helpers.evalOk(id, "__budget_promise.catch(function () { globalThis.__budget_caught = true; });");
    try helpers.expectEvalEquals(id, "__budget_caught", "true");
    try testing.expectEqual(@as(u32, 0), log.count);
}

test "error observer: interrupted rejection drain stays quiet until its catch runs" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var log = ErrorLog{};
    const registered = c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, &log);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    defer _ = c_api.jsbay_engine_set_error_observer(id, null, null);

    try helpers.evalOk(id,
        \\setTimeout(function () {
        \\  globalThis.__observer_late_promise = Promise.reject({ marker: 111 });
        \\  queueMicrotask(function () { while (true) {} });
        \\}, 0);
    );
    try testing.expect(c_api.jsbay_engine_set_execution_time_limit(id, 20));
    engine.runEventLoopOnce(id);
    try testing.expectEqual(@as(u32, 0), log.count);
    try testing.expect(c_api.jsbay_engine_set_execution_time_limit(id, 0));
    try helpers.evalOk(id, "globalThis.__observer_late_promise.catch(function () { globalThis.__observer_late_catch = 1; });");
    try helpers.expectEvalEquals(id, "globalThis.__observer_late_catch", "1");
    try testing.expectEqual(@as(u32, 0), log.count);
}

test "error observer: interrupted unhandled rejection is reported after recovery" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var log = ErrorLog{};
    const registered = c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, &log);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    defer _ = c_api.jsbay_engine_set_error_observer(id, null, null);

    try helpers.evalOk(id,
        \\setTimeout(function () {
        \\  Promise.reject({ marker: 112 });
        \\  queueMicrotask(function () { while (true) {} });
        \\}, 0);
    );
    try testing.expect(c_api.jsbay_engine_set_execution_time_limit(id, 20));
    engine.runEventLoopOnce(id);
    try testing.expectEqual(@as(u32, 0), log.count);
    try testing.expect(c_api.jsbay_engine_set_execution_time_limit(id, 0));
    try helpers.evalOk(id, "void 0;");
    try testing.expectEqual(@as(u32, 1), log.count);
    try testing.expectEqual(types.ErrorKind.unhandled_rejection, log.kind);
}

test "execution: expired time limit does not drain an unbounded batch of leftover short jobs" {
    // Product contract for QJS/NG processPendingJobsImpl: an already-expired
    // execution deadline must still enter leftover jobs so a queued
    // `queueMicrotask(() => { while (true) {} })` can be aborted in this turn
    // (do not delete the existing while(true) tests), but it must not keep
    // starting new short jobs without bound. This is a drain-boundary test,
    // not a change to the public time-limit API.
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return error.SkipZigTest;
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    try helpers.evalOk(id,
        \\globalThis.n = 0;
        \\setTimeout(function () {
        \\  const end = Date.now() + 40;
        \\  while (Date.now() < end) {}
        \\}, 0);
        \\setTimeout(function () {
        \\  var i = 0;
        \\  while (i < 10000) {
        \\    queueMicrotask(function () { globalThis.n = (globalThis.n || 0) + 1; });
        \\    i++;
        \\  }
        \\}, 0);
    );
    try testing.expect(c_api.jsbay_engine_set_execution_time_limit(id, 20));
    engine.runEventLoopOnce(id);
    // A second turn covers helpers that process only one due macrotask per call.
    engine.runEventLoopOnce(id);
    // Clear the limit before the probe eval so a leftover-expired interrupt cannot abort the read. expectEvalEquals captures n during eval, then processPendingJobs may drain any remaining short jobs after the value is already recorded.
    try testing.expect(c_api.jsbay_engine_set_execution_time_limit(id, 0));
    try helpers.expectEvalEquals(id, "String(globalThis.n < 100)", "true");
    try helpers.evalOk(id, "void 0;");
}

test "error observer: interrupt during a batch preserves unreported rejections" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var log = InterruptAfterFirstError{};
    const registered = c_api.jsbay_engine_set_error_observer(id, InterruptAfterFirstError.handler, &log);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    defer _ = c_api.jsbay_engine_set_error_observer(id, null, null);

    try helpers.evalOk(id, "setTimeout(function () { Promise.reject(1); Promise.reject(2); Promise.reject(3); }, 0);");
    engine.runEventLoopOnce(id);
    try testing.expectEqual(@as(u32, 1), log.count);
    try testing.expect(c_api.jsbay_engine_clear_interrupt(id));
    try helpers.evalOk(id, "void 0;");
    try testing.expectEqual(@as(u32, 3), log.count);
}

test "error observer: legacy interrupt does not hide the current typed event" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var typed = EventCount{};
    var legacy = LegacyInterruptAfterFirst{};
    const registered = c_api.jsbay_engine_set_error_observer(id, EventCount.handler, &typed);
    if (backend.active_backend == .jsc) {
        try testing.expectEqual(@as(c_int, 7), registered);
        return;
    }
    try testing.expectEqual(@as(c_int, 0), registered);
    defer _ = c_api.jsbay_engine_set_error_observer(id, null, null);
    try testing.expect(promise.setRejectionTracker(id, LegacyInterruptAfterFirst.handler, &legacy));
    defer _ = promise.setRejectionTracker(id, null, null);

    try helpers.evalOk(id, "setTimeout(function () { Promise.reject(1); Promise.reject(2); Promise.reject(3); }, 0);");
    engine.runEventLoopOnce(id);
    try testing.expectEqual(@as(u32, 1), typed.count);
    try testing.expectEqual(@as(u32, 1), legacy.count);
    try testing.expect(c_api.jsbay_engine_clear_interrupt(id));
    try helpers.evalOk(id, "void 0;");
    try testing.expectEqual(@as(u32, 3), typed.count);
    try testing.expectEqual(@as(u32, 3), legacy.count);
}

test "error observer: teardown-pending registration is rejected" {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    @import("../runtime/instance_map.zig").markTeardownPending(id);
    try testing.expectEqual(@as(c_int, 4), c_api.jsbay_engine_set_error_observer(id, ErrorLog.handler, null));
}

test "rejection: synchronous catch is not reported" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var log = RejectionLog{};
            if (!install(id, &log)) return;
            defer _ = promise.setRejectionTracker(id, null, null);

            try helpers.evalOk(id, "Promise.reject(new Error('sync-catch')).catch(function () {});");
            engine.runEventLoopOnce(id);
            try testing.expectEqual(@as(u32, 0), log.count);
            try helpers.expectEvalEquals(id, "1+1", "2");
        }
    }.run);
}

test "rejection: catch attached in the same microtask drain is not reported" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var log = RejectionLog{};
            if (!install(id, &log)) return;
            defer _ = promise.setRejectionTracker(id, null, null);

            try helpers.evalOk(id,
                \\var p = Promise.reject(new Error('micro'));
                \\Promise.resolve().then(function () { p.catch(function () {}); });
            );
            try testing.expectEqual(@as(u32, 0), log.count);
        }
    }.run);
}

test "rejection: unhandled rejection is reported once, then handled" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var log = RejectionLog{};
            if (!install(id, &log)) return;
            defer _ = promise.setRejectionTracker(id, null, null);

            try helpers.evalOk(id, "globalThis.__rej = Promise.reject(new Error('oops'));");
            try testing.expectEqual(@as(u32, 1), log.count);
            try testing.expect(!log.handled[0]);
            try testing.expect(std.mem.indexOf(u8, log.text(0), "oops") != null);

            var extra_drains: u32 = 0;
            while (extra_drains < 3) : (extra_drains += 1) engine.runEventLoopOnce(id);
            try testing.expectEqual(@as(u32, 1), log.count);

            try helpers.evalOk(id, "globalThis.__rej.catch(function () {});");
            try testing.expectEqual(@as(u32, 2), log.count);
            try testing.expect(log.handled[1]);
            try helpers.expectEvalEquals(id, "1+1", "2");
        }
    }.run);
}

test "rejection: replaced Error that throws does not break unhandled reporting" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var log = RejectionLog{};
            // JSC has no host rejection tracker. Skip the assertions; the test still has to compile on that backend.
            if (!install(id, &log)) return;
            defer _ = promise.setRejectionTracker(id, null, null);

            // `toString` calls the replaced Error while the host formats the unhandled reason. That throw must not assert or recurse.
            try helpers.evalOk(id,
                \\globalThis.Error = function () { throw "broken-error"; };
                \\globalThis.__rej = Promise.reject({
                \\  toString: function () { return new Error("during-report"); }
                \\});
            );
            engine.runEventLoopOnce(id);

            // The tracker may run once, or give up when `Error` throws. Either way the report must not recurse.
            try testing.expect(log.count <= 2);
            try helpers.expectEvalEquals(id, "1+1", "2");
        }
    }.run);
}

test "rejection: timer callback rejection is reported before teardown and tracker is clean after ID reuse" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    var first_instance_alive = true;
    defer if (first_instance_alive) {
        // Keep the callback userdata valid until the tracker is unregistered on failure paths. The success path intentionally destroys while the tracker is still installed.
        _ = promise.setRejectionTracker(id, null, null);
        engine.destroy(id);
    };

    var log = RejectionLog{};
    if (!install(id, &log)) return;

    try helpers.evalOk(
        id,
        "setTimeout(function () { Promise.reject(new Error('timer-rejection-marker')); }, 0);",
    );

    var attempts: u32 = 0;
    while (attempts < 200 and log.count == 0) : (attempts += 1) {
        engine.runEventLoopOnce(id);
        if (log.count == 0) io.sleepMs(5);
    }

    try testing.expectEqual(@as(u32, 1), log.count);
    // Keep draining after the first report so a duplicate notification cannot hide behind the loop's early-exit condition.
    var extra_drains: u32 = 0;
    while (extra_drains < 5) : (extra_drains += 1) {
        engine.runEventLoopOnce(id);
        io.sleepMs(1);
    }
    try testing.expectEqual(@as(u32, 1), log.count);
    try testing.expect(!log.handled[0]);
    try testing.expect(std.mem.indexOf(u8, log.text(0), "timer-rejection-marker") != null);

    // Do not unregister the tracker first: teardown must release it while its userdata is valid, after the timer callback has reported.
    engine.destroy(id);
    try testing.expect(engine.getContext(id) == null);
    first_instance_alive = false;

    try testing.expect(engine.create(id, .{}));
    defer {
        _ = promise.setRejectionTracker(id, null, null);
        engine.destroy(id);
    }

    var second_log = RejectionLog{};
    if (!install(id, &second_log)) return;
    try helpers.evalOk(id, "Promise.reject(new Error('reused-id-rejection-marker'));");

    try testing.expectEqual(@as(u32, 1), second_log.count);
    try testing.expect(!second_log.handled[0]);
    try testing.expect(std.mem.indexOf(u8, second_log.text(0), "reused-id-rejection-marker") != null);
    try testing.expectEqual(@as(u32, 1), log.count);
    try testing.expect(std.mem.indexOf(u8, log.text(0), "timer-rejection-marker") != null);
    try testing.expect(std.mem.indexOf(u8, log.text(0), "reused-id-rejection-marker") == null);
}

test "rejection: a timer callback that catches its own rejection reports nothing" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var log = RejectionLog{};
            if (!install(id, &log)) return;
            defer _ = promise.setRejectionTracker(id, null, null);

            try helpers.evalOk(id,
                \\globalThis.__timerRan = 0;
                \\globalThis.__caught = 0;
                \\setTimeout(function () {
                \\    globalThis.__timerRan = 1;
                \\    Promise.reject(new Error('timer-caught')).catch(function () { globalThis.__caught = 1; });
                \\}, 0);
            );

            // Keep draining past the point the callback has run, so a late notification cannot hide behind an early exit.
            var attempts: u32 = 0;
            while (attempts < 200) : (attempts += 1) {
                engine.runEventLoopOnce(id);
                const ran = try helpers.evalInt(id, "globalThis.__timerRan + globalThis.__caught");
                if (ran == 2) break;
                io.sleepMs(5);
            }
            try helpers.expectEvalEquals(id, "globalThis.__timerRan + ',' + globalThis.__caught", "1,1");
            var extra: u32 = 0;
            while (extra < 5) : (extra += 1) {
                engine.runEventLoopOnce(id);
                io.sleepMs(1);
            }
            try testing.expectEqual(@as(u32, 0), log.count);
            try helpers.expectEvalEquals(id, "1+1", "2");
        }
    }.run);
}

test "rejection tracker: application timers keep delays arguments and identity" {
    for ([_]bool{ false, true }) |typed| {
        const id = helpers.nextInstanceId();
        try testing.expect(c_api.jsbay_engine_create(id, null, null));
        defer c_api.jsbay_engine_destroy(id);
        try helpers.evalOk(id,
            \\globalThis.timerCalls = []; globalThis.timerHits = []; globalThis.timerCleared = [];
            \\globalThis.setTimeout = function (fn, delay) { timerCalls.push([fn, delay, Array.prototype.slice.call(arguments, 2)]); return 1073741824 + timerCalls.length; };
            \\globalThis.clearTimeout = function (id) { timerCleared.push(id); };
            \\globalThis.originalTimer = setTimeout; globalThis.originalClear = clearTimeout;
        );
        var legacy = RejectionLog{};
        var observer = EventCount{};
        if (typed) {
            const status = c_api.jsbay_engine_set_error_observer(id, EventCount.handler, &observer);
            if (backend.active_backend == .jsc) {
                try testing.expectEqual(@as(c_int, 7), status);
                continue;
            }
            try testing.expectEqual(@as(c_int, 0), status);
        } else if (!install(id, &legacy)) {
            try testing.expectEqual(backend.BackendType.jsc, backend.active_backend);
            continue;
        }
        try helpers.evalOk(id,
            \\function onUnhandled(a, b) { timerHits.push(String(a) + ':' + String(b)); }
            \\globalThis.firstTimer = setTimeout(onUnhandled.bind(null, 7), 100, 9);
            \\setTimeout(onUnhandled, 2000, 'two', 'args');
            \\Promise.reject('private-tracker');
        );
        try helpers.expectEvalEquals(id, "String(setTimeout === originalTimer && clearTimeout === originalClear)", "true");
        try helpers.expectEvalEquals(id, "String(timerCalls.length === 2 && timerHits.length === 0 && timerCalls[0][1] === 100 && timerCalls[1][1] === 2000)", "true");
        try helpers.expectEvalEquals(id, "String(timerCalls[0][2][0] === 9 && timerCalls[1][2].join(':') === 'two:args')", "true");
        try helpers.evalOk(id, "timerCalls.forEach(function (v) { v[0].apply(undefined, v[2]); }); clearTimeout(firstTimer);");
        try helpers.expectEvalEquals(id, "timerHits.join(',')", "7:9,two:args");
        try helpers.expectEvalEquals(id, "String(timerCleared[0] === firstTimer)", "true");
        try testing.expectEqual(@as(u32, 1), if (typed) observer.count else legacy.count);
    }
}
