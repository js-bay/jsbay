//! Formal state_tcas model exploration for TurnDirectory concurrent admission, split CAS, thread-active barriers, waiter handoff, drain, and generation reuse.
//!
//! Run: `zig build test-state-tcas`

const std = @import("std");
const state_tcas = @import("state_tcas");

const ReaderPhase = enum(u2) {
    idle = 0,
    cas_pending = 1,
    active = 2,
};

const Act = enum {
    publish_gen1,
    publish_gen2,
    r1_load,
    r1_cas,
    r1_validate,
    r1_leave,
    r2_load,
    r2_cas,
    r2_validate,
    r2_leave,
    enter_thread_active_begin,
    enter_thread_active_finish,
    leave_thread_active,
    enter_exclusive_begin,
    enter_exclusive_wait,
    leave_exclusive,
    set_closing_begin,
    destroy_drain_finish,
};

const Snapshot = struct {
    slot_gen: u64,
    epoch: u64,
    refs: u32,
    fast_ready: bool,
    closing: bool,
    exclusive: bool,
    thread_active: bool,
    waiter_armed: bool,
    restore_fast_on_leave: bool,
    exclusive_depth: u32,
    exclusive_waiting: bool,
    thread_active_waiting: bool,
    closing_waiting: bool,
    payload_alive: bool,
    r1_phase: ReaderPhase,
    r1_obs_gen: u64,
    r2_phase: ReaderPhase,
    r2_obs_gen: u64,
    reusable_for_gen2: bool,
    gen2_published: bool,
    used_after_free: bool,
    admitted_while_closing: bool,
    lost_wakeup: bool,
};

const Model = struct {
    slot_gen: u64 = 0,
    epoch: u64 = 0,
    refs: u32 = 0,
    fast_ready: bool = false,
    closing: bool = false,
    exclusive: bool = false,
    thread_active: bool = false,
    waiter_armed: bool = false,
    restore_fast_on_leave: bool = false,
    exclusive_depth: u32 = 0,
    exclusive_waiting: bool = false,
    thread_active_waiting: bool = false,
    closing_waiting: bool = false,
    payload_alive: bool = false,
    r1_phase: ReaderPhase = .idle,
    r1_obs_gen: u64 = 0,
    r2_phase: ReaderPhase = .idle,
    r2_obs_gen: u64 = 0,
    reusable_for_gen2: bool = false,
    gen2_published: bool = false,
    used_after_free: bool = false,
    admitted_while_closing: bool = false,
    lost_wakeup: bool = false,
    acts_buf: [18]Act = undefined,
    sp: usize = 0,
    frames: [96]Snapshot = undefined,

    fn pushFrame(self: *Model) void {
        self.frames[self.sp] = .{
            .slot_gen = self.slot_gen,
            .epoch = self.epoch,
            .refs = self.refs,
            .fast_ready = self.fast_ready,
            .closing = self.closing,
            .exclusive = self.exclusive,
            .thread_active = self.thread_active,
            .waiter_armed = self.waiter_armed,
            .restore_fast_on_leave = self.restore_fast_on_leave,
            .exclusive_depth = self.exclusive_depth,
            .exclusive_waiting = self.exclusive_waiting,
            .thread_active_waiting = self.thread_active_waiting,
            .closing_waiting = self.closing_waiting,
            .payload_alive = self.payload_alive,
            .r1_phase = self.r1_phase,
            .r1_obs_gen = self.r1_obs_gen,
            .r2_phase = self.r2_phase,
            .r2_obs_gen = self.r2_obs_gen,
            .reusable_for_gen2 = self.reusable_for_gen2,
            .gen2_published = self.gen2_published,
            .used_after_free = self.used_after_free,
            .admitted_while_closing = self.admitted_while_closing,
            .lost_wakeup = self.lost_wakeup,
        };
        self.sp += 1;
    }

    fn clearWaiterOnZeroRefs(self: *Model) void {
        if (self.refs == 0 and self.waiter_armed) {
            self.waiter_armed = false;
        }
    }

    pub fn enabled(self: *Model) []const Act {
        var n: usize = 0;
        if (self.slot_gen == 0 and !self.reusable_for_gen2 and !self.thread_active_waiting) {
            self.acts_buf[n] = .publish_gen1;
            n += 1;
        }
        if (self.reusable_for_gen2 and !self.gen2_published and self.slot_gen == 0 and self.refs == 0 and !self.thread_active_waiting) {
            self.acts_buf[n] = .publish_gen2;
            n += 1;
        }

        // Reader 1 split steps: load -> CAS(refs+1 while BIT_FAST_READY) -> validate(slot_gen == obs_gen & payload_alive & !closing & !thread_active) / leave.
        if (self.r1_phase == .idle and self.r1_obs_gen == 0 and self.fast_ready and !self.closing and !self.exclusive and !self.thread_active) {
            self.acts_buf[n] = .r1_load;
            n += 1;
        }
        if (self.r1_phase == .idle and self.r1_obs_gen != 0 and self.fast_ready and !self.closing and !self.exclusive and !self.thread_active) {
            self.acts_buf[n] = .r1_cas;
            n += 1;
        }
        if (self.r1_phase == .cas_pending) {
            self.acts_buf[n] = .r1_validate;
            n += 1;
        }
        if (self.r1_phase == .active) {
            self.acts_buf[n] = .r1_leave;
            n += 1;
        }

        // Reader 2 split steps.
        if (self.r2_phase == .idle and self.r2_obs_gen == 0 and self.fast_ready and !self.closing and !self.exclusive and !self.thread_active) {
            self.acts_buf[n] = .r2_load;
            n += 1;
        }
        if (self.r2_phase == .idle and self.r2_obs_gen != 0 and self.fast_ready and !self.closing and !self.exclusive and !self.thread_active) {
            self.acts_buf[n] = .r2_cas;
            n += 1;
        }
        if (self.r2_phase == .cas_pending) {
            self.acts_buf[n] = .r2_validate;
            n += 1;
        }
        if (self.r2_phase == .active) {
            self.acts_buf[n] = .r2_leave;
            n += 1;
        }

        // Dedicated thread activation allowed both BEFORE publish (unwarmed slot!) and WHILE refs > 0.
        if (!self.thread_active and !self.thread_active_waiting and !self.closing) {
            self.acts_buf[n] = .enter_thread_active_begin;
            n += 1;
        }
        if (self.thread_active_waiting and self.refs == 0 and !self.waiter_armed) {
            self.acts_buf[n] = .enter_thread_active_finish;
            n += 1;
        }
        if (self.thread_active and !self.thread_active_waiting) {
            self.acts_buf[n] = .leave_thread_active;
            n += 1;
        }

        // Exclusive barrier allowed even WHILE refs != 0!
        if (self.slot_gen != 0 and !self.closing and !self.exclusive_waiting and self.exclusive_depth == 0) {
            self.acts_buf[n] = .enter_exclusive_begin;
            n += 1;
        }
        if (self.exclusive_waiting and self.refs == 0 and !self.waiter_armed) {
            self.acts_buf[n] = .enter_exclusive_wait;
            n += 1;
        }
        if (self.exclusive_depth > 0 and !self.exclusive_waiting) {
            self.acts_buf[n] = .leave_exclusive;
            n += 1;
        }

        // Closing allowed even WHILE refs != 0; drain completes when refs == 0.
        if (self.slot_gen != 0 and !self.closing) {
            self.acts_buf[n] = .set_closing_begin;
            n += 1;
        }
        if (self.closing_waiting and self.refs == 0 and !self.waiter_armed) {
            self.acts_buf[n] = .destroy_drain_finish;
            n += 1;
        }

        return self.acts_buf[0..n];
    }

    pub fn step(self: *Model, act: Act) !void {
        self.pushFrame();
        switch (act) {
            .publish_gen1 => {
                self.slot_gen = 1;
                self.payload_alive = true;
                self.closing = false;
                self.exclusive = false;
                self.restore_fast_on_leave = false;
                self.epoch += 1;
                self.fast_ready = !self.thread_active;
            },
            .publish_gen2 => {
                self.slot_gen = 2;
                self.payload_alive = true;
                self.closing = false;
                self.exclusive = false;
                self.restore_fast_on_leave = false;
                self.epoch += 1;
                self.fast_ready = !self.thread_active;
                self.gen2_published = true;
            },
            .r1_load => self.r1_obs_gen = self.slot_gen,
            .r1_cas => {
                self.refs += 1;
                self.r1_phase = .cas_pending;
            },
            .r1_validate => {
                if (!self.payload_alive or self.slot_gen != self.r1_obs_gen or self.closing or self.thread_active or self.exclusive) {
                    self.refs -= 1;
                    self.clearWaiterOnZeroRefs();
                    self.r1_phase = .idle;
                    self.r1_obs_gen = 0;
                } else {
                    if (self.closing) self.admitted_while_closing = true;
                    if (!self.payload_alive) self.used_after_free = true;
                    self.r1_phase = .active;
                }
            },
            .r1_leave => {
                if (!self.payload_alive or self.r1_obs_gen != self.slot_gen) self.used_after_free = true;
                self.refs -= 1;
                self.clearWaiterOnZeroRefs();
                self.r1_phase = .idle;
                self.r1_obs_gen = 0;
            },
            .r2_load => self.r2_obs_gen = self.slot_gen,
            .r2_cas => {
                self.refs += 1;
                self.r2_phase = .cas_pending;
            },
            .r2_validate => {
                if (!self.payload_alive or self.slot_gen != self.r2_obs_gen or self.closing or self.thread_active or self.exclusive) {
                    self.refs -= 1;
                    self.clearWaiterOnZeroRefs();
                    self.r2_phase = .idle;
                    self.r2_obs_gen = 0;
                } else {
                    if (self.closing) self.admitted_while_closing = true;
                    if (!self.payload_alive) self.used_after_free = true;
                    self.r2_phase = .active;
                }
            },
            .r2_leave => {
                if (!self.payload_alive or self.r2_obs_gen != self.slot_gen) self.used_after_free = true;
                self.refs -= 1;
                self.clearWaiterOnZeroRefs();
                self.r2_phase = .idle;
                self.r2_obs_gen = 0;
            },
            .enter_thread_active_begin => {
                self.fast_ready = false;
                self.restore_fast_on_leave = false;
                self.thread_active = true;
                self.thread_active_waiting = true;
                if (self.refs > 0) self.waiter_armed = true;
            },
            .enter_thread_active_finish => {
                if (self.refs != 0 or self.waiter_armed) self.lost_wakeup = true;
                self.thread_active_waiting = false;
            },
            .leave_thread_active => {
                self.thread_active = false;
                self.restore_fast_on_leave = false;
                self.fast_ready = (self.slot_gen != 0 and !self.closing and !self.exclusive);
            },
            .enter_exclusive_begin => {
                self.restore_fast_on_leave = self.fast_ready;
                self.fast_ready = false;
                self.exclusive = true;
                self.exclusive_depth += 1;
                self.exclusive_waiting = true;
                if (self.refs > 0) self.waiter_armed = true;
            },
            .enter_exclusive_wait => {
                if (self.refs != 0 or self.waiter_armed) self.lost_wakeup = true;
                self.exclusive_waiting = false;
            },
            .leave_exclusive => {
                self.exclusive_depth -= 1;
                if (self.exclusive_depth == 0) {
                    const restore = self.restore_fast_on_leave and !self.closing and self.payload_alive and !self.thread_active;
                    self.restore_fast_on_leave = false;
                    self.exclusive = false;
                    if (restore) self.fast_ready = true;
                }
            },
            .set_closing_begin => {
                self.fast_ready = false;
                self.closing = true;
                self.restore_fast_on_leave = false;
                self.closing_waiting = true;
                if (self.refs > 0) self.waiter_armed = true;
            },
            .destroy_drain_finish => {
                if (self.refs != 0 or self.waiter_armed) self.lost_wakeup = true;
                self.closing_waiting = false;
                self.fast_ready = false;
                self.closing = false;
                self.exclusive = false;
                self.exclusive_depth = 0;
                self.exclusive_waiting = false;
                self.restore_fast_on_leave = false;
                self.payload_alive = false;
                self.reusable_for_gen2 = (self.slot_gen == 1);
                self.slot_gen = 0;
                self.epoch += 1;
                self.r1_obs_gen = 0;
                self.r2_obs_gen = 0;
            },
        }
    }

    pub fn undo(self: *Model, _: Act) void {
        self.sp -= 1;
        const s = self.frames[self.sp];
        self.slot_gen = s.slot_gen;
        self.epoch = s.epoch;
        self.refs = s.refs;
        self.fast_ready = s.fast_ready;
        self.closing = s.closing;
        self.exclusive = s.exclusive;
        self.thread_active = s.thread_active;
        self.waiter_armed = s.waiter_armed;
        self.restore_fast_on_leave = s.restore_fast_on_leave;
        self.exclusive_depth = s.exclusive_depth;
        self.exclusive_waiting = s.exclusive_waiting;
        self.thread_active_waiting = s.thread_active_waiting;
        self.closing_waiting = s.closing_waiting;
        self.payload_alive = s.payload_alive;
        self.r1_phase = s.r1_phase;
        self.r1_obs_gen = s.r1_obs_gen;
        self.r2_phase = s.r2_phase;
        self.r2_obs_gen = s.r2_obs_gen;
        self.reusable_for_gen2 = s.reusable_for_gen2;
        self.gen2_published = s.gen2_published;
        self.used_after_free = s.used_after_free;
        self.admitted_while_closing = s.admitted_while_closing;
        self.lost_wakeup = s.lost_wakeup;
    }

    pub fn safetyOk(self: *Model) !void {
        if (self.used_after_free or self.admitted_while_closing or self.lost_wakeup) return error.SafetyViolation;
        if (self.closing and self.fast_ready) return error.SafetyViolation;
        if (self.exclusive and self.fast_ready) return error.SafetyViolation;
        if (self.thread_active and self.fast_ready) return error.SafetyViolation;
        if (self.slot_gen == 0 and (self.r1_phase == .active or self.r2_phase == .active)) return error.SafetyViolation;
        if (!self.payload_alive and (self.r1_phase == .active or self.r2_phase == .active)) return error.SafetyViolation;
        if (self.waiter_armed and !self.exclusive_waiting and !self.thread_active_waiting and !self.closing_waiting) {
            return error.SafetyViolation;
        }
    }

    pub fn isEnabled(self: *Model) bool {
        return self.slot_gen != 0 or self.reusable_for_gen2;
    }

    pub fn isGoal(self: *Model) bool {
        return self.gen2_published and self.slot_gen == 0 and self.refs == 0 and self.epoch >= 4;
    }

    pub fn key(self: *const Model) u64 {
        var h: u64 = self.slot_gen & 0x3;
        h |= (@min(self.epoch, 4) & 0x7) << 2;
        h |= (@as(u64, self.refs) & 0x3) << 5;
        h |= @as(u64, @intFromBool(self.fast_ready)) << 7;
        h |= @as(u64, @intFromBool(self.closing)) << 8;
        h |= @as(u64, @intFromBool(self.exclusive)) << 9;
        h |= @as(u64, @intFromBool(self.thread_active)) << 10;
        h |= @as(u64, @intFromBool(self.waiter_armed)) << 11;
        h |= @as(u64, @intFromBool(self.restore_fast_on_leave)) << 12;
        h |= @as(u64, @intFromBool(self.exclusive_waiting)) << 13;
        h |= @as(u64, @intFromBool(self.thread_active_waiting)) << 14;
        h |= @as(u64, @intFromBool(self.closing_waiting)) << 15;
        h |= @as(u64, @intFromBool(self.payload_alive)) << 16;
        h |= @as(u64, @backingInt(self.r1_phase)) << 17;
        h |= (self.r1_obs_gen & 0x3) << 19;
        h |= @as(u64, @backingInt(self.r2_phase)) << 21;
        h |= (self.r2_obs_gen & 0x3) << 23;
        h |= @as(u64, @intFromBool(self.reusable_for_gen2)) << 25;
        h |= @as(u64, @intFromBool(self.gen2_published)) << 26;
        return h;
    }
};

test "state_tcas turn_directory: split CAS, thread_active barriers, waiter drain, and Gen1->Gen2 reuse" {
    var model = Model{};
    var saf = state_tcas.monitor.Safety(*Model){ .ctx = &model, .checkFn = Model.safetyOk };
    var liv = state_tcas.monitor.Liveness(*Model){
        .ctx = &model,
        .enabledFn = Model.isEnabled,
        .goalFn = Model.isGoal,
    };
    const Wrapper = struct {
        inner: *Model,
        saf: *state_tcas.monitor.Safety(*Model),
        liv: *state_tcas.monitor.Liveness(*Model),
        pub fn enabled(self: *@This()) []const Act {
            return self.inner.enabled();
        }
        pub fn step(self: *@This(), act: Act) !void {
            try self.inner.step(act);
            try self.saf.observe();
            self.liv.note();
        }
        pub fn undo(self: *@This(), act: Act) void {
            self.inner.undo(act);
        }
        pub fn key(self: *const @This()) u64 {
            return self.inner.key();
        }
    };
    var wrap = Wrapper{ .inner = &model, .saf = &saf, .liv = &liv };
    var stats: state_tcas.explore.Stats = .{};
    var visited = std.AutoHashMap(u64, void).init(std.testing.allocator);
    defer visited.deinit();
    try state_tcas.explore.dfsKeyed(Act, u64, &wrap, 150_000, &stats, &visited);
    try liv.finish();
    try std.testing.expect(stats.expansions >= 100);
}
