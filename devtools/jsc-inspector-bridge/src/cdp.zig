//! CDP to WebKit Inspector Relay translation facade and Bridge state definition.

const std = @import("std");
const transport = @import("inspector_transport");
const wir = @import("wir.zig");
const wake_loop = @import("wake_loop");
const local_reply = @import("local_reply.zig");

const adapters = @import("cdp_adapters.zig");
const types = @import("cdp_types.zig");
const json_scan = @import("cdp_json_scan.zig");
const protocol = @import("cdp_protocol.zig");
const reply = @import("cdp_reply.zig");
const scripts = @import("cdp_scripts.zig");
const scope_merge = @import("cdp_scope_merge.zig");
const store = @import("cdp_breakpoint_store.zig");
const recovery_mod = @import("cdp_recovery.zig");
const deferred = @import("cdp_deferred.zig");
const deferred_flush = @import("cdp_deferred_flush.zig");
const remove_mod = @import("cdp_breakpoint_remove.zig");
const disable_mod = @import("cdp_breakpoint_disable.zig");
const replay_mod = @import("cdp_breakpoint_replay.zig");
const delivery = @import("cdp_delivery.zig");
const ingress = @import("cdp_ingress.zig");

const Allocator = std.mem.Allocator;

pub const isReplyTo = adapters.isReplyTo;
pub const isTargetDisconnect = adapters.isTargetDisconnect;
pub const Relay = adapters.Relay;
pub const Frontend = adapters.Frontend;
pub const WireRelay = adapters.WireRelay;
pub const TransportFrontend = adapters.TransportFrontend;

pub const default_request_timeout_ms = types.default_request_timeout_ms;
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

pub const TestRequestAllocationFailure = types.TestRequestAllocationFailure;
pub var test_request_allocation_failure: ?TestRequestAllocationFailure = null;

pub fn takeTestRequestAllocationFailure(step: TestRequestAllocationFailure) bool {
    if (!@import("builtin").is_test or test_request_allocation_failure != step) return false;
    test_request_allocation_failure = null;
    return true;
}

pub const looksLikePausedEvent = json_scan.looksLikePausedEvent;
pub const removeRequestExpired = protocol.removeRequestExpired;
pub const callerSite = scripts.callerSite;
pub const postProcessEvent = delivery.postProcessEvent;

pub const Bridge = struct {
    allocator: Allocator,
    relay: Relay,
    target: wir.Target,
    frontend: Frontend,
    mutex: wake_loop.Mutex = .{},
    /// Serializes the relay frontend registration with session add and remove. Taking it under `mutex` would order two relay calls by hash-map iteration.
    frontend_mutex: wake_loop.Mutex = .{},
    sessions: std.ArrayListUnmanaged(types.Session) = .empty,
    pending: std.AutoHashMapUnmanaged(u64, types.Pending) = .empty,
    url_breakpoints: std.ArrayListUnmanaged(types.UrlBreakpoint) = .empty,
    deferred_breakpoint_events: std.ArrayListUnmanaged(types.DeferredBreakpointEvent) = .empty,
    direct_breakpoint_ids: std.ArrayListUnmanaged(types.DirectBreakpointId) = .empty,
    deferred_breakpoint_event_count: usize = 0,
    deferred_breakpoint_event_sequence: u64 = 0,
    flushing_deferred_owner: ?transport.SessionId = null,
    recovery: ?types.Recovery = null,
    merges: std.AutoHashMapUnmanaged(u64, types.Merge) = .empty,
    scope_merges: std.StringHashMapUnmanaged([]u8) = .empty,
    scripts: std.StringHashMapUnmanaged(types.Script) = .empty,
    /// Script ids in parse order, so the metadata map can drop the oldest entry when it reaches its cap.
    script_order: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Ids whose metadata the cap dropped. Requests for them still reach the relay, which decides whether the source is still available.
    evicted_scripts: std.ArrayListUnmanaged([]const u8) = .empty,
    last_caller: ?types.CallerSite = null,
    armed_caller: ?types.CallerSite = null,
    /// Set by `start`, which builds the relay adapter and the CDP transport and therefore owns them.
    relay_owner: ?*WireRelay = null,
    frontend_owner: ?*TransportFrontend = null,
    request_timeout_ms: u64 = default_request_timeout_ms,
    next_id: u64 = 1,
    next_merge: u64 = 1,
    next_breakpoint: u64 = 1,
    next_remove_transaction_id: u64 = 1,
    next_disable_generation: u64 = 1,
    next_session_generation: u64 = 1,
    next_direct_breakpoint_revision: u64 = 1,

    pub const CallerSite = types.CallerSite;
    pub const MethodKind = types.MethodKind;
    pub const start = recovery_mod.start;
    pub const startWithRequestTimeout = recovery_mod.startWithRequestTimeout;
    pub const init = recovery_mod.init;
    pub const initWithRequestTimeout = recovery_mod.initWithRequestTimeout;
    pub const deinit = recovery_mod.deinit;
    pub const boundPort = struct {
        fn call(self: *Bridge) u16 {
            return self.frontend.boundPort();
        }
    }.call;
    pub const pump = ingress.pump;
    pub const onMessage = ingress.onMessage;
    pub const deliver = delivery.deliver;
    pub const deliverEvent = delivery.deliverEvent;
    pub const deliverDeferredEventLocked = deferred_flush.deliverDeferredEventLocked;
    pub const openSession = recovery_mod.openSession;
    pub const closeSession = recovery_mod.closeSession;
    pub const closeAllSessions = recovery_mod.closeAllSessions;
    pub const sendExplicitDetach = recovery_mod.sendExplicitDetach;
    pub const isSessionDetached = recovery_mod.isSessionDetached;
    pub const checkBreakpointRemoveTimeoutsAt = remove_mod.checkBreakpointRemoveTimeoutsAt;
    pub const checkBreakpointRemoveTimeouts = remove_mod.checkBreakpointRemoveTimeouts;
    pub const requestWaitMs = remove_mod.requestWaitMs;
    pub const checkRecoveryTimeout = recovery_mod.checkRecoveryTimeout;
    pub const checkRecoveryTimeoutAt = recovery_mod.checkRecoveryTimeoutAt;
    pub const failBreakpointSession = recovery_mod.failBreakpointSession;
    pub const failBreakpointSessionLocked = recovery_mod.failBreakpointSessionLocked;
    pub const finishBreakpointRecovery = recovery_mod.finishBreakpointRecovery;
    pub const finishBreakpointRecoveryLocked = recovery_mod.finishBreakpointRecoveryLocked;
    pub const handleRecoveryReply = recovery_mod.handleRecoveryReply;
    pub const handleRelayParseFailure = recovery_mod.handleRelayParseFailure;
    pub const freeUrlBreakpoint = store.freeUrlBreakpoint;
    pub const clearPendingScriptsLocked = store.clearPendingScriptsLocked;
    pub const findBreakpointLocked = store.findBreakpointLocked;
    pub const addBreakpointAliasLocked = store.addBreakpointAliasLocked;
    pub const hasBreakpointAliasLocked = store.hasBreakpointAliasLocked;
    pub const breakpointHasAliasLocked = store.breakpointHasAliasLocked;
    pub const canonicalBreakpointIdLocked = store.canonicalBreakpointIdLocked;
    pub const breakpointKeyByClientId = store.breakpointKeyByClientId;
    pub const breakpointIdForAlias = store.breakpointIdForAlias;
    pub const markBreakpointReplayResolved = store.markBreakpointReplayResolved;
    pub const dropBreakpointIfSettledLocked = store.dropBreakpointIfSettledLocked;
    pub const deferredEventsReferenceBreakpointLocked = store.deferredEventsReferenceBreakpointLocked;
    pub const dropSettledBreakpointsWithoutDeferredReferencesLocked = store.dropSettledBreakpointsWithoutDeferredReferencesLocked;
    pub const discardBreakpointLocked = store.discardBreakpointLocked;
    pub const directBreakpointRevisionLocked = store.directBreakpointRevisionLocked;
    pub const directBreakpointKnownLocked = store.directBreakpointKnownLocked;
    pub const rememberDirectBreakpointId = store.rememberDirectBreakpointId;
    pub const forgetDirectBreakpointRevision = store.forgetDirectBreakpointRevision;
    pub const clearDirectBreakpointIdsLocked = store.clearDirectBreakpointIdsLocked;
    pub const clearDeferredBreakpointEventsLocked = deferred.clearDeferredBreakpointEventsLocked;
    pub const freeDeferredBreakpointEvent = deferred.freeDeferredBreakpointEvent;
    pub const clearDeferredBreakpointEventsBeforeLocked = deferred.clearDeferredBreakpointEventsBeforeLocked;
    pub const discardDeferredBreakpointEvents = deferred.discardDeferredBreakpointEvents;
    pub const discardDeferredPauseEvents = deferred.discardDeferredPauseEvents;
    pub const pendingUrlBreakpointForScriptLocked = deferred.pendingUrlBreakpointForScriptLocked;
    pub const bindDeferredBreakpointAliasLocked = deferred.bindDeferredBreakpointAliasLocked;
    pub const deferUnmappedBreakpointEvent = deferred.deferUnmappedBreakpointEvent;
    pub const removeDeferredCandidateLocked = deferred.removeDeferredCandidateLocked;
    pub const settleDeferredCandidate = deferred.settleDeferredCandidate;
    pub const removeBreakpointCandidatesLocked = deferred.removeBreakpointCandidatesLocked;
    pub const addReplayCandidateLocked = deferred.addReplayCandidateLocked;
    pub const deferredEventHasUnmappedBreakpointIdLocked = deferred.deferredEventHasUnmappedBreakpointIdLocked;
    pub const recheckDeferredBreakpointEvents = deferred_flush.recheckDeferredBreakpointEvents;
    pub const canonicalizeDeferredBreakpointId = deferred_flush.canonicalizeDeferredBreakpointId;
    pub const localReply = reply.localReply;
    pub const replyResult = reply.replyResult;
    pub const replyError = reply.replyError;
    pub const sendReply = reply.sendReply;
    pub const sendExecutionContext = reply.sendExecutionContext;
    pub const broadcast = reply.broadcast;
    pub const answerResume = reply.answerResume;
    pub const inject = reply.inject;
    pub const register = reply.register;
    pub const take = reply.take;
    pub const removePendingLocked = reply.removePendingLocked;
    pub const removePendingEntryLocked = reply.removePendingEntryLocked;
    pub const freePending = reply.freePending;
    pub const sessionGenerationLocked = reply.sessionGenerationLocked;
    pub const isCurrentSessionGeneration = reply.isCurrentSessionGeneration;
    pub const sessionAttached = reply.sessionAttached;
    pub const activeSession = reply.activeSession;
    pub const scriptUrlLocked = scripts.scriptUrlLocked;
    pub const scriptUrlDup = scripts.scriptUrlDup;
    pub const scriptKnown = scripts.scriptKnown;
    pub const recordScript = scripts.recordScript;
    pub const replaceSite = scripts.replaceSite;
    pub const storeCaller = scripts.storeCaller;
    pub const armStepOut = scripts.armStepOut;
    pub const clearCaller = scripts.clearCaller;
    pub const normalizeStepOutPause = scripts.normalizeStepOutPause;
    pub const breakpointStateBytesLocked = scripts.breakpointStateBytesLocked;
    pub const clearScopeMerges = scope_merge.clearScopeMerges;
    pub const clearScopeMergesLocked = scope_merge.clearScopeMergesLocked;
    pub const scopePartner = scope_merge.scopePartner;
    pub const recordScopeMerge = scope_merge.recordScopeMerge;
    pub const startMergedProperties = scope_merge.startMergedProperties;
    pub const mergePart = scope_merge.mergePart;
    pub const removeUrlBreakpoint = remove_mod.removeUrlBreakpoint;
    pub const injectBreakpointRemove = remove_mod.injectBreakpointRemove;
    pub const injectBreakpointRemoveLocked = remove_mod.injectBreakpointRemoveLocked;
    pub const finishBreakpointRemoveFailure = remove_mod.finishBreakpointRemoveFailure;
    pub const takeRemoveCompletionLocked = remove_mod.takeRemoveCompletionLocked;
    pub const handleBreakpointRemoveReply = remove_mod.handleBreakpointRemoveReply;
    pub const sendRemoveCompletion = remove_mod.sendRemoveCompletion;
    pub const disableUrlBreakpoints = disable_mod.disableUrlBreakpoints;
    pub const commitDebuggerDisable = disable_mod.commitDebuggerDisable;
    pub const cancelPendingRemovesForDisable = disable_mod.cancelPendingRemovesForDisable;
    pub const clearBreakpointRemovePendingLocked = disable_mod.clearBreakpointRemovePendingLocked;
    pub const clearBreakpointPendingLocked = disable_mod.clearBreakpointPendingLocked;
    pub const dropUnconfirmedTimedOutReplayEventsLocked = disable_mod.dropUnconfirmedTimedOutReplayEventsLocked;
    pub const restoreDebuggerDisableState = disable_mod.restoreDebuggerDisableState;
    pub const handleDebuggerDisableReply = disable_mod.handleDebuggerDisableReply;
    pub const rememberUrlBreakpoint = replay_mod.rememberUrlBreakpoint;
    pub const replayBreakpointsForScript = replay_mod.replayBreakpointsForScript;
    pub const handleInitialBreakpointReply = replay_mod.handleInitialBreakpointReply;
    pub const handleBreakpointReplayReply = replay_mod.handleBreakpointReplayReply;
};

comptime {
    _ = local_reply;
}
