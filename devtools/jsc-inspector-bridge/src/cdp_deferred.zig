//! Deferred breakpoint notification queue for hiding unmapped relay breakpoint ids.

const std = @import("std");
const transport = @import("inspector_transport");
const json_scan = @import("cdp_json_scan.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

pub fn clearDeferredBreakpointEventsLocked(self: *Bridge) void {
    for (self.deferred_breakpoint_events.items) |event| freeDeferredBreakpointEvent(self, event);
    self.deferred_breakpoint_events.clearRetainingCapacity();
    self.deferred_breakpoint_event_count = 0;
}

pub fn freeDeferredBreakpointEvent(self: *Bridge, event: types.DeferredBreakpointEvent) void {
    self.allocator.free(event.breakpoint_ids);
    self.allocator.free(event.breakpoint_mappings);
    var candidates = event.replay_candidates;
    candidates.deinit(self.allocator);
    self.allocator.free(event.script_id);
    self.allocator.free(event.script_url);
    self.allocator.free(event.json);
}

pub fn clearDeferredBreakpointEventsBeforeLocked(self: *Bridge, owner: transport.SessionId, cutoff_sequence: u64) void {
    var index: usize = 0;
    while (index < self.deferred_breakpoint_events.items.len) {
        const event = self.deferred_breakpoint_events.items[index];
        if (event.owner != owner or event.sequence > cutoff_sequence) {
            index += 1;
            continue;
        }
        _ = self.deferred_breakpoint_events.orderedRemove(index);
        self.deferred_breakpoint_event_count -= 1;
        freeDeferredBreakpointEvent(self, event);
    }
}

pub fn discardDeferredBreakpointEvents(self: *Bridge, id: []const u8) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    var i: usize = 0;
    while (i < self.deferred_breakpoint_events.items.len) {
        const event = self.deferred_breakpoint_events.items[i];
        if (event.is_pause or !json_scan.deferredEventHasBreakpointId(event.breakpoint_ids, id)) {
            i += 1;
            continue;
        }
        _ = self.deferred_breakpoint_events.orderedRemove(i);
        self.deferred_breakpoint_event_count -= 1;
        freeDeferredBreakpointEvent(self, event);
    }
}

pub fn discardDeferredPauseEvents(self: *Bridge, owner: transport.SessionId) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    var i: usize = 0;
    while (i < self.deferred_breakpoint_events.items.len) {
        const event = self.deferred_breakpoint_events.items[i];
        if (!event.is_pause or event.owner != owner) {
            i += 1;
            continue;
        }
        _ = self.deferred_breakpoint_events.orderedRemove(i);
        self.deferred_breakpoint_event_count -= 1;
        freeDeferredBreakpointEvent(self, event);
    }
}

pub fn pendingUrlBreakpointForScriptLocked(self: *Bridge, script_id: []const u8, script_url: []const u8) ?transport.SessionId {
    for (self.url_breakpoints.items) |breakpoint| {
        if (breakpoint.pending == 0) continue;
        if (self.sessionGenerationLocked(breakpoint.session) == null) continue;
        if (breakpoint.ready) {
            if (breakpoint.scripts.get(script_id)) |state| if (state == .pending) return breakpoint.session;
            continue;
        }
        if (breakpoint.is_regex or std.mem.eql(u8, breakpoint.url, script_url)) return breakpoint.session;
    }
    return null;
}

fn appendDeferredBreakpointMapping(self: *Bridge, allocator: Allocator, encoded: *std.ArrayListUnmanaged(u8), value: std.json.Value, script_id: []const u8, script_url: []const u8, owner: transport.SessionId) !void {
    if (value != .string) return;
    var event_only_match = false;
    for (self.url_breakpoints.items) |breakpoint| {
        if (!breakpoint.event_only) continue;
        for (breakpoint.aliases.items) |alias| {
            if (std.mem.eql(u8, alias, value.string)) event_only_match = true;
        }
    }
    if (event_only_match and pendingUrlBreakpointForScriptLocked(self, script_id, script_url) != null) return;
    const canonical = self.canonicalBreakpointIdLocked(value.string) orelse {
        const generation = self.sessionGenerationLocked(owner) orelse return;
        if (!self.directBreakpointKnownLocked(owner, generation, value.string)) return;
        try encoded.appendSlice(allocator, value.string);
        try encoded.append(allocator, 0);
        try encoded.appendSlice(allocator, value.string);
        try encoded.append(allocator, 0);
        return;
    };
    try encoded.appendSlice(allocator, value.string);
    try encoded.append(allocator, 0);
    try encoded.appendSlice(allocator, canonical);
    try encoded.append(allocator, 0);
}

fn encodeDeferredBreakpointMappings(self: *Bridge, allocator: Allocator, params: std.json.ObjectMap, is_resolution: bool, script_id: []const u8, script_url: []const u8, owner: transport.SessionId) ![]u8 {
    var encoded: std.ArrayListUnmanaged(u8) = .empty;
    errdefer encoded.deinit(allocator);
    if (is_resolution) {
        if (params.get("breakpointId")) |id| try appendDeferredBreakpointMapping(self, allocator, &encoded, id, script_id, script_url, owner);
    } else {
        if (params.get("data")) |data| {
            if (data == .object) if (data.object.get("breakpointId")) |id| try appendDeferredBreakpointMapping(self, allocator, &encoded, id, script_id, script_url, owner);
        }
        if (params.get("hitBreakpoints")) |hits| {
            if (hits == .array) for (hits.array.items) |id| try appendDeferredBreakpointMapping(self, allocator, &encoded, id, script_id, script_url, owner);
        }
    }
    return encoded.toOwnedSlice(allocator);
}

fn collectDeferredReplayCandidatesLocked(self: *Bridge, owner: transport.SessionId, script_id: []const u8, script_url: []const u8, allocator: Allocator) !std.ArrayListUnmanaged(types.ReplayCandidate) {
    var candidates: std.ArrayListUnmanaged(types.ReplayCandidate) = .empty;
    errdefer candidates.deinit(allocator);
    const session = for (self.sessions.items) |entry| {
        if (entry.id == owner) break entry;
    } else return candidates;
    var pending_iterator = self.pending.iterator();
    while (pending_iterator.next()) |entry| {
        const pending = entry.value_ptr;
        if (pending.session != owner or pending.session_generation != session.generation) continue;
        var candidate: ?types.ReplayCandidate = null;
        if (pending.kind == .breakpoint_replay and pending.breakpoint_script_id != null and std.mem.eql(u8, pending.breakpoint_script_id.?, script_id)) {
            if (pending.breakpoint_key) |key| {
                if (self.findBreakpointLocked(key)) |breakpoint| if (!breakpoint.disable_confirmed) {
                    candidate = .{ .relay_id = entry.key_ptr.*, .breakpoint_key = key, .phase = .replay };
                };
            }
        } else if (pending.kind == .direct_set_breakpoint and entry.key_ptr.* >= session.direct_breakpoint_clear_cutoff and pending.breakpoint_script_id != null and std.mem.eql(u8, pending.breakpoint_script_id.?, script_id)) {
            candidate = .{ .relay_id = entry.key_ptr.*, .breakpoint_key = null, .phase = .direct };
        } else if (pending.kind == .set_breakpoint_by_url) {
            if (pending.breakpoint_key) |key| {
                if (self.findBreakpointLocked(key)) |breakpoint| if (!breakpoint.disable_confirmed) {
                    const matches_script = breakpoint.pending_scripts.contains(script_id) or (!breakpoint.ready and (breakpoint.is_regex or script_url.len == 0 or std.mem.eql(u8, breakpoint.url, script_url)));
                    if (matches_script) {
                        candidate = .{ .relay_id = entry.key_ptr.*, .breakpoint_key = key, .phase = .initial };
                    }
                };
            }
        }
        if (candidate) |value| try candidates.append(allocator, value);
    }
    return candidates;
}

pub fn bindDeferredBreakpointAliasLocked(self: *Bridge, session: transport.SessionId, script_id: []const u8, relay_id: u64, alias: []const u8, canonical: []const u8) bool {
    for (self.deferred_breakpoint_events.items) |*event| {
        if (event.owner != session or !std.mem.eql(u8, event.script_id, script_id)) continue;
        var owns_candidate = false;
        for (event.replay_candidates.items) |candidate| if (candidate.relay_id == relay_id) {
            owns_candidate = true;
            break;
        };
        if (!owns_candidate) continue;
        if (!json_scan.deferredEventHasBreakpointId(event.breakpoint_ids, alias) or json_scan.deferredMappingForBreakpointId(event.breakpoint_mappings, alias) != null) continue;
        const added_bytes = alias.len + canonical.len + 2;
        const current_bytes = self.breakpointStateBytesLocked();
        if (current_bytes > types.max_breakpoint_state_bytes or added_bytes > types.max_breakpoint_state_bytes - current_bytes) return false;
        const owned = blk: {
            var mappings: std.ArrayListUnmanaged(u8) = .empty;
            defer mappings.deinit(self.allocator);
            mappings.appendSlice(self.allocator, event.breakpoint_mappings) catch return false;
            mappings.appendSlice(self.allocator, alias) catch return false;
            mappings.append(self.allocator, 0) catch return false;
            mappings.appendSlice(self.allocator, canonical) catch return false;
            mappings.append(self.allocator, 0) catch return false;
            break :blk mappings.toOwnedSlice(self.allocator) catch return false;
        };
        self.allocator.free(event.breakpoint_mappings);
        event.breakpoint_mappings = owned;
    }
    return true;
}

/// Holds breakpoint notifications whose relay id has not been returned yet, so the frontend never sees an unmapped replay id.
pub fn deferUnmappedBreakpointEvent(self: *Bridge, object: std.json.ObjectMap, raw_data: []const u8, owner: ?transport.SessionId) bool {
    const method = switch (object.get("method") orelse return false) {
        .string => |text| text,
        else => return false,
    };
    const params = switch (object.get("params") orelse return false) {
        .object => |map| map,
        else => return false,
    };
    const is_resolution = std.mem.eql(u8, method, "Debugger.breakpointResolved");
    const is_breakpoint_pause = if (std.mem.eql(u8, method, "Debugger.paused")) blk: {
        const reason = params.get("reason") orelse break :blk false;
        break :blk reason == .string and std.mem.eql(u8, reason.string, "Breakpoint");
    } else false;
    if (!is_resolution and !is_breakpoint_pause) return false;
    const script_id: ?[]const u8 = if (is_resolution) blk: {
        const location = params.get("location") orelse break :blk null;
        if (location != .object) break :blk null;
        const value = location.object.get("scriptId") orelse break :blk null;
        break :blk if (value == .string) value.string else null;
    } else blk: {
        const frames = params.get("callFrames") orelse break :blk null;
        if (frames != .array or frames.array.items.len == 0) break :blk null;
        const frame = frames.array.items[0];
        if (frame != .object) break :blk null;
        const location = frame.object.get("location") orelse break :blk null;
        if (location != .object) break :blk null;
        const value = location.object.get("scriptId") orelse break :blk null;
        break :blk if (value == .string) value.string else null;
    };
    const target_script = script_id orelse return false;

    self.mutex.lock();
    var prior_deferred_session: ?transport.SessionId = if (owner != null and self.flushing_deferred_owner == owner.?) owner else null;
    if (prior_deferred_session == null) {
        for (self.deferred_breakpoint_events.items) |event| {
            if (owner == null or event.owner != owner.?) continue;
            prior_deferred_session = event.owner;
            break;
        }
    }
    var candidate_id: ?[]const u8 = null;
    if (is_resolution) {
        if (params.get("breakpointId")) |id| {
            if (id == .string and !self.hasBreakpointAliasLocked(id.string)) candidate_id = id.string;
        }
    } else {
        if (params.get("data")) |data| {
            if (data == .object) if (data.object.get("breakpointId")) |id| {
                if (id == .string and !self.hasBreakpointAliasLocked(id.string)) candidate_id = id.string;
            };
        }
        if (candidate_id == null) {
            if (params.get("hitBreakpoints")) |hits| {
                if (hits == .array) for (hits.array.items) |id| {
                    if (id == .string and !self.hasBreakpointAliasLocked(id.string)) {
                        candidate_id = id.string;
                        break;
                    }
                };
            }
        }
    }
    if (candidate_id == null and prior_deferred_session == null) {
        self.mutex.unlock();
        return false;
    }
    const target_url = self.scriptUrlLocked(target_script) orelse "";
    const pending_session = pendingUrlBreakpointForScriptLocked(self, target_script, target_url) orelse prior_deferred_session;
    if (pending_session == null or owner == null or pending_session.? != owner.?) {
        self.mutex.unlock();
        return false;
    }
    var replay_candidates = collectDeferredReplayCandidatesLocked(self, pending_session.?, target_script, target_url, self.allocator) catch {
        self.mutex.unlock();
        self.failBreakpointSession(pending_session.?, "could not retain breakpoint replay candidates; target recovery requested");
        return true;
    };
    defer replay_candidates.deinit(self.allocator);
    // A pause containing a known URL-breakpoint alias proves that replay took effect even when another hit id still needs translation.
    for (self.url_breakpoints.items) |*breakpoint| {
        const state = breakpoint.scripts.getPtr(target_script) orelse continue;
        if (state.* != .pending) continue;
        var known_hit = false;
        for (breakpoint.aliases.items) |alias| {
            if (is_resolution) {
                if (params.get("breakpointId")) |value| {
                    if (value == .string and std.mem.eql(u8, value.string, alias)) known_hit = true;
                }
            } else {
                if (params.get("data")) |data| {
                    if (data == .object) if (data.object.get("breakpointId")) |value| {
                        if (value == .string and std.mem.eql(u8, value.string, alias)) known_hit = true;
                    };
                }
                if (params.get("hitBreakpoints")) |hits| {
                    if (hits == .array) for (hits.array.items) |value| {
                        if (value == .string and std.mem.eql(u8, value.string, alias)) known_hit = true;
                    };
                }
            }
            if (known_hit) break;
        }
        if (known_hit) state.* = .resolved;
    }
    const event_ids = json_scan.encodeDeferredBreakpointIds(self.allocator, params, is_resolution) catch {
        self.mutex.unlock();
        self.failBreakpointSession(pending_session.?, "could not retain breakpoint event ids; target recovery requested");
        return true;
    };
    const breakpoint_mappings = encodeDeferredBreakpointMappings(self, self.allocator, params, is_resolution, target_script, target_url, pending_session.?) catch {
        self.mutex.unlock();
        self.allocator.free(event_ids);
        self.failBreakpointSession(pending_session.?, "could not snapshot breakpoint event ids; target recovery requested");
        return true;
    };
    const current_bytes = self.breakpointStateBytesLocked();
    const added_bytes = @sizeOf(types.DeferredBreakpointEvent) + event_ids.len + breakpoint_mappings.len + replay_candidates.capacity * @sizeOf(types.ReplayCandidate) + target_script.len + target_url.len + raw_data.len;
    if (current_bytes > types.max_breakpoint_state_bytes or added_bytes > types.max_breakpoint_state_bytes - current_bytes or self.deferred_breakpoint_event_count >= 64) {
        self.mutex.unlock();
        self.allocator.free(event_ids);
        self.allocator.free(breakpoint_mappings);
        self.failBreakpointSession(pending_session.?, if (self.deferred_breakpoint_event_count >= 64) "unmapped breakpoint event buffer is full" else "breakpoint event state byte budget exceeded");
        return true;
    }
    const copy = self.allocator.dupe(u8, raw_data) catch {
        self.mutex.unlock();
        self.allocator.free(event_ids);
        self.allocator.free(breakpoint_mappings);
        self.failBreakpointSession(pending_session.?, "could not retain breakpoint event; target recovery requested");
        return true;
    };
    const owned_script_id = self.allocator.dupe(u8, target_script) catch {
        self.mutex.unlock();
        self.allocator.free(event_ids);
        self.allocator.free(breakpoint_mappings);
        self.allocator.free(copy);
        self.failBreakpointSession(pending_session.?, "could not retain breakpoint script identity");
        return true;
    };
    const owned_script_url = self.allocator.dupe(u8, target_url) catch {
        self.mutex.unlock();
        self.allocator.free(owned_script_id);
        self.allocator.free(event_ids);
        self.allocator.free(breakpoint_mappings);
        self.allocator.free(copy);
        self.failBreakpointSession(pending_session.?, "could not retain breakpoint script URL");
        return true;
    };
    self.deferred_breakpoint_event_sequence +%= 1;
    if (self.deferred_breakpoint_event_sequence == 0) self.deferred_breakpoint_event_sequence = 1;
    const owned_candidates = replay_candidates;
    replay_candidates = .empty;
    self.deferred_breakpoint_events.append(self.allocator, .{
        .owner = pending_session.?,
        .sequence = self.deferred_breakpoint_event_sequence,
        .is_pause = is_breakpoint_pause,
        .breakpoint_ids = event_ids,
        .breakpoint_mappings = breakpoint_mappings,
        .replay_candidates = owned_candidates,
        .script_id = owned_script_id,
        .script_url = owned_script_url,
        .json = copy,
    }) catch {
        self.mutex.unlock();
        var failed_candidates = owned_candidates;
        failed_candidates.deinit(self.allocator);
        self.allocator.free(owned_script_url);
        self.allocator.free(owned_script_id);
        self.allocator.free(event_ids);
        self.allocator.free(breakpoint_mappings);
        self.allocator.free(copy);
        self.failBreakpointSession(pending_session.?, "could not retain unmapped breakpoint event");
        return true;
    };
    self.deferred_breakpoint_event_count += 1;
    if (self.breakpointStateBytesLocked() > types.max_breakpoint_state_bytes) {
        _ = self.deferred_breakpoint_events.pop();
        self.deferred_breakpoint_event_count -= 1;
        self.mutex.unlock();
        var failed_candidates = owned_candidates;
        failed_candidates.deinit(self.allocator);
        self.allocator.free(owned_script_url);
        self.allocator.free(owned_script_id);
        self.allocator.free(event_ids);
        self.allocator.free(breakpoint_mappings);
        self.allocator.free(copy);
        self.failBreakpointSession(pending_session.?, "breakpoint event state byte budget exceeded");
        return true;
    }
    self.mutex.unlock();
    return true;
}

pub fn removeDeferredCandidateLocked(_: *Bridge, event: *types.DeferredBreakpointEvent, relay_id: u64, mark_unconfirmed: bool) void {
    var index: usize = 0;
    while (index < event.replay_candidates.items.len) {
        if (event.replay_candidates.items[index].relay_id == relay_id) {
            if (mark_unconfirmed) event.unconfirmed_candidate = true;
            _ = event.replay_candidates.orderedRemove(index);
        } else index += 1;
    }
}

pub fn settleDeferredCandidate(self: *Bridge, session: transport.SessionId, relay_id: u64, mark_unconfirmed: bool) void {
    self.mutex.lock();
    for (self.deferred_breakpoint_events.items) |*event| {
        if (event.owner == session) removeDeferredCandidateLocked(self, event, relay_id, mark_unconfirmed);
    }
    self.mutex.unlock();
}

pub fn removeBreakpointCandidatesLocked(self: *Bridge, key: u64) void {
    for (self.deferred_breakpoint_events.items) |*event| {
        var index: usize = 0;
        while (index < event.replay_candidates.items.len) {
            const candidate = event.replay_candidates.items[index];
            if (candidate.breakpoint_key == key and (candidate.phase == .initial or candidate.phase == .replay)) {
                event.unconfirmed_candidate = true;
                _ = event.replay_candidates.orderedRemove(index);
            } else index += 1;
        }
    }
}

pub fn addReplayCandidateLocked(self: *Bridge, event: *types.DeferredBreakpointEvent, candidate: types.ReplayCandidate) bool {
    for (event.replay_candidates.items) |current| if (current.relay_id == candidate.relay_id) return true;
    const current_bytes = self.breakpointStateBytesLocked();
    if (current_bytes > types.max_breakpoint_state_bytes or @sizeOf(types.ReplayCandidate) > types.max_breakpoint_state_bytes - current_bytes) return false;
    event.replay_candidates.append(self.allocator, candidate) catch return false;
    return self.breakpointStateBytesLocked() <= types.max_breakpoint_state_bytes;
}

pub fn deferredEventHasUnmappedBreakpointIdLocked(_: *Bridge, event: types.DeferredBreakpointEvent) bool {
    return json_scan.deferredEventHasUnmappedBreakpointId(event);
}
