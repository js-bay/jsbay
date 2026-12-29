//! Bind a typed event handler without borrowing the adapter during deferred transport shutdown.
const std = @import("std");
const cdp = @import("cdp_transport");
const inspector = @import("inspector");

/// Takes ownership of the endpoint, including on allocation failure.
pub fn adapt(allocator: std.mem.Allocator, inner: *cdp.TransportInterface, comptime handler: inspector.EventHandler) !*inspector.Transport {
    errdefer inner.deinit();
    const self = try allocator.create(Adapter);
    const table = comptime Adapter.vtable(handler);
    self.* = .{
        .allocator = allocator,
        .inner = inner,
        .transport = .{ .ctx = self, .vtable = &table },
    };
    return &self.transport;
}

const Adapter = struct {
    allocator: std.mem.Allocator,
    inner: *cdp.TransportInterface,
    transport: inspector.Transport,

    fn from(ctx: *anyopaque) *Adapter {
        return @ptrCast(@alignCast(ctx));
    }

    fn vtable(comptime handler: inspector.EventHandler) inspector.Transport.VTable {
        const Events = struct {
            fn start(ctx: *anyopaque, event_ctx: ?*anyopaque, requested: inspector.EventHandler) !void {
                if (requested != handler) return error.UnexpectedEventHandler;
                try from(ctx).inner.start(event_ctx, receive);
            }

            fn receive(ctx: ?*anyopaque, event: cdp.Event) void {
                handler(ctx, .{
                    .kind = switch (event.kind) {
                        .session_opened => .session_opened,
                        .session_closed => .session_closed,
                        .message => .message,
                    },
                    .session_id = event.session_id,
                    .payload = event.payload,
                });
            }
        };
        return .{
            .start = Events.start,
            .deinit = deinit,
            .send_text = sendText,
            .broadcast_text = broadcastText,
            .close_session = closeSession,
            .set_discovery_target = setDiscoveryTarget,
            .bound_port = boundPort,
            .max_message_bytes = maxMessageBytes,
            .max_backlog_bytes = maxBacklogBytes,
            .send_text_tracked = sendTrackedText,
            .set_delivery_observer = setDeliveryObserver,
        };
    }

    fn deinit(ctx: *anyopaque) void {
        const self = from(ctx);
        // Both callbacks use the caller's context directly, even when the endpoint defers its own destruction.
        self.inner.deinit();
        self.allocator.destroy(self);
    }

    fn sendText(ctx: *anyopaque, session: u64, text: []const u8) bool {
        return from(ctx).inner.sendText(session, text);
    }

    fn sendTrackedText(ctx: *anyopaque, session: u64, text: []const u8, token: u64) bool {
        return from(ctx).inner.sendTrackedText(session, text, token);
    }

    fn broadcastText(ctx: *anyopaque, text: []const u8) void {
        from(ctx).inner.broadcastText(text);
    }

    fn closeSession(ctx: *anyopaque, session: u64) void {
        from(ctx).inner.closeSession(session);
    }

    fn setDiscoveryTarget(ctx: *anyopaque, target: inspector.DiscoveryTarget) void {
        from(ctx).inner.setDiscoveryTarget(.{
            .title = target.title,
            .kind = target.kind,
            .url = target.url,
            .id = target.id,
        });
    }

    fn boundPort(ctx: *anyopaque) u16 {
        return from(ctx).inner.boundPort();
    }

    fn maxMessageBytes(ctx: *anyopaque) usize {
        return from(ctx).inner.maxMessageBytes();
    }

    fn maxBacklogBytes(ctx: *anyopaque) usize {
        return from(ctx).inner.maxBacklogBytes();
    }

    fn setDeliveryObserver(ctx: *anyopaque, observer_ctx: ?*anyopaque, observer: ?*const fn (?*anyopaque, u64, u64) void) void {
        from(ctx).inner.setDeliveryObserver(observer_ctx, observer);
    }
};
