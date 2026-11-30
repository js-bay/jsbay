//! Escargot Runtime/Context lifecycle and eval — native EscargotPublic via C bridge.
const std = @import("std");
const types = @import("../../types.zig");
const c_api = @import("c_api.zig");

/// Match JSC: optional opaque pointers so `!= null` checks typecheck.
pub const Runtime = ?*c_api.Runtime;
pub const Context = ?*c_api.Context;

pub fn newRuntime() ?Runtime {
    return c_api.escargot_runtime_new();
}

pub fn setMaxStackSize(_: Runtime, _: usize) void {}

pub fn newContext(rt: Runtime) ?Context {
    return c_api.escargot_context_new(rt);
}

pub fn freeContext(ctx: Context) void {
    // Thread registration does not remove Context thread affinity; the engine frees contexts only on their creating thread.
    c_api.escargot_thread_enter();
    defer c_api.escargot_thread_leave();
    c_api.escargot_context_free(ctx);
}

pub fn freeRuntime(rt: Runtime) void {
    c_api.escargot_thread_enter();
    defer c_api.escargot_thread_leave();
    c_api.escargot_runtime_free(rt);
}

pub fn runGc(rt: Runtime) void {
    c_api.escargot_runtime_gc(rt);
}

fn shouldStopPendingJobDrain(instance_id: i32) bool {
    const runtime_control = @import("../../runtime/runtime_control.zig");
    if (runtime_control.isInterruptRequested(instance_id) or runtime_control.isStopRequested(instance_id)) return true;
    // Include the per-entry execution budget and shutdown grace, not only the absolute manual deadline; short Promise microtasks may finish without an opcode interrupt check, so without this an expired budget never ends the drain.
    return if (runtime_control.remainingEffectiveExecutionLimitMillis(instance_id)) |remaining| remaining == 0 else false;
}

/// C bridge job drains call this between `executePendingJob` so stop/budget can finish joining the engine thread.
export fn jsbay_escargot_should_stop_pending_job_drain(instance_id: c_int) callconv(.c) bool {
    return shouldStopPendingJobDrain(@intCast(instance_id));
}

/// Poll execution deadlines only; unsupported user-interrupt and lifecycle-stop APIs retain their existing capability contract.
export fn jsbay_escargot_should_terminate_execution(instance_id: c_int) callconv(.c) bool {
    const control = @import("../../runtime/runtime_control.zig");
    return if (control.remainingEffectiveExecutionLimitMillis(instance_id)) |remaining| remaining == 0 else false;
}

pub fn processPendingJobs(ctx: Context) void {
    // Match QuickJS/JSC: Deferred.settleWith can call this while an outer script/native callback is still on the stack; gate so Promise reactions wait for the outer checkpoint.
    if (ctx == null) return;
    if (!@import("../../runtime/scheduler_gate.zig").allows(@ptrCast(ctx))) return;
    defer @import("../../runtime/scheduler_gate.zig").finished(@ptrCast(ctx));
    const opaque_ptr = c_api.escargot_context_get_opaque(ctx);
    const instance_id: i32 = if (opaque_ptr) |p| @bitCast(@as(u32, @truncate(@intFromPtr(p)))) else 0;
    if (instance_id != 0 and shouldStopPendingJobDrain(instance_id)) return;
    c_api.escargot_process_pending_jobs(ctx);
}

pub fn eval(ctx: Context, script: []const u8, filename: []const u8) types.EvalResult {
    const raw = c_api.escargot_eval(ctx, script.ptr, script.len, filename.ptr, filename.len);
    defer c_api.escargot_eval_result_free(raw);
    if (raw.status != .success) return mapEvalFailure(raw);
    if (raw.err != null) return .{ .result = null, .err = "Invalid eval result", .err_is_heap = false };
    const result = if (raw.result) |ptr| std.heap.c_allocator.dupe(u8, ptr[0..raw.result_len]) catch return .{
        .result = null,
        .err = "Out of memory",
        .err_is_heap = false,
    } else null;
    return .{ .result = result, .err = null };
}

pub fn evalDiscardingResult(ctx: Context, script: []const u8, filename: []const u8) types.EvalResult {
    const raw = c_api.escargot_eval_discarding_result(ctx, script.ptr, script.len, filename.ptr, filename.len);
    defer c_api.escargot_eval_result_free(raw);
    if (raw.status != .success) return mapEvalFailure(raw);
    if (raw.result != null or raw.err != null) return .{ .result = null, .err = "Invalid eval result", .err_is_heap = false };
    return .{ .result = null, .err = null };
}

fn mapEvalFailure(raw: c_api.EvalResultC) types.EvalResult {
    if (raw.status == .out_of_memory) return .{ .result = null, .err = "Out of memory", .err_is_heap = false };
    if (raw.err) |ptr| {
        const err = std.heap.c_allocator.dupe(u8, ptr[0..raw.err_len]) catch return .{
            .result = null,
            .err = "Out of memory",
            .err_is_heap = false,
        };
        return .{ .result = null, .err = err, .err_is_heap = true };
    }
    return .{ .result = null, .err = switch (raw.status) {
        .success => "Invalid eval failure status",
        .javascript_error => "JavaScript error",
        .out_of_memory => unreachable,
        .native_error => "Native evaluation failure",
    }, .err_is_heap = false };
}

pub fn threadEnter() void {
    c_api.escargot_thread_enter();
}
pub fn threadLeave() void {
    c_api.escargot_thread_leave();
}
