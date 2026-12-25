//! Bit-packing codec mapping paged_slab SlotRef coordinates to hyper_value TAG_HANDLE integers.

const hyper_value = @import("js_value.zig");

pub fn HandleCodec(comptime Dir: type, comptime kind_bits: u2, comptime has_tag_bit: bool) type {
    const KIND_BITS_SHIFTED: u64 = @as(u64, kind_bits) << 20;
    const KIND_MASK: u64 = @as(u64, 0b11) << 20;
    const GEN_BITS: comptime_int = @bitSizeOf(Dir.Gen);
    const GEN_MASK: u64 = (@as(u64, 1) << GEN_BITS) - 1;
    const BORROWED_MASK: u64 = if (has_tag_bit) (@as(u64, 1) << 47) else 0;

    return struct {
        pub const SlotRef = Dir.SlotRef;

        pub const Decoded = struct {
            ref: SlotRef,
            page_id: u16,
            offset: u6,
            generation: Dir.Gen,
            tag: bool,
        };

        pub inline fn encode(ref: SlotRef) u64 {
            const tag_bit: u64 = if (has_tag_bit) (@as(u64, @intFromBool(ref.tag)) << 47) else 0;
            return hyper_value.TAG_HANDLE |
                tag_bit |
                (@as(u64, ref.generation) << 22) |
                KIND_BITS_SHIFTED |
                (@as(u64, ref.page_id) << 6) |
                @as(u64, ref.offset);
        }

        pub inline fn decode(raw: u64) ?Decoded {
            if ((raw & hyper_value.TAG_MASK) != hyper_value.TAG_HANDLE) return null;
            if ((raw & KIND_MASK) != KIND_BITS_SHIFTED) return null;
            const page_id: u16 = @intCast((raw >> 6) & 0x3FFF);
            const offset: u6 = @intCast(raw & 0x3F);
            const generation: Dir.Gen = @intCast((raw >> 22) & GEN_MASK);
            const tag = if (has_tag_bit) (raw & BORROWED_MASK) != 0 else false;
            return .{
                .ref = .{
                    .page_id = page_id,
                    .offset = offset,
                    .generation = generation,
                    .tag = tag,
                },
                .page_id = page_id,
                .offset = offset,
                .generation = generation,
                .tag = tag,
            };
        }
    };
}
