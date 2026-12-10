//! Owner-bound recovery, delivery, and OOM pause translation regression tests.

const std = @import("std");
const cdp = @import("cdp.zig");
const wir = @import("wir.zig");
const zev = @import("zev");
const transport = @import("inspector_transport");

const Allocator = std.mem.Allocator;

test "aggregate breakpoint timeout uses monotonic elapsed time and fails closed on clock loss or wrap" {
    try std.testing.expect(!cdp.removeRequestExpired(100, 199, 100));
    try std.testing.expect(cdp.removeRequestExpired(100, 200, 100));
    try std.testing.expect(cdp.removeRequestExpired(100, 99, 100));
    try std.testing.expect(cdp.removeRequestExpired(100, null, 100));
    try std.testing.expect(cdp.removeRequestExpired(null, 200, 100));
    try std.testing.expect(!cdp.removeRequestExpired(100, std.math.maxInt(i64), @as(u64, std.math.maxInt(i64))));
}

pub const DeferredOwnerTestFrontend = struct {
    sent_count: usize = 0,
    closed_count: usize = 0,
    sent_sessions: [8]transport.SessionId = undefined,

    fn sendText(ctx: *anyopaque, session: transport.SessionId, text: []const u8) bool {
        _ = text;
        const self: *DeferredOwnerTestFrontend = @ptrCast(@alignCast(ctx));
        if (self.sent_count < self.sent_sessions.len) self.sent_sessions[self.sent_count] = session;
        self.sent_count += 1;
        return true;
    }

    fn closeSession(ctx: *anyopaque, session: transport.SessionId) void {
        _ = session;
        const self: *DeferredOwnerTestFrontend = @ptrCast(@alignCast(ctx));
        self.closed_count += 1;
    }

    fn boundPort(ctx: *anyopaque) u16 {
        _ = ctx;
        return 0;
    }

    pub const vtable = cdp.Frontend.VTable{
        .sendText = sendText,
        .closeSession = closeSession,
        .boundPort = boundPort,
    };
};

pub const DeferredRecoveryTestRelay = struct {
    sent_data: usize = 0,

    fn connectFrontend(ctx: *anyopaque, target: *const wir.Target) void {
        _ = ctx;
        _ = target;
    }

    fn sendDidClose(ctx: *anyopaque, target: *const wir.Target) bool {
        _ = ctx;
        _ = target;
        return true;
    }

    fn sendData(ctx: *anyopaque, target: *const wir.Target, json: []const u8) bool {
        _ = target;
        _ = json;
        const self: *DeferredRecoveryTestRelay = @ptrCast(@alignCast(ctx));
        self.sent_data += 1;
        return true;
    }

    fn isClosed(ctx: *anyopaque) bool {
        _ = ctx;
        return false;
    }

    fn nextData(ctx: *anyopaque, timeout_ms: u64, allocator: Allocator) anyerror!?[]u8 {
        _ = ctx;
        _ = timeout_ms;
        _ = allocator;
        return null;
    }

    pub const vtable = cdp.Relay.VTable{
        .connectFrontend = connectFrontend,
        .sendDidClose = sendDidClose,
        .sendData = sendData,
        .isClosed = isClosed,
        .nextData = nextData,
    };
};

const PauseTranslationGate = struct {
    entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn block(ctx: *anyopaque) void {
        const self: *PauseTranslationGate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) zev.sleepMilliseconds(1);
    }
};

const ResumedDeliveryGate = struct {
    entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn block(ctx: *anyopaque) void {
        const self: *ResumedDeliveryGate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) zev.sleepMilliseconds(1);
    }
};

pub const PendingReplyGate = struct {
    entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn block(ctx: *anyopaque) void {
        const self: *PendingReplyGate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) zev.sleepMilliseconds(1);
    }
};

test "a deferred event cannot be delivered to a replacement session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    const allocator = arena.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = undefined,
        .target = undefined,
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 2 });

    bridge.frontend_mutex.lock();
    const delivered = bridge.deliverDeferredEventLocked(1, "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}", &.{});
    bridge.frontend_mutex.unlock();

    try std.testing.expect(!delivered);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.sent_count);
}

test "an immediate pause remains bound to its owner during a session switch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    bridge.openSession(1);
    var gate = PauseTranslationGate{};
    cdp.test_pause_translation_hook_context = &gate;
    cdp.test_pause_translation_hook = PauseTranslationGate.block;
    defer {
        cdp.test_pause_translation_hook = null;
        cdp.test_pause_translation_hook_context = null;
        gate.released.store(true, .release);
    }

    const delivery = struct {
        fn run(bridge_ptr: *cdp.Bridge) void {
            bridge_ptr.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}");
        }
    };
    const Lifecycle = struct {
        bridge_ptr: *cdp.Bridge,
        done: *std.atomic.Value(bool),

        fn run(state: @This()) void {
            state.bridge_ptr.closeSession(1);
            state.bridge_ptr.openSession(2);
            state.done.store(true, .release);
        }
    };

    const delivery_thread = try std.Thread.spawn(.{}, delivery.run, .{&bridge});
    var waited: usize = 0;
    while (!gate.entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(gate.entered.load(.acquire));
    var lifecycle_done = std.atomic.Value(bool).init(false);
    const lifecycle_thread = try std.Thread.spawn(.{}, Lifecycle.run, .{Lifecycle{ .bridge_ptr = &bridge, .done = &lifecycle_done }});
    waited = 0;
    while (!lifecycle_done.load(.acquire) and waited < 100) : (waited += 1) zev.sleepMilliseconds(1);
    gate.released.store(true, .release);
    delivery_thread.join();
    lifecycle_thread.join();
    try std.testing.expectEqual(@as(usize, 1), frontend_record.sent_count);
    try std.testing.expectEqual(@as(transport.SessionId, 1), frontend_record.sent_sessions[0]);
}

test "a resumed event keeps pause cleanup reply and broadcast bound to its owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    bridge.openSession(1);
    try bridge.pending.put(allocator, 41, .{ .session = 1, .client_id = 77, .kind = .resume_like });
    try bridge.deferred_breakpoint_events.append(allocator, .{
        .owner = 1,
        .sequence = 1,
        .is_pause = true,
        .breakpoint_ids = try allocator.dupe(u8, ""),
        .breakpoint_mappings = try allocator.dupe(u8, ""),
        .script_id = try allocator.dupe(u8, ""),
        .script_url = try allocator.dupe(u8, ""),
        .json = try allocator.dupe(u8, "{\"method\":\"Debugger.paused\",\"params\":{}}"),
    });
    bridge.deferred_breakpoint_event_count = 1;

    var gate = ResumedDeliveryGate{};
    cdp.test_resumed_delivery_hook_context = &gate;
    cdp.test_resumed_delivery_hook = ResumedDeliveryGate.block;
    defer {
        cdp.test_resumed_delivery_hook = null;
        cdp.test_resumed_delivery_hook_context = null;
        gate.released.store(true, .release);
    }

    const delivery = struct {
        fn run(bridge_ptr: *cdp.Bridge) void {
            bridge_ptr.deliver("{\"method\":\"Debugger.resumed\"}");
        }
    };
    const Lifecycle = struct {
        bridge_ptr: *cdp.Bridge,
        done: *std.atomic.Value(bool),

        fn run(state: @This()) void {
            state.bridge_ptr.closeSession(1);
            state.bridge_ptr.openSession(2);
            state.done.store(true, .release);
        }
    };

    const delivery_thread = try std.Thread.spawn(.{}, delivery.run, .{&bridge});
    var waited: usize = 0;
    while (!gate.entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(gate.entered.load(.acquire));
    var lifecycle_done = std.atomic.Value(bool).init(false);
    const lifecycle_thread = try std.Thread.spawn(.{}, Lifecycle.run, .{Lifecycle{ .bridge_ptr = &bridge, .done = &lifecycle_done }});
    waited = 0;
    while (!lifecycle_done.load(.acquire) and waited < 100) : (waited += 1) zev.sleepMilliseconds(1);
    const lifecycle_waited_for_owner = !lifecycle_done.load(.acquire);
    gate.released.store(true, .release);
    delivery_thread.join();
    lifecycle_thread.join();

    try std.testing.expect(lifecycle_waited_for_owner);
    try std.testing.expectEqual(@as(usize, 2), frontend_record.sent_count);
    try std.testing.expectEqual(@as(transport.SessionId, 1), frontend_record.sent_sessions[0]);
    try std.testing.expectEqual(@as(transport.SessionId, 1), frontend_record.sent_sessions[1]);
    try std.testing.expectEqual(@as(usize, 0), bridge.deferred_breakpoint_events.items.len);
    try std.testing.expect(bridge.pending.count() == 0);
    try std.testing.expectEqual(@as(transport.SessionId, 2), bridge.sessions.items[0].id);
}
