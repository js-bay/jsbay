const std = @import("std");
const cache = @import("../script/bytecode_storage.zig");

test "artifact identity separates version and fingerprint" {
    const allocator = std.testing.allocator;
    const source = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const name = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789";
    const first = cache.artifactPath(allocator, "cache", "v1", "build-a", source, name) orelse return error.OutOfMemory;
    defer allocator.free(first);
    const second = cache.artifactPath(allocator, "cache", "v1", "build-b", source, name) orelse return error.OutOfMemory;
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
}

test "unsafe artifact components have no path" {
    const key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try std.testing.expect(cache.artifactPath(std.testing.allocator, "cache", "../outside", "build", key, key) == null);
    try std.testing.expect(!cache.isSafeComponent("."));
    try std.testing.expect(!cache.isSafeComponent(".."));
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "..", "build", key, key));
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", ".", "build", key, key));
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "v1", "..", key, key));
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "v1", ".", key, key));
}

test "dotted versions and hidden-looking names are not treated as traversal" {
    const allocator = std.testing.allocator;
    const key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try std.testing.expect(cache.isSafeComponent("v1.2.3"));
    try std.testing.expect(cache.isSafeComponent("..hidden"));
    const dotted = cache.artifactPath(allocator, "cache", "v1.2.3", "build", key, key) orelse return error.OutOfMemory;
    defer allocator.free(dotted);
    try std.testing.expect(std.mem.indexOf(u8, dotted, "v1.2.3") != null);
    const hidden = cache.artifactPath(allocator, "cache", "..hidden", "build", key, key) orelse return error.OutOfMemory;
    defer allocator.free(hidden);
    try std.testing.expect(std.mem.indexOf(u8, hidden, "..hidden") != null);
}

test "artifact path rejects an empty directory instead of a root-absolute file" {
    const key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "", "v1", "build", key, key));
}

test "artifact path uses the full name key so distinct names do not collide" {
    const allocator = std.testing.allocator;
    const source = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const name_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa11111111111111111111111111111111";
    const name_b = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa22222222222222222222222222222222";
    try std.testing.expectEqual(@as(usize, 64), name_a.len);
    try std.testing.expectEqual(@as(usize, 64), name_b.len);
    const first = cache.artifactPath(allocator, "cache", "v1", "build", source, name_a) orelse return error.OutOfMemory;
    defer allocator.free(first);
    const second = cache.artifactPath(allocator, "cache", "v1", "build", source, name_b) orelse return error.OutOfMemory;
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(std.mem.indexOf(u8, first, name_a) != null);
    try std.testing.expect(std.mem.indexOf(u8, second, name_b) != null);
    try std.testing.expect(std.mem.endsWith(u8, first, ".bc"));
}

test "artifact keys must be full lowercase SHA-256 hex" {
    const key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var malicious_source = key.*;
    malicious_source[20] = '/';
    var malicious_name = key.*;
    malicious_name[40] = '/';
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "v1", "build", &malicious_source, key));
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "v1", "build", key[0..63], key));
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "v1", "build", key, &malicious_name));
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "v1", "build", key, key[0..63]));
    var non_hex = key.*;
    non_hex[17] = 'G';
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "v1", "build", &non_hex, key));
    non_hex = key.*;
    non_hex[31] = 'A';
    try expectNoArtifact(cache.artifactPath(std.testing.allocator, "cache", "v1", "build", key, &non_hex));
}

fn expectNoArtifact(path: ?[]u8) !void {
    if (path) |owned| {
        std.testing.allocator.free(owned);
        return error.UnsafeArtifactPath;
    }
}

test "atomic write publishes bytes without a temporary artifact" {
    const allocator = std.testing.allocator;
    var name: [96]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    var random: [8]u8 = undefined;
    io.random(&random);
    const directory = try std.fmt.bufPrint(&name, ".zig-cache/bytecode-cache-{x}", .{std.mem.readInt(u64, &random, .little)});
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    const path = try std.fmt.allocPrint(allocator, "{s}/artifact.bc", .{directory});
    defer allocator.free(path);
    cache.writeAtomically(io, allocator, path, "payload");
    const read = cache.read(io, allocator, path) orelse return error.ExpectedArtifact;
    defer allocator.free(read);
    try std.testing.expectEqualStrings("payload", read);
    var dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var files: usize = 0;
    while (try iterator.next(io)) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.name, ".tmp") == null);
        files += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), files);
}

test "atomic write succeeds when the artifact basename leaves no room for an appended temporary suffix" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var random: [8]u8 = undefined;
    io.random(&random);
    const directory = try std.fmt.allocPrint(allocator, ".zig-cache/bytecode-cache-long-{x}", .{std.mem.readInt(u64, &random, .little)});
    defer allocator.free(directory);
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    const version = "0123456789abcdef0123456789abcdef0123";
    const fingerprint = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    const key = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const path = cache.artifactPath(allocator, directory, version, fingerprint, key, key) orelse return error.ExpectedArtifactPath;
    defer allocator.free(path);
    const basename = path[directory.len + 1 ..];
    try std.testing.expect(basename.len + 32 > 255);
    try std.testing.expect(basename.len <= 255);
    cache.writeAtomically(io, allocator, path, "payload");
    const read = cache.read(io, allocator, path) orelse return error.ExpectedArtifact;
    defer allocator.free(read);
    try std.testing.expectEqualStrings("payload", read);
}

test "component length and sha256 digest boundaries are enforced" {
    const safe_64: [64]u8 = @splat('a');
    const safe_65: [65]u8 = @splat('a');
    const hex_63: [63]u8 = @splat('0');
    const hex_64: [64]u8 = @splat('0');
    const hex_65: [65]u8 = @splat('0');
    try std.testing.expect(cache.isSafeComponent(&safe_64));
    try std.testing.expect(!cache.isSafeComponent(&safe_65));
    try std.testing.expect(!cache.isSha256Hex(&hex_63));
    try std.testing.expect(cache.isSha256Hex(&hex_64));
    try std.testing.expect(!cache.isSha256Hex(&hex_65));
}

test "Android directory creation handles nested and root paths" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var name: [96]u8 = undefined;
    var random: [8]u8 = undefined;
    io.random(&random);
    const directory = try std.fmt.bufPrint(&name, ".zig-cache/bytecode-cache-android-{x}", .{std.mem.readInt(u64, &random, .little)});
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    try std.testing.expect(cache.createAndroidDirPath(std.testing.allocator, directory));
    try std.testing.expect(cache.createAndroidDirPath(std.testing.allocator, directory));
    try std.testing.expect(cache.createAndroidDirPath(std.testing.allocator, ""));
}
