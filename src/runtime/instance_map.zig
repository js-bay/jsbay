//! Thread-safe global registry of engine instances.
//!
//! Design: The global Mutex protects only the HashMap. All accessors either:
//! - getPtrs(): copy raw pointers out and release the lock (does not refuse teardown)
//! - beginControlPlane(): lease ptrs while refusing teardown_pending; destroy waits
//! - withInstance(): hold the lock for a short closure (no JS callbacks inside)

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("wake_loop");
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
    admission_closed: bool = false,
};

pub const EngineHandles = struct {
    runtime: ActiveEngine.Runtime,
    ctx: ActiveEngine.Context,
};

pub const GcSubmissionState = @import("gc_submission_state.zig").GcSubmissionState;

pub const Lifecycle = enum { initializing, live, closing, draining, releasing };

const IdleSlot = struct {
    pending: bool = false,
    cooldown_until_ms: u64 = 0,
    collections: u64 = 0,
};

pub const EventSlot = struct {
    handler: ?types.EngineEventHandler = null,
    user_data: ?*anyopaque = null,
    active: usize = 0,
};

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

    pub fn backendTag(_: *const EngineInstance) backend.BackendType {
        return backend.active_backend;
    }

    pub fn handle(self: *const EngineInstance) u64 {
        return @import("../abi/engine_handle_codec.zig").encode(self.instance_id, self.generation);
    }

    pub fn monoCtx(self: *const EngineInstance) ?ActiveEngine.Context {
        if (@typeInfo(ActiveEngine.Context) == .optional) {
            if (self.engine_handles.ctx == null) return null;
        }
        return self.engine_handles.ctx;
    }

    pub fn monoRuntime(self: *const EngineInstance) ?ActiveEngine.Runtime {
        if (@typeInfo(ActiveEngine.Runtime) == .optional) {
            if (self.engine_handles.runtime == null) return null;
        }
        return self.engine_handles.runtime;
    }

    pub fn isTeardownPendingAtomic(self: *const EngineInstance) bool {
        return @atomicLoad(bool, &self.teardown_pending, .acquire);
    }

    pub fn isResetInProgressAtomic(self: *const EngineInstance) bool {
        return @atomicLoad(bool, &self.reset_in_progress, .acquire);
    }

    pub fn setResetInProgress(self: *EngineInstance, active: bool) void {
        @atomicStore(bool, &self.reset_in_progress, active, .release);
    }

    pub const OP_FLAG_TEARDOWN: u32 = 1 << 0;
    pub const OP_FLAG_ABORT: u32 = 1 << 1;
    pub const OP_FLAG_LOOP_FAILED: u32 = 1 << 2;

    allocator: std.mem.Allocator,
    instance_id: i32,
    /// Changes on every successful publication, including when an id is reused. Asynchronous producers must capture this with `dispatch.captureInstanceToken` before starting work and use it when posting the result.
    generation: u64 = 0,
    op_flags: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    execution_policy: @import("../types.zig").ExecutionPolicy = .interruptible,
    resources: *@import("resource_limits.zig").Budget,
    execution_cpu: ?*@import("execution_cpu.zig").Ledger = null,
    engine_handles: EngineHandles,
    loop: *event_loop.Driver,
    timers: timers.TimerRegistry,
    task_queue: TaskQueue = .{},
    task_mutex: sync.Mutex = .{},
    task_admission_closed: bool = false,
    native_task_queue: @import("dispatch.zig").NativeTaskQueue = .{},
    /// The registry mutex serializes lifecycle transitions and the first C destroy request.
    lifecycle: Lifecycle = .initializing,
    c_destroy_started: bool = false,
    /// Mirror admission closure for fast paths that cannot take the registry mutex.
    teardown_pending: bool = false,
    reset_in_progress: bool = false,
    control_state: ?*@import("runtime_control_registry.zig").InterruptState = null,
    value_shard: ?*anyopaque = null,
    property_keys: ?*anyopaque = null,
    global_snapshot_atoms: ?[*]u32 = null,
    global_snapshot_len: usize = 0,
    weakref_ctor: ActiveEngine.Value = ActiveEngine.undefinedValue(),
    weakref_deref: ActiveEngine.Value = ActiveEngine.undefinedValue(),
    has_weakref_intrinsics: bool = false,
    dispatch_mutex: sync.Mutex = .{},
    dispatch_wake: sync.Condition = .init,
    active_dispatch_tasks: usize = 0,
    /// In-flight cross-thread control-plane ops (suspend/resume/stop/is_suspended). Destroy waits before freeing the Driver.
    active_control_ops: usize = 0,
    /// Protected by dispatch_mutex. Each new instance starts with an empty slot.
    idle_gc: IdleSlot = .{},
    /// Coalesces concurrent cross-thread post_gc requests before the scheduled run executes.
    gc_state: std.atomic.Value(GcSubmissionState) = std.atomic.Value(GcSubmissionState).init(.idle),
    // Extension points for host apps
    log_handler: ?types.LogHandler = null,
    error_observer: ?*const anyopaque = null,
    error_observer_userdata: ?*anyopaque = null,
    log_user_data: ?*anyopaque = null,
    event_slot: EventSlot = .{},
    /// Bookkeeping list for live Global(T) / Weak(T) references.
    ref_bookkeeping: RefBookkeeping = .{},
};

const TaskQueue = @import("task_queue.zig").TaskQueue;

const InstanceMap = std.AutoHashMap(i32, *EngineInstance);

// Process-global registry uses a fixed lifetime allocator to avoid mismatched alloc/free across instances with different allocators.
pub var instances: InstanceMap = InstanceMap.init(std.heap.c_allocator);
pub var mutex: sync.Mutex = .{};
var next_generation: u64 = 1;
const ref_admission = @import("ref_admission.zig");
pub const RefLease = ref_admission.RefLease;
pub const beginRefOp = ref_admission.beginRefOp;
pub const waitForRefOps = ref_admission.waitForRefOps;
pub const setRefHooksForTesting = ref_admission.setRefHooksForTesting;
pub const noteRefBookkeepingDrainedForTesting = ref_admission.noteRefBookkeepingDrainedForTesting;

/// Serialize reset_in_progress visibility with the global registry mutex so concurrent task submissions either queue before reset cancels them or see reset_in_progress and are rejected.
pub fn setResetInProgressLocked(inst: *EngineInstance, active: bool) void {
    mutex.lock();
    defer mutex.unlock();
    inst.setResetInProgress(active);
}

pub fn insert(instance: *EngineInstance) InsertError!void {
    return insertWith(instance, struct {
        pub fn call(_: @This(), _: *EngineInstance) InsertError!void {}
    }{});
}

pub const InsertError = error{ InstanceAlreadyExists, GenerationExhausted, OutOfMemory, InsertRejected };

/// Reserve capacity before initialization so publication cannot fail after the callback succeeds. The callback runs under the registry mutex and must not look up instances or invoke JS.
pub fn insertWith(instance: *EngineInstance, initializer: anytype) InsertError!void {
    mutex.lock();
    defer mutex.unlock();
    if (instances.contains(instance.instance_id)) return error.InstanceAlreadyExists;
    if (next_generation == 0) next_generation = 1;
    if (next_generation > std.math.maxInt(u32)) return error.GenerationExhausted;
    instances.ensureUnusedCapacity(1) catch return error.OutOfMemory;
    instance.generation = next_generation;
    next_generation += 1;
    try initializer.call(instance);
    instance.lifecycle = .live;
    instances.putAssumeCapacityNoClobber(instance.instance_id, instance);
}

/// Read the current generation while the registry still admits work. This is intentionally one operation so callers cannot accidentally capture a token from an instance that teardown has already closed.
pub fn captureGeneration(instance_id: i32) ?u64 {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.task_admission_closed or inst.lifecycle != .live) return null;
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
    if (inst.lifecycle != .live) return null;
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
    closeInstanceAdmission(inst);
    return true;
}

pub const TeardownClaim = enum { claimed, already_claimed, stale };

/// Assign one owner to stop the engine thread and begin generation teardown.
pub fn claimTeardownForGeneration(instance_id: i32, generation: u64) TeardownClaim {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return .stale;
    if (inst.generation != generation) return .stale;
    closeInstanceAdmission(inst);
    if (inst.lifecycle != .closing) return .already_claimed;
    inst.lifecycle = .draining;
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

pub const InstancePtrs = struct {
    ctx: ActiveEngine.Context,
    loop: *event_loop.Driver,
};

pub fn getPtrs(instance_id: i32) ?InstancePtrs {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    // A live instance can lose its context when jsbay_engine_reset_context fails to allocate a replacement.
    //
    // JS entry points must treat that context-less instance as unavailable instead of passing a null context to the backend.
    if (inst.monoCtx() == null) return null;
    return .{ .ctx = inst.engine_handles.ctx, .loop = inst.loop };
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
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.lifecycle != .live) return null;
    inst.dispatch_mutex.lock();
    inst.active_control_ops += 1;
    inst.dispatch_mutex.unlock();
    return .{
        .inst = inst,
        .ptrs = .{ .ctx = inst.engine_handles.ctx, .loop = inst.loop },
    };
}

/// Keep a closing instance registered while its teardown signals are delivered.
pub fn beginTeardownSignals(instance_id: i32, generation: u64) ?ControlLease {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.generation != generation or (inst.lifecycle != .closing and inst.lifecycle != .draining)) return null;
    inst.dispatch_mutex.lock();
    inst.active_control_ops += 1;
    inst.dispatch_mutex.unlock();
    return .{
        .inst = inst,
        .ptrs = .{ .ctx = inst.engine_handles.ctx, .loop = inst.loop },
    };
}

pub fn endControlPlane(inst: *EngineInstance) void {
    inst.dispatch_mutex.lock();
    std.debug.assert(inst.active_control_ops != 0);
    inst.active_control_ops -= 1;
    inst.dispatch_wake.broadcast();
    inst.dispatch_mutex.unlock();
}

/// Wait until control-plane leases admitted before teardown have completed. Instance stays in the map until this returns.
pub fn waitForControlOps(instance_id: i32) void {
    mutex.lock();
    const inst = instances.get(instance_id) orelse {
        mutex.unlock();
        return;
    };
    mutex.unlock();
    inst.dispatch_mutex.lock();
    while (inst.active_control_ops != 0) {
        inst.dispatch_wake.wait(&inst.dispatch_mutex);
    }
    inst.dispatch_mutex.unlock();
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

pub const CloseAdmissionResult = enum { closed_now, already_closing, not_found };

pub fn closeAdmissionForGeneration(instance_id: i32, expected_generation: u64) CloseAdmissionResult {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return .not_found;
    if (inst.generation != expected_generation) return .not_found;
    // A prior admission close can precede the first C destroy, which still owes the host its early signals.
    if (inst.c_destroy_started) return .already_closing;
    inst.c_destroy_started = true;
    closeInstanceAdmission(inst);
    return .closed_now;
}

/// Claim runtime release after the generation-scoped teardown owner has stopped admitted work.
pub fn claimRuntimeTeardownForGeneration(instance_id: i32, generation: u64) ?*EngineInstance {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    if (inst.generation != generation or inst.lifecycle != .draining) return null;
    inst.lifecycle = .releasing;
    return inst;
}

fn closeInstanceAdmission(inst: *EngineInstance) void {
    if (inst.lifecycle != .live) return;
    inst.lifecycle = .closing;
    @atomicStore(bool, &inst.teardown_pending, true, .release);
    _ = inst.op_flags.fetchOr(EngineInstance.OP_FLAG_TEARDOWN, .release);
    @import("turn_directory.zig").setClosing(inst.instance_id, inst.generation);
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
    return inst.lifecycle != .live;
}

/// Checked by central owner-thread admission to block JS execution and resource creation while context/global reset is cleaning up.
pub fn isResetInProgress(instance_id: i32) bool {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return false;
    return inst.isResetInProgressAtomic();
}

/// Combine the initial evaluation checks into one registry lookup. The instance cannot be removed and freed while its context field is read.
pub fn blocksInitialEval(instance_id: i32) bool {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return true;
    return inst.lifecycle != .live or inst.isResetInProgressAtomic() or inst.monoCtx() == null;
}

/// Copy the current context without dereferencing the instance after releasing the registry lock.
pub fn snapshotContext(instance_id: i32) ?ActiveEngine.Context {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    return inst.monoCtx();
}

/// Copy the allocator supplied to an instance. The caller remains responsible for keeping an active context alive through use of the allocator.
pub fn snapshotAllocator(instance_id: i32) ?std.mem.Allocator {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    return inst.allocator;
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
        if (entry.value_ptr.*.lifecycle != .live) continue;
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

pub fn listHandles(out_handles: ?[*]u64, cap: usize) usize {
    mutex.lock();
    defer mutex.unlock();
    var total: usize = 0;
    var written: usize = 0;
    var it = instances.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*.lifecycle != .live) continue;
        total += 1;
        if (out_handles) |buf| {
            if (written < cap) {
                buf[written] = entry.value_ptr.*.handle();
                written += 1;
            }
        }
    }
    return total;
}

/// Find the live instance for a raw JS context address passed to a scheduler callback.
pub fn findByContextAddr(ctx_addr: usize) ?i32 {
    if (ctx_addr == 0) return null;
    mutex.lock();
    defer mutex.unlock();
    var it = instances.iterator();
    while (it.next()) |entry| {
        const inst = entry.value_ptr.*;
        if (inst.lifecycle != .live) continue;
        if (@intFromPtr(inst.engine_handles.ctx) == ctx_addr) return entry.key_ptr.*;
    }
    return null;
}

/// Recover instance_id from a raw context via the backend's opaque data slot.
pub fn instanceIdFromCtx(ctx: ActiveEngine.Context) i32 {
    return ActiveEngine.instanceIdFromCtx(ctx);
}

pub fn setErrorObserverSlot(instance_id: i32, observer: ?*const anyopaque, userdata: ?*anyopaque) bool {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return false;
    inst.error_observer = observer;
    inst.error_observer_userdata = userdata;
    @import("runtime_control_registry.zig").setErrorObserverRegistered(instance_id, observer != null);
    return true;
}

pub fn getErrorObserverSlot(instance_id: i32) ?struct { observer: ?*const anyopaque, userdata: ?*anyopaque } {
    mutex.lock();
    defer mutex.unlock();
    const inst = instances.get(instance_id) orelse return null;
    return .{ .observer = inst.error_observer, .userdata = inst.error_observer_userdata };
}
