//! Pure CDP-to-relay method mapping, parameter translation, reply rewriting, and timeout clock arithmetic.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("cdp_types.zig");

const Allocator = std.mem.Allocator;

const cdp = @import("cdp.zig");

pub fn kindOf(name: []const u8) types.MethodKind {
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

pub fn monotonicNowMs() ?i64 {
    if (builtin.is_test) {
        if (cdp.test_monotonic_failure) return null;
        if (cdp.test_monotonic_now_ms) |now_ms| {
            if (cdp.test_monotonic_sample_hook) |hook| hook(cdp.test_monotonic_sample_context.?, now_ms);
            return now_ms;
        }
    }
    var timestamp: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &timestamp) != 0) return null;
    return @as(i64, @intCast(timestamp.sec)) * 1000 + @as(i64, @intCast(@divTrunc(timestamp.nsec, std.time.ns_per_ms)));
}

pub fn removeRequestExpired(started_ms: ?i64, now_ms: ?i64, timeout_ms: u64) bool {
    return removeRequestRemainingMs(started_ms, now_ms, timeout_ms) == 0;
}

pub fn removeRequestRemainingMs(started_ms: ?i64, now_ms: ?i64, timeout_ms: u64) u64 {
    const started = started_ms orelse return 0;
    const now = now_ms orelse return 0;
    if (now < started) return 0;
    const elapsed = std.math.sub(i64, now, started) catch return 0;
    const elapsed_ms: u64 = @intCast(elapsed);
    return if (elapsed_ms >= timeout_ms) 0 else timeout_ms - elapsed_ms;
}

pub fn isRelayMethod(name: []const u8) bool {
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

pub fn translateParams(allocator: Allocator, method: []const u8, params: std.json.Value) !?std.json.Value {
    if (params != .object) return null;
    const source = params.object;
    if (std.mem.eql(u8, method, "Debugger.setBreakpointByUrl") or std.mem.eql(u8, method, "Debugger.setBreakpoint") or std.mem.eql(u8, method, "Debugger.continueToLocation")) {
        var filtered = std.json.ObjectMap{};
        var iterator = source.iterator();
        while (iterator.next()) |entry| try filtered.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
        if (source.get("condition")) |condition| {
            var options = std.json.ObjectMap{};
            try options.put(allocator, "condition", condition);
            try filtered.put(allocator, "options", .{ .object = options });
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
            if (source.get(key)) |value| try filtered.put(allocator, key, value);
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
                try filtered.put(allocator, "doNotPauseOnExceptionsAndMuteConsole", .{ .bool = true });
            }
        }
        return .{ .object = filtered };
    }
    return .{ .object = source };
}

pub fn postProcessReply(allocator: Allocator, object: std.json.ObjectMap, kind: types.MethodKind) !std.json.ObjectMap {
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
