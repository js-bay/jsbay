const std = @import("std");
const testing = std.testing;
const cdp = @import("cdp_transport");
const engine = @import("../engine.zig");
const helpers = @import("test_helpers.zig");
const inspector = @import("../inspector/root.zig");
const adapt = @import("../inspector/transport_adapter.zig").adapt;

const Probe = struct {
    interface: cdp.TransportInterface = undefined,
    fail_start: bool = false,
    shutdowns: usize = 0,
    event_ctx: ?*anyopaque = null,
    handler: cdp.EventHandler = undefined,
    observer_ctx: ?*anyopaque = null,
    observer: ?*const fn (?*anyopaque, u64, u64) void = null,
    target: cdp.DiscoveryTarget = undefined,
    transport: *inspector.Transport = undefined,
    received: ?inspector.Event = null,
    delivered: ?u64 = null,

    fn from(ctx: *anyopaque) *Probe {
        return @ptrCast(@alignCast(ctx));
    }

    fn receive(ctx: ?*anyopaque, event: inspector.Event) void {
        const self = from(ctx.?);
        self.received = event;
        self.transport.deinit();
    }

    fn observe(ctx: ?*anyopaque, session: u64, token: u64) void {
        const self = from(ctx.?);
        if (session == 7) self.delivered = token;
    }

    fn start(ctx: *anyopaque, event_ctx: ?*anyopaque, handler: cdp.EventHandler) !void {
        const self = from(ctx);
        self.event_ctx = event_ctx;
        self.handler = handler;
        if (self.fail_start) return error.StartFailed;
    }

    fn deinit(ctx: *anyopaque) void {
        from(ctx).shutdowns += 1;
    }

    fn send(_: *anyopaque, _: u64, _: []const u8) bool {
        return true;
    }

    fn tracked(ctx: *anyopaque, session: u64, text: []const u8, token: u64) bool {
        const self = from(ctx);
        if (!std.mem.eql(u8, text, "reply")) return false;
        self.observer.?(self.observer_ctx, session, token);
        return true;
    }

    fn setObserver(ctx: *anyopaque, observer_ctx: ?*anyopaque, observer: ?*const fn (?*anyopaque, u64, u64) void) void {
        const self = from(ctx);
        self.observer_ctx = observer_ctx;
        self.observer = observer;
    }

    fn setTarget(ctx: *anyopaque, target: cdp.DiscoveryTarget) void {
        from(ctx).target = target;
    }

    const vtable: cdp.TransportInterface.VTable = .{
        .start = start,
        .deinit = deinit,
        .send_text = send,
        .broadcast_text = struct {
            fn broadcast(_: *anyopaque, _: []const u8) void {}
        }.broadcast,
        .close_session = struct {
            fn close(_: *anyopaque, _: u64) void {}
        }.close,
        .set_discovery_target = setTarget,
        .bound_port = struct {
            fn port(_: *anyopaque) u16 {
                return 9321;
            }
        }.port,
        .send_text_tracked = tracked,
        .set_delivery_observer = setObserver,
    };

    fn attach(self: *Probe) !*inspector.Transport {
        self.interface = .{ .ctx = self, .vtable = &vtable };
        self.transport = try adapt(testing.allocator, &self.interface, receive);
        return self.transport;
    }
};

test "cdp adapter releases a partially started transport exactly once" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    var probe: Probe = .{ .fail_start = true };
    probe.interface = .{ .ctx = &probe, .vtable = &Probe.vtable };
    const transport = try adapt(testing.allocator, &probe.interface, inspector.dispatcher.transportEventHandler);
    try testing.expectError(error.TransportStartFailed, inspector.startWithTransport(id, transport, .{}));
    try testing.expectEqual(1, probe.shutdowns);
}

test "cdp adapter rejects unsupported tracking without sending an untracked frame" {
    var probe: Probe = .{};
    var table = Probe.vtable;
    table.send_text_tracked = null;
    table.set_delivery_observer = null;
    probe.interface = .{ .ctx = &probe, .vtable = &table };
    const transport = try adapt(testing.allocator, &probe.interface, Probe.receive);
    defer transport.deinit();
    try testing.expect(!transport.sendTrackedText(7, "reply", 42));
    try testing.expect(transport.sendTrackedText(7, "reply", 0));
}

test "cdp adapter consumes the endpoint on allocation failure" {
    var probe: Probe = .{};
    probe.interface = .{ .ctx = &probe, .vtable = &Probe.vtable };
    try testing.expectError(error.OutOfMemory, adapt(testing.failing_allocator, &probe.interface, Probe.receive));
    try testing.expectEqual(1, probe.shutdowns);
}

test "cdp adapter forwards discovery and tracked delivery and permits shutdown inside an event" {
    var probe: Probe = .{};
    const transport = try probe.attach();
    var owned = true;
    defer if (owned) transport.deinit();
    transport.setDiscoveryTarget(.{ .title = "title", .kind = "page", .url = "url", .id = "id" });
    try testing.expectEqualStrings("title", probe.target.title);
    try testing.expectEqualStrings("page", probe.target.kind);
    try testing.expectEqualStrings("url", probe.target.url);
    try testing.expectEqualStrings("id", probe.target.id);
    try testing.expectEqual(9321, transport.boundPort());
    transport.setDeliveryObserver(&probe, Probe.observe);
    try transport.start(&probe, Probe.receive);
    try testing.expect(transport.sendTrackedText(7, "reply", 42));
    try testing.expectEqual(42, probe.delivered.?);
    transport.setDeliveryObserver(null, null);
    try testing.expect(probe.observer == null);
    owned = false;
    probe.handler(probe.event_ctx, .{ .kind = .message, .session_id = 7, .payload = "request" });
    try testing.expectEqual(1, probe.shutdowns);
    try testing.expectEqual(.message, probe.received.?.kind);
    try testing.expectEqual(7, probe.received.?.session_id);
    try testing.expectEqualStrings("request", probe.received.?.payload);
}
