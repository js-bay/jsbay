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

test "a remove reply cannot complete while disable cancellation is pending" {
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
    const disable_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{relay_id});
    harness.bridge.deliver(disable_reply);
    try harness.replyTo(1, "{\"result\":{}} ");
    const early_remove_reply = try harness.frontend.replyFor(arena.allocator(), 52);

    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    try std.testing.expect(early_remove_reply == null);
    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("error") != null);
    harness.bridge.mutex.lock();
    const breakpoint_count = harness.bridge.url_breakpoints.items.len;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), breakpoint_count);
}

test "a remove fully replied during a failed disable completes after cancellation clears" {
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
    harness.relay.fail_disable = true;
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));
    try harness.replyTo(1, "{\"result\":{}} ");
    const early_remove_reply = try harness.frontend.replyFor(arena.allocator(), 52);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();

    try std.testing.expect(early_remove_reply == null);
    const settled = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveCompletion;
    try std.testing.expect(settled.object.get("result") != null);
}

test "a failed newer disable settles an earlier confirmed remove in either reply order" {
    const PendingIds = struct {
        fn forClient(bridge: *cdp.Bridge, client_id: i64) ?u64 {
            bridge.mutex.lock();
            defer bridge.mutex.unlock();
            var iterator = bridge.pending.iterator();
            while (iterator.next()) |entry| {
                if (entry.value_ptr.client_id == client_id and entry.value_ptr.kind == .debugger_disable) return entry.key_ptr.*;
            }
            return null;
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var early = try Harness.create(arena.allocator());
    defer early.deinit();
    early.bridge.openSession(1);
    early.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try early.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    early.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    early.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    early.relay.fail_disable = true;
    early.relay.hold_disable.store(true, .release);
    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.disable\"}");
        }
    };
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = early.bridge }});
    var waited: usize = 0;
    while (!early.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(early.relay.disable_entered.load(.acquire));
    const early_d1 = PendingIds.forClient(early.bridge, 52) orelse return error.MissingFirstDisablePending;
    const d1_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{early_d1});
    early.bridge.deliver(d1_reply);
    const early_remove_reply = try early.frontend.replyFor(arena.allocator(), 53);
    early.relay.disable_released.store(true, .release);
    disable_thread.join();
    try std.testing.expect(early_remove_reply == null);
    const settled_early = (try early.frontend.replyFor(arena.allocator(), 53)) orelse return error.MissingEarlyRemoveCompletion;
    try std.testing.expect(settled_early.object.get("result") != null);

    var late = try Harness.create(arena.allocator());
    defer late.deinit();
    late.bridge.openSession(2);
    late.bridge.onMessage(2, "{\"id\":61,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try late.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    late.bridge.onMessage(2, "{\"id\":62,\"method\":\"Debugger.disable\"}");
    late.bridge.onMessage(2, "{\"id\":63,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    const late_d1 = PendingIds.forClient(late.bridge, 62) orelse return error.MissingLateFirstDisablePending;
    late.relay.fail_disable = true;
    late.bridge.onMessage(2, "{\"id\":64,\"method\":\"Debugger.disable\"}");
    const late_d1_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{late_d1});
    late.bridge.deliver(late_d1_reply);
    const settled_late = (try late.frontend.replyFor(arena.allocator(), 63)) orelse return error.MissingLateRemoveCompletion;
    try std.testing.expect(settled_late.object.get("result") != null);
}

test "a failed debugger disable leaves an in flight remove transaction intact" {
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
    const replies_before_disable = harness.frontend.count();

    harness.relay.fail_disable = true;
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    harness.relay.fail_disable = false;
    try std.testing.expectEqual(replies_before_disable + 1, harness.frontend.count());
    const disable_reply = (try harness.frontend.replyFor(arena.allocator(), 53)) orelse return error.MissingDisableFailureReply;
    try std.testing.expect(disable_reply.object.get("error") != null);

    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_disable + 2, harness.frontend.count());
    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("result") != null);
}

test "a replay completing during a failed disable does not remove an active breakpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    const commands = try harness.relay.commands(arena.allocator());
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    const replay_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{\"breakpointId\":\"bp-replay\",\"locations\":[{{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}]}}}}", .{replay.value.object.get("id").?.integer});

    var replay_done = std.atomic.Value(bool).init(false);
    const FailureGate = struct {
        done: *std.atomic.Value(bool),

        fn wait(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var waited: usize = 0;
            while (!self.done.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var failure_gate = FailureGate{ .done = &replay_done };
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
    const ReplayThread = struct {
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

    const replay_thread = try std.Thread.spawn(.{}, ReplayThread.run, .{ReplayThread{ .bridge = harness.bridge, .reply = replay_reply, .done = &replay_done }});
    waited = 0;
    var replay_settled = false;
    while (!replay_settled and waited < 2000) : (waited += 1) {
        harness.bridge.mutex.lock();
        replay_settled = harness.bridge.url_breakpoints.items[0].pending == 0;
        harness.bridge.mutex.unlock();
        if (!replay_settled) zev.sleepMilliseconds(1);
    }
    try std.testing.expect(replay_settled);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    replay_thread.join();

    const commands_after = try harness.relay.commands(arena.allocator());
    try std.testing.expect(replay_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), commands_after.items.len);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].active);
    try std.testing.expectEqual(@as(u32, 0), harness.bridge.url_breakpoints.items[0].remove_pending);
}

test "an initial breakpoint reply during a failed disable keeps queued scripts for replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    const commands = try harness.relay.commands(arena.allocator());
    const initial = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    const initial_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{\"breakpointId\":\"bp-client\",\"locations\":[]}}}}", .{initial.value.object.get("id").?.integer});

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
        initial_settled = harness.bridge.url_breakpoints.items[0].pending == 0 and harness.bridge.url_breakpoints.items[0].ready;
        harness.bridge.mutex.unlock();
        if (!initial_settled) zev.sleepMilliseconds(1);
    }
    try std.testing.expect(initial_settled);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    reply_thread.join();

    const commands_after = try harness.relay.commands(arena.allocator());
    try std.testing.expect(reply_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), commands_after.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands_after.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", replay.value.object.get("method").?.string);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].active);
    try std.testing.expectEqual(@as(u32, 1), harness.bridge.url_breakpoints.items[0].pending);
}
