//! Opaque engine handle encoding for the C ABI (`jsbay_engine_t`).
//!
//! Layout: upper 32 bits = non-zero generation (1..0xFFFF_FFFF), lower 32 bits = internal instance_id. Handle 0 is always invalid.

const std = @import("std");
const sync = @import("wake_loop");
const codec = @import("engine_handle_codec.zig");
const instance_map = @import("../runtime/instance_map.zig");

pub const Handle = codec.Handle;
pub const INVALID = codec.INVALID;
pub const Decoded = codec.Decoded;
pub const encode = codec.encode;
pub const decode = codec.decode;

var next_id: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);
var free_mu: sync.Mutex = .{};
var free_ids: [256]i32 = @splat(0);
var free_len: usize = 0;

/// Recycle a destroyed positive instance id for reuse with a fresh generation.
pub fn releaseInstanceId(id: i32) void {
    if (id <= 0) return;
    if (instance_map.generationOf(id) != null) return;
    free_mu.lock();
    defer free_mu.unlock();
    if (free_len >= free_ids.len) return;
    for (free_ids[0..free_len]) |existing| {
        if (existing == id) return;
    }
    free_ids[free_len] = id;
    free_len += 1;
}

/// Allocate a fresh positive i32 slot id not currently present in `instance_map`.
pub fn allocateInstanceId() ?i32 {
    {
        free_mu.lock();
        defer free_mu.unlock();
        while (free_len > 0) {
            free_len -= 1;
            const candidate = free_ids[free_len];
            if (candidate > 0 and instance_map.generationOf(candidate) == null) return candidate;
        }
    }
    var attempts: usize = 0;
    while (attempts < 0x7FFF_FFFF) : (attempts += 1) {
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
