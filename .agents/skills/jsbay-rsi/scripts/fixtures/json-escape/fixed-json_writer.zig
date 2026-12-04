//! Harness fixture: comment-safe JSON string escape that is also a JS string literal.
const std = @import("std");

pub fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        if (i + 2 < s.len and s[i] == 0xE2 and s[i + 1] == 0x80 and (s[i + 2] == 0xA8 or s[i + 2] == 0xA9)) {
            try writer.writeAll(if (s[i + 2] == 0xA8) "\\u2028" else "\\u2029");
            i += 3;
            continue;
        }
        const c = s[i];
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
        i += 1;
    }
    try writer.writeByte('"');
}

pub fn escapedJsonStringLen(s: []const u8) ?usize {
    var len: usize = 2;
    var i: usize = 0;
    while (i < s.len) {
        const add: usize = blk: {
            if (i + 2 < s.len and s[i] == 0xE2 and s[i + 1] == 0x80 and (s[i + 2] == 0xA8 or s[i + 2] == 0xA9)) {
                i += 3;
                break :blk 6;
            }
            const c = s[i];
            i += 1;
            break :blk switch (c) {
                '"', '\\', '\n', '\r', '\t' => 2,
                0...0x08, 0x0B, 0x0C, 0x0E...0x1F => 6,
                else => 1,
            };
        };
        len = std.math.add(usize, len, add) catch return null;
    }
    return len;
}
