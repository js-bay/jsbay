//! Diagnostic logging and `--trace` frame summaries for the WIR transport.

const std = @import("std");
const plist = @import("plist.zig");
const wir = @import("wir.zig");
const zev = @import("zev");

const Allocator = std.mem.Allocator;

pub var diagnostic_epoch_ms: ?u64 = null;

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

pub fn formatStartupDiagnostic(buffer: []u8, stage: StartupDiagnosticStage, elapsed_ms: u64) ?[]const u8 {
    if (!wir.diagnostic_enabled) return null;
    return std.fmt.bufPrint(buffer, "[wir-diagnostic] stage={s} elapsed_ms={d}", .{ startupStageName(stage), elapsed_ms }) catch null;
}

pub fn beginDiagnostics(started_at: u64) void {
    diagnostic_epoch_ms = started_at;
}

pub fn diagnosticStartup(stage: StartupDiagnosticStage) void {
    if (!wir.diagnostic_enabled) return;
    const started_at = diagnostic_epoch_ms orelse return;
    const now = zev.monotonicMilliseconds();
    const elapsed = if (now >= started_at) now - started_at else 0;
    var buffer: [160]u8 = undefined;
    const line = formatStartupDiagnostic(&buffer, stage, elapsed) orelse return;
    std.debug.print("{s}\n", .{line});
}

pub fn formatDiagnostic(buffer: []u8, selector: []const u8, phase: []const u8, elapsed_ms: u64) ![]const u8 {
    return try std.fmt.bufPrint(buffer, "[wir-diagnostic] selector={s} phase={s} elapsed_ms={d}", .{ selector, phase, elapsed_ms });
}

pub fn diagnostic(selector: []const u8, phase: []const u8, started_at: u64) void {
    if (!wir.diagnostic_enabled) return;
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

pub fn formatInboundDiagnostic(buffer: []u8, selector: []const u8, has_application_dictionary: bool, elapsed_ms: u64) ?[]const u8 {
    if (!wir.diagnostic_enabled) return null;
    return std.fmt.bufPrint(buffer, "[wir-diagnostic] inbound selector={s} has_application_dictionary={s} elapsed_ms={d}", .{
        safeInboundSelector(selector),
        if (has_application_dictionary) "yes" else "no",
        elapsed_ms,
    }) catch null;
}

pub fn diagnosticInbound(name: []const u8, has_application_dictionary: bool, started_at: u64) void {
    if (!wir.diagnostic_enabled) return;
    var buffer: [192]u8 = undefined;
    const now = zev.monotonicMilliseconds();
    const elapsed = if (now >= started_at) now - started_at else 0;
    const line = formatInboundDiagnostic(&buffer, name, has_application_dictionary, elapsed) orelse return;
    std.debug.print("{s}\n", .{line});
}

pub fn traceFrame(direction: []const u8, label: []const u8, bytes: []const u8) void {
    if (!wir.trace_enabled) return;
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

/// Renders the inspector payload a relay frame carries, so `--trace` shows the commands and events themselves instead of plist bytes.
pub fn describeFrame(allocator: Allocator, bytes: []const u8) ?[]const u8 {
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
