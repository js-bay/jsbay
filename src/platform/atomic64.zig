//! Portable 64-bit atomic value.
//!
//! On 64-bit targets this aliases `std.atomic.Value(T)` directly with zero overhead. On 32-bit freestanding targets without hardware 64-bit atomics (e.g. RV32IMC), operations serialize through host critical-section hooks.

const std = @import("std");
const builtin = @import("builtin");

extern "c" fn jsbay_platform_atomic64_lock() void;
extern "c" fn jsbay_platform_atomic64_unlock() void;

pub fn Value(comptime T: type) type {
    if (@bitSizeOf(usize) >= @bitSizeOf(T) or builtin.os.tag != .freestanding) {
        return std.atomic.Value(T);
    }
    return struct {
        raw: T,

        const Self = @This();

        pub fn init(value: T) Self {
            return .{ .raw = value };
        }

        pub fn load(self: *const Self, comptime _: std.builtin.AtomicOrder) T {
            jsbay_platform_atomic64_lock();
            const v = @as(*const volatile T, &self.raw).*;
            jsbay_platform_atomic64_unlock();
            return v;
        }

        pub fn store(self: *Self, value: T, comptime _: std.builtin.AtomicOrder) void {
            jsbay_platform_atomic64_lock();
            @as(*volatile T, &self.raw).* = value;
            jsbay_platform_atomic64_unlock();
        }

        pub fn swap(self: *Self, operand: T, comptime _: std.builtin.AtomicOrder) T {
            jsbay_platform_atomic64_lock();
            const prev = @as(*volatile T, &self.raw).*;
            @as(*volatile T, &self.raw).* = operand;
            jsbay_platform_atomic64_unlock();
            return prev;
        }

        pub fn fetchAdd(self: *Self, operand: T, comptime _: std.builtin.AtomicOrder) T {
            jsbay_platform_atomic64_lock();
            const prev = @as(*volatile T, &self.raw).*;
            @as(*volatile T, &self.raw).* = prev +% operand;
            jsbay_platform_atomic64_unlock();
            return prev;
        }

        pub fn fetchSub(self: *Self, operand: T, comptime _: std.builtin.AtomicOrder) T {
            jsbay_platform_atomic64_lock();
            const prev = @as(*volatile T, &self.raw).*;
            @as(*volatile T, &self.raw).* = prev -% operand;
            jsbay_platform_atomic64_unlock();
            return prev;
        }

        pub fn cmpxchgStrong(
            self: *Self,
            expected_value: T,
            new_value: T,
            comptime _: std.builtin.AtomicOrder,
            comptime _: std.builtin.AtomicOrder,
        ) ?T {
            jsbay_platform_atomic64_lock();
            const prev = @as(*volatile T, &self.raw).*;
            if (prev == expected_value) {
                @as(*volatile T, &self.raw).* = new_value;
                jsbay_platform_atomic64_unlock();
                return null;
            }
            jsbay_platform_atomic64_unlock();
            return prev;
        }

        pub fn cmpxchgWeak(
            self: *Self,
            expected_value: T,
            new_value: T,
            comptime success_order: std.builtin.AtomicOrder,
            comptime fail_order: std.builtin.AtomicOrder,
        ) ?T {
            return self.cmpxchgStrong(expected_value, new_value, success_order, fail_order);
        }

        pub fn rmw(self: *Self, comptime op: std.builtin.AtomicRmwOp, operand: T, comptime _: std.builtin.AtomicOrder) T {
            jsbay_platform_atomic64_lock();
            const prev = @as(*volatile T, &self.raw).*;
            const next: T = switch (op) {
                .Xchg => operand,
                .Add => prev +% operand,
                .Sub => prev -% operand,
                .And => prev & operand,
                .Nand => ~(prev & operand),
                .Or => prev | operand,
                .Xor => prev ^ operand,
                .Max => @max(prev, operand),
                .Min => @min(prev, operand),
            };
            @as(*volatile T, &self.raw).* = next;
            jsbay_platform_atomic64_unlock();
            return prev;
        }

        pub fn bitSet(self: *Self, bit: std.math.Log2Int(T), comptime order: std.builtin.AtomicOrder) u1 {
            const mask = @as(T, 1) << bit;
            const prev = self.rmw(.Or, mask, order);
            return @intFromBool((prev & mask) != 0);
        }

        pub fn fetchMax(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Max, operand, order);
        }

        pub fn fetchMin(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Min, operand, order);
        }

        pub fn bitReset(self: *Self, bit: std.math.Log2Int(T), comptime order: std.builtin.AtomicOrder) u1 {
            const mask = @as(T, 1) << bit;
            const prev = self.rmw(.And, ~mask, order);
            return @intFromBool((prev & mask) != 0);
        }
    };
}

pub inline fn loadU64(ptr: *const u64, comptime order: std.builtin.AtomicOrder) u64 {
    if (@bitSizeOf(usize) >= 64 or builtin.os.tag != .freestanding) {
        return @atomicLoad(u64, ptr, order);
    }
    jsbay_platform_atomic64_lock();
    const v = @as(*const volatile u64, ptr).*;
    jsbay_platform_atomic64_unlock();
    return v;
}

pub inline fn storeU64(ptr: *u64, val: u64, comptime order: std.builtin.AtomicOrder) void {
    if (@bitSizeOf(usize) >= 64 or builtin.os.tag != .freestanding) {
        @atomicStore(u64, ptr, val, order);
        return;
    }
    jsbay_platform_atomic64_lock();
    @as(*volatile u64, ptr).* = val;
    jsbay_platform_atomic64_unlock();
}
