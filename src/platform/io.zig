//! Library-wide `std.Io` capability adapter.
//!
//! This library is a synchronous C-ABI wrapper with call sites that cannot accept an `Io` parameter, so it holds one process-wide capability value:
//!
//! - By default it is `std.Io.Threaded.global_single_threaded.io()`. This library uses its filesystem and networking operations without creating asynchronous tasks. Event-loop waiting and clocks use `wake_loop`.
//! - `set()` lets an embedder override it (e.g. hand in a `Threaded` instance it owns and controls the lifetime of).
//!
//! We deliberately never call `std.Io.Threaded.init` ourselves: it installs process-wide SIGIO/SIGPIPE handlers, which is a surprising side effect for a library to impose on its host process.

const std = @import("std");
const builtin = @import("builtin");
const wake_loop = @import("wake_loop");

const is_windows = builtin.os.tag == .windows;
const is_linux = builtin.os.tag == .linux;
const FileTime = extern struct { low: u32, high: u32 };
extern "kernel32" fn GetSystemTimeAsFileTime(result: *FileTime) callconv(.winapi) void;
extern "c" fn clock_gettime(clock: c_int, now: *std.c.timespec) c_int;

var override: ?std.Io = null;

/// Returns the `Io` capability this library uses for filesystem and networking operations.
pub fn get() std.Io {
    return override orelse std.Io.Threaded.global_single_threaded.io();
}

/// Overrides the default `Io` capability for filesystem and networking operations.
pub fn set(io: std.Io) void {
    override = io;
}

fn realtimeMilliseconds() u64 {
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

/// Milliseconds since the Unix epoch.
pub fn milliTimestamp() i64 {
    return @intCast(@min(realtimeMilliseconds(), @as(u64, std.math.maxInt(i64))));
}

/// Monotonic milliseconds for deadlines and elapsed-time decisions. Unlike `milliTimestamp`, this value is unaffected by wall-clock/NTP changes.
pub fn monotonicMilliseconds() i64 {
    return @intCast(@min(wake_loop.monotonicMs(), @as(u64, std.math.maxInt(i64))));
}

/// Blocks the calling thread for `ms` milliseconds.
pub fn sleepMs(ms: i64) void {
    if (ms > 0) wake_loop.sleepMs(@intCast(ms));
}
