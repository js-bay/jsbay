//! Length-prefixed binary plist transport client for the WebKit Inspector Relay.

const std = @import("std");
const builtin = @import("builtin");
const plist = @import("plist.zig");
const diagnostics = @import("wir_diagnostics.zig");
const wir = @import("wir.zig");
const wake_loop = @import("wake_loop");

const Allocator = std.mem.Allocator;

pub const Error = error{
    ConnectFailed,
    SocketFailed,
    WriteFailed,
    ReadFailed,
    FrameTooLarge,
    QueueFull,
    Closed,
    NoTarget,
    DiscoveryTimeout,
    DiscoveryFailed,
    AmbiguousTarget,
} || plist.Error || std.Thread.SpawnError;

pub const max_frame_bytes: usize = 32 * 1024 * 1024;
const max_queued_messages: usize = 4096;
const max_queued_bytes: usize = 64 * 1024 * 1024;
const write_timeout_sec: isize = 2;

pub const Message = struct {
    /// Owned by `arena`.
    name: []const u8,
    info: plist.Value,
    arena: *std.heap.ArenaAllocator,
    payload_bytes: usize = 0,

    pub fn deinit(self: *Message, allocator: Allocator) void {
        self.arena.deinit();
        allocator.destroy(self.arena);
    }
};

pub const Target = struct {
    application: []u8,
    application_name: []u8,
    page: i64,
    title: []u8,

    pub fn deinit(self: *Target, allocator: Allocator) void {
        allocator.free(self.application);
        allocator.free(self.application_name);
        allocator.free(self.title);
    }
};

pub const Client = struct {
    allocator: Allocator,
    fd: std.posix.fd_t,
    connection_id: []u8,
    /// Relay sender registered by `_rpc_forwardSocketSetup`. The target addresses replies to it.
    sender_id: []u8,
    send_mutex: wake_loop.Mutex = .{},
    queue_mutex: wake_loop.Mutex = .{},
    queue_changed: wake_loop.Condition = .init,
    close_wait_mutex: wake_loop.Mutex = .{},
    close_wait: wake_loop.Condition = .init,
    queue: std.ArrayListUnmanaged(Message) = .empty,
    queued_bytes: usize = 0,
    wake_generation: u64 = 0,
    observed_wake_generation: u64 = 0,
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reader: ?std.Thread = null,

    /// Connects to the relay. `path` is a UNIX socket path, or `tcp://host:port` for a relay that an external tunnel exposes on a TCP port.
    pub fn connect(allocator: Allocator, io: std.Io, path: []const u8) Error!*Client {
        const fd = if (std.mem.startsWith(u8, path, "tcp://"))
            try connectTcp(path["tcp://".len..])
        else
            try connectUnix(path);
        if (wir.trace_enabled) std.debug.print("[trace] relay transport connected\n", .{});

        errdefer _ = std.posix.system.close(fd);
        const connection_id = try uuid4(io, allocator);
        errdefer allocator.free(connection_id);
        const sender_id = try uuid4(io, allocator);
        errdefer allocator.free(sender_id);
        const self = try allocator.create(Client);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .fd = fd,
            .connection_id = connection_id,
            .sender_id = sender_id,
        };
        self.reader = std.Thread.spawn(.{}, readerMain, .{self}) catch |err| return err;
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.close();
        if (self.reader) |thread| thread.join();
        self.reader = null;
        self.drain();
        self.queue.deinit(self.allocator);
        self.close_wait.deinit();
        self.close_wait_mutex.deinit();
        self.queue_changed.deinit();
        self.queue_mutex.deinit();
        self.send_mutex.deinit();
        self.allocator.free(self.sender_id);
        self.allocator.free(self.connection_id);
        _ = std.posix.system.close(self.fd);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn close(self: *Client) void {
        if (self.closed.swap(true, .acq_rel)) return;
        _ = std.posix.system.shutdown(self.fd, std.posix.SHUT.RDWR);
        self.queue_mutex.lock();
        self.queue_changed.broadcast();
        self.queue_mutex.unlock();
        self.close_wait_mutex.lock();
        self.close_wait.broadcast();
        self.close_wait_mutex.unlock();
    }

    /// Sends one relay message. The value is copied into the frame before this returns.
    pub fn send(self: *Client, selector: []const u8, info: plist.Value) Error!void {
        if (self.closed.load(.acquire)) return error.Closed;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const envelope = plist.Value{ .dict = &.{
            .{ .key = "__selector", .value = .{ .string = selector } },
            .{ .key = "__argument", .value = info },
        } };
        const bytes = try plist.encode(allocator, envelope);
        if (bytes.len > max_frame_bytes) return error.FrameTooLarge;
        diagnostics.traceFrame("send", selector, bytes);

        self.send_mutex.lock();
        defer self.send_mutex.unlock();
        const frame = try allocator.alloc(u8, bytes.len + 4);
        std.mem.writeInt(u32, frame[0..4], @intCast(bytes.len), .big);
        @memcpy(frame[4..], bytes);
        try self.writeAll(frame);
    }

    /// Waits for the next relay message. A null result means the deadline expired or the client closed.
    pub fn next(self: *Client, timeout_ms: ?u64) Error!?Message {
        self.queue_mutex.lock();
        defer self.queue_mutex.unlock();
        while (self.queue.items.len == 0) {
            if (self.closed.load(.acquire)) return null;
            if (self.wake_generation != self.observed_wake_generation) {
                self.observed_wake_generation = self.wake_generation;
                return null;
            }
            const result = self.queue_changed.waitTimeout(&self.queue_mutex, timeout_ms);
            if (result == .timed_out) return null;
        }
        self.observed_wake_generation = self.wake_generation;
        const message = self.queue.orderedRemove(0);
        self.queued_bytes -|= message.payload_bytes;
        return message;
    }

    /// Interrupts a pending `next` wait so the bridge can recalculate its earliest request deadline.
    pub fn wakeNext(self: *Client) void {
        self.queue_mutex.lock();
        self.wake_generation +%= 1;
        self.queue_changed.broadcast();
        self.queue_mutex.unlock();
    }

    pub fn isClosed(self: *const Client) bool {
        return self.closed.load(.acquire);
    }

    pub fn nowMs(_: *const Client) u64 {
        return wake_loop.monotonicMs();
    }

    pub fn sleepRetry(self: *Client, wait_ms: u64) bool {
        if (self.closed.load(.acquire)) return false;
        self.close_wait_mutex.lock();
        defer self.close_wait_mutex.unlock();
        if (self.closed.load(.acquire)) return false;
        _ = self.close_wait.waitTimeout(&self.close_wait_mutex, wait_ms);
        return !self.closed.load(.acquire);
    }

    pub fn clearDiscoveryFrames(self: *Client) void {
        self.queue_mutex.lock();
        defer self.queue_mutex.unlock();
        var i: usize = 0;
        while (i < self.queue.items.len) {
            const name = self.queue.items[i].name;
            if (std.mem.eql(u8, name, "_rpc_reportConnectedApplicationList:") or std.mem.eql(u8, name, "_rpc_applicationSentListing:")) {
                var removed = self.queue.orderedRemove(i);
                self.queued_bytes -|= removed.payload_bytes;
                removed.deinit(self.allocator);
            } else {
                i += 1;
            }
        }
    }

    pub fn sendData(self: *Client, target: *const Target, data: []const u8) Error!void {
        try self.send("_rpc_forwardSocketData:", .{ .dict = &.{
            .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = self.connection_id } },
            .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = target.application } },
            .{ .key = "WIRPageIdentifierKey", .value = .{ .integer = target.page } },
            .{ .key = "WIRSenderKey", .value = .{ .string = self.sender_id } },
            .{ .key = "WIRSocketDataKey", .value = .{ .data = data } },
        } });
    }

    /// Sends a JSON protocol command on the open relay socket.
    pub fn sendSocketData(self: *Client, target: *const Target, data: []const u8) Error!void {
        try self.sendData(target, data);
    }

    /// Registers this client's frontend sender on `target`.
    pub fn connectFrontend(self: *Client, target: *const Target) Error!void {
        try sendSocketSetup(self, target);
    }

    pub fn sendDidClose(self: *Client, target: *const Target) Error!void {
        try self.sendDidCloseFor(target, self.sender_id);
    }

    pub fn sendDidCloseFor(self: *Client, target: *const Target, sender_id: []const u8) Error!void {
        try self.send("_rpc_forwardDidClose:", .{ .dict = &.{
            .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = self.connection_id } },
            .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = target.application } },
            .{ .key = "WIRPageIdentifierKey", .value = .{ .integer = target.page } },
            .{ .key = "WIRSenderKey", .value = .{ .string = sender_id } },
        } });
    }

    pub fn writeAll(self: *Client, bytes: []const u8) Error!void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (self.closed.load(.acquire)) return error.Closed;
            const written = std.c.send(self.fd, bytes[offset..].ptr, bytes.len - offset, std.posix.MSG.NOSIGNAL);
            if (written < 0) {
                switch (std.posix.errno(written)) {
                    .INTR => continue,
                    .AGAIN => return if (self.closed.load(.acquire)) error.Closed else error.WriteFailed,
                    else => return error.WriteFailed,
                }
            }
            if (written == 0) return error.WriteFailed;
            offset += @intCast(written);
        }
    }

    pub fn readerMain(self: *Client) void {
        while (!self.closed.load(.acquire)) {
            const payload = self.readFrame() catch |err| {
                if (!self.closed.load(.acquire)) {
                    std.log.warn("inspector relay read failed: {s}", .{@errorName(err)});
                }
                self.close();
                return;
            };
            defer self.allocator.free(payload);
            self.enqueue(payload) catch |err| {
                std.log.warn("inspector relay frame rejected: {s}", .{@errorName(err)});
            };
        }
    }

    fn enqueue(self: *Client, payload: []const u8) !void {
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena);
        arena.* = .init(self.allocator);
        errdefer arena.deinit();

        const root = plist.parse(arena.allocator(), payload) catch return error.InvalidPlist;
        const name = switch (root.get("__selector") orelse return error.InvalidPlist) {
            .string => |text| text,
            else => return error.InvalidPlist,
        };
        const info = root.get("__argument") orelse plist.Value{ .dict = &.{} };

        self.queue_mutex.lock();
        defer self.queue_mutex.unlock();
        if (self.closed.load(.acquire)) return error.Closed;
        if (self.queue.items.len >= max_queued_messages or payload.len > max_queued_bytes -| self.queued_bytes) return error.QueueFull;
        try self.queue.append(self.allocator, .{ .name = name, .info = info, .arena = arena, .payload_bytes = payload.len });
        self.queued_bytes += payload.len;
        self.queue_changed.signal();
    }

    fn readFrame(self: *Client) ![]u8 {
        var header: [4]u8 = undefined;
        try self.readExact(&header);
        const length = std.mem.readInt(u32, &header, .big);
        if (length > max_frame_bytes) return error.FrameTooLarge;
        const payload = try self.allocator.alloc(u8, length);
        errdefer self.allocator.free(payload);
        try self.readExact(payload);
        diagnostics.traceFrame("recv", "", payload);
        return payload;
    }

    fn readExact(self: *Client, buffer: []u8) !void {
        var offset: usize = 0;
        while (offset < buffer.len) {
            const count = std.posix.read(self.fd, buffer[offset..]) catch |err| return switch (err) {
                error.WouldBlock => error.WouldBlock,
                else => error.ReadFailed,
            };
            if (count == 0) return error.Closed;
            offset += count;
        }
    }

    fn drain(self: *Client) void {
        self.queue_mutex.lock();
        defer self.queue_mutex.unlock();
        for (self.queue.items) |*message| message.deinit(self.allocator);
        self.queue.clearRetainingCapacity();
        self.queued_bytes = 0;
    }
};

pub fn sendSocketSetup(client: anytype, target: *const Target) Error!void {
    try client.send("_rpc_forwardSocketSetup:", .{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = target.application } },
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
        .{ .key = "WIRSenderKey", .value = .{ .string = client.sender_id } },
        .{ .key = "WIRPageIdentifierKey", .value = .{ .integer = target.page } },
        .{ .key = "WIRMessageDataTypeChunkSupportedKey", .value = .{ .integer = 0 } },
    } });
}

fn configureRelaySocket(fd: std.posix.fd_t) void {
    const send_timeout = std.posix.timeval{ .sec = write_timeout_sec, .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&send_timeout)) catch {};
    if (comptime builtin.os.tag.isDarwin()) {
        const enable: c_int = 1;
        std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, std.mem.asBytes(&enable)) catch {};
    }
}

fn connectUnix(path: []const u8) Error!std.posix.fd_t {
    var address: std.posix.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or path.len >= address.path.len) return error.ConnectFailed;
    const raw = std.posix.system.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    if (raw < 0) return error.SocketFailed;
    const fd: std.posix.fd_t = @intCast(raw);
    errdefer _ = std.posix.system.close(fd);
    configureRelaySocket(fd);

    @memcpy(address.path[0..path.len], path);
    if (std.posix.system.connect(fd, @ptrCast(&address), @sizeOf(std.posix.sockaddr.un)) < 0) return error.ConnectFailed;
    return fd;
}

fn connectTcp(endpoint: []const u8) Error!std.posix.fd_t {
    const colon = std.mem.lastIndexOfScalar(u8, endpoint, ':') orelse return error.ConnectFailed;
    const port = std.fmt.parseInt(u16, endpoint[colon + 1 ..], 10) catch return error.ConnectFailed;
    const octets = parseIp4(endpoint[0..colon]) orelse return error.ConnectFailed;
    const raw = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (raw < 0) return error.SocketFailed;
    const fd: std.posix.fd_t = @intCast(raw);
    errdefer _ = std.posix.system.close(fd);
    configureRelaySocket(fd);
    const address: std.posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast(octets),
    };
    if (std.posix.system.connect(fd, @ptrCast(&address), @sizeOf(std.posix.sockaddr.in)) < 0) return error.ConnectFailed;
    return fd;
}

fn parseIp4(host: []const u8) ?[4]u8 {
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var start: usize = 0;
    for (host, 0..) |byte, index| {
        if (byte != '.') continue;
        if (count == 3) return null;
        octets[count] = std.fmt.parseInt(u8, host[start..index], 10) catch return null;
        count += 1;
        start = index + 1;
    }
    if (count != 3) return null;
    octets[3] = std.fmt.parseInt(u8, host[start..], 10) catch return null;
    return octets;
}

pub fn uuid4(io: std.Io, allocator: Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    return std.fmt.allocPrint(allocator, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
        bytes[0],  bytes[1],  bytes[2],  bytes[3],
        bytes[4],  bytes[5],  bytes[6],  bytes[7],
        bytes[8],  bytes[9],  bytes[10], bytes[11],
        bytes[12], bytes[13], bytes[14], bytes[15],
    });
}
