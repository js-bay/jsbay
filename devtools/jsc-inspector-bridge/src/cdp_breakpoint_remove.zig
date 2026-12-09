//! URL and direct breakpoint removal transactions, alias cleanup, and bounded removal timeout sweepers.

const std = @import("std");
const builtin = @import("builtin");
const transport = @import("inspector_transport");
const protocol = @import("cdp_protocol.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

pub fn removeUrlBreakpoint(self: *Bridge, session: transport.SessionId, breakpoint_id: []const u8, client_id: i64, relay_id: u64, allocator: Allocator) types.RemoveLookupOutcome {
    var remove_ids: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (remove_ids.items) |id| self.allocator.free(id);
        remove_ids.deinit(self.allocator);
    }
    self.mutex.lock();
    const remove_started_ms = protocol.monotonicNowMs();
    var matched_key: ?u64 = null;
    var transaction_id: ?u64 = null;
    var state_failed = false;
    const target_breakpoint: ?*types.UrlBreakpoint = blk: {
        for ([_]u8{ 0, 1, 2 }) |pass| {
            for (self.url_breakpoints.items) |*candidate| {
                if (candidate.session != session or candidate.event_only) continue;
                if (pass == 0 and (candidate.disable_confirmed or !candidate.active)) continue;
                if (pass == 1 and candidate.disable_confirmed) continue;
                if (candidate.canonical_id != null and std.mem.eql(u8, candidate.canonical_id.?, breakpoint_id)) break :blk candidate;
            }
        }
        break :blk null;
    };
    if (target_breakpoint) |breakpoint| {
        if (breakpoint.remove_client_id != null or breakpoint.cleanup_failed or breakpoint.disable_confirmed) {
            self.mutex.unlock();
            return .conflict;
        }
        const pending = self.pending.getPtr(relay_id) orelse {
            self.mutex.unlock();
            return .conflict;
        };
        if (pending.direct_remove_id) |old_direct_id| {
            self.allocator.free(old_direct_id);
            pending.direct_remove_id = null;
        }
        pending.direct_remove_revision = null;
        pending.breakpoint_key = breakpoint.key;
        pending.breakpoint_remove_aggregate = true;
        breakpoint.active = false;
        if (breakpoint.disable_pending) breakpoint.disable_state_changed = true;
        var token = self.next_remove_transaction_id;
        self.next_remove_transaction_id +%= 1;
        if (self.next_remove_transaction_id == 0) self.next_remove_transaction_id = 1;
        if (token == 0) {
            token = self.next_remove_transaction_id;
            self.next_remove_transaction_id +%= 1;
            if (self.next_remove_transaction_id == 0) self.next_remove_transaction_id = 1;
        }
        breakpoint.remove_client_id = client_id;
        breakpoint.remove_transaction_id = token;
        breakpoint.remove_started_ms = remove_started_ms;
        breakpoint.remove_failed = false;
        breakpoint.remove_pending += 1;
        matched_key = breakpoint.key;
        transaction_id = token;
        for (breakpoint.aliases.items) |alias| {
            if (std.mem.eql(u8, alias, breakpoint_id)) continue;
            const copy = self.allocator.dupe(u8, alias) catch {
                state_failed = true;
                continue;
            };
            remove_ids.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                state_failed = true;
            };
        }
        if (state_failed) {
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
        }
    }
    var pending_missing = false;
    if (matched_key) |key| self.dropBreakpointIfSettledLocked(key) else if (self.pending.getPtr(relay_id)) |pending| {
        pending.breakpoint_key = null;
        pending.breakpoint_remove_aggregate = false;
    } else {
        pending_missing = true;
    }
    self.mutex.unlock();
    if (pending_missing) return .conflict;
    if (matched_key) |key| {
        self.relay.wakeNext();
        for (remove_ids.items) |id| injectBreakpointRemoveLocked(self, session, key, id, allocator, false, transaction_id.?);
        return .{ .url = key };
    }
    return .direct;
}

pub fn injectBreakpointRemove(self: *Bridge, session: transport.SessionId, key: u64, breakpoint_id: []const u8, allocator: Allocator, transaction_id: ?u64) void {
    self.frontend_mutex.lock();
    defer self.frontend_mutex.unlock();
    self.mutex.lock();
    var attached = false;
    for (self.sessions.items) |candidate| if (candidate.id == session) {
        attached = true;
        break;
    };
    self.mutex.unlock();
    if (!attached) return;
    injectBreakpointRemoveLocked(self, session, key, breakpoint_id, allocator, true, transaction_id);
}

pub fn injectBreakpointRemoveLocked(self: *Bridge, session: transport.SessionId, key: u64, breakpoint_id: []const u8, allocator: Allocator, reserved: bool, transaction_id: ?u64) void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var params = std.json.ObjectMap{};
    params.put(arena.allocator(), "breakpointId", .{ .string = breakpoint_id }) catch {
        if (reserved) failBreakpointRemoveReservation(self, key) else recordBreakpointRemoveFailure(self, key);
        return;
    };
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    std.json.Stringify.value(std.json.Value{ .object = params }, .{}, &writer.writer) catch {
        if (reserved) failBreakpointRemoveReservation(self, key) else recordBreakpointRemoveFailure(self, key);
        return;
    };
    injectForSession(self, session, "Debugger.removeBreakpoint", writer.written(), .breakpoint_remove, key, reserved, transaction_id, arena.allocator());
}

fn injectForSession(self: *Bridge, session: transport.SessionId, method: []const u8, params_json: []const u8, kind: types.MethodKind, breakpoint_key: u64, reserved: bool, transaction_id: ?u64, allocator: Allocator) void {
    self.mutex.lock();
    const breakpoint = self.findBreakpointLocked(breakpoint_key) orelse {
        self.mutex.unlock();
        return;
    };
    if (transaction_id) |expected| {
        if (breakpoint.remove_transaction_id != expected or breakpoint.remove_client_id == null) {
            if (!reserved) {
                self.mutex.unlock();
                return;
            }
            if (breakpoint.disable_confirmed) {
                if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
                self.dropBreakpointIfSettledLocked(breakpoint_key);
                self.mutex.unlock();
                return;
            }
            if (breakpoint.remove_timed_out) breakpoint.remove_pending += 1;
        }
    }
    if (!reserved) breakpoint.remove_pending += 1;
    const relay_id = self.next_id;
    self.next_id += 1;
    self.pending.put(self.allocator, relay_id, .{ .session = session, .session_generation = self.sessionGenerationLocked(session) orelse 0, .kind = kind, .breakpoint_key = breakpoint_key, .internal = true }) catch {
        if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
        if (!breakpoint.disable_confirmed) {
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
        }
        const completion = takeRemoveCompletionLocked(self, breakpoint_key);
        self.dropBreakpointIfSettledLocked(breakpoint_key);
        self.mutex.unlock();
        if (completion) |value| sendRemoveCompletion(self, value);
        return;
    };
    self.mutex.unlock();
    const json = std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ relay_id, method, params_json }) catch {
        finishBreakpointRemoveFailure(self, breakpoint_key, relay_id);
        return;
    };
    if (!self.relay.sendData(&self.target, json) and kind == .breakpoint_remove) finishBreakpointRemoveFailure(self, breakpoint_key, relay_id);
}

pub fn finishBreakpointRemoveFailure(self: *Bridge, key: u64, relay_id: u64) void {
    self.mutex.lock();
    self.removePendingLocked(relay_id);
    var completion: ?types.RemoveCompletion = null;
    if (self.findBreakpointLocked(key)) |breakpoint| {
        if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
        if (!breakpoint.disable_confirmed) {
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
        }
        completion = takeRemoveCompletionLocked(self, key);
        self.dropBreakpointIfSettledLocked(key);
    }
    self.mutex.unlock();
    if (completion) |value| sendRemoveCompletion(self, value);
}

fn failBreakpointRemoveReservation(self: *Bridge, key: u64) void {
    self.mutex.lock();
    var completion: ?types.RemoveCompletion = null;
    if (self.findBreakpointLocked(key)) |breakpoint| {
        if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
        if (!breakpoint.disable_confirmed) {
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
        }
        completion = takeRemoveCompletionLocked(self, key);
        self.dropBreakpointIfSettledLocked(key);
    }
    self.mutex.unlock();
    if (completion) |value| sendRemoveCompletion(self, value);
}

fn recordBreakpointRemoveFailure(self: *Bridge, key: u64) void {
    self.mutex.lock();
    var completion: ?types.RemoveCompletion = null;
    if (self.findBreakpointLocked(key)) |breakpoint| {
        if (!breakpoint.disable_confirmed) {
            breakpoint.cleanup_failed = true;
            breakpoint.remove_failed = true;
        }
        completion = takeRemoveCompletionLocked(self, key);
        self.dropBreakpointIfSettledLocked(key);
    }
    self.mutex.unlock();
    if (completion) |value| sendRemoveCompletion(self, value);
}

pub fn takeRemoveCompletionLocked(self: *Bridge, key: u64) ?types.RemoveCompletion {
    const breakpoint = self.findBreakpointLocked(key) orelse return null;
    const client_id = breakpoint.remove_client_id orelse return null;
    const session = breakpoint.session;
    if (breakpoint.pending != 0 or breakpoint.remove_pending != 0 or breakpoint.remove_cancel_generation != 0) return null;
    breakpoint.remove_client_id = null;
    breakpoint.remove_transaction_id = 0;
    breakpoint.remove_started_ms = null;
    const success = !breakpoint.remove_failed and !breakpoint.cleanup_failed;
    breakpoint.remove_failed = false;
    if (success) {
        breakpoint.cleanup_failed = false;
        self.dropBreakpointIfSettledLocked(key);
    } else {
        breakpoint.cleanup_failed = true;
    }
    return .{ .session = session, .client_id = client_id, .success = success };
}

pub fn handleBreakpointRemoveReply(self: *Bridge, key: u64, object: std.json.ObjectMap) types.RemoveReplyOutcome {
    self.mutex.lock();
    defer self.mutex.unlock();
    const breakpoint = self.findBreakpointLocked(key) orelse return .{ .tracked = false, .completion = null };
    const tracked = breakpoint.remove_client_id != null;
    if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
    const succeeded = if (object.get("result")) |result| result == .object and object.get("error") == null else false;
    if (!succeeded and !breakpoint.disable_confirmed) {
        breakpoint.cleanup_failed = true;
        breakpoint.remove_failed = true;
    }
    const completion = takeRemoveCompletionLocked(self, key);
    self.dropBreakpointIfSettledLocked(key);
    return .{ .tracked = tracked, .completion = completion };
}

pub fn sendRemoveCompletion(self: *Bridge, completion: types.RemoveCompletion) void {
    var buffer: [192]u8 = undefined;
    const json = if (completion.success)
        std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"result\":{{}}}}", .{completion.client_id}) catch return self.frontend.closeSession(completion.session)
    else if (completion.timed_out)
        std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Timed out waiting for confirmation that every breakpoint instance was removed\"}}}}", .{completion.client_id}) catch return self.frontend.closeSession(completion.session)
    else
        std.fmt.bufPrint(&buffer, "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Could not remove every breakpoint instance\"}}}}", .{completion.client_id}) catch return self.frontend.closeSession(completion.session);
    if (!self.frontend.sendText(completion.session, json)) self.frontend.closeSession(completion.session);
}

pub fn checkBreakpointRemoveTimeoutsAt(self: *Bridge, now_ms: i64) void {
    checkBreakpointRemoveTimeoutsAtInternal(self, now_ms);
}

pub fn checkBreakpointRemoveTimeouts(self: *Bridge) void {
    checkBreakpointRemoveTimeoutsAtInternal(self, null);
}

fn checkBreakpointRemoveTimeoutsAtInternal(self: *Bridge, now_ms: ?i64) void {
    var completions: [types.max_scripts]types.RemoveCompletion = undefined;
    var completion_count: usize = 0;
    var has_deferred_events = false;
    self.mutex.lock();
    const sampled_now_ms = now_ms orelse protocol.monotonicNowMs();
    for (self.url_breakpoints.items) |*breakpoint| {
        const client_id = breakpoint.remove_client_id orelse continue;
        if (!protocol.removeRequestExpired(breakpoint.remove_started_ms, sampled_now_ms, self.request_timeout_ms)) continue;
        const confirmed_by_disable = breakpoint.disable_confirmed;
        self.dropUnconfirmedTimedOutReplayEventsLocked(breakpoint);
        breakpoint.remove_client_id = null;
        breakpoint.remove_transaction_id = 0;
        breakpoint.remove_started_ms = null;
        breakpoint.remove_timed_out = true;
        breakpoint.remove_failed = !confirmed_by_disable;
        breakpoint.cleanup_failed = !confirmed_by_disable;
        breakpoint.active = false;
        breakpoint.pending = 0;
        breakpoint.remove_pending = 0;
        self.clearBreakpointPendingLocked(breakpoint.session, breakpoint.key);
        if (completion_count < completions.len) {
            completions[completion_count] = .{ .session = breakpoint.session, .client_id = client_id, .success = confirmed_by_disable, .timed_out = !confirmed_by_disable };
            completion_count += 1;
        }
    }
    has_deferred_events = self.deferred_breakpoint_events.items.len != 0;
    self.dropSettledBreakpointsWithoutDeferredReferencesLocked();
    self.mutex.unlock();
    for (completions[0..completion_count]) |completion| sendRemoveCompletion(self, completion);
    if (completion_count > 0 and has_deferred_events) self.recheckDeferredBreakpointEvents();
}

pub fn requestWaitMs(self: *Bridge, max_wait_ms: u64) u64 {
    self.mutex.lock();
    defer self.mutex.unlock();
    var has_removal_deadline = false;
    for (self.url_breakpoints.items) |breakpoint| {
        if (breakpoint.remove_client_id != null) {
            has_removal_deadline = true;
            break;
        }
    }
    if (!has_removal_deadline) return max_wait_ms;
    const now_ms = protocol.monotonicNowMs() orelse return 0;
    var wait_ms = max_wait_ms;
    for (self.url_breakpoints.items) |breakpoint| {
        if (breakpoint.remove_client_id == null) continue;
        wait_ms = @min(wait_ms, protocol.removeRequestRemainingMs(breakpoint.remove_started_ms, now_ms, self.request_timeout_ms));
    }
    return wait_ms;
}

comptime {
    _ = builtin;
}
