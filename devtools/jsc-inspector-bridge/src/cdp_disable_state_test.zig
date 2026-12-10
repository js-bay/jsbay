//! CDP bridge unit tests.

const std = @import("std");
const cdp = @import("cdp.zig");
const plist = @import("plist.zig");
const zev = @import("zev");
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

test "an initial breakpoint error during a failed disable stays inactive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    const commands = try harness.relay.commands(arena.allocator());
    const initial = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    const initial_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"initial set failed\"}}}}", .{initial.value.object.get("id").?.integer});

    var reply_done = std.atomic.Value(bool).init(false);
    const FailureGate = struct {
        done: *std.atomic.Value(bool),
        fn wait(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var waited: usize = 0;
            while (!self.done.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var failure_gate = FailureGate{ .done = &reply_done };
    cdp.test_disable_write_failure_hook_context = &failure_gate;
    cdp.test_disable_write_failure_hook = FailureGate.wait;
    defer {
        cdp.test_disable_write_failure_hook = null;
        cdp.test_disable_write_failure_hook_context = null;
        harness.relay.disable_released.store(true, .release);
    }

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
        }
    };
    const ReplyThread = struct {
        bridge: *cdp.Bridge,
        reply: []const u8,
        done: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.bridge.deliver(self.reply);
            self.done.store(true, .release);
        }
    };

    harness.relay.fail_disable = true;
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    const reply_thread = try std.Thread.spawn(.{}, ReplyThread.run, .{ReplyThread{ .bridge = harness.bridge, .reply = initial_reply, .done = &reply_done }});
    waited = 0;
    var initial_settled = false;
    while (!initial_settled and waited < 2000) : (waited += 1) {
        harness.bridge.mutex.lock();
        initial_settled = harness.bridge.url_breakpoints.items[0].pending == 0;
        harness.bridge.mutex.unlock();
        if (!initial_settled) zev.sleepMilliseconds(1);
    }
    try std.testing.expect(initial_settled);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    reply_thread.join();

    try std.testing.expect(reply_done.load(.acquire));
    harness.bridge.mutex.lock();
    const breakpoint_count = harness.bridge.url_breakpoints.items.len;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), breakpoint_count);
}

test "a remove during disable still removes a replay alias before succeeding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 5), commands.items.len);
    const replay_alias_remove = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[4], .{});
    try std.testing.expectEqualStrings("Debugger.removeBreakpoint", replay_alias_remove.value.object.get("method").?.string);
    try std.testing.expectEqualStrings("bp-replay", replay_alias_remove.value.object.get("params").?.object.get("breakpointId").?.string);
    try harness.replyTo(4, "{\"result\":{}}");
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"disable failed\"}}");
    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 53)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("result") != null);
}

test "a script parsed during a failed disable is replayed after the write fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");

    var event_done = std.atomic.Value(bool).init(false);
    const FailureGate = struct {
        done: *std.atomic.Value(bool),
        fn wait(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var waited: usize = 0;
            while (!self.done.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var failure_gate = FailureGate{ .done = &event_done };
    cdp.test_disable_write_failure_hook_context = &failure_gate;
    cdp.test_disable_write_failure_hook = FailureGate.wait;
    defer {
        cdp.test_disable_write_failure_hook = null;
        cdp.test_disable_write_failure_hook_context = null;
        harness.relay.disable_released.store(true, .release);
    }

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
        }
    };
    const ScriptThread = struct {
        bridge: *cdp.Bridge,
        done: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
            self.done.store(true, .release);
        }
    };

    harness.relay.fail_disable = true;
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    const script_thread = try std.Thread.spawn(.{}, ScriptThread.run, .{ScriptThread{ .bridge = harness.bridge, .done = &event_done }});
    waited = 0;
    var script_recorded = false;
    while (!script_recorded and waited < 2000) : (waited += 1) {
        harness.bridge.mutex.lock();
        script_recorded = harness.bridge.scripts.contains("8");
        harness.bridge.mutex.unlock();
        if (!script_recorded) zev.sleepMilliseconds(1);
    }
    try std.testing.expect(script_recorded);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    script_thread.join();

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expect(event_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", replay.value.object.get("method").?.string);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].active);
}

test "a taken disable reply and the write commit produce the same final state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const ReplyGate = struct {
        entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn block(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered.store(true, .release);
            var waited: usize = 0;
            while (!self.released.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var reply_gate = ReplyGate{};
    cdp.test_pending_reply_hook_context = &reply_gate;
    cdp.test_pending_reply_hook = ReplyGate.block;
    defer {
        cdp.test_pending_reply_hook = null;
        cdp.test_pending_reply_hook_context = null;
        reply_gate.released.store(true, .release);
        harness.relay.disable_released.store(true, .release);
    }

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
        }
    };
    const ReplyThread = struct {
        bridge: *cdp.Bridge,
        reply: []const u8,
        fn run(self: @This()) void {
            self.bridge.deliver(self.reply);
        }
    };

    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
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
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"disable failed\"}}}}", .{relay_id});
    const reply_thread = try std.Thread.spawn(.{}, ReplyThread.run, .{ReplyThread{ .bridge = harness.bridge, .reply = reply }});
    waited = 0;
    while (!reply_gate.entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(reply_gate.entered.load(.acquire));

    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    reply_gate.released.store(true, .release);
    reply_thread.join();

    harness.bridge.mutex.lock();
    const breakpoint_count = harness.bridge.url_breakpoints.items.len;
    const active = if (breakpoint_count > 0) harness.bridge.url_breakpoints.items[0].active else false;
    const cleanup_failed = if (breakpoint_count > 0) harness.bridge.url_breakpoints.items[0].cleanup_failed else false;
    const write_pending = if (breakpoint_count > 0) harness.bridge.url_breakpoints.items[0].disable_write_pending else false;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 1), breakpoint_count);
    try std.testing.expect(!active);
    try std.testing.expect(cleanup_failed);
    try std.testing.expect(!write_pending);

    cdp.test_pending_reply_hook = null;
    cdp.test_pending_reply_hook_context = null;
    var after_commit = try Harness.create(arena.allocator());
    defer after_commit.deinit();
    after_commit.bridge.openSession(2);
    after_commit.bridge.onMessage(2, "{\"id\":61,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try after_commit.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    after_commit.bridge.onMessage(2, "{\"id\":62,\"method\":\"Debugger.disable\"}");
    try after_commit.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"disable failed\"}}");
    after_commit.bridge.mutex.lock();
    const after_commit_active = after_commit.bridge.url_breakpoints.items[0].active;
    const after_commit_cleanup_failed = after_commit.bridge.url_breakpoints.items[0].cleanup_failed;
    const after_commit_write_pending = after_commit.bridge.url_breakpoints.items[0].disable_write_pending;
    after_commit.bridge.mutex.unlock();
    try std.testing.expectEqual(active, after_commit_active);
    try std.testing.expectEqual(cleanup_failed, after_commit_cleanup_failed);
    try std.testing.expectEqual(write_pending, after_commit_write_pending);
}

test "Debugger.disable stops accepting removes before completing collected removals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"a.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-a-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"b.js\",\"lineNumber\":3}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":3,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    harness.frontend.reenter_bridge = harness.bridge;
    harness.frontend.reenter_payload = "{\"id\":55,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-b\"}}";

    try harness.replyTo(3, "{\"result\":{}}");
    const rejected = try harness.frontend.replyFor(arena.allocator(), 55);
    try std.testing.expect(rejected != null);
    try std.testing.expect(rejected.?.object.get("error") != null);
}

test "an inactive breakpoint replay without an id makes removal fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");

    const replies_before_remove = harness.frontend.count();
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(1, "{\"result\":null}");
    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("error") != null);
}

test "Debugger.disable with no result leaves breakpoint cleanup unconfirmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(1, "{\"result\":null}");

    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("error") != null);
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    const remove_reply = try harness.frontend.replyFor(arena.allocator(), 53);
    try std.testing.expect(remove_reply != null);
    try std.testing.expect(remove_reply.?.object.get("error") != null);
}

test "a delayed disable reply does not clear breakpoints created after its request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.enable\"}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":55,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"b.js\",\"lineNumber\":3}}");

    try harness.replyTo(1, "{\"result\":{}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(6, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"b.js\",\"endLine\":4}}");
    try harness.replyTo(5, "{\"result\":{}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 8), commands.items.len);
    const last = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[7], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", last.value.object.get("method").?.string);
}
