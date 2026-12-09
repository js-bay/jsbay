//! Binary plist encoding, decoding, and boundary regression tests.

const std = @import("std");
const plist = @import("plist.zig");

const Value = plist.Value;
const parse = plist.parse;
const encode = plist.encode;

test "a plist that references one object twice does not cost exponential time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Object 0 holds an integer; every following object is an array of two references to the previous one, so the graph has 40 levels and 2^40 paths.
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    try bytes.appendSlice(allocator, "bplist00");
    var offsets: std.ArrayListUnmanaged(u64) = .empty;
    const levels: u64 = 40;
    var object: u64 = 0;
    while (object <= levels) : (object += 1) {
        try offsets.append(allocator, bytes.items.len);
        if (object == 0) {
            try bytes.appendSlice(allocator, &.{ 0x10, 0x07 });
            continue;
        }
        const previous: u8 = @intCast(object - 1);
        try bytes.appendSlice(allocator, &.{ 0xA2, previous, previous });
    }
    const table_start = bytes.items.len;
    var word: [8]u8 = undefined;
    for (offsets.items) |offset| {
        std.mem.writeInt(u32, word[0..4], @intCast(offset), .big);
        try bytes.appendSlice(allocator, word[0..4]);
    }
    try bytes.appendSlice(allocator, &.{ 0, 0, 0, 0, 0, 0, 4, 1 });
    std.mem.writeInt(u64, &word, offsets.items.len, .big);
    try bytes.appendSlice(allocator, &word);
    std.mem.writeInt(u64, &word, offsets.items.len - 1, .big);
    try bytes.appendSlice(allocator, &word);
    std.mem.writeInt(u64, &word, table_start, .big);
    try bytes.appendSlice(allocator, &word);

    const value = try parse(allocator, bytes.items);
    var current = value;
    var remaining: u64 = levels;
    while (remaining > 1) : (remaining -= 1) {
        const left = current.array[0];
        const right = current.array[1];
        try std.testing.expect(left.array.ptr == right.array.ptr);
        current = left;
    }
    try std.testing.expectEqual(@as(i64, 7), current.array[0].integer);
}

test "decode a plist produced by the platform serializer" {
    const fixture = [_]u8{
        0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x30, 0x30, 0xd1, 0x01, 0x02, 0x51, 0x61, 0x51, 0x62, 0x08,
        0x0b, 0x0d, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x0f,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try parse(arena.allocator(), &fixture);
    try std.testing.expectEqualStrings("b", value.getString("a").?);
}

test "round trip the relay envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const envelope = Value{ .dict = &.{
        .{ .key = "messageName", .value = .{ .string = "_rpc_reportIdentifier:" } },
        .{ .key = "userInfo", .value = .{ .dict = &.{
            .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = "6F9B3A0E-1111-2222-3333-444455556666" } },
            .{ .key = "WIRPageIdentifierKey", .value = .{ .integer = 1 } },
        } } },
    } };

    const bytes = try encode(allocator, envelope);
    const decoded = try parse(allocator, bytes);
    try std.testing.expectEqualStrings("_rpc_reportIdentifier:", decoded.getString("messageName").?);
    const info = decoded.get("userInfo").?;
    try std.testing.expectEqualStrings("6F9B3A0E-1111-2222-3333-444455556666", info.getString("WIRConnectionIdentifierKey").?);
    try std.testing.expectEqual(@as(i64, 1), info.getInt("WIRPageIdentifierKey").?);
}

test "round trip long strings, non-ASCII, and dates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const long = try allocator.alloc(u8, 300);
    @memset(long, 'x');
    const payload = "{\"id\":1,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}";
    const value = Value{ .dict = &.{
        .{ .key = "long", .value = .{ .string = long } },
        .{ .key = "unicode", .value = .{ .string = "hello-π-🚀" } },
        .{ .key = "payload", .value = .{ .data = payload } },
        .{ .key = "ts", .value = .{ .date = 42.5 } },
    } };
    const bytes = try encode(allocator, value);
    const decoded = try parse(allocator, bytes);
    try std.testing.expectEqualStrings(long, decoded.getString("long").?);
    try std.testing.expectEqualStrings("hello-π-🚀", decoded.getString("unicode").?);
    try std.testing.expectEqualStrings(payload, decoded.get("payload").?.data);
    try std.testing.expectEqual(@as(f64, 42.5), decoded.get("ts").?.date);
}

test "truncated plist container rejects huge declared counts before allocating" {
    const crafted = [_]u8{
        'b',  'p',  'l',  'i',  's',  't',  '0',  '0',
        0xaf, 0x13, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x12,
    };
    try std.testing.expectError(error.Truncated, parse(std.testing.allocator, &crafted));
}

fn buildSingleObjectBplist(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "bplist00");
    try out.appendSlice(allocator, body);
    const table_offset = out.items.len;
    try out.append(allocator, 8);
    var trailer: [32]u8 = @splat(0);
    trailer[6] = 1;
    trailer[7] = 1;
    std.mem.writeInt(u64, trailer[8..16], 1, .big);
    std.mem.writeInt(u64, trailer[16..24], 0, .big);
    std.mem.writeInt(u64, trailer[24..32], table_offset, .big);
    try out.appendSlice(allocator, &trailer);
    return out.toOwnedSlice(allocator);
}

test "1, 2, and 4 byte binary plist integers decode as unsigned and 8 byte decodes as signed" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { body: []const u8, expected: i64 }{
        .{ .body = &.{ 0x10, 0xC8 }, .expected = 200 },
        .{ .body = &.{ 0x11, 0x80, 0x00 }, .expected = 32768 },
        .{ .body = &.{ 0x12, 0x80, 0x00, 0x00, 0x00 }, .expected = 2_147_483_648 },
        .{ .body = &.{ 0x13, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF }, .expected = -1 },
    };
    for (cases) |c| {
        const raw = try buildSingleObjectBplist(allocator, c.body);
        defer allocator.free(raw);
        const decoded = try parse(allocator, raw);
        try std.testing.expectEqual(c.expected, decoded.integer);
    }
}

test "encoder error paths free only initialized slices and release nested containers" {
    const allocator = std.testing.allocator;
    const bad_utf8 = "\xff\xfe";
    const nested = [_]Value{
        .{ .array = &.{.{ .integer = 1 }} },
        .{ .dict = &.{.{ .key = "k", .value = .{ .string = "v" } }} },
        .{ .string = bad_utf8 },
    };
    try std.testing.expectError(error.InvalidPlist, encode(allocator, .{ .array = &nested }));
}

test "decoder rejects non-ASCII 0x5 strings, oversized UIDs, header offsets, and frees partial child allocations on failure" {
    const allocator = std.testing.allocator;
    const non_ascii = try buildSingleObjectBplist(allocator, &.{ 0x51, 0x80 });
    defer allocator.free(non_ascii);
    try std.testing.expectError(error.InvalidPlist, parse(allocator, non_ascii));

    const oversized_uid = try buildSingleObjectBplist(allocator, &.{ 0x88, 1, 2, 3, 4, 5, 6, 7, 8, 9 });
    defer allocator.free(oversized_uid);
    try std.testing.expectError(error.InvalidPlist, parse(allocator, oversized_uid));

    // Array with valid UTF-16 child object 1 followed by invalid object 2 frees child 1 cleanly on error.
    var partial = std.ArrayListUnmanaged(u8).empty;
    defer partial.deinit(allocator);
    try partial.appendSlice(allocator, "bplist00");
    const off0 = partial.items.len;
    try partial.appendSlice(allocator, &.{ 0xA2, 1, 2 });
    const off1 = partial.items.len;
    try partial.appendSlice(allocator, &.{ 0x62, 0x00, 'o', 0x00, 'k' });
    const off2 = partial.items.len;
    try partial.append(allocator, 0x06);
    const table_start = partial.items.len;
    try partial.appendSlice(allocator, &.{ @intCast(off0), @intCast(off1), @intCast(off2) });
    var trailer: [32]u8 = @splat(0);
    trailer[6] = 1;
    trailer[7] = 1;
    std.mem.writeInt(u64, trailer[8..16], 3, .big);
    std.mem.writeInt(u64, trailer[16..24], 0, .big);
    std.mem.writeInt(u64, trailer[24..32], table_start, .big);
    try partial.appendSlice(allocator, &trailer);
    try std.testing.expectError(error.InvalidPlist, parse(allocator, partial.items));
}

fn freeTree(allocator: std.mem.Allocator, value: Value) void {
    switch (value) {
        .string => |text| allocator.free(text),
        .data => |bytes| allocator.free(bytes),
        .array => |items| {
            for (items) |item| freeTree(allocator, item);
            allocator.free(items);
        },
        .dict => |entries| {
            for (entries) |entry| {
                allocator.free(entry.key);
                freeTree(allocator, entry.value);
            }
            allocator.free(entries);
        },
        else => {},
    }
}

test "decoder handles OOM across deeply nested arrays and dicts without double-free" {
    const leaf = Value{ .dict = &.{
        .{ .key = "k1", .value = .{ .array = &.{ .{ .integer = 1 }, .{ .string = "a" } } } },
        .{ .key = "k2", .value = .{ .array = &.{ .{ .integer = 2 }, .{ .string = "b" } } } },
    } };
    var dicts: [10]Value = undefined;
    var entries_storage: [10][1]plist.Entry = undefined;
    for (0..10) |i| {
        entries_storage[i] = .{.{ .key = "nested", .value = if (i == 0) leaf else .{ .array = dicts[i - 1 .. i] } }};
        dicts[i] = .{ .dict = &entries_storage[i] };
    }
    const raw = try encode(std.testing.allocator, .{ .array = &dicts });
    defer std.testing.allocator.free(raw);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        if (parse(failing.allocator(), raw)) |val| {
            freeTree(failing.allocator(), val);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "bytesNeeded uses 8-byte offsets above 4 GiB" {
    const encoder = @import("plist_encode.zig");
    try std.testing.expectEqual(@as(u8, 4), encoder.bytesNeeded(0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u8, 8), encoder.bytesNeeded(@as(usize, 0x1_0000_0000)));
}

test "parse duplicates 0x4 data and 0x5 ascii strings independently of input buffer lifetime" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const encoded = try encode(std.testing.allocator, .{ .dict = &.{
        .{ .key = "selector", .value = .{ .string = "_rpc_reportConnectedApplicationList:" } },
        .{ .key = "icon", .value = .{ .data = "PNGDATA" } },
    } });
    const parsed = try parse(arena.allocator(), encoded);
    @memset(encoded, 0);
    std.testing.allocator.free(encoded);

    try std.testing.expectEqualStrings("_rpc_reportConnectedApplicationList:", parsed.getString("selector").?);
    try std.testing.expectEqualStrings("PNGDATA", parsed.get("icon").?.data);
}
