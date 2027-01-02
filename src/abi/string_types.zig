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

// Embedded C struct fields (e.g. jsbay_engine_evaluate_options_t) must preserve natural C alignment
// (4-byte on RV32) rather than packed struct(u64)'s 8-byte alignment used only for by-value parameters.
pub const Utf8Field = extern struct {
    data: ?[*]const u8,
    len: usize,

    pub inline fn ptr(self: @This()) ?[*]const u8 {
        return self.data;
    }

    pub inline fn toUtf8(self: @This()) Utf8 {
        return if (builtin.cpu.arch == .riscv32)
            .{ .data = if (self.data) |p| @intFromPtr(p) else 0, .len = self.len }
        else
            .{ .data = self.data, .len = self.len };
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

// Output-pointer buffers keep the natural C layout and alignment (4-byte on RV32).
pub const Utf16Buffer = extern struct {
    data: ?[*]u16,
    len: usize,

    pub inline fn toArg(self: @This()) Utf16BufferArg {
        return if (builtin.cpu.arch == .riscv32)
            .{ .data = if (self.data) |p| @intFromPtr(p) else 0, .len = self.len }
        else
            self;
    }
};
pub const Bytes = extern struct {
    data: ?[*]u8,
    len: usize,

    pub inline fn toArg(self: @This()) BytesArg {
        return if (builtin.cpu.arch == .riscv32)
            .{ .data = if (self.data) |p| @intFromPtr(p) else 0, .len = self.len }
        else
            self;
    }
};

// By-value deallocator arguments use the same RV32 lowering workaround as Utf8/Utf16.
pub const Utf16BufferArg = if (builtin.cpu.arch == .riscv32)
    packed struct(u64) {
        data: usize,
        len: usize,

        pub inline fn ptr(self: @This()) ?[*]u16 {
            return if (self.data == 0) null else @ptrFromInt(self.data);
        }
    }
else
    Utf16Buffer;

pub const BytesArg = if (builtin.cpu.arch == .riscv32)
    packed struct(u64) {
        data: usize,
        len: usize,

        pub inline fn ptr(self: @This()) ?[*]u8 {
            return if (self.data == 0) null else @ptrFromInt(self.data);
        }
    }
else
    Bytes;

comptime {
    if (builtin.cpu.arch == .riscv32) {
        if (@alignOf(Utf16Buffer) != 4 or @alignOf(Bytes) != 4) {
            @compileError("output buffer structs must keep the natural 4-byte RV32 alignment");
        }
        if (@sizeOf(Utf16BufferArg) != 8 or @sizeOf(BytesArg) != 8) {
            @compileError("by-value buffer arguments must stay 8 bytes on RV32");
        }
    }
}
