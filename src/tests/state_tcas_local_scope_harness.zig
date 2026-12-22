//! Formal state_tcas model exploration and property/fuzz verification for LocalFrame, Execution Turn, and PropertyKeyTable lifecycles.
//!
//! Mirrors `src/abi/local_scope.zig` (`LocalFrame` nested stack/chunked slots, 34-bit monotonic epoch tokens, 12-bit `hint` up to 4094, `mark`, `rewind`, `escape`, `reclaiming` / `pinned_ceil` / `borrow_depth` re-entrancy guards, Execution Turn nesting / deferred microtasks, `dropInstance` / generation isolation) and `src/abi/property_keys.zig` (`KeyTable` paged generational keys, `KeyPin` deferred reclaim, `MAX_KEY_GEN` retirement, and `dropInstance` cleanup) without importing `ActiveEngine` or any C allocator.
//!
//! Run: `zig build test-state-tcas`

const std = @import("std");
const hyper_value = @import("hyper_value");
const state_tcas = @import("state_tcas");

pub const TAG_HANDLE: u64 = hyper_value.TAG_HANDLE;
pub const TAG_MASK: u64 = hyper_value.TAG_MASK;
pub const VALUE_KIND_BITS: u64 = @as(u64, 0b00) << 20;
pub const LOCAL_KIND_BITS: u64 = @as(u64, 0b01) << 20;
pub const KEY_KIND_BITS: u64 = @as(u64, 0b10) << 20;
pub const KIND_MASK: u64 = @as(u64, 0b11) << 20;
pub const HINT_SENTINEL: usize = 4095;
pub const MAX_LOCAL_TOKEN: u34 = std.math.maxInt(u34);

comptime {
    std.debug.assert(VALUE_KIND_BITS != LOCAL_KIND_BITS);
    std.debug.assert(VALUE_KIND_BITS != KEY_KIND_BITS);
    std.debug.assert(LOCAL_KIND_BITS != KEY_KIND_BITS);
    std.debug.assert((VALUE_KIND_BITS & KIND_MASK) == VALUE_KIND_BITS);
    std.debug.assert((LOCAL_KIND_BITS & KIND_MASK) == LOCAL_KIND_BITS);
    std.debug.assert((KEY_KIND_BITS & KIND_MASK) == KEY_KIND_BITS);
}

pub fn packLocalSlot(slot_idx: usize, token: u34) u64 {
    const hint: u12 = @intCast(@min(slot_idx, HINT_SENTINEL));
    const lo8: u64 = @as(u64, token & 0xFF) << 12;
    const hi26: u64 = @as(u64, token >> 8) << 22;
    return TAG_HANDLE | LOCAL_KIND_BITS | hi26 | lo8 | @as(u64, hint);
}

pub const DecodedLocal = struct {
    hint: u12,
    token: u34,
};

pub fn decodeLocalSlot(raw: u64) ?DecodedLocal {
    if ((raw & TAG_MASK) != TAG_HANDLE) return null;
    if ((raw & KIND_MASK) != LOCAL_KIND_BITS) return null;
    const hint: u12 = @intCast(raw & 0xFFF);
    const lo: u34 = @intCast((raw >> 12) & 0xFF);
    const hi: u34 = @intCast((raw >> 22) & 0x3FF_FFFF);
    const token: u34 = lo | (hi << 8);
    if (token == 0) return null;
    return .{ .hint = hint, .token = token };
}

pub fn packKey(page_id: u14, offset: u6, generation: u26) u64 {
    return TAG_HANDLE |
        (@as(u64, generation) << 22) |
        KEY_KIND_BITS |
        (@as(u64, page_id) << 6) |
        @as(u64, offset);
}

pub const DecodedKey = struct {
    page_id: u14,
    offset: u6,
    generation: u26,
};

pub fn decodeKey(raw: u64, max_pages: usize) ?DecodedKey {
    if ((raw & TAG_MASK) != TAG_HANDLE) return null;
    if ((raw & KIND_MASK) != KEY_KIND_BITS) return null;
    const offset: u6 = @intCast(raw & 0x3F);
    const page_id: u14 = @intCast((raw >> 6) & 0x3FFF);
    const generation: u26 = @intCast((raw >> 22) & 0x3FF_FFFF);
    if (page_id >= max_pages or generation == 0) return null;
    return .{
        .page_id = page_id,
        .offset = offset,
        .generation = generation,
    };
}

// ---------------------------------------------------------------------------
// Model 1: LocalFrame nested stack / overflow / mark / rewind / escape
// ---------------------------------------------------------------------------

pub const LocalAct = union(enum) {
    enter_frame: u8,
    exit_frame,
    push_owned,
    push_borrowed,
    mark,
    rewind_last_mark,
    probe_stale_mark,
    escape_top_slot,
    escape_fail_oom,
    pin_ceil,
    unpin_ceil,
    enter_reclaim,
    exit_reclaim,
    enter_borrow,
    exit_borrow,
    trigger_teardown: u8,
    recreate_instance: u8,
};

pub fn LocalScopeModel(comptime Cfg: type) type {
    comptime {
        std.debug.assert(Cfg.inline_cap >= 1 and Cfg.inline_cap <= 128);
        std.debug.assert(Cfg.max_frames >= 2 and Cfg.max_frames <= 4);
        std.debug.assert(Cfg.max_instances >= 1 and Cfg.max_instances <= 3);
        std.debug.assert(Cfg.max_slots_per_frame >= Cfg.inline_cap + 2);
    }

    return struct {
        const Self = @This();
        pub const inline_cap: usize = Cfg.inline_cap;
        pub const max_frames: usize = Cfg.max_frames;
        pub const max_instances: usize = Cfg.max_instances;
        pub const max_slots_per_frame: usize = Cfg.max_slots_per_frame;
        pub const overflow_cap: usize = max_slots_per_frame - inline_cap;
        pub const max_history: usize = Cfg.max_history;

        pub const Slot = struct {
            val_id: u32 = 0,
            token: u34 = 0,
            owned: bool = false,
        };

        pub const Frame = struct {
            active: bool = false,
            scope_id: u64 = 0,
            instance_id: u8 = 0,
            engine_generation: u64 = 0,
            cursor: usize = 0,
            inline_vals: [inline_cap]u32 = @splat(0),
            inline_tokens: [inline_cap]u34 = @splat(0),
            inline_owned: [inline_cap]bool = @splat(false),
            overflow_len: usize = 0,
            overflow: [overflow_cap]Slot = @splat(.{}),
            last_mark: u64 = 0,
            has_mark: bool = false,
            has_rewound: bool = false,
            has_gen: bool = false,
            rewind_epoch_dirty: bool = false,
            current_gen: u34 = 0,
            reclaiming: bool = false,
            pinned_ceil: usize = 0,
        };

        pub const IssuedLocal = struct {
            raw: u64 = 0,
            frame_depth: usize = 0,
            slot_idx: usize = 0,
            scope_id: u64 = 0,
            instance_id: u8 = 0,
            engine_generation: u64 = 0,
            active: bool = false,
        };

        pub const Coverage = struct {
            saw_inline_push: bool = false,
            saw_overflow_push: bool = false,
            saw_nested_frame: bool = false,
            saw_mark_rewind: bool = false,
            saw_escape_to_parent: bool = false,
            saw_escape_from_overflow: bool = false,
            saw_stale_mark_rejected: bool = false,
            saw_stale_token_after_reuse: bool = false,
            saw_teardown_rejection: bool = false,
            saw_cross_gen_isolation: bool = false,
            saw_oom_overflow_cleanup: bool = false,
            saw_reclaim_rewind_rejected: bool = false,
            saw_pinned_ceil_rewind_rejected: bool = false,
            saw_borrow_guard_rejected: bool = false,
        };

        const Snapshot = struct {
            frames: [max_frames]Frame,
            frame_count: usize,
            inst_gen: [max_instances]u64,
            inst_teardown: [max_instances]bool,
            borrow_depth: u8,
            next_token: u34,
            next_scope_id: u64,
            next_val_id: u32,
            live_vm_refs: usize,
            stale_mark: u64,
            has_stale_mark: bool,
            issued: [max_history]IssuedLocal,
            issued_len: usize,
            ops_left: u16,
            recreates_left: u8,
            ever_worked: bool,
            violation: ?anyerror,
        };

        frames: [max_frames]Frame = @splat(.{}),
        frame_count: usize = 0,
        inst_gen: [max_instances]u64 = @splat(1),
        inst_teardown: [max_instances]bool = @splat(false),
        borrow_depth: u8 = 0,
        next_token: u34 = 1,
        next_scope_id: u64 = 0x1000,
        next_val_id: u32 = 1,
        live_vm_refs: usize = 0,
        stale_mark: u64 = 0,
        has_stale_mark: bool = false,
        issued: [max_history]IssuedLocal = @splat(.{}),
        issued_len: usize = 0,
        ops_left: u16 = Cfg.default_ops,
        recreates_left: u8 = Cfg.default_recreates,
        ever_worked: bool = false,
        violation: ?anyerror = null,
        cov: Coverage = .{},
        acts_buf: [64]LocalAct = undefined,
        stack: [Cfg.max_depth]Snapshot = undefined,
        sp: usize = 0,

        fn capture(self: *const Self) Snapshot {
            return .{
                .frames = self.frames,
                .frame_count = self.frame_count,
                .inst_gen = self.inst_gen,
                .inst_teardown = self.inst_teardown,
                .borrow_depth = self.borrow_depth,
                .next_token = self.next_token,
                .next_scope_id = self.next_scope_id,
                .next_val_id = self.next_val_id,
                .live_vm_refs = self.live_vm_refs,
                .stale_mark = self.stale_mark,
                .has_stale_mark = self.has_stale_mark,
                .issued = self.issued,
                .issued_len = self.issued_len,
                .ops_left = self.ops_left,
                .recreates_left = self.recreates_left,
                .ever_worked = self.ever_worked,
                .violation = self.violation,
            };
        }

        fn restore(self: *Self, s: Snapshot) void {
            self.frames = s.frames;
            self.frame_count = s.frame_count;
            self.inst_gen = s.inst_gen;
            self.inst_teardown = s.inst_teardown;
            self.borrow_depth = s.borrow_depth;
            self.next_token = s.next_token;
            self.next_scope_id = s.next_scope_id;
            self.next_val_id = s.next_val_id;
            self.live_vm_refs = s.live_vm_refs;
            self.stale_mark = s.stale_mark;
            self.has_stale_mark = s.has_stale_mark;
            self.issued = s.issued;
            self.issued_len = s.issued_len;
            self.ops_left = s.ops_left;
            self.recreates_left = s.recreates_left;
            self.ever_worked = s.ever_worked;
            self.violation = s.violation;
        }

        fn pushUndo(self: *Self) void {
            std.debug.assert(self.sp < self.stack.len);
            self.stack[self.sp] = self.capture();
            self.sp += 1;
        }

        pub fn undo(self: *Self, act: LocalAct) void {
            _ = act;
            self.sp -= 1;
            self.restore(self.stack[self.sp]);
        }

        pub fn key(self: *const Self) u64 {
            var h = std.hash.Wyhash.init(0x517C_C1B7_2722_0A95);
            h.update(std.mem.asBytes(&self.frame_count));
            for (0..self.frame_count) |fi| {
                const f = self.frames[fi];
                h.update(&.{@intFromBool(f.active)});
                h.update(std.mem.asBytes(&f.instance_id));
                h.update(std.mem.asBytes(&f.engine_generation));
                h.update(std.mem.asBytes(&f.cursor));
                h.update(std.mem.asBytes(&f.overflow_len));
                const inline_end = @min(f.cursor, inline_cap);
                for (0..inline_end) |i| {
                    h.update(&.{@intFromBool(f.inline_owned[i])});
                }
                for (0..f.overflow_len) |i| {
                    h.update(&.{@intFromBool(f.overflow[i].owned)});
                }
                h.update(&.{@intFromBool(f.has_mark)});
                h.update(&.{@intFromBool(f.has_rewound)});
                h.update(&.{@intFromBool(f.has_gen)});
                h.update(&.{@intFromBool(f.rewind_epoch_dirty)});
                h.update(&.{@intFromBool(f.reclaiming)});
                h.update(std.mem.asBytes(&f.pinned_ceil));
                if (f.has_mark) {
                    const mark_cursor: u32 = @truncate(f.last_mark);
                    h.update(std.mem.asBytes(&mark_cursor));
                }
            }
            for (0..max_instances) |i| {
                h.update(std.mem.asBytes(&self.inst_gen[i]));
                h.update(&.{@intFromBool(self.inst_teardown[i])});
            }
            h.update(&.{self.borrow_depth});
            h.update(std.mem.asBytes(&self.live_vm_refs));
            h.update(&.{@intFromBool(self.has_stale_mark)});
            h.update(std.mem.asBytes(&self.recreates_left));
            h.update(std.mem.asBytes(&self.ops_left));
            return h.final();
        }

        fn markSignature(scope_id: u64) u32 {
            const raw_sig: u32 = @truncate(scope_id ^ (scope_id >> 32) ^ 0xA5A5_5A5A);
            return if (raw_sig == 0) 1 else raw_sig;
        }

        fn packMark(scope_id: u64, cursor: usize) u64 {
            return (@as(u64, markSignature(scope_id)) << 32) | @as(u64, @as(u32, @intCast(cursor)));
        }

        fn topFrame(self: *Self) ?*Frame {
            if (self.frame_count == 0) return null;
            return &self.frames[self.frame_count - 1];
        }

        fn topFrameConst(self: *const Self) ?*const Frame {
            if (self.frame_count == 0) return null;
            return &self.frames[self.frame_count - 1];
        }

        fn isOperational(self: *const Self, frame: *const Frame) bool {
            const inst = frame.instance_id;
            return self.borrow_depth == 0 and !self.inst_teardown[inst] and self.inst_gen[inst] == frame.engine_generation;
        }

        fn recordIssued(self: *Self, raw: u64, frame_depth: usize, slot_idx: usize, f: *const Frame) void {
            for (self.issued[0..self.issued_len]) |rec| {
                if (rec.raw == raw) {
                    self.violation = error.DuplicateLocalToken;
                    return;
                }
                if (!rec.active and rec.frame_depth == frame_depth and rec.slot_idx == slot_idx and rec.scope_id == f.scope_id) {
                    self.cov.saw_stale_token_after_reuse = true;
                }
            }
            if (self.issued_len < max_history) {
                self.issued[self.issued_len] = .{
                    .raw = raw,
                    .frame_depth = frame_depth,
                    .slot_idx = slot_idx,
                    .scope_id = f.scope_id,
                    .instance_id = f.instance_id,
                    .engine_generation = f.engine_generation,
                    .active = true,
                };
                self.issued_len += 1;
            }
        }

        fn deactivateFrameRange(self: *Self, frame_depth: usize, scope_id: u64, start_idx: usize) void {
            for (self.issued[0..self.issued_len]) |*rec| {
                if (!rec.active) continue;
                if (rec.frame_depth == frame_depth and rec.scope_id == scope_id and rec.slot_idx >= start_idx) {
                    rec.active = false;
                }
            }
        }

        fn deinitSlotsFrom(self: *Self, frame_idx: usize, start: usize) void {
            const f = &self.frames[frame_idx];
            if (start < f.cursor) f.rewind_epoch_dirty = true;
            const inline_end = @min(f.cursor, inline_cap);
            var i = start;
            while (i < inline_end) : (i += 1) {
                f.inline_tokens[i] = 0;
                f.inline_vals[i] = 0;
                if (f.inline_owned[i]) {
                    self.live_vm_refs -= 1;
                    f.inline_owned[i] = false;
                }
            }
            if (f.cursor > inline_cap) {
                const ovf_start = if (start > inline_cap) start - inline_cap else 0;
                var j = f.overflow_len;
                while (j > ovf_start) {
                    j -= 1;
                    if (f.overflow[j].owned) {
                        self.live_vm_refs -= 1;
                    }
                    f.overflow[j] = .{};
                }
                f.overflow_len = ovf_start;
            }
            f.cursor = start;
            if (f.has_mark) {
                const m_cur: usize = @intCast(@as(u32, @truncate(f.last_mark)));
                if (m_cur > start) {
                    self.stale_mark = f.last_mark;
                    self.has_stale_mark = true;
                    f.has_mark = false;
                    f.last_mark = 0;
                }
            }
            self.deactivateFrameRange(frame_idx, f.scope_id, start);
        }

        pub fn enterFrame(self: *Self, inst_idx: u8) bool {
            if (self.frame_count >= max_frames) return false;
            const scope_id = self.next_scope_id;
            self.next_scope_id += 1;
            const idx = self.frame_count;
            self.frames[idx] = .{
                .active = true,
                .scope_id = scope_id,
                .instance_id = inst_idx,
                .engine_generation = self.inst_gen[inst_idx],
            };
            self.frame_count += 1;
            if (self.frame_count >= 2) {
                self.cov.saw_nested_frame = true;
                if (self.frames[idx - 1].instance_id == inst_idx and self.frames[idx - 1].engine_generation != self.inst_gen[inst_idx]) {
                    self.cov.saw_cross_gen_isolation = true;
                }
            }
            self.ever_worked = true;
            return true;
        }

        pub fn exitFrame(self: *Self) bool {
            if (self.frame_count == 0 or self.borrow_depth > 0) return false;
            const idx = self.frame_count - 1;
            const f = &self.frames[idx];
            if (f.reclaiming or f.pinned_ceil > 0) return false;
            if (f.has_mark) {
                self.stale_mark = f.last_mark;
                self.has_stale_mark = true;
            }
            f.reclaiming = true;
            self.deinitSlotsFrom(idx, 0);
            self.frames[idx] = .{};
            self.frame_count -= 1;
            return true;
        }

        fn allocFrameToken(self: *Self, f: *Frame, idx: usize) ?u34 {
            const model_sentinel = @min(HINT_SENTINEL, max_slots_per_frame);
            if (idx >= model_sentinel or !f.has_gen or f.rewind_epoch_dirty) {
                const tok = self.next_token;
                if (tok == MAX_LOCAL_TOKEN) return null;
                self.next_token += 1;
                if (idx < model_sentinel) {
                    f.current_gen = tok;
                    f.has_gen = true;
                    f.rewind_epoch_dirty = false;
                }
                return tok;
            }
            return f.current_gen;
        }

        fn pushToFrame(self: *Self, frame_idx: usize, val_id: u32, owns_vm_ref: bool, simulate_oom: bool) ?u64 {
            const f = &self.frames[frame_idx];
            if (f.cursor >= max_slots_per_frame) {
                if (owns_vm_ref) self.live_vm_refs -= 1;
                return null;
            }
            const idx = f.cursor;
            const tok = self.allocFrameToken(f, idx) orelse {
                if (owns_vm_ref) self.live_vm_refs -= 1;
                return null;
            };
            if (idx < inline_cap) {
                f.inline_vals[idx] = val_id;
                f.inline_tokens[idx] = tok;
                f.inline_owned[idx] = owns_vm_ref;
                f.cursor = idx + 1;
                self.cov.saw_inline_push = true;
                const raw = packLocalSlot(idx, tok);
                self.recordIssued(raw, frame_idx, idx, f);
                return raw;
            }
            // Mirrors JSC-style promotion when entering overflow: borrowed slots acquire protection; on OOM, newly acquired VM ref is freed cleanly.
            var stored_owned = owns_vm_ref;
            if (!stored_owned and Cfg.promote_borrowed_on_overflow) {
                self.live_vm_refs += 1;
                stored_owned = true;
            }
            if (simulate_oom or f.overflow_len >= overflow_cap) {
                if (stored_owned) self.live_vm_refs -= 1;
                self.cov.saw_oom_overflow_cleanup = true;
                return null;
            }
            f.overflow[f.overflow_len] = .{
                .val_id = val_id,
                .token = tok,
                .owned = stored_owned,
            };
            f.overflow_len += 1;
            f.cursor = idx + 1;
            self.cov.saw_overflow_push = true;
            const raw = packLocalSlot(idx, tok);
            self.recordIssued(raw, frame_idx, idx, f);
            return raw;
        }

        pub fn pushSlot(self: *Self, owns_vm_ref: bool) ?u64 {
            if (self.frame_count == 0) return null;
            const frame_idx = self.frame_count - 1;
            if (self.frames[frame_idx].reclaiming) return null;
            if (!self.isOperational(&self.frames[frame_idx])) {
                if (self.borrow_depth > 0) self.cov.saw_borrow_guard_rejected = true else self.cov.saw_teardown_rejection = true;
                return null;
            }
            const val_id = self.next_val_id;
            self.next_val_id += 1;
            if (owns_vm_ref) self.live_vm_refs += 1;
            return self.pushToFrame(frame_idx, val_id, owns_vm_ref, false);
        }

        pub fn resolveSlotFrom(self: *const Self, start_frame_idx: usize, raw: u64) ?struct { val_id: u32, owned: bool, owner_frame_idx: usize, slot_idx: usize } {
            const decoded = decodeLocalSlot(raw) orelse return null;
            if (start_frame_idx >= self.frame_count) return null;
            const top = &self.frames[start_frame_idx];
            var cur_idx: isize = @intCast(start_frame_idx);
            while (cur_idx >= 0) : (cur_idx -= 1) {
                const fi: usize = @intCast(cur_idx);
                const f = &self.frames[fi];
                if (!f.active) continue;
                if (f.instance_id != top.instance_id or f.engine_generation != top.engine_generation) break;
                if (decoded.hint < HINT_SENTINEL) {
                    const idx: usize = decoded.hint;
                    if (idx < f.cursor) {
                        if (idx < inline_cap) {
                            if (f.inline_tokens[idx] == decoded.token) {
                                return .{
                                    .val_id = f.inline_vals[idx],
                                    .owned = f.inline_owned[idx],
                                    .owner_frame_idx = fi,
                                    .slot_idx = idx,
                                };
                            }
                        } else {
                            const ovf_idx = idx - inline_cap;
                            if (ovf_idx < f.overflow_len and f.overflow[ovf_idx].token == decoded.token) {
                                return .{
                                    .val_id = f.overflow[ovf_idx].val_id,
                                    .owned = f.overflow[ovf_idx].owned,
                                    .owner_frame_idx = fi,
                                    .slot_idx = idx,
                                };
                            }
                        }
                    }
                } else {
                    const ovf_min: usize = HINT_SENTINEL - inline_cap;
                    var oi = ovf_min;
                    while (oi < f.overflow_len) : (oi += 1) {
                        if (f.overflow[oi].token == decoded.token) {
                            return .{
                                .val_id = f.overflow[oi].val_id,
                                .owned = f.overflow[oi].owned,
                                .owner_frame_idx = fi,
                                .slot_idx = oi + inline_cap,
                            };
                        }
                    }
                }
            }
            return null;
        }

        pub fn scopeMark(self: *Self) ?u64 {
            const frame_idx = if (self.frame_count > 0) self.frame_count - 1 else return null;
            const f = &self.frames[frame_idx];
            if (f.reclaiming) return null;
            if (!self.isOperational(f)) {
                self.cov.saw_teardown_rejection = true;
                return null;
            }
            const m = packMark(f.scope_id, f.cursor);
            f.last_mark = m;
            f.has_mark = true;
            return m;
        }

        pub fn scopeRewind(self: *Self, mark_val: u64) bool {
            if (self.frame_count == 0 or mark_val == 0) return false;
            const frame_idx = self.frame_count - 1;
            const f = &self.frames[frame_idx];
            if (f.reclaiming) {
                self.cov.saw_reclaim_rewind_rejected = true;
                return false;
            }
            if (!self.isOperational(f)) {
                if (self.borrow_depth > 0) self.cov.saw_borrow_guard_rejected = true else self.cov.saw_teardown_rejection = true;
                return false;
            }
            if (@as(u32, @truncate(mark_val >> 32)) != markSignature(f.scope_id)) return false;
            const target_cursor: usize = @intCast(@as(u32, @truncate(mark_val)));
            if (target_cursor > f.cursor) return false;
            if (target_cursor < f.pinned_ceil) {
                self.cov.saw_pinned_ceil_rewind_rejected = true;
                return false;
            }
            f.reclaiming = true;
            self.deinitSlotsFrom(frame_idx, target_cursor);
            f.reclaiming = false;
            f.has_rewound = true;
            self.cov.saw_mark_rewind = true;
            return true;
        }

        pub fn scopeEscape(self: *Self, raw: u64, simulate_oom: bool) ?u64 {
            if (self.frame_count < 2) return null;
            const frame_idx = self.frame_count - 1;
            const parent_idx = frame_idx - 1;
            const f = &self.frames[frame_idx];
            const parent = &self.frames[parent_idx];
            if (f.reclaiming or parent.reclaiming) return null;
            if (!self.isOperational(f)) {
                if (self.borrow_depth > 0) self.cov.saw_borrow_guard_rejected = true else self.cov.saw_teardown_rejection = true;
                return null;
            }
            if (parent.instance_id != f.instance_id or parent.engine_generation != f.engine_generation) return null;
            const found = self.resolveSlotFrom(frame_idx, raw) orelse return null;
            if (found.slot_idx >= inline_cap) self.cov.saw_escape_from_overflow = true;
            // Acquire new VM ref for parent slot before pushToFrame; on overflow OOM pushToFrame frees the dup cleanly.
            self.live_vm_refs += 1;
            const escaped = self.pushToFrame(parent_idx, found.val_id, true, simulate_oom) orelse return null;
            self.cov.saw_escape_to_parent = true;
            return escaped;
        }

        pub fn enabled(self: *Self) []const LocalAct {
            var n: usize = 0;
            if (self.ops_left == 0) return self.acts_buf[0..0];

            if (self.frame_count < max_frames) {
                for (0..max_instances) |i| {
                    self.acts_buf[n] = .{ .enter_frame = @intCast(i) };
                    n += 1;
                }
            }
            if (self.frame_count > 0) {
                const f = &self.frames[self.frame_count - 1];
                if (f.reclaiming) {
                    self.acts_buf[n] = .exit_reclaim;
                    n += 1;
                    if (f.has_mark) {
                        self.acts_buf[n] = .rewind_last_mark;
                        n += 1;
                    }
                } else {
                    if (f.pinned_ceil == 0) {
                        self.acts_buf[n] = .exit_frame;
                        n += 1;
                    }
                    if (f.cursor < max_slots_per_frame) {
                        self.acts_buf[n] = .push_owned;
                        n += 1;
                        self.acts_buf[n] = .push_borrowed;
                        n += 1;
                    }
                    self.acts_buf[n] = .mark;
                    n += 1;
                    if (f.has_mark) {
                        self.acts_buf[n] = .rewind_last_mark;
                        n += 1;
                    }
                    if (f.pinned_ceil < f.cursor) {
                        self.acts_buf[n] = .pin_ceil;
                        n += 1;
                    }
                    if (f.pinned_ceil > 0) {
                        self.acts_buf[n] = .unpin_ceil;
                        n += 1;
                    }
                    if (f.cursor > 0) {
                        self.acts_buf[n] = .enter_reclaim;
                        n += 1;
                    }
                    if (self.borrow_depth == 0) {
                        self.acts_buf[n] = .enter_borrow;
                        n += 1;
                    } else {
                        self.acts_buf[n] = .exit_borrow;
                        n += 1;
                    }
                    if (self.frame_count >= 2 and f.cursor > 0) {
                        self.acts_buf[n] = .escape_top_slot;
                        n += 1;
                        if (self.frames[self.frame_count - 2].cursor >= inline_cap) {
                            self.acts_buf[n] = .escape_fail_oom;
                            n += 1;
                        }
                    }
                }
            }
            if (self.has_stale_mark) {
                self.acts_buf[n] = .probe_stale_mark;
                n += 1;
            }
            for (0..max_instances) |i| {
                if (!self.inst_teardown[i]) {
                    self.acts_buf[n] = .{ .trigger_teardown = @intCast(i) };
                    n += 1;
                } else if (self.recreates_left > 0) {
                    self.acts_buf[n] = .{ .recreate_instance = @intCast(i) };
                    n += 1;
                }
            }
            return self.acts_buf[0..n];
        }

        fn topSlotHandle(self: *const Self, frame_idx: usize) ?u64 {
            const f = &self.frames[frame_idx];
            if (f.cursor == 0) return null;
            const idx = f.cursor - 1;
            const tok = if (idx < inline_cap) f.inline_tokens[idx] else f.overflow[idx - inline_cap].token;
            return packLocalSlot(idx, tok);
        }

        pub fn step(self: *Self, act: LocalAct) !void {
            self.pushUndo();
            if (self.ops_left > 0) self.ops_left -= 1;

            switch (act) {
                .enter_frame => |inst| {
                    _ = self.enterFrame(inst);
                },
                .exit_frame => {
                    _ = self.exitFrame();
                },
                .push_owned => {
                    _ = self.pushSlot(true);
                },
                .push_borrowed => {
                    _ = self.pushSlot(false);
                },
                .mark => {
                    _ = self.scopeMark();
                },
                .rewind_last_mark => {
                    if (self.topFrame()) |f| {
                        if (f.has_mark) _ = self.scopeRewind(f.last_mark);
                    }
                },
                .probe_stale_mark => {
                    if (self.has_stale_mark) {
                        const refs_before = self.live_vm_refs;
                        const rejected = !self.scopeRewind(self.stale_mark);
                        if (!rejected or self.live_vm_refs != refs_before) {
                            self.violation = error.StaleMarkAccepted;
                        }
                        self.cov.saw_stale_mark_rejected = true;
                        self.has_stale_mark = false;
                        self.stale_mark = 0;
                    }
                },
                .escape_top_slot => {
                    if (self.frame_count >= 2) {
                        if (self.topSlotHandle(self.frame_count - 1)) |h| {
                            _ = self.scopeEscape(h, false);
                        }
                    }
                },
                .escape_fail_oom => {
                    if (self.frame_count >= 2) {
                        if (self.topSlotHandle(self.frame_count - 1)) |h| {
                            _ = self.scopeEscape(h, true);
                        }
                    }
                },
                .pin_ceil => {
                    if (self.topFrame()) |f| {
                        f.pinned_ceil = f.cursor;
                    }
                },
                .unpin_ceil => {
                    if (self.topFrame()) |f| {
                        f.pinned_ceil = 0;
                    }
                },
                .enter_reclaim => {
                    if (self.topFrame()) |f| {
                        f.reclaiming = true;
                    }
                },
                .exit_reclaim => {
                    if (self.topFrame()) |f| {
                        f.reclaiming = false;
                    }
                },
                .enter_borrow => {
                    if (self.borrow_depth < 2) self.borrow_depth += 1;
                },
                .exit_borrow => {
                    if (self.borrow_depth > 0) self.borrow_depth -= 1;
                },
                .trigger_teardown => |inst| {
                    self.inst_teardown[inst] = true;
                    self.ever_worked = true;
                },
                .recreate_instance => |inst| {
                    if (self.recreates_left > 0) self.recreates_left -= 1;
                    self.inst_gen[inst] += 1;
                    self.inst_teardown[inst] = false;
                    self.ever_worked = true;
                },
            }
        }

        pub fn safetyOk(self: *Self) !void {
            if (self.violation) |err| return err;

            // 1. Exact VM reference count conservation across all active frames (inline + overflow).
            var expected_refs: usize = 0;
            for (0..self.frame_count) |fi| {
                const f = &self.frames[fi];
                if (!f.active) return error.SafetyViolation;
                if (f.pinned_ceil > f.cursor) return error.SafetyViolation;
                const inline_end = @min(f.cursor, inline_cap);
                const expected_ovf = if (f.cursor > inline_cap) f.cursor - inline_cap else 0;
                if (f.overflow_len != expected_ovf) return error.SafetyViolation;
                for (0..inline_end) |i| {
                    if (f.inline_tokens[i] == 0) return error.SafetyViolation;
                    if (f.inline_owned[i]) expected_refs += 1;
                    const h = packLocalSlot(i, f.inline_tokens[i]);
                    if (decodeKey(h, 16) != null) return error.SafetyViolation;
                    const res = self.resolveSlotFrom(fi, h) orelse return error.SafetyViolation;
                    if (res.owner_frame_idx != fi or res.slot_idx != i or res.val_id != f.inline_vals[i]) {
                        return error.SafetyViolation;
                    }
                }
                for (0..f.overflow_len) |oi| {
                    const sl = f.overflow[oi];
                    if (sl.token == 0) return error.SafetyViolation;
                    if (sl.owned) expected_refs += 1;
                    const idx = inline_cap + oi;
                    const h = packLocalSlot(idx, sl.token);
                    if (decodeKey(h, 16) != null) return error.SafetyViolation;
                    const res = self.resolveSlotFrom(fi, h) orelse return error.SafetyViolation;
                    if (res.owner_frame_idx != fi or res.slot_idx != idx or res.val_id != sl.val_id) {
                        return error.SafetyViolation;
                    }
                }
            }
            if (expected_refs != self.live_vm_refs) return error.SafetyViolation;
            if (self.frame_count == 0 and self.live_vm_refs != 0) return error.SafetyViolation;

            // 2. Stale tokens from rewound or exited frames must never resolve, even when cursor/hint collides with new slots.
            if (self.frame_count > 0) {
                const top_idx = self.frame_count - 1;
                for (self.issued[0..self.issued_len]) |rec| {
                    if (!rec.active) {
                        if (self.resolveSlotFrom(top_idx, rec.raw) != null) return error.SafetyViolation;
                    }
                }
            }
        }

        pub fn isEnabled(self: *Self) bool {
            return self.ever_worked;
        }

        pub fn isGoal(self: *Self) bool {
            return self.ever_worked and self.frame_count == 0 and self.live_vm_refs == 0;
        }
    };
}

// ---------------------------------------------------------------------------
// Model 2: PropertyKeyTable paged generational key lifecycle
// ---------------------------------------------------------------------------

pub const KeySlotState = enum(u3) {
    free = 0,
    live = 1,
    revoked = 2,
    reclaiming = 3,
    retired = 4,
};

pub const RouteState = enum(u2) {
    free = 0,
    open = 1,
    closing = 2,
};

pub const KeyAddr = struct {
    page_id: u14,
    offset: u6,
};

pub const ResolvedKeyMeta = struct {
    instance_id: i32,
    engine_generation: u64,
    route_id: u16,
    page_id: u14,
    offset: u6,
    generation: u26,
};

fn packKeyStamp(state: KeySlotState, gen: u26) u32 {
    return (@as(u32, @backingInt(state)) << 29) | @as(u32, gen);
}

fn keyStampState(stamp: u32) KeySlotState {
    const raw: u3 = @intCast((stamp >> 29) & 0x7);
    return switch (raw) {
        0 => .free,
        1 => .live,
        2 => .revoked,
        3 => .reclaiming,
        else => .retired,
    };
}

fn keyStampGen(stamp: u32) u26 {
    return @intCast(stamp & 0x3FF_FFFF);
}

pub const KeyAct = union(enum) {
    ensure_table: u8,
    create_key: u8,
    pin_key: KeyAddr,
    unpin_key: KeyAddr,
    release_key: KeyAddr,
    finish_reclaim: KeyAddr,
    drop_instance: u8,
};

pub fn PropertyKeyModel(comptime Cfg: type) type {
    comptime {
        std.debug.assert(Cfg.keys_per_page >= 1 and Cfg.keys_per_page <= 8);
        std.debug.assert(Cfg.max_pages >= 2 and Cfg.max_pages <= 8);
        std.debug.assert(Cfg.max_routes >= 1 and Cfg.max_routes <= 8);
        std.debug.assert(Cfg.max_instances >= 1 and Cfg.max_instances <= 3);
        std.debug.assert(Cfg.max_key_gen >= 2 and Cfg.max_key_gen <= 8);
    }

    return struct {
        const Self = @This();
        pub const keys_per_page: usize = Cfg.keys_per_page;
        pub const max_pages: usize = Cfg.max_pages;
        pub const max_routes: usize = Cfg.max_routes;
        pub const max_instances: usize = Cfg.max_instances;
        pub const max_key_gen: u26 = Cfg.max_key_gen;
        pub const max_pins: u32 = Cfg.max_pins;
        pub const max_history: usize = Cfg.max_history;

        pub const KeySlot = struct {
            state: KeySlotState = .free,
            generation: u26 = 1,
            active_pins: u32 = 0,
            has_backend_key: bool = false,
            next_free: ?KeyAddr = null,
        };

        pub const KeyPage = struct {
            allocated: bool = false,
            page_id: u14 = 0,
            slots: [keys_per_page]KeySlot = @splat(.{}),
        };

        pub const KeyPageMeta = struct {
            route_plus_one: u32 = 0,
            stamps: [keys_per_page]u32 = @splat(0),
        };

        pub const KeyRouteMeta = struct {
            epoch: u64 = 0,
            state: RouteState = .free,
            instance_id: i32 = 0,
            engine_generation: u64 = 0,
            table_active: bool = false,
        };

        pub const KeyTable = struct {
            active: bool = false,
            instance_id: i32 = 0,
            engine_generation: u64 = 0,
            route_id: u16 = 0,
            free_head: ?KeyAddr = null,
            free_tail: ?KeyAddr = null,
            pages_used: [max_pages]bool = @splat(false),
        };

        pub const IssuedKey = struct {
            raw: u64 = 0,
            active: bool = false,
        };

        pub const Coverage = struct {
            saw_free: bool = false,
            saw_live: bool = false,
            saw_revoked: bool = false,
            saw_reclaiming: bool = false,
            saw_retired: bool = false,
            saw_page_overflow: bool = false,
            saw_pinned_release_defer: bool = false,
            saw_same_id_recreate: bool = false,
            saw_full_page_retired_skip: bool = false,
        };

        const Snapshot = struct {
            page_metas: [max_pages]KeyPageMeta,
            pages: [max_pages]KeyPage,
            route_metas: [max_routes]KeyRouteMeta,
            tables: [max_routes]KeyTable,
            instance_routes: [max_instances]?u16,
            instance_next_eng_gen: [max_instances]u64,
            free_page_ids: [max_pages]u14,
            free_page_count: usize,
            next_fresh_page_id: usize,
            free_route_ids: [max_routes]u16,
            free_route_count: usize,
            next_fresh_route_id: usize,
            live_backend_keys: usize,
            last_issued_gen: [max_pages][keys_per_page]u26,
            pinned_gen: [max_pages][keys_per_page]u26,
            issued: [max_history]IssuedKey,
            issued_len: usize,
            recreates_left: u8,
            ops_left: u16,
            ever_worked: bool,
            violation: ?anyerror,
        };

        page_metas: [max_pages]KeyPageMeta = @splat(.{}),
        pages: [max_pages]KeyPage = @splat(.{}),
        route_metas: [max_routes]KeyRouteMeta = @splat(.{}),
        tables: [max_routes]KeyTable = @splat(.{}),
        instance_routes: [max_instances]?u16 = @splat(null),
        instance_next_eng_gen: [max_instances]u64 = @splat(1),
        free_page_ids: [max_pages]u14 = @splat(0),
        free_page_count: usize = 0,
        next_fresh_page_id: usize = 0,
        free_route_ids: [max_routes]u16 = @splat(0),
        free_route_count: usize = 0,
        next_fresh_route_id: usize = 0,
        live_backend_keys: usize = 0,
        last_issued_gen: [max_pages][keys_per_page]u26 = @splat(@splat(0)),
        pinned_gen: [max_pages][keys_per_page]u26 = @splat(@splat(0)),
        issued: [max_history]IssuedKey = @splat(.{}),
        issued_len: usize = 0,
        recreates_left: u8 = Cfg.default_recreates,
        ops_left: u16 = Cfg.default_ops,
        ever_worked: bool = false,
        violation: ?anyerror = null,
        cov: Coverage = .{},
        acts_buf: [64]KeyAct = undefined,
        stack: [Cfg.max_depth]Snapshot = undefined,
        sp: usize = 0,

        fn capture(self: *const Self) Snapshot {
            return .{
                .page_metas = self.page_metas,
                .pages = self.pages,
                .route_metas = self.route_metas,
                .tables = self.tables,
                .instance_routes = self.instance_routes,
                .instance_next_eng_gen = self.instance_next_eng_gen,
                .free_page_ids = self.free_page_ids,
                .free_page_count = self.free_page_count,
                .next_fresh_page_id = self.next_fresh_page_id,
                .free_route_ids = self.free_route_ids,
                .free_route_count = self.free_route_count,
                .next_fresh_route_id = self.next_fresh_route_id,
                .live_backend_keys = self.live_backend_keys,
                .last_issued_gen = self.last_issued_gen,
                .pinned_gen = self.pinned_gen,
                .issued = self.issued,
                .issued_len = self.issued_len,
                .recreates_left = self.recreates_left,
                .ops_left = self.ops_left,
                .ever_worked = self.ever_worked,
                .violation = self.violation,
            };
        }

        fn restore(self: *Self, s: Snapshot) void {
            self.page_metas = s.page_metas;
            self.pages = s.pages;
            self.route_metas = s.route_metas;
            self.tables = s.tables;
            self.instance_routes = s.instance_routes;
            self.instance_next_eng_gen = s.instance_next_eng_gen;
            self.free_page_ids = s.free_page_ids;
            self.free_page_count = s.free_page_count;
            self.next_fresh_page_id = s.next_fresh_page_id;
            self.free_route_ids = s.free_route_ids;
            self.free_route_count = s.free_route_count;
            self.next_fresh_route_id = s.next_fresh_route_id;
            self.live_backend_keys = s.live_backend_keys;
            self.last_issued_gen = s.last_issued_gen;
            self.pinned_gen = s.pinned_gen;
            self.issued = s.issued;
            self.issued_len = s.issued_len;
            self.recreates_left = s.recreates_left;
            self.ops_left = s.ops_left;
            self.ever_worked = s.ever_worked;
            self.violation = s.violation;
        }

        fn pushUndo(self: *Self) void {
            std.debug.assert(self.sp < self.stack.len);
            self.stack[self.sp] = self.capture();
            self.sp += 1;
        }

        pub fn undo(self: *Self, act: KeyAct) void {
            _ = act;
            self.sp -= 1;
            self.restore(self.stack[self.sp]);
        }

        fn hashKeyAddrOpt(h: *std.hash.Wyhash, addr: ?KeyAddr) void {
            if (addr) |a| {
                h.update(&.{1});
                h.update(std.mem.asBytes(&a.page_id));
                h.update(&.{a.offset});
            } else {
                h.update(&.{0});
            }
        }

        pub fn key(self: *const Self) u64 {
            var h = std.hash.Wyhash.init(0xA24B_AED4_963E_E407);
            for (0..max_routes) |r| {
                const rm = self.route_metas[r];
                h.update(&.{@backingInt(rm.state)});
                h.update(std.mem.asBytes(&rm.instance_id));
                h.update(std.mem.asBytes(&rm.engine_generation));
                const parity: u8 = @intCast(rm.epoch & 1);
                h.update(&.{parity});
                h.update(&.{@intFromBool(rm.table_active)});

                const tb = self.tables[r];
                h.update(&.{@intFromBool(tb.active)});
                hashKeyAddrOpt(&h, tb.free_head);
                hashKeyAddrOpt(&h, tb.free_tail);
                for (tb.pages_used) |used| h.update(&.{@intFromBool(used)});
            }
            for (0..max_pages) |p| {
                h.update(std.mem.asBytes(&self.page_metas[p].route_plus_one));
                h.update(std.mem.asBytes(&self.page_metas[p].stamps));
                h.update(&.{@intFromBool(self.pages[p].allocated)});
                if (self.pages[p].allocated) {
                    for (0..keys_per_page) |o| {
                        const sl = self.pages[p].slots[o];
                        h.update(&.{@backingInt(sl.state)});
                        h.update(std.mem.asBytes(&sl.generation));
                        h.update(std.mem.asBytes(&sl.active_pins));
                        h.update(&.{@intFromBool(sl.has_backend_key)});
                        hashKeyAddrOpt(&h, sl.next_free);
                    }
                }
            }
            for (self.instance_routes) |ir| {
                if (ir) |r| {
                    h.update(&.{1});
                    h.update(std.mem.asBytes(&r));
                } else {
                    h.update(&.{0});
                }
            }
            h.update(std.mem.asBytes(&self.free_page_count));
            h.update(std.mem.asBytes(&self.free_page_ids[0..self.free_page_count]));
            h.update(std.mem.asBytes(&self.next_fresh_page_id));
            h.update(std.mem.asBytes(&self.free_route_count));
            h.update(std.mem.asBytes(&self.free_route_ids[0..self.free_route_count]));
            h.update(std.mem.asBytes(&self.next_fresh_route_id));
            h.update(std.mem.asBytes(&self.live_backend_keys));
            h.update(std.mem.asBytes(&self.recreates_left));
            if (Cfg.bounded_ops_in_key) {
                h.update(std.mem.asBytes(&self.ops_left));
            }
            return h.final();
        }

        fn recordIssued(self: *Self, raw: u64) void {
            const dec = decodeKey(raw, max_pages) orelse {
                self.violation = error.InvalidIssuedKey;
                return;
            };
            const prev_gen = self.last_issued_gen[dec.page_id][dec.offset];
            if (prev_gen != 0 and dec.generation <= prev_gen) {
                self.violation = error.KeyAliased;
                return;
            }
            for (self.issued[0..self.issued_len]) |rec| {
                if (rec.raw == raw) {
                    self.violation = error.KeyAliased;
                    return;
                }
            }
            self.last_issued_gen[dec.page_id][dec.offset] = dec.generation;
            if (self.issued_len < max_history) {
                self.issued[self.issued_len] = .{ .raw = raw, .active = true };
                self.issued_len += 1;
            }
        }

        fn deactivateIssued(self: *Self, page_id: u14, offset: u6, gen: u26) void {
            for (self.issued[0..self.issued_len]) |*rec| {
                if (!rec.active) continue;
                const dec = decodeKey(rec.raw, max_pages) orelse continue;
                if (dec.page_id == page_id and dec.offset == offset and dec.generation == gen) {
                    rec.active = false;
                }
            }
        }

        pub fn resolveMetadata(self: *const Self, raw: u64) ?ResolvedKeyMeta {
            const k = decodeKey(raw, max_pages) orelse return null;
            const pm = &self.page_metas[k.page_id];
            const wanted = packKeyStamp(.live, k.generation);
            if (pm.stamps[k.offset] != wanted) return null;
            const r_plus_1 = pm.route_plus_one;
            if (r_plus_1 == 0 or r_plus_1 - 1 >= max_routes) return null;
            const route_id: u16 = @intCast(r_plus_1 - 1);
            const rm = &self.route_metas[route_id];
            if ((rm.epoch & 1) != 0) return null;
            if (rm.state != .open) return null;
            return .{
                .instance_id = rm.instance_id,
                .engine_generation = rm.engine_generation,
                .route_id = route_id,
                .page_id = k.page_id,
                .offset = k.offset,
                .generation = k.generation,
            };
        }

        fn acquirePageId(self: *Self) ?u14 {
            if (self.free_page_count > 0) {
                self.free_page_count -= 1;
                return self.free_page_ids[self.free_page_count];
            }
            if (self.next_fresh_page_id >= max_pages) return null;
            const id: u14 = @intCast(self.next_fresh_page_id);
            self.next_fresh_page_id += 1;
            return id;
        }

        fn releasePageId(self: *Self, page_id: u14) void {
            if (self.free_page_count < max_pages) {
                self.free_page_ids[self.free_page_count] = page_id;
                self.free_page_count += 1;
            }
        }

        fn acquireRouteId(self: *Self) ?u16 {
            if (self.free_route_count > 0) {
                self.free_route_count -= 1;
                return self.free_route_ids[self.free_route_count];
            }
            if (self.next_fresh_route_id >= max_routes) return null;
            const id: u16 = @intCast(self.next_fresh_route_id);
            self.next_fresh_route_id += 1;
            return id;
        }

        fn releaseRouteId(self: *Self, route_id: u16) void {
            if (self.free_route_count < max_routes) {
                self.free_route_ids[self.free_route_count] = route_id;
                self.free_route_count += 1;
            }
        }

        fn popFree(self: *Self, route_id: u16) ?KeyAddr {
            const tb = &self.tables[route_id];
            const addr = tb.free_head orelse return null;
            if (!self.pages[addr.page_id].allocated) return null;
            const next = self.pages[addr.page_id].slots[addr.offset].next_free;
            tb.free_head = next;
            if (next == null) tb.free_tail = null;
            self.pages[addr.page_id].slots[addr.offset].next_free = null;
            return addr;
        }

        fn pushFreeTail(self: *Self, route_id: u16, addr: KeyAddr) void {
            if (!self.pages[addr.page_id].allocated) return;
            self.pages[addr.page_id].slots[addr.offset].next_free = null;
            const tb = &self.tables[route_id];
            if (tb.free_tail) |tail| {
                self.pages[tail.page_id].slots[tail.offset].next_free = addr;
                tb.free_tail = addr;
            } else {
                tb.free_head = addr;
                tb.free_tail = addr;
            }
        }

        fn allocPage(self: *Self, route_id: u16) bool {
            const page_id = self.acquirePageId() orelse return false;
            self.pages[page_id] = .{
                .allocated = true,
                .page_id = page_id,
            };
            const meta = &self.page_metas[page_id];
            meta.route_plus_one = @as(u32, route_id) + 1;
            const tb = &self.tables[route_id];
            tb.pages_used[page_id] = true;

            var page_count: usize = 0;
            for (tb.pages_used) |used| {
                if (used) page_count += 1;
            }
            if (page_count >= 2) self.cov.saw_page_overflow = true;

            for (0..keys_per_page) |i| {
                const old = meta.stamps[i];
                if (keyStampState(old) == .retired) {
                    self.pages[page_id].slots[i] = .{
                        .state = .retired,
                        .generation = max_key_gen,
                    };
                    self.cov.saw_retired = true;
                    continue;
                }
                const stored = keyStampGen(old);
                const next_gen: u26 = if (stored == 0) 1 else stored;
                self.pages[page_id].slots[i] = .{
                    .state = .free,
                    .generation = next_gen,
                };
                meta.stamps[i] = packKeyStamp(.free, next_gen);
                self.cov.saw_free = true;
                self.pushFreeTail(route_id, .{ .page_id = page_id, .offset = @intCast(i) });
            }
            return true;
        }

        fn allocSlot(self: *Self, route_id: u16) ?KeyAddr {
            if (self.popFree(route_id)) |addr| return addr;
            if (!self.allocPage(route_id)) return null;
            return self.popFree(route_id);
        }

        fn finishReclaimSlot(self: *Self, route_id: u16, addr: KeyAddr) void {
            _ = route_id;
            const r_plus_1 = self.page_metas[addr.page_id].route_plus_one;
            const resolved_route: u16 = @intCast(r_plus_1 - 1);
            const slot = &self.pages[addr.page_id].slots[addr.offset];
            self.deactivateIssued(addr.page_id, addr.offset, slot.generation);
            if (slot.generation >= max_key_gen) {
                slot.state = .retired;
                slot.generation = max_key_gen;
                slot.active_pins = 0;
                slot.has_backend_key = false;
                slot.next_free = null;
                self.page_metas[addr.page_id].stamps[addr.offset] = packKeyStamp(.retired, max_key_gen);
                self.cov.saw_retired = true;
                return;
            }
            slot.generation += 1;
            slot.state = .free;
            slot.active_pins = 0;
            slot.has_backend_key = false;
            slot.next_free = null;
            self.page_metas[addr.page_id].stamps[addr.offset] = packKeyStamp(.free, slot.generation);
            self.cov.saw_free = true;
            self.pushFreeTail(resolved_route, addr);
        }

        pub fn ensureTableForInstance(self: *Self, inst_idx: u8) bool {
            if (self.instance_routes[inst_idx] != null) return true;
            const route_id = self.acquireRouteId() orelse return false;
            const eng_gen = self.instance_next_eng_gen[inst_idx];
            if (eng_gen > 1) self.cov.saw_same_id_recreate = true;
            self.instance_next_eng_gen[inst_idx] += 1;

            self.tables[route_id] = .{
                .active = true,
                .instance_id = @intCast(inst_idx),
                .engine_generation = eng_gen,
                .route_id = route_id,
            };
            self.instance_routes[inst_idx] = route_id;

            const rm = &self.route_metas[route_id];
            rm.epoch += 1;
            rm.instance_id = @intCast(inst_idx);
            rm.engine_generation = eng_gen;
            rm.table_active = true;
            rm.state = .open;
            rm.epoch += 1;
            self.ever_worked = true;
            return true;
        }

        pub fn createKey(self: *Self, inst_idx: u8) ?u64 {
            const route_id = self.instance_routes[inst_idx] orelse return null;
            const addr = self.allocSlot(route_id) orelse return null;
            const slot = &self.pages[addr.page_id].slots[addr.offset];
            slot.active_pins = 0;
            slot.state = .live;
            slot.has_backend_key = true;
            self.live_backend_keys += 1;
            self.page_metas[addr.page_id].stamps[addr.offset] = packKeyStamp(.live, slot.generation);
            self.cov.saw_live = true;
            self.ever_worked = true;
            const raw = packKey(addr.page_id, addr.offset, slot.generation);
            self.recordIssued(raw);
            return raw;
        }

        pub fn pinInTable(self: *Self, inst_idx: u8, raw: u64) bool {
            const route_id = self.instance_routes[inst_idx] orelse return false;
            const k = decodeKey(raw, max_pages) orelse return false;
            const pm = &self.page_metas[k.page_id];
            if (pm.route_plus_one != @as(u32, route_id) + 1) return false;
            if (pm.stamps[k.offset] != packKeyStamp(.live, k.generation)) return false;
            if (!self.pages[k.page_id].allocated) return false;
            const slot = &self.pages[k.page_id].slots[k.offset];
            if (slot.active_pins >= max_pins) return false;
            if (slot.active_pins == 0) self.pinned_gen[k.page_id][k.offset] = slot.generation;
            slot.active_pins += 1;
            return true;
        }

        pub fn unpinKey(self: *Self, addr: KeyAddr) bool {
            if (!self.pages[addr.page_id].allocated) return false;
            const r_plus_1 = self.page_metas[addr.page_id].route_plus_one;
            if (r_plus_1 == 0 or r_plus_1 - 1 >= max_routes) return false;
            const route_id: u16 = @intCast(r_plus_1 - 1);
            const slot = &self.pages[addr.page_id].slots[addr.offset];
            if (slot.active_pins == 0) return false;
            slot.active_pins -= 1;
            if (slot.active_pins == 0) {
                self.pinned_gen[addr.page_id][addr.offset] = 0;
                if (slot.state == .revoked) {
                    slot.state = .reclaiming;
                    self.page_metas[addr.page_id].stamps[addr.offset] = packKeyStamp(.reclaiming, slot.generation);
                    self.cov.saw_reclaiming = true;
                    if (slot.has_backend_key) {
                        slot.has_backend_key = false;
                        self.live_backend_keys -= 1;
                    }
                    if (!Cfg.stepped_reclaim) {
                        self.finishReclaimSlot(route_id, addr);
                    }
                }
            }
            return true;
        }

        pub fn releaseInTable(self: *Self, inst_idx: u8, raw: u64) bool {
            const route_id = self.instance_routes[inst_idx] orelse return false;
            const k = decodeKey(raw, max_pages) orelse return false;
            const pm = &self.page_metas[k.page_id];
            if (pm.route_plus_one != @as(u32, route_id) + 1) return false;
            if (pm.stamps[k.offset] != packKeyStamp(.live, k.generation)) return false;
            if (!self.pages[k.page_id].allocated) return false;
            const slot = &self.pages[k.page_id].slots[k.offset];
            self.deactivateIssued(k.page_id, k.offset, k.generation);
            if (slot.active_pins > 0) {
                slot.state = .revoked;
                pm.stamps[k.offset] = packKeyStamp(.revoked, k.generation);
                self.cov.saw_revoked = true;
                self.cov.saw_pinned_release_defer = true;
                return true;
            }
            slot.state = .reclaiming;
            pm.stamps[k.offset] = packKeyStamp(.reclaiming, k.generation);
            self.cov.saw_reclaiming = true;
            if (slot.has_backend_key) {
                slot.has_backend_key = false;
                self.live_backend_keys -= 1;
            }
            if (!Cfg.stepped_reclaim) {
                self.finishReclaimSlot(route_id, .{ .page_id = k.page_id, .offset = k.offset });
            }
            return true;
        }

        pub fn dropInstance(self: *Self, inst_idx: u8) void {
            const route_id = self.instance_routes[inst_idx] orelse return;
            self.instance_routes[inst_idx] = null;

            const rm = &self.route_metas[route_id];
            rm.epoch += 1;
            rm.state = .closing;
            rm.table_active = false;

            const tb = &self.tables[route_id];
            for (0..max_pages) |p| {
                if (!tb.pages_used[p]) continue;
                const meta = &self.page_metas[p];
                for (0..keys_per_page) |i| {
                    const slot = &self.pages[p].slots[i];
                    const prev_state = slot.state;
                    if (prev_state == .retired) {
                        meta.stamps[i] = packKeyStamp(.retired, max_key_gen);
                        self.cov.saw_retired = true;
                        continue;
                    }
                    if (prev_state != .free) {
                        self.deactivateIssued(@intCast(p), @intCast(i), slot.generation);
                    }
                    const next_stamp: u32 = switch (prev_state) {
                        .free => packKeyStamp(.free, slot.generation),
                        .live, .revoked, .reclaiming => blk: {
                            if (slot.generation >= max_key_gen) {
                                slot.state = .retired;
                                self.cov.saw_retired = true;
                                break :blk packKeyStamp(.retired, max_key_gen);
                            }
                            break :blk packKeyStamp(.free, slot.generation + 1);
                        },
                        .retired => packKeyStamp(.retired, max_key_gen),
                    };
                    const should_free = (prev_state == .live or prev_state == .revoked) and slot.has_backend_key;
                    slot.state = .reclaiming;
                    meta.stamps[i] = next_stamp;
                    if (should_free) {
                        slot.has_backend_key = false;
                        self.live_backend_keys -= 1;
                    }
                }
            }

            for (0..max_pages) |p| {
                if (!tb.pages_used[p]) continue;
                var has_usable = false;
                for (0..keys_per_page) |i| {
                    if (keyStampState(self.page_metas[p].stamps[i]) != .retired) {
                        has_usable = true;
                        break;
                    }
                }
                self.page_metas[p].route_plus_one = 0;
                self.pages[p].allocated = false;
                tb.pages_used[p] = false;
                if (has_usable) {
                    self.releasePageId(@intCast(p));
                } else {
                    self.cov.saw_full_page_retired_skip = true;
                }
            }

            rm.instance_id = 0;
            rm.engine_generation = 0;
            rm.state = .free;
            rm.epoch += 1;
            self.releaseRouteId(route_id);
            tb.* = .{};
        }

        fn routeActivePins(self: *const Self, route_id: u16) u32 {
            var total: u32 = 0;
            const tb = &self.tables[route_id];
            if (!tb.active) return 0;
            for (0..max_pages) |p| {
                if (!tb.pages_used[p] or !self.pages[p].allocated) continue;
                for (self.pages[p].slots) |sl| total += sl.active_pins;
            }
            return total;
        }

        fn activeInstanceCount(self: *const Self) usize {
            var count: usize = 0;
            for (self.instance_routes) |ir| {
                if (ir != null) count += 1;
            }
            return count;
        }

        pub fn enabled(self: *Self) []const KeyAct {
            var n: usize = 0;
            if (self.ops_left == 0) return self.acts_buf[0..0];

            for (0..max_pages) |p| {
                if (!self.pages[p].allocated) continue;
                for (0..keys_per_page) |o| {
                    if (self.pages[p].slots[o].state == .reclaiming) {
                        self.acts_buf[n] = .{ .finish_reclaim = .{ .page_id = @intCast(p), .offset = @intCast(o) } };
                        n += 1;
                    }
                }
            }

            for (0..max_instances) |i| {
                const idx: u8 = @intCast(i);
                if (self.instance_routes[i] == null) {
                    if (self.recreates_left > 0) {
                        self.acts_buf[n] = .{ .ensure_table = idx };
                        n += 1;
                    }
                } else {
                    const route_id = self.instance_routes[i].?;
                    if (self.routeActivePins(route_id) == 0) {
                        self.acts_buf[n] = .{ .drop_instance = idx };
                        n += 1;
                    }
                    self.acts_buf[n] = .{ .create_key = idx };
                    n += 1;
                }
            }

            for (0..max_pages) |p| {
                if (!self.pages[p].allocated) continue;
                for (0..keys_per_page) |o| {
                    const sl = self.pages[p].slots[o];
                    const addr: KeyAddr = .{ .page_id = @intCast(p), .offset = @intCast(o) };
                    switch (sl.state) {
                        .live => {
                            if (sl.active_pins < max_pins) {
                                self.acts_buf[n] = .{ .pin_key = addr };
                                n += 1;
                            }
                            if (sl.active_pins > 0) {
                                self.acts_buf[n] = .{ .unpin_key = addr };
                                n += 1;
                            }
                            self.acts_buf[n] = .{ .release_key = addr };
                            n += 1;
                        },
                        .revoked => {
                            if (sl.active_pins > 0) {
                                self.acts_buf[n] = .{ .unpin_key = addr };
                                n += 1;
                            }
                        },
                        .free, .reclaiming, .retired => {},
                    }
                }
            }
            return self.acts_buf[0..n];
        }

        pub fn step(self: *Self, act: KeyAct) !void {
            self.pushUndo();
            if (self.ops_left > 0) self.ops_left -= 1;

            switch (act) {
                .ensure_table => |inst| {
                    if (self.recreates_left > 0) self.recreates_left -= 1;
                    _ = self.ensureTableForInstance(inst);
                },
                .create_key => |inst| {
                    _ = self.createKey(inst);
                },
                .pin_key => |addr| {
                    const rp1 = self.page_metas[addr.page_id].route_plus_one;
                    const inst: u8 = @intCast(self.route_metas[rp1 - 1].instance_id);
                    const raw = packKey(addr.page_id, addr.offset, self.pages[addr.page_id].slots[addr.offset].generation);
                    _ = self.pinInTable(inst, raw);
                },
                .unpin_key => |addr| {
                    _ = self.unpinKey(addr);
                },
                .release_key => |addr| {
                    const rp1 = self.page_metas[addr.page_id].route_plus_one;
                    const inst: u8 = @intCast(self.route_metas[rp1 - 1].instance_id);
                    const raw = packKey(addr.page_id, addr.offset, self.pages[addr.page_id].slots[addr.offset].generation);
                    _ = self.releaseInTable(inst, raw);
                },
                .finish_reclaim => |addr| {
                    const rp1 = self.page_metas[addr.page_id].route_plus_one;
                    self.finishReclaimSlot(@intCast(rp1 - 1), addr);
                },
                .drop_instance => |inst| {
                    self.dropInstance(inst);
                },
            }
        }

        pub fn safetyOk(self: *Self) !void {
            if (self.violation) |err| return err;

            // 1. Only .live keys on open routes resolve via resolveMetadata; .free, .revoked, .reclaiming, and .retired never resolve.
            for (0..max_pages) |p| {
                for (0..keys_per_page) |o| {
                    var g: u26 = 1;
                    while (g <= max_key_gen) : (g += 1) {
                        const raw = packKey(@intCast(p), @intCast(o), g);
                        if (decodeLocalSlot(raw) != null) return error.SafetyViolation;
                        const meta = self.resolveMetadata(raw);
                        const expected = blk: {
                            if (!self.pages[p].allocated) break :blk false;
                            const sl = self.pages[p].slots[o];
                            if (sl.state != .live or sl.generation != g) break :blk false;
                            const rp1 = self.page_metas[p].route_plus_one;
                            if (rp1 == 0 or rp1 - 1 >= max_routes) break :blk false;
                            const rm = self.route_metas[rp1 - 1];
                            break :blk rm.state == .open and (rm.epoch & 1) == 0;
                        };
                        if (expected) {
                            if (meta == null) return error.SafetyViolation;
                            const rp1 = self.page_metas[p].route_plus_one;
                            const rm = self.route_metas[rp1 - 1];
                            if (meta.?.instance_id != rm.instance_id or meta.?.engine_generation != rm.engine_generation) {
                                return error.SafetyViolation;
                            }
                        } else {
                            if (meta != null) return error.SafetyViolation;
                        }
                    }
                }
            }

            // 2. Deactivated keys never resolve.
            for (self.issued[0..self.issued_len]) |rec| {
                if (!rec.active and self.resolveMetadata(rec.raw) != null) return error.SafetyViolation;
            }

            // 3. Backend key refcount conservation, pin protection, and FIFO free-list integrity.
            var counted_keys: usize = 0;
            for (0..max_pages) |p| {
                if (!self.pages[p].allocated) {
                    if (self.page_metas[p].route_plus_one != 0) return error.SafetyViolation;
                    continue;
                }
                const rp1 = self.page_metas[p].route_plus_one;
                if (rp1 == 0 or rp1 - 1 >= max_routes) return error.SafetyViolation;
                const route_id: u16 = @intCast(rp1 - 1);
                if (!self.tables[route_id].active or !self.tables[route_id].pages_used[p]) return error.SafetyViolation;

                for (0..keys_per_page) |o| {
                    const sl = self.pages[p].slots[o];
                    if (self.page_metas[p].stamps[o] != packKeyStamp(sl.state, sl.generation)) return error.SafetyViolation;
                    if (sl.active_pins > 0) {
                        if (sl.state != .live and sl.state != .revoked) return error.SafetyViolation;
                        if (self.pinned_gen[p][o] != sl.generation) return error.SafetyViolation;
                    }
                    const expected_bk = (sl.state == .live or sl.state == .revoked);
                    if (sl.has_backend_key != expected_bk) return error.SafetyViolation;
                    if (sl.has_backend_key) counted_keys += 1;

                    const last_g = self.last_issued_gen[p][o];
                    if (last_g != 0) {
                        if (sl.state == .free and sl.generation <= last_g) return error.SafetyViolation;
                        if (sl.generation < last_g) return error.SafetyViolation;
                    }
                    if (sl.state == .retired and sl.generation != max_key_gen) return error.SafetyViolation;
                }
            }
            if (counted_keys != self.live_backend_keys) return error.SafetyViolation;
            if (self.activeInstanceCount() == 0 and self.live_backend_keys != 0) return error.SafetyViolation;

            for (0..max_routes) |r| {
                const tb = self.tables[r];
                if (!tb.active) continue;
                var in_free: [max_pages][keys_per_page]bool = @splat(@splat(false));
                var cur = tb.free_head;
                var walk: usize = 0;
                while (cur) |addr| {
                    walk += 1;
                    if (walk > max_pages * keys_per_page) return error.SafetyViolation;
                    if (!self.pages[addr.page_id].allocated or !tb.pages_used[addr.page_id]) return error.SafetyViolation;
                    if (in_free[addr.page_id][addr.offset]) return error.SafetyViolation;
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    if (sl.state != .free or sl.active_pins != 0 or sl.has_backend_key) return error.SafetyViolation;
                    in_free[addr.page_id][addr.offset] = true;
                    cur = sl.next_free;
                }
                for (0..max_pages) |p| {
                    if (!tb.pages_used[p]) continue;
                    for (0..keys_per_page) |o| {
                        const is_free = self.pages[p].slots[o].state == .free;
                        if (is_free != in_free[p][o]) return error.SafetyViolation;
                    }
                }
            }

            for (self.free_page_ids[0..self.free_page_count]) |pid| {
                if (self.pages[pid].allocated) return error.SafetyViolation;
                var usable = false;
                for (self.page_metas[pid].stamps) |st| {
                    if (keyStampState(st) != .retired) {
                        usable = true;
                        break;
                    }
                }
                if (!usable) return error.SafetyViolation;
            }
        }

        pub fn isEnabled(self: *Self) bool {
            return self.ever_worked;
        }

        pub fn isGoal(self: *Self) bool {
            return self.ever_worked and self.activeInstanceCount() == 0 and self.live_backend_keys == 0;
        }
    };
}

// ---------------------------------------------------------------------------
// Tests: Exhaustive Exploration, Boundary Conditions, Negative Safety, & Fuzz
// ---------------------------------------------------------------------------

test "state_tcas local-scope: exhaustive dfsKeyed verifies nested frames, overflow, mark/rewind, escape, and cross-generation isolation" {
    const Cfg = struct {
        pub const inline_cap: usize = 2;
        pub const max_frames: usize = 2;
        pub const max_instances: usize = 1;
        pub const max_slots_per_frame: usize = 4;
        pub const max_history: usize = 32;
        pub const max_depth: usize = 32;
        pub const default_ops: u16 = 7;
        pub const default_recreates: u8 = 1;
        pub const promote_borrowed_on_overflow: bool = true;
    };
    const Model = LocalScopeModel(Cfg);
    const allocator = std.testing.allocator;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};

    var saf = state_tcas.monitor.Safety(*Model){
        .ctx = model,
        .checkFn = Model.safetyOk,
    };
    var liv = state_tcas.monitor.Liveness(*Model){
        .ctx = model,
        .enabledFn = Model.isEnabled,
        .goalFn = Model.isGoal,
    };
    var keyed = state_tcas.monitor.MonitoredKeyed(LocalAct, Model){
        .inner = model,
        .saf = &saf,
        .liv = &liv,
    };

    var stats: state_tcas.explore.Stats = .{};
    var visited = std.AutoHashMap(u64, void).init(allocator);
    defer visited.deinit();

    try state_tcas.explore.dfsKeyed(LocalAct, u64, &keyed, 200_000, &stats, &visited);
    try liv.finish();

    try std.testing.expect(stats.visits > 500);
    try std.testing.expect(stats.pruned > 0);
    try std.testing.expect(model.cov.saw_inline_push);
    try std.testing.expect(model.cov.saw_overflow_push);
    try std.testing.expect(model.cov.saw_nested_frame);
    try std.testing.expect(model.cov.saw_mark_rewind);
    try std.testing.expect(model.cov.saw_escape_to_parent);
    try std.testing.expect(model.cov.saw_escape_from_overflow);
    try std.testing.expect(model.cov.saw_stale_mark_rejected);
    try std.testing.expect(model.cov.saw_stale_token_after_reuse);
    try std.testing.expect(model.cov.saw_teardown_rejection);
    try std.testing.expect(model.cov.saw_cross_gen_isolation);
    try std.testing.expect(model.cov.saw_oom_overflow_cleanup);
    try std.testing.expect(model.cov.saw_reclaim_rewind_rejected);
    try std.testing.expect(model.cov.saw_pinned_ceil_rewind_rejected);
    try std.testing.expect(model.cov.saw_borrow_guard_rejected);
    try std.testing.expectEqual(@as(usize, 0), model.live_vm_refs);
    try std.testing.expectEqual(@as(usize, 0), model.sp);
}

test "state_tcas local-scope: Safety monitor catches stale token reuse and VM refcount leaks" {
    const Cfg = struct {
        pub const inline_cap: usize = 4;
        pub const max_frames: usize = 3;
        pub const max_instances: usize = 1;
        pub const max_slots_per_frame: usize = 8;
        pub const max_history: usize = 16;
        pub const max_depth: usize = 8;
        pub const default_ops: u16 = 8;
        pub const default_recreates: u8 = 1;
        pub const promote_borrowed_on_overflow: bool = true;
    };
    const Model = LocalScopeModel(Cfg);
    const allocator = std.testing.allocator;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};
    try std.testing.expect(model.enterFrame(0));
    const m = model.scopeMark().?;
    const old_tok = model.pushSlot(true).?;
    try model.safetyOk();

    // Rewind and re-push at the exact same slot index 0; old_tok must stay rejected.
    try std.testing.expect(model.scopeRewind(m));
    const new_tok = model.pushSlot(true).?;
    try std.testing.expect(old_tok != new_tok);
    try std.testing.expect(model.resolveSlotFrom(0, old_tok) == null);
    try model.safetyOk();

    // If token validation were relaxed so slot index 0 carried old_tok's token, safetyOk must reject it.
    const dec_old = decodeLocalSlot(old_tok).?;
    const saved_tok = model.frames[0].inline_tokens[0];
    model.frames[0].inline_tokens[0] = dec_old.token;
    try std.testing.expectError(error.SafetyViolation, model.safetyOk());
    model.frames[0].inline_tokens[0] = saved_tok;
    try model.safetyOk();

    // Corrupting live_vm_refs must trip SafetyViolation.
    model.live_vm_refs += 1;
    try std.testing.expectError(error.SafetyViolation, model.safetyOk());
    model.live_vm_refs -= 1;

    // Verify rewind past an inner mark invalidates that inner mark even on the same frame.
    const outer_m = model.scopeMark().?;
    _ = model.pushSlot(true).?;
    const inner_m = model.scopeMark().?;
    try std.testing.expect(model.scopeRewind(outer_m));
    try std.testing.expect(!model.scopeRewind(inner_m));

    // Verify both adjacent (0x1001 -> 0x1000) and non-adjacent (0x1002 -> 0x1000) child marks are strictly rejected after child frame exit.
    try std.testing.expect(model.enterFrame(0)); // scope_id 0x1001
    const child_m = model.scopeMark().?;
    try std.testing.expect(model.enterFrame(0)); // scope_id 0x1002
    const grand_m = model.scopeMark().?;
    try std.testing.expect(model.exitFrame());
    try std.testing.expect(!model.scopeRewind(grand_m));
    try std.testing.expect(model.exitFrame());
    try std.testing.expect(!model.scopeRewind(child_m));
    try std.testing.expect(!model.scopeRewind(grand_m));

    try std.testing.expect(model.exitFrame());
    try model.safetyOk();
}

test "state_tcas local-scope: borrow_depth blocks mutating/rewind/exit until exit_borrow" {
    const Cfg = struct {
        pub const inline_cap: usize = 4;
        pub const max_frames: usize = 2;
        pub const max_instances: usize = 1;
        pub const max_slots_per_frame: usize = 8;
        pub const max_history: usize = 16;
        pub const max_depth: usize = 8;
        pub const default_ops: u16 = 8;
        pub const default_recreates: u8 = 1;
        pub const promote_borrowed_on_overflow: bool = true;
    };
    const Model = LocalScopeModel(Cfg);
    const allocator = std.testing.allocator;
    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};

    try std.testing.expect(model.enterFrame(0));
    const m = model.scopeMark().?;
    const s = model.pushSlot(true).?;
    model.borrow_depth = 1;
    try std.testing.expect(model.pushSlot(true) == null);
    try std.testing.expect(!model.scopeRewind(m));
    try std.testing.expect(!model.exitFrame());
    try std.testing.expect(model.cov.saw_borrow_guard_rejected);
    model.borrow_depth = 0;
    try std.testing.expect(model.resolveSlotFrom(0, s) != null);
    try std.testing.expect(model.exitFrame());
    try model.safetyOk();
}

test "state_tcas local-scope: TAG_HANDLE bit-packing layout and reclaiming/pinned_ceil guards" {
    const allocator = std.testing.allocator;
    const local_handle = packLocalSlot(5, 42);
    const key_handle = packKey(3, 7, 11);
    const val_handle = TAG_HANDLE | VALUE_KIND_BITS | (@as(u64, 9) << 22) | (@as(u64, 2) << 6) | 1;

    try std.testing.expectEqual(TAG_HANDLE, local_handle & TAG_MASK);
    try std.testing.expectEqual(TAG_HANDLE, key_handle & TAG_MASK);
    try std.testing.expectEqual(TAG_HANDLE, val_handle & TAG_MASK);
    try std.testing.expectEqual(hyper_value.TAG_HANDLE, TAG_HANDLE);
    try std.testing.expectEqual(hyper_value.TAG_MASK, TAG_MASK);
    try std.testing.expectEqual(local_handle & ~hyper_value.TAG_MASK, local_handle & hyper_value.PAYLOAD_MASK);

    try std.testing.expectEqual(LOCAL_KIND_BITS, local_handle & KIND_MASK);
    try std.testing.expectEqual(KEY_KIND_BITS, key_handle & KIND_MASK);
    try std.testing.expectEqual(VALUE_KIND_BITS, val_handle & KIND_MASK);
    try std.testing.expect(decodeLocalSlot(val_handle) == null);
    try std.testing.expect(decodeKey(val_handle, 16) == null);

    const Cfg = struct {
        pub const inline_cap: usize = 4;
        pub const max_frames: usize = 2;
        pub const max_instances: usize = 1;
        pub const max_slots_per_frame: usize = 8;
        pub const max_history: usize = 16;
        pub const max_depth: usize = 8;
        pub const default_ops: u16 = 8;
        pub const default_recreates: u8 = 1;
        pub const promote_borrowed_on_overflow: bool = true;
    };
    const Model = LocalScopeModel(Cfg);
    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};

    try std.testing.expect(model.enterFrame(0));
    const m0 = model.scopeMark().?;
    const s0 = model.pushSlot(true).?;
    const m1 = model.scopeMark().?;
    const s1 = model.pushSlot(true).?;
    try std.testing.expectEqual(@as(usize, 2), model.live_vm_refs);

    // Pin cursor at 1: rewinding to m0 (cursor 0 < pinned_ceil 1) must fail and preserve s0, while rewinding to m1 (cursor 1 >= pinned_ceil 1) succeeds.
    model.frames[0].pinned_ceil = 1;
    try std.testing.expect(!model.scopeRewind(m0));
    try std.testing.expect(model.cov.saw_pinned_ceil_rewind_rejected);
    try std.testing.expect(model.resolveSlotFrom(0, s0) != null);
    try std.testing.expectEqual(@as(usize, 2), model.live_vm_refs);

    try std.testing.expect(model.scopeRewind(m1));
    try std.testing.expect(model.resolveSlotFrom(0, s1) == null);
    try std.testing.expect(model.resolveSlotFrom(0, s0) != null);
    try std.testing.expectEqual(@as(usize, 1), model.live_vm_refs);

    // While reclaiming == true, scopeRewind, scopeMark, pushSlot, and exitFrame must reject cleanly.
    model.frames[0].pinned_ceil = 0;
    model.frames[0].reclaiming = true;
    try std.testing.expect(!model.scopeRewind(m0));
    try std.testing.expect(model.cov.saw_reclaim_rewind_rejected);
    try std.testing.expect(model.scopeMark() == null);
    try std.testing.expect(model.pushSlot(true) == null);
    try std.testing.expect(!model.exitFrame());
    try std.testing.expectEqual(@as(usize, 1), model.live_vm_refs);

    model.frames[0].reclaiming = false;
    try std.testing.expect(model.exitFrame());
    try model.safetyOk();
    try std.testing.expectEqual(@as(usize, 0), model.live_vm_refs);
}

test "state_tcas local-scope: 128-cap stack-to-chunk transition and hint=4095 saturated lookup/rewind" {
    const allocator = std.testing.allocator;

    const BoundaryFrame = struct {
        const inline_cap: usize = 128;
        const chunk_cap: usize = 128;
        const Chunk = struct {
            val_id: [chunk_cap]u32 = @splat(0),
            token: [chunk_cap]u34 = @splat(0),
            owned: [chunk_cap]bool = @splat(false),
        };

        cursor: usize = 0,
        next_token: u34 = 1,
        has_gen: bool = false,
        rewind_epoch_dirty: bool = false,
        current_gen: u34 = 0,
        live_vm_refs: usize = 0,
        inline_vals: [inline_cap]u32 = @splat(0),
        inline_tokens: [inline_cap]u34 = @splat(0),
        inline_owned: [inline_cap]bool = @splat(false),
        chunks: std.ArrayList(*Chunk) = .empty,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.rewind(0);
            for (self.chunks.items) |chunk| alloc.destroy(chunk);
            self.chunks.deinit(alloc);
        }

        fn push(self: *@This(), alloc: std.mem.Allocator, val_id: u32, owned: bool) !u64 {
            const idx = self.cursor;
            if (idx >= HINT_SENTINEL or !self.has_gen or self.rewind_epoch_dirty) {
                const tok = self.next_token;
                self.next_token += 1;
                if (idx < HINT_SENTINEL) {
                    self.current_gen = tok;
                    self.has_gen = true;
                    self.rewind_epoch_dirty = false;
                }
                return try self.storeAt(alloc, idx, tok, val_id, owned);
            }
            return try self.storeAt(alloc, idx, self.current_gen, val_id, owned);
        }

        fn storeAt(self: *@This(), alloc: std.mem.Allocator, idx: usize, tok: u34, val_id: u32, owned: bool) !u64 {
            if (idx < inline_cap) {
                self.inline_vals[idx] = val_id;
                self.inline_tokens[idx] = tok;
                self.inline_owned[idx] = owned;
                if (owned) self.live_vm_refs += 1;
                self.cursor += 1;
                return packLocalSlot(idx, tok);
            }
            const ovf_idx = idx - inline_cap;
            const c_idx = ovf_idx >> 7;
            while (self.chunks.items.len <= c_idx) {
                const chunk = try alloc.create(Chunk);
                errdefer alloc.destroy(chunk);
                chunk.* = .{};
                try self.chunks.append(alloc, chunk);
            }
            const chunk = self.chunks.items[c_idx];
            const off = ovf_idx & 127;
            chunk.val_id[off] = val_id;
            chunk.token[off] = tok;
            chunk.owned[off] = owned;
            if (owned) self.live_vm_refs += 1;
            self.cursor += 1;
            return packLocalSlot(idx, tok);
        }

        fn rewind(self: *@This(), start: usize) void {
            if (start < self.cursor) self.rewind_epoch_dirty = true;
            while (self.cursor > start) {
                self.cursor -= 1;
                const idx = self.cursor;
                if (idx < inline_cap) {
                    self.inline_tokens[idx] = 0;
                    if (self.inline_owned[idx]) {
                        self.live_vm_refs -= 1;
                        self.inline_owned[idx] = false;
                    }
                } else {
                    const ovf_idx = idx - inline_cap;
                    const chunk = self.chunks.items[ovf_idx >> 7];
                    const off = ovf_idx & 127;
                    chunk.token[off] = 0;
                    if (chunk.owned[off]) {
                        self.live_vm_refs -= 1;
                        chunk.owned[off] = false;
                    }
                }
            }
        }

        fn resolve(self: *const @This(), raw: u64) ?u32 {
            const dec = decodeLocalSlot(raw) orelse return null;
            if (dec.hint < HINT_SENTINEL) {
                const idx: usize = dec.hint;
                if (idx >= self.cursor) return null;
                if (idx < inline_cap) {
                    return if (self.inline_tokens[idx] == dec.token) self.inline_vals[idx] else null;
                }
                const ovf_idx = idx - inline_cap;
                const chunk = self.chunks.items[ovf_idx >> 7];
                const off = ovf_idx & 127;
                return if (chunk.token[off] == dec.token) chunk.val_id[off] else null;
            }
            var idx: usize = HINT_SENTINEL;
            while (idx < self.cursor) : (idx += 1) {
                const ovf_idx = idx - inline_cap;
                const chunk = self.chunks.items[ovf_idx >> 7];
                const off = ovf_idx & 127;
                if (chunk.token[off] == dec.token) return chunk.val_id[off];
            }
            return null;
        }
    };

    var frame: BoundaryFrame = .{};
    defer frame.deinit(allocator);

    var handles: [4105]u64 = undefined;
    for (0..handles.len) |i| {
        handles[i] = try frame.push(allocator, @intCast(i + 1), (i % 2) == 0);
    }
    try std.testing.expectEqual(@as(usize, 4105), frame.cursor);
    try std.testing.expectEqual(@as(usize, 2053), frame.live_vm_refs);

    // Verify 127 -> 128 transition and direct hint 4094 vs saturated sentinel 4095 lookup.
    try std.testing.expectEqual(@as(u12, 127), decodeLocalSlot(handles[127]).?.hint);
    try std.testing.expectEqual(@as(u12, 128), decodeLocalSlot(handles[128]).?.hint);
    try std.testing.expectEqual(@as(u12, 4094), decodeLocalSlot(handles[4094]).?.hint);
    try std.testing.expectEqual(@as(u12, 4095), decodeLocalSlot(handles[4095]).?.hint);
    try std.testing.expectEqual(@as(u12, 4095), decodeLocalSlot(handles[4104]).?.hint);

    for (0..handles.len) |i| {
        try std.testing.expectEqual(@as(?u32, @intCast(i + 1)), frame.resolve(handles[i]));
    }

    // Rewind to 4090 (spanning <4095 direct slots and >=4095 sentinel slots), re-push, and verify stale rejection.
    frame.rewind(4090);
    try std.testing.expectEqual(@as(?u32, 4090), frame.resolve(handles[4089]));
    for (4090..handles.len) |i| {
        try std.testing.expect(frame.resolve(handles[i]) == null);
    }

    var repushed: [15]u64 = undefined;
    for (0..repushed.len) |j| {
        repushed[j] = try frame.push(allocator, @intCast(9000 + j), true);
    }
    try std.testing.expectEqual(@as(u12, 4094), decodeLocalSlot(repushed[4]).?.hint);
    try std.testing.expectEqual(@as(u12, 4095), decodeLocalSlot(repushed[5]).?.hint);
    for (4090..handles.len) |i| {
        try std.testing.expect(frame.resolve(handles[i]) == null);
    }
    for (0..repushed.len) |j| {
        try std.testing.expectEqual(@as(?u32, @intCast(9000 + j)), frame.resolve(repushed[j]));
    }

    frame.rewind(0);
    try std.testing.expectEqual(@as(usize, 0), frame.live_vm_refs);
}

test "state_tcas property-keys: exhaustive dfsKeyed across 2 pages, MAX_KEY_GEN=4 retirement, pins, and recreate" {
    const Cfg = struct {
        pub const keys_per_page: usize = 1;
        pub const max_pages: usize = 2;
        pub const max_routes: usize = 1;
        pub const max_instances: usize = 1;
        pub const max_key_gen: u26 = 4;
        pub const max_pins: u32 = 2;
        pub const max_history: usize = 32;
        pub const max_depth: usize = 128;
        pub const default_recreates: u8 = 2;
        pub const default_ops: u16 = 512;
        pub const bounded_ops_in_key: bool = false;
        pub const stepped_reclaim: bool = true;
    };
    const Model = PropertyKeyModel(Cfg);
    const allocator = std.testing.allocator;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};
    try std.testing.expect(model.ensureTableForInstance(0));

    var saf = state_tcas.monitor.Safety(*Model){
        .ctx = model,
        .checkFn = Model.safetyOk,
    };
    var liv = state_tcas.monitor.Liveness(*Model){
        .ctx = model,
        .enabledFn = Model.isEnabled,
        .goalFn = Model.isGoal,
    };
    var keyed = state_tcas.monitor.MonitoredKeyed(KeyAct, Model){
        .inner = model,
        .saf = &saf,
        .liv = &liv,
    };

    var stats: state_tcas.explore.Stats = .{};
    var visited = std.AutoHashMap(u64, void).init(allocator);
    defer visited.deinit();

    try state_tcas.explore.dfsKeyed(KeyAct, u64, &keyed, 200_000, &stats, &visited);
    try liv.finish();

    try std.testing.expect(stats.visits > 100);
    try std.testing.expect(stats.pruned > 0);
    try std.testing.expect(model.cov.saw_free);
    try std.testing.expect(model.cov.saw_live);
    try std.testing.expect(model.cov.saw_revoked);
    try std.testing.expect(model.cov.saw_reclaiming);
    try std.testing.expect(model.cov.saw_retired);
    try std.testing.expect(model.cov.saw_page_overflow);
    try std.testing.expect(model.cov.saw_pinned_release_defer);
    try std.testing.expect(model.cov.saw_same_id_recreate);
    try std.testing.expect(model.cov.saw_full_page_retired_skip);
    try std.testing.expectEqual(@as(usize, 0), model.live_backend_keys);
    try std.testing.expectEqual(@as(usize, 0), model.sp);
}

test "state_tcas property-keys: multi-instance 2-page dfsKeyed and Safety violation detection" {
    const Cfg = struct {
        pub const keys_per_page: usize = 2;
        pub const max_pages: usize = 2;
        pub const max_routes: usize = 2;
        pub const max_instances: usize = 2;
        pub const max_key_gen: u26 = 4;
        pub const max_pins: u32 = 2;
        pub const max_history: usize = 32;
        pub const max_depth: usize = 64;
        pub const default_recreates: u8 = 2;
        pub const default_ops: u16 = 6;
        pub const bounded_ops_in_key: bool = true;
        pub const stepped_reclaim: bool = true;
    };
    const Model = PropertyKeyModel(Cfg);
    const allocator = std.testing.allocator;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};
    try std.testing.expect(model.ensureTableForInstance(0));
    try std.testing.expect(model.ensureTableForInstance(1));

    var saf = state_tcas.monitor.Safety(*Model){
        .ctx = model,
        .checkFn = Model.safetyOk,
    };
    var liv = state_tcas.monitor.Liveness(*Model){
        .ctx = model,
        .enabledFn = Model.isEnabled,
        .goalFn = Model.isGoal,
    };
    var keyed = state_tcas.monitor.MonitoredKeyed(KeyAct, Model){
        .inner = model,
        .saf = &saf,
        .liv = &liv,
    };

    var stats: state_tcas.explore.Stats = .{};
    var visited = std.AutoHashMap(u64, void).init(allocator);
    defer visited.deinit();

    try state_tcas.explore.dfsKeyed(KeyAct, u64, &keyed, 200_000, &stats, &visited);
    try liv.finish();
    try std.testing.expect(stats.visits > 200);
    try std.testing.expect(model.cov.saw_page_overflow);
    try std.testing.expect(model.cov.saw_pinned_release_defer);
    try std.testing.expectEqual(@as(usize, 0), model.live_backend_keys);

    // Negative safety check on PropertyKeyModel.
    const neg = try allocator.create(Model);
    defer allocator.destroy(neg);
    neg.* = .{};
    try std.testing.expect(neg.ensureTableForInstance(0));
    const k = neg.createKey(0).?;
    const dk = decodeKey(k, 2).?;
    try std.testing.expect(neg.pinInTable(0, k));
    try std.testing.expect(neg.releaseInTable(0, k));
    try neg.safetyOk();

    // Exposing a .revoked key stamp as .live must trip SafetyViolation.
    neg.page_metas[dk.page_id].stamps[dk.offset] = packKeyStamp(.live, dk.generation);
    try std.testing.expectError(error.SafetyViolation, neg.safetyOk());
    neg.page_metas[dk.page_id].stamps[dk.offset] = packKeyStamp(.revoked, dk.generation);

    // Prematurely freeing a pinned key must trip SafetyViolation.
    neg.pages[dk.page_id].slots[dk.offset].state = .free;
    neg.page_metas[dk.page_id].stamps[dk.offset] = packKeyStamp(.free, dk.generation);
    try std.testing.expectError(error.SafetyViolation, neg.safetyOk());
    neg.pages[dk.page_id].slots[dk.offset].state = .revoked;
    neg.page_metas[dk.page_id].stamps[dk.offset] = packKeyStamp(.revoked, dk.generation);

    // Breaking backend key refcount conservation must trip SafetyViolation.
    neg.live_backend_keys += 1;
    try std.testing.expectError(error.SafetyViolation, neg.safetyOk());
    neg.live_backend_keys -= 1;

    try std.testing.expect(neg.unpinKey(.{ .page_id = dk.page_id, .offset = dk.offset }));
    neg.finishReclaimSlot(0, .{ .page_id = dk.page_id, .offset = dk.offset });
    neg.dropInstance(0);
    try neg.safetyOk();
}

fn runCombinedFuzzSequence(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const LocalCfg = struct {
        pub const inline_cap: usize = 128;
        pub const max_frames: usize = 4;
        pub const max_instances: usize = 2;
        pub const max_slots_per_frame: usize = 160;
        pub const max_history: usize = 256;
        pub const max_depth: usize = 1;
        pub const default_ops: u16 = 512;
        pub const default_recreates: u8 = 64;
        pub const promote_borrowed_on_overflow: bool = true;
    };
    const KeyCfg = struct {
        pub const keys_per_page: usize = 4;
        pub const max_pages: usize = 3;
        pub const max_routes: usize = 2;
        pub const max_instances: usize = 2;
        pub const max_key_gen: u26 = 4;
        pub const max_pins: u32 = 3;
        pub const max_history: usize = 256;
        pub const max_depth: usize = 1;
        pub const default_recreates: u8 = 64;
        pub const default_ops: u16 = 512;
        pub const bounded_ops_in_key: bool = false;
        pub const stepped_reclaim: bool = false;
    };

    const LocalModel = LocalScopeModel(LocalCfg);
    const KeyModel = PropertyKeyModel(KeyCfg);
    const TotalKeySlots = KeyCfg.max_pages * KeyCfg.keys_per_page;

    const lmodel = try allocator.create(LocalModel);
    defer allocator.destroy(lmodel);
    lmodel.* = .{};

    const kmodel = try allocator.create(KeyModel);
    defer allocator.destroy(kmodel);
    kmodel.* = .{};

    var issued_locals = std.ArrayList(u64).empty;
    defer issued_locals.deinit(allocator);
    var saved_marks = std.ArrayList(u64).empty;
    defer saved_marks.deinit(allocator);
    var issued_keys = std.ArrayList(u64).empty;
    defer issued_keys.deinit(allocator);
    var live_keys = std.ArrayList(u64).empty;
    defer live_keys.deinit(allocator);
    var pinned_keys: [TotalKeySlots]u32 = @splat(0);

    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) {
        const op = bytes[i] % 18;
        const arg = bytes[i + 1];
        const inst: u8 = @intCast(arg % LocalCfg.max_instances);

        switch (op) {
            // LocalFrame operations (including 128-cap overflow and escape)
            0 => {
                _ = lmodel.enterFrame(inst);
            },
            1 => {
                _ = lmodel.exitFrame();
            },
            2 => {
                // Burst push across the 128-slot inline boundary into overflow when arg has high bit set.
                const burst: usize = if ((arg & 0x80) != 0) 32 else 1;
                for (0..burst) |step_i| {
                    if (lmodel.pushSlot(((arg +% step_i) & 1) == 0)) |h| {
                        for (issued_locals.items) |old| try std.testing.expect(old != h);
                        try std.testing.expect(decodeKey(h, KeyCfg.max_pages) == null);
                        try issued_locals.append(allocator, h);
                    }
                }
            },
            3 => {
                if (lmodel.scopeMark()) |m| {
                    try saved_marks.append(allocator, m);
                }
            },
            4 => {
                if (saved_marks.items.len > 0) {
                    const idx = arg % saved_marks.items.len;
                    const m = saved_marks.items[idx];
                    _ = lmodel.scopeRewind(m);
                }
            },
            5 => {
                if (lmodel.frame_count >= 2) {
                    const top_f = &lmodel.frames[lmodel.frame_count - 1];
                    if (top_f.cursor > 0) {
                        const slot_idx = arg % top_f.cursor;
                        const tok = if (slot_idx < LocalCfg.inline_cap)
                            top_f.inline_tokens[slot_idx]
                        else
                            top_f.overflow[slot_idx - LocalCfg.inline_cap].token;
                        const h = packLocalSlot(slot_idx, tok);
                        if (lmodel.scopeEscape(h, (arg & 0x40) != 0)) |esc| {
                            for (issued_locals.items) |old| try std.testing.expect(old != esc);
                            try issued_locals.append(allocator, esc);
                        }
                    }
                }
            },
            6 => {
                lmodel.inst_teardown[inst] = true;
            },
            7 => {
                // Recreating an instance increments generation in both models after draining its key pins.
                if (kmodel.instance_routes[inst]) |route_id| {
                    for (0..KeyCfg.max_pages) |p| {
                        if (!kmodel.tables[route_id].pages_used[p] or !kmodel.pages[p].allocated) continue;
                        for (0..KeyCfg.keys_per_page) |o| {
                            const flat = p * KeyCfg.keys_per_page + o;
                            while (pinned_keys[flat] > 0) {
                                try std.testing.expect(kmodel.unpinKey(.{ .page_id = @intCast(p), .offset = @intCast(o) }));
                                pinned_keys[flat] -= 1;
                            }
                        }
                    }
                    kmodel.dropInstance(inst);
                }
                lmodel.inst_gen[inst] += 1;
                lmodel.inst_teardown[inst] = false;
            },
            // PropertyKeyTable operations
            8 => {
                _ = kmodel.ensureTableForInstance(inst);
            },
            9 => {
                if (kmodel.createKey(inst)) |k| {
                    for (issued_keys.items) |old| try std.testing.expect(old != k);
                    try std.testing.expect(decodeLocalSlot(k) == null);
                    try issued_keys.append(allocator, k);
                    try live_keys.append(allocator, k);
                }
            },
            10 => {
                if (live_keys.items.len > 0) {
                    const k = live_keys.items[arg % live_keys.items.len];
                    if (kmodel.pinInTable(inst, k)) {
                        const dk = decodeKey(k, KeyCfg.max_pages).?;
                        pinned_keys[@as(usize, dk.page_id) * KeyCfg.keys_per_page + dk.offset] += 1;
                    }
                }
            },
            11 => {
                const flat = arg % TotalKeySlots;
                if (pinned_keys[flat] > 0) {
                    const p: u14 = @intCast(flat / KeyCfg.keys_per_page);
                    const o: u6 = @intCast(flat % KeyCfg.keys_per_page);
                    try std.testing.expect(kmodel.unpinKey(.{ .page_id = p, .offset = o }));
                    pinned_keys[flat] -= 1;
                }
            },
            12 => {
                if (live_keys.items.len > 0) {
                    const idx = arg % live_keys.items.len;
                    const k = live_keys.items[idx];
                    if (kmodel.releaseInTable(inst, k)) {
                        _ = live_keys.orderedRemove(idx);
                    } else if (kmodel.resolveMetadata(k) == null) {
                        _ = live_keys.orderedRemove(idx);
                    }
                }
            },
            13 => {
                if (kmodel.instance_routes[inst]) |route_id| {
                    for (0..KeyCfg.max_pages) |p| {
                        if (!kmodel.tables[route_id].pages_used[p] or !kmodel.pages[p].allocated) continue;
                        for (0..KeyCfg.keys_per_page) |o| {
                            const flat = p * KeyCfg.keys_per_page + o;
                            while (pinned_keys[flat] > 0) {
                                try std.testing.expect(kmodel.unpinKey(.{ .page_id = @intCast(p), .offset = @intCast(o) }));
                                pinned_keys[flat] -= 1;
                            }
                        }
                    }
                    kmodel.dropInstance(inst);
                }
            },
            // Cross-kind & stale handle probes
            14 => {
                if (issued_locals.items.len > 0 and lmodel.frame_count > 0) {
                    const h = issued_locals.items[arg % issued_locals.items.len];
                    try std.testing.expect(decodeKey(h, KeyCfg.max_pages) == null);
                    try std.testing.expect(kmodel.resolveMetadata(h) == null);
                }
            },
            15 => {
                if (issued_keys.items.len > 0) {
                    const k = issued_keys.items[arg % issued_keys.items.len];
                    try std.testing.expect(decodeLocalSlot(k) == null);
                    if (lmodel.frame_count > 0) {
                        try std.testing.expect(lmodel.resolveSlotFrom(lmodel.frame_count - 1, k) == null);
                    }
                }
            },
            16 => {
                // Probe cross-instance pin/release isolation on live keys.
                if (live_keys.items.len > 0) {
                    const k = live_keys.items[arg % live_keys.items.len];
                    if (kmodel.resolveMetadata(k)) |meta| {
                        const wrong_inst: u8 = @intCast((@as(usize, @intCast(meta.instance_id)) + 1) % KeyCfg.max_instances);
                        try std.testing.expect(!kmodel.pinInTable(wrong_inst, k));
                        try std.testing.expect(!kmodel.releaseInTable(wrong_inst, k));
                    }
                }
            },
            else => {
                // Resolve a random local token from top frame.
                if (issued_locals.items.len > 0 and lmodel.frame_count > 0) {
                    const h = issued_locals.items[arg % issued_locals.items.len];
                    _ = lmodel.resolveSlotFrom(lmodel.frame_count - 1, h);
                }
            },
        }

        try lmodel.safetyOk();
        try kmodel.safetyOk();
    }

    // Full unwind and teardown: zero leaked VM refs or backend property keys.
    while (lmodel.frame_count > 0) {
        try std.testing.expect(lmodel.exitFrame());
    }
    for (0..KeyCfg.max_pages) |p| {
        for (0..KeyCfg.keys_per_page) |o| {
            const flat = p * KeyCfg.keys_per_page + o;
            while (pinned_keys[flat] > 0) {
                try std.testing.expect(kmodel.unpinKey(.{ .page_id = @intCast(p), .offset = @intCast(o) }));
                pinned_keys[flat] -= 1;
            }
        }
    }
    for (0..KeyCfg.max_instances) |inst| {
        kmodel.dropInstance(@intCast(inst));
    }
    try lmodel.safetyOk();
    try kmodel.safetyOk();
    try std.testing.expectEqual(@as(usize, 0), lmodel.live_vm_refs);
    try std.testing.expectEqual(@as(usize, 0), kmodel.live_backend_keys);
}

test "state_tcas local-scope: deterministic PRNG property fuzz verifies 1000 combined traces" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x4C4F_4341_4C5F_4B45);
    const rand = prng.random();

    var buf: [256]u8 = undefined;
    var trial: usize = 0;
    while (trial < 1000) : (trial += 1) {
        rand.bytes(&buf);
        try runCombinedFuzzSequence(allocator, &buf);
    }
}

test "state_tcas local-scope: std.testing.fuzz Smith harness" {
    const Ctx = struct {
        allocator: std.mem.Allocator,
        fn testOne(ctx: @This(), smith: *std.testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const len = smith.slice(&buf);
            try runCombinedFuzzSequence(ctx.allocator, buf[0..len]);
        }
    };
    const corpus = [_][]const u8{
        // Nested frames, overflow burst (>128 slots), mark/rewind, escape to parent, exit all.
        &.{ 0, 0, 2, 0x80, 2, 0x81, 2, 0x82, 2, 0x83, 2, 0x84, 3, 0, 0, 0, 2, 0x85, 5, 0, 1, 0, 4, 0, 1, 0 },
        // PropertyKeyTable create across pages, pin, release while pinned, unpin, dropInstance, recreate.
        &.{ 8, 0, 9, 0, 9, 0, 9, 0, 9, 0, 9, 0, 10, 0, 12, 0, 16, 0, 11, 0, 13, 0, 8, 0, 9, 0 },
        // Cross-kind probes, teardown rejection, and same-id generation recreate.
        &.{ 0, 0, 8, 0, 2, 0, 9, 0, 14, 0, 15, 0, 6, 0, 2, 0, 7, 0, 0, 0, 2, 0, 1, 0, 1, 0 },
    };
    try std.testing.fuzz(Ctx{ .allocator = std.testing.allocator }, Ctx.testOne, .{ .corpus = &corpus });
}

const TurnAct = enum {
    enter_turn,
    exit_turn,
    enter_standalone,
    exit_standalone,
    op_enqueue_microtask,
    op_trip_interrupt,
    op_teardown,
    borrow_enter,
    borrow_exit,
    toggle_cooperative,
};

test "state_tcas execution-turn: exhaustive dfsKeyed verifies nested Turn vs standalone microtasks, interrupt abort, cooperative policy, and borrow guard" {
    const TurnStateSnap = struct {
        cooperative: bool = false,
        teardown: bool = false,
        turn_depth: u8 = 0,
        standalone_depth: u8 = 0,
        pending_microtasks: u8 = 0,
        terminated: bool = false,
        borrow_depth: u8 = 0,
        budget_armed: bool = false,
        ops_left: u8 = 7,
        ever_entered: bool = false,
    };

    const TurnModel = struct {
        const Self = @This();
        s: TurnStateSnap = .{},
        cov_turn_nested: bool = false,
        cov_deferred_microtask_flush: bool = false,
        cov_standalone_flush: bool = false,
        cov_terminated_skip_flush: bool = false,
        cov_borrow_blocked_op: bool = false,
        cov_coop_blocked_interrupt: bool = false,
        acts_buf: [16]TurnAct = undefined,
        stack: [16]TurnStateSnap = undefined,
        sp: usize = 0,

        pub fn key(self: *const Self) u64 {
            var h = std.hash.Wyhash.init(0x7475_726e_6b65_7931);
            const state_bytes = [_]u8{
                @intFromBool(self.s.cooperative),
                @intFromBool(self.s.teardown),
                self.s.turn_depth,
                self.s.standalone_depth,
                self.s.pending_microtasks,
                @intFromBool(self.s.terminated),
                self.s.borrow_depth,
                @intFromBool(self.s.budget_armed),
                self.s.ops_left,
            };
            h.update(&state_bytes);
            return h.final();
        }

        pub fn enabled(self: *Self) []const TurnAct {
            if (self.s.ops_left == 0) return self.acts_buf[0..0];
            var n: usize = 0;
            if (self.s.borrow_depth == 0 and self.s.turn_depth < 2) {
                self.acts_buf[n] = .enter_turn;
                n += 1;
            }
            if (self.s.borrow_depth == 0 and self.s.turn_depth > 0) {
                self.acts_buf[n] = .exit_turn;
                n += 1;
            }
            if (self.s.borrow_depth == 0 and self.s.standalone_depth < 2) {
                self.acts_buf[n] = .enter_standalone;
                n += 1;
            }
            if (self.s.borrow_depth == 0 and self.s.standalone_depth > 0) {
                self.acts_buf[n] = .exit_standalone;
                n += 1;
            }
            if (self.s.turn_depth > 0 or self.s.standalone_depth > 0) {
                self.acts_buf[n] = .op_enqueue_microtask;
                n += 1;
                if (self.s.borrow_depth == 0) {
                    self.acts_buf[n] = .borrow_enter;
                    n += 1;
                } else {
                    self.acts_buf[n] = .borrow_exit;
                    n += 1;
                }
            }
            self.acts_buf[n] = .op_trip_interrupt;
            n += 1;
            if (!self.s.teardown and self.s.borrow_depth == 0) {
                self.acts_buf[n] = .op_teardown;
                n += 1;
            }
            if (self.s.turn_depth == 0 and self.s.standalone_depth == 0) {
                self.acts_buf[n] = .toggle_cooperative;
                n += 1;
            }
            return self.acts_buf[0..n];
        }

        pub fn step(self: *Self, act: TurnAct) !void {
            self.stack[self.sp] = self.s;
            self.sp += 1;
            self.s.ops_left -= 1;

            switch (act) {
                .enter_turn => {
                    if (self.s.teardown or self.s.borrow_depth > 0 or (self.s.turn_depth > 0 and self.s.terminated)) return;
                    if (self.s.turn_depth == 0) {
                        self.s.budget_armed = !self.s.cooperative;
                        self.s.terminated = false;
                    } else {
                        self.cov_turn_nested = true;
                    }
                    self.s.turn_depth += 1;
                    self.s.ever_entered = true;
                },
                .exit_turn => {
                    if (self.s.borrow_depth > 0 or self.s.turn_depth == 0) return;
                    self.s.turn_depth -= 1;
                    if (self.s.turn_depth == 0) {
                        self.s.budget_armed = false;
                        if (self.s.terminated or self.s.teardown) {
                            if (self.s.pending_microtasks > 0) self.cov_terminated_skip_flush = true;
                            self.s.pending_microtasks = 0;
                        } else if (self.s.pending_microtasks > 0) {
                            self.cov_deferred_microtask_flush = true;
                            self.s.pending_microtasks = 0;
                        }
                        self.s.terminated = false;
                    }
                },
                .enter_standalone => {
                    if (self.s.teardown or self.s.borrow_depth > 0) return;
                    if (self.s.turn_depth == 0 and self.s.standalone_depth == 0) {
                        self.s.budget_armed = !self.s.cooperative;
                    }
                    self.s.standalone_depth += 1;
                    self.s.ever_entered = true;
                },
                .exit_standalone => {
                    if (self.s.borrow_depth > 0 or self.s.standalone_depth == 0) return;
                    self.s.standalone_depth -= 1;
                    if (self.s.turn_depth == 0 and self.s.standalone_depth == 0) {
                        self.s.budget_armed = false;
                        if (!self.s.teardown and self.s.pending_microtasks > 0) {
                            self.cov_standalone_flush = true;
                        }
                        self.s.pending_microtasks = 0;
                    }
                },
                .op_enqueue_microtask => {
                    if (self.s.borrow_depth > 0) {
                        self.cov_borrow_blocked_op = true;
                        return;
                    }
                    if (!self.s.teardown and !self.s.terminated and self.s.pending_microtasks < 4) {
                        self.s.pending_microtasks += 1;
                    }
                },
                .op_trip_interrupt => {
                    if (self.s.cooperative) {
                        self.cov_coop_blocked_interrupt = true;
                        return;
                    }
                    if (self.s.turn_depth > 0) self.s.terminated = true;
                },
                .op_teardown => {
                    if (self.s.borrow_depth == 0) self.s.teardown = true;
                },
                .borrow_enter => {
                    if (self.s.borrow_depth < 2) self.s.borrow_depth += 1;
                },
                .borrow_exit => {
                    if (self.s.borrow_depth > 0) self.s.borrow_depth -= 1;
                },
                .toggle_cooperative => {
                    if (self.s.turn_depth == 0 and self.s.standalone_depth == 0) {
                        self.s.cooperative = !self.s.cooperative;
                    }
                },
            }
        }

        pub fn undo(self: *Self, _: TurnAct) void {
            self.sp -= 1;
            self.s = self.stack[self.sp];
        }

        pub fn safetyOk(self: *Self) !void {
            if (self.s.cooperative and self.s.budget_armed) return error.SafetyViolation;
            if (self.s.turn_depth == 0 and self.s.standalone_depth == 0 and self.s.budget_armed) return error.SafetyViolation;
            if (self.s.borrow_depth > 0 and self.s.turn_depth == 0 and self.s.standalone_depth == 0) return error.SafetyViolation;
        }

        pub fn isEnabled(self: *Self) bool {
            return self.s.ever_entered;
        }

        pub fn isGoal(self: *Self) bool {
            return self.s.ever_entered and self.s.turn_depth == 0 and self.s.standalone_depth == 0 and self.s.borrow_depth == 0 and self.s.pending_microtasks == 0 and !self.s.budget_armed;
        }
    };

    const allocator = std.testing.allocator;
    const model = try allocator.create(TurnModel);
    defer allocator.destroy(model);
    model.* = .{};

    var saf = state_tcas.monitor.Safety(*TurnModel){ .ctx = model, .checkFn = TurnModel.safetyOk };
    var liv = state_tcas.monitor.Liveness(*TurnModel){ .ctx = model, .enabledFn = TurnModel.isEnabled, .goalFn = TurnModel.isGoal };
    var keyed = state_tcas.monitor.MonitoredKeyed(TurnAct, TurnModel){ .inner = model, .saf = &saf, .liv = &liv };

    var stats: state_tcas.explore.Stats = .{};
    var visited = std.AutoHashMap(u64, void).init(allocator);
    defer visited.deinit();

    try state_tcas.explore.dfsKeyed(TurnAct, u64, &keyed, 200_000, &stats, &visited);
    try liv.finish();
    try std.testing.expect(stats.visits > 100);
    try std.testing.expect(model.cov_turn_nested);
    try std.testing.expect(model.cov_deferred_microtask_flush);
    try std.testing.expect(model.cov_standalone_flush);
    try std.testing.expect(model.cov_terminated_skip_flush);
    try std.testing.expect(model.cov_borrow_blocked_op);
    try std.testing.expect(model.cov_coop_blocked_interrupt);
}

const BatchAct = enum {
    enter_batch,
    produce_owned_reg0,
    produce_alias_reg0,
    produce_discard,
    op_throw_exc,
    op_teardown,
    exit_batch,
};

test "state_tcas batch-exec: exhaustive dfsKeyed verifies register aliasing, mid-batch abort, discard skip, and zero-leak cleanup" {
    const BatchSnap = struct {
        in_batch: bool = false,
        teardown: bool = false,
        aborted: bool = false,
        reg0_owned: bool = false,
        live_vm_refs: u8 = 0,
        ops_left: u8 = 6,
        ever_entered: bool = false,
    };

    const BatchModel = struct {
        const Self = @This();
        s: BatchSnap = .{},
        sp: usize = 0,
        stack: [64]BatchSnap = undefined,
        acts_buf: [7]BatchAct = undefined,
        cov_alias_overwrite: bool = false,
        cov_discard_skip: bool = false,
        cov_mid_exc_cleanup: bool = false,
        cov_mid_teardown_cleanup: bool = false,

        pub fn key(self: *const Self) u64 {
            return (@as(u64, @intFromBool(self.s.in_batch)) << 0) |
                (@as(u64, @intFromBool(self.s.teardown)) << 1) |
                (@as(u64, @intFromBool(self.s.aborted)) << 2) |
                (@as(u64, @intFromBool(self.s.reg0_owned)) << 3) |
                (@as(u64, self.s.live_vm_refs) << 4) |
                (@as(u64, self.s.ops_left) << 12);
        }

        pub fn enabled(self: *Self) []const BatchAct {
            var n: usize = 0;
            if (!self.s.in_batch and !self.s.teardown and self.s.ops_left > 0) {
                self.acts_buf[n] = .enter_batch;
                n += 1;
            }
            if (self.s.in_batch) {
                if (!self.s.aborted and self.s.ops_left > 0) {
                    self.acts_buf[n] = .produce_owned_reg0;
                    n += 1;
                    if (self.s.reg0_owned) {
                        self.acts_buf[n] = .produce_alias_reg0;
                        n += 1;
                    }
                    self.acts_buf[n] = .produce_discard;
                    n += 1;
                    self.acts_buf[n] = .op_throw_exc;
                    n += 1;
                }
                if (!self.s.teardown and self.s.ops_left > 0) {
                    self.acts_buf[n] = .op_teardown;
                    n += 1;
                }
                self.acts_buf[n] = .exit_batch;
                n += 1;
            }
            return self.acts_buf[0..n];
        }

        pub fn step(self: *Self, act: BatchAct) !void {
            self.stack[self.sp] = self.s;
            self.sp += 1;

            switch (act) {
                .enter_batch => {
                    self.s.in_batch = true;
                    self.s.ever_entered = true;
                    self.s.aborted = false;
                },
                .produce_owned_reg0 => {
                    self.s.ops_left -= 1;
                    if (!self.s.reg0_owned) {
                        self.s.reg0_owned = true;
                        self.s.live_vm_refs += 1;
                    }
                },
                .produce_alias_reg0 => {
                    // Protect new value before unprotecting aliased reg0: live_vm_refs stays 1.
                    self.cov_alias_overwrite = true;
                    self.s.ops_left -= 1;
                },
                .produce_discard => {
                    self.cov_discard_skip = true;
                    self.s.ops_left -= 1;
                },
                .op_throw_exc => {
                    if (self.s.reg0_owned) self.cov_mid_exc_cleanup = true;
                    self.s.aborted = true;
                    self.s.ops_left -= 1;
                },
                .op_teardown => {
                    if (self.s.reg0_owned) self.cov_mid_teardown_cleanup = true;
                    self.s.teardown = true;
                    self.s.aborted = true;
                },
                .exit_batch => {
                    if (self.s.reg0_owned) {
                        self.s.reg0_owned = false;
                        self.s.live_vm_refs -= 1;
                    }
                    self.s.in_batch = false;
                    self.s.aborted = false;
                },
            }
        }

        pub fn undo(self: *Self, _: BatchAct) void {
            self.sp -= 1;
            self.s = self.stack[self.sp];
        }

        pub fn safetyOk(self: *Self) !void {
            if (!self.s.in_batch and (self.s.reg0_owned or self.s.live_vm_refs != 0)) return error.SafetyViolation;
            if (self.s.live_vm_refs != @as(u8, @intFromBool(self.s.reg0_owned))) return error.SafetyViolation;
        }

        pub fn isEnabled(self: *Self) bool {
            return self.s.ever_entered;
        }

        pub fn isGoal(self: *Self) bool {
            return self.s.ever_entered and !self.s.in_batch and !self.s.reg0_owned and self.s.live_vm_refs == 0;
        }
    };

    const allocator = std.testing.allocator;
    const model = try allocator.create(BatchModel);
    defer allocator.destroy(model);
    model.* = .{};

    var saf = state_tcas.monitor.Safety(*BatchModel){ .ctx = model, .checkFn = BatchModel.safetyOk };
    var liv = state_tcas.monitor.Liveness(*BatchModel){ .ctx = model, .enabledFn = BatchModel.isEnabled, .goalFn = BatchModel.isGoal };
    var keyed = state_tcas.monitor.MonitoredKeyed(BatchAct, BatchModel){ .inner = model, .saf = &saf, .liv = &liv };

    var stats: state_tcas.explore.Stats = .{};
    var visited = std.AutoHashMap(u64, void).init(allocator);
    defer visited.deinit();

    try state_tcas.explore.dfsKeyed(BatchAct, u64, &keyed, 100_000, &stats, &visited);
    try liv.finish();
    try std.testing.expect(stats.visits >= 20);
    try std.testing.expect(model.cov_alias_overwrite);
    try std.testing.expect(model.cov_discard_skip);
    try std.testing.expect(model.cov_mid_exc_cleanup);
    try std.testing.expect(model.cov_mid_teardown_cleanup);
}
