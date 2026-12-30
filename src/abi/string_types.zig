const builtin = @import("builtin");

// Zig 0.17 lowers 8-byte extern structs passed by value on riscv32 to [2 x i64] (4 regs) instead of [2 x i32] (2 regs). Using packed struct(u64) lowers to i64 (2 regs), matching GCC's RV32 ilp32 ABI for { const T *data; size_t len; }.
pub const Utf8 = if (builtin.cpu.arch == .riscv32)
    packed struct(u64) {
        data: usize,
        len: usize,

        pub inline fn ptr(self: @This()) ?[*]const u8 {
            return if (self.data == 0) null else @ptrFromInt(self.data);
        }

        pub inline fn fromSlice(slice: []const u8) @This() {
            return .{ .data = @intFromPtr(slice.ptr), .len = slice.len };
        }
    }
else
    extern struct {
        data: ?[*]const u8,
        len: usize,

        pub inline fn ptr(self: @This()) ?[*]const u8 {
            return self.data;
        }

        pub inline fn fromSlice(slice: []const u8) @This() {
            return .{ .data = slice.ptr, .len = slice.len };
        }
    };

pub const Utf16 = if (builtin.cpu.arch == .riscv32)
    packed struct(u64) {
        data: usize,
        len: usize,

        pub inline fn ptr(self: @This()) ?[*]const u16 {
            return if (self.data == 0) null else @ptrFromInt(self.data);
        }
    }
else
    extern struct {
        data: ?[*]const u16,
        len: usize,

        pub inline fn ptr(self: @This()) ?[*]const u16 {
            return self.data;
        }
    };

pub const Utf16Buffer = extern struct { data: ?[*]u16, len: usize };
pub const Bytes = extern struct { data: ?[*]u8, len: usize };
