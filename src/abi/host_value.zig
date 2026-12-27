const std = @import("std");
const host_value = @import("../host_value.zig");

pub const tag_undefined = host_value.tag_undefined;
pub const tag_number = host_value.tag_number;
pub const tag_string = host_value.tag_string;
pub const HostValue = host_value.HostValue;
pub const HostFn = host_value.HostFn;
pub const clear = host_value.clear;

pub fn dupeCString(allocator: std.mem.Allocator, slice: []const u8) ?[*:0]u8 {
    const z = allocator.allocSentinel(u8, slice.len, 0) catch return null;
    @memcpy(z, slice);
    return z.ptr;
}
