
// Codex-free contract cases for async-stack CDP JSON emission.
// writeJsonString is private; these cases go through public writeParents.
// The output is a CDP JSON fragment, not JavaScript source. Raw U+2028/U+2029
// are valid JSON, so they are observed but not treated as failures. Unescaped
// C0 controls (other than the already-escaped \n \r \t) make JSON.parse fail.
test "async-stack-json: ASCII description stays quoted" {
    const out = try emitAsyncParents("job");
    defer std.testing.allocator.free(out);
    try expectDescription(out, "job");
}

test "async-stack-json: quotes and backslashes are escaped" {
    const out = try emitAsyncParents("say \"hi\" \\");
    defer std.testing.allocator.free(out);
    try expectDescription(out, "say \"hi\" \\");
}

test "async-stack-json: newline carriage-return tab are escaped" {
    const out = try emitAsyncParents("a\nb\rc\td");
    defer std.testing.allocator.free(out);
    try expectDescription(out, "a\nb\rc\td");
    try std.testing.expect(std.mem.indexOfScalar(u8, out, '\n') == null);
}

test "async-stack-json: other C0 controls are escaped so the fragment is valid JSON" {
    const input = "\x00\x01\x08\x0b\x0c\x1f";
    const out = try emitAsyncParents(input);
    defer std.testing.allocator.free(out);
    try expectDescription(out, input);
    try std.testing.expect(std.mem.indexOf(u8, out, "\\u0001") != null);
}

test "async-stack-json: U+2028 in a CDP JSON fragment remains valid JSON" {
    const out = try emitAsyncParents("before\u{2028}after");
    defer std.testing.allocator.free(out);
    try expectDescription(out, "before\u{2028}after");
}

fn emitAsyncParents(description: []const u8) ![]u8 {
    const instance_id: i32 = 0x27c1;
    deinitInstance(instance_id);
    defer deinitInstance(instance_id);
    setDepth(instance_id, 4);
    if (!enter(instance_id, description, .{ .frames = &.{}, .parents = &.{} })) return error.AsyncStackNotEntered;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try writeParents(instance_id, &out.writer);
    var list = out.toArrayList();
    return try list.toOwnedSlice(std.testing.allocator);
}

fn expectDescription(fragment: []const u8, expected: []const u8) !void {
    try std.testing.expect(fragment.len > 0 and fragment[0] == ',');
    const doc = try std.fmt.allocPrint(std.testing.allocator, "{{{s}}}", .{fragment[1..]});
    defer std.testing.allocator.free(doc);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, doc, .{});
    defer parsed.deinit();
    const parent = parsed.value.object.get("parent") orelse return error.MissingParent;
    const description = parent.object.get("description") orelse return error.MissingDescription;
    try std.testing.expectEqualStrings(expected, description.string);
}
