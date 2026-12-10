//! Strict and legacy WIR target matching, ambiguity, and malformed payload tests.

const std = @import("std");
const plist = @import("plist.zig");
const discovery = @import("wir_discovery.zig");
const match = @import("wir_discovery_match.zig");
const h = @import("wir_test_harness.zig");

const FakeEvent = h.FakeEvent;
const FakeRelay = h.FakeRelay;

test "strict discovery rejects duplicate JavaScript context names" {
    const info = plist.Value{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } },
        .{ .key = "WIRListingKey", .value = .{ .dict = &.{
            .{ .key = "1", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "shared" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } },
            } } },
            .{ .key = "2", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "shared" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } },
            } } },
        } } },
    } };
    try std.testing.expectError(error.AmbiguousTarget, match.findUniquePage(info, "PID:41", "shared"));
}

test "strict discovery selects one exact JavaScript context" {
    const info = plist.Value{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } },
        .{ .key = "WIRListingKey", .value = .{ .dict = &.{
            .{ .key = "1", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "shared" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } },
            } } },
            .{ .key = "2", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "other" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } },
            } } },
            .{ .key = "3", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "shared" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeWeb" } },
            } } },
        } } },
    } };
    const selected = (try match.findUniquePage(info, "PID:41", "shared")).?;
    try std.testing.expectEqual(@as(i64, 1), selected.page);
    try std.testing.expectEqualStrings("shared", selected.title);
}

test "strict discovery fails closed when one matching process has a malformed listing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{ try h.appRecord(allocator, "PID:41", "demo"), try h.appRecord(allocator, "PID:42", "demo") };
    const first_pages = [_]plist.Entry{try h.jsPage(allocator, "1", "shared")};
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try h.appSnapshot(allocator, &apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &first_pages }) },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:42", .{ .string = "malformed" }) },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try h.expectStrictFailure(&relay, error.DiscoveryFailed);
}

test "strict discovery rejects duplicate contexts across matching application processes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{ try h.appRecord(allocator, "PID:41", "demo"), try h.appRecord(allocator, "PID:42", "demo") };
    const first_pages = [_]plist.Entry{try h.jsPage(allocator, "1", "shared")};
    const second_pages = [_]plist.Entry{try h.jsPage(allocator, "2", "shared")};
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try h.appSnapshot(allocator, &apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &first_pages }) },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:42", .{ .dict = &second_pages }) },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try h.expectStrictFailure(&relay, error.AmbiguousTarget);
}

test "strict discovery rejects empty listings and listing timeouts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const empty_events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try h.appSnapshot(allocator, &apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &.{} }) },
    };
    var empty_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &empty_events };
    try h.expectStrictFailure(&empty_relay, error.NoTarget);

    const timeout_events = [_]FakeEvent{.{ .name = "_rpc_reportConnectedApplicationList:", .info = try h.appSnapshot(allocator, &apps) }};
    var timeout_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &timeout_events, .simulate_wait = true };
    try h.expectStrictFailure(&timeout_relay, error.DiscoveryTimeout);
}

test "strict discovery confirms the same target before attaching" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const pages = [_]plist.Entry{try h.jsPage(allocator, "1", "shared")};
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
    var target = try discovery.attachStrictWith(&relay, "demo", "shared", 100);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 1), target.page);
    try std.testing.expectEqual(@as(usize, 1), relay.attach_count);
}

test "strict discovery rejects a context replaced despite a repeated application snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const initial_pages = [_]plist.Entry{try h.jsPage(allocator, "1", "shared")};
    const replacement_pages = [_]plist.Entry{try h.jsPage(allocator, "2", "shared")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &initial_pages }) },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &replacement_pages }) },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try h.expectStrictFailure(&relay, error.DiscoveryFailed);
}

test "strict discovery rejects application changes during revalidation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const changed_apps = [_]plist.Entry{
        try h.appRecord(allocator, "PID:41", "demo"),
        try h.appRecord(allocator, "PID:42", "demo"),
    };
    const pages = [_]plist.Entry{try h.jsPage(allocator, "1", "shared")};
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try h.appSnapshot(allocator, &apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:41", .{ .dict = &pages }) },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try h.appSnapshot(allocator, &changed_apps) },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try h.expectStrictFailure(&relay, error.DiscoveryFailed);
}

test "strict discovery rejects missing and mismatched listing identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try h.appRecord(allocator, "PID:41", "demo")};
    const snapshot = try h.appSnapshot(allocator, &apps);
    const missing_identity = try allocator.alloc(plist.Entry, 1);
    missing_identity[0] = .{ .key = "WIRListingKey", .value = .{ .dict = &.{} } };
    const missing_listing = try allocator.alloc(plist.Entry, 1);
    missing_listing[0] = .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } };
    const scenarios = [_]plist.Value{
        .{ .dict = missing_identity },
        try h.listingInfo(allocator, "PID:42", .{ .string = "malformed" }),
        .{ .dict = missing_listing },
    };
    for (scenarios) |listing| {
        const events = [_]FakeEvent{
            .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
            .{ .name = "_rpc_applicationSentListing:", .info = listing },
        };
        var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
        try h.expectStrictFailure(&relay, error.DiscoveryFailed);
    }

    const unrelated_events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = try h.listingInfo(allocator, "PID:42", .{ .dict = &.{} }) },
    };
    var unrelated_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &unrelated_events };
    try h.expectStrictFailure(&unrelated_relay, error.DiscoveryTimeout);
}

test "snapshots reject empty or duplicate keys and validate negative target page ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const empty_key_app = plist.Entry{
        .key = "",
        .value = .{ .dict = &.{.{ .key = "WIRApplicationNameKey", .value = .{ .string = "demo" } }} },
    };
    try std.testing.expect(!match.isCompleteApplicationSnapshot(try h.appSnapshot(allocator, &.{empty_key_app})));

    const dup_apps = [_]plist.Entry{ try h.appRecord(allocator, "PID:41", "demo"), try h.appRecord(allocator, "PID:41", "demo") };
    try std.testing.expect(!match.isCompleteApplicationSnapshot(try h.appSnapshot(allocator, &dup_apps)));

    const negative_page_info = try h.listingInfo(allocator, "PID:41", .{ .dict = &.{
        try h.jsPage(allocator, "-1", "other"),
        try h.jsPage(allocator, "7", "shared"),
    } });
    try std.testing.expectError(error.DiscoveryFailed, match.findUniquePage(negative_page_info, "PID:41", "shared"));

    // Non-strict findPage requires a matching WIRApplicationIdentifierKey string.
    const wrong_app_listing = try h.listingInfo(allocator, "PID:99", .{ .dict = &.{try h.jsPage(allocator, "7", "shared")} });
    try std.testing.expect(match.findPage(wrong_app_listing, "PID:41", "shared") == null);
    const missing_app_listing = plist.Value{ .dict = &.{.{ .key = "WIRListingKey", .value = .{ .dict = &.{try h.jsPage(allocator, "7", "shared")} } }} };
    try std.testing.expect(match.findPage(missing_app_listing, "PID:41", "shared") == null);
}
