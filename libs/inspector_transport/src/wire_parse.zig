//! Pure slice-based HTTP upgrade and WebSocket frame header parsers for inspector_transport.

const std = @import("std");

pub const HttpParseStatus = enum {
    bad_request,
    method_not_get,
    ok,
};

pub const HttpRequest = struct {
    status: HttpParseStatus,
    path: []const u8 = "",
    upgrade_ws: bool = false,
    ws_key: ?[]const u8 = null,
};

/// Parse a buffered HTTP/1.1 request terminated by `\r\n\r\n` into method check, target path, and WebSocket upgrade metadata.
pub fn parseHttpRequest(req: []const u8) HttpRequest {
    const line_end = std.mem.indexOf(u8, req, "\r\n") orelse return .{ .status = .bad_request };
    const req_line = req[0..line_end];

    var it = std.mem.splitScalar(u8, req_line, ' ');
    const method = it.next() orelse return .{ .status = .bad_request };
    const path = it.next() orelse return .{ .status = .bad_request };
    if (!std.mem.eql(u8, method, "GET")) return .{ .status = .method_not_get };

    const headers_start = line_end + 2;
    const headers_end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return .{ .status = .bad_request };
    const headers_slice = if (headers_start <= headers_end) req[headers_start..headers_end] else "";

    var ws_key: ?[]const u8 = null;
    var upgrade_ws = false;
    var hit = std.mem.splitSequence(u8, headers_slice, "\r\n");
    while (hit.next()) |hline| {
        if (hline.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, hline, ':') orelse continue;
        const name = std.mem.trim(u8, hline[0..colon], " \t");
        const val = std.mem.trim(u8, hline[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Upgrade") and std.ascii.eqlIgnoreCase(val, "websocket")) {
            upgrade_ws = true;
        } else if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Key")) {
            ws_key = val;
        }
    }

    return .{
        .status = .ok,
        .path = path,
        .upgrade_ws = upgrade_ws,
        .ws_key = ws_key,
    };
}

pub const FrameHeaderError = enum(u16) {
    too_large = 1009,
    protocol_error = 1002,
};

pub const FrameHeader = struct {
    fin: bool,
    opcode: u4,
    payload_len: usize,
    mask_key: [4]u8,
    header_len: usize,
};

pub const FrameHeaderOutcome = union(enum) {
    incomplete,
    close: FrameHeaderError,
    ok: FrameHeader,
};

/// Decode a masked client-to-server WebSocket frame header per RFC 6455 without socket I/O.
pub fn parseClientFrameHeader(buf: []const u8, max_message_bytes: usize) FrameHeaderOutcome {
    if (buf.len < 2) return .incomplete;
    const b0 = buf[0];
    const b1 = buf[1];
    const fin = (b0 & 0x80) != 0;
    const opcode: u4 = @truncate(b0 & 0x0F);
    const masked = (b1 & 0x80) != 0;
    var payload_len: u64 = b1 & 0x7F;
    var offset: usize = 2;

    if (payload_len == 126) {
        if (buf.len < offset + 2) return .incomplete;
        payload_len = std.mem.readInt(u16, buf[offset..][0..2], .big);
        offset += 2;
    } else if (payload_len == 127) {
        if (buf.len < offset + 8) return .incomplete;
        payload_len = std.mem.readInt(u64, buf[offset..][0..8], .big);
        offset += 8;
    }

    if (payload_len > max_message_bytes or payload_len > std.math.maxInt(usize)) {
        return .{ .close = .too_large };
    }
    if (opcode >= 0x8 and (!fin or payload_len > 125)) {
        return .{ .close = .protocol_error };
    }
    if (!masked) {
        return .{ .close = .protocol_error };
    }
    if (buf.len < offset + 4) return .incomplete;

    return .{ .ok = .{
        .fin = fin,
        .opcode = opcode,
        .payload_len = @as(usize, @intCast(payload_len)),
        .mask_key = buf[offset..][0..4].*,
        .header_len = offset + 4,
    } };
}
