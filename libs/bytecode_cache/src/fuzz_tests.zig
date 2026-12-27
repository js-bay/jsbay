//! Fuzz tests for bytecode_cache path validation and content-addressed naming invariants.

const std = @import("std");
const cache = @import("bytecode_cache");

fn fuzzComponentAndPath(_: void, smith: *std.testing.Smith) !void {
    var buf: [256]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];

    const safe = cache.isSafeComponent(input);
    if (safe) {
        try std.testing.expect(input.len > 0 and input.len <= 64);
        try std.testing.expect(!std.mem.eql(u8, input, "."));
        try std.testing.expect(!std.mem.eql(u8, input, ".."));
        try std.testing.expect(std.mem.indexOfScalar(u8, input, '/') == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, input, '\\') == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, input, 0) == null);
    }

    const is_hex = cache.isSha256Hex(input);
    if (is_hex) {
        try std.testing.expectEqual(@as(usize, 64), input.len);
        for (input) |ch| {
            try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
        }
    }

    const src_key = cache.sha256Hex(std.testing.allocator, input) orelse return error.OutOfMemory;
    defer std.testing.allocator.free(src_key);
    try std.testing.expect(cache.isSha256Hex(src_key));

    if (cache.artifactPath(std.testing.allocator, "cache", input, "fp", src_key, src_key)) |path| {
        defer std.testing.allocator.free(path);
        try std.testing.expect(safe);
        try std.testing.expect(std.mem.startsWith(u8, path, "cache/"));
        try std.testing.expect(std.mem.endsWith(u8, path, ".bc"));
        try std.testing.expect(std.mem.indexOf(u8, path, "/../") == null);
    }
}

fn seed(comptime body: []const u8) []const u8 {
    const Storage = struct {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, body.len))) ++ body[0..body.len].*;
    };
    return &Storage.bytes;
}

test "fuzz bytecode_cache: path component validation and artifactPath invariants" {
    try std.testing.fuzz({}, fuzzComponentAndPath, .{
        .corpus = &.{
            seed(""),
            seed("."),
            seed(".."),
            seed("../etc/passwd"),
            seed("v1.2.3-rc1_0"),
            seed("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
        },
    });
}
