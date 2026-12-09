//! CDP to WebKit Inspector Relay translation. One relay connection carries a single registered frontend sender, so the bridge owns the sender identity for the target: every CDP session reuses it, command ids are rewritten to unique relay ids so each reply reaches the session that issued it, and relay notifications are copied to every attached session.

const std = @import("std");
const builtin = @import("builtin");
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
        wakeNext: ?*const fn (ctx: *anyopaque) void = null,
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

    pub fn wakeNext(self: Relay) void {
        if (self.vtable.wakeNext) |wake| wake(self.ctx);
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

    fn wakeNext(ctx: *anyopaque) void {
        const self: *WireRelay = @ptrCast(@alignCast(ctx));
        self.client.wakeNext();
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
            .wakeNext = wakeNext,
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
pub const default_request_timeout_ms: u64 = 15_000;

var test_pause_translation_hook: ?*const fn (*anyopaque) void = null;
var test_pause_translation_hook_context: ?*anyopaque = null;
var test_resumed_delivery_hook: ?*const fn (*anyopaque) void = null;
var test_resumed_delivery_hook_context: ?*anyopaque = null;
pub var test_monotonic_now_ms: ?i64 = null;
pub var test_monotonic_failure = false;
pub var test_monotonic_sample_hook: ?*const fn (*anyopaque, i64) void = null;
pub var test_monotonic_sample_context: ?*anyopaque = null;
pub var test_pending_reply_hook: ?*const fn (*anyopaque) void = null;
pub var test_pending_reply_hook_context: ?*anyopaque = null;
pub var test_disable_write_failure_hook: ?*const fn (*anyopaque) void = null;
pub var test_disable_write_failure_hook_context: ?*anyopaque = null;
pub var test_initial_replay_transition_hook: ?*const fn (*anyopaque) void = null;
pub var test_initial_replay_transition_hook_context: ?*anyopaque = null;
pub var test_before_reserved_remove_hook: ?*const fn (*anyopaque) void = null;
pub var test_before_reserved_remove_hook_context: ?*anyopaque = null;
pub var test_before_remove_url_breakpoint_hook: ?*const fn (*anyopaque) void = null;
pub var test_before_remove_url_breakpoint_hook_context: ?*anyopaque = null;
pub const TestRequestAllocationFailure = enum { direct_script_id, direct_remove_id, pending_insert, serialized_request, direct_set_reply, direct_set_reply_parse };
pub var test_request_allocation_failure: ?TestRequestAllocationFailure = null;

fn takeTestRequestAllocationFailure(step: TestRequestAllocationFailure) bool {
    if (!builtin.is_test or test_request_allocation_failure != step) return false;
    test_request_allocation_failure = null;
    return true;
}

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
    direct_breakpoint_ids: std.ArrayListUnmanaged(DirectBreakpointId) = .empty,
    deferred_breakpoint_event_count: usize = 0,
    deferred_breakpoint_event_sequence: u64 = 0,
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
    request_timeout_ms: u64 = default_request_timeout_ms,
    next_id: u64 = 1,
    next_merge: u64 = 1,
    next_breakpoint: u64 = 1,
    next_remove_transaction_id: u64 = 1,
    next_disable_generation: u64 = 1,
    next_session_generation: u64 = 1,
    next_direct_breakpoint_revision: u64 = 1,

    const Session = struct {
        id: transport.SessionId,
        generation: u64 = 0,
        direct_breakpoint_clear_cutoff: u64 = 0,
        detach_sent: bool = false,
    };

    const DirectBreakpointId = struct {
        session: transport.SessionId,
        session_generation: u64,
        revision: u64,
        source_relay_id: u64,
        id: []u8,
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
        session_generation: u64 = 0,
        client_id: i64 = 0,
        kind: MethodKind = .other,
        merge_id: u64 = 0,
        breakpoint_key: ?u64 = null,
        breakpoint_remove_aggregate: bool = false,
        disable_generation: ?u64 = null,
        disable_cutoff_key: u64 = 0,
        disable_event_cutoff: u64 = 0,
        disable_cutoff_relay_id: u64 = 0,
        /// Owned by this pending request so session cleanup cannot invalidate the reply handler's script id.
        breakpoint_script_id: ?[]u8 = null,
        direct_remove_id: ?[]u8 = null,
        direct_remove_revision: ?u64 = null,
        /// Commands the bridge issues on a client's behalf. Their replies belong to no client.
        internal: bool = false,
    };

    const DisableRequest = struct {
        generation: u64,
        cutoff_key: u64,
        cutoff_relay_id: u64,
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
        remove_client_id: ?i64 = null,
        remove_transaction_id: u64 = 0,
        remove_started_ms: ?i64 = null,
        remove_timed_out: bool = false,
        remove_failed: bool = false,
        event_only: bool = false,
        disable_pending: bool = false,
        disable_confirmed: bool = false,
        disable_request_generation: u64 = 0,
        active_before_disable: bool = false,
        disable_state_changed: bool = false,
        disable_write_pending: bool = false,
        remove_cancel_generation: u64 = 0,
        cleanup_failed: bool = false,
    };

    const DeferredBreakpointEvent = struct {
        owner: transport.SessionId,
        sequence: u64,
        is_pause: bool,
        breakpoint_ids: []u8,
        breakpoint_mappings: []u8,
        replay_candidates: std.ArrayListUnmanaged(ReplayCandidate) = .empty,
        unconfirmed_candidate: bool = false,
        script_id: []u8,
        script_url: []u8,
        json: []u8,
    };

    const ReplayCandidate = struct {
        relay_id: u64,
        breakpoint_key: ?u64,
        phase: enum { initial, replay, direct },
    };

    const RemoveCompletion = struct {
        session: transport.SessionId,
        client_id: i64,
        success: bool,
        timed_out: bool = false,
    };

    const RemoveReplyOutcome = struct {
        tracked: bool,
        completion: ?RemoveCompletion,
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
        direct_set_breakpoint,
        /// A resume, step, or continue command. The relay reports `Debugger.resumed` for these and does not always answer the command itself.
        resume_like,
        other,
    };

    pub fn start(allocator: Allocator, io: std.Io, client: *wir.Client, target: wir.Target, port: u16) !*Bridge {
        return startWithRequestTimeout(allocator, io, client, target, port, default_request_timeout_ms);
    }

    pub fn startWithRequestTimeout(allocator: Allocator, io: std.Io, client: *wir.Client, target: wir.Target, port: u16, request_timeout_ms: u64) !*Bridge {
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
    pub fn init(allocator: Allocator, relay: Relay, frontend: Frontend, target: wir.Target) !*Bridge {
        return initWithRequestTimeout(allocator, relay, frontend, target, default_request_timeout_ms);
    }

    pub fn initWithRequestTimeout(allocator: Allocator, relay: Relay, frontend: Frontend, target: wir.Target, request_timeout_ms: u64) !*Bridge {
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

    pub fn boundPort(self: *Bridge) u16 {
        return self.frontend.boundPort();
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
            const data = (self.relay.nextData(self.requestWaitMs(500), self.allocator) catch |err| switch (err) {
                // The inspected process is gone, so its relay sender is gone as well and attached clients can only be released.
                error.TargetDisconnected => return self.closeAllSessions(),
                else => return err,
            }) orelse {
                self.checkBreakpointRemoveTimeouts();
                self.checkRecoveryTimeout();
                continue;
            };
            defer self.allocator.free(data);
            self.checkBreakpointRemoveTimeouts();
            self.deliver(data);
            self.checkBreakpointRemoveTimeouts();
            self.checkRecoveryTimeout();
        }
    }

    fn requestWaitMs(self: *Bridge, max_wait_ms: u64) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var has_removal_deadline = false;
        for (self.url_breakpoints.items) |breakpoint| {
            if (breakpoint.remove_client_id != null) {
                has_removal_deadline = true;
                break;
            }
        }
        if (!has_removal_deadline) return max_wait_ms;
        const now_ms = monotonicNowMs() orelse return 0;
        var wait_ms = max_wait_ms;
        for (self.url_breakpoints.items) |breakpoint| {
            if (breakpoint.remove_client_id == null) continue;
            wait_ms = @min(wait_ms, removeRequestRemainingMs(breakpoint.remove_started_ms, now_ms, self.request_timeout_ms));
        }
        return wait_ms;
    }

    pub fn checkBreakpointRemoveTimeoutsAt(self: *Bridge, now_ms: i64) void {
        self.checkBreakpointRemoveTimeoutsAtInternal(now_ms);
    }

    pub fn checkBreakpointRemoveTimeouts(self: *Bridge) void {
        self.checkBreakpointRemoveTimeoutsAtInternal(null);
    }

    fn checkBreakpointRemoveTimeoutsAtInternal(self: *Bridge, now_ms: ?i64) void {
        var completions: [max_scripts]RemoveCompletion = undefined;
        var completion_count: usize = 0;
        var has_deferred_events = false;
        self.mutex.lock();
        const sampled_now_ms = now_ms orelse monotonicNowMs();
        for (self.url_breakpoints.items) |*breakpoint| {
            const client_id = breakpoint.remove_client_id orelse continue;
            if (!removeRequestExpired(breakpoint.remove_started_ms, sampled_now_ms, self.request_timeout_ms)) continue;
            const confirmed_by_disable = breakpoint.disable_confirmed;
            if (!confirmed_by_disable) self.dropUnconfirmedTimedOutReplayEventsLocked(breakpoint);
            breakpoint.remove_client_id = null;
            breakpoint.remove_transaction_id = 0;
            breakpoint.remove_started_ms = null;
            breakpoint.remove_timed_out = true;
            breakpoint.remove_failed = !confirmed_by_disable;
            breakpoint.cleanup_failed = !confirmed_by_disable;
            breakpoint.active = false;
            breakpoint.pending = 0;
            breakpoint.remove_pending = 0;
            self.clearBreakpointPendingLocked(breakpoint.session, breakpoint.key);
            std.debug.assert(completion_count < completions.len);
            completions[completion_count] = .{ .session = breakpoint.session, .client_id = client_id, .success = confirmed_by_disable, .timed_out = !confirmed_by_disable };
            completion_count += 1;
        }
        has_deferred_events = self.deferred_breakpoint_events.items.len != 0;
        self.dropSettledBreakpointsWithoutDeferredReferencesLocked();
        self.mutex.unlock();
        for (completions[0..completion_count]) |completion| self.sendRemoveCompletion(completion);
        if (completion_count > 0 and has_deferred_events) self.recheckDeferredBreakpointEvents();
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
        if (removed) self.dropSessionState(id);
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

    fn activeSession(self: *Bridge) ?transport.SessionId {
        self.mutex.lock();
        defer self.mutex.unlock();
        return if (self.sessions.items.len == 0) null else self.sessions.items[0].id;
    }

    fn hasPendingCriticalBreakpointReply(self: *Bridge, session: transport.SessionId, relay_id: u64) bool {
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

    fn handleRelayParseFailure(self: *Bridge, owner: ?transport.SessionId, data: []const u8, err: anyerror) void {
        if (err == error.OutOfMemory) {
            if (looksLikePausedEvent(data)) {
                if (owner) |session| self.failBreakpointSession(session, "pause event parsing failed; target recovery requested");
                return;
            }
            if (owner) |session| {
                if (topLevelRelayId(data)) |relay_id| {
                    if (self.hasPendingCriticalBreakpointReply(session, relay_id)) {
                        self.failBreakpointSession(session, "breakpoint reply parsing failed; target recovery requested");
                        return;
                    }
                }
            }
        }
        logDrop("relay data that is not JSON");
    }

    fn sessionAttached(self: *Bridge, id: transport.SessionId) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |session| if (session.id == id) return true;
        return false;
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
        self.pending.put(self.allocator, relay_id, .{ .session = id, .session_generation = self.sessionGenerationLocked(id) orelse 0, .kind = .recovery_resume, .internal = true }) catch {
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
        var direct_index: usize = 0;
        while (direct_index < self.direct_breakpoint_ids.items.len) {
            if (self.direct_breakpoint_ids.items[direct_index].session == id) {
                self.allocator.free(self.direct_breakpoint_ids.orderedRemove(direct_index).id);
            } else direct_index += 1;
        }
    }

    pub fn freeUrlBreakpoint(self: *Bridge, breakpoint: UrlBreakpoint) void {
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
        for (self.deferred_breakpoint_events.items) |event| addBudgetBytes(&total, @sizeOf(DeferredBreakpointEvent) + event.breakpoint_ids.len + event.breakpoint_mappings.len + event.replay_candidates.capacity * @sizeOf(ReplayCandidate) + event.script_id.len + event.script_url.len + event.json.len);
        for (self.direct_breakpoint_ids.items) |entry| addBudgetBytes(&total, @sizeOf(DirectBreakpointId) + entry.id.len);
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
            .session_generation = self.sessionGenerationLocked(session) orelse 0,
            .kind = .breakpoint_replay,
            .breakpoint_key = key,
            .breakpoint_script_id = owned_script_id,
            .internal = true,
        }) catch {
            self.allocator.free(owned_script_id);
            return 0;
        };
        for (self.deferred_breakpoint_events.items) |*event| {
            if (event.owner != session or !std.mem.eql(u8, event.script_id, script_id)) continue;
            var had_initial = false;
            var candidate_index: usize = 0;
            while (candidate_index < event.replay_candidates.items.len) {
                const candidate = event.replay_candidates.items[candidate_index];
                if (candidate.breakpoint_key == key and candidate.phase == .initial) {
                    had_initial = true;
                    _ = event.replay_candidates.orderedRemove(candidate_index);
                } else candidate_index += 1;
            }
            if (!had_initial) continue;
            if (!self.addReplayCandidateLocked(event, .{ .relay_id = relay_id, .breakpoint_key = key, .phase = .replay })) {
                self.removePendingLocked(relay_id);
                return 0;
            }
        }
        return relay_id;
    }

    fn removePendingLocked(self: *Bridge, relay_id: u64) void {
        const removed = self.pending.fetchRemove(relay_id) orelse return;
        self.freePending(removed.value);
    }

    fn removePendingEntryLocked(self: *Bridge, key: *u64, pending: *Pending) void {
        self.freePending(pending.*);
        self.pending.removeByPtr(key);
    }

    fn freePending(self: *Bridge, pending: Pending) void {
        if (pending.breakpoint_script_id) |script_id| self.allocator.free(script_id);
        if (pending.direct_remove_id) |id| self.allocator.free(id);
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
        if (breakpoint.active or breakpoint.pending != 0 or breakpoint.remove_pending != 0 or breakpoint.remove_client_id != null or breakpoint.disable_pending or breakpoint.disable_write_pending or breakpoint.cleanup_failed) return;
        if (self.deferredEventsReferenceBreakpointLocked(breakpoint)) {
            breakpoint.event_only = true;
            return;
        }
        for (self.url_breakpoints.items, 0..) |item, index| {
            if (item.key != key) continue;
            self.freeUrlBreakpoint(self.url_breakpoints.orderedRemove(index));
            return;
        }
    }

    fn deferredEventsReferenceBreakpointLocked(self: *Bridge, breakpoint: *const UrlBreakpoint) bool {
        for (self.deferred_breakpoint_events.items) |event| {
            for (breakpoint.aliases.items) |alias| {
                if (deferredEventHasBreakpointId(event.breakpoint_ids, alias)) return true;
            }
        }
        return false;
    }

    fn dropSettledBreakpointsWithoutDeferredReferencesLocked(self: *Bridge) void {
        var index: usize = 0;
        while (index < self.url_breakpoints.items.len) {
            const breakpoint = &self.url_breakpoints.items[index];
            if (breakpoint.active or breakpoint.pending != 0 or breakpoint.remove_pending != 0 or breakpoint.remove_client_id != null or breakpoint.disable_pending or breakpoint.disable_write_pending or breakpoint.cleanup_failed or self.deferredEventsReferenceBreakpointLocked(breakpoint)) {
                index += 1;
                continue;
            }
            self.freeUrlBreakpoint(self.url_breakpoints.orderedRemove(index));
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
            if (breakpoint.session == session and !breakpoint.event_only and breakpoint.canonical_id != null and std.mem.eql(u8, breakpoint.canonical_id.?, id)) return breakpoint.key;
        }
        return null;
    }

    fn clearDeferredBreakpointEventsLocked(self: *Bridge) void {
        for (self.deferred_breakpoint_events.items) |event| {
            self.freeDeferredBreakpointEvent(event);
        }
        self.deferred_breakpoint_events.clearRetainingCapacity();
        self.deferred_breakpoint_event_count = 0;
    }

    fn freeDeferredBreakpointEvent(self: *Bridge, event: DeferredBreakpointEvent) void {
        self.allocator.free(event.breakpoint_ids);
        self.allocator.free(event.breakpoint_mappings);
        var candidates = event.replay_candidates;
        candidates.deinit(self.allocator);
        self.allocator.free(event.script_id);
        self.allocator.free(event.script_url);
        self.allocator.free(event.json);
    }

    fn clearDeferredBreakpointEventsBeforeLocked(self: *Bridge, owner: transport.SessionId, cutoff_sequence: u64) void {
        var index: usize = 0;
        while (index < self.deferred_breakpoint_events.items.len) {
            const event = self.deferred_breakpoint_events.items[index];
            if (event.owner != owner or event.sequence > cutoff_sequence) {
                index += 1;
                continue;
            }
            _ = self.deferred_breakpoint_events.orderedRemove(index);
            self.deferred_breakpoint_event_count -= 1;
            self.freeDeferredBreakpointEvent(event);
        }
    }

    fn discardDeferredBreakpointEvents(self: *Bridge, id: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var i: usize = 0;
        while (i < self.deferred_breakpoint_events.items.len) {
            const event = self.deferred_breakpoint_events.items[i];
            if (event.is_pause or !deferredEventHasBreakpointId(event.breakpoint_ids, id)) {
                i += 1;
                continue;
            }
            _ = self.deferred_breakpoint_events.orderedRemove(i);
            self.deferred_breakpoint_event_count -= 1;
            self.freeDeferredBreakpointEvent(event);
        }
    }

    fn discardDeferredPauseEvents(self: *Bridge, owner: transport.SessionId) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var i: usize = 0;
        while (i < self.deferred_breakpoint_events.items.len) {
            const event = self.deferred_breakpoint_events.items[i];
            if (!event.is_pause or event.owner != owner) {
                i += 1;
                continue;
            }
            _ = self.deferred_breakpoint_events.orderedRemove(i);
            self.deferred_breakpoint_event_count -= 1;
            self.freeDeferredBreakpointEvent(event);
        }
    }

    fn pendingUrlBreakpointForScriptLocked(self: *Bridge, script_id: []const u8, script_url: []const u8) ?transport.SessionId {
        for (self.url_breakpoints.items) |breakpoint| {
            if (breakpoint.pending == 0) continue;
            if (breakpoint.ready) {
                if (breakpoint.scripts.get(script_id)) |state| if (state == .pending) return breakpoint.session;
                continue;
            }
            if (breakpoint.is_regex or std.mem.eql(u8, breakpoint.url, script_url)) return breakpoint.session;
        }
        return null;
    }

    fn canonicalBreakpointIdLocked(self: *Bridge, id: []const u8) ?[]const u8 {
        for ([_]bool{ false, true }) |event_only| {
            for (self.url_breakpoints.items) |breakpoint| {
                if (breakpoint.event_only != event_only) continue;
                for (breakpoint.aliases.items) |alias| {
                    if (std.mem.eql(u8, alias, id)) return breakpoint.canonical_id orelse alias;
                }
            }
        }
        return null;
    }

    fn appendDeferredBreakpointMapping(self: *Bridge, allocator: Allocator, encoded: *std.ArrayListUnmanaged(u8), value: std.json.Value, script_id: []const u8, script_url: []const u8, owner: transport.SessionId) !void {
        if (value != .string) return;
        var event_only_match = false;
        for (self.url_breakpoints.items) |breakpoint| {
            if (!breakpoint.event_only) continue;
            for (breakpoint.aliases.items) |alias| {
                if (std.mem.eql(u8, alias, value.string)) event_only_match = true;
            }
        }
        if (event_only_match and self.pendingUrlBreakpointForScriptLocked(script_id, script_url) != null) return;
        const canonical = self.canonicalBreakpointIdLocked(value.string) orelse {
            const generation = self.sessionGenerationLocked(owner) orelse return;
            if (!self.directBreakpointKnownLocked(owner, generation, value.string)) return;
            try encoded.appendSlice(allocator, value.string);
            try encoded.append(allocator, 0);
            try encoded.appendSlice(allocator, value.string);
            try encoded.append(allocator, 0);
            return;
        };
        try encoded.appendSlice(allocator, value.string);
        try encoded.append(allocator, 0);
        try encoded.appendSlice(allocator, canonical);
        try encoded.append(allocator, 0);
    }

    fn encodeDeferredBreakpointMappings(self: *Bridge, allocator: Allocator, params: std.json.ObjectMap, is_resolution: bool, script_id: []const u8, script_url: []const u8, owner: transport.SessionId) ![]u8 {
        var encoded: std.ArrayListUnmanaged(u8) = .empty;
        errdefer encoded.deinit(allocator);
        if (is_resolution) {
            if (params.get("breakpointId")) |id| try self.appendDeferredBreakpointMapping(allocator, &encoded, id, script_id, script_url, owner);
        } else {
            if (params.get("data")) |data| {
                if (data == .object) if (data.object.get("breakpointId")) |id| try self.appendDeferredBreakpointMapping(allocator, &encoded, id, script_id, script_url, owner);
            }
            if (params.get("hitBreakpoints")) |hits| {
                if (hits == .array) for (hits.array.items) |id| try self.appendDeferredBreakpointMapping(allocator, &encoded, id, script_id, script_url, owner);
            }
        }
        return encoded.toOwnedSlice(allocator);
    }

    fn collectDeferredReplayCandidatesLocked(self: *Bridge, owner: transport.SessionId, script_id: []const u8, script_url: []const u8, allocator: Allocator) !std.ArrayListUnmanaged(ReplayCandidate) {
        var candidates: std.ArrayListUnmanaged(ReplayCandidate) = .empty;
        errdefer candidates.deinit(allocator);
        const generation = self.sessionGenerationLocked(owner) orelse return candidates;
        var pending_iterator = self.pending.iterator();
        while (pending_iterator.next()) |entry| {
            const pending = entry.value_ptr;
            if (pending.session != owner or pending.session_generation != generation) continue;
            var candidate: ?ReplayCandidate = null;
            if (pending.kind == .breakpoint_replay and pending.breakpoint_script_id != null and std.mem.eql(u8, pending.breakpoint_script_id.?, script_id)) {
                candidate = .{ .relay_id = entry.key_ptr.*, .breakpoint_key = pending.breakpoint_key, .phase = .replay };
            } else if (pending.kind == .direct_set_breakpoint and pending.breakpoint_script_id != null and std.mem.eql(u8, pending.breakpoint_script_id.?, script_id)) {
                candidate = .{ .relay_id = entry.key_ptr.*, .breakpoint_key = null, .phase = .direct };
            } else if (pending.kind == .set_breakpoint_by_url) {
                if (pending.breakpoint_key) |key| {
                    if (self.findBreakpointLocked(key)) |breakpoint| {
                        const matches_script = breakpoint.pending_scripts.contains(script_id) or (!breakpoint.ready and (breakpoint.is_regex or script_url.len == 0 or std.mem.eql(u8, breakpoint.url, script_url)));
                        if (matches_script) {
                            candidate = .{ .relay_id = entry.key_ptr.*, .breakpoint_key = key, .phase = .initial };
                        }
                    }
                }
            }
            if (candidate) |value| try candidates.append(allocator, value);
        }
        return candidates;
    }

    fn bindDeferredBreakpointAliasLocked(self: *Bridge, session: transport.SessionId, script_id: []const u8, relay_id: u64, alias: []const u8, canonical: []const u8) bool {
        for (self.deferred_breakpoint_events.items) |*event| {
            if (event.owner != session or !std.mem.eql(u8, event.script_id, script_id)) continue;
            var owns_candidate = false;
            for (event.replay_candidates.items) |candidate| if (candidate.relay_id == relay_id) {
                owns_candidate = true;
                break;
            };
            if (!owns_candidate) continue;
            if (!deferredEventHasBreakpointId(event.breakpoint_ids, alias) or deferredMappingForBreakpointId(event.breakpoint_mappings, alias) != null) continue;
            const added_bytes = alias.len + canonical.len + 2;
            const current_bytes = self.breakpointStateBytesLocked();
            if (current_bytes > max_breakpoint_state_bytes or added_bytes > max_breakpoint_state_bytes - current_bytes) return false;
            const owned = blk: {
                var mappings: std.ArrayListUnmanaged(u8) = .empty;
                defer mappings.deinit(self.allocator);
                mappings.appendSlice(self.allocator, event.breakpoint_mappings) catch return false;
                mappings.appendSlice(self.allocator, alias) catch return false;
                mappings.append(self.allocator, 0) catch return false;
                mappings.appendSlice(self.allocator, canonical) catch return false;
                mappings.append(self.allocator, 0) catch return false;
                break :blk mappings.toOwnedSlice(self.allocator) catch return false;
            };
            self.allocator.free(event.breakpoint_mappings);
            event.breakpoint_mappings = owned;
        }
        return true;
    }

    fn recheckDeferredBreakpointEvents(self: *Bridge) void {
        self.frontend_mutex.lock();
        self.mutex.lock();
        var events: [64]DeferredBreakpointEvent = undefined;
        var event_count: usize = 0;
        var blocked_by_predecessor = false;
        var overflow_session: ?transport.SessionId = null;
        var unsafe_pause_session: ?transport.SessionId = null;
        var i: usize = 0;
        while (i < self.deferred_breakpoint_events.items.len) {
            const entry = self.deferred_breakpoint_events.items[i];
            if (blocked_by_predecessor or entry.replay_candidates.items.len != 0 or self.pendingUrlBreakpointForScriptLocked(entry.script_id, entry.script_url) != null) {
                blocked_by_predecessor = true;
                i += 1;
                continue;
            }
            if (self.deferredEventHasUnmappedBreakpointIdLocked(entry)) {
                if (entry.unconfirmed_candidate and entry.is_pause) {
                    unsafe_pause_session = entry.owner;
                    break;
                }
                if (entry.unconfirmed_candidate) {
                    _ = self.deferred_breakpoint_events.orderedRemove(i);
                    self.deferred_breakpoint_event_count -= 1;
                    self.freeDeferredBreakpointEvent(entry);
                    continue;
                }
            }
            if (event_count == events.len) {
                overflow_session = entry.owner;
                break;
            }
            _ = self.deferred_breakpoint_events.orderedRemove(i);
            self.deferred_breakpoint_event_count -= 1;
            events[event_count] = entry;
            event_count += 1;
        }
        self.mutex.unlock();
        if (overflow_session) |session| {
            for (events[0..event_count]) |event| {
                self.freeDeferredBreakpointEvent(event);
            }
            self.frontend_mutex.unlock();
            return self.failBreakpointSession(session, "breakpoint event flush capacity exceeded; target recovery requested");
        }
        var delivery_failure: ?transport.SessionId = null;
        for (events[0..event_count]) |event| {
            if (delivery_failure == null and !self.deliverDeferredEventLocked(event.owner, event.json, event.breakpoint_mappings)) delivery_failure = event.owner;
            self.freeDeferredBreakpointEvent(event);
        }
        self.mutex.lock();
        self.dropSettledBreakpointsWithoutDeferredReferencesLocked();
        self.mutex.unlock();
        if (delivery_failure) |session| self.failBreakpointSessionLocked(session, "deferred breakpoint event could not be delivered; target recovery requested");
        if (unsafe_pause_session) |session| self.failBreakpointSessionLocked(session, "breakpoint pause contains an unconfirmed relay id; target recovery requested");
        self.frontend_mutex.unlock();
    }

    /// Holds breakpoint notifications whose relay id has not been returned yet, so the frontend never sees an unmapped replay id.
    fn deferUnmappedBreakpointEvent(self: *Bridge, object: std.json.ObjectMap, raw_data: []const u8, owner: ?transport.SessionId) bool {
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
        var prior_deferred_session: ?transport.SessionId = null;
        for (self.deferred_breakpoint_events.items) |event| {
            if (owner == null or event.owner != owner.?) continue;
            prior_deferred_session = event.owner;
            break;
        }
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
        if (candidate_id == null and prior_deferred_session == null) {
            self.mutex.unlock();
            return false;
        }
        const target_url = self.scriptUrlLocked(target_script) orelse "";
        const pending_session = self.pendingUrlBreakpointForScriptLocked(target_script, target_url) orelse prior_deferred_session;
        if (pending_session == null or owner == null or pending_session.? != owner.?) {
            self.mutex.unlock();
            return false;
        }
        var replay_candidates = self.collectDeferredReplayCandidatesLocked(pending_session.?, target_script, target_url, self.allocator) catch {
            self.mutex.unlock();
            self.failBreakpointSession(pending_session.?, "could not retain breakpoint replay candidates; target recovery requested");
            return true;
        };
        defer replay_candidates.deinit(self.allocator);
        // A pause containing a known URL-breakpoint alias proves that replay took effect even when another hit id still needs translation.
        for (self.url_breakpoints.items) |*breakpoint| {
            const state = breakpoint.scripts.getPtr(target_script) orelse continue;
            if (state.* != .pending) continue;
            var known_hit = false;
            for (breakpoint.aliases.items) |alias| {
                if (is_resolution) {
                    if (params.get("breakpointId")) |value| {
                        if (value == .string and std.mem.eql(u8, value.string, alias)) known_hit = true;
                    }
                } else {
                    if (params.get("data")) |data| {
                        if (data == .object) if (data.object.get("breakpointId")) |value| {
                            if (value == .string and std.mem.eql(u8, value.string, alias)) known_hit = true;
                        };
                    }
                    if (params.get("hitBreakpoints")) |hits| {
                        if (hits == .array) for (hits.array.items) |value| {
                            if (value == .string and std.mem.eql(u8, value.string, alias)) known_hit = true;
                        };
                    }
                }
                if (known_hit) break;
            }
            if (known_hit) state.* = .resolved;
        }
        const event_ids = encodeDeferredBreakpointIds(self.allocator, params, is_resolution) catch {
            self.mutex.unlock();
            self.failBreakpointSession(pending_session.?, "could not retain breakpoint event ids; target recovery requested");
            return true;
        };
        const breakpoint_mappings = self.encodeDeferredBreakpointMappings(self.allocator, params, is_resolution, target_script, target_url, pending_session.?) catch {
            self.mutex.unlock();
            self.allocator.free(event_ids);
            self.failBreakpointSession(pending_session.?, "could not snapshot breakpoint event ids; target recovery requested");
            return true;
        };
        const current_bytes = self.breakpointStateBytesLocked();
        const added_bytes = @sizeOf(DeferredBreakpointEvent) + event_ids.len + breakpoint_mappings.len + replay_candidates.capacity * @sizeOf(ReplayCandidate) + target_script.len + target_url.len + raw_data.len;
        if (current_bytes > max_breakpoint_state_bytes or added_bytes > max_breakpoint_state_bytes - current_bytes) {
            self.mutex.unlock();
            self.allocator.free(event_ids);
            self.allocator.free(breakpoint_mappings);
            self.failBreakpointSession(pending_session.?, "breakpoint event state byte budget exceeded");
            return true;
        }
        const copy = self.allocator.dupe(u8, raw_data) catch {
            self.mutex.unlock();
            self.allocator.free(event_ids);
            self.allocator.free(breakpoint_mappings);
            self.failBreakpointSession(pending_session.?, "could not retain breakpoint event; target recovery requested");
            return true;
        };
        if (self.deferred_breakpoint_event_count >= 64) {
            self.mutex.unlock();
            self.allocator.free(event_ids);
            self.allocator.free(breakpoint_mappings);
            self.allocator.free(copy);
            self.failBreakpointSession(pending_session.?, "unmapped breakpoint event buffer is full");
            return true;
        }
        const owned_script_id = self.allocator.dupe(u8, target_script) catch {
            self.mutex.unlock();
            self.allocator.free(event_ids);
            self.allocator.free(breakpoint_mappings);
            self.allocator.free(copy);
            self.failBreakpointSession(pending_session.?, "could not retain breakpoint script identity");
            return true;
        };
        const owned_script_url = self.allocator.dupe(u8, target_url) catch {
            self.mutex.unlock();
            self.allocator.free(owned_script_id);
            self.allocator.free(event_ids);
            self.allocator.free(breakpoint_mappings);
            self.allocator.free(copy);
            self.failBreakpointSession(pending_session.?, "could not retain breakpoint script URL");
            return true;
        };
        self.deferred_breakpoint_event_sequence +%= 1;
        if (self.deferred_breakpoint_event_sequence == 0) self.deferred_breakpoint_event_sequence = 1;
        const owned_candidates = replay_candidates;
        replay_candidates = .empty;
        self.deferred_breakpoint_events.append(self.allocator, .{
            .owner = pending_session.?,
            .sequence = self.deferred_breakpoint_event_sequence,
            .is_pause = is_breakpoint_pause,
            .breakpoint_ids = event_ids,
            .breakpoint_mappings = breakpoint_mappings,
            .replay_candidates = owned_candidates,
            .script_id = owned_script_id,
            .script_url = owned_script_url,
            .json = copy,
        }) catch {
            self.mutex.unlock();
            var failed_candidates = owned_candidates;
            failed_candidates.deinit(self.allocator);
            self.allocator.free(owned_script_url);
            self.allocator.free(owned_script_id);
            self.allocator.free(event_ids);
            self.allocator.free(breakpoint_mappings);
            self.allocator.free(copy);
            self.failBreakpointSession(pending_session.?, "could not retain unmapped breakpoint event");
            return true;
        };
        self.deferred_breakpoint_event_count += 1;
        if (self.breakpointStateBytesLocked() > max_breakpoint_state_bytes) {
            _ = self.deferred_breakpoint_events.pop();
            self.deferred_breakpoint_event_count -= 1;
            self.mutex.unlock();
            var failed_candidates = owned_candidates;
            failed_candidates.deinit(self.allocator);
            self.allocator.free(owned_script_url);
            self.allocator.free(owned_script_id);
            self.allocator.free(event_ids);
            self.allocator.free(breakpoint_mappings);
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

    fn injectBreakpointRemove(self: *Bridge, session: transport.SessionId, key: u64, breakpoint_id: []const u8, allocator: Allocator, transaction_id: ?u64) void {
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
        self.injectBreakpointRemoveLocked(session, key, breakpoint_id, allocator, true, transaction_id);
    }

    fn injectBreakpointRemoveLocked(self: *Bridge, session: transport.SessionId, key: u64, breakpoint_id: []const u8, allocator: Allocator, reserved: bool, transaction_id: ?u64) void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var params = std.json.ObjectMap{};
        params.put(arena.allocator(), "breakpointId", .{ .string = breakpoint_id }) catch {
            if (reserved) self.failBreakpointRemoveReservation(key) else self.recordBreakpointRemoveFailure(key);
            return;
        };
        var writer: std.Io.Writer.Allocating = .init(arena.allocator());
        std.json.Stringify.value(std.json.Value{ .object = params }, .{}, &writer.writer) catch {
            if (reserved) self.failBreakpointRemoveReservation(key) else self.recordBreakpointRemoveFailure(key);
            return;
        };
        self.injectForSession(session, "Debugger.removeBreakpoint", writer.written(), .breakpoint_remove, key, reserved, transaction_id, arena.allocator());
    }

    fn queueBreakpointReplay(self: *Bridge, key: u64, script_id: []const u8, script_url: []const u8, allocator: Allocator) void {
        self.frontend_mutex.lock();

        self.mutex.lock();
        const breakpoint = self.findBreakpointLocked(key) orelse {
            const settled = self.removeInitialReplayCandidateLocked(key, script_id);
            self.mutex.unlock();
            self.frontend_mutex.unlock();
            if (settled) self.recheckDeferredBreakpointEvents();
            return;
        };
        if (!breakpoint.active or !breakpoint.ready or !breakpoint.replay_needed or (!breakpoint.is_regex and !std.mem.eql(u8, breakpoint.url, script_url))) {
            const settled = self.removeInitialReplayCandidateLocked(key, script_id);
            self.mutex.unlock();
            self.frontend_mutex.unlock();
            if (settled) self.recheckDeferredBreakpointEvents();
            return;
        }
        const session = breakpoint.session;
        const script_copy = self.allocator.dupe(u8, script_id) catch {
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "could not retain breakpoint script state; target recovery requested");
            self.frontend_mutex.unlock();
            return;
        };
        const seen = breakpoint.scripts.getOrPut(self.allocator, script_copy) catch {
            self.allocator.free(script_copy);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "could not retain breakpoint script state; target recovery requested");
            self.frontend_mutex.unlock();
            return;
        };
        if (!seen.found_existing and breakpoint.scripts.count() > max_scripts) {
            if (breakpoint.scripts.fetchRemove(script_id)) |removed| self.allocator.free(removed.key);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "breakpoint script tracking limit exceeded");
            self.frontend_mutex.unlock();
            return;
        }
        if (!seen.found_existing and self.breakpointStateBytesLocked() > max_breakpoint_state_bytes) {
            if (breakpoint.scripts.fetchRemove(script_id)) |removed| self.allocator.free(removed.key);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "breakpoint state byte budget exceeded");
            self.frontend_mutex.unlock();
            return;
        }
        if (seen.found_existing) {
            self.allocator.free(script_copy);
            self.mutex.unlock();
            self.frontend_mutex.unlock();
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
            self.frontend_mutex.unlock();
            return;
        }
        const params_json = self.allocator.dupe(u8, breakpoint.params_json) catch {
            self.removePendingLocked(relay_id);
            breakpoint.pending -= 1;
            self.dropBreakpointIfSettledLocked(key);
            self.mutex.unlock();
            self.failBreakpointSessionLocked(session, "could not retain breakpoint replay parameters; target recovery requested");
            self.frontend_mutex.unlock();
            return;
        };
        self.mutex.unlock();

        const json = std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{s}}}", .{ relay_id, params_json }) catch {
            self.allocator.free(params_json);
            self.finishBreakpointReplayFailure(key, relay_id);
            self.failBreakpointSessionLocked(session, "could not create breakpoint replay; target recovery requested");
            self.frontend_mutex.unlock();
            return;
        };
        defer allocator.free(json);
        defer self.allocator.free(params_json);
        if (!self.relay.sendData(&self.target, json)) self.failBreakpointSessionLocked(session, "relay did not accept a breakpoint replay; target recovery requested");
        self.frontend_mutex.unlock();
    }

    fn removeInitialReplayCandidateLocked(self: *Bridge, key: u64, script_id: []const u8) bool {
        var removed = false;
        for (self.deferred_breakpoint_events.items) |*event| {
            if (!std.mem.eql(u8, event.script_id, script_id)) continue;
            var index: usize = 0;
            while (index < event.replay_candidates.items.len) {
                const candidate = event.replay_candidates.items[index];
                if (candidate.breakpoint_key == key and candidate.phase == .initial) {
                    _ = event.replay_candidates.orderedRemove(index);
                    removed = true;
                } else index += 1;
            }
        }
        return removed;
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

    fn breakpointIdForAlias(self: *Bridge, allocator: Allocator, id: []const u8) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for ([_]bool{ false, true }) |event_only| {
            for (self.url_breakpoints.items) |breakpoint| {
                if (breakpoint.event_only != event_only) continue;
                for (breakpoint.aliases.items) |alias| {
                    if (std.mem.eql(u8, alias, id)) return try allocator.dupe(u8, breakpoint.canonical_id orelse alias);
                }
            }
        }
        return null;
    }

    fn handleInitialBreakpointReply(self: *Bridge, key: u64, relay_id: u64, object: std.json.ObjectMap, allocator: Allocator) void {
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
        var remove_transaction_id: ?u64 = null;
        defer if (remove_id) |owned| self.allocator.free(owned);
        var state_failure_session: ?transport.SessionId = null;
        self.mutex.lock();
        const breakpoint = self.findBreakpointLocked(key) orelse {
            self.mutex.unlock();
            return;
        };
        if (breakpoint.pending > 0) breakpoint.pending -= 1;
        const result = object.get("result");
        const id = if (result != null and result.? == .object) result.?.object.get("breakpointId") else null;
        if (id != null and id.? == .string) {
            const value = id.?;
            const logically_active = breakpoint.active;
            if (!self.addBreakpointAliasLocked(breakpoint, value.string) and !self.breakpointHasAliasLocked(breakpoint, value.string)) state_failure_session = breakpoint.session;
            breakpoint.ready = true;
            breakpoint.replay_needed = if (result.?.object.get("locations")) |locations| locations == .array and locations.array.items.len == 0 else false;
            if (!logically_active) {
                remove_id = self.allocator.dupe(u8, value.string) catch null;
                if (remove_id != null) {
                    breakpoint.remove_pending += 1;
                    if (breakpoint.remove_client_id != null) remove_transaction_id = breakpoint.remove_transaction_id;
                } else {
                    state_failure_session = breakpoint.session;
                }
            }
            if (logically_active and breakpoint.replay_needed) {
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
        } else {
            if (breakpoint.disable_pending) breakpoint.disable_state_changed = true;
            breakpoint.active = false;
        }
        const initial_failed = object.get("error") != null or id == null or id.? != .string;
        for (self.deferred_breakpoint_events.items) |*event| {
            var has_replay = false;
            for (replay_all.items) |script| {
                if (std.mem.eql(u8, script.id, event.script_id)) has_replay = true;
            }
            if (has_replay) continue;
            if (id) |value| if (value == .string and deferredEventHasBreakpointId(event.breakpoint_ids, value.string)) {
                if (!self.bindDeferredBreakpointAliasLocked(breakpoint.session, event.script_id, relay_id, value.string, breakpoint.canonical_id orelse value.string)) state_failure_session = breakpoint.session;
            };
            self.removeDeferredCandidateLocked(event, relay_id, initial_failed);
        }
        const session = breakpoint.session;
        self.dropBreakpointIfSettledLocked(key);
        self.mutex.unlock();
        if (state_failure_session) |failed_session| {
            self.failBreakpointSession(failed_session, "breakpoint state byte budget exceeded");
            return;
        }
        if (remove_id) |owned| {
            if (builtin.is_test) if (test_before_reserved_remove_hook) |hook| hook(test_before_reserved_remove_hook_context.?);
            self.injectBreakpointRemove(session, key, owned, allocator, remove_transaction_id);
            self.discardDeferredBreakpointEvents(owned);
        }
        if (builtin.is_test) if (test_initial_replay_transition_hook) |hook| hook(test_initial_replay_transition_hook_context.?);
        for (replay_all.items) |script| self.queueBreakpointReplay(key, script.id, script.url, allocator);
        self.recheckDeferredBreakpointEvents();
    }

    fn handleBreakpointReplayReply(self: *Bridge, key: u64, relay_id: u64, script_id: ?[]const u8, object: std.json.ObjectMap, allocator: Allocator) void {
        var remove_id: ?[]u8 = null;
        var remove_transaction_id: ?u64 = null;
        defer if (remove_id) |owned| self.allocator.free(owned);
        var state_failure_session: ?transport.SessionId = null;
        var replay_failure_session: ?transport.SessionId = null;
        var replay_succeeded = false;
        var remove_completion: ?RemoveCompletion = null;
        self.mutex.lock();
        const breakpoint = self.findBreakpointLocked(key) orelse {
            self.mutex.unlock();
            return;
        };
        if (breakpoint.pending > 0) breakpoint.pending -= 1;
        const logically_active = breakpoint.active;
        const already_resolved = if (script_id) |id| breakpoint.scripts.get(id) == .resolved else false;
        if (logically_active and !already_resolved and object.get("error") != null) {
            replay_failure_session = breakpoint.session;
        }
        const redundant_duplicate_error = !breakpoint.active and already_resolved and isDuplicateBreakpointError(object);
        if (object.get("error") == null) {
            if (object.get("result")) |result| {
                if (result == .object) {
                    if (result.object.get("breakpointId")) |id| {
                        if (id == .string) {
                            replay_succeeded = true;
                            if (script_id) |resolved_script| {
                                if (breakpoint.scripts.getPtr(resolved_script)) |state| state.* = .resolved;
                            }
                            const known_alias = self.breakpointHasAliasLocked(breakpoint, id.string);
                            if (!known_alias and !self.addBreakpointAliasLocked(breakpoint, id.string)) state_failure_session = breakpoint.session;
                            if (script_id) |resolved_script| {
                                if (!self.bindDeferredBreakpointAliasLocked(breakpoint.session, resolved_script, relay_id, id.string, breakpoint.canonical_id orelse id.string)) state_failure_session = breakpoint.session;
                            }
                            if (!logically_active) {
                                if (!known_alias) {
                                    remove_id = self.allocator.dupe(u8, id.string) catch null;
                                    if (remove_id == null) state_failure_session = breakpoint.session;
                                    if (remove_id != null) {
                                        breakpoint.remove_pending += 1;
                                        if (breakpoint.remove_client_id != null) remove_transaction_id = breakpoint.remove_transaction_id;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if (logically_active and !already_resolved and !replay_succeeded and replay_failure_session == null) {
            replay_failure_session = breakpoint.session;
        }
        if (!logically_active and !breakpoint.disable_confirmed and !replay_succeeded and !redundant_duplicate_error) {
            breakpoint.remove_failed = true;
            breakpoint.cleanup_failed = true;
        }
        const session = breakpoint.session;
        const candidate_failed = !replay_succeeded and !redundant_duplicate_error and !already_resolved;
        for (self.deferred_breakpoint_events.items) |*event| {
            if (event.owner == session and script_id != null and std.mem.eql(u8, event.script_id, script_id.?)) self.removeDeferredCandidateLocked(event, relay_id, candidate_failed);
        }
        remove_completion = self.takeRemoveCompletionLocked(key);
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
        if (remove_completion) |completion| self.sendRemoveCompletion(completion);
        if (remove_id) |owned| {
            if (builtin.is_test) if (test_before_reserved_remove_hook) |hook| hook(test_before_reserved_remove_hook_context.?);
            self.injectBreakpointRemove(session, key, owned, allocator, remove_transaction_id);
            self.discardDeferredBreakpointEvents(owned);
        }
        self.recheckDeferredBreakpointEvents();
    }

    fn isDuplicateBreakpointError(object: std.json.ObjectMap) bool {
        const error_value = object.get("error") orelse return false;
        if (error_value != .object) return false;
        const message = error_value.object.get("message") orelse return false;
        if (message != .string) return false;
        return std.ascii.eqlIgnoreCase(message.string, "Breakpoint for given location already exists.") or
            std.ascii.eqlIgnoreCase(message.string, "Breakpoint for given location already exists");
    }

    const RemoveLookupOutcome = union(enum) {
        conflict,
        direct,
        url: u64,
    };

    fn removeUrlBreakpoint(self: *Bridge, session: transport.SessionId, breakpoint_id: []const u8, client_id: i64, relay_id: u64, allocator: Allocator) RemoveLookupOutcome {
        var remove_ids: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (remove_ids.items) |id| self.allocator.free(id);
            remove_ids.deinit(self.allocator);
        }
        self.mutex.lock();
        const remove_started_ms = monotonicNowMs();
        var matched_key: ?u64 = null;
        var transaction_id: ?u64 = null;
        var state_failed = false;
        for (self.url_breakpoints.items) |*breakpoint| {
            if (breakpoint.session != session or breakpoint.event_only or breakpoint.canonical_id == null or !std.mem.eql(u8, breakpoint.canonical_id.?, breakpoint_id)) continue;
            if (breakpoint.remove_client_id != null or breakpoint.cleanup_failed or breakpoint.disable_confirmed) {
                self.mutex.unlock();
                return .conflict;
            }
            const pending = self.pending.getPtr(relay_id) orelse {
                self.mutex.unlock();
                return .conflict;
            };
            if (pending.direct_remove_id) |old_direct_id| {
                self.allocator.free(old_direct_id);
                pending.direct_remove_id = null;
            }
            pending.direct_remove_revision = null;
            pending.breakpoint_key = breakpoint.key;
            pending.breakpoint_remove_aggregate = true;
            breakpoint.active = false;
            if (breakpoint.disable_pending) breakpoint.disable_state_changed = true;
            var token = self.next_remove_transaction_id;
            self.next_remove_transaction_id +%= 1;
            if (self.next_remove_transaction_id == 0) self.next_remove_transaction_id = 1;
            if (token == 0) {
                token = self.next_remove_transaction_id;
                self.next_remove_transaction_id +%= 1;
                if (self.next_remove_transaction_id == 0) self.next_remove_transaction_id = 1;
            }
            breakpoint.remove_client_id = client_id;
            breakpoint.remove_transaction_id = token;
            breakpoint.remove_started_ms = remove_started_ms;
            breakpoint.remove_failed = false;
            breakpoint.remove_pending += 1;
            matched_key = breakpoint.key;
            transaction_id = token;
            for (breakpoint.aliases.items) |alias| {
                if (std.mem.eql(u8, alias, breakpoint_id)) continue;
                const copy = self.allocator.dupe(u8, alias) catch {
                    state_failed = true;
                    continue;
                };
                remove_ids.append(self.allocator, copy) catch {
                    self.allocator.free(copy);
                    state_failed = true;
                };
            }
            if (state_failed) {
                breakpoint.cleanup_failed = true;
                breakpoint.remove_failed = true;
            }
            break;
        }
        var pending_missing = false;
        if (matched_key) |key| self.dropBreakpointIfSettledLocked(key) else if (self.pending.getPtr(relay_id)) |pending| {
            pending.breakpoint_key = null;
            pending.breakpoint_remove_aggregate = false;
        } else {
            pending_missing = true;
        }
        self.mutex.unlock();
        if (pending_missing) return .conflict;
        if (matched_key) |key| {
            self.relay.wakeNext();
            for (remove_ids.items) |id| self.injectBreakpointRemoveLocked(session, key, id, allocator, false, transaction_id.?);
            return .{ .url = key };
        }
        return .direct;
    }

    fn disableUrlBreakpoints(self: *Bridge, session: transport.SessionId, relay_id: u64) DisableRequest {
        self.mutex.lock();
        const generation = self.next_disable_generation;
        self.next_disable_generation +%= 1;
        if (self.next_disable_generation == 0) self.next_disable_generation = 1;
        const cutoff_key = self.next_breakpoint;
        if (self.pending.getPtr(relay_id)) |pending| {
            pending.disable_generation = generation;
            pending.disable_cutoff_key = cutoff_key;
            pending.disable_event_cutoff = self.deferred_breakpoint_event_sequence;
            pending.disable_cutoff_relay_id = relay_id;
        }
        for (self.url_breakpoints.items) |*breakpoint| if (breakpoint.session == session) {
            breakpoint.remove_cancel_generation = if (breakpoint.remove_client_id != null) generation else 0;
            breakpoint.disable_request_generation = generation;
            breakpoint.active_before_disable = breakpoint.active;
            breakpoint.disable_state_changed = false;
            breakpoint.disable_pending = true;
            breakpoint.disable_write_pending = true;
        };
        self.mutex.unlock();
        return .{ .generation = generation, .cutoff_key = cutoff_key, .cutoff_relay_id = relay_id };
    }

    fn commitDebuggerDisable(self: *Bridge, session: transport.SessionId, request: DisableRequest) void {
        self.mutex.lock();
        for (self.url_breakpoints.items) |*breakpoint| {
            if (breakpoint.session != session or breakpoint.key >= request.cutoff_key or breakpoint.disable_request_generation != request.generation or !breakpoint.disable_write_pending) continue;
            breakpoint.active = false;
            breakpoint.disable_write_pending = false;
            breakpoint.disable_request_generation = 0;
            breakpoint.disable_state_changed = false;
        }
        self.mutex.unlock();
    }

    fn cancelPendingRemovesForDisable(self: *Bridge, session: transport.SessionId, request: DisableRequest) void {
        while (true) {
            self.mutex.lock();
            var completion: ?RemoveCompletion = null;
            for (self.url_breakpoints.items) |*breakpoint| {
                if (breakpoint.session != session or breakpoint.key >= request.cutoff_key or breakpoint.remove_cancel_generation != request.generation) continue;
                breakpoint.remove_cancel_generation = 0;
                if (breakpoint.remove_client_id) |client_id| {
                    breakpoint.remove_client_id = null;
                    breakpoint.remove_transaction_id = 0;
                    breakpoint.remove_started_ms = null;
                    breakpoint.remove_failed = false;
                    const key = breakpoint.key;
                    var pending_id: ?u64 = null;
                    var iterator = self.pending.iterator();
                    while (iterator.next()) |entry| {
                        const pending = entry.value_ptr;
                        if (pending.session == session and pending.kind == .remove_breakpoint and pending.client_id == client_id) {
                            pending_id = entry.key_ptr.*;
                            break;
                        }
                    }
                    if (pending_id) |id| {
                        self.removePendingLocked(id);
                        if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
                    }
                    completion = .{ .session = session, .client_id = client_id, .success = false };
                    self.dropBreakpointIfSettledLocked(key);
                    break;
                }
            }
            self.mutex.unlock();
            const value = completion orelse break;
            self.sendRemoveCompletion(value);
        }
    }

    fn clearBreakpointRemovePendingLocked(self: *Bridge, session: transport.SessionId, key: u64) void {
        while (true) {
            var pending_id: ?u64 = null;
            var iterator = self.pending.iterator();
            while (iterator.next()) |entry| {
                const pending = entry.value_ptr;
                if (pending.session != session or pending.breakpoint_key != key) continue;
                if (pending.kind != .remove_breakpoint and pending.kind != .breakpoint_remove) continue;
                pending_id = entry.key_ptr.*;
                break;
            }
            const id = pending_id orelse return;
            self.removePendingLocked(id);
        }
    }

    fn clearBreakpointPendingLocked(self: *Bridge, session: transport.SessionId, key: u64) void {
        while (true) {
            var pending_id: ?u64 = null;
            var iterator = self.pending.iterator();
            while (iterator.next()) |entry| {
                const pending = entry.value_ptr;
                if (pending.session != session or pending.breakpoint_key != key) continue;
                pending_id = entry.key_ptr.*;
                break;
            }
            const id = pending_id orelse return;
            self.removePendingLocked(id);
        }
    }

    fn deferredEventHasUnmappedBreakpointIdLocked(self: *Bridge, event: DeferredBreakpointEvent) bool {
        _ = self;
        if (event.breakpoint_ids.len == 0) return true;
        var cursor: usize = 0;
        while (cursor < event.breakpoint_ids.len) {
            const end = std.mem.indexOfScalarPos(u8, event.breakpoint_ids, cursor, 0) orelse event.breakpoint_ids.len;
            const id = event.breakpoint_ids[cursor..end];
            if (deferredMappingForBreakpointId(event.breakpoint_mappings, id) == null) return true;
            if (end == event.breakpoint_ids.len) break;
            cursor = end + 1;
        }
        return false;
    }

    fn dropUnconfirmedTimedOutReplayEventsLocked(self: *Bridge, breakpoint: *UrlBreakpoint) void {
        self.removeBreakpointCandidatesLocked(breakpoint.key);
    }

    fn restoreDebuggerDisableAfterWriteFailure(self: *Bridge, session: transport.SessionId, request: DisableRequest) void {
        const restored = self.restoreDebuggerDisableState(session, request);
        if (restored) self.recheckDeferredBreakpointEvents();
    }

    fn restoreDebuggerDisableState(self: *Bridge, session: transport.SessionId, request: DisableRequest) bool {
        var restored = false;
        self.mutex.lock();
        var index: usize = 0;
        while (index < self.url_breakpoints.items.len) {
            const breakpoint = &self.url_breakpoints.items[index];
            if (breakpoint.session != session or breakpoint.key >= request.cutoff_key or breakpoint.disable_request_generation != request.generation or !breakpoint.disable_write_pending) {
                index += 1;
                continue;
            }
            if (!breakpoint.disable_state_changed) breakpoint.active = breakpoint.active_before_disable;
            breakpoint.disable_pending = false;
            breakpoint.disable_write_pending = false;
            breakpoint.disable_request_generation = 0;
            breakpoint.disable_state_changed = false;
            if (breakpoint.remove_cancel_generation == request.generation) breakpoint.remove_cancel_generation = 0;
            restored = true;
            const key = breakpoint.key;
            if (!breakpoint.active) {
                self.dropBreakpointIfSettledLocked(key);
                if (index >= self.url_breakpoints.items.len or self.url_breakpoints.items[index].key != key) continue;
            }
            index += 1;
        }
        self.mutex.unlock();
        if (restored) self.settleRemovesAfterDisableWriteFailure(session, request.cutoff_key);
        return restored;
    }

    fn settleRemovesAfterDisableWriteFailure(self: *Bridge, session: transport.SessionId, cutoff_key: u64) void {
        while (true) {
            self.mutex.lock();
            var completion: ?RemoveCompletion = null;
            for (self.url_breakpoints.items) |*breakpoint| {
                if (breakpoint.session != session or breakpoint.key >= cutoff_key or breakpoint.disable_write_pending or breakpoint.remove_cancel_generation != 0) continue;
                const client_id = breakpoint.remove_client_id orelse continue;
                if (breakpoint.disable_confirmed) {
                    const key = breakpoint.key;
                    breakpoint.remove_client_id = null;
                    breakpoint.remove_transaction_id = 0;
                    breakpoint.remove_started_ms = null;
                    breakpoint.remove_pending = 0;
                    breakpoint.remove_failed = false;
                    breakpoint.cleanup_failed = false;
                    self.clearBreakpointRemovePendingLocked(session, key);
                    self.dropBreakpointIfSettledLocked(key);
                    completion = .{ .session = session, .client_id = client_id, .success = true };
                } else if (breakpoint.pending == 0 and breakpoint.remove_pending == 0) {
                    completion = self.takeRemoveCompletionLocked(breakpoint.key);
                }
                if (completion == null) continue;
                break;
            }
            self.mutex.unlock();
            const value = completion orelse break;
            self.sendRemoveCompletion(value);
        }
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

    fn canonicalizeBreakpointId(self: *Bridge, allocator: Allocator, value: *std.json.Value) !void {
        if (value.* != .string) return;
        const canonical = (try self.breakpointIdForAlias(allocator, value.string)) orelse return;
        value.* = .{ .string = canonical };
    }

    fn canonicalizeDeferredBreakpointId(self: *Bridge, allocator: Allocator, value: *std.json.Value, mappings: []const u8) !void {
        if (value.* != .string) return;
        if (deferredMappingForBreakpointId(mappings, value.string)) |canonical| {
            value.* = .{ .string = canonical };
            return;
        }
        try self.canonicalizeBreakpointId(allocator, value);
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
        const translated = translateParams(arena.allocator(), name, params) catch {
            return self.replyError(session_id, id, -32603, "Translation failed");
        };
        var envelope = std.json.ObjectMap{};
        const client_id: i64 = switch (id) {
            .integer => |value| value,
            else => return self.replyError(session_id, id, -32600, "Invalid request id"),
        };
        var breakpoint_key: ?u64 = null;
        var direct_script_id: ?[]const u8 = null;
        var direct_remove_id: ?[]const u8 = null;
        if (std.mem.eql(u8, name, "Debugger.setBreakpointByUrl")) {
            breakpoint_key = self.rememberUrlBreakpoint(session_id, translated, arena.allocator());
            if (breakpoint_key == null) return self.replyError(session_id, id, -32000, "Breakpoint state budget exceeded or unavailable");
        } else if (std.mem.eql(u8, name, "Debugger.setBreakpoint")) {
            if (params == .object) if (params.object.get("location")) |location| {
                if (location == .object) if (location.object.get("scriptId")) |script| {
                    if (script == .string) direct_script_id = script.string;
                };
            };
        } else if (std.mem.eql(u8, name, "Debugger.removeBreakpoint") and params == .object) {
            if (params.object.get("breakpointId")) |value| {
                if (value == .string) {
                    breakpoint_key = self.breakpointKeyByClientId(session_id, value.string);
                    if (breakpoint_key == null) direct_remove_id = value.string;
                }
            }
        }
        const relay_id = self.register(session_id, client_id, kindOf(name), 0, breakpoint_key, direct_script_id, direct_remove_id);
        if (relay_id == 0) {
            if (kindOf(name) == .set_breakpoint_by_url) if (breakpoint_key) |key| {
                self.mutex.lock();
                self.discardBreakpointLocked(key);
                self.mutex.unlock();
                self.recheckDeferredBreakpointEvents();
            };
            return self.replyError(session_id, id, -32000, "Could not track the request before sending it to the relay");
        }
        envelope.put(arena.allocator(), "id", .{ .integer = @intCast(relay_id) }) catch {
            if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) self.failRegisteredRemove(session_id, client_id, relay_id) else self.failRegisteredRequest(session_id, client_id, relay_id, kindOf(name), breakpoint_key);
            return;
        };
        envelope.put(arena.allocator(), "method", .{ .string = name }) catch {
            if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) self.failRegisteredRemove(session_id, client_id, relay_id) else self.failRegisteredRequest(session_id, client_id, relay_id, kindOf(name), breakpoint_key);
            return;
        };
        if (translated) |value| envelope.put(arena.allocator(), "params", value) catch {
            if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) self.failRegisteredRemove(session_id, client_id, relay_id) else self.failRegisteredRequest(session_id, client_id, relay_id, kindOf(name), breakpoint_key);
            return;
        };

        var writer: std.Io.Writer.Allocating = .init(arena.allocator());
        if (takeTestRequestAllocationFailure(.serialized_request)) {
            if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) self.failRegisteredRemove(session_id, client_id, relay_id) else self.failRegisteredRequest(session_id, client_id, relay_id, kindOf(name), breakpoint_key);
            return;
        }
        std.json.Stringify.value(std.json.Value{ .object = envelope }, .{}, &writer.writer) catch {
            if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) self.failRegisteredRemove(session_id, client_id, relay_id) else self.failRegisteredRequest(session_id, client_id, relay_id, kindOf(name), breakpoint_key);
            return;
        };
        if (builtin.is_test and std.mem.eql(u8, name, "Debugger.removeBreakpoint")) {
            if (test_before_remove_url_breakpoint_hook) |hook| hook(test_before_remove_url_breakpoint_hook_context.?);
        }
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
        var disable_request: ?DisableRequest = null;
        if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) {
            if (params == .object) {
                if (params.object.get("breakpointId")) |breakpoint_id| {
                    if (breakpoint_id == .string) switch (self.removeUrlBreakpoint(session_id, breakpoint_id.string, client_id, relay_id, arena.allocator())) {
                        .conflict => {
                            self.mutex.lock();
                            self.removePendingLocked(relay_id);
                            self.mutex.unlock();
                            self.frontend_mutex.unlock();
                            return self.replyError(session_id, id, -32000, "Breakpoint removal is already pending or needs debugger reset");
                        },
                        .url => |matched| {
                            breakpoint_key = matched;
                        },
                        .direct => {
                            breakpoint_key = null;
                        },
                    };
                }
            }
        } else if (std.mem.eql(u8, name, "Debugger.disable")) {
            disable_request = self.disableUrlBreakpoints(session_id, relay_id);
        }
        if (std.mem.eql(u8, name, "Debugger.stepOut")) {
            armStepOut(self);
        } else if (std.mem.eql(u8, name, "Debugger.resume") or std.mem.eql(u8, name, "Debugger.stepOver") or std.mem.eql(u8, name, "Debugger.stepInto") or std.mem.eql(u8, name, "Debugger.continueToLocation") or std.mem.eql(u8, name, "Debugger.stepOut")) {
            clearCaller(self);
        }
        if (std.mem.eql(u8, name, "Debugger.removeBreakpoint") and breakpoint_key != null) {
            self.mutex.lock();
            const still_pending = self.pending.contains(relay_id);
            self.mutex.unlock();
            if (!still_pending) {
                self.frontend_mutex.unlock();
                return;
            }
        }
        const sent = self.relay.sendData(&self.target, writer.written());
        if (!sent and std.mem.eql(u8, name, "Debugger.disable")) {
            const failed_disable = self.take(relay_id);
            var restored = false;
            if (disable_request) |request| {
                restored = self.restoreDebuggerDisableState(session_id, request);
            }
            self.frontend_mutex.unlock();
            if (builtin.is_test) if (test_disable_write_failure_hook) |hook| hook(test_disable_write_failure_hook_context.?);
            if (failed_disable) |pending_disable| {
                self.freePending(pending_disable);
            }
            if (restored) self.recheckDeferredBreakpointEvents();
            self.replyError(session_id, id, -32000, "Debugger.disable could not be sent to the relay");
            return;
        }
        if (!sent and std.mem.eql(u8, name, "Debugger.removeBreakpoint")) {
            if (breakpoint_key) |key| self.finishBreakpointRemoveFailure(key, relay_id);
        }
        if (!sent and kindOf(name) == .direct_set_breakpoint) {
            self.mutex.lock();
            const affected_deferred = self.abandonRegisteredRequestLocked(session_id, relay_id, .direct_set_breakpoint, null);
            self.mutex.unlock();
            self.frontend_mutex.unlock();
            if (affected_deferred) self.recheckDeferredBreakpointEvents();
            self.replyError(session_id, id, -32000, "The relay did not accept the breakpoint request");
            return;
        }
        if (!sent and kindOf(name) == .set_breakpoint_by_url) {
            self.mutex.lock();
            const affected_deferred = self.abandonRegisteredRequestLocked(session_id, relay_id, .set_breakpoint_by_url, breakpoint_key);
            self.mutex.unlock();
            self.frontend_mutex.unlock();
            if (affected_deferred) self.recheckDeferredBreakpointEvents();
            self.replyError(session_id, id, -32000, "The relay did not accept the URL breakpoint request");
            return;
        }
        if (!sent) {
            if (std.mem.eql(u8, name, "Debugger.removeBreakpoint") and breakpoint_key != null) {
                self.frontend_mutex.unlock();
                return;
            }
            if (self.take(relay_id)) |pending| {
                self.freePending(pending);
            }
            self.frontend_mutex.unlock();
            self.replyError(session_id, id, -32000, "The relay could not send the CDP request");
            return;
        }
        if (sent) {
            if (disable_request) |request| {
                self.commitDebuggerDisable(session_id, request);
                self.cancelPendingRemovesForDisable(session_id, request);
            }
        }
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

    fn failRegisteredRemove(self: *Bridge, session: transport.SessionId, client_id: i64, relay_id: u64) void {
        self.mutex.lock();
        self.removePendingLocked(relay_id);
        self.mutex.unlock();
        var buffer: [128]u8 = undefined;
        const json = std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Could not prepare breakpoint removal request\"}}}}", .{client_id}) catch {
            self.frontend.closeSession(session);
            return;
        };
        if (!self.frontend.sendText(session, json)) self.frontend.closeSession(session);
    }

    fn failRegisteredRequest(self: *Bridge, session: transport.SessionId, client_id: i64, relay_id: u64, kind: MethodKind, breakpoint_key: ?u64) void {
        self.mutex.lock();
        const affected_deferred = self.abandonRegisteredRequestLocked(session, relay_id, kind, breakpoint_key);
        self.mutex.unlock();
        if (affected_deferred) self.recheckDeferredBreakpointEvents();
        self.replyError(session, .{ .integer = client_id }, -32000, "Could not prepare the request for the relay");
    }

    fn abandonRegisteredRequestLocked(self: *Bridge, session: transport.SessionId, relay_id: u64, kind: MethodKind, breakpoint_key: ?u64) bool {
        self.removePendingLocked(relay_id);
        var affected_deferred = false;
        if (kind == .set_breakpoint_by_url) if (breakpoint_key) |key| {
            self.discardBreakpointLocked(key);
            affected_deferred = true;
        };
        for (self.deferred_breakpoint_events.items) |*event| {
            if (event.owner != session) continue;
            var index: usize = 0;
            while (index < event.replay_candidates.items.len) {
                if (event.replay_candidates.items[index].relay_id == relay_id) {
                    event.unconfirmed_candidate = true;
                    _ = event.replay_candidates.orderedRemove(index);
                    affected_deferred = true;
                } else index += 1;
            }
        }
        return affected_deferred;
    }

    fn register(self: *Bridge, session_id: transport.SessionId, client_id: i64, kind: MethodKind, merge_id: u64, breakpoint_key: ?u64, script_id: ?[]const u8, direct_remove_id: ?[]const u8) u64 {
        self.mutex.lock();
        const relay_id = self.next_id;
        self.next_id += 1;
        var pending = Pending{
            .session = session_id,
            .session_generation = self.sessionGenerationLocked(session_id) orelse 0,
            .client_id = client_id,
            .kind = kind,
            .merge_id = merge_id,
            .breakpoint_key = breakpoint_key,
        };
        if (script_id) |value| {
            pending.breakpoint_script_id = if (takeTestRequestAllocationFailure(.direct_script_id)) null else self.allocator.dupe(u8, value) catch null;
            if (pending.breakpoint_script_id == null) {
                self.mutex.unlock();
                self.freePending(pending);
                return 0;
            }
        }
        if (direct_remove_id) |value| {
            pending.direct_remove_id = if (takeTestRequestAllocationFailure(.direct_remove_id)) null else self.allocator.dupe(u8, value) catch null;
            if (pending.direct_remove_id == null) {
                self.mutex.unlock();
                self.freePending(pending);
                return 0;
            }
            pending.direct_remove_revision = self.directBreakpointRevisionLocked(session_id, pending.session_generation, value);
        }
        if (takeTestRequestAllocationFailure(.pending_insert)) {
            self.mutex.unlock();
            self.freePending(pending);
            return 0;
        }
        self.pending.put(self.allocator, relay_id, pending) catch {
            self.mutex.unlock();
            self.freePending(pending);
            return 0;
        };
        self.mutex.unlock();
        return relay_id;
    }

    /// Reserves a relay id for a command the bridge issues itself. The reply is dropped instead of routed to a client.
    fn sessionGenerationLocked(self: *Bridge, session_id: transport.SessionId) ?u64 {
        for (self.sessions.items) |session| if (session.id == session_id) return session.generation;
        return null;
    }

    fn isCurrentSessionGeneration(self: *Bridge, session_id: transport.SessionId, generation: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sessionGenerationLocked(session_id) == generation;
    }

    fn directBreakpointRevisionLocked(self: *Bridge, session_id: transport.SessionId, session_generation: u64, id: []const u8) ?u64 {
        for (self.direct_breakpoint_ids.items) |entry| {
            if (entry.session == session_id and entry.session_generation == session_generation and std.mem.eql(u8, entry.id, id)) return entry.revision;
        }
        return null;
    }

    fn directBreakpointKnownLocked(self: *Bridge, session_id: transport.SessionId, session_generation: u64, id: []const u8) bool {
        return self.directBreakpointRevisionLocked(session_id, session_generation, id) != null;
    }

    fn removeDeferredCandidateLocked(self: *Bridge, event: *DeferredBreakpointEvent, relay_id: u64, mark_unconfirmed: bool) void {
        _ = self;
        var index: usize = 0;
        while (index < event.replay_candidates.items.len) {
            if (event.replay_candidates.items[index].relay_id == relay_id) {
                if (mark_unconfirmed) event.unconfirmed_candidate = true;
                _ = event.replay_candidates.orderedRemove(index);
            } else index += 1;
        }
    }

    fn settleDeferredCandidate(self: *Bridge, session: transport.SessionId, relay_id: u64, mark_unconfirmed: bool) void {
        self.mutex.lock();
        for (self.deferred_breakpoint_events.items) |*event| {
            if (event.owner == session) self.removeDeferredCandidateLocked(event, relay_id, mark_unconfirmed);
        }
        self.mutex.unlock();
    }

    fn removeBreakpointCandidatesLocked(self: *Bridge, key: u64) void {
        for (self.deferred_breakpoint_events.items) |*event| {
            var index: usize = 0;
            while (index < event.replay_candidates.items.len) {
                const candidate = event.replay_candidates.items[index];
                if (candidate.breakpoint_key == key and (candidate.phase == .initial or candidate.phase == .replay)) {
                    event.unconfirmed_candidate = true;
                    _ = event.replay_candidates.orderedRemove(index);
                } else index += 1;
            }
        }
    }

    fn addReplayCandidateLocked(self: *Bridge, event: *DeferredBreakpointEvent, candidate: ReplayCandidate) bool {
        for (event.replay_candidates.items) |current| if (current.relay_id == candidate.relay_id) return true;
        const current_bytes = self.breakpointStateBytesLocked();
        if (current_bytes > max_breakpoint_state_bytes or @sizeOf(ReplayCandidate) > max_breakpoint_state_bytes - current_bytes) return false;
        event.replay_candidates.append(self.allocator, candidate) catch return false;
        return self.breakpointStateBytesLocked() <= max_breakpoint_state_bytes;
    }

    fn rememberDirectBreakpointId(self: *Bridge, session_id: transport.SessionId, session_generation: u64, source_relay_id: u64, id: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const session = for (self.sessions.items) |*entry| {
            if (entry.id == session_id and entry.generation == session_generation) break entry;
        } else return false;
        if (source_relay_id < session.direct_breakpoint_clear_cutoff) return true;
        for (self.direct_breakpoint_ids.items) |*entry| {
            if (entry.session != session_id or entry.session_generation != session_generation or !std.mem.eql(u8, entry.id, id)) continue;
            if (source_relay_id <= entry.source_relay_id) return true;
            entry.revision = self.next_direct_breakpoint_revision;
            entry.source_relay_id = source_relay_id;
            self.next_direct_breakpoint_revision +%= 1;
            if (self.next_direct_breakpoint_revision == 0) self.next_direct_breakpoint_revision = 1;
            return true;
        }
        const retained_bytes = self.breakpointStateBytesLocked();
        const added_bytes = @sizeOf(DirectBreakpointId) + id.len;
        if (self.direct_breakpoint_ids.items.len >= max_scripts or retained_bytes > max_breakpoint_state_bytes or added_bytes > max_breakpoint_state_bytes - retained_bytes) return false;
        const owned = self.allocator.dupe(u8, id) catch return false;
        self.direct_breakpoint_ids.append(self.allocator, .{
            .session = session_id,
            .session_generation = session_generation,
            .revision = self.next_direct_breakpoint_revision,
            .source_relay_id = source_relay_id,
            .id = owned,
        }) catch {
            self.allocator.free(owned);
            return false;
        };
        self.next_direct_breakpoint_revision +%= 1;
        if (self.next_direct_breakpoint_revision == 0) self.next_direct_breakpoint_revision = 1;
        return true;
    }

    fn forgetDirectBreakpointRevision(self: *Bridge, pending: Pending) void {
        const id = pending.direct_remove_id orelse return;
        const revision = pending.direct_remove_revision orelse return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.sessionGenerationLocked(pending.session) != pending.session_generation) return;
        for (self.direct_breakpoint_ids.items, 0..) |entry, index| {
            if (entry.session != pending.session or entry.session_generation != pending.session_generation or entry.revision != revision or !std.mem.eql(u8, entry.id, id)) continue;
            self.allocator.free(self.direct_breakpoint_ids.orderedRemove(index).id);
            return;
        }
    }

    fn clearDirectBreakpointIdsLocked(self: *Bridge, session: transport.SessionId, session_generation: u64, cutoff_relay_id: u64) void {
        for (self.sessions.items) |*entry| if (entry.id == session and entry.generation == session_generation and cutoff_relay_id > entry.direct_breakpoint_clear_cutoff) {
            entry.direct_breakpoint_clear_cutoff = cutoff_relay_id;
        };
        var index: usize = 0;
        while (index < self.direct_breakpoint_ids.items.len) {
            const entry = self.direct_breakpoint_ids.items[index];
            if (entry.session == session and entry.session_generation == session_generation and entry.source_relay_id < cutoff_relay_id) {
                self.allocator.free(self.direct_breakpoint_ids.orderedRemove(index).id);
            } else index += 1;
        }
    }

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

    fn injectForSession(self: *Bridge, session: transport.SessionId, method: []const u8, params_json: []const u8, kind: MethodKind, breakpoint_key: u64, reserved: bool, transaction_id: ?u64, allocator: Allocator) void {
        self.mutex.lock();
        const breakpoint = self.findBreakpointLocked(breakpoint_key) orelse {
            self.mutex.unlock();
            return;
        };
        if (transaction_id) |expected| {
            if (breakpoint.remove_transaction_id != expected or breakpoint.remove_client_id == null) {
                if (!reserved) {
                    self.mutex.unlock();
                    return;
                }
                if (breakpoint.disable_confirmed) {
                    if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
                    self.dropBreakpointIfSettledLocked(breakpoint_key);
                    self.mutex.unlock();
                    return;
                }
                if (breakpoint.remove_timed_out) breakpoint.remove_pending += 1;
            }
        }
        if (!reserved) breakpoint.remove_pending += 1;
        const relay_id = self.next_id;
        self.next_id += 1;
        self.pending.put(self.allocator, relay_id, .{ .session = session, .session_generation = self.sessionGenerationLocked(session) orelse 0, .kind = kind, .breakpoint_key = breakpoint_key, .internal = true }) catch {
            if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
            const completion = self.takeRemoveCompletionLocked(breakpoint_key);
            self.mutex.unlock();
            if (completion) |value| self.sendRemoveCompletion(value);
            return;
        };
        self.mutex.unlock();
        const json = std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ relay_id, method, params_json }) catch {
            self.finishBreakpointRemoveFailure(breakpoint_key, relay_id);
            return;
        };
        if (!self.relay.sendData(&self.target, json) and kind == .breakpoint_remove) self.finishBreakpointRemoveFailure(breakpoint_key, relay_id);
    }

    fn finishBreakpointRemoveFailure(self: *Bridge, key: u64, relay_id: u64) void {
        self.mutex.lock();
        self.removePendingLocked(relay_id);
        var completion: ?RemoveCompletion = null;
        if (self.findBreakpointLocked(key)) |breakpoint| {
            if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
            completion = self.takeRemoveCompletionLocked(key);
        }
        self.mutex.unlock();
        if (completion) |value| self.sendRemoveCompletion(value);
    }

    fn failBreakpointRemoveReservation(self: *Bridge, key: u64) void {
        self.mutex.lock();
        var completion: ?RemoveCompletion = null;
        if (self.findBreakpointLocked(key)) |breakpoint| {
            if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
            completion = self.takeRemoveCompletionLocked(key);
        }
        self.mutex.unlock();
        if (completion) |value| self.sendRemoveCompletion(value);
    }

    fn recordBreakpointRemoveFailure(self: *Bridge, key: u64) void {
        self.mutex.lock();
        var completion: ?RemoveCompletion = null;
        if (self.findBreakpointLocked(key)) |breakpoint| {
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
            completion = self.takeRemoveCompletionLocked(key);
        }
        self.mutex.unlock();
        if (completion) |value| self.sendRemoveCompletion(value);
    }

    fn takeRemoveCompletionLocked(self: *Bridge, key: u64) ?RemoveCompletion {
        const breakpoint = self.findBreakpointLocked(key) orelse return null;
        const client_id = breakpoint.remove_client_id orelse return null;
        const session = breakpoint.session;
        if (breakpoint.pending != 0 or breakpoint.remove_pending != 0 or breakpoint.remove_cancel_generation != 0) return null;
        breakpoint.remove_client_id = null;
        breakpoint.remove_transaction_id = 0;
        breakpoint.remove_started_ms = null;
        const success = !breakpoint.remove_failed and !breakpoint.cleanup_failed;
        breakpoint.remove_failed = false;
        if (success) {
            breakpoint.cleanup_failed = false;
            self.dropBreakpointIfSettledLocked(key);
        } else {
            breakpoint.cleanup_failed = true;
        }
        return .{ .session = session, .client_id = client_id, .success = success };
    }

    fn handleBreakpointRemoveReply(self: *Bridge, key: u64, object: std.json.ObjectMap) RemoveReplyOutcome {
        self.mutex.lock();
        defer self.mutex.unlock();
        const breakpoint = self.findBreakpointLocked(key) orelse return .{ .tracked = false, .completion = null };
        const tracked = breakpoint.remove_client_id != null;
        if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
        const succeeded = if (object.get("result")) |result| result == .object and object.get("error") == null else false;
        if (!succeeded and !breakpoint.disable_confirmed) {
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
        }
        const completion = self.takeRemoveCompletionLocked(key);
        self.dropBreakpointIfSettledLocked(key);
        return .{ .tracked = tracked, .completion = completion };
    }

    fn sendRemoveCompletion(self: *Bridge, completion: RemoveCompletion) void {
        var buffer: [192]u8 = undefined;
        const json = if (completion.success)
            std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"result\":{{}}}}", .{completion.client_id}) catch return self.frontend.closeSession(completion.session)
        else if (completion.timed_out)
            std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Timed out waiting for confirmation that every breakpoint instance was removed\"}}}}", .{completion.client_id}) catch return self.frontend.closeSession(completion.session)
        else
            std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Could not remove every breakpoint instance\"}}}}", .{completion.client_id}) catch return self.frontend.closeSession(completion.session);
        if (!self.frontend.sendText(completion.session, json)) self.frontend.closeSession(completion.session);
    }

    fn handleDebuggerDisableReply(self: *Bridge, session: transport.SessionId, session_generation: u64, generation: u64, cutoff_key: u64, event_cutoff: u64, cutoff_relay_id: u64, object: std.json.ObjectMap) void {
        const confirmed = if (object.get("result")) |result| result == .object and object.get("error") == null else false;
        if (generation == 0 or cutoff_key == 0) return;
        if (confirmed) {
            self.mutex.lock();
            self.clearDirectBreakpointIdsLocked(session, session_generation, cutoff_relay_id);
            self.clearDeferredBreakpointEventsBeforeLocked(session, event_cutoff);
            for (self.url_breakpoints.items) |*breakpoint| if (breakpoint.session == session and breakpoint.key < cutoff_key) {
                breakpoint.disable_confirmed = true;
                breakpoint.disable_pending = false;
                if (!breakpoint.disable_write_pending) breakpoint.disable_request_generation = 0;
                breakpoint.active = false;
                breakpoint.cleanup_failed = false;
                if (breakpoint.remove_cancel_generation == 0) breakpoint.remove_pending = 0;
            };
            self.mutex.unlock();
            while (true) {
                self.mutex.lock();
                var completion: ?RemoveCompletion = null;
                for (self.url_breakpoints.items) |*breakpoint| {
                    if (breakpoint.session != session or breakpoint.key >= cutoff_key) continue;
                    if (breakpoint.remove_cancel_generation != 0) continue;
                    const client_id = breakpoint.remove_client_id orelse continue;
                    breakpoint.remove_client_id = null;
                    breakpoint.remove_transaction_id = 0;
                    breakpoint.remove_started_ms = null;
                    breakpoint.remove_failed = false;
                    breakpoint.cleanup_failed = false;
                    breakpoint.disable_pending = false;
                    breakpoint.active = false;
                    self.clearBreakpointRemovePendingLocked(session, breakpoint.key);
                    completion = .{ .session = session, .client_id = client_id, .success = true };
                    break;
                }
                self.mutex.unlock();
                const value = completion orelse break;
                self.sendRemoveCompletion(value);
            }
        }
        self.mutex.lock();
        var i: usize = 0;
        while (i < self.url_breakpoints.items.len) {
            const breakpoint = &self.url_breakpoints.items[i];
            if (breakpoint.session != session or breakpoint.key >= cutoff_key) {
                i += 1;
                continue;
            }
            breakpoint.disable_pending = false;
            if (breakpoint.disable_request_generation == generation and !breakpoint.disable_write_pending) breakpoint.disable_request_generation = 0;
            if (!confirmed) {
                if (!breakpoint.disable_confirmed) {
                    breakpoint.cleanup_failed = true;
                    i += 1;
                    continue;
                }
            } else {
                breakpoint.cleanup_failed = false;
                breakpoint.disable_confirmed = true;
                breakpoint.remove_pending = 0;
            }
            if (breakpoint.pending == 0 and breakpoint.remove_pending == 0 and breakpoint.remove_client_id == null and !breakpoint.cleanup_failed and self.deferredEventsReferenceBreakpointLocked(breakpoint)) {
                breakpoint.event_only = true;
                i += 1;
            } else if (breakpoint.pending == 0 and breakpoint.remove_pending == 0 and breakpoint.remove_client_id == null and !breakpoint.cleanup_failed) {
                self.freeUrlBreakpoint(self.url_breakpoints.orderedRemove(i));
            } else i += 1;
        }
        self.mutex.unlock();
        if (!confirmed) self.recheckDeferredBreakpointEvents();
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
            const relay_id = self.register(session_id, client_id, .get_properties, merge_id, null, null, null);
            if (relay_id == 0) return self.failMergedProperties(merge_id, session_id, client_id, "Could not track the scope property request");
            envelope.put(arena.allocator(), "id", .{ .integer = @intCast(relay_id) }) catch return self.failMergedProperties(merge_id, session_id, client_id, "Could not encode the scope property request");
            envelope.put(arena.allocator(), "method", .{ .string = "Runtime.getProperties" }) catch return self.failMergedProperties(merge_id, session_id, client_id, "Could not encode the scope property request");
            envelope.put(arena.allocator(), "params", .{ .object = filtered }) catch return self.failMergedProperties(merge_id, session_id, client_id, "Could not encode the scope property request");
            var writer: std.Io.Writer.Allocating = .init(arena.allocator());
            std.json.Stringify.value(std.json.Value{ .object = envelope }, .{}, &writer.writer) catch return self.failMergedProperties(merge_id, session_id, client_id, "Could not encode the scope property request");
            if (!self.relay.sendData(&self.target, writer.written())) return self.failMergedProperties(merge_id, session_id, client_id, "Could not send the scope property request");
        }
    }

    fn failMergedProperties(self: *Bridge, merge_id: u64, session: transport.SessionId, client_id: i64, message: []const u8) void {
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
            self.removePendingLocked(relay_id);
        }
        self.mutex.unlock();
        self.replyError(session, .{ .integer = client_id }, -32000, message);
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
        const owner = self.activeSession();
        if (takeTestRequestAllocationFailure(.direct_set_reply_parse)) {
            self.handleRelayParseFailure(owner, data, error.OutOfMemory);
            return;
        }
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch |err| {
            self.handleRelayParseFailure(owner, data, err);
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
                if (method == .string and std.mem.eql(u8, method.string, "Debugger.resumed")) {
                    self.deliverResumedEvent(arena.allocator(), object, owner);
                    return;
                }
            }
            self.deliverEvent(arena.allocator(), object, data, owner);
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
        if (builtin.is_test) if (test_pending_reply_hook) |hook| hook(test_pending_reply_hook_context.?);
        if (pending.session != 0 and !self.isCurrentSessionGeneration(pending.session, pending.session_generation)) return;
        if (pending.kind == .breakpoint_remove) {
            if (pending.breakpoint_key) |key| {
                const outcome = self.handleBreakpointRemoveReply(key, object);
                if (outcome.completion) |completion| self.sendRemoveCompletion(completion);
            }
            return;
        }
        if (pending.kind == .recovery_resume) {
            self.handleRecoveryReply(pending.session, object);
            return;
        }
        if (pending.kind == .debugger_disable) {
            const confirmed = if (object.get("result")) |result| result == .object and object.get("error") == null else false;
            self.handleDebuggerDisableReply(pending.session, pending.session_generation, pending.disable_generation orelse 0, pending.disable_cutoff_key, pending.disable_event_cutoff, pending.disable_cutoff_relay_id, object);
            if (!confirmed) {
                self.replyError(pending.session, .{ .integer = pending.client_id }, -32000, "Debugger.disable was not confirmed by the relay");
                return;
            }
        }
        if (pending.kind == .breakpoint_replay) {
            if (pending.breakpoint_key) |key| self.handleBreakpointReplayReply(key, relay_id, pending.breakpoint_script_id, object, arena.allocator());
            return;
        }
        if (pending.internal) return;
        if (pending.kind == .set_breakpoint_by_url) {
            if (pending.breakpoint_key) |key| self.handleInitialBreakpointReply(key, relay_id, object, arena.allocator());
        }
        if (pending.kind == .direct_set_breakpoint) {
            var track_failed = false;
            var direct_confirmed = false;
            if (object.get("error") == null) if (object.get("result")) |result| if (result == .object) if (result.object.get("breakpointId")) |value| {
                if (value == .string) {
                    direct_confirmed = true;
                    track_failed = !self.rememberDirectBreakpointId(pending.session, pending.session_generation, relay_id, value.string);
                    if (!track_failed) if (pending.breakpoint_script_id) |script_id| {
                        self.mutex.lock();
                        const bound = self.bindDeferredBreakpointAliasLocked(pending.session, script_id, relay_id, value.string, value.string);
                        self.mutex.unlock();
                        if (!bound) track_failed = true;
                    };
                }
            };
            if (track_failed) {
                self.failBreakpointSession(pending.session, "could not retain confirmed direct breakpoint id; target recovery requested");
                return;
            }
            self.settleDeferredCandidate(pending.session, relay_id, !direct_confirmed);
        }
        if (pending.kind == .remove_breakpoint) {
            if (pending.breakpoint_key) |key| {
                const outcome = self.handleBreakpointRemoveReply(key, object);
                if (outcome.completion) |completion| self.sendRemoveCompletion(completion);
                if (pending.breakpoint_remove_aggregate or outcome.tracked) return;
            } else if (object.get("result") != null and object.get("error") == null) {
                self.forgetDirectBreakpointRevision(pending);
            }
        }
        if (pending.merge_id != 0) return self.mergePart(pending.merge_id, object);
        copy.put(arena.allocator(), "id", .{ .integer = pending.client_id }) catch {
            if (pending.kind == .direct_set_breakpoint) self.failBreakpointSession(pending.session, "confirmed direct breakpoint reply could not be encoded; target recovery requested");
            return;
        };
        if (pending.kind != .other) copy = postProcessReply(arena.allocator(), copy, pending.kind) catch {
            logDrop("relay reply that could not be translated");
            if (pending.kind == .direct_set_breakpoint) self.failBreakpointSession(pending.session, "confirmed direct breakpoint reply could not be translated; target recovery requested");
            return;
        };
        var writer: std.Io.Writer.Allocating = .init(arena.allocator());
        if (pending.kind == .direct_set_breakpoint and takeTestRequestAllocationFailure(.direct_set_reply)) {
            self.failBreakpointSession(pending.session, "confirmed direct breakpoint reply could not be serialized; target recovery requested");
            return;
        }
        std.json.Stringify.value(std.json.Value{ .object = copy }, .{}, &writer.writer) catch {
            if (pending.kind == .direct_set_breakpoint) self.failBreakpointSession(pending.session, "confirmed direct breakpoint reply could not be serialized; target recovery requested");
            return;
        };
        self.sendReply(pending.session, pending.client_id, writer.written());
        if (pending.kind == .direct_set_breakpoint) self.recheckDeferredBreakpointEvents();
    }

    fn deliverResumedEvent(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap, owner: ?transport.SessionId) void {
        const session = owner orelse return;
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();
        if (!self.sessionAttached(session)) return;
        if (builtin.is_test) if (test_resumed_delivery_hook) |hook| hook(test_resumed_delivery_hook_context.?);

        self.mutex.lock();
        const recovering = if (self.recovery) |recovery| recovery.session == session else false;
        if (!recovering) self.clearScopeMergesLocked();
        self.mutex.unlock();
        if (recovering) {
            self.finishBreakpointRecoveryLocked(session, "Debugger.resumed event received from relay");
            return;
        }

        self.discardDeferredPauseEvents(session);
        self.answerResume(session);
        const translated = postProcessEvent(self, allocator, object, "") catch {
            logDrop("relay resumed event that could not be translated");
            return;
        };
        self.broadcast(allocator, translated);
    }

    /// Processes a relay event through the same path used by ordinary delivery. Caller owns the allocator for all translated values.
    fn deliverEvent(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap, raw_data: []const u8, owner: ?transport.SessionId) void {
        if (self.deferUnmappedBreakpointEvent(object, raw_data, owner)) return;
        const method = object.get("method") orelse return;
        const is_pause = method == .string and std.mem.eql(u8, method.string, "Debugger.paused");
        if (is_pause) {
            const session = owner orelse return;
            self.frontend_mutex.lock();
            defer self.frontend_mutex.unlock();
            if (!self.sessionAttached(session)) return;
            if (builtin.is_test) if (test_pause_translation_hook) |hook| hook(test_pause_translation_hook_context.?);
            const translated = postProcessEvent(self, allocator, object, "") catch {
                logDrop("relay pause event that could not be translated");
                self.failBreakpointSessionLocked(session, "pause event translation failed; target recovery requested");
                return;
            };
            if (!self.sendEventToSessionLocked(session, allocator, translated)) {
                self.failBreakpointSessionLocked(session, "pause event could not be delivered; target recovery requested");
            }
            return;
        }
        const translated = postProcessEvent(self, allocator, object, "") catch {
            logDrop("relay event that could not be translated");
            return;
        };
        self.broadcast(allocator, translated);
    }

    fn sendEventToSessionLocked(self: *Bridge, session: transport.SessionId, allocator: Allocator, object: std.json.ObjectMap) bool {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return false;
        if (writer.written().len > max_frontend_bytes or !self.sessionAttached(session)) return false;
        return self.frontend.sendText(session, writer.written());
    }

    /// Translates and sends an event already removed from the deferred queue. Caller holds `frontend_mutex`.
    fn deliverDeferredEventLocked(self: *Bridge, session: transport.SessionId, data: []const u8, breakpoint_mappings: []const u8) bool {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch return false;
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |map| map,
            else => return false,
        };
        if (object.get("method") == null) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const translated = postProcessEvent(self, arena.allocator(), object, breakpoint_mappings) catch return false;
        var writer: std.Io.Writer.Allocating = .init(arena.allocator());
        std.json.Stringify.value(std.json.Value{ .object = translated }, .{}, &writer.writer) catch return false;
        if (writer.written().len > max_frontend_bytes) return false;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |attached| {
            if (attached.id == session) return self.frontend.sendText(session, writer.written());
        }
        return false;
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
    fn answerResume(self: *Bridge, owner: transport.SessionId) void {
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

fn appendDeferredBreakpointId(allocator: Allocator, encoded: *std.ArrayListUnmanaged(u8), value: std.json.Value) !void {
    if (value != .string) return;
    try encoded.appendSlice(allocator, value.string);
    try encoded.append(allocator, 0);
}

fn encodeDeferredBreakpointIds(allocator: Allocator, params: std.json.ObjectMap, is_resolution: bool) ![]u8 {
    var encoded: std.ArrayListUnmanaged(u8) = .empty;
    errdefer encoded.deinit(allocator);
    if (is_resolution) {
        if (params.get("breakpointId")) |id| try appendDeferredBreakpointId(allocator, &encoded, id);
    } else {
        if (params.get("data")) |data| {
            if (data == .object) if (data.object.get("breakpointId")) |id| try appendDeferredBreakpointId(allocator, &encoded, id);
        }
        if (params.get("hitBreakpoints")) |hits| {
            if (hits == .array) for (hits.array.items) |id| try appendDeferredBreakpointId(allocator, &encoded, id);
        }
    }
    return encoded.toOwnedSlice(allocator);
}

fn deferredEventHasBreakpointId(encoded: []const u8, id: []const u8) bool {
    var start: usize = 0;
    while (start < encoded.len) {
        const end = std.mem.indexOfScalarPos(u8, encoded, start, 0) orelse encoded.len;
        if (std.mem.eql(u8, encoded[start..end], id)) return true;
        if (end == encoded.len) break;
        start = end + 1;
    }
    return false;
}

fn deferredMappingForBreakpointId(encoded: []const u8, id: []const u8) ?[]const u8 {
    var index: usize = 0;
    while (index < encoded.len) {
        const alias_end = std.mem.indexOfScalarPos(u8, encoded, index, 0) orelse return null;
        const canonical_start = alias_end + 1;
        const canonical_end = std.mem.indexOfScalarPos(u8, encoded, canonical_start, 0) orelse return null;
        if (std.mem.eql(u8, encoded[index..alias_end], id)) return encoded[canonical_start..canonical_end];
        index = canonical_end + 1;
    }
    return null;
}

fn deferredEventHasUnmappedBreakpointId(event: Bridge.DeferredBreakpointEvent) bool {
    if (event.breakpoint_ids.len == 0) return true;
    var start: usize = 0;
    while (start < event.breakpoint_ids.len) {
        const end = std.mem.indexOfScalarPos(u8, event.breakpoint_ids, start, 0) orelse event.breakpoint_ids.len;
        if (deferredMappingForBreakpointId(event.breakpoint_mappings, event.breakpoint_ids[start..end]) == null) return true;
        if (end == event.breakpoint_ids.len) break;
        start = end + 1;
    }
    return false;
}

fn looksLikePausedEvent(data: []const u8) bool {
    var index: usize = 0;
    skipJsonWhitespace(data, &index);
    if (index >= data.len or data[index] != '{') return false;
    index += 1;
    skipJsonWhitespace(data, &index);
    var is_pause = false;
    while (index < data.len and data[index] != '}') {
        const key_start = index;
        const key_end = skipJsonString(data, index) orelse return false;
        index = key_end;
        skipJsonWhitespace(data, &index);
        if (index >= data.len or data[index] != ':') return false;
        index += 1;
        skipJsonWhitespace(data, &index);
        if (jsonStringEquals(data, key_start, key_end, "method")) {
            if (skipJsonString(data, index)) |value_end| {
                is_pause = jsonStringEquals(data, index, value_end, "Debugger.paused");
                index = value_end;
            } else {
                is_pause = false;
                if (!skipJsonValue(data, &index, 0)) return false;
            }
        } else if (!skipJsonValue(data, &index, 0)) {
            return false;
        }
        skipJsonWhitespace(data, &index);
        if (index < data.len and data[index] == ',') {
            index += 1;
            skipJsonWhitespace(data, &index);
            if (index >= data.len or data[index] == '}') return false;
        } else if (index < data.len and data[index] == '}') {
            break;
        } else return false;
    }
    if (index >= data.len or data[index] != '}') return false;
    index += 1;
    skipJsonWhitespace(data, &index);
    return index == data.len and is_pause;
}

/// Reads only a valid top-level integer relay id without allocating a parsed JSON tree.
fn topLevelRelayId(data: []const u8) ?u64 {
    var index: usize = 0;
    skipJsonWhitespace(data, &index);
    if (index >= data.len or data[index] != '{') return null;
    index += 1;
    skipJsonWhitespace(data, &index);
    var relay_id: ?u64 = null;
    var has_method = false;
    while (index < data.len and data[index] != '}') {
        const key_start = index;
        const key_end = skipJsonString(data, index) orelse return null;
        index = key_end;
        skipJsonWhitespace(data, &index);
        if (index >= data.len or data[index] != ':') return null;
        index += 1;
        skipJsonWhitespace(data, &index);
        const value_start = index;
        if (!skipJsonValue(data, &index, 0)) return null;
        if (jsonStringEquals(data, key_start, key_end, "id")) {
            if (relay_id != null) return null;
            relay_id = std.fmt.parseInt(u64, data[value_start..index], 10) catch return null;
        } else if (jsonStringEquals(data, key_start, key_end, "method")) {
            has_method = true;
        }
        skipJsonWhitespace(data, &index);
        if (index < data.len and data[index] == ',') {
            index += 1;
            skipJsonWhitespace(data, &index);
            if (index >= data.len or data[index] == '}') return null;
        } else if (index < data.len and data[index] == '}') {
            break;
        } else return null;
    }
    if (index >= data.len or data[index] != '}') return null;
    index += 1;
    skipJsonWhitespace(data, &index);
    if (index != data.len) return null;
    return if (has_method) null else relay_id;
}

fn jsonStringEquals(data: []const u8, start: usize, end: usize, expected: []const u8) bool {
    if (start >= end or data[start] != '"' or data[end - 1] != '"') return false;
    var index = start + 1;
    var output_index: usize = 0;
    while (index < end - 1) {
        var byte = data[index];
        if (byte == '\\') {
            index += 1;
            if (index >= end - 1) return false;
            byte = switch (data[index]) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => blk: {
                    if (index + 4 >= end - 1) return false;
                    var codepoint: u16 = 0;
                    for (data[index + 1 .. index + 5]) |digit| {
                        const nibble: u16 = switch (digit) {
                            '0'...'9' => digit - '0',
                            'a'...'f' => digit - 'a' + 10,
                            'A'...'F' => digit - 'A' + 10,
                            else => return false,
                        };
                        codepoint = (codepoint << 4) | nibble;
                    }
                    if (codepoint > 0x7f) return false;
                    index += 4;
                    break :blk @intCast(codepoint);
                },
                else => return false,
            };
        } else if (byte >= 0x80) {
            return false;
        }
        if (output_index >= expected.len or expected[output_index] != byte) return false;
        output_index += 1;
        index += 1;
    }
    return output_index == expected.len;
}

fn skipJsonWhitespace(data: []const u8, index: *usize) void {
    while (index.* < data.len and (data[index.*] == ' ' or data[index.*] == '\n' or data[index.*] == '\r' or data[index.*] == '\t')) : (index.* += 1) {}
}

fn skipJsonString(data: []const u8, start: usize) ?usize {
    if (start >= data.len or data[start] != '"') return null;
    var index = start + 1;
    while (index < data.len) : (index += 1) {
        if (data[index] == '\\') {
            index += 1;
            if (index >= data.len) return null;
            switch (data[index]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                'u' => {
                    if (index + 4 >= data.len) return null;
                    for (data[index + 1 .. index + 5]) |digit| if (!isHexDigit(digit)) return null;
                    index += 4;
                },
                else => return null,
            }
        } else if (data[index] == '"') return index + 1 else if (data[index] < 0x20) return null;
    }
    return null;
}

fn isHexDigit(digit: u8) bool {
    return (digit >= '0' and digit <= '9') or (digit >= 'a' and digit <= 'f') or (digit >= 'A' and digit <= 'F');
}

fn skipJsonValue(data: []const u8, index: *usize, depth: usize) bool {
    if (depth > 128 or index.* >= data.len) return false;
    switch (data[index.*]) {
        '"' => {
            index.* = skipJsonString(data, index.*) orelse return false;
            return true;
        },
        '{' => {
            index.* += 1;
            skipJsonWhitespace(data, index);
            if (index.* < data.len and data[index.*] == '}') {
                index.* += 1;
                return true;
            }
            while (index.* < data.len and data[index.*] != '}') {
                index.* = skipJsonString(data, index.*) orelse return false;
                skipJsonWhitespace(data, index);
                if (index.* >= data.len or data[index.*] != ':') return false;
                index.* += 1;
                skipJsonWhitespace(data, index);
                if (!skipJsonValue(data, index, depth + 1)) return false;
                skipJsonWhitespace(data, index);
                if (index.* < data.len and data[index.*] == ',') {
                    index.* += 1;
                    skipJsonWhitespace(data, index);
                    if (index.* >= data.len or data[index.*] == '}') return false;
                } else break;
            }
            if (index.* >= data.len or data[index.*] != '}') return false;
            index.* += 1;
            return true;
        },
        '[' => {
            index.* += 1;
            skipJsonWhitespace(data, index);
            if (index.* < data.len and data[index.*] == ']') {
                index.* += 1;
                return true;
            }
            while (index.* < data.len and data[index.*] != ']') {
                if (!skipJsonValue(data, index, depth + 1)) return false;
                skipJsonWhitespace(data, index);
                if (index.* < data.len and data[index.*] == ',') {
                    index.* += 1;
                    skipJsonWhitespace(data, index);
                    if (index.* >= data.len or data[index.*] == ']') return false;
                } else break;
            }
            if (index.* >= data.len or data[index.*] != ']') return false;
            index.* += 1;
            return true;
        },
        else => {
            const start = index.*;
            if (std.mem.startsWith(u8, data[start..], "true")) {
                index.* += 4;
                return true;
            }
            if (std.mem.startsWith(u8, data[start..], "false")) {
                index.* += 5;
                return true;
            }
            if (std.mem.startsWith(u8, data[start..], "null")) {
                index.* += 4;
                return true;
            }
            if (data[index.*] == '-') index.* += 1;
            if (index.* >= data.len) return false;
            if (data[index.*] == '0') {
                index.* += 1;
            } else if (data[index.*] >= '1' and data[index.*] <= '9') {
                while (index.* < data.len and data[index.*] >= '0' and data[index.*] <= '9') : (index.* += 1) {}
            } else return false;
            if (index.* < data.len and data[index.*] == '.') {
                index.* += 1;
                const fraction_start = index.*;
                while (index.* < data.len and data[index.*] >= '0' and data[index.*] <= '9') : (index.* += 1) {}
                if (index.* == fraction_start) return false;
            }
            if (index.* < data.len and (data[index.*] == 'e' or data[index.*] == 'E')) {
                index.* += 1;
                if (index.* < data.len and (data[index.*] == '+' or data[index.*] == '-')) index.* += 1;
                const exponent_start = index.*;
                while (index.* < data.len and data[index.*] >= '0' and data[index.*] <= '9') : (index.* += 1) {}
                if (index.* == exponent_start) return false;
            }
            return index.* > start;
        },
    }
}

fn kindOf(name: []const u8) Bridge.MethodKind {
    if (std.mem.eql(u8, name, "Debugger.enable")) return .debugger_enable;
    if (std.mem.eql(u8, name, "Debugger.setBreakpointByUrl")) return .set_breakpoint_by_url;
    if (std.mem.eql(u8, name, "Debugger.setBreakpoint")) return .direct_set_breakpoint;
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
    if (builtin.is_test) {
        if (test_monotonic_failure) return null;
        if (test_monotonic_now_ms) |now_ms| {
            if (test_monotonic_sample_hook) |hook| hook(test_monotonic_sample_context.?, now_ms);
            return now_ms;
        }
    }
    var timestamp: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &timestamp) != 0) return null;
    return @as(i64, @intCast(timestamp.sec)) * 1000 + @as(i64, @intCast(@divTrunc(timestamp.nsec, std.time.ns_per_ms)));
}

fn removeRequestExpired(started_ms: ?i64, now_ms: ?i64, timeout_ms: u64) bool {
    return removeRequestRemainingMs(started_ms, now_ms, timeout_ms) == 0;
}

fn removeRequestRemainingMs(started_ms: ?i64, now_ms: ?i64, timeout_ms: u64) u64 {
    const started = started_ms orelse return 0;
    const now = now_ms orelse return 0;
    if (now < started) return 0;
    const elapsed = std.math.sub(i64, now, started) catch return 0;
    const elapsed_ms: u64 = @intCast(elapsed);
    return if (elapsed_ms >= timeout_ms) 0 else timeout_ms - elapsed_ms;
}

test "aggregate breakpoint timeout uses monotonic elapsed time and fails closed on clock loss or wrap" {
    try std.testing.expect(!removeRequestExpired(100, 199, 100));
    try std.testing.expect(removeRequestExpired(100, 200, 100));
    try std.testing.expect(removeRequestExpired(100, 99, 100));
    try std.testing.expect(removeRequestExpired(100, null, 100));
    try std.testing.expect(removeRequestExpired(null, 200, 100));
    try std.testing.expect(!removeRequestExpired(100, std.math.maxInt(i64), @as(u64, std.math.maxInt(i64))));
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

fn translateParams(allocator: Allocator, method: []const u8, params: std.json.Value) !?std.json.Value {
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

pub fn callerSite(allocator: Allocator, frame: std.json.Value) !Bridge.CallerSite {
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
    const script_id = try allocator.dupe(u8, script.string);
    errdefer allocator.free(script_id);
    return .{
        .script_id = script_id,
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

fn postProcessEvent(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap, breakpoint_mappings: []const u8) !std.json.ObjectMap {
    const method = switch (object.get("method") orelse return object) {
        .string => |text| text,
        else => return object,
    };
    // Debugger.resumed lifecycle changes are handled by deliverResumedEvent while the frontend owner is locked.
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
        if (params.getPtr("breakpointId")) |breakpoint_id| try self.canonicalizeDeferredBreakpointId(allocator, breakpoint_id, breakpoint_mappings);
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
                if (params.get("hitBreakpoints") == null) {
                    if (data.object.get("breakpointId")) |breakpoint_id| {
                        if (breakpoint_id == .string) {
                            if (params.get("callFrames")) |frames| {
                                if (frames == .array and frames.array.items.len > 0 and frames.array.items[0] == .object) {
                                    const location = frames.array.items[0].object.get("location") orelse std.json.Value{ .null = {} };
                                    if (location == .object) {
                                        const script_id = location.object.get("scriptId") orelse std.json.Value{ .null = {} };
                                        if (script_id == .string) {
                                            const raw_ids = [_]std.json.Value{breakpoint_id};
                                            self.markBreakpointReplayResolved(script_id.string, &raw_ids);
                                        }
                                    }
                                }
                            }
                            var hit = std.json.Array.init(allocator);
                            hit.append(breakpoint_id) catch {};
                            params.put(allocator, "hitBreakpoints", .{ .array = hit }) catch {};
                        }
                    }
                }
                if (params.getPtr("data")) |data_value| {
                    if (data_value.* == .object) {
                        if (data_value.*.object.getPtr("breakpointId")) |breakpoint_id| try self.canonicalizeDeferredBreakpointId(allocator, breakpoint_id, breakpoint_mappings);
                    }
                }
            }
        }
    }
    if (params.getPtr("hitBreakpoints")) |hit_value| {
        if (hit_value.* == .array) {
            if (params.get("callFrames")) |frames| {
                if (frames == .array and frames.array.items.len > 0 and frames.array.items[0] == .object) {
                    const location = frames.array.items[0].object.get("location") orelse std.json.Value{ .null = {} };
                    if (location == .object) {
                        const script_id = location.object.get("scriptId") orelse std.json.Value{ .null = {} };
                        if (script_id == .string) self.markBreakpointReplayResolved(script_id.string, hit_value.array.items);
                    }
                }
            }
            for (hit_value.array.items) |*breakpoint_id| try self.canonicalizeDeferredBreakpointId(allocator, breakpoint_id, breakpoint_mappings);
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
        .resume_like, .other, .set_breakpoint_by_url, .direct_set_breakpoint, .breakpoint_replay, .remove_breakpoint, .breakpoint_remove, .debugger_disable, .recovery_resume => {},
    }
    return object;
}

const DeferredOwnerTestFrontend = struct {
    sent_count: usize = 0,
    closed_count: usize = 0,
    sent_sessions: [8]transport.SessionId = undefined,

    fn sendText(ctx: *anyopaque, session: transport.SessionId, text: []const u8) bool {
        _ = text;
        const self: *DeferredOwnerTestFrontend = @ptrCast(@alignCast(ctx));
        if (self.sent_count < self.sent_sessions.len) self.sent_sessions[self.sent_count] = session;
        self.sent_count += 1;
        return true;
    }

    fn closeSession(ctx: *anyopaque, session: transport.SessionId) void {
        _ = session;
        const self: *DeferredOwnerTestFrontend = @ptrCast(@alignCast(ctx));
        self.closed_count += 1;
    }

    fn boundPort(ctx: *anyopaque) u16 {
        _ = ctx;
        return 0;
    }

    const vtable = Frontend.VTable{
        .sendText = sendText,
        .closeSession = closeSession,
        .boundPort = boundPort,
    };
};

const DeferredRecoveryTestRelay = struct {
    sent_data: usize = 0,

    fn connectFrontend(ctx: *anyopaque, target: *const wir.Target) void {
        _ = ctx;
        _ = target;
    }

    fn sendDidClose(ctx: *anyopaque, target: *const wir.Target) bool {
        _ = ctx;
        _ = target;
        return true;
    }

    fn sendData(ctx: *anyopaque, target: *const wir.Target, json: []const u8) bool {
        _ = target;
        _ = json;
        const self: *DeferredRecoveryTestRelay = @ptrCast(@alignCast(ctx));
        self.sent_data += 1;
        return true;
    }

    fn isClosed(ctx: *anyopaque) bool {
        _ = ctx;
        return false;
    }

    fn nextData(ctx: *anyopaque, timeout_ms: u64, allocator: Allocator) anyerror!?[]u8 {
        _ = ctx;
        _ = timeout_ms;
        _ = allocator;
        return null;
    }

    const vtable = Relay.VTable{
        .connectFrontend = connectFrontend,
        .sendDidClose = sendDidClose,
        .sendData = sendData,
        .isClosed = isClosed,
        .nextData = nextData,
    };
};

const PauseTranslationGate = struct {
    entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn block(ctx: *anyopaque) void {
        const self: *PauseTranslationGate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) zev.sleepMilliseconds(1);
    }
};

const ResumedDeliveryGate = struct {
    entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn block(ctx: *anyopaque) void {
        const self: *ResumedDeliveryGate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) zev.sleepMilliseconds(1);
    }
};

const PendingReplyGate = struct {
    entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn block(ctx: *anyopaque) void {
        const self: *PendingReplyGate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) zev.sleepMilliseconds(1);
    }
};

test "a deferred event cannot be delivered to a replacement session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    const allocator = arena.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = undefined,
        .target = undefined,
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 2 });

    bridge.frontend_mutex.lock();
    const delivered = bridge.deliverDeferredEventLocked(1, "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}", &.{});
    bridge.frontend_mutex.unlock();

    try std.testing.expect(!delivered);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.sent_count);
}

test "an immediate pause remains bound to its owner during a session switch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    bridge.openSession(1);
    var gate = PauseTranslationGate{};
    test_pause_translation_hook_context = &gate;
    test_pause_translation_hook = PauseTranslationGate.block;
    defer {
        test_pause_translation_hook = null;
        test_pause_translation_hook_context = null;
        gate.released.store(true, .release);
    }

    const delivery = struct {
        fn run(bridge_ptr: *Bridge) void {
            bridge_ptr.deliver("{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}");
        }
    };
    const Lifecycle = struct {
        bridge_ptr: *Bridge,
        done: *std.atomic.Value(bool),

        fn run(state: @This()) void {
            state.bridge_ptr.closeSession(1);
            state.bridge_ptr.openSession(2);
            state.done.store(true, .release);
        }
    };

    const delivery_thread = try std.Thread.spawn(.{}, delivery.run, .{&bridge});
    var waited: usize = 0;
    while (!gate.entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(gate.entered.load(.acquire));
    var lifecycle_done = std.atomic.Value(bool).init(false);
    const lifecycle_thread = try std.Thread.spawn(.{}, Lifecycle.run, .{Lifecycle{ .bridge_ptr = &bridge, .done = &lifecycle_done }});
    waited = 0;
    while (!lifecycle_done.load(.acquire) and waited < 100) : (waited += 1) zev.sleepMilliseconds(1);
    gate.released.store(true, .release);
    delivery_thread.join();
    lifecycle_thread.join();
    try std.testing.expectEqual(@as(usize, 1), frontend_record.sent_count);
    try std.testing.expectEqual(@as(transport.SessionId, 1), frontend_record.sent_sessions[0]);
}

test "a resumed event keeps pause cleanup reply and broadcast bound to its owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    bridge.openSession(1);
    try bridge.pending.put(allocator, 41, .{ .session = 1, .client_id = 77, .kind = .resume_like });
    try bridge.deferred_breakpoint_events.append(allocator, .{
        .owner = 1,
        .sequence = 1,
        .is_pause = true,
        .breakpoint_ids = try allocator.dupe(u8, ""),
        .breakpoint_mappings = try allocator.dupe(u8, ""),
        .script_id = try allocator.dupe(u8, ""),
        .script_url = try allocator.dupe(u8, ""),
        .json = try allocator.dupe(u8, "{\"method\":\"Debugger.paused\",\"params\":{}}"),
    });
    bridge.deferred_breakpoint_event_count = 1;

    var gate = ResumedDeliveryGate{};
    test_resumed_delivery_hook_context = &gate;
    test_resumed_delivery_hook = ResumedDeliveryGate.block;
    defer {
        test_resumed_delivery_hook = null;
        test_resumed_delivery_hook_context = null;
        gate.released.store(true, .release);
    }

    const delivery = struct {
        fn run(bridge_ptr: *Bridge) void {
            bridge_ptr.deliver("{\"method\":\"Debugger.resumed\"}");
        }
    };
    const Lifecycle = struct {
        bridge_ptr: *Bridge,
        done: *std.atomic.Value(bool),

        fn run(state: @This()) void {
            state.bridge_ptr.closeSession(1);
            state.bridge_ptr.openSession(2);
            state.done.store(true, .release);
        }
    };

    const delivery_thread = try std.Thread.spawn(.{}, delivery.run, .{&bridge});
    var waited: usize = 0;
    while (!gate.entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(gate.entered.load(.acquire));
    var lifecycle_done = std.atomic.Value(bool).init(false);
    const lifecycle_thread = try std.Thread.spawn(.{}, Lifecycle.run, .{Lifecycle{ .bridge_ptr = &bridge, .done = &lifecycle_done }});
    waited = 0;
    while (!lifecycle_done.load(.acquire) and waited < 100) : (waited += 1) zev.sleepMilliseconds(1);
    const lifecycle_waited_for_owner = !lifecycle_done.load(.acquire);
    gate.released.store(true, .release);
    delivery_thread.join();
    lifecycle_thread.join();

    try std.testing.expect(lifecycle_waited_for_owner);
    try std.testing.expectEqual(@as(usize, 2), frontend_record.sent_count);
    try std.testing.expectEqual(@as(transport.SessionId, 1), frontend_record.sent_sessions[0]);
    try std.testing.expectEqual(@as(transport.SessionId, 1), frontend_record.sent_sessions[1]);
    try std.testing.expectEqual(@as(usize, 0), bridge.deferred_breakpoint_events.items.len);
    try std.testing.expect(bridge.pending.count() == 0);
    try std.testing.expectEqual(@as(transport.SessionId, 2), bridge.sessions.items[0].id);
}

test "a taken disable reply cannot clear events from a replacement session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    bridge.openSession(1);
    try bridge.pending.put(allocator, 41, .{
        .session = 1,
        .client_id = 77,
        .kind = .debugger_disable,
        .disable_generation = 1,
        .disable_cutoff_key = 1,
        .disable_event_cutoff = 0,
    });

    var gate = PendingReplyGate{};
    test_pending_reply_hook_context = &gate;
    test_pending_reply_hook = PendingReplyGate.block;
    defer {
        test_pending_reply_hook = null;
        test_pending_reply_hook_context = null;
        gate.released.store(true, .release);
    }
    const delivery = struct {
        fn run(bridge_ptr: *Bridge) void {
            bridge_ptr.deliver("{\"id\":41,\"result\":{}}");
        }
    };
    const thread = try std.Thread.spawn(.{}, delivery.run, .{&bridge});
    var waited: usize = 0;
    while (!gate.entered.load(.acquire) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    try std.testing.expect(gate.entered.load(.acquire));

    bridge.closeSession(1);
    bridge.openSession(2);
    try bridge.deferred_breakpoint_events.append(allocator, .{
        .owner = 2,
        .sequence = 1,
        .is_pause = true,
        .breakpoint_ids = try allocator.dupe(u8, "bp-new\x00"),
        .breakpoint_mappings = try allocator.dupe(u8, ""),
        .script_id = try allocator.dupe(u8, "8"),
        .script_url = try allocator.dupe(u8, "new.js"),
        .json = try allocator.dupe(u8, "{\"method\":\"Debugger.paused\",\"params\":{\"hitBreakpoints\":[\"bp-new\"]}}"),
    });
    bridge.deferred_breakpoint_event_count = 1;
    gate.released.store(true, .release);
    thread.join();

    try std.testing.expectEqual(@as(usize, 1), bridge.deferred_breakpoint_events.items.len);
    try std.testing.expectEqual(@as(transport.SessionId, 2), bridge.deferred_breakpoint_events.items[0].owner);
}

test "ordinary pause delivery recovers when alias canonicalization runs out of memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 1 });
    const alias = try allocator.dupe(u8, "relay-a");
    try bridge.url_breakpoints.append(allocator, .{
        .key = 1,
        .session = 1,
        .url = try allocator.dupe(u8, "late.js"),
        .is_regex = false,
        .params_json = try allocator.dupe(u8, "{}"),
        .canonical_id = try allocator.dupe(u8, "bp-client"),
        .aliases = .empty,
    });
    try bridge.url_breakpoints.items[0].aliases.append(allocator, alias);
    const raw = "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"Breakpoint\",\"data\":{\"breakpointId\":\"relay-a\"},\"callFrames\":[{\"location\":{\"scriptId\":\"8\",\"lineNumber\":1,\"columnNumber\":0}}],\"hitBreakpoints\":[\"relay-a\"]}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});

    failing.fail_index = failing.alloc_index;
    bridge.deliverEvent(failing.allocator(), parsed.value.object, raw, 1);

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.sent_count);
    try std.testing.expectEqual(@as(usize, 1), relay_record.sent_data);
}

test "ordinary pause parsing out of memory recovers the session owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = failing.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 1 });
    const raw = "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}";

    failing.fail_index = failing.alloc_index;
    bridge.deliver(raw);

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(bridge.recovery != null or frontend_record.closed_count > 0);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.sent_count);
    if (bridge.recovery != null) try std.testing.expectEqual(@as(usize, 1), relay_record.sent_data);
}

test "nested pause text in an evaluate result does not recover the session on parse OOM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = failing.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 1 });
    const raw = "{\"id\":7,\"result\":{\"result\":{\"type\":\"object\",\"value\":{\"method\":\"Debugger.paused\",\"text\":\"{\\\"method\\\":\\\"Debugger.paused\\\"}\"}}}}";
    try std.testing.expect(!looksLikePausedEvent(raw));

    failing.fail_index = failing.alloc_index;
    bridge.deliver(raw);

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(bridge.recovery == null);
    try std.testing.expectEqual(@as(usize, 0), relay_record.sent_data);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.closed_count);
}

test "pause OOM detection decodes top-level strings and rejects nested or truncated JSON" {
    try std.testing.expect(looksLikePausedEvent("{\"\\u006dethod\":\"Debugger.paused\"}"));
    try std.testing.expect(looksLikePausedEvent("{\"method\":\"Debugger.\\u0070aused\"}"));
    try std.testing.expect(!looksLikePausedEvent("{\"result\":{\"method\":\"Debugger.paused\"}}"));
    try std.testing.expect(!looksLikePausedEvent("{\"method\":\"Debugger.paused\""));
    try std.testing.expect(!looksLikePausedEvent("{\"method\":\"Debugger.paused\"} trailing"));
    try std.testing.expect(!looksLikePausedEvent("{\"method\":\"Debugger.paused\",}"));
    try std.testing.expect(!looksLikePausedEvent("{\"method\":\"Debugger.paused\",\"x\":oops}"));
}

test "ordinary pause serialization out of memory recovers the owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var frontend_record = DeferredOwnerTestFrontend{};
    var relay_record = DeferredRecoveryTestRelay{};
    const allocator = arena.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = .{ .ctx = &relay_record, .vtable = &DeferredRecoveryTestRelay.vtable },
        .target = .{
            .application = try allocator.dupe(u8, "PID:1"),
            .application_name = try allocator.dupe(u8, "test"),
            .page = 1,
            .title = try allocator.dupe(u8, "JSContext"),
        },
        .frontend = .{ .ctx = &frontend_record, .vtable = &DeferredOwnerTestFrontend.vtable },
    };
    try bridge.sessions.append(allocator, .{ .id = 1 });
    const raw = "{\"method\":\"Debugger.paused\",\"params\":{\"reason\":\"other\",\"callFrames\":[]}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});

    failing.fail_index = failing.alloc_index;
    bridge.deliverEvent(failing.allocator(), parsed.value.object, raw, 1);

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(bridge.recovery != null);
    try std.testing.expectEqual(@as(usize, 0), frontend_record.sent_count);
    try std.testing.expectEqual(@as(usize, 1), relay_record.sent_data);
}

test "breakpoint id canonicalization propagates allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = arena.allocator();
    var bridge = Bridge{
        .allocator = allocator,
        .relay = undefined,
        .target = undefined,
        .frontend = undefined,
    };
    const canonical = try allocator.dupe(u8, "bp-client");
    const alias = try allocator.dupe(u8, "bp-relay");
    try bridge.url_breakpoints.append(allocator, .{
        .key = 1,
        .session = 1,
        .url = try allocator.dupe(u8, "source.js"),
        .is_regex = false,
        .params_json = try allocator.dupe(u8, "{}"),
        .canonical_id = canonical,
        .aliases = .empty,
    });
    try bridge.url_breakpoints.items[0].aliases.append(allocator, alias);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"method\":\"Debugger.breakpointResolved\",\"params\":{\"breakpointId\":\"bp-relay\"}}", .{});

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, postProcessEvent(&bridge, failing.allocator(), parsed.value.object, ""));
    try std.testing.expect(failing.has_induced_failure);
}
