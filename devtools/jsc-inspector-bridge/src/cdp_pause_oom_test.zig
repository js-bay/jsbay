//! Owner-bound recovery, delivery, and OOM pause translation regression tests.

const std = @import("std");
const cdp = @import("cdp.zig");
const wir = @import("wir.zig");
const wake_loop = @import("wake_loop");
const transport = @import("inspector_transport");

const Allocator = std.mem.Allocator;

const DeferredOwnerTestFrontend = @import("cdp_owner_recovery_test.zig").DeferredOwnerTestFrontend;
const DeferredRecoveryTestRelay = @import("cdp_owner_recovery_test.zig").DeferredRecoveryTestRelay;
const PendingReplyGate = @import("cdp_owner_recovery_test.zig").PendingReplyGate;

test "a taken disable reply cannot clear events from a replacement session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    bridge.openSession(1);
    try bridge.pending.put(allocator, 41, .{
        .session = 1,
        .client_id = 77,
        .kind = .debugger_disable,
        .disable_generation = 1,
        .disable_cutoff_key = 1,
        .disable_event_cutoff = 0,
    });

    var gate = PendingReplyGate{};
    cdp.test_pending_reply_hook_context = &gate;
    cdp.test_pending_reply_hook = PendingReplyGate.block;
    defer {
        cdp.test_pending_reply_hook = null;
        cdp.test_pending_reply_hook_context = null;
        gate.released.store(true, .release);
    }
    const delivery = struct {
        fn run(bridge_ptr: *cdp.Bridge) void {
            bridge_ptr.deliver("{\"id\":41,\"result\":{}}");
        }
    };
    const thread = try std.Thread.spawn(.{}, delivery.run, .{&bridge});
    var waited: usize = 0;
    while (!gate.entered.load(.acquire) and waited < 2000) : (waited += 1) wake_loop.sleepMs(1);
    try std.testing.expect(gate.entered.load(.acquire));

    bridge.closeSession(1);
    bridge.openSession(2);
    try bridge.deferred_breakpoint_events.append(allocator, .{
        .owner = 2,
        .sequence = 1,
        .is_pause = true,
        .breakpoint_ids = try allocator.dupe(u8, "bp-new\x00"),
        .breakpoint_mappings = try allocator.dupe(u8, ""),
        .script_id = try allocator.dupe(u8, "8"),
        .script_url = try allocator.dupe(u8, "new.js"),
        .json = try allocator.dupe(u8, "{\"method\":\"Debugger.paused\",\"params\":{\"hitBreakpoints\":[\"bp-new\"]}}"),
    });
    bridge.deferred_breakpoint_event_count = 1;
    gate.released.store(true, .release);
    thread.join();

    try std.testing.expectEqual(@as(usize, 1), bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(transport.SessionId, 2), bridge.deferred_breakpoint_events.items[0].owner);
}

test "ordinary pause delivery recovers when alias canonicalization runs out of memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 1 });
    const alias = try allocator.dupe(u8, "relay-a");
    try bridge.url_breakpoints.append(allocator, .{
        .key = 1,
        .session = 1,
        .url = try allocator.dupe(u8, "late.js"),
        .is_regex = false,
        .params_json = try allocator.dupe(u8, "{}"),
        .canonical_id = try allocator.dupe(u8, "bp-client"),
        .aliases = .empty,
    });
    try bridge.url_breakpoints.items[0].aliases.append(allocator, alias);
    const raw = "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-a\"]}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});

    failing.fail_index = failing.alloc_index;
    bridge.deliverEvent(failing.allocator(), parsed.value.object, raw, 1);

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.sent_count);
    try std.testing.expectEqual(@as(usize, 1), relay_record.sent_data);
}

test "ordinary pause parsing out of memory recovers the session owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = failing.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 1 });
    const raw = "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}";

    failing.fail_index = failing.alloc_index;
    bridge.deliver(raw);

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(bridge.recovery != null or frontend_record.closed_count > 0);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.sent_count);
    if (bridge.recovery != null) try std.testing.expectEqual(@as(usize, 1), relay_record.sent_data);
}

test "nested pause text in an evaluate result does not recover the session on parse OOM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = failing.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 1 });
    const raw = "{\"id\":7,\"result\":{\"result\":{\"type\":\"object\",\"value\":{\"method\":\"Debugger.paused\",\"text\":\"{\\\"method\\\":\\\"Debugger.paused\\\"}\"}}}}";
    try std.testing.expect(!cdp.looksLikePausedEvent(raw));

    failing.fail_index = failing.alloc_index;
    bridge.deliver(raw);

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 0), relay_record.sent_data);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.closed_count);
}

test "pause OOM detection decodes top-level strings and rejects nested or truncated JSON" {
    try std.testing.expect(cdp.looksLikePausedEvent("{\"\\u006dethod\":\"Debugger.paused\"}"));
    try std.testing.expect(cdp.looksLikePausedEvent("{\"method\":\"Debugger.\\u0070aused\"}"));
    try std.testing.expect(!cdp.looksLikePausedEvent("{\"result\":{\"method\":\"Debugger.paused\"}}"));
    try std.testing.expect(!cdp.looksLikePausedEvent("{\"method\":\"Debugger.paused\""));
    try std.testing.expect(!cdp.looksLikePausedEvent("{\"method\":\"Debugger.paused\"} trailing"));
    try std.testing.expect(!cdp.looksLikePausedEvent("{\"method\":\"Debugger.paused\",}"));
    try std.testing.expect(!cdp.looksLikePausedEvent("{\"method\":\"Debugger.paused\",\"x\":oops}"));
}

test "ordinary pause serialization out of memory recovers the owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 1 });
    const raw = "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});

    failing.fail_index = failing.alloc_index;
    bridge.deliverEvent(failing.allocator(), parsed.value.object, raw, 1);

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.sent_count);
    try std.testing.expectEqual(@as(usize, 1), relay_record.sent_data);
}

test "breakpoint id canonicalization propagates allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = arena.allocator();
    var bridge = cdp.Bridge{
        .allocator = allocator,
        .relay = undefined,
        .target = undefined,
        .frontend = undefined,
    };
    const canonical = try allocator.dupe(u8, "bp-client");
    const alias = try allocator.dupe(u8, "bp-relay");
    try bridge.url_breakpoints.append(allocator, .{
        .key = 1,
        .session = 1,
        .url = try allocator.dupe(u8, "source.js"),
        .is_regex = false,
        .params_json = try allocator.dupe(u8, "{}"),
        .canonical_id = canonical,
        .aliases = .empty,
    });
    try bridge.url_breakpoints.items[0].aliases.append(allocator, alias);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-relay\"}}", .{});

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, cdp.postProcessEvent(&bridge, failing.allocator(), parsed.value.object, ""));
    try std.testing.expect(failing.has_induced_failure);
}
