//! Tests for the TSFN (thread-safe function) API (src/runtime/tsfn.zig).
//!
//! Both backends must pass. TSFN pins a JS callback and lets any thread enqueue a call against it; the JS thread drains the queue via `drainPending`.
//!
//! Coverage:
//!   1. Same-thread: acquire + call + drain dispatches the callback.
//! 2. Cross-thread: a worker thread enqueues N calls; main thread drains and observes all of them in order.
//!   3. Release while queue has pending entries: dropped, not dispatched.
//!   4. Invalid handle id: `call` returns false without crashing.
//!   5. Two handles on one instance: no crosstalk.

const std = @import("std");
const testing = std.testing;
const helpers = @import("test_helpers.zig");
const tsfn = @import("../runtime/tsfn.zig");
const dispatch = @import("../runtime/dispatch.zig");
const engine = @import("../engine.zig");
const backend = @import("../backend.zig");
const value = @import("../value/root.zig");
const weakcb = @import("../value/weakcb.zig");
const io = @import("../platform/io.zig");

const ActiveEngine = backend.ActiveEngine;

var release_from_microtask_handle: tsfn.TsfnHandle = .{ .id = 0 };
var release_from_microtask_count: usize = 0;
var repost_handle: tsfn.TsfnHandle = .{ .id = 0 };
var repost_count: usize = 0;

fn releaseFromMicrotask(_: i32, _: value.NativeArgs) value.NativeResult {
    tsfn.release(release_from_microtask_handle);
    release_from_microtask_count += 1;
    return .undefined_val;
}

fn repostFromCallback(_: i32, _: value.NativeArgs) value.NativeResult {
    if (repost_count == 0) {
        repost_count += 1;
        _ = tsfn.call(repost_handle, "again");
    }
    return .undefined_val;
}

/// Install a JS callback that appends each received payload to a global array. Returns the ActiveEngine.Value for the function (caller must pass it to `acquire`, which dups it; caller then frees the local).
fn installAccumulator(
    instance_id: i32,
    js_global_name: []const u8,
    accumulator_name: []const u8,
) !ActiveEngine.Value {
    const ctx = engine.getContext(instance_id) orelse return error.NoContext;

    // Make the accumulator and callback. Using setup+eval so the test doesn't have to thread QuickJS C-function pointers through JSC.
    var buf: [512]u8 = undefined;
    const src = try std.fmt.bufPrint(
        &buf,
        \\globalThis.{s} = [];
        \\globalThis.{s} = (payload) => {{ globalThis.{s}.push(payload); }};
    ,
        .{ accumulator_name, js_global_name, accumulator_name },
    );
    const res = engine.evalScript(instance_id, src, "<tsfn-test>");
    defer helpers.freeEvalResult(res);
    if (res.err != null) return error.JSException;

    // Retrieve the function value.
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);

    const name_z = try std.heap.c_allocator.dupeSentinel(u8, js_global_name, 0);
    defer std.heap.c_allocator.free(name_z);
    const func = ActiveEngine.getPropertyVal(ctx, global, name_z.ptr) orelse
        return error.CallbackMissing;
    return func;
}

/// Return the current length of `globalThis.<name>` as a plain integer.
fn accumulatorLen(instance_id: i32, name: []const u8) !i64 {
    var buf: [128]u8 = undefined;
    const expr = try std.fmt.bufPrint(&buf, "globalThis.{s}.length", .{name});
    return helpers.evalInt(instance_id, expr);
}

/// Read the accumulator entry at `idx` as a JS string.
fn accumulatorGet(
    allocator: std.mem.Allocator,
    instance_id: i32,
    name: []const u8,
    idx: usize,
) ![]u8 {
    var buf: [128]u8 = undefined;
    const expr = try std.fmt.bufPrint(&buf, "globalThis.{s}[{d}]", .{ name, idx });
    return helpers.evalString(allocator, instance_id, expr);
}

// ---------------------------------------------------------------------------
// 1. Same-thread: acquire + call + drainPending dispatches.
// ---------------------------------------------------------------------------

test "TSFN: same-thread acquire/call/drain delivers payload" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;

            const cb = try installAccumulator(id, "__tsfn_cb__", "__tsfn_log__");
            defer ActiveEngine.freeValue(ctx, cb);

            const h = tsfn.acquire(id, cb) orelse return error.AcquireFailed;
            defer tsfn.release(h);

            try testing.expect(tsfn.call(h, "hello-world"));
            try testing.expectEqual(@as(i64, 0), try accumulatorLen(id, "__tsfn_log__"));

            const dispatched = tsfn.drainPending(id);
            try testing.expectEqual(@as(usize, 1), dispatched);

            try testing.expectEqual(@as(i64, 1), try accumulatorLen(id, "__tsfn_log__"));
            const got = try accumulatorGet(std.testing.allocator, id, "__tsfn_log__", 0);
            defer std.testing.allocator.free(got);
            try testing.expectEqualStrings("hello-world", got);

            // Cleanup globals.
            try helpers.evalOk(id,
                \\delete globalThis.__tsfn_cb__;
                \\delete globalThis.__tsfn_log__;
            );
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 2. Cross-thread: worker enqueues N, join, drain on main thread.
// ---------------------------------------------------------------------------

const WorkerArgs = struct {
    handle: tsfn.TsfnHandle,
    count: usize,
    base_label: []const u8,
};

fn worker(args: WorkerArgs) void {
    var i: usize = 0;
    var buf: [64]u8 = undefined;
    while (i < args.count) : (i += 1) {
        const msg = std.fmt.bufPrint(&buf, "{s}-{d}", .{ args.base_label, i }) catch return;
        _ = tsfn.call(args.handle, msg);
    }
}

test "TSFN: cross-thread call enqueues and drain delivers in order" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;

            const cb = try installAccumulator(id, "__tsfn_cb2__", "__tsfn_log2__");
            defer ActiveEngine.freeValue(ctx, cb);

            const h = tsfn.acquire(id, cb) orelse return error.AcquireFailed;
            defer tsfn.release(h);

            const count: usize = 5;
            const thread = try std.Thread.spawn(.{}, worker, .{WorkerArgs{
                .handle = h,
                .count = count,
                .base_label = "msg",
            }});
            thread.join();

            // Nothing should have fired yet — dispatch happens on the JS thread via drainPending.
            try testing.expectEqual(@as(i64, 0), try accumulatorLen(id, "__tsfn_log2__"));

            const dispatched = tsfn.drainPending(id);
            try testing.expectEqual(count, dispatched);

            try testing.expectEqual(@as(i64, @intCast(count)), try accumulatorLen(id, "__tsfn_log2__"));

            var i: usize = 0;
            while (i < count) : (i += 1) {
                const got = try accumulatorGet(std.testing.allocator, id, "__tsfn_log2__", i);
                defer std.testing.allocator.free(got);
                var exp_buf: [64]u8 = undefined;
                const expected = try std.fmt.bufPrint(&exp_buf, "msg-{d}", .{i});
                try testing.expectEqualStrings(expected, got);
            }

            try helpers.evalOk(id,
                \\delete globalThis.__tsfn_cb2__;
                \\delete globalThis.__tsfn_log2__;
            );
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 3. Release drops pending, subsequent drain is a no-op for that handle.
// ---------------------------------------------------------------------------

test "TSFN: release while pending calls drops them" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;

            const cb = try installAccumulator(id, "__tsfn_cb3__", "__tsfn_log3__");
            defer ActiveEngine.freeValue(ctx, cb);

            const h = tsfn.acquire(id, cb) orelse return error.AcquireFailed;
            try testing.expect(tsfn.call(h, "A"));
            try testing.expect(tsfn.call(h, "B"));

            // Release BEFORE drain — both pending calls must be dropped.
            tsfn.release(h);

            const dispatched = tsfn.drainPending(id);
            try testing.expectEqual(@as(usize, 0), dispatched);
            try testing.expectEqual(@as(i64, 0), try accumulatorLen(id, "__tsfn_log3__"));

            // Call on a released handle returns false.
            try testing.expect(!tsfn.call(h, "C"));

            try helpers.evalOk(id,
                \\delete globalThis.__tsfn_cb3__;
                \\delete globalThis.__tsfn_log3__;
            );
        }
    }.run);
}

// ---------------------------------------------------------------------------
// 4. Invalid handle ids: no crash, `call` returns false.
// ---------------------------------------------------------------------------

test "TSFN: invalid handle id returns false" {
    // These do not require a live engine.
    try testing.expect(!tsfn.call(.{ .id = 0 }, "nope"));
    try testing.expect(!tsfn.call(.{ .id = std.math.maxInt(u64) }, "nope"));
    // Release of unknown handle is a no-op.
    tsfn.release(.{ .id = 0 });
    tsfn.release(.{ .id = std.math.maxInt(u64) });
}

test "TSFN: engine destroy releases unreleased handles" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const callback = try installAccumulator(id, "__tsfn_destroy_cb__", "__tsfn_destroy_log__");
    const handle = tsfn.acquire(id, callback) orelse return error.AcquireFailed;
    ActiveEngine.freeValue(ctx, callback);
    try testing.expect(tsfn.call(handle, "queued-before-destroy"));

    // No explicit release: destroy owns the final cleanup while the context is still live. A late foreign completion must be rejected afterwards.
    engine.destroy(id);
    try testing.expect(!tsfn.call(handle, "late"));

    // Reusing the numeric id must not let an old handle release or enqueue against the new context.
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    const new_ctx = engine.getContext(id) orelse return error.NoContext;
    const new_callback = try installAccumulator(id, "__tsfn_destroy_cb2__", "__tsfn_destroy_log2__");
    defer ActiveEngine.freeValue(new_ctx, new_callback);
    const new_handle = tsfn.acquire(id, new_callback) orelse return error.AcquireFailed;
    defer tsfn.release(new_handle);
    tsfn.release(handle);
    try testing.expect(tsfn.call(new_handle, "new"));
    try testing.expectEqual(@as(usize, 1), tsfn.drainPending(id));
    try testing.expectEqual(@as(i64, 1), try accumulatorLen(id, "__tsfn_destroy_log2__"));
}

const ConcurrentDestroyCaller = struct {
    handle: tsfn.TsfnHandle,
    started: *std.atomic.Value(bool),
    keep_calling: *std.atomic.Value(bool),

    fn run(self: @This()) void {
        self.started.store(true, .seq_cst);
        while (self.keep_calling.load(.seq_cst)) _ = tsfn.call(self.handle, "race");
    }
};

test "TSFN: foreign calls racing destroy are rejected after teardown" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const callback = try installAccumulator(id, "__tsfn_race_cb__", "__tsfn_race_log__");
    const handle = tsfn.acquire(id, callback) orelse return error.AcquireFailed;
    ActiveEngine.freeValue(ctx, callback);

    var started = std.atomic.Value(bool).init(false);
    var keep_calling = std.atomic.Value(bool).init(true);
    const caller_thread = try std.Thread.spawn(.{}, ConcurrentDestroyCaller.run, .{ConcurrentDestroyCaller{
        .handle = handle,
        .started = &started,
        .keep_calling = &keep_calling,
    }});
    const deadline = io.monotonicMilliseconds() + 1_000;
    while (!started.load(.seq_cst)) {
        if (io.monotonicMilliseconds() >= deadline) return error.WorkerDidNotStart;
        std.Thread.yield() catch {};
    }
    engine.destroy(id);
    keep_calling.store(false, .seq_cst);
    caller_thread.join();
    try testing.expect(!tsfn.call(handle, "late"));
}

const FinalizerAcquireProbe = struct {
    instance_id: i32,
    callback: ActiveEngine.Value,
    called: std.atomic.Value(bool) = .init(false),
    rejected: std.atomic.Value(bool) = .init(false),

    fn finalize(raw: ?*anyopaque, destroying: bool) callconv(.c) void {
        const self: *FinalizerAcquireProbe = @ptrCast(@alignCast(raw.?));
        self.called.store(true, .seq_cst);
        if (destroying) self.rejected.store(tsfn.acquire(self.instance_id, self.callback) == null, .seq_cst);
    }
};

test "TSFN: destroy finalizer cannot acquire a new handle" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const callback = try installAccumulator(id, "__tsfn_finalizer_cb__", "__tsfn_finalizer_log__");
    // The callback remains a raw VM value only until destroy invokes the finalizer; acquire must reject before dereferencing it.
    var probe = FinalizerAcquireProbe{ .instance_id = id, .callback = callback };
    try helpers.evalOk(id, "globalThis.__tsfn_finalizer_target__ = {};");
    const global = ActiveEngine.getGlobalObject(ctx);
    const target = ActiveEngine.getPropertyVal(ctx, global, "__tsfn_finalizer_target__") orelse return error.NoTarget;
    try testing.expect(weakcb.attachDestroyingFinalizer(id, target, &probe, FinalizerAcquireProbe.finalize));
    ActiveEngine.freeValue(ctx, target);
    ActiveEngine.freeValue(ctx, global);
    // `probe.callback` is intentionally only an opaque stale bit-pattern. The finalizer path must reject before looking at it, while this balances the caller-owned value returned by installAccumulator.
    ActiveEngine.freeValue(ctx, callback);
    engine.destroy(id);
    try testing.expect(probe.called.load(.seq_cst));
    try testing.expect(probe.rejected.load(.seq_cst));
}

// ---------------------------------------------------------------------------
// 5. Two handles on one instance — independent queues, no crosstalk.
// ---------------------------------------------------------------------------

test "TSFN: two handles on one instance route independently" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;

            const cb_a = try installAccumulator(id, "__tsfn_a_cb__", "__tsfn_a_log__");
            defer ActiveEngine.freeValue(ctx, cb_a);
            const cb_b = try installAccumulator(id, "__tsfn_b_cb__", "__tsfn_b_log__");
            defer ActiveEngine.freeValue(ctx, cb_b);

            const ha = tsfn.acquire(id, cb_a) orelse return error.AcquireA;
            defer tsfn.release(ha);
            const hb = tsfn.acquire(id, cb_b) orelse return error.AcquireB;
            defer tsfn.release(hb);

            try testing.expect(tsfn.call(ha, "to-a-1"));
            try testing.expect(tsfn.call(hb, "to-b-1"));
            try testing.expect(tsfn.call(ha, "to-a-2"));

            // Each owner tick starts one TSFN callback, while preserving the enqueue order across handles.
            try testing.expectEqual(@as(usize, 1), dispatch.tickInstance(id));
            try testing.expectEqual(@as(usize, 1), dispatch.tickInstance(id));
            try testing.expectEqual(@as(usize, 1), dispatch.tickInstance(id));

            try testing.expectEqual(@as(i64, 2), try accumulatorLen(id, "__tsfn_a_log__"));
            try testing.expectEqual(@as(i64, 1), try accumulatorLen(id, "__tsfn_b_log__"));

            const a0 = try accumulatorGet(std.testing.allocator, id, "__tsfn_a_log__", 0);
            defer std.testing.allocator.free(a0);
            try testing.expectEqualStrings("to-a-1", a0);

            const a1 = try accumulatorGet(std.testing.allocator, id, "__tsfn_a_log__", 1);
            defer std.testing.allocator.free(a1);
            try testing.expectEqualStrings("to-a-2", a1);

            const b0 = try accumulatorGet(std.testing.allocator, id, "__tsfn_b_log__", 0);
            defer std.testing.allocator.free(b0);
            try testing.expectEqualStrings("to-b-1", b0);

            try helpers.evalOk(id,
                \\delete globalThis.__tsfn_a_cb__;
                \\delete globalThis.__tsfn_a_log__;
                \\delete globalThis.__tsfn_b_cb__;
                \\delete globalThis.__tsfn_b_log__;
            );
        }
    }.run);
}

test "TSFN: explicit drain preserves enqueue order across handles" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            try helpers.evalOk(id,
                \\globalThis.__tsfn_bulk_trace__ = [];
                \\globalThis.__tsfn_bulk_a__ = () => __tsfn_bulk_trace__.push('A');
                \\globalThis.__tsfn_bulk_b__ = () => __tsfn_bulk_trace__.push('B');
            );
            const ctx = engine.getContext(id) orelse return error.NoContext;
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);
            const a_name: [:0]const u8 = "__tsfn_bulk_a__";
            const b_name: [:0]const u8 = "__tsfn_bulk_b__";
            const a_callback = ActiveEngine.getPropertyVal(ctx, global, a_name.ptr) orelse return error.CallbackMissing;
            defer ActiveEngine.freeValue(ctx, a_callback);
            const b_callback = ActiveEngine.getPropertyVal(ctx, global, b_name.ptr) orelse return error.CallbackMissing;
            defer ActiveEngine.freeValue(ctx, b_callback);
            const a = tsfn.acquire(id, a_callback) orelse return error.AcquireA;
            defer tsfn.release(a);
            const b = tsfn.acquire(id, b_callback) orelse return error.AcquireB;
            defer tsfn.release(b);
            try testing.expect(tsfn.call(b, "first"));
            try testing.expect(tsfn.call(a, "second"));
            try testing.expectEqual(@as(usize, 2), tsfn.drainPending(id));
            try helpers.expectEvalEquals(id, "__tsfn_bulk_trace__.join('')", "BA");
        }
    }.run);
}

test "TSFN: explicit drain stops at calls pending when it started" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            repost_handle = .{ .id = 0 };
            repost_count = 0;
            value.registerFunction(id, null, "__tsfn_repost__", &repostFromCallback);
            try helpers.evalOk(id,
                \\globalThis.__tsfn_repost_log__ = [];
                \\globalThis.__tsfn_repost_cb__ = (payload) => {
                \\  __tsfn_repost_log__.push(payload);
                \\  if (payload === 'first') __tsfn_repost__();
                \\};
            );
            const ctx = engine.getContext(id) orelse return error.NoContext;
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);
            const name: [:0]const u8 = "__tsfn_repost_cb__";
            const callback = ActiveEngine.getPropertyVal(ctx, global, name.ptr) orelse return error.CallbackMissing;
            defer ActiveEngine.freeValue(ctx, callback);
            const handle = tsfn.acquire(id, callback) orelse return error.AcquireFailed;
            defer tsfn.release(handle);
            repost_handle = handle;
            try testing.expect(tsfn.call(handle, "first"));
            try testing.expectEqual(@as(usize, 1), tsfn.drainPending(id));
            try helpers.expectEvalEquals(id, "__tsfn_repost_log__.join(',')", "first");
            try testing.expectEqual(@as(usize, 1), tsfn.drainPending(id));
            try helpers.expectEvalEquals(id, "__tsfn_repost_log__.join(',')", "first,again");
        }
    }.run);
}

test "TSFN: a callback microtask can release a later snapshot handle" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;
            release_from_microtask_handle = .{ .id = 0 };
            release_from_microtask_count = 0;
            value.registerFunction(id, null, "__tsfn_release_b__", &releaseFromMicrotask);

            try helpers.evalOk(id,
                \\globalThis.__tsfn_release_log__ = [];
                \\globalThis.__tsfn_a__ = (payload) => {
                \\  __tsfn_release_log__.push('A:' + payload);
                \\  Promise.resolve().then(() => __tsfn_release_b__());
                \\};
                \\globalThis.__tsfn_b__ = (payload) => __tsfn_release_log__.push('B:' + payload);
            );
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);
            const a_name: [:0]const u8 = "__tsfn_a__";
            const b_name: [:0]const u8 = "__tsfn_b__";
            const a_callback = ActiveEngine.getPropertyVal(ctx, global, a_name.ptr) orelse return error.CallbackMissing;
            const a = tsfn.acquire(id, a_callback) orelse {
                ActiveEngine.freeValue(ctx, a_callback);
                return error.AcquireA;
            };
            ActiveEngine.freeValue(ctx, a_callback);
            defer tsfn.release(a);
            const b_callback = ActiveEngine.getPropertyVal(ctx, global, b_name.ptr) orelse return error.CallbackMissing;
            const b = tsfn.acquire(id, b_callback) orelse {
                ActiveEngine.freeValue(ctx, b_callback);
                return error.AcquireB;
            };
            ActiveEngine.freeValue(ctx, b_callback);
            defer tsfn.release(b);
            release_from_microtask_handle = b;

            try helpers.evalOk(id,
                \\delete globalThis.__tsfn_a__;
                \\delete globalThis.__tsfn_b__;
            );
            try testing.expect(tsfn.call(a, "one"));
            try testing.expect(tsfn.call(b, "two"));
            try testing.expectEqual(@as(usize, 1), tsfn.drainPending(id));
            try testing.expectEqual(@as(usize, 1), release_from_microtask_count);
            try testing.expect(!tsfn.call(b, "late"));
            try helpers.expectEvalEquals(id, "__tsfn_release_log__.join(',')", "A:one");
            try helpers.evalOk(id,
                \\delete globalThis.__tsfn_release_log__;
                \\delete globalThis.__tsfn_release_b__;
            );
        }
    }.run);
}

test "TSFN: a callback microtask can release itself with more queued calls" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;
            release_from_microtask_handle = .{ .id = 0 };
            release_from_microtask_count = 0;
            value.registerFunction(id, null, "__tsfn_release_self__", &releaseFromMicrotask);

            try helpers.evalOk(id,
                \\globalThis.__tsfn_self_log__ = [];
                \\globalThis.__tsfn_self__ = (payload) => {
                \\  __tsfn_self_log__.push(payload);
                \\  Promise.resolve().then(() => __tsfn_release_self__());
                \\};
            );
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);
            const callback_name: [:0]const u8 = "__tsfn_self__";
            const callback = ActiveEngine.getPropertyVal(ctx, global, callback_name.ptr) orelse return error.CallbackMissing;
            const handle = tsfn.acquire(id, callback) orelse {
                ActiveEngine.freeValue(ctx, callback);
                return error.AcquireFailed;
            };
            ActiveEngine.freeValue(ctx, callback);
            defer tsfn.release(handle);
            release_from_microtask_handle = handle;
            try helpers.evalOk(id, "delete globalThis.__tsfn_self__;");

            try testing.expect(tsfn.call(handle, "first"));
            try testing.expect(tsfn.call(handle, "second"));
            try testing.expectEqual(@as(usize, 1), tsfn.drainPending(id));
            try testing.expectEqual(@as(usize, 1), release_from_microtask_count);
            try testing.expect(!tsfn.call(handle, "late"));
            try helpers.expectEvalEquals(id, "__tsfn_self_log__.join(',')", "first");
            try helpers.evalOk(id,
                \\delete globalThis.__tsfn_self_log__;
                \\delete globalThis.__tsfn_release_self__;
            );
        }
    }.run);
}

// ---------------------------------------------------------------------------
// Releasing a handle with a partially consumed queue performs no allocation.
// ---------------------------------------------------------------------------

test "TSFN: release with partially consumed queue allocates nothing" {
    var counting = std.testing.FailingAllocator.init(std.heap.c_allocator, .{ .fail_index = std.math.maxInt(usize) });
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = counting.allocator() }));
    defer engine.destroy(id);

    const ctx = engine.getContext(id) orelse return error.NoContext;
    const cb = try installAccumulator(id, "__tsfn_oom_cb__", "__tsfn_oom_log__");
    defer ActiveEngine.freeValue(ctx, cb);

    const h = tsfn.acquire(id, cb) orelse return error.AcquireFailed;
    try testing.expect(tsfn.call(h, "one"));
    try testing.expect(tsfn.call(h, "two"));
    try testing.expect(tsfn.call(h, "three"));
    try testing.expect(tsfn.runOne(id));
    try testing.expectEqual(@as(i64, 1), try accumulatorLen(id, "__tsfn_oom_log__"));

    const allocations_before = counting.alloc_index;
    tsfn.release(h);
    try testing.expectEqual(allocations_before, counting.alloc_index);
    try testing.expect(!tsfn.call(h, "late"));
    try testing.expectEqual(@as(usize, 0), tsfn.drainPending(id));
    try testing.expectEqual(@as(i64, 1), try accumulatorLen(id, "__tsfn_oom_log__"));

    try helpers.evalOk(id,
        \\delete globalThis.__tsfn_oom_cb__;
        \\delete globalThis.__tsfn_oom_log__;
    );
}

const CopyBarrier = struct {
    const sync = @import("wake_loop");
    mutex: sync.Mutex = .{},
    changed: sync.Condition = .init,
    entered: bool = false,
    proceed: bool = false,
    timed_out: bool = false,
    copy_address: std.atomic.Value(usize) = .init(0),
    const payload = "paused payload";
    fn deinit(self: *CopyBarrier) void {
        self.changed.deinit();
        self.mutex.deinit();
    }

    fn pause(raw: ?*anyopaque) void {
        const self: *CopyBarrier = @ptrCast(@alignCast(raw.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.entered = true;
        self.changed.broadcast();
        while (!self.proceed) {
            if (self.changed.waitTimeout(&self.mutex, 3000) == .timed_out) {
                self.timed_out = true;
                return;
            }
        }
    }

    fn waitForPause(self: *CopyBarrier) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.entered) {
            if (self.changed.waitTimeout(&self.mutex, 3000) == .timed_out) return error.ProducerDidNotPause;
        }
    }

    fn allow(raw: ?*anyopaque) void {
        const self: *CopyBarrier = @ptrCast(@alignCast(raw.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.proceed = true;
        self.changed.broadcast();
    }

    fn allocator(self: *CopyBarrier) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *CopyBarrier = @ptrCast(@alignCast(raw));
        const ptr = std.heap.c_allocator.rawAlloc(len, alignment, ret) orelse return null;
        if (Producer.copying and len == payload.len and alignment == .@"1") {
            self.copy_address.store(@intFromPtr(ptr), .release);
            pause(self);
        }
        return ptr;
    }

    fn free(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *CopyBarrier = @ptrCast(@alignCast(raw));
        const is_copy = @intFromPtr(bytes.ptr) == self.copy_address.load(.acquire);
        std.heap.c_allocator.rawFree(bytes, alignment, ret);
        if (is_copy) self.copy_address.store(0, .release);
    }
};

const Producer = struct {
    threadlocal var copying = false;
    handle: tsfn.TsfnHandle,
    accepted: bool = false,

    fn run(self: *Producer) void {
        copying = true;
        defer copying = false;
        self.accepted = tsfn.call(self.handle, CopyBarrier.payload);
    }
};

fn acquireAccumulator(id: i32) !tsfn.TsfnHandle {
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const cb = try installAccumulator(id, "__tsfn_copy_cb__", "__tsfn_copy_log__");
    defer ActiveEngine.freeValue(ctx, cb);
    return tsfn.acquire(id, cb) orelse error.AcquireFailed;
}

test "TSFN: paused payload copy allows another handle to commit first" {
    var barrier: CopyBarrier = .{};
    defer barrier.deinit();
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = barrier.allocator() }));
    defer engine.destroy(id);
    const a = try acquireAccumulator(id);
    const b = try acquireAccumulator(id);
    var producer: Producer = .{ .handle = a };
    {
        const thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
        defer thread.join();
        defer CopyBarrier.allow(&barrier);
        try barrier.waitForPause();
        try testing.expect(tsfn.call(b, "first"));
    }
    try testing.expect(!barrier.timed_out);
    try testing.expect(producer.accepted);
    try testing.expectEqual(@as(usize, 2), tsfn.drainPending(id));
    try helpers.expectEvalEquals(id, "__tsfn_copy_log__.join(',')", "first,paused payload");
}

fn checkReleaseDuringCopy(comptime destroy: bool) !void {
    var barrier: CopyBarrier = .{};
    defer barrier.deinit();
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = barrier.allocator(), .resource_limits = .{ .max_pending_calls = 1 } }));
    var live = true;
    defer if (live) engine.destroy(id);
    const handle = try acquireAccumulator(id);
    const other = try acquireAccumulator(id);
    var producer: Producer = .{ .handle = handle };
    tsfn.test_only.context = &barrier;
    tsfn.test_only.on_wait = CopyBarrier.allow;
    defer {
        tsfn.test_only.on_wait = null;
        tsfn.test_only.context = null;
    }
    {
        const thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
        defer thread.join();
        defer CopyBarrier.allow(&barrier);
        try barrier.waitForPause();
        try testing.expect(!tsfn.call(other, "over budget"));
        if (destroy) {
            engine.destroy(id);
            live = false;
        } else {
            tsfn.release(handle);
        }
        // The allocator must already have received the rollback free when teardown returns.
        try testing.expectEqual(@as(usize, 0), barrier.copy_address.load(.acquire));
        try testing.expect(barrier.proceed);
    }
    try testing.expect(!barrier.timed_out);
    try testing.expect(!producer.accepted);
    try testing.expect(!tsfn.call(handle, "late"));
    if (destroy) {
        try testing.expect(!tsfn.call(other, "late"));
    } else {
        try testing.expect(tsfn.call(other, "reclaimed"));
    }
}

test "TSFN: release waits for a paused producer to return its copy and budget" {
    try checkReleaseDuringCopy(false);
}

test "TSFN: destroy waits for a paused producer before retiring the instance allocator" {
    try checkReleaseDuringCopy(true);
}

const ReleaseDestroyRace = struct {
    const admission = @import("../runtime/owner_admission.zig");
    id: i32,
    state: *admission.InstanceThreadState,
    copy: CopyBarrier = .{},
    start_destroy: CopyBarrier = .{},
    release_done: CopyBarrier = .{},
    destroy_waited: bool = false,
    copy_freed_at_destroy: bool = false,

    fn destroy(self: *ReleaseDestroyRace) void {
        CopyBarrier.pause(&self.start_destroy);
        engine.destroy(self.id);
        self.copy_freed_at_destroy = self.copy.copy_address.load(.acquire) == 0;
    }

    fn beforeDrain(raw: ?*anyopaque) void {
        const self: *ReleaseDestroyRace = @ptrCast(@alignCast(raw.?));
        self.destroy_waited = self.state.refs.load(.seq_cst) != 0;
        CopyBarrier.allow(&self.copy);
        // Keep the allocator alive even when the regression leaves teardown without a lease to wait for.
        if (!self.destroy_waited) CopyBarrier.pause(&self.release_done);
    }
};

test "TSFN: foreign destroy waits for owner release and a paused producer" {
    const admission = ReleaseDestroyRace.admission;
    const id = helpers.nextInstanceId();
    var race: ReleaseDestroyRace = .{ .id = id, .state = undefined };
    defer race.copy.deinit();
    defer race.start_destroy.deinit();
    defer race.release_done.deinit();
    try testing.expect(engine.create(id, .{ .allocator = race.copy.allocator() }));
    defer engine.destroy(id);
    const handle = try acquireAccumulator(id);
    race.state = admission.threadStateForFastPath(id) orelse return error.MissingState;
    try testing.expect(admission.setRefsDrainHookForTesting(id, ReleaseDestroyRace.beforeDrain, &race));
    tsfn.test_only.context = &race.start_destroy;
    tsfn.test_only.on_wait = CopyBarrier.allow;
    defer {
        tsfn.test_only.on_wait = null;
        tsfn.test_only.context = null;
    }

    var producer: Producer = .{ .handle = handle };
    {
        const caller = try std.Thread.spawn(.{}, Producer.run, .{&producer});
        defer caller.join();
        defer CopyBarrier.allow(&race.copy);
        try race.copy.waitForPause();
        const destroyer = try std.Thread.spawn(.{}, ReleaseDestroyRace.destroy, .{&race});
        defer destroyer.join();
        defer CopyBarrier.allow(&race.start_destroy);
        tsfn.release(handle);
        CopyBarrier.allow(&race.release_done);
    }
    try testing.expect(!race.copy.timed_out and !race.start_destroy.timed_out and !race.release_done.timed_out);
    try testing.expect(race.destroy_waited);
    try testing.expect(race.copy_freed_at_destroy);
    try testing.expect(!producer.accepted);
    try testing.expect(engine.getContext(id) == null);
}

test "TSFN: failed string conversion drops the payload and permits the next call" {
    if (comptime backend.active_backend != .quickjs_ng and backend.active_backend != .jsc) return error.SkipZigTest;
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .resource_limits = .{ .max_pending_calls = 1 } }));
    defer engine.destroy(id);
    const handle = try acquireAccumulator(id);
    try testing.expect(tsfn.call(handle, "discard"));
    if (comptime backend.active_backend == .quickjs_ng) {
        const qjs = backend.ActiveEngineModule.qjs;
        const rt = engine.getRuntime(id) orelse return error.NoRuntime;
        qjs.JS_SetMemoryLimit(rt, 1);
        defer qjs.JS_SetMemoryLimit(rt, std.math.maxInt(usize));
        try testing.expect(tsfn.runOne(id));
        try testing.expect(!qjs.JS_HasException(engine.getContext(id).?));
    } else {
        @import("../backend/jsc/common.zig").failNextTypedStringForTesting();
        try testing.expect(tsfn.runOne(id));
    }
    try testing.expect(tsfn.call(handle, "next"));
    try testing.expectEqual(@as(usize, 1), tsfn.drainPending(id));
    try helpers.expectEvalEquals(id, "__tsfn_copy_log__.join(',')", "next");
}

test "TSFN: a delayed wake cannot notify a replacement instance" {
    const host_wake = @import("js_event_loop").host_wake;
    const Counter = struct {
        fn wake(_: c_int, raw: ?*anyopaque) callconv(.c) void {
            const count: *std.atomic.Value(usize) = @ptrCast(@alignCast(raw.?));
            _ = count.fetchAdd(1, .seq_cst);
        }
    };
    var count = std.atomic.Value(usize).init(0);
    var barrier: CopyBarrier = .{};
    defer barrier.deinit();
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    var live = true;
    defer if (live) engine.destroy(id);
    const handle = try acquireAccumulator(id);
    var producer: Producer = .{ .handle = handle };
    tsfn.test_only.context = &barrier;
    tsfn.test_only.before_wake = CopyBarrier.pause;
    defer {
        tsfn.test_only.before_wake = null;
        tsfn.test_only.context = null;
    }
    {
        const thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
        defer thread.join();
        defer CopyBarrier.allow(&barrier);
        try barrier.waitForPause();
        engine.destroy(id);
        live = false;
        try testing.expect(engine.create(id, .{}));
        live = true;
        try host_wake.set(id, Counter.wake, &count);
        try testing.expectEqual(@as(usize, 1), count.load(.seq_cst));
    }
    try testing.expect(!barrier.timed_out);
    try testing.expect(producer.accepted);
    try testing.expectEqual(@as(usize, 1), count.load(.seq_cst));
    tsfn.test_only.before_wake = null;
    try testing.expect(tsfn.call(try acquireAccumulator(id), "current"));
    try testing.expectEqual(@as(usize, 2), count.load(.seq_cst));
}

test "TSFN: bulk release drops partially consumed queues without allocation or affecting other instances" {
    var counting = std.testing.FailingAllocator.init(std.heap.c_allocator, .{});
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = counting.allocator() }));
    defer engine.destroy(id);
    const other_id = helpers.nextInstanceId();
    try testing.expect(engine.create(other_id, .{}));
    defer engine.destroy(other_id);
    const other = try acquireAccumulator(other_id);
    const handle = try acquireAccumulator(id);
    try testing.expect(tsfn.call(handle, "first"));
    try testing.expect(tsfn.call(handle, "unread"));
    try testing.expect(tsfn.runOne(id));
    var handles: [32]tsfn.TsfnHandle = undefined;
    for (&handles) |*h| {
        h.* = try acquireAccumulator(id);
        try testing.expect(tsfn.call(h.*, "queued"));
    }

    const allocations_before = counting.alloc_index;
    tsfn.releaseAllForInstance(id);
    try testing.expectEqual(allocations_before, counting.alloc_index);
    try testing.expect(!tsfn.call(handle, "late"));
    for (handles) |h| try testing.expect(!tsfn.call(h, "late"));
    try testing.expect(!tsfn.hasPending(id));
    try testing.expect(tsfn.call(other, "live"));
    try testing.expectEqual(@as(usize, 1), tsfn.drainPending(other_id));
}
