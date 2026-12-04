//! Codex-free contract cases for source_journal.prepare end positions.
//! Classic QuickJS get_line_col treats only '\n' as a newline and counts '\r'
//! as a column. columnOnLine in debugger.zig is byte-based and also counts '\r'.
//! These cases check that prepare().end agrees with that byte/classic convention,
//! rather than treating a '\r' in "\r\n" as a non-column.
const std = @import("std");
const journal = @import("source_journal.zig");

fn expectEnd(source: []const u8, line: i32, column: i32) !void {
    const prepared = journal.prepare("x.js", source);
    try std.testing.expectEqual(line, prepared.end.line);
    try std.testing.expectEqual(column, prepared.end.column);
}

test "script-end: LF advances the line and resets the column" {
    try expectEnd("ab\n", 1, 0);
}

test "script-end: CRLF matches LF end because newline resets the column" {
    try expectEnd("ab\r\n", 1, 0);
}

test "script-end: trailing CR is a column, matching classic QuickJS" {
    try expectEnd("ab\r", 0, 3);
}

test "script-end: CR in the middle stays on the same line" {
    try expectEnd("ab\rcd", 0, 5);
}

test "script-end: UTF-8 bytes are counted as columns" {
    // "café" is 5 UTF-8 bytes and 4 Unicode scalar values.
    // Byte-based columnOnLine and QuickJS-NG pointer columns count bytes.
    try expectEnd("caf\xc3\xa9", 0, 5);
}
