//! C ABI operation ownership: admission, admitted re-read/pin, publication and release. Primary typed values and packed byte storage retain separate representations. No synchronous-binding policy or handle-table implementation lives here.
const std = @import("std");
const process_allocator = @import("../runtime/process_allocator.zig");
const backend = @import("../backend.zig");
const engine = @import("../engine.zig");
const engine_thread = @import("../runtime/owner_admission.zig");
const instance_map = @import("../runtime/instance_map.zig");
const api_value = @import("api_value.zig");
const sso_api = @import("sso_api.zig");
const api_backend = @import("api_backend.zig");
const typed_bytecode = @import("../script/typed_bytecode.zig");
const host_wake = @import("js_event_loop").host_wake;
const hyper_value = @import("js_value.zig");
const HyperValue = hyper_value.Value;
const ActiveEngine = backend.ActiveEngine;
const admission = @import("value_operation_admission.zig");
const finish_bool = @import("value_operation_finish.zig");
const turn_directory = @import("../runtime/turn_directory.zig");

pub const setBeforeOwnerCheckHookForTesting = admission.setBeforeOwnerCheckHookForTesting;
pub const setBeforeBackendEnterHookForTesting = admission.setBeforeBackendEnterHookForTesting;

/// Boundary-owned status numbers and C byte layout are supplied once by c_api; this module never imports the export layer. This is not a backend or handle-store abstraction.
pub const StatusCodes = struct {
    API_OK: c_int,
    API_EXCEPTION: c_int,
    API_INVALID_ARGUMENT: c_int,
    API_WRONG_THREAD: c_int,
    API_INSTANCE_NOT_FOUND: c_int,
    API_STALE_VALUE: c_int,
    API_OUT_OF_MEMORY: c_int,
    API_UNSUPPORTED: c_int,
    API_LOOP_FAILED: c_int,
};

pub fn Operations(comptime Bytes: type, comptime codes: StatusCodes) type {
    _ = Bytes;
    return struct {
        const API_OK = codes.API_OK;
        const API_EXCEPTION = codes.API_EXCEPTION;
        const API_INVALID_ARGUMENT = codes.API_INVALID_ARGUMENT;
        const API_WRONG_THREAD = codes.API_WRONG_THREAD;
        const API_INSTANCE_NOT_FOUND = codes.API_INSTANCE_NOT_FOUND;
        const API_STALE_VALUE = codes.API_STALE_VALUE;
        const API_OUT_OF_MEMORY = codes.API_OUT_OF_MEMORY;
        const API_UNSUPPORTED = codes.API_UNSUPPORTED;
        const API_LOOP_FAILED = codes.API_LOOP_FAILED;

        pub const ApiOp = struct {
            id: i32,
            generation: u64,
            ctx: ActiveEngine.Context,
            inst: ?*instance_map.EngineInstance = null,
            shard: ?*api_value.ValueShard = null,
            lease: engine_thread.EvalLease,
            owns_lease: bool = true,
            entered_js: bool,
            allocator: std.mem.Allocator,
            execution: ?@import("../runtime/js_scheduler.zig").Execution = null,

            pub fn deinit(self: *ApiOp) void {
                if (self.execution) |*execution| @import("../runtime/js_scheduler.zig").checkpointAfterExecution(execution, self.ctx);
                self.execution = null;
                if (!self.owns_lease) return;
                // Raw typed operations below use backend C APIs directly.  Keep the QuickJS stack anchor around the entire admission lease, including re-entrant getter/toString/native-callback execution.
                if (comptime backend.active_traits.supports_quickjs_vm_entry) {
                    if (self.entered_js) backend.ActiveEngineModule.lifecycle.leaveJs(self.ctx);
                }
                engine.finishEvalEntry(self.id, self.lease);
            }
        };

        const AccessFrame = struct {
            previous: ?*AccessFrame,
            id: i32,
            generation: u64,
            inst: *instance_map.EngineInstance,
            thread_state: *engine_thread.InstanceThreadState,
            ctx: ActiveEngine.Context,
            allocator: std.mem.Allocator,
        };

        threadlocal var active_access_frame: ?*AccessFrame = null;

        fn findFastFrame(id: i32) ?*AccessFrame {
            var cur = active_access_frame;
            while (cur) |frame| : (cur = frame.previous) {
                if (frame.id == id) return frame;
            }
            return null;
        }

        pub fn runWithApiScope(
            op: *const ApiOp,
            callback: *const fn (?*anyopaque) callconv(.c) void,
            user_data: ?*anyopaque,
        ) void {
            const inst = op.inst;
            const thread_state = engine_thread.leaseStatePtr(op.lease);
            // Nested with_access reuses the enclosing AccessFrame (op.owns_lease == false, so op.lease has no thread_state); run the callback directly under that outer frame.
            if (inst == null or thread_state == null) {
                callback(user_data);
                return;
            }
            var frame = AccessFrame{
                .previous = active_access_frame,
                .id = op.id,
                .generation = op.generation,
                .inst = inst.?,
                .thread_state = thread_state.?,
                .ctx = op.ctx,
                .allocator = op.allocator,
            };
            active_access_frame = &frame;
            defer active_access_frame = frame.previous;
            callback(user_data);
        }

        pub fn runWithLocalScope(
            op: *const ApiOp,
            callback: @import("local_scope.zig").LocalScopeCallback,
            user_data: ?*anyopaque,
        ) c_int {
            return runLocalOrTurn(op, false, callback, user_data);
        }

        pub inline fn hasAdmissionTestHooks() bool {
            return admission.hasActiveHooksForTesting();
        }

        pub fn tryRunFastTurn(
            id: i32,
            callback: @import("local_scope.zig").LocalScopeCallback,
            user_data: ?*anyopaque,
        ) ?c_int {
            return tryRunFastScopeOrTurn(id, true, callback, user_data);
        }

        fn mapScopeError(err: @import("local_scope.zig").ScopeError) c_int {
            return switch (err) {
                error.Exception => API_EXCEPTION,
                error.InvalidArgument => API_INVALID_ARGUMENT,
                error.WrongThread => API_WRONG_THREAD,
                error.InstanceNotFound => API_INSTANCE_NOT_FOUND,
                error.StaleValue => API_STALE_VALUE,
                error.OutOfMemory => API_OUT_OF_MEMORY,
                error.Unsupported => API_UNSUPPORTED,
                error.LoopFailed => API_LOOP_FAILED,
            };
        }

        pub fn tryRunFastScopeOrTurn(
            id: i32,
            comptime as_turn: bool,
            callback: @import("local_scope.zig").LocalScopeCallback,
            user_data: ?*anyopaque,
        ) ?c_int {
            return tryRunFastScopeOrTurnImpl(id, null, as_turn, callback, user_data);
        }

        pub fn tryRunFastScopeOrTurnForGeneration(
            id: i32,
            expected_generation: u64,
            comptime as_turn: bool,
            callback: @import("local_scope.zig").LocalScopeCallback,
            user_data: ?*anyopaque,
        ) ?c_int {
            return tryRunFastScopeOrTurnImpl(id, expected_generation, as_turn, callback, user_data);
        }

        fn tryRunFastScopeOrTurnImpl(
            id: i32,
            expected_generation: ?u64,
            comptime as_turn: bool,
            callback: @import("local_scope.zig").LocalScopeCallback,
            user_data: ?*anyopaque,
        ) ?c_int {
            if (findFastFrame(id)) |frame| {
                if (expected_generation) |gen| {
                    if (frame.generation != gen or frame.inst.generation != gen) return API_INSTANCE_NOT_FOUND;
                }
                if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
                if (frame.inst.isTeardownPendingAtomic()) return API_INSTANCE_NOT_FOUND;
                if (frame.inst.loop.hasFailedFast()) return API_LOOP_FAILED;
                if (!engine_thread.canUseFastFrame(frame.thread_state)) return null;
                if (comptime @import("build_options").inspector) {
                    if (@import("../inspector/root.zig").state.hasPendingAsyncDepthReconciliation()) {
                        @import("../inspector/root.zig").debugger_cdp.reconcilePendingAsyncDepthOnOwner(id);
                    }
                }
                return if (as_turn)
                    @import("local_scope.zig").runWithTurnFrame(frame.inst, frame.thread_state, frame.ctx, frame.allocator, callback, user_data) catch |err| mapScopeError(err)
                else
                    @import("local_scope.zig").runWithScopeFrame(frame.inst, frame.thread_state, frame.ctx, frame.allocator, callback, user_data);
            }

            const Action = struct {
                callback: @import("local_scope.zig").LocalScopeCallback,
                user_data: ?*anyopaque,
                pub inline fn call(self: @This(), inst: *instance_map.EngineInstance, state: *engine_thread.InstanceThreadState, ctx: ActiveEngine.Context) c_int {
                    return if (as_turn)
                        @import("local_scope.zig").runAdmittedOuterTurn(inst, state, ctx, inst.allocator, self.callback, self.user_data) catch |err| mapScopeError(err)
                    else
                        @import("local_scope.zig").runWithScopeFrame(inst, state, ctx, inst.allocator, self.callback, self.user_data);
                }
            };
            return runUnderFastTurnLease(id, turn_directory.NO_ROUTE, expected_generation, true, true, Action{ .callback = callback, .user_data = user_data });
        }

        pub fn tryRunFastValueRetainRef(id: i32, turn_route_id: u16, ref: api_value.HandleRef, out_value: *u64) ?c_int {
            out_value.* = 0;
            if (findFastFrame(id)) |frame| {
                if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
                if (frame.inst.isTeardownPendingAtomic()) return API_INSTANCE_NOT_FOUND;
                if (frame.inst.loop.hasFailedFast()) return API_LOOP_FAILED;
                if (!engine_thread.canUseFastFrame(frame.thread_state)) return null;
                const shard = api_value.shardForInst(frame.inst) orelse api_value.shardForInstance(id) orelse return null;
                return switch (api_value.retainRefInShardResult(shard, frame.ctx, ref.ref)) {
                    .ok => |h| blk: {
                        out_value.* = h;
                        break :blk API_OK;
                    },
                    .stale => API_STALE_VALUE,
                    .out_of_memory => API_OUT_OF_MEMORY,
                };
            }
            const Action = struct {
                id: i32,
                ref: api_value.HandleRef,
                out_value: *u64,
                pub inline fn call(self: @This(), inst: *instance_map.EngineInstance, _: *engine_thread.InstanceThreadState, ctx: ActiveEngine.Context) c_int {
                    const shard = api_value.shardForInst(inst) orelse api_value.shardForInstance(self.id) orelse return API_STALE_VALUE;
                    return switch (api_value.retainRefInShardResult(shard, ctx, self.ref.ref)) {
                        .ok => |h| blk: {
                            self.out_value.* = h;
                            break :blk API_OK;
                        },
                        .stale => API_STALE_VALUE,
                        .out_of_memory => API_OUT_OF_MEMORY,
                    };
                }
            };
            return runUnderFastTurnLease(id, turn_route_id, null, false, false, Action{ .id = id, .ref = ref, .out_value = out_value });
        }

        pub fn tryRunFastValueReleaseRef(id: i32, turn_route_id: u16, ref: api_value.HandleRef) ?c_int {
            if (findFastFrame(id)) |frame| {
                if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
                if (frame.inst.isTeardownPendingAtomic()) return API_INSTANCE_NOT_FOUND;
                if (!engine_thread.canUseFastFrame(frame.thread_state)) return null;
                if (ref.tag) return API_STALE_VALUE;
                const shard = api_value.shardForInst(frame.inst) orelse api_value.shardForInstance(id) orelse return null;
                return if (api_value.releaseRefInShard(shard, frame.ctx, ref.ref)) API_OK else API_STALE_VALUE;
            }
            if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
            const tid = engine_thread.currentThreadIdFast();
            const lease = acquireFastTurnPreferred(id, turn_route_id, tid) orelse return null;
            if (ref.tag) {
                lease.release();
                return API_STALE_VALUE;
            }
            const shard = api_value.shardForInst(lease.inst) orelse api_value.shardForInstance(id) orelse {
                lease.release();
                return null;
            };
            switch (api_value.beginRevokeFastRef(shard, ref.ref)) {
                .not_found => {
                    lease.release();
                    return API_STALE_VALUE;
                },
                .deferred => {
                    lease.release();
                    return API_OK;
                },
                .reclaim => |item| {
                    if (item.value != .backend) {
                        api_value.finishReclaimRef(shard, ref.ref);
                        lease.release();
                        return API_OK;
                    }
                    if (comptime backend.active_traits.supports_quickjs_vm_entry) {
                        if (ActiveEngine.tryFreeNonFinal(item.value.backend)) {
                            api_value.finishReclaimRef(shard, ref.ref);
                            lease.release();
                            return API_OK;
                        }
                    }
                    api_value.publishReclaimingRef(shard, ref.ref);
                    if (comptime !backend.active_traits.supports_quickjs_vm_entry) {
                        var eval_node: engine_thread.FastEvalNode = undefined;
                        const outermost_eval = engine_thread.pushFastEval(&eval_node, id);
                        ActiveEngine.freeValue(lease.ctx, item.value.backend);
                        api_value.finishReclaimRef(shard, ref.ref);
                        engine_thread.popFastEval(&eval_node);
                        const destroy_gen: ?u64 = if (outermost_eval and lease.state.deferred_eval_destroy.load(.acquire) and lease.state.deferred_eval_destroy.swap(false, .seq_cst)) lease.generation else null;
                        lease.release();
                        if (destroy_gen) |gen| {
                            engine.finishDeferredEvalDestroyForGeneration(id, gen);
                        }
                        return API_OK;
                    }
                    var eval_node: engine_thread.FastEvalNode = undefined;
                    const outermost_eval = engine_thread.pushFastEval(&eval_node, id);
                    const qjs_state = lease.qjs_exec_state orelse {
                        api_value.abortReclaimRef(shard, ref.ref, item);
                        engine_thread.popFastEval(&eval_node);
                        lease.release();
                        return null;
                    };
                    if (!backend.ActiveEngineModule.lifecycle.enterJsWithStateOpaqueTid(@ptrCast(lease.ctx), qjs_state, tid)) {
                        api_value.abortReclaimRef(shard, ref.ref, item);
                        engine_thread.popFastEval(&eval_node);
                        lease.release();
                        return API_WRONG_THREAD;
                    }
                    ActiveEngine.freeValue(lease.ctx, item.value.backend);
                    api_value.finishReclaimRef(shard, ref.ref);
                    backend.ActiveEngineModule.lifecycle.leaveJsWithStateOpaque(lease.qjs_exec_state.?);
                    engine_thread.popFastEval(&eval_node);
                    const destroy_gen: ?u64 = if (outermost_eval and lease.state.deferred_eval_destroy.load(.acquire) and lease.state.deferred_eval_destroy.swap(false, .seq_cst)) lease.generation else null;
                    lease.release();
                    if (destroy_gen) |gen| {
                        engine.finishDeferredEvalDestroyForGeneration(id, gen);
                    }
                    return API_OK;
                },
            }
        }

        inline fn acquireFastTurnPreferred(id: i32, turn_route_id: u16, tid: u64) ?turn_directory.FastTurnLease {
            if (turn_route_id != turn_directory.NO_ROUTE) {
                return turn_directory.acquireFastTurnByRoute(turn_route_id, id, tid);
            }
            return turn_directory.acquireFastTurn(id, tid);
        }

        inline fn runUnderFastTurnLease(id: i32, turn_route_id: u16, expected_generation: ?u64, comptime push_access_frame: bool, comptime enter_vm_exec: bool, action: anytype) ?c_int {
            if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
            const tid = engine_thread.currentThreadIdFast();
            const lease = acquireFastTurnPreferred(id, turn_route_id, tid) orelse return null;
            if (expected_generation) |expected| {
                if (lease.generation != expected) {
                    lease.release();
                    return API_INSTANCE_NOT_FOUND;
                }
            }

            if (comptime @import("build_options").inspector) {
                if (@import("../inspector/root.zig").state.hasPendingAsyncDepthReconciliation()) {
                    @import("../inspector/root.zig").debugger_cdp.reconcilePendingAsyncDepthOnOwner(id);
                }
            }

            const track_fast_eval = enter_vm_exec or push_access_frame;
            var eval_node: engine_thread.FastEvalNode = undefined;
            const outermost_eval = if (track_fast_eval) engine_thread.pushFastEval(&eval_node, id) else false;

            if (enter_vm_exec and comptime backend.active_traits.supports_quickjs_vm_entry) {
                const qjs_state = lease.qjs_exec_state orelse {
                    engine_thread.popFastEval(&eval_node);
                    lease.release();
                    return null;
                };
                if (!backend.ActiveEngineModule.lifecycle.enterJsWithStateOpaqueTid(@ptrCast(lease.ctx), qjs_state, tid)) {
                    engine_thread.popFastEval(&eval_node);
                    lease.release();
                    return API_WRONG_THREAD;
                }
            }

            var frame: AccessFrame = undefined;
            if (push_access_frame) {
                frame = .{
                    .previous = active_access_frame,
                    .id = id,
                    .generation = lease.generation,
                    .inst = lease.inst,
                    .thread_state = lease.state,
                    .ctx = lease.ctx,
                    .allocator = lease.inst.allocator,
                };
                active_access_frame = &frame;
            }

            const status = action.call(lease.inst, lease.state, lease.ctx);

            if (push_access_frame) {
                active_access_frame = frame.previous;
            }
            if (enter_vm_exec and comptime backend.active_traits.supports_quickjs_vm_entry) {
                backend.ActiveEngineModule.lifecycle.leaveJsWithStateOpaque(lease.qjs_exec_state.?);
            }
            if (track_fast_eval) {
                engine_thread.popFastEval(&eval_node);
            }
            const destroy_gen: ?u64 = if (track_fast_eval and outermost_eval and lease.state.deferred_eval_destroy.load(.acquire) and lease.state.deferred_eval_destroy.swap(false, .seq_cst)) lease.generation else null;
            lease.release();
            if (destroy_gen) |gen| {
                engine.finishDeferredEvalDestroyForGeneration(id, gen);
            }
            return status;
        }

        pub fn runWithTurn(
            op: *const ApiOp,
            callback: @import("local_scope.zig").LocalScopeCallback,
            user_data: ?*anyopaque,
        ) c_int {
            return runLocalOrTurn(op, true, callback, user_data);
        }

        fn runLocalOrTurn(
            op: *const ApiOp,
            as_turn: bool,
            callback: @import("local_scope.zig").LocalScopeCallback,
            user_data: ?*anyopaque,
        ) c_int {
            const inst = op.inst orelse return API_INSTANCE_NOT_FOUND;
            if (findFastFrame(op.id)) |existing| {
                return if (as_turn)
                    @import("local_scope.zig").runWithTurnFrame(inst, existing.thread_state, op.ctx, op.allocator, callback, user_data) catch |err| mapScopeError(err)
                else
                    @import("local_scope.zig").runWithScopeFrame(inst, existing.thread_state, op.ctx, op.allocator, callback, user_data);
            }
            const thread_state = engine_thread.leaseStatePtr(op.lease) orelse
                engine_thread.threadStateForFastPath(op.id) orelse
                return API_INSTANCE_NOT_FOUND;
            var frame = AccessFrame{
                .previous = active_access_frame,
                .id = op.id,
                .generation = op.generation,
                .inst = inst,
                .thread_state = thread_state,
                .ctx = op.ctx,
                .allocator = op.allocator,
            };
            active_access_frame = &frame;
            defer active_access_frame = frame.previous;
            return if (as_turn)
                @import("local_scope.zig").runWithTurnFrame(inst, thread_state, op.ctx, op.allocator, callback, user_data) catch |err| mapScopeError(err)
            else
                @import("local_scope.zig").runWithScopeFrame(inst, thread_state, op.ctx, op.allocator, callback, user_data);
        }

        pub const ApiOpResult = union(enum) { ok: ApiOp, status: c_int };

        pub fn beginApiOpMode(id: i32, require_execution: bool) ApiOpResult {
            return beginApiOpModeWithLoopCheck(id, require_execution, true, null);
        }

        pub fn beginGenerationScopeOp(id: i32, expected_generation: u64) ApiOpResult {
            return beginApiOpModeWithLoopCheck(id, false, false, expected_generation);
        }

        fn beginApiOpModeWithLoopCheck(id: i32, require_execution: bool, check_loop_error: bool, expected_generation: ?u64) ApiOpResult {
            if (findFastFrame(id)) |frame| {
                if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return .{ .status = API_INVALID_ARGUMENT };
                if (frame.inst.isTeardownPendingAtomic()) return .{ .status = API_INSTANCE_NOT_FOUND };
                if (expected_generation) |expected| {
                    if (frame.generation != expected) return .{ .status = API_INSTANCE_NOT_FOUND };
                }
                if (check_loop_error and frame.inst.loop.hasFailedFast()) return .{ .status = API_LOOP_FAILED };
                if (engine_thread.canUseFastFrame(frame.thread_state)) {
                    if (comptime @import("build_options").inspector) {
                        if (@import("../inspector/root.zig").state.hasPendingAsyncDepthReconciliation()) {
                            @import("../inspector/root.zig").debugger_cdp.reconcilePendingAsyncDepthOnOwner(id);
                        }
                    }
                    if (!require_execution) {
                        return .{ .ok = .{
                            .id = id,
                            .generation = frame.generation,
                            .ctx = frame.ctx,
                            .inst = frame.inst,
                            .shard = api_value.shardForInst(frame.inst),
                            .lease = .{},
                            .owns_lease = false,
                            .entered_js = false,
                            .allocator = frame.allocator,
                        } };
                    }
                    const execution = @import("../runtime/js_scheduler.zig").beginExecutionFast(frame.inst) orelse return .{ .status = API_INSTANCE_NOT_FOUND };
                    return .{ .ok = .{
                        .id = id,
                        .generation = frame.generation,
                        .ctx = frame.ctx,
                        .inst = frame.inst,
                        .shard = api_value.shardForInst(frame.inst),
                        .lease = .{},
                        .owns_lease = false,
                        .entered_js = false,
                        .allocator = frame.allocator,
                        .execution = execution,
                    } };
                }
            }
            if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return .{ .status = API_INVALID_ARGUMENT };
            if (@import("../runtime/instance_map.zig").isTeardownPending(id)) return .{ .status = API_INSTANCE_NOT_FOUND };
            admission.runBeforeOwnerCheckHookForTesting();
            if (!api_value.isOwner(id)) {
                if (expected_generation) |expected| {
                    if (instance_map.generationOf(id) != expected) return .{ .status = API_INSTANCE_NOT_FOUND };
                }
                return .{ .status = admission.ownerAdmissionFailureStatus(id, API_WRONG_THREAD, API_INSTANCE_NOT_FOUND) };
            }
            const lease = if (expected_generation) |expected|
                engine_thread.beginEvalForGeneration(id, expected)
            else
                engine_thread.beginEval(id);
            if (!lease.allowed) {
                if (lease.failure == .out_of_memory) return .{ .status = API_OUT_OF_MEMORY };
                if (expected_generation) |expected| {
                    if (instance_map.generationOf(id) != expected) return .{ .status = API_INSTANCE_NOT_FOUND };
                }
                return .{ .status = admission.ownerAdmissionFailureStatus(id, API_WRONG_THREAD, API_INSTANCE_NOT_FOUND) };
            }
            const inst = instance_map.getInstance(id) orelse {
                engine.finishEvalEntry(id, lease);
                return .{ .status = API_INSTANCE_NOT_FOUND };
            };
            if (expected_generation) |expected| {
                if (inst.generation != expected or lease.generation != expected) {
                    engine.finishEvalEntry(id, lease);
                    return .{ .status = API_INSTANCE_NOT_FOUND };
                }
            }
            return beginAdmittedApiOpMode(inst, lease, require_execution, check_loop_error, expected_generation);
        }

        /// Take ownership of an eval lease that protects this instance.
        pub fn beginAdmittedApiOp(inst: *instance_map.EngineInstance, lease: engine_thread.EvalLease, require_execution: bool) ApiOpResult {
            return beginAdmittedApiOpMode(inst, lease, require_execution, true, lease.generation);
        }

        fn beginAdmittedApiOpMode(inst: *instance_map.EngineInstance, lease: engine_thread.EvalLease, require_execution: bool, check_loop_error: bool, expected_generation: ?u64) ApiOpResult {
            const id = inst.instance_id;
            if (expected_generation) |expected| {
                if (inst.generation != expected or lease.generation != expected) {
                    engine.finishEvalEntry(id, lease);
                    return .{ .status = API_INSTANCE_NOT_FOUND };
                }
            }
            if (check_loop_error and inst.loop.hasFailedFast()) {
                engine.finishEvalEntry(id, lease);
                return .{ .status = API_LOOP_FAILED };
            }
            const ctx = inst.monoCtx() orelse {
                engine.finishEvalEntry(id, lease);
                return .{ .status = API_INSTANCE_NOT_FOUND };
            };
            admission.runBeforeBackendEnterHookForTesting();
            const entered_js = if (comptime backend.active_traits.supports_quickjs_vm_entry) backend.ActiveEngineModule.lifecycle.enterJs(ctx) else true;
            if (!entered_js) {
                engine.finishEvalEntry(id, lease);
                return .{ .status = API_WRONG_THREAD };
            }
            if (inst.generation != lease.generation) {
                if (comptime backend.active_traits.supports_quickjs_vm_entry) {
                    if (entered_js) backend.ActiveEngineModule.lifecycle.leaveJs(ctx);
                }
                engine.finishEvalEntry(id, lease);
                return .{ .status = API_INSTANCE_NOT_FOUND };
            }
            maybePublishFastTurn(inst, lease, ctx);
            if (!require_execution) return .{ .ok = .{ .id = id, .generation = inst.generation, .ctx = ctx, .inst = inst, .shard = api_value.shardForInst(inst), .lease = lease, .entered_js = entered_js, .allocator = inst.allocator } };
            const execution = @import("../runtime/js_scheduler.zig").beginExecution(id) orelse {
                if (comptime backend.active_traits.supports_quickjs_vm_entry) if (entered_js) backend.ActiveEngineModule.lifecycle.leaveJs(ctx);
                engine.finishEvalEntry(id, lease);
                return .{ .status = API_INSTANCE_NOT_FOUND };
            };
            return .{ .ok = .{ .id = id, .generation = inst.generation, .ctx = ctx, .inst = inst, .shard = api_value.shardForInst(inst), .lease = lease, .entered_js = entered_js, .allocator = inst.allocator, .execution = execution } };
        }

        fn maybePublishFastTurn(inst: *instance_map.EngineInstance, lease: engine_thread.EvalLease, ctx: ActiveEngine.Context) void {
            if (!lease.outermost) return;
            const state = engine_thread.leaseStatePtr(lease) orelse return;
            if (inst.isTeardownPendingAtomic()) return;
            const owner_tid = api_value.ownerThreadId(inst.instance_id) orelse return;
            const qjs_exec: ?*anyopaque = if (comptime backend.active_traits.supports_quickjs_vm_entry) blk: {
                const rt = inst.monoRuntime() orelse return;
                break :blk backend.ActiveEngineModule.lifecycle.execStateOpaque(rt) orelse return;
            } else null;
            turn_directory.noteFastReady(inst.instance_id, inst, state, ctx, qjs_exec, owner_tid);
        }

        pub fn beginApiOp(id: i32) ApiOpResult {
            return beginApiOpMode(id, true);
        }

        pub fn beginApiOpForGeneration(id: i32, expected_generation: u64) ApiOpResult {
            return beginApiOpModeWithLoopCheck(id, true, true, expected_generation);
        }

        pub fn beginCleanupApiOp(id: i32) ApiOpResult {
            return beginApiOpMode(id, false);
        }

        pub fn beginCleanupApiOpForGeneration(id: i32, expected_generation: u64) ApiOpResult {
            return beginApiOpModeWithLoopCheck(id, false, true, expected_generation);
        }

        /// Non-executing release/maintenance admission that remains available after loop failure.
        pub fn beginReleaseApiOp(id: i32) ApiOpResult {
            return beginApiOpModeWithLoopCheck(id, false, false, null);
        }

        pub fn beginReleaseApiOpForGeneration(id: i32, expected_generation: u64) ApiOpResult {
            return beginApiOpModeWithLoopCheck(id, false, false, expected_generation);
        }

        pub fn apiContext(instance_id: i32) union(enum) { ok: ActiveEngine.Context, status: c_int } {
            const ptrs = @import("../runtime/instance_map.zig").getPtrs(instance_id) orelse return .{ .status = API_INSTANCE_NOT_FOUND };
            if (!api_value.isOwner(instance_id)) return .{ .status = API_WRONG_THREAD };
            return .{ .ok = ptrs.ctx };
        }

        pub const PinnedValue = struct {
            value: ActiveEngine.Value,
            slot_pin: ?api_value.SlotPin = null,
            owns_backend: bool = false,

            pub fn deinit(self: PinnedValue, ctx: ActiveEngine.Context) void {
                if (self.slot_pin) |pin| {
                    pin.unpin(ctx);
                } else if (self.owns_backend) {
                    ActiveEngine.freeValue(ctx, self.value);
                }
            }
        };

        pub const ValueOp = struct {
            op: ApiOp,
            slot_pin: api_value.SlotPin,
            value: ActiveEngine.Value,

            pub fn deinit(self: *ValueOp) void {
                self.slot_pin.unpin(self.op.ctx);
                self.op.deinit();
            }
        };

        pub fn beginValueOp(handle: u64) union(enum) { ok: ValueOp, status: c_int } {
            const meta = api_value.resolveMetadata(handle) orelse return .{ .status = API_STALE_VALUE };
            var op = switch (beginApiOp(meta.instance_id)) {
                .status => |status| return .{ .status = status },
                .ok => |value| value,
            };
            // Re-validate after admission, then pin the slot in place so re-entrant getters or releases defer freeValue until unpin.
            const shard = op.shard orelse api_value.shardForInstance(op.id) orelse {
                op.deinit();
                return .{ .status = API_STALE_VALUE };
            };
            const pin = api_value.pinInShard(shard, op.ctx, handle) orelse {
                op.deinit();
                return .{ .status = API_STALE_VALUE };
            };
            return .{ .ok = .{ .op = op, .slot_pin = pin, .value = pin.value } };
        }

        pub fn pinValue(op: ApiOp, handle: u64) union(enum) { ok: PinnedValue, status: c_int } {
            const val = HyperValue{ .raw = handle };
            switch (val.view()) {
                .handle => {
                    const shard = op.shard orelse api_value.shardForInstance(op.id) orelse return .{ .status = API_STALE_VALUE };
                    const pin = api_value.pinInShard(shard, op.ctx, handle) orelse return .{ .status = API_STALE_VALUE };
                    return .{ .ok = .{ .value = pin.value, .slot_pin = pin } };
                },
                .undefined => return .{ .ok = .{ .value = ActiveEngine.undefinedValue(), .owns_backend = true } },
                .null_value => return .{ .ok = .{ .value = ActiveEngine.nullValue(), .owns_backend = true } },
                .boolean => |b| {
                    const v = api_value.validateCreatedValue(op.ctx, ActiveEngine.newBoolVal(op.ctx, b)) orelse return .{ .status = API_OUT_OF_MEMORY };
                    return .{ .ok = .{ .value = v, .owns_backend = true } };
                },
                .int32 => |i| {
                    const v = api_value.validateCreatedValue(op.ctx, ActiveEngine.newInt32Val(op.ctx, i)) orelse return .{ .status = API_OUT_OF_MEMORY };
                    return .{ .ok = .{ .value = v, .owns_backend = true } };
                },
                .double => |d| {
                    const v = api_value.validateCreatedValue(op.ctx, ActiveEngine.newFloat64Val(op.ctx, d)) orelse return .{ .status = API_OUT_OF_MEMORY };
                    return .{ .ok = .{ .value = v, .owns_backend = true } };
                },
                .sso => {
                    var sso_buf: [6]u8 = undefined;
                    const slice = sso_api.copyValidatedSso(val, &sso_buf) orelse return .{ .status = API_STALE_VALUE };
                    return switch (api_backend.newString(op.ctx, slice)) {
                        .ok => |str_val| .{ .ok = .{ .value = str_val, .owns_backend = true } },
                        .exception => |exc| blk: {
                            ActiveEngine.freeValue(op.ctx, exc);
                            break :blk .{ .status = API_OUT_OF_MEMORY };
                        },
                        .out_of_memory => .{ .status = API_OUT_OF_MEMORY },
                    };
                },
                .empty, .packed_handle, .malformed => return .{ .status = API_STALE_VALUE },
            }
        }

        pub fn duplicateForConsume(op: ApiOp, handle: u64) union(enum) { ok: ActiveEngine.Value, status: c_int } {
            const val = HyperValue{ .raw = handle };
            switch (val.view()) {
                .handle => {
                    const shard = op.shard orelse api_value.shardForInstance(op.id) orelse return .{ .status = API_STALE_VALUE };
                    const dup = api_value.getLiveValue(shard, op.ctx, handle) orelse return .{ .status = API_STALE_VALUE };
                    return .{ .ok = dup };
                },
                .undefined => return .{ .ok = ActiveEngine.undefinedValue() },
                .null_value => return .{ .ok = ActiveEngine.nullValue() },
                .boolean => |b| {
                    const v = api_value.validateCreatedValue(op.ctx, ActiveEngine.newBoolVal(op.ctx, b)) orelse return .{ .status = API_OUT_OF_MEMORY };
                    return .{ .ok = v };
                },
                .int32 => |i| {
                    const v = api_value.validateCreatedValue(op.ctx, ActiveEngine.newInt32Val(op.ctx, i)) orelse return .{ .status = API_OUT_OF_MEMORY };
                    return .{ .ok = v };
                },
                .double => |d| {
                    const v = api_value.validateCreatedValue(op.ctx, ActiveEngine.newFloat64Val(op.ctx, d)) orelse return .{ .status = API_OUT_OF_MEMORY };
                    return .{ .ok = v };
                },
                .sso => {
                    var sso_buf: [6]u8 = undefined;
                    const slice = sso_api.copyValidatedSso(val, &sso_buf) orelse return .{ .status = API_STALE_VALUE };
                    return switch (api_backend.newString(op.ctx, slice)) {
                        .ok => |str_val| .{ .ok = str_val },
                        .exception => |exc| blk: {
                            ActiveEngine.freeValue(op.ctx, exc);
                            break :blk .{ .status = API_OUT_OF_MEMORY };
                        },
                        .out_of_memory => .{ .status = API_OUT_OF_MEMORY },
                    };
                },
                .empty, .packed_handle, .malformed => return .{ .status = API_STALE_VALUE },
            }
        }

        pub fn apiStoreScalarOp(op: *const ApiOp, scalar: api_value.SlotValue, out: *u64) c_int {
            out.* = 0;
            if (op.inst) |inst| {
                if (inst.isTeardownPendingAtomic()) return API_INSTANCE_NOT_FOUND;
                if (op.shard orelse api_value.shardForInst(inst)) |shard| {
                    out.* = api_value.putScalarOnShard(shard, scalar) orelse return API_OUT_OF_MEMORY;
                    return API_OK;
                }
            }
            const shard = api_value.shardForInstance(op.id) orelse return API_INSTANCE_NOT_FOUND;
            out.* = api_value.putScalarOnShard(shard, scalar) orelse return API_OUT_OF_MEMORY;
            return API_OK;
        }

        pub fn apiStoreOp(op: *const ApiOp, value: ActiveEngine.Value, out: *u64) c_int {
            out.* = 0;
            if (op.inst) |inst| {
                if (inst.isTeardownPendingAtomic()) {
                    ActiveEngine.freeValue(op.ctx, value);
                    return API_INSTANCE_NOT_FOUND;
                }
                if (op.shard orelse api_value.shardForInst(inst)) |shard| {
                    out.* = api_value.putOwnedOnShard(shard, value) orelse {
                        ActiveEngine.freeValue(op.ctx, value);
                        return API_OUT_OF_MEMORY;
                    };
                    return API_OK;
                }
            }
            return apiStore(op.id, value, out);
        }

        pub fn apiStore(instance_id: i32, value: ActiveEngine.Value, out: *u64) c_int {
            out.* = 0;
            // A getter/native callback may request destroy while raw backend work is re-entered. Never publish a value that is invalid as soon as this C call returns; retain the backend ownership only long enough to release it.
            if (findFastFrame(instance_id)) |frame| {
                if (frame.inst.isTeardownPendingAtomic()) {
                    ActiveEngine.freeValue(frame.ctx, value);
                    return API_INSTANCE_NOT_FOUND;
                }
                if (api_value.shardForInst(frame.inst)) |shard| {
                    out.* = api_value.putOwnedOnShard(shard, value) orelse {
                        ActiveEngine.freeValue(frame.ctx, value);
                        return API_OUT_OF_MEMORY;
                    };
                    return API_OK;
                }
            }
            if (@import("../runtime/instance_map.zig").isTeardownPending(instance_id)) {
                if (@import("../runtime/instance_map.zig").getPtrs(instance_id)) |ptrs| ActiveEngine.freeValue(ptrs.ctx, value);
                return API_INSTANCE_NOT_FOUND;
            }
            out.* = api_value.putOwned(instance_id, value) orelse {
                if (@import("../runtime/instance_map.zig").getPtrs(instance_id)) |ptrs| ActiveEngine.freeValue(ptrs.ctx, value);
                return API_OUT_OF_MEMORY;
            };
            return API_OK;
        }

        pub fn drainApiJobs(op: *ApiOp) bool {
            const closing = if (op.inst) |inst| inst.isTeardownPendingAtomic() else @import("../runtime/instance_map.zig").isTeardownPending(op.id);
            if (op.execution) |*execution| {
                if (!closing) @import("../runtime/js_scheduler.zig").checkpointAfterExecution(execution, op.ctx) else execution.end();
                op.execution = null;
            }
            return if (op.inst) |inst| !inst.isTeardownPendingAtomic() else !@import("../runtime/instance_map.zig").isTeardownPending(op.id);
        }

        pub fn discardBackendResult(ctx: ActiveEngine.Context, result: api_backend.Result) void {
            switch (result) {
                .ok => |value| ActiveEngine.freeValue(ctx, value),
                .exception => |exception| ActiveEngine.freeValue(ctx, exception),
                .out_of_memory => {},
            }
        }

        pub fn discardBytesResult(ctx: ActiveEngine.Context, result: api_backend.BytesResult) void {
            switch (result) {
                .ok => |bytes| process_allocator.allocator.free(bytes),
                .exception => |exception| ActiveEngine.freeValue(ctx, exception),
                .out_of_memory, .invalid_argument => {},
            }
        }

        pub fn discardTypedBytecodeResult(ctx: ActiveEngine.Context, result: typed_bytecode.Result) void {
            if (result.bytes) |bytes| typed_bytecode.freeBytes(bytes);
            if (result.value) |value| ActiveEngine.freeValue(ctx, value);
            if (result.exception) |exception| ActiveEngine.freeValue(ctx, exception);
        }
    };
}
