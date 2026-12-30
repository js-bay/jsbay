//! Integrity envelope for serialized bytecode buffers.
//!
//! Format (little-endian):
//!   [0..4)   magic: "JSBC"
//!   [4..8)   version: u32 = 1
//!   [8..16)  payload_len: u64
//!   [16..48) sha256: [32]u8 over header[0..16] || payload
//!   [48..)   payload bytes

const std = @import("std");

pub const MAGIC = [4]u8{ 'J', 'S', 'B', 'C' };
pub const VERSION: u32 = 1;
pub const HEADER_LEN: usize = 48;

pub fn wrap(allocator: std.mem.Allocator, payload: []const u8) error{OutOfMemory}![]u8 {
    if (payload.len == 0) return error.OutOfMemory;
    const total = std.math.add(usize, HEADER_LEN, payload.len) catch return error.OutOfMemory;
    const buf = try allocator.alloc(u8, total);
    @memcpy(buf[0..4], &MAGIC);
    std.mem.writeInt(u32, buf[4..8], VERSION, .little);
    std.mem.writeInt(u64, buf[8..16], payload.len, .little);
    @memcpy(buf[HEADER_LEN..], payload);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(buf[0..16]);
    hasher.update(payload);
    hasher.final(buf[16..48]);
    return buf;
}

pub fn unwrap(bytes: []const u8) ?[]const u8 {
    if (bytes.len <= HEADER_LEN) return null;
    if (!std.mem.eql(u8, bytes[0..4], &MAGIC)) return null;
    if (std.mem.readInt(u32, bytes[4..8], .little) != VERSION) return null;
    const payload_len = std.mem.readInt(u64, bytes[8..16], .little);
    if (payload_len == 0 or payload_len != bytes.len - HEADER_LEN) return null;

    const payload = bytes[HEADER_LEN..];
    var expected: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(bytes[0..16]);
    hasher.update(payload);
    hasher.final(&expected);
    if (!std.mem.eql(u8, &expected, bytes[16..48])) return null;
    return payload;
}

test "bytecode_envelope: wrap/unwrap roundtrip and bit-flip rejection" {
    const testing = std.testing;
    const payload = "example-bytecode-payload";
    const wrapped = try wrap(testing.allocator, payload);
    defer testing.allocator.free(wrapped);

    try testing.expectEqualStrings(payload, unwrap(wrapped).?);

    for (0..wrapped.len) |i| {
        wrapped[i] ^= 0x55;
        try testing.expect(unwrap(wrapped) == null);
        wrapped[i] ^= 0x55;
    }
    try testing.expectEqualStrings(payload, unwrap(wrapped).?);
}
