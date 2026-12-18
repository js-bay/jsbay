//! Formal state_tcas model exploration and property/fuzz verification for the paged handle table.
//!
//! Mirrors `src/abi/api_value.zig` (`SlotState`, `active_pins`, `generation`, `MAX_GENERATION`, `PageMeta`, `RouteMeta`, `ReservedHandle`, `borrowed`, `ValueShard` FIFO free list, and `dropInstance` / same-ID recreate lifecycle) without importing `ActiveEngine` or any C allocator.
//!
//! Run: `zig build test-state-tcas`

const std = @import("std");
const hyper_value = @import("hyper_value");
const state_tcas = @import("state_tcas");

pub const SlotState = enum(u3) {
    free = 0,
    reserved = 1,
    public_live = 2,
    revoked = 3,
    reclaiming = 4,
    retired = 5,
};

pub const RouteState = enum(u2) {
    free = 0,
    open = 1,
    closing = 2,
};

pub const SlotAddr = struct {
    page_id: u16,
    offset: u6,
};

pub const DecodedHandle = struct {
    page_id: u16,
    offset: u6,
    generation: u25,
    borrowed: bool,
};

pub const ResolvedMeta = struct {
    instance_id: i32,
    engine_generation: u64,
    route_id: u16,
    page_id: u16,
    offset: u6,
    generation: u25,
    borrowed: bool,
};

pub const Entry = struct {
    instance_id: i32,
    borrowed: bool,
    reserved: bool,
};

const HANDLE_TAG: u64 = hyper_value.TAG_HANDLE;
const HANDLE_MASK: u64 = hyper_value.TAG_MASK;
const KIND_MASK: u64 = @as(u64, 0b11) << 20;
const VALUE_KIND_BITS: u64 = 0;

fn packHandle(page_id: u16, offset: u6, generation: u25, borrowed: bool) u64 {
    return HANDLE_TAG |
        (@as(u64, @intFromBool(borrowed)) << 47) |
        (@as(u64, generation) << 22) |
        (@as(u64, page_id) << 6) |
        @as(u64, offset);
}

fn decodeHandle(raw: u64, max_pages: usize) ?DecodedHandle {
    if ((raw & HANDLE_MASK) != HANDLE_TAG) return null;
    if ((raw & KIND_MASK) != VALUE_KIND_BITS) return null;
    const offset: u6 = @intCast(raw & 0x3F);
    const page_id: u16 = @intCast((raw >> 6) & 0xFFFF);
    const generation: u25 = @intCast((raw >> 22) & 0x1FF_FFFF);
    const borrowed = ((raw >> 47) & 1) != 0;
    if (page_id >= max_pages or generation == 0) return null;
    return .{
        .page_id = page_id,
        .offset = offset,
        .generation = generation,
        .borrowed = borrowed,
    };
}

fn packStamp(state: SlotState, borrowed: bool, gen: u25) u32 {
    return (@as(u32, @backingInt(state)) << 29) |
        (@as(u32, @intFromBool(borrowed)) << 25) |
        @as(u32, gen);
}

fn stampState(stamp: u32) SlotState {
    const raw: u3 = @intCast((stamp >> 29) & 0x7);
    return switch (raw) {
        0 => .free,
        1 => .reserved,
        2 => .public_live,
        3 => .revoked,
        4 => .reclaiming,
        else => .retired,
    };
}

fn stampGen(stamp: u32) u25 {
    return @intCast(stamp & 0x1FF_FFFF);
}

pub const ModelAct = union(enum) {
    create_instance: u8,
    drop_instance: u8,
    put_owned: u8,
    reserve: u8,
    put_borrowed: u8,
    commit_reserved: SlotAddr,
    cancel_reserved: SlotAddr,
    pin: SlotAddr,
    unpin: SlotAddr,
    release: SlotAddr,
    revoke_borrowed: SlotAddr,
    take_owned: SlotAddr,
    retain: SlotAddr,
    finish_reclaim: SlotAddr,
    probe_stale_reserved,
};

pub fn HandleTableModel(comptime Cfg: type) type {
    comptime {
        std.debug.assert(Cfg.slots_per_page >= 1 and Cfg.slots_per_page <= 8);
        std.debug.assert(Cfg.max_pages >= 2 and Cfg.max_pages <= 8);
        std.debug.assert(Cfg.max_routes >= 1 and Cfg.max_routes <= 8);
        std.debug.assert(Cfg.max_instances >= 1 and Cfg.max_instances <= 4);
        std.debug.assert(Cfg.max_gen >= 2 and Cfg.max_gen <= 8);
    }

    return struct {
        const Self = @This();
        pub const max_gen: u25 = Cfg.max_gen;
        pub const max_pins: u32 = Cfg.max_pins;
        pub const slots_per_page: usize = Cfg.slots_per_page;
        pub const max_pages: usize = Cfg.max_pages;
        pub const max_routes: usize = Cfg.max_routes;
        pub const max_instances: usize = Cfg.max_instances;
        pub const max_history: usize = Cfg.max_history;

        pub const Slot = struct {
            state: SlotState = .free,
            generation: u25 = 1,
            active_pins: u32 = 0,
            borrowed: bool = false,
            has_backend_ref: bool = false,
            next_free: ?SlotAddr = null,
        };

        pub const Page = struct {
            allocated: bool = false,
            page_id: u16 = 0,
            slots: [slots_per_page]Slot = @splat(.{}),
        };

        pub const PageMeta = struct {
            route_plus_one: u32 = 0,
            stamps: [slots_per_page]u32 = @splat(0),
        };

        pub const RouteMeta = struct {
            epoch: u64 = 0,
            state: RouteState = .free,
            instance_id: i32 = 0,
            engine_generation: u64 = 0,
            shard_active: bool = false,
        };

        pub const Shard = struct {
            active: bool = false,
            instance_id: i32 = 0,
            engine_generation: u64 = 0,
            route_id: u16 = 0,
            free_head: ?SlotAddr = null,
            free_tail: ?SlotAddr = null,
            live_count: usize = 0,
            pages_used: [max_pages]bool = @splat(false),
        };

        pub const IssuedRecord = struct {
            raw: u64 = 0,
            instance_idx: u8 = 0,
            engine_generation: u64 = 0,
            active: bool = false,
        };

        pub const Coverage = struct {
            saw_free: bool = false,
            saw_reserved: bool = false,
            saw_public_live: bool = false,
            saw_revoked: bool = false,
            saw_reclaiming: bool = false,
            saw_retired: bool = false,
            saw_page_overflow: bool = false,
            saw_pinned_revoke_defer: bool = false,
            saw_borrowed_retain: bool = false,
            saw_stale_reserved_probe: bool = false,
            saw_same_id_recreate: bool = false,
            saw_full_page_retired_skip: bool = false,
        };

        const Snapshot = struct {
            page_metas: [max_pages]PageMeta,
            pages: [max_pages]Page,
            route_metas: [max_routes]RouteMeta,
            shards: [max_routes]Shard,
            instance_routes: [max_instances]?u16,
            instance_next_eng_gen: [max_instances]u64,
            free_page_ids: [max_pages]u16,
            free_page_count: usize,
            next_fresh_page_id: usize,
            free_route_ids: [max_routes]u16,
            free_route_count: usize,
            next_fresh_route_id: usize,
            backend_live_refs: usize,
            caller_taken_refs: usize,
            last_issued_gen: [max_pages][slots_per_page]u25,
            pinned_gen: [max_pages][slots_per_page]u25,
            stale_reserved_handle: ?u64,
            issued_len: usize,
            issued: [max_history]IssuedRecord,
            recreates_left: u8,
            ops_left: u16,
            ever_worked: bool,
            violation: ?anyerror,
        };

        page_metas: [max_pages]PageMeta = @splat(.{}),
        pages: [max_pages]Page = @splat(.{}),
        route_metas: [max_routes]RouteMeta = @splat(.{}),
        shards: [max_routes]Shard = @splat(.{}),
        instance_routes: [max_instances]?u16 = @splat(null),
        instance_next_eng_gen: [max_instances]u64 = @splat(1),
        free_page_ids: [max_pages]u16 = @splat(0),
        free_page_count: usize = 0,
        next_fresh_page_id: usize = 0,
        free_route_ids: [max_routes]u16 = @splat(0),
        free_route_count: usize = 0,
        next_fresh_route_id: usize = 0,
        backend_live_refs: usize = 0,
        caller_taken_refs: usize = 0,
        last_issued_gen: [max_pages][slots_per_page]u25 = @splat(@splat(0)),
        pinned_gen: [max_pages][slots_per_page]u25 = @splat(@splat(0)),
        stale_reserved_handle: ?u64 = null,
        issued: [max_history]IssuedRecord = @splat(.{}),
        issued_len: usize = 0,
        recreates_left: u8 = Cfg.default_recreates,
        ops_left: u16 = Cfg.default_ops,
        ever_worked: bool = false,
        violation: ?anyerror = null,
        cov: Coverage = .{},
        acts_buf: [64]ModelAct = undefined,
        stack: [Cfg.max_depth]Snapshot = undefined,
        sp: usize = 0,

        fn capture(self: *const Self) Snapshot {
            return .{
                .page_metas = self.page_metas,
                .pages = self.pages,
                .route_metas = self.route_metas,
                .shards = self.shards,
                .instance_routes = self.instance_routes,
                .instance_next_eng_gen = self.instance_next_eng_gen,
                .free_page_ids = self.free_page_ids,
                .free_page_count = self.free_page_count,
                .next_fresh_page_id = self.next_fresh_page_id,
                .free_route_ids = self.free_route_ids,
                .free_route_count = self.free_route_count,
                .next_fresh_route_id = self.next_fresh_route_id,
                .backend_live_refs = self.backend_live_refs,
                .caller_taken_refs = self.caller_taken_refs,
                .last_issued_gen = self.last_issued_gen,
                .pinned_gen = self.pinned_gen,
                .stale_reserved_handle = self.stale_reserved_handle,
                .issued_len = self.issued_len,
                .issued = self.issued,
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
            self.shards = s.shards;
            self.instance_routes = s.instance_routes;
            self.instance_next_eng_gen = s.instance_next_eng_gen;
            self.free_page_ids = s.free_page_ids;
            self.free_page_count = s.free_page_count;
            self.next_fresh_page_id = s.next_fresh_page_id;
            self.free_route_ids = s.free_route_ids;
            self.free_route_count = s.free_route_count;
            self.next_fresh_route_id = s.next_fresh_route_id;
            self.backend_live_refs = s.backend_live_refs;
            self.caller_taken_refs = s.caller_taken_refs;
            self.last_issued_gen = s.last_issued_gen;
            self.pinned_gen = s.pinned_gen;
            self.stale_reserved_handle = s.stale_reserved_handle;
            self.issued_len = s.issued_len;
            self.issued = s.issued;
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

        pub fn undo(self: *Self, act: ModelAct) void {
            _ = act;
            self.sp -= 1;
            self.restore(self.stack[self.sp]);
        }

        fn hashSlotAddrOpt(h: *std.hash.Wyhash, addr: ?SlotAddr) void {
            if (addr) |a| {
                h.update(&.{1});
                h.update(std.mem.asBytes(&a.page_id));
                h.update(&.{a.offset});
            } else {
                h.update(&.{0});
            }
        }

        pub fn key(self: *const Self) u64 {
            var h = std.hash.Wyhash.init(0x9E37_79B9_7F4A_7C15);
            for (0..max_routes) |r| {
                const rm = self.route_metas[r];
                const rm_state: u8 = @backingInt(rm.state);
                h.update(&.{rm_state});
                h.update(std.mem.asBytes(&rm.instance_id));
                h.update(std.mem.asBytes(&rm.engine_generation));
                const parity: u8 = @intCast(rm.epoch & 1);
                h.update(&.{parity});
                h.update(&.{@intFromBool(rm.shard_active)});

                const sh = self.shards[r];
                h.update(&.{@intFromBool(sh.active)});
                h.update(std.mem.asBytes(&sh.live_count));
                hashSlotAddrOpt(&h, sh.free_head);
                hashSlotAddrOpt(&h, sh.free_tail);
                for (sh.pages_used) |used| h.update(&.{@intFromBool(used)});
            }
            for (0..max_pages) |p| {
                h.update(std.mem.asBytes(&self.page_metas[p].route_plus_one));
                h.update(std.mem.asBytes(&self.page_metas[p].stamps));
                h.update(&.{@intFromBool(self.pages[p].allocated)});
                if (self.pages[p].allocated) {
                    for (0..slots_per_page) |o| {
                        const sl = self.pages[p].slots[o];
                        h.update(&.{@backingInt(sl.state)});
                        h.update(std.mem.asBytes(&sl.generation));
                        h.update(std.mem.asBytes(&sl.active_pins));
                        h.update(&.{@intFromBool(sl.borrowed)});
                        h.update(&.{@intFromBool(sl.has_backend_ref)});
                        hashSlotAddrOpt(&h, sl.next_free);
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
            h.update(std.mem.asBytes(&self.backend_live_refs));
            h.update(std.mem.asBytes(&self.recreates_left));
            h.update(&.{@intFromBool(self.stale_reserved_handle != null)});
            if (Cfg.bounded_ops_in_key) {
                h.update(std.mem.asBytes(&self.ops_left));
            }
            return h.final();
        }

        fn recordIssued(self: *Self, raw: u64, inst_idx: u8, eng_gen: u64) void {
            const dec = decodeHandle(raw, max_pages) orelse {
                self.violation = error.InvalidIssuedHandle;
                return;
            };
            const prev_gen = self.last_issued_gen[dec.page_id][dec.offset];
            if (prev_gen != 0 and dec.generation <= prev_gen) {
                self.violation = error.HandleAliased;
                return;
            }
            for (self.issued[0..self.issued_len]) |rec| {
                if (rec.raw == raw) {
                    self.violation = error.HandleAliased;
                    return;
                }
            }
            self.last_issued_gen[dec.page_id][dec.offset] = @intCast(dec.generation);
            if (self.issued_len < max_history) {
                self.issued[self.issued_len] = .{
                    .raw = raw,
                    .instance_idx = inst_idx,
                    .engine_generation = eng_gen,
                    .active = true,
                };
                self.issued_len += 1;
            }
        }

        fn deactivateIssued(self: *Self, page_id: u16, offset: u6, gen: u25) void {
            for (self.issued[0..self.issued_len]) |*rec| {
                if (!rec.active) continue;
                const dec = decodeHandle(rec.raw, max_pages) orelse continue;
                if (dec.page_id == page_id and dec.offset == offset and dec.generation == gen) {
                    rec.active = false;
                }
            }
        }

        pub fn resolveMetadata(self: *const Self, raw: u64) ?ResolvedMeta {
            const h = decodeHandle(raw, max_pages) orelse return null;
            const pm = &self.page_metas[h.page_id];
            const wanted = packStamp(.public_live, h.borrowed, h.generation);
            if (pm.stamps[h.offset] != wanted) return null;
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
                .page_id = h.page_id,
                .offset = h.offset,
                .generation = h.generation,
                .borrowed = h.borrowed,
            };
        }

        pub fn get(self: *const Self, raw: u64) ?Entry {
            const h = decodeHandle(raw, max_pages) orelse return null;
            const meta = self.resolveMetadata(raw) orelse return null;
            if (!self.pages[h.page_id].allocated) return null;
            const slot = &self.pages[h.page_id].slots[h.offset];
            if (slot.state != .public_live or slot.borrowed != h.borrowed or slot.generation != h.generation) return null;
            return .{
                .instance_id = meta.instance_id,
                .borrowed = slot.borrowed,
                .reserved = false,
            };
        }

        pub fn isReserved(self: *const Self, raw: u64) bool {
            const h = decodeHandle(raw, max_pages) orelse return false;
            if (h.borrowed) return false;
            const pm = &self.page_metas[h.page_id];
            if (pm.stamps[h.offset] != packStamp(.reserved, false, h.generation)) return false;
            const r_plus_1 = pm.route_plus_one;
            if (r_plus_1 == 0 or r_plus_1 - 1 >= max_routes) return false;
            return self.route_metas[r_plus_1 - 1].state == .open;
        }

        fn acquirePageId(self: *Self) ?u16 {
            if (self.free_page_count > 0) {
                self.free_page_count -= 1;
                return self.free_page_ids[self.free_page_count];
            }
            if (self.next_fresh_page_id >= max_pages) return null;
            const id: u16 = @intCast(self.next_fresh_page_id);
            self.next_fresh_page_id += 1;
            return id;
        }

        fn releasePageId(self: *Self, page_id: u16) void {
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

        fn popFreeSlot(self: *Self, route_id: u16) ?SlotAddr {
            const sh = &self.shards[route_id];
            const addr = sh.free_head orelse return null;
            if (!self.pages[addr.page_id].allocated) return null;
            const next = self.pages[addr.page_id].slots[addr.offset].next_free;
            sh.free_head = next;
            if (next == null) sh.free_tail = null;
            self.pages[addr.page_id].slots[addr.offset].next_free = null;
            return addr;
        }

        fn pushFreeSlotTail(self: *Self, route_id: u16, addr: SlotAddr) void {
            if (!self.pages[addr.page_id].allocated) return;
            self.pages[addr.page_id].slots[addr.offset].next_free = null;
            const sh = &self.shards[route_id];
            if (sh.free_tail) |tail| {
                self.pages[tail.page_id].slots[tail.offset].next_free = addr;
                sh.free_tail = addr;
            } else {
                sh.free_head = addr;
                sh.free_tail = addr;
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
            const sh = &self.shards[route_id];
            sh.pages_used[page_id] = true;

            var page_count: usize = 0;
            for (sh.pages_used) |used| {
                if (used) page_count += 1;
            }
            if (page_count >= 2) self.cov.saw_page_overflow = true;

            for (0..slots_per_page) |i| {
                const old = meta.stamps[i];
                if (stampState(old) == .retired) {
                    self.pages[page_id].slots[i] = .{
                        .state = .retired,
                        .generation = max_gen,
                        .active_pins = 0,
                        .borrowed = false,
                        .has_backend_ref = false,
                        .next_free = null,
                    };
                    self.cov.saw_retired = true;
                    continue;
                }
                const stored = stampGen(old);
                const next_gen: u25 = if (stored == 0) 1 else stored;
                self.pages[page_id].slots[i] = .{
                    .state = .free,
                    .generation = next_gen,
                    .active_pins = 0,
                    .borrowed = false,
                    .has_backend_ref = false,
                    .next_free = null,
                };
                meta.stamps[i] = packStamp(.free, false, next_gen);
                self.cov.saw_free = true;
                self.pushFreeSlotTail(route_id, .{ .page_id = page_id, .offset = @intCast(i) });
            }
            return true;
        }

        fn allocSlot(self: *Self, route_id: u16) ?SlotAddr {
            if (self.popFreeSlot(route_id)) |addr| return addr;
            if (!self.allocPage(route_id)) return null;
            return self.popFreeSlot(route_id);
        }

        fn finishReclaimSlot(self: *Self, route_id: u16, addr: SlotAddr) void {
            const sh = &self.shards[route_id];
            const slot = &self.pages[addr.page_id].slots[addr.offset];
            if (sh.live_count > 0) sh.live_count -= 1;
            self.deactivateIssued(addr.page_id, addr.offset, slot.generation);
            if (slot.generation >= max_gen) {
                slot.state = .retired;
                slot.generation = max_gen;
                slot.borrowed = false;
                slot.active_pins = 0;
                slot.has_backend_ref = false;
                slot.next_free = null;
                self.page_metas[addr.page_id].stamps[addr.offset] = packStamp(.retired, false, max_gen);
                self.cov.saw_retired = true;
                return;
            }
            slot.generation += 1;
            slot.state = .free;
            slot.borrowed = false;
            slot.active_pins = 0;
            slot.has_backend_ref = false;
            slot.next_free = null;
            self.page_metas[addr.page_id].stamps[addr.offset] = packStamp(.free, false, slot.generation);
            self.cov.saw_free = true;
            self.pushFreeSlotTail(route_id, addr);
        }

        pub fn noteCreated(self: *Self, inst_idx: u8) bool {
            if (self.instance_routes[inst_idx] != null) return false;
            const route_id = self.acquireRouteId() orelse return false;
            const eng_gen = self.instance_next_eng_gen[inst_idx];
            if (eng_gen > 1) self.cov.saw_same_id_recreate = true;
            self.instance_next_eng_gen[inst_idx] += 1;

            self.shards[route_id] = .{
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
            rm.shard_active = true;
            rm.state = .open;
            rm.epoch += 1;
            return true;
        }

        pub fn dropInstance(self: *Self, inst_idx: u8) void {
            const route_id = self.instance_routes[inst_idx] orelse return;
            self.instance_routes[inst_idx] = null;

            const rm = &self.route_metas[route_id];
            rm.epoch += 1;
            rm.state = .closing;
            rm.shard_active = false;

            const sh = &self.shards[route_id];
            for (0..max_pages) |p| {
                if (!sh.pages_used[p]) continue;
                const meta = &self.page_metas[p];
                for (0..slots_per_page) |i| {
                    const slot = &self.pages[p].slots[i];
                    const prev_state = slot.state;
                    if (prev_state == .retired) {
                        meta.stamps[i] = packStamp(.retired, false, max_gen);
                        self.cov.saw_retired = true;
                        continue;
                    }
                    if (prev_state == .reserved) {
                        self.stale_reserved_handle = packHandle(@intCast(p), @intCast(i), slot.generation, false);
                    }
                    if (prev_state != .free) {
                        self.deactivateIssued(@intCast(p), @intCast(i), slot.generation);
                    }
                    const next_gen_stamp: u32 = switch (prev_state) {
                        .free => packStamp(.free, false, slot.generation),
                        .reserved, .public_live, .revoked, .reclaiming => blk: {
                            if (slot.generation >= max_gen) {
                                slot.state = .retired;
                                self.cov.saw_retired = true;
                                break :blk packStamp(.retired, false, max_gen);
                            }
                            break :blk packStamp(.free, false, slot.generation + 1);
                        },
                        .retired => packStamp(.retired, false, max_gen),
                    };
                    const should_free_backend = (prev_state == .public_live or prev_state == .revoked) and !slot.borrowed and slot.has_backend_ref;
                    slot.state = .reclaiming;
                    meta.stamps[i] = next_gen_stamp;
                    if (should_free_backend) {
                        slot.has_backend_ref = false;
                        self.backend_live_refs -= 1;
                    }
                }
            }

            for (0..max_pages) |p| {
                if (!sh.pages_used[p]) continue;
                var has_usable_slot = false;
                for (0..slots_per_page) |i| {
                    if (stampState(self.page_metas[p].stamps[i]) != .retired) {
                        has_usable_slot = true;
                        break;
                    }
                }
                self.page_metas[p].route_plus_one = 0;
                self.pages[p].allocated = false;
                sh.pages_used[p] = false;
                if (has_usable_slot) {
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
            sh.* = .{};
        }

        pub fn putOwned(self: *Self, inst_idx: u8) ?u64 {
            const route_id = self.instance_routes[inst_idx] orelse return null;
            const addr = self.allocSlot(route_id) orelse return null;
            const slot = &self.pages[addr.page_id].slots[addr.offset];
            slot.borrowed = false;
            slot.active_pins = 0;
            slot.state = .public_live;
            slot.has_backend_ref = true;
            self.shards[route_id].live_count += 1;
            self.backend_live_refs += 1;
            self.page_metas[addr.page_id].stamps[addr.offset] = packStamp(.public_live, false, slot.generation);
            self.cov.saw_public_live = true;
            self.ever_worked = true;
            const raw = packHandle(addr.page_id, addr.offset, slot.generation, false);
            self.recordIssued(raw, inst_idx, self.shards[route_id].engine_generation);
            return raw;
        }

        pub fn reserveHandle(self: *Self, inst_idx: u8) ?u64 {
            const route_id = self.instance_routes[inst_idx] orelse return null;
            const addr = self.allocSlot(route_id) orelse return null;
            const slot = &self.pages[addr.page_id].slots[addr.offset];
            slot.borrowed = false;
            slot.active_pins = 0;
            slot.state = .reserved;
            slot.has_backend_ref = false;
            self.shards[route_id].live_count += 1;
            self.page_metas[addr.page_id].stamps[addr.offset] = packStamp(.reserved, false, slot.generation);
            self.cov.saw_reserved = true;
            self.ever_worked = true;
            const raw = packHandle(addr.page_id, addr.offset, slot.generation, false);
            self.recordIssued(raw, inst_idx, self.shards[route_id].engine_generation);
            return raw;
        }

        pub fn commitReserved(self: *Self, raw: u64) error{InvalidReservation}!void {
            const h = decodeHandle(raw, max_pages) orelse return error.InvalidReservation;
            if (h.borrowed) return error.InvalidReservation;
            const pm = &self.page_metas[h.page_id];
            if (pm.stamps[h.offset] != packStamp(.reserved, false, h.generation)) return error.InvalidReservation;
            const r_plus_1 = pm.route_plus_one;
            if (r_plus_1 == 0 or r_plus_1 - 1 >= max_routes) return error.InvalidReservation;
            const route_id: u16 = @intCast(r_plus_1 - 1);
            if (self.route_metas[route_id].state != .open) return error.InvalidReservation;
            if (!self.pages[h.page_id].allocated) return error.InvalidReservation;
            const slot = &self.pages[h.page_id].slots[h.offset];
            if (slot.state != .reserved or slot.generation != h.generation) return error.InvalidReservation;
            slot.state = .public_live;
            slot.has_backend_ref = true;
            self.backend_live_refs += 1;
            pm.stamps[h.offset] = packStamp(.public_live, false, h.generation);
            self.cov.saw_public_live = true;
        }

        pub fn cancelReserved(self: *Self, raw: u64) void {
            const h = decodeHandle(raw, max_pages) orelse return;
            if (h.borrowed) return;
            const pm = &self.page_metas[h.page_id];
            if (pm.stamps[h.offset] != packStamp(.reserved, false, h.generation)) return;
            const r_plus_1 = pm.route_plus_one;
            if (r_plus_1 == 0 or r_plus_1 - 1 >= max_routes) return;
            const route_id: u16 = @intCast(r_plus_1 - 1);
            if (self.route_metas[route_id].state != .open or !self.shards[route_id].active) return;
            if (!self.pages[h.page_id].allocated) return;
            const slot = &self.pages[h.page_id].slots[h.offset];
            if (slot.state != .reserved or slot.generation != h.generation) return;
            self.stale_reserved_handle = raw;
            self.finishReclaimSlot(route_id, .{ .page_id = h.page_id, .offset = h.offset });
        }

        pub fn putBorrowed(self: *Self, inst_idx: u8) ?u64 {
            const route_id = self.instance_routes[inst_idx] orelse return null;
            const addr = self.allocSlot(route_id) orelse return null;
            const slot = &self.pages[addr.page_id].slots[addr.offset];
            slot.borrowed = true;
            slot.active_pins = 0;
            slot.state = .public_live;
            slot.has_backend_ref = false;
            self.shards[route_id].live_count += 1;
            self.page_metas[addr.page_id].stamps[addr.offset] = packStamp(.public_live, true, slot.generation);
            self.cov.saw_public_live = true;
            self.ever_worked = true;
            const raw = packHandle(addr.page_id, addr.offset, slot.generation, true);
            self.recordIssued(raw, inst_idx, self.shards[route_id].engine_generation);
            return raw;
        }

        pub fn pin(self: *Self, raw: u64) bool {
            const h = decodeHandle(raw, max_pages) orelse return false;
            const meta = self.resolveMetadata(raw) orelse return false;
            _ = meta;
            if (!self.pages[h.page_id].allocated) return false;
            const slot = &self.pages[h.page_id].slots[h.offset];
            if (slot.state != .public_live or slot.generation != h.generation or slot.borrowed != h.borrowed) return false;
            if (slot.active_pins >= max_pins) return false;
            if (slot.active_pins == 0) {
                self.pinned_gen[h.page_id][h.offset] = slot.generation;
            }
            slot.active_pins += 1;
            return true;
        }

        pub fn unpin(self: *Self, addr: SlotAddr) bool {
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
                    if (!slot.borrowed) {
                        slot.state = .reclaiming;
                        self.page_metas[addr.page_id].stamps[addr.offset] = packStamp(.reclaiming, false, slot.generation);
                        self.cov.saw_reclaiming = true;
                        if (slot.has_backend_ref) {
                            slot.has_backend_ref = false;
                            self.backend_live_refs -= 1;
                        }
                    } else {
                        self.finishReclaimSlot(route_id, addr);
                    }
                }
            }
            return true;
        }

        pub fn release(self: *Self, raw: u64) bool {
            const h = decodeHandle(raw, max_pages) orelse return false;
            if (h.borrowed) return false;
            const meta = self.resolveMetadata(raw) orelse return false;
            if (!self.pages[h.page_id].allocated) return false;
            const slot = &self.pages[h.page_id].slots[h.offset];
            if (slot.state != .public_live or slot.borrowed or slot.generation != h.generation) return false;
            self.deactivateIssued(h.page_id, h.offset, h.generation);
            if (slot.active_pins > 0) {
                slot.state = .revoked;
                self.page_metas[h.page_id].stamps[h.offset] = packStamp(.revoked, false, h.generation);
                self.cov.saw_revoked = true;
                self.cov.saw_pinned_revoke_defer = true;
                return true;
            }
            slot.state = .reclaiming;
            self.page_metas[h.page_id].stamps[h.offset] = packStamp(.reclaiming, false, h.generation);
            self.cov.saw_reclaiming = true;
            if (slot.has_backend_ref) {
                slot.has_backend_ref = false;
                self.backend_live_refs -= 1;
            }
            _ = meta;
            return true;
        }

        pub fn revokeBorrowed(self: *Self, raw: u64) bool {
            const h = decodeHandle(raw, max_pages) orelse return false;
            if (!h.borrowed) return false;
            const meta = self.resolveMetadata(raw) orelse return false;
            if (!self.pages[h.page_id].allocated) return false;
            const slot = &self.pages[h.page_id].slots[h.offset];
            if (slot.state != .public_live or !slot.borrowed or slot.generation != h.generation) return false;
            self.deactivateIssued(h.page_id, h.offset, h.generation);
            if (slot.active_pins > 0) {
                slot.state = .revoked;
                self.page_metas[h.page_id].stamps[h.offset] = packStamp(.revoked, true, h.generation);
                self.cov.saw_revoked = true;
                self.cov.saw_pinned_revoke_defer = true;
                return true;
            }
            self.finishReclaimSlot(meta.route_id, .{ .page_id = h.page_id, .offset = h.offset });
            return true;
        }

        pub fn takeOwned(self: *Self, raw: u64, free_immediately: bool) bool {
            const h = decodeHandle(raw, max_pages) orelse return false;
            if (h.borrowed) return false;
            const meta = self.resolveMetadata(raw) orelse return false;
            if (!self.pages[h.page_id].allocated) return false;
            const slot = &self.pages[h.page_id].slots[h.offset];
            if (slot.state != .public_live or slot.borrowed or slot.generation != h.generation) return false;
            self.deactivateIssued(h.page_id, h.offset, h.generation);
            if (slot.active_pins > 0) {
                slot.state = .revoked;
                self.page_metas[h.page_id].stamps[h.offset] = packStamp(.revoked, false, h.generation);
                self.cov.saw_revoked = true;
                self.cov.saw_pinned_revoke_defer = true;
                if (!free_immediately) self.caller_taken_refs += 1;
                return true;
            }
            if (slot.has_backend_ref) {
                slot.has_backend_ref = false;
                self.backend_live_refs -= 1;
                if (!free_immediately) self.caller_taken_refs += 1;
            }
            self.finishReclaimSlot(meta.route_id, .{ .page_id = h.page_id, .offset = h.offset });
            return true;
        }

        pub fn retain(self: *Self, raw: u64) ?u64 {
            const h = decodeHandle(raw, max_pages) orelse return null;
            const meta = self.resolveMetadata(raw) orelse return null;
            if (!self.pages[h.page_id].allocated) return null;
            const slot = &self.pages[h.page_id].slots[h.offset];
            if (slot.state != .public_live or slot.borrowed != h.borrowed or slot.generation != h.generation) return null;
            const was_borrowed = slot.borrowed;
            const new_raw = self.putOwned(@intCast(meta.instance_id)) orelse return null;
            if (was_borrowed) self.cov.saw_borrowed_retain = true;
            return new_raw;
        }

        pub fn freeTaken(self: *Self) void {
            if (self.caller_taken_refs > 0) self.caller_taken_refs -= 1;
        }

        fn routeActivePins(self: *const Self, route_id: u16) u32 {
            var total: u32 = 0;
            const sh = &self.shards[route_id];
            if (!sh.active) return 0;
            for (0..max_pages) |p| {
                if (!sh.pages_used[p] or !self.pages[p].allocated) continue;
                for (self.pages[p].slots) |sl| total += sl.active_pins;
            }
            return total;
        }

        fn totalActivePins(self: *const Self) u32 {
            var total: u32 = 0;
            for (0..max_routes) |r| total += self.routeActivePins(@intCast(r));
            return total;
        }

        fn totalLiveSlots(self: *const Self) usize {
            var total: usize = 0;
            for (self.shards) |sh| {
                if (sh.active) total += sh.live_count;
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

        pub fn enabled(self: *Self) []const ModelAct {
            var n: usize = 0;
            if (self.ops_left == 0) return self.acts_buf[0..0];

            // Priority 1: complete any transient .reclaiming slots so the model exercises both in-reclaim visibility checks and reclamation completion.
            for (0..max_pages) |p| {
                if (!self.pages[p].allocated) continue;
                for (0..slots_per_page) |o| {
                    if (self.pages[p].slots[o].state == .reclaiming) {
                        self.acts_buf[n] = .{ .finish_reclaim = .{ .page_id = @intCast(p), .offset = @intCast(o) } };
                        n += 1;
                    }
                }
            }

            if (self.stale_reserved_handle != null) {
                self.acts_buf[n] = .probe_stale_reserved;
                n += 1;
            }

            for (0..max_instances) |inst| {
                const idx: u8 = @intCast(inst);
                if (self.instance_routes[inst] == null) {
                    if (self.recreates_left > 0) {
                        self.acts_buf[n] = .{ .create_instance = idx };
                        n += 1;
                    }
                } else {
                    const route_id = self.instance_routes[inst].?;
                    if (self.routeActivePins(route_id) == 0) {
                        self.acts_buf[n] = .{ .drop_instance = idx };
                        n += 1;
                    }
                    self.acts_buf[n] = .{ .put_owned = idx };
                    n += 1;
                    self.acts_buf[n] = .{ .reserve = idx };
                    n += 1;
                    self.acts_buf[n] = .{ .put_borrowed = idx };
                    n += 1;
                }
            }

            for (0..max_pages) |p| {
                if (!self.pages[p].allocated) continue;
                for (0..slots_per_page) |o| {
                    const sl = self.pages[p].slots[o];
                    const addr: SlotAddr = .{ .page_id = @intCast(p), .offset = @intCast(o) };
                    switch (sl.state) {
                        .reserved => {
                            self.acts_buf[n] = .{ .commit_reserved = addr };
                            n += 1;
                            self.acts_buf[n] = .{ .cancel_reserved = addr };
                            n += 1;
                        },
                        .public_live => {
                            if (sl.active_pins < max_pins) {
                                self.acts_buf[n] = .{ .pin = addr };
                                n += 1;
                            }
                            if (sl.active_pins > 0) {
                                self.acts_buf[n] = .{ .unpin = addr };
                                n += 1;
                            }
                            if (sl.borrowed) {
                                self.acts_buf[n] = .{ .revoke_borrowed = addr };
                                n += 1;
                            } else {
                                self.acts_buf[n] = .{ .release = addr };
                                n += 1;
                                self.acts_buf[n] = .{ .take_owned = addr };
                                n += 1;
                            }
                            self.acts_buf[n] = .{ .retain = addr };
                            n += 1;
                        },
                        .revoked => {
                            if (sl.active_pins > 0) {
                                self.acts_buf[n] = .{ .unpin = addr };
                                n += 1;
                            }
                        },
                        .free, .reclaiming, .retired => {},
                    }
                }
            }

            return self.acts_buf[0..n];
        }

        pub fn step(self: *Self, act: ModelAct) !void {
            self.pushUndo();
            if (self.ops_left > 0) self.ops_left -= 1;

            switch (act) {
                .create_instance => |inst| {
                    if (self.recreates_left > 0) self.recreates_left -= 1;
                    _ = self.noteCreated(inst);
                },
                .drop_instance => |inst| {
                    self.dropInstance(inst);
                },
                .put_owned => |inst| {
                    _ = self.putOwned(inst);
                },
                .reserve => |inst| {
                    _ = self.reserveHandle(inst);
                },
                .put_borrowed => |inst| {
                    _ = self.putBorrowed(inst);
                },
                .commit_reserved => |addr| {
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    const raw = packHandle(addr.page_id, addr.offset, sl.generation, false);
                    try self.commitReserved(raw);
                },
                .cancel_reserved => |addr| {
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    const raw = packHandle(addr.page_id, addr.offset, sl.generation, false);
                    self.cancelReserved(raw);
                },
                .pin => |addr| {
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    const raw = packHandle(addr.page_id, addr.offset, sl.generation, sl.borrowed);
                    _ = self.pin(raw);
                },
                .unpin => |addr| {
                    _ = self.unpin(addr);
                },
                .release => |addr| {
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    const raw = packHandle(addr.page_id, addr.offset, sl.generation, false);
                    _ = self.release(raw);
                },
                .revoke_borrowed => |addr| {
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    const raw = packHandle(addr.page_id, addr.offset, sl.generation, true);
                    _ = self.revokeBorrowed(raw);
                },
                .take_owned => |addr| {
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    const raw = packHandle(addr.page_id, addr.offset, sl.generation, false);
                    _ = self.takeOwned(raw, true);
                },
                .retain => |addr| {
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    const raw = packHandle(addr.page_id, addr.offset, sl.generation, sl.borrowed);
                    _ = self.retain(raw);
                },
                .finish_reclaim => |addr| {
                    const r_plus_1 = self.page_metas[addr.page_id].route_plus_one;
                    const route_id: u16 = @intCast(r_plus_1 - 1);
                    self.finishReclaimSlot(route_id, addr);
                },
                .probe_stale_reserved => {
                    if (self.stale_reserved_handle) |stale| {
                        self.cov.saw_stale_reserved_probe = true;
                        const before = self.capture();
                        if (self.commitReserved(stale)) {
                            self.violation = error.StaleReservationCommitted;
                        } else |_| {}
                        self.cancelReserved(stale);
                        const after = self.capture();
                        if (!std.mem.eql(u8, std.mem.asBytes(&before.backend_live_refs), std.mem.asBytes(&after.backend_live_refs)) or
                            !std.mem.eql(u8, std.mem.asBytes(&before.page_metas), std.mem.asBytes(&after.page_metas)))
                        {
                            self.violation = error.StaleReservationMutatedState;
                        }
                        self.stale_reserved_handle = null;
                    }
                },
            }
        }

        pub fn safetyOk(self: *Self) !void {
            if (self.violation) |err| return err;

            // Property (a): Only .public_live slots on open routes with matching generation and borrowed bit are visible to lookup; .free, .reserved, .revoked, .reclaiming, and .retired slots are never visible.
            for (0..max_pages) |p| {
                for (0..slots_per_page) |o| {
                    var g: u25 = 1;
                    while (g <= max_gen) : (g += 1) {
                        inline for ([_]bool{ false, true }) |b| {
                            const h = packHandle(@intCast(p), @intCast(o), g, b);
                            const meta = self.resolveMetadata(h);
                            const entry = self.get(h);
                            const expected_visible = blk: {
                                if (!self.pages[p].allocated) break :blk false;
                                const sl = self.pages[p].slots[o];
                                if (sl.state != .public_live or sl.generation != g or sl.borrowed != b) break :blk false;
                                const rp1 = self.page_metas[p].route_plus_one;
                                if (rp1 == 0 or rp1 - 1 >= max_routes) break :blk false;
                                const rm = self.route_metas[rp1 - 1];
                                break :blk rm.state == .open and (rm.epoch & 1) == 0;
                            };
                            if (expected_visible) {
                                if (meta == null or entry == null) return error.SafetyViolation;
                                const rp1 = self.page_metas[p].route_plus_one;
                                const rm = self.route_metas[rp1 - 1];
                                if (meta.?.instance_id != rm.instance_id or entry.?.instance_id != rm.instance_id) return error.SafetyViolation;
                                if (meta.?.engine_generation != rm.engine_generation) return error.SafetyViolation;
                            } else {
                                if (meta != null or entry != null) return error.SafetyViolation;
                            }
                        }
                    }
                }
            }

            // Property (d): Historical deactivated handles must never become visible or alias live handles.
            for (self.issued[0..self.issued_len]) |rec| {
                if (!rec.active) {
                    if (self.resolveMetadata(rec.raw) != null or self.get(rec.raw) != null) {
                        return error.SafetyViolation;
                    }
                    if (self.isReserved(rec.raw)) return error.SafetyViolation;
                }
            }

            // Property (b) and Property (c): Pin lifetime conservation, backend refcount conservation, and shard/page invariants.
            var counted_backend_refs: usize = 0;
            for (0..max_pages) |p| {
                if (!self.pages[p].allocated) {
                    if (self.page_metas[p].route_plus_one != 0) return error.SafetyViolation;
                    continue;
                }
                const rp1 = self.page_metas[p].route_plus_one;
                if (rp1 == 0 or rp1 - 1 >= max_routes) return error.SafetyViolation;
                const route_id: u16 = @intCast(rp1 - 1);
                if (!self.shards[route_id].active or !self.shards[route_id].pages_used[p]) return error.SafetyViolation;

                for (0..slots_per_page) |o| {
                    const sl = self.pages[p].slots[o];
                    const stamp = self.page_metas[p].stamps[o];
                    if (stamp != packStamp(sl.state, sl.borrowed, sl.generation)) return error.SafetyViolation;

                    // Property (b): Any slot with active_pins > 0 must remain .public_live or .revoked with its pinned generation intact.
                    if (sl.active_pins > 0) {
                        if (sl.state != .public_live and sl.state != .revoked) return error.SafetyViolation;
                        if (self.pinned_gen[p][o] != sl.generation) return error.SafetyViolation;
                    }

                    // Property (c): Owned .public_live and .revoked slots hold exactly 1 backend ref; all other slots hold 0.
                    const expected_ref = (sl.state == .public_live or sl.state == .revoked) and !sl.borrowed;
                    if (sl.has_backend_ref != expected_ref) return error.SafetyViolation;
                    if (sl.has_backend_ref) counted_backend_refs += 1;

                    // Property (d): Generation monotonicity relative to last issued handle on this slot.
                    const last_g = self.last_issued_gen[p][o];
                    if (last_g != 0) {
                        if (sl.state == .free and sl.generation <= last_g) return error.SafetyViolation;
                        if (sl.generation < last_g) return error.SafetyViolation;
                    }
                    if (sl.state == .retired and sl.generation != max_gen) return error.SafetyViolation;
                }
            }

            if (counted_backend_refs != self.backend_live_refs) return error.SafetyViolation;
            if (self.activeInstanceCount() == 0 and self.backend_live_refs != 0) return error.SafetyViolation;

            // Verify every shard's free list contains only and all .free slots on its allocated pages, never pinned or retired slots.
            for (0..max_routes) |r| {
                const sh = self.shards[r];
                if (!sh.active) continue;
                var in_free: [max_pages][slots_per_page]bool = @splat(@splat(false));
                var cur = sh.free_head;
                var free_walk_count: usize = 0;
                const max_walk = max_pages * slots_per_page;
                while (cur) |addr| {
                    free_walk_count += 1;
                    if (free_walk_count > max_walk) return error.SafetyViolation;
                    if (!self.pages[addr.page_id].allocated or !sh.pages_used[addr.page_id]) return error.SafetyViolation;
                    if (in_free[addr.page_id][addr.offset]) return error.SafetyViolation;
                    const sl = self.pages[addr.page_id].slots[addr.offset];
                    if (sl.state != .free or sl.active_pins != 0 or sl.has_backend_ref) return error.SafetyViolation;
                    in_free[addr.page_id][addr.offset] = true;
                    cur = sl.next_free;
                }

                var counted_live: usize = 0;
                for (0..max_pages) |p| {
                    if (!sh.pages_used[p]) continue;
                    if (!self.pages[p].allocated) return error.SafetyViolation;
                    for (0..slots_per_page) |o| {
                        const sl = self.pages[p].slots[o];
                        if (sl.state == .free) {
                            if (!in_free[p][o]) return error.SafetyViolation;
                        } else {
                            if (in_free[p][o]) return error.SafetyViolation;
                            if (sl.state != .retired) counted_live += 1;
                        }
                    }
                }
                if (counted_live != sh.live_count) return error.SafetyViolation;
            }

            // Verify free_page_ids never contains an allocated page or a page where every slot is .retired.
            for (self.free_page_ids[0..self.free_page_count]) |pid| {
                if (self.pages[pid].allocated) return error.SafetyViolation;
                var usable = false;
                for (self.page_metas[pid].stamps) |st| {
                    if (stampState(st) != .retired) {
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
            return self.ever_worked and
                self.activeInstanceCount() == 0 and
                self.totalLiveSlots() == 0 and
                self.totalActivePins() == 0 and
                self.backend_live_refs == 0;
        }
    };
}

test "state_tcas handle-table: exhaustive dfsKeyed across 2 pages, MAX_GEN=4 retirement, pins, and recreate" {
    const Cfg = struct {
        pub const slots_per_page: usize = 1;
        pub const max_pages: usize = 2;
        pub const max_routes: usize = 1;
        pub const max_instances: usize = 1;
        pub const max_gen: u25 = 4;
        pub const max_pins: u32 = 2;
        pub const max_history: usize = 32;
        pub const max_depth: usize = 128;
        pub const default_recreates: u8 = 2;
        pub const default_ops: u16 = 512;
        pub const bounded_ops_in_key: bool = false;
    };
    const Model = HandleTableModel(Cfg);
    const allocator = std.testing.allocator;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};
    try std.testing.expect(model.noteCreated(0));

    var saf = state_tcas.monitor.Safety(*Model){
        .ctx = model,
        .checkFn = Model.safetyOk,
    };
    var liv = state_tcas.monitor.Liveness(*Model){
        .ctx = model,
        .enabledFn = Model.isEnabled,
        .goalFn = Model.isGoal,
    };

    var keyed = state_tcas.monitor.MonitoredKeyed(ModelAct, Model){
        .inner = model,
        .saf = &saf,
        .liv = &liv,
    };
    var stats: state_tcas.explore.Stats = .{};
    var visited = std.AutoHashMap(u64, void).init(allocator);
    defer visited.deinit();

    try state_tcas.explore.dfsKeyed(ModelAct, u64, &keyed, 200_000, &stats, &visited);
    try liv.finish();
    try std.testing.expectEqual(@as(usize, 17160), stats.visits);
    try std.testing.expectEqual(@as(usize, 137723), stats.expansions);
    try std.testing.expectEqual(@as(usize, 120564), stats.pruned);

    try std.testing.expect(stats.visits > 100);
    try std.testing.expect(stats.expansions > stats.visits);
    try std.testing.expect(stats.pruned > 0);
    try std.testing.expect(model.cov.saw_free);
    try std.testing.expect(model.cov.saw_reserved);
    try std.testing.expect(model.cov.saw_public_live);
    try std.testing.expect(model.cov.saw_revoked);
    try std.testing.expect(model.cov.saw_reclaiming);
    try std.testing.expect(model.cov.saw_retired);
    try std.testing.expect(model.cov.saw_page_overflow);
    try std.testing.expect(model.cov.saw_pinned_revoke_defer);
    try std.testing.expect(model.cov.saw_borrowed_retain);
    try std.testing.expect(model.cov.saw_stale_reserved_probe);
    try std.testing.expect(model.cov.saw_same_id_recreate);
    try std.testing.expect(model.cov.saw_full_page_retired_skip);

    // Undo restored initial seed state cleanly.
    try std.testing.expectEqual(@as(usize, 0), model.backend_live_refs);
    try std.testing.expectEqual(@as(usize, 0), model.sp);
}

test "state_tcas handle-table: multi-slot 2-page 2-instance dfsKeyed checks FIFO reuse, partial page retirement, and isolation" {
    const Cfg = struct {
        pub const slots_per_page: usize = 2;
        pub const max_pages: usize = 2;
        pub const max_routes: usize = 2;
        pub const max_instances: usize = 2;
        pub const max_gen: u25 = 4;
        pub const max_pins: u32 = 2;
        pub const max_history: usize = 32;
        pub const max_depth: usize = 64;
        pub const default_recreates: u8 = 2;
        pub const default_ops: u16 = 6;
        pub const bounded_ops_in_key: bool = true;
    };
    const Model = HandleTableModel(Cfg);
    const allocator = std.testing.allocator;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};
    try std.testing.expect(model.noteCreated(0));
    try std.testing.expect(model.noteCreated(1));

    var saf = state_tcas.monitor.Safety(*Model){
        .ctx = model,
        .checkFn = Model.safetyOk,
    };
    var liv = state_tcas.monitor.Liveness(*Model){
        .ctx = model,
        .enabledFn = Model.isEnabled,
        .goalFn = Model.isGoal,
    };

    var keyed = state_tcas.monitor.MonitoredKeyed(ModelAct, Model){
        .inner = model,
        .saf = &saf,
        .liv = &liv,
    };
    var stats: state_tcas.explore.Stats = .{};
    var visited = std.AutoHashMap(u64, void).init(allocator);
    defer visited.deinit();

    try state_tcas.explore.dfsKeyed(ModelAct, u64, &keyed, 200_000, &stats, &visited);
    try liv.finish();
    try std.testing.expectEqual(@as(usize, 49839), stats.visits);
    try std.testing.expectEqual(@as(usize, 189927), stats.expansions);
    try std.testing.expectEqual(@as(usize, 140089), stats.pruned);

    try std.testing.expect(stats.visits > 500);
    try std.testing.expect(model.cov.saw_page_overflow);
    try std.testing.expect(model.cov.saw_pinned_revoke_defer);
    try std.testing.expect(model.cov.saw_reclaiming);
    try std.testing.expect(model.cov.saw_same_id_recreate);
    try std.testing.expectEqual(@as(usize, 0), model.backend_live_refs);

    // Explicitly verify mixed retired/usable page preservation and full-page retirement skip across 2-slot pages.
    var retirement_check = try allocator.create(Model);
    defer allocator.destroy(retirement_check);
    retirement_check.* = .{};
    try std.testing.expect(retirement_check.noteCreated(0));

    // Fill page 0 (slots 0 and 1) and overflow to page 1 (slot 0).
    const h0 = retirement_check.putOwned(0).?;
    const h1 = retirement_check.putOwned(0).?;
    const h2 = retirement_check.putOwned(0).?;
    try std.testing.expectEqual(@as(u16, 1), decodeHandle(h2, 2).?.page_id);
    try std.testing.expect(retirement_check.cov.saw_page_overflow);

    // Cycle page 0 slot 0 through MAX_GEN=4 until permanently retired while page 0 slot 1 stays usable.
    try std.testing.expect(retirement_check.release(h0));
    retirement_check.finishReclaimSlot(0, .{ .page_id = 0, .offset = 0 });
    // Release h1 so slot (0,1) frees once, then reallocate/retire slot (0,0).
    try std.testing.expect(retirement_check.release(h1));
    retirement_check.finishReclaimSlot(0, .{ .page_id = 0, .offset = 1 });

    // Retire slot (0,0) across generations 2 -> 3 -> 4 -> retired.
    while (retirement_check.pages[0].slots[0].state != .retired) {
        const tmp = retirement_check.putOwned(0).?;
        const dec = decodeHandle(tmp, 2).?;
        try std.testing.expect(retirement_check.release(tmp));
        retirement_check.finishReclaimSlot(0, .{ .page_id = dec.page_id, .offset = dec.offset });
    }
    try retirement_check.safetyOk();

    // Drop and recreate instance 0: page 0 still has a usable slot, so it is returned and skips the retired slot on allocPage.
    retirement_check.dropInstance(0);
    try retirement_check.safetyOk();
    try std.testing.expectEqual(@as(usize, 0), retirement_check.backend_live_refs);
    try std.testing.expect(retirement_check.noteCreated(0));
    const after_recreate = retirement_check.putOwned(0).?;
    try retirement_check.safetyOk();
    const dec_after = decodeHandle(after_recreate, 2).?;
    try std.testing.expect(!(dec_after.page_id == 0 and dec_after.offset == 0));

    // Retire remaining usable slot on page 0 and verify dropInstance does not return an all-retired page to free_page_ids.
    while (retirement_check.pages[0].slots[1].state != .retired) {
        const tmp = retirement_check.putOwned(0).?;
        const dec = decodeHandle(tmp, 2).?;
        try std.testing.expect(retirement_check.release(tmp));
        retirement_check.finishReclaimSlot(0, .{ .page_id = dec.page_id, .offset = dec.offset });
    }
    const free_pages_before_drop = retirement_check.free_page_count;
    retirement_check.dropInstance(0);
    try retirement_check.safetyOk();
    try std.testing.expect(retirement_check.cov.saw_full_page_retired_skip);
    try std.testing.expectEqual(free_pages_before_drop + 1, retirement_check.free_page_count);
}

test "state_tcas handle-table: unpruned explore.dfs verifies Safety+Liveness and exact undo" {
    const Cfg = struct {
        pub const slots_per_page: usize = 2;
        pub const max_pages: usize = 2;
        pub const max_routes: usize = 1;
        pub const max_instances: usize = 1;
        pub const max_gen: u25 = 4;
        pub const max_pins: u32 = 1;
        pub const max_history: usize = 16;
        pub const max_depth: usize = 16;
        pub const default_recreates: u8 = 1;
        pub const default_ops: u16 = 4;
        pub const bounded_ops_in_key: bool = true;
    };
    const Model = HandleTableModel(Cfg);
    const allocator = std.testing.allocator;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};
    try std.testing.expect(model.noteCreated(0));

    var saf = state_tcas.monitor.Safety(*Model){
        .ctx = model,
        .checkFn = Model.safetyOk,
    };
    var liv = state_tcas.monitor.Liveness(*Model){
        .ctx = model,
        .enabledFn = Model.isEnabled,
        .goalFn = Model.isGoal,
    };
    var legal = state_tcas.monitor.Monitored(ModelAct, Model){
        .inner = model,
        .saf = &saf,
        .liv = &liv,
    };

    var stats: state_tcas.explore.Stats = .{};
    try state_tcas.explore.dfs(ModelAct, &legal, 50_000, &stats);
    try liv.finish();
    try std.testing.expectEqual(@as(usize, 1641), stats.visits);
    try std.testing.expectEqual(@as(usize, 1640), stats.expansions);
    try std.testing.expect(stats.visits > 100);
    try std.testing.expectEqual(@as(usize, 0), model.backend_live_refs);
    try std.testing.expectEqual(@as(usize, 0), model.sp);
}

test "state_tcas handle-table: Safety monitor catches visibility, pin-reclaim, refcount, and aliasing violations" {
    const Cfg = struct {
        pub const slots_per_page: usize = 2;
        pub const max_pages: usize = 2;
        pub const max_routes: usize = 1;
        pub const max_instances: usize = 1;
        pub const max_gen: u25 = 4;
        pub const max_pins: u32 = 2;
        pub const max_history: usize = 16;
        pub const max_depth: usize = 16;
        pub const default_recreates: u8 = 1;
        pub const default_ops: u16 = 8;
        pub const bounded_ops_in_key: bool = false;
    };
    const Model = HandleTableModel(Cfg);
    const allocator = std.testing.allocator;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};
    try std.testing.expect(model.noteCreated(0));

    const h = model.putOwned(0).?;
    const dec = decodeHandle(h, 2).?;
    try model.safetyOk();

    // 1. Corrupting stamp of a non-public slot (.revoked) to appear .public_live must trip SafetyViolation.
    try std.testing.expect(model.pin(h));
    try std.testing.expect(model.release(h));
    try model.safetyOk();
    model.page_metas[dec.page_id].stamps[dec.offset] = packStamp(.public_live, false, dec.generation);
    try std.testing.expectError(error.SafetyViolation, model.safetyOk());
    model.page_metas[dec.page_id].stamps[dec.offset] = packStamp(.revoked, false, dec.generation);
    try model.safetyOk();

    // 2. Prematurely reclaiming a pinned slot to .free must trip SafetyViolation.
    model.pages[dec.page_id].slots[dec.offset].state = .free;
    model.page_metas[dec.page_id].stamps[dec.offset] = packStamp(.free, false, dec.generation);
    try std.testing.expectError(error.SafetyViolation, model.safetyOk());
    model.pages[dec.page_id].slots[dec.offset].state = .revoked;
    model.page_metas[dec.page_id].stamps[dec.offset] = packStamp(.revoked, false, dec.generation);
    try model.safetyOk();

    // 3. Corrupting backend_live_refs breaks refcount conservation and trips SafetyViolation.
    model.backend_live_refs += 1;
    try std.testing.expectError(error.SafetyViolation, model.safetyOk());
    model.backend_live_refs -= 1;
    try model.safetyOk();

    // 4. Reissuing a handle at the same generation aliases an old handle and sets violation.
    try std.testing.expect(model.unpin(.{ .page_id = dec.page_id, .offset = dec.offset }));
    model.finishReclaimSlot(0, .{ .page_id = dec.page_id, .offset = dec.offset });
    model.pages[dec.page_id].slots[dec.offset].generation = dec.generation;
    model.page_metas[dec.page_id].stamps[dec.offset] = packStamp(.free, false, dec.generation);
    model.recordIssued(h, 0, 1);
    try std.testing.expectError(error.HandleAliased, model.safetyOk());
}

fn runFuzzSequence(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const Cfg = struct {
        pub const slots_per_page: usize = 2;
        pub const max_pages: usize = 3;
        pub const max_routes: usize = 2;
        pub const max_instances: usize = 2;
        pub const max_gen: u25 = 4;
        pub const max_pins: u32 = 3;
        pub const max_history: usize = 256;
        pub const max_depth: usize = 1;
        pub const default_recreates: u8 = 64;
        pub const default_ops: u16 = 512;
        pub const bounded_ops_in_key: bool = false;
    };
    const Model = HandleTableModel(Cfg);
    const TotalSlots = Cfg.max_pages * Cfg.slots_per_page;

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{};

    var issued_handles = std.ArrayList(u64).empty;
    defer issued_handles.deinit(allocator);
    var active_handles = std.ArrayList(u64).empty;
    defer active_handles.deinit(allocator);
    var reserved_handles = std.ArrayList(u64).empty;
    defer reserved_handles.deinit(allocator);
    var pinned_slots: [TotalSlots]u32 = @splat(0);

    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) {
        const op = bytes[i] % 15;
        const arg = bytes[i + 1];
        const inst: u8 = @intCast(arg % Cfg.max_instances);

        switch (op) {
            0 => {
                _ = model.noteCreated(inst);
            },
            1 => {
                // dropInstance is only legal after stack-scoped pins on that instance have unpinned.
                if (model.instance_routes[inst]) |route_id| {
                    for (0..Cfg.max_pages) |p| {
                        if (!model.shards[route_id].pages_used[p] or !model.pages[p].allocated) continue;
                        for (0..Cfg.slots_per_page) |o| {
                            const flat = p * Cfg.slots_per_page + o;
                            while (pinned_slots[flat] > 0) {
                                try std.testing.expect(model.unpin(.{ .page_id = @intCast(p), .offset = @intCast(o) }));
                                pinned_slots[flat] -= 1;
                                const sl = &model.pages[p].slots[o];
                                if (sl.state == .reclaiming) {
                                    model.finishReclaimSlot(route_id, .{ .page_id = @intCast(p), .offset = @intCast(o) });
                                }
                            }
                        }
                    }
                    model.dropInstance(inst);
                }
            },
            2 => {
                if (model.putOwned(inst)) |h| {
                    for (issued_handles.items) |old| try std.testing.expect(old != h);
                    try issued_handles.append(allocator, h);
                    try active_handles.append(allocator, h);
                }
            },
            3 => {
                if (model.reserveHandle(inst)) |h| {
                    for (issued_handles.items) |old| try std.testing.expect(old != h);
                    try issued_handles.append(allocator, h);
                    try reserved_handles.append(allocator, h);
                }
            },
            4 => {
                if (reserved_handles.items.len > 0) {
                    const idx = arg % reserved_handles.items.len;
                    const h = reserved_handles.orderedRemove(idx);
                    if (model.commitReserved(h)) |_| {
                        try active_handles.append(allocator, h);
                    } else |_| {
                        try std.testing.expect(model.get(h) == null);
                    }
                }
            },
            5 => {
                if (reserved_handles.items.len > 0) {
                    const idx = arg % reserved_handles.items.len;
                    const h = reserved_handles.orderedRemove(idx);
                    model.cancelReserved(h);
                    try std.testing.expect(model.get(h) == null);
                }
            },
            6 => {
                if (model.putBorrowed(inst)) |h| {
                    for (issued_handles.items) |old| try std.testing.expect(old != h);
                    try issued_handles.append(allocator, h);
                    try active_handles.append(allocator, h);
                }
            },
            7 => {
                if (active_handles.items.len > 0) {
                    const idx = arg % active_handles.items.len;
                    const h = active_handles.items[idx];
                    if (model.pin(h)) {
                        const dec = decodeHandle(h, Cfg.max_pages).?;
                        pinned_slots[@as(usize, dec.page_id) * Cfg.slots_per_page + dec.offset] += 1;
                    }
                }
            },
            8 => {
                const flat = arg % TotalSlots;
                if (pinned_slots[flat] > 0) {
                    const p: u16 = @intCast(flat / Cfg.slots_per_page);
                    const o: u6 = @intCast(flat % Cfg.slots_per_page);
                    try std.testing.expect(model.unpin(.{ .page_id = p, .offset = o }));
                    pinned_slots[flat] -= 1;
                    if (model.pages[p].allocated and model.pages[p].slots[o].state == .reclaiming) {
                        const route_id: u16 = @intCast(model.page_metas[p].route_plus_one - 1);
                        model.finishReclaimSlot(route_id, .{ .page_id = p, .offset = o });
                    }
                }
            },
            9 => {
                if (active_handles.items.len > 0) {
                    const idx = arg % active_handles.items.len;
                    const h = active_handles.items[idx];
                    const dec = decodeHandle(h, Cfg.max_pages).?;
                    if (dec.borrowed) {
                        try std.testing.expect(!model.release(h));
                    } else if (model.release(h)) {
                        _ = active_handles.orderedRemove(idx);
                        if (model.pages[dec.page_id].allocated and model.pages[dec.page_id].slots[dec.offset].state == .reclaiming) {
                            const route_id: u16 = @intCast(model.page_metas[dec.page_id].route_plus_one - 1);
                            model.finishReclaimSlot(route_id, .{ .page_id = dec.page_id, .offset = dec.offset });
                        }
                    } else {
                        _ = active_handles.orderedRemove(idx);
                    }
                }
            },
            10 => {
                if (active_handles.items.len > 0) {
                    const idx = arg % active_handles.items.len;
                    const h = active_handles.items[idx];
                    const dec = decodeHandle(h, Cfg.max_pages).?;
                    if (!dec.borrowed) {
                        try std.testing.expect(!model.revokeBorrowed(h));
                    } else if (model.revokeBorrowed(h)) {
                        _ = active_handles.orderedRemove(idx);
                    } else {
                        _ = active_handles.orderedRemove(idx);
                    }
                }
            },
            11 => {
                if (active_handles.items.len > 0) {
                    const idx = arg % active_handles.items.len;
                    const h = active_handles.items[idx];
                    const dec = decodeHandle(h, Cfg.max_pages).?;
                    if (dec.borrowed) {
                        try std.testing.expect(!model.takeOwned(h, false));
                    } else if (model.takeOwned(h, false)) {
                        _ = active_handles.orderedRemove(idx);
                    } else {
                        _ = active_handles.orderedRemove(idx);
                    }
                }
            },
            12 => {
                if (active_handles.items.len > 0) {
                    const idx = arg % active_handles.items.len;
                    const h = active_handles.items[idx];
                    if (model.retain(h)) |new_h| {
                        for (issued_handles.items) |old| try std.testing.expect(old != new_h);
                        try issued_handles.append(allocator, new_h);
                        try active_handles.append(allocator, new_h);
                    }
                }
            },
            13 => {
                model.freeTaken();
            },
            else => {
                // Probe a random stale or issued handle via lookup and reservation APIs.
                if (issued_handles.items.len > 0) {
                    const h = issued_handles.items[arg % issued_handles.items.len];
                    const meta = model.resolveMetadata(h);
                    const entry = model.get(h);
                    try std.testing.expectEqual(meta != null, entry != null);
                }
            },
        }

        try model.safetyOk();
        // Verify total backend refcount (table-owned + caller-held taken entries) matches tracked live slots.
        var table_refs: usize = 0;
        for (0..Cfg.max_pages) |p| {
            if (!model.pages[p].allocated) continue;
            for (model.pages[p].slots) |sl| {
                if ((sl.state == .public_live or sl.state == .revoked) and !sl.borrowed) {
                    table_refs += 1;
                }
            }
        }
        try std.testing.expectEqual(table_refs, model.backend_live_refs);
    }

    // Drain all remaining pins, caller-held taken refs, and instances; verify zero leaked backend refs.
    for (0..Cfg.max_pages) |p| {
        for (0..Cfg.slots_per_page) |o| {
            const flat = p * Cfg.slots_per_page + o;
            while (pinned_slots[flat] > 0) {
                try std.testing.expect(model.unpin(.{ .page_id = @intCast(p), .offset = @intCast(o) }));
                pinned_slots[flat] -= 1;
                if (model.pages[p].allocated and model.pages[p].slots[o].state == .reclaiming) {
                    const route_id: u16 = @intCast(model.page_metas[p].route_plus_one - 1);
                    model.finishReclaimSlot(route_id, .{ .page_id = @intCast(p), .offset = @intCast(o) });
                }
            }
        }
    }
    while (model.caller_taken_refs > 0) model.freeTaken();
    for (0..Cfg.max_instances) |inst| model.dropInstance(@intCast(inst));
    try model.safetyOk();
    try std.testing.expectEqual(@as(usize, 0), model.backend_live_refs);
    try std.testing.expectEqual(@as(usize, 0), model.caller_taken_refs);
}

test "state_tcas handle-table: deterministic PRNG property fuzz verifies 1000 randomized traces" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5A17_BEEF_CAFE_1234);
    const rand = prng.random();

    var buf: [256]u8 = undefined;
    var trial: usize = 0;
    while (trial < 1000) : (trial += 1) {
        rand.bytes(&buf);
        try runFuzzSequence(allocator, &buf);
    }
}

test "state_tcas handle-table: std.testing.fuzz Smith harness" {
    const Ctx = struct {
        allocator: std.mem.Allocator,
        fn testOne(ctx: @This(), smith: *std.testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const len = smith.slice(&buf);
            try runFuzzSequence(ctx.allocator, buf[0..len]);
        }
    };
    const corpus = [_][]const u8{
        // Create, fill across 2 pages, pin, revoke, unpin, dropInstance, recreate.
        &.{ 0, 0, 2, 0, 2, 0, 2, 0, 2, 0, 2, 0, 7, 0, 9, 0, 8, 0, 1, 0, 0, 0, 2, 0 },
        // Reserve, commit, reserve, dropInstance, stale commit/cancel, recreate.
        &.{ 0, 0, 3, 0, 4, 0, 3, 0, 1, 0, 4, 0, 5, 0, 0, 0, 3, 0, 5, 0 },
        // Borrowed put, pin, retain, revoke_borrowed while pinned, unpin.
        &.{ 0, 0, 6, 0, 7, 0, 12, 0, 10, 0, 8, 0, 11, 0, 13, 0 },
    };
    try std.testing.fuzz(Ctx{ .allocator = std.testing.allocator }, Ctx.testOne, .{ .corpus = &corpus });
}
