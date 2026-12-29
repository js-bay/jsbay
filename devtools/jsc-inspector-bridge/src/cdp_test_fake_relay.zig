//! Scripted relay test double and fail-once allocator for CDP bridge unit tests.

const std = @import("std");
const cdp = @import("cdp.zig");
const wir = @import("wir.zig");
const plist = @import("plist.zig");
const wake_loop = @import("wake_loop");
const transport = @import("inspector_transport");

const Allocator = std.mem.Allocator;

pub const FailOnceAllocator = struct {
    backing: Allocator,
    allocations: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    failed: bool = false,

    pub fn allocator(self: *FailOnceAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        if (!self.failed and self.allocations == self.fail_at) {
            self.failed = true;
            return null;
        }
        const memory = self.backing.rawAlloc(len, alignment, return_address) orelse return null;
        self.allocations += 1;
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, return_address);
    }
};

pub const Recorded = struct {
    const Kind = enum { data, connect, did_close };

    kind: Kind,
    json: []u8,
};

/// Stands in for the relay connection. Records what the bridge sends and can hold `sendDidClose` open so a close can be interleaved with another session opening.
pub const FakeRelay = struct {
    allocator: Allocator,
    mutex: wake_loop.Mutex = .{},
    recorded: std.ArrayListUnmanaged(Recorded) = .empty,
    attached: bool = false,
    closed: bool = false,
    fail_did_close: bool = false,
    hold_close: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    close_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    close_released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    hold_disable: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    disable_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    disable_released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    disconnect: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    send_failed: bool = false,
    fail_all_sends: bool = false,
    fail_disable: bool = false,
    fail_direct_set: bool = false,
    fail_url_set: bool = false,
    direct_set_failure_hook: ?*const fn (*anyopaque) void = null,
    direct_set_failure_hook_context: ?*anyopaque = null,
    url_set_failure_hook: ?*const fn (*anyopaque) void = null,
    url_set_failure_hook_context: ?*anyopaque = null,
    fail_replay_remove: bool = false,
    remove_write_count: usize = 0,
    hold_remove_write: usize = 0,
    remove_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    remove_released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_data_json: ?[]const u8 = null,
    hold_next_data: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_data_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_data_released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_data_timeout_ms: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    wake_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    wake_clock_to: ?i64 = null,
    defer_wake_release: bool = false,
    close_after_next_data: bool = false,

    fn record(self: *FakeRelay, kind: Recorded.Kind, json: []const u8) void {
        const copy = self.allocator.dupe(u8, json) catch return;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.recorded.append(self.allocator, .{ .kind = kind, .json = copy }) catch self.allocator.free(copy);
    }

    fn connectFrontend(ctx: *anyopaque, target: *const wir.Target) void {
        _ = target;
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        self.attached = true;
        self.mutex.unlock();
        self.record(.connect, "");
    }

    fn sendDidClose(ctx: *anyopaque, target: *const wir.Target) bool {
        _ = target;
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        if (self.fail_did_close) return false;
        if (self.hold_close.load(.acquire)) {
            self.close_entered.store(true, .release);
            while (!self.close_released.load(.acquire)) wake_loop.sleepMs(1);
        }
        self.mutex.lock();
        self.attached = false;
        self.mutex.unlock();
        self.record(.did_close, "");
        return true;
    }

    fn sendData(ctx: *anyopaque, target: *const wir.Target, json: []const u8) bool {
        _ = target;
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        if (self.fail_direct_set and std.mem.indexOf(u8, json, "\"method\":\"Debugger.setBreakpoint\"") != null) {
            if (self.direct_set_failure_hook) |hook| hook(self.direct_set_failure_hook_context.?);
            return false;
        }
        if (self.fail_url_set and std.mem.indexOf(u8, json, "\"method\":\"Debugger.setBreakpointByUrl\"") != null) {
            if (self.url_set_failure_hook) |hook| hook(self.url_set_failure_hook_context.?);
            return false;
        }
        if (self.fail_all_sends) return false;
        if (self.send_failed and std.mem.indexOf(u8, json, "\"method\":\"Debugger.resume\"") != null) return false;
        if (std.mem.indexOf(u8, json, "\"method\":\"Debugger.disable\"") != null) {
            if (self.hold_disable.load(.acquire)) {
                self.disable_entered.store(true, .release);
                while (!self.disable_released.load(.acquire)) wake_loop.sleepMs(1);
            }
            if (self.fail_disable) return false;
        }
        if (std.mem.indexOf(u8, json, "\"method\":\"Debugger.removeBreakpoint\"") != null) {
            self.mutex.lock();
            self.remove_write_count += 1;
            const should_hold = self.hold_remove_write == self.remove_write_count;
            self.mutex.unlock();
            if (should_hold) {
                self.remove_entered.store(true, .release);
                while (!self.remove_released.load(.acquire)) wake_loop.sleepMs(1);
            }
        }
        if (self.fail_replay_remove and std.mem.indexOf(u8, json, "\"method\":\"Debugger.removeBreakpoint\"") != null and std.mem.indexOf(u8, json, "bp-replay") != null) return false;
        self.record(.data, json);
        return true;
    }

    fn isClosed(ctx: *anyopaque) bool {
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        return self.closed;
    }

    fn nextData(ctx: *anyopaque, timeout_ms: u64, allocator: Allocator) anyerror!?[]u8 {
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        self.next_data_timeout_ms.store(timeout_ms, .release);
        if (self.hold_next_data.load(.acquire)) {
            self.next_data_entered.store(true, .release);
            while (!self.next_data_released.load(.acquire)) wake_loop.sleepMs(1);
        }
        if (self.disconnect.swap(false, .acquire)) return error.TargetDisconnected;
        if (self.next_data_json) |json| {
            self.closed = true;
            return try allocator.dupe(u8, json);
        }
        if (self.close_after_next_data) self.closed = true;
        return null;
    }

    fn wakeNext(ctx: *anyopaque) void {
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        _ = self.wake_count.fetchAdd(1, .release);
        if (self.wake_clock_to) |now_ms| cdp.test_monotonic_now_ms = now_ms;
        self.close_after_next_data = true;
        if (!self.defer_wake_release) self.next_data_released.store(true, .release);
    }

    pub fn relay(self: *FakeRelay) cdp.Relay {
        return .{ .ctx = self, .vtable = &.{
            .connectFrontend = connectFrontend,
            .sendDidClose = sendDidClose,
            .sendData = sendData,
            .isClosed = isClosed,
            .nextData = nextData,
            .wakeNext = wakeNext,
        } };
    }

    pub fn attachedNow(self: *FakeRelay) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.attached;
    }

    /// Commands the bridge forwarded, in order.
    pub fn commands(self: *FakeRelay, allocator: Allocator) !std.ArrayListUnmanaged([]const u8) {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.recorded.items) |entry| {
            if (entry.kind != .data) continue;
            try out.append(allocator, try allocator.dupe(u8, entry.json));
        }
        return out;
    }

    pub fn countOf(self: *FakeRelay, kind: Recorded.Kind) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var total: usize = 0;
        for (self.recorded.items) |entry| {
            if (entry.kind == kind) total += 1;
        }
        return total;
    }

    pub fn deinit(self: *FakeRelay) void {
        for (self.recorded.items) |entry| self.allocator.free(entry.json);
        self.recorded.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn lastCommand(self: *FakeRelay) ?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var index = self.recorded.items.len;
        while (index > 0) {
            index -= 1;
            if (self.recorded.items[index].kind == .data) return self.recorded.items[index].json;
        }
        return null;
    }
};
