//! HyperValue local-slot encoding, token/scope-id allocation, and scope error mapping.
const std = @import("std");
const hyper_value = @import("js_value.zig");
pub const HyperValue = hyper_value.Value;
pub const LOCAL_KIND_BITS: u64 = @as(u64, 0b01) << 20;
pub const LOCAL_KIND_MASK: u64 = @as(u64, 0b11) << 20;
pub const LocalHint = u12;
pub const HINT_SENTINEL: usize = std.math.maxInt(LocalHint);
pub const LocalToken = u34;
pub const TOKEN_BLOCK_SIZE: u64 = 64;
pub const MAX_LOCAL_TOKEN: LocalToken = std.math.maxInt(LocalToken);

pub const ScopeError = error{
    Exception,
    InvalidArgument,
    WrongThread,
    InstanceNotFound,
    StaleValue,
    OutOfMemory,
    Unsupported,
    LoopFailed,
};

pub const FrameError = ScopeError;

pub fn statusToScopeError(status: c_int) ScopeError!void {
    return switch (status) {
        0 => {},
        1 => error.Exception,
        2 => error.InvalidArgument,
        3 => error.WrongThread,
        4 => error.InstanceNotFound,
        5 => error.StaleValue,
        6 => error.OutOfMemory,
        7 => error.Unsupported,
        8 => error.LoopFailed,
        else => error.InvalidArgument,
    };
}

pub const LocalScopeCallback = *const fn (u64, ?*anyopaque) callconv(.c) c_int;
pub const LocalCallback = *const fn (u64, ?*anyopaque, u64, usize, ?[*]const u64, *u64, *u64) callconv(.c) c_int;

var next_token_block = std.atomic.Value(u64).init(1);
var next_scope_block = std.atomic.Value(u64).init(0x1000);

const CounterState = struct {
    token_cur: u64 = 0,
    token_end: u64 = 0,
    scope_cur: u64 = 0,
    scope_end: u64 = 0,
};

threadlocal var tl: CounterState = .{};

pub fn allocLocalTokenFromCounter(counter: *std.atomic.Value(u64), cur_ref: *u64, end_ref: *u64) ?LocalToken {
    if (cur_ref.* >= end_ref.*) {
        var cur = counter.load(.monotonic);
        while (true) {
            if (cur > MAX_LOCAL_TOKEN) return null;
            const next = @min(cur +| TOKEN_BLOCK_SIZE, @as(u64, MAX_LOCAL_TOKEN) + 1);
            if (counter.cmpxchgWeak(cur, next, .monotonic, .monotonic)) |actual| {
                cur = actual;
                continue;
            }
            cur_ref.* = cur;
            end_ref.* = next;
            break;
        }
    }
    const tok = cur_ref.*;
    cur_ref.* += 1;
    return @intCast(tok);
}

pub fn allocLocalToken() ?LocalToken {
    const c = &tl;
    return allocLocalTokenFromCounter(&next_token_block, &c.token_cur, &c.token_end);
}

noinline fn refillScopeBlock(c: *CounterState) u64 {
    const start = next_scope_block.fetchAdd(TOKEN_BLOCK_SIZE, .monotonic);
    c.scope_cur = start + 1;
    c.scope_end = start + TOKEN_BLOCK_SIZE;
    return start;
}

pub inline fn allocScopeId() u64 {
    const c = &tl;
    if (c.scope_cur >= c.scope_end) return refillScopeBlock(c);
    const id = c.scope_cur;
    c.scope_cur = id + 1;
    return id;
}

pub inline fn packLocalSlot(slot_idx: usize, token: LocalToken) u64 {
    const hint: LocalHint = @intCast(@min(slot_idx, HINT_SENTINEL));
    const lo8: u64 = @as(u64, token & 0xFF) << 12;
    const hi26: u64 = @as(u64, token >> 8) << 22;
    return hyper_value.TAG_HANDLE | LOCAL_KIND_BITS | hi26 | lo8 | @as(u64, hint);
}

pub const DecodedLocal = struct {
    hint: LocalHint,
    token: LocalToken,
};

pub inline fn decodeLocalSlot(raw: u64) ?DecodedLocal {
    if ((raw & hyper_value.TAG_MASK) != hyper_value.TAG_HANDLE) return null;
    if ((raw & LOCAL_KIND_MASK) != LOCAL_KIND_BITS) return null;
    const hint: LocalHint = @intCast(raw & 0xFFF);
    const lo: LocalToken = @intCast((raw >> 12) & 0xFF);
    const hi: LocalToken = @intCast((raw >> 22) & 0x3FF_FFFF);
    const token: LocalToken = lo | (hi << 8);
    if (token == 0) return null;
    return .{ .hint = hint, .token = token };
}

pub const FLAG_OWNED: u8 = 1 << 0;
pub const FLAG_IS_OBJ: u8 = 1 << 1;
pub const FLAG_IS_STR: u8 = 1 << 2;
pub const FLAG_JSC_STRING_REF: u8 = 1 << 3;
pub const FLAG_IS_ARRAY_BUFFER: u8 = 1 << 4;
