//! Shared infrastructure for the JSC backend submodules.
//!
//! Exposes the shared `jsc` bindings, JSTypedArrayType constants, the per-context opaque side table, and string/JSON/exception helpers.
//!
//! Declarations used by the JSC backend are re-exported through `backend/jsc.zig`.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("wake_loop");
const simd_utf = @import("simd_utf");

pub const jsc = @import("jsc_c.zig");

// ---- TypedArray kind constants mirroring JSTypedArrayType ----
// Re-export the typed-array kinds used by this backend as c_int constants.
pub const JSC_TA_INT8: c_int = @intCast(jsc.kJSTypedArrayTypeInt8Array);
pub const JSC_TA_INT16: c_int = @intCast(jsc.kJSTypedArrayTypeInt16Array);
pub const JSC_TA_INT32: c_int = @intCast(jsc.kJSTypedArrayTypeInt32Array);
pub const JSC_TA_UINT8: c_int = @intCast(jsc.kJSTypedArrayTypeUint8Array);
pub const JSC_TA_UINT8C: c_int = @intCast(jsc.kJSTypedArrayTypeUint8ClampedArray);
pub const JSC_TA_UINT16: c_int = @intCast(jsc.kJSTypedArrayTypeUint16Array);
pub const JSC_TA_UINT32: c_int = @intCast(jsc.kJSTypedArrayTypeUint32Array);
pub const JSC_TA_FLOAT32: c_int = @intCast(jsc.kJSTypedArrayTypeFloat32Array);
pub const JSC_TA_FLOAT64: c_int = @intCast(jsc.kJSTypedArrayTypeFloat64Array);
pub const JSC_TA_ARRAYBUFFER: c_int = @intCast(jsc.kJSTypedArrayTypeArrayBuffer);
pub const JSC_TA_NONE: c_int = @intCast(jsc.kJSTypedArrayTypeNone);

// BigInt64Array / BigUint64Array kind constants (declared after the original JSC_TA_* block in jsc.zig — kept here so all kind constants live in one place).
pub const JSC_TA_BIG_INT64: c_int = @intCast(jsc.kJSTypedArrayTypeBigInt64Array);
pub const JSC_TA_BIG_UINT64: c_int = @intCast(jsc.kJSTypedArrayTypeBigUint64Array);

// ---- Context-opaque side table ----
//
// JSCore doesn't have a built-in opaque slot on the context, so we use a side HashMap keyed by the context pointer address.

var context_opaque: std.AutoHashMap(usize, usize) = std.AutoHashMap(usize, usize).init(std.heap.c_allocator);
var opaque_mutex: sync.Mutex = .{};

pub fn setContextOpaque(ctx: jsc.JSGlobalContextRef, data: ?*anyopaque) void {
    opaque_mutex.lock();
    defer opaque_mutex.unlock();
    // Signature must stay `void` until `engine.zig`, `backend_dispatch.zig`, and sibling backends adopt fallible registration.
    context_opaque.put(@intFromPtr(ctx), @intFromPtr(data)) catch |err| {
        std.log.err("jsc.setContextOpaque: failed to record opaque pointer for ctx {x}: {s}", .{ @intFromPtr(ctx), @errorName(err) });
    };
}

pub fn getContextOpaque(ctx: jsc.JSGlobalContextRef) ?*anyopaque {
    opaque_mutex.lock();
    defer opaque_mutex.unlock();
    const val = context_opaque.get(@intFromPtr(ctx)) orelse return null;
    return @ptrFromInt(val);
}

pub fn removeContextOpaque(ctx: jsc.JSGlobalContextRef) void {
    opaque_mutex.lock();
    defer opaque_mutex.unlock();
    _ = context_opaque.remove(@intFromPtr(ctx));
}

pub fn instanceIdFromCtx(ctx: jsc.JSGlobalContextRef) i32 {
    const ptr = getContextOpaque(ctx);
    return @bitCast(@as(u32, @truncate(@intFromPtr(ptr))));
}

// ---- String / JSON / exception helpers ----
//
// These are file-level helpers used by every other submodule. They are also re-exported via `JscBackend.{jsStringFromSlice, valueToString, jsonStringify, jsonParse, formatException}` so external call sites such as cjs.zig keep working unchanged.

// Vectorized ASCII transcode: delegates to simd_utf package.
fn fastUtf8ToUtf16(dst: []jsc.JSChar, src: []const u8) !usize {
    return simd_utf.transcodeUtf8ToUtf16(dst, src);
}

pub fn isAsciiNoNul(s: []const u8) bool {
    var i: usize = 0;
    const vec_len: usize = 16;
    if (s.len >= vec_len) {
        const zero_vec: @Vector(vec_len, u8) = @splat(0);
        const hi_vec: @Vector(vec_len, u8) = @splat(0x80);
        while (i + vec_len <= s.len) : (i += vec_len) {
            const chunk: @Vector(vec_len, u8) = s[i..][0..vec_len].*;
            if (@reduce(.Or, (chunk == zero_vec) | (chunk >= hi_vec))) return false;
        }
    }
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (b == 0 or b >= 0x80) return false;
    }
    return true;
}

fn jscTempAllocator() std.mem.Allocator {
    return std.heap.c_allocator;
}

pub fn asciiNoNulJsStringWithAllocator(allocator: std.mem.Allocator, s: []const u8) jsc.JSStringRef {
    if (s.len == 0) {
        const dummy = [_]jsc.JSChar{0};
        return jsc.JSStringCreateWithCharacters(&dummy, 0);
    }
    if (s.len < 4096) {
        var cbuf: [4096]u8 = undefined;
        @memcpy(cbuf[0..s.len], s);
        cbuf[s.len] = 0;
        return jsc.JSStringCreateWithUTF8CString(&cbuf);
    }
    const cbuf = allocator.allocSentinel(u8, s.len, 0) catch return null;
    defer allocator.free(cbuf);
    @memcpy(cbuf[0..s.len], s);
    return jsc.JSStringCreateWithUTF8CString(cbuf.ptr);
}

pub fn jsStringFromKnownAsciiNoNulWithAllocator(allocator: std.mem.Allocator, s: []const u8) jsc.JSStringRef {
    if (comptime builtin.is_test) {
        if (fail_next_typed_string_for_testing.swap(false, .acq_rel)) return null;
    }
    return asciiNoNulJsStringWithAllocator(allocator, s);
}

pub fn jsStringFromKnownAsciiNoNul(s: []const u8) jsc.JSStringRef {
    return jsStringFromKnownAsciiNoNulWithAllocator(jscTempAllocator(), s);
}

pub fn jsStringFromSliceWithAllocator(allocator: std.mem.Allocator, s: []const u8) jsc.JSStringRef {
    // JSStringCreateWithUTF8CString preserves JSC's compact 8-bit backing for ASCII at any length; UTF-16 keeps embedded 0x00 and non-ASCII text.
    if (comptime builtin.is_test) {
        if (fail_next_typed_string_for_testing.swap(false, .acq_rel)) return null;
    }
    if (s.len == 0) {
        const dummy = [_]jsc.JSChar{0};
        return jsc.JSStringCreateWithCharacters(&dummy, 0);
    }
    if (isAsciiNoNul(s)) return asciiNoNulJsStringWithAllocator(allocator, s);
    if (s.len <= 4096) {
        var stack_buf: [4096]jsc.JSChar = undefined;
        const count = fastUtf8ToUtf16(&stack_buf, s) catch return null;
        return jsc.JSStringCreateWithCharacters(&stack_buf, count);
    }
    const utf16 = allocator.alloc(jsc.JSChar, s.len) catch return null;
    defer allocator.free(utf16);
    const count = fastUtf8ToUtf16(utf16, s) catch return null;
    return jsc.JSStringCreateWithCharacters(utf16.ptr, count);
}

pub const JscUtf8StringResult = union(enum) {
    ok: jsc.JSStringRef,
    invalid_argument,
    out_of_memory,
};

/// Single-pass UTF-8 validation and JSC string construction.
/// Preserves InvalidArgument precedence over OutOfMemory when allocation fails.
pub fn jsStringFromUtf8CheckedWithAllocator(allocator: std.mem.Allocator, s: []const u8) JscUtf8StringResult {
    if (comptime builtin.is_test) {
        if (fail_next_typed_string_for_testing.load(.acquire)) {
            if (!simd_utf.validateUtf8(s)) return .invalid_argument;
            if (fail_next_typed_string_for_testing.swap(false, .acq_rel)) return .out_of_memory;
        }
    }
    if (s.len == 0) {
        const dummy = [_]jsc.JSChar{0};
        const ref = jsc.JSStringCreateWithCharacters(&dummy, 0) orelse return .out_of_memory;
        return .{ .ok = ref };
    }
    if (isAsciiNoNul(s)) {
        const ref = asciiNoNulJsStringWithAllocator(allocator, s) orelse return .out_of_memory;
        return .{ .ok = ref };
    }
    if (s.len <= 4096) {
        var stack_buf: [4096]jsc.JSChar = undefined;
        const count = fastUtf8ToUtf16(&stack_buf, s) catch return .invalid_argument;
        const ref = jsc.JSStringCreateWithCharacters(&stack_buf, count) orelse return .out_of_memory;
        return .{ .ok = ref };
    }
    const utf16 = allocator.alloc(jsc.JSChar, s.len) catch {
        return if (!simd_utf.validateUtf8(s)) .invalid_argument else .out_of_memory;
    };
    defer allocator.free(utf16);
    const count = fastUtf8ToUtf16(utf16, s) catch return .invalid_argument;
    const ref = jsc.JSStringCreateWithCharacters(utf16.ptr, count) orelse return .out_of_memory;
    return .{ .ok = ref };
}

pub fn jsStringFromUtf8Checked(s: []const u8) JscUtf8StringResult {
    return jsStringFromUtf8CheckedWithAllocator(jscTempAllocator(), s);
}

pub fn jsStringFromSlice(s: []const u8) jsc.JSStringRef {
    return jsStringFromSliceWithAllocator(jscTempAllocator(), s);
}

pub fn jsStringFromUtf16(s: []const u16) jsc.JSStringRef {
    return jsc.JSStringCreateWithCharacters(s.ptr, s.len);
}

/// Exact UTF-8 byte length of a UTF-16 slice (unpaired surrogates counted as U+FFFD = 3 bytes).
/// Uses branchless SIMD lane sums: len + count(u >= 0x80) + count(u >= 0x800) - 2 * count(valid surrogate pairs).
pub fn utf16EncodedUtf8Len(units: []const u16) usize {
    var extra: usize = 0;
    var pair_count: usize = 0;
    var i: usize = 0;
    const VEC_U16: usize = 16;
    const c_80: @Vector(VEC_U16, u16) = @splat(0x80);
    const c_800: @Vector(VEC_U16, u16) = @splat(0x800);
    const c_mask: @Vector(VEC_U16, u16) = @splat(0xFC00);
    const c_hi: @Vector(VEC_U16, u16) = @splat(0xD800);
    const c_lo: @Vector(VEC_U16, u16) = @splat(0xDC00);
    const ones: @Vector(VEC_U16, u16) = @splat(1);
    const zeros: @Vector(VEC_U16, u16) = @splat(0);

    // Flush u16 accumulators every 128 chunks (max +2 per lane per iter, well within u16).
    while (i + VEC_U16 <= units.len) {
        const block_end = @min(units.len, i + 128 * VEC_U16);
        var acc_extra: @Vector(VEC_U16, u16) = zeros;
        var acc_pairs: @Vector(VEC_U16, u16) = zeros;
        while (i + VEC_U16 <= block_end) : (i += VEC_U16) {
            const v: @Vector(VEC_U16, u16) = units[i..][0..VEC_U16].*;
            if (@reduce(.Or, v) < 0x80) continue;
            acc_extra += @select(u16, v >= c_80, ones, zeros);
            acc_extra += @select(u16, v >= c_800, ones, zeros);
            const is_hi = (v & c_mask) == c_hi;
            if (@reduce(.Or, @as(@Vector(VEC_U16, u16), @intFromBool(is_hi))) != 0) {
                if (i + VEC_U16 < units.len) {
                    const next_v: @Vector(VEC_U16, u16) = units[i + 1 ..][0..VEC_U16].*;
                    const is_pair = is_hi & ((next_v & c_mask) == c_lo);
                    acc_pairs += @select(u16, is_pair, ones, zeros);
                } else {
                    // Last full vector: check pairs within lanes 0..14 explicitly.
                    var k: usize = 0;
                    while (k + 1 < VEC_U16) : (k += 1) {
                        if ((units[i + k] & 0xFC00) == 0xD800 and (units[i + k + 1] & 0xFC00) == 0xDC00) {
                            pair_count += 1;
                        }
                    }
                }
            }
        }
        extra += @reduce(.Add, acc_extra);
        pair_count += @reduce(.Add, acc_pairs);
    }
    while (i < units.len) : (i += 1) {
        const u = units[i];
        if (u >= 0x80) {
            extra += 1;
            if (u >= 0x800) {
                extra += 1;
                if ((u & 0xFC00) == 0xD800 and i + 1 < units.len and (units[i + 1] & 0xFC00) == 0xDC00) {
                    pair_count += 1;
                }
            }
        }
    }
    // Every valid surrogate pair adds +4 to `extra` (both units >= 0x800), so `extra >= pair_count * 2`.
    return units.len + (extra - pair_count * 2);
}

inline fn copyAsciiUtf16ToUtf8(dst: [*]u8, units: []const u16) void {
    var i: usize = 0;
    const VEC_U16: usize = 16;
    while (i + VEC_U16 <= units.len) : (i += VEC_U16) {
        const chunk: @Vector(VEC_U16, u16) = units[i..][0..VEC_U16].*;
        const narrowed: @Vector(VEC_U16, u8) = @truncate(chunk);
        dst[i..][0..VEC_U16].* = narrowed;
    }
    while (i < units.len) : (i += 1) {
        dst[i] = @truncate(units[i]);
    }
}

/// Transcode a JSC string into caller-provided UTF-8 storage without allocating or partial writes on overflow.
pub fn jsStringToUtf8Into(js_str: jsc.JSStringRef, dst: ?[*]u8, capacity: usize, out_len: *usize) bool {
    out_len.* = 0;
    if (js_str == null) return false;
    const len = jsc.JSStringGetLength(js_str);
    if (len == 0) return dst != null;
    const chars_ptr = jsc.JSStringGetCharactersPtr(js_str) orelse return false;
    const units: []const u16 = @ptrCast(chars_ptr[0..len]);
    if (dst) |out_ptr| {
        if (capacity >= len * 3) {
            const written = simd_utf.transcodeUtf16ToUtf8(out_ptr[0..capacity], units) catch return false;
            out_len.* = written;
            return true;
        }
    }
    const exact = utf16EncodedUtf8Len(units);
    out_len.* = exact;
    const out_ptr = dst orelse return false;
    if (capacity < exact) return false;
    if (exact == units.len) {
        copyAsciiUtf16ToUtf8(out_ptr, units);
        return true;
    }
    const written = simd_utf.transcodeUtf16ToUtf8(out_ptr[0..capacity], units) catch return false;
    out_len.* = written;
    return true;
}

var fail_next_typed_string_for_testing = std.atomic.Value(bool).init(false);

pub fn failNextTypedStringForTesting() void {
    fail_next_typed_string_for_testing.store(true, .release);
}

pub fn jsStringToOwnedAlloc(allocator: std.mem.Allocator, js_str: jsc.JSStringRef) ?[]u8 {
    if (js_str == null) return null;
    // JSStringGetUTF8CString exposes an empty result for an unpaired UTF-16 surrogate on this JSC build. Encode the native UTF-16 units ourselves so public strings always use U+FFFD for each unpaired half.
    const len = jsc.JSStringGetLength(js_str);
    const chars = jsc.JSStringGetCharactersPtr(js_str);
    if (len != 0 and chars == null) return null;
    var out = std.ArrayList(u8).empty;
    out.ensureTotalCapacityPrecise(allocator, len * 3) catch return null;
    var i: usize = 0;
    while (i < len) {
        const unit = chars[i];
        var scalar: u21 = unit;
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            if (i + 1 < len and chars[i + 1] >= 0xDC00 and chars[i + 1] <= 0xDFFF) {
                scalar = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, chars[i + 1]) - 0xDC00);
                i += 1;
            } else scalar = std.unicode.replacement_character;
        } else if (unit >= 0xDC00 and unit <= 0xDFFF) scalar = std.unicode.replacement_character;
        var encoded: [4]u8 = undefined;
        const written = std.unicode.utf8Encode(scalar, &encoded) catch return null;
        out.appendSliceAssumeCapacity(encoded[0..written]);
        i += 1;
    }
    return out.toOwnedSlice(allocator) catch null;
}

pub fn jsStringToOwned(js_str: jsc.JSStringRef) ?[]const u8 {
    return jsStringToOwnedAlloc(std.heap.c_allocator, js_str);
}

pub fn valueToStringAlloc(allocator: std.mem.Allocator, ctx_ref: jsc.JSContextRef, val: jsc.JSValueRef) ?[]u8 {
    if (val == null) return null;
    var exc: jsc.JSValueRef = null;
    const js_str = jsc.JSValueToStringCopy(ctx_ref, val, &exc);
    if (js_str == null) return null;
    defer jsc.JSStringRelease(js_str);
    return jsStringToOwnedAlloc(allocator, js_str);
}

pub fn valueToString(ctx_ref: jsc.JSContextRef, val: jsc.JSValueRef) ?[]const u8 {
    return valueToStringAlloc(std.heap.c_allocator, ctx_ref, val);
}

fn shrinkOwned(allocator: std.mem.Allocator, buf: []u8, len: usize) ?[]u8 {
    if (len == buf.len) return buf;
    if (allocator.resize(buf, len)) {
        // resize(0) frees the allocation. The empty slice is not a second copy.
        return if (len == 0) buf[0..0] else buf[0..len];
    }
    return allocator.realloc(buf, len) catch {
        allocator.free(buf);
        return null;
    };
}

pub fn jsonStringify(ctx_ref: jsc.JSContextRef, val: jsc.JSValueRef) ?[]const u8 {
    if (val == null) return null;
    var exc: jsc.JSValueRef = null;
    const js_str = jsc.JSValueCreateJSONString(ctx_ref, val, 0, &exc);
    if (exc != null or js_str == null) {
        if (js_str != null) jsc.JSStringRelease(js_str);
        return null;
    }
    defer jsc.JSStringRelease(js_str);
    return jsStringToOwned(js_str);
}

pub fn jsonParse(ctx_ref: jsc.JSContextRef, json: []const u8) jsc.JSValueRef {
    const js_str = jsStringFromSlice(json) orelse return null;
    defer jsc.JSStringRelease(js_str);
    return jsc.JSValueMakeFromJSONString(ctx_ref, js_str);
}

pub fn formatException(ctx_ref: jsc.JSContextRef, exc: jsc.JSValueRef) ?[]const u8 {
    if (exc == null) return std.heap.c_allocator.dupe(u8, "JavaScript error") catch null;
    return valueToString(ctx_ref, exc) orelse (std.heap.c_allocator.dupe(u8, "JavaScript error") catch null);
}

pub fn makeStringValue(ctx_ref: jsc.JSContextRef, s: []const u8) jsc.JSValueRef {
    const js_str = jsStringFromSlice(s) orelse return null;
    defer jsc.JSStringRelease(js_str);
    return jsc.JSValueMakeString(ctx_ref, js_str);
}

pub fn setProperty(ctx_ref: jsc.JSContextRef, obj: jsc.JSObjectRef, name: []const u8, val: jsc.JSValueRef) void {
    const js_name = jsStringFromSlice(name) orelse return;
    defer jsc.JSStringRelease(js_name);
    var exc: jsc.JSValueRef = null;
    jsc.JSObjectSetProperty(ctx_ref, obj, js_name, val, 0, &exc);
}

pub fn makeFunction(ctx_ref: jsc.JSContextRef, name: []const u8, callback: jsc.JSObjectCallAsFunctionCallback) jsc.JSObjectRef {
    const js_name = jsStringFromSlice(name) orelse return null;
    defer jsc.JSStringRelease(js_name);
    return jsc.JSObjectMakeFunctionWithCallback(ctx_ref, js_name, callback);
}

pub fn throwError(ctx_ref: jsc.JSContextRef, exception: [*c]jsc.JSValueRef, msg: []const u8) jsc.JSValueRef {
    // Construct a proper Error object so JS catch handlers can read `e.message`. `new Error(msg)` takes a single string argument.
    const msg_val = makeStringValue(ctx_ref, msg) orelse return jsc.JSValueMakeUndefined(ctx_ref);
    var args = [_]jsc.JSValueRef{msg_val};
    var inner_exc: jsc.JSValueRef = null;
    const err_obj = jsc.JSObjectMakeError(ctx_ref, 1, &args, &inner_exc);
    exception[0] = if (err_obj != null) err_obj else msg_val;
    return jsc.JSValueMakeUndefined(ctx_ref);
}

// ---- No-ctx JS-null sentinel ----
//
// JSC has no compile-time JS-null constant — every real `JSValueRef` representing JS `null` comes from `JSValueMakeNull(ctx)`, which needs a context. To preserve the JS-level distinction between `null` and `undefined` at the `ActiveEngine.Value` layer even when callers default-init a slot without a context, `nullValue()` hands back this non-null, non-aligned pointer. Real JSC values are always aligned to at least 8 bytes, so `0x1` can never collide. The sentinel is recognised by `isNull` / `isUndefined` / `dupValue` / `freeValue` and **must be lifted** to a real `JSValueMakeNull(ctx)` ref before being handed to any raw JSC API (see `liftSentinel`).
pub const NULL_SENTINEL: jsc.JSValueRef = @ptrFromInt(0x1);

pub fn isSentinel(val: jsc.JSValueRef) bool {
    return val == NULL_SENTINEL;
}

/// Replace the no-ctx null sentinel with a real `JSValueMakeNull(ctx)` ref before forwarding into a JSC API that would otherwise dereference it. Pass-through for every other value (including C `null`, which JSC API callers handle directly).
pub fn liftSentinel(ctx_ref: jsc.JSContextRef, val: jsc.JSValueRef) jsc.JSValueRef {
    if (val == NULL_SENTINEL) return jsc.JSValueMakeNull(ctx_ref);
    return val;
}

/// The typed layer represents undefined as a C-null handle until it crosses a JavaScriptCore API boundary.  JSC APIs need a real JSValueRef there; null itself is represented by NULL_SENTINEL and is handled by liftSentinel.
pub fn liftValue(ctx_ref: jsc.JSContextRef, val: jsc.JSValueRef) jsc.JSValueRef {
    if (val == null) return jsc.JSValueMakeUndefined(ctx_ref);
    return liftSentinel(ctx_ref, val);
}

test "jsStringFromSlice stack fast-path and embedded null roundtrip" {
    // Empty string
    const empty = jsStringFromSlice("");
    try std.testing.expect(empty != null);
    defer jsc.JSStringRelease(empty);
    try std.testing.expectEqual(@as(usize, 0), jsc.JSStringGetLength(empty));

    // Stack path with embedded null (<= 256 bytes)
    const embedded_nul = "prefix\x00suffix";
    const s_nul = jsStringFromSlice(embedded_nul);
    try std.testing.expect(s_nul != null);
    defer jsc.JSStringRelease(s_nul);
    try std.testing.expectEqual(embedded_nul.len, jsc.JSStringGetLength(s_nul));
    const roundtrip_nul = jsStringToOwnedAlloc(std.testing.allocator, s_nul);
    try std.testing.expect(roundtrip_nul != null);
    defer std.testing.allocator.free(roundtrip_nul.?);
    try std.testing.expectEqualStrings(embedded_nul, roundtrip_nul.?);

    // Stack path with UTF-8 multi-byte characters
    const utf8_sample = "hello 🌍 world";
    const s_utf8 = jsStringFromSlice(utf8_sample);
    try std.testing.expect(s_utf8 != null);
    defer jsc.JSStringRelease(s_utf8);
    const roundtrip_utf8 = jsStringToOwnedAlloc(std.testing.allocator, s_utf8);
    try std.testing.expect(roundtrip_utf8 != null);
    defer std.testing.allocator.free(roundtrip_utf8.?);
    try std.testing.expectEqualStrings(utf8_sample, roundtrip_utf8.?);

    // Medium (300B) and large (5000B) ASCII paths both keep exact length via UTF8CString
    var large_buf: [300]u8 = undefined;
    @memset(&large_buf, 'x');
    const s_large = jsStringFromSlice(&large_buf);
    try std.testing.expect(s_large != null);
    defer jsc.JSStringRelease(s_large);
    try std.testing.expectEqual(@as(usize, 300), jsc.JSStringGetLength(s_large));

    var huge_buf: [5000]u8 = undefined;
    @memset(&huge_buf, 'a');
    const s_huge = jsStringFromSlice(&huge_buf);
    try std.testing.expect(s_huge != null);
    defer jsc.JSStringRelease(s_huge);
    try std.testing.expectEqual(@as(usize, 5000), jsc.JSStringGetLength(s_huge));
    const roundtrip_huge = jsStringToOwnedAlloc(std.testing.allocator, s_huge);
    try std.testing.expect(roundtrip_huge != null);
    defer std.testing.allocator.free(roundtrip_huge.?);
    try std.testing.expectEqualStrings(&huge_buf, roundtrip_huge.?);

    const ctx = jsc.JSGlobalContextCreateInGroup(null, null);
    try std.testing.expect(ctx != null);
    defer jsc.JSGlobalContextRelease(ctx);
    const json_str = jsStringFromKnownAsciiNoNul("{\"ok\":true,\"n\":42}");
    try std.testing.expect(json_str != null);
    defer jsc.JSStringRelease(json_str);
    const parsed_json = jsc.JSValueMakeFromJSONString(ctx, json_str);
    try std.testing.expect(parsed_json != null and jsc.JSValueIsObject(ctx, parsed_json));

    // Invalid UTF-8 should safely return null
    const invalid_utf8 = [_]u8{ 0xFF, 0xFE, 0xFD };
    try std.testing.expect(jsStringFromSlice(&invalid_utf8) == null);
}

test "utf16EncodedUtf8Len matches scalar oracle across SIMD and surrogate boundaries" {
    const oracle = struct {
        fn len(units: []const u16) usize {
            var total: usize = 0;
            var i: usize = 0;
            while (i < units.len) : (i += 1) {
                const u = units[i];
                if (u < 0x80) {
                    total += 1;
                } else if (u < 0x800) {
                    total += 2;
                } else if (u >= 0xD800 and u <= 0xDBFF and i + 1 < units.len and units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF) {
                    total += 4;
                    i += 1;
                } else {
                    total += 3;
                }
            }
            return total;
        }
    }.len;

    const a15: [15]u16 = @splat('a');
    const a16: [16]u16 = @splat('a');
    const a17: [17]u16 = @splat('a');
    const b14: [14]u16 = @splat('b');
    const l14: [14]u16 = @splat(0x07FF);
    const c15: [15]u16 = @splat(0x4E2D);
    const cases = [_][]const u16{
        &.{},
        &a15,
        &a16,
        &a17,
        &[_]u16{ 'a', 0x00E9, 0x4E2D, 0xD83D, 0xDE80, 0xD800, 'x', 0xDC00 },
        &(a15 ++ [_]u16{ 0xD83D, 0xDE80 } ++ b14),
        &(a15 ++ [_]u16{ 0xD83D, 0xDE80 }),
        &(a15 ++ [_]u16{ 0xD800, 'z', 0xDC00 } ++ l14),
        &(a16 ++ [_]u16{ 0xD83D, 0xDE80 } ++ c15),
    };
    for (cases) |units| {
        try std.testing.expectEqual(oracle(units), utf16EncodedUtf8Len(units));
    }

    var big: [2065]u16 = undefined;
    for (&big, 0..) |*slot, idx| {
        slot.* = switch (idx % 11) {
            0 => 'A',
            1 => 0x00E9,
            2 => 0x4E2D,
            3 => 0xD83D,
            4 => 0xDE80,
            5 => 0xD800,
            6 => 0xDC00,
            else => 'x',
        };
    }
    // Force a valid surrogate pair directly across the 128 * 16 = 2048 accumulator block boundary.
    big[2047] = 0xD83D;
    big[2048] = 0xDE80;
    try std.testing.expectEqual(oracle(&big), utf16EncodedUtf8Len(&big));
}
