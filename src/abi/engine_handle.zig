//! Opaque engine handle encoding for the C ABI (`jsbay_engine_t`).
//!
//! Layout: upper 32 bits = non-zero generation (1..0xFFFF_FFFF), lower 32 bits = internal instance_id.
//! Handle 0 is always invalid.

const std = @import("std");
const instance_map = @import("../runtime/instance_map.zig");

pub const Handle = u64;
pub const INVALID: Handle = 0;

pub const Decoded = struct {
    id: i32,
    generation: u64,
};

var next_id: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);

pub fn encode(id: i32, generation: u64) Handle {
    const gen32: u32 = @truncate(generation);
    if (gen32 == 0) return INVALID;
    return (@as(u64, gen32) << 32) | @as(u64, @as(u32, @bitCast(id)));
}

pub fn decode(handle: Handle) ?Decoded {
    const gen: u64 = handle >> 32;
    if (handle == INVALID or gen == 0) return null;
    return .{
        .id = @bitCast(@as(u32, @truncate(handle))),
        .generation = gen,
    };
}

/// Allocate a fresh positive i32 slot id not currently present in `instance_map`.
pub fn allocateInstanceId() ?i32 {
    var attempts: usize = 0;
    while (attempts < 4096) : (attempts += 1) {
        const raw = next_id.fetchAdd(1, .monotonic);
        const masked: u32 = raw & 0x7FFF_FFFF;
        if (masked == 0) continue;
        const candidate: i32 = @intCast(masked);
        if (instance_map.generationOf(candidate) == null) return candidate;
    }
    return null;
}

/// Resolve an opaque handle to a live internal instance_id if its generation matches.
pub fn resolve(handle: Handle) ?Decoded {
    const d = decode(handle) orelse return null;
    const live_gen = instance_map.generationOf(d.id) orelse return null;
    if (live_gen != d.generation) return null;
    return d;
}

/// Compute the current handle for an internal instance_id (0 if missing).
pub fn handleForInstance(id: i32) Handle {
    const gen = instance_map.generationOf(id) orelse return INVALID;
    return encode(id, gen);
}
