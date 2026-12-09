//! Deferred breakpoint notification flush and alias canonicalization helpers.

const std = @import("std");
const transport = @import("inspector_transport");
const json_scan = @import("cdp_json_scan.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

pub fn recheckDeferredBreakpointEvents(self: *Bridge) void {
    self.frontend_mutex.lock();
    while (true) {
        self.mutex.lock();
        var events: [64]types.DeferredBreakpointEvent = undefined;
        var event_count: usize = 0;
        var blocked_by_predecessor = false;
        var overflow_session: ?transport.SessionId = null;
        var unsafe_pause_session: ?transport.SessionId = null;
        var i: usize = 0;
        while (i < self.deferred_breakpoint_events.items.len) {
            const entry = self.deferred_breakpoint_events.items[i];
            if (blocked_by_predecessor or entry.replay_candidates.items.len != 0 or self.pendingUrlBreakpointForScriptLocked(entry.script_id, entry.script_url) != null) {
                blocked_by_predecessor = true;
                i += 1;
                continue;
            }
            if (self.deferredEventHasUnmappedBreakpointIdLocked(entry)) {
                if (entry.unconfirmed_candidate and entry.is_pause) {
                    unsafe_pause_session = entry.owner;
                    break;
                }
                if (entry.unconfirmed_candidate) {
                    _ = self.deferred_breakpoint_events.orderedRemove(i);
                    self.deferred_breakpoint_event_count -= 1;
                    self.freeDeferredBreakpointEvent(entry);
                    continue;
                }
            }
            if (event_count == events.len) {
                overflow_session = entry.owner;
                break;
            }
            _ = self.deferred_breakpoint_events.orderedRemove(i);
            self.deferred_breakpoint_event_count -= 1;
            events[event_count] = entry;
            event_count += 1;
        }
        self.flushing_deferred_owner = if (event_count > 0) events[0].owner else null;
        self.mutex.unlock();
        if (overflow_session) |session| {
            for (events[0..event_count]) |event| {
                self.freeDeferredBreakpointEvent(event);
            }
            self.mutex.lock();
            self.flushing_deferred_owner = null;
            self.mutex.unlock();
            self.frontend_mutex.unlock();
            return self.failBreakpointSession(session, "breakpoint event flush capacity exceeded; target recovery requested");
        }
        var delivery_failure: ?transport.SessionId = null;
        for (events[0..event_count]) |event| {
            if (delivery_failure == null and !deliverDeferredEventLocked(self, event.owner, event.json, event.breakpoint_mappings)) delivery_failure = event.owner;
            self.freeDeferredBreakpointEvent(event);
        }
        self.mutex.lock();
        self.flushing_deferred_owner = null;
        self.dropSettledBreakpointsWithoutDeferredReferencesLocked();
        const has_more_ready = event_count > 0 and delivery_failure == null and unsafe_pause_session == null and self.deferred_breakpoint_events.items.len != 0;
        self.mutex.unlock();
        if (delivery_failure) |session| self.failBreakpointSessionLocked(session, "deferred breakpoint event could not be delivered; target recovery requested");
        if (unsafe_pause_session) |session| self.failBreakpointSessionLocked(session, "breakpoint pause contains an unconfirmed relay id; target recovery requested");
        if (!has_more_ready or delivery_failure != null or unsafe_pause_session != null) break;
    }
    self.frontend_mutex.unlock();
}

/// Translates and sends an event already removed from the deferred queue. Caller holds `frontend_mutex`.
pub fn deliverDeferredEventLocked(self: *Bridge, session: transport.SessionId, data: []const u8, breakpoint_mappings: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch return false;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |map| map,
        else => return false,
    };
    if (object.get("method") == null) return false;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const translated = cdp.postProcessEvent(self, arena.allocator(), object, breakpoint_mappings) catch return false;
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    std.json.Stringify.value(std.json.Value{ .object = translated }, .{}, &writer.writer) catch return false;
    if (writer.written().len > types.max_frontend_bytes) return false;
    if (!self.sessionAttached(session)) return false;
    return self.frontend.sendText(session, writer.written());
}

fn canonicalizeBreakpointId(self: *Bridge, allocator: Allocator, value: *std.json.Value) !void {
    if (value.* != .string) return;
    const canonical = (try self.breakpointIdForAlias(allocator, value.string)) orelse return;
    value.* = .{ .string = canonical };
}

pub fn canonicalizeDeferredBreakpointId(self: *Bridge, allocator: Allocator, value: *std.json.Value, mappings: []const u8) !void {
    if (value.* != .string) return;
    if (json_scan.deferredMappingForBreakpointId(mappings, value.string)) |canonical| {
        value.* = .{ .string = canonical };
        return;
    }
    try canonicalizeBreakpointId(self, allocator, value);
}
