//! Shared CDP bridge constants, state record types, and test injection hooks.

const std = @import("std");
const builtin = @import("builtin");
const transport = @import("inspector_transport");

/// The loopback transport refuses a message that would overflow its queue and, for a CDP session, closes it. A reply has to stay below that limit or the client would lose the session instead of seeing an error.
pub const max_frontend_bytes: usize = transport.default_max_message_bytes;
/// A target that evaluates generated scripts for a long time parses an unbounded number of them, so the script metadata keeps the most recent entries and drops the oldest. An unknown script URL behaves like a script parsed before the bridge attached.
pub const max_scripts = 1024;
pub const max_breakpoint_state_bytes = 4 * 1024 * 1024;
pub const max_script_metadata_bytes = 4 * 1024 * 1024;
pub const breakpoint_recovery_timeout_ms: i64 = 5000;
pub const default_request_timeout_ms: u64 = 15_000;

pub var test_pause_translation_hook: ?*const fn (*anyopaque) void = null;
pub var test_pause_translation_hook_context: ?*anyopaque = null;
pub var test_resumed_delivery_hook: ?*const fn (*anyopaque) void = null;
pub var test_resumed_delivery_hook_context: ?*anyopaque = null;
pub var test_monotonic_now_ms: ?i64 = null;
pub var test_monotonic_failure = false;
pub var test_monotonic_sample_hook: ?*const fn (*anyopaque, i64) void = null;
pub var test_monotonic_sample_context: ?*anyopaque = null;
pub var test_pending_reply_hook: ?*const fn (*anyopaque) void = null;
pub var test_pending_reply_hook_context: ?*anyopaque = null;
pub var test_disable_write_failure_hook: ?*const fn (*anyopaque) void = null;
pub var test_disable_write_failure_hook_context: ?*anyopaque = null;
pub var test_initial_replay_transition_hook: ?*const fn (*anyopaque) void = null;
pub var test_initial_replay_transition_hook_context: ?*anyopaque = null;
pub var test_before_reserved_remove_hook: ?*const fn (*anyopaque) void = null;
pub var test_before_reserved_remove_hook_context: ?*anyopaque = null;
pub var test_before_remove_url_breakpoint_hook: ?*const fn (*anyopaque) void = null;
pub var test_before_remove_url_breakpoint_hook_context: ?*anyopaque = null;
pub var test_before_script_url_dupe_hook: ?*const fn (*anyopaque) void = null;
pub var test_before_script_url_dupe_hook_context: ?*anyopaque = null;

pub const TestRequestAllocationFailure = enum {
    direct_script_id,
    direct_remove_id,
    pending_insert,
    serialized_request,
    direct_set_reply,
    direct_set_reply_parse,
};
pub var test_request_allocation_failure: ?TestRequestAllocationFailure = null;

pub fn takeTestRequestAllocationFailure(step: TestRequestAllocationFailure) bool {
    if (!builtin.is_test or test_request_allocation_failure != step) return false;
    test_request_allocation_failure = null;
    return true;
}

pub const Session = struct {
    id: transport.SessionId,
    generation: u64 = 0,
    direct_breakpoint_clear_cutoff: u64 = 0,
    detach_sent: bool = false,
};

pub const DirectBreakpointId = struct {
    session: transport.SessionId,
    session_generation: u64,
    revision: u64,
    source_relay_id: u64,
    id: []u8,
};

pub const Script = struct {
    url: []u8,
    end_line: i64,
    end_column: i64,
};

/// A pause position that a `Debugger.stepOut` returns to, taken from the frame below the frame being stepped out of.
pub const CallerSite = struct {
    script_id: []u8,
    function_name: []u8,
    line: i64,
    column: i64,
};

pub const Pending = struct {
    session: transport.SessionId = 0,
    session_generation: u64 = 0,
    client_id: i64 = 0,
    kind: MethodKind = .other,
    merge_id: u64 = 0,
    breakpoint_key: ?u64 = null,
    breakpoint_remove_aggregate: bool = false,
    disable_generation: ?u64 = null,
    disable_cutoff_key: u64 = 0,
    disable_event_cutoff: u64 = 0,
    disable_cutoff_relay_id: u64 = 0,
    /// Owned by this pending request so session cleanup cannot invalidate the reply handler's script id.
    breakpoint_script_id: ?[]u8 = null,
    direct_remove_id: ?[]u8 = null,
    direct_remove_revision: ?u64 = null,
    /// Commands the bridge issues on a client's behalf. Their replies belong to no client.
    internal: bool = false,
};

pub const DisableRequest = struct {
    generation: u64,
    cutoff_key: u64,
    cutoff_relay_id: u64,
};

pub const BreakpointReplayState = enum { pending, resolved };

pub const UrlBreakpoint = struct {
    key: u64,
    session: transport.SessionId,
    url: []u8,
    is_regex: bool,
    params_json: []u8,
    canonical_id: ?[]u8 = null,
    aliases: std.ArrayListUnmanaged([]u8) = .empty,
    scripts: std.StringHashMapUnmanaged(BreakpointReplayState) = .empty,
    pending_scripts: std.StringHashMapUnmanaged([]u8) = .empty,
    active: bool = true,
    ready: bool = false,
    replay_needed: bool = false,
    pending: u32 = 1,
    remove_pending: u32 = 0,
    remove_client_id: ?i64 = null,
    remove_transaction_id: u64 = 0,
    remove_started_ms: ?i64 = null,
    remove_timed_out: bool = false,
    remove_failed: bool = false,
    event_only: bool = false,
    disable_pending: bool = false,
    disable_confirmed: bool = false,
    disable_request_generation: u64 = 0,
    active_before_disable: bool = false,
    disable_state_changed: bool = false,
    disable_write_pending: bool = false,
    remove_cancel_generation: u64 = 0,
    cleanup_failed: bool = false,
};

pub const DeferredBreakpointEvent = struct {
    owner: transport.SessionId,
    sequence: u64,
    is_pause: bool,
    breakpoint_ids: []u8,
    breakpoint_mappings: []u8,
    replay_candidates: std.ArrayListUnmanaged(ReplayCandidate) = .empty,
    unconfirmed_candidate: bool = false,
    script_id: []u8,
    script_url: []u8,
    json: []u8,
};

pub const ReplayCandidate = struct {
    relay_id: u64,
    breakpoint_key: ?u64,
    phase: enum { initial, replay, direct },
};

pub const RemoveCompletion = struct {
    session: transport.SessionId,
    client_id: i64,
    success: bool,
    timed_out: bool = false,
};

pub const RemoveReplyOutcome = struct {
    tracked: bool,
    completion: ?RemoveCompletion,
};

pub const RemoveLookupOutcome = union(enum) {
    conflict,
    direct,
    url: u64,
};

pub const Recovery = struct {
    session: transport.SessionId,
    relay_id: u64,
    deadline_ms: i64,
    reason: []const u8,
};

pub const Merge = struct {
    session: transport.SessionId,
    client_id: i64,
    received: u8 = 0,
    parts: [2]?[]u8 = .{ null, null },
};

pub const MethodKind = enum {
    debugger_enable,
    set_breakpoint_by_url,
    breakpoint_replay,
    remove_breakpoint,
    breakpoint_remove,
    debugger_disable,
    recovery_resume,
    evaluate,
    evaluate_on_call_frame,
    call_function_on,
    get_properties,
    direct_set_breakpoint,
    /// A resume, step, or continue command. The relay reports `Debugger.resumed` for these and does not always answer the command itself.
    resume_like,
    other,
};
