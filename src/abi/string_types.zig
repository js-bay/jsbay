pub const Utf8 = extern struct { data: ?[*]const u8, len: usize };
pub const Utf16 = extern struct { data: ?[*]const u16, len: usize };
pub const Utf16Buffer = extern struct { data: ?[*]u16, len: usize };
pub const Bytes = extern struct { data: ?[*]u8, len: usize };
