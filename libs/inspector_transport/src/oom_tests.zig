//! Allocation-failure coverage for transport construction and discovery-target replacement.

const std = @import("std");
const testing = std.testing;
const transport = @import("inspector_transport");

test "Transport.initWithOptions releases every partial allocation failure" {
    const Sweep = struct {
        runs: usize = 0,
        completed: usize = 0,

        fn exercise(allocator: std.mem.Allocator, self: *@This()) !void {
            self.runs += 1;
            const instance = try transport.Transport.initWithOptions(allocator, 0, .{});
            instance.deinit();
            self.completed += 1;
        }
    };
    var sweep = Sweep{};
    try testing.checkAllAllocationFailures(testing.allocator, Sweep.exercise, .{&sweep});
    try testing.expect(sweep.runs >= 2);
    try testing.expect(sweep.completed >= 1);
}

// `setDiscoveryTarget` cannot report failure, so it is swept by hand: whichever copy fails, the whole previous target must stay in place and nothing may leak.
test "setDiscoveryTarget keeps the previous target when any copy fails" {
    const previous: transport.DiscoveryTarget = .{ .title = "previous-title", .kind = "previous-kind", .url = "previous-url", .id = "previous-id" };
    const replacement: transport.DiscoveryTarget = .{ .title = "replacement-title", .kind = "replacement-kind", .url = "replacement-url", .id = "replacement-id" };
    var failures: usize = 0;
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        const instance = try transport.Transport.initWithOptions(testing.allocator, 0, .{});
        defer instance.deinit();
        instance.setDiscoveryTarget(previous);
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        instance.allocator = failing.allocator();
        instance.setDiscoveryTarget(replacement);
        instance.allocator = testing.allocator;
        if (failing.has_induced_failure) {
            failures += 1;
            try testing.expectEqualStrings(previous.title, instance.target_title);
            try testing.expectEqualStrings(previous.kind, instance.target_kind);
            try testing.expectEqualStrings(previous.url, instance.target_url);
            try testing.expectEqualStrings(previous.id, instance.target_id);
        } else {
            try testing.expectEqualStrings(replacement.title, instance.target_title);
            try testing.expectEqualStrings(replacement.kind, instance.target_kind);
            try testing.expectEqualStrings(replacement.url, instance.target_url);
            try testing.expectEqualStrings(replacement.id, instance.target_id);
            break;
        }
    } else return error.SweepDidNotComplete;
    // One failure point per copied field.
    try testing.expectEqual(@as(usize, 4), failures);
}
