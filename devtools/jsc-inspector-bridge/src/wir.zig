//! WebKit Inspector Relay client.
//!
//! The relay sends length-prefixed binary plists: a four-byte big-endian payload length followed by a plist dictionary with `messageName` and `userInfo`. Protocol JSON travels inside the `data` value under `WIRSocketDataKey`. This client only owns the transport, discovery, and attach handshake; CDP translation lives above it.

const std = @import("std");
const plist = @import("plist.zig");
const zev = @import("zev");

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

const max_frame_bytes: usize = 32 * 1024 * 1024;
const max_queued_messages: usize = 4096;
const max_queued_bytes: usize = 64 * 1024 * 1024;
const connected_apps_retry_interval_ms: u64 = 1_000;

/// Enables frame dumps on stderr for transport diagnosis.
pub var trace_enabled = false;
/// Emits selector/phase/timing metadata without relay payloads.
pub var diagnostic_enabled = false;
var diagnostic_epoch_ms: ?u64 = null;

pub const StartupDiagnosticStage = enum {
    main_entered,
    before_relay_connect,
    relay_connected,
    relay_connect_failed,
    before_report_identifier,
};

fn startupStageName(stage: StartupDiagnosticStage) []const u8 {
    return switch (stage) {
        .main_entered => "main_entered",
        .before_relay_connect => "before_relay_connect",
        .relay_connected => "relay_connected",
        .relay_connect_failed => "relay_connect_failed",
        .before_report_identifier => "before_report_identifier",
    };
}

fn formatStartupDiagnostic(buffer: []u8, stage: StartupDiagnosticStage, elapsed_ms: u64) ?[]const u8 {
    if (!diagnostic_enabled) return null;
    return std.fmt.bufPrint(buffer, "[wir-diagnostic] stage={s} elapsed_ms={d}", .{ startupStageName(stage), elapsed_ms }) catch null;
}

pub fn beginDiagnostics(started_at: u64) void {
    diagnostic_epoch_ms = started_at;
}

pub fn diagnosticStartup(stage: StartupDiagnosticStage) void {
    if (!diagnostic_enabled) return;
    const started_at = diagnostic_epoch_ms orelse return;
    const now = zev.monotonicMilliseconds();
    const elapsed = if (now >= started_at) now - started_at else 0;
    var buffer: [160]u8 = undefined;
    const line = formatStartupDiagnostic(&buffer, stage, elapsed) orelse return;
    std.debug.print("{s}\n", .{line});
}

fn formatDiagnostic(buffer: []u8, selector: []const u8, phase: []const u8, elapsed_ms: u64) ![]const u8 {
    return try std.fmt.bufPrint(buffer, "[wir-diagnostic] selector={s} phase={s} elapsed_ms={d}", .{ selector, phase, elapsed_ms });
}

fn diagnostic(selector: []const u8, phase: []const u8, started_at: u64) void {
    if (!diagnostic_enabled) return;
    var buffer: [192]u8 = undefined;
    const now = zev.monotonicMilliseconds();
    const elapsed = if (now >= started_at) now - started_at else 0;
    const line = formatDiagnostic(&buffer, selector, phase, elapsed) catch return;
    std.debug.print("{s}\n", .{line});
}

fn safeInboundSelector(selector: []const u8) []const u8 {
    const known = [_][]const u8{
        "_rpc_reportConnectedApplicationList:",
        "_rpc_applicationSentListing:",
        "_rpc_applicationConnected:",
        "_rpc_applicationDisconnected:",
    };
    for (known) |name| {
        if (std.mem.eql(u8, selector, name)) return name;
    }
    return "other";
}

fn formatInboundDiagnostic(buffer: []u8, selector: []const u8, has_application_dictionary: bool, elapsed_ms: u64) ?[]const u8 {
    if (!diagnostic_enabled) return null;
    return std.fmt.bufPrint(buffer, "[wir-diagnostic] inbound selector={s} has_application_dictionary={s} elapsed_ms={d}", .{
        safeInboundSelector(selector),
        if (has_application_dictionary) "yes" else "no",
        elapsed_ms,
    }) catch null;
}

fn diagnosticInbound(message: *const Message, started_at: u64) void {
    if (!diagnostic_enabled) return;
    var buffer: [192]u8 = undefined;
    const now = zev.monotonicMilliseconds();
    const elapsed = if (now >= started_at) now - started_at else 0;
    const has_application_dictionary = message.info.get("WIRApplicationDictionaryKey") != null;
    const line = formatInboundDiagnostic(&buffer, message.name, has_application_dictionary, elapsed) orelse return;
    std.debug.print("{s}\n", .{line});
}

const sockaddr_un = extern struct {
    len: u8 = 0,
    family: u8 = 0,
    path: [104]u8 = @splat(0),
};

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
    send_mutex: zev.Mutex = .{},
    queue_mutex: zev.Mutex = .{},
    queue_changed: zev.Condition = .init,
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
        if (trace_enabled) std.debug.print("[trace] relay transport connected\n", .{});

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
    }

    /// Sends one relay message. The value is copied into the frame before this returns.
    pub fn send(self: *Client, selector: []const u8, info: plist.Value) Error!void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const envelope = plist.Value{ .dict = &.{
            .{ .key = "__selector", .value = .{ .string = selector } },
            .{ .key = "__argument", .value = info },
        } };
        const bytes = try plist.encode(allocator, envelope);
        if (bytes.len > max_frame_bytes) return error.FrameTooLarge;
        traceFrame("send", selector, bytes);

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
        if (self.wake_generation == 0) self.wake_generation = 1;
        self.queue_changed.broadcast();
        self.queue_mutex.unlock();
    }

    /// Returns true once the relay socket closed or the owner shut the client down.
    pub fn isClosed(self: *Client) bool {
        return self.closed.load(.acquire);
    }

    pub fn sendSocketData(self: *Client, target: *const Target, json: []const u8) Error!void {
        try self.sendData(target, self.sender_id, json);
    }

    pub fn sendData(self: *Client, target: *const Target, sender_id: []const u8, json: []const u8) Error!void {
        try self.send("_rpc_forwardSocketData:", .{ .dict = &.{
            .{ .key = "WIRSocketDataKey", .value = .{ .data = json } },
            .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = self.connection_id } },
            .{ .key = "WIRSenderKey", .value = .{ .string = sender_id } },
            .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = target.application } },
            .{ .key = "WIRPageIdentifierKey", .value = .{ .integer = target.page } },
        } });
    }

    /// Registers this client as a frontend sender for the target. `_rpc_forwardDidClose` removes the sender again.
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

    fn writeAll(self: *Client, bytes: []const u8) Error!void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const written = std.c.send(self.fd, bytes[offset..].ptr, bytes.len - offset, std.posix.MSG.NOSIGNAL);
            if (written < 0) {
                return switch (std.posix.errno(written)) {
                    .INTR => continue,
                    else => error.WriteFailed,
                };
            }
            if (written == 0) return error.WriteFailed;
            offset += @intCast(written);
        }
    }

    fn readerMain(self: *Client) void {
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
        traceFrame("recv", "", payload);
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

fn traceFrame(direction: []const u8, label: []const u8, bytes: []const u8) void {
    if (!trace_enabled) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    if (describeFrame(arena.allocator(), bytes)) |text| {
        std.debug.print("[trace] {s} {s} {d} bytes {s}\n", .{ direction, label, bytes.len, text });
        return;
    }
    const limit = @min(bytes.len, 48);
    std.debug.print("[trace] {s} {s} {d} bytes ", .{ direction, label, bytes.len });
    for (bytes[0..limit]) |byte| std.debug.print("{x:0>2}", .{byte});
    std.debug.print("\n", .{});
}

fn sendSocketSetup(client: anytype, target: *const Target) Error!void {
    try client.send("_rpc_forwardSocketSetup:", .{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = target.application } },
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
        .{ .key = "WIRSenderKey", .value = .{ .string = client.sender_id } },
        .{ .key = "WIRPageIdentifierKey", .value = .{ .integer = target.page } },
        .{ .key = "WIRMessageDataTypeChunkSupportedKey", .value = .{ .integer = 0 } },
    } });
}

/// Renders the inspector payload a relay frame carries, so `--trace` shows the commands and events themselves instead of plist bytes.
fn describeFrame(allocator: Allocator, bytes: []const u8) ?[]const u8 {
    const value = plist.parse(allocator, bytes) catch return null;
    const argument = value.get("__argument") orelse value;
    if (argument.get("WIRMessageDataKey") orelse argument.get("WIRSocketDataKey")) |payload| {
        const text = switch (payload) {
            .data => |data| data,
            .string => |string| string,
            else => return null,
        };
        return text[0..@min(text.len, 400)];
    }
    const selector = value.get("__selector") orelse argument.get("__selector") orelse return null;
    const name = switch (selector) {
        .string => |text| text,
        else => return null,
    };
    // Lifecycle notifications are told apart by application, so the identifier belongs in the trace.
    const identifier = switch (argument.get("WIRApplicationIdentifierKey") orelse return name) {
        .string => |text| text,
        .integer => |number| return std.fmt.allocPrint(allocator, "{s} app={d}", .{ name, number }) catch name,
        else => return name,
    };
    return std.fmt.allocPrint(allocator, "{s} app={s}", .{ name, identifier }) catch name;
}

fn connectUnix(path: []const u8) Error!std.posix.fd_t {
    if (path.len == 0 or path.len >= 104) return error.ConnectFailed;
    const raw = std.posix.system.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    if (raw < 0) return error.SocketFailed;
    const fd: std.posix.fd_t = @intCast(raw);
    errdefer _ = std.posix.system.close(fd);

    var address = sockaddr_un{};
    address.len = @intCast(@sizeOf(sockaddr_un));
    address.family = @intCast(std.posix.AF.UNIX);
    @memcpy(address.path[0..path.len], path);
    if (std.posix.system.connect(fd, @ptrCast(&address), @sizeOf(sockaddr_un)) < 0) return error.ConnectFailed;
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

const ApplicationCandidate = struct { id: []u8, name: []u8 };

/// Runs the relay handshake and attaches to one JavaScript target.
///
/// Several processes can register the same application name, for example after a previous demo has not exited. Candidates are tried newest PID first and only an application that reports a JavaScript target is selected.
pub fn attach(client: *Client, application_name: ?[]const u8, target_name: ?[]const u8, timeout_ms: u64) Error!Target {
    return attachWith(client, application_name, target_name, timeout_ms);
}

fn attachWith(client: anytype, application_name: ?[]const u8, target_name: ?[]const u8, timeout_ms: u64) Error!Target {
    try client.send("_rpc_reportIdentifier:", .{ .dict = &.{
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
    } });
    try client.send("_rpc_getConnectedApplications:", .{ .dict = &.{
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
    } });

    const deadline = zev.monotonicMilliseconds() + timeout_ms;
    const Candidate = ApplicationCandidate;
    var candidates: std.ArrayListUnmanaged(Candidate) = .empty;
    defer {
        for (candidates.items) |candidate| {
            client.allocator.free(candidate.id);
            client.allocator.free(candidate.name);
        }
        candidates.deinit(client.allocator);
    }

    while (candidates.items.len == 0) {
        if (zev.monotonicMilliseconds() >= deadline) return error.DiscoveryTimeout;
        var message = (try client.next(remaining(deadline))) orelse return error.DiscoveryTimeout;
        defer message.deinit(client.allocator);
        try collectApplications(client.allocator, &candidates, message.info, application_name);
    }
    std.sort.pdq(Candidate, candidates.items, {}, struct {
        fn newerFirst(_: void, a: Candidate, b: Candidate) bool {
            return processId(a.id) > processId(b.id);
        }
    }.newerFirst);

    for (candidates.items) |candidate| {
        try client.send("_rpc_forwardGetListing:", .{ .dict = &.{
            .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
            .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = candidate.id } },
        } });
        const candidate_deadline = @min(deadline, zev.monotonicMilliseconds() + 1500);
        const found = (try waitForPage(client, candidate.id, target_name, candidate_deadline)) orelse continue;
        errdefer client.allocator.free(found.title);
        const target_application = try client.allocator.dupe(u8, candidate.id);
        errdefer client.allocator.free(target_application);
        const target_application_name = try client.allocator.dupe(u8, candidate.name);
        errdefer client.allocator.free(target_application_name);
        const target = Target{
            .application = target_application,
            .application_name = target_application_name,
            .page = found.page,
            .title = found.title,
        };
        try client.connectFrontend(&target);
        return target;
    }
    return error.DiscoveryFailed;
}

/// Attaches only when the exact application and JavaScript context name identify one target.
/// Unlike `attach`, this waits for the connected-application snapshot and every matching app listing.
pub fn attachStrict(client: *Client, application_name: []const u8, target_name: []const u8, timeout_ms: u64) Error!Target {
    return attachStrictWith(client, application_name, target_name, timeout_ms);
}

/// Finds one exact application and JavaScript context without registering a frontend sender.
pub fn discoverStrict(client: *Client, application_name: []const u8, target_name: []const u8, timeout_ms: u64) Error!Target {
    return discoverStrictWithRetryInterval(client, application_name, target_name, timeout_ms, connected_apps_retry_interval_ms);
}

fn requestConnectedApplications(client: anytype) Error!void {
    try client.send("_rpc_getConnectedApplications:", .{ .dict = &.{
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
    } });
}

fn attachStrictWith(client: anytype, application_name: []const u8, target_name: []const u8, timeout_ms: u64) Error!Target {
    return attachStrictWithRetryInterval(client, application_name, target_name, timeout_ms, connected_apps_retry_interval_ms);
}

fn attachStrictWithRetryInterval(client: anytype, application_name: []const u8, target_name: []const u8, timeout_ms: u64, retry_interval_ms: u64) Error!Target {
    var target = try discoverStrictWithRetryInterval(client, application_name, target_name, timeout_ms, retry_interval_ms);
    errdefer target.deinit(client.allocator);
    try client.connectFrontend(&target);
    return target;
}

fn discoverStrictWithRetryInterval(client: anytype, application_name: []const u8, target_name: []const u8, timeout_ms: u64, retry_interval_ms: u64) Error!Target {
    if (application_name.len == 0 or target_name.len == 0) return error.DiscoveryFailed;
    const diagnostic_started = zev.monotonicMilliseconds();
    diagnosticStartup(.before_report_identifier);
    try client.send("_rpc_reportIdentifier:", .{ .dict = &.{
        .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
    } });
    diagnostic("_rpc_reportIdentifier:", "sent", diagnostic_started);
    const deadline = zev.monotonicMilliseconds() + timeout_ms;
    const snapshot_started = zev.monotonicMilliseconds();
    var saw_complete_snapshot = false;
    var initial: ?StrictSelection = null;
    var applications: std.ArrayListUnmanaged(ApplicationCandidate) = .empty;
    defer {
        for (applications.items) |candidate| {
            client.allocator.free(candidate.id);
            client.allocator.free(candidate.name);
        }
        applications.deinit(client.allocator);
    }
    while (initial == null) {
        const selection: ?StrictSelection = blk: {
            var app_snapshot = (try requestApplicationSnapshotWithRetry(client, deadline, snapshot_started, retry_interval_ms)) orelse {
                return if (saw_complete_snapshot) error.NoTarget else error.DiscoveryTimeout;
            };
            defer app_snapshot.deinit(client.allocator);
            saw_complete_snapshot = true;
            diagnostic("_rpc_reportConnectedApplicationList:", "received", snapshot_started);

            for (applications.items) |candidate| {
                client.allocator.free(candidate.id);
                client.allocator.free(candidate.name);
            }
            applications.clearRetainingCapacity();

            try collectApplications(client.allocator, &applications, app_snapshot.info, application_name);
            if (applications.items.len == 0) break :blk null;
            break :blk try scanStrictTargets(client, applications.items, target_name, deadline);
        };
        if (selection) |found| {
            initial = found;
        } else if (!waitForDiscoveryRetry(client, deadline, retry_interval_ms)) {
            return error.NoTarget;
        }
    }
    const first = initial.?;

    try requestConnectedApplications(client);
    var refreshed_snapshot = (try waitForApplicationSnapshot(client, deadline)) orelse return error.DiscoveryTimeout;
    defer refreshed_snapshot.deinit(client.allocator);
    if (!try sameApplications(client.allocator, refreshed_snapshot.info, applications.items, application_name)) return error.DiscoveryFailed;

    const refreshed = (try scanStrictTargets(client, applications.items, target_name, deadline)) orelse return error.DiscoveryFailed;
    if (!sameTarget(first, refreshed)) return error.DiscoveryFailed;

    try requestConnectedApplications(client);
    var final_snapshot = (try waitForApplicationSnapshot(client, deadline)) orelse return error.DiscoveryTimeout;
    defer final_snapshot.deinit(client.allocator);
    if (!try sameApplications(client.allocator, final_snapshot.info, applications.items, application_name)) return error.DiscoveryFailed;

    const found = first;
    var application: ?[]u8 = try client.allocator.dupe(u8, found.app.id);
    errdefer if (application) |value| client.allocator.free(value);
    var application_name_copy: ?[]u8 = try client.allocator.dupe(u8, found.app.name);
    errdefer if (application_name_copy) |value| client.allocator.free(value);
    const target = Target{
        .application = application.?,
        .application_name = application_name_copy.?,
        .page = found.page,
        .title = try client.allocator.dupe(u8, target_name),
    };
    application = null;
    application_name_copy = null;
    return target;
}

fn collectApplications(allocator: Allocator, candidates: *std.ArrayListUnmanaged(ApplicationCandidate), info: plist.Value, wanted: ?[]const u8) Error!void {
    const dictionary = info.get("WIRApplicationDictionaryKey") orelse return;
    const entries = switch (dictionary) {
        .dict => |items| items,
        else => return,
    };
    for (entries) |entry| {
        const name = entry.value.getString("WIRApplicationNameKey") orelse continue;
        if (trace_enabled) std.debug.print("[trace] relay application id={s} name={s}\n", .{ entry.key, name });
        if (wanted) |match| {
            if (!std.mem.eql(u8, name, match)) continue;
        }
        const id = try allocator.dupe(u8, entry.key);
        errdefer allocator.free(id);
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        try candidates.append(allocator, .{ .id = id, .name = name_copy });
    }
}

fn isCompleteApplicationSnapshot(info: plist.Value) bool {
    const dictionary = info.get("WIRApplicationDictionaryKey") orelse return false;
    const entries = switch (dictionary) {
        .dict => |items| items,
        else => return false,
    };
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.value.getString("WIRApplicationIdentifierKey") orelse "", entry.key)) return false;
        if (entry.value.getString("WIRApplicationNameKey") == null) return false;
    }
    return true;
}

const StrictSelection = struct { app: ApplicationCandidate, page: i64 };

fn scanStrictTargets(client: anytype, applications: []const ApplicationCandidate, target_name: []const u8, deadline: u64) Error!?StrictSelection {
    var selected: ?StrictSelection = null;
    for (applications) |candidate| {
        try client.send("_rpc_forwardGetListing:", .{ .dict = &.{
            .{ .key = "WIRConnectionIdentifierKey", .value = .{ .string = client.connection_id } },
            .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = candidate.id } },
        } });
        var listing = (try waitForListing(client, candidate.id, deadline)) orelse return error.DiscoveryTimeout;
        defer listing.deinit(client.allocator);
        if (try findUniquePage(listing.info, candidate.id, target_name)) |page| {
            if (selected != null) return error.AmbiguousTarget;
            selected = .{ .app = candidate, .page = page.page };
        }
    }
    return selected;
}

fn sameTarget(left: StrictSelection, right: StrictSelection) bool {
    return left.page == right.page and
        std.mem.eql(u8, left.app.id, right.app.id) and
        std.mem.eql(u8, left.app.name, right.app.name);
}

fn sameApplications(allocator: Allocator, info: plist.Value, expected: []const ApplicationCandidate, wanted: []const u8) Error!bool {
    if (!isCompleteApplicationSnapshot(info)) return false;
    var actual: std.ArrayListUnmanaged(ApplicationCandidate) = .empty;
    defer {
        for (actual.items) |candidate| {
            allocator.free(candidate.id);
            allocator.free(candidate.name);
        }
        actual.deinit(allocator);
    }
    try collectApplications(allocator, &actual, info, wanted);
    if (actual.items.len != expected.len) return false;
    for (expected) |candidate| {
        var found = false;
        for (actual.items) |item| {
            if (std.mem.eql(u8, candidate.id, item.id) and std.mem.eql(u8, candidate.name, item.name)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

fn waitForPage(client: anytype, application: []const u8, target_name: ?[]const u8, deadline: u64) Error!?struct { page: i64, title: []u8 } {
    while (true) {
        if (zev.monotonicMilliseconds() >= deadline) return null;
        var message = (try client.next(remaining(deadline))) orelse return null;
        defer message.deinit(client.allocator);
        if (findPage(message.info, application, target_name)) |found| {
            return .{ .page = found.page, .title = try client.allocator.dupe(u8, found.title) };
        }
    }
}

fn waitForListing(client: anytype, application: []const u8, deadline: u64) Error!?Message {
    while (true) {
        if (zev.monotonicMilliseconds() >= deadline) return null;
        var message = (try client.next(remaining(deadline))) orelse return null;
        if (!std.mem.eql(u8, message.name, "_rpc_applicationSentListing:")) {
            message.deinit(client.allocator);
            continue;
        }
        const listed_application = message.info.getString("WIRApplicationIdentifierKey") orelse {
            message.deinit(client.allocator);
            return error.DiscoveryFailed;
        };
        if (!std.mem.eql(u8, listed_application, application)) {
            if (isCompleteApplicationListing(message.info)) {
                message.deinit(client.allocator);
                continue;
            }
            message.deinit(client.allocator);
            return error.DiscoveryFailed;
        }
        return message;
    }
}

fn isCompleteApplicationListing(info: plist.Value) bool {
    const application = info.getString("WIRApplicationIdentifierKey") orelse return false;
    if (application.len == 0) return false;
    const listing = info.get("WIRListingKey") orelse return false;
    const entries = switch (listing) {
        .dict => |items| items,
        else => return false,
    };
    for (entries) |entry| {
        const kind = entry.value.getString("WIRTypeKey") orelse return false;
        if (!std.mem.eql(u8, kind, "WIRTypeJavaScript")) continue;
        if (entry.value.getString("WIRTitleKey") == null) return false;
        const page = std.fmt.parseInt(i64, entry.key, 10) catch return false;
        if (page < 0) return false;
    }
    return true;
}

fn waitForApplicationSnapshot(client: anytype, deadline: u64) Error!?Message {
    return waitForApplicationSnapshotWithDiagnostic(client, deadline, null);
}

fn waitForInitialApplicationSnapshot(client: anytype, deadline: u64, diagnostic_started: u64) Error!?Message {
    return waitForApplicationSnapshotWithDiagnostic(client, deadline, diagnostic_started);
}

fn waitForApplicationSnapshotWithDiagnostic(client: anytype, deadline: u64, diagnostic_started: ?u64) Error!?Message {
    while (true) {
        if (zev.monotonicMilliseconds() >= deadline) return null;
        var message = (try client.next(remaining(deadline))) orelse return null;
        if (diagnostic_started) |started_at| diagnosticInbound(&message, started_at);
        if (!std.mem.eql(u8, message.name, "_rpc_reportConnectedApplicationList:")) {
            message.deinit(client.allocator);
            continue;
        }
        if (!isCompleteApplicationSnapshot(message.info)) {
            message.deinit(client.allocator);
            return error.DiscoveryFailed;
        }
        return message;
    }
}

fn requestApplicationSnapshotWithRetry(client: anytype, deadline: u64, diagnostic_started: u64, retry_interval_ms: u64) Error!?Message {
    while (true) {
        if (client.isClosed()) return null;
        if (zev.monotonicMilliseconds() >= deadline) return null;
        try requestConnectedApplications(client);
        diagnostic("_rpc_getConnectedApplications:", "sent", diagnostic_started);
        const now = zev.monotonicMilliseconds();
        if (now >= deadline) return null;
        const poll_deadline = @min(deadline, now + retry_interval_ms);
        if (try waitForInitialApplicationSnapshot(client, poll_deadline, diagnostic_started)) |snapshot| return snapshot;
        if (zev.monotonicMilliseconds() >= deadline or client.isClosed()) return null;
    }
}

fn waitForDiscoveryRetry(client: anytype, deadline: u64, retry_interval_ms: u64) bool {
    if (client.isClosed()) return false;
    const now = zev.monotonicMilliseconds();
    if (now >= deadline) return false;
    const wait_ms = @min(@max(retry_interval_ms, 1), deadline - now);
    zev.sleepMilliseconds(@intCast(wait_ms));
    return !client.isClosed() and zev.monotonicMilliseconds() < deadline;
}

fn processId(identifier: []const u8) u64 {
    if (!std.mem.startsWith(u8, identifier, "PID:")) return 0;
    return std.fmt.parseInt(u64, identifier[4..], 10) catch 0;
}

fn remaining(deadline: u64) ?u64 {
    const now = zev.monotonicMilliseconds();
    if (now >= deadline) return 1;
    return deadline - now;
}

const Application = struct { id: []const u8, name: []const u8 };
const Page = struct { page: i64, title: []const u8 };

fn findApplication(info: plist.Value, wanted: ?[]const u8) ?Application {
    if (info.get("WIRApplicationDictionaryKey")) |dictionary| {
        switch (dictionary) {
            .dict => |entries| for (entries) |entry| {
                const name = entry.value.getString("WIRApplicationNameKey") orelse continue;
                if (wanted == null or std.mem.eql(u8, name, wanted.?)) return .{ .id = entry.key, .name = name };
            },
            else => {},
        }
    }
    if (info.getString("WIRApplicationIdentifierKey")) |id| {
        const name = info.getString("WIRApplicationNameKey") orelse return null;
        if (wanted == null or std.mem.eql(u8, name, wanted.?)) return .{ .id = id, .name = name };
    }
    return null;
}

fn findPage(info: plist.Value, application: []const u8, wanted: ?[]const u8) ?Page {
    const listing = info.get("WIRListingKey") orelse return null;
    if (info.getString("WIRApplicationIdentifierKey")) |listed| {
        if (!std.mem.eql(u8, listed, application)) return null;
    }
    switch (listing) {
        .dict => |entries| for (entries) |entry| {
            const title = entry.value.getString("WIRTitleKey") orelse "";
            const kind = entry.value.getString("WIRTypeKey") orelse "";
            if (!std.mem.eql(u8, kind, "WIRTypeJavaScript")) continue;
            if (wanted != null and !std.mem.eql(u8, title, wanted.?)) continue;
            const page = std.fmt.parseInt(i64, entry.key, 10) catch continue;
            return .{ .page = page, .title = title };
        },
        else => {},
    }
    return null;
}

fn findUniquePage(info: plist.Value, application: []const u8, wanted: []const u8) Error!?Page {
    if (!std.mem.eql(u8, info.getString("WIRApplicationIdentifierKey") orelse return error.DiscoveryFailed, application)) return error.DiscoveryFailed;
    const listing = info.get("WIRListingKey") orelse return error.DiscoveryFailed;
    const entries = switch (listing) {
        .dict => |items| items,
        else => return error.DiscoveryFailed,
    };
    var found: ?Page = null;
    for (entries) |entry| {
        const kind = entry.value.getString("WIRTypeKey") orelse return error.DiscoveryFailed;
        if (!std.mem.eql(u8, kind, "WIRTypeJavaScript")) continue;
        const title = entry.value.getString("WIRTitleKey") orelse return error.DiscoveryFailed;
        if (!std.mem.eql(u8, title, wanted)) continue;
        const page = std.fmt.parseInt(i64, entry.key, 10) catch return error.DiscoveryFailed;
        if (page < 0) return error.DiscoveryFailed;
        if (found != null) return error.AmbiguousTarget;
        found = .{ .page = page, .title = title };
    }
    return found;
}

test "strict discovery rejects duplicate JavaScript context names" {
    const info = plist.Value{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } },
        .{ .key = "WIRListingKey", .value = .{ .dict = &.{
            .{ .key = "1", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "shared" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } },
            } } },
            .{ .key = "2", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "shared" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } },
            } } },
        } } },
    } };
    try std.testing.expectError(error.AmbiguousTarget, findUniquePage(info, "PID:41", "shared"));
}

test "strict discovery selects one exact JavaScript context" {
    const info = plist.Value{ .dict = &.{
        .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } },
        .{ .key = "WIRListingKey", .value = .{ .dict = &.{
            .{ .key = "1", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "shared" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } },
            } } },
            .{ .key = "2", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "other" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } },
            } } },
            .{ .key = "3", .value = .{ .dict = &.{
                .{ .key = "WIRTitleKey", .value = .{ .string = "shared" } },
                .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeWeb" } },
            } } },
        } } },
    } };
    const selected = (try findUniquePage(info, "PID:41", "shared")).?;
    try std.testing.expectEqual(@as(i64, 1), selected.page);
    try std.testing.expectEqualStrings("shared", selected.title);
}

const FakeEvent = struct {
    name: []const u8,
    info: plist.Value,
    respond_to_selector: ?[]const u8 = null,
    respond_to_application: ?[]const u8 = null,
    asynchronous_after_selector: ?[]const u8 = null,
    respond_after_selector_count: ?usize = null,
};

const FakeSent = struct {
    selector: []const u8,
    fields: u8 = 0,
    field_count: usize = 0,
    connection: [64]u8 = undefined,
    connection_len: usize = 0,
    application: [64]u8 = undefined,
    application_len: usize = 0,
    sender: [64]u8 = undefined,
    sender_len: usize = 0,
    page: i64 = 0,
    chunk_supported: i64 = 0,
};

const FakeRelay = struct {
    allocator: Allocator,
    connection_id: []const u8 = "test-connection",
    sender_id: []const u8 = "test-sender",
    events: []const FakeEvent,
    index: usize = 0,
    strict_request_responses: bool = false,
    last_response_sent_count: usize = 0,
    attach_count: usize = 0,
    sent: [256]FakeSent = undefined,
    sent_count: usize = 0,
    closed: bool = false,
    simulate_wait: bool = false,
    repeat_last_event_count: usize = 0,

    fn send(self: *FakeRelay, selector: []const u8, info: plist.Value) Error!void {
        if (self.sent_count == self.sent.len) return error.WriteFailed;
        var sent = FakeSent{ .selector = selector };
        const entries = switch (info) {
            .dict => |items| items,
            else => return error.WriteFailed,
        };
        for (entries) |entry| {
            sent.field_count += 1;
            if (std.mem.eql(u8, entry.key, "WIRConnectionIdentifierKey")) {
                sent.fields |= 1 << 0;
                sent.connection_len = try copySentString(&sent.connection, entry.value);
            } else if (std.mem.eql(u8, entry.key, "WIRApplicationIdentifierKey")) {
                sent.fields |= 1 << 1;
                sent.application_len = try copySentString(&sent.application, entry.value);
            } else if (std.mem.eql(u8, entry.key, "WIRSenderKey")) {
                sent.fields |= 1 << 2;
                sent.sender_len = try copySentString(&sent.sender, entry.value);
            } else if (std.mem.eql(u8, entry.key, "WIRPageIdentifierKey")) {
                sent.fields |= 1 << 3;
                sent.page = switch (entry.value) {
                    .integer => |value| value,
                    else => return error.WriteFailed,
                };
            } else if (std.mem.eql(u8, entry.key, "WIRMessageDataTypeChunkSupportedKey")) {
                sent.fields |= 1 << 4;
                sent.chunk_supported = switch (entry.value) {
                    .integer => |value| value,
                    else => return error.WriteFailed,
                };
            } else {
                return error.WriteFailed;
            }
        }
        self.sent[self.sent_count] = sent;
        self.sent_count += 1;
    }

    fn copySentString(buffer: *[64]u8, value: plist.Value) Error!usize {
        const string = switch (value) {
            .string => |text| text,
            else => return error.WriteFailed,
        };
        if (string.len > buffer.len) return error.WriteFailed;
        @memcpy(buffer[0..string.len], string);
        return string.len;
    }

    fn next(self: *FakeRelay, timeout_ms: ?u64) Error!?Message {
        if (self.closed) return null;
        if (self.index == self.events.len) {
            if (self.repeat_last_event_count > 0 and self.events.len > 0) {
                self.repeat_last_event_count -= 1;
                waitForFakeTimeout(1);
                return @as(?Message, try self.createMessage(self.events[self.events.len - 1]));
            }
            if (self.simulate_wait) if (timeout_ms) |timeout| waitForFakeTimeout(timeout);
            return null;
        }
        const event = self.events[self.index];
        if (self.strict_request_responses) {
            const expected_selector = event.respond_to_selector orelse event.asynchronous_after_selector orelse return null;
            var request_received = false;
            for (self.sent[self.last_response_sent_count..self.sent_count]) |sent| {
                if (!std.mem.eql(u8, sent.selector, expected_selector)) continue;
                if (!std.mem.eql(u8, sent.connection[0..sent.connection_len], self.connection_id)) continue;
                if (event.respond_to_application) |application| {
                    if (!std.mem.eql(u8, sent.application[0..sent.application_len], application)) continue;
                }
                request_received = true;
                break;
            }
            if (!request_received) return null;
            if (event.respond_after_selector_count) |required_count| {
                var selector_count: usize = 0;
                for (self.sent[0..self.sent_count]) |sent| {
                    if (std.mem.eql(u8, sent.selector, expected_selector)) selector_count += 1;
                }
                if (selector_count < required_count) {
                    if (self.simulate_wait) if (timeout_ms) |timeout| waitForFakeTimeout(timeout);
                    return null;
                }
            }
            if (event.asynchronous_after_selector == null) self.last_response_sent_count = self.sent_count;
        }
        self.index += 1;
        return @as(?Message, try self.createMessage(event));
    }

    fn createMessage(self: *FakeRelay, event: FakeEvent) Error!Message {
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(self.allocator);
        return .{ .name = event.name, .info = event.info, .arena = arena };
    }

    fn isClosed(self: *FakeRelay) bool {
        return self.closed;
    }

    fn connectFrontend(self: *FakeRelay, target: *const Target) Error!void {
        try sendSocketSetup(self, target);
        self.attach_count += 1;
    }
};

fn waitForFakeTimeout(timeout_ms: u64) void {
    var mutex = zev.Mutex{};
    var condition = zev.Condition.init;
    defer {
        condition.deinit();
        mutex.deinit();
    }
    mutex.lock();
    _ = condition.waitTimeout(&mutex, timeout_ms);
    mutex.unlock();
}

fn appRecord(allocator: Allocator, id: []const u8, name: []const u8) !plist.Entry {
    const metadata = try allocator.alloc(plist.Entry, 2);
    metadata[0] = .{
        .key = "WIRApplicationIdentifierKey",
        .value = .{ .string = id },
    };
    metadata[1] = .{
        .key = "WIRApplicationNameKey",
        .value = .{ .string = name },
    };
    return .{ .key = id, .value = .{ .dict = metadata } };
}

test "strict discovery skips a complete asynchronous listing for another app" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const snapshot = try appSnapshot(allocator, &apps);
    const pages = [_]plist.Entry{try jsPage(allocator, "7", "shared")};
    const unrelated_pages = [_]plist.Entry{try jsPage(allocator, "99", "shared")};
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:99", .{ .dict = &unrelated_pages }), .asynchronous_after_selector = "_rpc_forwardGetListing:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true };
    var target = try attachStrictWith(&relay, "demo", "shared", 100);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
    try std.testing.expectEqual(@as(usize, 1), relay.attach_count);
}

test "strict discovery retries a missing initial snapshot and accepts a later response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const pages = [_]plist.Entry{try jsPage(allocator, "7", "shared")};
    const snapshot = try appSnapshot(allocator, &apps);
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:", .respond_after_selector_count = 2 },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true, .simulate_wait = true };
    var target = try attachStrictWithRetryInterval(&relay, "demo", "shared", 200, 5);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqual(@as(usize, 4), countSentSelector(&relay, "_rpc_getConnectedApplications:"));
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
}

test "strict discovery retries an empty application snapshot before returning no target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const no_apps = try appSnapshot(allocator, &.{});
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const pages = [_]plist.Entry{try jsPage(allocator, "7", "shared")};
    const snapshot = try appSnapshot(allocator, &apps);
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = no_apps, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &pages }), .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true };
    var target = try attachStrictWithRetryInterval(&relay, "demo", "shared", 100, 1);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
    try std.testing.expectEqual(@as(usize, 1), relay.attach_count);
    try std.testing.expectEqual(@as(usize, 4), countSentSelector(&relay, "_rpc_getConnectedApplications:"));
}

test "strict discovery retries an empty target listing until the target appears" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const snapshot = try appSnapshot(allocator, &apps);
    const empty_listing = try listingInfo(allocator, "PID:41", .{ .dict = &.{} });
    const pages = [_]plist.Entry{try jsPage(allocator, "7", "shared")};
    const listing = try listingInfo(allocator, "PID:41", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = empty_listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true };
    var target = try attachStrictWithRetryInterval(&relay, "demo", "shared", 100, 1);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
    try std.testing.expectEqual(@as(usize, 1), relay.attach_count);
    try std.testing.expectEqual(@as(usize, 4), countSentSelector(&relay, "_rpc_getConnectedApplications:"));
}

test "strict discovery times out without retrying an unanswered listing request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const snapshot = try appSnapshot(allocator, &apps);
    const pages = [_]plist.Entry{try jsPage(allocator, "7", "shared")};
    const listing = try listingInfo(allocator, "PID:41", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .asynchronous_after_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41", .respond_after_selector_count = 2 },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true, .simulate_wait = true };
    if (attachStrictWithRetryInterval(&relay, "demo", "shared", 30, 5)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedStrictTimeout;
    } else |err| {
        try std.testing.expectEqual(error.DiscoveryTimeout, err);
    }
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    try std.testing.expectEqual(@as(usize, 1), countSentSelector(&relay, "_rpc_forwardGetListing:"));
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

test "strict discovery stops before querying a closed relay" {
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &.{}, .closed = true };
    try expectStrictFailure(&relay, error.DiscoveryTimeout);
    try std.testing.expectEqual(@as(usize, 1), relay.sent_count);
    try std.testing.expectEqualStrings("_rpc_reportIdentifier:", relay.sent[0].selector);
}

test "strict discovery rejects an invalid initial snapshot without retrying it" {
    const malformed = plist.Value{ .dict = &.{.{ .key = "WIRApplicationDictionaryKey", .value = .{ .string = "invalid" } }} };
    const events = [_]FakeEvent{.{ .name = "_rpc_reportConnectedApplicationList:", .info = malformed }};
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try expectStrictFailure(&relay, error.DiscoveryFailed);
    try std.testing.expectEqual(@as(usize, 2), relay.sent_count);
    try std.testing.expectEqual(@as(usize, 1), countSentSelector(&relay, "_rpc_getConnectedApplications:"));
}

test "strict snapshot wait stops when unrelated messages keep arriving" {
    const unrelated = FakeEvent{ .name = "_rpc_unrelated:", .info = .{ .dict = &.{} } };
    const events = [_]FakeEvent{unrelated};
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .repeat_last_event_count = 200 };
    const started = zev.monotonicMilliseconds();
    const snapshot = try waitForApplicationSnapshot(&relay, started + 10);
    if (snapshot) |value| {
        var message = value;
        message.deinit(relay.allocator);
        return error.UnexpectedSnapshot;
    }
    const elapsed = zev.monotonicMilliseconds() - started;
    try std.testing.expect(elapsed >= 8);
    try std.testing.expect(elapsed < 100);
    try std.testing.expect(relay.repeat_last_event_count > 0);
}

test "legacy discovery stops at its deadline while unrelated messages keep arriving" {
    const unrelated = FakeEvent{ .name = "_rpc_unrelated:", .info = .{ .dict = &.{} } };
    const events = [_]FakeEvent{unrelated};
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .repeat_last_event_count = 200 };
    const started = zev.monotonicMilliseconds();
    if (attachWith(&relay, null, null, 10)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedDiscoveryTimeout;
    } else |err| {
        try std.testing.expectEqual(error.DiscoveryTimeout, err);
    }
    const elapsed = zev.monotonicMilliseconds() - started;
    try std.testing.expect(elapsed < 100);
    try std.testing.expect(relay.repeat_last_event_count > 0);
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

test "strict discovery bounds initial snapshot retries by the overall deadline" {
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &.{}, .simulate_wait = true };
    const started = zev.monotonicMilliseconds();
    if (attachStrictWithRetryInterval(&relay, "demo", "shared", 25, 5)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedStrictFailure;
    } else |err| {
        try std.testing.expectEqual(error.DiscoveryTimeout, err);
    }
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    const elapsed = zev.monotonicMilliseconds() - started;
    try std.testing.expect(elapsed >= 20);
    try std.testing.expect(elapsed < 100);
    try std.testing.expect(countSentSelector(&relay, "_rpc_getConnectedApplications:") >= 2);
}

fn countSentSelector(relay: *const FakeRelay, selector: []const u8) usize {
    var count: usize = 0;
    for (relay.sent[0..relay.sent_count]) |sent| {
        if (std.mem.eql(u8, sent.selector, selector)) count += 1;
    }
    return count;
}

fn appSnapshot(allocator: Allocator, entries: []const plist.Entry) !plist.Value {
    const wrapper = try allocator.alloc(plist.Entry, 1);
    wrapper[0] = .{
        .key = "WIRApplicationDictionaryKey",
        .value = .{ .dict = entries },
    };
    return .{ .dict = wrapper };
}

fn listingInfo(allocator: Allocator, application: []const u8, listing: plist.Value) !plist.Value {
    const entries = try allocator.alloc(plist.Entry, 2);
    entries[0] = .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = application } };
    entries[1] = .{ .key = "WIRListingKey", .value = listing };
    return .{ .dict = entries };
}

fn jsPage(allocator: Allocator, id: []const u8, title: []const u8) !plist.Entry {
    const metadata = try allocator.alloc(plist.Entry, 2);
    metadata[0] = .{ .key = "WIRTitleKey", .value = .{ .string = title } };
    metadata[1] = .{ .key = "WIRTypeKey", .value = .{ .string = "WIRTypeJavaScript" } };
    return .{ .key = id, .value = .{ .dict = metadata } };
}

fn expectStrictFailure(relay: *FakeRelay, expected: anyerror) !void {
    relay.simulate_wait = true;
    if (attachStrictWithRetryInterval(relay, "demo", "shared", 100, 5)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedStrictFailure;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

fn expectStrictDiscoveryFailure(relay: *FakeRelay, expected: anyerror, timeout_ms: u64) !void {
    relay.simulate_wait = true;
    if (discoverStrictWithRetryInterval(relay, "demo", "shared", timeout_ms, 5)) |target_value| {
        var target = target_value;
        target.deinit(relay.allocator);
        return error.ExpectedStrictFailure;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

test "strict discovery sends exact ordered RPCs with the selected target identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{
        try appRecord(allocator, "PID:41", "demo"),
        try appRecord(allocator, "PID:42", "demo"),
    };
    const pages = [_]plist.Entry{try jsPage(allocator, "7", "shared")};
    const snapshot = try appSnapshot(allocator, &apps);
    const empty_listing = try listingInfo(allocator, "PID:41", .{ .dict = &.{} });
    const listing = try listingInfo(allocator, "PID:42", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = empty_listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:42" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
        .{ .name = "_rpc_applicationSentListing:", .info = empty_listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:41" },
        .{ .name = "_rpc_applicationSentListing:", .info = listing, .respond_to_selector = "_rpc_forwardGetListing:", .respond_to_application = "PID:42" },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot, .respond_to_selector = "_rpc_getConnectedApplications:" },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events, .strict_request_responses = true };
    var target = try attachStrictWith(&relay, "demo", "shared", 100);
    defer target.deinit(relay.allocator);

    try std.testing.expectEqual(@as(usize, 9), relay.sent_count);
    try expectSentRpc(&relay.sent[0], "_rpc_reportIdentifier:", 1 << 0, "test-connection", null, null);
    try expectSentRpc(&relay.sent[1], "_rpc_getConnectedApplications:", 1 << 0, "test-connection", null, null);
    try expectSentRpc(&relay.sent[2], "_rpc_forwardGetListing:", (1 << 0) | (1 << 1), "test-connection", "PID:41", null);
    try expectSentRpc(&relay.sent[3], "_rpc_forwardGetListing:", (1 << 0) | (1 << 1), "test-connection", "PID:42", null);
    try expectSentRpc(&relay.sent[4], "_rpc_getConnectedApplications:", 1 << 0, "test-connection", null, null);
    try expectSentRpc(&relay.sent[5], "_rpc_forwardGetListing:", (1 << 0) | (1 << 1), "test-connection", "PID:41", null);
    try expectSentRpc(&relay.sent[6], "_rpc_forwardGetListing:", (1 << 0) | (1 << 1), "test-connection", "PID:42", null);
    try expectSentRpc(&relay.sent[7], "_rpc_getConnectedApplications:", 1 << 0, "test-connection", null, null);
    try expectSentRpc(&relay.sent[8], "_rpc_forwardSocketSetup:", (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4), "test-connection", "PID:42", "test-sender");
    try std.testing.expectEqual(@as(i64, 7), relay.sent[8].page);
    try std.testing.expectEqual(@as(i64, 0), relay.sent[8].chunk_supported);
}

fn expectSentRpc(sent: *const FakeSent, selector: []const u8, fields: u8, connection: []const u8, application: ?[]const u8, sender: ?[]const u8) !void {
    try std.testing.expectEqualStrings(selector, sent.selector);
    try std.testing.expectEqual(fields, sent.fields);
    try std.testing.expectEqual(@as(usize, @popCount(fields)), sent.field_count);
    try std.testing.expectEqualStrings(connection, sent.connection[0..sent.connection_len]);
    if (application) |value| try std.testing.expectEqualStrings(value, sent.application[0..sent.application_len]);
    if (sender) |value| try std.testing.expectEqualStrings(value, sent.sender[0..sent.sender_len]);
}

test "strict discovery fails closed when one matching process has a malformed listing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{ try appRecord(allocator, "PID:41", "demo"), try appRecord(allocator, "PID:42", "demo") };
    const first_pages = [_]plist.Entry{try jsPage(allocator, "1", "shared")};
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try appSnapshot(allocator, &apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &first_pages }) },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:42", .{ .string = "malformed" }) },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try expectStrictFailure(&relay, error.DiscoveryFailed);
}

test "strict discovery rejects duplicate contexts across matching application processes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{ try appRecord(allocator, "PID:41", "demo"), try appRecord(allocator, "PID:42", "demo") };
    const first_pages = [_]plist.Entry{try jsPage(allocator, "1", "shared")};
    const second_pages = [_]plist.Entry{try jsPage(allocator, "2", "shared")};
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try appSnapshot(allocator, &apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &first_pages }) },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:42", .{ .dict = &second_pages }) },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try expectStrictFailure(&relay, error.AmbiguousTarget);
}

test "strict discovery rejects empty listings and listing timeouts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const empty_events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try appSnapshot(allocator, &apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &.{} }) },
    };
    var empty_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &empty_events };
    try expectStrictFailure(&empty_relay, error.NoTarget);

    const timeout_events = [_]FakeEvent{.{ .name = "_rpc_reportConnectedApplicationList:", .info = try appSnapshot(allocator, &apps) }};
    var timeout_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &timeout_events, .simulate_wait = true };
    try expectStrictFailure(&timeout_relay, error.DiscoveryTimeout);
}

test "strict discovery returns the exact target without registering a frontend" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const pages = [_]plist.Entry{try jsPage(allocator, "7", "shared")};
    const snapshot = try appSnapshot(allocator, &apps);
    const listing = try listingInfo(allocator, "PID:41", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = listing },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = listing },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    var target = try discoverStrictWithRetryInterval(&relay, "demo", "shared", 100, 1);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 7), target.page);
    try std.testing.expectEqual(@as(usize, 0), relay.attach_count);
    try std.testing.expectEqual(@as(usize, 6), relay.sent_count);
    for (relay.sent[0..relay.sent_count]) |sent| {
        try std.testing.expect(!std.mem.eql(u8, sent.selector, "_rpc_forwardSocketSetup:"));
    }
}

test "strict discovery-only fails closed for no target, ambiguity, malformed data, and timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "other")};
    const no_target_events = [_]FakeEvent{.{ .name = "_rpc_reportConnectedApplicationList:", .info = try appSnapshot(allocator, &apps) }};
    var no_target_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &no_target_events };
    const no_target_started = zev.monotonicMilliseconds();
    try expectStrictDiscoveryFailure(&no_target_relay, error.NoTarget, 20);
    const no_target_elapsed = zev.monotonicMilliseconds() - no_target_started;
    try std.testing.expect(no_target_elapsed >= 15);
    try std.testing.expect(no_target_elapsed < 100);
    try std.testing.expect(countSentSelector(&no_target_relay, "_rpc_getConnectedApplications:") > 1);

    const matching_apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const duplicate_pages = [_]plist.Entry{ try jsPage(allocator, "1", "shared"), try jsPage(allocator, "2", "shared") };
    const ambiguous_events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try appSnapshot(allocator, &matching_apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &duplicate_pages }) },
    };
    var ambiguous_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &ambiguous_events };
    try expectStrictDiscoveryFailure(&ambiguous_relay, error.AmbiguousTarget, 20);

    const malformed_events = [_]FakeEvent{.{ .name = "_rpc_reportConnectedApplicationList:", .info = .{ .dict = &.{} } }};
    var malformed_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &malformed_events };
    try expectStrictDiscoveryFailure(&malformed_relay, error.DiscoveryFailed, 20);

    var timeout_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &.{}, .simulate_wait = true };
    try expectStrictDiscoveryFailure(&timeout_relay, error.DiscoveryTimeout, 20);
}

test "strict discovery confirms the same target before attaching" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const pages = [_]plist.Entry{try jsPage(allocator, "1", "shared")};
    const snapshot = try appSnapshot(allocator, &apps);
    const listing = try listingInfo(allocator, "PID:41", .{ .dict = &pages });
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = listing },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = listing },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    var target = try attachStrictWith(&relay, "demo", "shared", 100);
    defer target.deinit(relay.allocator);
    try std.testing.expectEqualStrings("PID:41", target.application);
    try std.testing.expectEqual(@as(i64, 1), target.page);
    try std.testing.expectEqual(@as(usize, 1), relay.attach_count);
}

test "strict discovery rejects a context replaced despite a repeated application snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const initial_pages = [_]plist.Entry{try jsPage(allocator, "1", "shared")};
    const replacement_pages = [_]plist.Entry{try jsPage(allocator, "2", "shared")};
    const snapshot = try appSnapshot(allocator, &apps);
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &initial_pages }) },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &replacement_pages }) },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try expectStrictFailure(&relay, error.DiscoveryFailed);
}

test "strict discovery rejects application changes during revalidation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const changed_apps = [_]plist.Entry{
        try appRecord(allocator, "PID:41", "demo"),
        try appRecord(allocator, "PID:42", "demo"),
    };
    const pages = [_]plist.Entry{try jsPage(allocator, "1", "shared")};
    const events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try appSnapshot(allocator, &apps) },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:41", .{ .dict = &pages }) },
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = try appSnapshot(allocator, &changed_apps) },
    };
    var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
    try expectStrictFailure(&relay, error.DiscoveryFailed);
}

test "strict discovery rejects missing and mismatched listing identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const apps = [_]plist.Entry{try appRecord(allocator, "PID:41", "demo")};
    const snapshot = try appSnapshot(allocator, &apps);
    const missing_identity = try allocator.alloc(plist.Entry, 1);
    missing_identity[0] = .{ .key = "WIRListingKey", .value = .{ .dict = &.{} } };
    const missing_listing = try allocator.alloc(plist.Entry, 1);
    missing_listing[0] = .{ .key = "WIRApplicationIdentifierKey", .value = .{ .string = "PID:41" } };
    const scenarios = [_]plist.Value{
        .{ .dict = missing_identity },
        try listingInfo(allocator, "PID:42", .{ .string = "malformed" }),
        .{ .dict = missing_listing },
    };
    for (scenarios) |listing| {
        const events = [_]FakeEvent{
            .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
            .{ .name = "_rpc_applicationSentListing:", .info = listing },
        };
        var relay = FakeRelay{ .allocator = std.testing.allocator, .events = &events };
        try expectStrictFailure(&relay, error.DiscoveryFailed);
    }

    const unrelated_events = [_]FakeEvent{
        .{ .name = "_rpc_reportConnectedApplicationList:", .info = snapshot },
        .{ .name = "_rpc_applicationSentListing:", .info = try listingInfo(allocator, "PID:42", .{ .dict = &.{} }) },
    };
    var unrelated_relay = FakeRelay{ .allocator = std.testing.allocator, .events = &unrelated_events };
    try expectStrictFailure(&unrelated_relay, error.DiscoveryTimeout);
}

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
    const text = describeFrame(allocator, bytes) orelse return error.MissingDescription;
    try std.testing.expectEqualStrings("_rpc_applicationDisconnected: app=PID:41", text);
}

test "uuid4 has the expected shape" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const id = try uuid4(threaded.io(), std.testing.allocator);
    defer std.testing.allocator.free(id);
    try std.testing.expectEqual(@as(usize, 36), id.len);
    try std.testing.expectEqual(@as(u8, '-'), id[8]);
    try std.testing.expectEqual(@as(u8, '-'), id[13]);
    try std.testing.expectEqual(@as(u8, '-'), id[18]);
    try std.testing.expectEqual(@as(u8, '-'), id[23]);
    try std.testing.expectEqual(@as(u8, '4'), id[14]);
}

test "wakeNext is not lost when it races with a newly starting next call" {
    var client = Client{
        .allocator = std.testing.allocator,
        .fd = -1,
        .connection_id = &.{},
        .sender_id = &.{},
    };
    defer client.queue_changed.deinit();
    defer client.queue_mutex.deinit();

    const NextThread = struct {
        client: *Client,
        started: *std.atomic.Value(bool),
        returned: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            self.started.store(true, .release);
            const message = self.client.next(null) catch unreachable;
            self.returned.store(message == null, .release);
        }
    };
    const WakeThread = struct {
        client: *Client,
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

test "WIR diagnostics contain only selector phase and monotonic duration" {
    var buffer: [192]u8 = undefined;
    const line = try formatDiagnostic(&buffer, "_rpc_getConnectedApplications:", "sent", 23);
    try std.testing.expectEqualStrings("[wir-diagnostic] selector=_rpc_getConnectedApplications: phase=sent elapsed_ms=23", line);
    try std.testing.expect(std.mem.indexOf(u8, line, "payload") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "token") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "application") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "url") == null);
}

test "initial inbound diagnostics use safe selector classes and stay silent by default" {
    const previous = diagnostic_enabled;
    defer diagnostic_enabled = previous;
    var buffer: [192]u8 = undefined;

    diagnostic_enabled = false;
    try std.testing.expect(formatInboundDiagnostic(&buffer, "_rpc_applicationSentListing:", false, 7) == null);

    diagnostic_enabled = true;
    const known = formatInboundDiagnostic(&buffer, "_rpc_reportConnectedApplicationList:", true, 12).?;
    try std.testing.expectEqualStrings("[wir-diagnostic] inbound selector=_rpc_reportConnectedApplicationList: has_application_dictionary=yes elapsed_ms=12", known);

    const private_selector = "private-selector app=PID:41 title=secret";
    const unknown = formatInboundDiagnostic(&buffer, private_selector, false, 18).?;
    try std.testing.expectEqualStrings("[wir-diagnostic] inbound selector=other has_application_dictionary=no elapsed_ms=18", unknown);
    try std.testing.expect(std.mem.indexOf(u8, unknown, private_selector) == null);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "PID:41") == null);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "secret") == null);
}

test "startup diagnostics are fixed text, relative, and silent when disabled" {
    const previous_enabled = diagnostic_enabled;
    const previous_epoch = diagnostic_epoch_ms;
    defer {
        diagnostic_enabled = previous_enabled;
        diagnostic_epoch_ms = previous_epoch;
    }
    var buffer: [160]u8 = undefined;

    diagnostic_enabled = false;
    diagnostic_epoch_ms = 100;
    try std.testing.expect(formatStartupDiagnostic(&buffer, .main_entered, 0) == null);

    diagnostic_enabled = true;
    const line = formatStartupDiagnostic(&buffer, .before_relay_connect, 27).?;
    try std.testing.expectEqualStrings("[wir-diagnostic] stage=before_relay_connect elapsed_ms=27", line);
    try std.testing.expect(std.mem.indexOf(u8, line, "path") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "identifier") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "page") == null);
}
