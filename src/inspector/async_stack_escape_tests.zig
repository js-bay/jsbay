//! Checks that async stack JSON descriptions escape C0 control characters as \\uXXXX.

const std = @import("std");
const async_stack = @import("async_stack.zig");

test "async stack JSON escapes C0 controls in descriptions" {
    if (comptime !@import("build_options").inspector) return;
    const instance_id: i32 = 0x27c2;
    async_stack.deinitInstance(instance_id);
    defer async_stack.deinitInstance(instance_id);
    async_stack.setDepth(instance_id, 4);
    try std.testing.expect(async_stack.enter(instance_id, "a\x01b", .{ .frames = &.{}, .parents = &.{} }));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try async_stack.writeParents(instance_id, &out.writer);
    const fragment = out.written();
    try std.testing.expect(fragment.len > 0 and fragment[0] == ',');
    const doc = try std.fmt.allocPrint(std.testing.allocator, "{{{s}}}", .{fragment[1..]});
    defer std.testing.allocator.free(doc);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, doc, .{});
    defer parsed.deinit();
    const parent = parsed.value.object.get("parent") orelse return error.MissingParent;
    const description = parent.object.get("description") orelse return error.MissingDescription;
    try std.testing.expectEqualStrings("a\x01b", description.string);
    try std.testing.expect(std.mem.indexOf(u8, fragment, "\\u0001") != null);
}
