pub fn Module(comptime Host: type) type {
    // InspectorState + the global instance-id → state map, plus per-session bookkeeping helpers.
    //
    // The state table follows the same pattern as `tsfn.zig` / `console_tap.zig`: a global `AutoHashMap(i32, *InspectorState)` guarded by `inspector_mutex`. Every entry-point that wants to look up state for an `instance_id` goes through here.
    //
    // Per-session bookkeeping lives on the `InspectorState.sessions` list and is guarded by the per-state mutex.
    //
    // `console_entries` stores recent `Runtime.consoleAPICalled` payloads collected while Runtime is enabled so later sessions can replay them. `removeStateByPtr` only unlinks the state. `inspector.stop` and `inspector.dropInstance` both free the buffer from `releaseInspector`.

    return struct {
        const std = @import("std");
        const backend = Host.backend;
        const dispatch = Host.dispatch;
        const io = Host.io;
        const sync = Host.sync;
        const transport_mod = @import("transport.zig");
        const object_table_mod = @import("object_table.zig").Module(Host);
        const engine_destroy_gate_module = @import("state_destroy_gate.zig");
        const engine_destroy_gate = engine_destroy_gate_module.Gate(Host);
        const test_faults = Host.test_faults;
        const console_replay = @import("console_replay.zig").Module;
        const command_queue = @import("command_queue.zig").Module(Host);

        pub const ObjectTable = object_table_mod.ObjectTable;
        pub const EngineDestroyLease = engine_destroy_gate.DestroyLease;

        pub const ReportedRejection = struct {
            identity: usize,
            promise: backend.ActiveEngine.Value,
            exception_id: u32,
        };

        pub const Session = struct {
            id: transport_mod.SessionId,
            runtime: console_replay.Session = .{},
            debugger_enabled: bool = false,
            /// Requested by this CDP session through Debugger.setAsyncCallStackDepth. The owner thread applies the maximum request across live sessions.
            async_stack_depth: u32 = 0,
            performance_enabled: bool = false,
            performance_time_domain: PerformanceTimeDomain = .time_ticks,
        };

        // CDP's declared Performance time domains. Command handling rejects `thread_ticks` until its timestamp semantics are implemented.
        pub const PerformanceTimeDomain = enum { time_ticks, thread_ticks };

        pub const PerformanceSession = struct {
            enabled: bool,
            time_domain: PerformanceTimeDomain,
        };

        // Oldest entries are dropped once the console buffer reaches this size.
        pub const console_buffer_cap = console_replay.console_buffer_cap;

        // Id written by executionContextCreated, scriptParsed, and consoleAPICalled.
        pub const default_execution_context_id = 1;

        // Copied console events for one `Runtime.enable` replay. `owned` is false when `entries` is an empty static slice.
        pub const BufferedConsole = console_replay.BufferedConsole;

        // One buffered console event. `object_ids` names exactly the ObjectTable entries retained while serializing this event; it is never exposed through CDP.
        pub const ConsoleEntry = struct {
            json: []u8,
            object_ids: []u64 = &.{},
        };

        // Test-only observation of whether a live Inspector owns a clean realm for Runtime reflection. It observes the registered state and creates nothing.
        pub fn hasPristineRuntimeIntrinsicsForTesting(instance_id: i32) bool {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            const state = if (states) |*map| map.get(instance_id) else null;
            return if (state) |value| value.runtime_intrinsics_ctx != null else false;
        }

        pub const InspectorState = struct {
            pub fn deinitSynchronization(self: *InspectorState) void {
                self.task_wake.deinit();
                self.task_mutex.deinit();
                command_queue.deinit(&self.commands, self.allocator);
                self.mutex.deinit();
            }

            instance_id: i32,
            generation: u64 = 0,
            allocator: std.mem.Allocator,
            transport: *transport_mod.Transport,
            title: []u8,
            url: []u8,
            target_id: []u8,
            /// Owner-created native protocol agent, retained until transport leases and queued runtime work have drained.
            native_debugger: ?*anyopaque = null,

            /// Per-session bookkeeping. Protected by `mutex`.
            mutex: sync.Mutex = .{},
            commands: command_queue.Queue = .{},
            /// Protects task admission and the lifetime of tasks holding this state.
            task_mutex: sync.Mutex = .{},
            task_wake: sync.Condition = .init,
            /// Every in-flight borrow of this state, including synchronous callbacks.
            task_refs: usize = 0,
            /// Inspector work admitted through `postInspectorTask`, whether queued or currently executing on the owner thread.
            inspector_task_refs: usize = 0,
            closing: bool = false,
            deferred_finalizer: ?*const fn (*InspectorState) void = null,
            engine_thread_id: std.atomic.Value(u64) = .init(0),
            profiler_stopped: bool = false,
            transport_closed: bool = false,
            console_buffer_freed: bool = false,
            retired_next: ?*InspectorState = null,
            lifecycle: Lifecycle = .starting,
            sessions: std.ArrayList(Session),
            /// Held for this inspector's lifetime so transport-side session changes never dereference an EngineInstance that may have been destroyed or reused.
            execution_cpu_ledger: ?*Host.execution_cpu.Ledger = null,
            /// True exactly when this state has contributed one measurement user to its retained ledger. Protected by `mutex`.
            measurement_active: bool = false,
            /// Set on the transport thread whenever a session changes its async-stack request or disappears. The owner clears it only after applying the aggregate to the backend.
            async_depth_reconcile_pending: bool = false,
            /// Set only when the final Debugger session disappeared or Inspector is stopping. Async-depth requests alone must not detach a host-attached debugger.
            debugger_cooldown_pending: bool = false,
            next_exception_id: u32 = 1,
            /// Owner-thread-only, bounded by exceptions.zig, released before context teardown.
            reported_rejections: std.ArrayList(ReportedRejection) = .empty,
            reported_rejections_head: usize = 0,
            /// Bounded exception object handles; entries themselves belong to ObjectTable.
            exception_object_ids: std.ArrayList(u64) = .empty,
            exception_object_ids_head: usize = 0,

            /// Full `Runtime.consoleAPICalled` JSON texts, oldest first. A group owns only the ObjectTable entries created for that event. Protected by `mutex`.
            console_entries: std.ArrayList(ConsoleEntry) = .empty,
            console_entries_head: usize = 0,
            /// Bytes copied into Runtime replay snapshots and per-session queues. Protected by `mutex`.
            runtime_delivery: console_replay.Account = .{},

            /// Retained remote objects. Entries live until explicitly released or inspector shutdown. Allocated with `allocator`.
            object_table: ObjectTable,

            /// Intrinsics retained before page code can replace the global methods used by Runtime.getProperties. These values are owned by this state.
            runtime_object_ctor: ?backend.ActiveEngine.Value = null,
            runtime_reflect: ?backend.ActiveEngine.Value = null,
            runtime_object_keys: ?backend.ActiveEngine.Value = null,
            runtime_own_keys: ?backend.ActiveEngine.Value = null,
            runtime_reflect_get: ?backend.ActiveEngine.Value = null,
            runtime_has_own: ?backend.ActiveEngine.Value = null,
            runtime_get_own_descriptor: ?backend.ActiveEngine.Value = null,
            runtime_get_prototype_of: ?backend.ActiveEngine.Value = null,
            /// A fresh realm in the engine's runtime that owns the reflection methods. It remains alive only while this InspectorState does.
            runtime_intrinsics_ctx: ?backend.ActiveEngine.Context = null,
        };

        pub const Lifecycle = enum { starting, active, closing, retired };

        pub fn releaseStateLease(ctx: ?*anyopaque) void {
            const state: *InspectorState = @ptrCast(@alignCast(ctx.?));
            state.task_mutex.lock();
            std.debug.assert(state.task_refs != 0);
            state.task_refs -= 1;
            const finalizer = if (state.task_refs == 0) state.deferred_finalizer else null;
            if (finalizer != null) state.deferred_finalizer = null;
            state.task_wake.broadcast();
            state.task_mutex.unlock();
            if (finalizer) |finish| finish(state);
        }

        fn completeInspectorTask(ctx: ?*anyopaque) void {
            const state: *InspectorState = @ptrCast(@alignCast(ctx.?));
            state.task_mutex.lock();
            std.debug.assert(state.inspector_task_refs != 0);
            state.inspector_task_refs -= 1;
            state.task_mutex.unlock();
            releaseStateLease(ctx);
        }

        // Acquire a lease before using an InspectorState outside its registry lock.
        pub fn tryAcquireStateLease(state: *InspectorState) bool {
            state.task_mutex.lock();
            defer state.task_mutex.unlock();
            if (state.closing) return false;
            state.task_refs += 1;
            return true;
        }

        pub fn acquireStateLeaseByInstance(instance_id: i32) ?*InspectorState {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            const state = if (states) |*map| map.get(instance_id) else null;
            if (state) |value| {
                if (tryAcquireStateLease(value)) return value;
            }
            return null;
        }

        pub fn acquireTapLease(ctx: ?*anyopaque) bool {
            const state: *InspectorState = @ptrCast(@alignCast(ctx.?));
            if (!tryAcquireStateLease(state)) return false;
            state.mutex.lock();
            const enabled = hasEnabledRuntimeSessionLocked(state);
            state.mutex.unlock();
            if (enabled) return true;
            releaseStateLease(ctx);
            return false;
        }

        fn hasEnabledRuntimeSessionLocked(state: *InspectorState) bool {
            for (state.sessions.items) |session| {
                if (session.runtime.enabled or session.runtime.enabling or session.runtime.replaying) return true;
            }
            return false;
        }

        pub fn releaseTapLease(ctx: ?*anyopaque) void {
            releaseStateLease(ctx);
        }

        // Queue work that borrows `state`. Admission and queue insertion share the lifecycle lock so shutdown cannot remove a queue just before a new task recreates it. The task's completion callback clears the task marker before releasing the state lease.
        pub fn postInspectorTask(state: *InspectorState, task: dispatch.NativeTask) bool {
            return postInspectorTaskWith(state, task, dispatch.postTask);
        }

        /// Queue an inspector operation only for a normal owner turn. Performance configuration changes its CPU measurement boundary, so it must not run while the debugger drains control work inside a paused script.
        pub fn postInspectorBoundaryTask(state: *InspectorState, task: dispatch.NativeTask) bool {
            return postInspectorTaskWith(state, task, dispatch.postBoundaryTask);
        }

        fn postInspectorTaskWith(
            state: *InspectorState,
            task: dispatch.NativeTask,
            post: *const fn (i32, dispatch.NativeTask) bool,
        ) bool {
            state.task_mutex.lock();
            defer state.task_mutex.unlock();
            if (state.closing) return false;
            state.task_refs += 1;
            state.inspector_task_refs += 1;
            var leased = task;
            leased.complete = completeInspectorTask;
            leased.completion_ctx = state;
            leased.owner = state;
            leased.thread_id_slot = &state.engine_thread_id;
            if (post(state.instance_id, leased)) return true;
            state.task_refs -= 1;
            state.inspector_task_refs -= 1;
            state.task_wake.broadcast();
            return false;
        }

        // Reject new tasks before transport shutdown and queue cancellation begins.
        pub fn beginClosing(state: *InspectorState) void {
            state.task_mutex.lock();
            state.closing = true;
            state.task_mutex.unlock();
        }

        pub fn isClosing(state: *InspectorState) bool {
            state.task_mutex.lock();
            defer state.task_mutex.unlock();
            return state.closing;
        }

        // Wait for tasks that were already taken out of the queue to finish before freeing the state they borrow.
        pub fn waitForTasks(state: *InspectorState) void {
            state.task_mutex.lock();
            while (state.task_refs != 0) {
                state.task_wake.wait(&state.task_mutex);
            }
            state.task_mutex.unlock();
        }

        // Defer state destruction until a reentrant task releases its final lease. The callback runs after dropping `task_mutex`, on the thread releasing the last lease.
        pub fn deferFinalizationUntilLeasesReleased(
            state: *InspectorState,
            finalizer: *const fn (*InspectorState) void,
        ) void {
            state.task_mutex.lock();
            std.debug.assert(state.closing);
            std.debug.assert(state.deferred_finalizer == null);
            state.deferred_finalizer = finalizer;
            const finalize_now = state.task_refs == 0;
            if (finalize_now) state.deferred_finalizer = null;
            state.task_mutex.unlock();
            if (finalize_now) finalizer(state);
        }

        pub var inspector_mutex: sync.Mutex = .{};
        pub var states: ?std.AutoHashMap(i32, *InspectorState) = null;
        // Number of InspectorStates that have an async-depth transition awaiting an owner-thread application. The zero fast path keeps normal JS admission from taking the inspector registry mutex.
        var pending_async_depth_reconciliations = std.atomic.Value(usize).init(0);
        var starting_ids: ?std.AutoHashMap(i32, void) = null;
        var retired_states: ?*InspectorState = null;
        var state_changed: sync.Condition = .init;

        // Reserve an instance id before start performs context capture or opens a transport. The reservation is serialized with state registration.
        pub fn reserveStart(instance_id: i32) bool {
            return reserveStartForGeneration(instance_id, 0);
        }

        pub fn reserveStartForGeneration(instance_id: i32, generation: u64) bool {
            const key = engine_destroy_gate.EngineGenerationKey{ .instance_id = instance_id, .generation = generation };
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            if (generation != 0 and Host.instance_map.generationOf(instance_id) != generation) return false;
            if (generation != 0 and Host.instance_map.isTeardownPending(instance_id)) return false;
            if (engine_destroy_gate_module.isDestroying(engine_destroy_gate, key)) return false;
            if (states) |*map| if (map.contains(instance_id)) return false;
            if (starting_ids == null) starting_ids = std.AutoHashMap(i32, void).init(std.heap.c_allocator);
            const reservations = &starting_ids.?;
            if (reservations.contains(instance_id)) return false;
            reservations.put(instance_id, {}) catch return false;
            return true;
        }

        pub fn cancelStartReservation(instance_id: i32) void {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            if (starting_ids) |*reservations| _ = reservations.remove(instance_id);
            state_changed.broadcast();
        }

        // Close Inspector startup admission for the full engine runtime teardown. The caller holds this gate until the engine context has left instance_map.
        pub fn beginEngineDestroy(instance_id: i32, generation: u64, lease: *EngineDestroyLease) bool {
            return engine_destroy_gate_module.begin(engine_destroy_gate, &inspector_mutex, instance_id, generation, lease);
        }

        pub fn endEngineDestroy(lease: *EngineDestroyLease) void {
            engine_destroy_gate_module.end(engine_destroy_gate, &inspector_mutex, &state_changed, lease);
        }

        pub fn registerReservedStart(instance_id: i32, state: *InspectorState) bool {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            const reservations = if (starting_ids) |*map| map else return false;
            if (!reservations.contains(instance_id)) return false;
            if (states) |*map| if (map.contains(instance_id)) return false;
            const table = ensureStates();
            table.put(instance_id, state) catch return false;
            state.lifecycle = .starting;
            return true;
        }

        // Complete startup only after transport startup and callback installation have returned. Destroy waits on a registered starting state rather than tearing down resources while `start` still owns them.
        pub fn activateReservedStart(instance_id: i32, state: *InspectorState) bool {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            const reservations = if (starting_ids) |*map| map else return false;
            if (!reservations.contains(instance_id)) return false;
            const table = if (states) |*map| map else return false;
            if (table.get(instance_id) != state or state.lifecycle != .starting) return false;
            state.lifecycle = .active;
            _ = reservations.remove(instance_id);
            state_changed.broadcast();
            return true;
        }

        // Claim the transition to closing while the state is still registered. The registry lock makes the pointer check safe for stale opaque handles.
        pub fn claimCloseByPtr(state: *InspectorState) bool {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            if (states) |*map| {
                var it = map.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* != state) continue;
                    if (state.lifecycle != .active) return false;
                    state.lifecycle = .closing;
                    beginClosing(state);
                    return true;
                }
            }
            return false;
        }

        pub const DestroyAction = union(enum) {
            none,
            close: *InspectorState,
            finalize: *InspectorState,
            wait,
        };

        // Choose exactly one teardown action for engine.destroy. Closing states stay registered until their owner finishes; retired states are atomically removed from the retired queue before destroy takes finalization ownership.
        pub fn claimDestroy(instance_id: i32) DestroyAction {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            if (starting_ids) |*reservations| {
                if (reservations.contains(instance_id)) return .wait;
            }
            const state = if (states) |*map| map.get(instance_id) else null;
            const value = state orelse return .none;
            switch (value.lifecycle) {
                .starting => return .wait,
                .active => {
                    value.lifecycle = .closing;
                    beginClosing(value);
                    return .{ .close = value };
                },
                .closing => return .wait,
                .retired => {
                    _ = unlinkRetiredLocked(value);
                    value.lifecycle = .closing;
                    return .{ .finalize = value };
                },
            }
        }

        pub fn waitForStateChange(instance_id: i32) void {
            inspector_mutex.lock();
            while (true) {
                const reservation_pending = if (starting_ids) |*reservations| reservations.contains(instance_id) else false;
                const state_pending = if (states) |*map| blk: {
                    const state = map.get(instance_id) orelse break :blk false;
                    break :blk state.lifecycle == .closing or state.lifecycle == .starting;
                } else false;
                if (!reservation_pending and !state_pending) break;
                state_changed.wait(&inspector_mutex);
            }
            inspector_mutex.unlock();
        }

        // Keep JS-valued Inspector state alive until its recorded JS owner can free retained values safely, or until engine teardown reclaims the context.
        pub fn retireState(state: *InspectorState) bool {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            state.lifecycle = .retired;
            state.retired_next = retired_states;
            retired_states = state;
            state_changed.broadcast();
            return true;
        }

        fn unlinkRetiredLocked(target: *InspectorState) bool {
            var previous: ?*InspectorState = null;
            var current = retired_states;
            while (current) |state| : (current = state.retired_next) {
                if (state != target) {
                    previous = state;
                    continue;
                }
                if (previous) |parent| {
                    parent.retired_next = state.retired_next;
                } else {
                    retired_states = state.retired_next;
                }
                state.retired_next = null;
                return true;
            }
            return false;
        }

        pub fn takeRetiredState(instance_id: i32, owner_thread_id: ?u64) ?*InspectorState {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            var previous: ?*InspectorState = null;
            var current = retired_states;
            while (current) |state| {
                const next = state.retired_next;
                const owner_matches = if (owner_thread_id) |owner|
                    state.engine_thread_id.load(.seq_cst) == owner
                else
                    true;
                if (state.instance_id != instance_id or !owner_matches) {
                    previous = state;
                    current = next;
                    continue;
                }
                _ = unlinkRetiredLocked(state);
                state.lifecycle = .closing;
                return state;
            }
            return null;
        }

        pub fn retiredStateCount(instance_id: i32) usize {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            var count: usize = 0;
            var current = retired_states;
            while (current) |state| : (current = state.retired_next) {
                if (state.instance_id == instance_id) count += 1;
            }
            return count;
        }

        pub fn ensureStates() *std.AutoHashMap(i32, *InspectorState) {
            if (states == null) {
                states = std.AutoHashMap(i32, *InspectorState).init(std.heap.c_allocator);
            }
            return &states.?;
        }

        pub fn removeStateByPtr(state: *InspectorState) bool {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            if (states) |*m| {
                var it = m.iterator();
                while (it.next()) |kv| {
                    if (kv.value_ptr.* == state) {
                        _ = m.remove(kv.key_ptr.*);
                        state_changed.broadcast();
                        return true;
                    }
                }
            }
            return false;
        }

        pub fn takeState(instance_id: i32) ?*InspectorState {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            if (states) |*m| {
                const kv = m.fetchRemove(instance_id) orelse return null;
                return kv.value;
            }
            return null;
        }

        var console_entry_live: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

        pub fn liveConsoleEntries() usize {
            return console_entry_live.load(.monotonic);
        }

        // Generate a target id that is stable for the lifetime of an inspector handle but unique across handles. Chrome doesn't require RFC-4122 UUIDs; a hex string derived from monotonic counter + instance id suffices.
        var target_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

        pub fn generateTargetId(alloc: std.mem.Allocator, instance_id: i32) ![]u8 {
            const n = target_counter.fetchAdd(1, .seq_cst);
            const now_ms: u64 = @intCast(io.milliTimestamp());
            return try std.fmt.allocPrint(alloc, "js-bay-{d}-{x}-{x}", .{ instance_id, now_ms, n });
        }

        // ---------------------------------------------------------------------------
        // Session bookkeeping helpers
        // ---------------------------------------------------------------------------

        pub fn addSession(state: *InspectorState, session_id: transport_mod.SessionId) bool {
            state.mutex.lock();
            defer state.mutex.unlock();
            if (test_faults.take(state.instance_id, .session_registration)) return false;
            state.sessions.append(state.allocator, .{ .id = session_id }) catch return false;
            return true;
        }

        pub fn removeSession(state: *InspectorState, session_id: transport_mod.SessionId) bool {
            state.mutex.lock();
            defer state.mutex.unlock();
            var i: usize = 0;
            while (i < state.sessions.items.len) : (i += 1) {
                if (state.sessions.items[i].id == session_id) {
                    console_replay.deinitQueue(state, &state.sessions.items[i]);
                    _ = state.sessions.swapRemove(i);
                    requestExecutionCpuMeasurementReconciliationLocked(state);
                    return true;
                }
            }
            return false;
        }

        pub const RemovedSessionReconciliation = struct {
            removed: bool,
            debugger_cooldown: bool,
        };

        // Remove a transport session and publish all owner-thread reconciliation state under one mutex. In particular, a caller that observes sessionCount reaching zero cannot race an owner admission before the final Debugger session's cooldown request is visible.
        pub fn removeSessionAndMarkReconciliation(
            state: *InspectorState,
            session_id: transport_mod.SessionId,
        ) RemovedSessionReconciliation {
            state.mutex.lock();
            defer state.mutex.unlock();
            var i: usize = 0;
            while (i < state.sessions.items.len) : (i += 1) {
                if (state.sessions.items[i].id != session_id) continue;
                const removed_debugger = state.sessions.items[i].debugger_enabled;
                console_replay.deinitQueue(state, &state.sessions.items[i]);
                _ = state.sessions.swapRemove(i);
                requestExecutionCpuMeasurementReconciliationLocked(state);
                var has_debugger = false;
                for (state.sessions.items) |session| {
                    if (session.debugger_enabled) {
                        has_debugger = true;
                        break;
                    }
                }
                const debugger_cooldown = removed_debugger and !has_debugger;
                if (debugger_cooldown) state.debugger_cooldown_pending = true;
                markAsyncDepthReconcilePendingLocked(state);
                return .{ .removed = true, .debugger_cooldown = debugger_cooldown };
            }
            return .{ .removed = false, .debugger_cooldown = false };
        }

        pub fn hasSession(state: *InspectorState, session_id: transport_mod.SessionId) bool {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |session| {
                if (session.id == session_id) return true;
            }
            return false;
        }

        // Keep session membership and console-child admission under the state-to-object lock order so a closed session cannot acquire a new lease.
        pub fn retainConsoleChildForLiveSession(state: *InspectorState, ctx: backend.ActiveEngine.Context, session_id: transport_mod.SessionId, value: backend.ActiveEngine.Value) ?u64 {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |session| {
                if (session.id == session_id) return state.object_table.retainConsoleChild(ctx, session_id, value);
            }
            return null;
        }

        pub fn sessionCount(state: *InspectorState) usize {
            state.mutex.lock();
            defer state.mutex.unlock();
            return state.sessions.items.len;
        }

        pub fn stateByInstance(instance_id: i32) ?*InspectorState {
            inspector_mutex.lock();
            defer inspector_mutex.unlock();
            const map = states orelse return null;
            return map.get(instance_id);
        }

        pub fn setSessionDebuggerEnabled(state: *InspectorState, session_id: transport_mod.SessionId, enabled: bool) void {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |*s| {
                if (s.id == session_id) {
                    s.debugger_enabled = enabled;
                    return;
                }
            }
        }

        // Replace one live session's requested async parent-stack depth.  The caller must subsequently arrange an owner-thread reconciliation.
        pub fn setSessionAsyncStackDepth(state: *InspectorState, session_id: transport_mod.SessionId, depth: u32) bool {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |*session| {
                if (session.id != session_id) continue;
                session.async_stack_depth = depth;
                markAsyncDepthReconcilePendingLocked(state);
                return true;
            }
            return false;
        }

        // Withdraw one session's async request as part of Debugger.disable. This is intentionally independent of Debugger.enable: CDP permits a depth request before enable, and disable must always remove that request.
        pub fn clearSessionAsyncStackDepth(state: *InspectorState, session_id: transport_mod.SessionId) bool {
            return setSessionAsyncStackDepth(state, session_id, 0);
        }

        // Owner-thread only. Returns the newest aggregate request if a transport thread changed it since the prior reconciliation.
        pub const PendingAsyncDepthReconciliation = struct {
            depth: u32,
            debugger_cooldown: bool,
        };

        pub fn takePendingAsyncStackDepth(state: *InspectorState) ?PendingAsyncDepthReconciliation {
            state.mutex.lock();
            defer state.mutex.unlock();
            if (!state.async_depth_reconcile_pending) return null;
            var depth: u32 = 0;
            for (state.sessions.items) |session| depth = @max(depth, session.async_stack_depth);
            const debugger_cooldown = state.debugger_cooldown_pending;
            state.async_depth_reconcile_pending = false;
            state.debugger_cooldown_pending = false;
            _ = pending_async_depth_reconciliations.fetchSub(1, .acq_rel);
            return .{ .depth = depth, .debugger_cooldown = debugger_cooldown };
        }

        pub fn hasPendingAsyncDepthReconciliation() bool {
            return pending_async_depth_reconciliations.load(.acquire) != 0;
        }

        // True when this InspectorState still needs an owner-thread async-depth reconciliation. Reader-thread Debugger.disable uses this to keep its protocol reply ordered after a pending depth transition.
        pub fn hasPendingAsyncDepthReconciliationForState(state: *InspectorState) bool {
            state.mutex.lock();
            defer state.mutex.unlock();
            return state.async_depth_reconcile_pending;
        }

        // Includes queued and currently executing inspector tasks. A subsequent owner operation must not acknowledge ahead of an earlier CDP task.
        pub fn hasInspectorTasks(state: *InspectorState) bool {
            state.task_mutex.lock();
            defer state.task_mutex.unlock();
            return state.inspector_task_refs != 0;
        }

        // Drop an unapplied request when its InspectorState is being destroyed. The backend teardown has already forced depth zero, so it must not leave the global cold-path fast check permanently nonzero.
        pub fn discardPendingAsyncDepthReconciliation(state: *InspectorState) void {
            state.mutex.lock();
            defer state.mutex.unlock();
            if (!state.async_depth_reconcile_pending) return;
            state.async_depth_reconcile_pending = false;
            state.debugger_cooldown_pending = false;
            _ = pending_async_depth_reconciliations.fetchSub(1, .acq_rel);
        }

        // Requires `state.mutex`.
        pub fn markAsyncDepthReconcilePendingLocked(state: *InspectorState) void {
            if (state.async_depth_reconcile_pending) return;
            state.async_depth_reconcile_pending = true;
            _ = pending_async_depth_reconciliations.fetchAdd(1, .release);
        }

        pub fn hasEnabledDebuggerSession(state: *InspectorState) bool {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |session| {
                if (session.debugger_enabled) return true;
            }
            return false;
        }

        pub fn snapshotDebuggerSessions(state: *InspectorState, out: *std.ArrayList(transport_mod.SessionId)) void {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |s| {
                if (s.debugger_enabled) {
                    out.append(state.allocator, s.id) catch {};
                }
            }
        }

        pub fn configureSessionPerformance(
            state: *InspectorState,
            session_id: transport_mod.SessionId,
            enable: bool,
            requested_time_domain: ?PerformanceTimeDomain,
        ) enum { ok, active_time_domain_conflict, unknown_session } {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |*session| {
                if (session.id != session_id) continue;
                if (enable) {
                    const domain = requested_time_domain orelse session.performance_time_domain;
                    if (session.performance_enabled and domain != session.performance_time_domain) return .active_time_domain_conflict;
                    session.performance_time_domain = domain;
                    session.performance_enabled = true;
                } else {
                    session.performance_enabled = false;
                }
                reconcileExecutionCpuMeasurementOnOwnerLocked(state);
                return .ok;
            }
            return .unknown_session;
        }

        fn reconcileExecutionCpuMeasurementOnOwnerLocked(state: *InspectorState) void {
            var enabled = false;
            for (state.sessions.items) |session| {
                if (session.performance_enabled) {
                    enabled = true;
                    break;
                }
            }
            if (enabled == state.measurement_active) return;
            const ledger = state.execution_cpu_ledger orelse return;
            if (enabled) ledger.enableOnOwner() else ledger.disableOnOwner();
            state.measurement_active = enabled;
        }

        // Transport session removal cannot sample the owner's thread. Publish the logical state now and defer the physical decrement until the active CPU scope has ended.
        fn requestExecutionCpuMeasurementReconciliationLocked(state: *InspectorState) void {
            var enabled = false;
            for (state.sessions.items) |session| {
                if (session.performance_enabled) {
                    enabled = true;
                    break;
                }
            }
            if (enabled == state.measurement_active) return;
            const ledger = state.execution_cpu_ledger orelse return;
            if (!enabled) ledger.requestDisableAtBoundary() else unreachable;
            state.measurement_active = enabled;
        }

        pub fn releaseExecutionCpuMeasurement(state: *InspectorState) void {
            state.mutex.lock();
            const ledger = state.execution_cpu_ledger;
            if (state.measurement_active) {
                (ledger orelse unreachable).requestDisableAtBoundary();
                state.measurement_active = false;
            }
            state.execution_cpu_ledger = null;
            state.mutex.unlock();
            if (ledger) |value| value.release();
        }

        pub fn executionCpuSeconds(state: *const InspectorState) ?f64 {
            const ledger = state.execution_cpu_ledger orelse return null;
            return ledger.seconds();
        }

        // Set the domain while disabled, as required by `Performance.setTimeDomain`.
        pub fn setSessionPerformanceTimeDomain(
            state: *InspectorState,
            session_id: transport_mod.SessionId,
            time_domain: PerformanceTimeDomain,
        ) enum { ok, enabled, unknown_session } {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |*session| {
                if (session.id != session_id) continue;
                if (session.performance_enabled) return .enabled;
                session.performance_time_domain = time_domain;
                return .ok;
            }
            return .unknown_session;
        }

        pub fn sessionPerformance(state: *InspectorState, session_id: transport_mod.SessionId) ?PerformanceSession {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |session| {
                if (session.id == session_id) return .{
                    .enabled = session.performance_enabled,
                    .time_domain = session.performance_time_domain,
                };
            }
            return null;
        }

        // Snapshot of session ids whose Runtime domain is currently enabled.
        pub fn snapshotEnabledSessions(state: *InspectorState, out: *std.ArrayList(transport_mod.SessionId)) void {
            state.mutex.lock();
            defer state.mutex.unlock();
            for (state.sessions.items) |s| {
                if (s.runtime.enabled) {
                    out.append(state.allocator, s.id) catch {};
                }
            }
        }

        // Append one console event and collect sessions that should receive it now. The append and the session snapshot share the state mutex so `Runtime.enable` cannot replay an event that is also sent live, or miss one that is not.
        pub fn bufferConsoleEvent(
            state: *InspectorState,
            json: []const u8,
            ctx: ?backend.ActiveEngine.Context,
            object_ids: []const u64,
            enabled_out: *std.ArrayList(transport_mod.SessionId),
        ) !void {
            const copy = try state.allocator.dupe(u8, json);
            const ids_copy = state.allocator.dupe(u64, object_ids) catch {
                state.allocator.free(copy);
                return error.OutOfMemory;
            };

            state.mutex.lock();
            state.console_entries.ensureTotalCapacity(state.allocator, state.console_entries.items.len + 1) catch {
                state.mutex.unlock();
                state.allocator.free(copy);
                state.allocator.free(ids_copy);
                return error.OutOfMemory;
            };

            const enabled_start = enabled_out.items.len;
            for (state.sessions.items) |*session| {
                if (session.runtime.enabled) {
                    enabled_out.append(state.allocator, session.id) catch {
                        state.mutex.unlock();
                        console_replay.closeFailedSessions(state);
                        if (ctx) |js_ctx| {
                            for (enabled_out.items[enabled_start..]) |granted| {
                                for (object_ids) |id| _ = state.object_table.releaseConsoleLease(js_ctx, granted, id);
                            }
                        }
                        enabled_out.shrinkRetainingCapacity(enabled_start);
                        state.allocator.free(copy);
                        state.allocator.free(ids_copy);
                        return error.OutOfMemory;
                    };
                    state.object_table.grantConsoleLease(session.id, object_ids) catch {
                        _ = enabled_out.pop();
                        state.mutex.unlock();
                        console_replay.closeFailedSessions(state);
                        if (ctx) |js_ctx| {
                            for (enabled_out.items[enabled_start..]) |granted| {
                                for (object_ids) |id| _ = state.object_table.releaseConsoleLease(js_ctx, granted, id);
                            }
                        }
                        enabled_out.shrinkRetainingCapacity(enabled_start);
                        state.allocator.free(copy);
                        state.allocator.free(ids_copy);
                        return error.OutOfMemory;
                    };
                } else if (session.runtime.replaying and !session.runtime.replay_failed) {
                    console_replay.queueEventLocked(state, session, json, object_ids);
                }
            }

            var evicted: ?ConsoleEntry = null;
            const console_pending = state.console_entries.items.len - state.console_entries_head;
            if (console_pending >= console_buffer_cap) {
                evicted = state.console_entries.items[state.console_entries_head];
                state.console_entries_head += 1;
                if (state.console_entries_head == state.console_entries.items.len) {
                    state.console_entries.clearRetainingCapacity();
                    state.console_entries_head = 0;
                }
            }
            state.console_entries.appendAssumeCapacity(.{ .json = copy, .object_ids = ids_copy });
            if (state.console_entries_head >= 32) {
                const pend = state.console_entries.items[state.console_entries_head..];
                var write: usize = 0;
                while (write < pend.len) : (write += 1) {
                    state.console_entries.items[write] = pend[write];
                }
                state.console_entries.shrinkRetainingCapacity(pend.len);
                state.console_entries_head = 0;
            }
            _ = console_entry_live.fetchAdd(1, .monotonic);
            state.mutex.unlock();
            console_replay.closeFailedSessions(state);
            if (evicted) |old| {
                freeConsoleEntry(state, old, ctx);
                _ = console_entry_live.fetchSub(1, .monotonic);
            }
        }

        fn freeConsoleEntry(state: *InspectorState, entry: ConsoleEntry, ctx: ?backend.ActiveEngine.Context) void {
            state.allocator.free(entry.json);
            defer state.allocator.free(entry.object_ids);
            if (ctx) |js_ctx| state.object_table.releaseConsoleCache(js_ctx, entry.object_ids);
        }

        pub const TestCases = if (@import("builtin").is_test) struct {
            pub const CommandQueue = command_queue;
            pub const ConsoleReplay = console_replay;

            // The sweeps below populate every Runtime session state. Console objects are seeded straight into the table, so no engine values are needed; the placeholder context is only ever passed through.
            const oom_ctx: backend.ActiveEngine.Context = @ptrFromInt(0x1000);
            const oom_object_id: u64 = 100;
            const oom_event_json = "oom-console-event";

            const OomProbe = struct {
                closed: usize = 0,

                const vtable: transport_mod.Transport.VTable = .{
                    .start = start,
                    .deinit = deinit,
                    .send_text = sendText,
                    .broadcast_text = broadcastText,
                    .close_session = closeSession,
                };

                fn start(_: *anyopaque, _: ?*anyopaque, _: transport_mod.EventHandler) !void {}
                fn deinit(_: *anyopaque) void {}
                fn sendText(_: *anyopaque, _: transport_mod.SessionId, _: []const u8) bool {
                    return true;
                }
                fn broadcastText(_: *anyopaque, _: []const u8) void {}
                fn closeSession(ctx: *anyopaque, _: transport_mod.SessionId) void {
                    const probe: *OomProbe = @ptrCast(@alignCast(ctx));
                    probe.closed += 1;
                }
            };

            fn oomState(allocator: std.mem.Allocator, transport: *transport_mod.Transport) InspectorState {
                return .{
                    .instance_id = -1,
                    .allocator = allocator,
                    .transport = transport,
                    .title = &.{},
                    .url = &.{},
                    .target_id = &.{},
                    .sessions = .empty,
                    .object_table = ObjectTable.init(allocator),
                };
            }

            fn deinitOomState(state: *InspectorState) void {
                for (state.sessions.items) |*session| console_replay.deinitQueue(state, session);
                state.sessions.deinit(state.allocator);
                state.object_table.deinit(null);
                deinitConsoleBuffer(state);
                state.deinitSynchronization();
            }

            fn seedConsoleObjects(state: *InspectorState, count: usize) !void {
                for (0..count) |i| {
                    try state.object_table.console_objects.put(oom_object_id + i, {});
                    try state.object_table.console_cache.put(oom_object_id + i, {});
                }
            }

            const OomSessionMode = enum { idle, enabled, replaying };

            fn addOomSession(state: *InspectorState, id: transport_mod.SessionId, mode: OomSessionMode) !void {
                if (!addSession(state, id)) return error.OutOfMemory;
                const session = &state.sessions.items[state.sessions.items.len - 1];
                switch (mode) {
                    .idle => {},
                    .enabled => session.runtime.enabled = true,
                    .replaying => session.runtime.replaying = true,
                }
            }

            // Buffer `events` console events, each owning two seeded objects, while no session reacts to them.
            fn bufferOomEvents(state: *InspectorState, events: usize) !void {
                var enabled: std.ArrayList(transport_mod.SessionId) = .empty;
                defer enabled.deinit(state.allocator);
                for (0..events) |i| {
                    var ids: [oom_ids_per_event]u64 = undefined;
                    for (&ids, 0..) |*id, k| id.* = oom_object_id + oom_ids_per_event * i + k;
                    try bufferConsoleEvent(state, oom_event_json, oom_ctx, &ids, &enabled);
                }
            }

            // Seeded console objects have no engine value, so `getForSession` cannot see them; read the lease sets with the same closed-session rule.
            fn hasLease(state: *InspectorState, session_id: transport_mod.SessionId, id: u64) bool {
                const leases = state.object_table.console_leases.getPtr(session_id) orelse return false;
                return !leases.closed and leases.ids.contains(id);
            }

            fn expectNoSessionLeases(state: *InspectorState, session_id: transport_mod.SessionId, object_count: usize) !void {
                for (0..object_count) |i| {
                    try std.testing.expect(!hasLease(state, session_id, oom_object_id + i));
                }
            }

            const ConsoleOomHits = struct {
                runs: usize = 0,
                completed: usize = 0,
                out_of_memory: usize = 0,
                replay_failed: usize = 0,
                grants_rolled_back: usize = 0,
            };

            fn exerciseBufferConsoleEvent(allocator: std.mem.Allocator, hits: *ConsoleOomHits) !void {
                const testing = std.testing;
                hits.runs += 1;
                var probe = OomProbe{};
                var transport = transport_mod.Transport{ .ctx = &probe, .vtable = &OomProbe.vtable };
                var state = oomState(allocator, &transport);
                defer deinitOomState(&state);
                const object_ids = [_]u64{ oom_object_id, oom_object_id + 1 };
                try seedConsoleObjects(&state, object_ids.len);
                try addOomSession(&state, 1, .enabled);
                try addOomSession(&state, 2, .replaying);
                try addOomSession(&state, 3, .enabled);
                var enabled: std.ArrayList(transport_mod.SessionId) = .empty;
                defer enabled.deinit(allocator);

                const replaying = &state.sessions.items[1];
                bufferConsoleEvent(&state, oom_event_json, oom_ctx, &object_ids, &enabled) catch |err| {
                    hits.out_of_memory += 1;
                    try testing.expectEqual(@as(usize, 0), enabled.items.len);
                    try testing.expectEqual(@as(usize, 0), state.console_entries.items.len);
                    try expectNoSessionLeases(&state, 1, object_ids.len);
                    try expectNoSessionLeases(&state, 3, object_ids.len);
                    // Session 3 failing its grant after session 1 succeeded must hand session 1's leases back.
                    if (state.object_table.console_leases.get(1)) |first| {
                        if (first.ids.count() == 0 and !state.object_table.console_leases.contains(3)) hits.grants_rolled_back += 1;
                    }
                    // The replaying session either keeps a fully accounted event or was failed with nothing left queued.
                    var queued_bytes: usize = 0;
                    for (replaying.runtime.queue.items) |entry| queued_bytes += entry.len;
                    try testing.expectEqual(queued_bytes, state.runtime_delivery.bytes);
                    if (probe.closed > 0 or replaying.runtime.replay_failed) {
                        hits.replay_failed += 1;
                        try testing.expectEqual(@as(usize, 1), probe.closed);
                        try testing.expect(!replaying.runtime.replay_failed);
                        try testing.expectEqual(@as(usize, 0), replaying.runtime.queue.items.len);
                        try testing.expect(!replaying.runtime.replaying);
                        try expectNoSessionLeases(&state, 2, object_ids.len);
                    }
                    return err;
                };

                hits.completed += 1;
                try testing.expectEqual(@as(usize, 0), probe.closed);
                try testing.expectEqualSlices(transport_mod.SessionId, &.{ 1, 3 }, enabled.items);
                try testing.expectEqual(@as(usize, 1), state.console_entries.items.len);
                try testing.expectEqual(@as(usize, 1), replaying.runtime.queue.items.len);
                try testing.expectEqual(oom_event_json.len, state.runtime_delivery.bytes);
                for (1..4) |session_id| {
                    for (object_ids) |id| try testing.expect(hasLease(&state, @intCast(session_id), id));
                }
            }

            pub fn consoleBufferReleasesEveryPartialAllocationFailure() !void {
                const testing = std.testing;
                var hits = ConsoleOomHits{};
                try testing.checkAllAllocationFailures(testing.allocator, exerciseBufferConsoleEvent, .{&hits});
                // Every branch must have been reached; a sweep that only fails the first two allocations proves nothing.
                try testing.expect(hits.runs > 12);
                try testing.expect(hits.completed >= 1);
                try testing.expect(hits.out_of_memory >= 8);
                try testing.expect(hits.replay_failed >= 1);
                try testing.expect(hits.grants_rolled_back >= 1);
            }

            const ReplayOomHits = struct {
                runs: usize = 0,
                completed: usize = 0,
                failed_before_grant: usize = 0,
                failed_after_partial_grant: usize = 0,
            };

            // Enough objects per event that the replay's lease set has to grow while earlier events are already leased.
            const oom_buffered_events = 3;
            const oom_ids_per_event = 4;
            const oom_replay_object_count = oom_buffered_events * oom_ids_per_event;

            fn expectReplayFailureIsolated(state: *InspectorState, hits: *ReplayOomHits) !void {
                const testing = std.testing;
                const session = &state.sessions.items[0];
                try testing.expect(!session.runtime.enabled);
                try testing.expect(!session.runtime.enabling);
                try testing.expect(!session.runtime.replaying);
                try testing.expectEqual(@as(usize, 0), state.runtime_delivery.bytes);
                try expectNoSessionLeases(state, 1, oom_replay_object_count);
                if (state.object_table.console_leases.getPtr(1)) |leases| {
                    // Leases granted for earlier events stay quarantined until the owner drains the closed session.
                    try testing.expect(leases.closed);
                    if (leases.ids.count() != 0) hits.failed_after_partial_grant += 1 else hits.failed_before_grant += 1;
                } else {
                    hits.failed_before_grant += 1;
                }
            }

            fn exerciseBeginReplay(allocator: std.mem.Allocator, hits: *ReplayOomHits) !void {
                const testing = std.testing;
                hits.runs += 1;
                var probe = OomProbe{};
                var transport = transport_mod.Transport{ .ctx = &probe, .vtable = &OomProbe.vtable };
                var state = oomState(allocator, &transport);
                defer deinitOomState(&state);
                try seedConsoleObjects(&state, oom_replay_object_count);
                try addOomSession(&state, 1, .idle);
                try bufferOomEvents(&state, oom_buffered_events);
                try testing.expect(console_replay.beginEnable(&state, 1));

                const buffered = console_replay.beginReplay(&state, 1);
                if (buffered.failed) {
                    try testing.expect(!buffered.owned);
                    try testing.expect(state.sessions.items[0].runtime.replay_failed);
                    try expectReplayFailureIsolated(&state, hits);
                    state.object_table.drainClosedConsoleSessions(oom_ctx);
                    return error.OutOfMemory;
                }
                defer console_replay.freeBuffered(&state, buffered);
                hits.completed += 1;
                try testing.expect(buffered.started and buffered.owned);
                try testing.expectEqual(@as(usize, oom_buffered_events), buffered.entries.len);
                try testing.expectEqual(oom_buffered_events * oom_event_json.len, buffered.accounted_bytes);
                try testing.expect(state.sessions.items[0].runtime.replaying);
                try expectSessionLeases(&state, 1, oom_replay_object_count);
            }

            fn expectSessionLeases(state: *InspectorState, session_id: transport_mod.SessionId, object_count: usize) !void {
                for (0..object_count) |i| {
                    try std.testing.expect(hasLease(state, session_id, oom_object_id + i));
                }
            }

            pub fn consoleReplaySnapshotReleasesEveryPartialAllocationFailure() !void {
                const testing = std.testing;
                var hits = ReplayOomHits{};
                try testing.checkAllAllocationFailures(testing.allocator, exerciseBeginReplay, .{&hits});
                try testing.expect(hits.runs > 12);
                try testing.expect(hits.completed >= 1);
                try testing.expect(hits.failed_before_grant >= 1);
                try testing.expect(hits.failed_after_partial_grant >= 1);
            }

            fn exerciseEnableRuntimeAndCopyConsole(allocator: std.mem.Allocator, hits: *ReplayOomHits) !void {
                const testing = std.testing;
                hits.runs += 1;
                var probe = OomProbe{};
                var transport = transport_mod.Transport{ .ctx = &probe, .vtable = &OomProbe.vtable };
                var state = oomState(allocator, &transport);
                defer deinitOomState(&state);
                try seedConsoleObjects(&state, oom_replay_object_count);
                try addOomSession(&state, 1, .idle);
                try bufferOomEvents(&state, oom_buffered_events);

                const buffered = enableRuntimeAndCopyConsole(&state, 1);
                if (buffered.failed) {
                    try testing.expect(!buffered.owned);
                    try expectReplayFailureIsolated(&state, hits);
                    state.object_table.drainClosedConsoleSessions(oom_ctx);
                    return error.OutOfMemory;
                }
                defer freeBufferedConsole(&state, buffered);
                hits.completed += 1;
                try testing.expect(buffered.owned);
                try testing.expectEqual(@as(usize, oom_buffered_events), buffered.entries.len);
                try testing.expect(state.sessions.items[0].runtime.enabled);
                try expectSessionLeases(&state, 1, oom_replay_object_count);
            }

            pub fn enableRuntimeCopyReleasesEveryPartialAllocationFailure() !void {
                const testing = std.testing;
                var hits = ReplayOomHits{};
                try testing.checkAllAllocationFailures(testing.allocator, exerciseEnableRuntimeAndCopyConsole, .{&hits});
                try testing.expect(hits.runs > 12);
                try testing.expect(hits.completed >= 1);
                try testing.expect(hits.failed_before_grant >= 1);
                try testing.expect(hits.failed_after_partial_grant >= 1);
            }

            const CommandOomHits = struct { runs: usize = 0, completed: usize = 0, out_of_memory: usize = 0 };

            fn exerciseCommandAdmit(allocator: std.mem.Allocator, hits: *CommandOomHits) !void {
                const testing = std.testing;
                hits.runs += 1;
                var queue = command_queue.Queue{};
                defer command_queue.deinit(&queue, allocator);
                // The first message takes the drain slot without copying anything.
                try testing.expect(try command_queue.admit(&queue, allocator, 7, "active"));
                const drains = command_queue.admit(&queue, allocator, 7, "queued") catch |err| {
                    hits.out_of_memory += 1;
                    try testing.expectEqual(@as(usize, 0), queue.messages.items.len);
                    try testing.expectEqual(@as(usize, 0), queue.bytes);
                    return err;
                };
                hits.completed += 1;
                try testing.expect(!drains);
                try testing.expectEqual(@as(usize, 1), queue.messages.items.len);
                try testing.expectEqual(@as(usize, "queued".len), queue.bytes);
            }

            pub fn commandQueueAdmitReleasesEveryPartialAllocationFailure() !void {
                const testing = std.testing;
                var hits = CommandOomHits{};
                try testing.checkAllAllocationFailures(testing.allocator, exerciseCommandAdmit, .{&hits});
                try testing.expect(hits.runs >= 3);
                try testing.expect(hits.completed >= 1);
                try testing.expect(hits.out_of_memory >= 2);
            }

            pub fn closedSessionRejectsLateConsoleChildren() !void {
                if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return;
                const testing = std.testing;
                const engine = Host.engine;
                const instance_id: i32 = 61_801;
                const session_id: transport_mod.SessionId = 703;
                try testing.expect(engine.create(instance_id, .{}));
                defer engine.destroy(instance_id);
                const ctx = engine.getContext(instance_id).?;
                const value = backend.ActiveEngine.getGlobalObject(ctx);
                defer backend.ActiveEngine.freeValue(ctx, value);

                var state = InspectorState{
                    .instance_id = instance_id,
                    .allocator = testing.allocator,
                    .transport = undefined,
                    .title = &.{},
                    .url = &.{},
                    .target_id = &.{},
                    .sessions = .empty,
                    .object_table = ObjectTable.init(testing.allocator),
                };
                defer state.sessions.deinit(testing.allocator);
                defer state.deinitSynchronization();
                defer state.object_table.deinit(ctx);
                try testing.expect(addSession(&state, session_id));
                const retained_id = retainConsoleChildForLiveSession(&state, ctx, session_id, value).?;
                try testing.expect(removeSession(&state, session_id));
                state.object_table.markConsoleSessionClosed(session_id);
                state.object_table.drainClosedConsoleSessions(ctx);
                try testing.expect(state.object_table.get(retained_id) == null);
                const entries_before_late_child = state.object_table.entries.count();
                try testing.expect(retainConsoleChildForLiveSession(&state, ctx, session_id, value) == null);
                try testing.expectEqual(entries_before_late_child, state.object_table.entries.count());
            }

            pub fn replayLeaseFailureClosesOnlyFailedSession() !void {
                if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return;
                const testing = std.testing;
                const engine = Host.engine;
                const instance_id: i32 = 61_802;
                const failed_session: transport_mod.SessionId = 704;
                const healthy_session: transport_mod.SessionId = 705;
                try testing.expect(engine.create(instance_id, .{}));
                defer engine.destroy(instance_id);
                const ctx = engine.getContext(instance_id).?;
                const value = backend.ActiveEngine.getGlobalObject(ctx);
                defer backend.ActiveEngine.freeValue(ctx, value);

                var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize), .resize_fail_index = std.math.maxInt(usize) });
                var state = InspectorState{
                    .instance_id = instance_id,
                    .allocator = failing.allocator(),
                    .transport = undefined,
                    .title = &.{},
                    .url = &.{},
                    .target_id = &.{},
                    .sessions = .empty,
                    .object_table = ObjectTable.init(failing.allocator()),
                };
                defer state.sessions.deinit(failing.allocator());
                defer state.deinitSynchronization();
                defer state.object_table.deinit(ctx);
                defer deinitConsoleBuffer(&state);
                try testing.expect(addSession(&state, failed_session));
                try testing.expect(addSession(&state, healthy_session));
                const object_id = state.object_table.retainConsole(ctx, value, null).?;
                try state.object_table.grantConsoleLease(failed_session, &.{});
                var enabled: std.ArrayList(transport_mod.SessionId) = .empty;
                defer enabled.deinit(failing.allocator());
                try bufferConsoleEvent(&state, "replay-grant", ctx, &.{object_id}, &enabled);

                failing.fail_index = failing.alloc_index + 2;
                const replay = enableRuntimeAndCopyConsole(&state, failed_session);
                try testing.expect(replay.failed);
                try testing.expect(failing.has_induced_failure);
                try testing.expect(state.object_table.getForSession(failed_session, object_id) == null);

                failing.fail_index = std.math.maxInt(usize);
                failing.resize_fail_index = std.math.maxInt(usize);
                console_replay.setEnabled(&state, healthy_session, true);
                try bufferConsoleEvent(&state, "healthy-live", ctx, &.{object_id}, &enabled);
                try testing.expectEqual(healthy_session, enabled.pop().?);
                state.object_table.drainClosedConsoleSessions(ctx);
                try testing.expect(!state.object_table.console_leases.contains(failed_session));
                try testing.expect(state.object_table.getForSession(healthy_session, object_id) != null);
            }

            const lifecycle_test = struct {
                var task_started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
                var release_task: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
                var waiter_started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
                var waiter_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

                fn heldTask(ctx: ?*anyopaque) void {
                    const state: *InspectorState = @ptrCast(@alignCast(ctx.?));
                    task_started.store(true, .seq_cst);
                    while (!release_task.load(.seq_cst)) std.Thread.yield() catch {};
                    std.mem.doNotOptimizeAway(state.instance_id);
                }

                fn tick(instance_id: i32) void {
                    _ = dispatch.tickInstance(instance_id);
                }

                fn wait(state: *InspectorState) void {
                    waiter_started.store(true, .seq_cst);
                    waitForTasks(state);
                    waiter_done.store(true, .seq_cst);
                }
            };

            pub fn destroyWaitsWhileTransportStartupOwnsRegisteredState() !void {
                const testing = std.testing;
                const instance_id: i32 = 61_772;
                var state = InspectorState{
                    .instance_id = instance_id,
                    .allocator = testing.allocator,
                    .transport = undefined,
                    .title = &.{},
                    .url = &.{},
                    .target_id = &.{},
                    .sessions = .empty,
                    .object_table = ObjectTable.init(testing.allocator),
                };
                defer state.sessions.deinit(testing.allocator);
                defer state.deinitSynchronization();
                defer state.object_table.deinit(null);
                try testing.expect(reserveStart(instance_id));
                try testing.expect(registerReservedStart(instance_id, &state));
                defer {
                    _ = removeStateByPtr(&state);
                    cancelStartReservation(instance_id);
                }

                switch (claimDestroy(instance_id)) {
                    .wait => {},
                    else => return error.DestroyClaimedStateBeforeTransportStartupFinished,
                }
                try testing.expect(activateReservedStart(instance_id, &state));
                switch (claimDestroy(instance_id)) {
                    .close => |claimed| try testing.expect(claimed == &state),
                    else => return error.DestroyDidNotClaimInspectorAfterStartupFinished,
                }
            }

            pub fn destroyWaitsForStartReservationBeforeRegistration() !void {
                const testing = std.testing;
                const instance_id: i32 = 61_771;
                try testing.expect(reserveStart(instance_id));
                defer cancelStartReservation(instance_id);
                switch (claimDestroy(instance_id)) {
                    .wait => {},
                    else => return error.DestroyMissedInspectorStartReservation,
                }
            }

            pub fn stateShutdownWaitsForInFlightCallbackLease() !void {
                const testing = std.testing;
                const engine = Host.engine;
                const instance_id: i32 = 61_774;
                try testing.expect(engine.create(instance_id, .{}));
                defer engine.destroy(instance_id);
                var state = InspectorState{
                    .instance_id = instance_id,
                    .allocator = testing.allocator,
                    .transport = undefined,
                    .title = &.{},
                    .url = &.{},
                    .target_id = &.{},
                    .sessions = .empty,
                    .object_table = ObjectTable.init(testing.allocator),
                };
                defer state.sessions.deinit(testing.allocator);
                defer state.deinitSynchronization();
                defer state.object_table.deinit(null);

                try testing.expect(tryAcquireStateLease(&state));
                try testing.expect(!hasInspectorTasks(&state));
                beginClosing(&state);
                lifecycle_test.waiter_started.store(false, .seq_cst);
                lifecycle_test.waiter_done.store(false, .seq_cst);
                const waiter = try std.Thread.spawn(.{}, lifecycle_test.wait, .{&state});
                try testing.expect(lifecycle_test.waiter_started.load(.seq_cst) or spinLifecycleUntil(&lifecycle_test.waiter_started));
                try testing.expect(!spinLifecycleUntil(&lifecycle_test.waiter_done));
                releaseStateLease(&state);
                waiter.join();
                try testing.expect(lifecycle_test.waiter_done.load(.seq_cst));
            }

            fn spinLifecycleUntil(flag: *const std.atomic.Value(bool)) bool {
                for (0..1_000_000) |_| {
                    if (flag.load(.seq_cst)) return true;
                    std.Thread.yield() catch {};
                }
                return flag.load(.seq_cst);
            }

            pub fn stateShutdownWaitsForTaskAlreadyRemovedFromQueue() !void {
                const testing = std.testing;
                const engine = Host.engine;
                const instance_id: i32 = 61_773;
                try testing.expect(engine.create(instance_id, .{}));
                defer engine.destroy(instance_id);
                defer dispatch.releaseAllTasksForInstance(instance_id);

                var state = InspectorState{
                    .instance_id = instance_id,
                    .allocator = testing.allocator,
                    .transport = undefined,
                    .title = &.{},
                    .url = &.{},
                    .target_id = &.{},
                    .sessions = .empty,
                    .object_table = ObjectTable.init(testing.allocator),
                };
                defer state.sessions.deinit(testing.allocator);
                defer state.deinitSynchronization();
                defer state.object_table.deinit(null);
                lifecycle_test.task_started.store(false, .seq_cst);
                lifecycle_test.release_task.store(false, .seq_cst);
                lifecycle_test.waiter_started.store(false, .seq_cst);
                lifecycle_test.waiter_done.store(false, .seq_cst);

                try testing.expect(postInspectorTask(&state, .{
                    .ctx = &state,
                    .run = lifecycle_test.heldTask,
                }));
                try testing.expect(hasInspectorTasks(&state));
                const tick_thread = try std.Thread.spawn(.{}, lifecycle_test.tick, .{instance_id});
                var tick_joined = false;
                var waiter: ?std.Thread = null;
                defer {
                    lifecycle_test.release_task.store(true, .seq_cst);
                    if (!tick_joined) tick_thread.join();
                    if (waiter) |thread| thread.join();
                }
                while (!lifecycle_test.task_started.load(.seq_cst)) std.Thread.yield() catch {};
                try testing.expect(hasInspectorTasks(&state));

                beginClosing(&state);
                dispatch.releaseAllTasksForInstance(instance_id);
                waiter = try std.Thread.spawn(.{}, lifecycle_test.wait, .{&state});
                while (!lifecycle_test.waiter_started.load(.seq_cst)) std.Thread.yield() catch {};
                try testing.expect(!lifecycle_test.waiter_done.load(.seq_cst));

                lifecycle_test.release_task.store(true, .seq_cst);
                tick_thread.join();
                tick_joined = true;
                waiter.?.join();
                waiter = null;
                try testing.expect(lifecycle_test.waiter_done.load(.seq_cst));
                try testing.expectEqual(@as(usize, 0), state.task_refs);
                try testing.expect(!hasInspectorTasks(&state));
            }

            pub fn taskCountRollsBackFailedPostsAndCanceledTasks() !void {
                const testing = std.testing;
                const engine = Host.engine;
                const instance_id: i32 = 61_775;
                try testing.expect(engine.create(instance_id, .{}));
                defer engine.destroy(instance_id);
                defer dispatch.releaseAllTasksForInstance(instance_id);

                var state = InspectorState{
                    .instance_id = instance_id,
                    .allocator = testing.allocator,
                    .transport = undefined,
                    .title = &.{},
                    .url = &.{},
                    .target_id = &.{},
                    .sessions = .empty,
                    .object_table = ObjectTable.init(testing.allocator),
                };
                defer state.sessions.deinit(testing.allocator);
                defer state.deinitSynchronization();
                defer state.object_table.deinit(null);

                dispatch.failNextQueueAllocationForTesting();
                try testing.expect(!postInspectorTask(&state, .{
                    .ctx = &state,
                    .run = lifecycle_test.heldTask,
                }));
                try testing.expectEqual(@as(usize, 0), state.task_refs);
                try testing.expect(!hasInspectorTasks(&state));

                dispatch.failNextQueueAllocationForTesting();
                try testing.expect(!postInspectorBoundaryTask(&state, .{
                    .ctx = &state,
                    .run = lifecycle_test.heldTask,
                }));
                try testing.expectEqual(@as(usize, 0), state.task_refs);
                try testing.expect(!hasInspectorTasks(&state));

                try testing.expect(postInspectorBoundaryTask(&state, .{
                    .ctx = &state,
                    .run = lifecycle_test.heldTask,
                }));
                try testing.expect(hasInspectorTasks(&state));
                dispatch.releaseAllTasksForInstance(instance_id);
                try testing.expectEqual(@as(usize, 0), state.task_refs);
                try testing.expect(!hasInspectorTasks(&state));
            }

            pub fn performanceMeasurementTracksEffectiveSessionsAndTeardown() !void {
                const testing = std.testing;
                const ledger = Host.execution_cpu.Ledger.create(testing.allocator) orelse return error.OutOfMemory;
                defer ledger.close();
                try testing.expect(ledger.retain());
                var state = InspectorState{
                    .instance_id = 61_773,
                    .allocator = testing.allocator,
                    .transport = undefined,
                    .title = &.{},
                    .url = &.{},
                    .target_id = &.{},
                    .sessions = .empty,
                    .execution_cpu_ledger = ledger,
                    .object_table = ObjectTable.init(testing.allocator),
                };
                defer {
                    releaseExecutionCpuMeasurement(&state);
                    state.sessions.deinit(testing.allocator);
                    state.object_table.deinit(null);
                    state.deinitSynchronization();
                }
                try testing.expect(addSession(&state, 1));
                try testing.expect(addSession(&state, 2));
                try testing.expectEqual(@as(usize, 0), ledger.measurement_users.load(.acquire));
                try testing.expectEqual(.ok, configureSessionPerformance(&state, 1, true, null));
                try testing.expectEqual(@as(usize, 1), ledger.measurement_users.load(.acquire));
                try testing.expectEqual(.ok, configureSessionPerformance(&state, 1, true, null));
                try testing.expectEqual(@as(usize, 1), ledger.measurement_users.load(.acquire));
                try testing.expectEqual(.ok, configureSessionPerformance(&state, 2, true, null));
                try testing.expectEqual(@as(usize, 1), ledger.measurement_users.load(.acquire));
                try testing.expect(removeSession(&state, 1));
                try testing.expectEqual(@as(usize, 1), ledger.measurement_users.load(.acquire));
                try testing.expect(removeSession(&state, 2));
                try testing.expectEqual(@as(usize, 1), ledger.measurement_users.load(.acquire));
                ledger.applyPendingDisablesOnOwner();
                try testing.expectEqual(@as(usize, 0), ledger.measurement_users.load(.acquire));
            }
        } else struct {};

        // Mark `session_id` Runtime-enabled and copy the current console buffer. Copying happens under the same lock as the flag update.
        pub fn enableRuntimeAndCopyConsole(
            state: *InspectorState,
            session_id: transport_mod.SessionId,
        ) BufferedConsole {
            state.mutex.lock();
            defer state.mutex.unlock();
            var found_session = false;
            for (state.sessions.items) |*s| {
                if (s.id == session_id) {
                    s.runtime.enabled = true;
                    found_session = true;
                    break;
                }
            }
            if (!found_session) return .{};
            const pending = state.console_entries.items[state.console_entries_head..];
            const n = pending.len;
            if (n == 0) return .{};
            const out = state.allocator.alloc([]u8, n) catch return failEnableCopyLocked(state, session_id);
            var filled: usize = 0;
            for (pending) |entry| {
                const dup = state.allocator.dupe(u8, entry.json) catch {
                    for (out[0..filled]) |e| state.allocator.free(e);
                    state.allocator.free(out);
                    return failEnableCopyLocked(state, session_id);
                };
                out[filled] = dup;
                filled += 1;
            }
            for (pending) |entry| {
                state.object_table.grantConsoleLease(session_id, entry.object_ids) catch {
                    for (out) |entry_copy| state.allocator.free(entry_copy);
                    state.allocator.free(out);
                    return failEnableCopyLocked(state, session_id);
                };
            }
            return .{ .entries = out, .owned = true };
        }

        // Called under state.mutex. A copy that cannot be completed must not leave the session enabled without its replay.
        fn failEnableCopyLocked(state: *InspectorState, session_id: transport_mod.SessionId) BufferedConsole {
            for (state.sessions.items) |*session| {
                if (session.id == session_id) {
                    session.runtime.enabled = false;
                    break;
                }
            }
            state.object_table.markConsoleSessionClosed(session_id);
            return .{ .failed = true };
        }

        pub fn freeBufferedConsole(state: *InspectorState, buffered: BufferedConsole) void {
            console_replay.freeBuffered(state, buffered);
        }

        // Drop every buffered console event. `Runtime.discardConsoleEntries` calls this.
        pub fn clearConsoleEntries(state: *InspectorState, ctx: backend.ActiveEngine.Context) void {
            state.mutex.lock();
            var entries = state.console_entries;
            const head = state.console_entries_head;
            state.console_entries = .empty;
            state.console_entries_head = 0;
            state.mutex.unlock();
            const pending = entries.items[head..];
            const n = pending.len;
            for (pending) |entry| {
                state.allocator.free(entry.json);
                state.allocator.free(entry.object_ids);
            }
            state.object_table.discardConsole(ctx);
            entries.deinit(state.allocator);
            if (n != 0) _ = console_entry_live.fetchSub(n, .monotonic);
        }

        pub fn deinitConsoleBuffer(state: *InspectorState) void {
            state.mutex.lock();
            var entries = state.console_entries;
            const head = state.console_entries_head;
            state.console_entries = .empty;
            state.console_entries_head = 0;
            state.mutex.unlock();
            const pending = entries.items[head..];
            const n = pending.len;
            for (pending) |entry| {
                state.allocator.free(entry.json);
                state.allocator.free(entry.object_ids);
            }
            entries.deinit(state.allocator);
            if (n != 0) _ = console_entry_live.fetchSub(n, .monotonic);
        }
    };
}
