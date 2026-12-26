//! Fuzz tests for inspector_transport HTTP upgrade and WebSocket frame header parsers.

const std = @import("std");
const transport = @import("inspector_transport");
const wire_parse = transport.wire_parse;

fn fuzzHttpParse(_: void, smith: *std.testing.Smith) !void {
    var buf: [1024]u8 = undefined;
    const len = smith.slice(&buf);
    const parsed = wire_parse.parseHttpRequest(buf[0..len]);
    if (parsed.status == .ok and parsed.ws_key != null) {
        try std.testing.expect(parsed.ws_key.?.len <= len);
    }
}

fn fuzzFrameHeaderParse(_: void, smith: *std.testing.Smith) !void {
    var buf: [32]u8 = undefined;
    const len = smith.slice(&buf);
    const max_bytes: usize = 64 * 1024;
    switch (wire_parse.parseClientFrameHeader(buf[0..len], max_bytes)) {
        .incomplete => {},
        .close => {},
        .ok => |hdr| {
            try std.testing.expect(hdr.payload_len <= max_bytes);
            try std.testing.expect(hdr.header_len >= 6 and hdr.header_len <= 14);
            try std.testing.expect(hdr.header_len <= len);
            if (hdr.opcode >= 0x8) {
                try std.testing.expect(hdr.fin);
                try std.testing.expect(hdr.payload_len <= 125);
            }
        },
    }
}

fn seed(comptime body: []const u8) []const u8 {
    const Storage = struct {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, body.len))) ++ body[0..body.len].*;
    };
    return &Storage.bytes;
}

test "fuzz inspector_transport: HTTP request parser handles malformed upgrades" {
    try std.testing.fuzz({}, fuzzHttpParse, .{
        .corpus = &.{
            seed(""),
            seed("GET /json HTTP/1.1\r\nHost: localhost\r\n\r\n"),
            seed("GET /id HTTP/1.1\r\nUpgrade: websocket\r\nSec-WebSocket-Key: abc==\r\n\r\n"),
            seed("POST / HTTP/1.1\r\n\r\n"),
            seed("GET\r\n\r\n"),
        },
    });
}

test "fuzz inspector_transport: WebSocket frame header parser enforces RFC 6455 bounds" {
    try std.testing.fuzz({}, fuzzFrameHeaderParse, .{
        .corpus = &.{
            seed(""),
            seed("\x81\x80\x12\x34\x56\x78"),
            seed("\x81\xfe\x01\x00\x12\x34\x56\x78"),
            seed("\x81\xff\xff\xff\xff\xff\xff\xff\xff\xff\x12\x34\x56\x78"),
            seed("\x08\x80\x12\x34\x56\x78"),
            seed("\x81\x00"),
        },
    });
}
