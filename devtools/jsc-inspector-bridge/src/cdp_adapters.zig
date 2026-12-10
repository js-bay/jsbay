//! Relay and CDP transport interface adapters plus wire disconnect helpers.

const std = @import("std");
const wir = @import("wir.zig");
const plist = @import("plist.zig");
const transport = @import("inspector_transport");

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
pub fn logDrop(reason: []const u8) void {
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
        self.client.sendData(target, json) catch return false;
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
