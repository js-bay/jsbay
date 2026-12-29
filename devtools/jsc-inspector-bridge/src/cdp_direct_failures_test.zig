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
const countBreakpointNotifications = @import("cdp_deferred_ordering_test.zig").countBreakpointNotifications;

test "timed-out replay cleanup preserves a queued native line breakpoint event" {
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
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-native\",\"actualLocation\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-native\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-first\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expect(harness.bridge.recovery == null);
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var preserved_native_resolution = false;
    for (harness.frontend.sent.items) |message| {
        try std.testing.expect(std.mem.indexOf(u8, message.json, "bp-unmapped-first") == null);
        if (std.mem.indexOf(u8, message.json, "bp-native") != null and std.mem.indexOf(u8, message.json, "breakpointResolved") != null) preserved_native_resolution = true;
    }
    try std.testing.expect(preserved_native_resolution);
}

test "a timeout removes only its replay candidate on a shared script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"shared.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":3}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-b-replay\",\"location\":{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-b-replay\",\"locations\":[{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var delivered_b = false;
    for (harness.frontend.sent.items) |message| {
        try std.testing.expect(std.mem.indexOf(u8, message.json, "bp-b-replay") == null);
        if (std.mem.indexOf(u8, message.json, "Debugger.breakpointResolved") != null and std.mem.indexOf(u8, message.json, "bp-b") != null) delivered_b = true;
    }
    try std.testing.expect(delivered_b);
}

test "a direct set sent after a deferred event cannot hold that earlier event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-prior-event\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2}}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-url-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    var found_prior_event = false;
    for (harness.frontend.sent.items) |message| {
        if (std.mem.indexOf(u8, message.json, "Debugger.breakpointResolved") != null and std.mem.indexOf(u8, message.json, "bp-prior-event") != null) found_prior_event = true;
    }
    try std.testing.expect(found_prior_event);
    var direct_request_pending = false;
    var pending_iterator = harness.bridge.pending.iterator();
    while (pending_iterator.next()) |entry| if (entry.value_ptr.kind == .direct_set_breakpoint) {
        direct_request_pending = true;
    };
    try std.testing.expect(direct_request_pending);
}

test "disable prevents a late pre-disable direct set reply from restoring its id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2}}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(1, "{\"result\":{}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-old\",\"actualLocation\":{\"scriptId\":\"8\",\"lineNumber\":2}}}");

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.direct_breakpoint_ids.items.len);
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 51)) != null);
}

test "direct breakpoint tracking capacity failure does not report set success" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    for (0..1024) |index| {
        const id = try std.fmt.allocPrint(harness.bridge.allocator, "tracked-{d}", .{index});
        try harness.bridge.direct_breakpoint_ids.append(harness.bridge.allocator, .{
            .session = 1,
            .session_generation = harness.bridge.sessions.items[0].generation,
            .revision = index + 1,
            .source_relay_id = index + 1,
            .id = id,
        });
    }
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2}}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-overflow\",\"actualLocation\":{\"scriptId\":\"8\",\"lineNumber\":2}}}");

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expect((try harness.frontend.replyFor(arena.allocator(), 51)) == null);
}

const InitialReplayDisableContext = struct {
    bridge: *cdp.Bridge,

    fn run(context: *anyopaque) void {
        const self: *InitialReplayDisableContext = @ptrCast(@alignCast(context));
        self.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
        self.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-after-disable-send\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":3,\"columnNumber\":0}}}");
    }
};

test "disable during initial-to-replay transition settles the initial candidate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-before-initial-reply\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    var context = InitialReplayDisableContext{ .bridge = harness.bridge };
    cdp.test_initial_replay_transition_hook_context = &context;
    cdp.test_initial_replay_transition_hook = InitialReplayDisableContext.run;
    defer {
        cdp.test_initial_replay_transition_hook = null;
        cdp.test_initial_replay_transition_hook_context = null;
    }
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{}}");

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.pending.count());
}

test "initial URL request candidate moves into replay until its alias is confirmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-initial-alias\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-initial-alias\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    const event = harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json;
    try std.testing.expect(std.mem.indexOf(u8, event, "Debugger.breakpointResolved") != null);
    try std.testing.expect(std.mem.indexOf(u8, event, "bp-client") != null);
    try std.testing.expect(std.mem.indexOf(u8, event, "bp-initial-alias") == null);
}

test "a direct known pause on the shared script survives an unrelated replay timeout" {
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
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-native\",\"actualLocation\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-unmapped\",\"location\":{\"scriptId\":\"S\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-native\"},\"callFrames\":[{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-native\"]}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-url\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();

    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    try std.testing.expect(std.mem.indexOf(u8, paused, "bp-native") != null);
    try std.testing.expect(std.mem.indexOf(u8, paused, "bp-unmapped") == null);
}

test "a same-script second URL replay can confirm a queued pause after the first times out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":3}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-b-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-b-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();
    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-b-replay\",\"locations\":[{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}]}}");
    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    try std.testing.expect(std.mem.indexOf(u8, paused, "bp-b") != null);
    try std.testing.expect(std.mem.indexOf(u8, paused, "bp-b-replay") == null);
}

test "same URL key replay candidates settle independently per script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S1\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S2\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-s1-relay\",\"location\":{\"scriptId\":\"S1\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-s2-relay\",\"location\":{\"scriptId\":\"S2\",\"lineNumber\":2,\"columnNumber\":0}}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-s1-relay\",\"locations\":[{\"scriptId\":\"S1\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 1), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    var first_resolved = false;
    for (harness.frontend.sent.items) |message| {
        if (std.mem.indexOf(u8, message.json, "Debugger.breakpointResolved") != null and std.mem.indexOf(u8, message.json, "S1") != null and std.mem.indexOf(u8, message.json, "bp-client") != null) first_resolved = true;
    }
    try std.testing.expect(first_resolved);

    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-s2-relay\",\"locations\":[{\"scriptId\":\"S2\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 2), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    var second_resolved = false;
    for (harness.frontend.sent.items) |message| {
        if (std.mem.indexOf(u8, message.json, "Debugger.breakpointResolved") != null and std.mem.indexOf(u8, message.json, "S2") != null and std.mem.indexOf(u8, message.json, "bp-client") != null) second_resolved = true;
    }
    try std.testing.expect(second_resolved);
}

test "a confirmed direct id remains mapped in a queued pause after removal" {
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
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-direct\"},\"callFrames\":[{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-direct\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-direct\",\"actualLocation\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-direct\"}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.direct_breakpoint_ids.items.len);

    harness.bridge.onMessage(1, "{\"id\":55,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-url\"}}");
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    cdp.test_monotonic_now_ms = 100;
    harness.bridge.checkBreakpointRemoveTimeouts();

    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    try std.testing.expect(std.mem.indexOf(u8, paused, "bp-direct") != null);
}

test "a direct set send failure clears its pending request and reports an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.relay.fail_direct_set = true;

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":2}}}");

    try std.testing.expectEqual(@as(usize, 0), harness.bridge.pending.count());
    const reply = (try harness.frontend.replyFor(arena.allocator(), 51)) orelse return error.MissingErrorReply;
    try std.testing.expect(reply.object.get("error") != null);
}

test "a late same-id set reply cannot replace a newer post-disable direct breakpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":1}}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":2}}}");

    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-reused\",\"actualLocation\":{\"scriptId\":\"S\",\"lineNumber\":2}}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-reused\",\"actualLocation\":{\"scriptId\":\"S\",\"lineNumber\":1}}}");
    try harness.replyTo(1, "{\"result\":{}}");

    const commands = try harness.relay.commands(arena.allocator());
    const newer_command = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[2], .{});
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.direct_breakpoint_ids.items.len);
    try std.testing.expectEqual(@as(u64, @intCast(newer_command.value.object.get("id").?.integer)), harness.bridge.direct_breakpoint_ids.items[0].source_relay_id);
    try std.testing.expectEqualStrings("bp-reused", harness.bridge.direct_breakpoint_ids.items[0].id);
}
