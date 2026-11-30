//! Engine instance lifecycle.
//!
//! Safety contract: all operations on a given instance_id MUST happen on a single thread. The JS engine and its timer scheduler are not thread-safe per instance.

const std = @import("std");
const builtin = @import("builtin");
const backend = @import("backend.zig");
const instance_map = @import("runtime/instance_map.zig");
const timers = @import("runtime/timers.zig");
const types = @import("types.zig");
const debugger_mod = @import("inspector/debugger.zig");
const dispatch = @import("runtime/dispatch.zig");

const ActiveEngine = backend.ActiveEngine;

pub const EvalResult = types.EvalResult;
pub const instance_not_found_err = "Instance not found";
const unsupported_module_entry_err = "ES module operations are not supported for packed secondary instances";

fn missingInstanceResult() EvalResult {
    return .{ .result = null, .err = instance_not_found_err, .err_is_heap = false };
}

fn unsupportedModuleEntryResult() EvalResult {
    return .{ .result = null, .err = unsupported_module_entry_err, .err_is_heap = false };
}

/// A transport close can leave Inspector cleanup pending when its owner task could not be posted. Check again at the concrete evaluator boundary: the context is now admitted and any direct host evaluation must not execute with the former session's debugger hook still armed.
fn reconcileInspectorBeforeEvaluation(instance_id: i32) void {
    if (comptime @import("build_options").inspector) {
        if (@import("inspector/root.zig").state.hasPendingAsyncDepthReconciliation()) {
            @import("inspector/root.zig").debugger_cdp.reconcilePendingAsyncDepthOnOwner(instance_id);
        }
    }
}

var create_before_debugger_attach_hook_for_testing: ?*const fn (i32, ?*anyopaque) void = null;
var create_hook_context_for_testing: ?*anyopaque = null;
var create_after_insert_hook_for_testing: ?*const fn (i32, ?*anyopaque) void = null;
var create_after_insert_context_for_testing: ?*anyopaque = null;
var finish_eval_destroy_hook_for_testing: ?*const fn (i32, ?*anyopaque) void = null;
var finish_eval_destroy_context_for_testing: ?*anyopaque = null;
var before_teardown_claim_hook_for_testing: ?*const fn (i32, ?u64, ?*anyopaque) void = null;
var before_teardown_claim_context_for_testing: ?*anyopaque = null;
var before_owner_destroy_wait_hook_for_testing: ?*const fn (i32, u64, ?*anyopaque) void = null;
var before_owner_destroy_wait_context_for_testing: ?*anyopaque = null;

pub fn setCreateBeforeDebuggerAttachHookForTesting(hook: ?*const fn (i32, ?*anyopaque) void, ctx: ?*anyopaque) void {
    create_before_debugger_attach_hook_for_testing = hook;
    create_hook_context_for_testing = ctx;
}

pub fn setCreateAfterInsertHookForTesting(hook: ?*const fn (i32, ?*anyopaque) void, ctx: ?*anyopaque) void {
    create_after_insert_hook_for_testing = hook;
    create_after_insert_context_for_testing = ctx;
}

pub fn setFinishEvalDestroyHookForTesting(hook: ?*const fn (i32, ?*anyopaque) void, ctx: ?*anyopaque) void {
    if (!builtin.is_test) return;
    finish_eval_destroy_context_for_testing = ctx;
    finish_eval_destroy_hook_for_testing = hook;
}

pub fn setBeforeTeardownClaimHookForTesting(hook: ?*const fn (i32, ?u64, ?*anyopaque) void, ctx: ?*anyopaque) void {
    if (!builtin.is_test) return;
    before_teardown_claim_context_for_testing = ctx;
    before_teardown_claim_hook_for_testing = hook;
}

pub fn setBeforeOwnerDestroyWaitHookForTesting(hook: ?*const fn (i32, u64, ?*anyopaque) void, ctx: ?*anyopaque) void {
    if (!builtin.is_test) return;
    before_owner_destroy_wait_context_for_testing = ctx;
    before_owner_destroy_wait_hook_for_testing = hook;
}

/// End a JS entry lease and perform a destroy requested by one of its native callbacks only after the outermost entry has left the runtime.
pub fn finishEvalEntry(instance_id: i32, lease: @import("runtime/engine_thread.zig").EvalLease) void {
    const engine_thread = @import("runtime/engine_thread.zig");
    const deferred_generation = engine_thread.endEvalAndTakeDeferred(lease);
    resumeOwnerThreadJsTeardown(instance_id);
    if (deferred_generation) |generation| {
        if (builtin.is_test) {
            if (finish_eval_destroy_hook_for_testing) |hook| hook(instance_id, finish_eval_destroy_context_for_testing);
        }
        destroyForGeneration(instance_id, generation);
    }
}

pub const CreateError = error{
    InstanceAlreadyExists,
    BackendNotPacked,
    OutOfMemory,
    RuntimeInitFailed,
    ContextInitFailed,
    ResourceInitFailed,
    ExecutionCpuInitFailed,
    InstanceInsertFailed,
    TeardownWorkerStartFailed,
};

/// Convenience wrapper preserving boolean return for existing callers; calls createWithBackend with the active backend.
pub fn create(instance_id: i32, config: types.EngineConfig) bool {
    createWithBackend(instance_id, config, backend.active_backend) catch return false;
    return true;
}

/// Create-time engine select. `tag` must be packed into this artifact. The pack primary uses the monomorphic ActiveEngine path; other packed tags use erased handles + `backend_dispatch`.
pub fn createWithBackend(instance_id: i32, config: types.EngineConfig, tag: backend.BackendType) CreateError!void {
    try dispatch.ensureTeardownWorkerStarted();
    @import("runtime/scheduler_gate.zig").set(.{ .enter = @import("runtime/js_scheduler.zig").backendDrainAllowed, .leave = @import("runtime/js_scheduler.zig").backendDrainFinished });
    if (instance_map.getPtrs(instance_id) != null) return error.InstanceAlreadyExists;
    if (!backend.isPacked(tag)) return error.BackendNotPacked;

    const alloc = config.allocator orelse std.heap.c_allocator;
    const loop = event_loop.Driver.create(alloc) catch return error.OutOfMemory;
    errdefer loop.destroy();

    const backend_dispatch = @import("backend_dispatch.zig");

    if (tag == backend.active_backend) {
        const runtime = blk: {
            if (comptime backend.isHermesBackend(backend.active_backend)) {
                const build_opts = @import("build_options");
                const from_config: u64 = config.max_heap_size;
                const from_build: u64 = build_opts.hermes_max_heap;
                const max_heap: u64 = if (from_config != 0) from_config else from_build;
                break :blk @import("backend/hermes/lifecycle.zig").newRuntimeWithMaxHeap(max_heap);
            }
            break :blk ActiveEngine.newRuntime();
        } orelse return error.RuntimeInitFailed;
        errdefer ActiveEngine.freeRuntime(runtime);

        ActiveEngine.setMaxStackSize(runtime, config.max_stack_size);

        const ctx = ActiveEngine.newContext(runtime) orelse return error.ContextInitFailed;
        errdefer ActiveEngine.freeContext(ctx);

        ActiveEngine.setContextOpaque(ctx, @ptrFromInt(@as(usize, @intCast(@as(u32, @bitCast(instance_id))))));

        if (config.module_loader) |ml| {
            switch (backend.active_backend) {
                .quickjs, .quickjs_ng => {
                    const qjs_mod = @import("backend.zig").ActiveEngineModule;
                    qjs_mod.installModuleLoader(runtime, ml);
                },
                .jsc => {
                    const jsc_mod = @import("backend/jsc.zig");
                    jsc_mod.installModuleLoader(ctx, ml);
                },
                .escargot => {
                    if (comptime backend.isEscargotBackend(backend.active_backend)) {
                        @import("backend/escargot.zig").installModuleLoader(ctx, ml);
                    }
                },
                .hermes => {
                    if (comptime backend.isHermesBackend(backend.active_backend)) {
                        @import("backend/hermes.zig").installModuleLoader(ctx, ml);
                    }
                },
            }
        }

        ActiveEngine.registerConsole(ctx);
        ActiveEngine.registerTimers(ctx);

        const instance = alloc.create(instance_map.EngineInstance) catch return error.OutOfMemory;
        errdefer alloc.destroy(instance);

        const resources = @import("runtime/resource_limits.zig").Budget.create(alloc, config.resource_limits) orelse return error.ResourceInitFailed;
        errdefer resources.deinit();

        const execution_cpu = @import("runtime/execution_cpu.zig").Ledger.create(alloc) orelse return error.ExecutionCpuInitFailed;
        errdefer execution_cpu.close();

        instance.* = .{
            .allocator = alloc,
            .resources = resources,
            .execution_cpu = execution_cpu,
            .instance_id = instance_id,
            .engine_handles = .{ .mono = .{ .runtime = runtime, .ctx = ctx } },
            .loop = loop,
            .timers = timers.TimerRegistry.initWithAllocator(alloc),
            .log_handler = config.log_handler,
            .log_user_data = config.log_user_data,
        };
        errdefer instance.deinitSynchronization();

        if (!@import("builtin").is_test) instance.timers.clock_now = loop.now();

        if (create_before_debugger_attach_hook_for_testing) |hook| hook(instance_id, create_hook_context_for_testing);

        if (!instance_map.insertWith(instance, struct {
            pub fn call(_: @This(), registered: *instance_map.EngineInstance) bool {
                if (!@import("runtime/runtime_control.zig").initForInstance(registered.instance_id, registered)) return false;
                if (create_after_insert_hook_for_testing) |hook| hook(registered.instance_id, create_after_insert_context_for_testing);
                return true;
            }
        }{})) {
            return error.InstanceInsertFailed;
        }
        return;
    }

    // Non-primary packed backend: bare lifecycle for create/eval/destroy plus the typed Value surface.
    const handles = backend_dispatch.createPacked(tag) orelse return error.RuntimeInitFailed;
    errdefer backend_dispatch.destroyPacked(tag, handles);

    backend_dispatch.finishCreate(tag, handles, instance_id, config.max_stack_size);

    const instance = alloc.create(instance_map.EngineInstance) catch return error.OutOfMemory;
    errdefer alloc.destroy(instance);

    const resources = @import("runtime/resource_limits.zig").Budget.create(alloc, config.resource_limits) orelse return error.ResourceInitFailed;
    errdefer resources.deinit();

    const execution_cpu = @import("runtime/execution_cpu.zig").Ledger.create(alloc) orelse return error.ExecutionCpuInitFailed;
    errdefer execution_cpu.close();

    instance.* = .{
        .allocator = alloc,
        .resources = resources,
        .execution_cpu = execution_cpu,
        .instance_id = instance_id,
        .engine_handles = .{ .packed_alt = .{ .tag = tag, .runtime_addr = handles.runtime_addr, .ctx_addr = handles.ctx_addr } },
        .loop = loop,
        .timers = timers.TimerRegistry.initWithAllocator(alloc),
        .log_handler = config.log_handler,
        .log_user_data = config.log_user_data,
    };
    errdefer instance.deinitSynchronization();

    if (!@import("builtin").is_test) instance.timers.clock_now = loop.now();

    // Install interrupt/time-limit control for packed-alt by instance backend (same as primary). Debugger attach remains primary-only.
    if (!instance_map.insertWith(instance, struct {
        pub fn call(_: @This(), registered: *instance_map.EngineInstance) bool {
            if (!@import("runtime/runtime_control.zig").initForInstance(registered.instance_id, registered)) return false;
            if (create_after_insert_hook_for_testing) |hook| hook(registered.instance_id, create_after_insert_context_for_testing);
            return true;
        }
    }{})) {
        return error.InstanceInsertFailed;
    }
}

pub const EvalScriptOptions = struct {
    report_uncaught: bool = true,
    stringify_result: bool = true,
};

pub fn evalScript(instance_id: i32, script: []const u8, filename: []const u8) EvalResult {
    return evalScriptWithOptions(instance_id, script, filename, .{});
}

/// Evaluates a script with the standard admission and debugger boundary. Callers that serialize evaluation failures into another protocol response can disable the independent uncaught-exception notification.
pub fn evalScriptWithOptions(instance_id: i32, script: []const u8, filename: []const u8, options: EvalScriptOptions) EvalResult {
    // After threadStart, only the engine thread may eval. A foreign call fails here and does not run the script. Before the thread starts, and after it stops, the caller may eval.
    if (instance_map.getPtrs(instance_id) == null) {
        return missingInstanceResult();
    }
    const engine_thread = @import("runtime/engine_thread.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) {
        // The instance can disappear after the initial lookup while destroy closes public JS admission. Preserve the destroyed-instance result shape instead of reporting a thread-affinity error.
        if (instance_map.getPtrs(instance_id) == null) {
            return missingInstanceResult();
        }
        return .{
            .result = null,
            .err = engine_thread.foreign_eval_err,
            .err_is_heap = false,
        };
    }
    const ptrs = instance_map.getPtrs(instance_id) orelse
        return missingInstanceResult();
    const inst = instance_map.getInstance(instance_id) orelse return missingInstanceResult();
    var execution = @import("runtime/js_scheduler.zig").beginExecution(instance_id) orelse return missingInstanceResult();
    @import("inspector/root.zig").drainRetired(instance_id);
    reconcileInspectorBeforeEvaluation(instance_id);
    debugger_mod.noteScript(instance_id, filename, script);
    debugger_mod.clearExceptionHold(instance_id);
    const result = if (options.stringify_result)
        switch (inst.engine_handles) {
            .mono => |m| ActiveEngine.eval(m.ctx, script, filename),
            .packed_alt => |a| @import("backend_dispatch.zig").evalPacked(a.tag, .{ .runtime_addr = a.runtime_addr, .ctx_addr = a.ctx_addr }, script, filename),
        }
    else switch (inst.engine_handles) {
        .mono => |m| ActiveEngine.evalDiscardingResult(m.ctx, script, filename),
        .packed_alt => |a| @import("backend_dispatch.zig").evalPackedDiscardingResult(a.tag, .{ .runtime_addr = a.runtime_addr, .ctx_addr = a.ctx_addr }, script, filename),
    };
    @import("runtime/js_scheduler.zig").checkpointInstanceAfterExecution(&execution);
    _ = ptrs;
    if (options.report_uncaught) {
        if (result.err) |message| @import("inspector/root.zig").exceptions.reportUncaught(instance_id, message, filename);
    }
    return result;
}

/// Evaluate through the same admission, debugger and teardown boundary as `evalScript`, while preserving a live value or raw throw for callers that must choose their own serialization.
pub fn evalScriptTyped(instance_id: i32, script: []const u8, filename: []const u8) ?@import("script/typed_eval.zig").Result {
    var entry = @import("runtime/engine_thread.zig").beginTypedEval(instance_id, script, filename) orelse return null;
    defer _ = entry.finish();
    return entry.result;
}

/// Evaluate JavaScript as an ES module. Top-level `import` statements are resolved via `EngineConfig.module_loader` if configured; otherwise module imports raise a ReferenceError at evaluation time.
///
/// JSC backend: returns an error `EvalResult` ("JSC backend does not support ES modules (use QuickJS)"). Packed secondary instances return an unsupported error because module evaluation requires a primary-backend context.
pub fn evalModule(instance_id: i32, source: []const u8, filename: []const u8) EvalResult {
    if (instance_map.getPtrs(instance_id) == null) return missingInstanceResult();
    const engine_thread = @import("runtime/engine_thread.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) {
        if (instance_map.getPtrs(instance_id) == null) return missingInstanceResult();
        return .{
            .result = null,
            .err = engine_thread.foreign_eval_err,
            .err_is_heap = false,
        };
    }
    const instance = instance_map.getInstance(instance_id) orelse return missingInstanceResult();
    if (!instance.isPrimaryBackend()) return unsupportedModuleEntryResult();
    const ptrs = instance_map.getPtrs(instance_id) orelse
        return missingInstanceResult();
    var execution = @import("runtime/js_scheduler.zig").beginExecution(instance_id) orelse return missingInstanceResult();
    @import("inspector/root.zig").drainRetired(instance_id);
    const result = switch (backend.active_backend) {
        .quickjs, .quickjs_ng => @import("backend.zig").ActiveEngineModule.evalAsModule(ptrs.ctx, source, filename),
        .jsc => @import("backend/jsc.zig").jscEvalModule(ptrs.ctx, source, filename),
        .escargot => blk: {
            if (comptime !backend.isEscargotBackend(backend.active_backend)) {
                break :blk @as(EvalResult, .{ .result = null, .err = "ES modules not supported on this backend", .err_is_heap = false });
            }
            break :blk @import("backend/escargot.zig").escargotEvalModule(ptrs.ctx, source, filename);
        },
        .hermes => blk: {
            if (comptime !backend.isHermesBackend(backend.active_backend)) {
                break :blk @as(EvalResult, .{ .result = null, .err = "ES modules not supported on this backend", .err_is_heap = false });
            }
            break :blk @import("backend/hermes.zig").hermesEvalModule(ptrs.ctx, source, filename);
        },
    };
    @import("runtime/js_scheduler.zig").checkpointAfterExecution(&execution, ptrs.ctx);
    return result;
}

/// Resolve + load the entry specifier via the configured module loader and evaluate the result as an ES module. Returns an error `EvalResult` when no loader is configured, when the loader returns false, when the JSC backend is active, or for packed secondary instances.
pub fn importModule(instance_id: i32, entry_specifier: []const u8) EvalResult {
    if (instance_map.getPtrs(instance_id) == null) return missingInstanceResult();
    const engine_thread = @import("runtime/engine_thread.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) {
        if (instance_map.getPtrs(instance_id) == null) return missingInstanceResult();
        return .{ .result = null, .err = engine_thread.foreign_eval_err, .err_is_heap = false };
    }
    const instance = instance_map.getInstance(instance_id) orelse return missingInstanceResult();
    if (!instance.isPrimaryBackend()) return unsupportedModuleEntryResult();
    const ptrs = instance_map.getPtrs(instance_id) orelse
        return missingInstanceResult();
    var execution = @import("runtime/js_scheduler.zig").beginExecution(instance_id) orelse return missingInstanceResult();
    defer {
        @import("runtime/js_scheduler.zig").checkpointAfterExecution(&execution, ptrs.ctx);
    }
    switch (backend.active_backend) {
        .quickjs, .quickjs_ng => {
            const qjs_mod = @import("backend.zig").ActiveEngineModule;
            return qjs_mod.importModuleBySpecifier(ptrs.ctx, entry_specifier);
        },
        .jsc => {
            const jsc_mod = @import("backend/jsc.zig");
            return jsc_mod.jscImportModule(ptrs.ctx, entry_specifier);
        },
        .escargot => {
            if (comptime !backend.isEscargotBackend(backend.active_backend)) {
                return .{ .result = null, .err = "ES modules not supported on this backend", .err_is_heap = false };
            }
            return @import("backend/escargot.zig").escargotImportModule(ptrs.ctx, entry_specifier);
        },
        .hermes => {
            if (comptime !backend.isHermesBackend(backend.active_backend)) {
                return .{ .result = null, .err = "ES modules not supported on this backend", .err_is_heap = false };
            }
            return @import("backend/hermes.zig").hermesImportModule(ptrs.ctx, entry_specifier);
        },
    }
}

pub fn evalFile(instance_id: i32, path: []const u8) EvalResult {
    if (instance_map.getPtrs(instance_id) == null) return missingInstanceResult();
    const content = readFile(path) catch |e| {
        const msg = std.fmt.allocPrint(std.heap.c_allocator, "Failed to read file {s}: {}", .{ path, e }) catch
            return .{ .result = null, .err = "Failed to read file", .err_is_heap = false };
        return .{ .result = null, .err = msg, .err_is_heap = true };
    };
    defer std.heap.c_allocator.free(content);

    return evalScript(instance_id, content, path);
}

fn readFile(path: []const u8) ![]u8 {
    const path_z = try std.heap.c_allocator.allocSentinel(u8, path.len, 0);
    defer std.heap.c_allocator.free(path_z);
    @memcpy(path_z, path);
    const file = std.c.fopen(path_z, "rb") orelse return error.OpenFailed;
    defer _ = std.c.fclose(file);

    var content: std.ArrayList(u8) = .empty;
    errdefer content.deinit(std.heap.c_allocator);
    var buffer: [8192]u8 = undefined;
    while (true) {
        const count = std.c.fread(&buffer, 1, buffer.len, file);
        if (count != 0) {
            if (content.items.len + count > 10 * 1024 * 1024) return error.FileTooLarge;
            try content.appendSlice(std.heap.c_allocator, buffer[0..count]);
        }
        if (count < buffer.len) {
            if (fileError(file) != 0) return error.ReadFailed;
            if (fileEof(file) != 0) break;
        }
    }
    return content.toOwnedSlice(std.heap.c_allocator);
}

extern "c" fn ferror(file: *std.c.FILE) c_int;
extern "c" fn feof(file: *std.c.FILE) c_int;

fn fileError(file: *std.c.FILE) c_int {
    return ferror(file);
}

fn fileEof(file: *std.c.FILE) c_int {
    return feof(file);
}

const event_loop = @import("js_event_loop");

const TurnContext = struct {
    instance_id: i32,
    native_completion: ?dispatch.TaskCompletion = null,
    task_budget_armed: bool = false,
    fn self(context: ?*anyopaque) *TurnContext {
        return @ptrCast(@alignCast(context.?));
    }
    fn beforeTurn(context: ?*anyopaque) bool {
        const id = self(context).instance_id;
        @import("runtime/engine_thread.zig").onLoopAsync(id);
        return !@import("runtime/engine_thread.zig").ownerHasYielded(id) and !instance_map.isTeardownPending(id);
    }
    fn prepare(context: ?*anyopaque, now: u64) bool {
        const id = self(context).instance_id;
        const started = timers.beginTick(id, now) orelse return false;
        if (started.reentrant) return false;
        @import("inspector/root.zig").drainRetired(id);
        return true;
    }
    fn finishTurn(context: ?*anyopaque) void {
        timers.endTick(self(context).instance_id);
    }
    fn runOneTask(context: ?*anyopaque, source: event_loop.Scheduler.TaskSource, now: u64) bool {
        const turn = self(context);
        if (instance_map.isTeardownPending(turn.instance_id)) return false;
        const budget_armed = @import("runtime/runtime_control.zig").beginExecutionBudget(turn.instance_id);
        const ran = switch (source) {
            .host_script => runOneAsync(turn.instance_id),
            .native_dispatch => dispatch.runOneTask(turn.instance_id, &turn.native_completion),
            .tsfn => @import("runtime/tsfn.zig").runOne(turn.instance_id),
            .timer => timers.fireOneDue(turn.instance_id, now),
        };
        if (ran) {
            turn.task_budget_armed = budget_armed;
        } else if (budget_armed) @import("runtime/runtime_control.zig").endExecutionBudget(turn.instance_id);
        return ran;
    }
    fn checkpoint(context: ?*anyopaque) void {
        const id = self(context).instance_id;
        if (!instance_map.isTeardownPending(id)) @import("runtime/js_scheduler.zig").checkpointInstance(id);
    }
    fn finishTask(context: ?*anyopaque) void {
        const turn = self(context);
        if (turn.task_budget_armed) {
            turn.task_budget_armed = false;
            @import("runtime/runtime_control.zig").endExecutionBudget(turn.instance_id);
        }
        if (self(context).native_completion) |*completion| completion.finish();
        self(context).native_completion = null;
    }
    fn nextTaskDeadline(context: ?*anyopaque) ?u64 {
        return instance_map.withInstanceReturn(self(context).instance_id, struct {
            pub fn call(_: @This(), inst: *instance_map.EngineInstance) ?u64 {
                inst.task_mutex.lock();
                const has_host_task = inst.task_queue.pendingLen() != 0;
                inst.task_mutex.unlock();
                if (has_host_task) return 0;
                inst.native_task_queue.mutex.lock();
                const has_native_task = inst.native_task_queue.pendingLen() != 0;
                inst.native_task_queue.mutex.unlock();
                if (has_native_task or @import("runtime/tsfn.zig").hasPending(inst.instance_id)) return 0;
                return timers.nextDeadline(inst);
            }
        }{});
    }
    fn shouldStop(context: ?*anyopaque) bool {
        return instance_map.isTeardownPending(self(context).instance_id);
    }
    fn hooks(self_: *TurnContext) event_loop.Driver.Hooks {
        return .{ .context = self_, .before_turn = beforeTurn, .prepare = prepare, .finish_turn = finishTurn, .run_one_task = runOneTask, .checkpoint = checkpoint, .finish_task = finishTask, .next_task_deadline = nextTaskDeadline, .should_stop = shouldStop };
    }
};

/// Execute an admitted event-loop turn using the loop's own clock.
pub fn runEventLoopOnce(instance_id: i32) void {
    const engine_thread = @import("runtime/engine_thread.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    var turn = TurnContext{ .instance_id = instance_id };
    event_loop.Driver.integration.runOne(ptrs.loop, turn.hooks());
}

pub const testing = if (@import("builtin").is_test) struct {
    pub var vm_free_calls: std.atomic.Value(usize) = .init(0);
    pub var context_free_calls: std.atomic.Value(usize) = .init(0);
    pub var last_vm_free_tid: std.atomic.Value(std.Thread.Id) = .init(0);

    pub fn resetOwnerDestroyCounters() void {
        vm_free_calls.store(0, .seq_cst);
        context_free_calls.store(0, .seq_cst);
        last_vm_free_tid.store(0, .seq_cst);
    }

    /// L0 host-tick: clamp-push clock + gated turn. ABI frozen — `now_ms < 0` /
    /// not admitted / idle → `-1`; never `ClockRewind`. Stale-host product contract
    /// (see `timers_tests`). For strict install use `setNow`.
    pub fn advance(instance_id: i32, now_ms: i64) i64 {
        if (now_ms < 0) return -1;
        const engine_thread = @import("runtime/engine_thread.zig");
        const lease = engine_thread.beginEval(instance_id);
        defer finishEvalEntry(instance_id, lease);
        if (!lease.allowed) return -1;
        const ptrs = instance_map.getPtrs(instance_id) orelse return -1;
        var turn = TurnContext{ .instance_id = instance_id };
        const next = event_loop.Driver.testing.advance(ptrs.loop, turn.hooks(), @intCast(now_ms)) orelse return -1;
        return @intCast(@min(next, @as(u64, std.math.maxInt(i64))));
    }

    /// L1 strict clock install (delegates `Driver.testing.setNow`). `now_ms < 0` →
    /// `InvalidArgument`; rewind → `ClockRewind`. Does not run a turn.
    pub fn setNow(instance_id: i32, now_ms: i64) error{ ClockRewind, InvalidArgument, NotAdmitted }!void {
        if (now_ms < 0) return error.InvalidArgument;
        const engine_thread = @import("runtime/engine_thread.zig");
        const lease = engine_thread.beginEval(instance_id);
        defer finishEvalEntry(instance_id, lease);
        if (!lease.allowed) return error.NotAdmitted;
        const ptrs = instance_map.getPtrs(instance_id) orelse return error.NotAdmitted;
        try event_loop.Driver.testing.setNow(ptrs.loop, @intCast(now_ms));
    }

    /// L1 intentional `@max` clock merge (delegates `Driver.testing.clampNow`). `now_ms < 0` → `InvalidArgument`; does not run a turn.
    pub fn clampNow(instance_id: i32, now_ms: i64) error{ InvalidArgument, NotAdmitted }!void {
        if (now_ms < 0) return error.InvalidArgument;
        const engine_thread = @import("runtime/engine_thread.zig");
        const lease = engine_thread.beginEval(instance_id);
        defer finishEvalEntry(instance_id, lease);
        if (!lease.allowed) return error.NotAdmitted;
        const ptrs = instance_map.getPtrs(instance_id) orelse return error.NotAdmitted;
        event_loop.Driver.testing.clampNow(ptrs.loop, @intCast(now_ms));
    }
} else struct {};

/// Run on the owner thread until stopped; the event loop owns waiting and wakeups.
pub fn runEventLoop(instance_id: i32) void {
    runEventLoopChecked(instance_id) catch {};
}

/// Run the owner loop until stopped. Callers that expose loop admission must preserve the rejection instead of treating it as a completed run.
pub fn runEventLoopChecked(instance_id: i32) event_loop.Driver.Error!void {
    try blockOnLoopChecked(instance_id);
    settleAfterLoop(instance_id);
}

pub fn blockOnLoop(instance_id: i32) void {
    blockOnLoopChecked(instance_id) catch {};
}

pub fn blockOnLoopFor(instance_id: i32, timeout_ms: u64) void {
    runBlockingLoop(instance_id, timeout_ms) catch {};
}

fn blockOnLoopChecked(instance_id: i32) event_loop.Driver.Error!void {
    return runBlockingLoop(instance_id, null);
}

fn runBlockingLoop(instance_id: i32, timeout_ms: ?u64) event_loop.Driver.Error!void {
    const engine_thread = @import("runtime/engine_thread.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return error.AlreadyRunning;
    const ptrs = instance_map.getPtrs(instance_id) orelse return error.AlreadyRunning;
    const loop_scope = engine_thread.beginLoopScope(lease);
    defer engine_thread.endLoopScope(loop_scope);
    if (!loop_scope.allowed) return error.AlreadyRunning;
    var turn = TurnContext{ .instance_id = instance_id };
    if (timeout_ms) |duration| {
        try ptrs.loop.runFor(turn.hooks(), duration);
    } else try ptrs.loop.run(turn.hooks());
}

fn attachedLoopTurn(context: ?*anyopaque) void {
    const instance_id: i32 = @bitCast(@as(u32, @truncate(@intFromPtr(context))));
    const engine_thread = @import("runtime/engine_thread.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    var turn = TurnContext{ .instance_id = instance_id };
    ptrs.loop.runAttached(turn.hooks());
}

pub fn attachLoop(instance_id: i32, host: event_loop.Driver.Host) !void {
    const ptrs = instance_map.getPtrs(instance_id) orelse return error.InstanceNotFound;
    try ptrs.loop.attach(host, attachedLoopTurn, @ptrFromInt(@as(usize, @as(u32, @bitCast(instance_id)))));
}

pub fn detachLoop(instance_id: i32) void {
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    ptrs.loop.detach();
}

/// Drain JS jobs produced while the loop was running, on the engine thread.
pub fn settleAfterLoop(instance_id: i32) void {
    const engine_thread = @import("runtime/engine_thread.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    @import("runtime/js_scheduler.zig").checkpoint(instance_id, ptrs.ctx);
    _ = dispatch.tickInstance(instance_id);
}

pub fn stopEventLoop(instance_id: i32) void {
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    ptrs.loop.requestStop();
}

/// Pause JS scheduling for Hide/Show keep-alive. Safe from any thread.
/// Keeps the VM, binds, timers, and task queues; does not detach the platform Host.
pub fn suspendEventLoop(instance_id: i32) void {
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    ptrs.loop.suspendScheduling();
}

/// Resume after `suspendEventLoop`. Safe from any thread. Does not recreate state.
pub fn resumeEventLoop(instance_id: i32) void {
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    ptrs.loop.resumeScheduling();
}

pub fn isEventLoopSuspended(instance_id: i32) bool {
    const ptrs = instance_map.getPtrs(instance_id) orelse return false;
    return ptrs.loop.isSuspended();
}

/// The owned wait primitive remains alive for the lifetime of the instance.
pub fn loopAlive(instance_id: i32) bool {
    return instance_map.getPtrs(instance_id) != null;
}

/// Wake a thread blocked in this instance's event loop. Safe from any thread.
pub fn wakeAsync(instance_id: i32) void {
    instance_map.withInstance(instance_id, struct {
        pub fn call(_: @This(), inst: *instance_map.EngineInstance) void {
            inst.loop.wake();
        }
    }{});
    @import("js_event_loop").host_wake.notify(instance_id);
}

/// Force a synchronous garbage collection cycle. Exposed primarily for tests that need deterministic collection of weakly-referenced objects.
///
/// - QuickJS: calls `JS_RunGC` (sync, aggressive).
/// - JSC: calls `JSSynchronousEdenCollectForDebugging` followed by `JSSynchronousGarbageCollectForDebugging`. The two-phase sequence is required to both promote and then sweep weak handles — a single full-heap collection alone may leave weak refs dangling for a cycle.
pub fn runGc(instance_id: i32) void {
    const engine_thread = @import("runtime/engine_thread.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    const inst = instance_map.getInstance(instance_id) orelse return;
    switch (inst.engine_handles) {
        .mono => |m| switch (backend.active_backend) {
            .quickjs, .quickjs_ng => ActiveEngine.runGc(m.runtime),
            .jsc => {
                const jsc_mod = @import("backend/jsc.zig");
                jsc_mod.JSSynchronousEdenCollectForDebugging(@ptrCast(m.ctx));
                jsc_mod.JSSynchronousGarbageCollectForDebugging(@ptrCast(m.ctx));
            },
            .escargot, .hermes => ActiveEngine.runGc(m.runtime),
        },
        .packed_alt => |a| @import("backend_dispatch.zig").runGcPacked(a.tag, .{
            .runtime_addr = a.runtime_addr,
            .ctx_addr = a.ctx_addr,
        }),
    }
}

/// Queue a script for the engine thread. Returns false when the instance is unavailable, closing, or its queue cannot accept the script.
pub fn dispatchTask(instance_id: i32, script: [*:0]const u8) bool {
    const dispatched = instance_map.withInstanceReturn(instance_id, struct {
        script: []const u8,
        pub fn call(self: @This(), inst: *instance_map.EngineInstance) ?bool {
            if (inst.task_admission_closed or inst.teardown_pending) return false;
            inst.task_mutex.lock();
            defer inst.task_mutex.unlock();
            if (!inst.resources.reserve(.script_task, self.script.len)) return false;
            const owned = inst.allocator.dupeSentinel(u8, self.script, 0) catch {
                inst.resources.release(.script_task, self.script.len);
                return false;
            };
            inst.task_queue.push(inst.allocator, owned) catch {
                inst.allocator.free(owned);
                inst.resources.release(.script_task, self.script.len);
                return false;
            };
            inst.loop.wake();
            return true;
        }
    }{ .script = std.mem.span(script) }) orelse false;
    if (dispatched) @import("js_event_loop").host_wake.notify(instance_id);
    return dispatched;
}

pub const OwnerDestroyError = instance_map.OwnerDestroyError;
pub const OwnerDestroyProgress = instance_map.OwnerDestroyProgress;

/// Request creator-thread teardown without transferring VM ownership to the caller.
pub fn requestDestroy(instance_id: i32, generation: u64) OwnerDestroyError!OwnerDestroyProgress {
    const request = try instance_map.requestOwnerDestroy(instance_id, generation);
    if (request.lease) |lease| {
        defer lease.end();
        lease.ptrs.loop.requestStop();
        lease.ptrs.loop.wake();
        @import("js_event_loop").native_sync.cancelForInstance(instance_id);
        debugger_mod.abandon(instance_id);
        _ = @import("runtime/runtime_control.zig").requestTeardownInterrupt(instance_id, generation);
    }
    return request.progress;
}

pub fn destroyProgress(instance_id: i32, generation: u64) OwnerDestroyError!OwnerDestroyProgress {
    if (generation == 0) return error.InvalidGeneration;
    const info = instance_map.ownerDestroyInfo(instance_id) orelse return .complete;
    if (info.generation != generation) return .complete;
    return if (info.requested) .pending else .live;
}

pub fn drainDestroy(instance_id: i32, generation: u64) OwnerDestroyError!OwnerDestroyProgress {
    if (generation == 0) return error.InvalidGeneration;
    const info = instance_map.ownerDestroyInfo(instance_id) orelse return .complete;
    if (info.generation != generation) return error.StaleGeneration;
    if (!info.on_creator) return error.WrongThread;
    if (!info.requested) return .live;
    const engine_thread = @import("runtime/engine_thread.zig");
    if (info.draining or engine_thread.isEvalActiveOnCurrentThread(instance_id) or dispatch.isRunningTaskForInstance(instance_id)) return .pending;
    switch (try instance_map.claimOwnerDestroy(instance_id, generation)) {
        .live => return .live,
        .pending => return .pending,
        .complete => return .complete,
        .ready => destroyGeneration(instance_id, generation),
    }
    return destroyProgress(instance_id, generation);
}

/// Destroy an engine instance.
pub fn destroy(instance_id: i32) void {
    const generation = instance_map.generationOf(instance_id) orelse {
        @import("runtime/engine_thread.zig").beforeDestroy(instance_id);
        return;
    };
    destroyGeneration(instance_id, generation);
}

pub fn destroyGeneration(instance_id: i32, generation: u64) void {
    const engine_thread = @import("runtime/engine_thread.zig");
    if (builtin.is_test) {
        if (before_teardown_claim_hook_for_testing) |hook| hook(instance_id, generation, before_teardown_claim_context_for_testing);
    }
    instance_map.beginLegacyDestroyForGeneration(instance_id, generation) catch |err| switch (err) {
        error.StaleGeneration => return,
        error.OwnerDrainRequested => {
            const info = instance_map.ownerDestroyInfo(instance_id) orelse return;
            if (info.generation != generation) return;
            if (info.on_creator) {
                _ = drainDestroy(instance_id, generation) catch {};
            } else if (!engine_thread.isEngineThreadForGeneration(instance_id, generation) and
                !engine_thread.isEvalActiveOnCurrentThread(instance_id) and
                !dispatch.isRunningTaskForInstance(instance_id))
            {
                if (builtin.is_test) {
                    if (before_owner_destroy_wait_hook_for_testing) |hook| hook(instance_id, generation, before_owner_destroy_wait_context_for_testing);
                }
                engine_thread.waitGenerationGone(instance_id, generation);
            }
            return;
        },
    };
    if (engine_thread.isDestroying(instance_id)) return;
    if (engine_thread.isEvalActiveOnCurrentThread(instance_id)) {
        _ = engine_thread.requestDeferredEvalDestroy(instance_id);
        return;
    }
    if (@import("value/reference.zig").requestDeferredDestroy(instance_id)) return;
    if (dispatch.deferDestroyForCurrentTask(instance_id, generation, destroyGeneration)) return;

    var gate_lease: engine_thread.DestroyGateLease = undefined;
    if (!engine_thread.lockDestroyGateForGeneration(instance_id, generation, &gate_lease)) return;
    const claim = instance_map.claimTeardownForGeneration(instance_id, generation);
    engine_thread.unlockGenerationDestroyGate(&gate_lease);
    if (claim == .stale or claim == .owner_requested) return;
    if (claim == .already_claimed) {
        if (!engine_thread.isTeardownOwnerThread(instance_id, generation) and
            !engine_thread.isEngineThreadForGeneration(instance_id, generation))
            engine_thread.waitGenerationGone(instance_id, generation);
        return;
    }

    var owner_lease: engine_thread.TeardownOwnerLease = undefined;
    engine_thread.enterTeardownOwner(&owner_lease, instance_id, generation);
    defer engine_thread.leaveTeardownOwner(&owner_lease);
    if (prepareDestroy(instance_id, generation)) return;
    if (engine_thread.beginDestroy(instance_id, generation)) return;
    engine_thread.beforeDestroyClaimed(instance_id, generation);
}

pub fn destroyForGeneration(instance_id: i32, generation: u64) void {
    destroyGeneration(instance_id, generation);
}

fn prepareDestroy(instance_id: i32, generation: u64) bool {
    if (instance_map.generationOf(instance_id) != generation) return true;
    if (instance_map.beginTeardownSignals(instance_id, generation)) |signals| {
        signals.ptrs.loop.requestStop();
        signals.ptrs.loop.wake();
        @import("js_event_loop").native_sync.cancelForInstance(instance_id);
        debugger_mod.abandon(instance_id);
        signals.end();
    }
    detachLoop(instance_id);
    @import("js_event_loop").host_wake.drop(instance_id);
    @import("js_event_loop").native_sync.cancelForInstance(instance_id);
    debugger_mod.abandon(instance_id);
    if (instance_map.generationOf(instance_id) != generation) return true;
    if (@import("runtime/engine_thread.zig").isEvalActiveOnCurrentThread(instance_id)) {
        _ = @import("runtime/engine_thread.zig").requestDeferredEvalDestroy(instance_id);
        return true;
    }
    return false;
}

/// Start generation-scoped teardown through the same owner path used by the public destroy operation.
pub fn destroyRuntimeForGeneration(instance_id: i32, generation: u64) void {
    destroyGeneration(instance_id, generation);
}

pub fn tryDestroyRuntimeForGeneration(instance_id: i32, generation: u64) bool {
    if (!@import("runtime/engine_thread.zig").isTeardownOwnerThread(instance_id, generation)) return false;
    const claimed_instance = instance_map.claimRuntimeTeardownForGeneration(instance_id, generation) orelse return false;
    return finishClaimedRuntimeTeardown(instance_id, claimed_instance);
}

pub fn destroyRuntimeGeneration(instance_id: i32, generation: u64) void {
    destroyRuntimeForGeneration(instance_id, generation);
}

fn finishClaimedRuntimeTeardown(instance_id: i32, claimed_instance: *instance_map.EngineInstance) bool {
    const inspector_state = @import("inspector/root.zig").state;
    var inspector_destroy_lease: inspector_state.EngineDestroyLease = .{};
    if (!inspector_state.beginEngineDestroy(instance_id, claimed_instance.generation, &inspector_destroy_lease))
        @panic("engine generation teardown already active");
    defer inspector_state.endEngineDestroy(&inspector_destroy_lease);
    const instance = beginRuntimeTeardown(instance_id, claimed_instance) orelse return false;
    if (!instance.js_teardown_done.load(.acquire)) {
        releaseRuntimeResources(instance_id, instance);
        freeInstanceRuntime(instance_id, instance);
    }
    finishInstanceTeardown(instance_id, instance);
    return true;
}

fn beginRuntimeTeardown(instance_id: i32, expected_instance: *instance_map.EngineInstance) ?*instance_map.EngineInstance {
    if (!dispatch.closeInstanceTasks(instance_id)) return null;
    @import("abi/api_async.zig").cancelForInstance(types.InstanceId.fromInt(instance_id));
    @import("js_event_loop").host_wake.drop(instance_id);
    instance_map.waitForControlOps(instance_id);
    const instance = instance_map.getInstance(instance_id) orelse return null;
    if (instance != expected_instance) return null;
    instance.loop.detach();
    dispatch.waitForInstanceTasks(instance_id);
    instance_map.waitForRefOps(instance_id);
    return instance;
}

/// Complete Escargot VM release on the creating thread when a control lease is the last admitted user.
pub fn finishOwnerThreadJsTeardown(instance_id: i32) bool {
    const instance = instance_map.getInstance(instance_id) orelse return false;
    if (instance.js_teardown_done.load(.acquire)) return true;
    if (instance.js_owner_tid != std.Thread.getCurrentId() or
        @import("runtime/engine_thread.zig").isEvalActiveOnCurrentThread(instance_id) or
        dispatch.isRunningTaskForInstance(instance_id) or
        @import("runtime/ref_admission.zig").hasOwnerThreadRefOps(instance_id)) return false;
    instance.dispatch_mutex.lock();
    if (!instance.js_teardown_in_progress or instance.js_teardown_cleanup_active or instance.js_teardown_done.load(.acquire)) {
        const done = instance.js_teardown_done.load(.acquire);
        instance.dispatch_mutex.unlock();
        return done;
    }
    instance.js_teardown_cleanup_active = true;
    instance.dispatch_mutex.unlock();
    _ = dispatch.closeInstanceTasks(instance_id);
    dispatch.waitForInstanceTasks(instance_id);
    instance_map.waitForRefOps(instance_id);
    releaseRuntimeResources(instance_id, instance);
    freeInstanceRuntime(instance_id, instance);
    instance.js_teardown_done.store(true, .release);
    return true;
}

pub fn resumeOwnerThreadJsTeardown(instance_id: i32) void {
    const instance = instance_map.getInstance(instance_id) orelse return;
    if (finishOwnerThreadJsTeardown(instance_id)) instance_map.completeOwnerThreadJsTeardown(instance);
}

fn releaseRuntimeResources(instance_id: i32, instance: *instance_map.EngineInstance) void {
    instance.task_mutex.lock();
    for (instance.task_queue.pendingSlice()) |task| {
        instance.allocator.free(task);
        instance.resources.release(.script_task, task.len);
    }
    instance.task_queue.clear(instance.allocator);
    instance.task_mutex.unlock();
    @import("inspector/root.zig").dropInstance(instance_id);
    timers.cancelAll(instance);
    @import("abi/api_bind.zig").dropInstance(instance_id);
    @import("abi/api_value.zig").dropInstance(instance_id);
    @import("abi/packed_api_value.zig").dropInstance(instance_id);
    @import("runtime/tsfn.zig").releaseAllForInstance(instance_id);
    @import("script/cjs.zig").uninstall(instance_id);
    _ = @import("runtime/runtime_control.zig").deinitForInstance(instance_id, instance);
    @import("runtime/ref_admission.zig").forceResetBookkeeping(&instance.ref_bookkeeping);
    @import("backend/console_timers.zig").deinitInstance(instance_id);
}

fn freeInstanceRuntime(instance_id: i32, instance: *instance_map.EngineInstance) void {
    debugger_mod.detach(instance_id);
    switch (instance.engine_handles) {
        .mono => |m| {
            if (m.ctx != null and m.runtime != null) {
                ActiveEngine.runGc(m.runtime);
                ActiveEngine.freeContext(m.ctx);
                if (comptime @import("builtin").is_test) _ = testing.context_free_calls.fetchAdd(1, .seq_cst);
                ActiveEngine.runGc(m.runtime);
                ActiveEngine.freeRuntime(m.runtime);
                if (comptime @import("builtin").is_test) {
                    _ = testing.vm_free_calls.fetchAdd(1, .seq_cst);
                    testing.last_vm_free_tid.store(std.Thread.getCurrentId(), .seq_cst);
                }
            }
        },
        .packed_alt => |a| @import("backend_dispatch.zig").destroyPacked(a.tag, .{ .runtime_addr = a.runtime_addr, .ctx_addr = a.ctx_addr }),
    }
    @import("inspector/async_stack.zig").deinitInstance(instance_id);
}

fn finishInstanceTeardown(instance_id: i32, instance: *instance_map.EngineInstance) void {
    var timer_reg = instance.timers;
    timer_reg.deinit();
    const removed = instance_map.removeGeneration(instance_id, instance.generation) orelse
        @panic("engine generation changed during owned teardown");
    if (removed.execution_cpu) |ledger| ledger.close();
    removed.resources.deinit();
    removed.loop.destroy();
    removed.deinitSynchronization();
    removed.allocator.destroy(removed);
}

/// Get the JS context for an instance. Used by consumers to register custom APIs.
pub fn getContext(instance_id: i32) ?ActiveEngine.Context {
    const instance = instance_map.getInstance(instance_id) orelse return null;
    return instance.monoCtx();
}

/// Get the JS runtime for an instance. Inspector startup uses this to create a short-lived clean realm in the same runtime before retaining reflection intrinsics for its own lifetime.
pub fn getRuntime(instance_id: i32) ?ActiveEngine.Runtime {
    const instance = instance_map.getInstance(instance_id) orelse return null;
    return instance.monoRuntime();
}

// ---- Event-loop work ----

fn runOneAsync(instance_id: i32) bool {
    const ptrs = instance_map.getPtrs(instance_id) orelse return false;
    var queued = @import("runtime/js_scheduler.zig").beginQueuedTask(instance_id) orelse return false;
    const PendingScript = struct {
        script: [:0]const u8,
        resources: *@import("runtime/resource_limits.zig").Budget,
        allocator: std.mem.Allocator,
    };
    const task = instance_map.withInstanceReturn(instance_id, struct {
        pub fn call(_: @This(), inst: *instance_map.EngineInstance) ?PendingScript {
            inst.task_mutex.lock();
            defer inst.task_mutex.unlock();
            const script = inst.task_queue.popFront() orelse return null;
            return .{ .script = script, .resources = inst.resources, .allocator = inst.allocator };
        }
    }{}) orelse {
        _ = queued.end();
        return false;
    };
    const script = task.script;
    defer {
        task.allocator.free(script);
        task.resources.release(.script_task, script.len);
    }
    const result = ActiveEngine.eval(ptrs.ctx, script, "<dispatch>");
    if (result.result) |value| std.heap.c_allocator.free(@constCast(value));
    if (result.err_is_heap) if (result.err) |value| std.heap.c_allocator.free(@constCast(value));
    _ = queued.end();
    return true;
}
