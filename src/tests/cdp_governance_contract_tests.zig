//! CDP integration contracts for request validation and session registration.
//!
//! These tests use a real Inspector listener to verify that malformed CDP requests and a session-registration allocation failure preserve the protocol boundary expected by an engine host.

const std = @import("std");
const testing = std.testing;
const engine = @import("../engine.zig");
const inspector = @import("../inspector/root.zig");
const inspector_faults = @import("inspector_test_faults.zig");
const helpers = @import("test_helpers.zig");
const wire = @import("inspector_test_wire.zig");

const Stream = wire.TestStream;

fn connectLoopback(port: u16) !Stream {
    // Use the timed/nonblocking client path so frame reads cannot block forever while the owner thread still needs to pump.
    return wire.connect(port);
}

fn handshake(stream: Stream, target: []const u8) !void {
    try wire.doWsHandshake(testing.allocator, stream, target);
}

/// Send one small masked client text frame. This intentionally exercises the public WebSocket callback path rather than calling a handler directly.
fn writeMaskedText(stream: Stream, text: []const u8) !void {
    try wire.writeMaskedText(stream, text);
}

fn readTextFrame(alloc: std.mem.Allocator, stream: Stream) ![]u8 {
    var reader = wire.FrameReader.init(stream);
    defer reader.deinit(alloc);
    const deadline_spins: usize = 200;
    var i: usize = 0;
    while (i < deadline_spins) : (i += 1) {
        if (try reader.readTimed(alloc, 50)) |frame| {
            defer if (frame.opcode != 0x1) alloc.free(frame.payload);
            if (frame.opcode == 0x1) return frame.payload;
            continue;
        }
    }
    return error.FrameTimeout;
}

fn readByte(stream: Stream) !u8 {
    var one: [1]u8 = undefined;
    while (true) {
        const n = stream.read(&one) catch |err| switch (err) {
            error.WouldBlock => {
                const polled = try stream.pollReadable(100);
                if (polled.timed_out) return error.WouldBlock;
                if (polled.closed) return error.EndOfStream;
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.EndOfStream;
        return one[0];
    }
}

const InspectorEnabledTests = if (@import("build_options").inspector) struct {
    test "cdp: an out-of-range floating request id cannot terminate the transport reader" {
        const id = helpers.nextInstanceId();
        try testing.expect(engine.create(id, .{}));
        defer engine.destroy(id);
        const handle = try inspector.start(id, .{ .port = 0, .target_id = "invalid-float-id" });
        defer inspector.stop(handle);

        const peer = try connectLoopback(inspector.boundPort(handle));
        defer peer.close();
        try handshake(peer, "invalid-float-id");
        try writeMaskedText(peer, "{\"id\":1e300,\"method\":\"Runtime.getIsolateId\"}");
        try writeMaskedText(peer, "{\"id\":711,\"method\":\"Runtime.getIsolateId\"}");
        const response = try readTextFrame(testing.allocator, peer);
        defer testing.allocator.free(response);
        try testing.expect(std.mem.indexOf(u8, response, "\"id\":711") != null);
    }

    test "cdp: a notification without an id does not manufacture an id-zero response" {
        const id = helpers.nextInstanceId();
        try testing.expect(engine.create(id, .{}));
        defer engine.destroy(id);
        const handle = try inspector.start(id, .{ .port = 0, .target_id = "missing-id" });
        defer inspector.stop(handle);

        const peer = try connectLoopback(inspector.boundPort(handle));
        defer peer.close();
        try wire.setShortReceiveTimeout(peer);
        try handshake(peer, "missing-id");
        try writeMaskedText(peer, "{\"method\":\"Runtime.getIsolateId\"}");
        try testing.expectError(error.WouldBlock, readByte(peer));
        try writeMaskedText(peer, "{\"id\":712,\"method\":\"Runtime.getIsolateId\"}");
        const response = try readTextFrame(testing.allocator, peer);
        defer testing.allocator.free(response);
        try testing.expect(std.mem.indexOf(u8, response, "\"id\":712") != null);
    }

    test "cdp: a non-numeric request id does not manufacture an id-zero response" {
        const id = helpers.nextInstanceId();
        try testing.expect(engine.create(id, .{}));
        defer engine.destroy(id);
        const handle = try inspector.start(id, .{ .port = 0, .target_id = "string-id" });
        defer inspector.stop(handle);

        const peer = try connectLoopback(inspector.boundPort(handle));
        defer peer.close();
        try wire.setShortReceiveTimeout(peer);
        try handshake(peer, "string-id");
        try writeMaskedText(peer, "{\"id\":\"not-a-number\",\"method\":\"Runtime.getIsolateId\"}");
        try testing.expectError(error.WouldBlock, readByte(peer));
        try writeMaskedText(peer, "{\"id\":713,\"method\":\"Runtime.getIsolateId\"}");
        const response = try readTextFrame(testing.allocator, peer);
        defer testing.allocator.free(response);
        try testing.expect(std.mem.indexOf(u8, response, "\"id\":713") != null);
    }

    test "cdp: a session registration allocation failure closes the WebSocket" {
        const id = helpers.nextInstanceId();
        try testing.expect(engine.create(id, .{}));
        defer engine.destroy(id);
        const handle = try inspector.start(id, .{ .port = 0, .target_id = "session-registration-oom" });
        defer inspector.stop(handle);

        inspector_faults.arm(id, .session_registration);
        const peer = try connectLoopback(inspector.boundPort(handle));
        defer peer.close();
        try handshake(peer, "session-registration-oom");
        // The upgrade response precedes registration; the close frame proves the server has observed the injected registration failure.
        try testing.expectEqual(@as(u8, 0x88), try readByte(peer));
        try testing.expect(inspector_faults.wasConsumed(id, .session_registration));
        std.debug.print("SESSION_REGISTRATION_OOM_CONSUMED\n", .{});
    }
};

comptime {
    _ = InspectorEnabledTests;
}
