//! Freestanding/RTOS wake_native adapter delegating synchronization and clocks to host C hooks.

const std = @import("std");

extern "c" fn jsbay_platform_monotonic_ms() u64;
extern "c" fn jsbay_platform_sleep_ms(ms: u64) void;
extern "c" fn jsbay_platform_mutex_lock(slot: *usize) void;
extern "c" fn jsbay_platform_mutex_unlock(slot: *usize) void;
extern "c" fn jsbay_platform_mutex_trylock(slot: *usize) c_int;
extern "c" fn jsbay_platform_mutex_deinit(slot: *usize) void;
extern "c" fn jsbay_platform_waiter_destroy(slot: *usize) void;
extern "c" fn jsbay_platform_waiter_generation(slot: *usize) u32;
extern "c" fn jsbay_platform_waiter_signal(slot: *usize) void;
extern "c" fn jsbay_platform_waiter_broadcast(slot: *usize) void;
extern "c" fn jsbay_platform_waiter_wait(slot: *usize, expected: u32, timeout_ms: i64) c_int;

pub const Generation = enum(u32) { _ };

pub const Mutex = struct {
    slot: usize = 0,

    pub fn lock(self: *Mutex) void {
        jsbay_platform_mutex_lock(&self.slot);
    }

    pub fn unlock(self: *Mutex) void {
        jsbay_platform_mutex_unlock(&self.slot);
    }

    pub fn tryLock(self: *Mutex) bool {
        return jsbay_platform_mutex_trylock(&self.slot) != 0;
    }

    pub fn deinit(self: *Mutex) void {
        jsbay_platform_mutex_deinit(&self.slot);
    }
};

pub fn monotonicMs() u64 {
    return jsbay_platform_monotonic_ms();
}

pub fn sleepMs(ms: u64) void {
    jsbay_platform_sleep_ms(ms);
}

pub const Waiter = struct {
    slot: usize = 0,

    pub const init: Waiter = .{};

    pub fn deinit(self: *Waiter) void {
        jsbay_platform_waiter_destroy(&self.slot);
    }

    pub fn generation(self: *Waiter) Generation {
        return @fromBackingInt(@intCast(jsbay_platform_waiter_generation(&self.slot)));
    }

    pub fn signal(self: *Waiter) void {
        jsbay_platform_waiter_signal(&self.slot);
    }

    pub fn broadcast(self: *Waiter) void {
        jsbay_platform_waiter_broadcast(&self.slot);
    }

    pub fn waitUntilChange(self: *Waiter, expected: Generation, timeout_ms: ?u64) bool {
        const clamped: i64 = if (timeout_ms) |ms|
            @intCast(@min(ms, @as(u64, std.math.maxInt(i64))))
        else
            -1;
        return jsbay_platform_waiter_wait(&self.slot, @backingInt(expected), clamped) != 0;
    }
};

pub const Condition = struct {
    pub const WaitResult = enum { notified, timed_out };

    native: Waiter = .init,

    pub const init: Condition = .{};

    pub fn deinit(self: *Condition) void {
        self.native.deinit();
    }

    pub fn signal(self: *Condition) void {
        self.native.signal();
    }

    pub fn broadcast(self: *Condition) void {
        self.native.broadcast();
    }

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        _ = self.waitTimeout(mutex, null);
    }

    pub fn waitTimeout(self: *Condition, mutex: *Mutex, timeout_ms: ?u64) WaitResult {
        const gen = self.native.generation();
        mutex.unlock();
        defer mutex.lock();
        return if (self.native.waitUntilChange(gen, timeout_ms)) .notified else .timed_out;
    }
};
