//! WebKit Inspector Relay client facade and public exports.
//!
//! The relay sends length-prefixed binary plists: a four-byte big-endian payload length followed by a plist dictionary with `messageName` and `userInfo`. Protocol JSON travels inside the `data` value under `WIRSocketDataKey`. This package owns the transport, discovery, and attach handshake; CDP translation lives above it.

const std = @import("std");
const diagnostics = @import("wir_diagnostics.zig");
const client_mod = @import("wir_client.zig");
const discovery = @import("wir_discovery.zig");

const Allocator = std.mem.Allocator;

test {
    _ = @import("wir_strict_discovery_test.zig");
    _ = @import("wir_strict_validation_test.zig");
    _ = @import("wir_client_test.zig");
}

pub const Error = client_mod.Error;
pub const Message = client_mod.Message;
pub const Target = client_mod.Target;
pub const Client = client_mod.Client;
pub const StartupDiagnosticStage = diagnostics.StartupDiagnosticStage;

/// Enables frame dumps on stderr for transport diagnosis.
pub var trace_enabled = false;
/// Emits selector/phase/timing metadata without relay payloads.
pub var diagnostic_enabled = false;

pub fn beginDiagnostics(started_at: u64) void {
    diagnostics.beginDiagnostics(started_at);
}

pub fn diagnosticStartup(stage: StartupDiagnosticStage) void {
    diagnostics.diagnosticStartup(stage);
}

pub fn uuid4(io: std.Io, allocator: Allocator) ![]u8 {
    return client_mod.uuid4(io, allocator);
}

/// Runs the relay handshake and attaches to one JavaScript target. Several processes can register the same application name, for example after a previous demo has not exited; candidates are tried newest PID first and only an application reporting a JavaScript target is selected.
pub fn attach(client: *Client, application_name: ?[]const u8, target_name: ?[]const u8, timeout_ms: u64) Error!Target {
    return discovery.attach(client, application_name, target_name, timeout_ms);
}

/// Attaches only when the exact application and JavaScript context name identify one target. Unlike `attach`, this waits for the connected-application snapshot and every matching app listing.
pub fn attachStrict(client: *Client, application_name: []const u8, target_name: []const u8, timeout_ms: u64) Error!Target {
    return discovery.attachStrict(client, application_name, target_name, timeout_ms);
}

/// Finds one exact application and JavaScript context without registering a frontend sender.
pub fn discoverStrict(client: *Client, application_name: []const u8, target_name: []const u8, timeout_ms: u64) Error!Target {
    return discovery.discoverStrict(client, application_name, target_name, timeout_ms);
}
