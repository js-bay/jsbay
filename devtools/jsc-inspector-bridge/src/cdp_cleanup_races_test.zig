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

test "pump expires aggregate removal before delivering a late relay reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    cdp.test_monotonic_now_ms = 0;
    defer cdp.test_monotonic_now_ms = null;
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.request_timeout_ms = 1;
    harness.relay.hold_next_data.store(true, .release);
    harness.relay.defer_wake_release = true;
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const commands = try harness.relay.commands(arena.allocator());
    const remove = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    const remove_relay_id = remove.value.object.get("id").?.integer;
    harness.bridge.url_breakpoints.items[0].remove_started_ms = 0;
    harness.relay.next_data_json = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{remove_relay_id});
    defer harness.relay.next_data_released.store(true, .release);
    try std.testing.expectEqual(@as(?i64, 52), harness.bridge.url_breakpoints.items[0].remove_client_id);
    try std.testing.expectEqual(@as(?i64, 0), harness.bridge.url_breakpoints.items[0].remove_started_ms);

    const PumpThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.pump() catch {};
        }
    };
    const pump_thread = try std.Thread.spawn(.{}, PumpThread.run, .{PumpThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.next_data_entered.load(.acquire) and waited < 2000) : (waited += 1) wake_loop.sleepMs(1);
    try std.testing.expect(harness.relay.next_data_entered.load(.acquire));
    const requested_wait_ms = harness.relay.next_data_timeout_ms.load(.acquire);
    try std.testing.expectEqual(@as(?u64, 1), harness.relay.wake_count.load(.acquire));
    cdp.test_monotonic_now_ms = 1;
    harness.relay.next_data_released.store(true, .release);
    pump_thread.join();

    try std.testing.expectEqual(@as(u64, 1), requested_wait_ms);
    const reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveReply;
    try std.testing.expect(reply.object.get("result") == null);
    try std.testing.expect(std.mem.indexOf(u8, reply.object.get("error").?.object.get("message").?.string, "Timed out") != null);
}

test "an explicit duplicate replay error is harmless after a hit and primary removal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-client\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-client\"]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const replies_before_remove = harness.frontend.count();

    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"Breakpoint for given location already exists.\"}}");
    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("result") != null);
    try std.testing.expect(reply.?.object.get("error") == null);
}

test "an unrelated replay error still fails removal after a hit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-client\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-client\"]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected after target paused\"}}");

    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("error") != null);
}

test "an over-budget late replay id is freed when alias tracking fails" {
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

    const oversized_id = try arena.allocator().alloc(u8, 4 * 1024 * 1024 + 128);
    @memset(oversized_id, 'x');
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"result\":{{\"breakpointId\":\"{s}\",\"locations\":[]}}}}", .{oversized_id});
    try harness.replyTo(1, reply);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    const recovery = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{});
    try std.testing.expectEqualStrings("Debugger.resume", recovery.value.object.get("method").?.string);
}

test "an over-budget initial breakpoint id is freed when alias tracking fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");

    const oversized_id = try arena.allocator().alloc(u8, 4 * 1024 * 1024 + 128);
    @memset(oversized_id, 'x');
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"result\":{{\"breakpointId\":\"{s}\",\"locations\":[]}}}}", .{oversized_id});
    try harness.replyTo(0, reply);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const recovery = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.resume", recovery.value.object.get("method").?.string);
}

const DisableBeforeReservedRemove = struct {
    bridge: *cdp.Bridge,
    triggered: bool = false,
    fn run(context: *anyopaque) void {
        const self: *DisableBeforeReservedRemove = @ptrCast(@alignCast(context));
        if (self.triggered) return;
        self.triggered = true;
        self.bridge.onMessage(1, "{\"id\":55,\"method\":\"Debugger.disable\"}");
    }
};

test "a failed disable cancelling a pending remove still releases reserved alias cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");

    var hook = DisableBeforeReservedRemove{ .bridge = harness.bridge };
    cdp.test_before_reserved_remove_hook_context = &hook;
    cdp.test_before_reserved_remove_hook = DisableBeforeReservedRemove.run;
    defer {
        cdp.test_before_reserved_remove_hook = null;
        cdp.test_before_reserved_remove_hook_context = null;
    }

    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay-new\",\"locations\":[]}}");
    const commands = try harness.relay.commands(arena.allocator());
    var disable_index: ?usize = null;
    var remove_new_index: ?usize = null;
    for (commands.items, 0..) |command, index| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        const method = parsed.value.object.get("method").?.string;
        if (std.mem.eql(u8, method, "Debugger.disable")) disable_index = index;
        if (std.mem.eql(u8, method, "Debugger.removeBreakpoint")) {
            if (std.mem.eql(u8, parsed.value.object.get("params").?.object.get("breakpointId").?.string, "bp-replay-new")) {
                remove_new_index = index;
            }
        }
    }
    try std.testing.expect(disable_index != null);
    try std.testing.expect(remove_new_index != null);
    try harness.replyTo(disable_index.?, "{\"error\":{\"code\":-32000,\"message\":\"disable rejected\"}}");
    try harness.replyTo(remove_new_index.?, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.url_breakpoints.items.len);
    try std.testing.expectEqual(@as(u32, 0), harness.bridge.url_breakpoints.items[0].remove_pending);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].cleanup_failed);
}

test "a deferred pause with unmapped id triggers recovery when replay fails after removal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-ghost\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-ghost\"]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay failed\"}}");

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "a deferred pause with unmapped id triggers recovery when concurrent direct set fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-url\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S\",\"lineNumber\":3}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-direct-ghost\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"S\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-direct-ghost\"]}}");

    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-url-replay\",\"locations\":[]}}");
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"direct set failed\"}}");

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "a URL breakpoint reply parse OOM recovers its waiting deferred pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-url-oom\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"S\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-url-oom\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    const commands = try harness.relay.commands(arena.allocator());
    const url_relay_id = relayIdForMethod(commands.items, arena.allocator(), "Debugger.setBreakpointByUrl") orelse return error.MissingUrlSet;
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{\"breakpointId\":\"bp-url-oom\",\"locations\":[]}}}}", .{url_relay_id});
    cdp.test_request_allocation_failure = .direct_set_reply_parse;
    defer cdp.test_request_allocation_failure = null;
    harness.bridge.deliver(reply);

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "Bridge.deinit destroys owned TransportFrontend without leaking" {
    var script_relay = FakeRelay{ .allocator = std.testing.allocator };
    defer script_relay.recorded.deinit(std.testing.allocator);
    var fake_frontend = FakeFrontend{ .allocator = std.testing.allocator };
    const owner = try std.testing.allocator.create(cdp.TransportFrontend);
    owner.* = .{ .transport = try transport.Transport.init(std.testing.allocator, 0) };
    const app = try std.testing.allocator.dupe(u8, "app");
    defer std.testing.allocator.free(app);
    const title = try std.testing.allocator.dupe(u8, "target");
    defer std.testing.allocator.free(title);
    const bridge = try cdp.Bridge.init(std.testing.allocator, script_relay.relay(), fake_frontend.frontend(), .{
        .application = app,
        .application_name = app,
        .page = 1,
        .title = title,
    });
    bridge.frontend_owner = owner;
    bridge.deinit();
}

test "callerSite frees script_id when function_name allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var frame_obj = std.json.ObjectMap{};
    var loc_obj = std.json.ObjectMap{};
    try loc_obj.put(std.testing.allocator, "scriptId", .{ .string = "S1" });
    defer loc_obj.deinit(std.testing.allocator);
    try loc_obj.put(std.testing.allocator, "lineNumber", .{ .integer = 4 });
    try frame_obj.put(std.testing.allocator, "location", .{ .object = loc_obj });
    defer frame_obj.deinit(std.testing.allocator);
    try frame_obj.put(std.testing.allocator, "functionName", .{ .string = "boom" });
    try std.testing.expectError(error.OutOfMemory, cdp.callerSite(failing.allocator(), .{ .object = frame_obj }));
}

test "non-breakpoint relay send failure clears pending state and replies with an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.relay.fail_all_sends = true;
    harness.bridge.onMessage(1, "{\"id\":88,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.pending.count());
    try std.testing.expect(harness.frontend.sent.items.len > 0);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 88), parsed.value.object.get("id").?.integer);
    try std.testing.expect(parsed.value.object.get("error") != null);
}

test "failed relay send on direct Debugger.removeBreakpoint preserves direct_breakpoint_ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"S1\",\"url\":\"direct.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":10,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"S1\",\"lineNumber\":1}}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-direct-keep\",\"actualLocation\":{\"scriptId\":\"S1\",\"lineNumber\":1,\"columnNumber\":0}}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.direct_breakpoint_ids.items.len);

    harness.relay.fail_all_sends = true;
    harness.bridge.onMessage(1, "{\"id\":11,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-direct-keep\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.pending.count());
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.direct_breakpoint_ids.items.len);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 11), parsed.value.object.get("id").?.integer);
    try std.testing.expect(parsed.value.object.get("error") != null);
}

test "removeUrlBreakpoint converts to direct error if url_breakpoints disappeared between register and lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":20,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"disappearing.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-vanished\",\"locations\":[]}}");

    const HookContext = struct {
        bridge: *cdp.Bridge,
        relay: *FakeRelay,
        fn run(raw: *anyopaque) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            ctx.bridge.freeUrlBreakpoint(ctx.bridge.url_breakpoints.orderedRemove(0));
            ctx.relay.fail_all_sends = true;
            cdp.test_before_remove_url_breakpoint_hook = null;
            cdp.test_before_remove_url_breakpoint_hook_context = null;
        }
    };
    var hook_ctx = HookContext{ .bridge = harness.bridge, .relay = harness.relay };
    cdp.test_before_remove_url_breakpoint_hook_context = &hook_ctx;
    cdp.test_before_remove_url_breakpoint_hook = HookContext.run;
    defer {
        cdp.test_before_remove_url_breakpoint_hook = null;
        cdp.test_before_remove_url_breakpoint_hook_context = null;
    }

    harness.bridge.onMessage(1, "{\"id\":21,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-vanished\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.pending.count());
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 21), parsed.value.object.get("id").?.integer);
    try std.testing.expect(parsed.value.object.get("error") != null);
}
