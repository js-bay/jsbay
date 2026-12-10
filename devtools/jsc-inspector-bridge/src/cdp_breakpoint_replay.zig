//! URL breakpoint registration, late script replay queueing, and initial/replay reply handling.

const std = @import("std");
const builtin = @import("builtin");
const transport = @import("inspector_transport");
const json_scan = @import("cdp_json_scan.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

pub fn rememberUrlBreakpoint(self: *Bridge, session: transport.SessionId, params: ?std.json.Value, allocator: Allocator) ?u64 {
    const value = params orelse return null;
    if (value != .object) return null;
    const literal = value.object.get("url");
    const regex = value.object.get("urlRegex");
    const pattern = literal orelse regex orelse return null;
    if (pattern != .string) return null;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(value, .{}, &writer.writer) catch return null;
    const url = self.allocator.dupe(u8, pattern.string) catch return null;
    const params_json = self.allocator.dupe(u8, writer.written()) catch {
        self.allocator.free(url);
        return null;
    };
    self.mutex.lock();
    var attached_and_open = false;
    for (self.sessions.items) |s| if (s.id == session and !s.detach_sent) {
        attached_and_open = true;
        break;
    };
    if (!attached_and_open or self.recovery != null or self.url_breakpoints.items.len >= types.max_scripts) {
        self.mutex.unlock();
        self.allocator.free(url);
        self.allocator.free(params_json);
        return null;
    }
    const key = self.next_breakpoint;
    self.next_breakpoint += 1;
    self.url_breakpoints.append(self.allocator, .{
        .key = key,
        .session = session,
        .url = url,
        .is_regex = literal == null,
        .params_json = params_json,
    }) catch {
        self.mutex.unlock();
        self.allocator.free(url);
        self.allocator.free(params_json);
        return null;
    };
    const breakpoint = &self.url_breakpoints.items[self.url_breakpoints.items.len - 1];
    var scripts = self.scripts.iterator();
    while (scripts.next()) |entry| {
        if (!breakpoint.is_regex and !std.mem.eql(u8, breakpoint.url, entry.value_ptr.url)) continue;
        const id_copy = self.allocator.dupe(u8, entry.key_ptr.*) catch {
            self.discardBreakpointLocked(key);
            self.mutex.unlock();
            return null;
        };
        const url_copy = self.allocator.dupe(u8, entry.value_ptr.url) catch {
            self.allocator.free(id_copy);
            self.discardBreakpointLocked(key);
            self.mutex.unlock();
            return null;
        };
        const parsed = breakpoint.pending_scripts.getOrPut(self.allocator, id_copy) catch {
            self.allocator.free(id_copy);
            self.allocator.free(url_copy);
            self.discardBreakpointLocked(key);
            self.mutex.unlock();
            return null;
        };
        if (parsed.found_existing) {
            self.allocator.free(id_copy);
            self.allocator.free(url_copy);
        } else parsed.value_ptr.* = url_copy;
    }
    if (self.breakpointStateBytesLocked() > types.max_breakpoint_state_bytes) {
        self.discardBreakpointLocked(key);
        self.mutex.unlock();
        return null;
    }
    self.mutex.unlock();
    return key;
}

fn isSessionActiveLocked(self: *Bridge, session: transport.SessionId) bool {
    for (self.sessions.items) |entry| {
        if (entry.id == session) return !entry.detach_sent;
    }
    return false;
}

pub fn replayBreakpointsForScript(self: *Bridge, script_id: []const u8, url: []const u8, allocator: Allocator) void {
    var keys: std.ArrayListUnmanaged(u64) = .empty;
    var overflow_session: ?transport.SessionId = null;
    defer keys.deinit(allocator);
    self.mutex.lock();
    for (self.url_breakpoints.items) |*breakpoint| {
        if (!breakpoint.active) continue;
        if (!isSessionActiveLocked(self, breakpoint.session)) continue;
        if (!breakpoint.is_regex and !std.mem.eql(u8, breakpoint.url, url)) continue;
        if (!breakpoint.ready) {
            if (breakpoint.pending_scripts.count() >= types.max_scripts and !breakpoint.pending_scripts.contains(script_id)) {
                overflow_session = breakpoint.session;
                break;
            }
            const id_copy = self.allocator.dupe(u8, script_id) catch {
                overflow_session = breakpoint.session;
                break;
            };
            const url_copy = self.allocator.dupe(u8, url) catch {
                self.allocator.free(id_copy);
                overflow_session = breakpoint.session;
                break;
            };
            const parsed = breakpoint.pending_scripts.getOrPut(self.allocator, id_copy) catch {
                self.allocator.free(id_copy);
                self.allocator.free(url_copy);
                overflow_session = breakpoint.session;
                break;
            };
            if (parsed.found_existing) {
                self.allocator.free(id_copy);
                self.allocator.free(url_copy);
            } else parsed.value_ptr.* = url_copy;
            if (self.breakpointStateBytesLocked() > types.max_breakpoint_state_bytes) {
                overflow_session = breakpoint.session;
                break;
            }
            continue;
        }
        if (!breakpoint.replay_needed) continue;
        keys.append(allocator, breakpoint.key) catch {
            overflow_session = breakpoint.session;
            break;
        };
    }
    self.mutex.unlock();
    if (overflow_session) |session| {
        self.failBreakpointSession(session, "breakpoint script tracking limit exceeded");
        return;
    }
    for (keys.items) |key| queueBreakpointReplay(self, key, script_id, url, allocator);
}

fn queueBreakpointReplay(self: *Bridge, key: u64, script_id: []const u8, script_url: []const u8, allocator: Allocator) void {
    self.frontend_mutex.lock();

    self.mutex.lock();
    const breakpoint = self.findBreakpointLocked(key) orelse {
        const settled = removeInitialReplayCandidateLocked(self, key, script_id);
        self.mutex.unlock();
        self.frontend_mutex.unlock();
        if (settled) self.recheckDeferredBreakpointEvents();
        return;
    };
    if (!breakpoint.active or !breakpoint.ready or !breakpoint.replay_needed or !isSessionActiveLocked(self, breakpoint.session) or (!breakpoint.is_regex and !std.mem.eql(u8, breakpoint.url, script_url))) {
        const settled = removeInitialReplayCandidateLocked(self, key, script_id);
        self.mutex.unlock();
        self.frontend_mutex.unlock();
        if (settled) self.recheckDeferredBreakpointEvents();
        return;
    }
    const session = breakpoint.session;
    const script_copy = self.allocator.dupe(u8, script_id) catch {
        self.mutex.unlock();
        self.failBreakpointSessionLocked(session, "could not retain breakpoint script state; target recovery requested");
        self.frontend_mutex.unlock();
        return;
    };
    const seen = breakpoint.scripts.getOrPut(self.allocator, script_copy) catch {
        self.allocator.free(script_copy);
        self.mutex.unlock();
        self.failBreakpointSessionLocked(session, "could not retain breakpoint script state; target recovery requested");
        self.frontend_mutex.unlock();
        return;
    };
    if (!seen.found_existing and breakpoint.scripts.count() > types.max_scripts) {
        if (breakpoint.scripts.fetchRemove(script_id)) |removed| self.allocator.free(removed.key);
        self.mutex.unlock();
        self.failBreakpointSessionLocked(session, "breakpoint script tracking limit exceeded");
        self.frontend_mutex.unlock();
        return;
    }
    if (!seen.found_existing and self.breakpointStateBytesLocked() > types.max_breakpoint_state_bytes) {
        if (breakpoint.scripts.fetchRemove(script_id)) |removed| self.allocator.free(removed.key);
        self.mutex.unlock();
        self.failBreakpointSessionLocked(session, "breakpoint state byte budget exceeded");
        self.frontend_mutex.unlock();
        return;
    }
    if (seen.found_existing) {
        self.allocator.free(script_copy);
        self.mutex.unlock();
        self.frontend_mutex.unlock();
        return;
    }
    breakpoint.pending += 1;
    seen.value_ptr.* = .pending;
    const relay_id = registerBreakpointReplayLocked(self, breakpoint.session, key, seen.key_ptr.*);
    if (relay_id == 0) {
        breakpoint.pending -= 1;
        const removed = breakpoint.scripts.fetchRemove(script_id) orelse unreachable;
        self.allocator.free(removed.key);
        self.mutex.unlock();
        self.failBreakpointSessionLocked(session, "could not track breakpoint replay; target recovery requested");
        self.frontend_mutex.unlock();
        return;
    }
    const params_json = self.allocator.dupe(u8, breakpoint.params_json) catch {
        self.removePendingLocked(relay_id);
        breakpoint.pending -= 1;
        self.dropBreakpointIfSettledLocked(key);
        self.mutex.unlock();
        self.failBreakpointSessionLocked(session, "could not retain breakpoint replay parameters; target recovery requested");
        self.frontend_mutex.unlock();
        return;
    };
    self.mutex.unlock();

    const json = std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{s}}}", .{ relay_id, params_json }) catch {
        self.allocator.free(params_json);
        finishBreakpointReplayFailure(self, key, relay_id);
        self.failBreakpointSessionLocked(session, "could not create breakpoint replay; target recovery requested");
        self.frontend_mutex.unlock();
        return;
    };
    defer allocator.free(json);
    defer self.allocator.free(params_json);
    if (!self.relay.sendData(&self.target, json)) {
        finishBreakpointReplayFailure(self, key, relay_id);
        self.failBreakpointSessionLocked(session, "relay did not accept a breakpoint replay; target recovery requested");
    }
    self.frontend_mutex.unlock();
}

fn removeInitialReplayCandidateLocked(self: *Bridge, key: u64, script_id: []const u8) bool {
    var removed = false;
    for (self.deferred_breakpoint_events.items) |*event| {
        if (!std.mem.eql(u8, event.script_id, script_id)) continue;
        var index: usize = 0;
        while (index < event.replay_candidates.items.len) {
            const candidate = event.replay_candidates.items[index];
            if (candidate.breakpoint_key == key and candidate.phase == .initial) {
                _ = event.replay_candidates.orderedRemove(index);
                removed = true;
            } else index += 1;
        }
    }
    return removed;
}

fn registerBreakpointReplayLocked(self: *Bridge, session: transport.SessionId, key: u64, script_id: []const u8) u64 {
    const relay_id = self.next_id;
    self.next_id += 1;
    const owned_script_id = self.allocator.dupe(u8, script_id) catch return 0;
    self.pending.put(self.allocator, relay_id, .{
        .session = session,
        .session_generation = self.sessionGenerationLocked(session) orelse 0,
        .kind = .breakpoint_replay,
        .breakpoint_key = key,
        .breakpoint_script_id = owned_script_id,
        .internal = true,
    }) catch {
        self.allocator.free(owned_script_id);
        return 0;
    };
    for (self.deferred_breakpoint_events.items) |*event| {
        if (event.owner != session or !std.mem.eql(u8, event.script_id, script_id)) continue;
        var had_initial = false;
        var candidate_index: usize = 0;
        while (candidate_index < event.replay_candidates.items.len) {
            const candidate = event.replay_candidates.items[candidate_index];
            if (candidate.breakpoint_key == key and candidate.phase == .initial) {
                had_initial = true;
                _ = event.replay_candidates.orderedRemove(candidate_index);
            } else candidate_index += 1;
        }
        if (!had_initial) continue;
        if (!self.addReplayCandidateLocked(event, .{ .relay_id = relay_id, .breakpoint_key = key, .phase = .replay })) {
            self.removePendingLocked(relay_id);
            return 0;
        }
    }
    return relay_id;
}

fn finishBreakpointReplayFailure(self: *Bridge, key: u64, relay_id: u64) void {
    self.mutex.lock();
    self.removePendingLocked(relay_id);
    if (self.findBreakpointLocked(key)) |breakpoint| {
        if (breakpoint.pending > 0) breakpoint.pending -= 1;
        self.dropBreakpointIfSettledLocked(key);
    }
    self.mutex.unlock();
}

pub fn handleInitialBreakpointReply(self: *Bridge, key: u64, relay_id: u64, object: std.json.ObjectMap, allocator: Allocator) bool {
    const ReplayScript = struct { id: []u8, url: []u8 };
    var replay_all: std.ArrayListUnmanaged(ReplayScript) = .empty;
    defer {
        for (replay_all.items) |script| {
            self.allocator.free(script.id);
            self.allocator.free(script.url);
        }
        replay_all.deinit(self.allocator);
    }
    var remove_id: ?[]u8 = null;
    var remove_transaction_id: ?u64 = null;
    defer if (remove_id) |owned| self.allocator.free(owned);
    var state_failure_session: ?transport.SessionId = null;
    self.mutex.lock();
    const breakpoint = self.findBreakpointLocked(key) orelse {
        self.mutex.unlock();
        return true;
    };
    if (breakpoint.pending > 0) breakpoint.pending -= 1;
    const result = object.get("result");
    const id = if (result != null and result.? == .object) result.?.object.get("breakpointId") else null;
    if (id != null and id.? == .string) {
        const value = id.?;
        const logically_active = breakpoint.active;
        if (!self.addBreakpointAliasLocked(breakpoint, value.string) and !self.breakpointHasAliasLocked(breakpoint, value.string)) state_failure_session = breakpoint.session;
        breakpoint.ready = true;
        breakpoint.replay_needed = if (result.?.object.get("locations")) |locations| locations == .array and locations.array.items.len == 0 else false;
        if (!logically_active) {
            remove_id = self.allocator.dupe(u8, value.string) catch null;
            if (remove_id != null) {
                breakpoint.remove_pending += 1;
                if (breakpoint.remove_client_id != null) remove_transaction_id = breakpoint.remove_transaction_id;
            } else {
                state_failure_session = breakpoint.session;
            }
        }
        if (logically_active and breakpoint.replay_needed) {
            var iterator = breakpoint.pending_scripts.iterator();
            while (iterator.next()) |entry| {
                const script_id = self.allocator.dupe(u8, entry.key_ptr.*) catch {
                    state_failure_session = breakpoint.session;
                    break;
                };
                const script_url = self.allocator.dupe(u8, entry.value_ptr.*) catch {
                    self.allocator.free(script_id);
                    state_failure_session = breakpoint.session;
                    break;
                };
                replay_all.append(self.allocator, .{ .id = script_id, .url = script_url }) catch {
                    self.allocator.free(script_id);
                    self.allocator.free(script_url);
                    state_failure_session = breakpoint.session;
                    break;
                };
            }
        }
        self.clearPendingScriptsLocked(breakpoint);
    } else {
        if (breakpoint.disable_pending) breakpoint.disable_state_changed = true;
        breakpoint.active = false;
    }
    const initial_failed = object.get("error") != null or id == null or id.? != .string;
    for (self.deferred_breakpoint_events.items) |*event| {
        var has_replay = false;
        for (replay_all.items) |script| {
            if (std.mem.eql(u8, script.id, event.script_id)) has_replay = true;
        }
        if (has_replay) continue;
        if (id) |value| if (value == .string and json_scan.deferredEventHasBreakpointId(event.breakpoint_ids, value.string)) {
            if (!self.bindDeferredBreakpointAliasLocked(breakpoint.session, event.script_id, relay_id, value.string, breakpoint.canonical_id orelse value.string)) state_failure_session = breakpoint.session;
        };
        self.removeDeferredCandidateLocked(event, relay_id, initial_failed);
    }
    const session = breakpoint.session;
    self.dropBreakpointIfSettledLocked(key);
    self.mutex.unlock();
    if (state_failure_session) |failed_session| {
        self.failBreakpointSession(failed_session, "breakpoint state byte budget exceeded");
        return false;
    }
    if (remove_id) |owned| {
        if (builtin.is_test) if (cdp.test_before_reserved_remove_hook) |hook| hook(cdp.test_before_reserved_remove_hook_context.?);
        self.injectBreakpointRemove(session, key, owned, allocator, remove_transaction_id);
        self.discardDeferredBreakpointEvents(owned);
    }
    if (builtin.is_test) if (cdp.test_initial_replay_transition_hook) |hook| hook(cdp.test_initial_replay_transition_hook_context.?);
    for (replay_all.items) |script| queueBreakpointReplay(self, key, script.id, script.url, allocator);
    self.recheckDeferredBreakpointEvents();
    return true;
}

pub fn handleBreakpointReplayReply(self: *Bridge, key: u64, relay_id: u64, script_id: ?[]const u8, object: std.json.ObjectMap, allocator: Allocator) void {
    var remove_id: ?[]u8 = null;
    var remove_transaction_id: ?u64 = null;
    defer if (remove_id) |owned| self.allocator.free(owned);
    var state_failure_session: ?transport.SessionId = null;
    var replay_failure_session: ?transport.SessionId = null;
    var replay_succeeded = false;
    var remove_completion: ?types.RemoveCompletion = null;
    self.mutex.lock();
    const breakpoint = self.findBreakpointLocked(key) orelse {
        self.mutex.unlock();
        return;
    };
    if (breakpoint.pending > 0) breakpoint.pending -= 1;
    const logically_active = breakpoint.active;
    const already_resolved = if (script_id) |id| breakpoint.scripts.get(id) == .resolved else false;
    if (logically_active and !already_resolved and object.get("error") != null) {
        replay_failure_session = breakpoint.session;
    }
    const redundant_duplicate_error = !breakpoint.active and already_resolved and isDuplicateBreakpointError(object);
    if (object.get("error") == null) {
        if (object.get("result")) |result| {
            if (result == .object) {
                if (result.object.get("breakpointId")) |id| {
                    if (id == .string) {
                        replay_succeeded = true;
                        if (script_id) |resolved_script| {
                            if (breakpoint.scripts.getPtr(resolved_script)) |state| state.* = .resolved;
                        }
                        const known_alias = self.breakpointHasAliasLocked(breakpoint, id.string);
                        if (!known_alias and !self.addBreakpointAliasLocked(breakpoint, id.string)) state_failure_session = breakpoint.session;
                        if (script_id) |resolved_script| {
                            if (!self.bindDeferredBreakpointAliasLocked(breakpoint.session, resolved_script, relay_id, id.string, breakpoint.canonical_id orelse id.string)) state_failure_session = breakpoint.session;
                        }
                        if (!logically_active) {
                            if (!known_alias) {
                                remove_id = self.allocator.dupe(u8, id.string) catch null;
                                if (remove_id == null) state_failure_session = breakpoint.session;
                                if (remove_id != null) {
                                    breakpoint.remove_pending += 1;
                                    if (breakpoint.remove_client_id != null) remove_transaction_id = breakpoint.remove_transaction_id;
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if (logically_active and !already_resolved and !replay_succeeded and replay_failure_session == null) {
        replay_failure_session = breakpoint.session;
    }
    if (!logically_active and !breakpoint.disable_confirmed and !replay_succeeded and !redundant_duplicate_error) {
        breakpoint.remove_failed = true;
        breakpoint.cleanup_failed = true;
    }
    const session = breakpoint.session;
    const candidate_failed = !replay_succeeded and !redundant_duplicate_error and !already_resolved;
    for (self.deferred_breakpoint_events.items) |*event| {
        if (event.owner == session and script_id != null and std.mem.eql(u8, event.script_id, script_id.?)) self.removeDeferredCandidateLocked(event, relay_id, candidate_failed);
    }
    remove_completion = self.takeRemoveCompletionLocked(key);
    self.dropBreakpointIfSettledLocked(key);
    self.mutex.unlock();
    if (state_failure_session) |failed_session| {
        self.failBreakpointSession(failed_session, "breakpoint state byte budget exceeded");
        return;
    }
    if (replay_failure_session) |failed_session| {
        self.failBreakpointSession(failed_session, "breakpoint replay failed; target recovery requested");
        return;
    }
    if (remove_completion) |completion| self.sendRemoveCompletion(completion);
    if (remove_id) |owned| {
        if (builtin.is_test) if (cdp.test_before_reserved_remove_hook) |hook| hook(cdp.test_before_reserved_remove_hook_context.?);
        self.injectBreakpointRemove(session, key, owned, allocator, remove_transaction_id);
        self.discardDeferredBreakpointEvents(owned);
    }
    self.recheckDeferredBreakpointEvents();
}

fn isDuplicateBreakpointError(object: std.json.ObjectMap) bool {
    const error_value = object.get("error") orelse return false;
    if (error_value != .object) return false;
    const message = error_value.object.get("message") orelse return false;
    if (message != .string) return false;
    return std.ascii.eqlIgnoreCase(message.string, "Breakpoint for given location already exists.") or
        std.ascii.eqlIgnoreCase(message.string, "Breakpoint for given location already exists");
}
