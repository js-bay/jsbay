//! URL breakpoint alias map and direct breakpoint revision tracking.

const std = @import("std");
const transport = @import("inspector_transport");
const json_scan = @import("cdp_json_scan.zig");
const scripts = @import("cdp_scripts.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

pub fn freeUrlBreakpoint(self: *Bridge, breakpoint: types.UrlBreakpoint) void {
    self.allocator.free(breakpoint.url);
    self.allocator.free(breakpoint.params_json);
    if (breakpoint.canonical_id) |id| self.allocator.free(id);
    for (breakpoint.aliases.items) |id| self.allocator.free(id);
    var aliases = breakpoint.aliases;
    aliases.deinit(self.allocator);
    var seen_map = breakpoint.scripts.iterator();
    while (seen_map.next()) |entry| self.allocator.free(entry.key_ptr.*);
    var seen_scripts = breakpoint.scripts;
    seen_scripts.deinit(self.allocator);
    var pending_scripts = breakpoint.pending_scripts.iterator();
    while (pending_scripts.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    var parsed_scripts = breakpoint.pending_scripts;
    parsed_scripts.deinit(self.allocator);
}

pub fn clearPendingScriptsLocked(self: *Bridge, breakpoint: *types.UrlBreakpoint) void {
    var pending_scripts = breakpoint.pending_scripts.iterator();
    while (pending_scripts.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    breakpoint.pending_scripts.deinit(self.allocator);
    breakpoint.pending_scripts = .empty;
}

pub fn findBreakpointLocked(self: *Bridge, key: u64) ?*types.UrlBreakpoint {
    for (self.url_breakpoints.items) |*breakpoint| if (breakpoint.key == key) return breakpoint;
    return null;
}

pub fn addBreakpointAliasLocked(self: *Bridge, breakpoint: *types.UrlBreakpoint, id: []const u8) bool {
    for (breakpoint.aliases.items) |existing| {
        if (std.mem.eql(u8, existing, id)) return false;
    }
    const current_bytes = scripts.breakpointStateBytesLocked(self);
    const added_bytes = 64 + id.len + (if (breakpoint.canonical_id == null) id.len else 0);
    if (current_bytes > types.max_breakpoint_state_bytes or added_bytes > types.max_breakpoint_state_bytes - current_bytes) return false;
    const copy = self.allocator.dupe(u8, id) catch return false;
    const canonical = if (breakpoint.canonical_id == null) self.allocator.dupe(u8, id) catch {
        self.allocator.free(copy);
        return false;
    } else null;
    breakpoint.aliases.append(self.allocator, copy) catch {
        self.allocator.free(copy);
        if (canonical) |owned| self.allocator.free(owned);
        return false;
    };
    if (canonical) |owned| breakpoint.canonical_id = owned;
    return true;
}

pub fn hasBreakpointAliasLocked(self: *Bridge, id: []const u8) bool {
    for (self.url_breakpoints.items) |breakpoint| {
        if (breakpoint.disable_confirmed or breakpoint.event_only) continue;
        for (breakpoint.aliases.items) |alias| {
            if (std.mem.eql(u8, alias, id)) return true;
        }
    }
    return false;
}

pub fn breakpointHasAliasLocked(_: *Bridge, breakpoint: *const types.UrlBreakpoint, id: []const u8) bool {
    for (breakpoint.aliases.items) |alias| if (std.mem.eql(u8, alias, id)) return true;
    return false;
}

fn findCanonicalAliasLocked(self: *Bridge, id: []const u8) ?[]const u8 {
    for ([_]struct { event_only: bool, active_only: bool }{
        .{ .event_only = false, .active_only = true },
        .{ .event_only = false, .active_only = false },
        .{ .event_only = true, .active_only = false },
    }) |pass| {
        for (self.url_breakpoints.items) |breakpoint| {
            if (breakpoint.disable_confirmed or breakpoint.event_only != pass.event_only) continue;
            if (pass.active_only and !breakpoint.active) continue;
            for (breakpoint.aliases.items) |alias| {
                if (std.mem.eql(u8, alias, id)) return breakpoint.canonical_id orelse alias;
            }
        }
    }
    return null;
}

pub fn canonicalBreakpointIdLocked(self: *Bridge, id: []const u8) ?[]const u8 {
    return findCanonicalAliasLocked(self, id);
}

pub fn breakpointKeyByClientId(self: *Bridge, session: transport.SessionId, id: []const u8) ?u64 {
    self.mutex.lock();
    defer self.mutex.unlock();
    for ([_]u8{ 0, 1, 2 }) |pass| {
        for (self.url_breakpoints.items) |breakpoint| {
            if (breakpoint.session != session or breakpoint.event_only) continue;
            if (pass == 0 and (breakpoint.disable_confirmed or !breakpoint.active)) continue;
            if (pass == 1 and breakpoint.disable_confirmed) continue;
            if (breakpoint.canonical_id != null and std.mem.eql(u8, breakpoint.canonical_id.?, id)) return breakpoint.key;
        }
    }
    return null;
}

pub fn breakpointIdForAlias(self: *Bridge, allocator: Allocator, id: []const u8) !?[]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();
    const canonical = findCanonicalAliasLocked(self, id) orelse return null;
    return try allocator.dupe(u8, canonical);
}

/// A pause at a known breakpoint proves that replay for this exact script took effect, even if its replay reply later reports an error.
pub fn markBreakpointReplayResolved(self: *Bridge, script_id: []const u8, ids: []const std.json.Value) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    for (self.url_breakpoints.items) |*breakpoint| {
        const state = breakpoint.scripts.getPtr(script_id) orelse continue;
        for (ids) |id| {
            if (id != .string or !breakpointHasAliasLocked(self, breakpoint, id.string)) continue;
            state.* = .resolved;
            break;
        }
    }
}

pub fn dropBreakpointIfSettledLocked(self: *Bridge, key: u64) void {
    const breakpoint = findBreakpointLocked(self, key) orelse return;
    if (breakpoint.active or breakpoint.pending != 0 or breakpoint.remove_pending != 0 or breakpoint.remove_client_id != null or breakpoint.disable_pending or breakpoint.disable_write_pending or breakpoint.cleanup_failed) return;
    if (deferredEventsReferenceBreakpointLocked(self, breakpoint)) {
        breakpoint.event_only = true;
        return;
    }
    for (self.url_breakpoints.items, 0..) |item, index| {
        if (item.key != key) continue;
        freeUrlBreakpoint(self, self.url_breakpoints.orderedRemove(index));
        return;
    }
}

pub fn deferredEventsReferenceBreakpointLocked(self: *Bridge, breakpoint: *const types.UrlBreakpoint) bool {
    for (self.deferred_breakpoint_events.items) |event| {
        for (breakpoint.aliases.items) |alias| {
            if (json_scan.deferredEventHasBreakpointId(event.breakpoint_ids, alias)) return true;
        }
    }
    return false;
}

pub fn dropSettledBreakpointsWithoutDeferredReferencesLocked(self: *Bridge) void {
    var index: usize = 0;
    while (index < self.url_breakpoints.items.len) {
        const breakpoint = &self.url_breakpoints.items[index];
        if (breakpoint.active or breakpoint.pending != 0 or breakpoint.remove_pending != 0 or breakpoint.remove_client_id != null or breakpoint.disable_pending or breakpoint.disable_write_pending or breakpoint.cleanup_failed or deferredEventsReferenceBreakpointLocked(self, breakpoint)) {
            index += 1;
            continue;
        }
        freeUrlBreakpoint(self, self.url_breakpoints.orderedRemove(index));
    }
}

pub fn discardBreakpointLocked(self: *Bridge, key: u64) void {
    for (self.url_breakpoints.items, 0..) |breakpoint, index| {
        if (breakpoint.key != key) continue;
        freeUrlBreakpoint(self, self.url_breakpoints.orderedRemove(index));
        return;
    }
}

pub fn directBreakpointRevisionLocked(self: *Bridge, session_id: transport.SessionId, session_generation: u64, id: []const u8) ?u64 {
    for (self.direct_breakpoint_ids.items) |entry| {
        if (entry.session == session_id and entry.session_generation == session_generation and std.mem.eql(u8, entry.id, id)) return entry.revision;
    }
    return null;
}

pub fn directBreakpointKnownLocked(self: *Bridge, session_id: transport.SessionId, session_generation: u64, id: []const u8) bool {
    return directBreakpointRevisionLocked(self, session_id, session_generation, id) != null;
}

pub fn rememberDirectBreakpointId(self: *Bridge, session_id: transport.SessionId, session_generation: u64, source_relay_id: u64, id: []const u8) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    const session = for (self.sessions.items) |*entry| {
        if (entry.id == session_id and entry.generation == session_generation) break entry;
    } else return false;
    if (source_relay_id < session.direct_breakpoint_clear_cutoff) return true;
    for (self.direct_breakpoint_ids.items) |*entry| {
        if (entry.session != session_id or entry.session_generation != session_generation or !std.mem.eql(u8, entry.id, id)) continue;
        if (source_relay_id <= entry.source_relay_id) return true;
        entry.revision = self.next_direct_breakpoint_revision;
        entry.source_relay_id = source_relay_id;
        self.next_direct_breakpoint_revision +%= 1;
        if (self.next_direct_breakpoint_revision == 0) self.next_direct_breakpoint_revision = 1;
        return true;
    }
    const retained_bytes = scripts.breakpointStateBytesLocked(self);
    const added_bytes = @sizeOf(types.DirectBreakpointId) + id.len;
    if (self.direct_breakpoint_ids.items.len >= types.max_scripts or retained_bytes > types.max_breakpoint_state_bytes or added_bytes > types.max_breakpoint_state_bytes - retained_bytes) return false;
    const owned = self.allocator.dupe(u8, id) catch return false;
    self.direct_breakpoint_ids.append(self.allocator, .{
        .session = session_id,
        .session_generation = session_generation,
        .revision = self.next_direct_breakpoint_revision,
        .source_relay_id = source_relay_id,
        .id = owned,
    }) catch {
        self.allocator.free(owned);
        return false;
    };
    self.next_direct_breakpoint_revision +%= 1;
    if (self.next_direct_breakpoint_revision == 0) self.next_direct_breakpoint_revision = 1;
    return true;
}

pub fn forgetDirectBreakpointRevision(self: *Bridge, pending: types.Pending) void {
    const id = pending.direct_remove_id orelse return;
    const revision = pending.direct_remove_revision orelse return;
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.sessionGenerationLocked(pending.session) != pending.session_generation) return;
    for (self.direct_breakpoint_ids.items, 0..) |entry, index| {
        if (entry.session != pending.session or entry.session_generation != pending.session_generation or entry.revision != revision or !std.mem.eql(u8, entry.id, id)) continue;
        self.allocator.free(self.direct_breakpoint_ids.orderedRemove(index).id);
        return;
    }
}

pub fn clearDirectBreakpointIdsLocked(self: *Bridge, session: transport.SessionId, session_generation: u64, cutoff_relay_id: u64) void {
    for (self.sessions.items) |*entry| if (entry.id == session and entry.generation == session_generation and cutoff_relay_id > entry.direct_breakpoint_clear_cutoff) {
        entry.direct_breakpoint_clear_cutoff = cutoff_relay_id;
    };
    var index: usize = 0;
    while (index < self.direct_breakpoint_ids.items.len) {
        const entry = self.direct_breakpoint_ids.items[index];
        if (entry.session == session and entry.session_generation == session_generation and entry.source_relay_id < cutoff_relay_id) {
            self.allocator.free(self.direct_breakpoint_ids.orderedRemove(index).id);
        } else index += 1;
    }
}
