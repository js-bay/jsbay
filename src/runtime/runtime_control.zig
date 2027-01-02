//! Runtime control — interrupt handling, GC, memory introspection.
//!
//! Gives native code the ability to:
//! - cancel a long-running JS computation from another thread (requestInterrupt / clearInterrupt)
//!   - set an execution time limit that auto-interrupts expired scripts
//!   - force a synchronous GC pass and snapshot memory usage
//!
//! Lifecycle: Call `init(instance_id)` ONCE after `engine.create` to arm the backend-specific interrupt trampoline. `engine.destroy` removes it only after active JavaScript has unwound, while the runtime is still valid. Direct users may call `deinit` themselves before destroy when no evaluation is active.
//!
//! Thread-safety: `requestInterrupt` / `clearInterrupt` / `setExecutionTimeLimit` are safe to call from any thread (atomic loads/stores on the shared state). `runGc` / `getMemoryUsage` must be called on the engine's owning thread — they touch the JS runtime directly.
//!
//! Backend notes:
//! - QuickJS: full native support via `JS_SetInterruptHandler`. The JS VM throws an InternalError on the next interrupt check.
//! - JSC: uses the private `JSContextGroupSetExecutionTimeLimit` API exported by JavaScriptCore.framework. The callback explicitly re-arms its next 50ms check after returning false so interrupts and deadlines do not depend on framework-specific callback repetition. `runGc` requests collection through the public `JSGarbageCollect` API; completion timing is controlled by the framework. Memory usage is not queryable through JSC's public C API and is reported as zeros.
//! - Escargot: `runGc` → `Memory::gc`. Soft `getMemoryUsage` via `Memory::heapSize`/`totalSize`. No public heap cap (`setMemoryLimit` false). No mid-script interrupt in this pin.
//! - Hermes: `runGc` via `instrumentation().collectGarbage`. Soft `getMemoryUsage` via `getHeapInfo` (`hermes_allocatedBytes`/`hermes_heapSize`). `setMemoryLimit` false (use EngineConfig.max_heap_size / -Dhermes-max-heap at create; GCConfig.MaxHeapSize create-time only). User `requestInterrupt` sets a bit only (does **not** call `asyncTriggerTimeout` — sticky Timeout AsyncBreak would poison later evals); mid-script abort is via stop/destroy → `requestStopInterrupt` + softRearm/drain. Escargot: bit only, **no** mid-script abort.

const std = @import("std");
const io = @import("../platform/io.zig");
const sync = @import("wake_loop");
const backend = @import("../backend.zig");
const engine = @import("../engine.zig");
const instance_map = @import("instance_map.zig");
const control_registry = @import("runtime_control_registry.zig");
const observation = @import("runtime_observation.zig");
const hermes_watchdog = @import("hermes_watchdog.zig");

pub const MemoryUsage = observation.MemoryUsage;
pub const ShutdownPhase = control_registry.ShutdownPhase;
pub const ShutdownStatus = control_registry.ShutdownStatus;
pub const InterruptState = control_registry.InterruptState;
pub const init = control_registry.init;
pub const initForInstance = control_registry.initForInstance;
pub const lastInitOom = control_registry.lastInitOom;
pub const deinit = control_registry.deinit;
pub const deinitForInstance = control_registry.deinitForInstance;
const hermesTriggerTimeout = control_registry.hermesTriggerTimeout;
const hermesWatchTimeLimit = control_registry.hermesWatchTimeLimit;
const hermesDrainAsyncTimeout = control_registry.hermesDrainAsyncTimeout;
const registry = &control_registry.registry;
const registry_mutex = &control_registry.registry_mutex;
const registry_condition = &control_registry.registry_condition;
const HandlerStatus = control_registry.HandlerStatus;
const initForInstanceWithHooks = control_registry.initForInstanceWithHooks;
const deinitForInstanceWithWaitObserver = control_registry.deinitForInstanceWithWaitObserver;
const supportsMidScriptUserInterruptForBackend = control_registry.supportsMidScriptUserInterruptForBackend;
const supportsMidScriptUserInterruptForState = control_registry.supportsMidScriptUserInterruptForState;
const isHandlerReady = control_registry.isHandlerReady;
const takeState = control_registry.takeState;

fn jscPollingControlsUnavailable(state: *const InterruptState) bool {
    if (comptime !backend.active_traits.supports_jsc_interrupt) return false;
    return state.backend_tag == .jsc and !@import("../backend/jsc/polling_config.zig").supportsInterrupt();
}

pub const softRearmHermesStopAfterHost = hermes_watchdog.softRearmHermesStopAfterHost;
const hermesTriggerTeardownTimeout = hermes_watchdog.hermesTriggerTeardownTimeout;
const v8TriggerTerminate = hermes_watchdog.v8TriggerTerminate;
const v8TriggerTeardownTerminate = hermes_watchdog.v8TriggerTeardownTerminate;
const v8CancelTerminate = hermes_watchdog.v8CancelTerminate;
const v8SyncDeadline = hermes_watchdog.v8SyncDeadline;
const v8SetSampleWatch = hermes_watchdog.v8SetSampleWatch;

/// Lock order whenever paired with registry_mutex: acquire v8_sync_mu BEFORE registry_mutex so C++ terminate/cancel never consumes a stale flag snapshot across concurrent requestStopInterrupt/clearInterrupt calls.
var v8_sync_mu: sync.Mutex = .{};

fn syncV8Control(instance_id: i32, sync_deadline: bool) void {
    if (comptime !backend.active_traits.supports_v8_interrupt) return;
    v8_sync_mu.lock();
    defer v8_sync_mu.unlock();
    registry_mutex.lock();
    const state = registry.get(instance_id);
    const ready = if (state) |s| isHandlerReady(s) else false;
    const flags: u8 = if (ready) (@as(*const std.atomic.Value(u8), @ptrCast(&state.?.interrupt_requested))).load(.acquire) else 0;
    registry_mutex.unlock();
    if (!ready) return;
    if ((flags & 7) != 0) {
        v8TriggerTerminate(instance_id);
    } else {
        const rem = remainingEffectiveExecutionLimitMillis(instance_id);
        if (rem == null or rem.? > 0) {
            v8CancelTerminate(instance_id);
        } else {
            v8TriggerTerminate(instance_id);
        }
    }
    if (sync_deadline) {
        v8SyncDeadline(instance_id);
    }
}

/// Request that the JS runtime interrupt execution on the next interrupt check. Thread-safe. Returns false if the instance was never init()'d or has been deinit()'d.
///
/// After the script throws, call `clearInterrupt` to reset the flag.
///
/// True when `requestInterrupt` can abort mid-script JS (QuickJS/NG via interrupt handler; JSC via time-limit callback).
///
/// Escargot/Hermes spikes: false — user interrupt must not be advertised as mid-script cancel.
pub fn supportsMidScriptUserInterrupt() bool {
    return switch (backend.active_backend) {
        .quickjs, .quickjs_ng, .v8 => true,
        .jsc => @import("../backend/jsc/polling_config.zig").supportsInterrupt(),
        .escargot, .hermes, .jsvm => false,
    };
}

/// Request mid-script interrupt when the backend supports it. Returns true when the instance exists and either mid-script user interrupt is supported (QuickJS/QuickJS-NG, V8 via `Isolate::TerminateExecution`, JSC with polling enabled) or an Escargot / non-cooperative Hermes instance has a typed error observer registered (latching the request to stop pending job drains and async error delivery without mid-script abort). Hermes mid-script abort during stop/destroy uses `requestStopInterrupt` → `asyncTriggerTimeout` (sticky; softRearm/drain required).
pub const ControlRequestResult = enum { ok, unsupported, not_found };

pub fn requestInterrupt(instance_id: i32) bool {
    return requestInterruptStatus(instance_id) == .ok;
}

pub fn requestInterruptStatus(instance_id: i32) ControlRequestResult {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return .not_found;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return .not_found;
    }
    const polling_enabled = if (state.backend_tag == .jsc) blk: {
        if (comptime backend.active_traits.supports_jsc_interrupt) break :blk @import("../backend/jsc/polling_config.zig").supportsInterrupt();
        break :blk false;
    } else true;
    // Escargot cannot abort a running script mid-way, but an armed request still stops pending job drains and asynchronous error delivery, so accept and latch the request while a typed observer is registered.
    const escargot_latch = state.backend_tag == .escargot and state.error_observer_registered;
    // Hermes cannot abort a running script mid-way, but an armed request still stops pending job drains and asynchronous error delivery, so accept and latch the request there.
    const hermes_latch = state.backend_tag == .hermes and !state.cooperative and state.error_observer_registered;
    if (!escargot_latch and !hermes_latch and !supportsMidScriptUserInterruptForState(state, polling_enabled)) {
        registry_mutex.unlock();
        return .unsupported;
    }
    const epoch_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.exec_epoch);
    const target_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.interrupt_target);
    const cur_epoch = epoch_ptr.load(.monotonic);
    const target_epoch = if (cur_epoch % 2 == 1) cur_epoch else cur_epoch + 1;
    _ = target_ptr.fetchMax(target_epoch, .monotonic);
    const p: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    _ = p.fetchOr(1, .monotonic);
    control_registry.syncFastBitsLocked(state);
    registry_mutex.unlock();
    syncV8Control(instance_id, false);
    return .ok;
}

test "instance interrupt support follows the selected backend" {
    try std.testing.expect(supportsMidScriptUserInterruptForBackend(.quickjs_ng, false));
    try std.testing.expect(supportsMidScriptUserInterruptForBackend(.quickjs, false));
    try std.testing.expect(!supportsMidScriptUserInterruptForBackend(.jsc, false));
    try std.testing.expect(supportsMidScriptUserInterruptForBackend(.jsc, true));
    try std.testing.expect(!supportsMidScriptUserInterruptForBackend(.escargot, true));
    try std.testing.expect(!supportsMidScriptUserInterruptForBackend(.hermes, true));
    try std.testing.expect(!supportsMidScriptUserInterruptForBackend(.jsvm, true));
    try std.testing.expect(supportsMidScriptUserInterruptForBackend(.v8, true));
}

test "reused instance ids use the backend saved with each interrupt state" {
    const reused_id = std.math.maxInt(i32) - 11;
    var old_state = InterruptState{ .instance_id = reused_id, .backend_tag = .jsc };
    var new_state = InterruptState{ .instance_id = reused_id, .backend_tag = .quickjs_ng };
    try std.testing.expect(!supportsMidScriptUserInterruptForState(&old_state, false));
    try std.testing.expect(supportsMidScriptUserInterruptForState(&new_state, false));
    try std.testing.expect(supportsMidScriptUserInterruptForState(
        &InterruptState{ .instance_id = reused_id, .backend_tag = .jsc },
        true,
    ));
}

test "interrupt request observes a replacement state under the registry lock" {
    const id = std.math.maxInt(i32) - 12;
    const old_state = try std.testing.allocator.create(InterruptState);
    old_state.* = .{ .instance_id = id, .backend_tag = .jsc };
    defer std.testing.allocator.destroy(old_state);
    const replacement = try std.testing.allocator.create(InterruptState);
    replacement.* = .{ .instance_id = id, .backend_tag = .quickjs_ng };
    defer std.testing.allocator.destroy(replacement);

    const Probe = struct {
        instance_id: i32,
        accepted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            self.accepted.store(requestInterrupt(self.instance_id), .release);
        }
    };
    var probe = Probe{ .instance_id = id };

    registry_mutex.lock();
    const saved_registry = registry.*;
    registry.* = std.AutoHashMap(i32, *InterruptState).init(std.testing.allocator);
    defer {
        registry_mutex.lock();
        registry.deinit();
        registry.* = saved_registry;
        registry_mutex.unlock();
    }
    registry.put(id, old_state) catch {
        registry_mutex.unlock();
        return error.OutOfMemory;
    };
    const thread = std.Thread.spawn(.{}, Probe.run, .{&probe}) catch {
        _ = registry.remove(id);
        registry_mutex.unlock();
        return error.ThreadSpawnFailed;
    };
    if (registry.fetchRemove(id) == null) {
        registry_mutex.unlock();
        thread.join();
        return error.MissingOriginalState;
    }
    registry.put(id, replacement) catch {
        registry_mutex.unlock();
        thread.join();
        _ = takeState(id);
        return error.OutOfMemory;
    };
    registry_mutex.unlock();
    thread.join();

    const current = takeState(id) orelse return error.MissingReplacementState;
    try std.testing.expect(current == replacement);
    try std.testing.expect(probe.accepted.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), old_state.interrupt_requested);
    try std.testing.expectEqual(@as(u8, 1), replacement.interrupt_requested);
}

test "instance control registration rejects stale state and serializes first registration" {
    const id = std.math.maxInt(i32) - 13;
    // Use the default allocator because spawned worker threads allocate via inst.allocator.
    try std.testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const inst = instance_map.getInstance(id) orelse return error.MissingInstance;
    registry_mutex.lock();
    const state = registry.get(id) orelse {
        registry_mutex.unlock();
        return error.MissingInterruptState;
    };
    const generation = state.generation;
    const backend_tag = state.backend_tag;
    state.generation +%= 1;
    registry_mutex.unlock();
    try std.testing.expect(!initForInstance(id, inst));

    registry_mutex.lock();
    state.generation = generation;
    state.backend_tag = if (backend_tag == .jsc) .quickjs_ng else .jsc;
    registry_mutex.unlock();
    try std.testing.expect(!initForInstance(id, inst));

    registry_mutex.lock();
    state.backend_tag = backend_tag;
    state.handler_status = .removing;
    registry_mutex.unlock();
    try std.testing.expect(!initForInstance(id, inst));

    registry_mutex.lock();
    state.handler_status = .ready;
    registry_mutex.unlock();
    try std.testing.expect(deinit(id));

    const Probe = struct {
        id: i32,
        inst: *instance_map.EngineInstance,
        start: *std.atomic.Value(bool),
        succeeded: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            while (!self.start.load(.acquire)) std.Thread.yield() catch {};
            self.succeeded.store(initForInstance(self.id, self.inst), .release);
        }
    };
    var start = std.atomic.Value(bool).init(false);
    var first = Probe{ .id = id, .inst = inst, .start = &start };
    var second = Probe{ .id = id, .inst = inst, .start = &start };
    const first_thread = try std.Thread.spawn(.{}, Probe.run, .{&first});
    const second_thread = std.Thread.spawn(.{}, Probe.run, .{&second}) catch {
        start.store(true, .release);
        first_thread.join();
        return error.ThreadSpawnFailed;
    };
    start.store(true, .release);
    first_thread.join();
    second_thread.join();

    try std.testing.expect(first.succeeded.load(.acquire));
    try std.testing.expect(second.succeeded.load(.acquire));
    try std.testing.expect(initForInstance(id, inst));
}

test "public deinit lease serializes with engine destruction and id reuse" {
    const id = std.math.maxInt(i32) - 14;
    // Use the default allocator because spawned worker threads destroy via inst.allocator.
    try std.testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    const Probe = struct {
        id: i32,
        start: *std.atomic.Value(bool),

        fn runDeinit(self: *@This()) void {
            while (!self.start.load(.acquire)) std.Thread.yield() catch {};
            _ = deinit(self.id);
        }

        fn destroy(self: *@This()) void {
            while (!self.start.load(.acquire)) std.Thread.yield() catch {};
            engine.destroy(self.id);
        }
    };
    var start = std.atomic.Value(bool).init(false);
    var probe = Probe{ .id = id, .start = &start };
    const deinit_thread = try std.Thread.spawn(.{}, Probe.runDeinit, .{&probe});
    const destroy_thread = std.Thread.spawn(.{}, Probe.destroy, .{&probe}) catch {
        start.store(true, .release);
        deinit_thread.join();
        engine.destroy(id);
        return error.ThreadSpawnFailed;
    };
    start.store(true, .release);
    deinit_thread.join();
    destroy_thread.join();

    try std.testing.expect(instance_map.getInstance(id) == null);
    try std.testing.expect(engine.create(id, .{}));
    try std.testing.expect(deinit(id));
}

test "failed registration cleanup owns state while deinit waits for init waiters" {
    const id = std.math.maxInt(i32) - 15;
    try std.testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    try std.testing.expect(deinit(id));

    const inst = instance_map.getInstance(id) orelse return error.MissingInstance;
    const Gate = struct {
        mutex: sync.Mutex = .{},
        changed: sync.Condition = .init,
        installer_entered: bool = false,
        installer_done: bool = false,
        release_installer: bool = false,
        failure_published: bool = false,
        release_cleanup: bool = false,
        deinit_waiting_install: bool = false,
        deinit_waits_after_failure: usize = 0,
        deinit_done: bool = false,
        installer_result: bool = true,
        init_result: bool = true,
        deinit_result: bool = true,

        fn failInstall(_: *instance_map.EngineInstance, _: *InterruptState, context: ?*anyopaque) bool {
            const gate: *@This() = @ptrCast(@alignCast(context.?));
            gate.mutex.lock();
            gate.installer_entered = true;
            gate.changed.broadcast();
            while (!gate.release_installer) gate.changed.wait(&gate.mutex);
            gate.mutex.unlock();
            return false;
        }

        fn pauseAfterFailure(context: ?*anyopaque) void {
            const gate: *@This() = @ptrCast(@alignCast(context.?));
            gate.mutex.lock();
            gate.failure_published = true;
            gate.changed.broadcast();
            while (!gate.release_cleanup) gate.changed.wait(&gate.mutex);
            gate.mutex.unlock();
        }
    };
    const WaitContext = struct { gate: *Gate, state: *InterruptState };
    const CountingAllocator = struct {
        allocs: std.atomic.Value(usize) = .init(0),
        frees: std.atomic.Value(usize) = .init(0),

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = alloc,
                    .resize = resize,
                    .remap = remap,
                    .free = free,
                },
            };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = std.heap.page_allocator.rawAlloc(len, alignment, ret_addr) orelse return null;
            _ = self.allocs.fetchAdd(1, .monotonic);
            return ptr;
        }

        fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            return std.heap.page_allocator.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            return std.heap.page_allocator.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.heap.page_allocator.rawFree(memory, alignment, ret_addr);
            _ = self.frees.fetchAdd(1, .monotonic);
        }
    };
    const Probe = struct {
        id: i32,
        inst: *instance_map.EngineInstance,
        gate: *Gate,
        wait_context: WaitContext,
        state_allocator: std.mem.Allocator,

        fn observeDeinitWait(context: ?*anyopaque) void {
            const wait_context: *WaitContext = @ptrCast(@alignCast(context.?));
            const gate = wait_context.gate;
            gate.mutex.lock();
            if (wait_context.state.handler_status == .installing) gate.deinit_waiting_install = true;
            if (wait_context.state.handler_status == .failed and wait_context.state.registration_waiters == 0) {
                gate.deinit_waits_after_failure += 1;
            }
            gate.changed.broadcast();
            gate.mutex.unlock();
        }

        fn runInstaller(self: *@This()) void {
            const installed = initForInstanceWithHooks(
                self.id,
                self.inst,
                self.state_allocator,
                @ptrCast(self.gate),
                Gate.failInstall,
                Gate.pauseAfterFailure,
            );
            self.gate.mutex.lock();
            self.gate.installer_result = installed;
            self.gate.installer_done = true;
            self.gate.changed.broadcast();
            self.gate.mutex.unlock();
        }

        fn runInitWaiter(self: *@This()) void {
            const initialized = initForInstance(self.id, self.inst);
            self.gate.mutex.lock();
            self.gate.init_result = initialized;
            self.gate.changed.broadcast();
            self.gate.mutex.unlock();
        }

        fn runDeinitWaiter(self: *@This()) void {
            const removed = deinitForInstanceWithWaitObserver(
                self.id,
                self.inst,
                self.state_allocator,
                @ptrCast(&self.wait_context),
                observeDeinitWait,
            );
            self.gate.mutex.lock();
            self.gate.deinit_result = removed;
            self.gate.deinit_done = true;
            self.gate.changed.broadcast();
            self.gate.mutex.unlock();
        }
    };

    // Avoid SafeAllocator's MachO stack-trace capture on spawned threads (triggers a Zig 0.17.0 arm64 compact-unwind crash/deadlock on macOS).
    var counting = CountingAllocator{};
    var gate = Gate{};
    var probe = Probe{ .id = id, .inst = inst, .gate = &gate, .wait_context = undefined, .state_allocator = counting.allocator() };
    const installer_thread = try std.Thread.spawn(.{}, Probe.runInstaller, .{&probe});
    gate.mutex.lock();
    while (!gate.installer_entered and !gate.installer_done) gate.changed.wait(&gate.mutex);
    const installer_entered = gate.installer_entered;
    gate.mutex.unlock();
    if (!installer_entered) {
        installer_thread.join();
        return error.InstallerNotCalled;
    }

    registry_mutex.lock();
    const state = registry.get(id) orelse {
        registry_mutex.unlock();
        gate.mutex.lock();
        gate.release_installer = true;
        gate.release_cleanup = true;
        gate.changed.broadcast();
        gate.mutex.unlock();
        installer_thread.join();
        return error.MissingInterruptState;
    };
    probe.wait_context = .{ .gate = &gate, .state = state };
    registry_mutex.unlock();

    const init_thread = std.Thread.spawn(.{}, Probe.runInitWaiter, .{&probe}) catch {
        gate.mutex.lock();
        gate.release_installer = true;
        gate.changed.broadcast();
        while (!gate.failure_published) gate.changed.wait(&gate.mutex);
        gate.release_cleanup = true;
        gate.changed.broadcast();
        gate.mutex.unlock();
        installer_thread.join();
        return error.ThreadSpawnFailed;
    };
    registry_mutex.lock();
    while (state.registration_waiters != 1) registry_condition.wait(registry_mutex);
    registry_mutex.unlock();

    const deinit_thread = std.Thread.spawn(.{}, Probe.runDeinitWaiter, .{&probe}) catch {
        gate.mutex.lock();
        gate.release_installer = true;
        gate.changed.broadcast();
        while (!gate.failure_published) gate.changed.wait(&gate.mutex);
        gate.release_cleanup = true;
        gate.changed.broadcast();
        gate.mutex.unlock();
        init_thread.join();
        installer_thread.join();
        return error.ThreadSpawnFailed;
    };
    gate.mutex.lock();
    while (!gate.deinit_waiting_install and !gate.deinit_done) gate.changed.wait(&gate.mutex);
    gate.release_installer = true;
    gate.changed.broadcast();
    while (!gate.failure_published) gate.changed.wait(&gate.mutex);
    while (gate.deinit_waits_after_failure == 0 and !gate.deinit_done) gate.changed.wait(&gate.mutex);
    const deinit_escaped_cleanup = gate.deinit_done;
    gate.release_cleanup = true;
    gate.changed.broadcast();
    gate.mutex.unlock();

    init_thread.join();
    deinit_thread.join();
    installer_thread.join();

    try std.testing.expect(!deinit_escaped_cleanup);
    try std.testing.expect(gate.deinit_waits_after_failure != 0);
    try std.testing.expect(!gate.installer_result);
    try std.testing.expect(!gate.init_result);
    try std.testing.expect(!gate.deinit_result);
    registry_mutex.lock();
    const still_registered = registry.get(id) != null;
    registry_mutex.unlock();
    try std.testing.expect(!still_registered);
    try std.testing.expectEqual(counting.allocs.load(.monotonic), counting.frees.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), counting.allocs.load(.monotonic));
}

/// Clear a pending user interrupt. Lifecycle shutdown owns a separate bit, so this cannot resume a script that is being stopped.
pub fn clearInterrupt(instance_id: i32) bool {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return false;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return false;
    }
    const p: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    const remaining_flags = p.fetchAnd(~@as(u8, 1), .monotonic) & ~@as(u8, 1);
    control_registry.syncFastBitsLocked(state);
    registry_mutex.unlock();
    // Unwatch only — do not evaluate here (may race a live mid-script eval).
    // Sticky Timeout AsyncBreak from stop/destroy is drained in clearStopInterrupt after join.
    hermesWatchTimeLimit(instance_id, 0);
    _ = remaining_flags;
    syncV8Control(instance_id, true);
    return true;
}

/// Request an interrupt owned by lifecycle shutdown without clearing a caller's explicit interrupt request or a configured deadline.
pub fn requestStopInterrupt(instance_id: i32) bool {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return false;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return false;
    }
    const p: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    _ = p.fetchOr(2, .monotonic);
    control_registry.syncFastBitsLocked(state);
    registry_mutex.unlock();
    hermesTriggerTimeout(instance_id);
    syncV8Control(instance_id, false);
    return true;
}

pub fn requestTeardownInterrupt(instance_id: i32, generation: u64) bool {
    if (!requestStopInterrupt(instance_id)) return false;
    hermesTriggerTeardownTimeout(instance_id, generation);
    if (comptime backend.active_traits.supports_v8_interrupt) {
        v8_sync_mu.lock();
        defer v8_sync_mu.unlock();
        v8TriggerTeardownTerminate(instance_id, generation);
    }
    return true;
}

/// A generation-scoped host shutdown is terminal for this runtime generation. Engine-thread stop/restart paths may clear their bit, so this uses a separate bit that is cleared only when runtime-control state is destroyed.
pub fn requestShutdownCancel(instance_id: i32) bool {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return false;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return false;
    }
    cancelShutdownState(state);
    registry_mutex.unlock();
    syncV8Control(instance_id, false);
    return true;
}

fn cancelShutdownState(state: *InterruptState) void {
    @atomicStore(ShutdownPhase, &state.shutdown_phase, .cancelled, .release);
    const flag: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    _ = flag.fetchOr(4, .monotonic);
    control_registry.syncFastBitsLocked(state);
}

fn refreshShutdown(state: *InterruptState, now: u64) void {
    if (state.shutdown_phase != .closing and state.shutdown_phase != .sealed) return;
    const deadline: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.shutdown_deadline_ms);
    const at = deadline.load(.monotonic);
    if (at != 0 and now >= at) cancelShutdownState(state);
}

/// Arm the generation's graceful-shutdown deadline without discarding messages already in a host transport. Repeated begins never extend the first deadline; the host sends its final fence through that same transport before sealing core submission.
pub fn beginShutdown(instance_id: i32, millis: u64) bool {
    if (millis == 0) return false;
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return false;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return false;
    }
    const now: u64 = @intCast(io.monotonicMilliseconds());
    refreshShutdown(state, now);
    if (state.shutdown_phase != .open) {
        const active = state.shutdown_phase == .closing or state.shutdown_phase == .sealed;
        registry_mutex.unlock();
        return active;
    }
    const deadline: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.shutdown_deadline_ms);
    deadline.store(std.math.add(u64, now, millis) catch std.math.maxInt(u64), .monotonic);
    @atomicStore(ShutdownPhase, &state.shutdown_phase, .closing, .release);
    control_registry.syncFastBitsLocked(state);
    registry_mutex.unlock();
    if (comptime backend.active_traits.supports_v8_interrupt) {
        v8_sync_mu.lock();
        defer v8_sync_mu.unlock();
        v8SyncDeadline(instance_id);
    }
    return true;
}

pub fn shutdownStatus(instance_id: i32) ?ShutdownStatus {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const state = registry.get(instance_id) orelse return null;
    if (!isHandlerReady(state)) return null;
    const now: u64 = @intCast(io.monotonicMilliseconds());
    refreshShutdown(state, now);
    const deadline: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.shutdown_deadline_ms);
    return .{ .phase = state.shutdown_phase, .remaining_ms = deadline.load(.monotonic) -| now };
}

/// User submissions remain admissible until the final transport marker seals the core FIFO. Internal dispatch and destruction retain their existing admission rules.
pub fn canSubmit(instance_id: i32) bool {
    const status = shutdownStatus(instance_id) orelse return false;
    return status.phase == .open or status.phase == .closing;
}

/// Sealed shutdown rejects fresh synchronous VM entry while allowing already-admitted queue turns and their nested host callbacks to finish.
pub fn canEnterExecution(instance_id: i32) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const state = registry.get(instance_id) orelse return true;
    if (!isHandlerReady(state)) return false;
    if (state.shutdown_phase == .closing or state.shutdown_phase == .sealed) {
        refreshShutdown(state, @intCast(io.monotonicMilliseconds()));
    }
    return state.shutdown_phase == .open or state.shutdown_phase == .closing or @atomicLoad(usize, &state.budget_depth, .acquire) != 0;
}

/// Called in the same instance admission critical section, only after the final fence has successfully entered the FIFO.
pub fn sealShutdown(instance_id: i32) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const state = registry.get(instance_id) orelse return false;
    if (!isHandlerReady(state)) return false;
    refreshShutdown(state, @intCast(io.monotonicMilliseconds()));
    if (state.shutdown_phase != .closing) return false;
    @atomicStore(ShutdownPhase, &state.shutdown_phase, .sealed, .release);
    control_registry.syncFastBitsLocked(state);
    return true;
}

/// A completed fence reports queue progress rather than script success. Its caller runs after the preceding task's microtask checkpoint.
pub fn completeShutdownDrain(instance_id: i32) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const state = registry.get(instance_id) orelse return false;
    if (!isHandlerReady(state)) return false;
    refreshShutdown(state, @intCast(io.monotonicMilliseconds()));
    if (state.shutdown_phase != .sealed) return false;
    @atomicStore(ShutdownPhase, &state.shutdown_phase, .drained, .release);
    control_registry.syncFastBitsLocked(state);
    return true;
}

pub fn clearStopInterrupt(instance_id: i32) bool {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return false;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return false;
    }
    const p: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    const remaining_flags = p.fetchAnd(~@as(u8, 2), .monotonic) & ~@as(u8, 2);
    control_registry.syncFastBitsLocked(state);
    registry_mutex.unlock();
    // threadStop → requestStopInterrupt → asyncTriggerTimeout is sticky on Hermes.
    hermesWatchTimeLimit(instance_id, 0);
    hermesDrainAsyncTimeout(instance_id);
    _ = remaining_flags;
    syncV8Control(instance_id, true);
    return true;
}

fn armJscWatchdogShortLimit(instance_id: i32, millis: u64) void {
    if (comptime !backend.active_traits.supports_jsc_interrupt) return;
    const lease = instance_map.beginControlPlane(instance_id) orelse return;
    defer lease.end();
    const inst = lease.inst;
    const jsc_mod = @import("../backend/jsc.zig");

    registry_mutex.lock();
    const state = registry.get(instance_id);
    const interrupt_state = state orelse {
        registry_mutex.unlock();
        return;
    };
    if (!isHandlerReady(interrupt_state) or
        interrupt_state.instance_id != instance_id or
        interrupt_state.generation != inst.generation or
        interrupt_state.backend_tag != backend.backendToC(inst.backendTag()))
    {
        registry_mutex.unlock();
        return;
    }
    interrupt_state.active_handler_users += 1;
    registry_mutex.unlock();
    defer {
        registry_mutex.lock();
        std.debug.assert(interrupt_state.active_handler_users != 0);
        interrupt_state.active_handler_users -= 1;
        registry_condition.broadcast();
        registry_mutex.unlock();
    }

    const period_sec = @as(f64, @floatFromInt(millis)) / 1000.0;
    if (comptime backend.active_traits.supports_jsc_interrupt) {
        const jsc_state: *jsc_mod.JscInterruptState = @ptrCast(interrupt_state);
        const group = jsc_mod.jsc.JSContextGetGroup(@ptrCast(inst.engine_handles.ctx));
        jsc_mod.jscArmWatchdogPeriod(group, jsc_state, period_sec);
    }
}

/// Set an execution time limit in milliseconds. Passing 0 disables the limit. Thread-safe. Returns false if not initialized.
///
/// Deadlines expire automatically when monotonic time passes `now + millis` and do not leave a sticky interrupt flag. Setting a non-zero time limit establishes a new execution window and automatically clears any stale user interrupt flag.
///
/// Enforcement precision varies by backend: QuickJS checks interrupts at bytecode safe points (every ~10,000 opcode ticks, sub-millisecond in compute loops); JavaScriptCore (JSC) relies on a watchdog timer checking thread CPU time at min(remaining, 50ms) intervals (clamped to >= 5ms).
/// Owner-thread fast path for re-arming a non-zero relative execution limit when deadline tracking is already active and no interrupt is pending. Deadline updates are serialized with registry_mutex.
pub fn trySetExecutionTimeLimitFast(inst: *instance_map.EngineInstance, millis: u64) ?u64 {
    if (millis == 0) return null;
    if (comptime backend.isV8Backend(backend.active_backend)) return null;
    const state = @atomicLoad(?*InterruptState, &inst.control_state, .acquire) orelse return null;
    if (state.cooperative) return null;
    if (@atomicLoad(HandlerStatus, &state.handler_status, .acquire) != .ready) return null;
    if (@atomicLoad(u8, &state.interrupt_requested, .acquire) != 0) return null;
    const fast_bits = @atomicLoad(u32, &state.fast_abort_bits, .acquire);
    const want_mask = control_registry.FAST_ABORT_DEADLINE | control_registry.FAST_ABORT_INTERRUPT;
    if ((fast_bits & want_mask) != control_registry.FAST_ABORT_DEADLINE) return null;
    if ((inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_ABORT) == 0) return null;
    // Serialize with thread-safe setExecutionTimeLimit so a concurrent disable cannot clear
    // FAST_ABORT_DEADLINE / OP_FLAG_ABORT between the guard checks and the deadline store.
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const locked_state = registry.get(inst.instance_id) orelse return null;
    if (locked_state != state) return null;
    if (state.cooperative) return null;
    if (@atomicLoad(HandlerStatus, &state.handler_status, .acquire) != .ready) return null;
    if (@atomicLoad(u8, &state.interrupt_requested, .acquire) != 0) return null;
    const locked_bits = @atomicLoad(u32, &state.fast_abort_bits, .acquire);
    if ((locked_bits & want_mask) != control_registry.FAST_ABORT_DEADLINE) return null;
    if ((inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_ABORT) == 0) return null;
    const now: u64 = @intCast(io.monotonicMilliseconds());
    const deadline = std.math.add(u64, now, millis) catch std.math.maxInt(u64);
    const p: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.deadline_ms);
    p.store(deadline, .release);
    control_registry.syncFastBitsLocked(state);
    return deadline;
}

/// Owner-thread lock-free fast path for clearing an interrupt when none is pending.
pub fn tryClearInterruptFast(inst: *instance_map.EngineInstance) bool {
    if (comptime backend.isV8Backend(backend.active_backend)) return false;
    const state = @atomicLoad(?*InterruptState, &inst.control_state, .acquire) orelse return false;
    if (@atomicLoad(HandlerStatus, &state.handler_status, .acquire) != .ready) return false;
    if (@atomicLoad(u8, &state.interrupt_requested, .acquire) != 0) return false;
    const fast_bits = @atomicLoad(u32, &state.fast_abort_bits, .acquire);
    return (fast_bits & control_registry.FAST_ABORT_INTERRUPT) == 0;
}

pub fn setExecutionTimeLimit(instance_id: i32, millis: u64) bool {
    return setExecutionTimeLimitStatus(instance_id, millis) == .ok;
}

pub fn setExecutionTimeLimitStatus(instance_id: i32, millis: u64) ControlRequestResult {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return .not_found;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return .not_found;
    }
    if (millis != 0 and (state.cooperative or jscPollingControlsUnavailable(state))) {
        registry_mutex.unlock();
        return .unsupported;
    }
    const p: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.deadline_ms);
    if (millis == 0) {
        p.store(0, .monotonic);
        control_registry.syncFastBitsLocked(state);
        registry_mutex.unlock();
        syncV8Control(instance_id, true);
        return .ok;
    }
    const now: u64 = @intCast(io.monotonicMilliseconds());
    // Saturate instead of wrapping: an absurdly large `millis` must mean "effectively no deadline", never wrap to an already-expired one.
    const deadline = std.math.add(u64, now, millis) catch std.math.maxInt(u64);
    p.store(deadline, .monotonic);
    // Setting a fresh execution time limit establishes a new execution window; clear any stale user interrupt flag so the upcoming execution is not prematurely aborted.
    const req_ptr: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    _ = req_ptr.fetchAnd(~@as(u8, 1), .monotonic);
    control_registry.syncFastBitsLocked(state);
    registry_mutex.unlock();
    syncV8Control(instance_id, true);
    return .ok;
}

/// Configure a deadline applied to each outer VM entry. Zero disables it; idle time never consumes this budget.
pub fn setExecutionBudget(instance_id: i32, millis: u64) bool {
    return setExecutionBudgetStatus(instance_id, millis) == .ok;
}

pub fn setExecutionBudgetStatus(instance_id: i32, millis: u64) ControlRequestResult {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return .not_found;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return .not_found;
    }
    if (millis != 0 and (state.cooperative or jscPollingControlsUnavailable(state))) {
        registry_mutex.unlock();
        return .unsupported;
    }
    @import("../platform/atomic64.zig").storeU64(&state.budget_millis, millis, .release);
    if (millis != 0) {
        const req_ptr: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
        _ = req_ptr.fetchAnd(~@as(u8, 1), .monotonic);
    }
    control_registry.syncFastBitsLocked(state);
    registry_mutex.unlock();
    syncV8Control(instance_id, true);
    return .ok;
}

/// Nested VM entries retain the first deadline so a callback cannot extend its caller's budget.
pub fn beginExecutionBudget(instance_id: i32) bool {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return false;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return false;
    }
    var short_budget_millis: u64 = 0;
    var outer_entry = false;
    if (@atomicLoad(usize, &state.budget_depth, .acquire) == 0) {
        outer_entry = true;
        const epoch_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.exec_epoch);
        const cur = epoch_ptr.load(.monotonic);
        const next_odd = if (cur % 2 == 0) cur + 1 else cur + 2;
        epoch_ptr.store(next_odd, .monotonic);
        if (state.budget_millis != 0) {
            const now: u64 = @intCast(io.monotonicMilliseconds());
            const deadline: u64 = std.math.add(u64, now, state.budget_millis) catch std.math.maxInt(u64);
            const deadline_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.budget_deadline_ms);
            deadline_ptr.store(deadline, .monotonic);
            control_registry.syncFastBitsLocked(state);
            if (state.budget_millis < 50) short_budget_millis = state.budget_millis;
        }
    }
    _ = @atomicRmw(usize, &state.budget_depth, .Add, 1, .acq_rel);
    registry_mutex.unlock();

    if (short_budget_millis != 0) {
        armJscWatchdogShortLimit(instance_id, short_budget_millis);
    }
    if (outer_entry) {
        if (comptime backend.active_traits.supports_v8_interrupt) {
            if (remainingEffectiveExecutionLimitMillis(instance_id) != null) {
                v8_sync_mu.lock();
                defer v8_sync_mu.unlock();
                v8SyncDeadline(instance_id);
            }
            if (@import("../inspector/sample_hook.zig").load() != null) {
                v8SetSampleWatch(instance_id, true);
            }
        }
    }
    return true;
}

pub fn endExecutionBudget(instance_id: i32) void {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return;
    }
    const prev_depth = @atomicRmw(usize, &state.budget_depth, .Sub, 1, .acq_rel);
    std.debug.assert(prev_depth != 0);
    var outer_exit = false;
    if (prev_depth == 1) {
        outer_exit = true;
        const epoch_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.exec_epoch);
        const cur = epoch_ptr.load(.monotonic);
        const next_even = if (cur % 2 == 1) cur + 1 else cur + 2;
        epoch_ptr.store(next_even, .monotonic);
        const deadline_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.budget_deadline_ms);
        deadline_ptr.store(0, .monotonic);
        control_registry.syncFastBitsLocked(state);
    }
    registry_mutex.unlock();
    if (outer_exit) {
        if (comptime backend.active_traits.supports_v8_interrupt) {
            v8SetSampleWatch(instance_id, false);
            syncV8Control(instance_id, true);
        }
    }
}

/// Fast owner-thread check avoiding registry_mutex when runtime is open and no per-entry budget is armed.
pub inline fn canEnterFast(ctrl: *const InterruptState) bool {
    if (comptime backend.active_traits.supports_v8_interrupt) {
        if (@import("../inspector/sample_hook.zig").load() != null) return false;
    }
    const fast_bits = @atomicLoad(u32, &ctrl.fast_abort_bits, .acquire);
    const block_mask = if (comptime backend.active_traits.supports_v8_interrupt)
        control_registry.FAST_ENTER_BLOCK_MASK | control_registry.FAST_ABORT_DEADLINE
    else
        control_registry.FAST_ENTER_BLOCK_MASK;
    if ((fast_bits & block_mask) == 0) return true;
    if (comptime backend.active_traits.supports_v8_interrupt) {
        if ((fast_bits & control_registry.FAST_ABORT_DEADLINE) != 0) return false;
    }
    if (@atomicLoad(HandlerStatus, &ctrl.handler_status, .acquire) != .ready) return false;
    if (@atomicLoad(ShutdownPhase, &ctrl.shutdown_phase, .acquire) != .open) return false;
    return @import("../platform/atomic64.zig").loadU64(&ctrl.budget_millis, .acquire) == 0;
}

/// Owner-thread fast depth tracking when budget_millis == 0.
pub inline fn beginExecutionDepthFast(ctrl: *InterruptState) void {
    _ = @atomicRmw(usize, &ctrl.budget_depth, .Add, 1, .acq_rel);
}

pub inline fn endExecutionDepthFast(ctrl: *InterruptState) void {
    const prev_depth = @atomicRmw(usize, &ctrl.budget_depth, .Sub, 1, .acq_rel);
    std.debug.assert(prev_depth != 0);
}

pub const FAST_ABORT_ANY: u32 = control_registry.FAST_ABORT_ANY;

/// Check whether an active execution turn must abort due to interrupt, shutdown cancellation, or expired deadline without locking the registry.
pub inline fn shouldAbortFast(ctrl: *const InterruptState) bool {
    if ((@atomicLoad(u32, &ctrl.fast_abort_bits, .acquire) & FAST_ABORT_ANY) == 0) return false;
    return shouldAbortSlow(ctrl);
}

noinline fn shouldAbortSlow(ctrl: *const InterruptState) bool {
    if (@atomicLoad(u8, &ctrl.interrupt_requested, .monotonic) != 0) return true;
    const phase = @atomicLoad(ShutdownPhase, &ctrl.shutdown_phase, .acquire);
    if (phase == .cancelled or phase == .drained) return true;
    const d1 = @import("../platform/atomic64.zig").loadU64(&ctrl.deadline_ms, .monotonic);
    const d2 = @import("../platform/atomic64.zig").loadU64(&ctrl.budget_deadline_ms, .monotonic);
    const d3 = @import("../platform/atomic64.zig").loadU64(&ctrl.shutdown_deadline_ms, .monotonic);
    if (d1 != 0 or d2 != 0 or d3 != 0) {
        const now: u64 = @intCast(io.monotonicMilliseconds());
        if ((d1 != 0 and now >= d1) or (d2 != 0 and now >= d2) or (d3 != 0 and now >= d3)) return true;
    }
    return false;
}

/// Absolute monotonic deadline snapshot. Null means no configured limit.
pub fn executionDeadlineMillis(instance_id: i32) ?u64 {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return null;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return null;
    }
    const p: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.deadline_ms);
    const deadline = p.load(.monotonic);
    registry_mutex.unlock();
    return if (deadline == 0) null else deadline;
}

/// Earliest deadline across the absolute time limit, active VM-entry budget, and shutdown grace period. This leaves executionDeadlineMillis as the absolute-limit query for existing callers.
pub fn effectiveExecutionDeadlineMillis(instance_id: i32) ?u64 {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const state = registry.get(instance_id) orelse return null;
    if (!isHandlerReady(state)) return null;
    const manual_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.deadline_ms);
    const budget_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.budget_deadline_ms);
    const manual = manual_ptr.load(.monotonic);
    const budget = budget_ptr.load(.monotonic);
    const shutdown_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.shutdown_deadline_ms);
    const shutdown = shutdown_ptr.load(.monotonic);
    var earliest: u64 = 0;
    for ([_]u64{ manual, budget, shutdown }) |deadline| {
        if (deadline != 0 and (earliest == 0 or deadline < earliest)) earliest = deadline;
    }
    return if (earliest == 0) null else earliest;
}

pub fn remainingEffectiveExecutionLimitMillis(instance_id: i32) ?u64 {
    const deadline = effectiveExecutionDeadlineMillis(instance_id) orelse return null;
    const now: u64 = @intCast(io.monotonicMilliseconds());
    return if (now >= deadline) 0 else deadline - now;
}

/// True when a hard abort (user interrupt, lifecycle stop, manual execution time limit, or shutdown deadline) has fired, as distinct from a per-entry soft execution budget.
pub fn isHardInterruptOrManualLimitExpired(instance_id: i32) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const state = registry.get(instance_id) orelse return false;
    if (!isHandlerReady(state)) return false;
    const intr: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    if (intr.load(.monotonic) != 0) return true;
    const manual_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.deadline_ms);
    const shutdown_ptr: *@import("../platform/atomic64.zig").Value(u64) = @ptrCast(&state.shutdown_deadline_ms);
    const manual = manual_ptr.load(.monotonic);
    const shutdown = shutdown_ptr.load(.monotonic);
    if (manual == 0 and shutdown == 0) return false;
    const now: u64 = @intCast(io.monotonicMilliseconds());
    return (manual != 0 and now >= manual) or (shutdown != 0 and now >= shutdown);
}

/// True when a caller-requested interrupt bit is set. Lifecycle stop uses a separate bit (`isStopRequested`); do not treat stop as a user interrupt — waiters must report teardown as instance-gone.
pub fn isInterruptRequested(instance_id: i32) bool {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return false;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return false;
    }
    const p: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    const requested = (p.load(.monotonic) & 1) != 0;
    registry_mutex.unlock();
    return requested;
}

/// True when lifecycle shutdown has requested an interrupt. This is separate from a caller-requested interrupt so waiters can report instance teardown rather than treating a stopped runtime as a user cancellation.
pub fn isStopRequested(instance_id: i32) bool {
    registry_mutex.lock();
    const state = registry.get(instance_id) orelse {
        registry_mutex.unlock();
        return false;
    };
    if (!isHandlerReady(state)) {
        registry_mutex.unlock();
        return false;
    }
    const p: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
    const requested = (p.load(.monotonic) & 2) != 0;
    registry_mutex.unlock();
    return requested;
}

pub const runGc = observation.runGc;
pub const setMemoryLimit = observation.setMemoryLimit;
pub const requestIdleGc = observation.requestIdleGc;
pub const noteIdle = observation.noteIdle;
pub const idleCollectionCount = observation.idleCollectionCount;
pub const getMemoryUsage = observation.getMemoryUsage;
