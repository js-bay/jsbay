//! Deterministic WIR test fake relay and plist fixture builders.

const std = @import("std");
const plist = @import("plist.zig");
const client_mod = @import("wir_client.zig");
const discovery = @import("wir_discovery.zig");

const Allocator = std.mem.Allocator;
const Error = client_mod.Error;
const Message = client_mod.Message;
const Target = client_mod.Target;

pub const FakeEvent = struct {
    name: []const u8,
    info: plist.Value,
    respond_to_selector: ?[]const u8 = null,
    respond_to_application: ?[]const u8 = null,
    asynchronous_after_selector: ?[]const u8 = null,
    respond_after_selector_count: ?usize = null,
    close_on_consume: bool = false,
};

pub const FakeSent = struct {
    selector: []const u8,
    fields: u8 = 0,
    field_count: usize = 0,
    connection: [64]u8 = undefined,
    connection_len: usize = 0,
    application: [64]u8 = undefined,
    application_len: usize = 0,
    sender: [64]u8 = undefined,
    sender_len: usize = 0,
    page: i64 = 0,
    chunk_supported: i64 = 0,
};

pub const FakeRelay = struct {
    allocator: Allocator,
    connection_id: []const u8 = "test-connection",
    sender_id: []const u8 = "test-sender",
    events: []const FakeEvent,
    index: usize = 0,
    strict_request_responses: bool = false,
    last_response_sent_count: usize = 0,
    attach_count: usize = 0,
    sent: [256]FakeSent = undefined,
    sent_count: usize = 0,
    closed: bool = false,
    simulate_wait: bool = false,
    repeat_last_event_count: usize = 0,
    fake_now_ms: u64 = 1_000,
    close_after_send_count: ?usize = null,

    pub fn nowMs(self: *const FakeRelay) u64 {
        return self.fake_now_ms;
    }

    pub fn sleepRetry(self: *FakeRelay, wait_ms: u64) bool {
        if (self.closed) return false;
        self.fake_now_ms +|= wait_ms;
        return !self.closed;
    }

    pub fn clearDiscoveryFrames(_: *FakeRelay) void {}

    pub fn send(self: *FakeRelay, selector: []const u8, info: plist.Value) Error!void {
        if (self.closed) return error.Closed;
        if (self.sent_count == self.sent.len) return error.WriteFailed;
        var sent = FakeSent{ .selector = selector };
        const entries = switch (info) {
            .dict => |items| items,
            else => return error.WriteFailed,
        };
        for (entries) |entry| {
            sent.field_count += 1;
            if (std.mem.eql(u8, entry.key, "WIRConnectionIdentifierKey")) {
                sent.fields |= 1 << 0;
                sent.connection_len = try copySentString(&sent.connection, entry.value);
            } else if (std.mem.eql(u8, entry.key, "WIRApplicationIdentifierKey")) {
                sent.fields |= 1 << 1;
                sent.application_len = try copySentString(&sent.application, entry.value);
            } else if (std.mem.eql(u8, entry.key, "WIRSenderKey")) {
                sent.fields |= 1 << 2;
                sent.sender_len = try copySentString(&sent.sender, entry.value);
            } else if (std.mem.eql(u8, entry.key, "WIRPageIdentifierKey")) {
                sent.fields |= 1 << 3;
                sent.page = switch (entry.value) {
                    .integer => |value| value,
                    else => return error.WriteFailed,
                };
            } else if (std.mem.eql(u8, entry.key, "WIRMessageDataTypeChunkSupportedKey")) {
                sent.fields |= 1 << 4;
                sent.chunk_supported = switch (entry.value) {
                    .integer => |value| value,
                    else => return error.WriteFailed,
                };
            } else {
                return error.WriteFailed;
            }
        }
        self.sent[self.sent_count] = sent;
        self.sent_count += 1;
        if (self.close_after_send_count) |limit| {
            if (self.sent_count >= limit) self.closed = true;
        }
    }

    fn copySentString(buffer: *[64]u8, value: plist.Value) Error!usize {
        const string = switch (value) {
            .string => |text| text,
            else => return error.WriteFailed,
        };
        if (string.len > buffer.len) return error.WriteFailed;
        @memcpy(buffer[0..string.len], string);
        return string.len;
    }

    pub fn next(self: *FakeRelay, timeout_ms: ?u64) Error!?Message {
        if (self.closed) return null;
        if (self.index == self.events.len) {
            if (self.repeat_last_event_count > 0 and self.events.len > 0) {
                self.repeat_last_event_count -= 1;
                self.fake_now_ms +|= 1;
                return @as(?Message, try self.createMessage(self.events[self.events.len - 1]));
            }
            if (self.simulate_wait) if (timeout_ms) |timeout| {
                self.fake_now_ms +|= timeout;
            };
            return null;
        }
        const event = self.events[self.index];
        if (self.strict_request_responses) {
            const expected_selector = event.respond_to_selector orelse event.asynchronous_after_selector orelse return null;
            var request_received = false;
            for (self.sent[self.last_response_sent_count..self.sent_count]) |sent| {
                if (!std.mem.eql(u8, sent.selector, expected_selector)) continue;
                if (!std.mem.eql(u8, sent.connection[0..sent.connection_len], self.connection_id)) continue;
                if (event.respond_to_application) |application| {
                    if (!std.mem.eql(u8, sent.application[0..sent.application_len], application)) continue;
                }
                request_received = true;
                break;
            }
            if (!request_received) return null;
            if (event.respond_after_selector_count) |required_count| {
                var selector_count: usize = 0;
                for (self.sent[0..self.sent_count]) |sent| {
                    if (std.mem.eql(u8, sent.selector, expected_selector)) selector_count += 1;
                }
                if (selector_count < required_count) {
                    if (self.simulate_wait) if (timeout_ms) |timeout| {
                        self.fake_now_ms +|= timeout;
                    };
                    return null;
                }
            }
            if (event.asynchronous_after_selector == null) self.last_response_sent_count = self.sent_count;
        }
        self.index += 1;
        if (event.close_on_consume) self.closed = true;
        return @as(?Message, try self.createMessage(event));
    }

    fn createMessage(self: *FakeRelay, event: FakeEvent) Error!Message {
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(self.allocator);
        return .{ .name = event.name, .info = event.info, .arena = arena };
    }

    pub fn isClosed(self: *FakeRelay) bool {
        return self.closed;
    }

    pub fn connectFrontend(self: *FakeRelay, target: *const Target) Error!void {
        try client_mod.sendSocketSetup(self, target);
        self.attach_count += 1;
    }
};

pub fn appRecord(allocator: Allocator, id: []const u8, name: []const u8) !plist.Entry {
    const metadata = try allocator.alloc(plist.Entry, 2);
    metadata[0] = .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = id } };
    metadata[1] = .{ .key = "WIRApplicationNameKey", .value = .{ .string = name } };
    return .{ .key = id, .value = .{ .dict = metadata } };
}

pub fn countSentSelector(relay: *const FakeRelay, selector: []const u8) usize {
    var count: usize = 0;
    for (relay.sent[0..relay.sent_count]) |sent| {
        if (std.mem.eql(u8, sent.selector, selector)) count += 1;
    }
    return count;
}

pub fn appSnapshot(allocator: Allocator, entries: []const plist.Entry) !plist.Value {
    const wrapper = try allocator.alloc(plist.Entry, 1);
    wrapper[0] = .{ .key = "WIRApplicationDictionaryKey", .value = .{ .dict = entries } };
    return .{ .dict = wrapper };
}

pub fn listingInfo(allocator: Allocator, application: []const u8, listing: plist.Value) !plist.Value {
    const entries = try allocator.alloc(plist.Entry, 2);
    entries[0] = .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = application } };
    entries[1] = .{ .key = "WIRListingKey", .value = listing };
    return .{ .dict = entries };
}

pub fn jsPage(allocator: Allocator, id: []const u8, title: []const u8) !plist.Entry {
    const metadata = try allocator.alloc(plist.Entry, 2);
    metadata[0] = .{ .key = "WIRTitleKey", .value = .{ .string = title } };
    metadata[1] = .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } };
    return .{ .key = id, .value = .{ .dict = metadata } };
}

pub fn expectStrictFailure(relay: *FakeRelay, expected: anyerror) !void {
    relay.simulate_wait = true;
    if (discovery.attachStrictWithRetryInterval(relay, "demo", "shared", 100, 5)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedStrictFailure;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

pub fn expectStrictDiscoveryFailure(relay: *FakeRelay, expected: anyerror, timeout_ms: u64) !void {
    relay.simulate_wait = true;
    if (discovery.discoverStrictWithRetryInterval(relay, "demo", "shared", timeout_ms, 5)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedStrictFailure;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

pub fn expectSentRpc(sent: *const FakeSent, selector: []const u8, fields: u8, connection: []const u8, application: ?[]const u8, sender: ?[]const u8) !void {
    try std.testing.expectEqualStrings(selector, sent.selector);
    try std.testing.expectEqual(fields, sent.fields);
    try std.testing.expectEqual(@as(usize, @popCount(fields)), sent.field_count);
    try std.testing.expectEqualStrings(connection, sent.connection[0..sent.connection_len]);
    if (application) |value| try std.testing.expectEqualStrings(value, sent.application[0..sent.application_len]);
    if (sender) |value| try std.testing.expectEqualStrings(value, sent.sender[0..sent.sender_len]);
}
