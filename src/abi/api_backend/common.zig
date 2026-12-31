//! Result unions, UTF-8 copy helpers, and test fault seams shared by the raw Value operation adapters.

const std = @import("std");
const builtin = @import("builtin");
const backend = @import("../../backend.zig");
const backend_native = backend.native;
const simd_utf = @import("simd_utf");
const ActiveEngine = backend.ActiveEngine;
const EvalResult = @import("../../types.zig").EvalResult;

/// Copy any backend exception into caller-owned storage without taking ownership of `result`. A null exception message signals allocation failure.
pub fn consumeEvalResult(allocator: std.mem.Allocator, result: EvalResult) union(enum) {
    completed,
    exception: ?[]u8,
} {
    const message = result.err orelse return .completed;
    const detail = if (message.len == 0) "script exception" else message;
    return .{ .exception = allocator.dupe(u8, detail) catch null };
}

pub const Result = union(enum) {
    ok: ActiveEngine.Value,
    exception: ActiveEngine.Value,
    out_of_memory,
};

/// Predicate-style operations report their boolean separately from a thrown JavaScript value, so `false` is never confused with an exception.
pub const BoolResult = union(enum) {
    ok: bool,
    exception: ActiveEngine.Value,
    out_of_memory,
};

/// Conversion results deliberately keep a thrown JavaScript value separate from allocation failure.  The older convenience helpers flatten both to null and drain exceptions, which is unsuitable for the typed C ABI.
pub const BytesResult = union(enum) {
    ok: []u8,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

pub const BufferSliceResult = union(enum) {
    ok: []const u8,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

pub const BorrowedBuffer = struct {
    bytes: []const u8,
    jsc_guard_obj: ?*anyopaque = null,

    pub fn deinit(self: *BorrowedBuffer, ctx: ActiveEngine.Context) void {
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            if (self.jsc_guard_obj) |raw_obj| {
                const m = backend_native.jsc;
                const obj: m.jsc.JSObjectRef = @ptrCast(raw_obj);
                m.jsc.JSValueUnprotect(@ptrCast(ctx), obj);
                self.jsc_guard_obj = null;
            }
        }
    }
};

pub const BorrowedBufferResult = union(enum) {
    ok: BorrowedBuffer,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

pub const BytesIntoResult = union(enum) {
    ok,
    buffer_too_small,
    exception: ActiveEngine.Value,
    out_of_memory,
    invalid_argument,
};

/// Validate or transcode QuickJS WTF-8/UTF-8 bytes into caller buffer without heap allocation. Always sets `out_len.*` when input is valid UTF-8/WTF-8.
pub fn copyValidatedUtf8(dst: ?[*]u8, capacity: usize, out_len: *usize, src: []const u8) enum { ok, buffer_too_small, invalid_argument } {
    if (simd_utf.isAscii(src) or std.unicode.utf8ValidateSlice(src)) {
        out_len.* = src.len;
        const out_ptr = dst orelse return .buffer_too_small;
        if (capacity < src.len) return .buffer_too_small;
        if (src.len > 0) @memcpy(out_ptr[0..src.len], src);
        return .ok;
    }
    _ = std.unicode.Wtf8View.init(src) catch return .invalid_argument;
    out_len.* = src.len;
    const out_ptr = dst orelse return .buffer_too_small;
    if (capacity < src.len) return .buffer_too_small;
    if (src.len > 0) std.unicode.wtf8ToUtf8Lossy(out_ptr[0..src.len], src) catch return .invalid_argument;
    return .ok;
}

/// Typed string construction keeps JSC's UTF-16 allocation failure distinct from an empty JavaScript string.
pub var fail_next_constructor_for_testing = false;

/// Test-only allocation fault seam for the typed constructor status contract. It is deliberately not a C export.
pub fn failNextConstructorForTesting() void {
    if (builtin.is_test) fail_next_constructor_for_testing = true;
}

pub fn peekConstructorFaultForTesting() bool {
    return builtin.is_test and fail_next_constructor_for_testing;
}

pub fn consumeConstructorFault() bool {
    if (!builtin.is_test or !fail_next_constructor_for_testing) return false;
    fail_next_constructor_for_testing = false;
    return true;
}

pub var fail_next_key_allocation_for_testing = false;

/// Test-only fault seam for the next property-key copy inside property ops.
pub fn failNextKeyAllocationForTesting() void {
    if (builtin.is_test) fail_next_key_allocation_for_testing = true;
}

pub fn consumeKeyFault() bool {
    if (!builtin.is_test or !fail_next_key_allocation_for_testing) return false;
    fail_next_key_allocation_for_testing = false;
    return true;
}
