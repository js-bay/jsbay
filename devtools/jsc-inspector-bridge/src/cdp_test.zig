//! Bridge tests that run without a simulator: a scripted relay stands in for `webinspectord` and a recorder stands in for the CDP transport.

const std = @import("std");
const cdp = @import("cdp.zig");
const wir = @import("wir.zig");
const plist = @import("plist.zig");
const zev = @import("zev");
const transport = @import("inspector_transport");

const Allocator = std.mem.Allocator;

const Recorded = struct {
    const Kind = enum { data, connect, did_close };

    kind: Kind,
    json: []u8,
};

/// Stands in for the relay connection. Records what the bridge sends and can hold `sendDidClose` open so a close can be interleaved with another session opening.
const FakeRelay = struct {
    allocator: Allocator,
    mutex: zev.Mutex = .{},
    recorded: std.ArrayListUnmanaged(Recorded) = .empty,
    attached: bool = false,
    closed: bool = false,
    fail_did_close: bool = false,
    hold_close: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    close_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    close_released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    disconnect: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    send_failed: bool = false,

    fn record(self: *FakeRelay, kind: Recorded.Kind, json: []const u8) void {
        const copy = self.allocator.dupe(u8, json) catch return;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.recorded.append(self.allocator, .{ .kind = kind, .json = copy }) catch self.allocator.free(copy);
    }

    fn connectFrontend(ctx: *anyopaque, target: *const wir.Target) void {
        _ = target;
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        self.attached = true;
        self.mutex.unlock();
        self.record(.connect, "");
    }

    fn sendDidClose(ctx: *anyopaque, target: *const wir.Target) bool {
        _ = target;
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        if (self.fail_did_close) return false;
        if (self.hold_close.load(.acquire)) {
            self.close_entered.store(true, .release);
            while (!self.close_released.load(.acquire)) zev.sleepMilliseconds(1);
        }
        self.mutex.lock();
        self.attached = false;
        self.mutex.unlock();
        self.record(.did_close, "");
        return true;
    }

    fn sendData(ctx: *anyopaque, target: *const wir.Target, json: []const u8) bool {
        _ = target;
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        if (self.send_failed and std.mem.indexOf(u8, json, "\"method\":\"Debugger.resume\"") != null) return false;
        self.record(.data, json);
        return true;
    }

    fn isClosed(ctx: *anyopaque) bool {
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        return self.closed;
    }

    fn nextData(ctx: *anyopaque, timeout_ms: u64, allocator: Allocator) anyerror!?[]u8 {
        _ = timeout_ms;
        _ = allocator;
        const self: *FakeRelay = @ptrCast(@alignCast(ctx));
        if (self.disconnect.swap(false, .acquire)) return error.TargetDisconnected;
        return null;
    }

    fn relay(self: *FakeRelay) cdp.Relay {
        return .{ .ctx = self, .vtable = &.{
            .connectFrontend = connectFrontend,
            .sendDidClose = sendDidClose,
            .sendData = sendData,
            .isClosed = isClosed,
            .nextData = nextData,
        } };
    }

    fn attachedNow(self: *FakeRelay) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.attached;
    }

    /// Commands the bridge forwarded, in order.
    fn commands(self: *FakeRelay, allocator: Allocator) !std.ArrayListUnmanaged([]const u8) {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.recorded.items) |entry| {
            if (entry.kind != .data) continue;
            try out.append(allocator, try allocator.dupe(u8, entry.json));
        }
        return out;
    }

    fn countOf(self: *FakeRelay, kind: Recorded.Kind) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var total: usize = 0;
        for (self.recorded.items) |entry| {
            if (entry.kind == kind) total += 1;
        }
        return total;
    }

    fn deinit(self: *FakeRelay) void {
        for (self.recorded.items) |entry| self.allocator.free(entry.json);
        self.recorded.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn lastCommand(self: *FakeRelay) ?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var index = self.recorded.items.len;
        while (index > 0) {
            index -= 1;
            if (self.recorded.items[index].kind == .data) return self.recorded.items[index].json;
        }
        return null;
    }
};

const Outgoing = struct {
    session: transport.SessionId,
    json: []u8,
    did_close_count: usize,
};

/// Stands in for the loopback CDP transport and records the messages the bridge sends to a client.
const FakeFrontend = struct {
    allocator: Allocator,
    mutex: zev.Mutex = .{},
    sent: std.ArrayListUnmanaged(Outgoing) = .empty,
    closed: std.ArrayListUnmanaged(transport.SessionId) = .empty,
    relay: ?*FakeRelay = null,

    fn sendText(ctx: *anyopaque, session: transport.SessionId, text: []const u8) bool {
        const self: *FakeFrontend = @ptrCast(@alignCast(ctx));
        const copy = self.allocator.dupe(u8, text) catch return false;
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

    fn frontend(self: *FakeFrontend) cdp.Frontend {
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
    fn replyIds(self: *FakeFrontend, allocator: Allocator) ![]std.json.Value {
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

    fn replyFor(self: *FakeFrontend, allocator: Allocator, id: i64) !?std.json.Value {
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

    fn deinit(self: *FakeFrontend) void {
        for (self.sent.items) |entry| self.allocator.free(entry.json);
        self.sent.deinit(self.allocator);
        self.closed.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn didCloseCountAtReply(self: *FakeFrontend, id: i64) ?usize {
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
    fn closedIds(self: *FakeFrontend, allocator: Allocator) ![]transport.SessionId {
        self.mutex.lock();
        defer self.mutex.unlock();
        return allocator.dupe(transport.SessionId, self.closed.items);
    }
};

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

    fn sessionCount(self: *Harness) usize {
        self.bridge.mutex.lock();
        defer self.bridge.mutex.unlock();
        return self.bridge.sessions.items.len;
    }

    fn pendingCount(self: *Harness) usize {
        self.bridge.mutex.lock();
        defer self.bridge.mutex.unlock();
        return self.bridge.pending.count();
    }

    fn mergeCount(self: *Harness) usize {
        self.bridge.mutex.lock();
        defer self.bridge.mutex.unlock();
        return self.bridge.merges.count();
    }

    /// Relays the reply a real target would send for the nth forwarded command.
    fn replyTo(self: *Harness, command_index: usize, reply_json: []const u8) !void {
        const commands = try self.relay.commands(self.allocator);
        try std.testing.expect(command_index < commands.items.len);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, commands.items[command_index], .{});
        const relay_id = parsed.value.object.get("id").?.integer;
        const text = try std.fmt.allocPrint(self.allocator, "{{\"id\":{d},{s}", .{ relay_id, reply_json[1..] });
        self.bridge.deliver(text);
    }
};

const paused_with_scopes =
    \\{"method":"Debugger.paused","params":{"reason":"other","callFrames":[{"callFrameId":"frame-1","functionName":"tick","location":{"scriptId":"7","lineNumber":3,"columnNumber":2},"url":"","scopeChain":[{"type":"closure","object":{"type":"object","objectId":"local-1"}},{"type":"nestedLexical","object":{"type":"object","objectId":"block-1"}}]}],"hitBreakpoints":[]}}
;

test "bridge forwards an evaluate and returns its result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":3,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\",\"returnByValue\":true}}");
    try harness.replyTo(0, "{\"result\":{\"result\":{\"type\":\"number\",\"value\":2,\"description\":\"2\"}}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 3)) orelse return error.MissingReply;
    try std.testing.expectEqual(@as(i64, 2), reply.object.get("result").?.object.get("result").?.object.get("value").?.integer);
}

test "merged scope properties answer the client when one half fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);

    harness.bridge.onMessage(1, "{\"id\":7,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\",\"ownProperties\":true}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);

    try harness.replyTo(0, "{\"result\":{\"properties\":[{\"name\":\"a\",\"value\":{\"type\":\"number\",\"value\":1}}]}}");
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"Could not find object with given id\"}}");

    const ids = try harness.frontend.replyIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(i64, 7), ids[0].integer);
    try std.testing.expectEqual(@as(usize, 0), harness.mergeCount());

    const reply = (try harness.frontend.replyFor(arena.allocator(), 7)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("error") == null);
    const properties = reply.object.get("result").?.object.get("result").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), properties.len);
    try std.testing.expectEqualStrings("a", properties[0].object.get("name").?.string);
}

test "a request with a string id still gets a reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":\"abc\",\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");

    try std.testing.expectEqual(@as(usize, 1), harness.frontend.count());
    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    const ids = try harness.frontend.replyIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqualStrings("abc", ids[0].string);
    const reply = (try harness.frontend.replyFor(arena.allocator(), 0)) orelse null;
    _ = reply;
}

test "closing a session drops its pending requests and merges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);
    harness.bridge.onMessage(1, "{\"id\":11,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");
    harness.bridge.onMessage(1, "{\"id\":12,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\"}}");
    try std.testing.expectEqual(@as(usize, 3), harness.pendingCount());

    harness.bridge.closeSession(1);

    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
    try std.testing.expectEqual(@as(usize, 0), harness.mergeCount());
}

test "closing a session removes pending requests when allocations are exhausted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var harness = try Harness.createWithDurable(arena.allocator(), failing.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    try std.testing.expectEqual(@as(usize, 1), harness.pendingCount());

    failing.fail_index = failing.alloc_index;
    harness.bridge.closeSession(1);

    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
    failing.fail_index = std.math.maxInt(usize);
}

test "explicit detach sends the relay close before replying and avoids a duplicate on socket close" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":71,\"method\":\"JSBay.detach\",\"params\":{}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 71)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("result") != null);
    try std.testing.expectEqual(@as(?usize, 1), harness.frontend.didCloseCountAtReply(71));
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
    harness.bridge.onMessage(1, "{\"id\":74,\"method\":\"JSBay.detach\",\"params\":{}}");
    const repeated = (try harness.frontend.replyFor(arena.allocator(), 74)) orelse return error.MissingReply;
    try std.testing.expect(repeated.object.get("result") != null);
    try std.testing.expectEqual(@as(?usize, 1), harness.frontend.didCloseCountAtReply(74));
    harness.bridge.onMessage(1, "{\"id\":75,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");
    const after_detach = (try harness.frontend.replyFor(arena.allocator(), 75)) orelse return error.MissingReply;
    try std.testing.expect(after_detach.object.get("error") != null);
    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    harness.bridge.closeSession(1);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
}

test "explicit detach reports relay write failure and permits close cleanup retry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.relay.fail_did_close = true;

    harness.bridge.onMessage(1, "{\"id\":72,\"method\":\"JSBay.detach\",\"params\":{}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 72)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("error") != null);
    try std.testing.expectEqual(@as(?usize, 0), harness.frontend.didCloseCountAtReply(72));
    try std.testing.expectEqual(@as(usize, 0), harness.relay.countOf(.did_close));
    harness.relay.fail_did_close = false;
    harness.bridge.closeSession(1);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
}

test "explicit detach rejects parameters without notifying the relay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":73,\"method\":\"JSBay.detach\",\"params\":{\"unexpected\":true}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 73)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("error") != null);
    try std.testing.expectEqual(@as(usize, 0), harness.relay.countOf(.did_close));
}

test "injected debugger commands use their own relay ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.next_id = 1_000_000;

    harness.bridge.onMessage(1, "{\"id\":4,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\",\"returnByValue\":true}}");
    harness.bridge.onMessage(1, "{\"id\":5,\"method\":\"Debugger.enable\"}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);

    // Two client commands plus the two commands the bridge injects for `Debugger.enable`.
    var ids: [4]i64 = undefined;
    for (commands.items, 0..) |command, index| {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        ids[index] = parsed.value.object.get("id").?.integer;
    }
    for (ids, 0..) |left, left_index| {
        for (ids[left_index + 1 ..]) |right| {
            try std.testing.expect(left != right);
        }
    }
}

test "an injected command reply never reaches a client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":9,\"method\":\"Debugger.enable\"}");
    const commands = try harness.relay.commands(arena.allocator());
    var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    const injected = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{parsed.value.object.get("id").?.integer});

    harness.bridge.deliver(injected);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.count());

    var enable = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    harness.bridge.deliver(try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{\"debuggerId\":\"jsbay-jsc-bridge\"}}}}", .{enable.value.object.get("id").?.integer}));

    const ids = try harness.frontend.replyIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(i64, 9), ids[0].integer);
}

test "a session that opens while the last one closes stays attached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    harness.bridge.openSession(1);
    harness.relay.hold_close.store(true, .release);

    const Closer = struct {
        fn run(bridge: *cdp.Bridge) void {
            bridge.closeSession(1);
        }
    };
    const Opener = struct {
        fn run(bridge: *cdp.Bridge) void {
            bridge.openSession(2);
        }
    };

    const closer = try std.Thread.spawn(.{}, Closer.run, .{harness.bridge});
    var waited: usize = 0;
    while (!harness.relay.close_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    // Without the close in flight there is no interleaving to check.
    try std.testing.expect(harness.relay.close_entered.load(.acquire));

    // The opener arrives while `sendDidClose` is still in flight. It has to wait for the close to finish instead of attaching underneath it.
    const opener = try std.Thread.spawn(.{}, Opener.run, .{harness.bridge});
    zev.sleepMilliseconds(50);
    try std.testing.expectEqual(@as(usize, 0), harness.sessionCount());

    harness.relay.close_released.store(true, .release);
    closer.join();
    opener.join();

    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
    try std.testing.expect(harness.relay.attachedNow());
}

test "a second CDP session is rejected while one is attached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    harness.bridge.openSession(1);
    harness.bridge.openSession(2);

    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.connect));
    const rejected = try harness.frontend.closedIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), rejected.len);
    try std.testing.expectEqual(@as(transport.SessionId, 2), rejected[0]);

    harness.bridge.closeSession(1);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
    harness.bridge.closeSession(2);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
}

test "a reattach after close is accepted again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    harness.bridge.openSession(1);
    harness.bridge.closeSession(1);
    harness.bridge.openSession(2);

    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
    try std.testing.expectEqual(@as(usize, 2), harness.relay.countOf(.connect));
    try std.testing.expectEqual(@as(usize, 0), (try harness.frontend.closedIds(arena.allocator())).len);
}

test "a message from a session that is not attached never reaches the target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    // Session 2 was rejected when it opened; a frame it sent before the close must not reach the relay.
    harness.bridge.onMessage(2, "{\"id\":5,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");

    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.count());
    try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
}

test "a reply the transport cannot carry becomes an error for the request that asked for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"5\",\"url\":\"app.js\",\"endLine\":40}}");
    harness.bridge.onMessage(1, "{\"id\":22,\"method\":\"Debugger.getScriptSource\",\"params\":{\"scriptId\":\"5\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);

    // A source larger than the transport maximum would overflow the transport queue, which closes the session instead of reporting a failure.
    const source = try arena.allocator().alloc(u8, transport.default_max_message_bytes + 1024);
    @memset(source, 'x');
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"result\":{{\"scriptSource\":\"{s}\"}}}}", .{source});
    try harness.replyTo(0, reply);

    const ids = try harness.frontend.replyIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(i64, 22), ids[0].integer);
    const answer = (try harness.frontend.replyFor(arena.allocator(), 22)) orelse return error.MissingReply;
    try std.testing.expectEqual(@as(i64, -32000), answer.object.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
}

test "scope pairing ends when the target reports that it resumed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);

    // A resume the client asked for but the target has not confirmed leaves the pairing in place.
    harness.bridge.onMessage(1, "{\"id\":8,\"method\":\"Debugger.resume\"}");
    harness.bridge.onMessage(1, "{\"id\":9,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\"}}");
    try std.testing.expectEqual(@as(usize, 3), (try harness.relay.commands(arena.allocator())).items.len);

    harness.bridge.deliver("{\"method\":\"Debugger.resumed\"}");
    harness.bridge.onMessage(1, "{\"id\":10,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"local-1\"}}");

    // The pause is over, so the scope pairing is gone and the next request forwards one command.
    try std.testing.expectEqual(@as(usize, 4), (try harness.relay.commands(arena.allocator())).items.len);
}

test "a disconnect for another application does not end the session" {
    const mine = plist.Value{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } },
    } };
    const other = plist.Value{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:42" } },
    } };
    try std.testing.expect(cdp.isTargetDisconnect("_rpc_applicationDisconnected:", mine, "PID:41"));
    try std.testing.expect(!cdp.isTargetDisconnect("_rpc_applicationDisconnected:", other, "PID:41"));
    try std.testing.expect(!cdp.isTargetDisconnect("_rpc_applicationSentListing:", mine, "PID:41"));
    try std.testing.expect(!cdp.isTargetDisconnect("_rpc_applicationDisconnected:", .null, "PID:41"));
}

test "a breakpoint column survives for a single-line script and is dropped elsewhere" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"5\",\"url\":\"bundle.min.js\",\"endLine\":0,\"endColumn\":9000}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"6\",\"url\":\"app.js\",\"endLine\":40,\"endColumn\":1}}");

    harness.bridge.onMessage(1, "{\"id\":31,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"5\",\"lineNumber\":0,\"columnNumber\":42}}}");
    harness.bridge.onMessage(1, "{\"id\":32,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"6\",\"lineNumber\":4,\"columnNumber\":9}}}");
    harness.bridge.onMessage(1, "{\"id\":33,\"method\":\"Debugger.continueToLocation\",\"params\":{\"location\":{\"scriptId\":\"6\",\"lineNumber\":12,\"columnNumber\":7}}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), commands.items.len);
    const columns = [_]i64{ 42, 0, 7 };
    for (commands.items, columns) |command, expected| {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        const location = parsed.value.object.get("params").?.object.get("location").?.object;
        try std.testing.expectEqual(expected, location.get("columnNumber").?.integer);
    }
}

test "a target disconnect releases the attached client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.relay.disconnect.store(true, .release);
    try harness.bridge.pump();

    try std.testing.expectEqual(@as(usize, 0), harness.sessionCount());
    const closed = try harness.frontend.closedIds(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), closed.len);
    try std.testing.expectEqual(@as(transport.SessionId, 1), closed[0]);
    // The relay is not asked to close a target that is already gone.
    try std.testing.expectEqual(@as(usize, 0), harness.relay.countOf(.did_close));
}

test "a thrown callFunctionOn reply carries exceptionDetails and no context id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":41,\"method\":\"Runtime.callFunctionOn\",\"params\":{\"functionDeclaration\":\"function(){ throw new Error('x') }\",\"objectId\":\"obj-1\"}}");
    try harness.replyTo(0, "{\"result\":{\"result\":{\"type\":\"object\",\"subtype\":\"error\"},\"wasThrown\":true}}");

    const reply = (try harness.frontend.replyFor(arena.allocator(), 41)) orelse return error.MissingReply;
    const result = reply.object.get("result").?.object;
    try std.testing.expect(result.get("exceptionDetails") != null);
    try std.testing.expect(result.get("wasThrown") == null);
    try std.testing.expect(result.get("executionContextId") == null);
}

test "a silent evaluation asks the relay not to pause on exceptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":42,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"throw 1\",\"silent\":true}}");
    harness.bridge.onMessage(1, "{\"id\":43,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    var silent = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    const silent_params = silent.value.object.get("params").?.object;
    try std.testing.expectEqual(true, silent_params.get("doNotPauseOnExceptionsAndMuteConsole").?.bool);
    try std.testing.expect(silent_params.get("silent") == null);
    var loud = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expect(loud.value.object.get("params").?.object.get("doNotPauseOnExceptionsAndMuteConsole") == null);
}

test "a URL breakpoint keeps its column only when every matching script is single-line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    // Two parsed scripts share the single-line URL, and a third is multi-line under another URL.
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"11\",\"url\":\"min.js\",\"endLine\":0,\"endColumn\":900}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"12\",\"url\":\"min.js\",\"endLine\":0,\"endColumn\":800}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"13\",\"url\":\"mixed.js\",\"endLine\":0,\"endColumn\":700}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"14\",\"url\":\"mixed.js\",\"endLine\":9,\"endColumn\":1}}");

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"min.js\",\"lineNumber\":0,\"columnNumber\":20}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"mixed.js\",\"lineNumber\":0,\"columnNumber\":30}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    var kept = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    try std.testing.expectEqual(@as(i64, 20), kept.value.object.get("params").?.object.get("columnNumber").?.integer);
    var dropped = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqual(@as(i64, 0), dropped.value.object.get("params").?.object.get("columnNumber").?.integer);
}

test "a URL breakpoint is replayed when a matching script is parsed later" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2,\"condition\":\"ready\"}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    var replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", replay.value.object.get("method").?.string);
    const params = replay.value.object.get("params").?.object;
    try std.testing.expectEqualStrings("late.js", params.get("url").?.string);
    try std.testing.expectEqual(@as(i64, 2), params.get("lineNumber").?.integer);
    try std.testing.expectEqualStrings("ready", params.get("options").?.object.get("condition").?.string);
}

test "replayed URL breakpoint ids map to the client id and remove every relay id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    const before_events = harness.frontend.count();
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-relay-replay\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-relay-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-relay-replay\"]}}");
    try std.testing.expectEqual(before_events, harness.frontend.count());
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-relay-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    var removed_aliases: usize = 0;
    for (commands.items[2..]) |command| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        if (!std.mem.eql(u8, parsed.value.object.get("method").?.string, "Debugger.removeBreakpoint")) continue;
        const id = parsed.value.object.get("params").?.object.get("breakpointId").?.string;
        if (std.mem.eql(u8, id, "bp-client") or std.mem.eql(u8, id, "bp-relay-replay")) removed_aliases += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), removed_aliases);

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-relay-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-relay-replay\"]}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var resolved_client_id = false;
    var paused_client_id = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string) continue;
        if (std.mem.eql(u8, method.string, "Debugger.breakpointResolved")) {
            resolved_client_id = std.mem.eql(u8, parsed.value.object.get("params").?.object.get("breakpointId").?.string, "bp-client");
        } else if (std.mem.eql(u8, method.string, "Debugger.paused")) {
            paused_client_id = std.mem.eql(u8, parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string, "bp-client");
        }
    }
    try std.testing.expect(resolved_client_id);
    try std.testing.expect(paused_client_id);
}

test "a hit proves a pending URL breakpoint replay is already resolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");

    // WebKit can report the breakpoint pause before its replay reply. Once the
    // pause identifies the breakpoint, an error for the redundant replay must
    // not tear down the debugger session.
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"data\":{\"breakpointId\":\"bp-client\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-client\"]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"frame-1\",\"expression\":\"1+1\"}}");
    try harness.replyTo(2, "{\"result\":{\"result\":{\"type\":\"number\",\"value\":2}}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.resume\"}");
    harness.bridge.deliver("{\"method\":\"Debugger.resumed\"}");

    // The relay can answer the script replay after the user already resumed.
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected after target paused\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    try std.testing.expectEqualStrings("Debugger.evaluateOnCallFrame", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[2], .{})).value.object.get("method").?.string);
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{})).value.object.get("method").?.string);
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(4, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
}

test "a hit only satisfies the matching breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0,\"condition\":\"other\"}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-one\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-two\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"data\":{\"breakpointId\":\"bp-one\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-one\"]}}");

    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected after target paused\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    try std.testing.expectEqual(@as(usize, 4), (try harness.relay.commands(arena.allocator())).items.len);
    try harness.replyTo(3, "{\"error\":{\"code\":-32000,\"message\":\"second breakpoint rejected\"}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[4], .{})).value.object.get("method").?.string);
}

test "a pause only resolves a regex replay for its own script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"late-.*\\\\.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-regex\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"late-one.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"two\",\"url\":\"late-two.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"data\":{\"breakpointId\":\"bp-regex\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"one\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-regex\"]}}");

    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected for script one after a matching hit\"}}");
    try std.testing.expectEqual(@as(usize, 3), (try harness.relay.commands(arena.allocator())).items.len);
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"script two is not debuggable\"}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{})).value.object.get("method").?.string);
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
}

test "a late replay reply after session close is discarded after state cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    const commands = try harness.relay.commands(arena.allocator());
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    const relay_id = replay.value.object.get("id").?.integer;

    harness.bridge.closeSession(1);
    const late_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"error\":{{\"message\":\"late replay reply\"}}}}", .{relay_id});
    harness.bridge.deliver(late_reply);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    try std.testing.expectEqual(@as(usize, 1), harness.relay.countOf(.did_close));
}

test "a pause with an unmapped replay id does not satisfy a breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"data\":{\"breakpointId\":\"bp-replay-unmapped\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-unmapped\"]}}");
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqualStrings("Debugger.resume", (try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[2], .{})).value.object.get("method").?.string);
}

test "duplicate scriptParsed notifications only queue one breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    const event = "{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}";
    harness.bridge.deliver(event);
    harness.bridge.deliver(event);

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
}

test "a URL breakpoint replays once for each matching script identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-shared\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"shared.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"two\",\"url\":\"shared.js\",\"endLine\":1}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), commands.items.len);
    for (commands.items[1..]) |command| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", parsed.value.object.get("method").?.string);
        try std.testing.expectEqualStrings("shared.js", parsed.value.object.get("params").?.object.get("url").?.string);
    }
}

test "a pause waits until every replayed breakpoint id can be translated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client-one\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-client-two\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const before_pause = harness.frontend.count();
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-relay-one\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-relay-one\",\"bp-relay-two\"]}}");
    try std.testing.expectEqual(before_pause, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-relay-one\",\"locations\":[]}}");
    try std.testing.expectEqual(before_pause, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-relay-two\",\"locations\":[]}}");

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var mapped_both = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        const hit = parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items;
        mapped_both = hit.len == 2 and
            std.mem.eql(u8, hit[0].string, "bp-client-one") and
            std.mem.eql(u8, hit[1].string, "bp-client-two");
    }
    try std.testing.expect(mapped_both);
}

test "a regex URL breakpoint is replayed for new scripts for relay-side matching" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"late-.*\\\\.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-regex\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"late-one.js\",\"endLine\":1}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("late-.*\\.js", replay.value.object.get("params").?.object.get("urlRegex").?.string);
}

test "a rejected breakpoint replay is visible and cannot silently suppress retries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    const script = "{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}";
    harness.bridge.deliver(script);
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"script is not debuggable\"}}");

    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), commands.items.len);
    const resume_command = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[2], .{});
    try std.testing.expectEqualStrings("Debugger.resume", resume_command.value.object.get("method").?.string);
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var failure_visible = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                failure_visible = std.mem.indexOf(u8, reason, "breakpoint replay failed") != null and std.mem.indexOf(u8, reason, "successful Debugger.resume reply") != null;
            }
        }
    }
    try std.testing.expect(failure_visible);
    harness.bridge.deliver(script);
    try std.testing.expectEqual(@as(usize, 3), (try harness.relay.commands(arena.allocator())).items.len);
}

test "script metadata has an independent aggregate byte budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    const script_id = try arena.allocator().alloc(u8, 5 * 1024 * 1024);
    @memset(script_id, 'i');
    const script = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"{s}\",\"url\":\"large-id.js\",\"endLine\":1}}}}", .{script_id});
    harness.bridge.deliver(script);
    const request = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":52,\"method\":\"Debugger.getScriptSource\",\"params\":{{\"scriptId\":\"{s}\"}}}}", .{script_id});
    harness.bridge.onMessage(1, request);

    try std.testing.expectEqual(@as(usize, 0), (try harness.relay.commands(arena.allocator())).items.len);
    var rejected = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("error")) |err| {
            if (err == .object) {
                if (err.object.get("message")) |message| {
                    if (message == .string and std.mem.indexOf(u8, message.string, "Unknown scriptId") != null) rejected = true;
                }
            }
        }
    }
    try std.testing.expect(rejected);

    const oversized_url = try arena.allocator().alloc(u8, 5 * 1024 * 1024);
    @memset(oversized_url, 'u');
    const url_script = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"large-url\",\"url\":\"{s}\",\"endLine\":1}}}}", .{oversized_url});
    harness.bridge.deliver(url_script);
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[{\"callFrameId\":\"f\",\"functionName\":\"f\",\"location\":{\"scriptId\":\"large-url\",\"lineNumber\":0,\"columnNumber\":0},\"scopeChain\":[]}],\"hitBreakpoints\":[]}}");
    const pause = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    const frame = pause.value.object.get("params").?.object.get("callFrames").?.array.items[0];
    try std.testing.expect(frame.object.get("url") == null);
}

test "scripts parsed before the initial regex reply are retained for replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"one\",\"url\":\"late-one.js\",\"endLine\":1}}");
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"late-.*\\\\.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-regex\",\"locations\":[]}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("late-.*\\.js", replay.value.object.get("params").?.object.get("urlRegex").?.string);
}

test "a literal script parsed before the initial reply survives script metadata eviction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"target\",\"url\":\"late.js\",\"endLine\":1}}");
    for (0..1024) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"other-{d}\",\"url\":\"other-{d}.js\",\"endLine\":1}}}}", .{ index, index });
        harness.bridge.deliver(event);
    }
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", replay.value.object.get("method").?.string);
}

test "initial locations keep later scripts on the relay breakpoint without accumulating state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"ready.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-ready\",\"locations\":[{\"scriptId\":\"first\",\"lineNumber\":0,\"columnNumber\":0}]}}");
    for (0..1025) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"ready-{d}\",\"url\":\"ready.js\",\"endLine\":1}}}}", .{index});
        harness.bridge.deliver(event);
    }

    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);
}

test "aggregate breakpoint state byte budget rejects an additional large pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    const pattern = try arena.allocator().alloc(u8, 1_600_000);
    @memset(pattern, 'x');
    const first = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{{\"url\":\"{s}\",\"lineNumber\":0}}}}", .{pattern});
    harness.bridge.onMessage(1, first);
    const second = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{{\"url\":\"{s}\",\"lineNumber\":0}}}}", .{pattern});
    harness.bridge.onMessage(1, second);

    try std.testing.expectEqual(@as(usize, 1), (try harness.relay.commands(arena.allocator())).items.len);
    var rejected = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("error")) |err| {
            if (err == .object) {
                if (err.object.get("message")) |message| {
                    if (message == .string and std.mem.indexOf(u8, message.string, "budget") != null) rejected = true;
                }
            }
        }
    }
    try std.testing.expect(rejected);
}

test "deferred breakpoint event bytes share the aggregate state budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");

    const oversized = try arena.allocator().alloc(u8, 5 * 1024 * 1024);
    @memset(oversized, 'x');
    const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.paused\",\"params\":{{\"reason\":\"Breakpoint\",\"data\":{{\"breakpointId\":\"unknown\"}},\"callFrames\":[{{\"location\":{{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}}}],\"hitBreakpoints\":[\"unknown\"],\"debuggerMessage\":\"{s}\"}}}}", .{oversized});
    harness.bridge.deliver(event);

    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    const commands = try harness.relay.commands(arena.allocator());
    const last = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[commands.items.len - 1], .{});
    try std.testing.expectEqualStrings("Debugger.resume", last.value.object.get("method").?.string);
    try harness.replyTo(commands.items.len - 1, "{\"result\":{}}");
    var budget_reported = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                budget_reported = std.mem.indexOf(u8, parsed.value.object.get("params").?.object.get("reason").?.string, "byte budget") != null;
            }
        }
    }
    try std.testing.expect(budget_reported);
}

test "script tracking overflow waits for resume confirmation before detaching" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"many.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-many\",\"locations\":[]}}");
    for (0..1025) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"many-{d}\",\"url\":\"many.js\",\"endLine\":1}}}}", .{index});
        harness.bridge.deliver(event);
    }

    const commands = try harness.relay.commands(arena.allocator());
    const last = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[commands.items.len - 1], .{});
    try std.testing.expectEqualStrings("Debugger.resume", last.value.object.get("method").?.string);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    try harness.replyTo(commands.items.len - 1, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var detached = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                detached = true;
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                try std.testing.expect(std.mem.indexOf(u8, reason, "successful Debugger.resume reply") != null);
            }
        }
    }
    try std.testing.expect(detached);
}

test "paused event buffer overflow reports an unconfirmed resume reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    for (0..65) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.paused\",\"params\":{{\"reason\":\"Breakpoint\",\"data\":{{\"breakpointId\":\"unknown-{d}\"}},\"callFrames\":[{{\"location\":{{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}}}],\"hitBreakpoints\":[\"unknown-{d}\"]}}}}", .{ index, index });
        harness.bridge.deliver(event);
    }

    const commands = try harness.relay.commands(arena.allocator());
    const last = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[commands.items.len - 1], .{});
    try std.testing.expectEqualStrings("Debugger.resume", last.value.object.get("method").?.string);
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    try harness.replyTo(commands.items.len - 1, "{\"error\":{\"code\":-32000,\"message\":\"resume rejected\"}}");
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var detached = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                detached = true;
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                try std.testing.expect(std.mem.indexOf(u8, reason, "may remain paused") != null);
            }
        }
    }
    try std.testing.expect(detached);
}

test "resume delivery failure is reported as unconfirmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"many.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-many\",\"locations\":[]}}");
    harness.relay.send_failed = true;
    for (0..1025) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"many-{d}\",\"url\":\"many.js\",\"endLine\":1}}}}", .{index});
        harness.bridge.deliver(event);
    }

    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var reported_unconfirmed = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                reported_unconfirmed = std.mem.indexOf(u8, reason, "did not accept") != null and std.mem.indexOf(u8, reason, "unconfirmed") != null;
            }
        }
    }
    try std.testing.expect(reported_unconfirmed);
}

test "resume confirmation timeout reports that the target may remain paused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"many.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-many\",\"locations\":[]}}");
    for (0..1025) |index| {
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"many-{d}\",\"url\":\"many.js\",\"endLine\":1}}}}", .{index});
        harness.bridge.deliver(event);
    }
    try std.testing.expectEqual(@as(usize, 0), harness.frontend.closed.items.len);
    harness.bridge.checkRecoveryTimeoutAt(std.math.maxInt(i64));
    try std.testing.expectEqual(@as(usize, 1), harness.frontend.closed.items.len);
    var reported_timeout = false;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        if (parsed.value.object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Inspector.detached")) {
                const reason = parsed.value.object.get("params").?.object.get("reason").?.string;
                reported_timeout = std.mem.indexOf(u8, reason, "no relay confirmation") != null and std.mem.indexOf(u8, reason, "may remain paused") != null;
            }
        }
    }
    try std.testing.expect(reported_timeout);
}

test "a replay reply that arrives after remove is removed and cannot revive the breakpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-late-replay\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    var removed_late_alias = false;
    for (commands.items) |command| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        if (!std.mem.eql(u8, parsed.value.object.get("method").?.string, "Debugger.removeBreakpoint")) continue;
        removed_late_alias = removed_late_alias or std.mem.eql(u8, parsed.value.object.get("params").?.object.get("breakpointId").?.string, "bp-late-replay");
    }
    try std.testing.expect(removed_late_alias);
    try harness.replyTo(3, "{\"result\":{}}");
}

test "a replay reply after disable is cleaned up and does not restore the breakpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-late-replay\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    var removed_late_alias = false;
    for (commands.items) |command| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        if (!std.mem.eql(u8, parsed.value.object.get("method").?.string, "Debugger.removeBreakpoint")) continue;
        removed_late_alias = removed_late_alias or std.mem.eql(u8, parsed.value.object.get("params").?.object.get("breakpointId").?.string, "bp-late-replay");
    }
    try std.testing.expect(removed_late_alias);
    try harness.replyTo(3, "{\"result\":{}}");
}

test "a replay reply after frontend closure is discarded without affecting a new owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.closeSession(1);
    harness.bridge.openSession(2);
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-late-replay\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
}

test "removing a URL breakpoint prevents a later script replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-late\",\"locations\":[]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-late\"}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
}

test "disabling the debugger prevents a later URL breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
}

test "closing the frontend prevents a later URL breakpoint replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.closeSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);
}

test "a resume the relay only reports as an event still answers the client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver(paused_with_scopes);

    // The paused notification was already broadcast, so count from there.
    const before = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":61,\"method\":\"Debugger.stepOver\"}");
    try std.testing.expectEqual(before, harness.frontend.count());

    harness.bridge.deliver("{\"method\":\"Debugger.resumed\"}");
    const reply = (try harness.frontend.replyFor(arena.allocator(), 61)) orelse return error.MissingReply;
    try std.testing.expect(reply.object.get("error") == null);
    try std.testing.expectEqual(@as(usize, 0), reply.object.get("result").?.object.count());

    // The relay's own reply for the same command arrives afterwards and must not produce a second answer.
    const commands = try harness.relay.commands(arena.allocator());
    var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    const relay_id = parsed.value.object.get("id").?.integer;
    const late = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{relay_id});
    harness.bridge.deliver(late);
    // Exactly one answer for the command, no matter which of the two paths produced it.
    var answers: usize = 0;
    for (try harness.frontend.replyIds(arena.allocator())) |id| {
        if (id == .integer and id.integer == 61) answers += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), answers);
}

test "silent maps to the relay option for every command that runs JavaScript" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":31,\"method\":\"Runtime.callFunctionOn\",\"params\":{\"functionDeclaration\":\"function(){}\",\"silent\":true}}");
    harness.bridge.onMessage(1, "{\"id\":32,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"frame\",\"expression\":\"1\",\"silent\":true}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    for (commands.items) |command| {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        const params = parsed.value.object.get("params").?.object;
        try std.testing.expect(params.get("silent") == null);
        try std.testing.expectEqual(true, params.get("doNotPauseOnExceptionsAndMuteConsole").?.bool);
    }
}

test "script metadata stays bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    var index: usize = 0;
    while (index < 1100) : (index += 1) {
        const event = try std.fmt.allocPrint(
            arena.allocator(),
            "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"s{d}\",\"url\":\"eval-{d}.js\",\"endLine\":0}}}}",
            .{ index, index },
        );
        harness.bridge.deliver(event);
    }

    try std.testing.expectEqual(@as(usize, 1024), harness.bridge.scripts.count());
    try std.testing.expect(harness.bridge.scripts.get("s0") == null);
    try std.testing.expect(harness.bridge.scripts.get("s1099") != null);

    // The metadata of an evicted script is gone, but a source request for it still reaches the relay, which decides whether the source is there.
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":41,\"method\":\"Debugger.getScriptSource\",\"params\":{\"scriptId\":\"s0\"}}");
    harness.bridge.onMessage(1, "{\"id\":42,\"method\":\"Debugger.getScriptSource\",\"params\":{\"scriptId\":\"never-announced\"}}");
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);
    try std.testing.expect(std.mem.indexOf(u8, commands.items[0], "\"s0\"") != null);
    const refused = (try harness.frontend.replyFor(arena.allocator(), 42)) orelse return error.MissingReply;
    try std.testing.expect(refused.object.get("error") != null);
}

test "a regex breakpoint keeps the client column offset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"cdp-.*\",\"lineNumber\":0,\"columnNumber\":30}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"never-parsed.js\",\"lineNumber\":2,\"columnNumber\":30}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    var regex = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    try std.testing.expectEqual(@as(i64, 30), regex.value.object.get("params").?.object.get("columnNumber").?.integer);
    var literal = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqual(@as(i64, 0), literal.value.object.get("params").?.object.get("columnNumber").?.integer);
}

test "reply detection compares the parsed id" {
    const allocator = std.testing.allocator;
    try std.testing.expect(cdp.isReplyTo(allocator, "{\"id\":1,\"result\":{}}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "{\"id\":10,\"result\":{}}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "{\"id\":\"1\"}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "not json", 1));
}
