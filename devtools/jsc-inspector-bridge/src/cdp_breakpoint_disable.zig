//! Debugger.disable state transitions, removal cancellation, and disable write-failure rollback.

const std = @import("std");
const transport = @import("inspector_transport");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Bridge = cdp.Bridge;

pub fn disableUrlBreakpoints(self: *Bridge, session: transport.SessionId, relay_id: u64) types.DisableRequest {
    self.mutex.lock();
    const generation = self.next_disable_generation;
    self.next_disable_generation +%= 1;
    if (self.next_disable_generation == 0) self.next_disable_generation = 1;
    const cutoff_key = self.next_breakpoint;
    if (self.pending.getPtr(relay_id)) |pending| {
        pending.disable_generation = generation;
        pending.disable_cutoff_key = cutoff_key;
        pending.disable_event_cutoff = self.deferred_breakpoint_event_sequence;
        pending.disable_cutoff_relay_id = relay_id;
    }
    for (self.url_breakpoints.items) |*breakpoint| if (breakpoint.session == session) {
        breakpoint.remove_cancel_generation = if (breakpoint.remove_client_id != null) generation else 0;
        breakpoint.disable_request_generation = generation;
        breakpoint.active_before_disable = breakpoint.active;
        breakpoint.disable_state_changed = false;
        breakpoint.disable_pending = true;
        breakpoint.disable_write_pending = true;
    };
    self.mutex.unlock();
    return .{ .generation = generation, .cutoff_key = cutoff_key, .cutoff_relay_id = relay_id };
}

pub fn commitDebuggerDisable(self: *Bridge, session: transport.SessionId, request: types.DisableRequest) void {
    self.mutex.lock();
    for (self.url_breakpoints.items) |*breakpoint| {
        if (breakpoint.session != session or breakpoint.key >= request.cutoff_key or breakpoint.disable_request_generation != request.generation or !breakpoint.disable_write_pending) continue;
        breakpoint.active = false;
        breakpoint.disable_write_pending = false;
        breakpoint.disable_request_generation = 0;
        breakpoint.disable_state_changed = false;
    }
    self.mutex.unlock();
}

pub fn cancelPendingRemovesForDisable(self: *Bridge, session: transport.SessionId, request: types.DisableRequest) void {
    while (true) {
        self.mutex.lock();
        var completion: ?types.RemoveCompletion = null;
        for (self.url_breakpoints.items) |*breakpoint| {
            if (breakpoint.session != session or breakpoint.key >= request.cutoff_key or breakpoint.remove_cancel_generation != request.generation) continue;
            breakpoint.remove_cancel_generation = 0;
            if (breakpoint.remove_client_id) |client_id| {
                breakpoint.remove_client_id = null;
                breakpoint.remove_transaction_id = 0;
                breakpoint.remove_started_ms = null;
                breakpoint.remove_failed = false;
                const key = breakpoint.key;
                var pending_id: ?u64 = null;
                var iterator = self.pending.iterator();
                while (iterator.next()) |entry| {
                    const pending = entry.value_ptr;
                    if (pending.session == session and pending.kind == .remove_breakpoint and pending.client_id == client_id) {
                        pending_id = entry.key_ptr.*;
                        break;
                    }
                }
                if (pending_id) |id| {
                    self.removePendingLocked(id);
                    if (breakpoint.remove_pending > 0) breakpoint.remove_pending -= 1;
                }
                completion = .{ .session = session, .client_id = client_id, .success = false };
                self.dropBreakpointIfSettledLocked(key);
                break;
            }
        }
        self.mutex.unlock();
        const value = completion orelse break;
        self.sendRemoveCompletion(value);
    }
}

pub fn clearBreakpointRemovePendingLocked(self: *Bridge, session: transport.SessionId, key: u64) void {
    while (true) {
        var pending_id: ?u64 = null;
        var iterator = self.pending.iterator();
        while (iterator.next()) |entry| {
            const pending = entry.value_ptr;
            if (pending.session != session or pending.breakpoint_key != key) continue;
            if (pending.kind != .remove_breakpoint and pending.kind != .breakpoint_remove) continue;
            pending_id = entry.key_ptr.*;
            break;
        }
        const id = pending_id orelse return;
        self.removePendingLocked(id);
    }
}

pub fn clearBreakpointPendingLocked(self: *Bridge, session: transport.SessionId, key: u64) void {
    while (true) {
        var pending_id: ?u64 = null;
        var iterator = self.pending.iterator();
        while (iterator.next()) |entry| {
            const pending = entry.value_ptr;
            if (pending.session != session or pending.breakpoint_key != key) continue;
            pending_id = entry.key_ptr.*;
            break;
        }
        const id = pending_id orelse return;
        self.removePendingLocked(id);
    }
}

pub fn dropUnconfirmedTimedOutReplayEventsLocked(self: *Bridge, breakpoint: *types.UrlBreakpoint) void {
    self.removeBreakpointCandidatesLocked(breakpoint.key);
}

pub fn restoreDebuggerDisableState(self: *Bridge, session: transport.SessionId, request: types.DisableRequest) bool {
    var restored = false;
    self.mutex.lock();
    var index: usize = 0;
    while (index < self.url_breakpoints.items.len) {
        const breakpoint = &self.url_breakpoints.items[index];
        if (breakpoint.session != session or breakpoint.key >= request.cutoff_key or breakpoint.disable_request_generation != request.generation or !breakpoint.disable_write_pending) {
            index += 1;
            continue;
        }
        if (!breakpoint.disable_state_changed) breakpoint.active = breakpoint.active_before_disable;
        breakpoint.disable_pending = false;
        breakpoint.disable_write_pending = false;
        breakpoint.disable_request_generation = 0;
        breakpoint.disable_state_changed = false;
        if (breakpoint.remove_cancel_generation == request.generation) breakpoint.remove_cancel_generation = 0;
        restored = true;
        const key = breakpoint.key;
        if (!breakpoint.active) {
            self.dropBreakpointIfSettledLocked(key);
            if (index >= self.url_breakpoints.items.len or self.url_breakpoints.items[index].key != key) continue;
        }
        index += 1;
    }
    self.mutex.unlock();
    if (restored) settleRemovesAfterDisableWriteFailure(self, session, request.cutoff_key);
    return restored;
}

fn settleRemovesAfterDisableWriteFailure(self: *Bridge, session: transport.SessionId, cutoff_key: u64) void {
    while (true) {
        self.mutex.lock();
        var completion: ?types.RemoveCompletion = null;
        for (self.url_breakpoints.items) |*breakpoint| {
            if (breakpoint.session != session or breakpoint.key >= cutoff_key or breakpoint.disable_write_pending or breakpoint.remove_cancel_generation != 0) continue;
            const client_id = breakpoint.remove_client_id orelse continue;
            if (breakpoint.disable_confirmed) {
                const key = breakpoint.key;
                breakpoint.remove_client_id = null;
                breakpoint.remove_transaction_id = 0;
                breakpoint.remove_started_ms = null;
                breakpoint.remove_pending = 0;
                breakpoint.remove_failed = false;
                breakpoint.cleanup_failed = false;
                clearBreakpointRemovePendingLocked(self, session, key);
                self.dropBreakpointIfSettledLocked(key);
                completion = .{ .session = session, .client_id = client_id, .success = true };
            } else if (breakpoint.pending == 0 and breakpoint.remove_pending == 0) {
                completion = self.takeRemoveCompletionLocked(breakpoint.key);
            }
            if (completion == null) continue;
            break;
        }
        self.mutex.unlock();
        const value = completion orelse break;
        self.sendRemoveCompletion(value);
    }
}

pub fn handleDebuggerDisableReply(self: *Bridge, session: transport.SessionId, session_generation: u64, generation: u64, cutoff_key: u64, event_cutoff: u64, cutoff_relay_id: u64, object: std.json.ObjectMap) void {
    const confirmed = if (object.get("result")) |result| result == .object and object.get("error") == null else false;
    if (generation == 0 or cutoff_key == 0) return;
    if (confirmed) {
        self.mutex.lock();
        self.clearDirectBreakpointIdsLocked(session, session_generation, cutoff_relay_id);
        self.clearDeferredBreakpointEventsBeforeLocked(session, event_cutoff);
        for (self.url_breakpoints.items) |*breakpoint| if (breakpoint.session == session and breakpoint.key < cutoff_key) {
            breakpoint.disable_confirmed = true;
            breakpoint.disable_pending = false;
            if (!breakpoint.disable_write_pending) breakpoint.disable_request_generation = 0;
            breakpoint.active = false;
            breakpoint.cleanup_failed = false;
            if (breakpoint.remove_cancel_generation == 0) breakpoint.remove_pending = 0;
        };
        self.mutex.unlock();
        while (true) {
            self.mutex.lock();
            var completion: ?types.RemoveCompletion = null;
            for (self.url_breakpoints.items) |*breakpoint| {
                if (breakpoint.session != session or breakpoint.key >= cutoff_key) continue;
                if (breakpoint.remove_cancel_generation != 0) continue;
                const client_id = breakpoint.remove_client_id orelse continue;
                breakpoint.remove_client_id = null;
                breakpoint.remove_transaction_id = 0;
                breakpoint.remove_started_ms = null;
                breakpoint.remove_failed = false;
                breakpoint.cleanup_failed = false;
                breakpoint.disable_pending = false;
                breakpoint.active = false;
                clearBreakpointRemovePendingLocked(self, session, breakpoint.key);
                completion = .{ .session = session, .client_id = client_id, .success = true };
                break;
            }
            self.mutex.unlock();
            const value = completion orelse break;
            self.sendRemoveCompletion(value);
        }
    }
    self.mutex.lock();
    var i: usize = 0;
    while (i < self.url_breakpoints.items.len) {
        const breakpoint = &self.url_breakpoints.items[i];
        if (breakpoint.session != session or breakpoint.key >= cutoff_key) {
            i += 1;
            continue;
        }
        breakpoint.disable_pending = false;
        if (breakpoint.disable_request_generation == generation and !breakpoint.disable_write_pending) breakpoint.disable_request_generation = 0;
        if (!confirmed) {
            if (!breakpoint.disable_confirmed) {
                breakpoint.cleanup_failed = true;
                i += 1;
                continue;
            }
        } else {
            breakpoint.cleanup_failed = false;
            breakpoint.disable_confirmed = true;
            breakpoint.remove_pending = 0;
        }
        if (breakpoint.pending == 0 and breakpoint.remove_pending == 0 and breakpoint.remove_client_id == null and !breakpoint.cleanup_failed and self.deferredEventsReferenceBreakpointLocked(breakpoint)) {
            breakpoint.event_only = true;
            i += 1;
        } else if (breakpoint.pending == 0 and breakpoint.remove_pending == 0 and breakpoint.remove_client_id == null and !breakpoint.cleanup_failed) {
            self.freeUrlBreakpoint(self.url_breakpoints.orderedRemove(i));
        } else i += 1;
    }
    self.mutex.unlock();
    if (!confirmed) self.recheckDeferredBreakpointEvents();
}
