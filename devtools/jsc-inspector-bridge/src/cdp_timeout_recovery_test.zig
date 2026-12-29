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

test "a failed debugger disable preserves a deferred pause until its replay resolves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}} ");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"disable failed\"}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    try std.testing.expectEqualStrings("bp-client", parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string);
}

test "queued pauses keep their alias generation after remove and id reuse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"shared.js\",\"endLine\":4}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-b\"]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}]}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    try harness.replyTo(4, "{\"result\":{}}");
    try harness.replyTo(5, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.url_breakpoints.items.len);
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":3}}");
    try harness.replyTo(6, "{\"result\":{\"breakpointId\":\"bp-c\",\"locations\":[]}}");
    var c_replay_pending = false;
    harness.bridge.mutex.lock();
    for (harness.bridge.url_breakpoints.items) |breakpoint| {
        if (breakpoint.canonical_id) |id| {
            if (std.mem.eql(u8, id, "bp-c")) c_replay_pending = breakpoint.pending != 0;
        }
    }
    harness.bridge.mutex.unlock();
    try std.testing.expect(c_replay_pending);
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-a\"]}}");
    try harness.replyTo(7, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":3,\"columnNumber\":0}]}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 3), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    var pause_index: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        const hit = parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string;
        if (pause_index == 0) {
            try std.testing.expectEqualStrings("bp-b", hit);
        } else if (pause_index == 1) {
            try std.testing.expectEqualStrings("bp-a", hit);
        } else {
            try std.testing.expectEqualStrings("bp-c", hit);
        }
        pause_index += 1;
    }
    harness.bridge.onMessage(1, "{\"id\":55,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-c\"}}");
    try harness.replyTo(8, "{\"result\":{}}");
    try harness.replyTo(9, "{\"result\":{}}");
    const commands = try harness.relay.commands(arena.allocator());
    const new_alias_remove = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[8], .{});
    try std.testing.expectEqualStrings("bp-a", new_alias_remove.value.object.get("params").?.object.get("breakpointId").?.string);
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.url_breakpoints.items.len);
}

test "an old disable reply does not clear a later breakpoint pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-old\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"7\",\"url\":\"shared.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"relay-old\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.enable\"}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":2}}");
    try harness.replyTo(6, "{\"result\":{\"breakpointId\":\"bp-new\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"shared.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-new\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-new\"]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-old\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-old\"]}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);
    var found_disable_pending = false;
    var has_disable_generation = false;
    var disable_event_cutoff: u64 = 0;
    var pending_it = harness.bridge.pending.iterator();
    while (pending_it.next()) |entry| {
        if (entry.value_ptr.kind != .debugger_disable) continue;
        found_disable_pending = true;
        has_disable_generation = entry.value_ptr.disable_generation != null;
        disable_event_cutoff = entry.value_ptr.disable_event_cutoff;
    }
    try std.testing.expect(found_disable_pending);
    try std.testing.expect(has_disable_generation);
    try std.testing.expectEqual(@as(u64, 0), disable_event_cutoff);
    try std.testing.expectEqual(@as(u64, 1), harness.bridge.deferred_breakpoint_events.items[0].sequence);
    try std.testing.expectEqual(@as(u64, 2), harness.bridge.deferred_breakpoint_events.items[1].sequence);

    try harness.replyToMethod("Debugger.disable", null, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);
    try harness.replyToMethod("Debugger.setBreakpointByUrl", null, "{\"result\":{\"breakpointId\":\"relay-new-script7\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyToMethod("Debugger.setBreakpointByUrl", null, "{\"result\":{\"breakpointId\":\"relay-new\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(u32, 0), harness.bridge.url_breakpoints.items[0].pending);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 2), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    var pause_index: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        const hit = parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string;
        if (pause_index == 0) try std.testing.expectEqualStrings("bp-new", hit) else try std.testing.expectEqualStrings("bp-old", hit);
        pause_index += 1;
    }
}

test "a synchronous debugger disable write failure replies and preserves deferred pauses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.relay.fail_disable = true;
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");

    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("error") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.pendingCount());
    try std.testing.expect(!harness.bridge.url_breakpoints.items[0].disable_pending);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].active);
}

test "a later disable failure cannot undo an earlier confirmed disable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");

    try harness.replyTo(1, "{\"result\":{}}");
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"later disable failed\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "an earlier disable success clears state after a later disable error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");

    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"later disable failed\"}}");
    try harness.replyTo(1, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "a later disable error and request preserve confirmed cleanup with replay pending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"7\",\"url\":\"a.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(2, "{\"result\":{}}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(3, "{\"error\":{\"code\":-32000,\"message\":\"later disable failed\"}}");
    try harness.replyTo(4, "{\"error\":{\"code\":-32000,\"message\":\"new disable failed\"}}");

    harness.bridge.mutex.lock();
    const breakpoint = harness.bridge.url_breakpoints.items[0];
    const disable_confirmed = breakpoint.disable_confirmed;
    const cleanup_failed = breakpoint.cleanup_failed;
    harness.bridge.mutex.unlock();
    try std.testing.expect(disable_confirmed);
    try std.testing.expect(!cleanup_failed);
}

test "a later disable error drops a confirmed breakpoint after replay settles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"7\",\"url\":\"a.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(2, "{\"result\":{}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(1, "{\"result\":null}");
    try harness.replyTo(3, "{\"error\":{\"code\":-32000,\"message\":\"later disable failed\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "a claimed remove reply is not forwarded again after disable cancels it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    var primary = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{});
    const relay_id: u64 = @intCast(primary.value.object.get("id").?.integer);
    harness.bridge.mutex.lock();
    const taken = harness.bridge.pending.fetchRemove(relay_id) orelse return error.MissingPendingReply;
    harness.bridge.mutex.unlock();

    const replies_before_disable = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    try std.testing.expectEqual(replies_before_disable + 1, harness.frontend.count());
    try harness.replyTo(4, "{\"result\":{}}");
    const replies_after_disable = harness.frontend.count();

    harness.bridge.mutex.lock();
    try harness.bridge.pending.put(harness.bridge.allocator, relay_id, taken.value);
    harness.bridge.mutex.unlock();
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_after_disable, harness.frontend.count());
}

test "a second remove does not replace the pending request id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const before_second_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try std.testing.expectEqual(before_second_remove + 1, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(before_second_remove + 2, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var first_reply_count: usize = 0;
    var second_reply_count: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        if (parsed.value != .object or parsed.value.object.get("method") != null) continue;
        if (parsed.value.object.get("id")) |id| {
            if (id == .integer and id.integer == 52) first_reply_count += 1;
            if (id == .integer and id.integer == 53) second_reply_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), first_reply_count);
    try std.testing.expectEqual(@as(usize, 1), second_reply_count);
}

test "an aggregate breakpoint remove times out once and ignores late alias replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    const replies_before_timeout = harness.frontend.count();

    harness.bridge.mutex.lock();
    harness.bridge.request_timeout_ms = 100;
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    harness.bridge.mutex.unlock();
    harness.bridge.checkBreakpointRemoveTimeoutsAt(99);
    try std.testing.expectEqual(replies_before_timeout, harness.frontend.count());
    harness.bridge.checkBreakpointRemoveTimeoutsAt(100);

    const timeout_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingTimeoutReply;
    try std.testing.expect(timeout_reply.object.get("result") == null);
    try std.testing.expect(std.mem.indexOf(u8, timeout_reply.object.get("error").?.object.get("message").?.string, "Timed out") != null);
    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
    try std.testing.expectEqual(@as(u32, 0), harness.bridge.url_breakpoints.items[0].remove_pending);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].cleanup_failed);

    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");
    const replies_after_timeout = harness.frontend.count();
    try std.testing.expectEqual(replies_before_timeout + 1, replies_after_timeout);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].cleanup_failed);
}
