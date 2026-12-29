//! JS Bay 64-bit NaN-boxed value adapter over the language-agnostic `hyper_value` core.
//!
//! Fixes the eight Quiet-NaN tag prefixes (`0xFFF8..0xFFFF`) used across `include/jsbay.h`, SDKs, `HandleCodec`, `packed_api_value`, and `local_scope`, adds JS-specific `undefined`/`null` sentinels and up to 6-byte inline UTF-8 SSO strings, and locks the bit patterns at compile time.

const std = @import("std");
const builtin = @import("builtin");
const hv = @import("hyper_value");

pub const Tag = enum(u3) {
    int32 = 0,
    boolean = 1,
    special = 2,
    handle = 3,
    heap_obj = 4,
    // Slot 5 (0xFFFD) is intentionally omitted so Word.tag() returns null for it.
    sso_0_5 = 6,
    sso_6 = 7,
};

pub const Special = enum(u1) {
    undefined = 0,
    null_value = 1,
};

pub const Word = hv.Word(Tag, .{
    .positive_zero = .{ .tag = .int32, .payload = 0 },
});

pub const TAG_BASE: u64 = hv.nan_box64.TAG_BASE;
pub const TAG_INT32: u64 = Word.prefix(.int32);
pub const TAG_BOOL: u64 = Word.prefix(.boolean);
pub const TAG_SPECIAL: u64 = Word.prefix(.special);
pub const TAG_HANDLE: u64 = Word.prefix(.handle);
pub const TAG_HEAP_OBJ: u64 = Word.prefix(.heap_obj);
pub const TAG_SSO_0_5: u64 = Word.prefix(.sso_0_5);
pub const TAG_SSO_6: u64 = Word.prefix(.sso_6);

pub const TAG_MASK: u64 = hv.nan_box64.TAG_MASK;
pub const PAYLOAD_MASK: u64 = hv.nan_box64.PAYLOAD_MASK;
pub const CANONICAL_NAN: u64 = hv.nan_box64.CANONICAL_NAN;
pub const NEGATIVE_ZERO: u64 = hv.nan_box64.NEGATIVE_ZERO;

/// Empty / uninitialized value handle marker matching `JSBAY_LOCAL_EMPTY`.
pub const VAL_EMPTY: Value = .{ .raw = Word.empty().raw };

/// Universal immutable `undefined` value matching `JSBAY_LOCAL_UNDEFINED`.
pub const VAL_UNDEFINED: Value = .{ .raw = TAG_SPECIAL | 0 };

/// Universal immutable `null` value matching `JSBAY_LOCAL_NULL`.
pub const VAL_NULL: Value = .{ .raw = TAG_SPECIAL | 1 };

/// Universal immutable `true` value matching `JSBAY_LOCAL_TRUE`.
pub const VAL_TRUE: Value = .{ .raw = TAG_BOOL | 1 };

/// Universal immutable `false` value matching `JSBAY_LOCAL_FALSE`.
pub const VAL_FALSE: Value = .{ .raw = TAG_BOOL | 0 };

comptime {
    if (TAG_INT32 != 0xFFF8_0000_0000_0000) @compileError("JSBAY_LOCAL_I32 ABI prefix changed");
    if (TAG_BOOL != 0xFFF9_0000_0000_0000) @compileError("JSBAY_LOCAL_BOOL ABI prefix changed");
    if (TAG_SPECIAL != 0xFFFA_0000_0000_0000) @compileError("JSBAY_LOCAL_SPECIAL ABI prefix changed");
    if (TAG_HANDLE != 0xFFFB_0000_0000_0000) @compileError("TAG_HANDLE ABI prefix changed");
    if (TAG_HEAP_OBJ != 0xFFFC_0000_0000_0000) @compileError("TAG_HEAP_OBJ ABI prefix changed");
    if ((Word{ .raw = 0xFFFD_0000_0000_0000 }).tag() != null) @compileError("reserved prefix 0xFFFD must remain unassigned");
    if (TAG_SSO_0_5 != 0xFFFE_0000_0000_0000) @compileError("TAG_SSO_0_5 ABI prefix changed");
    if (TAG_SSO_6 != 0xFFFF_0000_0000_0000) @compileError("TAG_SSO_6 ABI prefix changed");
    if (VAL_EMPTY.raw != 0) @compileError("VAL_EMPTY must remain 0");
    if (CANONICAL_NAN != 0x7FF8_0000_0000_0000) @compileError("CANONICAL_NAN changed");
    if (NEGATIVE_ZERO != 0x8000_0000_0000_0000) @compileError("NEGATIVE_ZERO changed");
    if (VAL_UNDEFINED.raw != 0xFFFA_0000_0000_0000) @compileError("VAL_UNDEFINED changed");
    if (VAL_NULL.raw != 0xFFFA_0000_0000_0001) @compileError("VAL_NULL changed");
    if (VAL_FALSE.raw != 0xFFF9_0000_0000_0000) @compileError("VAL_FALSE changed");
    if (VAL_TRUE.raw != 0xFFF9_0000_0000_0001) @compileError("VAL_TRUE changed");
}

/// Safe by-value container for small inline UTF-8 string data.
pub const SsoBuffer = struct {
    bytes: [6]u8,
    len: u8,

    pub inline fn slice(self: *const SsoBuffer) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const View = union(enum) {
    empty,
    undefined,
    null_value,
    boolean: bool,
    int32: i32,
    double: f64,
    sso,
    handle: u48,
    packed_handle: u48,
    malformed,
};

pub const Value = packed struct(u64) {
    raw: u64,

    inline fn word(self: Value) Word {
        return .{ .raw = self.raw };
    }

    // ---- Constructors ----

    pub inline fn empty() Value {
        return VAL_EMPTY;
    }

    pub inline fn undefinedValue() Value {
        return VAL_UNDEFINED;
    }

    pub inline fn nullValue() Value {
        return VAL_NULL;
    }

    pub inline fn fromBool(b: bool) Value {
        return if (b) VAL_TRUE else VAL_FALSE;
    }

    pub inline fn fromInt32(i: i32) Value {
        return .{ .raw = Word.fromI32(.int32, i).raw };
    }

    pub inline fn fromFloat(f: f64) Value {
        return .{ .raw = Word.fromF64(f).raw };
    }

    pub fn fromSso(slice: []const u8) ?Value {
        if (slice.len > 6) return null;
        if (!std.unicode.utf8ValidateSlice(slice)) return null;
        if (slice.len == 6) {
            var bytes: [8]u8 = @splat(0);
            @memcpy(bytes[0..6], slice);
            const chars: u64 = if (builtin.cpu.arch.endian() == .little)
                std.mem.readInt(u64, &bytes, .little)
            else
                @as(u64, std.mem.readInt(u64, &bytes, .big)) >> 16;
            return .{ .raw = TAG_SSO_6 | (chars & PAYLOAD_MASK) };
        } else {
            var bytes: [8]u8 = @splat(0);
            @memcpy(bytes[0..slice.len], slice);
            const chars: u64 = if (builtin.cpu.arch.endian() == .little)
                std.mem.readInt(u64, &bytes, .little) & 0x0000_00FF_FFFF_FFFF
            else
                (@as(u64, std.mem.readInt(u64, &bytes, .big)) >> 24) & 0x0000_00FF_FFFF_FFFF;
            const tag: u64 = TAG_SSO_0_5 | (@as(u64, slice.len) << 40);
            return .{ .raw = tag | chars };
        }
    }

    inline fn hasValidSsoPayload(self: Value) bool {
        if (self.raw >= TAG_SSO_6) {
            const sso_buf = self.asSsoBytes();
            return std.unicode.utf8ValidateSlice(sso_buf.slice());
        }
        if (self.raw >= TAG_SSO_0_5) {
            const len: usize = @intCast((self.raw >> 40) & 0xFF);
            if (len > 5) return false;
            const raw_bytes: [8]u8 = @bitCast(self.raw);
            if (builtin.cpu.arch.endian() == .little) {
                for (raw_bytes[len..5]) |b| {
                    if (b != 0) return false;
                }
                return std.unicode.utf8ValidateSlice(raw_bytes[0..len]);
            } else {
                for (raw_bytes[3 + len .. 8]) |b| {
                    if (b != 0) return false;
                }
                return std.unicode.utf8ValidateSlice(raw_bytes[3 .. 3 + len]);
            }
        }
        return false;
    }

    // ---- Fast-path Predicates ----

    pub inline fn isValid(self: Value) bool {
        return switch (self.view()) {
            .empty, .malformed => false,
            else => true,
        };
    }

    pub inline fn isEmpty(self: Value) bool {
        return self.word().isEmpty();
    }

    pub inline fn isDouble(self: Value) bool {
        if (!self.word().isF64()) return false;
        return !(hv.nan_box64.isNanBits(self.raw) and self.raw != CANONICAL_NAN);
    }

    pub inline fn isInt32(self: Value) bool {
        return self.word().asPayload(.int32, i32) != null;
    }

    pub inline fn isNumber(self: Value) bool {
        return self.isInt32() or self.isDouble();
    }

    pub inline fn isBool(self: Value) bool {
        return self.word().asPayload(.boolean, bool) != null;
    }

    pub inline fn isUndefined(self: Value) bool {
        return self.raw == VAL_UNDEFINED.raw;
    }

    pub inline fn isNull(self: Value) bool {
        return self.raw == VAL_NULL.raw;
    }

    pub inline fn isSpecial(self: Value) bool {
        return self.word().asPayload(.special, Special) != null;
    }

    pub inline fn isHandle(self: Value) bool {
        return self.word().is(.handle);
    }

    pub inline fn isHeapObject(self: Value) bool {
        return self.word().is(.heap_obj);
    }

    pub inline fn hasSsoTag(self: Value) bool {
        return self.raw >= TAG_SSO_0_5;
    }

    pub inline fn isSso(self: Value) bool {
        return self.hasValidSsoPayload();
    }

    pub inline fn isPrimitive(self: Value) bool {
        return self.isNumber() or self.isBool() or self.isSpecial() or self.isSso();
    }

    // ---- Decoders ----

    pub inline fn asFloat(self: Value) f64 {
        if (self.isInt32()) {
            return @floatFromInt(self.asInt32());
        }
        return self.word().asF64();
    }

    pub inline fn asInt32(self: Value) i32 {
        return self.word().asPayload(.int32, i32).?;
    }

    pub inline fn asBool(self: Value) bool {
        return (self.raw & 1) != 0;
    }

    pub inline fn ssoLength(self: Value) usize {
        if (self.raw >= TAG_SSO_6) return 6;
        if (self.raw >= TAG_SSO_0_5) {
            const len = (self.raw >> 40) & 0xFF;
            if (len <= 5) return @intCast(len);
            return 0;
        }
        return 0;
    }

    /// Return a safe by-value container with copied inline string bytes.
    pub inline fn asSsoBytes(self: Value) SsoBuffer {
        const len = self.ssoLength();
        var buf: [6]u8 = @splat(0);
        if (len > 0 and len <= 6) {
            if (builtin.cpu.arch.endian() == .little) {
                const raw_bytes: [8]u8 = @bitCast(self.raw);
                @memcpy(buf[0..len], raw_bytes[0..len]);
            } else {
                const raw_bytes: [8]u8 = @bitCast(self.raw);
                if (len == 6) {
                    @memcpy(buf[0..6], raw_bytes[2..8]);
                } else {
                    @memcpy(buf[0..len], raw_bytes[3 .. 3 + len]);
                }
            }
        }
        return .{ .bytes = buf, .len = @intCast(@min(len, 6)) };
    }

    /// Copy inline string bytes into a destination buffer.
    pub inline fn copySso(self: Value, dest: []u8) usize {
        const len = self.ssoLength();
        if (len == 0 or len > 6) return 0;
        const copy_len = @min(dest.len, len);
        if (copy_len == 0) return 0;
        const sso_buf = self.asSsoBytes();
        @memcpy(dest[0..copy_len], sso_buf.bytes[0..copy_len]);
        return copy_len;
    }

    /// Decode into an exhaustive domain union for dispatch sites.
    pub inline fn view(self: Value) View {
        if (self.isEmpty()) return .empty;
        if (self.word().isF64()) {
            if (hv.nan_box64.isNanBits(self.raw) and self.raw != CANONICAL_NAN) return .malformed;
            return .{ .double = self.word().asF64() };
        }
        const t = self.word().tag() orelse return .malformed;
        return switch (t) {
            .int32 => if (self.word().asPayload(.int32, i32)) |v| .{ .int32 = v } else .malformed,
            .boolean => if (self.word().asPayload(.boolean, bool)) |v| .{ .boolean = v } else .malformed,
            .special => if (self.word().asPayload(.special, Special)) |s| switch (s) {
                .undefined => .undefined,
                .null_value => .null_value,
            } else .malformed,
            .handle => .{ .handle = self.word().asU48() },
            .heap_obj => .{ .packed_handle = self.word().asU48() },
            .sso_0_5, .sso_6 => if (self.hasValidSsoPayload()) .sso else .malformed,
        };
    }

    pub inline fn ssoEquals(self: Value, other: Value) bool {
        return self.isSso() and other.isSso() and self.raw == other.raw;
    }

    pub fn ssoEqualsSlice(self: Value, slice: []const u8) bool {
        if (!self.isSso()) return false;
        if (self.ssoLength() != slice.len) return false;
        const sso_buf = self.asSsoBytes();
        return std.mem.eql(u8, sso_buf.slice(), slice);
    }
};

test "js_value empty sentinel and primitives preserve JS Bay ABI golden vectors" {
    const empty_val = Value.empty();
    try std.testing.expect(!empty_val.isValid());
    try std.testing.expect(empty_val.isEmpty());
    try std.testing.expect(!empty_val.isNumber());
    try std.testing.expect(!empty_val.isDouble());

    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), Value.fromFloat(-0.0).raw);
    try std.testing.expectEqual(@as(u64, 0xFFF8_0000_0000_0000), Value.fromFloat(0.0).raw);
    try std.testing.expect(Value.fromFloat(0.0).isInt32());
    try std.testing.expectEqual(@as(f64, 0.0), Value.fromFloat(0.0).asFloat());
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), Value.fromFloat(@bitCast(@as(u64, 0x7FF0_0000_0000_0001))).raw);
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), Value.fromFloat(@bitCast(@as(u64, 0xFFF0_0000_0000_0001))).raw);
    try std.testing.expectEqual(@as(u64, 0xFFF8_0000_7FFF_FFFF), Value.fromInt32(std.math.maxInt(i32)).raw);
    try std.testing.expectEqual(@as(u64, 0xFFF8_0000_8000_0000), Value.fromInt32(std.math.minInt(i32)).raw);
    try std.testing.expectEqual(@as(u64, 0xFFFA_0000_0000_0000), Value.undefinedValue().raw);
    try std.testing.expectEqual(@as(u64, 0xFFFA_0000_0000_0001), Value.nullValue().raw);
    try std.testing.expectEqual(@as(u64, 0xFFF9_0000_0000_0001), Value.fromBool(true).raw);
    try std.testing.expectEqual(@as(u64, 0xFFF9_0000_0000_0000), Value.fromBool(false).raw);
}

test "js_value sso strings lengths 0 to 6 and corrupt tag rejection" {
    const empty_sso = Value.fromSso("").?;
    try std.testing.expect(empty_sso.isSso());
    try std.testing.expectEqual(@as(usize, 0), empty_sso.ssoLength());

    const s6 = Value.fromSso("result").?;
    try std.testing.expect(s6.isSso());
    try std.testing.expectEqual(@as(usize, 6), s6.ssoLength());
    try std.testing.expectEqualStrings("result", s6.asSsoBytes().slice());
    try std.testing.expect(Value.fromSso("toolong") == null);

    const utf8 = Value.fromSso("é").?;
    const expected_utf8_raw: u64 = if (builtin.cpu.arch.endian() == .little)
        0xFFFE_0200_0000_A9C3
    else
        0xFFFE_02C3_A900_0000;
    try std.testing.expectEqual(expected_utf8_raw, utf8.raw);
    try std.testing.expectEqualStrings("é", utf8.asSsoBytes().slice());

    const corrupt = Value{ .raw = 0xFFFE_0700_0000_0000 };
    try std.testing.expect(!corrupt.isSso());
    try std.testing.expectEqual(@as(usize, 0), corrupt.ssoLength());
    try std.testing.expect(!corrupt.isPrimitive());

    const corrupt_special = Value{ .raw = TAG_SPECIAL | 2 };
    try std.testing.expect(!corrupt_special.isSpecial());
    try std.testing.expect(!corrupt_special.isPrimitive());
}

test "js_value View exhaustively decodes valid and malformed words" {
    try std.testing.expectEqual(View.empty, Value.empty().view());
    try std.testing.expectEqual(View.undefined, Value.undefinedValue().view());
    try std.testing.expectEqual(View.null_value, Value.nullValue().view());
    try std.testing.expectEqual(View{ .boolean = true }, Value.fromBool(true).view());
    try std.testing.expectEqual(View{ .int32 = 0 }, Value.fromFloat(0.0).view());
    try std.testing.expectEqual(View{ .int32 = -7 }, Value.fromInt32(-7).view());
    try std.testing.expectEqual(View{ .double = 3.5 }, Value.fromFloat(3.5).view());
    try std.testing.expectEqual(View.sso, Value.fromSso("abc").?.view());
    try std.testing.expectEqual(View{ .handle = 0x1234 }, (Value{ .raw = TAG_HANDLE | 0x1234 }).view());
    try std.testing.expectEqual(View{ .packed_handle = 0x5678 }, (Value{ .raw = TAG_HEAP_OBJ | 0x5678 }).view());
    try std.testing.expectEqual(View.malformed, (Value{ .raw = 0xFFFD_0000_0000_0001 }).view());
    try std.testing.expect(!((Value{ .raw = 0xFFFD_0000_0000_0001 }).isValid()));
    try std.testing.expectEqual(View.malformed, (Value{ .raw = TAG_SPECIAL | 2 }).view());
    try std.testing.expect(!((Value{ .raw = TAG_SPECIAL | 2 }).isValid()));
    try std.testing.expectEqual(View.malformed, (Value{ .raw = TAG_BOOL | 2 }).view());
    try std.testing.expect(!((Value{ .raw = TAG_BOOL | 2 }).isBool()));
    try std.testing.expect(!((Value{ .raw = TAG_BOOL | 2 }).isValid()));
    const dirty_i32 = Value{ .raw = TAG_INT32 | 0xDEAD_0000_0005 };
    try std.testing.expectEqual(View.malformed, dirty_i32.view());
    try std.testing.expect(!dirty_i32.isInt32());
    try std.testing.expect(!dirty_i32.isNumber());
    try std.testing.expect(!dirty_i32.isPrimitive());
    try std.testing.expect(!dirty_i32.isValid());
    const bad_sso_utf8 = Value{ .raw = 0xFFFF_FFFF_FFFF_FFFF };
    try std.testing.expect(!bad_sso_utf8.isSso());
    try std.testing.expect(!bad_sso_utf8.isPrimitive());
    try std.testing.expectEqual(View.malformed, bad_sso_utf8.view());
    try std.testing.expect(!bad_sso_utf8.isValid());
    const dirty_sso_pad = Value{
        .raw = if (builtin.cpu.arch.endian() == .little) 0xFFFE_01DE_ADBE_EF61 else 0xFFFE_0161_0000_00FF,
    };
    try std.testing.expect(!dirty_sso_pad.isSso());
    try std.testing.expectEqual(View.malformed, dirty_sso_pad.view());
    const bad_nan = Value{ .raw = 0x7FF8_0000_0000_0001 };
    try std.testing.expect(!bad_nan.isDouble());
    try std.testing.expectEqual(View.malformed, bad_nan.view());
    try std.testing.expect(!bad_nan.isValid());
    try std.testing.expectEqual(View.malformed, (Value{ .raw = 0xFFFE_0700_0000_0000 }).view());
    try std.testing.expect(!Value.empty().ssoEquals(Value.empty()));
    const sso_a = Value.fromSso("abc").?;
    try std.testing.expect(sso_a.ssoEquals(sso_a));
}
