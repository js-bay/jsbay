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
const is_freestanding = builtin.os.tag == .freestanding;
extern "c" fn jsbay_platform_realtime_ms() i64;
extern "c" fn jsbay_platform_current_thread_id() u64;
const windows_to_unix_epoch_ms: i128 = 11_644_473_600_000;
const FileTime = extern struct { low: u32, high: u32 };
extern "kernel32" fn GetSystemTimeAsFileTime(result: *FileTime) callconv(.winapi) void;
extern "c" fn clock_gettime(clock: c_int, now: *std.c.timespec) c_int;

var override: ?std.Io = null;

/// Returns the `Io` capability this library uses for filesystem and networking operations.
pub fn get() std.Io {
    if (comptime is_freestanding) {
        return override orelse @panic("std.Io is unavailable on freestanding targets");
    }
    return override orelse std.Io.Threaded.global_single_threaded.io();
}

/// Returns a stable identifier for the calling thread or RTOS task.
pub fn currentThreadId() u64 {
    if (comptime is_freestanding) return jsbay_platform_current_thread_id();
    return @intCast(std.Thread.getCurrentId());
}

/// Overrides the default `Io` capability for filesystem and networking operations.
pub fn set(io: std.Io) void {
    override = io;
}

/// Converts a Windows FILETIME (100-nanosecond intervals since 1601-01-01 UTC) to milliseconds since the Unix epoch, clamped to `[0, maxInt(i64)]`.
pub fn filetimeToUnixMs(raw_100ns: u64) i64 {
    const ms: i128 = @as(i128, raw_100ns / 10_000) - windows_to_unix_epoch_ms;
    return @intCast(std.math.clamp(ms, 0, std.math.maxInt(i64)));
}

/// Converts a POSIX `(sec, nsec)` realtime timestamp to milliseconds since the Unix epoch, clamped to `[0, maxInt(i64)]`.
pub fn timespecToUnixMs(sec: i128, nsec: i128) i64 {
    const ms: i128 = (sec *| 1_000) +| @divFloor(nsec, 1_000_000);
    return @intCast(std.math.clamp(ms, 0, std.math.maxInt(i64)));
}

/// Milliseconds since the Unix epoch.
pub fn milliTimestamp() i64 {
    if (comptime is_freestanding) return jsbay_platform_realtime_ms();
    if (comptime is_windows) {
        var filetime: FileTime = undefined;
        GetSystemTimeAsFileTime(&filetime);
        return filetimeToUnixMs((@as(u64, filetime.high) << 32) | filetime.low);
    }
    if (comptime builtin.link_libc) {
        var now: std.c.timespec = undefined;
        if (clock_gettime(@backingInt(std.c.CLOCK.REALTIME), &now) != 0) @panic("realtime clock unavailable");
        return timespecToUnixMs(now.sec, now.nsec);
    }
    if (comptime is_linux) {
        var now: std.os.linux.timespec = undefined;
        if (std.os.linux.clock_gettime(.REALTIME, &now) != 0) @panic("realtime clock unavailable");
        return timespecToUnixMs(now.sec, now.nsec);
    }
    var now: std.c.timespec = undefined;
    if (clock_gettime(@backingInt(std.c.CLOCK.REALTIME), &now) != 0) @panic("realtime clock unavailable");
    return timespecToUnixMs(now.sec, now.nsec);
}

/// Monotonic milliseconds for deadlines and elapsed-time decisions. Unlike `milliTimestamp`, this value is unaffected by wall-clock/NTP changes.
pub fn monotonicMilliseconds() i64 {
    if (comptime is_freestanding) return @intCast(@min(wake_loop.monotonicMs(), @as(u64, std.math.maxInt(i64))));
    if (comptime !is_windows and builtin.link_libc) {
        var now: std.c.timespec = undefined;
        if (clock_gettime(@backingInt(std.c.CLOCK.MONOTONIC), &now) == 0) {
            const sec: u64 = if (now.sec > 0) @intCast(now.sec) else 0;
            const nsec: u64 = if (now.nsec > 0) @intCast(now.nsec) else 0;
            const ms = sec *| 1_000 +| (nsec / 1_000_000);
            return @intCast(@min(ms, @as(u64, std.math.maxInt(i64))));
        }
    }
    return @intCast(@min(wake_loop.monotonicMs(), @as(u64, std.math.maxInt(i64))));
}

/// Blocks the calling thread for `ms` milliseconds.
pub fn sleepMs(ms: i64) void {
    if (ms > 0) wake_loop.sleepMs(@intCast(ms));
}

pub fn yieldThread() void {
    if (comptime is_freestanding) {
        wake_loop.sleepMs(0);
        return;
    }
    std.Thread.yield() catch {};
}

test "filetimeToUnixMs handles pre-1970, epoch, and normal values" {
    const testing = std.testing;
    const epoch_100ns: u64 = 11_644_473_600_000 * 10_000;
    try testing.expectEqual(@as(i64, 0), filetimeToUnixMs(0));
    try testing.expectEqual(@as(i64, 0), filetimeToUnixMs(epoch_100ns - 1));
    try testing.expectEqual(@as(i64, 0), filetimeToUnixMs(epoch_100ns));
    try testing.expectEqual(@as(i64, 1_234), filetimeToUnixMs(epoch_100ns + 1_234 * 10_000));
    try testing.expectEqual(@as(i64, 1_833_029_933_770_955), filetimeToUnixMs(std.math.maxInt(u64)));
}

test "timespecToUnixMs handles negative values, extreme bounds, and nsec carry" {
    const testing = std.testing;
    try testing.expectEqual(@as(i64, 0), timespecToUnixMs(0, 0));
    try testing.expectEqual(@as(i64, 0), timespecToUnixMs(-1, 0));
    try testing.expectEqual(@as(i64, 0), timespecToUnixMs(0, -1));
    try testing.expectEqual(@as(i64, 500), timespecToUnixMs(-1, 1_500_000_000));
    try testing.expectEqual(@as(i64, 999), timespecToUnixMs(1, -500_000));
    try testing.expectEqual(@as(i64, 2_500), timespecToUnixMs(1, 1_500_000_000));
    try testing.expectEqual(std.math.maxInt(i64), timespecToUnixMs(std.math.maxInt(i64), 999_999_999));
    try testing.expectEqual(std.math.maxInt(i64), timespecToUnixMs(std.math.maxInt(i128), std.math.maxInt(i128)));
    try testing.expectEqual(@as(i64, 0), timespecToUnixMs(std.math.minInt(i64), std.math.minInt(i64)));
    try testing.expectEqual(@as(i64, 0), timespecToUnixMs(std.math.minInt(i128), std.math.minInt(i128)));
}

/// Process backing allocator for runtime-internal tables. Uses page_allocator on hosted OSes and libc malloc/free on freestanding targets.
pub fn backingAllocator() std.mem.Allocator {
    if (comptime builtin.os.tag == .freestanding) {
        return .{ .ptr = undefined, .vtable = &freestanding_vtable };
    }
    return std.heap.page_allocator;
}

const freestanding_vtable: std.mem.Allocator.VTable = .{
    .alloc = freestandingAlloc,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = freestandingFree,
};

fn freestandingAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const align_bytes = alignment.toByteUnits();
    const header = @max(align_bytes, @sizeOf(usize));
    const total = std.math.add(usize, len, header) catch return null;
    const raw = std.c.malloc(total) orelse return null;
    const base = @intFromPtr(raw);
    const aligned = std.mem.alignForward(usize, base + @sizeOf(usize), align_bytes);
    const slot: *usize = @ptrFromInt(aligned - @sizeOf(usize));
    slot.* = base;
    return @ptrFromInt(aligned);
}

fn freestandingFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    if (memory.len == 0) return;
    const aligned = @intFromPtr(memory.ptr);
    const slot: *const usize = @ptrFromInt(aligned - @sizeOf(usize));
    std.c.free(@ptrFromInt(slot.*));
}
