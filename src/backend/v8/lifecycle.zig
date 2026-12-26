//! V8 Runtime/Context lifecycle and eval via the V8 C++ bridge.
const std = @import("std");
const types = @import("../../types.zig");
const c_api = @import("c_api.zig");

pub const Runtime = ?*c_api.Runtime;
pub const Context = ?*c_api.Context;

pub fn newRuntime() ?Runtime {
    return newRuntimeWithMaxHeap(0);
}

pub fn newRuntimeWithMaxHeap(max_heap_bytes: u64) ?Runtime {
    return c_api.v8_runtime_new(max_heap_bytes);
}

pub fn setMaxStackSize(_: Runtime, _: usize) void {}

pub fn newContext(rt: Runtime) ?Context {
    return c_api.v8_context_new(rt);
}

pub fn freeContext(ctx: Context) void {
    c_api.v8_context_free(ctx);
}

pub fn freeRuntime(rt: Runtime) void {
    c_api.v8_runtime_free(rt);
}

pub fn suspendJsOwner(ctx: Context) void {
    if (ctx == null) return;
    c_api.v8_context_suspend_owner(ctx);
}

pub fn resumeJsOwner(ctx: Context) void {
    if (ctx == null) return;
    c_api.v8_context_resume_owner(ctx);
}

pub fn runGc(rt: Runtime) void {
    c_api.v8_runtime_gc(rt);
}

pub fn hasPendingCheckpointWork(_: Context) bool {
    return true;
}

pub fn processPendingJobs(ctx: Context) void {
    if (ctx == null) return;
    if (!@import("../../runtime/scheduler_gate.zig").allows(@ptrCast(ctx))) return;
    defer @import("../../runtime/scheduler_gate.zig").finished(@ptrCast(ctx));
    c_api.v8_process_pending_jobs(ctx);
    const instance_id: i32 = if (c_api.v8_context_get_opaque(ctx)) |p|
        @bitCast(@as(u32, @truncate(@intFromPtr(p))))
    else
        @import("../../runtime/instance_map.zig").findByContextAddr(@intFromPtr(ctx.?)) orelse return;
    @import("../../runtime/owner_admission.zig").runDeferredDrain(instance_id);
}

fn toEvalResult(raw: c_api.EvalResultC, discard_result: bool) types.EvalResult {
    const result = if (discard_result) blk: {
        if (raw.result) |r| std.c.free(r);
        break :blk null;
    } else c_api.takeMallocSlice(raw.result, raw.result_len);
    if (raw.err != null) {
        const decoded = c_api.decodeEvalError(raw.err, raw.err_len, "script evaluation failed");
        return .{ .result = result, .err = decoded.slice, .err_is_heap = decoded.is_heap };
    }
    return .{ .result = result, .err = null, .err_is_heap = false };
}

pub fn eval(ctx: Context, script: []const u8, filename: []const u8) types.EvalResult {
    const raw = c_api.v8_eval(ctx, script.ptr, script.len, filename.ptr, filename.len);
    return toEvalResult(raw, false);
}

pub fn evalDiscardingResult(ctx: Context, script: []const u8, filename: []const u8) types.EvalResult {
    const raw = c_api.v8_eval_discarding_result(ctx, script.ptr, script.len, filename.ptr, filename.len);
    return toEvalResult(raw, true);
}

pub fn runtimeInitConfigFailed() bool {
    return c_api.v8_runtime_init_config_failed() != 0;
}
