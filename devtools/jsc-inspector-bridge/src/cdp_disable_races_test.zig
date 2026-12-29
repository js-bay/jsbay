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

test "URL breakpoint removal waits for every known id before replying" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("result") != null);
}

test "URL breakpoint removal waits for a late replay id before succeeding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-late-replay\",\"locations\":[]}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());
}

test "a late replay that repeats an already removed id is not removed twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), commands.items.len);
}

test "a remove reply without a result is reported as unconfirmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(1, "{\"result\":null}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
}

test "a registered remove is answered and unregistered when relay serialization runs out of memory" {
    var reached_serialization_failure = false;
    var offset: usize = 0;
    while (offset < 64 and !reached_serialization_failure) : (offset += 1) {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var failing = FailOnceAllocator{ .backing = std.testing.allocator };
        var harness = try Harness.createWithDurable(arena.allocator(), failing.allocator());
        defer harness.deinit();
        harness.bridge.openSession(1);
        harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
        try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
        failing.fail_at = failing.allocations + offset;

        harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
        if (!failing.failed) continue;
        const reply = try harness.frontend.replyFor(arena.allocator(), 52);
        if (reply) |value| {
            const error_value = value.object.get("error") orelse continue;
            const message = error_value.object.get("message") orelse continue;
            if (message == .string and std.mem.eql(u8, message.string, "Could not prepare breakpoint removal request")) {
                try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
                try std.testing.expectEqual(@as(usize, 1), (try harness.relay.commands(arena.allocator())).items.len);
                reached_serialization_failure = true;
            }
        }
    }
    try std.testing.expect(reached_serialization_failure);
}

test "a registered remove gets an error while the allocator remains exhausted" {
    var reached_registered_failure = false;
    var offset: usize = 0;
    while (offset < 128 and !reached_registered_failure) : (offset += 1) {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var harness = try Harness.createWithDurable(arena.allocator(), failing.allocator());
        defer harness.deinit();
        harness.bridge.openSession(1);
        harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
        try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
        harness.frontend.capture_allocation_failures = true;
        failing.fail_index = failing.alloc_index + offset;

        harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
        if (!failing.has_induced_failure) continue;
        const text = harness.frontend.allocation_failure_message[0..harness.frontend.allocation_failure_message_len];
        if (std.mem.indexOf(u8, text, "Could not prepare breakpoint removal request") != null) {
            try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
            try std.testing.expectEqual(@as(usize, 1), (try harness.relay.commands(arena.allocator())).items.len);
            reached_registered_failure = true;
        }
    }
    try std.testing.expect(reached_registered_failure);
}

test "URL breakpoint removal reports an alias failure that arrives last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"replay alias removal failed\"}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
}

test "URL breakpoint removal waits for every replay alias in reply order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-b\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(5, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(4, "{\"error\":{\"code\":-32000,\"message\":\"second replay alias removal failed\"}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
}

test "URL breakpoint removal reports an internal relay write failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    harness.relay.fail_replay_remove = true;
    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
}

test "disconnect cancels a pending URL breakpoint removal response" {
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

    harness.bridge.closeSession(1);
    harness.bridge.openSession(2);
    const replies_after_close = harness.frontend.count();
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_after_close, harness.frontend.count());
    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
}

test "Debugger.disable cancels a pending URL breakpoint removal once" {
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
    const before_disable = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    try std.testing.expectEqual(before_disable + 1, harness.frontend.count());

    try harness.replyTo(4, "{\"result\":{}}");
    try std.testing.expectEqual(before_disable + 2, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(before_disable + 2, harness.frontend.count());
}

test "a remove started during Debugger.disable completes when disable succeeds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const replies_before = harness.frontend.count();

    try harness.replyTo(4, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before + 2, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before + 2, harness.frontend.count());
}

test "a disable reply before write commit cannot change the remove cancellation result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
        }
    };
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) wake_loop.sleepMs(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    var disable_relay_id: ?u64 = null;
    harness.bridge.mutex.lock();
    var pending = harness.bridge.pending.iterator();
    while (pending.next()) |entry| if (entry.value_ptr.kind == .debugger_disable) {
        disable_relay_id = entry.key_ptr.*;
        break;
    };
    harness.bridge.mutex.unlock();
    const relay_id = disable_relay_id orelse return error.MissingDisablePending;
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{relay_id});
    harness.bridge.deliver(reply);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();

    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("error") != null);

    var after_commit = try Harness.create(arena.allocator());
    defer after_commit.deinit();
    after_commit.bridge.openSession(2);
    after_commit.bridge.onMessage(2, "{\"id\":61,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try after_commit.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    after_commit.bridge.onMessage(2, "{\"id\":62,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    after_commit.bridge.onMessage(2, "{\"id\":63,\"method\":\"Debugger.disable\"}");
    try after_commit.replyTo(2, "{\"result\":{}} ");
    const after_commit_remove = (try after_commit.frontend.replyFor(arena.allocator(), 62)) orelse return error.MissingAfterCommitRemoveReply;
    try std.testing.expect(after_commit_remove.object.get("error") != null);
}
