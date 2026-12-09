//! Script metadata table, caller-site stepOut normalization, and bounded memory accounting.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

pub fn scriptUrlLocked(self: *Bridge, script_id: []const u8) ?[]const u8 {
    const script = self.scripts.get(script_id) orelse return null;
    return script.url;
}

pub fn scriptUrlDup(self: *Bridge, allocator: Allocator, script_id: []const u8) !?[]u8 {
    const url: ?[]u8 = blk: {
        self.mutex.lock();
        defer self.mutex.unlock();
        const script = self.scripts.get(script_id) orelse return null;
        break :blk try allocator.dupe(u8, script.url);
    };
    if (builtin.is_test) if (cdp.test_before_script_url_dupe_hook) |hook| hook(cdp.test_before_script_url_dupe_hook_context.?);
    return url;
}

/// An evicted script id remains known while its bounded tombstone is retained, because the relay may still hold the source. An id absent from both stores is answered locally.
pub fn scriptKnown(self: *Bridge, script_id: []const u8) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.scripts.contains(script_id)) return true;
    for (self.evicted_scripts.items) |evicted| {
        if (std.mem.eql(u8, evicted, script_id)) return true;
    }
    return false;
}

pub fn recordScript(self: *Bridge, params: std.json.ObjectMap) void {
    const script_id = switch (params.get("scriptId") orelse return) {
        .string => |text| text,
        else => return,
    };
    const raw_url = switch (params.get("url") orelse std.json.Value{ .string = "" }) {
        .string => |text| text,
        else => "",
    };
    const source_url = switch (params.get("sourceURL") orelse std.json.Value{ .string = "" }) {
        .string => |text| text,
        else => "",
    };
    const url = if (raw_url.len != 0) raw_url else source_url;
    const owned_url = self.allocator.dupe(u8, url) catch return;
    const owned_key = self.allocator.dupe(u8, script_id) catch {
        self.allocator.free(owned_url);
        return;
    };
    const script = types.Script{
        .url = owned_url,
        .end_line = switch (params.get("endLine") orelse std.json.Value{ .integer = -1 }) {
            .integer => |value| value,
            else => -1,
        },
        .end_column = switch (params.get("endColumn") orelse std.json.Value{ .integer = -1 }) {
            .integer => |value| value,
            else => -1,
        },
    };
    self.mutex.lock();
    defer self.mutex.unlock();
    const entry = self.scripts.getOrPut(self.allocator, owned_key) catch {
        self.allocator.free(owned_key);
        self.allocator.free(owned_url);
        return;
    };
    if (entry.found_existing) {
        self.allocator.free(owned_key);
        self.allocator.free(entry.value_ptr.url);
    }
    entry.value_ptr.* = script;
    if (!entry.found_existing) self.script_order.append(self.allocator, entry.key_ptr.*) catch {
        const removed = self.scripts.fetchRemove(entry.key_ptr.*) orelse return;
        self.allocator.free(removed.key);
        self.allocator.free(removed.value.url);
        return;
    };
    while (self.script_order.items.len > types.max_scripts or scriptMetadataBytesLocked(self) > types.max_script_metadata_bytes) {
        if (self.script_order.items.len == 0) break;
        const oldest = self.script_order.orderedRemove(0);
        const removed = self.scripts.fetchRemove(oldest) orelse continue;
        const current_bytes = scriptMetadataBytesLocked(self);
        const tombstone = if (current_bytes <= types.max_script_metadata_bytes and removed.key.len + 32 <= types.max_script_metadata_bytes - current_bytes)
            self.allocator.dupe(u8, removed.key) catch null
        else
            null;
        self.allocator.free(removed.key);
        self.allocator.free(removed.value.url);
        if (tombstone) |owned| self.evicted_scripts.append(self.allocator, owned) catch self.allocator.free(owned);
        while (self.evicted_scripts.items.len > types.max_scripts) {
            self.allocator.free(self.evicted_scripts.orderedRemove(0));
        }
        while (scriptMetadataBytesLocked(self) > types.max_script_metadata_bytes and self.evicted_scripts.items.len > 0) {
            self.allocator.free(self.evicted_scripts.orderedRemove(0));
        }
    }
}

pub fn replaceSite(allocator: Allocator, slot: *?types.CallerSite, site: ?types.CallerSite) void {
    if (slot.*) |*previous| {
        allocator.free(previous.script_id);
        allocator.free(previous.function_name);
    }
    slot.* = site;
}

pub fn callerSite(allocator: Allocator, frame: std.json.Value) !types.CallerSite {
    if (frame != .object) return error.MissingFrame;
    const location = frame.object.get("location") orelse return error.MissingFrame;
    if (location != .object) return error.MissingFrame;
    const script = location.object.get("scriptId") orelse return error.MissingFrame;
    if (script != .string) return error.MissingFrame;
    const line = switch (location.object.get("lineNumber") orelse return error.MissingFrame) {
        .integer => |value| value,
        else => return error.MissingFrame,
    };
    if (line < 0) return error.MissingFrame;
    const column = switch (location.object.get("columnNumber") orelse std.json.Value{ .integer = 0 }) {
        .integer => |value| @max(value, 0),
        else => 0,
    };
    const function_name = switch (frame.object.get("functionName") orelse std.json.Value{ .string = "" }) {
        .string => |text| text,
        else => "",
    };
    const script_id = try allocator.dupe(u8, script.string);
    errdefer allocator.free(script_id);
    return .{
        .script_id = script_id,
        .function_name = try allocator.dupe(u8, function_name),
        .line = line,
        .column = column,
    };
}

/// Remembers where the frame below the current top frame is paused, so a later step out can report that call site.
pub fn storeCaller(self: *Bridge, frames: std.json.Array) void {
    if (frames.items.len < 2) return clearCaller(self);
    const site = callerSite(self.allocator, frames.items[1]) catch return clearCaller(self);
    self.mutex.lock();
    defer self.mutex.unlock();
    replaceSite(self.allocator, &self.last_caller, site);
}

pub fn armStepOut(self: *Bridge) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    replaceSite(self.allocator, &self.armed_caller, null);
    const caller = self.last_caller orelse return;
    const copy = copyCallerSite(self, caller) catch return;
    self.armed_caller = copy;
}

fn copyCallerSite(self: *Bridge, site: types.CallerSite) !types.CallerSite {
    const script_id = try self.allocator.dupe(u8, site.script_id);
    errdefer self.allocator.free(script_id);
    return .{
        .script_id = script_id,
        .function_name = try self.allocator.dupe(u8, site.function_name),
        .line = site.line,
        .column = site.column,
    };
}

pub fn clearCaller(self: *Bridge) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    replaceSite(self.allocator, &self.last_caller, null);
    replaceSite(self.allocator, &self.armed_caller, null);
}

/// JSC reports the position after the last top-level statement once a step out leaves the outermost statement. Other CDP engines report the call site the frame is returning to.
pub fn normalizeStepOutPause(self: *Bridge, allocator: Allocator, params: *const std.json.ObjectMap) void {
    const frames = switch (params.get("callFrames") orelse return) {
        .array => |items| items,
        else => return,
    };
    if (frames.items.len == 0) return;
    const top = &frames.items[0];
    if (top.* != .object) return;
    const location = top.object.get("location") orelse return;
    if (location != .object) return;
    const script_value = location.object.get("scriptId") orelse return;
    if (script_value != .string) return;
    const line = switch (location.object.get("lineNumber") orelse return) {
        .integer => |value| value,
        else => return,
    };
    const column = switch (location.object.get("columnNumber") orelse std.json.Value{ .integer = 0 }) {
        .integer => |value| value,
        else => 0,
    };
    self.mutex.lock();
    defer self.mutex.unlock();
    const armed = self.armed_caller orelse return;
    if (!std.mem.eql(u8, armed.script_id, script_value.string)) return;
    const script = self.scripts.get(script_value.string) orelse return;
    if (script.end_line < 0) return;
    const at_end = line == script.end_line and (column == script.end_column or script.end_column < 0);
    const past_end = line > script.end_line;
    if (!at_end and !past_end) return;
    // The event outlives the caller site, so it needs its own copy of both strings before the site is released.
    const script_id = allocator.dupe(u8, armed.script_id) catch return;
    const function_name = allocator.dupe(u8, armed.function_name) catch return;
    var rewritten = std.json.ObjectMap{};
    rewritten.put(allocator, "scriptId", .{ .string = script_id }) catch return;
    rewritten.put(allocator, "lineNumber", .{ .integer = armed.line }) catch return;
    rewritten.put(allocator, "columnNumber", .{ .integer = armed.column }) catch return;
    top.object.put(allocator, "location", .{ .object = rewritten }) catch return;
    top.object.put(allocator, "functionName", .{ .string = function_name }) catch return;
    replaceSite(self.allocator, &self.armed_caller, null);
}

/// Estimates retained payload and per-entry bookkeeping for all breakpoint and deferred-event state.
pub fn breakpointStateBytesLocked(self: *Bridge) usize {
    var total: usize = 0;
    for (self.url_breakpoints.items) |breakpoint| {
        addBudgetBytes(&total, 2 * @sizeOf(types.UrlBreakpoint) + breakpoint.url.len + breakpoint.params_json.len);
        if (breakpoint.canonical_id) |id| addBudgetBytes(&total, 64 + id.len);
        for (breakpoint.aliases.items) |id| addBudgetBytes(&total, 64 + id.len);
        var scripts = breakpoint.scripts.iterator();
        while (scripts.next()) |entry| addBudgetBytes(&total, 64 + entry.key_ptr.len);
        var pending_scripts = breakpoint.pending_scripts.iterator();
        while (pending_scripts.next()) |entry| addBudgetBytes(&total, 64 + entry.key_ptr.len + entry.value_ptr.len);
    }
    for (self.deferred_breakpoint_events.items) |event| {
        addBudgetBytes(&total, @sizeOf(types.DeferredBreakpointEvent) + event.breakpoint_ids.len + event.breakpoint_mappings.len + event.replay_candidates.capacity * @sizeOf(types.ReplayCandidate) + event.script_id.len + event.script_url.len + event.json.len);
    }
    for (self.direct_breakpoint_ids.items) |entry| addBudgetBytes(&total, @sizeOf(types.DirectBreakpointId) + entry.id.len);
    return total;
}

pub fn scriptMetadataBytesLocked(self: *Bridge) usize {
    var total: usize = 0;
    var scripts = self.scripts.iterator();
    while (scripts.next()) |entry| addBytesLimit(&total, 64 + entry.key_ptr.len + entry.value_ptr.url.len, types.max_script_metadata_bytes);
    for (self.evicted_scripts.items) |script_id| addBytesLimit(&total, 32 + script_id.len, types.max_script_metadata_bytes);
    addBytesLimit(&total, self.script_order.capacity * @sizeOf([]const u8), types.max_script_metadata_bytes);
    addBytesLimit(&total, self.evicted_scripts.capacity * @sizeOf([]u8), types.max_script_metadata_bytes);
    return total;
}

pub fn addBudgetBytes(total: *usize, bytes: usize) void {
    addBytesLimit(total, bytes, types.max_breakpoint_state_bytes);
}

fn addBytesLimit(total: *usize, bytes: usize, limit: usize) void {
    if (total.* > limit or bytes > limit - total.*) {
        total.* = limit + 1;
        return;
    }
    total.* += bytes;
}
