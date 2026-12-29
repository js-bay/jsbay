//! SIMD-Accelerated Unicode Transcoding and Validation.
//!
//! Provides high-throughput UTF-8 and UTF-16 transcoding utilizing hardware vector registers (@Vector(16, u8)) on ARM NEON and x86 architectures.

const std = @import("std");

pub const VEC_SIZE: usize = 16;
const ascii_mask: @Vector(VEC_SIZE, u8) = @splat(0x80);

/// Check whether a UTF-8 slice consists entirely of 7-bit ASCII code points.
pub fn isAscii(src: []const u8) bool {
    var i: usize = 0;
    while (i + VEC_SIZE <= src.len) : (i += VEC_SIZE) {
        const chunk: @Vector(VEC_SIZE, u8) = src[i..][0..VEC_SIZE].*;
        if (!@reduce(.And, chunk < ascii_mask)) return false;
    }
    while (i < src.len) : (i += 1) {
        if (src[i] >= 0x80) return false;
    }
    return true;
}

/// Validate whether a byte slice contains valid UTF-8 sequences.
pub fn validateUtf8(src: []const u8) bool {
    var i: usize = 0;
    while (i + VEC_SIZE <= src.len) {
        const chunk: @Vector(VEC_SIZE, u8) = src[i..][0..VEC_SIZE].*;
        if (@reduce(.And, chunk < ascii_mask)) {
            i += VEC_SIZE;
            continue;
        }
        break;
    }
    return std.unicode.utf8ValidateSlice(src[i..]);
}

/// Transcode UTF-8 bytes to native UTF-16 code units with SIMD ASCII-run acceleration and inline multi-byte decoding.
///
/// Returns the count of UTF-16 code units written.
pub fn transcodeUtf8ToUtf16(dst: []u16, src: []const u8) !usize {
    if (dst.len < src.len) return error.NoSpaceLeft;
    var i: usize = 0;
    var out_i: usize = 0;

    // Fast SIMD pass while input stays ASCII.
    while (i + VEC_SIZE <= src.len) {
        const chunk: @Vector(VEC_SIZE, u8) = src[i..][0..VEC_SIZE].*;
        if (@reduce(.Or, chunk) >= 0x80) break;
        dst[out_i..][0..VEC_SIZE].* = @as(@Vector(VEC_SIZE, u16), chunk);
        i += VEC_SIZE;
        out_i += VEC_SIZE;
    }

    // Tight inline decoder for mixed ASCII + multi-byte runs (avoids reloading SIMD vectors per code point).
    while (i < src.len) {
        const b0 = src[i];
        if (b0 < 0x80) {
            dst[out_i] = b0;
            out_i += 1;
            i += 1;
            continue;
        }
        if (b0 < 0xE0) {
            if (b0 < 0xC0) return error.Utf8InvalidStartByte;
            if (b0 < 0xC2) return error.Utf8OverlongEncoding;
            if (i + 2 > src.len) return error.TruncatedInput;
            const b1 = src[i + 1];
            if ((b1 & 0xC0) != 0x80) return error.Utf8ExpectedContinuation;
            dst[out_i] = (@as(u16, b0 & 0x1F) << 6) | @as(u16, b1 & 0x3F);
            out_i += 1;
            i += 2;
        } else if (b0 < 0xF0) {
            if (i + 3 > src.len) return error.TruncatedInput;
            const b1 = src[i + 1];
            const b2 = src[i + 2];
            if (((b1 & 0xC0) != 0x80) or ((b2 & 0xC0) != 0x80)) return error.Utf8ExpectedContinuation;
            if (b0 == 0xE0 and b1 < 0xA0) return error.Utf8OverlongEncoding;
            if (b0 == 0xED and b1 >= 0xA0) return error.Utf8EncodesSurrogateHalf;
            dst[out_i] = (@as(u16, b0 & 0x0F) << 12) | (@as(u16, b1 & 0x3F) << 6) | @as(u16, b2 & 0x3F);
            out_i += 1;
            i += 3;
        } else if (b0 <= 0xF4) {
            if (i + 4 > src.len) return error.TruncatedInput;
            const b1 = src[i + 1];
            const b2 = src[i + 2];
            const b3 = src[i + 3];
            if (((b1 & 0xC0) != 0x80) or ((b2 & 0xC0) != 0x80) or ((b3 & 0xC0) != 0x80)) return error.Utf8ExpectedContinuation;
            if (b0 == 0xF0 and b1 < 0x90) return error.Utf8OverlongEncoding;
            if (b0 == 0xF4 and b1 >= 0x90) return error.Utf8CodepointTooLarge;
            const cp = ((@as(u32, b0 & 0x07) << 18) | (@as(u32, b1 & 0x3F) << 12) | (@as(u32, b2 & 0x3F) << 6) | @as(u32, b3 & 0x3F)) - 0x10000;
            dst[out_i] = @intCast(0xD800 | (cp >> 10));
            dst[out_i + 1] = @intCast(0xDC00 | (cp & 0x3FF));
            out_i += 2;
            i += 4;
        } else {
            return error.Utf8InvalidStartByte;
        }
    }
    return out_i;
}

/// Transcode native UTF-16 code units to UTF-8 bytes with SIMD ASCII-run acceleration and inline encoding.
///
/// Returns the number of UTF-8 bytes written into dst. Unpaired surrogates are replaced with U+FFFD.
pub fn transcodeUtf16ToUtf8(dst: []u8, src: []const u16) error{NoSpaceLeft}!usize {
    var i: usize = 0;
    var out_i: usize = 0;
    const VEC_U16: usize = 16;

    // Fast SIMD pass while input stays ASCII.
    while (i + VEC_U16 <= src.len and out_i + VEC_U16 <= dst.len) {
        const chunk: @Vector(VEC_U16, u16) = src[i..][0..VEC_U16].*;
        if (@reduce(.Or, chunk) >= 0x80) break;
        dst[out_i..][0..VEC_U16].* = @as(@Vector(VEC_U16, u8), @truncate(chunk));
        i += VEC_U16;
        out_i += VEC_U16;
    }

    // Tight inline encoder for mixed ASCII + non-ASCII runs (direct stores, no temp buffer or memcpy).
    while (i < src.len) {
        const u = src[i];
        if (u < 0x80) {
            if (out_i >= dst.len) return error.NoSpaceLeft;
            dst[out_i] = @truncate(u);
            out_i += 1;
            i += 1;
            continue;
        }
        if (u < 0x800) {
            if (out_i + 2 > dst.len) return error.NoSpaceLeft;
            dst[out_i] = @intCast(0xC0 | (u >> 6));
            dst[out_i + 1] = @intCast(0x80 | (u & 0x3F));
            out_i += 2;
            i += 1;
            continue;
        }
        if (u >= 0xD800 and u <= 0xDBFF) {
            if (i + 1 < src.len) {
                const lo = src[i + 1];
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    if (out_i + 4 > dst.len) return error.NoSpaceLeft;
                    const cp: u32 = 0x10000 + ((@as(u32, u) - 0xD800) << 10) + (@as(u32, lo) - 0xDC00);
                    dst[out_i] = @intCast(0xF0 | (cp >> 18));
                    dst[out_i + 1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
                    dst[out_i + 2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
                    dst[out_i + 3] = @intCast(0x80 | (cp & 0x3F));
                    out_i += 4;
                    i += 2;
                    continue;
                }
            }
            if (out_i + 3 > dst.len) return error.NoSpaceLeft;
            dst[out_i] = 0xEF;
            dst[out_i + 1] = 0xBF;
            dst[out_i + 2] = 0xBD;
            out_i += 3;
            i += 1;
            continue;
        }
        if (u >= 0xDC00 and u <= 0xDFFF) {
            if (out_i + 3 > dst.len) return error.NoSpaceLeft;
            dst[out_i] = 0xEF;
            dst[out_i + 1] = 0xBF;
            dst[out_i + 2] = 0xBD;
            out_i += 3;
            i += 1;
            continue;
        }
        if (out_i + 3 > dst.len) return error.NoSpaceLeft;
        dst[out_i] = @intCast(0xE0 | (u >> 12));
        dst[out_i + 1] = @intCast(0x80 | ((u >> 6) & 0x3F));
        dst[out_i + 2] = @intCast(0x80 | (u & 0x3F));
        out_i += 3;
        i += 1;
    }
    return out_i;
}
