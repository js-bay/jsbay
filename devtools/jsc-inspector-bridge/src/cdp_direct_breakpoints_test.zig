//! CDP bridge unit tests.

const std = @import("std");
const cdp = @import("cdp.zig");
const plist = @import("plist.zig");
const zev = @import("zev");
const transport = @import("inspector_transport");
const h = @import("cdp_test_harness.zig");

const Allocator = std.mem.Allocator;
const FailOnceAllocator = h.FailOnceAllocator;
const FakeRelay = h.FakeRelay;
const Outgoing = h.Outgoing;
const FakeFrontend = h.FakeFrontend;
const Harness = h.Harness;
const paused_with_scopes = h.paused_with_scopes;
const countPausedEvents = h.countPausedEvents;
const pausedEventJson = h.pausedEventJson;
const relayIdForMethod = h.relayIdForMethod;

test "a timed out aggregate remove and concurrent disable only answer the remove once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    harness.relay.hold_disable.store(true, .release);
    defer harness.relay.disable_released.store(true, .release);

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
        }
    };
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    harness.bridge.mutex.lock();
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    harness.bridge.mutex.unlock();
    harness.bridge.checkBreakpointRemoveTimeoutsAt(100);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    const timeout_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingTimeoutReply;
    try std.testing.expect(timeout_reply.object.get("error") != null);
    try std.testing.expectEqual(@as(u64, 0), harness.bridge.url_breakpoints.items[0].remove_cancel_generation);
    const disable_index = 2;
    try harness.replyTo(disable_index, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 3), (try harness.frontend.replyIds(arena.allocator())).len);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "a timed out replay with a queued pause starts target recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    harness.bridge.checkBreakpointRemoveTimeoutsAt(100);

    try std.testing.expect(harness.bridge.recovery != null);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{})).value.object.get("method").?.string);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    const timeout_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingTimeoutReply;
    try std.testing.expect(timeout_reply.object.get("error") != null);

    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), (try harness.frontend.closedIds(arena.allocator())).len);
}

test "a timeout between alias removals does not register the remaining aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"shared.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"two\",\"url\":\"shared.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"three\",\"url\":\"shared.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay-one\",\"locations\":[{\"scriptId\":\"one\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-two\",\"locations\":[{\"scriptId\":\"two\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-replay-three\",\"locations\":[{\"scriptId\":\"three\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.relay.hold_remove_write = 2;
    defer harness.relay.remove_released.store(true, .release);

    const RemoveThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
        }
    };
    const remove_thread = try std.Thread.spawn(.{}, RemoveThread.run, .{RemoveThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.remove_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.remove_entered.load(.acquire));

    harness.bridge.request_timeout_ms = 100;
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    harness.bridge.checkBreakpointRemoveTimeoutsAt(100);
    harness.relay.remove_released.store(true, .release);
    remove_thread.join();

    const commands = try harness.relay.commands(arena.allocator());
    var remove_commands: usize = 0;
    for (commands.items) |command| {
        if (std.mem.indexOf(u8, command, "\"method\":\"Debugger.removeBreakpoint\"") != null) remove_commands += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), remove_commands);
    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
    const timeout_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingTimeoutReply;
    try std.testing.expect(timeout_reply.object.get("error") != null);
}

test "a confirmed earlier disable settles a remove while a later disable write is pending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    harness.relay.hold_disable.store(true, .release);
    harness.relay.fail_disable = true;
    defer harness.relay.disable_released.store(true, .release);

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.disable\"}");
        }
    };
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));
    try harness.replyTo(1, "{\"result\":{}}");

    harness.bridge.request_timeout_ms = 100;
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    harness.bridge.checkBreakpointRemoveTimeoutsAt(100);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();

    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 53)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("result") != null);
    try std.testing.expect(remove_reply.object.get("error") == null);
    const replies = try harness.frontend.replyIds(arena.allocator());
    var remove_reply_count: usize = 0;
    for (replies) |id| if (id == .integer and id.integer == 53) {
        remove_reply_count += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), remove_reply_count);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "a timeout sweep does not expire a transaction started while its earlier reply is being sent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"first.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-first\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-first\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    harness.frontend.hold_send_id = 52;
    cdp.test_monotonic_now_ms = 100;

    const SweepThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.checkBreakpointRemoveTimeouts();
        }
    };
    const sweep_thread = try std.Thread.spawn(.{}, SweepThread.run, .{SweepThread{ .bridge = harness.bridge }});
    var sweep_joined = false;
    defer {
        harness.frontend.send_released.store(true, .release);
        if (!sweep_joined) sweep_thread.join();
    }
    var waited: usize = 0;
    while (!harness.frontend.send_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    cdp.test_monotonic_now_ms = 101;
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"second.js\",\"lineNumber\":2}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-second\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-second\"}}");
    try std.testing.expectEqual(@as(?i64, 101), harness.bridge.url_breakpoints.items[1].remove_started_ms);
    harness.frontend.send_released.store(true, .release);
    sweep_thread.join();
    sweep_joined = true;

    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 52)) != null);
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 54)) == null);
    cdp.test_monotonic_now_ms = 201;
    harness.bridge.checkBreakpointRemoveTimeouts();
    const second_timeout = (try harness.frontend.replyFor(arena.allocator(), 54)) orelse return error.MissingSecondTimeoutReply;
    try std.testing.expect(second_timeout.object.get("error") != null);
}

test "timeout sweep samples monotonic time after acquiring the breakpoint state lock" {
    const SampleGate = struct {
        entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn wait(ctx: *anyopaque, now_ms: i64) void {
            if (now_ms != 100) return;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered.store(true, .release);
            while (!self.released.load(.acquire)) zev.sleepMilliseconds(1);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    cdp.test_monotonic_failure = false;
    defer {
        cdp.test_monotonic_now_ms = null;
        cdp.test_monotonic_sample_hook = null;
        cdp.test_monotonic_sample_context = null;
    }
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"first.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-first\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"second.js\",\"lineNumber\":2}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-second\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-first\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;

    var gate = SampleGate{};
    cdp.test_monotonic_now_ms = 100;
    cdp.test_monotonic_sample_hook = SampleGate.wait;
    cdp.test_monotonic_sample_context = &gate;
    const SweepThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.checkBreakpointRemoveTimeouts();
        }
    };
    const sweep_thread = try std.Thread.spawn(.{}, SweepThread.run, .{SweepThread{ .bridge = harness.bridge }});
    var sweep_joined = false;
    defer {
        gate.released.store(true, .release);
        if (!sweep_joined) sweep_thread.join();
    }
    var waited: usize = 0;
    while (!gate.entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(gate.entered.load(.acquire));
    cdp.test_monotonic_now_ms = 101;

    const RemoveThread = struct {
        bridge: *cdp.Bridge,
        started: *std.atomic.Value(bool),
        finished: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.started.store(true, .release);
            self.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-second\"}}");
            self.finished.store(true, .release);
        }
    };
    var remove_started = std.atomic.Value(bool).init(false);
    var remove_finished = std.atomic.Value(bool).init(false);
    const remove_thread = try std.Thread.spawn(.{}, RemoveThread.run, .{RemoveThread{
        .bridge = harness.bridge,
        .started = &remove_started,
        .finished = &remove_finished,
    }});
    var remove_joined = false;
    defer {
        gate.released.store(true, .release);
        if (!remove_joined) remove_thread.join();
    }
    waited = 0;
    while (!remove_started.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(remove_started.load(.acquire));
    waited = 0;
    while (!remove_finished.load(.acquire) and waited < 50) : (waited += 1) zev.sleepMilliseconds(1);
    const completed_before_sweep_unlock = remove_finished.load(.acquire);
    gate.released.store(true, .release);
    sweep_thread.join();
    sweep_joined = true;
    remove_thread.join();
    remove_joined = true;

    try std.testing.expect(!completed_before_sweep_unlock);
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 52)) != null);
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 54)) == null);
    try std.testing.expectEqual(@as(?i64, 101), harness.bridge.url_breakpoints.items[1].remove_started_ms);
    cdp.test_monotonic_now_ms = 201;
    harness.bridge.checkBreakpointRemoveTimeouts();
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 54)) != null);
}

test "timing out a queue head rechecks later known breakpoint pauses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"first.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-first\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"first.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-unmapped-first\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"second.js\",\"lineNumber\":2}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-second\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-second\"},\"callFrames\":[{\"callFrameId\":\"frame-2\",\"location\":{\"scriptId\":\"9\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-second\"]}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-first\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 52)) != null);
    var delivered_later_pause = false;
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    for (harness.frontend.sent.items) |message| {
        try std.testing.expect(std.mem.indexOf(u8, message.json, "bp-unmapped-first") == null);
        if (std.mem.indexOf(u8, message.json, "Debugger.paused") != null) {
            delivered_later_pause = true;
            try std.testing.expect(std.mem.indexOf(u8, message.json, "bp-second") != null);
        }
    }
    try std.testing.expect(delivered_later_pause);
}

test "rechecking an unknown deferred pause recovers without exposing its relay id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"first.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-first\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"first.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-unmapped-first\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-unconfirmed-pause\"},\"callFrames\":[{\"callFrameId\":\"frame-2\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-unconfirmed-pause\"]}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-first\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    for (harness.frontend.sent.items) |message| try std.testing.expect(std.mem.indexOf(u8, message.json, "bp-unconfirmed-pause") == null);
}
