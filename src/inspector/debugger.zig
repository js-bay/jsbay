//! Source breakpoints and execution control for native debugger hooks.
//!
//! QuickJS-family engines and Escargot report executable locations to this module. It decides whether to pause, then blocks the engine thread until `resumeExecution` or a step clears the pause. While paused it drains debugger control tasks so requests posted from another thread can inspect the live stack. JavaScriptCore uses Safari Web Inspector; Hermes owns its CDP pause loop.

const std = @import("std");
const backend = @import("../backend.zig");
const dispatch = @import("../runtime/dispatch.zig");
const engine = @import("../engine.zig");
const io = @import("../platform/io.zig");
const sync = @import("zev");
const debugger_gate = @import("debugger_gate.zig");

pub const PauseReason = enum { breakpoint, step, exception, other };

pub const PauseInfo = struct {
    reason: PauseReason,
    line: i32,
    column: i32,
    url: []const u8,
};

const source_journal = @import("source_journal.zig");
pub const ScriptInfo = source_journal.ScriptInfo;
pub const max_retained_scripts = source_journal.max_retained_scripts;
pub const max_retained_source_bytes = source_journal.max_retained_source_bytes;

pub const PauseHook = *const fn (instance_id: i32, info: PauseInfo) void;
pub const ScriptHook = *const fn (instance_id: i32, info: ScriptInfo) void;
pub const BreakLocationsHook = *const fn (instance_id: i32, script_id: u32) void;

pub const ExceptionPause = enum(u8) { none, uncaught, all };

const StepMode = enum { run, step_in, step_over, step_out };

const Breakpoint = struct {
    id: u32,
    url: []u8,
    line: i32,
    /// 0-based column. The stop moves to the first non-whitespace column at or after this one.
    column: i32 = 0,
    url_is_regex: bool = false,
    condition: []u8 = &.{},
    /// When non-zero, the breakpoint applies only to this journal script id.
    /// Zero keeps the URL / urlRegex match used by Debugger.setBreakpointByUrl.
    script_id: u32 = 0,
    /// Debugger.continueToLocation installs a breakpoint that is removed on the next pause.
    one_shot: bool = false,
};

const Script = source_journal.Script;
const SourceLocation = source_journal.SourceLocation;

const blackbox_cache_capacity: usize = 64;

const BlackboxCacheEntry = struct {
    url: []u8,
    revision: u64,
    matches: bool,
};

const Binding = struct {
    instance_id: i32,
    runtime: ?*anyopaque,
    source_armed: std.atomic.Value(bool) = .init(false),
    execution_armed: std.atomic.Value(bool) = .init(false),
    source_collection_owned: std.atomic.Value(bool) = .init(false),
    // Set during engine teardown. A binding can retain reader-thread configuration, but it must never be attached to a destroyed engine.
    abandoned: bool = false,
    handler_install_thread_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    alive: std.atomic.Value(u8) = std.atomic.Value(u8).init(1),
    pause: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    suppress: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    condition_source_suppression: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    skip_all_pauses: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    breakpoints_active: std.atomic.Value(u8) = std.atomic.Value(u8).init(1),
    breakpoint_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    resolved_breakpoint_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    has_unbound_fallback: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    has_pre_collector_bytecode: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    script_breakpoint_mask: [4]std.atomic.Value(u64) = .{ .init(0), .init(0), .init(0), .init(0) },
    script_retained_mask: [4]std.atomic.Value(u64) = .{ .init(0), .init(0), .init(0), .init(0) },
    break_requested: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    stepping_or_skip_pending: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    exception_mode: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    // One exception pause per throw. Follow-up JS_Throw calls from the same exception are ignored until the next source line.
    exception_hold: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    // debugger; pauses only after Debugger.enable.
    break_on_debugger: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    paused_line: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
    paused_column: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
    paused_depth: i32 = 0,
    paused_frame_token: u64 = 0,
    paused_reason: PauseReason = .breakpoint,
    mode: StepMode = .run,
    next_breakpoint_id: u32 = 1,
    mutex: sync.Mutex = .{},
    breakpoints: std.ArrayList(Breakpoint) = .empty,
    // Journal data and breakpoint policy share this Binding's mutex.
    journal: source_journal.Journal = .{ .allocator = std.heap.c_allocator },
    paused_script_tag: u64 = 0,
    paused_url: [512]u8 = undefined,
    paused_url_len: usize = 0,
    // After resume, ignore this exact frame line once. Nested eval resets QuickJS's last-line cache, so the same breakpoint would hit again. A callee's lines must not cancel that skip, or step-over stops on the call a second time when the callee returns.
    skip_line: i32 = -1,
    skip_column: i32 = -1,
    skip_depth: i32 = 0,
    skip_frame_token: u64 = 0,
    skip_url: [512]u8 = undefined,
    skip_url_len: usize = 0,
    skip_script_tag: u64 = 0,
    skip_seen_same: bool = false,
    skip_saw_deeper: bool = false,
    blackbox: std.ArrayList([]u8) = .empty,
    blackbox_revision: u64 = 0,
    blackbox_cache: std.ArrayList(BlackboxCacheEntry) = .empty,
};

pub const DebugFrame = struct {
    name: []u8,
    url: []u8,
    line: i32,
    column: i32,
    /// Zero is an explicitly unknown native compilation unit.
    script_tag: u64 = 0,
};

pub const BreakLocation = struct {
    breakpoint_id: u32,
    script_id: u32,
    line: i32,
    column: i32,
};

pub const PossibleBreakpointsError = error{
    ScriptUnknown,
    LocationsUnavailable,
    LocationsTruncated,
};

var table_mutex: sync.Mutex = .{};
var table: ?std.AutoHashMap(i32, *Binding) = null;
var pause_hook: std.atomic.Value(?PauseHook) = .init(null);
var script_hook: std.atomic.Value(?ScriptHook) = .init(null);
var break_locations_hook: std.atomic.Value(?BreakLocationsHook) = .init(null);

test "debugger hook storage uses atomic publication slots" {
    try std.testing.expect(@TypeOf(pause_hook) == std.atomic.Value(?PauseHook));
    try std.testing.expect(@TypeOf(script_hook) == std.atomic.Value(?ScriptHook));
    try std.testing.expect(@TypeOf(break_locations_hook) == std.atomic.Value(?BreakLocationsHook));
}

test "debugger: an idle enabled binding has no location work" {
    var binding: Binding = .{ .instance_id = -1, .runtime = null };
    try std.testing.expect(!hasPendingLocationWork(&binding));
    binding.breakpoint_count.store(1, .seq_cst);
    binding.resolved_breakpoint_count.store(1, .seq_cst);
    try std.testing.expect(hasPendingLocationWork(&binding));
    binding.breakpoints_active.store(0, .seq_cst);
    try std.testing.expect(!hasPendingLocationWork(&binding));
    binding.stepping_or_skip_pending.store(1, .seq_cst);
    try std.testing.expect(hasPendingLocationWork(&binding));
    binding.stepping_or_skip_pending.store(0, .seq_cst);
    binding.break_requested.store(1, .seq_cst);
    try std.testing.expect(hasPendingLocationWork(&binding));
}

fn hasPendingLocationWork(binding: *const Binding) bool {
    if (binding.break_requested.load(.seq_cst) != 0) return true;
    if (binding.stepping_or_skip_pending.load(.seq_cst) != 0) return true;
    return binding.breakpoints_active.load(.seq_cst) != 0 and binding.resolved_breakpoint_count.load(.seq_cst) != 0;
}

fn scriptHasBreakpoint(binding: *const Binding, script_id: u32) bool {
    const resolved = binding.resolved_breakpoint_count.load(.monotonic);
    if (resolved == 0) return false;
    if (script_id < 256) {
        const word_idx = script_id / 64;
        const bp_word = binding.script_breakpoint_mask[word_idx].load(.monotonic);
        const ret_word = binding.script_retained_mask[word_idx].load(.monotonic);
        return debugger_gate.scriptHasWordBreakpoint(resolved, binding.has_unbound_fallback.load(.monotonic) != 0, bp_word, ret_word, script_id);
    }
    return binding.has_unbound_fallback.load(.monotonic) != 0;
}

fn locationWorkPredicate(opaque_ptr: ?*anyopaque, script_tag: u64) callconv(.c) c_int {
    const binding: *Binding = @ptrCast(@alignCast(opaque_ptr orelse return 0));
    if (binding.alive.load(.seq_cst) == 0) return 0;
    if (binding.skip_all_pauses.load(.seq_cst) != 0) return 0;
    if (binding.suppress.load(.seq_cst) != 0) return 0;
    if (binding.exception_hold.load(.seq_cst) != 0) return 1;
    if (binding.break_requested.load(.seq_cst) != 0) return 1;
    if (binding.stepping_or_skip_pending.load(.seq_cst) != 0) return 1;
    if (binding.breakpoints_active.load(.seq_cst) == 0) return 0;
    if (binding.resolved_breakpoint_count.load(.seq_cst) == 0) return 0;
    if (script_tag <= std.math.maxInt(u32)) {
        if (!scriptHasBreakpoint(binding, @intCast(script_tag))) return 0;
    }
    return 1;
}

test "debugger: suppressed evaluation preserves the pending exception pause" {
    var binding: Binding = .{ .instance_id = -1, .runtime = null };
    binding.exception_hold.store(1, .seq_cst);
    binding.suppress.store(1, .seq_cst);
    try std.testing.expectEqual(@as(c_int, 0), locationWorkPredicate(&binding, 0));
    locationTrampoline(null, null, 1, 1, 0, 0, &binding);
    try std.testing.expectEqual(@as(u8, 1), binding.exception_hold.load(.seq_cst));
}

fn exceptionWorkPredicate(opaque_ptr: ?*anyopaque) callconv(.c) c_int {
    const binding: *Binding = @ptrCast(@alignCast(opaque_ptr orelse return 0));
    if (binding.alive.load(.seq_cst) == 0) return 0;
    if (binding.skip_all_pauses.load(.seq_cst) != 0) return 0;
    if (binding.suppress.load(.seq_cst) != 0) return 0;
    if (binding.exception_hold.load(.seq_cst) != 0) return 0;
    return @intFromBool(binding.exception_mode.load(.seq_cst) != @backingInt(ExceptionPause.none));
}

fn refreshSteppingOrSkipPendingLocked(binding: *Binding) void {
    const pending = binding.mode != .run or binding.skip_line >= 0;
    binding.stepping_or_skip_pending.store(if (pending) 1 else 0, .seq_cst);
}

fn bindings() *std.AutoHashMap(i32, *Binding) {
    if (table == null) {
        table = std.AutoHashMap(i32, *Binding).init(std.heap.c_allocator);
    }
    return &table.?;
}

pub fn setHooks(on_pause: ?PauseHook, on_script: ?ScriptHook) void {
    pause_hook.store(on_pause, .seq_cst);
    script_hook.store(on_script, .seq_cst);
}

pub fn setBreakLocationsHook(hook: ?BreakLocationsHook) void {
    break_locations_hook.store(hook, .seq_cst);
}

pub fn attach(instance_id: i32, runtime: *anyopaque) bool {
    if (!attachSourceCollector(instance_id, runtime)) return false;
    const binding = lockBinding(instance_id) orelse return false;
    defer binding.mutex.unlock();
    if (binding.abandoned) return false;
    // A second client can enable Debugger while a live client has already requested a pause. Only a cold-to-live transition discards stale state from a retired session.
    if (binding.alive.load(.seq_cst) == 0) binding.break_requested.store(0, .seq_cst);
    binding.alive.store(1, .seq_cst);
    armExecution(binding);
    syncLocationInstrumentationLocked(binding);
    return true;
}

pub fn attachSourceCollector(instance_id: i32, runtime: *anyopaque) bool {
    if (comptime !@import("build_options").inspector) return false;
    if (comptime !backend.supportsSourceJournal(backend.active_backend)) return false;
    table_mutex.lock();
    defer table_mutex.unlock();
    const map = bindings();
    if (map.get(instance_id)) |existing| {
        // A binding may have been prepared by the transport while the first Debugger.enable waits for an owner turn. Collector admission gives it a runtime but does not install execution callbacks.
        existing.mutex.lock();
        defer existing.mutex.unlock();
        if (existing.abandoned) return false;
        existing.runtime = runtime;
        existing.has_pre_collector_bytecode.store(1, .seq_cst);
        existing.source_collection_owned.store(true, .seq_cst);
        armSource(existing);
        return existing.source_armed.load(.seq_cst);
    }
    const binding = std.heap.c_allocator.create(Binding) catch return false;
    binding.* = .{
        .instance_id = instance_id,
        .runtime = runtime,
        .alive = std.atomic.Value(u8).init(0),
        .has_pre_collector_bytecode = std.atomic.Value(u8).init(1),
    };
    map.put(instance_id, binding) catch {
        destroyBinding(binding);
        return false;
    };
    binding.mutex.lock();
    binding.source_collection_owned.store(true, .seq_cst);
    armSource(binding);
    binding.mutex.unlock();
    return binding.source_armed.load(.seq_cst);
}

/// Retain reader-thread Debugger configuration while the first enable is queued. A prepared binding intentionally has no runtime and is never armed; `attach` is the sole owner-thread transition that installs native callbacks.
pub fn prepare(instance_id: i32) bool {
    if (comptime !@import("build_options").inspector) return false;
    if (comptime !backend.supportsSourceJournal(backend.active_backend)) return false;
    table_mutex.lock();
    defer table_mutex.unlock();
    const map = bindings();
    if (map.get(instance_id)) |existing| {
        existing.mutex.lock();
        defer existing.mutex.unlock();
        return !existing.abandoned;
    }
    const binding = std.heap.c_allocator.create(Binding) catch return false;
    binding.* = .{
        .instance_id = instance_id,
        .runtime = null,
        .alive = std.atomic.Value(u8).init(0),
    };
    map.put(instance_id, binding) catch {
        destroyBinding(binding);
        return false;
    };
    return true;
}

pub fn abandon(instance_id: i32) void {
    table_mutex.lock();
    defer table_mutex.unlock();
    const map = table orelse return;
    const binding = map.get(instance_id) orelse return;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    binding.abandoned = true;
    binding.alive.store(0, .seq_cst);
    binding.pause.store(0, .seq_cst);
    binding.break_requested.store(0, .seq_cst);
}

pub fn detach(instance_id: i32) void {
    table_mutex.lock();
    const removed = if (table) |*map| map.fetchRemove(instance_id) else null;
    table_mutex.unlock();
    const binding = removed orelse return;
    binding.value.mutex.lock();
    binding.value.alive.store(0, .seq_cst);
    binding.value.pause.store(0, .seq_cst);
    binding.value.break_requested.store(0, .seq_cst);
    disarmExecution(binding.value);
    disarmSource(binding.value);
    binding.value.mutex.unlock();
    destroyBinding(binding.value);
}

/// Stop native collection while retaining the binding's monotonically growing identity counters. Old bytecode tags must never resolve to a newly reused script id when a later DevTools session starts.
pub fn coolDown(instance_id: i32) void {
    const binding = lockBinding(instance_id) orelse return;
    defer binding.mutex.unlock();
    binding.alive.store(0, .seq_cst);
    binding.pause.store(0, .seq_cst);
    binding.break_requested.store(0, .seq_cst);
    disarmExecution(binding);
    // Keep the bounded journal until engine teardown so bytecode that outlives a DevTools session retains its compiler identity after reconnect.
    binding.journal.active_script_id = 0;
    binding.journal.collecting_script_id = 0;
    binding.paused_script_tag = 0;
}

/// Reader-thread session closure must immediately make execution callbacks inert. Native handler removal remains owner-thread work in `coolDown` so it never races a running VM callback.
pub fn deactivateExecution(instance_id: i32) void {
    const binding = lockBinding(instance_id) orelse return;
    defer binding.mutex.unlock();
    binding.alive.store(0, .seq_cst);
    binding.pause.store(0, .seq_cst);
    binding.break_requested.store(0, .seq_cst);
}

pub fn stopCollector(instance_id: i32) void {
    const binding = lockBinding(instance_id) orelse return;
    defer binding.mutex.unlock();
    binding.alive.store(0, .seq_cst);
    binding.pause.store(0, .seq_cst);
    binding.break_requested.store(0, .seq_cst);
    disarmExecution(binding);
    binding.source_collection_owned.store(false, .seq_cst);
    disarmSource(binding);
}

pub fn setBreakpointsActive(instance_id: i32, active: bool) void {
    const binding = lookup(instance_id) orelse return;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    binding.breakpoints_active.store(if (active) 1 else 0, .seq_cst);
    refreshResolvedBreakpointsLocked(binding);
}

pub fn setSkipAllPauses(instance_id: i32, skip: bool) void {
    const binding = lookup(instance_id) orelse return;
    binding.skip_all_pauses.store(if (skip) 1 else 0, .seq_cst);
    binding.mutex.lock();
    syncLocationInstrumentationLocked(binding);
    binding.mutex.unlock();
}

pub fn setExceptionPause(instance_id: i32, mode: ExceptionPause) void {
    const binding = lookup(instance_id) orelse return;
    binding.exception_mode.store(@backingInt(mode), .seq_cst);
}

/// A pause on an exception suppresses the next throw until execution reaches another line. A later eval is a new script, so it must honor the mode.
pub fn clearExceptionHold(instance_id: i32) void {
    const binding = lookup(instance_id) orelse return;
    binding.exception_hold.store(0, .seq_cst);
}

/// `debugger;` pauses only while this is set. Debugger.enable turns it on.
pub fn setDebuggerStatements(instance_id: i32, enabled: bool) void {
    const binding = lookup(instance_id) orelse return;
    binding.break_on_debugger.store(if (enabled) 1 else 0, .seq_cst);
}

pub fn debuggerStatementsEnabled(instance_id: i32) bool {
    const binding = lookup(instance_id) orelse return false;
    return binding.break_on_debugger.load(.seq_cst) != 0;
}

pub fn handlerInstallThreadId(instance_id: i32) u64 {
    const binding = lookup(instance_id) orelse return 0;
    return binding.handler_install_thread_id.load(.seq_cst);
}

pub fn requestPause(instance_id: i32) void {
    const binding = lockBinding(instance_id) orelse return;
    // A Debugger.pause received after the final session closes must not leak into a later session, nor may it touch the runtime from the reader.
    if (binding.alive.load(.seq_cst) == 0 or binding.abandoned) {
        binding.break_requested.store(0, .seq_cst);
        binding.mutex.unlock();
        return;
    }
    binding.break_requested.store(1, .seq_cst);
    syncLocationInstrumentationLocked(binding);
    if (comptime @import("build_options").inspector and backend.isQuickJsApiBackend(backend.active_backend)) {
        const qjs = @import("../backend.zig").ActiveEngineModule.c_api.qjs;
        if (binding.runtime) |rt| qjs.JS_RequestLocationCallback(@ptrCast(rt));
    }
    binding.mutex.unlock();
}

pub fn setBreakpoint(instance_id: i32, url: []const u8, line: i32) u32 {
    return setBreakpointEx(instance_id, url, line, 0, false, "");
}

pub fn setBreakpointEx(
    instance_id: i32,
    url: []const u8,
    line: i32,
    column: i32,
    url_is_regex: bool,
    condition: []const u8,
) u32 {
    if (line <= 0 or url.len == 0) return 0;
    const binding = lookup(instance_id) orelse return 0;
    const copy = std.heap.c_allocator.dupe(u8, url) catch return 0;
    const cond = std.heap.c_allocator.dupe(u8, condition) catch {
        std.heap.c_allocator.free(copy);
        return 0;
    };
    const col: i32 = if (column < 0) 0 else column;
    binding.mutex.lock();
    const id = binding.next_breakpoint_id;
    binding.next_breakpoint_id += 1;
    binding.breakpoints.append(std.heap.c_allocator, .{
        .id = id,
        .url = copy,
        .line = line,
        .column = col,
        .url_is_regex = url_is_regex,
        .condition = cond,
        .script_id = 0,
    }) catch {
        binding.mutex.unlock();
        std.heap.c_allocator.free(copy);
        std.heap.c_allocator.free(cond);
        return 0;
    };
    _ = binding.breakpoint_count.fetchAdd(1, .seq_cst);
    refreshResolvedBreakpointsLocked(binding);
    binding.mutex.unlock();
    return id;
}

pub fn setBreakpointForScript(
    instance_id: i32,
    script_id: u32,
    line: i32,
    column: i32,
    condition: []const u8,
) u32 {
    if (script_id == 0 or line <= 0) return 0;
    const info = scriptById(instance_id, script_id) orelse return 0;
    defer freeScriptInfo(info);
    const id = setBreakpointEx(instance_id, info.url, line, column, false, condition);
    if (id == 0) return 0;
    const binding = lookup(instance_id) orelse return id;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    for (binding.breakpoints.items) |*bp| {
        if (bp.id == id) {
            bp.script_id = script_id;
            break;
        }
    }
    refreshResolvedBreakpointsLocked(binding);
    return id;
}

pub fn setBlackboxPatterns(instance_id: i32, patterns: []const []const u8) void {
    const binding = lookup(instance_id) orelse return;
    replaceBlackboxPatterns(binding, patterns);
}

fn replaceBlackboxPatterns(binding: *Binding, patterns: []const []const u8) void {
    binding.mutex.lock();
    defer binding.mutex.unlock();
    for (binding.blackbox.items) |pat| std.heap.c_allocator.free(pat);
    binding.blackbox.clearRetainingCapacity();
    for (patterns) |pat| {
        const copy = std.heap.c_allocator.dupe(u8, pat) catch continue;
        binding.blackbox.append(std.heap.c_allocator, copy) catch {
            std.heap.c_allocator.free(copy);
        };
    }
    binding.blackbox_revision +%= 1;
    clearBlackboxCacheLocked(binding);
}

pub fn removeBreakpoint(instance_id: i32, id: u32) bool {
    const binding = lookup(instance_id) orelse return false;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    for (binding.breakpoints.items, 0..) |bp, i| {
        if (bp.id != id) continue;
        std.heap.c_allocator.free(bp.url);
        if (bp.condition.len > 0) std.heap.c_allocator.free(bp.condition);
        _ = binding.breakpoints.swapRemove(i);
        _ = binding.breakpoint_count.fetchSub(1, .seq_cst);
        refreshResolvedBreakpointsLocked(binding);
        return true;
    }
    return false;
}

pub fn continueToLocation(instance_id: i32, script_id: u32, line: i32, column: i32) bool {
    if (!isPaused(instance_id)) return false;
    const id = setBreakpointForScript(instance_id, script_id, line, column, "");
    if (id == 0) return false;
    const binding = lookup(instance_id) orelse return false;
    binding.mutex.lock();
    for (binding.breakpoints.items) |*bp| {
        if (bp.id == id) {
            bp.one_shot = true;
            break;
        }
    }
    binding.mutex.unlock();
    resumeExecution(instance_id);
    return true;
}

pub fn resumeExecution(instance_id: i32) void {
    continueWith(instance_id, .run);
}

pub fn stepIn(instance_id: i32) void {
    continueWith(instance_id, .step_in);
}

pub fn stepOver(instance_id: i32) void {
    continueWith(instance_id, .step_over);
}

pub fn stepOut(instance_id: i32) void {
    continueWith(instance_id, .step_out);
}

pub fn isPaused(instance_id: i32) bool {
    const binding = lookup(instance_id) orelse return false;
    return binding.pause.load(.seq_cst) != 0;
}

pub fn pausedLine(instance_id: i32) i32 {
    const binding = lookup(instance_id) orelse return 0;
    return binding.paused_line.load(.seq_cst);
}

pub fn pausedReason(instance_id: i32) PauseReason {
    const binding = lookup(instance_id) orelse return .breakpoint;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    return binding.paused_reason;
}

pub fn noteScript(instance_id: i32, url: []const u8, source: []const u8) void {
    _ = instance_id;
    _ = url;
    _ = source;
    // Compiler callbacks publish source metadata only after a successful compilation. Pre-publication would create phantom scriptParsed events for syntax failures and duplicate sourceURL identities.
}

fn registerScript(instance_id: i32, url: []const u8, source: []const u8) u32 {
    const binding = lookup(instance_id) orelse return 0;
    if (url.len == 0) return 0;
    const prepared = source_journal.prepare(url, source);
    binding.mutex.lock();
    const registration = binding.journal.registerLocked(prepared);
    refreshResolvedBreakpointsLocked(binding);
    binding.mutex.unlock();
    if (registration.published) |info| {
        defer freeScriptInfo(info);
        if (script_hook.load(.seq_cst)) |hook| hook(instance_id, info);
    }
    return registration.id;
}

/// Latest script id registered for `url`, or 0 when the url is unknown.
pub fn scriptIdForUrl(instance_id: i32, url: []const u8) u32 {
    const binding = lookup(instance_id) orelse return 0;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    return binding.journal.idForUrlLocked(url);
}

/// Resolves an evaluator-provided compilation tag. Unlike URL lookup this never guesses after a journal eviction or a tag from another unit.
pub fn scriptIdForTag(instance_id: i32, tag: u64) u32 {
    if (tag == 0 or tag > std.math.maxInt(u32)) return 0;
    const binding = lookup(instance_id) orelse return 0;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    return if (scriptByIdLocked(binding, @intCast(tag))) |script| script.id else 0;
}

/// Returns an independently owned snapshot. Release with freeScriptSnapshot.
pub fn snapshotScripts(instance_id: i32) []ScriptInfo {
    const binding = lookup(instance_id) orelse return &.{};
    binding.mutex.lock();
    defer binding.mutex.unlock();
    return binding.journal.snapshotLocked();
}

/// Returns an independently owned script. Release with freeScriptInfo.
pub fn scriptById(instance_id: i32, id: u32) ?ScriptInfo {
    const binding = lookup(instance_id) orelse return null;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    return binding.journal.snapshotByIdLocked(id);
}

pub fn scriptSourceLengthById(instance_id: i32, id: u32) ?usize {
    const binding = lookup(instance_id) orelse return null;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    const script = binding.journal.findByIdLocked(id) orelse return null;
    return script.source.len;
}

pub fn freeScriptInfo(info: ScriptInfo) void {
    source_journal.freeScriptInfo(std.heap.c_allocator, info);
}

pub fn freeScriptSnapshot(scripts: []ScriptInfo) void {
    source_journal.freeScriptSnapshot(std.heap.c_allocator, scripts);
}

/// Locations use 1-based lines and a 0 column. The caller frees the slice.
pub fn locationsFor(instance_id: i32, url: []const u8, line: i32) []BreakLocation {
    const binding = lookup(instance_id) orelse return &.{};
    binding.mutex.lock();
    defer binding.mutex.unlock();
    var breakpoint_id: u32 = 0;
    for (binding.breakpoints.items) |bp| {
        if (bp.line == line and std.mem.eql(u8, bp.url, url)) {
            breakpoint_id = bp.id;
            break;
        }
    }
    if (breakpoint_id == 0) return &.{};
    var list: std.ArrayList(BreakLocation) = .empty;
    for (binding.journal.scripts.items) |script| {
        if (!std.mem.eql(u8, script.url, url)) continue;
        const breakpoint = for (binding.breakpoints.items) |bp| {
            if (bp.id == breakpoint_id) break bp;
        } else continue;
        const resolved = resolveBreakpoint(script, breakpoint) orelse continue;
        list.append(std.heap.c_allocator, .{
            .breakpoint_id = breakpoint_id,
            .script_id = script.id,
            .line = resolved.line,
            .column = resolved.column,
        }) catch {};
    }
    return list.toOwnedSlice(std.heap.c_allocator) catch &.{};
}

/// Breakpoints that match this script's url and fall on a real line. The caller frees the slice.
pub fn breakpointsOnScript(instance_id: i32, script_id: u32) []BreakLocation {
    const binding = lookup(instance_id) orelse return &.{};
    binding.mutex.lock();
    defer binding.mutex.unlock();
    var found: ?Script = null;
    for (binding.journal.scripts.items) |script| {
        if (script.id == script_id) {
            found = script;
            break;
        }
    }
    const script = found orelse return &.{};
    var list: std.ArrayList(BreakLocation) = .empty;
    for (binding.breakpoints.items) |bp| {
        if (bp.script_id != 0 and bp.script_id != script.id) continue;
        if (!urlPatternMatch(bp, script.url)) continue;
        const resolved = resolveBreakpoint(script, bp) orelse continue;
        list.append(std.heap.c_allocator, .{
            .breakpoint_id = bp.id,
            .script_id = script.id,
            .line = resolved.line,
            .column = resolved.column,
        }) catch {};
    }
    return list.toOwnedSlice(std.heap.c_allocator) catch &.{};
}

/// Locations for one breakpoint. Column is the first breakable column. The caller frees the slice.
pub fn locationsForId(instance_id: i32, id: u32) []BreakLocation {
    const binding = lookup(instance_id) orelse return &.{};
    binding.mutex.lock();
    defer binding.mutex.unlock();
    var found: ?Breakpoint = null;
    for (binding.breakpoints.items) |bp| {
        if (bp.id == id) {
            found = bp;
            break;
        }
    }
    const bp = found orelse return &.{};
    var list: std.ArrayList(BreakLocation) = .empty;
    for (binding.journal.scripts.items) |script| {
        if (bp.script_id != 0 and bp.script_id != script.id) continue;
        if (!urlPatternMatch(bp, script.url)) continue;
        const resolved = resolveBreakpoint(script, bp) orelse continue;
        list.append(std.heap.c_allocator, .{
            .breakpoint_id = bp.id,
            .script_id = script.id,
            .line = resolved.line,
            .column = resolved.column,
        }) catch {};
    }
    return list.toOwnedSlice(std.heap.c_allocator) catch &.{};
}

/// Returns exact bytecode locations captured while this script was evaluated. `start` is inclusive and `end` is exclusive, with CDP's zero-based source coordinates. `restrictToFunction` is intentionally rejected by the CDP adapter because the native hooks do not expose a stable function-range identity.
pub fn possibleBreakpoints(
    instance_id: i32,
    script_id: u32,
    start_line0: i32,
    start_column0: i32,
    end_line0: i32,
    end_column0: i32,
) PossibleBreakpointsError![]BreakLocation {
    const binding = lookup(instance_id) orelse return error.ScriptUnknown;
    binding.mutex.lock();
    defer binding.mutex.unlock();
    for (binding.journal.scripts.items) |script| {
        if (script.id != script_id) continue;
        if (script.break_locations_truncated) return error.LocationsTruncated;
        if (!script.break_locations_collected) return error.LocationsUnavailable;
        var list: std.ArrayList(BreakLocation) = .empty;
        for (script.break_locations.items) |location| {
            const line0 = location.line - 1;
            const column0 = location.column;
            if (!locationInRange(line0, column0, start_line0, start_column0, end_line0, end_column0)) continue;
            list.append(std.heap.c_allocator, .{
                .breakpoint_id = 0,
                .script_id = script.id,
                .line = location.line,
                .column = location.column,
            }) catch {
                list.deinit(std.heap.c_allocator);
                return error.LocationsUnavailable;
            };
        }
        return list.toOwnedSlice(std.heap.c_allocator) catch error.LocationsUnavailable;
    }
    return error.ScriptUnknown;
}

fn locationInRange(line0: i32, column0: i32, start_line0: i32, start_column0: i32, end_line0: i32, end_column0: i32) bool {
    if (line0 < start_line0 or (line0 == start_line0 and column0 < start_column0)) return false;
    if (line0 > end_line0 or (line0 == end_line0 and column0 >= end_column0)) return false;
    return true;
}

/// Innermost frame first. Line is 1-based and column is 0-based. Caller frees each name and url, then the slice. Engine thread only, while paused.
pub fn copyDebugStack(instance_id: i32) []DebugFrame {
    if (comptime !@import("build_options").inspector) return &.{};
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const parsed = @import("../backend/jsc/backtrace.zig").copyStack(instance_id);
        defer if (parsed.len != 0) std.heap.c_allocator.free(parsed);
        if (parsed.len == 0) return &.{};
        const out = std.heap.c_allocator.alloc(DebugFrame, parsed.len) catch return &.{};
        for (parsed, 0..) |frame, i| {
            out[i] = .{
                .name = frame.name,
                .url = frame.url,
                .line = frame.line,
                .column = frame.column,
            };
        }
        return out;
    }
    if (comptime !backend.supportsDebugger(backend.active_backend)) return &.{};
    const ctx = engine.getContext(instance_id) orelse return &.{};
    const c_api = backend.ActiveEngineModule.c_api;
    const NativeFrame = if (comptime backend.isEscargotBackend(backend.active_backend)) c_api.DebugFrame else c_api.qjs.JSDebugFrameInfo;
    var raw: [64]NativeFrame = undefined;
    const n = if (comptime backend.isEscargotBackend(backend.active_backend)) c_api.escargot_debugger_copy_stack(ctx, &raw, raw.len) else c_api.qjs.JS_CopyDebugStack(ctx, &raw, raw.len);
    if (n <= 0) return &.{};
    const count: usize = @intCast(n);
    const out = std.heap.c_allocator.alloc(DebugFrame, count) catch return &.{};
    for (raw[0..count], 0..) |frame, i| {
        const name = std.mem.sliceTo(&frame.name, 0);
        const url = std.mem.sliceTo(&frame.filename, 0);
        const column: i32 = if (frame.column > 0) frame.column - 1 else 0;
        out[i] = .{
            .name = std.heap.c_allocator.dupe(u8, name) catch &.{},
            .url = dupeSourceUrl(instance_id, frame.script_tag, url) catch &.{},
            .line = frame.line,
            .column = column,
            .script_tag = if (comptime backend.supportsSourceJournal(backend.active_backend)) frame.script_tag else 0,
        };
    }
    return out;
}

/// Caller-owned storage for one stack frame. `writeDebugStack` fills `name_len` / `url_len` and does not allocate.
pub const StackFrameBuf = struct {
    name: []u8,
    url: []u8,
    name_len: usize = 0,
    url_len: usize = 0,
    line: i32 = 0,
    column: i32 = 0,
    script_tag: u64 = 0,
};

/// Innermost frame first. Line is 1-based and column is 0-based, matching `copyDebugStack`. Copies into `out` and does not allocate. At most 16 frames are copied. Engine thread only.
pub fn writeDebugStack(instance_id: i32, out: []StackFrameBuf) usize {
    if (comptime !@import("build_options").inspector) return 0;
    if (out.len == 0) return 0;
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        return @import("../backend/jsc/backtrace.zig").writeStack(instance_id, out);
    }
    if (comptime !backend.supportsDebugger(backend.active_backend)) return 0;
    const ctx = engine.getContext(instance_id) orelse return 0;
    const c_api = backend.ActiveEngineModule.c_api;
    const NativeFrame = if (comptime backend.isEscargotBackend(backend.active_backend)) c_api.DebugFrame else c_api.qjs.JSDebugFrameInfo;
    var raw: [16]NativeFrame = undefined;
    const max_n: usize = @min(out.len, raw.len);
    const n = if (comptime backend.isEscargotBackend(backend.active_backend)) c_api.escargot_debugger_copy_stack(ctx, &raw, @intCast(max_n)) else c_api.qjs.JS_CopyDebugStack(ctx, &raw, @intCast(max_n));
    if (n <= 0) return 0;
    const count: usize = @min(@as(usize, @intCast(n)), max_n);
    for (raw[0..count], out[0..count]) |frame, *dst| {
        const name = std.mem.sliceTo(&frame.name, 0);
        const url = std.mem.sliceTo(&frame.filename, 0);
        const name_len = @min(name.len, dst.name.len);
        const url_len = @min(url.len, dst.url.len);
        if (name_len != 0) @memcpy(dst.name[0..name_len], name[0..name_len]);
        if (url_len != 0) @memcpy(dst.url[0..url_len], url[0..url_len]);
        dst.name_len = name_len;
        dst.url_len = url_len;
        dst.line = frame.line;
        dst.column = if (frame.column > 0) frame.column - 1 else 0;
        dst.script_tag = if (comptime backend.supportsSourceJournal(backend.active_backend)) frame.script_tag else 0;
    }
    return count;
}

/// The receiver of a paused frame, when it is an object. Caller frees it. Engine thread only, while paused.
pub fn copyDebugThis(instance_id: i32, frame_index: i32) ?backend.ActiveEngine.Value {
    if (comptime !@import("build_options").inspector) return null;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        const ctx = engine.getContext(instance_id) orelse return null;
        return backend.ActiveEngineModule.c_api.escargot_debugger_this(ctx, frame_index);
    }
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return null;
    const ctx = engine.getContext(instance_id) orelse return null;
    const c_api = @import("../backend.zig").ActiveEngineModule.c_api;
    const qjs = c_api.qjs;
    const local = qjs.JS_CopyDebugScope(ctx, frame_index, 0);
    if (local.tag == @import("../backend.zig").ActiveEngineModule.qjs.JS_TAG_EXCEPTION) return null;
    defer backend.ActiveEngine.freeValue(ctx, local);
    const this_val = qjs.JS_GetPropertyStr(ctx, local, "this");
    if (c_api.jsIsException(this_val) or c_api.jsIsUndefined(this_val) or c_api.jsbay_qjs_JS_IsObject(this_val) == 0) {
        backend.ActiveEngine.freeValue(ctx, this_val);
        return null;
    }
    return this_val;
}

pub fn copyDebugScope(instance_id: i32, frame_index: i32, scope: u8) ?backend.ActiveEngine.Value {
    if (comptime !@import("build_options").inspector) return null;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        const ctx = engine.getContext(instance_id) orelse return null;
        return backend.ActiveEngineModule.c_api.escargot_debugger_scope(ctx, frame_index, scope);
    }
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return null;
    const ctx = engine.getContext(instance_id) orelse return null;
    const qjs = @import("../backend.zig").ActiveEngineModule.c_api.qjs;
    const value = qjs.JS_CopyDebugScope(ctx, frame_index, scope);
    if (value.tag == @import("../backend.zig").ActiveEngineModule.qjs.JS_TAG_EXCEPTION) return null;
    return value;
}

pub const FrameEval = struct {
    ok: bool,
    text: []u8,
};

pub const FrameValue = struct {
    value: ?backend.ActiveEngine.Value = null,
    exception: ?backend.ActiveEngine.Value = null,
};

/// Preserves primitive types and retained object identity for a paused-frame expression. The caller releases either returned engine value on the owner thread.
pub fn evalDebugFrameValue(instance_id: i32, frame_index: i32, expr: []const u8) FrameValue {
    if (comptime !@import("build_options").inspector or !backend.supportsDebugger(backend.active_backend)) return .{};
    const ctx = engine.getContext(instance_id) orelse return .{};
    const c_api = backend.ActiveEngineModule.c_api;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        var exception: c_api.Value = null;
        const result = c_api.escargot_debugger_eval_frame(ctx, frame_index, expr.ptr, expr.len, &exception);
        if (exception) |thrown| return .{ .exception = thrown };
        if (result) |value| return .{ .value = value };
        return .{};
    }
    const qjs = c_api.qjs;
    const value = qjs.JS_EvalInDebugFrame(ctx, frame_index, expr.ptr, expr.len);
    if (value.tag == qjs.JS_TAG_EXCEPTION) return .{ .exception = qjs.JS_GetException(ctx) };
    return .{ .value = value };
}

/// Evaluate `expr` in a paused frame. Caller frees `text`. Engine thread only.
pub fn evalDebugFrame(instance_id: i32, frame_index: i32, expr: []const u8) FrameEval {
    if (comptime !@import("build_options").inspector) return .{ .ok = false, .text = &.{} };
    const ctx = engine.getContext(instance_id) orelse return .{ .ok = false, .text = &.{} };
    const ActiveEngine = backend.ActiveEngine;
    const result = evalDebugFrameValue(instance_id, frame_index, expr);
    if (result.exception) |thrown| {
        const text = ActiveEngine.valueToString(ctx, thrown) orelse
            std.heap.c_allocator.dupe(u8, "exception") catch &.{};
        ActiveEngine.freeValue(ctx, thrown);
        return .{ .ok = false, .text = @constCast(text) };
    }
    const value = result.value orelse return .{ .ok = false, .text = &.{} };
    const text = ActiveEngine.valueToString(ctx, value) orelse
        std.heap.c_allocator.dupe(u8, "") catch &.{};
    ActiveEngine.freeValue(ctx, value);
    return .{ .ok = true, .text = @constCast(text) };
}

fn continueWith(instance_id: i32, mode: StepMode) void {
    const binding = lookup(instance_id) orelse return;
    binding.mutex.lock();
    binding.mode = mode;
    const n = binding.paused_url_len;
    if (n > 0) @memcpy(binding.skip_url[0..n], binding.paused_url[0..n]);
    binding.skip_url_len = n;
    binding.skip_script_tag = binding.paused_script_tag;
    binding.skip_line = binding.paused_line.load(.seq_cst);
    binding.skip_column = binding.paused_column.load(.seq_cst);
    binding.skip_depth = binding.paused_depth;
    binding.skip_frame_token = binding.paused_frame_token;
    binding.skip_seen_same = false;
    binding.skip_saw_deeper = false;
    refreshSteppingOrSkipPendingLocked(binding);
    syncLocationInstrumentationLocked(binding);
    binding.mutex.unlock();
    binding.pause.store(0, .seq_cst);
}

fn consumeSkip(binding: *Binding, url: []const u8, line: i32, column: i32, depth: i32, script_tag: u64, frame_token: u64, repeated: bool) bool {
    binding.mutex.lock();
    defer binding.mutex.unlock();
    if (binding.skip_line < 0) return false;
    const same = binding.skip_frame_token == frame_token and binding.skip_script_tag == script_tag and binding.skip_line == line and binding.skip_depth == depth and binding.skip_column == column and
        binding.skip_url_len == url.len and
        std.mem.eql(u8, binding.skip_url[0..binding.skip_url_len], url);
    if (same and repeated) {
        if (binding.skip_saw_deeper) {
            binding.skip_line = -1;
            binding.skip_column = -1;
            binding.skip_url_len = 0;
            binding.skip_script_tag = 0;
            refreshSteppingOrSkipPendingLocked(binding);
            return true;
        }
        binding.skip_line = -1;
        binding.skip_column = -1;
        binding.skip_url_len = 0;
        binding.skip_script_tag = 0;
        refreshSteppingOrSkipPendingLocked(binding);
        return true;
    }
    if (depth > binding.skip_depth) {
        binding.skip_saw_deeper = true;
        return false;
    }
    binding.skip_line = -1;
    binding.skip_column = -1;
    binding.skip_url_len = 0;
    binding.skip_script_tag = 0;
    refreshSteppingOrSkipPendingLocked(binding);
    return false;
}

fn lookup(instance_id: i32) ?*Binding {
    table_mutex.lock();
    defer table_mutex.unlock();
    const map = table orelse return null;
    return map.get(instance_id);
}

/// Locks a binding while it is still pinned by the table. Callers release `binding.mutex`; detach takes the same table-then-binding order before it can remove and free the record.
fn lockBinding(instance_id: i32) ?*Binding {
    table_mutex.lock();
    const map = table orelse {
        table_mutex.unlock();
        return null;
    };
    const binding = map.get(instance_id) orelse {
        table_mutex.unlock();
        return null;
    };
    binding.mutex.lock();
    table_mutex.unlock();
    return binding;
}

fn armSource(binding: *Binding) void {
    if (comptime !@import("build_options").inspector) return;
    if (comptime !backend.supportsSourceJournal(backend.active_backend)) return;
    if (binding.source_armed.load(.seq_cst)) return;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        const ctx = engine.getContext(binding.instance_id) orelse return;
        const armed = backend.ActiveEngineModule.c_api.escargot_debugger_attach(ctx, @ptrCast(&scriptTagTrampoline), @ptrCast(&breakLocationTrampoline), @ptrCast(&locationTrampoline), @ptrCast(&escargotDebuggerTrampoline), binding);
        binding.source_armed.store(armed, .seq_cst);
        return;
    }
    const rt = binding.runtime orelse return;
    const qjs = @import("../backend.zig").ActiveEngineModule.c_api.qjs;
    qjs.JS_SetScriptTagHandler(@ptrCast(rt), @ptrCast(&scriptTagTrampoline), binding);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        qjs.JS_SetBreakLocationHandler(@ptrCast(rt), @ptrCast(&breakLocationTrampoline), binding);
    }
    binding.source_armed.store(true, .seq_cst);
}

fn armExecution(binding: *Binding) void {
    if (comptime !@import("build_options").inspector) return;
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    if (binding.execution_armed.load(.seq_cst)) return;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        const ctx = engine.getContext(binding.instance_id) orelse return;
        backend.ActiveEngineModule.c_api.escargot_debugger_set_execution(ctx, true);
        binding.handler_install_thread_id.store(@intCast(std.Thread.getCurrentId()), .seq_cst);
        binding.execution_armed.store(true, .seq_cst);
        return;
    }
    const rt = binding.runtime orelse return;
    const qjs = @import("../backend.zig").ActiveEngineModule.c_api.qjs;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        qjs.JS_SetLocationHandler(@ptrCast(rt), @ptrCast(&locationTrampoline), binding);
        qjs.JS_SetExceptionHandler(@ptrCast(rt), @ptrCast(&exceptionTrampoline), binding);
        qjs.jsbay_qjs_set_location_work_predicate(@ptrCast(rt), &locationWorkPredicate);
        qjs.jsbay_qjs_set_exception_work_predicate(@ptrCast(rt), @ptrCast(&exceptionWorkPredicate));
        qjs.JS_SetDebuggerHandler(@ptrCast(rt), @ptrCast(&debuggerTrampoline), binding);
    }
    binding.handler_install_thread_id.store(@intCast(std.Thread.getCurrentId()), .seq_cst);
    binding.execution_armed.store(true, .seq_cst);
}

fn disarmExecution(binding: *Binding) void {
    if (comptime !@import("build_options").inspector) return;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        if (!binding.execution_armed.swap(false, .seq_cst)) return;
        if (engine.getContext(binding.instance_id)) |ctx| backend.ActiveEngineModule.c_api.escargot_debugger_set_execution(ctx, false);
        binding.handler_install_thread_id.store(0, .seq_cst);
        return;
    }
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return;
    if (!binding.execution_armed.swap(false, .seq_cst)) return;
    const rt = binding.runtime orelse return;
    const qjs = @import("../backend.zig").ActiveEngineModule.c_api.qjs;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        qjs.jsbay_qjs_set_location_work_predicate(@ptrCast(rt), null);
        qjs.jsbay_qjs_set_exception_work_predicate(@ptrCast(rt), null);
        qjs.JS_SetLocationHandler(@ptrCast(rt), null, null);
        qjs.JS_SetExceptionHandler(@ptrCast(rt), null, null);
        qjs.JS_SetDebuggerHandler(@ptrCast(rt), null, null);
    }
    binding.handler_install_thread_id.store(0, .seq_cst);
}

fn disarmSource(binding: *Binding) void {
    if (comptime !@import("build_options").inspector) return;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        if (!binding.source_armed.swap(false, .seq_cst)) return;
        if (engine.getContext(binding.instance_id)) |ctx| backend.ActiveEngineModule.c_api.escargot_debugger_detach(ctx);
        return;
    }
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return;
    if (!binding.source_armed.swap(false, .seq_cst)) return;
    const rt = binding.runtime orelse return;
    const qjs = @import("../backend.zig").ActiveEngineModule.c_api.qjs;
    qjs.JS_SetScriptTagHandler(@ptrCast(rt), null, null);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) qjs.JS_SetBreakLocationHandler(@ptrCast(rt), null, null);
}

fn destroyBinding(binding: *Binding) void {
    for (binding.breakpoints.items) |bp| {
        std.heap.c_allocator.free(bp.url);
        if (bp.condition.len > 0) std.heap.c_allocator.free(bp.condition);
    }
    binding.breakpoints.deinit(std.heap.c_allocator);
    for (binding.blackbox.items) |pat| std.heap.c_allocator.free(pat);
    binding.blackbox.deinit(std.heap.c_allocator);
    clearBlackboxCacheLocked(binding);
    binding.blackbox_cache.deinit(std.heap.c_allocator);
    binding.journal.deinit();
    binding.mutex.deinit();
    std.heap.c_allocator.destroy(binding);
}

test "debugger: blackbox cache invalidates and evicts without changing matches" {
    const binding = try std.heap.c_allocator.create(Binding);
    defer destroyBinding(binding);
    binding.* = .{ .instance_id = -1, .runtime = null };

    const first = [_][]const u8{"blocked\\.js"};
    replaceBlackboxPatterns(binding, &first);
    try std.testing.expect(isBlackboxed(binding, "blocked.js"));
    try std.testing.expectEqual(@as(usize, 1), binding.blackbox_cache.items.len);
    try std.testing.expect(isBlackboxed(binding, "blocked.js"));
    try std.testing.expectEqual(@as(usize, 1), binding.blackbox_cache.items.len);

    const second = [_][]const u8{"other\\.js"};
    replaceBlackboxPatterns(binding, &second);
    try std.testing.expect(!isBlackboxed(binding, "blocked.js"));
    try std.testing.expect(isBlackboxed(binding, "other.js"));

    var number: usize = 0;
    while (number < blackbox_cache_capacity + 1) : (number += 1) {
        var name: [32]u8 = undefined;
        const url = try std.fmt.bufPrint(&name, "item-{d}.js", .{number});
        try std.testing.expect(!isBlackboxed(binding, url));
    }
    try std.testing.expectEqual(blackbox_cache_capacity, binding.blackbox_cache.items.len);
    try std.testing.expect(isBlackboxed(binding, "other.js"));
}

test "debugger: blackbox cache keeps no entries for empty patterns" {
    const binding = try std.heap.c_allocator.create(Binding);
    defer destroyBinding(binding);
    binding.* = .{ .instance_id = -4, .runtime = null };

    var number: usize = 0;
    while (number < blackbox_cache_capacity + 1) : (number += 1) {
        var name: [32]u8 = undefined;
        const url = try std.fmt.bufPrint(&name, "empty-{d}.js", .{number});
        try std.testing.expect(!isBlackboxed(binding, url));
    }
    try std.testing.expectEqual(@as(usize, 0), binding.blackbox_cache.items.len);
}

test "debugger: blackbox cache does not publish an obsolete revision" {
    const binding = try std.heap.c_allocator.create(Binding);
    defer destroyBinding(binding);
    binding.* = .{ .instance_id = -2, .runtime = null };

    const first = [_][]const u8{"old\\.js"};
    replaceBlackboxPatterns(binding, &first);
    binding.mutex.lock();
    const old_revision = binding.blackbox_revision;
    binding.mutex.unlock();

    const second = [_][]const u8{"new\\.js"};
    replaceBlackboxPatterns(binding, &second);
    binding.mutex.lock();
    defer binding.mutex.unlock();
    try std.testing.expect(!publishBlackboxResultLocked(binding, "old.js", old_revision, true));
    try std.testing.expectEqual(@as(usize, 0), binding.blackbox_cache.items.len);
}

test "debugger: blackbox cache snapshot releases partial OOM allocations" {
    const patterns = [_][]const u8{ "first\\.js", "second\\.js", "third\\.js" };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, input: []const []const u8) !void {
            var copies = try cloneBlackboxPatterns(allocator, input);
            defer freeBlackboxPatternCopies(allocator, &copies);
        }
    }.run, .{patterns[0..]});
}

fn shouldPause(binding: *Binding, url: []const u8, line: i32, column: i32, depth: i32, script_tag: u64, frame_token: u64, repeated: bool, breakpoint_eligible: bool) ?PauseReason {
    return breakpointHit(binding, url, line, column, depth, script_tag, frame_token, repeated, breakpoint_eligible);
}

fn breakpointHit(binding: *Binding, url: []const u8, line: i32, column: i32, depth: i32, script_tag: u64, frame_token: u64, repeated: bool, breakpoint_eligible: bool) ?PauseReason {
    binding.mutex.lock();
    if (binding.break_requested.swap(0, .seq_cst) != 0) {
        binding.mutex.unlock();
        return .other;
    }
    if (breakpoint_eligible and !repeated and binding.breakpoints_active.load(.seq_cst) != 0) {
        var index: usize = 0;
        while (index < binding.breakpoints.items.len) : (index += 1) {
            const bp = binding.breakpoints.items[index];
            const tagged_script = scriptByTagLocked(binding, script_tag);
            const breakpoint_url = if (tagged_script) |script| script.url else url;
            if (bp.script_id != 0) {
                const live_id = if (tagged_script) |script| script.id else 0;
                if (live_id != bp.script_id) continue;
            }
            if (!urlPatternMatch(bp, breakpoint_url)) continue;
            if (tagged_script) |script| {
                const resolved = resolveBreakpoint(script.*, bp) orelse continue;
                if (resolved.line != line or resolved.column != column) continue;
            } else if (bp.line != line or bp.column != column) continue;
            const cond = std.heap.c_allocator.dupe(u8, bp.condition) catch continue;
            binding.mutex.unlock();
            const ok = cond.len == 0 or conditionPasses(binding, cond);
            if (cond.len > 0) std.heap.c_allocator.free(cond);
            if (ok) return .breakpoint;
            binding.mutex.lock();
        }
    }
    const same_paused_location = binding.paused_frame_token == frame_token and binding.paused_script_tag == script_tag and binding.paused_line.load(.seq_cst) == line and binding.paused_depth == depth and binding.paused_url_len == url.len and std.mem.eql(u8, binding.paused_url[0..binding.paused_url_len], url);
    const stepped = switch (binding.mode) {
        .step_in => !same_paused_location,
        .step_over => depth < binding.paused_depth or (depth == binding.paused_depth and !same_paused_location),
        .step_out => depth < binding.paused_depth,
        .run => false,
    };
    binding.mutex.unlock();
    return if (stepped) .step else null;
}

fn scriptByUrlLocked(binding: *Binding, url: []const u8) ?Script {
    var found: ?Script = null;
    for (binding.journal.scripts.items) |script| {
        if (std.mem.eql(u8, script.url, url)) found = script;
    }
    return found;
}

fn urlPatternMatch(bp: Breakpoint, url: []const u8) bool {
    return debugger_gate.urlPatternMatch(bp, url);
}

fn isBlackboxed(binding: *Binding, url: []const u8) bool {
    while (true) {
        binding.mutex.lock();
        if (binding.blackbox.items.len == 0) {
            binding.mutex.unlock();
            return false;
        }
        if (lookupBlackboxCacheLocked(binding, url)) |matches| {
            binding.mutex.unlock();
            return matches;
        }
        const revision = binding.blackbox_revision;
        var copies = cloneBlackboxPatterns(std.heap.c_allocator, binding.blackbox.items) catch {
            const matches = matchesBlackboxPatterns(binding.blackbox.items, url);
            binding.mutex.unlock();
            return matches;
        };
        binding.mutex.unlock();

        const matches = matchesBlackboxPatterns(copies.items, url);
        binding.mutex.lock();
        const published = publishBlackboxResultLocked(binding, url, revision, matches);
        binding.mutex.unlock();
        freeBlackboxPatternCopies(std.heap.c_allocator, &copies);
        if (published) return matches;
    }
}

fn cloneBlackboxPatterns(allocator: std.mem.Allocator, patterns: anytype) !std.ArrayList([]u8) {
    var copies: std.ArrayList([]u8) = .empty;
    errdefer freeBlackboxPatternCopies(allocator, &copies);
    for (patterns) |pat| {
        const copy = try allocator.dupe(u8, pat);
        copies.append(allocator, copy) catch |err| {
            allocator.free(copy);
            return err;
        };
    }
    return copies;
}

fn freeBlackboxPatternCopies(allocator: std.mem.Allocator, copies: *std.ArrayList([]u8)) void {
    for (copies.items) |pat| allocator.free(pat);
    copies.deinit(allocator);
}

fn matchesBlackboxPatterns(patterns: []const []u8, url: []const u8) bool {
    for (patterns) |pat| {
        if (debugger_gate.regexSearch(pat, url)) return true;
    }
    return false;
}

fn lookupBlackboxCacheLocked(binding: *Binding, url: []const u8) ?bool {
    for (binding.blackbox_cache.items) |entry| {
        if (entry.revision == binding.blackbox_revision and std.mem.eql(u8, entry.url, url)) return entry.matches;
    }
    return null;
}

fn clearBlackboxCacheLocked(binding: *Binding) void {
    for (binding.blackbox_cache.items) |entry| std.heap.c_allocator.free(entry.url);
    binding.blackbox_cache.clearRetainingCapacity();
}

fn publishBlackboxResultLocked(binding: *Binding, url: []const u8, revision: u64, matches: bool) bool {
    if (revision != binding.blackbox_revision) return false;
    const copy = std.heap.c_allocator.dupe(u8, url) catch return true;
    if (binding.blackbox_cache.items.len == blackbox_cache_capacity) {
        const evicted = binding.blackbox_cache.orderedRemove(0);
        std.heap.c_allocator.free(evicted.url);
    }
    binding.blackbox_cache.append(std.heap.c_allocator, .{
        .url = copy,
        .revision = binding.blackbox_revision,
        .matches = matches,
    }) catch {
        std.heap.c_allocator.free(copy);
        return true;
    };
    return true;
}

fn conditionPasses(binding: *Binding, expr: []const u8) bool {
    binding.suppress.store(1, .seq_cst);
    defer binding.suppress.store(0, .seq_cst);
    _ = binding.condition_source_suppression.fetchAdd(1, .seq_cst);
    defer _ = binding.condition_source_suppression.fetchSub(1, .seq_cst);
    const wrapped = std.fmt.allocPrint(std.heap.c_allocator, "!!({s})", .{expr}) catch return false;
    defer std.heap.c_allocator.free(wrapped);
    const result = evalDebugFrame(binding.instance_id, 0, wrapped);
    defer if (result.text.len > 0) std.heap.c_allocator.free(result.text);
    return result.ok and std.mem.eql(u8, result.text, "true");
}

fn firstBreakColumn(source: []const u8, line: i32, requested: i32) ?i32 {
    if (line <= 0) return null;
    var current: i32 = 1;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= source.len) : (i += 1) {
        if (i == source.len or source[i] == '\n') {
            if (current == line) return columnOnLine(source[start..i], requested);
            current += 1;
            start = i + 1;
        }
    }
    return null;
}

/// Maps a requested breakpoint to the earliest native executable location at or after it. Source-only journals retain their line-based lookup.
fn resolveBreakpoint(script: Script, bp: Breakpoint) ?struct { line: i32, column: i32 } {
    if (comptime backend.supportsDebugger(backend.active_backend)) {
        if (!script.break_locations_collected or script.break_locations_truncated) return null;
        var resolved: ?SourceLocation = null;
        const requested_column: i32 = if (comptime backend.isEscargotBackend(backend.active_backend)) 0 else bp.column;
        for (script.break_locations.items) |location| {
            if (location.line < bp.line) continue;
            if (location.line == bp.line and location.column < requested_column) continue;
            if (resolved == null or location.line < resolved.?.line or (requested_column != 0 and location.line == resolved.?.line and location.column < resolved.?.column)) {
                resolved = location;
            }
        }
        if (resolved) |location| return .{ .line = location.line, .column = location.column };
        return null;
    }
    const column = firstBreakColumn(script.source, bp.line, bp.column) orelse return null;
    return .{ .line = bp.line, .column = column };
}


fn syncLocationInstrumentationLocked(binding: *Binding) void {
    if (comptime backend.active_backend != .quickjs_ng) return;
    if (comptime !@import("build_options").inspector) return;
    const rt = binding.runtime orelse return;
    const qjs = backend.ActiveEngineModule.c_api.qjs;
    const alive = binding.alive.load(.seq_cst) != 0;
    const skip = binding.skip_all_pauses.load(.seq_cst) != 0;
    const pause = binding.break_requested.load(.seq_cst) != 0;
    const step = binding.stepping_or_skip_pending.load(.seq_cst) != 0;
    const exception_hold = binding.exception_hold.load(.seq_cst) != 0;
    const bps = binding.breakpoints_active.load(.seq_cst) != 0 and binding.resolved_breakpoint_count.load(.seq_cst) != 0;
    const hot = alive and !skip and (pause or step or exception_hold or bps);
    const force_all = alive and !skip and (pause or step or exception_hold);
    qjs.jsbay_qjs_set_location_instrumentation(@ptrCast(rt), @intFromBool(hot), @intFromBool(force_all));
}

fn publishBreakpointLinesLocked(binding: *Binding) void {
    if (comptime backend.active_backend != .quickjs_ng) return;
    if (comptime !@import("build_options").inspector) return;
    const rt = binding.runtime orelse return;
    const qjs = backend.ActiveEngineModule.c_api.qjs;
    var lines: [64]c_int = undefined;
    var count: usize = 0;
    var mark_all = false;
    if (binding.breakpoints_active.load(.seq_cst) != 0) {
        for (binding.breakpoints.items) |bp| {
            var any_resolved = false;
            for (binding.journal.scripts.items) |script| {
                if (bp.script_id != 0 and script.id != bp.script_id) continue;
                if (!urlPatternMatch(bp, script.url)) continue;
                const resolved = resolveBreakpoint(script, bp) orelse {
                    if (!script.break_locations_collected or script.break_locations_truncated) mark_all = true;
                    continue;
                };
                any_resolved = true;
                if (count < lines.len) {
                    lines[count] = resolved.line;
                    count += 1;
                } else mark_all = true;
            }
            if (!any_resolved) mark_all = true;
        }
    }
    if (mark_all) {
        qjs.jsbay_qjs_set_breakpoint_lines(@ptrCast(rt), null, -1);
    } else {
        qjs.jsbay_qjs_set_breakpoint_lines(@ptrCast(rt), &lines, @intCast(count));
    }
}

fn refreshResolvedBreakpointsLocked(binding: *Binding) void {
    var out_bp_mask: [4]u64 = undefined;
    var out_ret_mask: [4]u64 = undefined;
    const res = debugger_gate.refreshResolvedBreakpoints(
        binding.breakpoints_active.load(.seq_cst) != 0,
        binding.breakpoints.items,
        binding.journal.scripts.items,
        binding.journal.next_script_id,
        binding.has_pre_collector_bytecode.load(.seq_cst) != 0,
        resolveBreakpoint,
        &out_bp_mask,
        &out_ret_mask,
    );
    for (0..4) |i| {
        binding.script_breakpoint_mask[i].store(out_bp_mask[i], .seq_cst);
        binding.script_retained_mask[i].store(out_ret_mask[i], .seq_cst);
    }
    binding.has_unbound_fallback.store(if (res.has_unbound_fallback) 1 else 0, .seq_cst);
    binding.resolved_breakpoint_count.store(res.total_resolved, .seq_cst);
    publishBreakpointLinesLocked(binding);
    syncLocationInstrumentationLocked(binding);
}

fn columnOnLine(line_text: []const u8, requested: i32) ?i32 {
    var col: i32 = 0;
    for (line_text) |byte| {
        if (byte != ' ' and byte != '\t' and byte != '\r' and col >= requested) return col;
        col += 1;
    }
    return null;
}

/// Runs after a native compilation unit is complete but before it can execute. Returning the retained journal id makes the native bytecode tag stable for its lifetime; a failed allocation deliberately returns zero (unknown).
fn scriptTagTrampoline(
    _: ?*anyopaque,
    filename: [*c]const u8,
    source: [*c]const u8,
    source_len: usize,
    opaque_ptr: ?*anyopaque,
) callconv(.c) u64 {
    const binding: *Binding = @ptrCast(@alignCast(opaque_ptr orelse return 0));
    if (!binding.source_collection_owned.load(.seq_cst) or binding.condition_source_suppression.load(.seq_cst) != 0 or filename == null or source == null) return 0;
    const filename_text = std.mem.span(filename);
    if (filename_text.len == 0) return 0;
    const text = source[0..source_len];
    return registerScript(binding.instance_id, filename_text, text);
}

/// Copies native executable locations into the bounded journal without executing JavaScript or taking ownership of engine values.
fn breakLocationTrampoline(
    _: ?*anyopaque,
    filename: [*c]const u8,
    line: c_int,
    column: c_int,
    script_tag: u64,
    complete: c_int,
    truncated: c_int,
    opaque_ptr: ?*anyopaque,
) callconv(.c) void {
    const binding: *Binding = @ptrCast(@alignCast(opaque_ptr orelse return));
    if (!binding.source_collection_owned.load(.seq_cst)) return;
    binding.mutex.lock();
    if (complete != 0) {
        const script_id = binding.journal.completeLocationsLocked(script_tag, truncated != 0) orelse {
            binding.mutex.unlock();
            return;
        };
        refreshResolvedBreakpointsLocked(binding);
        binding.mutex.unlock();
        if (break_locations_hook.load(.seq_cst)) |hook| hook(binding.instance_id, script_id);
        return;
    }
    defer binding.mutex.unlock();
    _ = filename;
    binding.journal.recordLocationLocked(script_tag, line, column);
}

fn scriptByIdLocked(binding: *Binding, id: u32) ?*Script {
    return binding.journal.findByIdLocked(id);
}

fn scriptByTagLocked(binding: *Binding, tag: u64) ?*Script {
    return binding.journal.findByTagLocked(tag);
}

fn dupeSourceUrl(instance_id: i32, tag: u64, fallback: []const u8) ![]u8 {
    const binding = lockBinding(instance_id) orelse return std.heap.c_allocator.dupe(u8, fallback);
    defer binding.mutex.unlock();
    const url = if (scriptByTagLocked(binding, tag)) |script| script.url else fallback;
    return std.heap.c_allocator.dupe(u8, url);
}

fn nativeFrameToken(ctx: ?*anyopaque) u64 {
    if (comptime !@import("build_options").inspector) return 0;
    const pointer = ctx orelse return 0;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        return backend.ActiveEngineModule.c_api.escargot_debugger_frame_token(@ptrCast(@alignCast(pointer)));
    } else if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return backend.ActiveEngineModule.c_api.qjs.JS_GetDebugFrameToken(@ptrCast(@alignCast(pointer)));
    } else return 0;
}

fn nativeLocationIsRepeat(ctx: ?*anyopaque) bool {
    if (comptime !@import("build_options").inspector) return false;
    const pointer = ctx orelse return false;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        return backend.ActiveEngineModule.c_api.escargot_debugger_location_is_repeat(@ptrCast(@alignCast(pointer)));
    } else if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return backend.ActiveEngineModule.c_api.qjs.JS_IsDebugLocationRepeat(@ptrCast(@alignCast(pointer))) != 0;
    } else return false;
}

fn nativeBreakpointIsEligible(ctx: ?*anyopaque) bool {
    if (comptime !@import("build_options").inspector) return false;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        const pointer = ctx orelse return false;
        return backend.ActiveEngineModule.c_api.escargot_debugger_location_is_breakpoint_target(@ptrCast(@alignCast(pointer)));
    } else return true;
}


/// True when this source location is a resolved breakpoint. Used to skip URL
/// copies and condition checks on location events that cannot pause while the
/// debugger is running (no step, no pause request). Conservative: if a
/// breakpoint cannot be resolved against a script, treat it as a possible hit.
fn locationMatchesResolvedBreakpoint(binding: *Binding, raw_url: []const u8, line: i32, hook_column: i32, script_tag: u64) bool {
    binding.mutex.lock();
    defer binding.mutex.unlock();
    if (binding.breakpoints_active.load(.seq_cst) == 0) return false;
    const tagged_script = scriptByTagLocked(binding, script_tag);
    const breakpoint_url = if (tagged_script) |script| script.url else raw_url;
    for (binding.breakpoints.items) |bp| {
        if (bp.script_id != 0) {
            const live_id = if (tagged_script) |script| script.id else 0;
            if (live_id != bp.script_id) continue;
        }
        if (!urlPatternMatch(bp, breakpoint_url)) continue;
        if (tagged_script) |script| {
            const resolved = resolveBreakpoint(script.*, bp) orelse {
                // Locations unknown: do not skip, the later check may still pause.
                if (!script.break_locations_collected or script.break_locations_truncated) return true;
                continue;
            };
            if (resolved.line == line and resolved.column == hook_column) return true;
        } else if (bp.line == line and bp.column == hook_column) {
            return true;
        }
    }
    return false;
}

fn locationTrampoline(
    ctx: ?*anyopaque,
    filename: [*c]const u8,
    line: c_int,
    column: c_int,
    depth: c_int,
    script_tag: u64,
    opaque_ptr: ?*anyopaque,
) callconv(.c) void {
    const repeated = nativeLocationIsRepeat(ctx);
    const breakpoint_eligible = nativeBreakpointIsEligible(ctx);
    const binding: *Binding = @ptrCast(@alignCast(opaque_ptr orelse return));
    if (binding.skip_all_pauses.load(.seq_cst) != 0) return;
    if (binding.suppress.load(.seq_cst) != 0) return;
    binding.exception_hold.store(0, .seq_cst);
    if (binding.alive.load(.seq_cst) == 0) return;
    if (!hasPendingLocationWork(binding)) return;
    const raw_url = if (filename == null) "" else std.mem.span(filename);
    const hook_column_early: i32 = if (comptime backend.isEscargotBackend(backend.active_backend)) 0 else if (column > 0) column - 1 else 0;
    if (binding.break_requested.load(.seq_cst) == 0 and binding.stepping_or_skip_pending.load(.seq_cst) == 0) {
        if (!breakpoint_eligible or repeated or !locationMatchesResolvedBreakpoint(binding, raw_url, line, hook_column_early, script_tag)) return;
    }
    const url = dupeSourceUrl(binding.instance_id, script_tag, raw_url) catch return;
    defer std.heap.c_allocator.free(url);
    // Escargot exposes executable locations at line granularity; preserve native frame columns for CDP presentation but normalize control-flow matching to avoid a same-line `debugger;` re-pause after resume.
    const hook_column: i32 = if (comptime backend.isEscargotBackend(backend.active_backend)) 0 else if (column > 0) column - 1 else 0;
    const frame_token = nativeFrameToken(ctx);
    const explicit_pause = binding.break_requested.load(.seq_cst) != 0;
    if (!explicit_pause and consumeSkip(binding, url, line, hook_column, depth, script_tag, frame_token, repeated)) return;
    if (!explicit_pause and isBlackboxed(binding, url)) return;
    const reason = shouldPause(binding, url, line, hook_column, depth, script_tag, frame_token, repeated, breakpoint_eligible) orelse return;
    enterPause(binding, url, line, hook_column, depth, reason, script_tag, frame_token);
}

fn exceptionTrampoline(
    _: ?*anyopaque,
    caught: c_int,
    opaque_ptr: ?*anyopaque,
) callconv(.c) void {
    const binding: *Binding = @ptrCast(@alignCast(opaque_ptr orelse return));
    if (binding.skip_all_pauses.load(.seq_cst) != 0) return;
    if (binding.suppress.load(.seq_cst) != 0) return;
    if (binding.alive.load(.seq_cst) == 0) return;
    if (binding.exception_hold.load(.seq_cst) != 0) return;
    const mode: ExceptionPause = @fromBackingInt(@intCast(binding.exception_mode.load(.seq_cst)));
    switch (mode) {
        .none => return,
        .uncaught => if (caught != 0) return,
        .all => {},
    }
    binding.exception_hold.store(1, .seq_cst);
    pauseAtTopFrame(binding, .exception);
}

fn debuggerTrampoline(ctx: ?*anyopaque, opaque_ptr: ?*anyopaque) callconv(.c) void {
    _ = escargotDebuggerTrampoline(ctx, opaque_ptr);
}

fn escargotDebuggerTrampoline(_: ?*anyopaque, opaque_ptr: ?*anyopaque) callconv(.c) bool {
    const binding: *Binding = @ptrCast(@alignCast(opaque_ptr orelse return false));
    if (binding.skip_all_pauses.load(.seq_cst) != 0) return false;
    if (binding.suppress.load(.seq_cst) != 0) return false;
    if (binding.alive.load(.seq_cst) == 0) return false;
    if (binding.break_on_debugger.load(.seq_cst) == 0) return false;
    pauseAtTopFrame(binding, .other);
    return true;
}

fn pauseAtTopFrame(binding: *Binding, reason: PauseReason) void {
    const stack = copyDebugStack(binding.instance_id);
    var url_buf: [512]u8 = undefined;
    var url_len: usize = 0;
    var line: i32 = 0;
    var column: i32 = 0;
    var depth: i32 = 0;
    var script_tag: u64 = 0;
    var frame_token: u64 = 0;
    if (stack.len > 0) {
        const frame = stack[0];
        url_len = @min(frame.url.len, url_buf.len);
        if (url_len > 0) @memcpy(url_buf[0..url_len], frame.url[0..url_len]);
        line = frame.line;
        column = frame.column;
        if (engine.getContext(binding.instance_id)) |ctx| {
            depth = if (comptime backend.isEscargotBackend(backend.active_backend))
                backend.ActiveEngineModule.c_api.escargot_debugger_depth(ctx)
            else
                backend.ActiveEngineModule.c_api.qjs.JS_GetDebugStackDepth(ctx);
            frame_token = nativeFrameToken(@ptrCast(ctx));
        }
        script_tag = frame.script_tag;
        for (stack) |item| {
            if (item.name.len > 0) std.heap.c_allocator.free(item.name);
            if (item.url.len > 0) std.heap.c_allocator.free(item.url);
        }
        std.heap.c_allocator.free(stack);
    }
    enterPause(binding, url_buf[0..url_len], line, column, depth, reason, script_tag, frame_token);
}

fn clearOneShotBreakpointsLocked(binding: *Binding) void {
    var index: usize = 0;
    while (index < binding.breakpoints.items.len) {
        const bp = binding.breakpoints.items[index];
        if (!bp.one_shot) {
            index += 1;
            continue;
        }
        std.heap.c_allocator.free(bp.url);
        if (bp.condition.len > 0) std.heap.c_allocator.free(bp.condition);
        _ = binding.breakpoints.swapRemove(index);
        _ = binding.breakpoint_count.fetchSub(1, .seq_cst);
    }
    refreshResolvedBreakpointsLocked(binding);
}

fn enterPause(
    binding: *Binding,
    url: []const u8,
    line: i32,
    column: i32,
    depth: i32,
    reason: PauseReason,
    script_tag: u64,
    frame_token: u64,
) void {
    binding.mutex.lock();
    binding.mode = .run;
    refreshSteppingOrSkipPendingLocked(binding);
    binding.paused_depth = depth;
    binding.paused_frame_token = frame_token;
    binding.paused_reason = reason;
    binding.paused_script_tag = script_tag;
    const n = @min(url.len, binding.paused_url.len);
    if (n > 0) @memcpy(binding.paused_url[0..n], url[0..n]);
    binding.paused_url_len = n;
    clearOneShotBreakpointsLocked(binding);
    binding.mutex.unlock();
    binding.paused_line.store(line, .seq_cst);
    binding.paused_column.store(column, .seq_cst);
    binding.pause.store(1, .seq_cst);
    binding.suppress.store(1, .seq_cst);

    if (pause_hook.load(.seq_cst)) |hook| {
        hook(binding.instance_id, .{
            .reason = reason,
            .line = line,
            .column = column,
            .url = binding.paused_url[0..binding.paused_url_len],
        });
    }

    while (binding.pause.load(.seq_cst) != 0 and binding.alive.load(.seq_cst) != 0) {
        _ = dispatch.drainPausedDebuggerControl(binding.instance_id);
        if (binding.pause.load(.seq_cst) == 0 or binding.alive.load(.seq_cst) == 0) break;
        io.sleepMs(1);
    }
    binding.suppress.store(0, .seq_cst);
}
