//! Host-side WebKit Inspector Relay to Chrome DevTools Protocol bridge for JSC targets.
//!
//! The bridge connects to the local or simulator `webinspectord` relay socket, attaches to a JavaScript target, and exposes a loopback CDP endpoint. It never runs inside the inspected process; the target only enables the system JSC remote inspector.

const std = @import("std");
const plist = @import("plist.zig");
const wir = @import("wir.zig");
const zev = @import("zev");
const cdp = @import("cdp.zig");

test {
    _ = plist;
    _ = wir;
    _ = cdp;
    _ = @import("cdp_test.zig");
    _ = @import("cdp_local_reply_test.zig");
}

const Options = struct {
    discovery_timeout_ms: u64 = default_discovery_timeout_ms,
    request_timeout_ms: u64 = cdp.default_request_timeout_ms,
    socket: ?[]const u8 = null,
    application: ?[]const u8 = null,
    target: ?[]const u8 = null,
    port: u16 = 9229,
    probe: bool = false,
    discover_only: bool = false,
    trace: bool = false,
    wir_diagnostics: bool = false,
    strict_target: bool = false,
};

const default_discovery_timeout_ms: u64 = 10_000;
const max_discovery_timeout_ms: u64 = 60_000;

pub fn main(init: std.process.Init) !void {
    const startup_started = zev.monotonicMilliseconds();
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    // The client, the bridge, and the transport outlive the argument arena. An arena ignores every free it did not just hand out, so a long debug session would grow until the process is killed.
    const allocator = std.heap.smp_allocator;
    const options = parseOptions(argv[1..]) catch {
        try usage(init);
        return error.Usage;
    };
    if (!validOptions(options)) {
        try usage(init);
        return error.Usage;
    }
    if (options.socket == null) {
        try usage(init);
        return error.Usage;
    }

    wir.trace_enabled = options.trace;
    wir.diagnostic_enabled = options.wir_diagnostics;
    wir.beginDiagnostics(startup_started);
    wir.diagnosticStartup(.main_entered);
    wir.diagnosticStartup(.before_relay_connect);
    var client = wir.Client.connect(allocator, init.io, options.socket.?) catch |err| {
        wir.diagnosticStartup(.relay_connect_failed);
        if (options.discover_only) {
            try print(init, "discovery: error\n", .{});
            std.process.exit(4);
        }
        return err;
    };
    wir.diagnosticStartup(.relay_connected);
    if (options.discover_only) {
        var target = wir.discoverStrict(client, options.application.?, options.target.?, options.discovery_timeout_ms) catch |err| {
            const status = discoveryStatus(err);
            const exit_code = discoveryExitCode(err);
            client.deinit();
            try print(init, "discovery: {s}\n", .{status});
            std.process.exit(exit_code);
        };
        target.deinit(allocator);
        client.deinit();
        try print(init, "discovery: found\n", .{});
        std.process.exit(0);
    }
    defer client.deinit();

    // The bridge holds its own copy of the identifiers; this one keeps them alive for the probe path and releases them on the way out.
    var target = if (options.strict_target) blk: {
        if (options.application == null or options.target == null) return error.Usage;
        break :blk try wir.attachStrict(client, options.application.?, options.target.?, options.discovery_timeout_ms);
    } else try wir.attach(client, options.application, options.target, options.discovery_timeout_ms);
    defer target.deinit(allocator);
    try print(init, "attached: application={s} page={d} title={s}\n", .{ target.application_name, target.page, target.title });

    if (options.probe) {
        try probe(init, allocator, client, &target);
        return;
    }

    const bridge = try cdp.Bridge.startWithRequestTimeout(allocator, init.io, client, target, options.port, options.request_timeout_ms);
    defer bridge.deinit();
    defer client.close();
    try print(init, "CDP endpoint: http://127.0.0.1:{d}/json/list\n", .{bridge.boundPort()});
    try bridge.pump();
}

fn probe(init: std.process.Init, allocator: std.mem.Allocator, client: anytype, target: *const wir.Target) !void {
    return probeWithPrinter(init, allocator, client, target);
}

fn probeWithPrinter(init: ?std.process.Init, allocator: std.mem.Allocator, client: anytype, target: *const wir.Target) !void {
    try client.sendSocketData(target, "{\"id\":1,\"method\":\"Runtime.enable\"}");
    const deadline = std.math.add(u64, zev.monotonicMilliseconds(), 5_000) catch std.math.maxInt(u64);
    while (true) {
        const now = zev.monotonicMilliseconds();
        if (now >= deadline) return error.ProbeTimeout;
        var message = (try client.next(@min(@as(u64, 500), deadline - now))) orelse {
            if (client.isClosed()) return error.Closed;
            continue;
        };
        defer message.deinit(allocator);
        const data = switch (message.info.get("WIRMessageDataKey") orelse continue) {
            .data => |bytes| bytes,
            else => continue,
        };
        if (init) |process_init| try print(process_init, "relay data: {s}\n", .{data});
        if (cdp.isReplyTo(allocator, data, 1)) return;
    }
}

fn parseOptions(argv: []const []const u8) !Options {
    var options = Options{};
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--probe")) {
            options.probe = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--discover-only")) {
            options.discover_only = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--trace")) {
            options.trace = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--wir-diagnostics")) {
            options.wir_diagnostics = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--strict-target")) {
            options.strict_target = true;
            continue;
        }
        if (index + 1 >= argv.len) return error.InvalidArguments;
        const value = argv[index + 1];
        if (std.mem.eql(u8, arg, "--socket")) options.socket = value else if (std.mem.eql(u8, arg, "--application")) options.application = value else if (std.mem.eql(u8, arg, "--target")) options.target = value else if (std.mem.eql(u8, arg, "--port")) options.port = try std.fmt.parseInt(u16, value, 10) else if (std.mem.eql(u8, arg, "--discovery-timeout-ms")) options.discovery_timeout_ms = try parseDiscoveryTimeout(value) else if (std.mem.eql(u8, arg, "--request-timeout-ms")) options.request_timeout_ms = try parseRequestTimeout(value) else return error.InvalidArguments;
        index += 1;
    }
    return options;
}

fn parseDiscoveryTimeout(value: []const u8) !u64 {
    const timeout_ms = std.fmt.parseInt(u64, value, 10) catch return error.InvalidArguments;
    if (timeout_ms == 0 or timeout_ms > max_discovery_timeout_ms) return error.InvalidArguments;
    return timeout_ms;
}

fn parseRequestTimeout(value: []const u8) !u64 {
    const timeout_ms = std.fmt.parseInt(u64, value, 10) catch return error.InvalidArguments;
    if (timeout_ms == 0 or timeout_ms > @as(u64, std.math.maxInt(i64))) return error.InvalidArguments;
    return timeout_ms;
}

fn validOptions(options: Options) bool {
    if (options.strict_target and (options.application == null or options.target == null)) return false;
    if (!options.discover_only) return true;
    return options.application != null and options.target != null and !options.probe and !options.trace and !options.strict_target;
}

fn discoveryStatus(err: anyerror) []const u8 {
    return switch (err) {
        error.NoTarget => "no_target",
        error.AmbiguousTarget => "ambiguous",
        error.DiscoveryTimeout => "timeout",
        else => "error",
    };
}

fn discoveryExitCode(err: anyerror) u8 {
    return switch (err) {
        error.NoTarget => 2,
        error.AmbiguousTarget => 3,
        error.DiscoveryTimeout => 5,
        else => 4,
    };
}

fn usage(init: std.process.Init) !void {
    try print(init,
        \\usage: jsbay-inspector-bridge --socket <path> [--application <name>] [--target <name>] [--strict-target] [--discover-only] [--discovery-timeout-ms <ms>] [--request-timeout-ms <ms>] [--port <port>]
        \\
        \\  --socket       webinspectord relay socket (RWI_LISTEN_SOCKET from a booted simulator), or tcp://host:port
        \\  --application  application name shown by the relay; defaults to the first application
        \\  --target       JavaScript target title; defaults to the first JavaScript target
        \\  --discovery-timeout-ms  discovery deadline in milliseconds; default 10000, maximum 60000
        \\  --request-timeout-ms    URL breakpoint removal deadline in milliseconds; default 15000, positive signed 64-bit range
        \\  --strict-target require --application and --target to match exactly one JavaScript target
        \\  --discover-only query an exact target without connecting a frontend; prints only a status and exits 0/2/3/4/5
        \\  --port         CDP listener port; 0 selects an ephemeral port
        \\  --probe        attach, enable Runtime, print the relay traffic, then exit
        \\  --trace        dump relay frames on stderr
        \\  --wir-diagnostics  log WIR selectors, phases, and elapsed time without payloads
        \\
    , .{});
}

test "discovery-only options require exact selectors and reject payload tracing" {
    const args = [_][]const u8{ "--discover-only", "--socket", "tcp://127.0.0.1:9380", "--application", "demo", "--target", "runtime" };
    const parsed = try parseOptions(&args);
    try std.testing.expect(parsed.discover_only);
    try std.testing.expect(validOptions(parsed));
    try std.testing.expect(validOptions(.{ .discover_only = true, .application = "app", .target = "runtime" }));
    try std.testing.expect(!validOptions(.{ .discover_only = true, .application = "app" }));
    try std.testing.expect(!validOptions(.{ .discover_only = true, .application = "app", .target = "runtime", .trace = true }));
    try std.testing.expect(!validOptions(.{ .discover_only = true, .application = "app", .target = "runtime", .probe = true }));
    try std.testing.expect(!validOptions(.{ .strict_target = true }));
    try std.testing.expect(!validOptions(.{ .strict_target = true, .application = "app" }));
    try std.testing.expect(validOptions(.{ .strict_target = true, .application = "app", .target = "runtime" }));
}

test "discovery timeout option defaults to ten seconds and accepts bounded positive values" {
    try std.testing.expectEqual(default_discovery_timeout_ms, (Options{}).discovery_timeout_ms);
    try std.testing.expectEqual(@as(u64, 15_000), try parseDiscoveryTimeout("15000"));
    try std.testing.expectEqual(max_discovery_timeout_ms, try parseDiscoveryTimeout("60000"));
    try std.testing.expectError(error.InvalidArguments, parseDiscoveryTimeout("0"));
    try std.testing.expectError(error.InvalidArguments, parseDiscoveryTimeout("60001"));
    try std.testing.expectError(error.InvalidArguments, parseDiscoveryTimeout("forever"));

    const args = [_][]const u8{ "--socket", "tcp://127.0.0.1:9380", "--application", "demo", "--target", "runtime", "--strict-target", "--discovery-timeout-ms", "15000" };
    const options = try parseOptions(&args);
    try std.testing.expectEqual(@as(u64, 15_000), options.discovery_timeout_ms);
}

test "request timeout defaults to the desktop CDP budget and accepts long positive values" {
    try std.testing.expectEqual(@as(u64, 15_000), (Options{}).request_timeout_ms);
    try std.testing.expectEqual(@as(u64, 120_000), try parseRequestTimeout("120000"));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(i64)), try parseRequestTimeout("9223372036854775807"));
    try std.testing.expectError(error.InvalidArguments, parseRequestTimeout("0"));
    try std.testing.expectError(error.InvalidArguments, parseRequestTimeout("9223372036854775808"));
    try std.testing.expectError(error.InvalidArguments, parseRequestTimeout("forever"));

    const args = [_][]const u8{ "--socket", "tcp://127.0.0.1:9380", "--request-timeout-ms", "120000" };
    const options = try parseOptions(&args);
    try std.testing.expectEqual(@as(u64, 120_000), options.request_timeout_ms);
    try std.testing.expectError(error.InvalidArguments, parseOptions(&.{ "--socket", "tcp://127.0.0.1:9380", "--request-timeout-ms", "0" }));
    try std.testing.expectError(error.InvalidArguments, parseOptions(&.{ "--socket", "tcp://127.0.0.1:9380", "--request-timeout-ms", "9223372036854775808" }));
    try std.testing.expectError(error.InvalidArguments, parseOptions(&.{ "--socket", "tcp://127.0.0.1:9380", "--request-timeout-ms" }));
}

test "discovery-only outcomes distinguish timeout from invalid data" {
    try std.testing.expectEqualStrings("no_target", discoveryStatus(error.NoTarget));
    try std.testing.expectEqual(@as(u8, 2), discoveryExitCode(error.NoTarget));
    try std.testing.expectEqualStrings("ambiguous", discoveryStatus(error.AmbiguousTarget));
    try std.testing.expectEqual(@as(u8, 3), discoveryExitCode(error.AmbiguousTarget));
    try std.testing.expectEqualStrings("timeout", discoveryStatus(error.DiscoveryTimeout));
    try std.testing.expectEqual(@as(u8, 5), discoveryExitCode(error.DiscoveryTimeout));
    try std.testing.expectEqualStrings("error", discoveryStatus(error.DiscoveryFailed));
    try std.testing.expectEqual(@as(u8, 4), discoveryExitCode(error.DiscoveryFailed));
}

test "probe fails fast with Closed when relay disconnects before reply" {
    const FakeProbeClient = struct {
        closed: bool = false,
        next_calls: usize = 0,
        pub fn sendSocketData(self: *@This(), _: *const wir.Target, _: []const u8) wir.Error!void {
            self.closed = true;
        }
        pub fn next(self: *@This(), _: ?u64) wir.Error!?wir.Message {
            self.next_calls += 1;
            return null;
        }
        pub fn isClosed(self: *const @This()) bool {
            return self.closed;
        }
    };
    var client = FakeProbeClient{};
    const target = wir.Target{
        .application = @constCast("PID:1"),
        .application_name = @constCast("demo"),
        .page = 1,
        .title = @constCast("JSContext"),
    };
    const started = zev.monotonicMilliseconds();
    try std.testing.expectError(error.Closed, probeWithPrinter(null, std.testing.allocator, &client, &target));
    try std.testing.expectEqual(@as(usize, 1), client.next_calls);
    try std.testing.expect(zev.monotonicMilliseconds() - started < 500);
}

fn print(init: std.process.Init, comptime format: []const u8, args: anytype) !void {
    var writer: std.Io.Writer.Allocating = .init(init.arena.allocator());
    try writer.writer.print(format, args);
    try std.Io.File.stdout().writeStreamingAll(init.io, writer.written());
}
