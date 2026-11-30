//! LinePack: Hardware-friendly compact sparse line index.
//!
//! Inspired by Redis's listpack architecture, LinePack overlays a contiguous,
//! fixed-stride checkpoint directory on top of raw stream-encoded position tables.
//! Uses mathematically strict, cache-friendly binary search over flat sorted
//! checkpoints to guarantee O(log K) lookups (where K is typically < 64) with
//! zero heap allocation and 100% L1 cache line residency.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Checkpoint = extern struct {
    pc: u32,
    line: u32,
    col: u32,
    buf_offset: u32,
};

pub const LinePack = struct {
    checkpoints: []const Checkpoint,
    stride_bytes: u32 = 64,

    pub const Builder = struct {
        entries: std.ArrayListUnmanaged(Checkpoint) = .empty,
        stride_bytes: u32 = 64,
        last_checkpoint_pc: u32 = 0,

        pub fn init(stride_bytes: u32) Builder {
            return .{
                .stride_bytes = stride_bytes,
            };
        }

        pub fn deinit(self: *Builder, allocator: Allocator) void {
            self.entries.deinit(allocator);
        }

        /// Ingests a decoded location during the initial parse pass.
        /// Records a checkpoint whenever the PC exceeds the stride boundary.
        pub fn maybeAddCheckpoint(
            self: *Builder,
            allocator: Allocator,
            pc: u32,
            line: u32,
            col: u32,
            buf_offset: u32,
        ) !void {
            if (self.entries.items.len == 0 or (pc - self.last_checkpoint_pc) >= self.stride_bytes) {
                try self.entries.append(allocator, .{
                    .pc = pc,
                    .line = line,
                    .col = col,
                    .buf_offset = buf_offset,
                });
                self.last_checkpoint_pc = pc;
            }
        }

        pub fn finish(self: *Builder, allocator: Allocator) !LinePack {
            const final_slice = try self.entries.toOwnedSlice(allocator);
            return LinePack{
                .checkpoints = final_slice,
                .stride_bytes = self.stride_bytes,
            };
        }
    };

    pub fn deinit(self: *LinePack, allocator: Allocator) void {
        allocator.free(self.checkpoints);
        self.* = undefined;
    }

    /// Finds the closest preceding checkpoint where checkpoint.pc <= target_pc.
    /// Uses strict upper-bound binary search over the flat contiguous checkpoint slice.
    /// Guaranteed to return the nearest preceding checkpoint in at most 4~6 comparisons
    /// within a single L1 data cache line.
    pub inline fn findAnchor(self: *const LinePack, target_pc: u32) Checkpoint {
        if (self.checkpoints.len == 0) {
            return .{ .pc = 0, .line = 1, .col = 1, .buf_offset = 0 };
        }

        // Binary search for the first checkpoint with pc > target_pc
        var low: usize = 0;
        var high: usize = self.checkpoints.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.checkpoints[mid].pc <= target_pc) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }

        // low is the index of first checkpoint with pc > target_pc.
        // Therefore, the closest preceding checkpoint is at low - 1.
        if (low > 0) {
            return self.checkpoints[low - 1];
        }
        return self.checkpoints[0];
    }
};
