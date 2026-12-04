//! Codex-free contract cases for JSON string emission used in JavaScript source.
//! Official inspector tests do not cover U+2028 / U+2029, which are valid in
//! JSON but are line terminators inside a JS string literal (buildEvalScript).
const std = @import("std");
const json_mod = @import("json_writer.zig");

fn writeJsonString(writer: anytype, s: []const u8) !void {
    if (@hasDecl(json_mod, "writeJsonString")) return json_mod.writeJsonString(writer, s);
    return json_mod.Module(struct {}).writeJsonString(writer, s);
}

fn escapedJsonStringLen(s: []const u8) ?usize {
    if (@hasDecl(json_mod, "escapedJsonStringLen")) return json_mod.escapedJsonStringLen(s);
    return json_mod.Module(struct {}).escapedJsonStringLen(s);
}

fn escaped(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeJsonString(&aw.writer, input);
    var list = aw.toArrayList();
    return try list.toOwnedSlice(allocator);
}

fn expectEscaped(input: []const u8, expected: []const u8) !void {
    const out = try escaped(std.testing.allocator, input);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(expected, out);
    try std.testing.expectEqual(@as(?usize, out.len), escapedJsonStringLen(input));
}

test "json-escape: ASCII is quoted unchanged" {
    try expectEscaped("hello", "\"hello\"");
}

test "json-escape: quotes and backslashes are escaped" {
    try expectEscaped("say \"hi\" \\", "\"say \\\"hi\\\" \\\\\"");
}

test "json-escape: newline carriage-return tab" {
    try expectEscaped("a\nb\rc\td", "\"a\\nb\\rc\\td\"");
}

test "json-escape: other controls use unicode escapes" {
    try expectEscaped("\x00\x08\x0B\x0C\x1F", "\"\\u0000\\u0008\\u000b\\u000c\\u001f\"");
}

test "json-escape: U+2028 is written as a unicode escape, not a raw line separator" {
    const out = try escaped(std.testing.allocator, "\u{2028}");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"\\u2028\"", out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\u{2028}") == null);
    try std.testing.expectEqual(@as(?usize, out.len), escapedJsonStringLen("\u{2028}"));
}

test "json-escape: U+2029 is written as a unicode escape, not a raw line separator" {
    const out = try escaped(std.testing.allocator, "\u{2029}");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"\\u2029\"", out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\u{2029}") == null);
    try std.testing.expectEqual(@as(?usize, out.len), escapedJsonStringLen("\u{2029}"));
}

test "json-escape: U+2028 between text stays a javascript string literal" {
    const out = try escaped(std.testing.allocator, "before\u{2028}after");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("\"before\\u2028after\"", out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\u{2028}") == null);
    try std.testing.expectEqual(@as(?usize, out.len), escapedJsonStringLen("before\u{2028}after"));
}
