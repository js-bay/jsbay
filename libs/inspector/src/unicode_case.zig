//! Simple Unicode lowercase mapping for case-insensitive script text search.

const std = @import("std");

const PairRange = struct { start: u21, end: u21 };
const DeltaRange = struct { start: u21, end: u21, delta: i32 };

/// Ranges where the even code point is uppercase and the following odd code point is its lowercase.
const pair_even_upper = [_]PairRange{ .{ .start = 0x100, .end = 0x12F }, .{ .start = 0x132, .end = 0x137 }, .{ .start = 0x14A, .end = 0x177 }, .{ .start = 0x182, .end = 0x185 }, .{ .start = 0x198, .end = 0x199 }, .{ .start = 0x1A0, .end = 0x1A5 }, .{ .start = 0x1AC, .end = 0x1AD }, .{ .start = 0x1B8, .end = 0x1B9 }, .{ .start = 0x1BC, .end = 0x1BD }, .{ .start = 0x1C8, .end = 0x1C9 }, .{ .start = 0x1DE, .end = 0x1EF }, .{ .start = 0x1F2, .end = 0x1F5 }, .{ .start = 0x1F8, .end = 0x21F }, .{ .start = 0x222, .end = 0x233 }, .{ .start = 0x246, .end = 0x24F }, .{ .start = 0x370, .end = 0x373 }, .{ .start = 0x376, .end = 0x377 }, .{ .start = 0x3D8, .end = 0x3EF }, .{ .start = 0x3FA, .end = 0x3FB }, .{ .start = 0x460, .end = 0x481 }, .{ .start = 0x48A, .end = 0x4BF }, .{ .start = 0x4D0, .end = 0x52F }, .{ .start = 0x1E00, .end = 0x1E95 }, .{ .start = 0x1EA0, .end = 0x1EFF }, .{ .start = 0x2C60, .end = 0x2C61 }, .{ .start = 0x2C72, .end = 0x2C73 }, .{ .start = 0x2C80, .end = 0x2CE3 }, .{ .start = 0x2CF2, .end = 0x2CF3 }, .{ .start = 0xA640, .end = 0xA66D }, .{ .start = 0xA680, .end = 0xA69B }, .{ .start = 0xA722, .end = 0xA72F }, .{ .start = 0xA732, .end = 0xA76F }, .{ .start = 0xA77E, .end = 0xA787 }, .{ .start = 0xA790, .end = 0xA793 }, .{ .start = 0xA796, .end = 0xA7A9 }, .{ .start = 0xA7B4, .end = 0xA7C3 }, .{ .start = 0xA7CC, .end = 0xA7CD }, .{ .start = 0xA7D0, .end = 0xA7D1 }, .{ .start = 0xA7D6, .end = 0xA7DB } };

/// Ranges where the odd code point is uppercase and the following even code point is its lowercase.
const pair_odd_upper = [_]PairRange{ .{ .start = 0x139, .end = 0x148 }, .{ .start = 0x179, .end = 0x17E }, .{ .start = 0x187, .end = 0x188 }, .{ .start = 0x18B, .end = 0x18C }, .{ .start = 0x191, .end = 0x192 }, .{ .start = 0x1A7, .end = 0x1A8 }, .{ .start = 0x1AF, .end = 0x1B0 }, .{ .start = 0x1B3, .end = 0x1B6 }, .{ .start = 0x1C5, .end = 0x1C6 }, .{ .start = 0x1CB, .end = 0x1DC }, .{ .start = 0x23B, .end = 0x23C }, .{ .start = 0x241, .end = 0x242 }, .{ .start = 0x3F7, .end = 0x3F8 }, .{ .start = 0x4C1, .end = 0x4CE }, .{ .start = 0x1C89, .end = 0x1C8A }, .{ .start = 0x2183, .end = 0x2184 }, .{ .start = 0x2C67, .end = 0x2C6C }, .{ .start = 0x2C75, .end = 0x2C76 }, .{ .start = 0x2CEB, .end = 0x2CEE }, .{ .start = 0xA779, .end = 0xA77C }, .{ .start = 0xA78B, .end = 0xA78C }, .{ .start = 0xA7C7, .end = 0xA7CA }, .{ .start = 0xA7F5, .end = 0xA7F6 } };

/// Remaining simple lowercase mappings, stored as the signed offset from the uppercase code point.
const delta_ranges = [_]DeltaRange{
    .{ .start = 0x41, .end = 0x5A, .delta = 32 },
    .{ .start = 0xC0, .end = 0xD6, .delta = 32 },
    .{ .start = 0xD8, .end = 0xDE, .delta = 32 },
    .{ .start = 0x178, .end = 0x178, .delta = -121 },
    .{ .start = 0x181, .end = 0x181, .delta = 210 },
    .{ .start = 0x186, .end = 0x186, .delta = 206 },
    .{ .start = 0x189, .end = 0x18A, .delta = 205 },
    .{ .start = 0x18E, .end = 0x18E, .delta = 79 },
    .{ .start = 0x18F, .end = 0x18F, .delta = 202 },
    .{ .start = 0x190, .end = 0x190, .delta = 203 },
    .{ .start = 0x193, .end = 0x193, .delta = 205 },
    .{ .start = 0x194, .end = 0x194, .delta = 207 },
    .{ .start = 0x196, .end = 0x196, .delta = 211 },
    .{ .start = 0x197, .end = 0x197, .delta = 209 },
    .{ .start = 0x19C, .end = 0x19C, .delta = 211 },
    .{ .start = 0x19D, .end = 0x19D, .delta = 213 },
    .{ .start = 0x19F, .end = 0x19F, .delta = 214 },
    .{ .start = 0x1A6, .end = 0x1A6, .delta = 218 },
    .{ .start = 0x1A9, .end = 0x1A9, .delta = 218 },
    .{ .start = 0x1AE, .end = 0x1AE, .delta = 218 },
    .{ .start = 0x1B1, .end = 0x1B2, .delta = 217 },
    .{ .start = 0x1B7, .end = 0x1B7, .delta = 219 },
    .{ .start = 0x1C4, .end = 0x1C4, .delta = 2 },
    .{ .start = 0x1C7, .end = 0x1C7, .delta = 2 },
    .{ .start = 0x1CA, .end = 0x1CA, .delta = 2 },
    .{ .start = 0x1F1, .end = 0x1F1, .delta = 2 },
    .{ .start = 0x1F6, .end = 0x1F6, .delta = -97 },
    .{ .start = 0x1F7, .end = 0x1F7, .delta = -56 },
    .{ .start = 0x220, .end = 0x220, .delta = -130 },
    .{ .start = 0x23A, .end = 0x23A, .delta = 10795 },
    .{ .start = 0x23D, .end = 0x23D, .delta = -163 },
    .{ .start = 0x23E, .end = 0x23E, .delta = 10792 },
    .{ .start = 0x243, .end = 0x243, .delta = -195 },
    .{ .start = 0x244, .end = 0x244, .delta = 69 },
    .{ .start = 0x245, .end = 0x245, .delta = 71 },
    .{ .start = 0x37F, .end = 0x37F, .delta = 116 },
    .{ .start = 0x386, .end = 0x386, .delta = 38 },
    .{ .start = 0x388, .end = 0x38A, .delta = 37 },
    .{ .start = 0x38C, .end = 0x38C, .delta = 64 },
    .{ .start = 0x38E, .end = 0x38F, .delta = 63 },
    .{ .start = 0x391, .end = 0x3A1, .delta = 32 },
    .{ .start = 0x3A3, .end = 0x3AB, .delta = 32 },
    .{ .start = 0x3CF, .end = 0x3CF, .delta = 8 },
    .{ .start = 0x3F4, .end = 0x3F4, .delta = -60 },
    .{ .start = 0x3F9, .end = 0x3F9, .delta = -7 },
    .{ .start = 0x3FD, .end = 0x3FF, .delta = -130 },
    .{ .start = 0x400, .end = 0x40F, .delta = 80 },
    .{ .start = 0x410, .end = 0x42F, .delta = 32 },
    .{ .start = 0x4C0, .end = 0x4C0, .delta = 15 },
    .{ .start = 0x531, .end = 0x556, .delta = 48 },
    .{ .start = 0x10A0, .end = 0x10C5, .delta = 7264 },
    .{ .start = 0x10C7, .end = 0x10C7, .delta = 7264 },
    .{ .start = 0x10CD, .end = 0x10CD, .delta = 7264 },
    .{ .start = 0x13A0, .end = 0x13EF, .delta = 38864 },
    .{ .start = 0x13F0, .end = 0x13F5, .delta = 8 },
    .{ .start = 0x1C90, .end = 0x1CBA, .delta = -3008 },
    .{ .start = 0x1CBD, .end = 0x1CBF, .delta = -3008 },
    .{ .start = 0x1E9E, .end = 0x1E9E, .delta = -7615 },
    .{ .start = 0x1F08, .end = 0x1F0F, .delta = -8 },
    .{ .start = 0x1F18, .end = 0x1F1D, .delta = -8 },
    .{ .start = 0x1F28, .end = 0x1F2F, .delta = -8 },
    .{ .start = 0x1F38, .end = 0x1F3F, .delta = -8 },
    .{ .start = 0x1F48, .end = 0x1F4D, .delta = -8 },
    .{ .start = 0x1F59, .end = 0x1F59, .delta = -8 },
    .{ .start = 0x1F5B, .end = 0x1F5B, .delta = -8 },
    .{ .start = 0x1F5D, .end = 0x1F5D, .delta = -8 },
    .{ .start = 0x1F5F, .end = 0x1F5F, .delta = -8 },
    .{ .start = 0x1F68, .end = 0x1F6F, .delta = -8 },
    .{ .start = 0x1F88, .end = 0x1F8F, .delta = -8 },
    .{ .start = 0x1F98, .end = 0x1F9F, .delta = -8 },
    .{ .start = 0x1FA8, .end = 0x1FAF, .delta = -8 },
    .{ .start = 0x1FB8, .end = 0x1FB9, .delta = -8 },
    .{ .start = 0x1FBA, .end = 0x1FBB, .delta = -74 },
    .{ .start = 0x1FBC, .end = 0x1FBC, .delta = -9 },
    .{ .start = 0x1FC8, .end = 0x1FCB, .delta = -86 },
    .{ .start = 0x1FCC, .end = 0x1FCC, .delta = -9 },
    .{ .start = 0x1FD8, .end = 0x1FD9, .delta = -8 },
    .{ .start = 0x1FDA, .end = 0x1FDB, .delta = -100 },
    .{ .start = 0x1FE8, .end = 0x1FE9, .delta = -8 },
    .{ .start = 0x1FEA, .end = 0x1FEB, .delta = -112 },
    .{ .start = 0x1FEC, .end = 0x1FEC, .delta = -7 },
    .{ .start = 0x1FF8, .end = 0x1FF9, .delta = -128 },
    .{ .start = 0x1FFA, .end = 0x1FFB, .delta = -126 },
    .{ .start = 0x1FFC, .end = 0x1FFC, .delta = -9 },
    .{ .start = 0x2126, .end = 0x2126, .delta = -7517 },
    .{ .start = 0x212A, .end = 0x212A, .delta = -8383 },
    .{ .start = 0x212B, .end = 0x212B, .delta = -8262 },
    .{ .start = 0x2132, .end = 0x2132, .delta = 28 },
    .{ .start = 0x2160, .end = 0x216F, .delta = 16 },
    .{ .start = 0x24B6, .end = 0x24CF, .delta = 26 },
    .{ .start = 0x2C00, .end = 0x2C2F, .delta = 48 },
    .{ .start = 0x2C62, .end = 0x2C62, .delta = -10743 },
    .{ .start = 0x2C63, .end = 0x2C63, .delta = -3814 },
    .{ .start = 0x2C64, .end = 0x2C64, .delta = -10727 },
    .{ .start = 0x2C6D, .end = 0x2C6D, .delta = -10780 },
    .{ .start = 0x2C6E, .end = 0x2C6E, .delta = -10749 },
    .{ .start = 0x2C6F, .end = 0x2C6F, .delta = -10783 },
    .{ .start = 0x2C70, .end = 0x2C70, .delta = -10782 },
    .{ .start = 0x2C7E, .end = 0x2C7F, .delta = -10815 },
    .{ .start = 0xA77D, .end = 0xA77D, .delta = -35332 },
    .{ .start = 0xA78D, .end = 0xA78D, .delta = -42280 },
    .{ .start = 0xA7AA, .end = 0xA7AA, .delta = -42308 },
    .{ .start = 0xA7AB, .end = 0xA7AB, .delta = -42319 },
    .{ .start = 0xA7AC, .end = 0xA7AC, .delta = -42315 },
    .{ .start = 0xA7AD, .end = 0xA7AD, .delta = -42305 },
    .{ .start = 0xA7AE, .end = 0xA7AE, .delta = -42308 },
    .{ .start = 0xA7B0, .end = 0xA7B0, .delta = -42258 },
    .{ .start = 0xA7B1, .end = 0xA7B1, .delta = -42282 },
    .{ .start = 0xA7B2, .end = 0xA7B2, .delta = -42261 },
    .{ .start = 0xA7B3, .end = 0xA7B3, .delta = 928 },
    .{ .start = 0xA7C4, .end = 0xA7C4, .delta = -48 },
    .{ .start = 0xA7C5, .end = 0xA7C5, .delta = -42307 },
    .{ .start = 0xA7C6, .end = 0xA7C6, .delta = -35384 },
    .{ .start = 0xA7CB, .end = 0xA7CB, .delta = -42343 },
    .{ .start = 0xA7DC, .end = 0xA7DC, .delta = -42561 },
    .{ .start = 0xFF21, .end = 0xFF3A, .delta = 32 },
    .{ .start = 0x10400, .end = 0x10427, .delta = 40 },
    .{ .start = 0x104B0, .end = 0x104D3, .delta = 40 },
    .{ .start = 0x10570, .end = 0x1057A, .delta = 39 },
    .{ .start = 0x1057C, .end = 0x1058A, .delta = 39 },
    .{ .start = 0x1058C, .end = 0x10592, .delta = 39 },
    .{ .start = 0x10594, .end = 0x10595, .delta = 39 },
    .{ .start = 0x10C80, .end = 0x10CB2, .delta = 64 },
    .{ .start = 0x10D50, .end = 0x10D65, .delta = 32 },
    .{ .start = 0x118A0, .end = 0x118BF, .delta = 32 },
    .{ .start = 0x16E40, .end = 0x16E5F, .delta = 32 },
    .{ .start = 0x1E900, .end = 0x1E921, .delta = 34 },
};

fn inPairRange(ranges: []const PairRange, c: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (c < ranges[mid].start) {
            hi = mid;
        } else if (c > ranges[mid].end) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

/// Returns the simple lowercase mapping of `c`, or `c` itself when it has none or the mapping is multi-character.
pub fn simpleLower(c: u21) u21 {
    if (c < 0x80) return if (c >= 'A' and c <= 'Z') c + 32 else c;
    if (inPairRange(&pair_even_upper, c)) return if (c % 2 == 0) c + 1 else c;
    if (inPairRange(&pair_odd_upper, c)) return if (c % 2 == 1) c + 1 else c;
    var lo: usize = 0;
    var hi: usize = delta_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const range = delta_ranges[mid];
        if (c < range.start) {
            hi = mid;
        } else if (c > range.end) {
            lo = mid + 1;
        } else return @intCast(@as(i32, c) + range.delta);
    }
    return c;
}

fn nextCodepoint(text: []const u8, index: *usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[index.*]) catch {
        defer index.* += 1;
        return text[index.*];
    };
    if (index.* + len > text.len) {
        defer index.* += 1;
        return text[index.*];
    }
    const cp = std.unicode.utf8Decode(text[index.*..][0..len]) catch {
        defer index.* += 1;
        return text[index.*];
    };
    index.* += len;
    return cp;
}

fn matchesFoldedAt(line: []const u8, start: usize, query: []const u8) bool {
    var li = start;
    var qi: usize = 0;
    while (qi < query.len) {
        if (li >= line.len) return false;
        const l = simpleLower(nextCodepoint(line, &li));
        const q = simpleLower(nextCodepoint(query, &qi));
        if (l != q) return false;
    }
    return true;
}

/// Case-insensitive substring test using simple Unicode lowercase mapping, compared code point by code point.
pub fn containsIgnoreCase(line: []const u8, query: []const u8) bool {
    var start: usize = 0;
    while (start < line.len) {
        if (matchesFoldedAt(line, start, query)) return true;
        _ = nextCodepoint(line, &start);
    }
    return false;
}

test "unicode case: simple lowercase maps non-ASCII letters" {
    try std.testing.expectEqual(@as(u21, 'a'), simpleLower('A'));
    try std.testing.expectEqual(@as(u21, 0xE9), simpleLower(0xC9));
    try std.testing.expectEqual(@as(u21, 0x3B1), simpleLower(0x391));
    try std.testing.expectEqual(@as(u21, 0x434), simpleLower(0x414));
    try std.testing.expectEqual(@as(u21, 0x105), simpleLower(0x104));
    try std.testing.expectEqual(@as(u21, 0x101), simpleLower(0x100));
}

test "unicode case: case-insensitive search matches non-ASCII letters" {
    try std.testing.expect(containsIgnoreCase("const \xC3\x89clair = 1;", "\xC3\xA9clair"));
    try std.testing.expect(containsIgnoreCase("const \xC3\xA9clair = 1;", "\xC3\x89CLAIR"));
    try std.testing.expect(!containsIgnoreCase("const cake = 1;", "\xC3\xA9clair"));
    try std.testing.expect(containsIgnoreCase("Alpha", "ALPHA"));
}
