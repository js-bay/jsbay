//! Regression tests for bounded HTTP handshake reads in the inspector test wire.

const std = @import("std");
const testing = std.testing;
const io = @import("../platform/io.zig");
const wire = @import("inspector_test_wire.zig");

fn writeDelayedHeaders(stream: wire.TestStream) void {
    io.sleepMs(150);
    stream.writeAll("Upgrade: websocket\r\n\r\n") catch {};
}

fn writeLateHeaders(stream: wire.TestStream) void {
    io.sleepMs(300);
    stream.writeAll("HTTP/1.1 101 Switching Protocols\r\n\r\n") catch {};
}

fn writeHeadersInShortBursts(stream: wire.TestStream) void {
    const fragments = [_][]const u8{
        "HTTP/1.1 101 Switching Protocols\r\n",
        "Upgrade: websocket\r\n",
        "Connection: Upgrade\r\n",
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n",
        "\r\n",
    };
    for (fragments, 0..) |fragment, index| {
        if (index != 0) io.sleepMs(80);
        stream.writeAll(fragment) catch return;
    }
}

test "inspector HTTP header reader preserves a response split across socket timeouts" {
    const pair = try wire.openSocketPair(true);
    defer pair.client.close();
    defer pair.server.close();
    try pair.server.writeAll("HTTP/1.1 101 Switching Protocols\r\n");
    const writer = try std.Thread.spawn(.{}, writeDelayedHeaders, .{pair.server});
    defer writer.join();

    const headers = try wire.readHttpHeaders(testing.allocator, pair.client);
    defer testing.allocator.free(headers);
    try testing.expectEqualStrings("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n", headers);
}

test "inspector HTTP header reader enforces a deadline without a receive timeout" {
    const pair = try wire.openSocketPair(false);
    defer pair.client.close();
    defer pair.server.close();
    const writer = try std.Thread.spawn(.{}, writeLateHeaders, .{pair.server});
    defer writer.join();

    try testing.expectError(error.HttpHeadersTimeout, wire.readHttpHeadersWithTimeout(testing.allocator, pair.client, 100));
}

test "inspector HTTP header reader bounds total time while data keeps arriving" {
    const pair = try wire.openSocketPair(true);
    defer pair.client.close();
    defer pair.server.close();
    const writer = try std.Thread.spawn(.{}, writeHeadersInShortBursts, .{pair.server});

    var headers: ?[]u8 = null;
    var read_error: ?anyerror = null;
    if (wire.readHttpHeadersWithTimeout(testing.allocator, pair.client, 300)) |value| {
        headers = value;
    } else |err| {
        read_error = err;
    }
    writer.join();
    if (headers) |value| testing.allocator.free(value);
    try testing.expect(read_error != null and read_error.? == error.HttpHeadersTimeout);
}

fn writeDelayedBodyAndClose(stream: wire.TestStream) void {
    io.sleepMs(150);
    stream.writeAll("{\"ok\":true}") catch {};
    stream.close();
}

test "inspector HTTP EOF reader preserves a response split across socket timeouts" {
    const pair = try wire.openSocketPair(true);
    defer pair.client.close();
    pair.server.writeAll("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n") catch |err| {
        pair.server.close();
        return err;
    };
    const writer = std.Thread.spawn(.{}, writeDelayedBodyAndClose, .{pair.server}) catch |err| {
        pair.server.close();
        return err;
    };
    defer writer.join();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try wire.readUntilEof(testing.allocator, pair.client, &out);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{\"ok\":true}", out.items);
}

fn writeLateBodyAndClose(stream: wire.TestStream) void {
    io.sleepMs(300);
    stream.writeAll("{\"ok\":true}") catch {};
    stream.close();
}

test "inspector HTTP EOF reader enforces a deadline without a receive timeout" {
    const pair = try wire.openSocketPair(false);
    defer pair.client.close();
    const writer = std.Thread.spawn(.{}, writeLateBodyAndClose, .{pair.server}) catch |err| {
        pair.server.close();
        return err;
    };
    defer writer.join();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectError(error.HttpResponseTimeout, wire.readUntilEofWithTimeout(testing.allocator, pair.client, &out, 100));
}
