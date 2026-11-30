//! Thread-safe global registry of engine instances.
//!
//! Design: The global Mutex protects only the HashMap. All accessors either:
//! - getPtrs(): copy raw pointers out and release the lock (does not refuse teardown)
//! - beginControlPlane(): lease ptrs while refusing teardown_pending; destroy waits
//! - beginLifecycleControlPlane(): same lease, admitted after teardown so stop/destroy can still trigger Hermes interrupts; destroyRuntime still waits on active_control_ops
//! - withInstance(): hold the lock for a short closure (no JS callbacks inside)

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("zev");
const backend = @import("../backend.zig");
const types = @import("../types.zig");
const timers = @import("timers.zig");
const event_loop = @import("js_event_loop");

const ActiveEngine = backend.ActiveEngine;

/// Intrusive bookkeeping cell for Global/Weak references so engine.destroy can force-reset live references before the JS runtime is freed. The entry itself is heap-allocated; the owning Global/Weak holds a pointer to it so it can unlink on reset.
pub const RefEntry = struct {
    next: ?*RefEntry = null,
    prev: ?*RefEntry = null,
    /// Called by engine.destroy to release the retained JS value (if any) BEFORE the context is freed. The entry is already unlinked from the bookkeeping list by the caller, so implementations must not touch the list — they only need to freeValue/mark the cell released.
    reset_fn: *const fn (entry: *RefEntry) void,
    free_fn: *const fn (entry: *RefEntry) void,
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(RefEntryState.linked)),
};

pub const RefEntryState = enum(u8) { linked, releasing, released, abandoned, releasing_abandoned, freed };

/// Per-engine intrusive list of live Global/Weak references. Mutex-protected because Global.reset may be invoked from a finalizer or another thread during teardown.
pub const RefBookkeeping = struct {
    head: ?*RefEntry = null,
    mutex: sync.Mutex = .{},
    wake: sync.Condition = .init,
    active_ops: usize = 0,
    owner_thread_active_ops: usize = 0,
    admission_closed: bool = false,
};

pub const EngineHandles = union(enum) {
    /// Pack primary — typed ActiveEngine handles used by the monomorphic shared layers.
    mono: struct {
        runtime: ActiveEngine.Runtime,
        ctx: ActiveEngine.Context,
    },
    /// Non-primary packed backend — erased pointers; lifecycle via `backend_dispatch`.
    packed_alt: struct {
        tag: backend.BackendType,
        runtime_addr: usize,
        ctx_addr: usize,
    },
};

pub const GcSubmissionState = @import("gc_submission_state.zig").GcSubmissionState;

pub const EngineInstance = struct {
    /// Called after registry removal and all admitted users have drained.
    pub fn deinitSynchronization(self: *EngineInstance) void {
        self.dispatch_wake.deinit();
        self.dispatch_mutex.deinit();
        self.native_task_queue.mutex.deinit();
        self.task_mutex.deinit();
        self.ref_bookkeeping.wake.deinit();
        self.ref_bookkeeping.mutex.deinit();
    }

    pub fn backendTag(self: *const EngineInstance) backend.BackendType {
        return switch (self.engine_handles) {
            .mono => backend.active_backend,
            .packed_alt => |a| a.tag,
        };
    }

    pub fn isPrimaryBackend(self: *const EngineInstance) bool {
        return self.engine_handles == .mono;
    }

    pub fn monoCtx(self: *const EngineInstance) ?ActiveEngine.Context {
        return switch (self.engine_handles) {
            .mono => |m| m.ctx,
            .packed_alt => null,
        };
    }

    pub fn monoRuntime(self: *const EngineInstance) ?ActiveEngine.Runtime {
        return switch (self.engine_handles) {
            .mono => |m| m.runtime,
            .packed_alt => null,
        };
    }

    allocator: std.mem.Allocator,
    instance_id: i32,
    /// Changes on every successful publication, including when an id is reused. Asynchronous producers must capture this with `dispatch.captureInstanceToken` before starting work and use it when posting the result.
    generation: u64 = 0,
    resources: *@import("resource_limits.zig").Budget,
    execution_cpu: ?*@import("execution_cpu.zig").Ledger = null,
    engine_handles: EngineHandles,
    loop: *event_loop.Driver,
    timers: timers.TimerRegistry,
    task_queue: TaskQueue = .{},
    task_mutex: sync.Mutex = .{},
    task_admission_closed: bool = false,
    native_task_queue: @import("dispatch.zig").NativeTaskQueue = .{},
    /// Blocks new work before destruction can detach engine-thread state.
    teardown_pending: bool = false,
    teardown_generation: u64 = 0,
    teardown_owner_claimed: bool = false,
    teardown_claimed: bool = false,
    dispatch_mutex: sync.Mutex = .{},
    dispatch_wake: sync.Condition = .init,
    active_dispatch_tasks: usize = 0,
    /// In-flight cross-thread control-plane ops (suspend/resume/stop/is_suspended). Destroy waits before freeing the Driver.
    active_control_ops: usize = 0,
    /// Nested host callbacks currently executing inside the VM. Guarded by dispatch_mutex.
    host_callback_depth: u32 = 0,
    /// OS thread that created the JS runtime/context. Escargot Context is affine to this thread: `delete ctx` on another thread SIGSEGVs even after threadEnter.
    js_owner_tid: std.Thread.Id = undefined,
    js_owner_incarnation: u64 = 0,
    owner_destroy_requested: bool = false,
    owner_destroy_draining: bool = false,
    error_observer: ?types.ErrorObserver = null,
    error_observer_userdata: ?*anyopaque = null,
    /// Set only after owner (or destroyer) JS teardown has returned, not when cleanup is merely claimed.
    ///
    /// Together with `js_teardown_in_progress` this is the wait handshake: destroyers may not `allocator.destroy` the instance until cleanup finishes. This is also the anti-double-free claim after the wait.
    js_teardown_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Touched only under `dispatch_mutex`. Set before the owner drops the mutex to run `releaseJsResources`, and cleared after that call returns (and after `js_teardown_done` is published).
    ///
    /// `waitForControlOps` waits on this as well as `active_control_ops`, so a destroyer that enters wait after the last lease hits zero still cannot proceed during owner cleanup.
    js_teardown_in_progress: bool = false,
    js_teardown_cleanup_active: bool = false,
    /// Coalesces concurrent cross-thread post_gc requests before the scheduled run executes.
    gc_state: std.atomic.Value(GcSubmissionState) = std.atomic.Value(GcSubmissionState).init(.idle),
    // Extension points for host apps
    log_handler: ?types.LogHandler = null,
    log_user_data: ?*anyopaque = null,
    event_handler: ?types.EngineEventHandler = null,
    event_user_data: ?*anyopaque = null,
    /// Bookkeeping list for live Global(T) / Weak(T) references.
    ref_bookkeeping: RefBookkeeping = .{},
};

const TaskQueue = @import("task_queue.zig").TaskQueue;

const InstanceMap = std.AutoHashMap(i32, *EngineInstance);

pub var instances: InstanceMap = InstanceMap.init(std.heap.c_allocator);
pub var mutex: sync.Mutex = .{};
var next_generation: u64 = 1;
var next_owner_incarnation: u64 = 1;
threadlocal var owner_incarnation: u64 = 0;
const ref_admission = @import("ref_admission.zig");
pub const RefLease = ref_admission.RefLease;
pub const beginRefOp = ref_admission.beginRefOp;
pub const waitForRefOps = ref_admission.waitForRefOps;
pub const setRefHooksForTesting = ref_admission.setRefHooksForTesting;
pub const noteRefBookkeepingDrainedForTesting = ref_admission.noteRefBookkeepingDrainedForTesting;

pub fn insert(instance: *EngineInstance) bool {
    return insertWith(instance, struct {
        fn call(_: @This(), _: *EngineInstance) bool {
            return true;
        }
    }{});
}

/// Publish an instance and finish its non-reentrant initialization while readers and teardown are excluded by the registry mutex. The callback must not look up instances or run JS callbacks.
pub fn insertWith(instance: *EngineInstance, on_inserted: anytype) bool {
    mutex.lock();
    defer mutex.unlock();
    if (instances.contains(instance.instance_id)) return false;
    if (next_generation == 0) return false;
    instance.generation = next_generation;
    next_generation +%= 1;
    if (owner_incarnation == 0) {
        if (next_owner_incarnation == 0) return false;
        owner_incarnation = next_owner_incarnation;
        next_owner_incarnation +%= 1;
    }
    instance.js_owner_tid = std.Thread.getCurrentId();
    instance.js_owner_incarnation = owner_incarnation;
    instance.js_owner_tid = std.Thread.getCurrentId();
    instance.js_owner_incarnation = owner_incarnation;
    instances.put(instance.instance_id, instance) catch return false;
    if (!on_inserted.call(instance)) {
        _ = instances.fetchRemove(instance.instance_id);
        return false;
    }
    return true;
}

/// Read the current generation while the registry still admits work. This is intentionally one operation so callers cannot accidentally capture a token from an instance that teardown has already closed.
pub fn captureGeneration(instance_id: i32) ?u64 {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.task_admission_closed or inst.teardown_pending) return null;
    return inst.generation;
}

/// Read a generation while its registry entry is still present, including during teardown.
pub fn generationOf(instance_id: i32) ?u64 {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    return inst.generation;
}

/// Read the generation while synchronous evaluation is admitted.
pub fn captureEvalGeneration(instance_id: i32) ?u64 {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.teardown_pending) return null;
    return inst.generation;
}

/// Read the generation of a registered instance, including one already closing admission.
pub fn registeredGeneration(instance_id: i32) ?u64 {
    return generationOf(instance_id);
}

/// Close admission only if the requested lifetime is still registered.
pub fn markTeardownPendingForGeneration(instance_id: i32, generation: u64) bool {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return false;
    if (inst.generation != generation) return false;
    if (inst.teardown_generation != 0 and inst.teardown_generation != generation) return false;
    inst.teardown_generation = generation;
    closeInstanceAdmission(inst);
    return true;
}

pub const TeardownClaim = enum { claimed, already_claimed, stale, owner_requested };

/// Assign one owner to stop the engine thread and begin generation teardown.
pub fn claimTeardownForGeneration(instance_id: i32, generation: u64) TeardownClaim {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return .stale;
    if (inst.generation != generation) return .stale;
    if (inst.teardown_generation != 0 and inst.teardown_generation != generation) return .stale;
    if (inst.owner_destroy_requested and
        !(inst.owner_destroy_draining and owner_incarnation != 0 and
            inst.js_owner_incarnation == owner_incarnation and inst.js_owner_tid == std.Thread.getCurrentId()))
    {
        return .owner_requested;
    }
    inst.teardown_generation = generation;
    closeInstanceAdmission(inst);
    if (inst.teardown_owner_claimed) return .already_claimed;
    inst.teardown_owner_claimed = true;
    return .claimed;
}

pub fn remove(instance_id: i32) ?*EngineInstance {
    mutex.lock();
    defer mutex.unlock();
    const kv = instances.fetchRemove(instance_id) orelse return null;
    return kv.value;
}

/// Remove an entry only when it still names the expected lifetime.
pub fn removeGeneration(instance_id: i32, generation: u64) ?*EngineInstance {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.generation != generation) return null;
    const kv = instances.fetchRemove(instance_id) orelse return null;
    return kv.value;
}

/// Returns true once the requested generation is no longer registered. Unlike control-plane queries, teardown-pending entries remain visible so hosts can wait for physical runtime destruction.
pub fn isDestroyed(instance_id: i32, generation: u64) bool {
    if (generation == 0) return false;
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return true;
    return inst.generation != generation;
}

pub const OwnerDestroyError = error{ InvalidGeneration, StaleGeneration, WrongThread, AlreadyClosing };
pub const OwnerDestroyProgress = enum(c_int) { live = 0, pending = 1, complete = 2 };
pub const OwnerDestroyClaim = enum { live, pending, complete, ready };
pub const OwnerDestroyInfo = struct { generation: u64, requested: bool, draining: bool, on_creator: bool };

pub fn ownerDestroyInfo(instance_id: i32) ?OwnerDestroyInfo {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    return .{ .generation = inst.generation, .requested = inst.owner_destroy_requested, .draining = inst.owner_destroy_draining, .on_creator = owner_incarnation != 0 and inst.js_owner_incarnation == owner_incarnation and inst.js_owner_tid == std.Thread.getCurrentId() };
}

pub const OwnerDestroyRequest = struct { progress: OwnerDestroyProgress, lease: ?ControlLease = null };

/// Close admission without transferring VM ownership or allocating a teardown task.
pub fn requestOwnerDestroy(instance_id: i32, generation: u64) OwnerDestroyError!OwnerDestroyRequest {
    if (generation == 0) return error.InvalidGeneration;
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return .{ .progress = .complete };
    if (inst.generation != generation) return error.StaleGeneration;
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    if (inst.owner_destroy_requested) return .{ .progress = .pending };
    if (inst.teardown_pending or inst.js_teardown_in_progress or inst.js_teardown_done.load(.acquire)) return error.AlreadyClosing;
    inst.owner_destroy_requested = true;
    inst.teardown_generation = generation;
    closeInstanceAdmissionLocked(inst);
    inst.active_control_ops += 1;
    return .{ .progress = .pending, .lease = .{ .inst = inst, .ptrs = switch (inst.engine_handles) {
        .mono => |m| .{ .ctx = m.ctx, .loop = inst.loop, .backend_tag = backend.active_backend },
        .packed_alt => |a| .{ .ctx = @ptrFromInt(0), .loop = inst.loop, .backend_tag = a.tag },
    } } };
}

/// Claim only from the creator outside admitted work; never wait on a lease held by the caller.
pub fn claimOwnerDestroy(instance_id: i32, generation: u64) OwnerDestroyError!OwnerDestroyClaim {
    if (generation == 0) return error.InvalidGeneration;
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return .complete;
    if (inst.generation != generation) return error.StaleGeneration;
    if (owner_incarnation == 0 or inst.js_owner_incarnation != owner_incarnation or inst.js_owner_tid != std.Thread.getCurrentId()) return error.WrongThread;
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    if (!inst.owner_destroy_requested) return .live;
    if (inst.owner_destroy_draining or inst.active_control_ops != 0 or inst.active_dispatch_tasks != 0 or inst.host_callback_depth != 0 or inst.js_teardown_in_progress) return .pending;
    inst.owner_destroy_draining = true;
    return .ready;
}

pub const InstancePtrs = struct {
    /// Valid ActiveEngine context only when `backend_tag == active_backend` (mono handle).
    ctx: ActiveEngine.Context,
    loop: *event_loop.Driver,
    backend_tag: backend.BackendType = backend.active_backend,
};

pub fn getPtrs(instance_id: i32) ?InstancePtrs {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    return switch (inst.engine_handles) {
        .mono => |m| .{ .ctx = m.ctx, .loop = inst.loop, .backend_tag = backend.active_backend },
        // Existence must succeed for packed-alt; ctx is a typed placeholder and must not be used with ActiveEngine.* — use backend_dispatch instead.
        .packed_alt => |a| .{
            .ctx = @ptrFromInt(0),
            .loop = inst.loop,
            .backend_tag = a.tag,
        },
    };
}

/// Short-lived lease for cross-thread control-plane entry points that touch `loop` outside the registry lock.
/// Refuses `teardown_pending` so Hide/Show/stop cannot start after destroy has closed admission.
/// Destroy waits via `waitForControlOps` before `loop.destroy`, closing the getPtrs∩destroy UAF window.
pub const ControlLease = struct {
    inst: *EngineInstance,
    ptrs: InstancePtrs,

    pub fn end(self: ControlLease) void {
        endControlPlane(self.inst);
    }
};

pub fn beginControlPlane(instance_id: i32) ?ControlLease {
    return beginControlPlaneInner(instance_id, false);
}

/// Like `beginControlPlane`, but still admitted after `markTeardownPending`.
///
/// Hide/Show and public stop must keep using `beginControlPlane` so they cannot start after admission closes.
///
/// Stop/destroy interrupt (`asyncTriggerTimeout`, `watchTimeLimit`, idle drain) must use this lease: `destroyNow` marks teardown first, and `destroyRuntime` already waits on `active_control_ops` before freeing the runtime.
pub fn beginLifecycleControlPlane(instance_id: i32) ?ControlLease {
    return beginControlPlaneInner(instance_id, true);
}

fn beginControlPlaneInner(instance_id: i32, allow_teardown: bool) ?ControlLease {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (!allow_teardown and inst.teardown_pending) return null;
    inst.dispatch_mutex.lock();
    if (inst.js_teardown_in_progress) {
        inst.dispatch_mutex.unlock();
        return null;
    }
    inst.active_control_ops += 1;
    inst.dispatch_mutex.unlock();
    return .{
        .inst = inst,
        .ptrs = switch (inst.engine_handles) {
            .mono => |m| .{ .ctx = m.ctx, .loop = inst.loop, .backend_tag = backend.active_backend },
            .packed_alt => |a| .{
                .ctx = @ptrFromInt(0),
                .loop = inst.loop,
                .backend_tag = a.tag,
            },
        },
    };
}

/// Keep a closing instance registered while its teardown signals are delivered.
pub fn beginTeardownSignals(instance_id: i32, generation: u64) ?ControlLease {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.generation != generation or !inst.teardown_pending or inst.teardown_claimed) return null;
    inst.dispatch_mutex.lock();
    inst.active_control_ops += 1;
    inst.dispatch_mutex.unlock();
    return .{
        .inst = inst,
        .ptrs = switch (inst.engine_handles) {
            .mono => |m| .{ .ctx = m.ctx, .loop = inst.loop, .backend_tag = backend.active_backend },
            .packed_alt => |a| .{ .ctx = @ptrFromInt(0), .loop = inst.loop, .backend_tag = a.tag },
        },
    };
}

pub fn endControlPlane(inst: *EngineInstance) void {
    inst.dispatch_mutex.lock();
    std.debug.assert(inst.active_control_ops != 0);
    inst.active_control_ops -= 1;
    const last = inst.active_control_ops == 0;
    // Escargot requires Context release on its creating thread. Keep teardown waiters blocked until owner-thread cleanup completes, including when cleanup must resume after an active eval, task, or reference operation unwinds.
    const owner_js = (comptime backend.isEscargotBackend(backend.active_backend)) and last and inst.teardown_pending and !inst.owner_destroy_requested and inst.js_owner_tid == std.Thread.getCurrentId() and !inst.js_teardown_done.load(.acquire);
    if (!owner_js) {
        inst.dispatch_wake.broadcast();
        inst.dispatch_mutex.unlock();
        return;
    }
    // Publish in-progress under the same lock as the decrement so a late waitForControlOps cannot observe ops==0 with cleanup not yet started (and must not observe in_progress==false before cleanup returns).
    inst.js_teardown_in_progress = true;
    inst.dispatch_mutex.unlock();
    var cleanup_completed = false;
    defer {
        if (cleanup_completed) {
            inst.dispatch_mutex.lock();
            inst.js_teardown_cleanup_active = false;
            inst.js_teardown_in_progress = false;
            inst.dispatch_wake.broadcast();
            inst.dispatch_mutex.unlock();
        }
    }
    cleanup_completed = @import("../engine.zig").finishOwnerThreadJsTeardown(inst.instance_id);
}

pub fn completeOwnerThreadJsTeardown(inst: *EngineInstance) void {
    inst.dispatch_mutex.lock();
    if (inst.js_teardown_in_progress) {
        inst.js_teardown_cleanup_active = false;
        inst.js_teardown_in_progress = false;
        inst.dispatch_wake.broadcast();
    }
    inst.dispatch_mutex.unlock();
}

pub fn isOwnerThreadCleanupActive(instance_id: i32) bool {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return false;
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    return inst.js_teardown_cleanup_active and inst.js_owner_tid == std.Thread.getCurrentId();
}

/// Wait until control-plane leases admitted before teardown have completed, and until any owner JS cleanup started on last-lease drop has returned.
///
/// The instance stays in the map until this returns.
pub fn waitForControlOps(instance_id: i32) void {
    if (comptime @import("builtin").is_test) testing.parkBeforeWaitIfHooked();
    mutex.lock();
    const inst = instances.get(instance_id) orelse {
        mutex.unlock();
        if (comptime @import("builtin").is_test) testing.markWaitReturnedIfHooked();
        return;
    };
    mutex.unlock();
    inst.dispatch_mutex.lock();
    while (inst.active_control_ops != 0 or inst.js_teardown_in_progress) {
        inst.dispatch_wake.wait(&inst.dispatch_mutex);
    }
    inst.dispatch_mutex.unlock();
    if (comptime @import("builtin").is_test) testing.markWaitReturnedIfHooked();
}

/// Record nested VM host callback entry without allocating after callback admission.
pub fn beginHostCallback(instance_id: i32) void {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return;
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    inst.host_callback_depth += 1;
}

pub fn endHostCallback(instance_id: i32) void {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return;
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    std.debug.assert(inst.host_callback_depth != 0);
    inst.host_callback_depth -= 1;
    inst.dispatch_wake.broadcast();
}

pub fn isHostCallbackActive(instance_id: i32) bool {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return false;
    inst.dispatch_mutex.lock();
    defer inst.dispatch_mutex.unlock();
    return inst.host_callback_depth != 0;
}

/// Return the EngineInstance pointer for the given id, or null if missing. The pointer is stable between insert and remove; callers that need to mutate shared state on the instance must use their own synchronisation (e.g. RefBookkeeping.mutex for the ref list).
pub fn getInstance(instance_id: i32) ?*EngineInstance {
    mutex.lock();
    defer mutex.unlock();
    return instances.get(instance_id);
}

/// Block new public JS entries while teardown finishes and preserves runtime state for any admitted work.
pub fn markTeardownPending(instance_id: i32) void {
    _ = closeAdmissionAndGetGeneration(instance_id);
}

pub fn closeAdmissionAndGetGeneration(instance_id: i32) ?u64 {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    closeInstanceAdmission(inst);
    return inst.generation;
}

pub const LegacyDestroyAdmission = struct { generation: u64, owner_requested: bool };
pub const LegacyDestroyAdmissionError = error{ StaleGeneration, OwnerDrainRequested };

/// Close admission for legacy teardown atomically with any creator-drain request.
pub fn beginLegacyDestroy(instance_id: i32) ?LegacyDestroyAdmission {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.owner_destroy_requested) return .{ .generation = inst.generation, .owner_requested = true };
    if (inst.teardown_generation == 0) inst.teardown_generation = inst.generation;
    closeInstanceAdmission(inst);
    return .{ .generation = inst.generation, .owner_requested = false };
}

/// Close admission for one generation unless creator-drain already owns its teardown.
pub fn beginLegacyDestroyForGeneration(instance_id: i32, generation: u64) LegacyDestroyAdmissionError!void {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return error.StaleGeneration;
    if (inst.generation != generation) return error.StaleGeneration;
    if (inst.owner_destroy_requested and
        !(inst.owner_destroy_draining and owner_incarnation != 0 and
            inst.js_owner_incarnation == owner_incarnation and inst.js_owner_tid == std.Thread.getCurrentId()))
    {
        return error.OwnerDrainRequested;
    }
    if (inst.teardown_generation != 0 and inst.teardown_generation != generation) return error.StaleGeneration;
    inst.teardown_generation = generation;
    closeInstanceAdmission(inst);
}

/// Claim the final runtime teardown for one published instance generation.
pub fn claimTeardown(instance_id: i32, expected_generation: ?u64) ?*EngineInstance {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (expected_generation) |generation| if (inst.generation != generation) return null;
    if (inst.teardown_owner_claimed or inst.teardown_claimed) return null;
    inst.teardown_claimed = true;
    closeInstanceAdmission(inst);
    return inst;
}

/// Claim runtime release after the generation-scoped teardown owner has stopped admitted work.
pub fn claimRuntimeTeardownForGeneration(instance_id: i32, generation: u64) ?*EngineInstance {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.generation != generation or !inst.teardown_pending) return null;
    if (inst.teardown_generation != generation or !inst.teardown_owner_claimed or inst.teardown_claimed) return null;
    inst.teardown_claimed = true;
    return inst;
}

fn closeInstanceAdmission(inst: *EngineInstance) void {
    inst.dispatch_mutex.lock();
    closeInstanceAdmissionLocked(inst);
    inst.dispatch_mutex.unlock();
}

fn closeInstanceAdmissionLocked(inst: *EngineInstance) void {
    inst.teardown_pending = true;
    inst.ref_bookkeeping.mutex.lock();
    inst.ref_bookkeeping.admission_closed = true;
    inst.ref_bookkeeping.wake.broadcast();
    inst.ref_bookkeeping.mutex.unlock();
}

/// Checked by engine-thread admission both before and after it creates or retains its per-instance state. The instance-map mutex serializes this transition with teardown marking.
pub fn isTeardownPending(instance_id: i32) bool {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return true;
    return inst.teardown_pending;
}

/// Access an instance with a short operation. Lock is held only for the call. IMPORTANT: Do NOT call JS execution or anything that may trigger JS callbacks inside — that would deadlock.
pub fn withInstance(instance_id: i32, op: anytype) void {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return;
    op.call(inst);
}

/// withInstance variant that returns a value from the callback.
pub fn withInstanceReturn(instance_id: i32, op: anytype) @typeInfo(@TypeOf(@TypeOf(op).call)).@"fn".return_type.? {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    return op.call(inst);
}

/// Acquire an in-flight lease for a NativeTask snapshot. Teardown uses the same instance-map mutex to close admission before waiting on these leases.
pub fn beginDispatchTask(instance_id: i32) ?*EngineInstance {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.task_admission_closed) return null;
    inst.dispatch_mutex.lock();
    inst.active_dispatch_tasks += 1;
    inst.dispatch_mutex.unlock();
    return inst;
}

pub fn endDispatchTask(inst: *EngineInstance) void {
    inst.dispatch_mutex.lock();
    std.debug.assert(inst.active_dispatch_tasks != 0);
    inst.active_dispatch_tasks -= 1;
    inst.dispatch_wake.broadcast();
    inst.dispatch_mutex.unlock();
    @import("../engine.zig").resumeOwnerThreadJsTeardown(inst.instance_id);
}

/// Wait until snapshots admitted before task closure have completed. The runtime stays in `instances` until this returns.
pub fn waitForDispatchTasks(instance_id: i32) void {
    mutex.lock();
    const inst = instances.get(instance_id) orelse {
        mutex.unlock();
        return;
    };
    mutex.unlock();
    inst.dispatch_mutex.lock();
    while (inst.active_dispatch_tasks != 0) {
        inst.dispatch_wake.wait(&inst.dispatch_mutex);
    }
    inst.dispatch_mutex.unlock();
}

/// Copy up to `cap` live, non-teardown-pending instance ids into `out_ids` (arbitrary order).
/// Returns the total count of such ids (may exceed `cap`). Pass `out_ids == null` for a count-only query.
/// Omitting teardown-pending ids keeps list consistent with snapshot (which refuses them).
pub fn listIds(out_ids: ?[*]i32, cap: usize) usize {
    mutex.lock();
    defer mutex.unlock();
    var total: usize = 0;
    var written: usize = 0;
    var it = instances.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*.teardown_pending) continue;
        total += 1;
        if (out_ids) |buf| {
            if (written < cap) {
                buf[written] = entry.key_ptr.*;
                written += 1;
            }
        }
    }
    return total;
}

/// Match a raw JS context pointer against mono or packed-alt instance handles.
/// Used by scheduler_gate callbacks that may receive a non-primary packed context.
pub fn findByContextAddr(ctx_addr: usize) ?i32 {
    if (ctx_addr == 0) return null;
    mutex.lock();
    defer mutex.unlock();
    var it = instances.iterator();
    while (it.next()) |entry| {
        const inst = entry.value_ptr.*;
        if (inst.teardown_pending) continue;
        const match = switch (inst.engine_handles) {
            .mono => |m| @intFromPtr(m.ctx) == ctx_addr,
            .packed_alt => |a| a.ctx_addr == ctx_addr,
        };
        if (match) return entry.key_ptr.*;
    }
    return null;
}

/// Recover instance_id from a raw context via the backend's opaque data slot.
pub fn instanceIdFromCtx(ctx: ActiveEngine.Context) i32 {
    return ActiveEngine.instanceIdFromCtx(ctx);
}

pub const testing = if (@import("builtin").is_test) struct {
    /// Deterministic overlap barrier for last-lease owner JS teardown vs a destroyer that has marked teardown but has not yet entered `waitForControlOps`.
    pub const Gate = struct {
        mutex: sync.Mutex = .{},
        cond: sync.Condition = .init,
        arrived: bool = false,
        allowed: bool = false,

        pub fn deinit(self: *Gate) void {
            self.cond.deinit();
            self.mutex.deinit();
        }

        pub fn arriveAndWait(self: *Gate) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.arrived = true;
            self.cond.broadcast();
            while (!self.allowed) self.cond.wait(&self.mutex);
        }

        pub fn signalArrived(self: *Gate) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.arrived = true;
            self.cond.broadcast();
        }

        pub fn waitArrived(self: *Gate) error{Timeout}!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            while (!self.arrived) {
                if (self.cond.waitTimeout(&self.mutex, 8_000) == .timed_out and !self.arrived) return error.Timeout;
            }
        }

        pub fn allow(self: *Gate) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.allowed = true;
            self.cond.broadcast();
        }
    };

    pub const TeardownOverlapHook = struct {
        before_wait: Gate = .{},
        cleanup: Gate = .{},
        entered_gate: Gate = .{},
        entered_wait: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        wait_returned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        pub fn deinit(self: *TeardownOverlapHook) void {
            self.before_wait.deinit();
            self.cleanup.deinit();
            self.entered_gate.deinit();
        }
    };

    var overlap_hook: ?*TeardownOverlapHook = null;

    pub fn installTeardownOverlapHook(hook: ?*TeardownOverlapHook) void {
        overlap_hook = hook;
    }

    pub fn parkBeforeWaitIfHooked() void {
        if (overlap_hook) |h| {
            h.before_wait.arriveAndWait();
            h.entered_wait.store(true, .release);
            h.entered_gate.signalArrived();
        }
    }

    pub fn markWaitReturnedIfHooked() void {
        if (overlap_hook) |h| h.wait_returned.store(true, .release);
    }

    pub fn parkOwnerCleanupIfHooked() void {
        if (overlap_hook) |h| h.cleanup.arriveAndWait();
    }
} else struct {};
