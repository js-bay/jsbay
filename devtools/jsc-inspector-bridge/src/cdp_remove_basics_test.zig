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

test "resume delivery failure is reported as unconfirmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"many.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-many\",\"locations\":[]}}");
    harness.relay.send_failed = true;
    for (0..1025) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"many-{d}\",\"url\":\"many.js\",\"endLine\":1}}}}", .{index});
        harness.bridge.deliver(event);
    }

    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var reported_unconfirmed = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                reported_unconfirmed = std.mem.indexOf(u8, reason, "did not accept") != null and std.mem.indexOf(u8, reason, "unconfirmed") != null;
            }
        }
    }
    try std.testing.expect(reported_unconfirmed);
}

test "resume confirmation timeout reports that the target may remain paused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"many.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-many\",\"locations\":[]}}");
    for (0..1025) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"many-{d}\",\"url\":\"many.js\",\"endLine\":1}}}}", .{index});
        harness.bridge.deliver(event);
    }
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    harness.bridge.checkRecoveryTimeoutAt(std.math.maxInt(i64));
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var reported_timeout = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                reported_timeout = std.mem.indexOf(u8, reason, "no relay confirmation") != null and std.mem.indexOf(u8, reason, "may remain paused") != null;
            }
        }
    }
    try std.testing.expect(reported_timeout);
}

test "a replay reply that arrives after remove is removed and cannot revive the breakpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-late-replay\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    var removed_late_alias = false;
    for (commands.items) |command| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        if (!std.mem.eql(u8, parsed.value.object.get("method").?.string, "Debugger.removeBreakpoint")) continue;
        removed_late_alias = removed_late_alias or std.mem.eql(u8, parsed.value.object.get("params").?.object.get("breakpointId").?.string, "bp-late-replay");
    }
    try std.testing.expect(removed_late_alias);
    try harness.replyTo(3, "{\"result\":{}}");
}

test "a replay reply after disable is cleaned up and does not restore the breakpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-unmapped\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-unmapped\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-late-replay\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    var removed_late_alias = false;
    for (commands.items) |command| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        if (!std.mem.eql(u8, parsed.value.object.get("method").?.string, "Debugger.removeBreakpoint")) continue;
        removed_late_alias = removed_late_alias or std.mem.eql(u8, parsed.value.object.get("params").?.object.get("breakpointId").?.string, "bp-late-replay");
    }
    try std.testing.expect(removed_late_alias);
    try harness.replyTo(3, "{\"result\":{}}");
}

test "a replay reply after frontend closure is discarded without affecting a new owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-unmapped\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-unmapped\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    harness.bridge.closeSession(1);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    harness.bridge.openSession(2);
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-late-replay\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
}

test "removing a URL breakpoint prevents a later script replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-late\"}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
}

test "disabling the debugger prevents a later URL breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
}

test "closing the frontend prevents a later URL breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.closeSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);
}

test "a resume the relay only reports as an event still answers the client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);

    // The paused notification was already broadcast, so count from there.
    const before = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":61,\"method\":\"Debugger.stepOver\"}");
    try std.testing.expectEqual(before, harness.frontend.count());

    harness.bridge.deliver("{\"method\":\"Debugger.resumed\"}");
    const reply = (try harness.frontend.replyFor(arena.allocator(), 61)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("error") == null);
    try std.testing.expectEqual(@as(usize, 0), reply.object.get("result").?.object.count());

    // The relay's own reply for the same command arrives afterwards and must not produce a second answer.
    const commands = try harness.relay.commands(arena.allocator());
    var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    const relay_id = parsed.value.object.get("id").?.integer;
    const late = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{relay_id});
    harness.bridge.deliver(late);
    // Exactly one answer for the command, no matter which of the two paths produced it.
    var answers: usize = 0;
    for (try harness.frontend.replyIds(arena.allocator())) |id| {
        if (id == .integer and id.integer == 61) answers += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), answers);
}

test "silent maps to the relay option for every command that runs JavaScript" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":31,\"method\":\"Runtime.callFunctionOn\",\"params\":{\"functionDeclaration\":\"function(){}\",\"silent\":true}}");
    harness.bridge.onMessage(1, "{\"id\":32,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"frame\",\"expression\":\"1\",\"silent\":true}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    for (commands.items) |command| {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        const params = parsed.value.object.get("params").?.object;
        try std.testing.expect(params.get("silent") == null);
        try std.testing.expectEqual(true, params.get("doNotPauseOnExceptionsAndMuteConsole").?.bool);
    }
}

test "script metadata stays bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    var index: usize = 0;
    while (index < 1100) : (index += 1) {
        const event = try std.fmt.allocPrint(
            arena.allocator(),
            "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"s{d}\",\"url\":\"eval-{d}.js\",\"endLine\":0}}}}",
            .{ index, index },
        );
        harness.bridge.deliver(event);
    }

    try std.testing.expectEqual(@as(usize, 1024), harness.bridge.scripts.count());
    try std.testing.expect(harness.bridge.scripts.get("s0") == null);
    try std.testing.expect(harness.bridge.scripts.get("s1099") != null);

    // The metadata of an evicted script is gone, but a source request for it still reaches the relay, which decides whether the source is there.
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":41,\"method\":\"Debugger.getScriptSource\",\"params\":{\"scriptId\":\"s0\"}}");
    harness.bridge.onMessage(1, "{\"id\":42,\"method\":\"Debugger.getScriptSource\",\"params\":{\"scriptId\":\"never-announced\"}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);
    try std.testing.expect(std.mem.indexOf(u8, commands.items[0], "\"s0\"") != null);
    const refused = (try harness.frontend.replyFor(arena.allocator(), 42)) orelse return error.MissingReply;
    try std.testing.expect(refused.object.get("error") != null);
}

test "URL and regex breakpoints preserve explicit columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"cdp-.*\",\"lineNumber\":0,\"columnNumber\":30}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"never-parsed.js\",\"lineNumber\":2,\"columnNumber\":30}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    var regex = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    try std.testing.expectEqual(@as(i64, 30), regex.value.object.get("params").?.object.get("columnNumber").?.integer);
    var literal = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqual(@as(i64, 30), literal.value.object.get("params").?.object.get("columnNumber").?.integer);
}

test "reply detection compares the parsed id" {
    const allocator = std.testing.allocator;
    try std.testing.expect(cdp.isReplyTo(allocator, "{\"id\":1,\"result\":{}}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "{\"id\":10,\"result\":{}}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "{\"id\":\"1\"}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "not json", 1));
}

test "URL breakpoint removal fails when deleting a replay alias fails" {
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
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"replay alias removal failed\"}}");
    try harness.replyTo(3, "{\"result\":{}}");

    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());
    harness.frontend.mutex.lock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
    try std.testing.expect(reply.value.object.get("result") == null);
    harness.frontend.mutex.unlock();

    harness.bridge.mutex.lock();
    const retained_breakpoint_count = harness.bridge.url_breakpoints.items.len;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 1), retained_breakpoint_count);
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const retry_reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 53), retry_reply.value.object.get("id").?.integer);
    try std.testing.expect(retry_reply.value.object.get("error") != null);
}

test "removing one URL breakpoint preserves another pending removal state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":41,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.onMessage(1, "{\"id\":42,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"b.js\",\"lineNumber\":2}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"b-one\",\"url\":\"b.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"b-two\",\"url\":\"b.js\",\"endLine\":4}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-b-one\",\"locations\":[{\"scriptId\":\"b-one\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-b-two\",\"locations\":[{\"scriptId\":\"b-two\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    harness.bridge.onMessage(1, "{\"id\":43,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-b\"}}");
    try harness.replyTo(4, "{\"error\":{\"code\":-32000,\"message\":\"one replay removal failed\"}}");
    harness.bridge.onMessage(1, "{\"id\":44,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    try harness.replyTo(7, "{\"result\":{}}");

    harness.bridge.mutex.lock();
    const pending_breakpoint_failed = blk: {
        for (harness.bridge.url_breakpoints.items) |breakpoint| {
            if (std.mem.eql(u8, breakpoint.canonical_id orelse "", "bp-b")) break :blk breakpoint.remove_failed;
        }
        break :blk false;
    };
    harness.bridge.mutex.unlock();
    try std.testing.expect(pending_breakpoint_failed);
}
