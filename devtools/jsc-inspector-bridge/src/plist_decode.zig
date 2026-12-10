//! Binary plist decoder implementing safe bounds, DAG memoization, and error cleanup.

const std = @import("std");
const plist = @import("plist.zig");

const Allocator = std.mem.Allocator;
const Error = plist.Error;
const Entry = plist.Entry;
const Value = plist.Value;

pub fn parse(allocator: Allocator, bytes: []const u8) Error!Value {
    if (bytes.len < plist.header_size + plist.trailer_size) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..plist.header_size], "bplist00")) return error.UnsupportedVersion;

    const trailer = bytes[bytes.len - plist.trailer_size ..];
    const offset_size = trailer[6];
    const ref_size = trailer[7];
    const object_count = std.mem.readInt(u64, trailer[8..16], .big);
    const top_object = std.mem.readInt(u64, trailer[16..24], .big);
    const table_offset = std.mem.readInt(u64, trailer[24..32], .big);

    if (offset_size == 0 or offset_size > 8 or ref_size == 0 or ref_size > 8) return error.InvalidPlist;
    if (object_count == 0 or object_count > plist.max_objects) return error.InvalidPlist;
    if (top_object >= object_count) return error.InvalidPlist;

    const table_start = std.math.cast(usize, table_offset) orelse return error.InvalidPlist;
    const count_usize = std.math.cast(usize, object_count) orelse return error.InvalidPlist;
    const table_bytes = std.math.mul(usize, count_usize, offset_size) catch return error.InvalidPlist;
    if (table_start < plist.header_size or table_start > bytes.len - plist.trailer_size) return error.InvalidPlist;
    if (bytes.len - plist.trailer_size - table_start < table_bytes) return error.Truncated;

    var cache = std.AutoHashMapUnmanaged(u64, Value).empty;
    defer cache.deinit(allocator);
    var parser = Parser{
        .allocator = allocator,
        .bytes = bytes,
        .table_start = table_start,
        .offset_size = offset_size,
        .ref_size = ref_size,
        .object_count = object_count,
        .cache = &cache,
    };
    defer parser.deinitTrackers();
    errdefer parser.freeOwned();
    return parser.object(top_object, 0);
}

const Parser = struct {
    allocator: Allocator,
    bytes: []const u8,
    table_start: usize,
    offset_size: u8,
    ref_size: u8,
    object_count: u64,
    cache: *std.AutoHashMapUnmanaged(u64, Value),
    owned_bytes: std.ArrayListUnmanaged([]const u8) = .empty,
    owned_arrays: std.ArrayListUnmanaged([]const Value) = .empty,
    owned_dicts: std.ArrayListUnmanaged([]const Entry) = .empty,

    fn deinitTrackers(self: *Parser) void {
        self.owned_bytes.deinit(self.allocator);
        self.owned_arrays.deinit(self.allocator);
        self.owned_dicts.deinit(self.allocator);
    }

    fn freeOwned(self: *Parser) void {
        for (self.owned_bytes.items) |slice| self.allocator.free(slice);
        for (self.owned_arrays.items) |slice| self.allocator.free(slice);
        for (self.owned_dicts.items) |slice| self.allocator.free(slice);
    }

    fn trackBytes(self: *Parser, slice: []const u8) Error!void {
        errdefer self.allocator.free(slice);
        try self.owned_bytes.append(self.allocator, slice);
    }

    fn trackArray(self: *Parser, slice: []const Value) Error!void {
        try self.owned_arrays.append(self.allocator, slice);
    }

    fn trackDict(self: *Parser, slice: []const Entry) Error!void {
        try self.owned_dicts.append(self.allocator, slice);
    }

    fn objectOffset(self: Parser, index: u64) Error!usize {
        if (index >= self.object_count) return error.InvalidPlist;
        const idx = std.math.cast(usize, index) orelse return error.InvalidPlist;
        const step = std.math.mul(usize, idx, self.offset_size) catch return error.InvalidPlist;
        const entry = self.table_start + step;
        const offset = plist.readUInt(self.bytes[entry .. entry + self.offset_size]);
        if (offset < plist.header_size or offset >= self.table_start) return error.InvalidPlist;
        return std.math.cast(usize, offset) orelse error.InvalidPlist;
    }

    fn object(self: *Parser, index: u64, depth: u8) Error!Value {
        if (depth >= plist.max_depth) return error.DepthLimit;
        if (self.cache.get(index)) |cached| return cached;
        var cursor = try self.objectOffset(index);
        const value = try self.objectBody(&cursor, depth);
        try self.cache.put(self.allocator, index, value);
        return value;
    }

    fn objectBody(self: *Parser, cursor: *usize, depth: u8) Error!Value {
        const marker = (try self.take(cursor, 1))[0];
        const kind = marker >> 4;
        const low: u8 = marker & 0x0F;
        return switch (kind) {
            0x0 => switch (low) {
                0x0 => .null,
                0x8 => .{ .boolean = false },
                0x9 => .{ .boolean = true },
                else => error.InvalidPlist,
            },
            0x1 => {
                const byte_count = intSize(low) orelse return error.InvalidPlist;
                const raw = try self.take(cursor, byte_count);
                return .{ .integer = decodeInteger(raw) };
            },
            0x2 => {
                const raw = try self.take(cursor, intSize(low) orelse return error.InvalidPlist);
                return .{ .real = try decodeFloat(raw) };
            },
            0x3 => {
                if (low != 3) return error.InvalidPlist;
                const raw = try self.take(cursor, 8);
                return .{ .date = @bitCast(std.mem.readInt(u64, raw[0..8], .big)) };
            },
            0x4 => {
                const copy = try self.allocator.dupe(u8, try self.take(cursor, try self.length(low, cursor)));
                try self.trackBytes(copy);
                return .{ .data = copy };
            },
            0x5 => {
                const raw = try self.take(cursor, try self.length(low, cursor));
                if (!isAscii(raw)) return error.InvalidPlist;
                const copy = try self.allocator.dupe(u8, raw);
                try self.trackBytes(copy);
                return .{ .string = copy };
            },
            0x6 => {
                const units = try self.length(low, cursor);
                const byte_count = std.math.mul(usize, units, 2) catch return error.InvalidPlist;
                const decoded = try decodeUtf16(self.allocator, try self.take(cursor, byte_count));
                try self.trackBytes(decoded);
                return .{ .string = decoded };
            },
            0x8 => {
                if (low >= 8) return error.InvalidPlist;
                return .{ .uid = plist.readUInt(try self.take(cursor, @as(usize, low) + 1)) };
            },
            0xA => try self.parseArray(try self.length(low, cursor), cursor, depth),
            0xD => try self.parseDict(try self.length(low, cursor), cursor, depth),
            else => error.InvalidPlist,
        };
    }

    fn parseArray(self: *Parser, count: usize, cursor: *usize, depth: u8) Error!Value {
        try self.ensureCollectionBytes(cursor.*, count, 1);
        const refs_start = cursor.*;
        cursor.* += count * self.ref_size;
        const items = try self.allocator.alloc(Value, count);
        errdefer self.allocator.free(items);
        var refs = refs_start;
        for (items) |*item| item.* = try self.object(try self.ref(&refs), depth + 1);
        try self.trackArray(items);
        return .{ .array = items };
    }

    fn parseDict(self: *Parser, count: usize, cursor: *usize, depth: u8) Error!Value {
        try self.ensureCollectionBytes(cursor.*, count, 2);
        const keys_start = cursor.*;
        const refs_bytes = count * self.ref_size;
        cursor.* += 2 * refs_bytes;
        const entries = try self.allocator.alloc(Entry, count);
        errdefer self.allocator.free(entries);
        var keys = keys_start;
        var values = keys_start + refs_bytes;
        for (entries) |*entry| {
            const key = try self.object(try self.ref(&keys), depth + 1);
            entry.key = switch (key) {
                .string => |text| text,
                else => return error.InvalidPlist,
            };
            entry.value = try self.object(try self.ref(&values), depth + 1);
        }
        try self.trackDict(entries);
        return .{ .dict = entries };
    }

    fn length(self: Parser, low: u8, cursor: *usize) Error!usize {
        if (low < 0x0F) return low;
        const marker = (try self.take(cursor, 1))[0];
        if ((marker >> 4) != 0x1) return error.InvalidPlist;
        const size = intSize(marker & 0x0F) orelse return error.InvalidPlist;
        const raw = try self.take(cursor, size);
        return std.math.cast(usize, plist.readUInt(raw)) orelse return error.InvalidPlist;
    }

    fn ref(self: Parser, cursor: *usize) Error!u64 {
        return plist.readUInt(try self.take(cursor, self.ref_size));
    }

    fn ensureCollectionBytes(self: Parser, cursor: usize, count: usize, refs_per_item: usize) Error!void {
        if (cursor > self.table_start) return error.Truncated;
        const remaining = self.table_start - cursor;
        const needed = std.math.mul(usize, count, std.math.mul(usize, refs_per_item, self.ref_size) catch return error.InvalidPlist) catch return error.Truncated;
        if (needed > remaining) return error.Truncated;
    }

    fn take(self: Parser, cursor: *usize, count: usize) Error![]const u8 {
        if (cursor.* > self.table_start or count > self.table_start - cursor.*) return error.Truncated;
        const slice = self.bytes[cursor.* .. cursor.* + count];
        cursor.* += count;
        return slice;
    }
};

fn intSize(low: u8) ?usize {
    return switch (low) {
        0 => 1,
        1 => 2,
        2 => 4,
        3 => 8,
        else => null,
    };
}

fn decodeInteger(raw: []const u8) i64 {
    return switch (raw.len) {
        // Apple bplist00 stores 1, 2, and 4 byte ints unsigned; negative ints use 8 byte two's complement.
        1 => @as(i64, raw[0]),
        2 => @as(i64, std.mem.readInt(u16, raw[0..2], .big)),
        4 => @as(i64, std.mem.readInt(u32, raw[0..4], .big)),
        8 => @bitCast(std.mem.readInt(u64, raw[0..8], .big)),
        else => 0,
    };
}

fn decodeFloat(raw: []const u8) Error!f64 {
    return switch (raw.len) {
        4 => @as(f32, @bitCast(std.mem.readInt(u32, raw[0..4], .big))),
        8 => @bitCast(std.mem.readInt(u64, raw[0..8], .big)),
        else => error.InvalidPlist,
    };
}

fn isAscii(text: []const u8) bool {
    for (text) |byte| if (byte >= 0x80) return false;
    return true;
}

fn decodeUtf16(allocator: Allocator, raw: []const u8) Error![]const u8 {
    if (raw.len % 2 != 0) return error.InvalidPlist;
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < raw.len) {
        const unit = plist.readUInt(raw[index .. index + 2]);
        index += 2;
        var code: u21 = @intCast(unit);
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            if (index >= raw.len) return error.InvalidPlist;
            const low = plist.readUInt(raw[index .. index + 2]);
            index += 2;
            if (low < 0xDC00 or low > 0xDFFF) return error.InvalidPlist;
            code = 0x10000 + ((@as(u21, @intCast(unit - 0xD800)) << 10) | @as(u21, @intCast(low - 0xDC00)));
        } else if (unit >= 0xDC00 and unit <= 0xDFFF) {
            return error.InvalidPlist;
        }
        var buffer: [4]u8 = undefined;
        const utf8_len = std.unicode.utf8Encode(code, &buffer) catch return error.InvalidPlist;
        try out.appendSlice(allocator, buffer[0..utf8_len]);
    }
    return out.toOwnedSlice(allocator);
}
