//! Bridge tests that run without a simulator: a scripted relay stands in for `webinspectord` and a recorder stands in for the CDP transport.

const std = @import("std");
const cdp = @import("cdp.zig");
const wir = @import("wir.zig");
const plist = @import("plist.zig");
const zev = @import("zev");
const transport = @import("inspector_transport");

const Allocator = std.mem.Allocator;

const FailOnceAllocator = struct {
    backing: Allocator,
    allocations: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    failed: bool = false,

    fn allocator(self: *FailOnceAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        if (!self.failed and self.allocations == self.fail_at) {
            self.failed = true;
            return null;
        }
        const memory = self.backing.rawAlloc(len, alignment, return_address) orelse return null;
        self.allocations += 1;
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, return_address);
    }
};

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
    hold_disable: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    disable_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    disable_released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    disconnect: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    send_failed: bool = false,
    fail_disable: bool = false,
    fail_replay_remove: bool = false,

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
        if (std.mem.indexOf(u8, json, "\"method\":\"Debugger.disable\"") != null) {
            if (self.hold_disable.load(.acquire)) {
                self.disable_entered.store(true, .release);
                while (!self.disable_released.load(.acquire)) zev.sleepMilliseconds(1);
            }
            if (self.fail_disable) return false;
        }
        if (self.fail_replay_remove and std.mem.indexOf(u8, json, "\"method\":\"Debugger.removeBreakpoint\"") != null and std.mem.indexOf(u8, json, "bp-replay") != null) return false;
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
    fail_paused: bool = false,
    reenter_bridge: ?*cdp.Bridge = null,
    reenter_payload: ?[]const u8 = null,
    capture_allocation_failures: bool = false,
    allocation_failure_message: [256]u8 = undefined,
    allocation_failure_message_len: usize = 0,

    fn sendText(ctx: *anyopaque, session: transport.SessionId, text: []const u8) bool {
        const self: *FakeFrontend = @ptrCast(@alignCast(ctx));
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

fn countPausedEvents(sent: []const Outgoing, allocator: Allocator) usize {
    var count: usize = 0;
    for (sent) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method == .string and std.mem.eql(u8, method.string, "Debugger.paused")) count += 1;
    }
    return count;
}

fn pausedEventJson(sent: []const Outgoing, allocator: Allocator) ?[]const u8 {
    for (sent) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method == .string and std.mem.eql(u8, method.string, "Debugger.paused")) return entry.json;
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

    fn replyToMethod(self: *Harness, method_name: []const u8, script_id: ?[]const u8, reply_json: []const u8) !void {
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

test "closing a rejected session preserves a pending breakpoint pause for the owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();

    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    const before_replay_reply = harness.frontend.count();

    harness.bridge.openSession(2);
    harness.bridge.closeSession(2);
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
    try std.testing.expectEqual(before_replay_reply + 1, harness.frontend.count());
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var mapped_pause_count: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        mapped_pause_count += 1;
        try std.testing.expectEqualStrings(
            "bp-client",
            parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string,
        );
    }
    try std.testing.expectEqual(@as(usize, 1), mapped_pause_count);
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

test "breakpoint commands preserve the requested column for script and location targets" {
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
    harness.bridge.onMessage(1, "{\"id\":34,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"6\",\"lineNumber\":4,\"columnNumber\":0}}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    const columns = [_]i64{ 42, 9, 7, 0 };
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

test "URL breakpoints preserve columns across repeated and mixed scripts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    // Both URLs have repeated scripts; mixed contains both a single-line and a multi-line script.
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
    var mixed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqual(@as(i64, 30), mixed.value.object.get("params").?.object.get("columnNumber").?.integer);
}

test "URL breakpoints on one line of a single matching multiline script keep distinct columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"11\",\"url\":\"app.js\",\"endLine\":9,\"endColumn\":1}}");

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"app.js\",\"lineNumber\":3,\"columnNumber\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"app.js\",\"lineNumber\":3,\"columnNumber\":18}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const columns = [_]i64{ 4, 18 };
    for (commands.items, columns) |command, column| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), command, .{});
        try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", parsed.value.object.get("method").?.string);
        const params = parsed.value.object.get("params").?.object;
        try std.testing.expectEqualStrings("app.js", params.get("url").?.string);
        try std.testing.expectEqual(@as(i64, 3), params.get("lineNumber").?.integer);
        try std.testing.expectEqual(column, params.get("columnNumber").?.integer);
    }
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

test "a known line breakpoint pause is not retained for unrelated URL replay ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpoint\",\"params\":{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1}}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-line-a\",\"actualLocation\":{\"scriptId\":\"8\",\"lineNumber\":1}}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":3}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-url-one\",\"locations\":[]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-url-two\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-line-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-line-a\"]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));

    try harness.replyTo(4, "{\"result\":{\"breakpointId\":\"bp-url-two-on-script\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":3,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-url-one-on-script\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "an unmatched breakpoint event is released after every matching URL replay settles" {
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

    const event = "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-unrelated\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-unrelated\"]}}";
    harness.bridge.deliver(event);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-other-two\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-other-one\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    const params = parsed.value.object.get("params").?.object;
    try std.testing.expectEqualStrings("bp-unrelated", params.get("data").?.object.get("breakpointId").?.string);
    try std.testing.expectEqualStrings("bp-unrelated", params.get("hitBreakpoints").?.array.items[0].string);
}

test "a pending replay remains associated after script metadata is evicted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"early.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"early.js\",\"endLine\":2}}");

    var index: usize = 0;
    while (index < 1024) : (index += 1) {
        const event = try std.fmt.allocPrint(
            arena.allocator(),
            "{{\"method\":\"Debugger.scriptParsed\",\"params\":{{\"scriptId\":\"filler-{d}\",\"url\":\"filler-{d}.js\",\"endLine\":0}}}}",
            .{ index, index },
        );
        harness.bridge.deliver(event);
    }
    try std.testing.expect(harness.bridge.scripts.get("8") == null);

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    try std.testing.expectEqualStrings("bp-client", parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string);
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
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-relay-two\",\"locations\":[]}}");
    try std.testing.expectEqual(before_pause, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-relay-one\",\"locations\":[]}}");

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

test "deferred breakpoint events retain their arrival order after mapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-replay\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));

    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var methods: [2][]const u8 = undefined;
    var count: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or count == methods.len) continue;
        if (std.mem.eql(u8, method.string, "Debugger.breakpointResolved") or std.mem.eql(u8, method.string, "Debugger.paused")) {
            methods[count] = method.string;
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("Debugger.breakpointResolved", methods[0]);
    try std.testing.expectEqualStrings("Debugger.paused", methods[1]);
}

fn verifyMultiIdBreakpointEventOrder(reverse_replies: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-client-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-a\",\"bp-replay-b\"]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-replay-a\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-b\"]}}");

    if (reverse_replies) {
        try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-replay-b\",\"locations\":[]}}");
        try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
        try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-a\",\"locations\":[]}}");
    } else {
        try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-a\",\"locations\":[]}}");
        try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
        try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-replay-b\",\"locations\":[]}}");
    }

    const expected = [_][]const u8{ "Debugger.paused", "Debugger.breakpointResolved", "Debugger.paused" };
    var actual: [expected.len][]const u8 = undefined;
    var count: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or count == actual.len) continue;
        if (std.mem.eql(u8, method.string, "Debugger.paused") or std.mem.eql(u8, method.string, "Debugger.breakpointResolved")) {
            actual[count] = method.string;
            count += 1;
        }
    }
    try std.testing.expectEqual(expected.len, count);
    for (expected, actual[0..count]) |want, got| try std.testing.expectEqualStrings(want, got);
}

fn countBreakpointNotifications(sent: []const Outgoing, allocator: Allocator) usize {
    var count: usize = 0;
    for (sent) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string) continue;
        if (std.mem.eql(u8, method.string, "Debugger.paused") or std.mem.eql(u8, method.string, "Debugger.breakpointResolved")) count += 1;
    }
    return count;
}

test "events with multiple breakpoint ids preserve order for either reply order" {
    try verifyMultiIdBreakpointEventOrder(false);
    try verifyMultiIdBreakpointEventOrder(true);
}

test "a known pause stays behind an earlier unresolved breakpoint event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-url-one\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-url-known\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-replay-unknown\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-url-known\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-url-known\"]}}");

    try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-replay-resolved-two\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-resolved-one\",\"locations\":[]}}");
    var methods: [2][]const u8 = undefined;
    var count: usize = 0;
    for (harness.frontend.sent.items) |sent| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), sent.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string) continue;
        if (std.mem.eql(u8, method.string, "Debugger.breakpointResolved") or std.mem.eql(u8, method.string, "Debugger.paused")) {
            methods[count] = method.string;
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("Debugger.breakpointResolved", methods[0]);
    try std.testing.expectEqualStrings("Debugger.paused", methods[1]);
}

test "a known hit in a multi-id pause makes its redundant replay error harmless" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-known\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-known\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-known\",\"bp-unknown\"]}}");

    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"redundant replay rejected after known hit\"}}");

    try std.testing.expect(harness.bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
}

test "a later script cannot overtake an earlier deferred breakpoint event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late-a.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late-b.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late-a.js\",\"endLine\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late-b.js\",\"endLine\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"9\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-b\"]}}");

    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    var script_order: [2][]const u8 = undefined;
    var count: usize = 0;
    for (harness.frontend.sent.items) |sent| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), sent.json, .{}) catch continue;
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        if (count == script_order.len) break;
        script_order[count] = parsed.value.object.get("params").?.object.get("callFrames").?.array.items[0].object.get("location").?.object.get("scriptId").?.string;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("8", script_order[0]);
    try std.testing.expectEqualStrings("9", script_order[1]);
}

test "a known event on another script stays behind the deferred queue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late-a.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late-b.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late-a.js\",\"endLine\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late-b.js\",\"endLine\":2}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"relay-a-unknown\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"9\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-b\"]}}");

    try std.testing.expectEqual(@as(usize, 0), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a-unknown\",\"locations\":[]}}");
    try std.testing.expectEqual(@as(usize, 2), countBreakpointNotifications(harness.frontend.sent.items, arena.allocator()));
}

test "removing one breakpoint does not discard a later breakpoint pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"relay-a\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-b\"]}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    try std.testing.expectEqualStrings("bp-b", parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string);
}

test "removing one hit does not discard a pause that also hit another breakpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-a\",\"bp-b\"]}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    var still_hits_b = false;
    for (parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items) |hit| {
        if (hit == .string and std.mem.eql(u8, hit.string, "bp-b")) still_hits_b = true;
    }
    try std.testing.expect(still_hits_b);
}

test "a resumed target never receives a stale delayed pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}},{\"functionName\":\"caller\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}]}}");
    try std.testing.expect(harness.bridge.last_caller != null);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0},\"scopeChain\":[{\"type\":\"closure\",\"object\":{\"objectId\":\"local\"}},{\"type\":\"nestedLexical\",\"object\":{\"objectId\":\"block\"}}]},{\"functionName\":\"caller\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.resume\"}");
    try std.testing.expect(harness.bridge.last_caller == null);
    harness.bridge.deliver("{\"method\":\"Debugger.resumed\"}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.scope_merges.count());
    const paused_before_late_reply = countPausedEvents(harness.frontend.sent.items, arena.allocator());
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(paused_before_late_reply, countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    try std.testing.expect(harness.bridge.last_caller == null);
    try std.testing.expect(harness.bridge.armed_caller == null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.scope_merges.count());
}

test "a deferred breakpoint delivery failure starts target recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.frontend.fail_paused = true;
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
}

test "an immediate pause refused by the frontend starts target recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.frontend.fail_paused = true;

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}");

    try std.testing.expect(harness.bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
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
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-unmapped\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-unmapped\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"script is not debuggable\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);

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
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-unmapped\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-unmapped\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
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
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay-unmapped\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay-unmapped\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    harness.bridge.closeSession(1);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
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

test "URL and regex breakpoints preserve explicit columns" {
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
    try std.testing.expectEqual(@as(i64, 30), literal.value.object.get("params").?.object.get("columnNumber").?.integer);
}

test "reply detection compares the parsed id" {
    const allocator = std.testing.allocator;
    try std.testing.expect(cdp.isReplyTo(allocator, "{\"id\":1,\"result\":{}}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "{\"id\":10,\"result\":{}}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "{\"id\":\"1\"}", 1));
    try std.testing.expect(!cdp.isReplyTo(allocator, "not json", 1));
}

test "URL breakpoint removal fails when deleting a replay alias fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"replay alias removal failed\"}}");
    try harness.replyTo(3, "{\"result\":{}}");

    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());
    harness.frontend.mutex.lock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
    try std.testing.expect(reply.value.object.get("result") == null);
    harness.frontend.mutex.unlock();

    harness.bridge.mutex.lock();
    const retained_breakpoint_count = harness.bridge.url_breakpoints.items.len;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 1), retained_breakpoint_count);
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const retry_reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 53), retry_reply.value.object.get("id").?.integer);
    try std.testing.expect(retry_reply.value.object.get("error") != null);
}

test "removing one URL breakpoint preserves another pending removal state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":41,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.onMessage(1, "{\"id\":42,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"b.js\",\"lineNumber\":2}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"b-one\",\"url\":\"b.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"b-two\",\"url\":\"b.js\",\"endLine\":4}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-b-one\",\"locations\":[{\"scriptId\":\"b-one\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"bp-b-two\",\"locations\":[{\"scriptId\":\"b-two\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    harness.bridge.onMessage(1, "{\"id\":43,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-b\"}}");
    try harness.replyTo(4, "{\"error\":{\"code\":-32000,\"message\":\"one replay removal failed\"}}");
    harness.bridge.onMessage(1, "{\"id\":44,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    try harness.replyTo(7, "{\"result\":{}}");

    harness.bridge.mutex.lock();
    const pending_breakpoint_failed = blk: {
        for (harness.bridge.url_breakpoints.items) |breakpoint| {
            if (std.mem.eql(u8, breakpoint.canonical_id orelse "", "bp-b")) break :blk breakpoint.remove_failed;
        }
        break :blk false;
    };
    harness.bridge.mutex.unlock();
    try std.testing.expect(pending_breakpoint_failed);
}

test "URL breakpoint removal waits for every known id before replying" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("result") != null);
}

test "URL breakpoint removal waits for a late replay id before succeeding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-late-replay\",\"locations\":[]}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());
}

test "a late replay that repeats an already removed id is not removed twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), commands.items.len);
}

test "a remove reply without a result is reported as unconfirmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(1, "{\"result\":null}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
}

test "a registered remove is answered and unregistered when relay serialization runs out of memory" {
    var reached_serialization_failure = false;
    var offset: usize = 0;
    while (offset < 64 and !reached_serialization_failure) : (offset += 1) {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var failing = FailOnceAllocator{ .backing = std.testing.allocator };
        var harness = try Harness.createWithDurable(arena.allocator(), failing.allocator());
        defer harness.deinit();
        harness.bridge.openSession(1);
        harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
        try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
        failing.fail_at = failing.allocations + offset;

        harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
        if (!failing.failed) continue;
        const reply = try harness.frontend.replyFor(arena.allocator(), 52);
        if (reply) |value| {
            const error_value = value.object.get("error") orelse continue;
            const message = error_value.object.get("message") orelse continue;
            if (message == .string and std.mem.eql(u8, message.string, "Could not prepare breakpoint removal request")) {
                try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
                try std.testing.expectEqual(@as(usize, 1), (try harness.relay.commands(arena.allocator())).items.len);
                reached_serialization_failure = true;
            }
        }
    }
    try std.testing.expect(reached_serialization_failure);
}

test "a registered remove gets an error while the allocator remains exhausted" {
    var reached_registered_failure = false;
    var offset: usize = 0;
    while (offset < 128 and !reached_registered_failure) : (offset += 1) {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var harness = try Harness.createWithDurable(arena.allocator(), failing.allocator());
        defer harness.deinit();
        harness.bridge.openSession(1);
        harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
        try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
        harness.frontend.capture_allocation_failures = true;
        failing.fail_index = failing.alloc_index + offset;

        harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
        if (!failing.has_induced_failure) continue;
        const text = harness.frontend.allocation_failure_message[0..harness.frontend.allocation_failure_message_len];
        if (std.mem.indexOf(u8, text, "Could not prepare breakpoint removal request") != null) {
            try std.testing.expectEqual(@as(usize, 0), harness.pendingCount());
            try std.testing.expectEqual(@as(usize, 1), (try harness.relay.commands(arena.allocator())).items.len);
            reached_registered_failure = true;
        }
    }
    try std.testing.expect(reached_registered_failure);
}

test "URL breakpoint removal reports an alias failure that arrives last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"replay alias removal failed\"}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
}

test "URL breakpoint removal waits for every replay alias in reply order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"9\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-replay-b\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(5, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(4, "{\"error\":{\"code\":-32000,\"message\":\"second replay alias removal failed\"}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
}

test "URL breakpoint removal reports an internal relay write failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    harness.relay.fail_replay_remove = true;
    const replies_before_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove + 1, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    const reply = try std.json.parseFromSlice(std.json.Value, arena.allocator(), harness.frontend.sent.items[harness.frontend.sent.items.len - 1].json, .{});
    try std.testing.expectEqual(@as(i64, 52), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("error") != null);
}

test "disconnect cancels a pending URL breakpoint removal response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");

    harness.bridge.closeSession(1);
    harness.bridge.openSession(2);
    const replies_after_close = harness.frontend.count();
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_after_close, harness.frontend.count());
    try std.testing.expectEqual(@as(usize, 1), harness.sessionCount());
}

test "Debugger.disable cancels a pending URL breakpoint removal once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const before_disable = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    try std.testing.expectEqual(before_disable + 1, harness.frontend.count());

    try harness.replyTo(4, "{\"result\":{}}");
    try std.testing.expectEqual(before_disable + 2, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(before_disable + 2, harness.frontend.count());
}

test "a remove started during Debugger.disable completes when disable succeeds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const replies_before = harness.frontend.count();

    try harness.replyTo(4, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before, harness.frontend.count());
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before + 2, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before + 2, harness.frontend.count());
}

test "a disable reply before write commit cannot change the remove cancellation result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
        }
    };
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    var disable_relay_id: ?u64 = null;
    harness.bridge.mutex.lock();
    var pending = harness.bridge.pending.iterator();
    while (pending.next()) |entry| if (entry.value_ptr.kind == .debugger_disable) {
        disable_relay_id = entry.key_ptr.*;
        break;
    };
    harness.bridge.mutex.unlock();
    const relay_id = disable_relay_id orelse return error.MissingDisablePending;
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{relay_id});
    harness.bridge.deliver(reply);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();

    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("error") != null);

    var after_commit = try Harness.create(arena.allocator());
    defer after_commit.deinit();
    after_commit.bridge.openSession(2);
    after_commit.bridge.onMessage(2, "{\"id\":61,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try after_commit.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    after_commit.bridge.onMessage(2, "{\"id\":62,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    after_commit.bridge.onMessage(2, "{\"id\":63,\"method\":\"Debugger.disable\"}");
    try after_commit.replyTo(2, "{\"result\":{}} ");
    const after_commit_remove = (try after_commit.frontend.replyFor(arena.allocator(), 62)) orelse return error.MissingAfterCommitRemoveReply;
    try std.testing.expect(after_commit_remove.object.get("error") != null);
}

test "a remove reply cannot complete while disable cancellation is pending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
        }
    };
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    var disable_relay_id: ?u64 = null;
    harness.bridge.mutex.lock();
    var pending = harness.bridge.pending.iterator();
    while (pending.next()) |entry| if (entry.value_ptr.kind == .debugger_disable) {
        disable_relay_id = entry.key_ptr.*;
        break;
    };
    harness.bridge.mutex.unlock();
    const relay_id = disable_relay_id orelse return error.MissingDisablePending;
    const disable_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{relay_id});
    harness.bridge.deliver(disable_reply);
    try harness.replyTo(1, "{\"result\":{}} ");
    const early_remove_reply = try harness.frontend.replyFor(arena.allocator(), 52);

    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    try std.testing.expect(early_remove_reply == null);
    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("error") != null);
    harness.bridge.mutex.lock();
    const breakpoint_count = harness.bridge.url_breakpoints.items.len;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), breakpoint_count);
}

test "a remove fully replied during a failed disable completes after cancellation clears" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
        }
    };
    harness.relay.fail_disable = true;
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));
    try harness.replyTo(1, "{\"result\":{}} ");
    const early_remove_reply = try harness.frontend.replyFor(arena.allocator(), 52);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();

    try std.testing.expect(early_remove_reply == null);
    const settled = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveCompletion;
    try std.testing.expect(settled.object.get("result") != null);
}

test "a failed newer disable settles an earlier confirmed remove in either reply order" {
    const PendingIds = struct {
        fn forClient(bridge: *cdp.Bridge, client_id: i64) ?u64 {
            bridge.mutex.lock();
            defer bridge.mutex.unlock();
            var iterator = bridge.pending.iterator();
            while (iterator.next()) |entry| {
                if (entry.value_ptr.client_id == client_id and entry.value_ptr.kind == .debugger_disable) return entry.key_ptr.*;
            }
            return null;
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var early = try Harness.create(arena.allocator());
    defer early.deinit();
    early.bridge.openSession(1);
    early.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try early.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    early.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    early.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    early.relay.fail_disable = true;
    early.relay.hold_disable.store(true, .release);
    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.disable\"}");
        }
    };
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = early.bridge }});
    var waited: usize = 0;
    while (!early.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(early.relay.disable_entered.load(.acquire));
    const early_d1 = PendingIds.forClient(early.bridge, 52) orelse return error.MissingFirstDisablePending;
    const d1_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{early_d1});
    early.bridge.deliver(d1_reply);
    const early_remove_reply = try early.frontend.replyFor(arena.allocator(), 53);
    early.relay.disable_released.store(true, .release);
    disable_thread.join();
    try std.testing.expect(early_remove_reply == null);
    const settled_early = (try early.frontend.replyFor(arena.allocator(), 53)) orelse return error.MissingEarlyRemoveCompletion;
    try std.testing.expect(settled_early.object.get("result") != null);

    var late = try Harness.create(arena.allocator());
    defer late.deinit();
    late.bridge.openSession(2);
    late.bridge.onMessage(2, "{\"id\":61,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try late.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}} ");
    late.bridge.onMessage(2, "{\"id\":62,\"method\":\"Debugger.disable\"}");
    late.bridge.onMessage(2, "{\"id\":63,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    const late_d1 = PendingIds.forClient(late.bridge, 62) orelse return error.MissingLateFirstDisablePending;
    late.relay.fail_disable = true;
    late.bridge.onMessage(2, "{\"id\":64,\"method\":\"Debugger.disable\"}");
    const late_d1_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{}}}}", .{late_d1});
    late.bridge.deliver(late_d1_reply);
    const settled_late = (try late.frontend.replyFor(arena.allocator(), 63)) orelse return error.MissingLateRemoveCompletion;
    try std.testing.expect(settled_late.object.get("result") != null);
}

test "a failed debugger disable leaves an in flight remove transaction intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const replies_before_disable = harness.frontend.count();

    harness.relay.fail_disable = true;
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    harness.relay.fail_disable = false;
    try std.testing.expectEqual(replies_before_disable + 1, harness.frontend.count());
    const disable_reply = (try harness.frontend.replyFor(arena.allocator(), 53)) orelse return error.MissingDisableFailureReply;
    try std.testing.expect(disable_reply.object.get("error") != null);

    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_disable + 2, harness.frontend.count());
    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 52)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("result") != null);
}

test "a replay completing during a failed disable does not remove an active breakpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    const commands = try harness.relay.commands(arena.allocator());
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    const replay_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{\"breakpointId\":\"bp-replay\",\"locations\":[{{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}]}}}}", .{replay.value.object.get("id").?.integer});

    var replay_done = std.atomic.Value(bool).init(false);
    const FailureGate = struct {
        done: *std.atomic.Value(bool),

        fn wait(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var waited: usize = 0;
            while (!self.done.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var failure_gate = FailureGate{ .done = &replay_done };
    cdp.test_disable_write_failure_hook_context = &failure_gate;
    cdp.test_disable_write_failure_hook = FailureGate.wait;
    defer {
        cdp.test_disable_write_failure_hook = null;
        cdp.test_disable_write_failure_hook_context = null;
        harness.relay.disable_released.store(true, .release);
    }

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
        }
    };
    const ReplayThread = struct {
        bridge: *cdp.Bridge,
        reply: []const u8,
        done: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.bridge.deliver(self.reply);
            self.done.store(true, .release);
        }
    };

    harness.relay.fail_disable = true;
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    const replay_thread = try std.Thread.spawn(.{}, ReplayThread.run, .{ReplayThread{ .bridge = harness.bridge, .reply = replay_reply, .done = &replay_done }});
    waited = 0;
    var replay_settled = false;
    while (!replay_settled and waited < 2000) : (waited += 1) {
        harness.bridge.mutex.lock();
        replay_settled = harness.bridge.url_breakpoints.items[0].pending == 0;
        harness.bridge.mutex.unlock();
        if (!replay_settled) zev.sleepMilliseconds(1);
    }
    try std.testing.expect(replay_settled);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    replay_thread.join();

    const commands_after = try harness.relay.commands(arena.allocator());
    try std.testing.expect(replay_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), commands_after.items.len);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].active);
    try std.testing.expectEqual(@as(u32, 0), harness.bridge.url_breakpoints.items[0].remove_pending);
}

test "an initial breakpoint reply during a failed disable keeps queued scripts for replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    const commands = try harness.relay.commands(arena.allocator());
    const initial = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    const initial_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"result\":{{\"breakpointId\":\"bp-client\",\"locations\":[]}}}}", .{initial.value.object.get("id").?.integer});

    var reply_done = std.atomic.Value(bool).init(false);
    const FailureGate = struct {
        done: *std.atomic.Value(bool),
        fn wait(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var waited: usize = 0;
            while (!self.done.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var failure_gate = FailureGate{ .done = &reply_done };
    cdp.test_disable_write_failure_hook_context = &failure_gate;
    cdp.test_disable_write_failure_hook = FailureGate.wait;
    defer {
        cdp.test_disable_write_failure_hook = null;
        cdp.test_disable_write_failure_hook_context = null;
        harness.relay.disable_released.store(true, .release);
    }

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
        }
    };
    const ReplyThread = struct {
        bridge: *cdp.Bridge,
        reply: []const u8,
        done: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.bridge.deliver(self.reply);
            self.done.store(true, .release);
        }
    };

    harness.relay.fail_disable = true;
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    const reply_thread = try std.Thread.spawn(.{}, ReplyThread.run, .{ReplyThread{ .bridge = harness.bridge, .reply = initial_reply, .done = &reply_done }});
    waited = 0;
    var initial_settled = false;
    while (!initial_settled and waited < 2000) : (waited += 1) {
        harness.bridge.mutex.lock();
        initial_settled = harness.bridge.url_breakpoints.items[0].pending == 0 and harness.bridge.url_breakpoints.items[0].ready;
        harness.bridge.mutex.unlock();
        if (!initial_settled) zev.sleepMilliseconds(1);
    }
    try std.testing.expect(initial_settled);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    reply_thread.join();

    const commands_after = try harness.relay.commands(arena.allocator());
    try std.testing.expect(reply_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), commands_after.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands_after.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", replay.value.object.get("method").?.string);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].active);
    try std.testing.expectEqual(@as(u32, 1), harness.bridge.url_breakpoints.items[0].pending);
}

test "an initial breakpoint error during a failed disable stays inactive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    const commands = try harness.relay.commands(arena.allocator());
    const initial = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[0], .{});
    const initial_reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"initial set failed\"}}}}", .{initial.value.object.get("id").?.integer});

    var reply_done = std.atomic.Value(bool).init(false);
    const FailureGate = struct {
        done: *std.atomic.Value(bool),
        fn wait(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var waited: usize = 0;
            while (!self.done.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var failure_gate = FailureGate{ .done = &reply_done };
    cdp.test_disable_write_failure_hook_context = &failure_gate;
    cdp.test_disable_write_failure_hook = FailureGate.wait;
    defer {
        cdp.test_disable_write_failure_hook = null;
        cdp.test_disable_write_failure_hook_context = null;
        harness.relay.disable_released.store(true, .release);
    }

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
        }
    };
    const ReplyThread = struct {
        bridge: *cdp.Bridge,
        reply: []const u8,
        done: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.bridge.deliver(self.reply);
            self.done.store(true, .release);
        }
    };

    harness.relay.fail_disable = true;
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    const reply_thread = try std.Thread.spawn(.{}, ReplyThread.run, .{ReplyThread{ .bridge = harness.bridge, .reply = initial_reply, .done = &reply_done }});
    waited = 0;
    var initial_settled = false;
    while (!initial_settled and waited < 2000) : (waited += 1) {
        harness.bridge.mutex.lock();
        initial_settled = harness.bridge.url_breakpoints.items[0].pending == 0;
        harness.bridge.mutex.unlock();
        if (!initial_settled) zev.sleepMilliseconds(1);
    }
    try std.testing.expect(initial_settled);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    reply_thread.join();

    try std.testing.expect(reply_done.load(.acquire));
    harness.bridge.mutex.lock();
    const breakpoint_count = harness.bridge.url_breakpoints.items.len;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), breakpoint_count);
}

test "a remove during disable still removes a replay alias before succeeding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(3, "{\"result\":{}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 5), commands.items.len);
    const replay_alias_remove = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[4], .{});
    try std.testing.expectEqualStrings("Debugger.removeBreakpoint", replay_alias_remove.value.object.get("method").?.string);
    try std.testing.expectEqualStrings("bp-replay", replay_alias_remove.value.object.get("params").?.object.get("breakpointId").?.string);
    try harness.replyTo(4, "{\"result\":{}}");
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"disable failed\"}}");
    const remove_reply = (try harness.frontend.replyFor(arena.allocator(), 53)) orelse return error.MissingRemoveReply;
    try std.testing.expect(remove_reply.object.get("result") != null);
}

test "a script parsed during a failed disable is replayed after the write fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");

    var event_done = std.atomic.Value(bool).init(false);
    const FailureGate = struct {
        done: *std.atomic.Value(bool),
        fn wait(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var waited: usize = 0;
            while (!self.done.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var failure_gate = FailureGate{ .done = &event_done };
    cdp.test_disable_write_failure_hook_context = &failure_gate;
    cdp.test_disable_write_failure_hook = FailureGate.wait;
    defer {
        cdp.test_disable_write_failure_hook = null;
        cdp.test_disable_write_failure_hook_context = null;
        harness.relay.disable_released.store(true, .release);
    }

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
        }
    };
    const ScriptThread = struct {
        bridge: *cdp.Bridge,
        done: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
            self.done.store(true, .release);
        }
    };

    harness.relay.fail_disable = true;
    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));

    const script_thread = try std.Thread.spawn(.{}, ScriptThread.run, .{ScriptThread{ .bridge = harness.bridge, .done = &event_done }});
    waited = 0;
    var script_recorded = false;
    while (!script_recorded and waited < 2000) : (waited += 1) {
        harness.bridge.mutex.lock();
        script_recorded = harness.bridge.scripts.contains("8");
        harness.bridge.mutex.unlock();
        if (!script_recorded) zev.sleepMilliseconds(1);
    }
    try std.testing.expect(script_recorded);
    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    script_thread.join();

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expect(event_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const replay = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", replay.value.object.get("method").?.string);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].active);
}

test "a taken disable reply and the write commit produce the same final state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    const ReplyGate = struct {
        entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn block(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered.store(true, .release);
            var waited: usize = 0;
            while (!self.released.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
        }
    };
    var reply_gate = ReplyGate{};
    cdp.test_pending_reply_hook_context = &reply_gate;
    cdp.test_pending_reply_hook = ReplyGate.block;
    defer {
        cdp.test_pending_reply_hook = null;
        cdp.test_pending_reply_hook_context = null;
        reply_gate.released.store(true, .release);
        harness.relay.disable_released.store(true, .release);
    }

    const DisableThread = struct {
        bridge: *cdp.Bridge,
        fn run(self: @This()) void {
            self.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
        }
    };
    const ReplyThread = struct {
        bridge: *cdp.Bridge,
        reply: []const u8,
        fn run(self: @This()) void {
            self.bridge.deliver(self.reply);
        }
    };

    harness.relay.hold_disable.store(true, .release);
    const disable_thread = try std.Thread.spawn(.{}, DisableThread.run, .{DisableThread{ .bridge = harness.bridge }});
    var waited: usize = 0;
    while (!harness.relay.disable_entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(harness.relay.disable_entered.load(.acquire));
    var disable_relay_id: ?u64 = null;
    harness.bridge.mutex.lock();
    var pending = harness.bridge.pending.iterator();
    while (pending.next()) |entry| if (entry.value_ptr.kind == .debugger_disable) {
        disable_relay_id = entry.key_ptr.*;
        break;
    };
    harness.bridge.mutex.unlock();
    const relay_id = disable_relay_id orelse return error.MissingDisablePending;
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"disable failed\"}}}}", .{relay_id});
    const reply_thread = try std.Thread.spawn(.{}, ReplyThread.run, .{ReplyThread{ .bridge = harness.bridge, .reply = reply }});
    waited = 0;
    while (!reply_gate.entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(reply_gate.entered.load(.acquire));

    harness.relay.disable_released.store(true, .release);
    disable_thread.join();
    reply_gate.released.store(true, .release);
    reply_thread.join();

    harness.bridge.mutex.lock();
    const breakpoint_count = harness.bridge.url_breakpoints.items.len;
    const active = if (breakpoint_count > 0) harness.bridge.url_breakpoints.items[0].active else false;
    const cleanup_failed = if (breakpoint_count > 0) harness.bridge.url_breakpoints.items[0].cleanup_failed else false;
    const write_pending = if (breakpoint_count > 0) harness.bridge.url_breakpoints.items[0].disable_write_pending else false;
    harness.bridge.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 1), breakpoint_count);
    try std.testing.expect(!active);
    try std.testing.expect(cleanup_failed);
    try std.testing.expect(!write_pending);

    cdp.test_pending_reply_hook = null;
    cdp.test_pending_reply_hook_context = null;
    var after_commit = try Harness.create(arena.allocator());
    defer after_commit.deinit();
    after_commit.bridge.openSession(2);
    after_commit.bridge.onMessage(2, "{\"id\":61,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try after_commit.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    after_commit.bridge.onMessage(2, "{\"id\":62,\"method\":\"Debugger.disable\"}");
    try after_commit.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"disable failed\"}}");
    after_commit.bridge.mutex.lock();
    const after_commit_active = after_commit.bridge.url_breakpoints.items[0].active;
    const after_commit_cleanup_failed = after_commit.bridge.url_breakpoints.items[0].cleanup_failed;
    const after_commit_write_pending = after_commit.bridge.url_breakpoints.items[0].disable_write_pending;
    after_commit.bridge.mutex.unlock();
    try std.testing.expectEqual(active, after_commit_active);
    try std.testing.expectEqual(cleanup_failed, after_commit_cleanup_failed);
    try std.testing.expectEqual(write_pending, after_commit_write_pending);
}

test "Debugger.disable stops accepting removes before completing collected removals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"a.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-a-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"b.js\",\"lineNumber\":3}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[{\"scriptId\":\"9\",\"lineNumber\":3,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    harness.frontend.reenter_bridge = harness.bridge;
    harness.frontend.reenter_payload = "{\"id\":55,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-b\"}}";

    try harness.replyTo(3, "{\"result\":{}}");
    const rejected = try harness.frontend.replyFor(arena.allocator(), 55);
    try std.testing.expect(rejected != null);
    try std.testing.expect(rejected.?.object.get("error") != null);
}

test "an inactive breakpoint replay without an id makes removal fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");

    const replies_before_remove = harness.frontend.count();
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(1, "{\"result\":null}");
    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("error") != null);
}

test "Debugger.disable with no result leaves breakpoint cleanup unconfirmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(1, "{\"result\":null}");

    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("error") != null);
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    const remove_reply = try harness.frontend.replyFor(arena.allocator(), 53);
    try std.testing.expect(remove_reply != null);
    try std.testing.expect(remove_reply.?.object.get("error") != null);
}

test "a delayed disable reply does not clear breakpoints created after its request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.enable\"}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":55,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"b.js\",\"lineNumber\":3}}");

    try harness.replyTo(1, "{\"result\":{}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(6, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"b.js\",\"endLine\":4}}");
    try harness.replyTo(5, "{\"result\":{}}");

    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 8), commands.items.len);
    const last = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[7], .{});
    try std.testing.expectEqualStrings("Debugger.setBreakpointByUrl", last.value.object.get("method").?.string);
}

test "a failed debugger disable preserves a deferred pause until its replay resolves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}} ");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"disable failed\"}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(usize, 1), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    const paused = pausedEventJson(harness.frontend.sent.items, arena.allocator()) orelse return error.MissingPause;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), paused, .{});
    try std.testing.expectEqualStrings("bp-client", parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string);
}

test "queued pauses keep their alias generation after remove and id reuse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":1}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-b\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"shared.js\",\"endLine\":4}}");
    try harness.replyTo(2, "{\"result\":{\"breakpointId\":\"relay-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}]}}");

    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-b\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-b\"]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}]}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);

    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-a\"}}");
    try harness.replyTo(4, "{\"result\":{}}");
    try harness.replyTo(5, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.url_breakpoints.items.len);
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":3}}");
    try harness.replyTo(6, "{\"result\":{\"breakpointId\":\"bp-c\",\"locations\":[]}}");
    var c_replay_pending = false;
    harness.bridge.mutex.lock();
    for (harness.bridge.url_breakpoints.items) |breakpoint| {
        if (breakpoint.canonical_id) |id| {
            if (std.mem.eql(u8, id, "bp-c")) c_replay_pending = breakpoint.pending != 0;
        }
    }
    harness.bridge.mutex.unlock();
    try std.testing.expect(c_replay_pending);
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":3,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-a\"]}}");
    try harness.replyTo(7, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":3,\"columnNumber\":0}]}}");
    try harness.replyTo(3, "{\"result\":{\"breakpointId\":\"relay-b\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");

    try std.testing.expectEqual(@as(usize, 3), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    var pause_index: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        const hit = parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string;
        if (pause_index == 0) {
            try std.testing.expectEqualStrings("bp-b", hit);
        } else if (pause_index == 1) {
            try std.testing.expectEqualStrings("bp-a", hit);
        } else {
            try std.testing.expectEqualStrings("bp-c", hit);
        }
        pause_index += 1;
    }
    harness.bridge.onMessage(1, "{\"id\":55,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-c\"}}");
    try harness.replyTo(8, "{\"result\":{}}");
    try harness.replyTo(9, "{\"result\":{}}");
    const commands = try harness.relay.commands(arena.allocator());
    const new_alias_remove = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[8], .{});
    try std.testing.expectEqualStrings("bp-a", new_alias_remove.value.object.get("params").?.object.get("breakpointId").?.string);
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.url_breakpoints.items.len);
}

test "an old disable reply does not clear a later breakpoint pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":1}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-old\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"7\",\"url\":\"shared.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"relay-old\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":1,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.enable\"}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"shared.js\",\"lineNumber\":2}}");
    try harness.replyTo(6, "{\"result\":{\"breakpointId\":\"bp-new\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"shared.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-new\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-new\"]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-old\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-old\"]}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);
    var found_disable_pending = false;
    var has_disable_generation = false;
    var disable_event_cutoff: u64 = 0;
    var pending_it = harness.bridge.pending.iterator();
    while (pending_it.next()) |entry| {
        if (entry.value_ptr.kind != .debugger_disable) continue;
        found_disable_pending = true;
        has_disable_generation = entry.value_ptr.disable_generation != null;
        disable_event_cutoff = entry.value_ptr.disable_event_cutoff;
    }
    try std.testing.expect(found_disable_pending);
    try std.testing.expect(has_disable_generation);
    try std.testing.expectEqual(@as(u64, 0), disable_event_cutoff);
    try std.testing.expectEqual(@as(u64, 1), harness.bridge.deferred_breakpoint_events.items[0].sequence);
    try std.testing.expectEqual(@as(u64, 2), harness.bridge.deferred_breakpoint_events.items[1].sequence);

    try harness.replyToMethod("Debugger.disable", null, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 2), harness.bridge.deferred_breakpoint_events.items.len);
    try harness.replyToMethod("Debugger.setBreakpointByUrl", null, "{\"result\":{\"breakpointId\":\"relay-new-script7\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try harness.replyToMethod("Debugger.setBreakpointByUrl", null, "{\"result\":{\"breakpointId\":\"relay-new\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    try std.testing.expectEqual(@as(u32, 0), harness.bridge.url_breakpoints.items[0].pending);
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(usize, 2), countPausedEvents(harness.frontend.sent.items, arena.allocator()));
    var pause_index: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{});
        const method = parsed.value.object.get("method") orelse continue;
        if (method != .string or !std.mem.eql(u8, method.string, "Debugger.paused")) continue;
        const hit = parsed.value.object.get("params").?.object.get("hitBreakpoints").?.array.items[0].string;
        if (pause_index == 0) try std.testing.expectEqualStrings("bp-new", hit) else try std.testing.expectEqualStrings("bp-old", hit);
        pause_index += 1;
    }
}

test "a synchronous debugger disable write failure replies and preserves deferred pauses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-replay\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-replay\"]}}");
    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);

    harness.relay.fail_disable = true;
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");

    try std.testing.expectEqual(@as(usize, 1), harness.bridge.deferred_breakpoint_events.items.len);
    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("error") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.pendingCount());
    try std.testing.expect(!harness.bridge.url_breakpoints.items[0].disable_pending);
    try std.testing.expect(harness.bridge.url_breakpoints.items[0].active);
}

test "a later disable failure cannot undo an earlier confirmed disable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");

    try harness.replyTo(1, "{\"result\":{}}");
    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"later disable failed\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "an earlier disable success clears state after a later disable error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[{\"scriptId\":\"7\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");

    try harness.replyTo(2, "{\"error\":{\"code\":-32000,\"message\":\"later disable failed\"}}");
    try harness.replyTo(1, "{\"result\":{}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "a later disable error and request preserve confirmed cleanup with replay pending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"7\",\"url\":\"a.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(2, "{\"result\":{}}");
    harness.bridge.onMessage(1, "{\"id\":54,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(3, "{\"error\":{\"code\":-32000,\"message\":\"later disable failed\"}}");
    try harness.replyTo(4, "{\"error\":{\"code\":-32000,\"message\":\"new disable failed\"}}");

    harness.bridge.mutex.lock();
    const breakpoint = harness.bridge.url_breakpoints.items[0];
    const disable_confirmed = breakpoint.disable_confirmed;
    const cleanup_failed = breakpoint.cleanup_failed;
    harness.bridge.mutex.unlock();
    try std.testing.expect(disable_confirmed);
    try std.testing.expect(!cleanup_failed);
}

test "a later disable error drops a confirmed breakpoint after replay settles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"a.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-a\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"7\",\"url\":\"a.js\",\"endLine\":4}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(2, "{\"result\":{}}");
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    try harness.replyTo(1, "{\"result\":null}");
    try harness.replyTo(3, "{\"error\":{\"code\":-32000,\"message\":\"later disable failed\"}}");
    try std.testing.expectEqual(@as(usize, 0), harness.bridge.url_breakpoints.items.len);
}

test "a claimed remove reply is not forwarded again after disable cancels it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");

    const commands = try harness.relay.commands(arena.allocator());
    var primary = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{});
    const relay_id: u64 = @intCast(primary.value.object.get("id").?.integer);
    harness.bridge.mutex.lock();
    const taken = harness.bridge.pending.fetchRemove(relay_id) orelse return error.MissingPendingReply;
    harness.bridge.mutex.unlock();

    const replies_before_disable = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.disable\"}");
    try std.testing.expectEqual(replies_before_disable + 1, harness.frontend.count());
    try harness.replyTo(4, "{\"result\":{}}");
    const replies_after_disable = harness.frontend.count();

    harness.bridge.mutex.lock();
    try harness.bridge.pending.put(harness.bridge.allocator, relay_id, taken.value);
    harness.bridge.mutex.unlock();
    try harness.replyTo(3, "{\"result\":{}}");
    try std.testing.expectEqual(replies_after_disable, harness.frontend.count());
}

test "a second remove does not replace the pending request id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":4}}");
    try harness.replyTo(1, "{\"result\":{\"breakpointId\":\"bp-replay\",\"locations\":[{\"scriptId\":\"8\",\"lineNumber\":2,\"columnNumber\":0}]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const before_second_remove = harness.frontend.count();
    harness.bridge.onMessage(1, "{\"id\":53,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try std.testing.expectEqual(before_second_remove + 1, harness.frontend.count());
    try harness.replyTo(3, "{\"result\":{}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(before_second_remove + 2, harness.frontend.count());

    harness.frontend.mutex.lock();
    defer harness.frontend.mutex.unlock();
    var first_reply_count: usize = 0;
    var second_reply_count: usize = 0;
    for (harness.frontend.sent.items) |entry| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), entry.json, .{}) catch continue;
        if (parsed.value != .object or parsed.value.object.get("method") != null) continue;
        if (parsed.value.object.get("id")) |id| {
            if (id == .integer and id.integer == 52) first_reply_count += 1;
            if (id == .integer and id.integer == 53) second_reply_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), first_reply_count);
    try std.testing.expectEqual(@as(usize, 1), second_reply_count);
}

test "an explicit duplicate replay error is harmless after a hit and primary removal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-client\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-client\"]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    const replies_before_remove = harness.frontend.count();

    try harness.replyTo(2, "{\"result\":{}}");
    try std.testing.expectEqual(replies_before_remove, harness.frontend.count());
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"Breakpoint for given location already exists.\"}}");
    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("result") != null);
    try std.testing.expect(reply.?.object.get("error") == null);
}

test "an unrelated replay error still fails removal after a hit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);

    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":0}}");
    try harness.replyTo(0, "{\"result\":{\"breakpointId\":\"bp-client\",\"locations\":[]}}");
    harness.bridge.deliver("{\"method\":\"Debugger.scriptParsed\",\"params\":{\"scriptId\":\"8\",\"url\":\"late.js\",\"endLine\":1}}");
    harness.bridge.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"bp-client\"},\"callFrames\":[{\"callFrameId\":\"frame-1\",\"location\":{\"scriptId\":\"8\",\"lineNumber\":0,\"columnNumber\":0}}],\"hitBreakpoints\":[\"bp-client\"]}}");
    harness.bridge.onMessage(1, "{\"id\":52,\"method\":\"Debugger.removeBreakpoint\",\"params\":{\"breakpointId\":\"bp-client\"}}");
    try harness.replyTo(2, "{\"result\":{}}");
    try harness.replyTo(1, "{\"error\":{\"code\":-32000,\"message\":\"replay rejected after target paused\"}}");

    const reply = try harness.frontend.replyFor(arena.allocator(), 52);
    try std.testing.expect(reply != null);
    try std.testing.expect(reply.?.object.get("error") != null);
}

test "an over-budget late replay id is freed when alias tracking fails" {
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

    const oversized_id = try arena.allocator().alloc(u8, 4 * 1024 * 1024 + 128);
    @memset(oversized_id, 'x');
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"result\":{{\"breakpointId\":\"{s}\",\"locations\":[]}}}}", .{oversized_id});
    try harness.replyTo(1, reply);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 4), commands.items.len);
    const recovery = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[3], .{});
    try std.testing.expectEqualStrings("Debugger.resume", recovery.value.object.get("method").?.string);
}

test "an over-budget initial breakpoint id is freed when alias tracking fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var harness = try Harness.create(arena.allocator());
    defer harness.deinit();
    harness.bridge.openSession(1);
    harness.bridge.onMessage(1, "{\"id\":51,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"late.js\",\"lineNumber\":2}}");

    const oversized_id = try arena.allocator().alloc(u8, 4 * 1024 * 1024 + 128);
    @memset(oversized_id, 'x');
    const reply = try std.fmt.allocPrint(arena.allocator(), "{{\"result\":{{\"breakpointId\":\"{s}\",\"locations\":[]}}}}", .{oversized_id});
    try harness.replyTo(0, reply);
    const commands = try harness.relay.commands(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), commands.items.len);
    const recovery = try std.json.parseFromSlice(std.json.Value, arena.allocator(), commands.items[1], .{});
    try std.testing.expectEqualStrings("Debugger.resume", recovery.value.object.get("method").?.string);
}
