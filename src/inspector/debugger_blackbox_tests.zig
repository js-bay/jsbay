//! Blackbox pattern cache tests for the debugger binding.

const std = @import("std");
const debugger = @import("debugger.zig");

const Binding = debugger.Binding;
const destroyBinding = debugger.destroyBinding;
const replaceBlackboxPatterns = debugger.replaceBlackboxPatterns;
const isBlackboxed = debugger.isBlackboxed;
const blackbox_cache_capacity = debugger.blackbox_cache_capacity;
const publishBlackboxResultLocked = debugger.publishBlackboxResultLocked;
const cloneBlackboxPatterns = debugger.cloneBlackboxPatterns;
const freeBlackboxPatternCopies = debugger.freeBlackboxPatternCopies;

test "debugger: blackbox cache invalidates and evicts without changing matches" {
    const binding = try std.heap.c_allocator.create(Binding);
    defer destroyBinding(binding);
    binding.* = .{ .instance_id = -1, .runtime = null };

    const first = [_][]const u8{"blocked\\.js"};
    replaceBlackboxPatterns(binding, &first);
    try std.testing.expect(isBlackboxed(binding, "blocked.js"));
    try std.testing.expectEqual(@as(usize, 1), binding.blackbox_cache.items.len);
    try std.testing.expect(isBlackboxed(binding, "blocked.js"));
    try std.testing.expectEqual(@as(usize, 1), binding.blackbox_cache.items.len);

    const second = [_][]const u8{"other\\.js"};
    replaceBlackboxPatterns(binding, &second);
    try std.testing.expect(!isBlackboxed(binding, "blocked.js"));
    try std.testing.expect(isBlackboxed(binding, "other.js"));

    var number: usize = 0;
    while (number < blackbox_cache_capacity + 1) : (number += 1) {
        var name: [32]u8 = undefined;
        const url = try std.fmt.bufPrint(&name, "item-{d}.js", .{number});
        try std.testing.expect(!isBlackboxed(binding, url));
    }
    try std.testing.expectEqual(blackbox_cache_capacity, binding.blackbox_cache.items.len);
    try std.testing.expect(isBlackboxed(binding, "other.js"));
}

test "debugger: blackbox cache keeps no entries for empty patterns" {
    const binding = try std.heap.c_allocator.create(Binding);
    defer destroyBinding(binding);
    binding.* = .{ .instance_id = -4, .runtime = null };

    var number: usize = 0;
    while (number < blackbox_cache_capacity + 1) : (number += 1) {
        var name: [32]u8 = undefined;
        const url = try std.fmt.bufPrint(&name, "empty-{d}.js", .{number});
        try std.testing.expect(!isBlackboxed(binding, url));
    }
    try std.testing.expectEqual(@as(usize, 0), binding.blackbox_cache.items.len);
}

test "debugger: blackbox cache does not publish an obsolete revision" {
    const binding = try std.heap.c_allocator.create(Binding);
    defer destroyBinding(binding);
    binding.* = .{ .instance_id = -2, .runtime = null };

    const first = [_][]const u8{"old\\.js"};
    replaceBlackboxPatterns(binding, &first);
    binding.mutex.lock();
    const old_revision = binding.blackbox_revision;
    binding.mutex.unlock();

    const second = [_][]const u8{"new\\.js"};
    replaceBlackboxPatterns(binding, &second);
    binding.mutex.lock();
    defer binding.mutex.unlock();
    try std.testing.expect(!publishBlackboxResultLocked(binding, "old.js", old_revision, true));
    try std.testing.expectEqual(@as(usize, 0), binding.blackbox_cache.items.len);
}

test "debugger: blackbox cache snapshot releases partial OOM allocations" {
    const patterns = [_][]const u8{ "first\\.js", "second\\.js", "third\\.js" };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, input: []const []const u8) !void {
            var copies = try cloneBlackboxPatterns(allocator, input);
            defer freeBlackboxPatternCopies(allocator, &copies);
        }
    }.run, .{patterns[0..]});
}
