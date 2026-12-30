//! Script-bound breakpoints for Debugger.setBreakpoint and the one-shot breakpoint behind Debugger.continueToLocation.

const std = @import("std");

pub const Error = error{
    DebuggerUnavailable,
    UnknownScript,
    InvalidLocation,
    UnresolvedLocation,
    OutOfMemory,
    NotPaused,
};

pub const Installed = struct {
    id: u32,
    script_id: u32,
    /// Resolved executable location in 1-based lines and 0-based columns.
    line: i32,
    column: i32,
};

/// Creates a breakpoint restricted to `script_id` and publishes it with that restriction already set, so no execution hook can observe it as a URL-wide breakpoint. The breakpoint is kept only when it resolves to an executable location; stored line and column stay as requested so later matching can resolve them again.
pub fn install(binding: anytype, script_id: u32, line: i32, column: i32, condition: []const u8, one_shot: bool, resolve_fn: anytype, refresh_fn: anytype) Error!Installed {
    if (script_id == 0 or line <= 0) return error.InvalidLocation;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    return installLocked(binding, script_id, line, column, condition, one_shot, resolve_fn, refresh_fn);
}

/// Same as `install`, for callers that already hold `binding.mutex` (e.g. acquired via `lockBinding`).
pub fn installLocked(binding: anytype, script_id: u32, line: i32, column: i32, condition: []const u8, one_shot: bool, resolve_fn: anytype, refresh_fn: anytype) Error!Installed {
    if (script_id == 0 or line <= 0) return error.InvalidLocation;
    const allocator = binding.journal.allocator;
    const script = binding.journal.findByIdLocked(script_id) orelse return error.UnknownScript;
    const url_copy = allocator.dupe(u8, script.url) catch return error.OutOfMemory;
    const cond = allocator.dupe(u8, condition) catch {
        allocator.free(url_copy);
        return error.OutOfMemory;
    };
    const id = binding.next_breakpoint_id;
    binding.next_breakpoint_id += 1;
    binding.breakpoints.append(allocator, .{
        .id = id,
        .url = url_copy,
        .line = line,
        .column = if (column < 0) 0 else column,
        .condition = cond,
        .script_id = script_id,
        .one_shot = one_shot,
    }) catch {
        allocator.free(url_copy);
        if (cond.len > 0) allocator.free(cond);
        return error.OutOfMemory;
    };
    _ = binding.breakpoint_count.fetchAdd(1, .seq_cst);
    const bp = &binding.breakpoints.items[binding.breakpoints.items.len - 1];
    const resolved = resolve_fn(script.*, bp.*) orelse {
        removeByIdLocked(binding, id);
        return error.UnresolvedLocation;
    };
    refresh_fn(binding);
    return .{ .id = id, .script_id = script_id, .line = resolved.line, .column = resolved.column };
}

fn removeByIdLocked(binding: anytype, id: u32) void {
    const allocator = binding.journal.allocator;
    for (binding.breakpoints.items, 0..) |bp, i| {
        if (bp.id != id) continue;
        allocator.free(bp.url);
        if (bp.condition.len > 0) allocator.free(bp.condition);
        _ = binding.breakpoints.swapRemove(i);
        _ = binding.breakpoint_count.fetchSub(1, .seq_cst);
        return;
    }
}

/// Removes every one-shot breakpoint. The caller holds the binding mutex.
pub fn clearOneShotLocked(binding: anytype, refresh_fn: anytype) void {
    const allocator = binding.journal.allocator;
    var index: usize = 0;
    var removed = false;
    while (index < binding.breakpoints.items.len) {
        const bp = binding.breakpoints.items[index];
        if (!bp.one_shot) {
            index += 1;
            continue;
        }
        allocator.free(bp.url);
        if (bp.condition.len > 0) allocator.free(bp.condition);
        _ = binding.breakpoints.swapRemove(index);
        _ = binding.breakpoint_count.fetchSub(1, .seq_cst);
        removed = true;
    }
    if (removed) refresh_fn(binding);
}

/// Script identity of the executing compilation unit. The native tag is the journal id assigned at compilation, so it stays valid after the journal evicts the source entry.
pub fn liveScriptId(tagged_script_id: ?u32, script_tag: u64) u32 {
    if (tagged_script_id) |id| return id;
    if (script_tag == 0 or script_tag > std.math.maxInt(u32)) return 0;
    return @intCast(script_tag);
}

pub fn scriptBoundMatches(bp_script_id: u32, tagged_script_id: ?u32, script_tag: u64) bool {
    if (bp_script_id == 0) return true;
    return liveScriptId(tagged_script_id, script_tag) == bp_script_id;
}
