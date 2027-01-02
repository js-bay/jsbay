//! Shared per-runtime JS execution state, thread ownership guard, stack budget anchoring, and pending job drain.

const std = @import("std");
const sync = @import("wake_loop");

pub fn create(
    comptime c: type,
    comptime exception: type,
    comptime stack_budget: type,
    comptime runtime_control: type,
    comptime scheduler_gate: type,
    comptime inspector_exceptions: type,
) type {
    const qjs = c.qjs;

    return struct {
        /// Per-runtime JS execution state.
        ///
        /// `owner` is the synchronization point: 0 when idle, else the thread currently inside. It is claimed atomically so two threads racing on the outermost entry cannot both start executing. `depth` counts nested entries by the owner so the owner is released only at the outermost leave. Both are only touched by the owner.
        ///
        /// `anchor_sp`/`anchor_thread` remember the HIGHEST native frame address the limit was anchored at, per thread. The stack grows down, so a later entry that is deeper (lower address) must NOT re-anchor: doing so would set `stack_top` to that deeper pointer and hand the in-progress recursion a fresh full budget, letting it overflow the native stack instead of raising `RangeError`. This holds even for JS entry points that are not wrapped here (getters, `toString`/`toJSON`, other hosts' raw `JS_Eval`): the anchor can only ever move up.
        pub const ExecState = struct {
            depth: u32 = 0,
            job_drain_depth: u32 = 0,
            job_drain_interrupted: bool = false,
            owner: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            anchor_thread: ?u64 = null,
            anchor_sp: usize = 0,
            /// True after [syncStackTopForJs] has absorbed Zig frames for the current [anchor_sp]. Prevents repeated `JS_UpdateStackTop` on depth==1 re-entry after `leaveJs` (unwrapped host getter recursion) from chasing the native stack into a segfault.
            synced_for_anchor: bool = false,
            configured_stack_size: usize = 0,
            last_budget_bytes: usize = 0,
        };

        /// Runtime -> [ExecState]. Keyed by the runtime pointer rather than parked in the runtime opaque slot: the opaque slot is a host-visible field and reading a pointer we did not write would be an unsafe dereference, and a host that uses the slot for its own data must not be disturbed. The registry keeps the engine's state completely private.
        ///
        /// Every access is under [install_mutex], which therefore also provides the happens-before edge publishing an initialized [ExecState] to other threads.
        const StateMap = std.AutoHashMapUnmanaged(*qjs.JSRuntime, *ExecState);

        var install_mutex: sync.Mutex = .{};
        var state_map: StateMap = .{};
        var state_registry_epoch: @import("../../platform/atomic64.zig").Value(u64) = @import("../../platform/atomic64.zig").Value(u64).init(1);

        const ExecStateCacheSlot = struct {
            rt: ?*qjs.JSRuntime = null,
            state: ?*ExecState = null,
        };

        threadlocal var tl_state_epoch: u64 = 0;
        threadlocal var tl_state_slots: [4]ExecStateCacheSlot = .{ .{}, .{}, .{}, .{} };

        /// Number of [ExecState] values installed. Test-only observability.
        pub var debug_state_installs: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

        /// Number of [ExecState] values freed by [runtimeFinalizer]. Test-only.
        pub var debug_state_frees: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

        inline fn recordTlState(epoch: u64, runtime: *qjs.JSRuntime, state: *ExecState) void {
            if (tl_state_epoch != epoch) {
                tl_state_slots = .{ .{}, .{}, .{}, .{} };
                tl_state_epoch = epoch;
            }
            tl_state_slots[3] = tl_state_slots[2];
            tl_state_slots[2] = tl_state_slots[1];
            tl_state_slots[1] = tl_state_slots[0];
            tl_state_slots[0] = .{ .rt = runtime, .state = state };
        }

        /// Fetch (or lazily install) the runtime's [ExecState].
        ///
        /// Runtimes created through `newRuntime` already have one installed. Runtimes created directly with `JS_NewRuntime` by an embedder or test (the native-handle suites do this) get one installed on first entry so they do not share a single thread-local depth across distinct runtimes. A runtime finalizer frees the state when the runtime is destroyed, however it is destroyed.
        ///
        /// CONTRACT: registering the finalizer calls the runtime's allocator while [install_mutex] is held. A custom `JS_NewRuntime2` allocator must therefore not re-enter the engine (on this or any other runtime); the default allocator does not.
        pub fn execState(rt: ?*qjs.JSRuntime) ?*ExecState {
            const runtime = rt orelse return null;
            const epoch = state_registry_epoch.load(.acquire);
            if (tl_state_epoch == epoch) {
                inline for (0..4) |idx| {
                    if (tl_state_slots[idx].rt == runtime) {
                        if (tl_state_slots[idx].state) |cached| {
                            if (idx > 0) {
                                var j: usize = idx;
                                while (j > 0) : (j -= 1) tl_state_slots[j] = tl_state_slots[j - 1];
                                tl_state_slots[0] = .{ .rt = runtime, .state = cached };
                            }
                            return cached;
                        }
                    }
                }
            }
            install_mutex.lock();
            defer install_mutex.unlock();

            if (state_map.get(runtime)) |s| {
                recordTlState(state_registry_epoch.load(.acquire), runtime, s);
                return s;
            }

            // Reserve the map slot before registering the finalizer, so a later OOM cannot leave a registered finalizer with no entry to remove.
            state_map.ensureUnusedCapacity(std.heap.c_allocator, 1) catch return null;
            const state = std.heap.c_allocator.create(ExecState) catch {
                releaseIdleMap();
                return null;
            };
            state.* = .{};
            if (qjs.JS_AddRuntimeFinalizer(runtime, &runtimeFinalizer, @ptrCast(state)) != 0) {
                std.heap.c_allocator.destroy(state);
                releaseIdleMap();
                return null;
            }
            state_map.putAssumeCapacity(runtime, state);
            _ = debug_state_installs.fetchAdd(1, .monotonic);
            recordTlState(state_registry_epoch.load(.acquire), runtime, state);
            return state;
        }

        fn releaseIdleMap() void {
            if (state_map.count() != 0) return;
            state_map.deinit(std.heap.c_allocator);
            state_map = .{};
        }

        /// Drops the runtime's [ExecState]. Registered on the runtime so it runs whether the runtime is freed through `freeRuntime` or a raw `JS_FreeRuntime` by an embedder. Destroying a runtime is required to be serialized with any use of it, so taking [install_mutex] here cannot race an in-flight entry.
        fn runtimeFinalizer(rt: ?*qjs.JSRuntime, arg: ?*anyopaque) callconv(.c) void {
            install_mutex.lock();
            defer install_mutex.unlock();
            _ = state_registry_epoch.fetchAdd(1, .seq_cst);
            _ = state_map.remove(rt.?);
            const state: *ExecState = @ptrCast(@alignCast(arg.?));
            std.heap.c_allocator.destroy(state);
            _ = debug_state_frees.fetchAdd(1, .monotonic);
            releaseIdleMap();
        }

        /// Error text surfaced when an instance is entered from a different thread while an execution is already in progress. Static (never heap-owned) so a caller can attach it to an `EvalResult` with `err_is_heap = false`.
        pub const cross_thread_reentry_msg =
            "js-bay: re-entered from a different thread while an execution is in progress";

        /// Anchor QuickJS's JS-stack limit to *this* thread's native stack and mark entry into JS. Returns false (and enters nothing) if the runtime is already executing on a *different* thread.
        ///
        /// `JS_SetMaxStackSize` calibrates `stack_limit` against the creating thread's stack pointer and quickjs.c calls `JS_UpdateStackTop` only once, at runtime creation, so an instance evaluated from another thread trips `js_check_stack_overflow` on its first call regardless of recursion depth. Re-anchoring here lets the runtime run on this thread.
        ///
        /// The anchor moves only UP the stack (see [ExecState]): it is (re)computed when the owning thread first enters, when the thread changes, or when the current frame is at or above the highest frame seen on this thread so far -- never when the current frame is deeper. A nested entry (same thread) is therefore always deeper and never re-anchors, so no entry point can widen the budget, whether or not it is wrapped.
        ///
        /// A nested entry from a *different* thread (or a race on the outermost entry) is refused: ownership is claimed atomically and lost callers get false. This is DIAGNOSTIC ONLY -- callers must still serialize access to an instance, because a caller may touch the runtime before or after calling here (e.g. preparing call arguments), which this cannot guard. A refused caller MUST NOT touch `ctx`.
        ///
        /// HOST CONTRACT: the first entry into a runtime installs per-runtime state under a process-wide lock, and registering the runtime finalizer calls the runtime's allocator while that lock is held. A custom `JS_NewRuntime2` allocator must therefore NOT re-enter the engine (on this or any other runtime, including destroying one). The default allocator never does.
        ///
        /// Pair every successful call with [leaveJs].
        pub fn execStateOpaque(rt: ?*qjs.JSRuntime) ?*anyopaque {
            return if (execState(rt)) |st| @ptrCast(st) else null;
        }

        pub inline fn enterJsWithStateOpaque(ctx: ?*qjs.JSContext, opaque_state: *anyopaque) bool {
            if (ctx == null) return true;
            const st: *ExecState = @ptrCast(@alignCast(opaque_state));
            return enterJsWithStateWithTid(ctx, st, @import("../../platform/io.zig").currentThreadId());
        }

        pub inline fn enterJsWithStateOpaqueTid(ctx: ?*qjs.JSContext, opaque_state: *anyopaque, tid_bits: u64) bool {
            if (ctx == null) return true;
            const st: *ExecState = @ptrCast(@alignCast(opaque_state));
            return enterJsWithStateWithTid(ctx, st, @intCast(tid_bits));
        }

        pub inline fn leaveJsWithStateOpaque(opaque_state: *anyopaque) void {
            const st: *ExecState = @ptrCast(@alignCast(opaque_state));
            if (st.depth == 0) return;
            st.depth -= 1;
            if (st.depth == 0) st.owner.store(0, .release);
        }

        pub fn enterJs(ctx: ?*qjs.JSContext) bool {
            if (ctx == null) return true;
            const rt = qjs.JS_GetRuntime(ctx);
            const st = execState(rt) orelse return false;
            return enterJsWithStateWithTid(ctx, st, @import("../../platform/io.zig").currentThreadId());
        }

        inline fn enterJsWithStateWithTid(ctx: ?*qjs.JSContext, st: *ExecState, cur: u64) bool {
            const cur_bits: usize = @truncate(cur);
            const sp = anchorFrame();

            const owner_now = st.owner.load(.acquire);
            if (owner_now != 0) {
                if (owner_now != cur_bits) return false;
                st.depth += 1;
                return true;
            }
            if (st.owner.cmpxchgStrong(0, cur_bits, .acquire, .monotonic) != null) return false;
            st.depth = 1;
            if (st.anchor_thread) |at| {
                if (at == cur and sp <= st.anchor_sp and st.last_budget_bytes != 0) {
                    return true;
                }
            }
            const rt = qjs.JS_GetRuntime(ctx);
            if (st.anchor_thread == null or st.anchor_thread.? != cur or sp > st.anchor_sp) {
                st.anchor_thread = cur;
                st.anchor_sp = sp;
                st.synced_for_anchor = false;
                updateStackBudget(rt, st, sp);
            } else {
                setStackBudget(rt, st, st.anchor_sp);
            }
            return true;
        }

        /// Sample the current frame address in its own non-inlined frame so samples from different call sites remain comparable.
        pub noinline fn anchorFrame() usize {
            return @frameAddress();
        }

        /// Mark exit from JS; mirrors [enterJs].
        pub fn leaveJs(ctx: ?*qjs.JSContext) void {
            if (ctx == null) return;
            const st = execState(qjs.JS_GetRuntime(ctx)) orelse return;
            if (st.depth == 0) return;
            st.depth -= 1;
            if (st.depth == 0) st.owner.store(0, .release);
        }

        const SuspendedOwner = struct {
            depth: u32,
            anchor_sp: usize,
            anchor_thread: ?u64,
        };

        threadlocal var suspended_owner: ?SuspendedOwner = null;

        /// Release this thread's JS ownership. No-op when this thread does not own the runtime. Pair with `resumeJsOwner` on the same thread.
        pub fn suspendJsOwner(ctx: ?*qjs.JSContext) void {
            if (ctx == null or suspended_owner != null) return;
            const rt = qjs.JS_GetRuntime(ctx);
            const st = execState(rt) orelse return;
            const cur_bits: usize = @truncate(@import("../../platform/io.zig").currentThreadId());
            if (st.owner.load(.acquire) != cur_bits or st.depth == 0) return;
            suspended_owner = .{
                .depth = st.depth,
                .anchor_sp = st.anchor_sp,
                .anchor_thread = st.anchor_thread,
            };
            st.depth = 0;
            st.owner.store(0, .release);
        }

        /// Take ownership back after `suspendJsOwner` and point the stack limit at this thread again.
        pub fn resumeJsOwner(ctx: ?*qjs.JSContext) void {
            const saved = suspended_owner orelse return;
            suspended_owner = null;
            if (ctx == null) return;
            const rt = qjs.JS_GetRuntime(ctx);
            const st = execState(rt) orelse return;
            if (st.owner.load(.acquire) != 0) return;
            const cur_bits: usize = @truncate(@import("../../platform/io.zig").currentThreadId());
            const sp = anchorFrame();
            st.anchor_sp = sp;
            st.anchor_thread = @import("../../platform/io.zig").currentThreadId();
            st.synced_for_anchor = false;
            st.depth = saved.depth;
            st.owner.store(cur_bits, .release);
            updateStackBudget(rt, st, sp);
        }

        pub fn updateStackBudget(rt: ?*qjs.JSRuntime, st: *ExecState, sp: usize) void {
            setStackBudget(rt, st, sp);
            qjs.JS_UpdateStackTop(rt);
        }

        fn setStackBudget(rt: ?*qjs.JSRuntime, st: *ExecState, stack_top_sp: usize) void {
            const budget = stack_budget.capToCurrentThread(st.configured_stack_size, stack_top_sp);
            if (budget != st.last_budget_bytes) {
                st.last_budget_bytes = budget;
                qjs.JS_SetMaxStackSize(rt, budget);
            }
        }

        /// Re-pin `stack_top` to the calling frame on an outermost entry so intermediate Zig frames do not consume VM stack budget.
        pub fn syncStackTopForJs(ctx: ?*qjs.JSContext) void {
            if (ctx == null) return;
            const rt = qjs.JS_GetRuntime(ctx);
            const st = execState(rt) orelse return;
            if (st.depth != 1) return;
            setStackBudget(rt, st, st.anchor_sp);
            if (st.synced_for_anchor) return;
            qjs.JS_UpdateStackTop(rt);
            st.synced_for_anchor = true;
        }

        /// Test-only: the thread id this instance's JS-stack limit is currently anchored to, or null if never anchored.
        pub fn debugStackAnchorThread(ctx: ?*qjs.JSContext) ?u64 {
            if (ctx == null) return null;
            const st = execState(qjs.JS_GetRuntime(ctx)) orelse return null;
            return st.anchor_thread;
        }

        /// Test-only: the frame address the limit is currently anchored at.
        pub fn debugStackAnchorSp(ctx: ?*qjs.JSContext) usize {
            if (ctx == null) return 0;
            const st = execState(qjs.JS_GetRuntime(ctx)) orelse return 0;
            return st.anchor_sp;
        }

        fn shouldStopPendingJobDrain(instance_id: i32) bool {
            if (runtime_control.isInterruptRequested(instance_id) or runtime_control.isStopRequested(instance_id)) return true;
            return if (runtime_control.remainingEffectiveExecutionLimitMillis(instance_id)) |remaining| remaining == 0 else false;
        }

        pub fn takePendingJobDrainInterrupted(ctx: ?*qjs.JSContext) bool {
            if (ctx == null) return false;
            const st = execState(qjs.JS_GetRuntime(ctx)) orelse return false;
            const interrupted = st.job_drain_interrupted;
            st.job_drain_interrupted = false;
            return interrupted;
        }

        fn abortPendingJobDrain(instance_id: i32, rt: ?*qjs.JSRuntime, st: ?*ExecState) void {
            // Event-loop tasks retain their interrupted microtasks so the next turn can resume them.
            if (scheduler_gate.preserve_interrupted_jobs) return;
            if (st) |state| {
                c.jsbay_qjs_clear_pending_jobs(rt);
                if (comptime @import("build_options").inspector) @import("../../inspector/async_stack.zig").dropQueuedJobs(instance_id);
                // When a host event loop is attached and only the per-entry soft execution budget
                // expired during post-eval microtask draining, stop the runaway microtask chain so
                // scheduled timers can still run without failing the already-succeeded sync eval.
                const attached_loop = if (@import("../../runtime/instance_map.zig").getInstance(instance_id)) |inst|
                    inst.loop.isAttached()
                else
                    false;
                if (!attached_loop or runtime_control.isHardInterruptOrManualLimitExpired(instance_id)) {
                    state.job_drain_interrupted = true;
                }
            }
        }

        pub fn processPendingJobsImpl(ctx: ?*qjs.JSContext) void {
            if (ctx == null) return;
            const rt = qjs.JS_GetRuntime(ctx);
            const maybe_st = execState(rt);
            if (maybe_st) |st| {
                if (st.job_drain_depth == 0) st.job_drain_interrupted = false;
            }
            const job_pending = qjs.JS_IsJobPending(rt);
            const has_pending_jobs = if (@TypeOf(job_pending) == bool) job_pending else job_pending != 0;
            if (!has_pending_jobs and !exception.hasAnyQueuedRejections()) {
                const pending = qjs.JS_HasException(ctx);
                const has_pending = if (@TypeOf(pending) == bool) pending else pending != 0;
                if (has_pending) exception.clearPendingException(ctx);
                return;
            }
            const instance_id: i32 = @bitCast(@as(u32, @truncate(@intFromPtr(qjs.JS_GetContextOpaque(ctx)))));
            if (shouldStopPendingJobDrain(instance_id)) {
                if (has_pending_jobs) abortPendingJobDrain(instance_id, rt, maybe_st);
                return;
            }
            if (!scheduler_gate.allows(@ptrCast(ctx))) return;
            defer scheduler_gate.finished(@ptrCast(ctx));
            if (!enterJs(ctx)) return;
            defer leaveJs(ctx);
            syncStackTopForJs(ctx);
            const st = execState(rt) orelse return;
            st.job_drain_depth += 1;
            defer {
                st.job_drain_depth -= 1;
                if (st.job_drain_depth == 0) exception.flushPendingRejections(ctx);
            }
            var ctx1: ?*qjs.JSContext = null;
            while (true) {
                if (shouldStopPendingJobDrain(instance_id)) {
                    abortPendingJobDrain(instance_id, rt, st);
                    break;
                }
                const status = qjs.JS_ExecutePendingJob(rt, &ctx1);
                if (status > 0) continue;
                if (status < 0 and ctx1 != null) {
                    const opaque_id = qjs.JS_GetContextOpaque(ctx1);
                    const failed_instance_id: i32 = @bitCast(@as(u32, @truncate(@intFromPtr(opaque_id))));
                    const exc = qjs.JS_GetException(ctx1);
                    exception.reportAsyncUncaught(ctx1, failed_instance_id, exc);
                    if (exception.formatExceptionValue(ctx1, exc)) |message| {
                        defer std.heap.c_allocator.free(message);
                        inspector_exceptions.reportUncaught(failed_instance_id, message, "");
                    }
                    c.jsbay_qjs_JS_FreeValue(ctx1, exc);
                    if (shouldStopPendingJobDrain(failed_instance_id)) {
                        abortPendingJobDrain(failed_instance_id, rt, st);
                        break;
                    }
                    continue;
                }
                break;
            }
        }
    };
}
