//! Public C ABI bindings translated from the shipped jsbay headers.

pub const raw = @import("jsbay_c_abi");

pub fn utf8(slice: []const u8) raw.jsbay_utf8_t {
    return .{
        .data = if (slice.len == 0) null else slice.ptr,
        .len = slice.len,
    };
}

pub fn bytesToSlice(b: raw.jsbay_bytes_t) []const u8 {
    if (b.data == null or b.len == 0) return &.{};
    return b.data[0..b.len];
}
