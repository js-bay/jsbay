//! Shared runtime control implementation — interrupt handling, GC, memory usage.

const std = @import("std");

pub fn create(
    comptime c: type,
    comptime io: type,
    comptime sample_hook: type,
    comptime normalize_unlimited_sentinel: bool,
) type {
    const qjs = c.qjs;

    return struct {
        /// Opaque per-instance state owned by runtime_control.zig; its shared prefix matches the fields read by the interrupt trampoline.
        pub const QjsInterruptState = extern struct {
            /// Non-zero when an interrupt has been requested from another thread.
            interrupt_requested: u8,
            _pad: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
            /// Absolute deadline in milliseconds since engine start (monotonic); zero means "no limit". Read atomically.
            deadline_ms: u64,
            instance_id: i32 = -1,
            budget_millis: u64 = 0,
            budget_deadline_ms: u64 = 0,
            budget_depth: usize = 0,
            shutdown_deadline_ms: u64 = 0,
            shutdown_phase: c_int = 0,
            exec_epoch: u64 = 0,
            interrupt_target: u64 = 0,
        };

        pub const QjsMemoryUsageSnapshot = struct {
            malloc_count: u64,
            malloc_size: u64,
            malloc_limit: u64,
            memory_used_count: u64,
            memory_used_size: u64,
            atom_count: u64,
            atom_size: u64,
            obj_count: u64,
            obj_size: u64,
            shape_count: u64,
        };

        /// C trampoline: called by QuickJS periodically during JS execution. Returns non-zero to trigger interrupt (QuickJS throws InternalError).
        fn qjsInterruptTrampoline(_: ?*qjs.JSRuntime, opaque_ptr: ?*anyopaque) callconv(.c) c_int {
            const state_ptr = opaque_ptr orelse return 0;
            const state: *QjsInterruptState = @ptrCast(@alignCast(state_ptr));

            const req_ptr: *std.atomic.Value(u8) = @ptrCast(&state.interrupt_requested);
            if (req_ptr.load(.monotonic) != 0) return 1;

            const shutdown_ptr: *@import("../../platform/atomic64.zig").Value(u64) = @ptrCast(&state.shutdown_deadline_ms);
            const deadline_ptr: *@import("../../platform/atomic64.zig").Value(u64) = @ptrCast(&state.deadline_ms);
            const budget_ptr: *@import("../../platform/atomic64.zig").Value(u64) = @ptrCast(&state.budget_deadline_ms);
            const shutdown_deadline = shutdown_ptr.load(.monotonic);
            const deadline = deadline_ptr.load(.monotonic);
            const budget_deadline = budget_ptr.load(.monotonic);
            if ((shutdown_deadline | deadline | budget_deadline) != 0) {
                const now: u64 = @intCast(io.monotonicMilliseconds());
                if ((shutdown_deadline != 0 and now >= shutdown_deadline) or
                    (deadline != 0 and now >= deadline) or
                    (budget_deadline != 0 and now >= budget_deadline)) return 1;
            }

            if (state.instance_id >= 0) {
                if (sample_hook.load()) |hook| hook(state.instance_id);
            }
            return 0;
        }

        /// Install the interrupt handler onto `rt`, using `state` as the opaque carrier. `state` MUST outlive the runtime (the handler is called from the JS thread during eval).
        pub fn qjsInstallInterruptHandler(rt: ?*qjs.JSRuntime, state: *QjsInterruptState) void {
            qjs.JS_SetInterruptHandler(rt, qjsInterruptTrampoline, @ptrCast(state));
        }

        /// Remove the interrupt handler (pass null fn). Call before freeing `state`.
        pub fn qjsUninstallInterruptHandler(rt: ?*qjs.JSRuntime) void {
            qjs.JS_SetInterruptHandler(rt, null, null);
        }

        /// Force a synchronous GC pass on the runtime.
        pub fn qjsRunGc(rt: ?*qjs.JSRuntime) void {
            qjs.JS_RunGC(rt);
        }

        /// Set the maximum heap memory (bytes) QuickJS may allocate before GC is forced (0 = unlimited). Runtime-wide, so it must be called on the engine's owning thread before untrusted scripts run.
        pub fn qjsSetMemoryLimit(rt: ?*qjs.JSRuntime, limit: usize) void {
            const native_limit = if (normalize_unlimited_sentinel and limit == 0) std.math.maxInt(usize) else limit;
            qjs.JS_SetMemoryLimit(rt, native_limit);
        }

        /// Snapshot runtime memory usage. Fields on the native JSMemoryUsage struct we don't carry through are dropped.
        pub fn qjsMemoryUsage(rt: ?*qjs.JSRuntime) QjsMemoryUsageSnapshot {
            var raw: qjs.JSMemoryUsage = undefined;
            qjs.JS_ComputeMemoryUsage(rt, &raw);
            const raw_malloc_limit: u64 = @intCast(@max(raw.malloc_limit, 0));
            const malloc_limit = if (normalize_unlimited_sentinel and raw_malloc_limit == @as(u64, @intCast(std.math.maxInt(usize))))
                0
            else
                raw_malloc_limit;
            return .{
                .malloc_count = @intCast(@max(raw.malloc_count, 0)),
                .malloc_size = @intCast(@max(raw.malloc_size, 0)),
                .malloc_limit = malloc_limit,
                .memory_used_count = @intCast(@max(raw.memory_used_count, 0)),
                .memory_used_size = @intCast(@max(raw.memory_used_size, 0)),
                .atom_count = @intCast(@max(raw.atom_count, 0)),
                .atom_size = @intCast(@max(raw.atom_size, 0)),
                .obj_count = @intCast(@max(raw.obj_count, 0)),
                .obj_size = @intCast(@max(raw.obj_size, 0)),
                .shape_count = @intCast(@max(raw.shape_count, 0)),
            };
        }
    };
}
