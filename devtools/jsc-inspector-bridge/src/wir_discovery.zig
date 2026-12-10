//! WIR target discovery and fail-closed strict revalidation state machine.

const std = @import("std");
const diagnostics = @import("wir_diagnostics.zig");
const client_mod = @import("wir_client.zig");
const match = @import("wir_discovery_match.zig");

const Client = client_mod.Client;
const Error = client_mod.Error;
const Message = client_mod.Message;
const Target = client_mod.Target;
const ApplicationCandidate = match.ApplicationCandidate;
const StrictSelection = match.StrictSelection;
const Page = match.Page;
const OwnedPage = struct { page: i64, title: []u8 };

const connected_apps_retry_interval_ms: u64 = 1_000;

pub fn attach(client: *Client, application_name: ?[]const u8, target_name: ?[]const u8, timeout_ms: u64) Error!Target {
    return attachWith(client, application_name, target_name, timeout_ms);
}

pub fn attachStrict(client: *Client, application_name: []const u8, target_name: []const u8, timeout_ms: u64) Error!Target {
    return attachStrictWithRetryInterval(client, application_name, target_name, timeout_ms, connected_apps_retry_interval_ms);
}

pub fn discoverStrict(client: *Client, application_name: []const u8, target_name: []const u8, timeout_ms: u64) Error!Target {
    return discoverStrictWithRetryInterval(client, application_name, target_name, timeout_ms, connected_apps_retry_interval_ms);
}

pub fn attachWith(client: anytype, application_name: ?[]const u8, target_name: ?[]const u8, timeout_ms: u64) Error!Target {
    try client.send("_rpc_reportIdentifier:", .{ .dict = &.{
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
    } });
    try client.send("_rpc_getConnectedApplications:", .{ .dict = &.{
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
    } });

    const deadline = deadlineFrom(client.nowMs(), timeout_ms);
    var candidates: std.ArrayListUnmanaged(ApplicationCandidate) = .empty;
    defer {
        for (candidates.items) |candidate| {
            client.allocator.free(candidate.id);
            client.allocator.free(candidate.name);
        }
        candidates.deinit(client.allocator);
    }

    while (candidates.items.len == 0) {
        if (client.isClosed()) return error.Closed;
        if (client.nowMs() >= deadline) return error.DiscoveryTimeout;
        var message = (try client.next(remaining(client, deadline))) orelse {
            return if (client.isClosed()) error.Closed else error.DiscoveryTimeout;
        };
        defer message.deinit(client.allocator);
        if (!std.mem.eql(u8, message.name, "_rpc_reportConnectedApplicationList:")) continue;
        try match.collectApplications(client.allocator, &candidates, message.info, application_name);
    }
    std.sort.pdq(ApplicationCandidate, candidates.items, {}, struct {
        fn newerFirst(_: void, a: ApplicationCandidate, b: ApplicationCandidate) bool {
            return match.processId(a.id) > match.processId(b.id);
        }
    }.newerFirst);

    for (candidates.items) |candidate| {
        try client.send("_rpc_forwardGetListing:", .{ .dict = &.{
            .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
            .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = candidate.id } },
        } });
        const candidate_deadline = @min(deadline, deadlineFrom(client.nowMs(), 1500));
        const found = (try waitForPage(client, candidate.id, target_name, candidate_deadline)) orelse {
            if (client.isClosed()) return error.Closed;
            continue;
        };
        errdefer client.allocator.free(found.title);
        const target_application = try client.allocator.dupe(u8, candidate.id);
        errdefer client.allocator.free(target_application);
        const target_application_name = try client.allocator.dupe(u8, candidate.name);
        errdefer client.allocator.free(target_application_name);
        const target = Target{
            .application = target_application,
            .application_name = target_application_name,
            .page = found.page,
            .title = found.title,
        };
        try client.connectFrontend(&target);
        return target;
    }
    return if (client.isClosed()) error.Closed else error.DiscoveryFailed;
}

pub fn attachStrictWith(client: anytype, application_name: []const u8, target_name: []const u8, timeout_ms: u64) Error!Target {
    return attachStrictWithRetryInterval(client, application_name, target_name, timeout_ms, connected_apps_retry_interval_ms);
}

pub fn attachStrictWithRetryInterval(client: anytype, application_name: []const u8, target_name: []const u8, timeout_ms: u64, retry_interval_ms: u64) Error!Target {
    var target = try discoverStrictWithRetryInterval(client, application_name, target_name, timeout_ms, retry_interval_ms);
    errdefer target.deinit(client.allocator);
    try client.connectFrontend(&target);
    return target;
}

pub fn discoverStrictWithRetryInterval(client: anytype, application_name: []const u8, target_name: []const u8, timeout_ms: u64, retry_interval_ms: u64) Error!Target {
    try client.send("_rpc_reportIdentifier:", .{ .dict = &.{
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
    } });
    const deadline = deadlineFrom(client.nowMs(), timeout_ms);
    const snapshot_started = client.nowMs();
    var saw_complete_snapshot = false;
    var initial: ?StrictSelection = null;
    var applications: std.ArrayListUnmanaged(ApplicationCandidate) = .empty;
    defer {
        for (applications.items) |candidate| {
            client.allocator.free(candidate.id);
            client.allocator.free(candidate.name);
        }
        applications.deinit(client.allocator);
    }
    while (initial == null) {
        const selection: ?StrictSelection = blk: {
            var app_snapshot = (try requestApplicationSnapshotWithRetry(client, deadline, snapshot_started, retry_interval_ms)) orelse {
                if (client.isClosed()) return error.Closed;
                return if (saw_complete_snapshot) error.NoTarget else error.DiscoveryTimeout;
            };
            defer app_snapshot.deinit(client.allocator);
            saw_complete_snapshot = true;
            diagnostics.diagnostic("_rpc_reportConnectedApplicationList:", "received", snapshot_started);

            for (applications.items) |candidate| {
                client.allocator.free(candidate.id);
                client.allocator.free(candidate.name);
            }
            applications.clearRetainingCapacity();

            try match.collectApplications(client.allocator, &applications, app_snapshot.info, application_name);
            if (applications.items.len == 0) break :blk null;
            break :blk try scanStrictTargets(client, applications.items, target_name, deadline);
        };
        if (selection) |found| {
            initial = found;
        } else if (!waitForDiscoveryRetry(client, deadline, retry_interval_ms)) {
            return if (client.isClosed()) error.Closed else error.NoTarget;
        }
    }
    const first = initial.?;

    client.clearDiscoveryFrames();
    try requestConnectedApplications(client);
    var refreshed_snapshot = (try waitForApplicationSnapshot(client, deadline)) orelse {
        return if (client.isClosed()) error.Closed else error.DiscoveryTimeout;
    };
    defer refreshed_snapshot.deinit(client.allocator);
    if (!try match.sameApplications(client.allocator, refreshed_snapshot.info, applications.items, application_name)) return error.DiscoveryFailed;

    const refreshed = (try scanStrictTargets(client, applications.items, target_name, deadline)) orelse return error.DiscoveryFailed;
    if (!match.sameTarget(first, refreshed)) return error.DiscoveryFailed;

    client.clearDiscoveryFrames();
    try requestConnectedApplications(client);
    var final_snapshot = (try waitForApplicationSnapshot(client, deadline)) orelse {
        return if (client.isClosed()) error.Closed else error.DiscoveryTimeout;
    };
    defer final_snapshot.deinit(client.allocator);
    if (!try match.sameApplications(client.allocator, final_snapshot.info, applications.items, application_name)) return error.DiscoveryFailed;

    const found = first;
    var application: ?[]u8 = try client.allocator.dupe(u8, found.app.id);
    errdefer if (application) |value| client.allocator.free(value);
    var application_name_copy: ?[]u8 = try client.allocator.dupe(u8, found.app.name);
    errdefer if (application_name_copy) |value| client.allocator.free(value);
    const target = Target{
        .application = application.?,
        .application_name = application_name_copy.?,
        .page = found.page,
        .title = try client.allocator.dupe(u8, target_name),
    };
    application = null;
    application_name_copy = null;
    return target;
}

fn requestConnectedApplications(client: anytype) Error!void {
    try client.send("_rpc_getConnectedApplications:", .{ .dict = &.{
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
    } });
}

fn scanStrictTargets(client: anytype, applications: []const ApplicationCandidate, target_name: []const u8, deadline: u64) Error!?StrictSelection {
    var selected: ?StrictSelection = null;
    for (applications) |candidate| {
        client.clearDiscoveryFrames();
        try client.send("_rpc_forwardGetListing:", .{ .dict = &.{
            .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
            .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = candidate.id } },
        } });
        var listing = (try waitForListing(client, candidate.id, deadline)) orelse {
            return if (client.isClosed()) error.Closed else error.DiscoveryTimeout;
        };
        defer listing.deinit(client.allocator);
        if (try match.findUniquePage(listing.info, candidate.id, target_name)) |page| {
            if (selected != null) return error.AmbiguousTarget;
            selected = .{ .app = candidate, .page = page.page };
        }
    }
    return selected;
}

fn waitForPage(client: anytype, application: []const u8, target_name: ?[]const u8, deadline: u64) Error!?OwnedPage {
    while (true) {
        if (client.nowMs() >= deadline) return null;
        var message = (try client.next(remaining(client, deadline))) orelse return null;
        defer message.deinit(client.allocator);
        if (!std.mem.eql(u8, message.name, "_rpc_applicationSentListing:")) continue;
        if (match.findPage(message.info, application, target_name)) |found| {
            return .{ .page = found.page, .title = try client.allocator.dupe(u8, found.title) };
        }
    }
}

fn waitForListing(client: anytype, application: []const u8, deadline: u64) Error!?Message {
    while (true) {
        if (client.nowMs() >= deadline) return null;
        var message = (try client.next(remaining(client, deadline))) orelse return null;
        if (!std.mem.eql(u8, message.name, "_rpc_applicationSentListing:")) {
            message.deinit(client.allocator);
            continue;
        }
        const listed_application = message.info.getString("WIRApplicationIdentifierKey") orelse {
            message.deinit(client.allocator);
            return if (client.isClosed()) error.Closed else error.DiscoveryFailed;
        };
        if (!std.mem.eql(u8, listed_application, application)) {
            if (match.isCompleteApplicationListing(message.info)) {
                message.deinit(client.allocator);
                continue;
            }
            message.deinit(client.allocator);
            return if (client.isClosed()) error.Closed else error.DiscoveryFailed;
        }
        return message;
    }
}

pub fn waitForApplicationSnapshot(client: anytype, deadline: u64) Error!?Message {
    return waitForApplicationSnapshotWithDiagnostic(client, deadline, null);
}

fn waitForInitialApplicationSnapshot(client: anytype, deadline: u64, diagnostic_started: u64) Error!?Message {
    return waitForApplicationSnapshotWithDiagnostic(client, deadline, diagnostic_started);
}

fn waitForApplicationSnapshotWithDiagnostic(client: anytype, deadline: u64, diagnostic_started: ?u64) Error!?Message {
    while (true) {
        if (client.nowMs() >= deadline) return null;
        var message = (try client.next(remaining(client, deadline))) orelse return null;
        if (diagnostic_started) |started_at| {
            diagnostics.diagnosticInbound(message.name, message.info.get("WIRApplicationDictionaryKey") != null, started_at);
        }
        if (!std.mem.eql(u8, message.name, "_rpc_reportConnectedApplicationList:")) {
            message.deinit(client.allocator);
            continue;
        }
        if (!match.isCompleteApplicationSnapshot(message.info)) {
            message.deinit(client.allocator);
            return if (client.isClosed()) error.Closed else error.DiscoveryFailed;
        }
        return message;
    }
}

fn requestApplicationSnapshotWithRetry(client: anytype, deadline: u64, diagnostic_started: u64, retry_interval_ms: u64) Error!?Message {
    while (true) {
        if (client.isClosed()) return null;
        if (client.nowMs() >= deadline) return null;
        client.clearDiscoveryFrames();
        try requestConnectedApplications(client);
        diagnostics.diagnostic("_rpc_getConnectedApplications:", "sent", diagnostic_started);
        const now = client.nowMs();
        if (now >= deadline) return null;
        const poll_deadline = @min(deadline, deadlineFrom(now, retry_interval_ms));
        if (try waitForInitialApplicationSnapshot(client, poll_deadline, diagnostic_started)) |snapshot| return snapshot;
        if (client.nowMs() >= deadline or client.isClosed()) return null;
    }
}

fn waitForDiscoveryRetry(client: anytype, deadline: u64, retry_interval_ms: u64) bool {
    if (client.isClosed()) return false;
    const now = client.nowMs();
    if (now >= deadline) return false;
    const wait_ms = @min(@max(retry_interval_ms, 1), deadline - now);
    if (!client.sleepRetry(wait_ms)) return false;
    return !client.isClosed() and client.nowMs() < deadline;
}

fn deadlineFrom(now_ms: u64, timeout_ms: u64) u64 {
    return std.math.add(u64, now_ms, timeout_ms) catch std.math.maxInt(u64);
}

fn remaining(client: anytype, deadline: u64) u64 {
    const now = client.nowMs();
    if (now >= deadline) return 1;
    return deadline - now;
}
