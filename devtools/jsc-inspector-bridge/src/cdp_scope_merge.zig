//! Lexical scope partner tracking and Runtime.getProperties merging.

const std = @import("std");
const transport = @import("inspector_transport");
const adapters = @import("cdp_adapters.zig");
const reply = @import("cdp_reply.zig");
const protocol = @import("cdp_protocol.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

/// Owned copy of the paired object id. The map entry can be replaced by a later pause while the request is in flight.
pub fn scopePartner(self: *Bridge, object_id: []const u8) ?[]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();
    const partner = self.scope_merges.get(object_id) orelse return null;
    return self.allocator.dupe(u8, partner) catch null;
}

pub fn clearScopeMerges(self: *Bridge) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    clearScopeMergesLocked(self);
}

pub fn clearScopeMergesLocked(self: *Bridge) void {
    var iterator = self.scope_merges.iterator();
    while (iterator.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    self.scope_merges.clearRetainingCapacity();
}

pub fn recordScopeMerge(self: *Bridge, local_id: []const u8, block_id: []const u8) void {
    const key = self.allocator.dupe(u8, local_id) catch return;
    const value = self.allocator.dupe(u8, block_id) catch {
        self.allocator.free(key);
        return;
    };
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.scope_merges.fetchPut(self.allocator, key, value) catch null) |previous| {
        self.allocator.free(previous.key);
        self.allocator.free(previous.value);
    }
}

pub fn startMergedProperties(self: *Bridge, session_id: transport.SessionId, id: std.json.Value, params: std.json.Value, primary: []const u8, secondary: []const u8) void {
    const client_id: i64 = switch (id) {
        .integer => |value| value,
        else => return reply.replyError(self, session_id, id, -32602, "Invalid request id"),
    };
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();

    self.frontend_mutex.lock();

    self.mutex.lock();
    var attached = false;
    var detach_sent = false;
    for (self.sessions.items) |session| if (session.id == session_id) {
        attached = true;
        detach_sent = session.detach_sent;
        break;
    };
    const recovering = if (self.recovery) |recovery| recovery.session == session_id else false;
    if (!attached or recovering or detach_sent) {
        self.mutex.unlock();
        self.frontend_mutex.unlock();
        if (recovering) return reply.replyError(self, session_id, id, -32000, "Session is detaching while target recovery is pending");
        if (attached and detach_sent) return reply.replyError(self, session_id, id, -32000, "The relay session has been detached");
        return;
    }
    const merge_id = self.next_merge;
    self.next_merge += 1;
    self.merges.put(self.allocator, merge_id, .{ .session = session_id, .client_id = client_id }) catch {
        self.mutex.unlock();
        self.frontend_mutex.unlock();
        return reply.replyError(self, session_id, id, -32603, "Merge state unavailable");
    };
    self.mutex.unlock();

    const ids = [_][]const u8{ primary, secondary };
    for (ids) |object_id| {
        var filtered_params = protocol.translateParams(arena.allocator(), "Runtime.getProperties", params) catch {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not encode the scope property request");
        };
        if (filtered_params == null or filtered_params.? != .object) {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not encode the scope property request");
        }
        filtered_params.?.object.put(arena.allocator(), "objectId", .{ .string = object_id }) catch {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not encode the scope property request");
        };
        var envelope = std.json.ObjectMap{};
        const relay_id = reply.register(self, session_id, client_id, .get_properties, merge_id, null, null, null);
        if (relay_id == 0) {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not track the scope property request");
        }
        envelope.put(arena.allocator(), "id", .{ .integer = @intCast(relay_id) }) catch {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not encode the scope property request");
        };
        envelope.put(arena.allocator(), "method", .{ .string = "Runtime.getProperties" }) catch {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not encode the scope property request");
        };
        envelope.put(arena.allocator(), "params", filtered_params.?) catch {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not encode the scope property request");
        };
        var writer: std.Io.Writer.Allocating = .init(arena.allocator());
        std.json.Stringify.value(std.json.Value{ .object = envelope }, .{}, &writer.writer) catch {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not encode the scope property request");
        };
        if (!self.relay.sendData(&self.target, writer.written())) {
            self.frontend_mutex.unlock();
            return failMergedProperties(self, merge_id, session_id, client_id, "Could not send the scope property request");
        }
    }
    self.frontend_mutex.unlock();
}

pub fn failMergedProperties(self: *Bridge, merge_id: u64, session: transport.SessionId, client_id: i64, message: []const u8) void {
    self.mutex.lock();
    if (self.merges.fetchRemove(merge_id)) |removed| {
        for (removed.value.parts) |part| if (part) |owned| self.allocator.free(owned);
    }
    while (true) {
        var pending_id: ?u64 = null;
        var iterator = self.pending.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.merge_id == merge_id) {
                pending_id = entry.key_ptr.*;
                break;
            }
        }
        const relay_id = pending_id orelse break;
        reply.removePendingLocked(self, relay_id);
    }
    self.mutex.unlock();
    reply.replyError(self, session, .{ .integer = client_id }, -32000, message);
}

pub fn mergePart(self: *Bridge, merge_id: u64, object: std.json.ObjectMap) void {
    const properties = extractProperties(self.allocator, object);
    self.mutex.lock();
    const entry = self.merges.getPtr(merge_id) orelse {
        self.mutex.unlock();
        if (properties) |owned| self.allocator.free(owned);
        adapters.logDrop("merged reply for an unknown merge");
        return;
    };
    const slot = entry.received;
    if (slot < entry.parts.len) entry.parts[slot] = properties else if (properties) |owned| self.allocator.free(owned);
    entry.received += 1;
    if (entry.received < entry.parts.len) {
        self.mutex.unlock();
        return;
    }
    const session = entry.session;
    const client_id = entry.client_id;
    const first = entry.parts[0];
    const second = entry.parts[1];
    _ = self.merges.remove(merge_id);
    self.mutex.unlock();
    defer if (first) |owned| self.allocator.free(owned);
    defer if (second) |owned| self.allocator.free(owned);
    if (first == null and second == null) return reply.replyError(self, session, .{ .integer = client_id }, -32603, "Scope properties unavailable");

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var combined = std.json.Array.init(arena.allocator());
    for ([_]?[]const u8{ first, second }) |part| {
        const owned = part orelse continue;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), owned, .{}) catch continue;
        if (parsed != .array) continue;
        for (parsed.array.items) |item| combined.append(item) catch {};
    }
    var result_map = std.json.ObjectMap{};
    result_map.put(arena.allocator(), "result", .{ .array = combined }) catch return;
    var response = std.json.ObjectMap{};
    response.put(arena.allocator(), "id", .{ .integer = client_id }) catch return;
    response.put(arena.allocator(), "result", .{ .object = result_map }) catch return;
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    std.json.Stringify.value(std.json.Value{ .object = response }, .{}, &out.writer) catch return;
    reply.sendReply(self, session, client_id, out.written());
}

/// Serializes the `properties` array of a `Runtime.getProperties` reply, or null when the relay reported an error for that half.
fn extractProperties(allocator: Allocator, object: std.json.ObjectMap) ?[]u8 {
    const result_value = object.get("result") orelse return null;
    if (result_value != .object) return null;
    const properties = result_value.object.get("properties") orelse return null;
    if (properties != .array) return null;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(properties, .{}, &writer.writer) catch return null;
    return writer.toOwnedSlice() catch null;
}
