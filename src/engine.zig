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

fn missingInstanceResult() EvalResult {
    return .{ .result = null, .err = instance_not_found_err, .err_is_heap = false };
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
pub const test_only = if (builtin.is_test) struct {
    pub var after_destroy_signals: ?*const fn (?*anyopaque) void = null;
    pub var context: ?*anyopaque = null;
} else struct {};

pub fn setCreateBeforeDebuggerAttachHookForTesting(hook: ?*const fn (i32, ?*anyopaque) void, ctx: ?*anyopaque) void {
    if (!builtin.is_test) return;
    create_before_debugger_attach_hook_for_testing = hook;
    create_hook_context_for_testing = ctx;
}

pub fn setCreateAfterInsertHookForTesting(hook: ?*const fn (i32, ?*anyopaque) void, ctx: ?*anyopaque) void {
    if (!builtin.is_test) return;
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

/// End a JS entry lease and perform a destroy requested by one of its native callbacks only after the outermost entry has left the runtime.
pub fn finishEvalEntry(instance_id: i32, lease: @import("runtime/owner_admission.zig").EvalLease) void {
    const engine_thread = @import("runtime/owner_admission.zig");
    if (engine_thread.endEvalAndTakeDeferred(lease)) |generation| {
        finishDeferredEvalDestroyForGeneration(instance_id, generation);
    }
}

/// Complete a deferred destroy previously requested by a native callback once the outermost entry has exited.
pub fn finishDeferredEvalDestroyForGeneration(instance_id: i32, generation: u64) void {
    if (builtin.is_test) {
        if (finish_eval_destroy_hook_for_testing) |hook| hook(instance_id, finish_eval_destroy_context_for_testing);
    }
    destroyForGeneration(instance_id, generation);
}

pub const CreateError = error{
    InstanceAlreadyExists,
    OutOfMemory,
    RuntimeInitFailed,
    ContextInitFailed,
    ResourceInitFailed,
    ExecutionCpuInitFailed,
    InstanceInsertFailed,
    TeardownWorkerStartFailed,
};

pub fn create(instance_id: i32, config: types.EngineConfig) bool {
    _ = createWithError(instance_id, config) catch return false;
    return true;
}

/// Create an instance on the active backend and return the registry generation assigned at insertion time.
pub fn createGeneration(instance_id: i32, config: types.EngineConfig) ?u64 {
    return createWithError(instance_id, config) catch null;
}

/// Create an instance on the active backend returning the assigned generation or a structured error.
pub fn createWithError(instance_id: i32, config: types.EngineConfig) CreateError!u64 {
    return createWithInitialization(instance_id, config, null);
}

pub fn createWithInitialization(instance_id: i32, config: types.EngineConfig, comptime initializer: ?type) CreateError!u64 {
    @import("runtime/scheduler_gate.zig").set(.{ .enter = @import("runtime/js_scheduler.zig").backendDrainAllowed, .leave = @import("runtime/js_scheduler.zig").backendDrainFinished });
    if (instance_map.getInstance(instance_id) != null) return error.InstanceAlreadyExists;

    const alloc = config.allocator orelse std.heap.c_allocator;
    const loop = event_loop.Driver.create(alloc) catch return error.OutOfMemory;
    errdefer loop.destroy();

    {
        const runtime_opt = blk: {
            if (comptime backend.isHermesBackend(backend.active_backend)) {
                const build_opts = @import("build_options");
                const from_config: u64 = config.max_heap_size;
                const from_build: u64 = build_opts.hermes_max_heap;
                const max_heap: u64 = if (from_config != 0) from_config else from_build;
                break :blk @import("backend/hermes/lifecycle.zig").newRuntimeWithMaxHeap(max_heap);
            }
            if (comptime backend.isV8Backend(backend.active_backend)) {
                break :blk @import("backend/v8/lifecycle.zig").newRuntimeWithMaxHeap(config.max_heap_size);
            }
            if (comptime backend.isJsvmBackend(backend.active_backend)) {
                break :blk @import("backend/jsvm/lifecycle.zig").newRuntimeWithMaxHeap(config.max_heap_size);
            }
            break :blk ActiveEngine.newRuntime();
        };
        if (runtime_opt == null) {
            // Backends return null here when allocation fails; JavaScriptCore also returns null when its polling-trap environment setting is rejected.
            if (comptime backend.active_backend == .jsc) {
                if (@import("backend/jsc/polling_config.zig").configurationRejected()) return error.RuntimeInitFailed;
            }
            if (comptime backend.isV8Backend(backend.active_backend)) {
                if (@import("backend/v8/lifecycle.zig").runtimeInitConfigFailed()) return error.RuntimeInitFailed;
            }
            if (comptime backend.isJsvmBackend(backend.active_backend)) {
                if (@import("backend/jsvm/lifecycle.zig").runtimeInitFailed()) return error.RuntimeInitFailed;
            }
            return error.OutOfMemory;
        }
        const runtime = runtime_opt.?;
        errdefer ActiveEngine.freeRuntime(runtime);

        ActiveEngine.setMaxStackSize(runtime, config.max_stack_size);

        const ctx = ActiveEngine.newContext(runtime) orelse {
            // QuickJS returns null from context creation when allocation fails. Other backends also return null for non-allocation setup failures.
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) return error.OutOfMemory;
            if (comptime backend.active_backend == .jsvm) {
                if (@import("backend/jsvm/lifecycle.zig").contextNewFailedOom()) return error.OutOfMemory;
            }
            return error.ContextInitFailed;
        };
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
                .v8 => {
                    if (comptime backend.isV8Backend(backend.active_backend)) {
                        @import("backend/v8.zig").installModuleLoader(ctx, ml);
                    }
                },
                .jsvm => {
                    if (comptime backend.isJsvmBackend(backend.active_backend)) {
                        @import("backend/jsvm.zig").installModuleLoader(ctx, ml);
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
            .execution_policy = config.execution_policy,
            .engine_handles = .{ .runtime = runtime, .ctx = ctx },
            .loop = loop,
            .timers = timers.TimerRegistry.initWithAllocator(alloc),
            .log_handler = config.log_handler,
            .log_user_data = config.log_user_data,
        };
        errdefer instance.deinitSynchronization();
        if (comptime backend.active_traits.uses_quickjs_c_api) {
            instance.has_weakref_intrinsics = backend.ActiveEngineModule.weak.captureWeakRefIntrinsics(
                ctx,
                &instance.weakref_ctor,
                &instance.weakref_deref,
            );
        }
        errdefer if (comptime backend.active_traits.uses_quickjs_c_api) {
            backend.ActiveEngineModule.weak.releaseWeakRefIntrinsics(
                ctx,
                &instance.weakref_ctor,
                &instance.weakref_deref,
                &instance.has_weakref_intrinsics,
            );
        };
        loop.setFailFlag(&instance.op_flags, instance_map.EngineInstance.OP_FLAG_LOOP_FAILED);

        if (!@import("builtin").is_test) instance.timers.clock_now = loop.now();

        if (builtin.is_test) {
            if (create_before_debugger_attach_hook_for_testing) |hook| hook(instance_id, create_hook_context_for_testing);
        }

        var assigned_generation: u64 = 0;
        instance_map.insertWith(instance, struct {
            gen_out: *u64,

            pub fn call(self: @This(), inst: *instance_map.EngineInstance) instance_map.InsertError!void {
                if (initializer) |extra| try extra.init(inst);
                errdefer if (initializer) |extra| extra.rollback(inst);

                const rc = @import("runtime/runtime_control.zig");
                if (!rc.initForInstance(inst.instance_id, inst)) {
                    return if (rc.lastInitOom()) error.OutOfMemory else error.InsertRejected;
                }
                if (builtin.is_test) {
                    if (create_after_insert_hook_for_testing) |hook| hook(inst.instance_id, create_after_insert_context_for_testing);
                }
                self.gen_out.* = inst.generation;
            }
        }{ .gen_out = &assigned_generation }) catch |err| switch (err) {
            error.OutOfMemory, error.GenerationExhausted => return error.OutOfMemory,
            error.InstanceAlreadyExists => return error.InstanceAlreadyExists,
            error.InsertRejected => return error.InstanceInsertFailed,
        };
        return assigned_generation;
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
    const engine_thread = @import("runtime/owner_admission.zig");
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
    const ctx = inst.monoCtx() orelse return missingInstanceResult();
    var execution = @import("runtime/js_scheduler.zig").beginExecution(instance_id) orelse return missingInstanceResult();
    @import("inspector/root.zig").drainRetired(instance_id);
    reconcileInspectorBeforeEvaluation(instance_id);
    debugger_mod.noteScript(instance_id, filename, script);
    debugger_mod.clearExceptionHold(instance_id);
    const result = if (options.stringify_result)
        ActiveEngine.eval(ctx, script, filename)
    else
        ActiveEngine.evalDiscardingResult(ctx, script, filename);
    @import("runtime/js_scheduler.zig").checkpointInstanceAfterExecution(&execution);
    _ = ptrs;
    if (options.report_uncaught) {
        if (result.err) |message| @import("inspector/root.zig").exceptions.reportUncaught(instance_id, message, filename);
    }
    return result;
}

/// Evaluate through the same admission, debugger and teardown boundary as `evalScript`, while preserving a live value or raw throw for callers that must choose their own serialization.
pub fn evalScriptTyped(instance_id: i32, script: []const u8, filename: []const u8) ?@import("script/typed_eval.zig").Result {
    var entry = @import("runtime/owner_admission.zig").beginTypedEval(instance_id, script, filename) orelse return null;
    defer _ = entry.finish();
    return entry.result;
}

/// Evaluate JavaScript as an ES module. Top-level `import` statements are resolved via `EngineConfig.module_loader` if configured; otherwise module imports raise a ReferenceError at evaluation time.
///
/// The JSC backend returns an error `EvalResult` because it does not support ES modules.
pub fn evalModule(instance_id: i32, source: []const u8, filename: []const u8) EvalResult {
    if (instance_map.getPtrs(instance_id) == null) return missingInstanceResult();
    const engine_thread = @import("runtime/owner_admission.zig");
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
        .v8 => blk: {
            if (comptime !backend.isV8Backend(backend.active_backend)) {
                break :blk @as(EvalResult, .{ .result = null, .err = "ES modules not supported on this backend", .err_is_heap = false });
            }
            break :blk @import("backend/v8.zig").v8EvalModule(ptrs.ctx, source, filename);
        },
        .jsvm => blk: {
            if (comptime !backend.isJsvmBackend(backend.active_backend)) {
                break :blk @as(EvalResult, .{ .result = null, .err = "ES modules not supported on this backend", .err_is_heap = false });
            }
            break :blk @import("backend/jsvm.zig").jsvmEvalModule(ptrs.ctx, source, filename);
        },
    };
    @import("runtime/js_scheduler.zig").checkpointAfterExecution(&execution, ptrs.ctx);
    return result;
}

/// Resolve + load the entry specifier via the configured module loader and evaluate the result as an ES module. Returns an error `EvalResult` when no loader is configured, when the loader returns false, or when the JSC backend is active.
pub fn importModule(instance_id: i32, entry_specifier: []const u8) EvalResult {
    if (instance_map.getPtrs(instance_id) == null) return missingInstanceResult();
    const engine_thread = @import("runtime/owner_admission.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) {
        if (instance_map.getPtrs(instance_id) == null) return missingInstanceResult();
        return .{ .result = null, .err = engine_thread.foreign_eval_err, .err_is_heap = false };
    }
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
        .v8 => {
            if (comptime !backend.isV8Backend(backend.active_backend)) {
                return .{ .result = null, .err = "ES modules not supported on this backend", .err_is_heap = false };
            }
            return @import("backend/v8.zig").v8ImportModule(ptrs.ctx, entry_specifier);
        },
        .jsvm => {
            if (comptime !backend.isJsvmBackend(backend.active_backend)) {
                return .{ .result = null, .err = "ES modules not supported on this backend", .err_is_heap = false };
            }
            return @import("backend/jsvm.zig").jsvmImportModule(ptrs.ctx, entry_specifier);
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
        @import("runtime/owner_admission.zig").onLoopAsync(id);
        return !instance_map.isTeardownPending(id);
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
    const engine_thread = @import("runtime/owner_admission.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    var turn = TurnContext{ .instance_id = instance_id };
    event_loop.Driver.integration.runOne(ptrs.loop, turn.hooks());
}

pub const testing = if (@import("builtin").is_test) struct {
    /// L0 host-tick: clamp-push clock + gated turn. ABI frozen — `now_ms < 0` /
    /// not admitted / idle → `-1`; never `ClockRewind`. Stale-host product contract
    /// (see `timers_tests`). For strict install use `setNow`.
    pub fn advance(instance_id: i32, now_ms: i64) i64 {
        if (now_ms < 0) return -1;
        const engine_thread = @import("runtime/owner_admission.zig");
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
        const engine_thread = @import("runtime/owner_admission.zig");
        const lease = engine_thread.beginEval(instance_id);
        defer finishEvalEntry(instance_id, lease);
        if (!lease.allowed) return error.NotAdmitted;
        const ptrs = instance_map.getPtrs(instance_id) orelse return error.NotAdmitted;
        try event_loop.Driver.testing.setNow(ptrs.loop, @intCast(now_ms));
    }

    /// L1 intentional `@max` clock merge (delegates `Driver.testing.clampNow`). `now_ms < 0` → `InvalidArgument`; does not run a turn.
    pub fn clampNow(instance_id: i32, now_ms: i64) error{ InvalidArgument, NotAdmitted }!void {
        if (now_ms < 0) return error.InvalidArgument;
        const engine_thread = @import("runtime/owner_admission.zig");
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

/// Generation-pinned variant of runEventLoopChecked for the opaque-handle C ABI.
pub fn runEventLoopCheckedForGeneration(instance_id: i32, generation: u64) event_loop.Driver.Error!void {
    try runBlockingLoopForGeneration(instance_id, generation, null);
    settleAfterLoopForGeneration(instance_id, generation);
}

pub fn blockOnLoopFor(instance_id: i32, timeout_ms: u64) void {
    runBlockingLoop(instance_id, timeout_ms) catch {};
}

fn blockOnLoopChecked(instance_id: i32) event_loop.Driver.Error!void {
    return runBlockingLoop(instance_id, null);
}

fn runBlockingLoop(instance_id: i32, timeout_ms: ?u64) event_loop.Driver.Error!void {
    return runBlockingLoopImpl(instance_id, null, timeout_ms);
}

fn runBlockingLoopForGeneration(instance_id: i32, generation: u64, timeout_ms: ?u64) event_loop.Driver.Error!void {
    return runBlockingLoopImpl(instance_id, generation, timeout_ms);
}

fn runBlockingLoopImpl(instance_id: i32, expected_generation: ?u64, timeout_ms: ?u64) event_loop.Driver.Error!void {
    const engine_thread = @import("runtime/owner_admission.zig");
    const lease = if (expected_generation) |gen|
        engine_thread.beginEvalForGeneration(instance_id, gen)
    else
        engine_thread.beginEval(instance_id);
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
    const engine_thread = @import("runtime/owner_admission.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    var turn = TurnContext{ .instance_id = instance_id };
    ptrs.loop.runAttached(turn.hooks());
}

pub fn attachLoop(instance_id: i32, host: event_loop.Driver.Host) !void {
    const lease = instance_map.beginControlPlane(instance_id) orelse return error.InstanceNotFound;
    defer lease.end();
    try lease.ptrs.loop.attach(host, attachedLoopTurn, @ptrFromInt(@as(usize, @as(u32, @bitCast(instance_id)))));
}

/// The platform owner must exclude further callbacks before detaching the Host.
pub fn detachLoop(instance_id: i32) void {
    const lease = instance_map.beginControlPlane(instance_id) orelse return;
    defer lease.end();
    lease.ptrs.loop.detach();
}

/// Drain JS jobs produced while the loop was running, on the engine thread.
pub fn settleAfterLoop(instance_id: i32) void {
    const engine_thread = @import("runtime/owner_admission.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    @import("runtime/js_scheduler.zig").checkpoint(instance_id, ptrs.ctx);
    _ = dispatch.tickInstance(instance_id);
}

pub fn settleAfterLoopForGeneration(instance_id: i32, generation: u64) void {
    const engine_thread = @import("runtime/owner_admission.zig");
    const lease = engine_thread.beginEvalForGeneration(instance_id, generation);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    if (instance_map.generationOf(instance_id) != generation) return;
    const ptrs = instance_map.getPtrs(instance_id) orelse return;
    @import("runtime/js_scheduler.zig").checkpoint(instance_id, ptrs.ctx);
    _ = dispatch.tickInstance(instance_id);
}

pub fn stopEventLoop(instance_id: i32) void {
    const lease = instance_map.beginControlPlane(instance_id) orelse return;
    defer lease.end();
    lease.ptrs.loop.requestStop();
}

/// Pause JS scheduling for Hide/Show keep-alive. Safe from any thread.
/// Keeps the VM, binds, timers, and task queues; does not detach the platform Host.
pub fn suspendEventLoop(instance_id: i32) void {
    const lease = instance_map.beginControlPlane(instance_id) orelse return;
    defer lease.end();
    lease.ptrs.loop.suspendScheduling();
}

/// Resume after `suspendEventLoop`. Safe from any thread. Does not recreate state.
pub fn resumeEventLoop(instance_id: i32) void {
    const lease = instance_map.beginControlPlane(instance_id) orelse return;
    defer lease.end();
    lease.ptrs.loop.resumeScheduling();
}

pub fn isEventLoopSuspended(instance_id: i32) bool {
    const lease = instance_map.beginControlPlane(instance_id) orelse return false;
    defer lease.end();
    return lease.ptrs.loop.isSuspended();
}

/// Wake a thread blocked in this instance's event loop. Safe from any thread.
pub fn wakeAsync(instance_id: i32) void {
    dispatch.wakeInstance(instance_id);
}

/// Force a synchronous garbage collection cycle. Exposed primarily for tests that need deterministic collection of weakly-referenced objects.
///
/// - QuickJS: calls `JS_RunGC` (sync, aggressive).
/// - JSC: calls `JSSynchronousEdenCollectForDebugging` followed by `JSSynchronousGarbageCollectForDebugging`. The two-phase sequence is required to both promote and then sweep weak handles — a single full-heap collection alone may leave weak refs dangling for a cycle.
pub fn runGc(instance_id: i32) void {
    const engine_thread = @import("runtime/owner_admission.zig");
    const lease = engine_thread.beginEval(instance_id);
    defer finishEvalEntry(instance_id, lease);
    if (!lease.allowed) return;
    const inst = instance_map.getInstance(instance_id) orelse return;
    switch (backend.active_backend) {
        .quickjs, .quickjs_ng => ActiveEngine.runGc(inst.engine_handles.runtime),
        .jsc => {
            const jsc_mod = @import("backend/jsc.zig");
            jsc_mod.JSSynchronousEdenCollectForDebugging(@ptrCast(inst.engine_handles.ctx));
            jsc_mod.JSSynchronousGarbageCollectForDebugging(@ptrCast(inst.engine_handles.ctx));
        },
        .escargot, .hermes, .jsvm, .v8 => ActiveEngine.runGc(inst.engine_handles.runtime),
    }
}

/// Queue a script for the engine thread. Returns false when the instance is unavailable, closing, or its queue cannot accept the script.
pub fn dispatchTask(instance_id: i32, script: [*:0]const u8) bool {
    const dispatched = instance_map.withInstanceReturn(instance_id, struct {
        script: []const u8,
        pub fn call(self: @This(), inst: *instance_map.EngineInstance) ?bool {
            if (inst.task_admission_closed or inst.teardown_pending or inst.isResetInProgressAtomic() or inst.monoCtx() == null) return false;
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
            return true;
        }
    }{ .script = std.mem.span(script) }) orelse false;
    if (dispatched) dispatch.wakeInstance(instance_id);
    return dispatched;
}

/// Destroy an engine instance.
pub fn destroy(instance_id: i32) void {
    const generation = instance_map.generationOf(instance_id) orelse {
        @import("runtime/owner_admission.zig").beforeDestroy(instance_id);
        return;
    };
    destroyGeneration(instance_id, generation);
}

pub fn destroyGeneration(instance_id: i32, generation: u64) void {
    const engine_thread = @import("runtime/owner_admission.zig");
    if (builtin.is_test) {
        if (before_teardown_claim_hook_for_testing) |hook| hook(instance_id, generation, before_teardown_claim_context_for_testing);
    }
    if (!instance_map.markTeardownPendingForGeneration(instance_id, generation)) return;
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
    if (claim == .stale) return;
    if (claim == .already_claimed) {
        if (!engine_thread.isTeardownOwnerThread(instance_id, generation))
            engine_thread.waitGenerationGone(instance_id, generation);
        return;
    }

    var owner_lease: engine_thread.TeardownOwnerLease = undefined;
    engine_thread.enterTeardownOwner(&owner_lease, instance_id, generation);
    defer engine_thread.leaveTeardownOwner(&owner_lease);
    signalDestroy(instance_id, generation);
    if (builtin.is_test) {
        if (test_only.after_destroy_signals) |hook| hook(test_only.context);
    }
    engine_thread.beforeDestroyClaimed(instance_id, generation);
}

pub fn destroyForGeneration(instance_id: i32, generation: u64) void {
    destroyGeneration(instance_id, generation);
}

fn signalDestroy(instance_id: i32, generation: u64) void {
    const signals = instance_map.beginTeardownSignals(instance_id, generation) orelse return;
    defer signals.end();
    signals.ptrs.loop.requestStop();
    const native_sync = @import("js_event_loop").native_sync;
    native_sync.cancelForInstance(instance_id);
    debugger_mod.abandon(instance_id);
    // Cancel waits registered during debugger release. Later registrations check teardown before starting host work.
    native_sync.cancelForInstance(instance_id);
}

/// Start generation-scoped teardown through the same owner path used by the public destroy operation.
pub fn destroyRuntimeForGeneration(instance_id: i32, generation: u64) void {
    destroyGeneration(instance_id, generation);
}

pub fn tryDestroyRuntimeForGeneration(instance_id: i32, generation: u64) bool {
    if (!@import("runtime/owner_admission.zig").isTeardownOwnerThread(instance_id, generation)) return false;
    const claimed_instance = instance_map.claimRuntimeTeardownForGeneration(instance_id, generation) orelse return false;
    return finishClaimedRuntimeTeardown(instance_id, claimed_instance);
}

fn finishClaimedRuntimeTeardown(instance_id: i32, claimed_instance: *instance_map.EngineInstance) bool {
    const inspector_state = @import("inspector/root.zig").state;
    var inspector_destroy_lease: inspector_state.EngineDestroyLease = .{};
    if (!inspector_state.beginEngineDestroy(instance_id, claimed_instance.generation, &inspector_destroy_lease))
        @panic("engine generation teardown already active");
    defer inspector_state.endEngineDestroy(&inspector_destroy_lease);
    const instance = beginRuntimeTeardown(instance_id, claimed_instance) orelse return false;
    releaseRuntimeResources(instance_id, instance);
    freeInstanceRuntime(instance_id, instance);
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

/// Release all context-bound per-instance resources while the backend context is still valid.
/// Shared by full engine teardown (reset_shard = false) and warm context reset (reset_shard = true)
/// so new per-instance resources cannot drift between the two lifecycle paths.
pub fn cancelQueuedSubmissions(instance_id: i32, instance: *instance_map.EngineInstance) void {
    instance.task_mutex.lock();
    for (instance.task_queue.pendingSlice()) |task| {
        instance.allocator.free(task);
        instance.resources.release(.script_task, task.len);
    }
    instance.task_queue.clear(instance.allocator);
    instance.task_mutex.unlock();
    dispatch.releaseAllTasksForInstance(instance_id);
}

pub fn releaseContextBoundResources(
    instance_id: i32,
    instance: *instance_map.EngineInstance,
    comptime reset_shard: bool,
) void {
    cancelQueuedSubmissions(instance_id, instance);
    @import("inspector/root.zig").dropInstance(instance_id);
    debugger_mod.detach(instance_id);
    @import("abi/api_bind.zig").dropInstance(instance_id);
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        if (instance.engine_handles.runtime) |rt| {
            backend.ActiveEngineModule.c_api.jsbay_qjs_clear_pending_jobs(rt);
        }
    }
    @import("abi/api_async.zig").cancelForInstance(types.InstanceId.fromInt(instance_id));
    timers.cancelAll(instance);
    @import("abi/property_keys.zig").dropInstance(instance_id);
    if (reset_shard) {
        @import("abi/api_value.zig").resetShardForInstance(instance);
    } else {
        @import("abi/api_value.zig").dropInstance(instance_id);
    }
    @import("value/buffers.zig").dropInstance(instance_id);
    @import("runtime/tsfn.zig").releaseAllForInstance(instance_id);
    @import("script/cjs.zig").uninstall(instance_id);
    @import("runtime/ref_admission.zig").forceResetBookkeeping(&instance.ref_bookkeeping);
    @import("backend/console_timers.zig").deinitInstance(instance_id);
    @import("inspector/async_stack.zig").deinitInstance(instance_id);
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        if (instance.engine_handles.ctx != null) {
            backend.ActiveEngineModule.weak.releaseWeakRefIntrinsics(
                instance.engine_handles.ctx,
                &instance.weakref_ctor,
                &instance.weakref_deref,
                &instance.has_weakref_intrinsics,
            );
        }
        if (instance.global_snapshot_atoms) |atoms| {
            if (instance.engine_handles.ctx != null) {
                backend.ActiveEngineModule.c_api.jsbay_qjs_free_global_snapshot(instance.engine_handles.ctx, atoms, instance.global_snapshot_len);
            }
            instance.global_snapshot_atoms = null;
            instance.global_snapshot_len = 0;
        }
    }
}

fn releaseRuntimeResources(instance_id: i32, instance: *instance_map.EngineInstance) void {
    releaseContextBoundResources(instance_id, instance, false);
    @import("runtime/promise.zig").dropHermesErrorObserver(instance_id);
    @import("runtime/promise.zig").dropEscargotErrorObserver(instance_id);
    _ = @import("runtime/runtime_control.zig").deinitForInstance(instance_id, instance);
    @import("runtime/engine_events.zig").clear(instance_id);
}

fn freeInstanceRuntime(instance_id: i32, instance: *instance_map.EngineInstance) void {
    debugger_mod.detach(instance_id);
    const handles = instance.engine_handles;
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        if (instance.global_snapshot_atoms) |atoms| {
            if (handles.ctx != null) backend.ActiveEngineModule.c_api.jsbay_qjs_free_global_snapshot(handles.ctx, atoms, instance.global_snapshot_len);
            instance.global_snapshot_atoms = null;
            instance.global_snapshot_len = 0;
        }
    }
    if (handles.runtime != null) {
        if (handles.ctx != null) {
            if (comptime !backend.active_traits.uses_quickjs_c_api) {
                ActiveEngine.runGc(handles.runtime);
                ActiveEngine.freeContext(handles.ctx);
                ActiveEngine.runGc(handles.runtime);
            } else {
                ActiveEngine.freeContext(handles.ctx);
            }
        }
        ActiveEngine.freeRuntime(handles.runtime);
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
    if (instance_map.getPtrs(instance_id) == null) return false;
    var queued = @import("runtime/js_scheduler.zig").beginQueuedTask(instance_id) orelse return false;
    const PendingScript = struct { script: [:0]const u8, resources: *@import("runtime/resource_limits.zig").Budget, allocator: std.mem.Allocator };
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
    const ctx = blk: {
        const live = instance_map.getInstance(instance_id) orelse break :blk null;
        break :blk live.monoCtx();
    } orelse {
        _ = queued.end();
        return false;
    };
    const result = ActiveEngine.eval(ctx, script, "<dispatch>");
    if (result.result) |value| std.heap.c_allocator.free(@constCast(value));
    if (result.err_is_heap) if (result.err) |value| std.heap.c_allocator.free(@constCast(value));
    _ = queued.end();
    return true;
}
