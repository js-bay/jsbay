//! Regression benchmarks for debugger execution performance.
//!
//! Hot loops preserve linear execution throughput when uncaught exception pauses, unmatched breakpoints, or active script breakpoints are enabled.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const build_options = @import("build_options");
const c_api = @import("../c_api.zig");
const dispatch = @import("../runtime/dispatch.zig");
const engine = @import("../engine.zig");
const helpers = @import("test_helpers.zig");
const io = @import("../platform/io.zig");
const wire = @import("inspector_tests.zig");

const inspector = @import("../inspector/root.zig");

const Session = struct {
    alloc: std.mem.Allocator,
    id: i32,
    handle: *inspector.Handle,
    stream: wire.TestStream,
    reader: wire.FrameReader,
    got: std.ArrayList(u8) = .empty,

    fn deinit(self: *Session) void {
        self.got.deinit(self.alloc);
        self.reader.deinit(self.alloc);
        self.stream.close();
        inspector.stop(self.handle);
        c_api.jsbay_engine_destroy(self.id);
    }
};

fn openCapiSession(alloc: std.mem.Allocator, target_id: []const u8) !Session {
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    errdefer c_api.jsbay_engine_destroy(id);
    const handle = try inspector.start(id, .{ .port = 0, .target_id = target_id });
    errdefer inspector.stop(handle);
    const stream = try wire.connect(inspector.boundPort(handle));
    errdefer stream.close();
    try wire.doWsHandshake(alloc, stream, target_id);
    return .{
        .alloc = alloc,
        .id = id,
        .handle = handle,
        .stream = stream,
        .reader = wire.FrameReader.init(stream),
    };
}

fn send(session: *Session, method: []const u8, params: []const u8, id: i64) !usize {
    const before = session.got.items.len;
    const text = if (params.len == 0)
        try std.fmt.allocPrint(session.alloc, "{{\"id\":{d},\"method\":\"{s}\"}}", .{ id, method })
    else
        try std.fmt.allocPrint(session.alloc, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params });
    defer session.alloc.free(text);
    try wire.writeMaskedText(session.stream, text);
    return before;
}

fn pumpResponse(session: *Session, from: usize, id: i64) !void {
    var i: usize = 0;
    while (i < 80) : (i += 1) {
        _ = dispatch.tickInstance(session.id);
        engine.runEventLoopOnce(session.id);
        try wire.readTextFrames(session.alloc, &session.reader, &session.got, 1);
        if (try wire.hasResponseIdSince(session.alloc, session.got.items, from, id)) return;
    }
    return error.TestUnexpectedResult;
}

test "debugger: hot loop performance does not regress with uncaught exception pause enabled" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    if (comptime !build_options.inspector) return;
    if (comptime !build_options.inspector_transport) return;
    const alloc = testing.allocator;
    var session = try openCapiSession(alloc, "bench-uncaught-loop");
    defer session.deinit();
    _ = try pumpResponse(&session, try send(&session, "Debugger.enable", "", 1), 1);
    _ = try pumpResponse(&session, try send(&session, "Debugger.setPauseOnExceptions", "{\"state\":\"uncaught\"}", 2), 2);

    const source =
        \\(() => {
        \\  let x = 1;
        \\  for (let round = 0; round < 32; round++) {
        \\    x = (x + 1) ^ (1 + (x >> 2));
        \\    x = (x + 2) ^ (2 + (x >> 2));
        \\    x = (x + 3) ^ (3 + (x >> 2));
        \\    x = (x + 4) ^ (4 + (x >> 2));
        \\    x = (x + 5) ^ (5 + (x >> 2));
        \\    x = (x + 6) ^ (6 + (x >> 2));
        \\    x = (x + 7) ^ (7 + (x >> 2));
        \\    x = (x + 8) ^ (8 + (x >> 2));
        \\  }
        \\  return x;
        \\})()
    ;
    const filename = "hot-loop-uncaught.js";
    var value: u64 = 0;
    var exception: u64 = 0;
    const timer_start = io.milliTimestamp();
    const status = c_api.jsbay_engine_evaluate(
        session.id,
        .{ .data = source.ptr, .len = source.len },
        .{ .data = filename.ptr, .len = filename.len },
        null,
        &value,
        &exception,
    );
    const elapsed_ms = io.milliTimestamp() - timer_start;
    defer _ = c_api.jsbay_value_release(value);
    try testing.expectEqual(@as(c_int, 0), status);
    try testing.expectEqual(@as(u64, 0), exception);
    // Uncaught exception pause checks short-circuit via gatekeeper flags without slowing unexceptional loops.
    try testing.expect(elapsed_ms < 300);
}

test "debugger: pending breakpoint on unmatched url does not regress execution time of clean script" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    if (comptime !build_options.inspector) return;
    if (comptime !build_options.inspector_transport) return;
    const alloc = testing.allocator;
    var session = try openCapiSession(alloc, "bench-unmatched-bp");
    defer session.deinit();
    _ = try pumpResponse(&session, try send(&session, "Debugger.enable", "", 1), 1);
    _ = try pumpResponse(&session, try send(&session, "Debugger.setBreakpointByUrl", "{\"url\":\"unmatched-target.js\",\"lineNumber\":10}", 2), 2);

    var source_buf = std.ArrayList(u8).empty;
    defer source_buf.deinit(alloc);
    try source_buf.appendSlice(alloc, "(() => {\n  let x = 1;\n  for (let round = 0; round < 10; round++) {\n");
    var i: usize = 1;
    while (i <= 600) : (i += 1) {
        var line_buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "    x = (x + {d}) ^ ({d} + (x >> 2));\n", .{ i, i }) catch unreachable;
        try source_buf.appendSlice(alloc, line);
    }
    try source_buf.appendSlice(alloc, "  }\n  return x;\n})()\n");

    const filename = "clean-script.js";
    var value: u64 = 0;
    var exception: u64 = 0;
    const timer_start = io.milliTimestamp();
    const status = c_api.jsbay_engine_evaluate(
        session.id,
        .{ .data = source_buf.items.ptr, .len = source_buf.items.len },
        .{ .data = filename.ptr, .len = filename.len },
        null,
        &value,
        &exception,
    );
    const elapsed_ms = io.milliTimestamp() - timer_start;
    defer _ = c_api.jsbay_value_release(value);
    try testing.expectEqual(@as(c_int, 0), status);
    try testing.expectEqual(@as(u64, 0), exception);
    // Unmatched breakpoints bypass location notification hooks for unrelated clean scripts.
    try testing.expect(elapsed_ms < 300);
}

test "debugger: hot loop in script with breakpoint does not suffer quadratic decode penalty" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    if (comptime !build_options.inspector) return;
    if (comptime !build_options.inspector_transport) return;
    const alloc = testing.allocator;
    var session = try openCapiSession(alloc, "bench-resolved-bp");
    defer session.deinit();
    _ = try pumpResponse(&session, try send(&session, "Debugger.enable", "", 1), 1);
    _ = try pumpResponse(&session, try send(&session, "Debugger.setBreakpointByUrl", "{\"url\":\"script-with-bp.js\",\"lineNumber\":605,\"condition\":\"false\"}", 2), 2);

    var source_buf = std.ArrayList(u8).empty;
    defer source_buf.deinit(alloc);
    try source_buf.appendSlice(alloc, "(() => {\n  let x = 1;\n  for (let round = 0; round < 10; round++) {\n");
    var i: usize = 1;
    while (i <= 600) : (i += 1) {
        var line_buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "    x = (x + {d}) ^ ({d} + (x >> 2));\n", .{ i, i }) catch unreachable;
        try source_buf.appendSlice(alloc, line);
    }
    try source_buf.appendSlice(alloc, "  }\n  if (false) {\n    x = 999;\n  }\n  return x;\n})()\n");

    const filename = "script-with-bp.js";
    var value: u64 = 0;
    var exception: u64 = 0;
    const timer_start = io.milliTimestamp();
    const status = c_api.jsbay_engine_evaluate(
        session.id,
        .{ .data = source_buf.items.ptr, .len = source_buf.items.len },
        .{ .data = filename.ptr, .len = filename.len },
        null,
        &value,
        &exception,
    );
    const elapsed_ms = io.milliTimestamp() - timer_start;
    defer _ = c_api.jsbay_value_release(value);
    try testing.expectEqual(@as(c_int, 0), status);
    try testing.expectEqual(@as(u64, 0), exception);
    // Amortized pc-to-line decoding maintains sub-second execution for dense linear scripts with active breakpoints.
    try testing.expect(elapsed_ms < 800);
}
