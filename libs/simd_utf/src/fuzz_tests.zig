//! Differential fuzz tests for simd_utf against std.unicode scalar primitives.

const std = @import("std");
const builtin = @import("builtin");
const simd_utf = @import("simd_utf");

fn scalarIsAscii(src: []const u8) bool {
    for (src) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

fn fuzzValidateAndAscii(_: void, smith: *std.testing.Smith) !void {
    var buf: [256]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];

    try std.testing.expectEqual(scalarIsAscii(input), simd_utf.isAscii(input));
    try std.testing.expectEqual(std.unicode.utf8ValidateSlice(input), simd_utf.validateUtf8(input));
}

fn fuzzTranscodeUtf8ToUtf16(_: void, smith: *std.testing.Smith) !void {
    var buf: [256]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];

    var simd_out: [256]u16 = undefined;
    const simd_res = simd_utf.transcodeUtf8ToUtf16(&simd_out, input);

    var scalar_out: [256]u16 = undefined;
    const scalar_res = std.unicode.utf8ToUtf16Le(&scalar_out, input);

    if (scalar_res) |scalar_len| {
        const simd_len = try simd_res;
        if (builtin.cpu.arch.endian() == .big) {
            for (scalar_out[0..scalar_len]) |*u| u.* = std.mem.littleToNative(u16, u.*);
        }
        try std.testing.expectEqualSlices(u16, scalar_out[0..scalar_len], simd_out[0..simd_len]);

        var roundtrip: [512]u8 = undefined;
        const rt_len = try simd_utf.transcodeUtf16ToUtf8(&roundtrip, simd_out[0..simd_len]);
        try std.testing.expectEqualSlices(u8, input, roundtrip[0..rt_len]);
    } else |_| {
        try std.testing.expect(std.meta.isError(simd_res));
    }
}

fn fuzzTranscodeUtf16ToUtf8(_: void, smith: *std.testing.Smith) !void {
    var raw: [256]u8 = undefined;
    const raw_len = smith.slice(&raw);
    const unit_count = raw_len / 2;
    var units: [128]u16 = undefined;
    for (0..unit_count) |i| {
        units[i] = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);
    }

    var out: [512]u8 = undefined;
    const out_len = try simd_utf.transcodeUtf16ToUtf8(&out, units[0..unit_count]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out[0..out_len]));

    var tiny: [7]u8 = undefined;
    _ = simd_utf.transcodeUtf16ToUtf8(&tiny, units[0..unit_count]) catch |err| switch (err) {
        error.NoSpaceLeft => return,
        else => return err,
    };
}

fn seed(comptime body: []const u8) []const u8 {
    const Storage = struct {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, body.len))) ++ body[0..body.len].*;
    };
    return &Storage.bytes;
}

test "fuzz simd_utf: isAscii and validateUtf8 match scalar oracle" {
    try std.testing.fuzz({}, fuzzValidateAndAscii, .{
        .corpus = &.{
            seed(""),
            seed("0123456789abcdef"),
            seed("0123456789abcdef\x80"),
            seed("hello \xf0\x9f\x9a\x80 world"),
            seed("\xff\xfe\x80"),
        },
    });
}

test "fuzz simd_utf: transcodeUtf8ToUtf16 and roundtrip match std.unicode" {
    try std.testing.fuzz({}, fuzzTranscodeUtf8ToUtf16, .{
        .corpus = &.{
            seed(""),
            seed("0123456789abcdef0123456789abcdef"),
            seed("0123456789abcde\xc3\xa9xyz\xf0\x9f\x8c\x9f"),
            seed("\xed\xa0\x80"),
            seed("\xe4\xbd"),
        },
    });
}

test "fuzz simd_utf: transcodeUtf16ToUtf8 handles arbitrary code units" {
    try std.testing.fuzz({}, fuzzTranscodeUtf16ToUtf8, .{
        .corpus = &.{
            seed(""),
            seed("a\x00b\x00c\x00d\x00e\x00f\x00g\x00h\x00"),
            seed("\x00\xd8\x00\xdc"),
            seed("\x00\xd8a\x00\xff\xdf"),
        },
    });
}
