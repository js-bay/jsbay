//! CDP bridge unit tests.

const std = @import("std");
const cdp = @import("cdp.zig");
const plist = @import("plist.zig");
const wake_loop = @import("wake_loop");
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

test "direct request allocation failures do not leave orphan pending entries or report success" {
    inline for (.{ cdp.TestRequestAllocationFailure.direct_script_id, .pending_insert, .serialized_request }) |failure| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var harness = try Harness.create(arena.allocator());
        defer harness.deinit();
        harness.bridge.openSession(1);
        cdp.test_request_allocation_failure = failure;
        defer cdp.test_request_allocation_failure = null;

        harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":2}}}");

        try std.testing.expectEqual(@as(usize, 0), harness.bridge.pending.count());
        const reply = (try harness.frontend.replyFor(arena.allocator(), 51)) orelse return error.MissingErrorReply;
        try std.testing.expect(reply.object.get("error") != null);
        const commands = try harness.relay.commands(arena.allocator());
        try std.testing.expectEqual(@as(usize, 0), commands.items.len);
    }
}

test "direct remove id allocation failure preserves the breakpoint and reports an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":2}}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-direct\",\"actualLocation\":{\"scriptId\":\"S\",\"lineNumber\":2}}}");

    cdp.test_request_allocation_failure = .direct_remove_id;
    defer cdp.test_request_allocation_failure = null;
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-direct\"}}");

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.pending.count());
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.direct_breakpoint_ids.items.len);
    const reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingErrorReply;
    try std.testing.expect(reply.object.get("error") != null);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);
}

test "a later same-id direct set cannot legitimize an older unknown pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-url\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-reused\"},\"callFrames\":[{\"location\":{\"scriptId\":\"S\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-reused\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":2}}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-reused\",\"actualLocation\":{\"scriptId\":\"S\",\"lineNumber\":2}}}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-url\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

const DirectSetSendFailureEvent = struct {
    bridge: *cdp.Bridge,

    fn deliver(context: *anyopaque) void {
        const self: *DirectSetSendFailureEvent = @ptrCast(@alignCast(context));
        self.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-failed-direct\"},\"callFrames\":[{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-failed-direct\"]}}");
    }
};

test "a failed direct set settles the event candidate it owned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-url\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.request_timeout_ms = 100;
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;

    var event = DirectSetSendFailureEvent{ .bridge = harness.bridge };
    harness.relay.fail_direct_set = true;
    harness.relay.direct_set_failure_hook_context = &event;
    harness.relay.direct_set_failure_hook = DirectSetSendFailureEvent.deliver;
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-url-replay\",\"locations\":[{\"scriptId\":\"S\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

const UrlSetSendFailureEvent = struct {
    bridge: *cdp.Bridge,

    fn deliver(context: *anyopaque) void {
        const self: *UrlSetSendFailureEvent = @ptrCast(@alignCast(context));
        self.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"late.js\",\"endLine\":4}}");
        self.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-url-send-failed\"},\"callFrames\":[{\"location\":{\"scriptId\":\"S\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-url-send-failed\"]}}");
    }
};

test "a failed initial URL set settles its script and pause state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    var context = UrlSetSendFailureEvent{ .bridge = harness.bridge };
    harness.relay.fail_url_set = true;
    harness.relay.url_set_failure_hook_context = &context;
    harness.relay.url_set_failure_hook = UrlSetSendFailureEvent.deliver;

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try std.testing.expect(harness.bridge.recovery != null);
    const reply = (try harness.frontend.replyFor(arena.allocator(), 51)) orelse return error.MissingErrorReply;
    try std.testing.expect(reply.object.get("error") != null);
}

test "a direct reply parse allocation failure cannot strand its deferred pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-url\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-direct-unparsed\"},\"callFrames\":[{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-direct-unparsed\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    cdp.test_request_allocation_failure = .direct_set_reply_parse;
    defer cdp.test_request_allocation_failure = null;
    const commands = try harness.relay.commands(arena.allocator());
    const direct_relay_id = relayIdForMethod(commands.items, arena.allocator(), "Debugger.setBreakpoint") orelse return error.MissingDirectSet;
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{\"breakpointId\":\"bp-direct-unparsed\",\"actualLocation\":{{\"scriptId\":\"S\",\"lineNumber\":3}}}}}}", .{direct_relay_id});
    harness.bridge.deliver(reply);

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 53)) == null);
}

test "parse OOM for an unrelated relay reply does not recover a pending direct breakpoint session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    const commands = try harness.relay.commands(arena.allocator());
    const direct_relay_id = relayIdForMethod(commands.items, arena.allocator(), "Debugger.setBreakpoint") orelse return error.MissingDirectSet;

    cdp.test_request_allocation_failure = .direct_set_reply_parse;
    defer cdp.test_request_allocation_failure = null;
    const unrelated = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{direct_relay_id + 100});
    harness.bridge.deliver(unrelated);

    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
}

test "parse OOM does not treat notifications or another session's pending id as a direct reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    const commands = try harness.relay.commands(arena.allocator());
    const direct_relay_id = relayIdForMethod(commands.items, arena.allocator(), "Debugger.setBreakpoint") orelse return error.MissingDirectSet;
    const notification = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"method\":\"Debugger.scriptParsed\",\"params\":{{}}}}", .{direct_relay_id});

    cdp.test_request_allocation_failure = .direct_set_reply_parse;
    harness.bridge.deliver(notification);
    try std.testing.expect(harness.bridge.recovery == null);

    harness.bridge.mutex.lock();
    harness.bridge.pending.getPtr(direct_relay_id).?.session = 2;
    harness.bridge.mutex.unlock();
    const stale_session_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{direct_relay_id});
    cdp.test_request_allocation_failure = .direct_set_reply_parse;
    defer cdp.test_request_allocation_failure = null;
    harness.bridge.deliver(stale_session_reply);

    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
}

test "a direct set reply serialization failure recovers a queued pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-url\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-direct\"},\"callFrames\":[{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-direct\"]}}");

    cdp.test_request_allocation_failure = .direct_set_reply;
    defer cdp.test_request_allocation_failure = null;
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-direct\",\"actualLocation\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 53)) == null);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "a failed merge registration cleans up the other half and replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);
    cdp.test_request_allocation_failure = .pending_insert;
    defer cdp.test_request_allocation_failure = null;

    harness.bridge.onMessage(1, "{\"id\":57,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\",\"ownProperties\":true}}");

    try std.testing.expectEqual(@as(usize, 0), harness.mergeCount());
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.pending.count());
    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    const reply = (try harness.frontend.replyFor(arena.allocator(), 57)) orelse return error.MissingErrorReply;
    try std.testing.expect(reply.object.get("error") != null);
}

test "missing monotonic time preserves normal idle relay waits without a removal deadline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = null;
    cdp.test_monotonic_failure = true;
    defer cdp.test_monotonic_failure = false;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.relay.hold_next_data.store(true, .release);
    defer harness.relay.next_data_released.store(true, .release);
    const PumpThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.pump() catch {};
        }
    };
    const pump_thread = try std.Thread.spawn(.{}, PumpThread.run, .{PumpThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.next_data_entered.load(.acquire) and waited < 2000) : (waited += 1) wake_loop.sleepMs(1);
    const wait_ms = harness.relay.next_data_timeout_ms.load(.acquire);
    harness.relay.close_after_next_data = true;
    harness.relay.next_data_released.store(true, .release);
    pump_thread.join();
    try std.testing.expectEqual(@as(u64, 500), wait_ms);
}

test "timeout recovery preserves ordering for a later pause and replies to every expired remove" {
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
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");

    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"second.js\",\"lineNumber\":2}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-second\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"second.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-second\"},\"callFrames\":[{\"callFrameId\":\"frame-2\",\"location\":{\"scriptId\":\"9\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-second\"]}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-first\"}}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-second\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    harness.bridge.url_breakpoints.items[1].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();

    const first_timeout = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingFirstTimeoutReply;
    const second_timeout = (try harness.frontend.replyFor(arena.allocator(), 54)) orelse return error.MissingSecondTimeoutReply;
    try std.testing.expect(first_timeout.object.get("error") != null);
    try std.testing.expect(second_timeout.object.get("error") != null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expect(harness.bridge.recovery != null);

    const commands = try harness.relay.commands(arena.allocator());
    var resume_index: ?usize = null;
    for (commands.items, 0..) |command, index| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        if (std.mem.eql(u8, parsed.value.object.get("method").?.string, "Debugger.resume")) resume_index = index;
    }
    try std.testing.expect(resume_index != null);
    try harness.replyTo(resume_index.?, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), (try harness.frontend.closedIds(arena.allocator())).len);
}

test "a new removal interrupts an idle relay wait and starts its own deadline promptly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 1;
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.relay.hold_next_data.store(true, .release);
    harness.relay.wake_clock_to = 1;
    defer harness.relay.next_data_released.store(true, .release);

    const PumpThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.pump() catch {};
        }
    };
    const pump_thread = try std.Thread.spawn(.{}, PumpThread.run, .{PumpThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.next_data_entered.load(.acquire) and waited < 2000) : (waited += 1) wake_loop.sleepMs(1);
    const idle_wait_ms = harness.relay.next_data_timeout_ms.load(.acquire);
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    if (harness.relay.wake_count.load(.acquire) == 0) {
        cdp.test_monotonic_now_ms = 1;
        harness.relay.close_after_next_data = true;
        harness.relay.next_data_released.store(true, .release);
    }
    pump_thread.join();

    try std.testing.expectEqual(@as(u64, 500), idle_wait_ms);
    try std.testing.expectEqual(@as(u64, 1), harness.relay.wake_count.load(.acquire));
    const timeout_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingTimeoutReply;
    try std.testing.expect(timeout_reply.object.get("error") != null);
}
