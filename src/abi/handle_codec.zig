//! Bit-packing codec mapping paged_slab SlotRef coordinates to hyper_value TAG_HANDLE integers.

const hyper_value = @import("js_value.zig");

pub fn HandleCodec(comptime Dir: type, comptime kind_bits: u2, comptime has_tag_bit: bool) type {
    const KIND_BITS_SHIFTED: u64 = @as(u64, kind_bits) << 20;
    const KIND_MASK: u64 = @as(u64, 0b11) << 20;
    const GEN_BITS: comptime_int = @bitSizeOf(Dir.Gen);
    comptime {
        if (GEN_BITS <= 0 or GEN_BITS + @as(comptime_int, @intFromBool(has_tag_bit)) > 26) {
            @compileError("HandleCodec: Dir.Gen + optional tag bit must fit in 26 bits (bits 22..47)");
        }
        if (@bitSizeOf(@FieldType(Dir.SlotRef, "page_id")) > 16) {
            @compileError("HandleCodec: page_id field exceeds u16");
        }
        if (@bitSizeOf(@FieldType(Dir.SlotRef, "offset")) > 6) {
            @compileError("HandleCodec: offset field must fit in 6 bits");
        }
        if (@hasDecl(Dir, "max_pages") and Dir.max_pages > (1 << 14)) {
            @compileError("HandleCodec: Dir.max_pages exceeds 14-bit page_id field");
        }
    }
    const GEN_MASK: u64 = (@as(u64, 1) << GEN_BITS) - 1;
    const BORROWED_MASK: u64 = if (has_tag_bit) (@as(u64, 1) << 47) else 0;
    const USED_PAYLOAD_MASK: u64 = BORROWED_MASK | (GEN_MASK << 22) | KIND_MASK | (@as(u64, 0x3FFF) << 6) | 0x3F;
    const UNUSED_PAYLOAD_MASK: u64 = hyper_value.PAYLOAD_MASK & ~USED_PAYLOAD_MASK;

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
            const std = @import("std");
            std.debug.assert(ref.page_id <= 0x3FFF);
            if (!has_tag_bit) std.debug.assert(!ref.tag);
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
            if ((raw & UNUSED_PAYLOAD_MASK) != 0) return null;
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
