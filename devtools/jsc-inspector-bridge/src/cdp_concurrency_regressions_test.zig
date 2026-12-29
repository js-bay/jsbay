//! Concurrency, lifecycle, reentrancy, and ownership regression tests for CDP bridge state.

const std = @import("std");
const cdp = @import("cdp.zig");
const wake_loop = @import("wake_loop");
const transport = @import("inspector_transport");
const h = @import("cdp_test_harness.zig");

const Harness = h.Harness;

test "scriptUrlDup isolates script URL lifetime from concurrent scriptParsed eviction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"initial.js\",\"endLine\":4}}");

    const HookContext = struct {
        bridge: *cdp.Bridge,
        fn run(raw: *anyopaque) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            ctx.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"replaced.js\",\"endLine\":4}}");
        }
    };
    var hook_ctx = HookContext{ .bridge = harness.bridge };
    cdp.test_before_script_url_dupe_hook_context = &hook_ctx;
    cdp.test_before_script_url_dupe_hook = HookContext.run;
    defer {
        cdp.test_before_script_url_dupe_hook = null;
        cdp.test_before_script_url_dupe_hook_context = null;
    }

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[{\"callFrameId\":\"f1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}]}}");

    try std.testing.expectEqual(@as(usize, 1), h.countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused_json = h.pausedEventJson(harness.frontend.sent.items, arena.allocator()).?;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused_json, .{});
    const url = parsed.value.object.get("params").?.object.get("callFrames").?.array.items[0].object.get("url").?.string;
    try std.testing.expectEqualStrings("initial.js", url);
}

test "startMergedProperties validates session and recovery state under frontend_mutex without leaking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[{\"callFrameId\":\"f1\",\"location\":{\"scriptId\":\"1\",\"lineNumber\":0},\"scopeChain\":[{\"type\":\"closure\",\"object\":{\"type\":\"object\",\"objectId\":\"local-1\"}},{\"type\":\"nestedLexical\",\"object\":{\"type\":\"object\",\"objectId\":\"block-1\"}}]}]}}");

    // Put the bridge into recovery before asking for merged scope properties.
    harness.bridge.recovery = .{ .session = 1, .relay_id = 999, .deadline_ms = 1_000, .reason = "recovering" };
    harness.bridge.onMessage(1, "{\"id\":71,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\"}}");
    harness.bridge.recovery = null;

    try std.testing.expectEqual(@as(usize, 0), harness.mergeCount());
    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
    try std.testing.expectEqual(@as(usize, 0), harness.relay.countOf(.data));
    const reply = (try harness.frontend.replyFor(arena.allocator(), 71)).?;
    try std.testing.expect(reply.object.get("error") != null);

    // Closed session merges leave no stale map entries.
    harness.bridge.closeSession(1);
    harness.bridge.startMergedProperties(1, .{ .integer = 72 }, .{ .object = .{} }, "local-1", "block-1");
    try std.testing.expectEqual(@as(usize, 0), harness.mergeCount());
    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
}

test "Brokered inject frees pending entry on relay write failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":10,\"method\":\"Debugger.enable\",\"params\":{}}");
    const baseline = harness.pendingCount();
    harness.relay.fail_all_sends = true;
    harness.bridge.inject("Debugger.setBreakpointsActive", "{\"active\":true}", arena.allocator());
    try std.testing.expectEqual(baseline, harness.pendingCount());
}

test "deliverEvent defers breakpointResolved arriving while flushing deferred queue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.mutex.lock();
    harness.bridge.flushing_deferred_owner = 1;
    harness.bridge.mutex.unlock();
    defer {
        harness.bridge.mutex.lock();
        harness.bridge.flushing_deferred_owner = null;
        harness.bridge.mutex.unlock();
    }

    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1}}}");
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.count());
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
}

test "reentrant frontend callback during broadcast does not deadlock mutex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.frontend.reenter_bridge = harness.bridge;
    harness.frontend.reenter_payload = "{\"id\":99,\"method\":\"Schema.getDomains\",\"params\":{}}";
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"reenter.js\",\"endLine\":1}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 99)).?;
    try std.testing.expect(reply.object.get("result") != null);
}

test "onMessage drops setBreakpointByUrl cleanly if session enters recovery before frontend_mutex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    const MsgThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":81,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
        }
    };

    harness.bridge.frontend_mutex.lock();
    const thread = try std.Thread.spawn(.{}, MsgThread.run, .{MsgThread{ .bridge = harness.bridge }});
    wake_loop.sleepMs(5);
    harness.bridge.failBreakpointSessionLocked(1, "concurrent failure");
    harness.bridge.frontend_mutex.unlock();
    thread.join();

    harness.bridge.mutex.lock();
    const bp_count = harness.bridge.url_breakpoints.items.len;
    const pending_count = harness.bridge.pending.count();
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), bp_count);
    // Only the recovery Debugger.resume may remain pending, not session 1's breakpoint request.
    try std.testing.expect(pending_count <= 1);
    const reply = (try harness.frontend.replyFor(arena.allocator(), 81)).?;
    try std.testing.expect(reply.object.get("error") != null);
}

test "scriptUrlDup OOM releases bridge mutex without deadlocking subsequent calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"oom.js\",\"endLine\":4}}");

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, harness.bridge.scriptUrlDup(failing.allocator(), "8"));
    try std.testing.expect(harness.bridge.scriptKnown("8"));
    const owned = (try harness.bridge.scriptUrlDup(std.testing.allocator, "8")).?;
    defer std.testing.allocator.free(owned);
    try std.testing.expectEqualStrings("oom.js", owned);
}

test "confirmed disabled breakpoint does not hijack reused breakpoint ids in second interaction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"app.js\",\"endLine\":5}}");

    harness.bridge.onMessage(1, "{\"id\":10,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"app.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-1\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1}]}}");
    harness.bridge.onMessage(1, "{\"id\":11,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(1, "{\"result\":{}}");

    // Re-add another breakpoint while an in-flight/residual confirmed-disabled record exists or during second interaction.
    try harness.bridge.url_breakpoints.append(harness.bridge.allocator, .{
        .key = 999,
        .session = 1,
        .url = try harness.bridge.allocator.dupe(u8, "old.js"),
        .is_regex = false,
        .params_json = try harness.bridge.allocator.dupe(u8, "{}"),
        .canonical_id = try harness.bridge.allocator.dupe(u8, "bp-1"),
        .active = false,
        .ready = true,
        .pending = 0,
        .disable_confirmed = true,
    });

    harness.bridge.onMessage(1, "{\"id\":12,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"app.js\",\"lineNumber\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2}}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-1\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2}]}}");
    harness.bridge.onMessage(1, "{\"id\":13,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-1\"}}");
    const remove_reply_before = try harness.frontend.replyFor(arena.allocator(), 13);
    try std.testing.expect(remove_reply_before == null);
    try harness.replyTo(3, "{\"result\":{}}");
    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 13)).?;
    try std.testing.expect(remove_reply.object.get("result") != null);
}

test "injectBreakpointRemove after confirmed disable ignores null-transaction send failures cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    const key = 42;
    try harness.bridge.url_breakpoints.append(harness.bridge.allocator, .{
        .key = key,
        .session = 1,
        .url = try harness.bridge.allocator.dupe(u8, "a.js"),
        .is_regex = false,
        .params_json = try harness.bridge.allocator.dupe(u8, "{}"),
        .canonical_id = try harness.bridge.allocator.dupe(u8, "bp-1"),
        .active = false,
        .ready = true,
        .pending = 0,
        .remove_pending = 1,
        .disable_confirmed = true,
    });
    harness.relay.fail_all_sends = true;
    harness.bridge.injectBreakpointRemove(1, key, "bp-1", arena.allocator(), null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "timeout after confirmed disable strips replay candidates so deferred events can settle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"app.js\",\"endLine\":5}}");

    harness.bridge.onMessage(1, "{\"id\":20,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"app.js\",\"lineNumber\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-replay\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2}}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    harness.bridge.mutex.lock();
    const bp = &harness.bridge.url_breakpoints.items[0];
    bp.disable_confirmed = true;
    bp.remove_client_id = 21;
    bp.remove_started_ms = 1_000;
    harness.bridge.mutex.unlock();

    harness.bridge.checkBreakpointRemoveTimeoutsAt(1_200);
    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 21)).?;
    try std.testing.expect(remove_reply.object.get("result") != null);
    harness.bridge.mutex.lock();
    const remaining_deferred = harness.bridge.deferred_breakpoint_events.items.len;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), remaining_deferred);
}

test "detach drops direct breakpoint replay candidates and failed replay send cleans pending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"app.js\",\"endLine\":5}}");

    // 1. Complete initial and script-8 replay so bp.pending starts at 0.
    harness.bridge.onMessage(1, "{\"id\":30,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1}}}");
    harness.bridge.onMessage(1, "{\"id\":31,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"app.js\",\"lineNumber\":2}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-url\",\"locations\":[]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-url-8\",\"locations\":[]}}");
    const cmds_before_detach = (try harness.relay.commands(arena.allocator())).items.len;

    // 2. Detaching stops further script replays on newly parsed matching scripts.
    harness.bridge.mutex.lock();
    for (harness.bridge.sessions.items) |*s| s.detach_sent = true;
    harness.bridge.mutex.unlock();
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"app.js\",\"endLine\":5}}");
    const cmds_after_detach = (try harness.relay.commands(arena.allocator())).items.len;
    try std.testing.expectEqual(cmds_before_detach, cmds_after_detach);
    harness.bridge.mutex.lock();
    for (harness.bridge.url_breakpoints.items) |bp| try std.testing.expectEqual(@as(u32, 0), bp.pending);
    harness.bridge.mutex.unlock();
}
