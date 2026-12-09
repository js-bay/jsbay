//! Binary property-list support for the WebKit Inspector Relay envelope.
//!
//! The relay transports JSON protocol messages inside `WIRSocketDataKey` data values, but the envelope itself (message name plus user info) is a binary plist. The bridge needs only the value kinds the relay uses: dictionaries, arrays, strings, integers, booleans, data, real numbers, dates, and UIDs. Unsupported object kinds are reported as invalid input.

const std = @import("std");
const decode_impl = @import("plist_decode.zig");
const encode_impl = @import("plist_encode.zig");

const Allocator = std.mem.Allocator;

test {
    _ = @import("plist_test.zig");
}

pub const Error = error{
    InvalidPlist,
    Truncated,
    UnsupportedVersion,
    DepthLimit,
    OutOfMemory,
};

pub const Entry = struct {
    key: []const u8,
    value: Value,
};

pub const Value = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    real: f64,
    date: f64,
    string: []const u8,
    data: []const u8,
    array: []const Value,
    dict: []const Entry,
    uid: u64,

    pub fn get(self: Value, key: []const u8) ?Value {
        return switch (self) {
            .dict => |entries| for (entries) |entry| {
                if (std.mem.eql(u8, entry.key, key)) return entry.value;
            } else null,
            else => null,
        };
    }

    pub fn getString(self: Value, key: []const u8) ?[]const u8 {
        const value = self.get(key) orelse return null;
        return switch (value) {
            .string => |text| text,
            else => null,
        };
    }

    pub fn getInt(self: Value, key: []const u8) ?i64 {
        const value = self.get(key) orelse return null;
        return switch (value) {
            .integer => |number| number,
            else => null,
        };
    }

    pub fn getBool(self: Value, key: []const u8) ?bool {
        const value = self.get(key) orelse return null;
        return switch (value) {
            .boolean => |flag| flag,
            else => null,
        };
    }
};

pub const header_size: usize = 8;
pub const max_depth: u8 = 64;
pub const max_objects: u64 = 1 << 20;
pub const trailer_size: usize = 32;

/// Parses a binary plist. All strings, data blobs, and containers are allocated from `allocator`.
pub fn parse(allocator: Allocator, bytes: []const u8) Error!Value {
    return decode_impl.parse(allocator, bytes);
}

/// Encodes a binary plist. The returned slice is allocated from `allocator` and owned by the caller.
pub fn encode(allocator: Allocator, value: Value) Error![]u8 {
    return encode_impl.encode(allocator, value);
}

pub fn readUInt(raw: []const u8) u64 {
    var value: u64 = 0;
    for (raw) |byte| value = (value << 8) | byte;
    return value;
}
