//! Snapshot validation, candidate collection, and strict page matching for WIR discovery.

const std = @import("std");
const plist = @import("plist.zig");
const client_mod = @import("wir_client.zig");
const wir = @import("wir.zig");

const Allocator = std.mem.Allocator;
const Error = client_mod.Error;

pub const ApplicationCandidate = struct { id: []u8, name: []u8 };
pub const StrictSelection = struct { app: ApplicationCandidate, page: i64 };
pub const Page = struct { page: i64, title: []const u8 };

pub fn collectApplications(allocator: Allocator, candidates: *std.ArrayListUnmanaged(ApplicationCandidate), info: plist.Value, wanted: ?[]const u8) Error!void {
    const dictionary = info.get("WIRApplicationDictionaryKey") orelse return;
    const entries = switch (dictionary) {
        .dict => |items| items,
        else => return,
    };
    for (entries) |entry| {
        if (entry.key.len == 0) continue;
        const name = entry.value.getString("WIRApplicationNameKey") orelse continue;
        if (wir.trace_enabled) std.debug.print("[trace] relay application id={s} name={s}\n", .{ entry.key, name });
        if (wanted) |match| {
            if (!std.mem.eql(u8, name, match)) continue;
        }
        const id = try allocator.dupe(u8, entry.key);
        errdefer allocator.free(id);
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        try candidates.append(allocator, .{ .id = id, .name = name_copy });
    }
}

pub fn isCompleteApplicationSnapshot(info: plist.Value) bool {
    const dictionary = info.get("WIRApplicationDictionaryKey") orelse return false;
    const entries = switch (dictionary) {
        .dict => |items| items,
        else => return false,
    };
    for (entries, 0..) |entry, i| {
        if (entry.key.len == 0) return false;
        const app_id = entry.value.getString("WIRApplicationIdentifierKey") orelse return false;
        if (!std.mem.eql(u8, app_id, entry.key)) return false;
        if (entry.value.getString("WIRApplicationNameKey") == null) return false;
        for (entries[0..i]) |previous| {
            if (std.mem.eql(u8, previous.key, entry.key)) return false;
        }
    }
    return true;
}

pub fn sameTarget(left: StrictSelection, right: StrictSelection) bool {
    return left.page == right.page and
        std.mem.eql(u8, left.app.id, right.app.id) and
        std.mem.eql(u8, left.app.name, right.app.name);
}

pub fn sameApplications(allocator: Allocator, info: plist.Value, expected: []const ApplicationCandidate, wanted: []const u8) Error!bool {
    if (!isCompleteApplicationSnapshot(info)) return false;
    var actual: std.ArrayListUnmanaged(ApplicationCandidate) = .empty;
    defer {
        for (actual.items) |candidate| {
            allocator.free(candidate.id);
            allocator.free(candidate.name);
        }
        actual.deinit(allocator);
    }
    try collectApplications(allocator, &actual, info, wanted);
    if (actual.items.len != expected.len) return false;
    const matched = try allocator.alloc(bool, actual.items.len);
    defer allocator.free(matched);
    @memset(matched, false);
    for (expected) |candidate| {
        var found = false;
        for (actual.items, 0..) |item, i| {
            if (matched[i]) continue;
            if (std.mem.eql(u8, item.id, candidate.id) and std.mem.eql(u8, item.name, candidate.name)) {
                matched[i] = true;
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

pub fn isCompleteApplicationListing(info: plist.Value) bool {
    const application = info.getString("WIRApplicationIdentifierKey") orelse return false;
    if (application.len == 0) return false;
    const listing = info.get("WIRListingKey") orelse return false;
    const entries = switch (listing) {
        .dict => |items| items,
        else => return false,
    };
    for (entries) |entry| {
        const kind = entry.value.getString("WIRTypeKey") orelse return false;
        if (!std.mem.eql(u8, kind, "WIRTypeJavaScript")) continue;
        if (entry.value.getString("WIRTitleKey") == null) return false;
        const page = std.fmt.parseInt(i64, entry.key, 10) catch return false;
        if (page < 0) return false;
    }
    return true;
}

pub fn findPage(info: plist.Value, application: []const u8, wanted: ?[]const u8) ?Page {
    const listed = info.getString("WIRApplicationIdentifierKey") orelse return null;
    if (!std.mem.eql(u8, listed, application)) return null;
    const listing = info.get("WIRListingKey") orelse return null;
    switch (listing) {
        .dict => |entries| for (entries) |entry| {
            const title = entry.value.getString("WIRTitleKey") orelse "";
            const kind = entry.value.getString("WIRTypeKey") orelse "";
            if (!std.mem.eql(u8, kind, "WIRTypeJavaScript")) continue;
            if (wanted != null and !std.mem.eql(u8, title, wanted.?)) continue;
            const page = std.fmt.parseInt(i64, entry.key, 10) catch continue;
            return .{ .page = page, .title = title };
        },
        else => {},
    }
    return null;
}

pub fn findUniquePage(info: plist.Value, application: []const u8, wanted: []const u8) Error!?Page {
    if (!std.mem.eql(u8, info.getString("WIRApplicationIdentifierKey") orelse return error.DiscoveryFailed, application)) return error.DiscoveryFailed;
    const listing = info.get("WIRListingKey") orelse return error.DiscoveryFailed;
    const entries = switch (listing) {
        .dict => |items| items,
        else => return error.DiscoveryFailed,
    };
    var found: ?Page = null;
    for (entries) |entry| {
        const kind = entry.value.getString("WIRTypeKey") orelse return error.DiscoveryFailed;
        if (!std.mem.eql(u8, kind, "WIRTypeJavaScript")) continue;
        const title = entry.value.getString("WIRTitleKey") orelse return error.DiscoveryFailed;
        const page = std.fmt.parseInt(i64, entry.key, 10) catch return error.DiscoveryFailed;
        if (page < 0) return error.DiscoveryFailed;
        if (!std.mem.eql(u8, title, wanted)) continue;
        if (found != null) return error.AmbiguousTarget;
        found = .{ .page = page, .title = title };
    }
    return found;
}

pub fn processId(application: []const u8) u64 {
    const colon = std.mem.lastIndexOfScalar(u8, application, ':') orelse return 0;
    return std.fmt.parseInt(u64, application[colon + 1 ..], 10) catch 0;
}
