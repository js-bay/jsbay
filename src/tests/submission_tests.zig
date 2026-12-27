const std = @import("std");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const dispatch = @import("../runtime/dispatch.zig");
const submission = @import("../runtime/submission.zig");
const helpers = @import("test_helpers.zig");
const EvalResult = @import("../types.zig").EvalResult;

test "submission: eval cleanup releases the result independently of error ownership" {
    const allocator = std.testing.allocator;
    const result = EvalResult{
        .result = try allocator.dupe(u8, "value"),
        .err = "static error",
        .err_is_heap = false,
    };
    result.deinit(allocator);
}

test "submission: eval cleanup releases heap errors and accepts empty strings" {
    const allocator = std.testing.allocator;
    const failure = EvalResult{ .err = try allocator.dupe(u8, "exception") };
    failure.deinit(allocator);

    const empty = EvalResult{ .result = "", .err = "" };
    empty.deinit(allocator);
}

test "submission: exception copy OOM preserves exception status without a message" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    const token = dispatch.captureInstanceToken(helpers.internalId(id)) orelse return error.MissingToken;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 3 });
    var probe = struct {
        calls: usize = 0,
        status: submission.Status = .completed,
        empty: bool = false,

        fn record(_: u64, status: submission.Status, bytes: ?[*]const u8, len: usize, user_data: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(user_data orelse unreachable));
            self.calls += 1;
            self.status = status;
            self.empty = bytes == null and len == 0;
        }
    }{};

    try submission.postScriptCheckedWithAllocator(failing.allocator(), helpers.internalId(id), token.generation, "throw 'failure'", "submission.js", @TypeOf(probe).record, &probe);
    try std.testing.expect(dispatch.tickInstance(helpers.internalId(id)) >= 1);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(submission.Status.exception, probe.status);
    try std.testing.expect(probe.empty);
}

test "submission: cancelled work does not invoke its host side effect" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    const token = dispatch.captureInstanceToken(helpers.internalId(id)) orelse return error.MissingToken;
    var side_effects: usize = 0;
    const SideEffect = struct {
        fn call(_: u64, user_data: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
            const count: *usize = @ptrCast(@alignCast(user_data orelse unreachable));
            count.* += 1;
            out_value.* = 0xFFFA000000000000;
            out_exception.* = 0;
            return 0;
        }
    };
    var binding: u64 = 0;
    var exception: u64 = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_local(id, .{ .data = "submissionSideEffect", .len = 20 }, SideEffect.call, @ptrCast(&side_effects), null, &binding, &exception));
    defer _ = c_api.jsbay_value_release(binding);
    var probe = struct {
        calls: usize = 0,
        status: submission.Status = .completed,

        fn record(_: u64, status: submission.Status, _: ?[*]const u8, _: usize, user_data: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(user_data orelse unreachable));
            self.calls += 1;
            self.status = status;
        }
    }{};
    try std.testing.expect(submission.postScript(helpers.internalId(id), token.generation, "submissionSideEffect()", "<cancelled-submission>", @TypeOf(probe).record, @ptrCast(&probe)));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_cancel(id));
    try std.testing.expect(dispatch.tickInstance(helpers.internalId(id)) >= 1);
    try std.testing.expectEqual(@as(usize, 0), side_effects);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(submission.Status.cancelled, probe.status);
}

fn countCallback(_: u64, _: submission.Status, _: ?[*]const u8, _: usize, user_data: ?*anyopaque) callconv(.c) void {
    const count: *usize = @ptrCast(@alignCast(user_data orelse unreachable));
    count.* += 1;
}

test "submission: public C API accepts primary and rejects stale generation" {
    const id = try helpers.createHandle();
    var snapshot: c_api.InstanceSnapshotC = undefined;
    snapshot.struct_size = @sizeOf(c_api.InstanceSnapshotC);
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_snapshot(id, &snapshot));
    var callbacks: usize = 0;
    const source = "globalThis.publicSubmit = true";
    const filename = "public-submit.js";
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_post_script(id, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, countCallback, @ptrCast(&callbacks)));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_post_fence(id, false, countCallback, @ptrCast(&callbacks)));
    try std.testing.expect(dispatch.tickInstance(helpers.internalId(id)) >= 1);
    try std.testing.expect(dispatch.tickInstance(helpers.internalId(id)) >= 1);
    try std.testing.expectEqual(@as(usize, 2), callbacks);
    _ = c_api.jsbay_engine_destroy(id);

    const id_new = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id_new);
    try std.testing.expect(c_api.jsbay_engine_post_script(id, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, countCallback, @ptrCast(&callbacks)) != 0);
    try std.testing.expect(c_api.jsbay_engine_post_fence(id, false, countCallback, @ptrCast(&callbacks)) != 0);
    try std.testing.expectEqual(@as(usize, 2), callbacks);
}

test "submission: stale generation rejects script, sealing fence and GC before allocation" {
    const instance_id: i32 = 58_317;
    const stale = engine.createGeneration(instance_id, .{}) orelse return error.CreateFailed;
    engine.destroy(instance_id);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    try std.testing.expect(engine.create(instance_id, .{ .allocator = failing.allocator() }));
    defer engine.destroy(instance_id);
    var callbacks: usize = 0;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.QueueRejected, submission.postScriptChecked(instance_id, stale, "1", "stale.js", countCallback, &callbacks));
    try std.testing.expectError(error.QueueRejected, submission.postFenceChecked(instance_id, stale, true, countCallback, &callbacks));
    try std.testing.expectError(error.StaleGeneration, submission.postGc(instance_id, stale));
    try std.testing.expect(!failing.has_induced_failure);
    engine.runEventLoopOnce(instance_id);
    try std.testing.expectEqual(@as(usize, 0), callbacks);
}

test "submission: destroy caller completes queued work on its own thread" {
    const id = try helpers.createHandle();
    const Probe = struct {
        callbacks: usize = 0,
        callback_thread_id: u64 = 0,
        destroy_thread_id: u64 = 0,
        cancelled: usize = 0,

        fn complete(_: u64, status: submission.Status, _: ?[*]const u8, _: usize, user_data: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(user_data orelse unreachable));
            self.callbacks += 1;
            self.callback_thread_id = @intCast(std.Thread.getCurrentId());
            if (status == .cancelled) self.cancelled += 1;
        }

        fn destroy(self: *@This(), instance_id: u64) void {
            self.destroy_thread_id = @intCast(std.Thread.getCurrentId());
            _ = c_api.jsbay_engine_destroy(instance_id);
        }
    };
    var probe = Probe{};
    const source = "globalThis.mustNotRun = true";
    const filename = "destroy-cancel.js";
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_post_script(id, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, Probe.complete, @ptrCast(&probe)));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_post_fence(id, false, Probe.complete, @ptrCast(&probe)));

    const owner_thread_id: u64 = @intCast(std.Thread.getCurrentId());
    const worker = try std.Thread.spawn(.{}, Probe.destroy, .{ &probe, id });
    worker.join();

    try std.testing.expectEqual(@as(usize, 2), probe.callbacks);
    try std.testing.expectEqual(@as(usize, 2), probe.cancelled);
    try std.testing.expectEqual(probe.destroy_thread_id, probe.callback_thread_id);
    try std.testing.expect(probe.destroy_thread_id != owner_thread_id);
}

test "submission: empty throws remain failures" {
    try expectThrowDiagnostic("throw ''");
}

test "submission: surrogate throws have UTF-8 diagnostics" {
    try expectThrowDiagnostic("throw '\\uD800'");
    try expectThrowDiagnostic("throw new Error('\\uD800')");
    try expectThrowDiagnostic("const failure = new Error('message'); failure.stack = '\\uD800'; throw failure;");
}

fn expectThrowDiagnostic(source: []const u8) !void {
    {
        var options = c_api.EngineOptionsC{ .struct_size = @sizeOf(c_api.EngineOptionsC) };
        const id = try helpers.createHandleWithOptions(&options);
        defer _ = c_api.jsbay_engine_destroy(id);
        const token = dispatch.captureInstanceToken(helpers.internalId(id)) orelse return error.MissingToken;
        var probe = struct {
            calls: usize = 0,
            status: submission.Status = .completed,
            valid_utf8: bool = false,
            has_message: bool = false,
            fn record(_: u64, status: submission.Status, bytes: ?[*]const u8, length: usize, user_data: ?*anyopaque) callconv(.c) void {
                const self: *@This() = @ptrCast(@alignCast(user_data orelse unreachable));
                self.calls += 1;
                self.status = status;
                self.has_message = length > 0;
                self.valid_utf8 = if (bytes) |ptr| std.unicode.utf8ValidateSlice(ptr[0..length]) else false;
            }
        }{};
        try std.testing.expect(submission.postScript(helpers.internalId(id), token.generation, source, "<throw-submission>", @TypeOf(probe).record, @ptrCast(&probe)));
        try std.testing.expect(dispatch.tickInstance(helpers.internalId(id)) >= 1);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expectEqual(submission.Status.exception, probe.status);
        try std.testing.expect(probe.has_message);
        try std.testing.expect(probe.valid_utf8);
    }
}
