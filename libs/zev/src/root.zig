//! Compatibility adapter delegating `zev` APIs to `wake_loop`.

const std = @import("std");
const builtin = @import("builtin");
const wake_loop = @import("wake_loop");

pub const Loop = wake_loop.Loop;
pub const Notifier = wake_loop.Notifier;
pub const Timer = wake_loop.Timer;
pub const Waiter = wake_loop.Waiter;
pub const Generation = wake_loop.Generation;
pub const Mutex = wake_loop.Mutex;
pub const Condition = wake_loop.Condition;
pub const ios_stdlib_overlay = @import("ios_stdlib_overlay.zig");

pub fn monotonicMilliseconds() u64 {
    return wake_loop.monotonicMs();
}

pub fn sleepMilliseconds(milliseconds: u64) void {
    wake_loop.sleepMs(milliseconds);
}

const is_windows = builtin.os.tag == .windows;
const is_linux = builtin.os.tag == .linux;
const FileTime = extern struct { low: u32, high: u32 };
extern "kernel32" fn GetSystemTimeAsFileTime(result: *FileTime) callconv(.winapi) void;
extern "c" fn clock_gettime(clock: c_int, now: *std.c.timespec) c_int;

pub fn realtimeMilliseconds() u64 {
    if (comptime is_windows) {
        var filetime: FileTime = undefined;
        GetSystemTimeAsFileTime(&filetime);
        return (((@as(u64, filetime.high) << 32) | filetime.low) / 10_000) - 11_644_473_600_000;
    }
    if (comptime is_linux) {
        var now: std.os.linux.timespec = undefined;
        if (std.os.linux.clock_gettime(.REALTIME, &now) != 0) @panic("realtime clock unavailable");
        if (now.sec < 0 or now.nsec < 0) @panic("clock returned a negative timestamp");
        return @as(u64, @intCast(now.sec)) * 1_000 + @as(u64, @intCast(now.nsec)) / 1_000_000;
    }
    var now: std.c.timespec = undefined;
    if (clock_gettime(@backingInt(std.c.CLOCK.REALTIME), &now) != 0) @panic("realtime clock unavailable");
    if (now.sec < 0 or now.nsec < 0) @panic("clock returned a negative timestamp");
    return @as(u64, @intCast(now.sec)) * 1_000 + @as(u64, @intCast(now.nsec)) / 1_000_000;
}
