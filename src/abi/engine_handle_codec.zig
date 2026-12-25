//! Pure opaque engine handle codec (`jsbay_engine_t`).
//!
//! Layout: upper 32 bits = non-zero generation (1..0xFFFF_FFFF), lower 32 bits = internal instance_id.
//! Handle 0 is always invalid.

pub const Handle = u64;
pub const INVALID: Handle = 0;

pub const Decoded = struct {
    id: i32,
    generation: u64,
};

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
