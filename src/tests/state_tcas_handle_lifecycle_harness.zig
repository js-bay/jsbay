//! Bounded state_tcas model for the opaque-handle generation, lease, and teardown lifecycle.
//!
//! Models the C ABI handle contract (`src/abi/engine_handle.zig`, `src/runtime/instance_map.zig`, `src/runtime/turn_directory.zig`):
//! - A single slot id is reused across generations 1..max_generations while callers may retain a stale handle from an earlier generation.
//! - Fast-turn leases (`jsbay_engine_with_turn` / `jsbay_engine_with_local_scope`) and control-plane leases (`beginControlPlane`) must verify both live admission and handle generation.
//! - `jsbay_engine_destroy` closes admission once; a second destroy of an already-closing or destroyed handle returns `JSBAY_INSTANCE_NOT_FOUND`.
//! - Physical teardown may only complete after all active fast-turn and control-plane leases have drained.
//!
//! Run: `zig build test-state-tcas -Dtest-filter="state_tcas handle:"`

const std = @import("std");
const state_tcas = @import("state_tcas");
const engine_handle_codec = @import("engine_handle_codec");

const SlotState = enum {
    empty,
    live,
    teardown_pending,
};

const Act = enum {
    create_instance,
    acquire_fast_turn_live,
    acquire_fast_turn_stale,
    release_fast_turn,
    acquire_control_plane_live,
    acquire_control_plane_stale,
    release_control_plane,
    destroy_live,
    destroy_stale,
    finish_physical_teardown,
};

const encodeHandle = engine_handle_codec.encode;
const decodeHandle = engine_handle_codec.decode;

const HandleLifecycleModel = struct {
    const slot_id: i32 = 1;
    const max_generations: u64 = 2;
    const max_fast_turn_leases: u8 = 1;
    const max_control_plane_leases: u8 = 1;

    slot_state: SlotState = .empty,
    live_generation: u64 = 0,
    next_generation: u64 = 1,
    live_handle: u64 = 0,
    stale_handle: u64 = 0,
    fast_turn_leases: u8 = 0,
    control_plane_leases: u8 = 0,

    // Deferred destroy flag: set when destroy arrives while a fast-turn or control-plane lease is active.
    deferred_eval_destroy: bool = false,
    destroys_accepted_for_gen: u8 = 0,

    // Fault-injection switches used by negative tests to verify Safety catches each defect class.
    enforce_fast_turn_generation: bool = true,
    enforce_single_destroy: bool = true,
    enforce_lease_drain_before_teardown: bool = true,

    // Safety violation counters.
    stale_admissions: usize = 0,
    double_destroy_ok: usize = 0,
    uaf_teardown: usize = 0,
    completed_teardowns: usize = 0,

    // Action budgets to keep DFS finite and acyclic while exercising slot reuse and concurrent lease draining.
    live_lease_ops_left: u8 = 2,
    stale_probes_left: u8 = 1,
    double_destroy_probes_left: u8 = 1,

    stack: [64]Snapshot = undefined,
    sp: usize = 0,

    const Snapshot = struct {
        slot_state: SlotState,
        live_generation: u64,
        next_generation: u64,
        live_handle: u64,
        stale_handle: u64,
        fast_turn_leases: u8,
        control_plane_leases: u8,
        deferred_eval_destroy: bool,
        destroys_accepted_for_gen: u8,
        stale_admissions: usize,
        double_destroy_ok: usize,
        uaf_teardown: usize,
        completed_teardowns: usize,
        live_lease_ops_left: u8,
        stale_probes_left: u8,
        double_destroy_probes_left: u8,
    };

    fn snapshot(self: *const @This()) Snapshot {
        return .{
            .slot_state = self.slot_state,
            .live_generation = self.live_generation,
            .next_generation = self.next_generation,
            .live_handle = self.live_handle,
            .stale_handle = self.stale_handle,
            .fast_turn_leases = self.fast_turn_leases,
            .control_plane_leases = self.control_plane_leases,
            .deferred_eval_destroy = self.deferred_eval_destroy,
            .destroys_accepted_for_gen = self.destroys_accepted_for_gen,
            .stale_admissions = self.stale_admissions,
            .double_destroy_ok = self.double_destroy_ok,
            .uaf_teardown = self.uaf_teardown,
            .completed_teardowns = self.completed_teardowns,
            .live_lease_ops_left = self.live_lease_ops_left,
            .stale_probes_left = self.stale_probes_left,
            .double_destroy_probes_left = self.double_destroy_probes_left,
        };
    }

    pub fn fillEnabled(self: *const @This(), out: *[10]Act) usize {
        var n: usize = 0;
        if (self.slot_state == .empty and self.next_generation <= max_generations) {
            out[n] = .create_instance;
            n += 1;
        }
        if (self.slot_state == .live and self.live_lease_ops_left > 0 and self.fast_turn_leases < max_fast_turn_leases) {
            out[n] = .acquire_fast_turn_live;
            n += 1;
        }
        if (self.stale_handle != 0 and self.stale_probes_left > 0 and self.fast_turn_leases < max_fast_turn_leases) {
            out[n] = .acquire_fast_turn_stale;
            n += 1;
        }
        if (self.fast_turn_leases > 0) {
            out[n] = .release_fast_turn;
            n += 1;
        }
        if (self.slot_state == .live and self.live_lease_ops_left > 0 and self.control_plane_leases < max_control_plane_leases) {
            out[n] = .acquire_control_plane_live;
            n += 1;
        }
        if (self.stale_handle != 0 and self.stale_probes_left > 0 and self.control_plane_leases < max_control_plane_leases) {
            out[n] = .acquire_control_plane_stale;
            n += 1;
        }
        if (self.control_plane_leases > 0) {
            out[n] = .release_control_plane;
            n += 1;
        }
        if (self.live_handle != 0 and (self.slot_state == .live or (self.slot_state == .teardown_pending and self.double_destroy_probes_left > 0))) {
            out[n] = .destroy_live;
            n += 1;
        }
        if (self.stale_handle != 0 and self.stale_probes_left > 0) {
            out[n] = .destroy_stale;
            n += 1;
        }
        if (self.slot_state == .teardown_pending and
            (!self.enforce_lease_drain_before_teardown or (self.fast_turn_leases == 0 and self.control_plane_leases == 0)))
        {
            out[n] = .finish_physical_teardown;
            n += 1;
        }
        return n;
    }

    fn admitFastTurn(self: *@This(), handle: u64, is_stale_caller: bool) void {
        const decoded = decodeHandle(handle) orelse return;
        if (decoded.id != slot_id or self.slot_state != .live) return;
        if (self.enforce_fast_turn_generation and decoded.generation != self.live_generation) return;
        self.fast_turn_leases += 1;
        if (is_stale_caller or decoded.generation != self.live_generation) {
            self.stale_admissions += 1;
        }
    }

    fn admitControlPlane(self: *@This(), handle: u64, is_stale_caller: bool) void {
        const decoded = decodeHandle(handle) orelse return;
        if (decoded.id != slot_id or self.slot_state != .live) return;
        if (decoded.generation != self.live_generation) return;
        self.control_plane_leases += 1;
        if (is_stale_caller) {
            self.stale_admissions += 1;
        }
    }

    fn tryDestroy(self: *@This(), handle: u64, is_stale_caller: bool) void {
        const decoded = decodeHandle(handle) orelse return;
        if (decoded.id != slot_id) return;
        if (self.slot_state == .empty) return;
        if (self.enforce_single_destroy and self.slot_state != .live) {
            // Second destroy on teardown_pending must return JSBAY_INSTANCE_NOT_FOUND.
            return;
        }
        if (decoded.generation != self.live_generation) return;
        self.slot_state = .teardown_pending;
        if (self.fast_turn_leases > 0 or self.control_plane_leases > 0) {
            self.deferred_eval_destroy = true;
        }
        self.destroys_accepted_for_gen += 1;
        if (self.destroys_accepted_for_gen > 1) {
            self.double_destroy_ok += 1;
        }
        if (is_stale_caller) {
            self.stale_admissions += 1;
        }
    }

    pub fn step(self: *@This(), act: Act) !void {
        self.stack[self.sp] = self.snapshot();
        self.sp += 1;

        switch (act) {
            .create_instance => {
                if (self.slot_state != .empty) return error.SlotOccupied;
                if (self.live_handle != 0) self.stale_handle = self.live_handle;
                self.live_generation = self.next_generation;
                self.next_generation += 1;
                self.live_handle = encodeHandle(slot_id, self.live_generation);
                self.slot_state = .live;
                self.deferred_eval_destroy = false;
                self.destroys_accepted_for_gen = 0;
            },
            .acquire_fast_turn_live => {
                self.live_lease_ops_left -= 1;
                self.admitFastTurn(self.live_handle, false);
            },
            .acquire_fast_turn_stale => {
                self.stale_probes_left -= 1;
                self.admitFastTurn(self.stale_handle, true);
            },
            .release_fast_turn => {
                if (self.fast_turn_leases == 0) return error.Underflow;
                self.fast_turn_leases -= 1;
            },
            .acquire_control_plane_live => {
                self.live_lease_ops_left -= 1;
                self.admitControlPlane(self.live_handle, false);
            },
            .acquire_control_plane_stale => {
                self.stale_probes_left -= 1;
                self.admitControlPlane(self.stale_handle, true);
            },
            .release_control_plane => {
                if (self.control_plane_leases == 0) return error.Underflow;
                self.control_plane_leases -= 1;
            },
            .destroy_live => {
                if (self.slot_state == .teardown_pending) self.double_destroy_probes_left -= 1;
                self.tryDestroy(self.live_handle, false);
            },
            .destroy_stale => {
                self.stale_probes_left -= 1;
                self.tryDestroy(self.stale_handle, true);
            },
            .finish_physical_teardown => {
                if (self.fast_turn_leases > 0 or self.control_plane_leases > 0) {
                    self.uaf_teardown += 1;
                }
                self.slot_state = .empty;
                self.deferred_eval_destroy = false;
                self.completed_teardowns += 1;
            },
        }
    }

    pub fn undo(self: *@This(), act: Act) void {
        _ = act;
        self.sp -= 1;
        const s = self.stack[self.sp];
        self.slot_state = s.slot_state;
        self.live_generation = s.live_generation;
        self.next_generation = s.next_generation;
        self.live_handle = s.live_handle;
        self.stale_handle = s.stale_handle;
        self.fast_turn_leases = s.fast_turn_leases;
        self.control_plane_leases = s.control_plane_leases;
        self.deferred_eval_destroy = s.deferred_eval_destroy;
        self.destroys_accepted_for_gen = s.destroys_accepted_for_gen;
        self.stale_admissions = s.stale_admissions;
        self.double_destroy_ok = s.double_destroy_ok;
        self.uaf_teardown = s.uaf_teardown;
        self.completed_teardowns = s.completed_teardowns;
        self.live_lease_ops_left = s.live_lease_ops_left;
        self.stale_probes_left = s.stale_probes_left;
        self.double_destroy_probes_left = s.double_destroy_probes_left;
    }

    pub fn safetyOk(ctx: *@This()) !void {
        if (ctx.stale_admissions > 0) return error.SafetyViolation;
        if (ctx.double_destroy_ok > 0) return error.SafetyViolation;
        if (ctx.uaf_teardown > 0) return error.SafetyViolation;
        if (ctx.slot_state == .empty and (ctx.fast_turn_leases > 0 or ctx.control_plane_leases > 0)) {
            return error.SafetyViolation;
        }
    }

    pub fn isEnabled(ctx: *@This()) bool {
        return ctx.live_generation > 0;
    }

    pub fn isGoal(ctx: *@This()) bool {
        return ctx.completed_teardowns == max_generations and
            ctx.slot_state == .empty and
            ctx.fast_turn_leases == 0 and
            ctx.control_plane_leases == 0;
    }
};

test "state_tcas handle: DFS verifies opaque-handle generation, lease drain, and double-destroy safety" {
    var model: HandleLifecycleModel = .{};
    var saf = state_tcas.monitor.Safety(*HandleLifecycleModel){
        .ctx = &model,
        .checkFn = HandleLifecycleModel.safetyOk,
    };
    var liv = state_tcas.monitor.Liveness(*HandleLifecycleModel){
        .ctx = &model,
        .enabledFn = HandleLifecycleModel.isEnabled,
        .goalFn = HandleLifecycleModel.isGoal,
    };

    const Adapter = struct {
        inner: *HandleLifecycleModel,
        saf: *state_tcas.monitor.Safety(*HandleLifecycleModel),
        liv: *state_tcas.monitor.Liveness(*HandleLifecycleModel),
        acts_buf: [10]Act = undefined,

        pub fn enabled(self: *@This()) []const Act {
            const n = self.inner.fillEnabled(&self.acts_buf);
            return self.acts_buf[0..n];
        }
        pub fn step(self: *@This(), act: Act) !void {
            try self.inner.step(act);
            try self.saf.observe();
            self.liv.note();
        }
        pub fn undo(self: *@This(), act: Act) void {
            self.inner.undo(act);
        }
    };

    var adapter: Adapter = .{ .inner = &model, .saf = &saf, .liv = &liv };
    var stats: state_tcas.explore.Stats = .{};
    try state_tcas.explore.dfs(Act, &adapter, 16384, &stats);
    try liv.finish();
    try std.testing.expect(stats.visits > 50);
    try std.testing.expect(stats.expansions > 20);
    // Undo restored seed.
    try std.testing.expectEqual(SlotState.empty, model.slot_state);
    try std.testing.expectEqual(@as(u64, 0), model.live_generation);
}

test "state_tcas handle: DFS catches stale-handle fast-turn admission when generation check is omitted" {
    var model: HandleLifecycleModel = .{
        .enforce_fast_turn_generation = false,
    };
    var saf = state_tcas.monitor.Safety(*HandleLifecycleModel){
        .ctx = &model,
        .checkFn = HandleLifecycleModel.safetyOk,
    };

    const Adapter = struct {
        inner: *HandleLifecycleModel,
        saf: *state_tcas.monitor.Safety(*HandleLifecycleModel),
        acts_buf: [10]Act = undefined,

        pub fn enabled(self: *@This()) []const Act {
            const n = self.inner.fillEnabled(&self.acts_buf);
            return self.acts_buf[0..n];
        }
        pub fn step(self: *@This(), act: Act) !void {
            try self.inner.step(act);
            try self.saf.observe();
        }
        pub fn undo(self: *@This(), act: Act) void {
            self.inner.undo(act);
        }
    };

    var adapter: Adapter = .{ .inner = &model, .saf = &saf };
    var stats: state_tcas.explore.Stats = .{};
    try std.testing.expectError(
        error.SafetyViolation,
        state_tcas.explore.dfs(Act, &adapter, 4096, &stats),
    );
}

test "state_tcas handle: opaque handle encoding rejects zero and distinguishes slot reuse generations" {
    try std.testing.expectEqual(@as(u64, 0), encodeHandle(1, 0));
    try std.testing.expect(decodeHandle(0) == null);
    try std.testing.expect(decodeHandle(0x0000_0000_0000_0001) == null);

    const h1 = encodeHandle(42, 1);
    const h2 = encodeHandle(42, 2);
    try std.testing.expect(h1 != 0);
    try std.testing.expect(h2 != 0);
    try std.testing.expect(h1 != h2);

    const d1 = decodeHandle(h1) orelse return error.ExpectedDecode;
    const d2 = decodeHandle(h2) orelse return error.ExpectedDecode;
    try std.testing.expectEqual(@as(i32, 42), d1.id);
    try std.testing.expectEqual(@as(u64, 1), d1.generation);
    try std.testing.expectEqual(@as(i32, 42), d2.id);
    try std.testing.expectEqual(@as(u64, 2), d2.generation);
}

test "state_tcas handle: DFS catches double-destroy when single-destroy gate is omitted" {
    var model: HandleLifecycleModel = .{
        .enforce_single_destroy = false,
    };
    var saf = state_tcas.monitor.Safety(*HandleLifecycleModel){
        .ctx = &model,
        .checkFn = HandleLifecycleModel.safetyOk,
    };
    const Adapter = struct {
        inner: *HandleLifecycleModel,
        saf: *state_tcas.monitor.Safety(*HandleLifecycleModel),
        acts_buf: [10]Act = undefined,
        pub fn enabled(self: *@This()) []const Act {
            const n = self.inner.fillEnabled(&self.acts_buf);
            return self.acts_buf[0..n];
        }
        pub fn step(self: *@This(), act: Act) !void {
            try self.inner.step(act);
            try self.saf.observe();
        }
        pub fn undo(self: *@This(), act: Act) void {
            self.inner.undo(act);
        }
    };
    var adapter: Adapter = .{ .inner = &model, .saf = &saf };
    var stats: state_tcas.explore.Stats = .{};
    try std.testing.expectError(error.SafetyViolation, state_tcas.explore.dfs(Act, &adapter, 16384, &stats));
    try std.testing.expect(model.double_destroy_ok > 0);
}

test "state_tcas handle: DFS catches premature teardown when lease drain gate is omitted" {
    var model: HandleLifecycleModel = .{
        .enforce_lease_drain_before_teardown = false,
    };
    var saf = state_tcas.monitor.Safety(*HandleLifecycleModel){
        .ctx = &model,
        .checkFn = HandleLifecycleModel.safetyOk,
    };
    const Adapter = struct {
        inner: *HandleLifecycleModel,
        saf: *state_tcas.monitor.Safety(*HandleLifecycleModel),
        acts_buf: [10]Act = undefined,
        pub fn enabled(self: *@This()) []const Act {
            const n = self.inner.fillEnabled(&self.acts_buf);
            return self.acts_buf[0..n];
        }
        pub fn step(self: *@This(), act: Act) !void {
            try self.inner.step(act);
            try self.saf.observe();
        }
        pub fn undo(self: *@This(), act: Act) void {
            self.inner.undo(act);
        }
    };
    var adapter: Adapter = .{ .inner = &model, .saf = &saf };
    var stats: state_tcas.explore.Stats = .{};
    try std.testing.expectError(error.SafetyViolation, state_tcas.explore.dfs(Act, &adapter, 16384, &stats));
    try std.testing.expect(model.uaf_teardown > 0);
}
