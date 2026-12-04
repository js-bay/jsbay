
// Codex-free contract cases for inspector_transport discovery JSON.
// writeJsonString is private to root.zig; the checker appends these cases to a
// copy of that file. The output is HTTP JSON (Content-Type application/json),
// not JavaScript source. Raw U+2028/U+2029 are valid JSON.
test "transport-json: ASCII is quoted unchanged" {
    try expectTransportJson("hello", "hello");
}

test "transport-json: quotes and backslashes are escaped" {
    try expectTransportJson("say \"hi\" \\", "say \"hi\" \\");
}

test "transport-json: newline carriage-return tab are escaped" {
    try expectTransportJson("a\nb\rc\td", "a\nb\rc\td");
}

test "transport-json: other C0 controls are escaped so the string is valid JSON" {
    try expectTransportJson("\x00\x01\x08\x0b\x0c\x1f", "\x00\x01\x08\x0b\x0c\x1f");
}

test "transport-json: U+2028 and U+2029 remain valid JSON" {
    try expectTransportJson("before\u{2028}after\u{2029}", "before\u{2028}after\u{2029}");
}

fn expectTransportJson(input: []const u8, expected: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeJsonString(&aw.writer, input);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(expected, parsed.value.string);
}
