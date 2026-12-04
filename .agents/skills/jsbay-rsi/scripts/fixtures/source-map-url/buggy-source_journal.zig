//! Harness fixture: the pre-fix sourceMappingURL scan. Not a product holdout seed.
const std = @import("std");

pub fn prepare(url: []const u8, source: []const u8) struct {
    url: []const u8,
    source: []const u8,
    source_map_url: []const u8,
    end: struct { line: i32, column: i32 },
} {
    return .{
        .url = url,
        .source = source,
        .source_map_url = sourceMapUrl(source),
        .end = .{ .line = 0, .column = 0 },
    };
}

fn sourceMapUrl(source: []const u8) []const u8 {
    const marker = "sourceMappingURL=";
    const at = std.mem.lastIndexOf(u8, source, marker) orelse return "";
    var rest = source[at + marker.len ..];
    if (std.mem.indexOfScalar(u8, rest, '\n')) |end| rest = rest[0..end];
    if (std.mem.indexOfScalar(u8, rest, '\r')) |end| rest = rest[0..end];
    return std.mem.trim(u8, rest, " \t");
}
