//! Source framing shared by CJS compilation and its build-cache identity.
const std = @import("std");

pub const prefix = "(function (exports, module, require, __filename, __dirname) { ";
pub const suffix = "\n})";

/// Strip a leading UTF-8 BOM and any Unix `#!` shebang line while preserving line numbering (the trailing newline stays intact).
pub fn stripBomAndShebang(source: []const u8) []const u8 {
    var body = source;
    if (std.mem.startsWith(u8, body, "\xEF\xBB\xBF")) {
        body = body[3..];
    }
    if (std.mem.startsWith(u8, body, "#!")) {
        const nl = std.mem.indexOfAny(u8, body, "\r\n") orelse body.len;
        body = body[nl..];
    }
    return body;
}
