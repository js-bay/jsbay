//! ScriptBitMatrix: Hardware-accelerated 256-bit sparse script breakpoint matrix.
//!
//! Uses hardware bit operations to achieve O(1) single-cycle script breakpoint filtering and membership testing across 256 distinct script IDs.

const std = @import("std");

pub const ScriptBitMatrix = struct {
    words: [4]u64 = [_]u64{ 0, 0, 0, 0 },

    pub fn init() ScriptBitMatrix {
        return .{};
    }

    pub inline fn clear(self: *ScriptBitMatrix) void {
        self.words = [_]u64{ 0, 0, 0, 0 };
    }

    pub inline fn isAllZero(self: *const ScriptBitMatrix) bool {
        return (self.words[0] | self.words[1] | self.words[2] | self.words[3]) == 0;
    }

    pub inline fn set(self: *ScriptBitMatrix, script_id: u32) void {
        const slot: usize = @intCast(script_id & 0xFF);
        const word_idx = slot >> 6;
        const bit_idx: u6 = @intCast(slot & 0x3F);
        self.words[word_idx] |= (@as(u64, 1) << bit_idx);
    }

    pub inline fn unset(self: *ScriptBitMatrix, script_id: u32) void {
        const slot: usize = @intCast(script_id & 0xFF);
        const word_idx = slot >> 6;
        const bit_idx: u6 = @intCast(slot & 0x3F);
        self.words[word_idx] &= ~(@as(u64, 1) << bit_idx);
    }

    pub inline fn has(self: *const ScriptBitMatrix, script_id: u32) bool {
        const slot: usize = @intCast(script_id & 0xFF);
        const word_idx = slot >> 6;
        const bit_idx: u6 = @intCast(slot & 0x3F);
        return (self.words[word_idx] & (@as(u64, 1) << bit_idx)) != 0;
    }

    /// Total number of active scripts with breakpoints using hardware popCount.
    pub inline fn count(self: *const ScriptBitMatrix) usize {
        return @as(usize, @popCount(self.words[0])) +
            @as(usize, @popCount(self.words[1])) +
            @as(usize, @popCount(self.words[2])) +
            @as(usize, @popCount(self.words[3]));
    }

    /// Finds the first active script ID using hardware Count-Trailing-Zeros (@ctz).
    pub inline fn firstActive(self: *const ScriptBitMatrix) ?u32 {
        inline for (self.words, 0..) |word, idx| {
            if (word != 0) {
                const bit_offset = @ctz(word);
                return @intCast((idx << 6) + bit_offset);
            }
        }
        return null;
    }
};
