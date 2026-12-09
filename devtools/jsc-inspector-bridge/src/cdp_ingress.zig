//! Bridge pump loop, CDP client message ingress, and request failure cleanup.

const std = @import("std");
const builtin = @import("builtin");
const transport = @import("inspector_transport");
const adapters = @import("cdp_adapters.zig");
const protocol = @import("cdp_protocol.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Bridge = cdp.Bridge;

/// Copies relay notifications into every session until the relay closes.
pub fn pump(self: *Bridge) !void {
    while (true) {
        if (self.relay.isClosed()) return;
        const data = (self.relay.nextData(self.requestWaitMs(500), self.allocator) catch |err| switch (err) {
            // The inspected process is gone, so its relay sender is gone as well and attached clients can only be released.
            error.TargetDisconnected => return self.closeAllSessions(),
            else => return err,
        }) orelse {
            self.checkBreakpointRemoveTimeouts();
            self.checkRecoveryTimeout();
            continue;
        };
        defer self.allocator.free(data);
        self.checkBreakpointRemoveTimeouts();
        self.deliver(data);
        self.checkBreakpointRemoveTimeouts();
        self.checkRecoveryTimeout();
    }
}

pub fn onMessage(self: *Bridge, session_id: transport.SessionId, payload: []const u8) void {
    self.mutex.lock();
    var attached = false;
    var initially_detached = false;
    for (self.sessions.items) |session| {
        if (session.id == session_id) {
            attached = true;
            initially_detached = session.detach_sent;
            break;
        }
    }
    const recovering = if (self.recovery) |recovery| recovery.session == session_id else false;
    self.mutex.unlock();
    // A rejected or already closed session can still have messages in flight; those must not reach the target or shared caller state.
    if (!attached) {
        adapters.logDrop("message from a session that is not attached");
        return;
    }
    if (recovering) {
        var parsed_request = std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch return;
        defer parsed_request.deinit();
        const request_id = if (parsed_request.value == .object) parsed_request.value.object.get("id") orelse std.json.Value{ .null = {} } else std.json.Value{ .null = {} };
        return self.replyError(session_id, request_id, -32000, "Session is detaching while target recovery is pending");
    }
    var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch {
        return self.replyError(session_id, null, -32700, "Parse error");
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |map| map,
        else => return self.replyError(session_id, null, -32600, "Invalid request"),
    };
    const id = object.get("id") orelse return;
    const method = object.get("method") orelse {
        return self.replyError(session_id, id, -32600, "Invalid request");
    };
    const name = switch (method) {
        .string => |text| text,
        else => return self.replyError(session_id, id, -32600, "Invalid request"),
    };
    const params = object.get("params") orelse std.json.Value{ .null = {} };

    if ((initially_detached or self.isSessionDetached(session_id)) and !std.mem.eql(u8, name, "JSBay.detach")) {
        return self.replyError(session_id, id, -32000, "The relay session has been detached");
    }

    if (std.mem.eql(u8, name, "JSBay.detach")) {
        if (id != .integer) return self.replyError(session_id, id, -32600, "Invalid request id");
        if (params != .null and (params != .object or params.object.count() != 0)) {
            return self.replyError(session_id, id, -32602, "JSBay.detach does not accept parameters");
        }
        if (!self.sendExplicitDetach(session_id)) {
            return self.replyError(session_id, id, -32000, "Could not send the relay detach notification");
        }
        return self.replyResult(session_id, id, .empty);
    }

    if (std.mem.eql(u8, name, "Runtime.getProperties")) {
        if (params == .object) {
            if (params.object.get("objectId")) |object_id| {
                if (object_id == .string) {
                    if (self.scopePartner(object_id.string)) |partner| {
                        defer self.allocator.free(partner);
                        return self.startMergedProperties(session_id, id, params, object_id.string, partner);
                    }
                }
            }
        }
    }
    if (!protocol.isRelayMethod(name)) return self.localReply(session_id, id, name);
    if (std.mem.eql(u8, name, "Debugger.getScriptSource")) {
        const known = if (params == .object) switch (params.object.get("scriptId") orelse std.json.Value{ .null = {} }) {
            .string => |script_id| self.scriptKnown(script_id),
            else => false,
        } else false;
        if (!known) return self.replyError(session_id, id, -32602, "Unknown scriptId");
    }

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const translated = protocol.translateParams(arena.allocator(), name, params) catch {
        return self.replyError(session_id, id, -32603, "Translation failed");
    };
    var envelope = std.json.ObjectMap{};
    const client_id: i64 = switch (id) {
        .integer => |value| value,
        else => return self.replyError(session_id, id, -32600, "Invalid request id"),
    };
    const kind = protocol.kindOf(name);
    var breakpoint_key: ?u64 = null;
    var direct_script_id: ?[]const u8 = null;
    var direct_remove_id: ?[]const u8 = null;
    if (kind == .direct_set_breakpoint) {
        if (params == .object) if (params.object.get("location")) |location| {
            if (location == .object) if (location.object.get("scriptId")) |script| {
                if (script == .string) direct_script_id = script.string;
            };
        };
    } else if (kind == .remove_breakpoint and params == .object) {
        if (params.object.get("breakpointId")) |value| {
            if (value == .string) {
                breakpoint_key = self.breakpointKeyByClientId(session_id, value.string);
                if (breakpoint_key == null) direct_remove_id = value.string;
            }
        }
    }
    var relay_id: u64 = 0;
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    if (kind != .set_breakpoint_by_url) {
        relay_id = self.register(session_id, client_id, kind, 0, breakpoint_key, direct_script_id, direct_remove_id);
        if (relay_id == 0) {
            return self.replyError(session_id, id, -32000, "Could not track the request before sending it to the relay");
        }
        envelope.put(arena.allocator(), "id", .{ .integer = @intCast(relay_id) }) catch return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        envelope.put(arena.allocator(), "method", .{ .string = name }) catch return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        if (translated) |value| envelope.put(arena.allocator(), "params", value) catch return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        if (cdp.takeTestRequestAllocationFailure(.serialized_request)) return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        std.json.Stringify.value(std.json.Value{ .object = envelope }, .{}, &writer.writer) catch return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        if (builtin.is_test and std.mem.eql(u8, name, "Debugger.removeBreakpoint")) {
            if (cdp.test_before_remove_url_breakpoint_hook) |hook| hook(cdp.test_before_remove_url_breakpoint_hook_context.?);
        }
    }

    self.frontend_mutex.lock();
    self.mutex.lock();
    var still_attached = false;
    var detached_now = false;
    for (self.sessions.items) |session| if (session.id == session_id) {
        still_attached = true;
        detached_now = session.detach_sent;
        break;
    };
    const recovering_now = self.recovery != null;
    if (!still_attached or recovering_now or (detached_now and !std.mem.eql(u8, name, "JSBay.detach"))) {
        const affected_deferred = if (relay_id != 0) abandonRegisteredRequestLocked(self, session_id, relay_id, kind, breakpoint_key) else false;
        self.mutex.unlock();
        self.frontend_mutex.unlock();
        if (affected_deferred) self.recheckDeferredBreakpointEvents();
        if (recovering_now) return self.replyError(session_id, id, -32000, "Session is detaching while target recovery is pending");
        if (still_attached and detached_now) return self.replyError(session_id, id, -32000, "The relay session has been detached");
        return;
    }
    self.mutex.unlock();

    if (kind == .set_breakpoint_by_url) {
        breakpoint_key = self.rememberUrlBreakpoint(session_id, translated, arena.allocator());
        if (breakpoint_key == null) {
            self.frontend_mutex.unlock();
            return self.replyError(session_id, id, -32000, "Breakpoint state budget exceeded or unavailable");
        }
        relay_id = self.register(session_id, client_id, kind, 0, breakpoint_key, direct_script_id, direct_remove_id);
        if (relay_id == 0) {
            self.mutex.lock();
            self.discardBreakpointLocked(breakpoint_key.?);
            self.mutex.unlock();
            self.frontend_mutex.unlock();
            self.recheckDeferredBreakpointEvents();
            return self.replyError(session_id, id, -32000, "Could not track the request before sending it to the relay");
        }
        envelope.put(arena.allocator(), "id", .{ .integer = @intCast(relay_id) }) catch {
            self.frontend_mutex.unlock();
            return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        };
        envelope.put(arena.allocator(), "method", .{ .string = name }) catch {
            self.frontend_mutex.unlock();
            return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        };
        if (translated) |value| envelope.put(arena.allocator(), "params", value) catch {
            self.frontend_mutex.unlock();
            return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        };
        if (cdp.takeTestRequestAllocationFailure(.serialized_request)) {
            self.frontend_mutex.unlock();
            return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        }
        std.json.Stringify.value(std.json.Value{ .object = envelope }, .{}, &writer.writer) catch {
            self.frontend_mutex.unlock();
            return failRequest(self, name, session_id, client_id, relay_id, kind, breakpoint_key);
        };
    }

    var disable_request: ?types.DisableRequest = null;
    if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) {
        if (params == .object) {
            if (params.object.get("breakpointId")) |breakpoint_id| {
                if (breakpoint_id == .string) switch (self.removeUrlBreakpoint(session_id, breakpoint_id.string, client_id, relay_id, arena.allocator())) {
                    .conflict => {
                        self.mutex.lock();
                        self.removePendingLocked(relay_id);
                        self.mutex.unlock();
                        self.frontend_mutex.unlock();
                        return self.replyError(session_id, id, -32000, "Breakpoint removal is already pending or needs debugger reset");
                    },
                    .url => |matched| breakpoint_key = matched,
                    .direct => breakpoint_key = null,
                };
            }
        }
    } else if (std.mem.eql(u8, name, "Debugger.disable")) {
        disable_request = self.disableUrlBreakpoints(session_id, relay_id);
    }
    if (std.mem.eql(u8, name, "Debugger.stepOut")) {
        self.armStepOut();
    } else if (kind == .resume_like) {
        self.clearCaller();
    }
    if (std.mem.eql(u8, name, "Debugger.removeBreakpoint") and breakpoint_key != null) {
        self.mutex.lock();
        const still_pending = self.pending.contains(relay_id);
        self.mutex.unlock();
        if (!still_pending) {
            self.frontend_mutex.unlock();
            return;
        }
    }
    const sent = self.relay.sendData(&self.target, writer.written());
    if (!sent and std.mem.eql(u8, name, "Debugger.disable")) {
        const failed_disable = self.take(relay_id);
        var restored = false;
        if (disable_request) |request| restored = self.restoreDebuggerDisableState(session_id, request);
        self.frontend_mutex.unlock();
        if (builtin.is_test) if (cdp.test_disable_write_failure_hook) |hook| hook(cdp.test_disable_write_failure_hook_context.?);
        if (failed_disable) |pending_disable| self.freePending(pending_disable);
        if (restored) self.recheckDeferredBreakpointEvents();
        self.replyError(session_id, id, -32000, "Debugger.disable could not be sent to the relay");
        return;
    }
    if (!sent and std.mem.eql(u8, name, "Debugger.removeBreakpoint")) {
        if (breakpoint_key) |key| self.finishBreakpointRemoveFailure(key, relay_id);
    }
    if (!sent and kind == .direct_set_breakpoint) {
        self.mutex.lock();
        const affected_deferred = abandonRegisteredRequestLocked(self, session_id, relay_id, .direct_set_breakpoint, null);
        self.mutex.unlock();
        self.frontend_mutex.unlock();
        if (affected_deferred) self.recheckDeferredBreakpointEvents();
        self.replyError(session_id, id, -32000, "The relay did not accept the breakpoint request");
        return;
    }
    if (!sent and kind == .set_breakpoint_by_url) {
        self.mutex.lock();
        const affected_deferred = abandonRegisteredRequestLocked(self, session_id, relay_id, .set_breakpoint_by_url, breakpoint_key);
        self.mutex.unlock();
        self.frontend_mutex.unlock();
        if (affected_deferred) self.recheckDeferredBreakpointEvents();
        self.replyError(session_id, id, -32000, "The relay did not accept the URL breakpoint request");
        return;
    }
    if (!sent) {
        if (std.mem.eql(u8, name, "Debugger.removeBreakpoint") and breakpoint_key != null) {
            self.frontend_mutex.unlock();
            return;
        }
        if (self.take(relay_id)) |pending| self.freePending(pending);
        self.frontend_mutex.unlock();
        self.replyError(session_id, id, -32000, "The relay could not send the CDP request");
        return;
    }
    if (disable_request) |request| {
        self.commitDebuggerDisable(session_id, request);
        self.cancelPendingRemovesForDisable(session_id, request);
    }
    if (std.mem.eql(u8, name, "Runtime.enable")) self.sendExecutionContext(session_id);
    // A Web Inspector frontend activates breakpoints after enabling the debugger. JSC does not pause at a resolved breakpoint until that switch is on.
    if (std.mem.eql(u8, name, "Debugger.enable")) {
        self.inject("Debugger.setBreakpointsActive", "{\"active\":true}", arena.allocator());
        // JSC only pauses at `debugger` statements when the frontend arms this WebKit-specific switch. CDP has no equivalent command.
        self.inject("Debugger.setPauseOnDebuggerStatements", "{\"enabled\":true}", arena.allocator());
    }
    self.frontend_mutex.unlock();
}

fn failRequest(self: *Bridge, name: []const u8, session_id: transport.SessionId, client_id: i64, relay_id: u64, kind: types.MethodKind, breakpoint_key: ?u64) void {
    if (std.mem.eql(u8, name, "Debugger.removeBreakpoint")) failRegisteredRemove(self, session_id, client_id, relay_id) else failRegisteredRequest(self, session_id, client_id, relay_id, kind, breakpoint_key);
}

fn failRegisteredRemove(self: *Bridge, session: transport.SessionId, client_id: i64, relay_id: u64) void {
    self.mutex.lock();
    self.removePendingLocked(relay_id);
    self.mutex.unlock();
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Could not prepare breakpoint removal request\"}}}}", .{client_id}) catch {
        self.frontend.closeSession(session);
        return;
    };
    if (!self.frontend.sendText(session, json)) self.frontend.closeSession(session);
}

fn failRegisteredRequest(self: *Bridge, session: transport.SessionId, client_id: i64, relay_id: u64, kind: types.MethodKind, breakpoint_key: ?u64) void {
    self.mutex.lock();
    const affected_deferred = abandonRegisteredRequestLocked(self, session, relay_id, kind, breakpoint_key);
    self.mutex.unlock();
    if (affected_deferred) self.recheckDeferredBreakpointEvents();
    self.replyError(session, .{ .integer = client_id }, -32000, "Could not prepare the request for the relay");
}

pub fn abandonRegisteredRequestLocked(self: *Bridge, session: transport.SessionId, relay_id: u64, kind: types.MethodKind, breakpoint_key: ?u64) bool {
    self.removePendingLocked(relay_id);
    var affected_deferred = false;
    if (kind == .set_breakpoint_by_url) if (breakpoint_key) |key| {
        self.discardBreakpointLocked(key);
        affected_deferred = true;
    };
    for (self.deferred_breakpoint_events.items) |*event| {
        if (event.owner != session) continue;
        var index: usize = 0;
        while (index < event.replay_candidates.items.len) {
            if (event.replay_candidates.items[index].relay_id == relay_id) {
                event.unconfirmed_candidate = true;
                _ = event.replay_candidates.orderedRemove(index);
                affected_deferred = true;
            } else index += 1;
        }
    }
    return affected_deferred;
}
