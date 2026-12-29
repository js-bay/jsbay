//! Shared CDP bridge test harness and fake frontend recorder.

const std = @import("std");
const cdp = @import("cdp.zig");
const wir = @import("wir.zig");
const wake_loop = @import("wake_loop");
const transport = @import("inspector_transport");
const relay_mod = @import("cdp_test_fake_relay.zig");

const Allocator = std.mem.Allocator;
pub const FailOnceAllocator = relay_mod.FailOnceAllocator;
pub const Recorded = relay_mod.Recorded;
pub const FakeRelay = relay_mod.FakeRelay;

pub const Outgoing = struct {
    session: transport.SessionId,
    json: []u8,
    did_close_count: usize,
};

/// Stands in for the loopback CDP transport and records the messages the bridge sends to a client.
pub const FakeFrontend = struct {
    allocator: Allocator,
    mutex: wake_loop.Mutex = .{},
    sent: std.ArrayListUnmanaged(Outgoing) = .empty,
    closed: std.ArrayListUnmanaged(transport.SessionId) = .empty,
    relay: ?*FakeRelay = null,
    fail_paused: bool = false,
    reenter_bridge: ?*cdp.Bridge = null,
    reenter_payload: ?[]const u8 = null,
    capture_allocation_failures: bool = false,
    allocation_failure_message: [256]u8 = undefined,
    allocation_failure_message_len: usize = 0,
    hold_send_id: ?i64 = null,
    send_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    send_released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn sendText(ctx: *anyopaque, session: transport.SessionId, text: []const u8) bool {
        const self: *FakeFrontend = @ptrCast(@alignCast(ctx));
        if (self.hold_send_id) |id| {
            var needle_buffer: [32]u8 = undefined;
            const needle = std.fmt.bufPrint(&needle_buffer, "\"id\":{d}", .{id}) catch unreachable;
            if (std.mem.indexOf(u8, text, needle) != null) {
                self.send_entered.store(true, .release);
                while (!self.send_released.load(.acquire)) wake_loop.sleepMs(1);
            }
        }
        if (self.fail_paused and std.mem.indexOf(u8, text, "\"method\":\"Debugger.paused\"") != null) {
            self.fail_paused = false;
            return false;
        }
        if (self.reenter_payload) |payload| {
            self.reenter_payload = null;
            self.reenter_bridge.?.onMessage(session, payload);
        }
        const copy = self.allocator.dupe(u8, text) catch {
            if (!self.capture_allocation_failures or text.len > self.allocation_failure_message.len) return false;
            self.mutex.lock();
            @memcpy(self.allocation_failure_message[0..text.len], text);
            self.allocation_failure_message_len = text.len;
            self.mutex.unlock();
            return true;
        };
        self.mutex.lock();
        defer self.mutex.unlock();
        self.sent.append(self.allocator, .{
            .session = session,
            .json = copy,
            .did_close_count = if (self.relay) |relay| relay.countOf(.did_close) else 0,
        }) catch {
            self.allocator.free(copy);
            return false;
        };
        return true;
    }

    fn closeSession(ctx: *anyopaque, session: transport.SessionId) void {
        const self: *FakeFrontend = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.closed.append(self.allocator, session) catch {};
    }

    fn boundPort(ctx: *anyopaque) u16 {
        _ = ctx;
        return 0;
    }

    pub fn frontend(self: *FakeFrontend) cdp.Frontend {
        return .{ .ctx = self, .vtable = &.{
            .sendText = sendText,
            .closeSession = closeSession,
            .boundPort = boundPort,
        } };
    }

    pub fn count(self: *FakeFrontend) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sent.items.len;
    }

    /// Every message the bridge sent to the client, parsed far enough to compare ids.
    pub fn replyIds(self: *FakeFrontend, allocator: Allocator) ![]std.json.Value {
        self.mutex.lock();
        defer self.mutex.unlock();
        var ids: std.ArrayListUnmanaged(std.json.Value) = .empty;
        for (self.sent.items) |entry| {
            var parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.json, .{}) catch continue;
            if (parsed.value != .object) continue;
            if (parsed.value.object.get("method") != null) continue;
            const id = parsed.value.object.get("id") orelse continue;
            try ids.append(allocator, id);
        }
        return try ids.toOwnedSlice(allocator);
    }

    pub fn replyFor(self: *FakeFrontend, allocator: Allocator, id: i64) !?std.json.Value {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sent.items) |entry| {
            var parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.json, .{}) catch continue;
            if (parsed.value != .object) continue;
            if (parsed.value.object.get("method") != null) continue;
            const raw = parsed.value.object.get("id") orelse continue;
            if (raw != .integer or raw.integer != id) continue;
            return parsed.value;
        }
        return null;
    }

    pub fn deinit(self: *FakeFrontend) void {
        for (self.sent.items) |entry| self.allocator.free(entry.json);
        self.sent.deinit(self.allocator);
        self.closed.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn didCloseCountAtReply(self: *FakeFrontend, id: i64) ?usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sent.items) |entry| {
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, entry.json, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object or parsed.value.object.get("method") != null) continue;
            const raw = parsed.value.object.get("id") orelse continue;
            if (raw == .integer and raw.integer == id) return entry.did_close_count;
        }
        return null;
    }

    /// Sessions the bridge asked the transport to close.
    pub fn closedIds(self: *FakeFrontend, allocator: Allocator) ![]transport.SessionId {
        self.mutex.lock();
        defer self.mutex.unlock();
        return allocator.dupe(transport.SessionId, self.closed.items);
    }
};

pub fn countPausedEvents(sent: []const Outgoing, allocator: Allocator) usize {
    var count: usize = 0;
    for (sent) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method == .string and std.mem.eql(u8, method.string, "Debugger.paused")) count += 1;
    }
    return count;
}

pub fn pausedEventJson(sent: []const Outgoing, allocator: Allocator) ?[]const u8 {
    for (sent) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method == .string and std.mem.eql(u8, method.string, "Debugger.paused")) return entry.json;
    }
    return null;
}

pub fn relayIdForMethod(commands: []const []const u8, allocator: Allocator, expected_method: []const u8) ?u64 {
    for (commands) |command| {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, command, .{}) catch continue;
        if (parsed.value != .object) continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, expected_method)) continue;
        const id = parsed.value.object.get("id") orelse continue;
        if (id == .integer and id.integer >= 0) return @intCast(id.integer);
    }
    return null;
}

pub const Harness = struct {
    /// Scaffolding allocator for parsed replies. The bridge, the relay, and the frontend own memory that a real run would free, so they use the checking allocator and report a leak at the end of the test.
    allocator: Allocator,
    durable: Allocator,
    relay: *FakeRelay,
    frontend: *FakeFrontend,
    bridge: *cdp.Bridge,

    pub fn create(allocator: Allocator) !Harness {
        return createWithDurable(allocator, std.testing.allocator);
    }

    pub fn createWithDurable(allocator: Allocator, durable: Allocator) !Harness {
        const relay = try durable.create(FakeRelay);
        errdefer durable.destroy(relay);
        relay.* = .{ .allocator = durable };
        const frontend = try durable.create(FakeFrontend);
        errdefer durable.destroy(frontend);
        frontend.* = .{ .allocator = durable, .relay = relay };
        const target = wir.Target{
            .application = try durable.dupe(u8, "PID:1"),
            .application_name = try durable.dupe(u8, "test-demo"),
            .page = 1,
            .title = try durable.dupe(u8, "JSContext"),
        };
        const bridge = try cdp.Bridge.init(durable, relay.relay(), frontend.frontend(), target);
        return .{ .allocator = allocator, .durable = durable, .relay = relay, .frontend = frontend, .bridge = bridge };
    }

    pub fn deinit(self: *Harness) void {
        const target = self.bridge.target;
        self.bridge.deinit();
        self.durable.free(target.application);
        self.durable.free(target.application_name);
        self.durable.free(target.title);
        self.frontend.deinit();
        self.relay.deinit();
    }

    pub fn sessionCount(self: *Harness) usize {
        self.bridge.mutex.lock();
        defer self.bridge.mutex.unlock();
        return self.bridge.sessions.items.len;
    }

    pub fn pendingCount(self: *Harness) usize {
        self.bridge.mutex.lock();
        defer self.bridge.mutex.unlock();
        return self.bridge.pending.count();
    }

    pub fn mergeCount(self: *Harness) usize {
        self.bridge.mutex.lock();
        defer self.bridge.mutex.unlock();
        return self.bridge.merges.count();
    }

    /// Relays the reply a real target would send for the nth forwarded command.
    pub fn replyTo(self: *Harness, command_index: usize, reply_json: []const u8) !void {
        const commands = try self.relay.commands(self.allocator);
        try std.testing.expect(command_index < commands.items.len);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, commands.items[command_index], .{});
        const relay_id = parsed.value.object.get("id").?.integer;
        const text = try std.fmt.allocPrint(self.allocator, "{{\"id\":{d},{s}", .{ relay_id, reply_json[1..] });
        self.bridge.deliver(text);
    }

    pub fn replyToMethod(self: *Harness, method_name: []const u8, script_id: ?[]const u8, reply_json: []const u8) !void {
        const commands = try self.relay.commands(self.allocator);
        for (commands.items) |command| {
            const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, command, .{});
            const object = parsed.value.object;
            const method = object.get("method") orelse continue;
            if (method != .string or !std.mem.eql(u8, method.string, method_name)) continue;
            if (script_id) |expected_script_id| {
                const params = object.get("params") orelse continue;
                if (params != .object) continue;
                const location = params.object.get("location") orelse continue;
                if (location != .object) continue;
                const actual_script_id = location.object.get("scriptId") orelse continue;
                if (actual_script_id != .string or !std.mem.eql(u8, actual_script_id.string, expected_script_id)) continue;
            }
            const relay_id = object.get("id").?.integer;
            if (!self.bridge.pending.contains(@intCast(relay_id))) continue;
            const text = try std.fmt.allocPrint(self.allocator, "{{\"id\":{d},{s}", .{ relay_id, reply_json[1..] });
            self.bridge.deliver(text);
            return;
        }
        std.debug.print("missing relay command method={s} script={s}\n", .{ method_name, script_id orelse "*" });
        for (commands.items) |command| std.debug.print("{s}\n", .{command});
        return error.MissingRelayCommand;
    }
};

pub const paused_with_scopes =
    \\{"method":"Debugger.paused","params":{"reason":"other","callFrames":[{"callFrameId":"frame-1","functionName":"tick","location":{"scriptId":"7","lineNumber":3,"columnNumber":2},"url":"","scopeChain":[{"type":"closure","object":{"type":"object","objectId":"local-1"}},{"type":"nestedLexical","object":{"type":"object","objectId":"block-1"}}]}],"hitBreakpoints":[]}}
;
