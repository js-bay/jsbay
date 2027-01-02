//! Finds the sourceMappingURL comment in a script source, honoring line and block comment introducers.

const std = @import("std");

pub fn find(source: []const u8) []const u8 {
    const marker = "sourceMappingURL=";
    var search = source;
    while (std.mem.lastIndexOf(u8, search, marker)) |at| {
        if (sourceMapCommentKind(source, at)) |kind| {
            var rest = source[at + marker.len ..];
            if (std.mem.indexOfScalar(u8, rest, '\n')) |end| rest = rest[0..end];
            if (std.mem.indexOfScalar(u8, rest, '\r')) |end| rest = rest[0..end];
            if (kind == .block) {
                if (std.mem.indexOf(u8, rest, "*/")) |end| rest = rest[0..end];
            }
            return std.mem.trim(u8, rest, " \t");
        }
        if (at == 0) break;
        search = source[0..at];
    }
    return "";
}

const SourceMapCommentKind = enum { line, block };

fn sourceMapCommentKind(source: []const u8, marker_at: usize) ?SourceMapCommentKind {
    var i = marker_at;
    while (i > 0) {
        const c = source[i - 1];
        if (c == ' ' or c == '\t') {
            i -= 1;
            continue;
        }
        break;
    }
    if (i < 3) return null;
    const intro = source[i - 3 .. i];
    if (intro[0] != '/' or (intro[2] != '#' and intro[2] != '@')) return null;
    if (intro[1] == '/') return .line;
    if (intro[1] == '*') return .block;
    return null;
}

test "source journal: block source-map comment does not keep the closer" {
    try std.testing.expectEqualStrings("test.map", find("const a = 1;\n/*# sourceMappingURL=test.map */"));
}

test "source journal: source-map URL ignores a later string literal" {
    try std.testing.expectEqualStrings("", find("const s = \"sourceMappingURL=evil.map\";"));
    try std.testing.expectEqualStrings("real.map", find("//# sourceMappingURL=real.map\nconst s = \"sourceMappingURL=evil.map\";"));
    try std.testing.expectEqualStrings("legacy.map", find("const a = 1;\n//@ sourceMappingURL=legacy.map"));
}
