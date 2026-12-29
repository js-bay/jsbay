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

test "removeUrlBreakpoint returns conflict when pending entry disappears before lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":30,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"race.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-race\",\"locations\":[]}}");
    harness.bridge.onMessage(1, "{\"id\":31,\"method\":\"Debugger.disable\",\"params\":{}}");
    const cmds = try harness.relay.commands(arena.allocator());
    const disable_relay_id = relayIdForMethod(cmds.items, arena.allocator(), "Debugger.disable").?;
    harness.bridge.onMessage(1, "{\"id\":32,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-race\"}}");
    const sent_count_before_second_remove = harness.relay.countOf(.data);

    const HookContext = struct {
        bridge: *cdp.Bridge,
        disable_relay_id: u64,
        fn run(raw: *anyopaque) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            var msg_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "{{\"id\":{d},\"result\":{{}}}}", .{ctx.disable_relay_id}) catch unreachable;
            ctx.bridge.deliver(msg);
            cdp.test_before_remove_url_breakpoint_hook = null;
            cdp.test_before_remove_url_breakpoint_hook_context = null;
        }
    };
    var hook_ctx = HookContext{ .bridge = harness.bridge, .disable_relay_id = disable_relay_id };
    cdp.test_before_remove_url_breakpoint_hook_context = &hook_ctx;
    cdp.test_before_remove_url_breakpoint_hook = HookContext.run;
    defer {
        cdp.test_before_remove_url_breakpoint_hook = null;
        cdp.test_before_remove_url_breakpoint_hook_context = null;
    }

    harness.bridge.onMessage(1, "{\"id\":33,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-race\"}}");
    try std.testing.expectEqual(sent_count_before_second_remove, harness.relay.countOf(.data));
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 33), parsed.value.object.get("id").?.integer);
    try std.testing.expectEqual(@as(i64, -32000), parsed.value.object.get("error").?.object.get("code").?.integer);
}

test "handleInitialBreakpointReply marks breakpoint inactive when breakpointId is non-string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":40,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"nullid.js\",\"lineNumber\":1}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.url_breakpoints.items.len);
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":null,\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}
