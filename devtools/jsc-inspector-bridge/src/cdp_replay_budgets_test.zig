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

test "removing one hit does not discard a pause that also hit another breakpoint" {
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
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-a\",\"bp-b\"]}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    var still_hits_b = false;
    for (parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items) |hit| {
        if (hit == .string and std.mem.eql(u8, hit.string, "bp-b")) still_hits_b = true;
    }
    try std.testing.expect(still_hits_b);
}

test "a resumed target never receives a stale delayed pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}},{\"functionName\":\"caller\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}]}}");
    try std.testing.expect(harness.bridge.last_caller != null);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0},\"scopeChain\":[{\"type\":\"closure\",\"object\":{\"objectId\":\"local\"}},{\"type\":\"nestedLexical\",\"object\":{\"objectId\":\"block\"}}]},{\"functionName\":\"caller\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.resume\"}");
    try std.testing.expect(harness.bridge.last_caller == null);
    harness.bridge.deliver("{\"method\":\"Debugger.resumed\"}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.scope_merges.count());
    const paused_before_late_reply = countPausedEvents(harness.frontend.sent.items, arena.allocator());
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(paused_before_late_reply, countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try std.testing.expect(harness.bridge.last_caller == null);
    try std.testing.expect(harness.bridge.armed_caller == null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.scope_merges.count());
}

test "a deferred breakpoint delivery failure starts target recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.frontend.fail_paused = true;
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
}

test "an immediate pause refused by the frontend starts target recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.frontend.fail_paused = true;

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}");

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "a regex URL breakpoint is replayed for new scripts for relay-side matching" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"late-.*\\\\.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-regex\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"late-one.js\",\"endLine\":1}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("late-.*\\.js", replay.value.object.get("params").?.object.get("urlRegex").?.string);
}

test "a rejected breakpoint replay is visible and cannot silently suppress retries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    const script = "{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}";
    harness.bridge.deliver(script);
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-unmapped\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-unmapped\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"script is not debuggable\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);

    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), commands.items.len);
    const resume_command = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[2], .{});
    try std.testing.expectEqualStrings("Debugger.resume", resume_command.value.object.get("method").?.string);
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var failure_visible = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                failure_visible = std.mem.indexOf(u8, reason, "breakpoint replay failed") != null and std.mem.indexOf(u8, reason, "successful Debugger.resume reply") != null;
            }
        }
    }
    try std.testing.expect(failure_visible);
    harness.bridge.deliver(script);
    try std.testing.expectEqual(@as(usize, 3), (try harness.relay.commands(arena.allocator())).items.len);
}

test "script metadata has an independent aggregate byte budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    const script_id = try arena.allocator().alloc(u8, 5 * 1024 * 1024);
    @memset(script_id, 'i');
    const script = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"{s}\",\"url\":\"large-id.js\",\"endLine\":1}}}}", .{script_id});
    harness.bridge.deliver(script);
    const request = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":52,\"method\":\"Debugger.getScriptSource\",\"params\":{{\"scriptId\":\"{s}\"}}}}", .{script_id});
    harness.bridge.onMessage(1, request);

    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    var rejected = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("error")) |err| {
            if (err == .object) {
                if (err.object.get("message")) |message| {
                    if (message == .string and std.mem.indexOf(u8, message.string, "Unknown scriptId") != null) rejected = true;
                }
            }
        }
    }
    try std.testing.expect(rejected);

    const oversized_url = try arena.allocator().alloc(u8, 5 * 1024 * 1024);
    @memset(oversized_url, 'u');
    const url_script = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"large-url\",\"url\":\"{s}\",\"endLine\":1}}}}", .{oversized_url});
    harness.bridge.deliver(url_script);
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[{\"callFrameId\":\"f\",\"functionName\":\"f\",\"location\":{\"scriptId\":\"large-url\",\"lineNumber\":0,\"columnNumber\":0},\"scopeChain\":[]}],\"hitBreakpoints\":[]}}");
    const pause = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    const frame = pause.value.object.get("params").?.object.get("callFrames").?.array.items[0];
    try std.testing.expect(frame.object.get("url") == null);
}

test "scripts parsed before the initial regex reply are retained for replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"late-one.js\",\"endLine\":1}}");
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"late-.*\\\\.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-regex\",\"locations\":[]}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("late-.*\\.js", replay.value.object.get("params").?.object.get("urlRegex").?.string);
}

test "a literal script parsed before the initial reply survives script metadata eviction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"target\",\"url\":\"late.js\",\"endLine\":1}}");
    for (0..1024) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"other-{d}\",\"url\":\"other-{d}.js\",\"endLine\":1}}}}", .{ index, index });
        harness.bridge.deliver(event);
    }
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", replay.value.object.get("method").?.string);
}

test "initial locations keep later scripts on the relay breakpoint without accumulating state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"ready.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-ready\",\"locations\":[{\"scriptId\":\"first\",\"lineNumber\":0,\"columnNumber\":0}]}}");
    for (0..1025) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"ready-{d}\",\"url\":\"ready.js\",\"endLine\":1}}}}", .{index});
        harness.bridge.deliver(event);
    }

    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);
}

test "aggregate breakpoint state byte budget rejects an additional large pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    const pattern = try arena.allocator().alloc(u8, 1_600_000);
    @memset(pattern, 'x');
    const first = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{{\"url\":\"{s}\",\"lineNumber\":0}}}}", .{pattern});
    harness.bridge.onMessage(1, first);
    const second = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{{\"url\":\"{s}\",\"lineNumber\":0}}}}", .{pattern});
    harness.bridge.onMessage(1, second);

    try std.testing.expectEqual(@as(usize, 1), (try harness.relay.commands(arena.allocator())).items.len);
    var rejected = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("error")) |err| {
            if (err == .object) {
                if (err.object.get("message")) |message| {
                    if (message == .string and std.mem.indexOf(u8, message.string, "budget") != null) rejected = true;
                }
            }
        }
    }
    try std.testing.expect(rejected);
}

test "deferred breakpoint event bytes share the aggregate state budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");

    const oversized = try arena.allocator().alloc(u8, 5 * 1024 * 1024);
    @memset(oversized, 'x');
    const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.paused\",\"params\":{{\"reason\":\"Breakpoint\",\"data\":{{\"breakpointId\":\"unknown\"}},\"callFrames\":[{{\"location\":{{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}}}],\"hitBreakpoints\":[\"unknown\"],\"debuggerMessage\":\"{s}\"}}}}", .{oversized});
    harness.bridge.deliver(event);

    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    const commands = try harness.relay.commands(arena.allocator());
    const last = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[commands.items.len - 1], .{});
    try std.testing.expectEqualStrings("Debugger.resume", last.value.object.get("method").?.string);
    try harness.replyTo(commands.items.len - 1, "{\"result\":{}}");
    var budget_reported = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                budget_reported = std.mem.indexOf(u8, parsed.value.object.get("params").?.object.get("reason").?.string, "byte budget") != null;
            }
        }
    }
    try std.testing.expect(budget_reported);
}

test "script tracking overflow waits for resume confirmation before detaching" {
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

    const commands = try harness.relay.commands(arena.allocator());
    const last = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[commands.items.len - 1], .{});
    try std.testing.expectEqualStrings("Debugger.resume", last.value.object.get("method").?.string);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    try harness.replyTo(commands.items.len - 1, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var detached = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                detached = true;
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                try std.testing.expect(std.mem.indexOf(u8, reason, "successful Debugger.resume reply") != null);
            }
        }
    }
    try std.testing.expect(detached);
}

test "paused event buffer overflow reports an unconfirmed resume reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    for (0..65) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.paused\",\"params\":{{\"reason\":\"Breakpoint\",\"data\":{{\"breakpointId\":\"unknown-{d}\"}},\"callFrames\":[{{\"location\":{{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}}}],\"hitBreakpoints\":[\"unknown-{d}\"]}}}}", .{ index, index });
        harness.bridge.deliver(event);
    }

    const commands = try harness.relay.commands(arena.allocator());
    const last = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[commands.items.len - 1], .{});
    try std.testing.expectEqualStrings("Debugger.resume", last.value.object.get("method").?.string);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    try harness.replyTo(commands.items.len - 1, "{\"error\":{\"code\":-32000,\"message\":\"resume rejected\"}}");
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var detached = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                detached = true;
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                try std.testing.expect(std.mem.indexOf(u8, reason, "may remain paused") != null);
            }
        }
    }
    try std.testing.expect(detached);
}
