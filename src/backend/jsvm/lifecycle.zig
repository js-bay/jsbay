//! Runtime and context lifecycle, evaluation, and GC/heap helpers for the OpenHarmony JSVM backend.

const std = @import("std");
const types = @import("../../types.zig");
const c_api = @import("c_api.zig");

pub const Runtime = ?*c_api.Runtime;
pub const Context = ?*c_api.Context;

/// Adopt a NUL-terminated malloc buffer returned from jsvm_bridge.c into a Zig slice whose ownership follows standard heap-free rules. Zero-length allocations are freed immediately and replaced with an empty literal because Allocator.free treats zero-length slices as no-ops.
pub fn takeOwnedMallocBytes(ptr_opt: ?[*]u8, len: usize) ?[]u8 {
    const p = ptr_opt orelse return null;
    if (len == 0) {
        c_api.jsvm_free_bytes(@ptrCast(p));
        return "";
    }
    return p[0..len];
}

pub fn newRuntime() Runtime {
    return newRuntimeWithMaxHeap(0);
}

threadlocal var runtime_init_failed: bool = false;

pub fn newRuntimeWithMaxHeap(max_heap_bytes: usize) Runtime {
    var init_failed: c_int = 0;
    const rt = c_api.jsvm_runtime_new(@intCast(max_heap_bytes), &init_failed);
    runtime_init_failed = init_failed != 0;
    return rt;
}

pub fn runtimeInitFailed() bool {
    return runtime_init_failed;
}

pub fn setMaxStackSize(_: Runtime, _: usize) void {}

threadlocal var context_new_failed_oom: bool = false;

pub fn newContext(rt: Runtime) Context {
    var oom: c_int = 0;
    const ctx = c_api.jsvm_context_new(rt, &oom);
    context_new_failed_oom = oom != 0;
    return ctx;
}

pub fn contextNewFailedOom() bool {
    return context_new_failed_oom;
}

pub fn freeContext(ctx: Context) void {
    c_api.jsvm_context_free(ctx);
}

pub fn freeRuntime(rt: Runtime) void {
    c_api.jsvm_runtime_free(rt);
}

pub fn runGc(rt: Runtime) void {
    c_api.jsvm_runtime_gc(rt);
}

pub fn heapStats(rt: Runtime) ?struct { used: u64, total: u64 } {
    if (rt == null) return null;
    var used: u64 = 0;
    var total: u64 = 0;
    c_api.jsvm_runtime_heap_stats(rt, &used, &total);
    return .{ .used = used, .total = total };
}

fn evalImpl(ctx: Context, source: []const u8, filename: []const u8, stringify_result: bool) types.EvalResult {
    if (ctx == null) return .{ .result = null, .err = "Out of memory", .err_is_heap = false };
    const src_ptr: [*]const u8 = if (source.len > 0) source.ptr else @as([*]const u8, @ptrCast(""));
    const fname_ptr: [*]const u8 = if (filename.len > 0) filename.ptr else @as([*]const u8, @ptrCast(""));
    const r = c_api.jsvm_eval(ctx, src_ptr, source.len, fname_ptr, filename.len, stringify_result);
    if (r.err != null) {
        if (r.result) |res| c_api.jsvm_free_bytes(@ptrCast(res));
        if (r.err_len == 0) {
            c_api.jsvm_free_bytes(@ptrCast(r.err));
            return .{ .result = null, .err = "JavaScript error", .err_is_heap = false };
        }
        return .{ .result = null, .err = r.err.?[0..r.err_len], .err_is_heap = true };
    }
    const result = takeOwnedMallocBytes(r.result, r.result_len);
    return .{ .result = result, .err = null, .err_is_heap = false };
}

pub fn eval(ctx: Context, source: []const u8, filename: []const u8) types.EvalResult {
    return evalImpl(ctx, source, filename, true);
}

pub fn evalDiscardingResult(ctx: Context, source: []const u8, filename: []const u8) types.EvalResult {
    return evalImpl(ctx, source, filename, false);
}

pub fn hasPendingCheckpointWork(_: Context) bool {
    return true;
}

pub fn processPendingJobs(ctx: Context) void {
    if (ctx == null) return;
    if (!@import("../../runtime/scheduler_gate.zig").allows(@ptrCast(ctx))) return;
    defer @import("../../runtime/scheduler_gate.zig").finished(@ptrCast(ctx));
    c_api.jsvm_process_pending_jobs(ctx);
    const instance_id: i32 = if (c_api.jsvm_context_get_opaque(ctx)) |p|
        @bitCast(@as(u32, @truncate(@intFromPtr(p))))
    else
        @import("../../runtime/instance_map.zig").findByContextAddr(@intFromPtr(ctx.?)) orelse return;
    @import("../../runtime/owner_admission.zig").runDeferredDrain(instance_id);
}

pub fn suspendJsOwner(ctx: Context) void {
    if (ctx == null) return;
    c_api.jsvm_context_suspend_owner(ctx);
}

pub fn resumeJsOwner(ctx: Context) void {
    if (ctx == null) return;
    c_api.jsvm_context_resume_owner(ctx);
}

pub fn canSuspendJsOwner(ctx: Context) bool {
    if (ctx == null) return true;
    return !c_api.jsvm_context_in_active_scope(ctx);
}
