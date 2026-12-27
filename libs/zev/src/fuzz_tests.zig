//! Single-threaded property-based fuzz tests for `zev.Loop`, `Timer`, and `Notifier`.

const std = @import("std");
const zev = @import("zev");

const max_timers = 8;
const max_notifiers = 4;

const CallbackAction = enum(u8) {
    none,
    self_rearm_same,
    self_rearm_later,
    self_close,
    cancel_next,
    notify_zero,
};

const TimerSlot = struct {
    raw: zev.Timer = .{},
    open: bool = false,
    reserved: bool = false,
    ready: bool = false,
    armed_deadline: ?u64 = null,
    cb_action: CallbackAction = .none,
    fire_count: usize = 0,
};

const NotifierSlot = struct {
    raw: zev.Notifier = .{},
    open: bool = false,
    pending: bool = false,
    ready: bool = false,
    again: bool = false,
    re_notify: bool = false,
    fire_count: usize = 0,
};

const Harness = struct {
    loop: *zev.Loop,
    now_ms: u64 = 1_000,
    timers: [max_timers]TimerSlot = @splat(.{}),
    notifiers: [max_notifiers]NotifierSlot = @splat(.{}),
    timer_fires: usize = 0,
    notifier_fires: usize = 0,

    fn create(allocator: std.mem.Allocator) !*Harness {
        const self = try allocator.create(Harness);
        errdefer allocator.destroy(self);
        const loop = try zev.Loop.create(allocator);
        errdefer loop.destroy();
        self.* = .{ .loop = loop };
        self.loop.setClock(self, readClock);
        return self;
    }

    fn destroy(self: *Harness, allocator: std.mem.Allocator) void {
        self.loop.setClock(null, null);
        self.loop.destroy();
        allocator.destroy(self);
    }

    fn readClock(ctx: ?*anyopaque) u64 {
        const self: *const Harness = @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }

    fn initTimer(self: *Harness, index: usize) !void {
        const slot = &self.timers[index];
        if (!slot.open) {
            slot.raw.open(self.loop, self, onTimer);
            slot.open = true;
            slot.reserved = false;
            slot.ready = false;
            slot.armed_deadline = null;
            slot.cb_action = .none;
            try std.testing.expectEqual(false, slot.raw.isActive());
        }
    }

    fn onTimer(ctx: ?*anyopaque, timer: *zev.Timer) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        const index = self.timerIndex(timer);
        const slot = &self.timers[index];
        std.debug.assert(slot.open);
        const expected = slot.armed_deadline orelse unreachable;
        std.debug.assert(self.now_ms >= expected);
        slot.ready = false;
        slot.armed_deadline = null;
        slot.fire_count += 1;
        self.timer_fires += 1;

        switch (slot.cb_action) {
            .none => {},
            .self_rearm_same => {
                slot.cb_action = .none;
                slot.raw.startAfter(0) catch return;
                slot.armed_deadline = self.now_ms;
            },
            .self_rearm_later => {
                slot.cb_action = .none;
                slot.raw.startAfter(7) catch return;
                slot.armed_deadline = self.now_ms + 7;
            },
            .self_close => {
                slot.raw.close();
                slot.open = false;
                slot.reserved = false;
                slot.cb_action = .none;
            },
            .cancel_next => {
                const next = &self.timers[(index + 1) % max_timers];
                const expected_cancel = next.open and (next.armed_deadline != null or next.ready);
                const actual_cancel = next.raw.cancel();
                std.debug.assert(actual_cancel == expected_cancel);
                next.ready = false;
                next.armed_deadline = null;
            },
            .notify_zero => {
                const n0 = &self.notifiers[0];
                const sent = n0.raw.notify();
                std.debug.assert(sent == n0.open);
                if (n0.open) {
                    if (n0.ready) n0.again = true else n0.pending = true;
                }
            },
        }
    }

    fn onNotifier(ctx: ?*anyopaque, notifier: *zev.Notifier) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        const index = self.notifierIndex(notifier);
        const slot = &self.notifiers[index];
        std.debug.assert(slot.open);
        std.debug.assert(slot.ready);
        slot.ready = false;
        if (slot.again) {
            slot.again = false;
            slot.pending = true;
        }
        slot.fire_count += 1;
        self.notifier_fires += 1;

        if (slot.re_notify) {
            slot.re_notify = false;
            std.debug.assert(slot.raw.notify());
            slot.pending = true;
        }
    }

    fn timerIndex(self: *const Harness, timer: *const zev.Timer) usize {
        for (&self.timers, 0..) |*slot, index| {
            if (&slot.raw == timer) return index;
        }
        unreachable;
    }

    fn notifierIndex(self: *const Harness, notifier: *const zev.Notifier) usize {
        for (&self.notifiers, 0..) |*slot, index| {
            if (&slot.raw == notifier) return index;
        }
        unreachable;
    }

    fn snapshotModel(self: *Harness) void {
        for (&self.notifiers) |*slot| {
            if (slot.open and slot.pending) {
                slot.pending = false;
                slot.ready = true;
            }
        }
        for (&self.timers) |*slot| {
            if (slot.open) {
                if (slot.armed_deadline) |dl| {
                    if (dl <= self.now_ms) slot.ready = true;
                }
            }
        }
    }

    fn expectedWake(self: *const Harness) zev.Loop.NextWake {
        for (&self.notifiers) |slot| {
            if (slot.open and (slot.pending or slot.ready)) return .ready;
        }
        var min_dl: ?u64 = null;
        for (&self.timers) |slot| {
            if (!slot.open) continue;
            if (slot.ready) return .ready;
            if (slot.armed_deadline) |dl| {
                min_dl = if (min_dl) |prev| @min(prev, dl) else dl;
            }
        }
        return if (min_dl) |at| .{ .at = at } else .idle;
    }

    fn checkInvariants(self: *Harness) !void {
        try std.testing.expectEqual(self.expectedWake(), self.loop.nextWake());
        for (&self.timers) |*slot| {
            const expected_active = slot.open and (slot.armed_deadline != null or slot.ready);
            try std.testing.expectEqual(expected_active, slot.raw.isActive());
        }
    }
};

fn fuzzZevLoopProperties(_: void, smith: *std.testing.Smith) !void {
    const h = try Harness.create(std.testing.allocator);
    defer h.destroy(std.testing.allocator);

    var ops_buf: [192]u8 = undefined;
    const ops_len = smith.slice(&ops_buf);
    var pos: usize = 0;

    while (pos < ops_len) {
        const tag = ops_buf[pos] % 10;
        pos += 1;
        const a: u8 = if (pos < ops_len) ops_buf[pos] else 0;
        const b: u8 = if (pos + 1 < ops_len) ops_buf[pos + 1] else 0;
        pos = @min(ops_len, pos + 2);

        switch (tag) {
            0 => {
                // Arm timer after bounded virtual delay.
                const idx = a % max_timers;
                try h.initTimer(idx);
                const delay: u64 = b % 30;
                try h.timers[idx].raw.startAfter(delay);
                h.timers[idx].ready = false;
                h.timers[idx].armed_deadline = h.now_ms + delay;
                h.timers[idx].cb_action = @fromBackingInt(@intCast(a % 6));
            },
            1 => {
                // Arm timer at absolute deadline (including overdue).
                const idx = a % max_timers;
                try h.initTimer(idx);
                const offset: i16 = @as(i16, @intCast(b % 30)) - 10;
                const dl: u64 = if (offset < 0) h.now_ms -| @as(u64, @intCast(-offset)) else h.now_ms + @as(u64, @intCast(offset));
                try h.timers[idx].raw.startAt(dl);
                h.timers[idx].ready = false;
                h.timers[idx].armed_deadline = dl;
            },
            2 => {
                // Reserve timer capacity before arming.
                const idx = a % max_timers;
                try h.initTimer(idx);
                try h.timers[idx].raw.reserve();
                h.timers[idx].reserved = true;
            },
            3 => {
                // Cancel timer and check one-shot active state.
                const idx = a % max_timers;
                const slot = &h.timers[idx];
                const expected = slot.open and (slot.armed_deadline != null or slot.ready);
                try std.testing.expectEqual(expected, slot.raw.cancel());
                slot.ready = false;
                slot.armed_deadline = null;
            },
            4 => {
                // Close timer handle explicitly.
                const idx = a % max_timers;
                const slot = &h.timers[idx];
                slot.raw.close();
                slot.open = false;
                slot.reserved = false;
                slot.ready = false;
                slot.armed_deadline = null;
                slot.cb_action = .none;
            },
            5 => {
                // Notify coalescing notifier multiple times before dispatch.
                const nidx = a % max_notifiers;
                const slot = &h.notifiers[nidx];
                if (!slot.open) {
                    slot.raw.open(h.loop, h, Harness.onNotifier);
                    slot.open = true;
                    slot.pending = false;
                    slot.ready = false;
                    slot.again = false;
                }
                const bursts: usize = (b % 4) + 1;
                var sent: usize = 0;
                while (sent < bursts) : (sent += 1) {
                    try std.testing.expect(slot.raw.notify());
                    if (slot.ready) slot.again = true else slot.pending = true;
                }
                slot.re_notify = (a & 0x20) != 0;
            },
            6 => {
                // Close notifier handle explicitly.
                const nidx = a % max_notifiers;
                const slot = &h.notifiers[nidx];
                slot.raw.close();
                slot.open = false;
                slot.pending = false;
                slot.ready = false;
                slot.again = false;
                slot.re_notify = false;
                try std.testing.expect(!slot.raw.notify());
            },
            7 => {
                // Advance monotonic virtual clock without negative jump.
                h.now_ms += (a % 25);
            },
            8 => {
                // Dispatch all currently due events without callback budget.
                const fires_before = h.notifier_fires;
                var pending_count: usize = 0;
                for (&h.notifiers) |n| {
                    if (n.open and (n.pending or n.ready)) pending_count += 1;
                }
                h.snapshotModel();
                h.loop.dispatch(.{});
                try std.testing.expectEqual(fires_before + pending_count, h.notifier_fires);
            },
            9 => {
                // Dispatch with finite budget leaving excess items in `.ready`.
                const budget: usize = a % 4;
                h.snapshotModel();
                h.loop.dispatch(.{ .max_callbacks = budget });
            },
            else => unreachable,
        }
        try h.checkInvariants();
    }

    // Drain any queued work at a future virtual timestamp so cleanup also covers idle timers.
    h.now_ms += 64;
    var guard: usize = 0;
    while (guard < 8 and h.loop.nextWake() != .idle) : (guard += 1) {
        h.snapshotModel();
        h.loop.dispatch(.{});
    }
    for (&h.timers) |*slot| {
        if (slot.open) {
            slot.raw.close();
            slot.open = false;
            slot.reserved = false;
            slot.ready = false;
            slot.armed_deadline = null;
        }
    }
    for (&h.notifiers) |*slot| {
        if (slot.open) {
            slot.raw.close();
            slot.open = false;
            slot.pending = false;
            slot.ready = false;
            slot.again = false;
        }
    }
    try h.checkInvariants();
}

fn seed(comptime body: []const u8) []const u8 {
    const Storage = struct {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, body.len))) ++ body[0..body.len].*;
    };
    return &Storage.bytes;
}

test "fuzz zev: Timer and Notifier preserve deadline, coalescing, and lifecycle invariants" {
    try std.testing.fuzz({}, fuzzZevLoopProperties, .{
        .corpus = &.{
            seed("\x00\x01\x05\x00\x02\x03\x07\x0a\x08\x00\x00"),
            seed("\x02\x00\x00\x00\x00\x00\x09\x01\x00\x03\x00\x00\x08\x00\x00"),
            seed("\x05\x20\x03\x09\x00\x00\x05\x00\x02\x08\x00\x00\x06\x00\x00"),
            seed("\x01\x01\x01\x00\x02\x00\x07\x0c\x08\x00\x00\x04\x01\x00"),
        },
    });
}
