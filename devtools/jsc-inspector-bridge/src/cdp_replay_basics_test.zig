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

test "scope pairing ends when the target reports that it resumed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);

    // A resume the client asked for but the target has not confirmed leaves the pairing in place.
    harness.bridge.onMessage(1, "{\"id\":8,\"method\":\"Debugger.resume\"}");
    harness.bridge.onMessage(1, "{\"id\":9,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\"}}");
    try std.testing.expectEqual(@as(usize, 3), (try harness.relay.commands(arena.allocator())).items.len);

    harness.bridge.deliver("{\"method\":\"Debugger.resumed\"}");
    harness.bridge.onMessage(1, "{\"id\":10,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\"}}");

    // The pause is over, so the scope pairing is gone and the next request forwards one command.
    try std.testing.expectEqual(@as(usize, 4), (try harness.relay.commands(arena.allocator())).items.len);
}

test "a disconnect for another application does not end the session" {
    const mine = plist.Value{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } },
    } };
    const other = plist.Value{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:42" } },
    } };
    try std.testing.expect(cdp.isTargetDisconnect("_rpc_applicationDisconnected:", mine, "PID:41"));
    try std.testing.expect(!cdp.isTargetDisconnect("_rpc_applicationDisconnected:", other, "PID:41"));
    try std.testing.expect(!cdp.isTargetDisconnect("_rpc_applicationSentListing:", mine, "PID:41"));
    try std.testing.expect(!cdp.isTargetDisconnect("_rpc_applicationDisconnected:", .null, "PID:41"));
}

test "breakpoint commands preserve the requested column for script and location targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"5\",\"url\":\"bundle.min.js\",\"endLine\":0,\"endColumn\":9000}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"6\",\"url\":\"app.js\",\"endLine\":40,\"endColumn\":1}}");

    harness.bridge.onMessage(1, "{\"id\":31,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"5\",\"lineNumber\":0,\"columnNumber\":42}}}");
    harness.bridge.onMessage(1, "{\"id\":32,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"6\",\"lineNumber\":4,\"columnNumber\":9}}}");
    harness.bridge.onMessage(1, "{\"id\":33,\"method\":\"Debugger.continueToLocation\",\"params\":{\"location\":{\"scriptId\":\"6\",\"lineNumber\":12,\"columnNumber\":7}}}");
    harness.bridge.onMessage(1, "{\"id\":34,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"6\",\"lineNumber\":4,\"columnNumber\":0}}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    const columns = [_]i64{ 42, 9, 7, 0 };
    for (commands.items, columns) |command, expected| {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        const location = parsed.value.object.get("params").?.object.get("location").?.object;
        try std.testing.expectEqual(expected, location.get("columnNumber").?.integer);
    }
}

test "a target disconnect releases the attached client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.relay.disconnect.store(true, .release);
    try harness.bridge.pump();

    try std.testing.expectEqual(@as(usize, 0), harness.sessionCount());
    const closed = try harness.frontend.closedIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), closed.len);
    try std.testing.expectEqual(@as(transport.SessionId, 1), closed[0]);
    // The relay is not asked to close a target that is already gone.
    try std.testing.expectEqual(@as(usize, 0), harness.relay.countOf(.did_close));
}

test "a thrown callFunctionOn reply carries exceptionDetails and no context id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":41,\"method\":\"Runtime.callFunctionOn\",\"params\":{\"functionDeclaration\":\"function(){ throw new Error('x') }\",\"objectId\":\"obj-1\"}}");
    try harness.replyTo(0, "{\"result\":{\"result\":{\"type\":\"object\",\"subtype\":\"error\"},\"wasThrown\":true}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 41)) orelse return error.MissingReply;
    const result = reply.object.get("result").?.object;
    try std.testing.expect(result.get("exceptionDetails") != null);
    try std.testing.expect(result.get("wasThrown") == null);
    try std.testing.expect(result.get("executionContextId") == null);
}

test "a silent evaluation asks the relay not to pause on exceptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":42,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"throw 1\",\"silent\":true}}");
    harness.bridge.onMessage(1, "{\"id\":43,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    var silent = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    const silent_params = silent.value.object.get("params").?.object;
    try std.testing.expectEqual(true, silent_params.get("doNotPauseOnExceptionsAndMuteConsole").?.bool);
    try std.testing.expect(silent_params.get("silent") == null);
    var loud = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expect(loud.value.object.get("params").?.object.get("doNotPauseOnExceptionsAndMuteConsole") == null);
}

test "URL breakpoints preserve columns across repeated and mixed scripts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    // Both URLs have repeated scripts; mixed contains both a single-line and a multi-line script.
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"11\",\"url\":\"min.js\",\"endLine\":0,\"endColumn\":900}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"12\",\"url\":\"min.js\",\"endLine\":0,\"endColumn\":800}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"13\",\"url\":\"mixed.js\",\"endLine\":0,\"endColumn\":700}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"14\",\"url\":\"mixed.js\",\"endLine\":9,\"endColumn\":1}}");

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"min.js\",\"lineNumber\":0,\"columnNumber\":20}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"mixed.js\",\"lineNumber\":0,\"columnNumber\":30}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    var kept = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    try std.testing.expectEqual(@as(i64, 20), kept.value.object.get("params").?.object.get("columnNumber").?.integer);
    var mixed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqual(@as(i64, 30), mixed.value.object.get("params").?.object.get("columnNumber").?.integer);
}

test "URL breakpoints on one line of a single matching multiline script keep distinct columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"11\",\"url\":\"app.js\",\"endLine\":9,\"endColumn\":1}}");

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"app.js\",\"lineNumber\":3,\"columnNumber\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"app.js\",\"lineNumber\":3,\"columnNumber\":18}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const columns = [_]i64{ 4, 18 };
    for (commands.items, columns) |command, column| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", parsed.value.object.get("method").?.string);
        const params = parsed.value.object.get("params").?.object;
        try std.testing.expectEqualStrings("app.js", params.get("url").?.string);
        try std.testing.expectEqual(@as(i64, 3), params.get("lineNumber").?.integer);
        try std.testing.expectEqual(column, params.get("columnNumber").?.integer);
    }
}

test "a URL breakpoint is replayed when a matching script is parsed later" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2,\"condition\":\"ready\"}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    var replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", replay.value.object.get("method").?.string);
    const params = replay.value.object.get("params").?.object;
    try std.testing.expectEqualStrings("late.js", params.get("url").?.string);
    try std.testing.expectEqual(@as(i64, 2), params.get("lineNumber").?.integer);
    try std.testing.expectEqualStrings("ready", params.get("options").?.object.get("condition").?.string);
}

test "replayed URL breakpoint ids map to the client id and remove every relay id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    const before_events = harness.frontend.count();
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-relay-replay\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-relay-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-relay-replay\"]}}");
    try std.testing.expectEqual(before_events, harness.frontend.count());
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-relay-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    var removed_aliases: usize = 0;
    for (commands.items[2..]) |command| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        if (!std.mem.eql(u8, parsed.value.object.get("method").?.string, "Debugger.removeBreakpoint")) continue;
        const id = parsed.value.object.get("params").?.object.get("breakpointId").?.string;
        if (std.mem.eql(u8, id, "bp-client") or std.mem.eql(u8, id, "bp-relay-replay")) removed_aliases += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), removed_aliases);

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-relay-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-relay-replay\"]}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var resolved_client_id = false;
    var paused_client_id = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string) continue;
        if (std.mem.eql(u8, method.string, "Debugger.breakpointResolved")) {
            resolved_client_id = std.mem.eql(u8, parsed.value.object.get("params").?.object.get("breakpointId").?.string, "bp-client");
        } else if (std.mem.eql(u8, method.string, "Debugger.paused")) {
            paused_client_id = std.mem.eql(u8, parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string, "bp-client");
        }
    }
    try std.testing.expect(resolved_client_id);
    try std.testing.expect(paused_client_id);
}

test "a hit proves a pending URL breakpoint replay is already resolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");

    // WebKit can report the breakpoint pause before its replay reply; once the pause identifies the breakpoint, an error for the redundant replay must not tear down the debugger session.
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"data\":{\"breakpointId\":\"bp-client\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-client\"]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"frame-1\",\"expression\":\"1+1\"}}");
    try harness.replyTo(2, "{\"result\":{\"result\":{\"type\":\"number\",\"value\":2}}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.resume\"}");
    harness.bridge.deliver("{\"method\":\"Debugger.resumed\"}");

    // The relay can answer the script replay after the user already resumed.
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected after target paused\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    try std.testing.expectEqualStrings("Debugger.evaluateOnCallFrame", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[2], .{})).value.object.get("method").?.string);
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{})).value.object.get("method").?.string);
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(4, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
}

test "a known line breakpoint pause is not retained for unrelated URL replay ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1}}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-line-a\",\"actualLocation\":{\"scriptId\":\"8\",\"lineNumber\":1}}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":3}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-url-one\",\"locations\":[]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-url-two\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-line-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-line-a\"]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));

    try harness.replyTo(4, "{\"result\":{\"breakpointId\":\"bp-url-two-on-script\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":3,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-url-one-on-script\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "an unmatched breakpoint event is released after every matching URL replay settles" {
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

    const event = "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-unrelated\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-unrelated\"]}}";
    harness.bridge.deliver(event);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-other-two\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-other-one\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    const params = parsed.value.object.get("params").?.object;
    try std.testing.expectEqualStrings("bp-unrelated", params.get("data").?.object.get("breakpointId").?.string);
    try std.testing.expectEqualStrings("bp-unrelated", params.get("hitBreakpoints").?.array.items[0].string);
}

test "a pending replay remains associated after script metadata is evicted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"early.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"early.js\",\"endLine\":2}}");

    var index: usize = 0;
    while (index < 1024) : (index += 1) {
        const event = try std.fmt.allocPrint(
            arena.allocator(),
            "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"filler-{d}\",\"url\":\"filler-{d}.js\",\"endLine\":0}}}}",
            .{ index, index },
        );
        harness.bridge.deliver(event);
    }
    try std.testing.expect(harness.bridge.scripts.get("8") == null);

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    try std.testing.expectEqualStrings("bp-client", parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string);
}

test "a hit only satisfies the matching breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0,\"condition\":\"other\"}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-one\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-two\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"data\":{\"breakpointId\":\"bp-one\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-one\"]}}");

    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected after target paused\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    try std.testing.expectEqual(@as(usize, 4), (try harness.relay.commands(arena.allocator())).items.len);
    try harness.replyTo(3, "{\"error\":{\"code\":-32000,\"message\":\"second breakpoint rejected\"}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[4], .{})).value.object.get("method").?.string);
}
