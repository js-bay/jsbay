//! Codex-free contract cases for source-map URL extraction.
//! These cases are not already covered by source_journal.zig's official tests,
//! which only exercise a trailing `//# sourceMappingURL=` comment.
const std = @import("std");
const journal = @import("source_journal.zig");

fn expectUrl(source: []const u8, expected: []const u8) !void {
    try std.testing.expectEqualStrings(expected, journal.prepare("x.js", source).source_map_url);
}

test "source-map url: //# line comment" {
    try expectUrl("const a = 1;\n//# sourceMappingURL=test.map", "test.map");
}

test "source-map url: //@ line comment" {
    try expectUrl("const a = 1;\n//@ sourceMappingURL=legacy.map", "legacy.map");
}

test "source-map url: //# without space" {
    try expectUrl("//#sourceMappingURL=compact.map", "compact.map");
}

test "source-map url: trims trailing whitespace" {
    try expectUrl("//# sourceMappingURL=test.map  \t", "test.map");
}

test "source-map url: crlf line ending" {
    try expectUrl("//# sourceMappingURL=test.map\r\nconst b = 2;\n", "test.map");
}

test "source-map url: /*# block comment does not keep closer" {
    try expectUrl("const a = 1;\n/*# sourceMappingURL=test.map */", "test.map");
}

test "source-map url: /*# block comment before code" {
    try expectUrl("/*# sourceMappingURL=test.map */\nconst a = 1;", "test.map");
}

test "source-map url: substring in a string literal is not a comment" {
    try expectUrl("const s = \"sourceMappingURL=evil.map\";", "");
}

test "source-map url: later string literal does not override a comment" {
    try expectUrl("//# sourceMappingURL=real.map\nconst s = \"sourceMappingURL=evil.map\";", "real.map");
}

test "source-map url: comment after a string literal still wins" {
    try expectUrl("const s = \"sourceMappingURL=evil.map\";\n//# sourceMappingURL=real.map", "real.map");
}

test "source-map url: no marker" {
    try expectUrl("const a = 1;", "");
}

test "source-map url: last valid comment wins" {
    try expectUrl("//# sourceMappingURL=first.map\n//# sourceMappingURL=second.map", "second.map");
}
