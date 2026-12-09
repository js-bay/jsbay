//! WIR client lifecycle, wakeup concurrency, and diagnostic formatting tests.

const std = @import("std");
const plist = @import("plist.zig");
const wir = @import("wir.zig");
const client_mod = @import("wir_client.zig");
const diagnostics = @import("wir_diagnostics.zig");
const zev = @import("zev");

test "the trace names the application of a lifecycle notification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const envelope = plist.Value{ .dict = &.{
        .{ .key = "__selector", .value = .{ .string = "_rpc_applicationDisconnected:" } },
        .{ .key = "__argument", .value = .{ .dict = &.{
            .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } },
        } } },
    } };
    const bytes = try plist.encode(allocator, envelope);
    const text = diagnostics.describeFrame(allocator, bytes) orelse return error.MissingDescription;
    try std.testing.expectEqualStrings("_rpc_applicationDisconnected: app=PID:41", text);
}

test "uuid4 has the expected shape" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const id = try client_mod.uuid4(threaded.io(), std.testing.allocator);
    defer std.testing.allocator.free(id);
    try std.testing.expectEqual(@as(usize, 36), id.len);
    try std.testing.expectEqual(@as(u8, '-'), id[8]);
    try std.testing.expectEqual(@as(u8, '-'), id[13]);
    try std.testing.expectEqual(@as(u8, '-'), id[18]);
    try std.testing.expectEqual(@as(u8, '-'), id[23]);
    try std.testing.expectEqual(@as(u8, '4'), id[14]);
}

test "wakeNext is not lost when it races with a newly starting next call" {
    var client = client_mod.Client{
        .allocator = std.testing.allocator,
        .fd = -1,
        .connection_id = &.{},
        .sender_id = &.{},
    };
    defer client.close_wait.deinit();
    defer client.close_wait_mutex.deinit();
    defer client.queue_changed.deinit();
    defer client.queue_mutex.deinit();

    const NextThread = struct {
        client: *client_mod.Client,
        started: *std.atomic.Value(bool),
        returned: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.started.store(true, .release);
            const message = self.client.next(null) catch unreachable;
            self.returned.store(message == null, .release);
        }
    };
    const WakeThread = struct {
        client: *client_mod.Client,
        started: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.started.store(true, .release);
            self.client.wakeNext();
        }
    };

    var next_started = std.atomic.Value(bool).init(false);
    var next_returned = std.atomic.Value(bool).init(false);
    var wake_started = std.atomic.Value(bool).init(false);
    client.queue_mutex.lock();
    const next_thread = std.Thread.spawn(.{}, NextThread.run, .{NextThread{
        .client = &client,
        .started = &next_started,
        .returned = &next_returned,
    }}) catch |err| {
        client.queue_mutex.unlock();
        return err;
    };
    const wake_thread = std.Thread.spawn(.{}, WakeThread.run, .{WakeThread{
        .client = &client,
        .started = &wake_started,
    }}) catch |err| {
        client.queue_mutex.unlock();
        client.wakeNext();
        next_thread.join();
        return err;
    };
    var waited: usize = 0;
    while ((!next_started.load(.acquire) or !wake_started.load(.acquire)) and waited < 2000) : (waited += 1) zev.sleepMilliseconds(1);
    client.queue_mutex.unlock();
    next_thread.join();
    wake_thread.join();

    try std.testing.expect(next_returned.load(.acquire));
}

test "client close interrupts retry wait and send fails closed" {
    var client = client_mod.Client{
        .allocator = std.testing.allocator,
        .fd = -1,
        .connection_id = &.{},
        .sender_id = &.{},
    };
    defer client.close_wait.deinit();
    defer client.close_wait_mutex.deinit();
    defer client.queue_changed.deinit();
    defer client.queue_mutex.deinit();

    const CloseThread = struct {
        client: *client_mod.Client,
        fn run(self: @This()) void {
            zev.sleepMilliseconds(5);
            self.client.close();
        }
    };
    const close_thread = try std.Thread.spawn(.{}, CloseThread.run, .{CloseThread{ .client = &client }});
    const woke_open = client.sleepRetry(5_000);
    close_thread.join();
    try std.testing.expect(!woke_open);
    try std.testing.expectError(error.Closed, client.send("_rpc_reportIdentifier:", .{ .dict = &.{} }));
}

test "WIR diagnostics contain only selector phase and monotonic duration" {
    var buffer: [192]u8 = undefined;
    const line = try diagnostics.formatDiagnostic(&buffer, "_rpc_getConnectedApplications:", "sent", 23);
    try std.testing.expectEqualStrings("[wir-diagnostic] selector=_rpc_getConnectedApplications: phase=sent elapsed_ms=23", line);
    try std.testing.expect(std.mem.indexOf(u8, line, "payload") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "token") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "application") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "url") == null);
}

test "initial inbound diagnostics use safe selector classes and stay silent by default" {
    const previous = wir.diagnostic_enabled;
    defer wir.diagnostic_enabled = previous;
    var buffer: [192]u8 = undefined;

    wir.diagnostic_enabled = false;
    try std.testing.expect(diagnostics.formatInboundDiagnostic(&buffer, "_rpc_applicationSentListing:", false, 7) == null);

    wir.diagnostic_enabled = true;
    const known = diagnostics.formatInboundDiagnostic(&buffer, "_rpc_reportConnectedApplicationList:", true, 12).?;
    try std.testing.expectEqualStrings("[wir-diagnostic] inbound selector=_rpc_reportConnectedApplicationList: has_application_dictionary=yes elapsed_ms=12", known);

    const private_selector = "private-selector app=PID:41 title=secret";
    const unknown = diagnostics.formatInboundDiagnostic(&buffer, private_selector, false, 18).?;
    try std.testing.expectEqualStrings("[wir-diagnostic] inbound selector=other has_application_dictionary=no elapsed_ms=18", unknown);
    try std.testing.expect(std.mem.indexOf(u8, unknown, private_selector) == null);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "PID:41") == null);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "secret") == null);
}

test "startup diagnostics are fixed text, relative, and silent when disabled" {
    const previous_enabled = wir.diagnostic_enabled;
    const previous_epoch = diagnostics.diagnostic_epoch_ms;
    defer {
        wir.diagnostic_enabled = previous_enabled;
        diagnostics.diagnostic_epoch_ms = previous_epoch;
    }
    var buffer: [160]u8 = undefined;

    wir.diagnostic_enabled = false;
    diagnostics.diagnostic_epoch_ms = 100;
    try std.testing.expect(diagnostics.formatStartupDiagnostic(&buffer, .main_entered, 0) == null);

    wir.diagnostic_enabled = true;
    const line = diagnostics.formatStartupDiagnostic(&buffer, .before_relay_connect, 27).?;
    try std.testing.expectEqualStrings("[wir-diagnostic] stage=before_relay_connect elapsed_ms=27", line);
    try std.testing.expect(std.mem.indexOf(u8, line, "path") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "identifier") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "page") == null);
}

test "writeAll returns WriteFailed instead of looping forever on blocking socket SO.SNDTIMEO" {
    const server_raw = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (server_raw < 0) return error.SkipZigTest;
    const server_fd: std.posix.fd_t = @intCast(server_raw);
    defer _ = std.posix.system.close(server_fd);

    var addr = std.mem.zeroes(std.posix.sockaddr.in);
    addr.family = std.posix.AF.INET;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    addr.port = 0;
    try std.testing.expect(std.posix.system.bind(server_fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in)) == 0);
    try std.testing.expect(std.posix.system.listen(server_fd, 1) == 0);

    var bound_addr = std.mem.zeroes(std.posix.sockaddr.in);
    var bound_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    try std.testing.expect(std.posix.system.getsockname(server_fd, @ptrCast(&bound_addr), &bound_len) == 0);

    const client_raw = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    try std.testing.expect(client_raw >= 0);
    const client_fd: std.posix.fd_t = @intCast(client_raw);
    defer _ = std.posix.system.close(client_fd);

    const sndbuf: c_int = 4096;
    _ = std.posix.setsockopt(client_fd, std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&sndbuf)) catch {};
    const short_timeout = std.posix.timeval{ .sec = 0, .usec = 20_000 };
    try std.posix.setsockopt(client_fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&short_timeout));

    try std.testing.expect(std.posix.system.connect(client_fd, @ptrCast(&bound_addr), @sizeOf(std.posix.sockaddr.in)) == 0);
    const accepted_raw = std.posix.system.accept(server_fd, null, null);
    try std.testing.expect(accepted_raw >= 0);
    const accepted_fd: std.posix.fd_t = @intCast(accepted_raw);
    defer _ = std.posix.system.close(accepted_fd);
    _ = std.posix.setsockopt(accepted_fd, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&sndbuf)) catch {};

    var client = client_mod.Client{
        .allocator = std.testing.allocator,
        .fd = client_fd,
        .connection_id = &.{},
        .sender_id = &.{},
    };
    defer client.close_wait.deinit();
    defer client.close_wait_mutex.deinit();
    defer client.queue_changed.deinit();
    defer client.queue_mutex.deinit();

    const payload = try std.testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');
    const started = zev.monotonicMilliseconds();
    try std.testing.expectError(error.WriteFailed, client.writeAll(payload));
    try std.testing.expect(zev.monotonicMilliseconds() - started < 2_000);
}

test "client next preserves parsed selector and nested strings after reader frees frame buffer" {
    const server_raw = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (server_raw < 0) return error.SkipZigTest;
    const server_fd: std.posix.fd_t = @intCast(server_raw);
    defer _ = std.posix.system.close(server_fd);

    var addr = std.mem.zeroes(std.posix.sockaddr.in);
    addr.family = std.posix.AF.INET;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    addr.port = 0;
    try std.testing.expect(std.posix.system.bind(server_fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in)) == 0);
    try std.testing.expect(std.posix.system.listen(server_fd, 1) == 0);

    var bound_addr = std.mem.zeroes(std.posix.sockaddr.in);
    var bound_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    try std.testing.expect(std.posix.system.getsockname(server_fd, @ptrCast(&bound_addr), &bound_len) == 0);

    const client_raw = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    try std.testing.expect(client_raw >= 0);
    const client_fd: std.posix.fd_t = @intCast(client_raw);
    var client_owned = false;
    errdefer if (!client_owned) {
        _ = std.posix.system.close(client_fd);
    };
    try std.testing.expect(std.posix.system.connect(client_fd, @ptrCast(&bound_addr), @sizeOf(std.posix.sockaddr.in)) == 0);

    const accepted_raw = std.posix.system.accept(server_fd, null, null);
    try std.testing.expect(accepted_raw >= 0);
    const accepted_fd: std.posix.fd_t = @intCast(accepted_raw);
    defer _ = std.posix.system.close(accepted_fd);

    const frame_payload = try plist.encode(std.testing.allocator, .{ .dict = &.{
        .{ .key = "__selector", .value = .{ .string = "_rpc_reportConnectedApplicationList:" } },
        .{ .key = "__argument", .value = .{ .dict = &.{
            .{ .key = "WIRApplicationDictionaryKey", .value = .{ .dict = &.{
                .{ .key = "PID:1", .value = .{ .dict = &.{
                    .{ .key = "WIRApplicationNameKey", .value = .{ .string = "jsc-safari-demo" } },
                } } },
            } } },
        } } },
    } });
    defer std.testing.allocator.free(frame_payload);
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(frame_payload.len), .big);
    _ = std.c.send(accepted_fd, &header, 4, 0);
    _ = std.c.send(accepted_fd, frame_payload.ptr, frame_payload.len, 0);

    const client = try std.testing.allocator.create(client_mod.Client);
    errdefer std.testing.allocator.destroy(client);
    const conn_id = try std.testing.allocator.dupe(u8, "conn");
    errdefer std.testing.allocator.free(conn_id);
    const send_id = try std.testing.allocator.dupe(u8, "send");
    errdefer std.testing.allocator.free(send_id);
    client.* = .{
        .allocator = std.testing.allocator,
        .fd = client_fd,
        .connection_id = conn_id,
        .sender_id = send_id,
    };
    client_owned = true;
    defer client.deinit();
    client.reader = try std.Thread.spawn(.{}, client_mod.Client.readerMain, .{client});

    var msg = (try client.next(1_000)).?;
    defer msg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("_rpc_reportConnectedApplicationList:", msg.name);
    const apps = msg.info.get("WIRApplicationDictionaryKey").?;
    try std.testing.expectEqualStrings("jsc-safari-demo", apps.get("PID:1").?.getString("WIRApplicationNameKey").?);
}
