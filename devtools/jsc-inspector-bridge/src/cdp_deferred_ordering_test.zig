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

test "a pause only resolves a regex replay for its own script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"late-.*\\\\.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-regex\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"late-one.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"two\",\"url\":\"late-two.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"data\":{\"breakpointId\":\"bp-regex\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"one\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-regex\"]}}");

    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected for script one after a matching hit\"}}");
    try std.testing.expectEqual(@as(usize, 3), (try harness.relay.commands(arena.allocator())).items.len);
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"script two is not debuggable\"}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{})).value.object.get("method").?.string);
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
}

test "a late replay reply after session close is discarded after state cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    const commands = try harness.relay.commands(arena.allocator());
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    const relay_id = replay.value.object.get("id").?.integer;

    harness.bridge.closeSession(1);
    const late_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"error\":{{\"message\":\"late replay reply\"}}}}", .{relay_id});
    harness.bridge.deliver(late_reply);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
}

test "a pause with an unmapped replay id does not satisfy a breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"data\":{\"breakpointId\":\"bp-replay-unmapped\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-unmapped\"]}}");
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[2], .{})).value.object.get("method").?.string);
}

test "duplicate scriptParsed notifications only queue one breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    const event = "{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}";
    harness.bridge.deliver(event);
    harness.bridge.deliver(event);

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
}

test "a URL breakpoint replays once for each matching script identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-shared\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"shared.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"two\",\"url\":\"shared.js\",\"endLine\":1}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), commands.items.len);
    for (commands.items[1..]) |command| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", parsed.value.object.get("method").?.string);
        try std.testing.expectEqualStrings("shared.js", parsed.value.object.get("params").?.object.get("url").?.string);
    }
}

test "a pause waits until every replayed breakpoint id can be translated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client-one\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-client-two\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const before_pause = harness.frontend.count();
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-relay-one\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-relay-one\",\"bp-relay-two\"]}}");
    try std.testing.expectEqual(before_pause, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-relay-two\",\"locations\":[]}}");
    try std.testing.expectEqual(before_pause, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-relay-one\",\"locations\":[]}}");

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var mapped_both = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        const hit = parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items;
        mapped_both = hit.len == 2 and
            std.mem.eql(u8, hit[0].string, "bp-client-one") and
            std.mem.eql(u8, hit[1].string, "bp-client-two");
    }
    try std.testing.expect(mapped_both);
}

test "deferred breakpoint events retain their arrival order after mapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-replay\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));

    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var methods: [2][]const u8 = undefined;
    var count: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or count == methods.len) continue;
        if (std.mem.eql(u8, method.string, "Debugger.breakpointResolved") or std.mem.eql(u8, method.string, "Debugger.paused")) {
            methods[count] = method.string;
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("Debugger.breakpointResolved", methods[0]);
    try std.testing.expectEqualStrings("Debugger.paused", methods[1]);
}

fn verifyMultiIdBreakpointEventOrder(reverse_replies: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-client-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-a\",\"bp-replay-b\"]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-replay-a\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-b\"]}}");

    if (reverse_replies) {
        try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-replay-b\",\"locations\":[]}}");
        try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
        try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-a\",\"locations\":[]}}");
    } else {
        try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-a\",\"locations\":[]}}");
        try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
        try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-replay-b\",\"locations\":[]}}");
    }

    const expected = [_][]const u8{ "Debugger.paused", "Debugger.breakpointResolved", "Debugger.paused" };
    var actual: [expected.len][]const u8 = undefined;
    var count: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or count == actual.len) continue;
        if (std.mem.eql(u8, method.string, "Debugger.paused") or std.mem.eql(u8, method.string, "Debugger.breakpointResolved")) {
            actual[count] = method.string;
            count += 1;
        }
    }
    try std.testing.expectEqual(expected.len, count);
    for (expected, actual[0..count]) |want, got| try std.testing.expectEqualStrings(want, got);
}

pub fn countBreakpointNotifications(sent: []const Outgoing, allocator: Allocator) usize {
    var count: usize = 0;
    for (sent) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string) continue;
        if (std.mem.eql(u8, method.string, "Debugger.paused") or std.mem.eql(u8, method.string, "Debugger.breakpointResolved")) count += 1;
    }
    return count;
}

test "events with multiple breakpoint ids preserve order for either reply order" {
    try verifyMultiIdBreakpointEventOrder(false);
    try verifyMultiIdBreakpointEventOrder(true);
}

test "a known pause stays behind an earlier unresolved breakpoint event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-url-one\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-url-known\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-replay-unknown\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-url-known\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-url-known\"]}}");

    try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-replay-resolved-two\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-resolved-one\",\"locations\":[]}}");
    var methods: [2][]const u8 = undefined;
    var count: usize = 0;
    for (harness.frontend.sent.items) |sent| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), sent.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string) continue;
        if (std.mem.eql(u8, method.string, "Debugger.breakpointResolved") or std.mem.eql(u8, method.string, "Debugger.paused")) {
            methods[count] = method.string;
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("Debugger.breakpointResolved", methods[0]);
    try std.testing.expectEqualStrings("Debugger.paused", methods[1]);
}

test "a known hit in a multi-id pause makes its redundant replay error harmless" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-known\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-known\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-known\",\"bp-unknown\"]}}");

    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"redundant replay rejected after known hit\"}}");

    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "a later script cannot overtake an earlier deferred breakpoint event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late-a.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late-b.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late-a.js\",\"endLine\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late-b.js\",\"endLine\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"9\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-b\"]}}");

    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    var script_order: [2][]const u8 = undefined;
    var count: usize = 0;
    for (harness.frontend.sent.items) |sent| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), sent.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        if (count == script_order.len) break;
        script_order[count] = parsed.value.object.get("params").?.object.get("callFrames").?.array.items[0].object.get("location").?.object.get("scriptId").?.string;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("8", script_order[0]);
    try std.testing.expectEqualStrings("9", script_order[1]);
}

test "a known event on another script stays behind the deferred queue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late-a.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late-b.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late-a.js\",\"endLine\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late-b.js\",\"endLine\":2}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"relay-a-unknown\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"9\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-b\"]}}");

    try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a-unknown\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 2), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
}

test "removing one breakpoint does not discard a later breakpoint pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"relay-a\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-b\"]}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    try std.testing.expectEqualStrings("bp-b", parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string);
}
