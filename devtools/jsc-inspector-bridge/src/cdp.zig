//! CDP to WebKit Inspector Relay translation. One relay connection carries a single registered frontend sender, so the bridge owns the sender identity for the target: every CDP session reuses it, command ids are rewritten to unique relay ids so each reply reaches the session that issued it, and relay notifications are copied to every attached session.

const std = @import("std");
const wir = @import("wir.zig");
const plist = @import("plist.zig");
const transport = @import("inspector_transport");
const zev = @import("zev");
const local_reply = @import("local_reply.zig");

const Allocator = std.mem.Allocator;

/// True when `data` is a relay reply for `id`. The parsed id is compared because the probe's command id also prefixes other ids such as 10 or 1000000.
pub fn isReplyTo(allocator: Allocator, data: []const u8, id: i64) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const raw = parsed.value.object.get("id") orelse return false;
    return raw == .integer and raw.integer == id;
}

/// Reports a message the bridge discarded. Every dropped message is a debugging dead end, so `--trace` shows the reason.
fn logDrop(reason: []const u8) void {
    if (wir.trace_enabled) std.debug.print("[drop] {s}\n", .{reason});
}

/// The relay operations the bridge performs. Production uses `wir.Client`; tests script the replies so the translation layer runs without a simulator.
pub const Relay = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        connectFrontend: *const fn (ctx: *anyopaque, target: *const wir.Target) void,
        sendDidClose: *const fn (ctx: *anyopaque, target: *const wir.Target) bool,
        sendData: *const fn (ctx: *anyopaque, target: *const wir.Target, json: []const u8) bool,
        isClosed: *const fn (ctx: *anyopaque) bool,
        /// Next `_rpc_applicationSentData` payload, owned by the caller, or null when the timeout expires.
        nextData: *const fn (ctx: *anyopaque, timeout_ms: u64, allocator: Allocator) anyerror!?[]u8,
    };

    pub fn connectFrontend(self: Relay, target: *const wir.Target) void {
        self.vtable.connectFrontend(self.ctx, target);
    }

    pub fn sendDidClose(self: Relay, target: *const wir.Target) bool {
        return self.vtable.sendDidClose(self.ctx, target);
    }

    pub fn sendData(self: Relay, target: *const wir.Target, json: []const u8) bool {
        return self.vtable.sendData(self.ctx, target, json);
    }

    pub fn isClosed(self: Relay) bool {
        return self.vtable.isClosed(self.ctx);
    }

    pub fn nextData(self: Relay, timeout_ms: u64, allocator: Allocator) anyerror!?[]u8 {
        return self.vtable.nextData(self.ctx, timeout_ms, allocator);
    }
};

/// The CDP side of the bridge. Production uses the loopback transport; tests record the messages instead.
pub const Frontend = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        sendText: *const fn (ctx: *anyopaque, session: transport.SessionId, text: []const u8) bool,
        closeSession: *const fn (ctx: *anyopaque, session: transport.SessionId) void,
        boundPort: *const fn (ctx: *anyopaque) u16,
    };

    pub fn sendText(self: Frontend, session: transport.SessionId, text: []const u8) bool {
        return self.vtable.sendText(self.ctx, session, text);
    }

    pub fn closeSession(self: Frontend, session: transport.SessionId) void {
        self.vtable.closeSession(self.ctx, session);
    }

    pub fn boundPort(self: Frontend) u16 {
        return self.vtable.boundPort(self.ctx);
    }
};

/// Adapts a live relay connection to the `Relay` interface.
pub const WireRelay = struct {
    client: *wir.Client,
    /// Application the bridge attached to. The relay reports disconnects for other applications on the same connection.
    application: []const u8,

    fn connectFrontend(ctx: *anyopaque, target: *const wir.Target) void {
        const self: *WireRelay = @ptrCast(@alignCast(ctx));
        self.client.connectFrontend(target) catch {};
    }

    fn sendDidClose(ctx: *anyopaque, target: *const wir.Target) bool {
        const self: *WireRelay = @ptrCast(@alignCast(ctx));
        self.client.sendDidClose(target) catch return false;
        return true;
    }

    fn sendData(ctx: *anyopaque, target: *const wir.Target, json: []const u8) bool {
        const self: *WireRelay = @ptrCast(@alignCast(ctx));
        self.client.sendData(target, self.client.sender_id, json) catch return false;
        return true;
    }

    fn isClosed(ctx: *anyopaque) bool {
        const self: *WireRelay = @ptrCast(@alignCast(ctx));
        return self.client.isClosed();
    }

    fn nextData(ctx: *anyopaque, timeout_ms: u64, allocator: Allocator) anyerror!?[]u8 {
        const self: *WireRelay = @ptrCast(@alignCast(ctx));
        var message = (try self.client.next(timeout_ms)) orelse return null;
        defer message.deinit(self.client.allocator);
        if (isTargetDisconnect(message.name, message.info, self.application)) return error.TargetDisconnected;
        if (std.mem.eql(u8, message.name, "_rpc_applicationDisconnected:")) return null;
        if (!std.mem.eql(u8, message.name, "_rpc_applicationSentData:")) return null;
        const data = switch (message.info.get("WIRMessageDataKey") orelse return null) {
            .data => |bytes| bytes,
            else => return null,
        };
        return try allocator.dupe(u8, data);
    }

    pub fn relay(self: *WireRelay) Relay {
        return .{ .ctx = self, .vtable = &.{
            .connectFrontend = connectFrontend,
            .sendDidClose = sendDidClose,
            .sendData = sendData,
            .isClosed = isClosed,
            .nextData = nextData,
        } };
    }
};

/// True when a relay notification reports that the application this bridge attached to is gone. The relay also reports disconnects for applications it merely listed, and those must not end the session.
pub fn isTargetDisconnect(name: []const u8, info: plist.Value, application: []const u8) bool {
    if (!std.mem.eql(u8, name, "_rpc_applicationDisconnected:")) return false;
    const disconnected = switch (info.get("WIRApplicationIdentifierKey") orelse return false) {
        .string => |text| text,
        else => return false,
    };
    return std.mem.eql(u8, disconnected, application);
}

/// The loopback transport refuses a message that would overflow its queue and, for a CDP session, closes it. A reply has to stay below that limit or the client would lose the session instead of seeing an error.
const max_frontend_bytes: usize = transport.default_max_message_bytes;

/// A target that evaluates generated scripts for a long time parses an unbounded number of them, so the script metadata keeps the most recent entries and drops the oldest. An unknown script URL behaves like a script parsed before the bridge attached.
const max_scripts = 1024;
const max_breakpoint_state_bytes = 4 * 1024 * 1024;
const max_script_metadata_bytes = 4 * 1024 * 1024;
const breakpoint_recovery_timeout_ms: i64 = 5000;

/// Adapts the loopback CDP transport to the `Frontend` interface.
pub const TransportFrontend = struct {
    transport: *transport.Transport,

    fn sendText(ctx: *anyopaque, session: transport.SessionId, text: []const u8) bool {
        const self: *TransportFrontend = @ptrCast(@alignCast(ctx));
        return self.transport.sendText(session, text);
    }

    fn closeSession(ctx: *anyopaque, session: transport.SessionId) void {
        const self: *TransportFrontend = @ptrCast(@alignCast(ctx));
        self.transport.closeSession(session);
    }

    fn boundPort(ctx: *anyopaque) u16 {
        const self: *TransportFrontend = @ptrCast(@alignCast(ctx));
        return self.transport.boundPort();
    }

    pub fn frontend(self: *TransportFrontend) Frontend {
        return .{ .ctx = self, .vtable = &.{
            .sendText = sendText,
            .closeSession = closeSession,
            .boundPort = boundPort,
        } };
    }
};

pub const Bridge = struct {
    allocator: Allocator,
    relay: Relay,
    target: wir.Target,
    frontend: Frontend,
    mutex: zev.Mutex = .{},
    /// Serializes the relay frontend registration with session add and remove. Taking it under `mutex` would order two relay calls by hash-map iteration.
    frontend_mutex: zev.Mutex = .{},
    sessions: std.ArrayListUnmanaged(Session) = .empty,
    pending: std.AutoHashMapUnmanaged(u64, Pending) = .empty,
    url_breakpoints: std.ArrayListUnmanaged(UrlBreakpoint) = .empty,
    deferred_breakpoint_events: std.ArrayListUnmanaged(DeferredBreakpointEvent) = .empty,
    deferred_breakpoint_event_count: usize = 0,
    recovery: ?Recovery = null,
    merges: std.AutoHashMapUnmanaged(u64, Merge) = .empty,
    scope_merges: std.StringHashMapUnmanaged([]u8) = .empty,
    scripts: std.StringHashMapUnmanaged(Script) = .empty,
    /// Script ids in parse order, so the metadata map can drop the oldest entry when it reaches its cap.
    script_order: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Ids whose metadata the cap dropped. Requests for them still reach the relay, which decides whether the source is still available.
    evicted_scripts: std.ArrayListUnmanaged([]const u8) = .empty,
    last_caller: ?CallerSite = null,
    armed_caller: ?CallerSite = null,
    /// Set by `start`, which builds the relay adapter and the CDP transport and therefore owns them.
    relay_owner: ?*WireRelay = null,
    frontend_owner: ?*TransportFrontend = null,
    next_id: u64 = 1,
    next_merge: u64 = 1,
    next_breakpoint: u64 = 1,

    const Session = struct {
        id: transport.SessionId,
        detach_sent: bool = false,
    };

    const Script = struct {
        url: []u8,
        end_line: i64,
        end_column: i64,
    };

    /// A pause position that a `Debugger.stepOut` returns to, taken from the frame below the frame being stepped out of.
    const CallerSite = struct {
        script_id: []u8,
        function_name: []u8,
        line: i64,
        column: i64,
    };

    const Pending = struct {
        session: transport.SessionId = 0,
        client_id: i64 = 0,
        kind: MethodKind = .other,
        merge_id: u64 = 0,
        breakpoint_key: ?u64 = null,
        /// Owned by this pending request so session cleanup cannot invalidate the reply handler's script id.
        breakpoint_script_id: ?[]u8 = null,
        /// Commands the bridge issues on a client's behalf. Their replies belong to no client.
        internal: bool = false,
    };

    const BreakpointReplayState = enum { pending, resolved };

    const UrlBreakpoint = struct {
        key: u64,
        session: transport.SessionId,
        url: []u8,
        is_regex: bool,
        params_json: []u8,
        canonical_id: ?[]u8 = null,
        aliases: std.ArrayListUnmanaged([]u8) = .empty,
        scripts: std.StringHashMapUnmanaged(BreakpointReplayState) = .empty,
        pending_scripts: std.StringHashMapUnmanaged([]u8) = .empty,
        active: bool = true,
        ready: bool = false,
        replay_needed: bool = false,
        pending: u32 = 1,
        remove_pending: u32 = 0,
        disable_pending: bool = false,
        disable_confirmed: bool = false,
        cleanup_failed: bool = false,
    };

    const DeferredBreakpointEvent = struct {
        breakpoint_id: []u8,
        json: []u8,
    };

    const Recovery = struct {
        session: transport.SessionId,
        relay_id: u64,
        deadline_ms: i64,
        reason: []const u8,
    };

    const Merge = struct {
        session: transport.SessionId,
        client_id: i64,
        received: u8 = 0,
        parts: [2]?[]u8 = .{ null, null },
    };

    pub const MethodKind = enum {
        debugger_enable,
        set_breakpoint_by_url,
        breakpoint_replay,
        remove_breakpoint,
        breakpoint_remove,
        debugger_disable,
        recovery_resume,
        evaluate,
        evaluate_on_call_frame,
        call_function_on,
        get_properties,
        /// A resume, step, or continue command. The relay reports `Debugger.resumed` for these and does not always answer the command itself.
        resume_like,
        other,
    };

    pub fn start(allocator: Allocator, io: std.Io, client: *wir.Client, target: wir.Target, port: u16) !*Bridge {
        _ = io;
        // Each owner starts out as a local claim and moves into the bridge as soon as the bridge exists, so a failed start releases everything through exactly one path.
        var wire: ?*WireRelay = try allocator.create(WireRelay);
        errdefer if (wire) |owner| allocator.destroy(owner);
        wire.?.client = client;
        wire.?.application = target.application;
        var frontend_owner: ?*TransportFrontend = try allocator.create(TransportFrontend);
        errdefer if (frontend_owner) |owner| allocator.destroy(owner);
        frontend_owner.?.transport = try transport.Transport.init(allocator, port);
        errdefer if (frontend_owner) |owner| owner.transport.deinit();
        const self = try init(allocator, wire.?.relay(), frontend_owner.?.frontend(), target);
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
    pub fn init(allocator: Allocator, relay: Relay, frontend: Frontend, target: wir.Target) !*Bridge {
        const self = try allocator.create(Bridge);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .relay = relay,
            .target = target,
            .frontend = frontend,
        };
        return self;
    }

    pub fn boundPort(self: *Bridge) u16 {
        return self.frontend.boundPort();
    }

    /// Releases the state the bridge owns, including the relay adapter and the CDP transport that `start` built. The target belongs to the caller.
    pub fn deinit(self: *Bridge) void {
        // The transport closes its sessions on the way down, so it has to go first: those calls still need the bridge state below.
        if (self.frontend_owner) |owner| {
            owner.transport.deinit();
            self.frontend_owner = null;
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
        replaceSite(self.allocator, &self.last_caller, null);
        replaceSite(self.allocator, &self.armed_caller, null);
        self.mutex.unlock();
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

    /// Copies relay notifications into every session until the relay closes.
    pub fn pump(self: *Bridge) !void {
        while (true) {
            if (self.relay.isClosed()) return;
            const data = (self.relay.nextData(500, self.allocator) catch |err| switch (err) {
                // The inspected process is gone, so its relay sender is gone as well and attached clients can only be released.
                error.TargetDisconnected => return self.closeAllSessions(),
                else => return err,
            }) orelse {
                self.checkRecoveryTimeout();
                continue;
            };
            defer self.allocator.free(data);
            self.deliver(data);
            self.checkRecoveryTimeout();
        }
    }

    /// Detaches every client without telling the relay, which no longer has the target either.
    fn closeAllSessions(self: *Bridge) void {
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();
        self.mutex.lock();
        // One client at a time is the contract, so a fixed buffer covers every session that can be open.
        var ids: [4]transport.SessionId = undefined;
        var count: usize = 0;
        for (self.sessions.items) |session| {
            if (count == ids.len) break;
            ids[count] = session.id;
            count += 1;
        }
        for (ids[0..count]) |id| self.dropSessionState(id);
        self.sessions.clearRetainingCapacity();
        self.clearScopeMergesLocked();
        replaceSite(self.allocator, &self.last_caller, null);
        replaceSite(self.allocator, &self.armed_caller, null);
        self.mutex.unlock();
        for (ids[0..count]) |id| self.frontend.closeSession(id);
    }

    fn handleEvent(ctx: ?*anyopaque, event: transport.Event) void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        switch (event.kind) {
            .session_opened => self.openSession(event.session_id),
            .session_closed => self.closeSession(event.session_id),
            .message => self.onMessage(event.session_id, event.payload),
        }
    }

    pub fn openSession(self: *Bridge, id: transport.SessionId) void {
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();
        self.mutex.lock();
        // JSC keeps one JavaScript context and the bridge owns one relay frontend sender, so a second client would silently share breakpoint, domain, and pause state with the first. Reject it instead of running two sessions over one sender.
        if (self.sessions.items.len > 0) {
            self.mutex.unlock();
            logDrop("CDP session rejected because another session is open");
            return self.frontend.closeSession(id);
        }
        self.sessions.append(self.allocator, .{ .id = id }) catch {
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
        self.dropSessionState(id);
        if (empty) {
            // The relay object ids die with the frontend sender, so a later client must not reuse them.
            self.clearScopeMergesLocked();
            replaceSite(self.allocator, &self.last_caller, null);
            replaceSite(self.allocator, &self.armed_caller, null);
        }
        self.mutex.unlock();
        if (removed and empty and !detach_sent) _ = self.relay.sendDidClose(&self.target);
    }

    /// Sends the relay close before acknowledging it to a CDP client so the owner can wait before stopping the bridge process.
    fn sendExplicitDetach(self: *Bridge, id: transport.SessionId) bool {
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();
        self.mutex.lock();
        var found: ?*Session = null;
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

    fn isSessionDetached(self: *Bridge, id: transport.SessionId) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |session| if (session.id == id) return session.detach_sent;
        return true;
    }

    /// Terminates a session when bounded breakpoint state cannot preserve debugger control.
    fn failBreakpointSession(self: *Bridge, id: transport.SessionId, reason: []const u8) void {
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();
        self.failBreakpointSessionLocked(id, reason);
    }

    fn failBreakpointSessionLocked(self: *Bridge, id: transport.SessionId, reason: []const u8) void {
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
        self.dropSessionState(id);
        self.recovery = .{
            .session = id,
            .relay_id = relay_id,
            .deadline_ms = (monotonicNowMs() orelse 0) + breakpoint_recovery_timeout_ms,
            .reason = reason,
        };
        self.pending.put(self.allocator, relay_id, .{ .session = id, .kind = .recovery_resume, .internal = true }) catch {
            self.mutex.unlock();
            return self.finishBreakpointRecoveryLocked(id, "resume request could not be tracked; target recovery is unconfirmed");
        };
        self.mutex.unlock();

        const command = std.fmt.allocPrint(self.allocator, "{{\"id\":{d},\"method\":\"Debugger.resume\",\"params\":{{}}}}", .{relay_id}) catch {
            return self.finishBreakpointRecoveryLocked(id, "resume request could not be created; target recovery is unconfirmed");
        };
        defer self.allocator.free(command);
        if (!self.relay.sendData(&self.target, command)) {
            self.finishBreakpointRecoveryLocked(id, "relay did not accept the resume request; target recovery is unconfirmed");
        }
    }

    fn finishBreakpointRecovery(self: *Bridge, id: transport.SessionId, status: []const u8) void {
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();
        self.finishBreakpointRecoveryLocked(id, status);
    }

    fn finishBreakpointRecoveryLocked(self: *Bridge, id: transport.SessionId, status: []const u8) void {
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
        if (removed) self.dropSessionState(id);
        const empty = self.sessions.items.len == 0;
        if (empty) {
            self.clearScopeMergesLocked();
            replaceSite(self.allocator, &self.last_caller, null);
            replaceSite(self.allocator, &self.armed_caller, null);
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
        logDrop(final_reason);
    }

    pub fn checkRecoveryTimeout(self: *Bridge) void {
        const now_ms = monotonicNowMs() orelse {
            self.mutex.lock();
            const session = if (self.recovery) |recovery| recovery.session else null;
            self.mutex.unlock();
            if (session) |id| self.finishBreakpointRecovery(id, "monotonic clock unavailable; target recovery is unconfirmed");
            return;
        };
        self.checkRecoveryTimeoutAt(now_ms);
    }

    pub fn checkRecoveryTimeoutAt(self: *Bridge, now_ms: i64) void {
        self.mutex.lock();
        const expired = if (self.recovery) |recovery| recovery.deadline_ms <= now_ms else false;
        const session = if (expired) self.recovery.?.session else 0;
        self.mutex.unlock();
        if (expired) self.finishBreakpointRecovery(session, "no relay confirmation arrived before timeout; target may remain paused");
    }

    fn completeRecoveryFromEvent(self: *Bridge) bool {
        self.mutex.lock();
        const session = if (self.recovery) |recovery| recovery.session else null;
        self.mutex.unlock();
        if (session) |id| {
            self.finishBreakpointRecovery(id, "Debugger.resumed event received from relay");
            return true;
        }
        return false;
    }

    fn handleRecoveryReply(self: *Bridge, session: transport.SessionId, object: std.json.ObjectMap) void {
        const success = object.get("result") != null and object.get("error") == null;
        if (success) {
            self.finishBreakpointRecovery(session, "relay returned a successful Debugger.resume reply; target running state is not independently confirmed");
        } else {
            self.finishBreakpointRecovery(session, "relay rejected Debugger.resume; target may remain paused");
        }
    }

    /// Drops the requests and merges that a closed session will never collect. Caller holds `mutex`.
    fn dropSessionState(self: *Bridge, id: transport.SessionId) void {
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
    }

    fn freeUrlBreakpoint(self: *Bridge, breakpoint: UrlBreakpoint) void {
        self.allocator.free(breakpoint.url);
        self.allocator.free(breakpoint.params_json);
        if (breakpoint.canonical_id) |id| self.allocator.free(id);
        for (breakpoint.aliases.items) |id| self.allocator.free(id);
        var aliases = breakpoint.aliases;
        aliases.deinit(self.allocator);
        var scripts = breakpoint.scripts.iterator();
        while (scripts.next()) |entry| self.allocator.free(entry.key_ptr.*);
        var seen_scripts = breakpoint.scripts;
        seen_scripts.deinit(self.allocator);
        var pending_scripts = breakpoint.pending_scripts.iterator();
        while (pending_scripts.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        var parsed_scripts = breakpoint.pending_scripts;
        parsed_scripts.deinit(self.allocator);
    }

    fn clearPendingScriptsLocked(self: *Bridge, breakpoint: *UrlBreakpoint) void {
        var pending_scripts = breakpoint.pending_scripts.iterator();
        while (pending_scripts.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        breakpoint.pending_scripts.deinit(self.allocator);
        breakpoint.pending_scripts = .empty;
    }

    fn rememberUrlBreakpoint(self: *Bridge, session: transport.SessionId, params: ?std.json.Value, allocator: Allocator) ?u64 {
        const value = params orelse return null;
        if (value != .object) return null;
        const literal = value.object.get("url");
        const regex = value.object.get("urlRegex");
        const pattern = literal orelse regex orelse return null;
        if (pattern != .string) return null;
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(value, .{}, &writer.writer) catch return null;
        const url = self.allocator.dupe(u8, pattern.string) catch return null;
        const params_json = self.allocator.dupe(u8, writer.written()) catch {
            self.allocator.free(url);
            return null;
        };
        self.mutex.lock();
        if (self.url_breakpoints.items.len >= max_scripts) {
            self.mutex.unlock();
            self.allocator.free(url);
            self.allocator.free(params_json);
            return null;
        }
        const key = self.next_breakpoint;
        self.next_breakpoint += 1;
        self.url_breakpoints.append(self.allocator, .{
            .key = key,
            .session = session,
            .url = url,
            .is_regex = literal == null,
            .params_json = params_json,
        }) catch {
            self.mutex.unlock();
            self.allocator.free(url);
            self.allocator.free(params_json);
            return null;
        };
        const breakpoint = &self.url_breakpoints.items[self.url_breakpoints.items.len - 1];
        var scripts = self.scripts.iterator();
        while (scripts.next()) |entry| {
            if (!breakpoint.is_regex and !std.mem.eql(u8, breakpoint.url, entry.value_ptr.url)) continue;
            const id_copy = self.allocator.dupe(u8, entry.key_ptr.*) catch {
                self.discardBreakpointLocked(key);
                self.mutex.unlock();
                return null;
            };
            const url_copy = self.allocator.dupe(u8, entry.value_ptr.url) catch {
                self.allocator.free(id_copy);
                self.discardBreakpointLocked(key);
                self.mutex.unlock();
                return null;
            };
            const parsed = breakpoint.pending_scripts.getOrPut(self.allocator, id_copy) catch {
                self.allocator.free(id_copy);
                self.allocator.free(url_copy);
                self.discardBreakpointLocked(key);
                self.mutex.unlock();
                return null;
            };
            if (parsed.found_existing) {
                self.allocator.free(id_copy);
                self.allocator.free(url_copy);
            } else parsed.value_ptr.* = url_copy;
        }
        if (self.breakpointStateBytesLocked() > max_breakpoint_state_bytes) {
            self.discardBreakpointLocked(key);
            self.mutex.unlock();
            return null;
        }
        self.mutex.unlock();
        return key;
    }

    /// Estimates retained payload and per-entry bookkeeping for all breakpoint and deferred-event state.
    fn breakpointStateBytesLocked(self: *Bridge) usize {
        var total: usize = 0;
        for (self.url_breakpoints.items) |breakpoint| {
            addBudgetBytes(&total, 2 * @sizeOf(UrlBreakpoint) + breakpoint.url.len + breakpoint.params_json.len);
            if (breakpoint.canonical_id) |id| addBudgetBytes(&total, 64 + id.len);
            for (breakpoint.aliases.items) |id| addBudgetBytes(&total, 64 + id.len);
            var scripts = breakpoint.scripts.iterator();
            while (scripts.next()) |entry| addBudgetBytes(&total, 64 + entry.key_ptr.len);
            var pending_scripts = breakpoint.pending_scripts.iterator();
            while (pending_scripts.next()) |entry| addBudgetBytes(&total, 64 + entry.key_ptr.len + entry.value_ptr.len);
        }
        for (self.deferred_breakpoint_events.items) |event| addBudgetBytes(&total, @sizeOf(DeferredBreakpointEvent) + event.breakpoint_id.len + event.json.len);
        return total;
    }

    fn scriptMetadataBytesLocked(self: *Bridge) usize {
        var total: usize = 0;
        var scripts = self.scripts.iterator();
        while (scripts.next()) |entry| addBytesLimit(&total, 64 + entry.key_ptr.len + entry.value_ptr.url.len, max_script_metadata_bytes);
        for (self.evicted_scripts.items) |script_id| addBytesLimit(&total, 32 + script_id.len, max_script_metadata_bytes);
        addBytesLimit(&total, self.script_order.capacity * @sizeOf([]const u8), max_script_metadata_bytes);
        addBytesLimit(&total, self.evicted_scripts.capacity * @sizeOf([]u8), max_script_metadata_bytes);
        return total;
    }

    fn addBudgetBytes(total: *usize, bytes: usize) void {
        addBytesLimit(total, bytes, max_breakpoint_state_bytes);
    }

    fn addBytesLimit(total: *usize, bytes: usize, limit: usize) void {
        if (total.* > limit or bytes > limit - total.*) {
            total.* = limit + 1;
            return;
        }
        total.* += bytes;
    }

    fn registerBreakpointReplayLocked(self: *Bridge, session: transport.SessionId, key: u64, script_id: []const u8) u64 {
        const relay_id = self.next_id;
        self.next_id += 1;
        const owned_script_id = self.allocator.dupe(u8, script_id) catch return 0;
        self.pending.put(self.allocator, relay_id, .{
            .session = session,
            .kind = .breakpoint_replay,
            .breakpoint_key = key,
            .breakpoint_script_id = owned_script_id,
            .internal = true,
        }) catch {
            self.allocator.free(owned_script_id);
            return 0;
        };
        return relay_id;
    }

    fn removePendingLocked(self: *Bridge, relay_id: u64) void {
        const removed = self.pending.fetchRemove(relay_id) orelse return;
        if (removed.value.breakpoint_script_id) |script_id| self.allocator.free(script_id);
    }

    fn removePendingEntryLocked(self: *Bridge, key: *u64, pending: *Pending) void {
        self.freePending(pending.*);
        self.pending.removeByPtr(key);
    }

    fn freePending(self: *Bridge, pending: Pending) void {
        if (pending.breakpoint_script_id) |script_id| self.allocator.free(script_id);
    }

    fn findBreakpointLocked(self: *Bridge, key: u64) ?*UrlBreakpoint {
        for (self.url_breakpoints.items) |*breakpoint| if (breakpoint.key == key) return breakpoint;
        return null;
    }

    fn addBreakpointAliasLocked(self: *Bridge, breakpoint: *UrlBreakpoint, id: []const u8) bool {
        for (breakpoint.aliases.items) |existing| {
            if (std.mem.eql(u8, existing, id)) return false;
        }
        const current_bytes = self.breakpointStateBytesLocked();
        const added_bytes = 64 + id.len + (if (breakpoint.canonical_id == null) id.len else 0);
        if (current_bytes > max_breakpoint_state_bytes or added_bytes > max_breakpoint_state_bytes - current_bytes) return false;
        const copy = self.allocator.dupe(u8, id) catch return false;
        const canonical = if (breakpoint.canonical_id == null) self.allocator.dupe(u8, id) catch {
            self.allocator.free(copy);
            return false;
        } else null;
        breakpoint.aliases.append(self.allocator, copy) catch {
            self.allocator.free(copy);
            if (canonical) |owned| self.allocator.free(owned);
            return false;
        };
        if (canonical) |owned| breakpoint.canonical_id = owned;
        return true;
    }

    fn dropBreakpointIfSettledLocked(self: *Bridge, key: u64) void {
        const breakpoint = self.findBreakpointLocked(key) orelse return;
        if (breakpoint.active or breakpoint.pending != 0 or breakpoint.remove_pending != 0 or breakpoint.disable_pending or breakpoint.cleanup_failed) return;
        for (self.url_breakpoints.items, 0..) |item, index| {
            if (item.key != key) continue;
            self.freeUrlBreakpoint(self.url_breakpoints.orderedRemove(index));
            return;
        }
    }

    fn discardBreakpointLocked(self: *Bridge, key: u64) void {
        for (self.url_breakpoints.items, 0..) |breakpoint, index| {
            if (breakpoint.key != key) continue;
            self.freeUrlBreakpoint(self.url_breakpoints.orderedRemove(index));
            return;
        }
    }

    fn breakpointKeyByClientId(self: *Bridge, session: transport.SessionId, id: []const u8) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.url_breakpoints.items) |breakpoint| {
            if (breakpoint.session == session and breakpoint.canonical_id != null and std.mem.eql(u8, breakpoint.canonical_id.?, id)) return breakpoint.key;
        }
        return null;
    }

    fn clearDeferredBreakpointEventsLocked(self: *Bridge) void {
        for (self.deferred_breakpoint_events.items) |event| {
            self.allocator.free(event.breakpoint_id);
            self.allocator.free(event.json);
        }
        self.deferred_breakpoint_events.clearRetainingCapacity();
        self.deferred_breakpoint_event_count = 0;
    }

    fn discardDeferredBreakpointEvents(self: *Bridge, id: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var i: usize = 0;
        while (i < self.deferred_breakpoint_events.items.len) {
            const event = self.deferred_breakpoint_events.items[i];
            if (!std.mem.eql(u8, event.breakpoint_id, id)) {
                i += 1;
                continue;
            }
            _ = self.deferred_breakpoint_events.orderedRemove(i);
            self.deferred_breakpoint_event_count -= 1;
            self.allocator.free(event.breakpoint_id);
            self.allocator.free(event.json);
        }
    }

    fn flushDeferredBreakpointEvents(self: *Bridge, id: []const u8) void {
        self.mutex.lock();
        var events: [64][]u8 = undefined;
        var event_count: usize = 0;
        var overflow_session: ?transport.SessionId = null;
        var i: usize = 0;
        while (i < self.deferred_breakpoint_events.items.len) {
            const entry = self.deferred_breakpoint_events.items[i];
            if (!std.mem.eql(u8, entry.breakpoint_id, id)) {
                i += 1;
                continue;
            }
            if (event_count == events.len) {
                if (self.sessions.items.len > 0) overflow_session = self.sessions.items[0].id;
                break;
            }
            _ = self.deferred_breakpoint_events.orderedRemove(i);
            self.deferred_breakpoint_event_count -= 1;
            self.allocator.free(entry.breakpoint_id);
            events[event_count] = entry.json;
            event_count += 1;
        }
        self.mutex.unlock();
        if (overflow_session) |session| {
            for (events[0..event_count]) |event| self.allocator.free(event);
            return self.failBreakpointSession(session, "breakpoint event flush capacity exceeded; target recovery requested");
        }
        for (events[0..event_count]) |event| {
            self.deliver(event);
            self.allocator.free(event);
        }
    }

    /// Holds breakpoint notifications whose relay id has not been returned yet, so the frontend never sees an unmapped replay id.
    fn deferUnmappedBreakpointEvent(self: *Bridge, object: std.json.ObjectMap, raw_data: []const u8) bool {
        const method = switch (object.get("method") orelse return false) {
            .string => |text| text,
            else => return false,
        };
        const params = switch (object.get("params") orelse return false) {
            .object => |map| map,
            else => return false,
        };
        const is_resolution = std.mem.eql(u8, method, "Debugger.breakpointResolved");
        const is_breakpoint_pause = if (std.mem.eql(u8, method, "Debugger.paused")) blk: {
            const reason = params.get("reason") orelse break :blk false;
            break :blk reason == .string and std.mem.eql(u8, reason.string, "Breakpoint");
        } else false;
        if (!is_resolution and !is_breakpoint_pause) return false;
        const script_id: ?[]const u8 = if (std.mem.eql(u8, method, "Debugger.breakpointResolved")) blk: {
            const location = params.get("location") orelse break :blk null;
            if (location != .object) break :blk null;
            const value = location.object.get("scriptId") orelse break :blk null;
            break :blk if (value == .string) value.string else null;
        } else blk: {
            const frames = params.get("callFrames") orelse break :blk null;
            if (frames != .array or frames.array.items.len == 0) break :blk null;
            const frame = frames.array.items[0];
            if (frame != .object) break :blk null;
            const location = frame.object.get("location") orelse break :blk null;
            if (location != .object) break :blk null;
            const value = location.object.get("scriptId") orelse break :blk null;
            break :blk if (value == .string) value.string else null;
        };
        const target_script = script_id orelse return false;

        self.mutex.lock();
        var candidate_id: ?[]const u8 = null;
        if (is_resolution) {
            if (params.get("breakpointId")) |id| {
                if (id == .string and !self.hasBreakpointAliasLocked(id.string)) candidate_id = id.string;
            }
        } else {
            if (params.get("data")) |data| {
                if (data == .object) {
                    if (data.object.get("breakpointId")) |id| {
                        if (id == .string and !self.hasBreakpointAliasLocked(id.string)) candidate_id = id.string;
                    }
                }
            }
            if (candidate_id == null) {
                if (params.get("hitBreakpoints")) |hits| {
                    if (hits == .array) for (hits.array.items) |id| {
                        if (id == .string and !self.hasBreakpointAliasLocked(id.string)) {
                            candidate_id = id.string;
                            break;
                        }
                    };
                }
            }
        }
        const id = candidate_id orelse {
            self.mutex.unlock();
            return false;
        };
        var pending_session: ?transport.SessionId = null;
        const target_url = self.scriptUrlLocked(target_script) orelse "";
        for (self.url_breakpoints.items) |breakpoint| {
            if (breakpoint.pending == 0 or (!breakpoint.is_regex and !std.mem.eql(u8, breakpoint.url, target_url))) continue;
            pending_session = breakpoint.session;
            break;
        }
        if (pending_session == null) {
            self.mutex.unlock();
            return false;
        }
        const current_bytes = self.breakpointStateBytesLocked();
        const added_bytes = @sizeOf(DeferredBreakpointEvent) + id.len + raw_data.len;
        if (current_bytes > max_breakpoint_state_bytes or added_bytes > max_breakpoint_state_bytes - current_bytes) {
            self.mutex.unlock();
            self.failBreakpointSession(pending_session.?, "breakpoint event state byte budget exceeded");
            return true;
        }
        const copy = self.allocator.dupe(u8, raw_data) catch {
            self.mutex.unlock();
            self.failBreakpointSession(pending_session.?, "could not retain breakpoint event; target recovery requested");
            return true;
        };
        if (self.deferred_breakpoint_event_count >= 64) {
            self.mutex.unlock();
            self.allocator.free(copy);
            self.failBreakpointSession(pending_session.?, "unmapped breakpoint event buffer is full");
            return true;
        }
        const owned_id = self.allocator.dupe(u8, id) catch {
            self.mutex.unlock();
            self.allocator.free(copy);
            self.failBreakpointSession(pending_session.?, "could not retain unmapped breakpoint event");
            return true;
        };
        self.deferred_breakpoint_events.append(self.allocator, .{ .breakpoint_id = owned_id, .json = copy }) catch {
            self.mutex.unlock();
            self.allocator.free(owned_id);
            self.allocator.free(copy);
            self.failBreakpointSession(pending_session.?, "could not retain unmapped breakpoint event");
            return true;
        };
        self.deferred_breakpoint_event_count += 1;
        if (self.breakpointStateBytesLocked() > max_breakpoint_state_bytes) {
            _ = self.deferred_breakpoint_events.pop();
            self.deferred_breakpoint_event_count -= 1;
            self.mutex.unlock();
            self.allocator.free(owned_id);
            self.allocator.free(copy);
            self.failBreakpointSession(pending_session.?, "breakpoint event state byte budget exceeded");
            return true;
        }
        self.mutex.unlock();
        return true;
    }

    fn hasBreakpointAliasLocked(self: *Bridge, id: []const u8) bool {
        for (self.url_breakpoints.items) |breakpoint| {
            for (breakpoint.aliases.items) |alias| {
                if (std.mem.eql(u8, alias, id)) return true;
            }
        }
        return false;
    }

    fn breakpointHasAliasLocked(self: *Bridge, breakpoint: *const UrlBreakpoint, id: []const u8) bool {
        _ = self;
        for (breakpoint.aliases.items) |alias| if (std.mem.eql(u8, alias, id)) return true;
        return false;
    }

    /// A pause at a known breakpoint proves that replay for this exact script took effect, even if its replay reply later reports an error.
    fn markBreakpointReplayResolved(self: *Bridge, script_id: []const u8, ids: []const std.json.Value) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.url_breakpoints.items) |*breakpoint| {
            const state = breakpoint.scripts.getPtr(script_id) orelse continue;
            for (ids) |id| {
                if (id != .string or !self.breakpointHasAliasLocked(breakpoint, id.string)) continue;
                state.* = .resolved;
                break;
            }
        }
    }

    fn injectBreakpointRemove(self: *Bridge, session: transport.SessionId, key: u64, breakpoint_id: []const u8, allocator: Allocator) void {
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();
        self.mutex.lock();
        var attached = false;
        for (self.sessions.items) |candidate| if (candidate.id == session) {
            attached = true;
            break;
        };
        self.mutex.unlock();
        if (!attached) return;
        self.injectBreakpointRemoveLocked(session, key, breakpoint_id, allocator, true);
    }

    fn injectBreakpointRemoveLocked(self: *Bridge, session: transport.SessionId, key: u64, breakpoint_id: []const u8, allocator: Allocator, reserved: bool) void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var params = std.json.ObjectMap{};
        params.put(arena.allocator(), "breakpointId", .{ .string = breakpoint_id }) catch return;
        var writer: std.Io.Writer.Allocating = .init(arena.allocator());
        std.json.Stringify.value(std.json.Value{ .object = params }, .{}, &writer.writer) catch return;
        self.injectForSession(session, "Debugger.removeBreakpoint", writer.written(), .breakpoint_remove, key, reserved, arena.allocator());
    }

    fn queueBreakpointReplay(self: *Bridge, key: u64, script_id: []const u8, script_url: []const u8, allocator: Allocator) void {
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();

        self.mutex.lock();
        const breakpoint = self.findBreakpointLocked(key) orelse {
            self.mutex.unlock();
            return;
        };
        if (!breakpoint.active or !breakpoint.ready or !breakpoint.replay_needed or (!breakpoint.is_regex and !std.mem.eql(u8, breakpoint.url, script_url))) {
            self.mutex.unlock();
            return;
        }
        const session = breakpoint.session;
        const script_copy = self.allocator.dupe(u8, script_id) catch {
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "could not retain breakpoint script state; target recovery requested");
            return;
        };
        const seen = breakpoint.scripts.getOrPut(self.allocator, script_copy) catch {
            self.allocator.free(script_copy);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "could not retain breakpoint script state; target recovery requested");
            return;
        };
        if (!seen.found_existing and breakpoint.scripts.count() > max_scripts) {
            if (breakpoint.scripts.fetchRemove(script_id)) |removed| self.allocator.free(removed.key);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "breakpoint script tracking limit exceeded");
            return;
        }
        if (!seen.found_existing and self.breakpointStateBytesLocked() > max_breakpoint_state_bytes) {
            if (breakpoint.scripts.fetchRemove(script_id)) |removed| self.allocator.free(removed.key);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "breakpoint state byte budget exceeded");
            return;
        }
        if (seen.found_existing) {
            self.allocator.free(script_copy);
            self.mutex.unlock();
            return;
        }
        breakpoint.pending += 1;
        if (!seen.found_existing) seen.value_ptr.* = .pending;
        const relay_id = self.registerBreakpointReplayLocked(breakpoint.session, key, seen.key_ptr.*);
        if (relay_id == 0) {
            breakpoint.pending -= 1;
            const removed = breakpoint.scripts.fetchRemove(script_id) orelse unreachable;
            self.allocator.free(removed.key);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "could not track breakpoint replay; target recovery requested");
            return;
        }
        const params_json = self.allocator.dupe(u8, breakpoint.params_json) catch {
            self.removePendingLocked(relay_id);
            breakpoint.pending -= 1;
            self.dropBreakpointIfSettledLocked(key);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "could not retain breakpoint replay parameters; target recovery requested");
            return;
        };
        self.mutex.unlock();

        const json = std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{s}}}", .{ relay_id, params_json }) catch {
            self.allocator.free(params_json);
            self.finishBreakpointReplayFailure(key, relay_id);
            self.failBreakpointSessionLocked(session, "could not create breakpoint replay; target recovery requested");
            return;
        };
        defer allocator.free(json);
        defer self.allocator.free(params_json);
        if (!self.relay.sendData(&self.target, json)) self.failBreakpointSessionLocked(session, "relay did not accept a breakpoint replay; target recovery requested");
    }

    fn finishBreakpointReplayFailure(self: *Bridge, key: u64, relay_id: u64) void {
        self.mutex.lock();
        self.removePendingLocked(relay_id);
        if (self.findBreakpointLocked(key)) |breakpoint| {
            if (breakpoint.pending > 0) breakpoint.pending -= 1;
            self.dropBreakpointIfSettledLocked(key);
        }
        self.mutex.unlock();
    }

    fn scriptUrlLocked(self: *Bridge, script_id: []const u8) ?[]const u8 {
        const script = self.scripts.get(script_id) orelse return null;
        return script.url;
    }

    fn breakpointIdForAlias(self: *Bridge, allocator: Allocator, id: []const u8) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.url_breakpoints.items) |breakpoint| {
            for (breakpoint.aliases.items) |alias| {
                if (std.mem.eql(u8, alias, id)) return allocator.dupe(u8, breakpoint.canonical_id orelse alias) catch null;
            }
        }
        return null;
    }

    fn handleInitialBreakpointReply(self: *Bridge, key: u64, object: std.json.ObjectMap, allocator: Allocator) void {
        const ReplayScript = struct { id: []u8, url: []u8 };
        var replay_all: std.ArrayListUnmanaged(ReplayScript) = .empty;
        defer {
            for (replay_all.items) |script| {
                self.allocator.free(script.id);
                self.allocator.free(script.url);
            }
            replay_all.deinit(self.allocator);
        }
        var remove_id: ?[]u8 = null;
        var resolved_id: ?[]u8 = null;
        var state_failure_session: ?transport.SessionId = null;
        self.mutex.lock();
        const breakpoint = self.findBreakpointLocked(key) orelse {
            self.mutex.unlock();
            return;
        };
        if (breakpoint.pending > 0) breakpoint.pending -= 1;
        const result = object.get("result");
        const id = if (result != null and result.? == .object) result.?.object.get("breakpointId") else null;
        if (id) |value| {
            if (value == .string) {
                if (!self.addBreakpointAliasLocked(breakpoint, value.string) and !self.breakpointHasAliasLocked(breakpoint, value.string)) state_failure_session = breakpoint.session;
                breakpoint.ready = true;
                breakpoint.replay_needed = if (result.?.object.get("locations")) |locations| locations == .array and locations.array.items.len == 0 else false;
                if (!breakpoint.active) {
                    remove_id = self.allocator.dupe(u8, value.string) catch null;
                    if (remove_id != null) breakpoint.remove_pending += 1;
                } else {
                    resolved_id = self.allocator.dupe(u8, value.string) catch null;
                }
                if (breakpoint.active and breakpoint.replay_needed) {
                    var iterator = breakpoint.pending_scripts.iterator();
                    while (iterator.next()) |entry| {
                        const script_id = self.allocator.dupe(u8, entry.key_ptr.*) catch {
                            state_failure_session = breakpoint.session;
                            break;
                        };
                        const script_url = self.allocator.dupe(u8, entry.value_ptr.*) catch {
                            self.allocator.free(script_id);
                            state_failure_session = breakpoint.session;
                            break;
                        };
                        replay_all.append(self.allocator, .{ .id = script_id, .url = script_url }) catch {
                            self.allocator.free(script_id);
                            self.allocator.free(script_url);
                            state_failure_session = breakpoint.session;
                            break;
                        };
                    }
                }
                self.clearPendingScriptsLocked(breakpoint);
            }
        } else {
            breakpoint.active = false;
        }
        const session = breakpoint.session;
        self.dropBreakpointIfSettledLocked(key);
        self.mutex.unlock();
        if (state_failure_session) |failed_session| {
            self.failBreakpointSession(failed_session, "breakpoint state byte budget exceeded");
            return;
        }
        if (remove_id) |owned| {
            defer self.allocator.free(owned);
            self.injectBreakpointRemove(session, key, owned, allocator);
            self.discardDeferredBreakpointEvents(owned);
        }
        if (resolved_id) |owned| {
            defer self.allocator.free(owned);
            self.flushDeferredBreakpointEvents(owned);
        }
        for (replay_all.items) |script| self.queueBreakpointReplay(key, script.id, script.url, allocator);
    }

    fn handleBreakpointReplayReply(self: *Bridge, key: u64, script_id: ?[]const u8, object: std.json.ObjectMap, allocator: Allocator) void {
        var remove_id: ?[]u8 = null;
        var resolved_id: ?[]u8 = null;
        var state_failure_session: ?transport.SessionId = null;
        var replay_failure_session: ?transport.SessionId = null;
        var replay_succeeded = false;
        self.mutex.lock();
        const breakpoint = self.findBreakpointLocked(key) orelse {
            self.mutex.unlock();
            return;
        };
        if (breakpoint.pending > 0) breakpoint.pending -= 1;
        const already_resolved = if (script_id) |id| breakpoint.scripts.get(id) == .resolved else false;
        if (breakpoint.active and !already_resolved and object.get("error") != null) {
            replay_failure_session = breakpoint.session;
        }
        if (object.get("result")) |result| {
            if (result == .object) {
                if (result.object.get("breakpointId")) |id| {
                    if (id == .string) {
                        replay_succeeded = true;
                        if (script_id) |resolved_script| {
                            if (breakpoint.scripts.getPtr(resolved_script)) |state| state.* = .resolved;
                        }
                        if (!self.addBreakpointAliasLocked(breakpoint, id.string) and !self.breakpointHasAliasLocked(breakpoint, id.string)) state_failure_session = breakpoint.session;
                        if (!breakpoint.active) {
                            remove_id = self.allocator.dupe(u8, id.string) catch null;
                            if (remove_id != null) breakpoint.remove_pending += 1;
                        } else {
                            resolved_id = self.allocator.dupe(u8, id.string) catch null;
                        }
                    }
                }
            }
        }
        if (breakpoint.active and !already_resolved and !replay_succeeded and replay_failure_session == null) {
            replay_failure_session = breakpoint.session;
        }
        const session = breakpoint.session;
        self.dropBreakpointIfSettledLocked(key);
        self.mutex.unlock();
        if (state_failure_session) |failed_session| {
            self.failBreakpointSession(failed_session, "breakpoint state byte budget exceeded");
            return;
        }
        if (replay_failure_session) |failed_session| {
            self.failBreakpointSession(failed_session, "breakpoint replay failed; target recovery requested");
            return;
        }
        if (remove_id) |owned| {
            defer self.allocator.free(owned);
            self.injectBreakpointRemove(session, key, owned, allocator);
            self.discardDeferredBreakpointEvents(owned);
        }
        if (resolved_id) |owned| {
            defer self.allocator.free(owned);
            self.flushDeferredBreakpointEvents(owned);
        }
    }

    fn removeUrlBreakpoint(self: *Bridge, session: transport.SessionId, breakpoint_id: []const u8, allocator: Allocator) void {
        var remove_ids: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (remove_ids.items) |id| self.allocator.free(id);
            remove_ids.deinit(self.allocator);
        }
        self.mutex.lock();
        var matched_key: ?u64 = null;
        for (self.url_breakpoints.items) |*breakpoint| {
            if (breakpoint.session != session or breakpoint.canonical_id == null or !std.mem.eql(u8, breakpoint.canonical_id.?, breakpoint_id)) continue;
            breakpoint.active = false;
            breakpoint.remove_pending += 1;
            matched_key = breakpoint.key;
            for (breakpoint.aliases.items) |alias| {
                if (std.mem.eql(u8, alias, breakpoint_id)) continue;
                remove_ids.append(self.allocator, self.allocator.dupe(u8, alias) catch continue) catch continue;
            }
            break;
        }
        if (matched_key) |key| self.dropBreakpointIfSettledLocked(key);
        self.mutex.unlock();
        if (matched_key) |key| {
            for (remove_ids.items) |id| self.injectBreakpointRemoveLocked(session, key, id, allocator, false);
        }
    }

    fn disableUrlBreakpoints(self: *Bridge, session: transport.SessionId) void {
        self.mutex.lock();
        for (self.url_breakpoints.items) |*breakpoint| if (breakpoint.session == session) {
            breakpoint.active = false;
            breakpoint.disable_pending = true;
        };
        self.clearDeferredBreakpointEventsLocked();
        self.mutex.unlock();
    }

    fn replayBreakpointsForScript(self: *Bridge, script_id: []const u8, url: []const u8, allocator: Allocator) void {
        var keys: std.ArrayListUnmanaged(u64) = .empty;
        var overflow_session: ?transport.SessionId = null;
        defer keys.deinit(allocator);
        self.mutex.lock();
        for (self.url_breakpoints.items) |*breakpoint| {
            if (!breakpoint.active) continue;
            if (!breakpoint.is_regex and !std.mem.eql(u8, breakpoint.url, url)) continue;
            if (!breakpoint.ready) {
                if (breakpoint.pending_scripts.count() >= max_scripts and !breakpoint.pending_scripts.contains(script_id)) {
                    overflow_session = breakpoint.session;
                    break;
                }
                const id_copy = self.allocator.dupe(u8, script_id) catch {
                    overflow_session = breakpoint.session;
                    break;
                };
                const url_copy = self.allocator.dupe(u8, url) catch {
                    self.allocator.free(id_copy);
                    overflow_session = breakpoint.session;
                    break;
                };
                const parsed = breakpoint.pending_scripts.getOrPut(self.allocator, id_copy) catch {
                    self.allocator.free(id_copy);
                    self.allocator.free(url_copy);
                    overflow_session = breakpoint.session;
                    break;
                };
                if (parsed.found_existing) {
                    self.allocator.free(id_copy);
                    self.allocator.free(url_copy);
                } else parsed.value_ptr.* = url_copy;
                if (self.breakpointStateBytesLocked() > max_breakpoint_state_bytes) {
                    overflow_session = breakpoint.session;
                    break;
                }
                continue;
            }
            if (!breakpoint.replay_needed) continue;
            keys.append(allocator, breakpoint.key) catch {
                overflow_session = breakpoint.session;
                break;
            };
        }
        self.mutex.unlock();
        if (overflow_session) |session| {
            self.failBreakpointSession(session, "breakpoint script tracking limit exceeded");
            return;
        }
        for (keys.items) |key| self.queueBreakpointReplay(key, script_id, url, allocator);
    }

    fn canonicalizeBreakpointId(self: *Bridge, allocator: Allocator, value: *std.json.Value) void {
        if (value.* != .string) return;
        const canonical = self.breakpointIdForAlias(allocator, value.string) orelse return;
        value.* = .{ .string = canonical };
    }

    pub fn onMessage(self: *Bridge, session_id: transport.SessionId, payload: []const u8) void {
        self.mutex.lock();
        var attached = false;
        for (self.sessions.items) |session| {
            if (session.id == session_id) {
                attached = true;
                break;
            }
        }
        const recovering = if (self.recovery) |recovery| recovery.session == session_id else false;
        self.mutex.unlock();
        // A rejected or already closed session can still have messages in flight; those must not reach the target or the shared caller state.
        if (!attached) {
            logDrop("message from a session that is not attached");
            return;
        }
        if (recovering) {
            var parsed_request = std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch return;
            defer parsed_request.deinit();
            const request_id = if (parsed_request.value == .object) parsed_request.value.object.get("id") orelse std.json.Value{ .null = {} } else std.json.Value{ .null = {} };
            return self.replyError(session_id, request_id, -32000, "Session is detaching while target recovery is pending");
        }
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch {
            return self.replyError(session_id, null, -32700, "Parse error");
        };
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |map| map,
            else => return self.replyError(session_id, null, -32600, "Invalid request"),
        };
        const id = object.get("id") orelse return;
        const method = object.get("method") orelse {
            return self.replyError(session_id, id, -32600, "Invalid request");
        };
        const name = switch (method) {
            .string => |text| text,
            else => return self.replyError(session_id, id, -32600, "Invalid request"),
        };
        const params = object.get("params") orelse std.json.Value{ .null = {} };

        if (self.isSessionDetached(session_id) and !std.mem.eql(u8, name, "JSBay.detach")) {
            return self.replyError(session_id, id, -32000, "The relay session has been detached");
        }

        if (std.mem.eql(u8, name, "JSBay.detach")) {
            if (id != .integer) return self.replyError(session_id, id, -32600, "Invalid request id");
            if (params != .null and (params != .object or params.object.count() != 0)) {
                return self.replyError(session_id, id, -32602, "JSBay.detach does not accept parameters");
            }
            if (!self.sendExplicitDetach(session_id)) {
                return self.replyError(session_id, id, -32000, "Could not send the relay detach notification");
            }
            return self.replyResult(session_id, id, .empty);
        }

        if (std.mem.eql(u8, name, "Runtime.getProperties")) {
            if (params == .object) {
                if (params.object.get("objectId")) |object_id| {
                    if (object_id == .string) {
                        if (self.scopePartner(object_id.string)) |partner| {
                            defer self.allocator.free(partner);
                            return self.startMergedProperties(session_id, id, params, object_id.string, partner);
                        }
                    }
                }
            }
        }
        if (!isRelayMethod(name)) return self.localReply(session_id, id, name);
        if (std.mem.eql(u8, name, "Debugger.getScriptSource")) {
            const known = if (params == .object) switch (params.object.get("scriptId") orelse std.json.Value{ .null = {} }) {
                .string => |script_id| scriptKnown(self, script_id),
                else => false,
            } else false;
            if (!known) return self.replyError(session_id, id, -32602, "Unknown scriptId");
        }

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const translated = translateParams(self, arena.allocator(), name, params) catch {
            return self.replyError(session_id, id, -32603, "Translation failed");
        };
        var envelope = std.json.ObjectMap{};
        const client_id: i64 = switch (id) {
            .integer => |value| value,
            else => return self.replyError(session_id, id, -32600, "Invalid request id"),
        };
        var breakpoint_key: ?u64 = null;
        if (std.mem.eql(u8, name, "Debugger.setBreakpointByUrl")) {
            breakpoint_key = self.rememberUrlBreakpoint(session_id, translated, arena.allocator());
            if (breakpoint_key == null) return self.replyError(session_id, id, -32000, "Breakpoint state budget exceeded or unavailable");
        } else if (std.mem.eql(u8, name, "Debugger.removeBreakpoint") and params == .object) {
            if (params.object.get("breakpointId")) |value| {
                if (value == .string) breakpoint_key = self.breakpointKeyByClientId(session_id, value.string);
            }
        }
        const relay_id = self.register(session_id, client_id, kindOf(name), 0, breakpoint_key);
        envelope.put(arena.allocator(), "id", .{ .integer = @intCast(relay_id) }) catch return;
        envelope.put(arena.allocator(), "method", .{ .string = name }) catch return;
        if (translated) |value| envelope.put(arena.allocator(), "params", value) catch return;

        var writer: std.Io.Writer.Allocating = .init(arena.allocator());
        std.json.Stringify.value(std.json.Value{ .object = envelope }, .{}, &writer.writer) catch return;
        self.frontend_mutex.lock();
        self.mutex.lock();
        var still_attached = false;
        for (self.sessions.items) |session| if (session.id == session_id) {
            still_attached = true;
            break;
        };
        if (!still_attached) {
            self.removePendingLocked(relay_id);
            if (breakpoint_key) |key| self.discardBreakpointLocked(key);
        }
        self.mutex.unlock();
        if (!still_attached) {
            self.frontend_mutex.unlock();
            return;
        }
        if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) {
            if (params == .object) {
                if (params.object.get("breakpointId")) |breakpoint_id| {
                    if (breakpoint_id == .string) self.removeUrlBreakpoint(session_id, breakpoint_id.string, arena.allocator());
                }
            }
        } else if (std.mem.eql(u8, name, "Debugger.disable")) {
            self.disableUrlBreakpoints(session_id);
        }
        if (std.mem.eql(u8, name, "Debugger.stepOut")) {
            armStepOut(self);
        } else if (std.mem.eql(u8, name, "Debugger.resume") or std.mem.eql(u8, name, "Debugger.stepOver") or std.mem.eql(u8, name, "Debugger.stepInto") or std.mem.eql(u8, name, "Debugger.continueToLocation") or std.mem.eql(u8, name, "Debugger.stepOut")) {
            clearCaller(self);
        }
        _ = self.relay.sendData(&self.target, writer.written());
        if (std.mem.eql(u8, name, "Runtime.enable")) self.sendExecutionContext(session_id);
        // A Web Inspector frontend activates breakpoints after enabling the debugger. JSC does not pause at a resolved breakpoint until that switch is on.
        if (std.mem.eql(u8, name, "Debugger.enable")) {
            self.inject("Debugger.setBreakpointsActive", "{\"active\":true}", arena.allocator());
            // JSC only pauses at `debugger` statements when the frontend arms this WebKit-specific switch. CDP has no equivalent command.
            self.inject("Debugger.setPauseOnDebuggerStatements", "{\"enabled\":true}", arena.allocator());
        }
        self.frontend_mutex.unlock();
    }

    /// JSC keeps its single JavaScript context in the inspected process and never announces it, while CDP clients wait for `Runtime.executionContextCreated` before they can evaluate anything.
    fn sendExecutionContext(self: *Bridge, session_id: transport.SessionId) void {
        const event = "{\"method\":\"Runtime.executionContextCreated\",\"params\":{\"context\":{\"id\":1,\"origin\":\"\",\"name\":\"jsbay\",\"uniqueId\":\"jsbay-context-1\",\"auxData\":{\"isDefault\":true,\"type\":\"default\"}}}}";
        _ = self.frontend.sendText(session_id, event);
    }

    fn localReply(self: *Bridge, session_id: transport.SessionId, id: std.json.Value, name: []const u8) void {
        if (std.mem.eql(u8, name, "Schema.getDomains")) return self.replyResult(session_id, id, .domains_empty);
        if (std.mem.endsWith(u8, name, ".enable") or std.mem.endsWith(u8, name, ".disable")) return self.replyResult(session_id, id, .empty);
        if (std.mem.eql(u8, name, "Target.setAutoAttach") or std.mem.eql(u8, name, "Target.setDiscoverTargets")) return self.replyResult(session_id, id, .empty);
        if (std.mem.eql(u8, name, "Runtime.getHeapUsage")) return self.replyResult(session_id, id, .heap_usage_zero);
        self.replyError(session_id, id, -32601, "Method not found");
    }

    fn replyResult(self: *Bridge, session_id: transport.SessionId, id: std.json.Value, result: local_reply.Result) void {
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        local_reply.write(&writer.writer, id, result) catch return;
        _ = self.frontend.sendText(session_id, writer.written());
    }

    fn replyError(self: *Bridge, session_id: transport.SessionId, id: ?std.json.Value, code: i64, message: []const u8) void {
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

    fn register(self: *Bridge, session_id: transport.SessionId, client_id: i64, kind: MethodKind, merge_id: u64, breakpoint_key: ?u64) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const relay_id = self.next_id;
        self.next_id += 1;
        self.pending.put(self.allocator, relay_id, .{ .session = session_id, .client_id = client_id, .kind = kind, .merge_id = merge_id, .breakpoint_key = breakpoint_key }) catch {};
        return relay_id;
    }

    /// Reserves a relay id for a command the bridge issues itself. The reply is dropped instead of routed to a client.
    fn registerInternal(self: *Bridge) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const relay_id = self.next_id;
        self.next_id += 1;
        self.pending.put(self.allocator, relay_id, .{ .internal = true }) catch {};
        return relay_id;
    }

    fn inject(self: *Bridge, method: []const u8, params_json: []const u8, allocator: Allocator) void {
        const relay_id = self.registerInternal();
        const json = std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ relay_id, method, params_json }) catch return;
        _ = self.relay.sendData(&self.target, json);
    }

    fn injectForSession(self: *Bridge, session: transport.SessionId, method: []const u8, params_json: []const u8, kind: MethodKind, breakpoint_key: u64, reserved: bool, allocator: Allocator) void {
        self.mutex.lock();
        const breakpoint = self.findBreakpointLocked(breakpoint_key) orelse {
            self.mutex.unlock();
            return;
        };
        if (!reserved) breakpoint.remove_pending += 1;
        const relay_id = self.next_id;
        self.next_id += 1;
        self.pending.put(self.allocator, relay_id, .{ .session = session, .kind = kind, .breakpoint_key = breakpoint_key, .internal = true }) catch {
            if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
            breakpoint.cleanup_failed = true;
            self.mutex.unlock();
            return;
        };
        self.mutex.unlock();
        const json = std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ relay_id, method, params_json }) catch {
            self.finishBreakpointRemoveFailure(breakpoint_key, relay_id);
            return;
        };
        _ = self.relay.sendData(&self.target, json);
    }

    fn finishBreakpointRemoveFailure(self: *Bridge, key: u64, relay_id: u64) void {
        self.mutex.lock();
        self.removePendingLocked(relay_id);
        if (self.findBreakpointLocked(key)) |breakpoint| {
            if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
            breakpoint.cleanup_failed = true;
            self.dropBreakpointIfSettledLocked(key);
        }
        self.mutex.unlock();
    }

    fn handleBreakpointRemoveReply(self: *Bridge, key: u64, object: std.json.ObjectMap) void {
        self.mutex.lock();
        if (self.findBreakpointLocked(key)) |breakpoint| {
            if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
            if (object.get("error") != null and !breakpoint.disable_confirmed) breakpoint.cleanup_failed = true;
            self.dropBreakpointIfSettledLocked(key);
        }
        self.mutex.unlock();
    }

    fn handleDebuggerDisableReply(self: *Bridge, session: transport.SessionId, object: std.json.ObjectMap) void {
        self.mutex.lock();
        var i: usize = 0;
        while (i < self.url_breakpoints.items.len) {
            const breakpoint = &self.url_breakpoints.items[i];
            if (breakpoint.session != session) {
                i += 1;
                continue;
            }
            breakpoint.disable_pending = false;
            if (object.get("error") != null) {
                breakpoint.cleanup_failed = true;
                breakpoint.disable_confirmed = false;
                i += 1;
                continue;
            }
            breakpoint.cleanup_failed = false;
            breakpoint.disable_confirmed = true;
            if (breakpoint.pending == 0 and breakpoint.remove_pending == 0) {
                self.freeUrlBreakpoint(self.url_breakpoints.orderedRemove(i));
            } else i += 1;
        }
        self.mutex.unlock();
    }

    /// Owned copy of the paired object id. The map entry can be replaced by a later pause while the request is in flight.
    fn scopePartner(self: *Bridge, object_id: []const u8) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const partner = self.scope_merges.get(object_id) orelse return null;
        return self.allocator.dupe(u8, partner) catch null;
    }

    fn clearScopeMergesLocked(self: *Bridge) void {
        var iterator = self.scope_merges.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.scope_merges.clearRetainingCapacity();
    }

    fn recordScopeMerge(self: *Bridge, local_id: []const u8, block_id: []const u8) void {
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

    fn startMergedProperties(self: *Bridge, session_id: transport.SessionId, id: std.json.Value, params: std.json.Value, primary: []const u8, secondary: []const u8) void {
        const client_id: i64 = switch (id) {
            .integer => |value| value,
            else => return self.replyError(session_id, id, -32602, "Invalid request id"),
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        self.mutex.lock();
        const merge_id = self.next_merge;
        self.next_merge += 1;
        self.merges.put(self.allocator, merge_id, .{ .session = session_id, .client_id = client_id }) catch {
            self.mutex.unlock();
            return self.replyError(session_id, id, -32603, "Merge state unavailable");
        };
        self.mutex.unlock();
        const ids = [_][]const u8{ primary, secondary };
        for (ids) |object_id| {
            var filtered = std.json.ObjectMap{};
            var iterator = params.object.iterator();
            while (iterator.next()) |entry| filtered.put(arena.allocator(), entry.key_ptr.*, entry.value_ptr.*) catch {};
            filtered.put(arena.allocator(), "objectId", .{ .string = object_id }) catch {};
            var envelope = std.json.ObjectMap{};
            const relay_id = self.register(session_id, client_id, .get_properties, merge_id, null);
            envelope.put(arena.allocator(), "id", .{ .integer = @intCast(relay_id) }) catch return;
            envelope.put(arena.allocator(), "method", .{ .string = "Runtime.getProperties" }) catch return;
            envelope.put(arena.allocator(), "params", .{ .object = filtered }) catch return;
            var writer: std.Io.Writer.Allocating = .init(arena.allocator());
            std.json.Stringify.value(std.json.Value{ .object = envelope }, .{}, &writer.writer) catch return;
            _ = self.relay.sendData(&self.target, writer.written());
        }
    }

    fn mergePart(self: *Bridge, merge_id: u64, object: std.json.ObjectMap) void {
        const properties = extractProperties(self.allocator, object);
        self.mutex.lock();
        const entry = self.merges.getPtr(merge_id) orelse {
            self.mutex.unlock();
            if (properties) |owned| self.allocator.free(owned);
            logDrop("merged reply for an unknown merge");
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
        if (first == null and second == null) return self.replyError(session, .{ .integer = client_id }, -32603, "Scope properties unavailable");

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
        self.sendReply(session, client_id, out.written());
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

    /// Routes one relay notification or reply. Exposed so tests can feed scripted relay traffic.
    pub fn deliver(self: *Bridge, data: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch {
            logDrop("relay data that is not JSON");
            return;
        };
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |map| map,
            else => {
                logDrop("relay data that is not a JSON object");
                return;
            },
        };

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var copy = object;
        if (object.get("method") != null) {
            if (object.get("method")) |method| {
                if (method == .string and std.mem.eql(u8, method.string, "Debugger.resumed") and self.completeRecoveryFromEvent()) return;
            }
            if (self.deferUnmappedBreakpointEvent(object, data)) return;
            copy = postProcessEvent(self, arena.allocator(), object) catch {
                logDrop("relay event that could not be translated");
                return;
            };
            self.broadcast(arena.allocator(), copy);
            return;
        }
        const id = object.get("id") orelse {
            logDrop("relay message without an id or method");
            return;
        };
        const relay_id: u64 = switch (id) {
            .integer => |value| if (value >= 0) @intCast(value) else {
                logDrop("relay reply with a negative id");
                return;
            },
            else => {
                logDrop("relay reply with a non-integer id");
                return;
            },
        };
        const pending = self.take(relay_id) orelse {
            logDrop("relay reply for an unknown or already answered id");
            return;
        };
        defer self.freePending(pending);
        if (pending.kind == .breakpoint_remove) {
            if (pending.breakpoint_key) |key| self.handleBreakpointRemoveReply(key, object);
            return;
        }
        if (pending.kind == .recovery_resume) {
            self.handleRecoveryReply(pending.session, object);
            return;
        }
        if (pending.kind == .debugger_disable) self.handleDebuggerDisableReply(pending.session, object);
        if (pending.kind == .breakpoint_replay) {
            if (pending.breakpoint_key) |key| self.handleBreakpointReplayReply(key, pending.breakpoint_script_id, object, arena.allocator());
            return;
        }
        if (pending.internal) return;
        if (pending.kind == .set_breakpoint_by_url) {
            if (pending.breakpoint_key) |key| self.handleInitialBreakpointReply(key, object, arena.allocator());
        }
        if (pending.kind == .remove_breakpoint) {
            if (pending.breakpoint_key) |key| self.handleBreakpointRemoveReply(key, object);
        }
        if (pending.merge_id != 0) return self.mergePart(pending.merge_id, object);
        copy.put(arena.allocator(), "id", .{ .integer = pending.client_id }) catch return;
        if (pending.kind != .other) copy = postProcessReply(arena.allocator(), copy, pending.kind) catch {
            logDrop("relay reply that could not be translated");
            return;
        };
        var writer: std.Io.Writer.Allocating = .init(arena.allocator());
        std.json.Stringify.value(std.json.Value{ .object = copy }, .{}, &writer.writer) catch return;
        self.sendReply(pending.session, pending.client_id, writer.written());
    }

    /// Answers a client, turning a message the transport cannot carry into an error reply so the request is not left hanging.
    fn sendReply(self: *Bridge, session: transport.SessionId, client_id: i64, text: []const u8) void {
        if (text.len > max_frontend_bytes) {
            logDrop("reply larger than the transport accepts");
            return self.replyError(session, .{ .integer = client_id }, -32000, "Reply exceeds the CDP transport message limit");
        }
        if (!self.frontend.sendText(session, text)) {
            logDrop("reply the transport refused");
            return self.replyError(session, .{ .integer = client_id }, -32000, "Reply could not be queued for delivery");
        }
    }

    /// The relay does not answer every resume or step command, sometimes only reporting `Debugger.resumed`. Answer the oldest outstanding such request so a client that waits for the reply does not hang; a relay reply that arrives later is dropped as already answered.
    fn answerResume(self: *Bridge) void {
        self.mutex.lock();
        var oldest: ?u64 = null;
        var iterator = self.pending.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.kind != .resume_like) continue;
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
        self.freePending(pending.value);
        self.replyResult(pending.value.session, .{ .integer = pending.value.client_id }, .empty);
    }

    fn take(self: *Bridge, relay_id: u64) ?Pending {
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.pending.fetchRemove(relay_id) orelse return null;
        return entry.value;
    }

    fn broadcast(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap) void {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |session| {
            _ = self.frontend.sendText(session.id, writer.written());
        }
    }
};

fn kindOf(name: []const u8) Bridge.MethodKind {
    if (std.mem.eql(u8, name, "Debugger.enable")) return .debugger_enable;
    if (std.mem.eql(u8, name, "Debugger.setBreakpointByUrl")) return .set_breakpoint_by_url;
    if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) return .remove_breakpoint;
    if (std.mem.eql(u8, name, "Debugger.disable")) return .debugger_disable;
    if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) return .remove_breakpoint;
    if (std.mem.eql(u8, name, "Debugger.disable")) return .debugger_disable;
    if (std.mem.eql(u8, name, "Runtime.evaluate")) return .evaluate;
    if (std.mem.eql(u8, name, "Debugger.evaluateOnCallFrame")) return .evaluate_on_call_frame;
    if (std.mem.eql(u8, name, "Runtime.callFunctionOn")) return .call_function_on;
    if (std.mem.eql(u8, name, "Debugger.resume") or std.mem.eql(u8, name, "Debugger.stepOver") or std.mem.eql(u8, name, "Debugger.stepInto") or std.mem.eql(u8, name, "Debugger.stepOut") or std.mem.eql(u8, name, "Debugger.continueToLocation")) return .resume_like;
    if (std.mem.eql(u8, name, "Runtime.getProperties")) return .get_properties;
    return .other;
}

fn monotonicNowMs() ?i64 {
    var timestamp: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &timestamp) != 0) return null;
    return @as(i64, @intCast(timestamp.sec)) * 1000 + @as(i64, @intCast(@divTrunc(timestamp.nsec, std.time.ns_per_ms)));
}

fn isRelayMethod(name: []const u8) bool {
    const methods = [_][]const u8{
        "Runtime.enable",
        "Runtime.disable",
        "Runtime.evaluate",
        "Runtime.callFunctionOn",
        "Runtime.getProperties",
        "Runtime.releaseObject",
        "Runtime.releaseObjectGroup",
        "Runtime.discardConsoleEntries",
        "Runtime.getIsolateId",
        "Debugger.enable",
        "Debugger.disable",
        "Debugger.setBreakpointsActive",
        "Debugger.setBreakpointByUrl",
        "Debugger.setBreakpoint",
        "Debugger.removeBreakpoint",
        "Debugger.continueToLocation",
        "Debugger.pause",
        "Debugger.resume",
        "Debugger.stepOver",
        "Debugger.stepInto",
        "Debugger.stepOut",
        "Debugger.setPauseOnExceptions",
        "Debugger.evaluateOnCallFrame",
        "Debugger.getScriptSource",
        "Debugger.getPossibleBreakpoints",
        "Debugger.searchInContent",
        "Debugger.setBlackboxPatterns",
        "Debugger.setAsyncStackTraceDepth",
        "Debugger.setInstrumentationBreakpoint",
        "Debugger.setBreakpointOnFunctionCall",
    };
    for (methods) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

const evaluate_keys = [_][]const u8{
    "expression",        "objectGroup",   "includeCommandLineAPI", "doNotPauseOnExceptionsAndMuteConsole",
    "contextId",         "returnByValue", "generatePreview",       "userGesture",
    "awaitPromise",      "REPLMode",      "emulateUserGesture",    "uniqueContextId",
    "throwOnSideEffect", "timeout",
};

const call_function_keys = [_][]const u8{
    "functionDeclaration", "objectId",        "arguments",          "doNotPauseOnExceptionsAndMuteConsole",
    "returnByValue",       "generatePreview", "emulateUserGesture", "awaitPromise",
    "objectGroup",
};

const get_properties_keys = [_][]const u8{
    "objectId", "ownProperties", "generatePreview", "nonIndexedPropertiesOnly", "accessorPropertiesOnly",
};

const evaluate_on_call_frame_keys = [_][]const u8{
    "callFrameId",   "expression",      "objectGroup",        "includeCommandLineAPI",
    "returnByValue", "generatePreview", "emulateUserGesture",
};

/// JSC resolves a breakpoint per statement, so a column offset is dropped to keep the breakpoint on the statement under the client's cursor. Two cases keep it: a single-line script, where the column is the only way to name a statement, and `continueToLocation`, where zeroing the column moves the target behind the position execution resumes from.
fn dropStatementOffset(self: *Bridge, method: []const u8, params: *std.json.ObjectMap) void {
    if (std.mem.eql(u8, method, "Debugger.continueToLocation")) return;
    if (targetsSingleLineScript(self, params.*)) return;
    if (params.getPtr("columnNumber")) |column| {
        if (column.* == .integer and column.integer > 0) column.* = .{ .integer = 0 };
    }
    const location = params.getPtr("location") orelse return;
    if (location.* != .object) return;
    if (location.object.getPtr("columnNumber")) |column| {
        if (column.* == .integer and column.integer > 0) column.* = .{ .integer = 0 };
    }
}

fn targetsSingleLineScript(self: *Bridge, params: std.json.ObjectMap) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (scriptIdOf(params)) |script_id| {
        if (self.scripts.get(script_id)) |script| return script.end_line == 0;
    }
    // The pattern is not evaluated against recorded URLs, so the client's offset is kept: the relay resolves it against every match, and a single-line match needs it to name a statement.
    if (params.get("urlRegex") != null) return true;
    const url = switch (params.get("url") orelse return false) {
        .string => |text| text,
        else => return false,
    };
    // One URL can match several parsed scripts, for example after a reload. The column is kept only when every match is single-line, because a multi-line match would place the breakpoint at the statement under the offset rather than at the start of the line.
    var matched = false;
    var iterator = self.scripts.iterator();
    while (iterator.next()) |entry| {
        if (!std.mem.eql(u8, entry.value_ptr.url, url)) continue;
        if (entry.value_ptr.end_line != 0) return false;
        matched = true;
    }
    return matched;
}

fn scriptIdOf(params: std.json.ObjectMap) ?[]const u8 {
    if (params.get("scriptId")) |value| {
        if (value == .string) return value.string;
    }
    const location = params.get("location") orelse return null;
    if (location != .object) return null;
    const nested = location.object.get("scriptId") orelse return null;
    return if (nested == .string) nested.string else null;
}

fn translateParams(self: *Bridge, allocator: Allocator, method: []const u8, params: std.json.Value) !?std.json.Value {
    if (params != .object) return null;
    const source = params.object;
    if (std.mem.eql(u8, method, "Debugger.setBreakpointByUrl") or std.mem.eql(u8, method, "Debugger.setBreakpoint") or std.mem.eql(u8, method, "Debugger.continueToLocation")) {
        var filtered = std.json.ObjectMap{};
        var iterator = source.iterator();
        while (iterator.next()) |entry| filtered.put(allocator, entry.key_ptr.*, entry.value_ptr.*) catch {};
        if (source.get("condition")) |condition| {
            var options = std.json.ObjectMap{};
            options.put(allocator, "condition", condition) catch {};
            filtered.put(allocator, "options", .{ .object = options }) catch {};
            _ = filtered.swapRemove("condition");
        }
        dropStatementOffset(self, method, &filtered);
        return .{ .object = filtered };
    }
    const allowed: ?[]const []const u8 = if (std.mem.eql(u8, method, "Runtime.evaluate"))
        &evaluate_keys
    else if (std.mem.eql(u8, method, "Runtime.callFunctionOn"))
        &call_function_keys
    else if (std.mem.eql(u8, method, "Runtime.getProperties"))
        &get_properties_keys
    else if (std.mem.eql(u8, method, "Debugger.evaluateOnCallFrame"))
        &evaluate_on_call_frame_keys
    else
        null;
    if (allowed) |keys| {
        var filtered = std.json.ObjectMap{};
        for (keys) |key| {
            if (source.get(key)) |value| filtered.put(allocator, key, value) catch {};
        }
        // The bridge advertises one synthetic context; the relay addresses the only context the target has.
        _ = filtered.swapRemove("contextId");
        _ = filtered.swapRemove("uniqueContextId");
        // CDP spells the option that keeps a throwing evaluation from pausing the target differently from the relay. It applies to every command that runs JavaScript.
        const runs_javascript = std.mem.eql(u8, method, "Runtime.evaluate") or std.mem.eql(u8, method, "Runtime.callFunctionOn") or std.mem.eql(u8, method, "Debugger.evaluateOnCallFrame");
        if (runs_javascript) {
            const silent = switch (source.get("silent") orelse std.json.Value{ .bool = false }) {
                .bool => |flag| flag,
                else => false,
            };
            if (silent and source.get("doNotPauseOnExceptionsAndMuteConsole") == null) {
                filtered.put(allocator, "doNotPauseOnExceptionsAndMuteConsole", .{ .bool = true }) catch {};
            }
        }
        return .{ .object = filtered };
    }
    return .{ .object = source };
}

fn scriptUrl(self: *Bridge, script_id: []const u8) ?[]const u8 {
    self.mutex.lock();
    defer self.mutex.unlock();
    const script = self.scripts.get(script_id) orelse return null;
    return script.url;
}

/// An evicted script id remains known while its bounded tombstone is retained, because the relay may still hold the source. An id absent from both stores is answered locally.
fn scriptKnown(self: *Bridge, script_id: []const u8) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.scripts.contains(script_id)) return true;
    for (self.evicted_scripts.items) |evicted| {
        if (std.mem.eql(u8, evicted, script_id)) return true;
    }
    return false;
}

fn recordScript(self: *Bridge, params: std.json.ObjectMap) void {
    const script_id = switch (params.get("scriptId") orelse return) {
        .string => |text| text,
        else => return,
    };
    const raw_url = switch (params.get("url") orelse std.json.Value{ .string = "" }) {
        .string => |text| text,
        else => "",
    };
    const source_url = switch (params.get("sourceURL") orelse std.json.Value{ .string = "" }) {
        .string => |text| text,
        else => "",
    };
    const url = if (raw_url.len != 0) raw_url else source_url;
    const owned_url = self.allocator.dupe(u8, url) catch return;
    const owned_key = self.allocator.dupe(u8, script_id) catch {
        self.allocator.free(owned_url);
        return;
    };
    const script = Bridge.Script{
        .url = owned_url,
        .end_line = switch (params.get("endLine") orelse std.json.Value{ .integer = -1 }) {
            .integer => |value| value,
            else => -1,
        },
        .end_column = switch (params.get("endColumn") orelse std.json.Value{ .integer = -1 }) {
            .integer => |value| value,
            else => -1,
        },
    };
    self.mutex.lock();
    defer self.mutex.unlock();
    const entry = self.scripts.getOrPut(self.allocator, owned_key) catch {
        self.allocator.free(owned_key);
        self.allocator.free(owned_url);
        return;
    };
    if (entry.found_existing) {
        self.allocator.free(owned_key);
        self.allocator.free(entry.value_ptr.url);
    }
    entry.value_ptr.* = script;
    if (!entry.found_existing) self.script_order.append(self.allocator, entry.key_ptr.*) catch {
        const removed = self.scripts.fetchRemove(entry.key_ptr.*) orelse return;
        self.allocator.free(removed.key);
        self.allocator.free(removed.value.url);
        return;
    };
    while (self.script_order.items.len > max_scripts or self.scriptMetadataBytesLocked() > max_script_metadata_bytes) {
        if (self.script_order.items.len == 0) break;
        const oldest = self.script_order.orderedRemove(0);
        const removed = self.scripts.fetchRemove(oldest) orelse continue;
        const current_bytes = self.scriptMetadataBytesLocked();
        const tombstone = if (current_bytes <= max_script_metadata_bytes and removed.key.len + 32 <= max_script_metadata_bytes - current_bytes)
            self.allocator.dupe(u8, removed.key) catch null
        else
            null;
        self.allocator.free(removed.key);
        self.allocator.free(removed.value.url);
        if (tombstone) |owned| self.evicted_scripts.append(self.allocator, owned) catch self.allocator.free(owned);
        while (self.evicted_scripts.items.len > max_scripts) {
            self.allocator.free(self.evicted_scripts.orderedRemove(0));
        }
        while (self.scriptMetadataBytesLocked() > max_script_metadata_bytes and self.evicted_scripts.items.len > 0) {
            self.allocator.free(self.evicted_scripts.orderedRemove(0));
        }
    }
}

fn replaceSite(allocator: Allocator, slot: *?Bridge.CallerSite, site: ?Bridge.CallerSite) void {
    if (slot.*) |*previous| {
        allocator.free(previous.script_id);
        allocator.free(previous.function_name);
    }
    slot.* = site;
}

fn callerSite(allocator: Allocator, frame: std.json.Value) !Bridge.CallerSite {
    if (frame != .object) return error.MissingFrame;
    const location = frame.object.get("location") orelse return error.MissingFrame;
    if (location != .object) return error.MissingFrame;
    const script = location.object.get("scriptId") orelse return error.MissingFrame;
    if (script != .string) return error.MissingFrame;
    const line = switch (location.object.get("lineNumber") orelse return error.MissingFrame) {
        .integer => |value| value,
        else => return error.MissingFrame,
    };
    if (line < 0) return error.MissingFrame;
    const column = switch (location.object.get("columnNumber") orelse std.json.Value{ .integer = 0 }) {
        .integer => |value| @max(value, 0),
        else => 0,
    };
    const function_name = switch (frame.object.get("functionName") orelse std.json.Value{ .string = "" }) {
        .string => |text| text,
        else => "",
    };
    return .{
        .script_id = try allocator.dupe(u8, script.string),
        .function_name = try allocator.dupe(u8, function_name),
        .line = line,
        .column = column,
    };
}

/// Remembers where the frame below the current top frame is paused, so a later step out can report that call site.
fn storeCaller(self: *Bridge, frames: std.json.Array) void {
    if (frames.items.len < 2) return clearCaller(self);
    const site = callerSite(self.allocator, frames.items[1]) catch return clearCaller(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    replaceSite(self.allocator, &self.last_caller, site);
}

fn armStepOut(self: *Bridge) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    replaceSite(self.allocator, &self.armed_caller, null);
    const caller = self.last_caller orelse return;
    const copy = copyCallerSite(self, caller) catch return;
    self.armed_caller = copy;
}

fn copyCallerSite(self: *Bridge, site: Bridge.CallerSite) !Bridge.CallerSite {
    const script_id = try self.allocator.dupe(u8, site.script_id);
    errdefer self.allocator.free(script_id);
    return .{
        .script_id = script_id,
        .function_name = try self.allocator.dupe(u8, site.function_name),
        .line = site.line,
        .column = site.column,
    };
}

fn clearCaller(self: *Bridge) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    replaceSite(self.allocator, &self.last_caller, null);
    replaceSite(self.allocator, &self.armed_caller, null);
}

/// JSC reports the position after the last top-level statement once a step out leaves the outermost statement. Other CDP engines report the call site the frame is returning to.
fn normalizeStepOutPause(self: *Bridge, allocator: Allocator, params: *const std.json.ObjectMap) void {
    const frames = switch (params.get("callFrames") orelse return) {
        .array => |items| items,
        else => return,
    };
    if (frames.items.len == 0) return;
    const top = &frames.items[0];
    if (top.* != .object) return;
    const location = top.object.get("location") orelse return;
    if (location != .object) return;
    const script_value = location.object.get("scriptId") orelse return;
    if (script_value != .string) return;
    const line = switch (location.object.get("lineNumber") orelse return) {
        .integer => |value| value,
        else => return,
    };
    const column = switch (location.object.get("columnNumber") orelse std.json.Value{ .integer = 0 }) {
        .integer => |value| value,
        else => 0,
    };
    self.mutex.lock();
    defer self.mutex.unlock();
    const armed = self.armed_caller orelse return;
    if (!std.mem.eql(u8, armed.script_id, script_value.string)) return;
    const script = self.scripts.get(script_value.string) orelse return;
    if (script.end_line < 0) return;
    const at_end = line == script.end_line and (column == script.end_column or script.end_column < 0);
    const past_end = line > script.end_line;
    if (!at_end and !past_end) return;
    // The event outlives the caller site, so it needs its own copy of both strings before the site is released.
    const script_id = allocator.dupe(u8, armed.script_id) catch return;
    const function_name = allocator.dupe(u8, armed.function_name) catch return;
    var rewritten = std.json.ObjectMap{};
    rewritten.put(allocator, "scriptId", .{ .string = script_id }) catch return;
    rewritten.put(allocator, "lineNumber", .{ .integer = armed.line }) catch return;
    rewritten.put(allocator, "columnNumber", .{ .integer = armed.column }) catch return;
    top.object.put(allocator, "location", .{ .object = rewritten }) catch return;
    top.object.put(allocator, "functionName", .{ .string = function_name }) catch return;
    replaceSite(self.allocator, &self.armed_caller, null);
}

fn postProcessEvent(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap) !std.json.ObjectMap {
    const method = switch (object.get("method") orelse return object) {
        .string => |text| text,
        else => return object,
    };
    // The relay sends this notification without params, so it is handled before the params check. The pause that owned the scope pairing is over, however execution resumed; a resume command the target rejected keeps the pairing because the target stays paused.
    if (std.mem.eql(u8, method, "Debugger.resumed")) {
        self.mutex.lock();
        self.clearScopeMergesLocked();
        self.mutex.unlock();
        self.answerResume();
    }
    const params_value = object.getPtr("params") orelse return object;
    var params = switch (params_value.*) {
        .object => |*map| map,
        else => return object,
    };
    if (std.mem.eql(u8, method, "Debugger.scriptParsed")) {
        if (params.getPtr("url")) |url_value| {
            if (url_value.* == .string and url_value.string.len == 0) {
                if (params.get("sourceURL")) |source| {
                    if (source == .string and source.string.len != 0) url_value.* = .{ .string = source.string };
                }
            }
        }
        recordScript(self, params.*);
        const script_id = params.get("scriptId");
        const url = params.get("url");
        if (script_id != null and script_id.? == .string and url != null and url.? == .string) {
            self.replayBreakpointsForScript(script_id.?.string, url.?.string, allocator);
        }
        return object;
    }
    if (std.mem.eql(u8, method, "Debugger.breakpointResolved")) {
        if (params.getPtr("breakpointId")) |breakpoint_id| self.canonicalizeBreakpointId(allocator, breakpoint_id);
        return object;
    }
    if (!std.mem.eql(u8, method, "Debugger.paused")) return object;
    const reason = params.get("reason") orelse return object;
    if (reason == .string) {
        const mapped: ?[]const u8 = if (std.mem.eql(u8, reason.string, "Breakpoint") or std.mem.eql(u8, reason.string, "DebuggerStatement") or std.mem.eql(u8, reason.string, "PauseOnNextStatement"))
            "other"
        else if (std.mem.eql(u8, reason.string, "FunctionCall"))
            "instrumentation"
        else if (std.mem.eql(u8, reason.string, "BlackboxedScript"))
            "other"
        else
            null;
        if (mapped) |replacement| params.put(allocator, "reason", .{ .string = replacement }) catch {};
    }
    if (reason == .string and std.mem.eql(u8, reason.string, "Breakpoint")) {
        if (params.get("data")) |data| {
            if (data == .object) {
                if (params.getPtr("data")) |data_value| {
                    if (data_value.* == .object) {
                        if (data_value.*.object.getPtr("breakpointId")) |breakpoint_id| self.canonicalizeBreakpointId(allocator, breakpoint_id);
                    }
                }
                if (params.get("hitBreakpoints") == null) if (data.object.get("breakpointId")) |breakpoint| {
                    var hit = std.json.Array.init(allocator);
                    hit.append(breakpoint) catch {};
                    params.put(allocator, "hitBreakpoints", .{ .array = hit }) catch {};
                };
            }
        }
    }
    if (params.getPtr("hitBreakpoints")) |hit_value| {
        if (hit_value.* == .array) {
            for (hit_value.array.items) |*breakpoint_id| self.canonicalizeBreakpointId(allocator, breakpoint_id);
            if (params.get("callFrames")) |frames| {
                if (frames == .array and frames.array.items.len > 0 and frames.array.items[0] == .object) {
                    const location = frames.array.items[0].object.get("location") orelse std.json.Value{ .null = {} };
                    if (location == .object) {
                        const script_id = location.object.get("scriptId") orelse std.json.Value{ .null = {} };
                        if (script_id == .string) self.markBreakpointReplayResolved(script_id.string, hit_value.array.items);
                    }
                }
            }
        }
    }
    // CDP has a fixed scope type enumeration; the relay uses its own lexical scope names.
    if (params.get("callFrames")) |frames| {
        if (frames == .array) {
            for (frames.array.items) |frame| {
                if (frame != .object) continue;
                const scope_chain = frame.object.get("scopeChain") orelse continue;
                if (scope_chain != .array) continue;
                var seen_closure = false;
                var block_object: ?[]const u8 = null;
                var local_object: ?[]const u8 = null;
                for (scope_chain.array.items) |scope| {
                    if (scope != .object) continue;
                    const scope_type = scope.object.get("type") orelse continue;
                    if (scope_type != .string) continue;
                    const is_closure = std.mem.eql(u8, scope_type.string, "closure");
                    const is_block = std.mem.eql(u8, scope_type.string, "nestedLexical");
                    if (is_block or is_closure) {
                        if (scope.object.get("object")) |scope_object| {
                            if (scope_object == .object) {
                                if (scope_object.object.get("objectId")) |object_id| {
                                    if (object_id == .string) {
                                        if (is_block and block_object == null) block_object = object_id.string;
                                        if (is_closure and !seen_closure and local_object == null) local_object = object_id.string;
                                    }
                                }
                            }
                        }
                    }
                    const mapped: ?[]const u8 = if (std.mem.eql(u8, scope_type.string, "nestedLexical"))
                        "block"
                    else if (std.mem.eql(u8, scope_type.string, "globalLexicalEnvironment"))
                        "script"
                    else if (is_closure)
                        if (seen_closure) null else "local"
                    else
                        null;
                    if (is_closure) seen_closure = true;
                    if (mapped) |replacement| {
                        if (scope.object.getPtr("type")) |slot| slot.* = .{ .string = replacement };
                    }
                }
                if (block_object != null and local_object != null) self.recordScopeMerge(local_object.?, block_object.?);
            }
        }
    }
    // CDP call frames carry the script URL; the relay keeps it only in `Debugger.scriptParsed`.
    if (params.getPtr("callFrames")) |frames_value| {
        if (frames_value.* == .array) {
            for (frames_value.array.items) |*frame| {
                if (frame.* != .object) continue;
                // CDP names the top-level script frame with an empty name; the relay calls that frame global code.
                if (frame.object.getPtr("functionName")) |name_value| {
                    if (name_value.* == .string and std.mem.eql(u8, name_value.string, "global code")) name_value.* = .{ .string = "" };
                }
                if (frame.object.get("url") != null) continue;
                const location = frame.object.get("location") orelse continue;
                if (location != .object) continue;
                const script_value = location.object.get("scriptId") orelse continue;
                if (script_value != .string) continue;
                const borrowed = scriptUrl(self, script_value.string) orelse continue;
                // The script map can drop this slice on a later pause, so the reply keeps its own copy.
                const url = allocator.dupe(u8, borrowed) catch continue;
                frame.object.put(allocator, "url", .{ .string = url }) catch {};
            }
            normalizeStepOutPause(self, allocator, params);
            storeCaller(self, frames_value.array);
        }
    }
    return object;
}

fn postProcessReply(allocator: Allocator, object: std.json.ObjectMap, kind: Bridge.MethodKind) !std.json.ObjectMap {
    const result_value = object.getPtr("result") orelse return object;
    var result = switch (result_value.*) {
        .object => |*map| map,
        else => return object,
    };
    switch (kind) {
        .debugger_enable => {
            if (result.get("debuggerId") == null) result.put(allocator, "debuggerId", .{ .string = "jsbay-jsc-bridge" }) catch {};
        },
        .evaluate, .evaluate_on_call_frame, .call_function_on => {
            if (kind == .evaluate) result.put(allocator, "executionContextId", .{ .integer = 1 }) catch {};
            const thrown = switch (result.get("wasThrown") orelse std.json.Value{ .bool = false }) {
                .bool => |flag| flag,
                else => false,
            };
            if (thrown) {
                var details = std.json.ObjectMap{};
                details.put(allocator, "exceptionId", .{ .integer = 1 }) catch {};
                details.put(allocator, "text", .{ .string = "Uncaught" }) catch {};
                details.put(allocator, "lineNumber", .{ .integer = 0 }) catch {};
                details.put(allocator, "columnNumber", .{ .integer = 0 }) catch {};
                if (result.get("result")) |exception| details.put(allocator, "exception", exception) catch {};
                result.put(allocator, "exceptionDetails", .{ .object = details }) catch {};
            }
            _ = result.swapRemove("wasThrown");
        },
        .get_properties => {
            if (result.get("properties")) |properties| {
                result.put(allocator, "result", properties) catch {};
                _ = result.swapRemove("properties");
            }
        },
        .resume_like, .other, .set_breakpoint_by_url, .breakpoint_replay, .remove_breakpoint, .breakpoint_remove, .debugger_disable, .recovery_resume => {},
    }
    return object;
}
