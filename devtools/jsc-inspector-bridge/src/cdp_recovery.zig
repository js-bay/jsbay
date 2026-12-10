//! Bridge lifecycle setup/teardown, session ownership, and target breakpoint recovery.

const std = @import("std");
const transport = @import("inspector_transport");
const wir = @import("wir.zig");
const adapters = @import("cdp_adapters.zig");
const json_scan = @import("cdp_json_scan.zig");
const protocol = @import("cdp_protocol.zig");
const scripts = @import("cdp_scripts.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

pub fn start(allocator: Allocator, io: std.Io, client: *wir.Client, target: wir.Target, port: u16) !*Bridge {
    return startWithRequestTimeout(allocator, io, client, target, port, types.default_request_timeout_ms);
}

pub fn startWithRequestTimeout(allocator: Allocator, io: std.Io, client: *wir.Client, target: wir.Target, port: u16, request_timeout_ms: u64) !*Bridge {
    _ = io;
    // Each owner starts out as a local claim and moves into the bridge as soon as the bridge exists, so a failed start releases everything through exactly one path.
    var wire: ?*adapters.WireRelay = try allocator.create(adapters.WireRelay);
    errdefer if (wire) |owner| allocator.destroy(owner);
    wire.?.client = client;
    wire.?.application = target.application;
    var frontend_owner: ?*adapters.TransportFrontend = try allocator.create(adapters.TransportFrontend);
    errdefer if (frontend_owner) |owner| allocator.destroy(owner);
    frontend_owner.?.transport = try transport.Transport.init(allocator, port);
    errdefer if (frontend_owner) |owner| owner.transport.deinit();
    const self = try initWithRequestTimeout(allocator, wire.?.relay(), frontend_owner.?.frontend(), target, request_timeout_ms);
    errdefer self.deinit();
    self.relay_owner = wire;
    self.frontend_owner = frontend_owner;
    wire = null;
    frontend_owner = null;
    self.frontend_owner.?.transport.setProtocolJson("{}");
    self.frontend_owner.?.transport.setDiscoveryTarget(.{
        .title = target.title,
        .kind = "node",
        .url = "",
        .id = "jsbay-jsc-target",
    });
    try self.frontend_owner.?.transport.start(self, handleEvent);
    return self;
}

/// Builds a bridge over the given relay and frontend. Production reaches this through `start`; tests pair it with a scripted relay.
pub fn init(allocator: Allocator, relay: adapters.Relay, frontend: adapters.Frontend, target: wir.Target) !*Bridge {
    return initWithRequestTimeout(allocator, relay, frontend, target, types.default_request_timeout_ms);
}

pub fn initWithRequestTimeout(allocator: Allocator, relay: adapters.Relay, frontend: adapters.Frontend, target: wir.Target, request_timeout_ms: u64) !*Bridge {
    if (request_timeout_ms == 0 or request_timeout_ms > @as(u64, std.math.maxInt(i64))) return error.InvalidRequestTimeout;
    const self = try allocator.create(Bridge);
    errdefer allocator.destroy(self);
    self.* = .{
        .allocator = allocator,
        .relay = relay,
        .target = target,
        .frontend = frontend,
        .request_timeout_ms = request_timeout_ms,
    };
    return self;
}

/// Releases the state the bridge owns, including the relay adapter and the CDP transport that `start` built. The target belongs to the caller.
pub fn deinit(self: *Bridge) void {
    // The transport closes its sessions on the way down, so it has to go first: those calls still need the bridge state below.
    if (self.frontend_owner) |owner| {
        owner.transport.deinit();
    }
    self.mutex.lock();
    self.clearScopeMergesLocked();
    self.scope_merges.deinit(self.allocator);
    var merge_iterator = self.merges.iterator();
    while (merge_iterator.next()) |entry| {
        for (entry.value_ptr.parts) |slot| {
            if (slot) |owned| self.allocator.free(owned);
        }
    }
    self.merges.deinit(self.allocator);
    var pending_iterator = self.pending.iterator();
    while (pending_iterator.next()) |entry| self.freePending(entry.value_ptr.*);
    self.pending.deinit(self.allocator);
    for (self.url_breakpoints.items) |breakpoint| self.freeUrlBreakpoint(breakpoint);
    self.url_breakpoints.deinit(self.allocator);
    self.clearDeferredBreakpointEventsLocked();
    self.deferred_breakpoint_events.deinit(self.allocator);
    for (self.direct_breakpoint_ids.items) |entry| self.allocator.free(entry.id);
    self.direct_breakpoint_ids.deinit(self.allocator);
    self.sessions.deinit(self.allocator);
    var script_iterator = self.scripts.iterator();
    while (script_iterator.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.url);
    }
    self.scripts.deinit(self.allocator);
    self.script_order.deinit(self.allocator);
    for (self.evicted_scripts.items) |evicted| self.allocator.free(evicted);
    self.evicted_scripts.deinit(self.allocator);
    scripts.replaceSite(self.allocator, &self.last_caller, null);
    scripts.replaceSite(self.allocator, &self.armed_caller, null);
    self.mutex.unlock();
    self.mutex.deinit();
    self.frontend_mutex.deinit();
    if (self.relay_owner) |owner| {
        self.relay_owner = null;
        self.allocator.destroy(owner);
    }
    if (self.frontend_owner) |owner| {
        self.frontend_owner = null;
        self.allocator.destroy(owner);
    }
    const allocator = self.allocator;
    allocator.destroy(self);
}

fn handleEvent(ctx: ?*anyopaque, event: transport.Event) void {
    const self: *Bridge = @ptrCast(@alignCast(ctx.?));
    switch (event.kind) {
        .session_opened => openSession(self, event.session_id),
        .session_closed => closeSession(self, event.session_id),
        .message => self.onMessage(event.session_id, event.payload),
    }
}

/// Detaches every client without telling the relay, which no longer has the target either.
pub fn closeAllSessions(self: *Bridge) void {
    self.frontend_mutex.lock();
    defer self.frontend_mutex.unlock();
    self.mutex.lock();
    var ids: [4]transport.SessionId = undefined;
    var count: usize = 0;
    for (self.sessions.items) |session| {
        if (count == ids.len) break;
        ids[count] = session.id;
        count += 1;
    }
    for (ids[0..count]) |id| dropSessionState(self, id);
    self.sessions.clearRetainingCapacity();
    self.clearScopeMergesLocked();
    scripts.replaceSite(self.allocator, &self.last_caller, null);
    scripts.replaceSite(self.allocator, &self.armed_caller, null);
    self.mutex.unlock();
    for (ids[0..count]) |id| self.frontend.closeSession(id);
}

pub fn openSession(self: *Bridge, id: transport.SessionId) void {
    self.frontend_mutex.lock();
    defer self.frontend_mutex.unlock();
    self.mutex.lock();
    // JSC keeps one JavaScript context and the bridge owns one relay frontend sender, so a second client would share breakpoint, domain, and pause state. Reject it instead of running two sessions over one sender.
    if (self.sessions.items.len > 0) {
        self.mutex.unlock();
        adapters.logDrop("CDP session rejected because another session is open");
        return self.frontend.closeSession(id);
    }
    const generation = self.next_session_generation;
    self.next_session_generation +%= 1;
    if (self.next_session_generation == 0) self.next_session_generation = 1;
    self.sessions.append(self.allocator, .{ .id = id, .generation = generation }) catch {
        self.mutex.unlock();
        return self.frontend.closeSession(id);
    };
    self.mutex.unlock();
    // The relay forgets the frontend sender when the last client detached, so a later client needs it registered again before commands reach the target.
    self.relay.connectFrontend(&self.target);
}

pub fn closeSession(self: *Bridge, id: transport.SessionId) void {
    self.frontend_mutex.lock();
    defer self.frontend_mutex.unlock();
    self.mutex.lock();
    var removed = false;
    var detach_sent = false;
    for (self.sessions.items, 0..) |session, index| {
        if (session.id == id) {
            detach_sent = session.detach_sent;
            _ = self.sessions.orderedRemove(index);
            removed = true;
            break;
        }
    }
    const empty = self.sessions.items.len == 0;
    if (removed) dropSessionState(self, id);
    if (empty) {
        // The relay object ids die with the frontend sender, so a later client must not reuse them.
        self.clearScopeMergesLocked();
        scripts.replaceSite(self.allocator, &self.last_caller, null);
        scripts.replaceSite(self.allocator, &self.armed_caller, null);
    }
    self.mutex.unlock();
    if (removed and empty and !detach_sent) _ = self.relay.sendDidClose(&self.target);
}

/// Sends the relay close before acknowledging it to a CDP client so the owner can wait before stopping the bridge process.
pub fn sendExplicitDetach(self: *Bridge, id: transport.SessionId) bool {
    self.frontend_mutex.lock();
    defer self.frontend_mutex.unlock();
    self.mutex.lock();
    var found: ?*types.Session = null;
    for (self.sessions.items) |*session| if (session.id == id) {
        found = session;
        break;
    };
    const session = found orelse {
        self.mutex.unlock();
        return false;
    };
    if (self.recovery != null) {
        self.mutex.unlock();
        return false;
    }
    if (session.detach_sent) {
        self.mutex.unlock();
        return true;
    }
    self.mutex.unlock();

    if (!self.relay.sendDidClose(&self.target)) return false;

    self.mutex.lock();
    for (self.sessions.items) |*current| if (current.id == id) {
        current.detach_sent = true;
        break;
    };
    self.mutex.unlock();
    return true;
}

pub fn isSessionDetached(self: *Bridge, id: transport.SessionId) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    for (self.sessions.items) |session| if (session.id == id) return session.detach_sent;
    return true;
}

pub fn hasPendingCriticalBreakpointReply(self: *Bridge, session: transport.SessionId, relay_id: u64) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    const generation = self.sessionGenerationLocked(session) orelse return false;
    const pending = self.pending.get(relay_id) orelse return false;
    if (pending.session != session or pending.session_generation != generation) return false;
    return switch (pending.kind) {
        .direct_set_breakpoint, .set_breakpoint_by_url, .breakpoint_replay => true,
        else => false,
    };
}

pub fn handleRelayParseFailure(self: *Bridge, owner: ?transport.SessionId, data: []const u8, err: anyerror) void {
    if (err == error.OutOfMemory) {
        if (json_scan.looksLikePausedEvent(data)) {
            if (owner) |session| failBreakpointSession(self, session, "pause event parsing failed; target recovery requested");
            return;
        }
        if (owner) |session| {
            if (json_scan.topLevelRelayId(data)) |relay_id| {
                if (hasPendingCriticalBreakpointReply(self, session, relay_id)) {
                    failBreakpointSession(self, session, "breakpoint reply parsing failed; target recovery requested");
                    return;
                }
            }
        }
    }
    adapters.logDrop("relay data that is not JSON");
}

/// Terminates a session when bounded breakpoint state cannot preserve debugger control.
pub fn failBreakpointSession(self: *Bridge, id: transport.SessionId, reason: []const u8) void {
    self.frontend_mutex.lock();
    defer self.frontend_mutex.unlock();
    failBreakpointSessionLocked(self, id, reason);
}

pub fn failBreakpointSessionLocked(self: *Bridge, id: transport.SessionId, reason: []const u8) void {
    self.mutex.lock();
    if (self.recovery != null) {
        self.mutex.unlock();
        return;
    }
    var attached = false;
    var detach_sent = false;
    for (self.sessions.items) |session| if (session.id == id) {
        attached = true;
        detach_sent = session.detach_sent;
        break;
    };
    if (!attached or detach_sent) {
        self.mutex.unlock();
        return;
    }
    const relay_id = self.next_id;
    self.next_id += 1;
    dropSessionState(self, id);
    self.recovery = .{
        .session = id,
        .relay_id = relay_id,
        .deadline_ms = (protocol.monotonicNowMs() orelse 0) + types.breakpoint_recovery_timeout_ms,
        .reason = reason,
    };
    self.pending.put(self.allocator, relay_id, .{ .session = id, .session_generation = self.sessionGenerationLocked(id) orelse 0, .kind = .recovery_resume, .internal = true }) catch {
        self.mutex.unlock();
        return finishBreakpointRecoveryLocked(self, id, "resume request could not be tracked; target recovery is unconfirmed");
    };
    self.mutex.unlock();

    const command = std.fmt.allocPrint(self.allocator, "{{\"id\":{d},\"method\":\"Debugger.resume\",\"params\":{{}}}}", .{relay_id}) catch {
        return finishBreakpointRecoveryLocked(self, id, "resume request could not be created; target recovery is unconfirmed");
    };
    defer self.allocator.free(command);
    if (!self.relay.sendData(&self.target, command)) {
        finishBreakpointRecoveryLocked(self, id, "relay did not accept the resume request; target recovery is unconfirmed");
    }
}

pub fn finishBreakpointRecovery(self: *Bridge, id: transport.SessionId, status: []const u8) void {
    self.frontend_mutex.lock();
    defer self.frontend_mutex.unlock();
    finishBreakpointRecoveryLocked(self, id, status);
}

pub fn finishBreakpointRecoveryLocked(self: *Bridge, id: transport.SessionId, status: []const u8) void {
    self.mutex.lock();
    const recovery = self.recovery orelse {
        self.mutex.unlock();
        return;
    };
    if (recovery.session != id) {
        self.mutex.unlock();
        return;
    }
    self.recovery = null;
    self.removePendingLocked(recovery.relay_id);
    var removed = false;
    var detach_sent = false;
    for (self.sessions.items, 0..) |session, index| {
        if (session.id != id) continue;
        detach_sent = session.detach_sent;
        _ = self.sessions.orderedRemove(index);
        removed = true;
        break;
    }
    if (removed) dropSessionState(self, id);
    const empty = self.sessions.items.len == 0;
    if (empty) {
        self.clearScopeMergesLocked();
        scripts.replaceSite(self.allocator, &self.last_caller, null);
        scripts.replaceSite(self.allocator, &self.armed_caller, null);
    }
    self.mutex.unlock();
    if (!removed) return;

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var reason_buffer: [512]u8 = undefined;
    const final_reason = std.fmt.bufPrint(&reason_buffer, "{s}; {s}", .{ recovery.reason, status }) catch "Target resume status is unknown";
    var params = std.json.ObjectMap{};
    params.put(arena.allocator(), "reason", .{ .string = final_reason }) catch {};
    var envelope = std.json.ObjectMap{};
    envelope.put(arena.allocator(), "method", .{ .string = "Inspector.detached" }) catch {};
    envelope.put(arena.allocator(), "params", .{ .object = params }) catch {};
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    std.json.Stringify.value(std.json.Value{ .object = envelope }, .{}, &writer.writer) catch {};
    if (writer.written().len != 0) _ = self.frontend.sendText(id, writer.written());
    self.frontend.closeSession(id);
    if (empty and !detach_sent) _ = self.relay.sendDidClose(&self.target);
    adapters.logDrop(final_reason);
}

pub fn checkRecoveryTimeout(self: *Bridge) void {
    const now_ms = protocol.monotonicNowMs() orelse {
        self.mutex.lock();
        const session = if (self.recovery) |recovery| recovery.session else null;
        self.mutex.unlock();
        if (session) |id| finishBreakpointRecovery(self, id, "monotonic clock unavailable; target recovery is unconfirmed");
        return;
    };
    checkRecoveryTimeoutAt(self, now_ms);
}

pub fn checkRecoveryTimeoutAt(self: *Bridge, now_ms: i64) void {
    self.mutex.lock();
    const expired = if (self.recovery) |recovery| recovery.deadline_ms <= now_ms else false;
    const session = if (expired) self.recovery.?.session else 0;
    self.mutex.unlock();
    if (expired) finishBreakpointRecovery(self, session, "no relay confirmation arrived before timeout; target may remain paused");
}

pub fn handleRecoveryReply(self: *Bridge, session: transport.SessionId, object: std.json.ObjectMap) void {
    const success = object.get("result") != null and object.get("error") == null;
    if (success) {
        finishBreakpointRecovery(self, session, "relay returned a successful Debugger.resume reply; target running state is not independently confirmed");
    } else {
        finishBreakpointRecovery(self, session, "relay rejected Debugger.resume; target may remain paused");
    }
}

/// Drops the requests and merges that a closed session will never collect. Caller holds `mutex`.
pub fn dropSessionState(self: *Bridge, id: transport.SessionId) void {
    if (self.recovery) |recovery| if (recovery.session == id) {
        self.removePendingLocked(recovery.relay_id);
        self.recovery = null;
    };
    var pending_iterator = self.pending.iterator();
    while (pending_iterator.next()) |entry| {
        if (entry.value_ptr.session != id) continue;
        if (entry.value_ptr.internal and entry.value_ptr.breakpoint_key == null) continue;
        self.removePendingEntryLocked(entry.key_ptr, entry.value_ptr);
    }

    var merge_iterator = self.merges.iterator();
    while (merge_iterator.next()) |entry| {
        if (entry.value_ptr.session != id) continue;
        for (entry.value_ptr.parts) |slot| if (slot) |owned| self.allocator.free(owned);
        self.merges.removeByPtr(entry.key_ptr);
    }
    var i: usize = 0;
    while (i < self.url_breakpoints.items.len) {
        if (self.url_breakpoints.items[i].session == id) {
            self.freeUrlBreakpoint(self.url_breakpoints.orderedRemove(i));
        } else i += 1;
    }
    self.clearDeferredBreakpointEventsLocked();
    var direct_index: usize = 0;
    while (direct_index < self.direct_breakpoint_ids.items.len) {
        if (self.direct_breakpoint_ids.items[direct_index].session == id) {
            self.allocator.free(self.direct_breakpoint_ids.orderedRemove(direct_index).id);
        } else direct_index += 1;
    }
}
