//! Binary plist encoder with safe partial-encode cleanup and preserved date fidelity.

const std = @import("std");
const plist = @import("plist.zig");

const Allocator = std.mem.Allocator;
const Error = plist.Error;
const Value = plist.Value;

const Ref = u32;
const DictRefs = struct {
    keys: []Ref,
    values: []Ref,
};

const Node = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    real: f64,
    date: f64,
    string: []const u8,
    data: []const u8,
    array: []Ref,
    dict: DictRefs,
    uid: u64,
};

pub fn encode(allocator: Allocator, value: Value) Error![]u8 {
    var encoder = Encoder{ .allocator = allocator };
    defer encoder.deinit();
    const top = try encoder.add(value);
    return encoder.finish(top);
}

const Encoder = struct {
    allocator: Allocator,
    nodes: std.ArrayListUnmanaged(Node) = .empty,

    fn deinit(self: *Encoder) void {
        for (self.nodes.items) |node| switch (node) {
            .array => |refs| self.allocator.free(refs),
            .dict => |dict| {
                self.allocator.free(dict.keys);
                self.allocator.free(dict.values);
            },
            else => {},
        };
        self.nodes.deinit(self.allocator);
    }

    fn add(self: *Encoder, value: Value) Error!Ref {
        const index: Ref = std.math.cast(Ref, self.nodes.items.len) orelse return error.InvalidPlist;
        try self.nodes.append(self.allocator, .null);
        // Do not pop on recursive failure because child containers appended later own heap slices freed in `Encoder.deinit`.
        const node: Node = switch (value) {
            .null => .null,
            .boolean => |flag| .{ .boolean = flag },
            .integer => |number| .{ .integer = number },
            .real => |number| .{ .real = number },
            .date => |number| .{ .date = number },
            .string => |text| .{ .string = text },
            .data => |bytes| .{ .data = bytes },
            .uid => |id| .{ .uid = id },
            .array => |items| blk: {
                const refs = try self.allocator.alloc(Ref, items.len);
                errdefer self.allocator.free(refs);
                for (items, 0..) |item, i| refs[i] = try self.add(item);
                break :blk .{ .array = refs };
            },
            .dict => |entries| blk: {
                const keys = try self.allocator.alloc(Ref, entries.len);
                errdefer self.allocator.free(keys);
                const values = try self.allocator.alloc(Ref, entries.len);
                errdefer self.allocator.free(values);
                for (entries, 0..) |entry, i| {
                    keys[i] = try self.add(.{ .string = entry.key });
                    values[i] = try self.add(entry.value);
                }
                break :blk .{ .dict = .{ .keys = keys, .values = values } };
            },
        };
        self.nodes.items[index] = node;
        return index;
    }

    fn finish(self: *Encoder, top: Ref) Error![]u8 {
        const count = self.nodes.items.len;
        const ref_size: u8 = bytesNeeded(count);
        var encoded = try self.allocator.alloc([]u8, count);
        var encoded_count: usize = 0;
        defer {
            for (encoded[0..encoded_count]) |bytes| self.allocator.free(bytes);
            self.allocator.free(encoded);
        }
        var body_len: usize = 0;
        for (self.nodes.items, 0..) |node, i| {
            encoded[i] = try self.encodeNode(node, ref_size);
            encoded_count += 1;
            body_len = std.math.add(usize, body_len, encoded[i].len) catch return error.InvalidPlist;
        }

        const table_offset = std.math.add(usize, plist.header_size, body_len) catch return error.InvalidPlist;
        const offset_size: u8 = bytesNeeded(table_offset);
        const table_len = std.math.mul(usize, count, offset_size) catch return error.InvalidPlist;
        const total = std.math.add(usize, table_offset, std.math.add(usize, table_len, plist.trailer_size) catch return error.InvalidPlist) catch return error.InvalidPlist;
        const out = try self.allocator.alloc(u8, total);
        errdefer self.allocator.free(out);
        @memset(out, 0);
        @memcpy(out[0..plist.header_size], "bplist00");

        var offset: usize = plist.header_size;
        for (encoded, 0..) |bytes, i| {
            writeBigEndian(out[table_offset + i * offset_size ..][0..offset_size], offset, offset_size);
            @memcpy(out[offset..][0..bytes.len], bytes);
            offset += bytes.len;
        }

        var trailer = out[total - plist.trailer_size ..][0..plist.trailer_size];
        @memset(trailer, 0);
        trailer[6] = offset_size;
        trailer[7] = ref_size;
        std.mem.writeInt(u64, trailer[8..16], count, .big);
        std.mem.writeInt(u64, trailer[16..24], top, .big);
        std.mem.writeInt(u64, trailer[24..32], table_offset, .big);
        return out;
    }

    fn encodeNode(self: *Encoder, node: Node, ref_size: u8) Error![]u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(self.allocator);
        switch (node) {
            .null => try out.append(self.allocator, 0x00),
            .boolean => |flag| try out.append(self.allocator, if (flag) 0x09 else 0x08),
            .integer => |number| {
                try out.append(self.allocator, 0x13);
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(i64, &bytes, number, .big);
                try out.appendSlice(self.allocator, &bytes);
            },
            .real => |number| {
                try out.append(self.allocator, 0x23);
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(u64, &bytes, @bitCast(number), .big);
                try out.appendSlice(self.allocator, &bytes);
            },
            .date => |number| {
                try out.append(self.allocator, 0x33);
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(u64, &bytes, @bitCast(number), .big);
                try out.appendSlice(self.allocator, &bytes);
            },
            .string => |text| {
                if (std.unicode.utf8ValidateSlice(text) and isAscii(text)) {
                    try appendCount(&out, self.allocator, 0x50, text.len);
                    try out.appendSlice(self.allocator, text);
                } else {
                    const units = try utf16Units(self.allocator, text);
                    defer self.allocator.free(units);
                    try appendCount(&out, self.allocator, 0x60, units.len);
                    for (units) |unit| {
                        var bytes: [2]u8 = undefined;
                        std.mem.writeInt(u16, &bytes, unit, .big);
                        try out.appendSlice(self.allocator, &bytes);
                    }
                }
            },
            .data => |bytes| {
                try appendCount(&out, self.allocator, 0x40, bytes.len);
                try out.appendSlice(self.allocator, bytes);
            },
            .uid => |id| {
                var size: usize = 1;
                while (size < 8 and id >= (@as(u64, 1) << @intCast(size * 8))) size += 1;
                try out.append(self.allocator, 0x80 | @as(u8, @intCast(size - 1)));
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(u64, &bytes, id, .big);
                try out.appendSlice(self.allocator, bytes[8 - size ..]);
            },
            .array => |refs| {
                try appendCount(&out, self.allocator, 0xA0, refs.len);
                for (refs) |ref| try appendRef(&out, self.allocator, ref, ref_size);
            },
            .dict => |dict| {
                try appendCount(&out, self.allocator, 0xD0, dict.keys.len);
                for (dict.keys) |ref| try appendRef(&out, self.allocator, ref, ref_size);
                for (dict.values) |ref| try appendRef(&out, self.allocator, ref, ref_size);
            },
        }
        return out.toOwnedSlice(self.allocator);
    }
};

fn appendCount(out: *std.ArrayListUnmanaged(u8), allocator: Allocator, marker: u8, count: usize) Error!void {
    if (count < 15) {
        try out.append(allocator, marker | @as(u8, @intCast(count)));
        return;
    }
    try out.append(allocator, marker | 0x0F);
    var size: usize = 1;
    var marker_bits: u8 = 0;
    while (size < 8 and count > maxForSize(@intCast(marker_bits + 1))) {
        size <<= 1;
        marker_bits += 1;
    }
    try out.append(allocator, 0x10 | marker_bits);
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, count, .big);
    try out.appendSlice(allocator, bytes[8 - size ..]);
}

fn appendRef(out: *std.ArrayListUnmanaged(u8), allocator: Allocator, ref: Ref, ref_size: u8) Error!void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, ref, .big);
    try out.appendSlice(allocator, bytes[8 - ref_size ..]);
}

fn writeBigEndian(out: []u8, value: usize, size: u8) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .big);
    @memcpy(out, bytes[8 - size ..]);
}

pub fn bytesNeeded(count: usize) u8 {
    if (count <= 0xFF) return 1;
    if (count <= 0xFFFF) return 2;
    if (count <= 0xFFFFFF) return 3;
    if (count <= 0xFFFFFFFF) return 4;
    return 8;
}

fn maxForSize(size: u8) usize {
    var value: usize = 1;
    var i: u8 = 0;
    while (i < size) : (i += 1) value = std.math.mul(usize, value, 256) catch return std.math.maxInt(usize);
    return value - 1;
}

fn isAscii(text: []const u8) bool {
    for (text) |byte| if (byte >= 0x80) return false;
    return true;
}

fn utf16Units(allocator: Allocator, text: []const u8) Error![]u16 {
    var out = std.ArrayListUnmanaged(u16).empty;
    errdefer out.deinit(allocator);
    var view = std.unicode.Utf8View.init(text) catch return error.InvalidPlist;
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |code| {
        if (code <= 0xFFFF) {
            try out.append(allocator, @intCast(code));
        } else {
            const value = code - 0x10000;
            try out.append(allocator, @intCast(0xD800 + (value >> 10)));
            try out.append(allocator, @intCast(0xDC00 + (value & 0x3FF)));
        }
    }
    return out.toOwnedSlice(allocator);
}
