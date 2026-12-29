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

test "bridge forwards an evaluate and returns its result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":3,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\",\"returnByValue\":true}}");
    try harness.replyTo(0, "{\"result\":{\"result\":{\"type\":\"number\",\"value\":2,\"description\":\"2\"}}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 3)) orelse return error.MissingReply;
    try std.testing.expectEqual(@as(i64, 2), reply.object.get("result").?.object.get("result").?.object.get("value").?.integer);
}

test "merged scope properties answer the client when one half fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);

    harness.bridge.onMessage(1, "{\"id\":7,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\",\"ownProperties\":true}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);

    try harness.replyTo(0, "{\"result\":{\"properties\":[{\"name\":\"a\",\"value\":{\"type\":\"number\",\"value\":1}}]}}");
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"Could not find object with given id\"}}");

    const ids = try harness.frontend.replyIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(i64, 7), ids[0].integer);
    try std.testing.expectEqual(@as(usize, 0), harness.mergeCount());

    const reply = (try harness.frontend.replyFor(arena.allocator(), 7)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("error") == null);
    const properties = reply.object.get("result").?.object.get("result").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), properties.len);
    try std.testing.expectEqualStrings("a", properties[0].object.get("name").?.string);
}

test "a request with a string id still gets a reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":\"abc\",\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");

    try std.testing.expectEqual(@as(usize, 1), harness.frontend.count());
    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    const ids = try harness.frontend.replyIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqualStrings("abc", ids[0].string);
    const reply = (try harness.frontend.replyFor(arena.allocator(), 0)) orelse null;
    _ = reply;
}

test "closing a session drops its pending requests and merges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);
    harness.bridge.onMessage(1, "{\"id\":11,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");
    harness.bridge.onMessage(1, "{\"id\":12,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\"}}");
    try std.testing.expectEqual(@as(usize, 3), harness.pendingCount());

    harness.bridge.closeSession(1);

    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
    try std.testing.expectEqual(@as(usize, 0), harness.mergeCount());
}

test "closing a session removes pending requests when allocations are exhausted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var harness = try Harness.createWithDurable(arena.allocator(), failing.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    try std.testing.expectEqual(@as(usize, 1), harness.pendingCount());

    failing.fail_index = failing.alloc_index;
    harness.bridge.closeSession(1);

    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
    failing.fail_index = std.math.maxInt(usize);
}

test "explicit detach sends the relay close before replying and avoids a duplicate on socket close" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":71,\"method\":\"JSBay.detach\",\"params\":{}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 71)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("result") != null);
    try std.testing.expectEqual(@as(?usize, 1), harness.frontend.didCloseCountAtReply(71));
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
    harness.bridge.onMessage(1, "{\"id\":74,\"method\":\"JSBay.detach\",\"params\":{}}");
    const repeated = (try harness.frontend.replyFor(arena.allocator(), 74)) orelse return error.MissingReply;
    try std.testing.expect(repeated.object.get("result") != null);
    try std.testing.expectEqual(@as(?usize, 1), harness.frontend.didCloseCountAtReply(74));
    harness.bridge.onMessage(1, "{\"id\":75,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");
    const after_detach = (try harness.frontend.replyFor(arena.allocator(), 75)) orelse return error.MissingReply;
    try std.testing.expect(after_detach.object.get("error") != null);
    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    harness.bridge.closeSession(1);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
}

test "explicit detach reports relay write failure and permits close cleanup retry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.relay.fail_did_close = true;

    harness.bridge.onMessage(1, "{\"id\":72,\"method\":\"JSBay.detach\",\"params\":{}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 72)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("error") != null);
    try std.testing.expectEqual(@as(?usize, 0), harness.frontend.didCloseCountAtReply(72));
    try std.testing.expectEqual(@as(usize, 0), harness.relay.countOf(.did_close));
    harness.relay.fail_did_close = false;
    harness.bridge.closeSession(1);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
}

test "explicit detach rejects parameters without notifying the relay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":73,\"method\":\"JSBay.detach\",\"params\":{\"unexpected\":true}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 73)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("error") != null);
    try std.testing.expectEqual(@as(usize, 0), harness.relay.countOf(.did_close));
}

test "injected debugger commands use their own relay ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.next_id = 1_000_000;

    harness.bridge.onMessage(1, "{\"id\":4,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\",\"returnByValue\":true}}");
    harness.bridge.onMessage(1, "{\"id\":5,\"method\":\"Debugger.enable\"}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);

    // Two client commands plus the two commands the bridge injects for `Debugger.enable`.
    var ids: [4]i64 = undefined;
    for (commands.items, 0..) |command, index| {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        ids[index] = parsed.value.object.get("id").?.integer;
    }
    for (ids, 0..) |left, left_index| {
        for (ids[left_index + 1 ..]) |right| {
            try std.testing.expect(left != right);
        }
    }
}

test "an injected command reply never reaches a client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":9,\"method\":\"Debugger.enable\"}");
    const commands = try harness.relay.commands(arena.allocator());
    var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    const injected = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{parsed.value.object.get("id").?.integer});

    harness.bridge.deliver(injected);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.count());

    var enable = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    harness.bridge.deliver(try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{\"debuggerId\":\"jsbay-jsc-bridge\"}}}}", .{enable.value.object.get("id").?.integer}));

    const ids = try harness.frontend.replyIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(i64, 9), ids[0].integer);
}

test "a session that opens while the last one closes stays attached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    harness.bridge.openSession(1);
    harness.relay.hold_close.store(true, .release);

    const Closer = struct {
        fn run(bridge: *cdp.Bridge) void {
            bridge.closeSession(1);
        }
    };
    const Opener = struct {
        fn run(bridge: *cdp.Bridge) void {
            bridge.openSession(2);
        }
    };

    const closer = try std.Thread.spawn(.{}, Closer.run, .{harness.bridge});
    var waited: usize = 0;
    while (!harness.relay.close_entered.load(.acquire) and waited < 2000) : (waited += 1) wake_loop.sleepMs(1);
    // Without the close in flight there is no interleaving to check.
    try std.testing.expect(harness.relay.close_entered.load(.acquire));

    // The opener arrives while `sendDidClose` is still in flight. It has to wait for the close to finish instead of attaching underneath it.
    const opener = try std.Thread.spawn(.{}, Opener.run, .{harness.bridge});
    wake_loop.sleepMs(50);
    try std.testing.expectEqual(@as(usize, 0), harness.sessionCount());

    harness.relay.close_released.store(true, .release);
    closer.join();
    opener.join();

    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
    try std.testing.expect(harness.relay.attachedNow());
}

test "a second CDP session is rejected while one is attached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    harness.bridge.openSession(1);
    harness.bridge.openSession(2);

    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.connect));
    const rejected = try harness.frontend.closedIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), rejected.len);
    try std.testing.expectEqual(@as(transport.SessionId, 2), rejected[0]);

    harness.bridge.closeSession(1);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
    harness.bridge.closeSession(2);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
}

test "closing a rejected session preserves a pending breakpoint pause for the owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    const before_replay_reply = harness.frontend.count();

    harness.bridge.openSession(2);
    harness.bridge.closeSession(2);
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
    try std.testing.expectEqual(before_replay_reply + 1, harness.frontend.count());
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var mapped_pause_count: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        mapped_pause_count += 1;
        try std.testing.expectEqualStrings(
            "bp-client",
            parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string,
        );
    }
    try std.testing.expectEqual(@as(usize, 1), mapped_pause_count);
}

test "a reattach after close is accepted again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    harness.bridge.openSession(1);
    harness.bridge.closeSession(1);
    harness.bridge.openSession(2);

    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
    try std.testing.expectEqual(@as(usize, 2), harness.relay.countOf(.connect));
    try std.testing.expectEqual(@as(usize, 0), (try harness.frontend.closedIds(arena.allocator())).len);
}

test "a message from a session that is not attached never reaches the target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    // Session 2 was rejected when it opened; a frame it sent before the close must not reach the relay.
    harness.bridge.onMessage(2, "{\"id\":5,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");

    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.count());
    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
}

test "a reply the transport cannot carry becomes an error for the request that asked for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"5\",\"url\":\"app.js\",\"endLine\":40}}");
    harness.bridge.onMessage(1, "{\"id\":22,\"method\":\"Debugger.getScriptSource\",\"params\":{\"scriptId\":\"5\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);

    // A source larger than the transport maximum would overflow the transport queue, which closes the session instead of reporting a failure.
    const source = try arena.allocator().alloc(u8, transport.default_max_message_bytes + 1024);
    @memset(source, 'x');
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"result\":{{\"scriptSource\":\"{s}\"}}}}", .{source});
    try harness.replyTo(0, reply);

    const ids = try harness.frontend.replyIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(i64, 22), ids[0].integer);
    const answer = (try harness.frontend.replyFor(arena.allocator(), 22)) orelse return error.MissingReply;
    try std.testing.expectEqual(@as(i64, -32000), answer.object.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
}
