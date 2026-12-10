//! CDP reply serialization, session lookup, and pending-request registry helpers.

const std = @import("std");
const transport = @import("inspector_transport");
const local_reply = @import("local_reply.zig");
const adapters = @import("cdp_adapters.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

pub fn localReply(self: *Bridge, session_id: transport.SessionId, id: std.json.Value, name: []const u8) void {
    if (std.mem.eql(u8, name, "Schema.getDomains")) return replyResult(self, session_id, id, .domains_empty);
    if (std.mem.endsWith(u8, name, ".enable") or std.mem.endsWith(u8, name, ".disable")) return replyResult(self, session_id, id, .empty);
    if (std.mem.eql(u8, name, "Target.setAutoAttach") or std.mem.eql(u8, name, "Target.setDiscoverTargets")) return replyResult(self, session_id, id, .empty);
    if (std.mem.eql(u8, name, "Runtime.getHeapUsage")) return replyResult(self, session_id, id, .heap_usage_zero);
    replyError(self, session_id, id, -32601, "Method not found");
}

pub fn replyResult(self: *Bridge, session_id: transport.SessionId, id: std.json.Value, result: local_reply.Result) void {
    var writer: std.Io.Writer.Allocating = .init(self.allocator);
    defer writer.deinit();
    local_reply.write(&writer.writer, id, result) catch return;
    _ = self.frontend.sendText(session_id, writer.written());
}

pub fn replyError(self: *Bridge, session_id: transport.SessionId, id: ?std.json.Value, code: i64, message: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var object = std.json.ObjectMap{};
    if (id) |value| object.put(arena.allocator(), "id", value) catch return;
    var error_object = std.json.ObjectMap{};
    error_object.put(arena.allocator(), "code", .{ .integer = code }) catch return;
    error_object.put(arena.allocator(), "message", .{ .string = message }) catch return;
    object.put(arena.allocator(), "error", .{ .object = error_object }) catch return;
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return;
    _ = self.frontend.sendText(session_id, writer.written());
}

pub fn failRegisteredRemove(self: *Bridge, session: transport.SessionId, client_id: i64, relay_id: u64) void {
    self.mutex.lock();
    removePendingLocked(self, relay_id);
    self.mutex.unlock();
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Could not prepare breakpoint removal request\"}}}}", .{client_id}) catch {
        self.frontend.closeSession(session);
        return;
    };
    if (!self.frontend.sendText(session, json)) self.frontend.closeSession(session);
}

/// Answers a client, turning a message the transport cannot carry into an error reply so the request is not left hanging.
pub fn sendReply(self: *Bridge, session: transport.SessionId, client_id: i64, text: []const u8) void {
    if (text.len > types.max_frontend_bytes) {
        adapters.logDrop("reply larger than the transport accepts");
        return replyError(self, session, .{ .integer = client_id }, -32000, "Reply exceeds the CDP transport message limit");
    }
    if (!self.frontend.sendText(session, text)) {
        adapters.logDrop("reply the transport refused");
        return replyError(self, session, .{ .integer = client_id }, -32000, "Reply could not be queued for delivery");
    }
}

/// JSC keeps its single JavaScript context in the inspected process and never announces it, while CDP clients wait for `Runtime.executionContextCreated` before they can evaluate anything.
pub fn sendExecutionContext(self: *Bridge, session_id: transport.SessionId) void {
    const event = "{\"method\":\"Runtime.executionContextCreated\",\"params\":{\"context\":{\"id\":1,\"origin\":\"\",\"name\":\"jsbay\",\"uniqueId\":\"jsbay-context-1\",\"auxData\":{\"isDefault\":true,\"type\":\"default\"}}}}";
    _ = self.frontend.sendText(session_id, event);
}

pub fn broadcast(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap) void {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return;
    // Snapshot session ids before calling frontend.sendText so reentrant callbacks cannot self-deadlock `self.mutex`.
    var ids: [8]transport.SessionId = undefined;
    var count: usize = 0;
    self.mutex.lock();
    for (self.sessions.items) |session| {
        if (count == ids.len) break;
        ids[count] = session.id;
        count += 1;
    }
    self.mutex.unlock();
    for (ids[0..count]) |id| _ = self.frontend.sendText(id, writer.written());
}

/// The relay does not answer every resume or step command, sometimes only reporting `Debugger.resumed`. Answer the oldest outstanding such request so a client that waits for the reply does not hang; a relay reply that arrives later is dropped as already answered.
pub fn answerResume(self: *Bridge, owner: transport.SessionId) void {
    self.mutex.lock();
    var oldest: ?u64 = null;
    var iterator = self.pending.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.kind != .resume_like or entry.value_ptr.session != owner) continue;
        if (oldest == null or entry.key_ptr.* < oldest.?) oldest = entry.key_ptr.*;
    }
    const chosen = oldest orelse {
        self.mutex.unlock();
        return;
    };
    const pending = self.pending.fetchRemove(chosen) orelse {
        self.mutex.unlock();
        return;
    };
    self.mutex.unlock();
    freePending(self, pending.value);
    replyResult(self, pending.value.session, .{ .integer = pending.value.client_id }, .empty);
}

pub fn registerInternal(self: *Bridge) u64 {
    self.mutex.lock();
    defer self.mutex.unlock();
    const relay_id = self.next_id;
    self.next_id += 1;
    self.pending.put(self.allocator, relay_id, .{ .internal = true }) catch return 0;
    return relay_id;
}

pub fn inject(self: *Bridge, method: []const u8, params_json: []const u8, allocator: Allocator) void {
    const relay_id = registerInternal(self);
    if (relay_id == 0) return;
    const json = std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ relay_id, method, params_json }) catch {
        if (take(self, relay_id)) |pending| freePending(self, pending);
        return;
    };
    if (!self.relay.sendData(&self.target, json)) {
        if (take(self, relay_id)) |pending| freePending(self, pending);
    }
}

pub fn register(self: *Bridge, session_id: transport.SessionId, client_id: i64, kind: types.MethodKind, merge_id: u64, breakpoint_key: ?u64, script_id: ?[]const u8, direct_remove_id: ?[]const u8) u64 {
    self.mutex.lock();
    const relay_id = self.next_id;
    self.next_id += 1;
    var pending = types.Pending{
        .session = session_id,
        .session_generation = sessionGenerationLocked(self, session_id) orelse 0,
        .client_id = client_id,
        .kind = kind,
        .merge_id = merge_id,
        .breakpoint_key = breakpoint_key,
    };
    if (script_id) |value| {
        pending.breakpoint_script_id = if (cdp.takeTestRequestAllocationFailure(.direct_script_id)) null else self.allocator.dupe(u8, value) catch null;
        if (pending.breakpoint_script_id == null) {
            self.mutex.unlock();
            freePending(self, pending);
            return 0;
        }
    }
    if (direct_remove_id) |value| {
        pending.direct_remove_id = if (cdp.takeTestRequestAllocationFailure(.direct_remove_id)) null else self.allocator.dupe(u8, value) catch null;
        if (pending.direct_remove_id == null) {
            self.mutex.unlock();
            freePending(self, pending);
            return 0;
        }
        pending.direct_remove_revision = self.directBreakpointRevisionLocked(session_id, pending.session_generation, value);
    }
    if (cdp.takeTestRequestAllocationFailure(.pending_insert)) {
        self.mutex.unlock();
        freePending(self, pending);
        return 0;
    }
    self.pending.put(self.allocator, relay_id, pending) catch {
        self.mutex.unlock();
        freePending(self, pending);
        return 0;
    };
    self.mutex.unlock();
    return relay_id;
}

pub fn take(self: *Bridge, relay_id: u64) ?types.Pending {
    self.mutex.lock();
    defer self.mutex.unlock();
    const entry = self.pending.fetchRemove(relay_id) orelse return null;
    return entry.value;
}

pub fn removePendingLocked(self: *Bridge, relay_id: u64) void {
    const removed = self.pending.fetchRemove(relay_id) orelse return;
    freePending(self, removed.value);
}

pub fn removePendingEntryLocked(self: *Bridge, key: *u64, pending: *types.Pending) void {
    freePending(self, pending.*);
    self.pending.removeByPtr(key);
}

pub fn freePending(self: *Bridge, pending: types.Pending) void {
    if (pending.breakpoint_script_id) |script_id| self.allocator.free(script_id);
    if (pending.direct_remove_id) |id| self.allocator.free(id);
}

pub fn sessionGenerationLocked(self: *Bridge, session_id: transport.SessionId) ?u64 {
    for (self.sessions.items) |session| if (session.id == session_id) return session.generation;
    return null;
}

pub fn isCurrentSessionGeneration(self: *Bridge, session_id: transport.SessionId, generation: u64) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    return sessionGenerationLocked(self, session_id) == generation;
}

pub fn sessionAttached(self: *Bridge, id: transport.SessionId) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    for (self.sessions.items) |session| if (session.id == id) return true;
    return false;
}

pub fn activeSession(self: *Bridge) ?transport.SessionId {
    self.mutex.lock();
    defer self.mutex.unlock();
    return if (self.sessions.items.len == 0) null else self.sessions.items[0].id;
}
