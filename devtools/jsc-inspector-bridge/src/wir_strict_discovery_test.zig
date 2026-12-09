//! Strict discovery retry, ordering, deadline, and discover-only tests.

const std = @import("std");
const plist = @import("plist.zig");
const discovery = @import("wir_discovery.zig");
const h = @import("wir_test_harness.zig");

const FakeEvent = h.FakeEvent;
const FakeRelay = h.FakeRelay;

test "strict discovery skips a complete asynchronous listing for another app" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const pages = [_]plist.Entry{try h.jsPage(allocator, "7", "shared")};
    const unrelated_pages = [_]plist.Entry{try h.jsPage(allocator, "99", "shared")};
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:99", .{ .dict = &unrelated_pages }), .asynchronous_after_selector = "_rpc_forwardGetListing:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true };
    var target = try discovery.attachStrictWith(&relay, "demo", "shared", 100);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
    try std.testing.expectEqual(@as(usize, 1), relay.attach_count);
}

test "strict discovery retries a missing initial snapshot and accepts a later response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const pages = [_]plist.Entry{try h.jsPage(allocator, "7", "shared")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:", .respond_after_selector_count = 2 },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true, .simulate_wait = true };
    var target = try discovery.attachStrictWithRetryInterval(&relay, "demo", "shared", 200, 5);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqual(@as(usize, 4), h.countSentSelector(&relay, "_rpc_getConnectedApplications:"));
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
}

test "strict discovery retries an empty application snapshot before returning no target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const no_apps = try h.appSnapshot(allocator, &.{});
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const pages = [_]plist.Entry{try h.jsPage(allocator, "7", "shared")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = no_apps, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true };
    var target = try discovery.attachStrictWithRetryInterval(&relay, "demo", "shared", 100, 1);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
    try std.testing.expectEqual(@as(usize, 1), relay.attach_count);
    try std.testing.expectEqual(@as(usize, 4), h.countSentSelector(&relay, "_rpc_getConnectedApplications:"));
}

test "strict discovery retries an empty target listing until the target appears" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const empty_listing = try h.listingInfo(allocator, "PID:41", .{ .dict = &.{} });
    const pages = [_]plist.Entry{try h.jsPage(allocator, "7", "shared")};
    const listing = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = empty_listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true };
    var target = try discovery.attachStrictWithRetryInterval(&relay, "demo", "shared", 100, 1);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
    try std.testing.expectEqual(@as(usize, 1), relay.attach_count);
    try std.testing.expectEqual(@as(usize, 4), h.countSentSelector(&relay, "_rpc_getConnectedApplications:"));
}

test "strict discovery times out without retrying an unanswered listing request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const pages = [_]plist.Entry{try h.jsPage(allocator, "7", "shared")};
    const listing = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .asynchronous_after_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41", .respond_after_selector_count = 2 },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true, .simulate_wait = true };
    if (discovery.attachStrictWithRetryInterval(&relay, "demo", "shared", 30, 5)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedStrictTimeout;
    } else |err| {
        try std.testing.expectEqual(error.DiscoveryTimeout, err);
    }
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    try std.testing.expectEqual(@as(usize, 1), h.countSentSelector(&relay, "_rpc_forwardGetListing:"));
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

test "strict discovery stops before querying a closed relay" {
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &.{}, .closed = true };
    try h.expectStrictFailure(&relay, error.Closed);
}

test "strict discovery rejects an invalid initial snapshot without retrying it" {
    const malformed = plist.Value{ .dict = &.{.{ .key = "WIRApplicationDictionaryKey", .value = .{ .string = "invalid" } }} };
    const events = [_]FakeEvent{.{ .name = "_rpc_reportConnectedApplicationList:", .info = malformed }};
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try h.expectStrictFailure(&relay, error.DiscoveryFailed);
    try std.testing.expectEqual(@as(usize, 2), relay.sent_count);
    try std.testing.expectEqual(@as(usize, 1), h.countSentSelector(&relay, "_rpc_getConnectedApplications:"));
}

test "strict snapshot wait stops when unrelated messages keep arriving" {
    const unrelated = FakeEvent{ .name = "_rpc_unrelated:", .info = .{ .dict = &.{} } };
    const events = [_]FakeEvent{unrelated};
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .repeat_last_event_count = 200 };
    const started = relay.nowMs();
    const snapshot = try discovery.waitForApplicationSnapshot(&relay, started + 10);
    if (snapshot) |value| {
        var message = value;
        message.deinit(relay.allocator);
        return error.UnexpectedSnapshot;
    }
    const elapsed = relay.nowMs() - started;
    try std.testing.expect(elapsed >= 8);
    try std.testing.expect(elapsed < 100);
    try std.testing.expect(relay.repeat_last_event_count > 0);
}

test "legacy discovery stops at its deadline while unrelated messages keep arriving" {
    const unrelated = FakeEvent{ .name = "_rpc_unrelated:", .info = .{ .dict = &.{} } };
    const events = [_]FakeEvent{unrelated};
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .repeat_last_event_count = 200 };
    const started = relay.nowMs();
    if (discovery.attachWith(&relay, null, null, 10)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedDiscoveryTimeout;
    } else |err| {
        try std.testing.expectEqual(error.DiscoveryTimeout, err);
    }
    const elapsed = relay.nowMs() - started;
    try std.testing.expect(elapsed < 100);
    try std.testing.expect(relay.repeat_last_event_count > 0);
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
}

test "strict discovery bounds initial snapshot retries by the overall deadline" {
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &.{}, .simulate_wait = true };
    const started = relay.nowMs();
    if (discovery.attachStrictWithRetryInterval(&relay, "demo", "shared", 25, 5)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedStrictFailure;
    } else |err| {
        try std.testing.expectEqual(error.DiscoveryTimeout, err);
    }
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    const elapsed = relay.nowMs() - started;
    try std.testing.expect(elapsed >= 20);
    try std.testing.expect(elapsed < 100);
    try std.testing.expect(h.countSentSelector(&relay, "_rpc_getConnectedApplications:") >= 2);
}

test "strict discovery sends exact ordered RPCs with the selected target identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{
        try h.appRecord(allocator, "PID:41", "demo"),
        try h.appRecord(allocator, "PID:42", "demo"),
    };
    const pages = [_]plist.Entry{try h.jsPage(allocator, "7", "shared")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const empty_listing = try h.listingInfo(allocator, "PID:41", .{ .dict = &.{} });
    const listing = try h.listingInfo(allocator, "PID:42", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = empty_listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:42" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = empty_listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:42" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true };
    var target = try discovery.attachStrictWith(&relay, "demo", "shared", 100);
    defer target.deinit(relay.allocator);

    try std.testing.expectEqual(@as(usize, 9), relay.sent_count);
    try h.expectSentRpc(&relay.sent[0], "_rpc_reportIdentifier:", 1 << 0, "test-connection", null, null);
    try h.expectSentRpc(&relay.sent[1], "_rpc_getConnectedApplications:", 1 << 0, "test-connection", null, null);
    try h.expectSentRpc(&relay.sent[2], "_rpc_forwardGetListing:", (1 << 0) | (1 << 1), "test-connection", "PID:41", null);
    try h.expectSentRpc(&relay.sent[3], "_rpc_forwardGetListing:", (1 << 0) | (1 << 1), "test-connection", "PID:42", null);
    try h.expectSentRpc(&relay.sent[4], "_rpc_getConnectedApplications:", 1 << 0, "test-connection", null, null);
    try h.expectSentRpc(&relay.sent[5], "_rpc_forwardGetListing:", (1 << 0) | (1 << 1), "test-connection", "PID:41", null);
    try h.expectSentRpc(&relay.sent[6], "_rpc_forwardGetListing:", (1 << 0) | (1 << 1), "test-connection", "PID:42", null);
    try h.expectSentRpc(&relay.sent[7], "_rpc_getConnectedApplications:", 1 << 0, "test-connection", null, null);
    try h.expectSentRpc(&relay.sent[8], "_rpc_forwardSocketSetup:", (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4), "test-connection", "PID:42", "test-sender");
    try std.testing.expectEqual(@as(i64, 7), relay.sent[8].page);
    try std.testing.expectEqual(@as(i64, 0), relay.sent[8].chunk_supported);
}

test "strict discovery returns the exact target without registering a frontend" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const pages = [_]plist.Entry{try h.jsPage(allocator, "7", "shared")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const listing = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = listing },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = listing },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    var target = try discovery.discoverStrictWithRetryInterval(&relay, "demo", "shared", 100, 1);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    try std.testing.expectEqual(@as(usize, 6), relay.sent_count);
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

test "strict discovery-only fails closed for no target, ambiguity, malformed data, and timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "other")};
    const no_target_events = [_]FakeEvent{.{ .name = "_rpc_reportConnectedApplicationList:", .info = try h.appSnapshot(allocator, &apps) }};
    var no_target_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &no_target_events };
    const no_target_started = no_target_relay.nowMs();
    try h.expectStrictDiscoveryFailure(&no_target_relay, error.NoTarget, 20);
    const no_target_elapsed = no_target_relay.nowMs() - no_target_started;
    try std.testing.expect(no_target_elapsed >= 15);
    try std.testing.expect(no_target_elapsed < 100);
    try std.testing.expect(h.countSentSelector(&no_target_relay, "_rpc_getConnectedApplications:") > 1);

    const matching_apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const duplicate_pages = [_]plist.Entry{ try h.jsPage(allocator, "1", "shared"), try h.jsPage(allocator, "2", "shared") };
    const ambiguous_events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try h.appSnapshot(allocator, &matching_apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &duplicate_pages }) },
    };
    var ambiguous_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &ambiguous_events };
    try h.expectStrictDiscoveryFailure(&ambiguous_relay, error.AmbiguousTarget, 20);

    const malformed_events = [_]FakeEvent{.{ .name = "_rpc_reportConnectedApplicationList:", .info = .{ .dict = &.{} } }};
    var malformed_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &malformed_events };
    try h.expectStrictDiscoveryFailure(&malformed_relay, error.DiscoveryFailed, 20);

    var timeout_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &.{}, .simulate_wait = true };
    try h.expectStrictDiscoveryFailure(&timeout_relay, error.DiscoveryTimeout, 20);
}

test "strict discovery reports Closed when relay disconnects after an empty snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const empty_apps = [_]plist.Entry{};
    const events = [_]FakeEvent{.{
        .name = "_rpc_reportConnectedApplicationList:",
        .info = try h.appSnapshot(allocator, &empty_apps),
        .close_on_consume = true,
    }};
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try h.expectStrictDiscoveryFailure(&relay, error.Closed, 50);
}

test "strict discovery and attachWith report Closed when relay disconnects before response" {
    var relay_before_snapshot = FakeRelay{ .allocator = std.testing.allocator, .events = &.{}, .close_after_send_count = 2 };
    try h.expectStrictDiscoveryFailure(&relay_before_snapshot, error.Closed, 50);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const events = [_]FakeEvent{.{
        .name = "_rpc_reportConnectedApplicationList:",
        .info = try h.appSnapshot(allocator, &apps),
        .close_on_consume = true,
    }};
    var attach_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try std.testing.expectError(error.Closed, discovery.attachWith(&attach_relay, "demo", null, 50));
}
