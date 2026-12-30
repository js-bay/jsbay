//! Turn admission, nested turn/local-scope frame runners, and OpExecution lifecycle.
const std = @import("std");
const builtin = @import("builtin");
const ls = @import("local_scope.zig");
const backend = ls.backend;
const instance_map = ls.instance_map;
const engine_thread = ls.engine_thread;
const js_scheduler = ls.js_scheduler;
const runtime_control = ls.runtime_control;
const api_value = ls.api_value;
const ActiveEngine = ls.ActiveEngine;
const api_backend = ls.api_backend;
const ScopeError = ls.ScopeError;
const statusToScopeError = ls.statusToScopeError;
const LocalScopeCallback = ls.LocalScopeCallback;
const allocScopeId = ls.allocScopeId;
const LocalFrame = ls.LocalFrame;
const captureOwnedBackendResult = ls.captureOwnedBackendResult;

pub const TurnState = struct {
    prev: ?*TurnState = null,
    instance_id: i32,
    generation: u64,
    control_state: ?*runtime_control.InterruptState,
    terminated: bool = false,
    aborted_err: ?ScopeError = null,
};

pub const JscTurnLaunch = struct {
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    turn_state: *TurnState,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
    cb_status: c_int = 4,
    entered: bool = false,
};

pub threadlocal var active_jsc_turn: ?*JscTurnLaunch = null;

pub fn jscTurnTrampoline(
    ctx_ref: @import("../backend/jsc.zig").jsc.JSContextRef,
    _: @import("../backend/jsc.zig").jsc.JSObjectRef,
    _: @import("../backend/jsc.zig").jsc.JSObjectRef,
    _: usize,
    _: [*c]const @import("../backend/jsc.zig").jsc.JSValueRef,
    _: [*c]@import("../backend/jsc.zig").jsc.JSValueRef,
) callconv(.c) @import("../backend/jsc.zig").jsc.JSValueRef {
    const m = @import("../backend/jsc.zig");
    if (active_jsc_turn) |launch| {
        launch.entered = true;
        launch.cb_status = runTurnScopeFrame(
            launch.inst,
            launch.thread_state,
            launch.ctx,
            launch.allocator,
            launch.turn_state,
            launch.callback,
            launch.user_data,
        );
    }
    return m.jsc.JSValueMakeUndefined(ctx_ref);
}

pub inline fn isBridgeLocalBackend() bool {
    return backend.active_traits.uses_bridge_local_bind or backend.isHermesBackend(backend.active_backend);
}

pub const BridgeLocalValC = if (backend.isV8Backend(backend.active_backend))
    @import("../backend/v8/c_api.zig").LocalValueC
else if (backend.isHermesBackend(backend.active_backend))
    @import("../backend/hermes/local_ops.zig").LocalValueC
else if (backend.isJsvmBackend(backend.active_backend))
    @import("../backend/jsvm/c_api.zig").LocalValueC
else
    extern struct {
        payload: u64 = 0,
        status: u8 = 0,
        kind: u8 = 0,
        type_kind: u8 = 0,
        reserved: u8 = 0,
        reserved2: u32 = 0,
    };

pub const BridgeTurnLaunch = struct {
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    turn_state: *TurnState,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
    cb_status: c_int = 4,
    entered: bool = false,
};

pub threadlocal var active_bridge_turn: ?*BridgeTurnLaunch = null;

pub fn bridgeTurnTrampoline(raw_launch: ?*anyopaque) callconv(.c) c_int {
    const launch: *BridgeTurnLaunch = if (raw_launch) |p| @ptrCast(@alignCast(p)) else active_bridge_turn orelse return 4;
    launch.entered = true;
    launch.cb_status = runTurnScopeFrame(
        launch.inst,
        launch.thread_state,
        launch.ctx,
        launch.allocator,
        launch.turn_state,
        launch.callback,
        launch.user_data,
    );
    return launch.cb_status;
}

pub inline fn isHandleLocalBackend() bool {
    return isBridgeLocalBackend() or backend.active_backend == .escargot;
}

pub fn finishInterruptError(frame: *LocalFrame, out_exception: *u64) ScopeError {
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        _ = m.qjs.JS_ThrowInternalError(frame.ctx, "Execution interrupted");
        const exc = m.qjs.JS_GetException(frame.ctx);
        if (frame.inst.isTeardownPendingAtomic()) {
            ActiveEngine.freeValue(frame.ctx, exc);
            return error.InstanceNotFound;
        }
        out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
        return error.Exception;
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        const msg = common.jsStringFromSlice("Execution interrupted") orelse return error.OutOfMemory;
        defer m.jsc.JSStringRelease(msg);
        const msg_val = m.jsc.JSValueMakeString(ctx_ref, msg) orelse return error.OutOfMemory;
        var args = [_]m.jsc.JSValueRef{msg_val};
        var inner_exc: m.jsc.JSValueRef = null;
        const err_obj = m.jsc.JSObjectMakeError(ctx_ref, 1, &args, &inner_exc);
        if (frame.inst.isTeardownPendingAtomic()) return error.InstanceNotFound;
        const picked: m.jsc.JSValueRef = if (inner_exc != null) inner_exc else if (err_obj != null) @ptrCast(err_obj) else return error.OutOfMemory;
        out_exception.* = captureOwnedBackendResult(frame, picked) orelse return error.OutOfMemory;
        return error.Exception;
    }
    if (comptime isBridgeLocalBackend()) {
        const msg = "Execution interrupted";
        const err_val: ActiveEngine.Value = if (comptime backend.isV8Backend(backend.active_backend))
            @import("../backend/v8/c_api.zig").v8_new_error(frame.ctx, 0, msg.ptr, msg.len)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            @import("../backend/hermes/c_api.zig").hermes_new_error(frame.ctx, 0, msg.ptr, msg.len)
        else
            @import("../backend/jsvm/c_api.zig").jsvm_new_error(frame.ctx, 0, msg.ptr, msg.len);
        if (err_val == null) return error.OutOfMemory;
        if (frame.inst.isTeardownPendingAtomic()) {
            ActiveEngine.freeValue(frame.ctx, err_val);
            return error.InstanceNotFound;
        }
        out_exception.* = captureOwnedBackendResult(frame, err_val) orelse return error.OutOfMemory;
        return error.Exception;
    }
    if (comptime backend.active_backend == .escargot) {
        const msg = "Execution interrupted";
        const err_val: ActiveEngine.Value = switch (api_backend.newError(frame.ctx, msg)) {
            .ok => |v| v,
            .exception => |e| e,
            .out_of_memory => return error.OutOfMemory,
        };
        if (frame.inst.isTeardownPendingAtomic()) {
            ActiveEngine.freeValue(frame.ctx, err_val);
            return error.InstanceNotFound;
        }
        out_exception.* = captureOwnedBackendResult(frame, err_val) orelse return error.OutOfMemory;
        return error.Exception;
    }
    return error.Unsupported;
}

pub const OpExecution = struct {
    const Kind = union(enum) {
        turn: *TurnState,
        standalone: js_scheduler.Execution,
    };

    kind: Kind,
    frame: *LocalFrame,
    finished: bool = false,

    pub inline fn begin(frame: *LocalFrame, out_exception: *u64) ScopeError!OpExecution {
        return beginWithFlags(frame, frame.inst.op_flags.load(.acquire), out_exception);
    }

    pub inline fn beginWithFlags(frame: *LocalFrame, op_flags_snapshot: u32, out_exception: *u64) ScopeError!OpExecution {
        frame.bumpMutationEpoch();
        if (frame.in_turn) {
            const ts = frame.turn_state orelse return error.InstanceNotFound;
            if (ts.terminated) return beginTurnTerminatedSlow(frame, ts, out_exception);
            if ((op_flags_snapshot & instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
                if (ts.control_state) |ctrl| {
                    if (runtime_control.shouldAbortFast(ctrl)) return beginTurnAbortedSlow(frame, ts, out_exception);
                }
            }
            return .{ .kind = .{ .turn = ts }, .frame = frame };
        }
        return beginStandaloneSlow(frame);
    }

    pub noinline fn beginTurnTerminatedSlow(frame: *LocalFrame, ts: *TurnState, out_exception: *u64) ScopeError {
        if ((ts.aborted_err != null and ts.aborted_err.? == error.InstanceNotFound) or !runtime_control.canEnterExecution(frame.instance_id)) {
            ts.aborted_err = error.InstanceNotFound;
            return error.InstanceNotFound;
        }
        return finishInterruptError(frame, out_exception);
    }

    pub noinline fn beginTurnAbortedSlow(frame: *LocalFrame, ts: *TurnState, out_exception: *u64) ScopeError {
        ts.terminated = true;
        if (!runtime_control.canEnterExecution(frame.instance_id)) {
            ts.aborted_err = error.InstanceNotFound;
            return error.InstanceNotFound;
        }
        const exc_err = finishInterruptError(frame, out_exception);
        ts.aborted_err = exc_err;
        return exc_err;
    }

    noinline fn beginStandaloneSlow(frame: *LocalFrame) ScopeError!OpExecution {
        const ex = js_scheduler.beginExecutionFast(frame.inst) orelse return error.InstanceNotFound;
        return .{ .kind = .{ .standalone = ex }, .frame = frame };
    }

    pub inline fn finishOkOrTeardown(self: *OpExecution) bool {
        switch (self.kind) {
            .turn => |ts| {
                self.finished = true;
                if ((self.frame.inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0) {
                    ts.terminated = true;
                    ts.aborted_err = error.InstanceNotFound;
                    return false;
                }
                return true;
            },
            .standalone => return self.finishStandaloneSlow(),
        }
    }

    noinline fn finishStandaloneSlow(self: *OpExecution) bool {
        if (self.finished) return !self.frame.inst.isTeardownPendingAtomic();
        self.finished = true;
        const teardown = self.frame.inst.isTeardownPendingAtomic();
        switch (self.kind) {
            .standalone => |*ex| {
                if (!teardown) js_scheduler.checkpointAfterExecution(ex, self.frame.ctx) else ex.end();
            },
            .turn => {},
        }
        return !teardown and !self.frame.inst.isTeardownPendingAtomic();
    }

    pub inline fn noteException(self: *OpExecution) void {
        switch (self.kind) {
            .turn => |ts| {
                if (ts.control_state) |ctrl| {
                    if (runtime_control.shouldAbortFast(ctrl)) {
                        ts.terminated = true;
                    }
                }
            },
            .standalone => {},
        }
    }

    pub inline fn abortEarly(self: *OpExecution) void {
        if (self.finished) return;
        switch (self.kind) {
            .turn => return,
            .standalone => |*ex| {
                self.finished = true;
                ex.end();
            },
        }
    }
};

pub fn currentTurnForInstance(inst: *instance_map.EngineInstance) ?*TurnState {
    var cur = ls.local_frame.tl.active_turn;
    while (cur) |ts| : (cur = ts.prev) {
        if (ts.instance_id == inst.instance_id and ts.generation == inst.generation) return ts;
    }
    return null;
}

pub fn runTurnScopeFrame(
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    turn_state: ?*TurnState,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
) c_int {
    const tl_ptr = &ls.local_frame.tl;
    var frame = LocalFrame{
        .scope_id = allocScopeId(),
        .prev = tl_ptr.top_frame,
        .instance_id = inst.instance_id,
        .engine_generation = inst.generation,
        .allocator = allocator,
        .ctx = ctx,
        .inst = inst,
        .thread_state = thread_state,
        .shard = api_value.shardForInst(inst),
        .in_turn = turn_state != null,
        .turn_state = turn_state,
    };
    tl_ptr.top_frame = &frame;
    defer {
        frame.deinitAll();
        tl_ptr.top_frame = frame.prev;
    }
    return callback(frame.scope_id, user_data);
}

pub fn runWithScopeFrame(
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
) c_int {
    return runTurnScopeFrame(inst, thread_state, ctx, allocator, currentTurnForInstance(inst), callback, user_data);
}

pub fn runWithTurnFrame(
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
) ScopeError!c_int {
    // Nested turn on the same active instance shares the existing Turn and budget.
    if (currentTurnForInstance(inst)) |existing_turn| {
        if (existing_turn.terminated) return existing_turn.aborted_err orelse error.InstanceNotFound;
        return runTurnScopeFrame(inst, thread_state, ctx, allocator, existing_turn, callback, user_data);
    }
    return runAdmittedOuterTurn(inst, thread_state, ctx, allocator, callback, user_data);
}

/// Execute an outermost Turn after admission and AccessFrame setup have already succeeded.
pub fn runAdmittedOuterTurn(
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
) ScopeError!c_int {
    var execution = js_scheduler.beginExecutionFast(inst) orelse return error.InstanceNotFound;
    var exec_closed = false;
    defer if (!exec_closed) execution.end();

    const ctrl = @atomicLoad(?*runtime_control.InterruptState, &inst.control_state, .acquire);
    const tl_ptr = &ls.local_frame.tl;
    var turn = TurnState{
        .prev = tl_ptr.active_turn,
        .instance_id = inst.instance_id,
        .generation = inst.generation,
        .control_state = ctrl,
    };
    tl_ptr.active_turn = &turn;
    defer tl_ptr.active_turn = turn.prev;

    const cb_status: c_int = if ((comptime backend.active_traits.uses_jsc_c_api) and inst.execution_policy != .cooperative) blk: {
        const m = @import("../backend/jsc.zig");
        const jsc_val = @import("../backend/jsc/value.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
        const turn_fn = jsc_val.getOrCreateTurnTrampoline(@ptrCast(ctx), jscTurnTrampoline) orelse return error.OutOfMemory;
        var launch = JscTurnLaunch{
            .inst = inst,
            .thread_state = thread_state,
            .ctx = ctx,
            .allocator = allocator,
            .turn_state = &turn,
            .callback = callback,
            .user_data = user_data,
        };
        const prev_launch = active_jsc_turn;
        active_jsc_turn = &launch;
        defer active_jsc_turn = prev_launch;
        var outer_exc: m.jsc.JSValueRef = null;
        _ = m.jsc.JSObjectCallAsFunction(ctx_ref, turn_fn, null, 0, null, &outer_exc);
        if (!launch.entered) {
            if (inst.isTeardownPendingAtomic()) return error.InstanceNotFound;
            turn.terminated = true;
            return if (outer_exc != null) error.Exception else error.InstanceNotFound;
        }
        if (outer_exc != null) turn.terminated = true;
        break :blk launch.cb_status;
    } else if (comptime isBridgeLocalBackend()) blk: {
        var launch = BridgeTurnLaunch{
            .inst = inst,
            .thread_state = thread_state,
            .ctx = ctx,
            .allocator = allocator,
            .turn_state = &turn,
            .callback = callback,
            .user_data = user_data,
        };
        const prev_launch = active_bridge_turn;
        active_bridge_turn = &launch;
        defer active_bridge_turn = prev_launch;
        const turn_rc: c_int = if (comptime backend.isV8Backend(backend.active_backend))
            @import("../backend/v8/c_api.zig").v8_turn_run(ctx, bridgeTurnTrampoline, &launch)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            @import("../backend/hermes/local_ops.zig").turnRun(ctx, bridgeTurnTrampoline, &launch)
        else
            @import("../backend/jsvm/c_api.zig").jsvm_turn_run(ctx, bridgeTurnTrampoline, &launch);
        if (!launch.entered) {
            if (inst.isTeardownPendingAtomic()) return error.InstanceNotFound;
            turn.terminated = true;
            try statusToScopeError(turn_rc);
            return error.InstanceNotFound;
        }
        break :blk launch.cb_status;
    } else runTurnScopeFrame(inst, thread_state, ctx, allocator, &turn, callback, user_data);

    if (turn.terminated or inst.isTeardownPendingAtomic()) {
        execution.end();
        exec_closed = true;
        return cb_status;
    }
    js_scheduler.checkpointAfterExecution(&execution, ctx);
    exec_closed = true;
    return cb_status;
}
