//! Harness fixture: the pre-fix JSON string escape. Not an evolve.sh seed.
const std = @import("std");

pub fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                var buf: [8]u8 = undefined;
                const esc = try std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c});
                try writer.writeAll(esc);
            },
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}

pub fn escapedJsonStringLen(s: []const u8) ?usize {
    var len: usize = 2;
    for (s) |c| {
        const add: usize = switch (c) {
            '"', '\\', '\n', '\r', '\t' => 2,
            0...0x08, 0x0B, 0x0C, 0x0E...0x1F => 6,
            else => 1,
        };
        len = std.math.add(usize, len, add) catch return null;
    }
    return len;
}
