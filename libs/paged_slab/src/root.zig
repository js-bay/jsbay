//! Generic 64-slot SoA paged generational slab directory with lock-free cross-thread metadata stamps.
//!
//! Each route key owns an isolated Shard backed by stable 64-slot SoA pages. Static page and route tables store atomic slot stamps, route states, epochs, and caller-defined RouteMeta words so concurrent readers validate coordinates and route metadata without dereferencing freed shard or page memory.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("wake_loop");

pub const SLOTS_PER_PAGE: usize = 64;

/// Machine word of the route key/meta mirror. `usize` keeps every atomic lock-free on 32-bit targets, where 64-bit atomics are rejected.
pub const Word = usize;

/// Number of `Word`s needed to mirror one `T`.
pub fn wordCount(comptime T: type) usize {
    return if (@sizeOf(T) == 0) 0 else (@sizeOf(T) + @sizeOf(Word) - 1) / @sizeOf(Word);
}

/// Reject types whose layout could read uninitialized padding, drop a sentinel, or hold non-byte-sized representations.
fn validateWordType(comptime T: type) void {
    switch (@typeInfo(T)) {
        .void, .bool, .pointer, .int => {},
        .float => |info| {
            if (info.bits != 16 and info.bits != 32 and info.bits != 64 and info.bits != 128) {
                @compileError("paged_slab route words do not support " ++ @typeName(T));
            }
        },
        .@"enum" => |info| {
            if (@typeInfo(info.tag_type).int.bits != @sizeOf(T) * 8) {
                @compileError("paged_slab route words need a byte-sized enum tag: " ++ @typeName(T));
            }
        },
        .optional => |info| {
            const child = @typeInfo(info.child);
            if (child != .pointer or child.pointer.size == .slice or child.pointer.attrs.@"allowzero" or @sizeOf(T) != @sizeOf(info.child)) {
                @compileError("paged_slab route words only support non-allowzero optional single-item pointers: " ++ @typeName(T));
            }
        },
        .@"struct" => |info| {
            if (info.layout == .@"packed") {
                if (@bitSizeOf(T) != @sizeOf(T) * 8) {
                    @compileError("paged_slab route words need a byte-sized packed struct: " ++ @typeName(T));
                }
            } else {
                inline for (info.field_types, info.field_attrs) |FieldT, attrs| {
                    if (attrs.@"comptime") continue;
                    validateWordType(FieldT);
                }
            }
        },
        .array => |info| {
            if (info.sentinel_ptr != null) {
                @compileError("paged_slab route words do not support sentinel arrays: " ++ @typeName(T));
            }
            validateWordType(info.child);
        },
        else => @compileError("paged_slab route words do not support " ++ @typeName(T)),
    }
}

/// Copy `val` field by field into `bytes` at each field's offset. Padding bytes are never read, so the destination keeps whatever it held there (zero for a fresh word array).
fn encodeInto(comptime T: type, bytes: []u8, val: *const T) void {
    comptime validateWordType(T);
    switch (@typeInfo(T)) {
        .void => {},
        .bool, .pointer, .float, .@"enum", .optional => @memcpy(bytes[0..@sizeOf(T)], std.mem.asBytes(val)),
        .int => |info| {
            if (info.bits == @sizeOf(T) * 8) {
                @memcpy(bytes[0..@sizeOf(T)], std.mem.asBytes(val));
            } else {
                const Wide = @Int(info.signedness, @sizeOf(T) * 8);
                const wide: Wide = val.*;
                @memcpy(bytes[0..@sizeOf(T)], std.mem.asBytes(&wide));
            }
        },
        .@"struct" => |info| {
            if (info.layout == .@"packed") {
                @memcpy(bytes[0..@sizeOf(T)], std.mem.asBytes(val));
            } else {
                inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldT, attrs| {
                    if (attrs.@"comptime") continue;
                    const field_val: FieldT = @field(val.*, name);
                    encodeInto(FieldT, bytes[@offsetOf(T, name)..], &field_val);
                }
            }
        },
        .array => |info| {
            inline for (0..info.len) |i| {
                encodeInto(info.child, bytes[i * @sizeOf(info.child) ..], &val[i]);
            }
        },
        else => unreachable,
    }
}

/// Inverse of `encodeInto`. Only call after validating the snapshot epoch so torn multi-word reads never materialize invalid typed values.
fn decodeFrom(comptime T: type, bytes: []const u8, out: *T) void {
    comptime validateWordType(T);
    switch (@typeInfo(T)) {
        .void => {},
        .bool, .pointer, .float, .@"enum", .optional => @memcpy(std.mem.asBytes(out), bytes[0..@sizeOf(T)]),
        .int => |info| {
            if (info.bits == @sizeOf(T) * 8) {
                @memcpy(std.mem.asBytes(out), bytes[0..@sizeOf(T)]);
            } else {
                const Wide = @Int(info.signedness, @sizeOf(T) * 8);
                var wide: Wide = undefined;
                @memcpy(std.mem.asBytes(&wide), bytes[0..@sizeOf(T)]);
                out.* = @truncate(wide);
            }
        },
        .@"struct" => |info| {
            if (info.layout == .@"packed") {
                @memcpy(std.mem.asBytes(out), bytes[0..@sizeOf(T)]);
            } else {
                inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldT, attrs| {
                    if (attrs.@"comptime") continue;
                    var field_val: FieldT = undefined;
                    @memset(std.mem.asBytes(&field_val), 0);
                    decodeFrom(FieldT, bytes[@offsetOf(T, name)..], &field_val);
                    @field(out.*, name) = field_val;
                }
            }
        },
        .array => |info| {
            inline for (0..info.len) |i| {
                decodeFrom(info.child, bytes[i * @sizeOf(info.child) ..], &out[i]);
            }
        },
        else => unreachable,
    }
}

/// Mirror `val` into words. Padding bytes are always zero.
pub fn encodeWords(comptime T: type, val: T) [wordCount(T)]Word {
    comptime validateWordType(T);
    var words: [wordCount(T)]Word = @splat(0);
    if (comptime words.len != 0) encodeInto(T, std.mem.sliceAsBytes(words[0..]), &val);
    return words;
}

/// Rebuild a `T` from words produced by `encodeWords`.
pub fn decodeWords(comptime T: type, words: [wordCount(T)]Word) T {
    comptime validateWordType(T);
    if (comptime words.len == 0) return std.mem.zeroes(T);
    var out: T = undefined;
    @memset(std.mem.asBytes(&out), 0);
    decodeFrom(T, std.mem.sliceAsBytes(words[0..]), &out);
    return out;
}

pub const DirectoryConfig = struct {
    Key: type = i32,
    max_pages: usize = 8192,
    max_routes: usize = 8192,
    direct_route_cap: usize = 4096,
    gen_bits: u6 = 25,
};

pub const ReserveError = error{
    HandleExhausted,
    OutOfMemory,
};

pub const CommitError = error{
    RegistryUnavailable,
    InvalidReservation,
};

pub const SlotState = enum(u3) {
    free = 0,
    reserved = 1,
    live = 2,
    revoked = 3,
    reclaiming = 4,
    retired = 5,
};

const RouteState = enum(u8) {
    free = 0,
    open = 1,
    closing = 2,
};

pub fn Directory(comptime T: type, comptime RouteMeta: type, comptime Config: DirectoryConfig) type {
    comptime {
        if (Config.max_pages == 0 or Config.max_pages > 16384) {
            @compileError("paged_slab Config.max_pages must fit in 14 bits");
        }
        if (Config.max_routes == 0 or Config.max_routes >= std.math.maxInt(u16)) {
            @compileError("paged_slab Config.max_routes must fit below u16 sentinel");
        }
        if (Config.gen_bits < 2 or Config.gen_bits > 26) {
            @compileError("paged_slab Config.gen_bits must be between 2 and 26");
        }
        if (@sizeOf(RouteMeta) > 64) {
            @compileError("paged_slab RouteMeta must fit within 64 bytes");
        }
        validateWordType(Config.Key);
        validateWordType(RouteMeta);
    }

    const GEN_BITS: comptime_int = Config.gen_bits;
    const GenType = @Int(.unsigned, GEN_BITS);
    const MAX_GENERATION: GenType = std.math.maxInt(GenType);
    const GEN_MASK: u32 = (@as(u32, 1) << GEN_BITS) - 1;
    const SENTINEL_FREE: u32 = std.math.maxInt(u32);
    const KEY_WORDS: usize = wordCount(Config.Key);
    const META_WORDS: usize = wordCount(RouteMeta);

    if (@sizeOf(Config.Key) > 64) {
        @compileError("paged_slab Config.Key must fit within 64 bytes");
    }

    return struct {
        pub const Key = Config.Key;
        pub const Meta = RouteMeta;
        pub const Gen = GenType;
        pub const MAX_GEN: Gen = MAX_GENERATION;
        pub const max_pages: usize = Config.max_pages;

        pub const SlotRef = struct {
            page_id: u16,
            offset: u6,
            generation: Gen,
            tag: bool = false,
        };

        pub const ResolvedMeta = struct {
            key: Key,
            meta: RouteMeta,
            route_id: u16,
            page_id: u16,
            offset: u6,
            generation: Gen,
            tag: bool,
        };

        pub const Pin = struct {
            shard: *Shard,
            page: *Page,
            page_id: u16,
            offset: u6,
            value: T,
            tag: bool,
        };

        pub const ReclaimedItem = struct {
            value: T,
            tag: bool,
        };

        pub const RevokeResult = union(enum) {
            not_found,
            deferred,
            reclaim: ReclaimedItem,
        };

        pub const LookupResult = struct {
            page: *Page,
            offset: u6,
            value: T,
            tag: bool,
        };

        pub const FoundSlot = struct {
            shard: *Shard,
            page: *Page,
            page_id: u16,
            offset: u6,
            key: Key,
            meta: RouteMeta,
        };

        const Reservation = struct {
            page_id: u16,
            offset: u6,
            generation: Gen,
        };

        /// 64-slot structure-of-arrays page owned by a single Shard.
        pub const Page = struct {
            payloads: [SLOTS_PER_PAGE]T,
            pins: [SLOTS_PER_PAGE]u32,
            next_free: [SLOTS_PER_PAGE]u32,
            states: [SLOTS_PER_PAGE]SlotState,
            generations: [SLOTS_PER_PAGE]Gen,
            tag_mask: u64,
            reserved_mask: u64,
            page_id: u16,
            retired_count: u8 = 0,
            next_in_shard: ?*Page,

            pub inline fn hasTag(self: *const Page, offset: u6) bool {
                return ((self.tag_mask >> offset) & 1) != 0;
            }

            inline fn setTag(self: *Page, offset: u6, tag: bool) void {
                const bit = @as(u64, 1) << offset;
                if (tag) self.tag_mask |= bit else self.tag_mask &= ~bit;
            }

            pub inline fn isReservedSlot(self: *const Page, offset: u6) bool {
                return ((self.reserved_mask >> offset) & 1) != 0;
            }

            inline fn setReserved(self: *Page, offset: u6, reserved: bool) void {
                const bit = @as(u64, 1) << offset;
                if (reserved) self.reserved_mask |= bit else self.reserved_mask &= ~bit;
            }
        };

        /// Lock-free per-page stamp table in static storage; never freed.
        pub const PageMeta = struct {
            route_plus_one: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            stamps: [SLOTS_PER_PAGE]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
        };

        /// Lock-free per-route ownership and epoch metadata in static storage; never freed.
        pub const RouteSlot = struct {
            state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(RouteState.free)),
            /// Odd while the route is being rewritten; wraps around, which preserves parity.
            epoch: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            shard_ptr: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            key_words: [KEY_WORDS]std.atomic.Value(Word) = @splat(std.atomic.Value(Word).init(0)),
            meta_words: [META_WORDS]std.atomic.Value(Word) = @splat(std.atomic.Value(Word).init(0)),
        };

        var initialized: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
        var dir_mutex: sync.Mutex = .{};
        var dir_allocator: ?std.mem.Allocator = null;

        var page_ptrs: [Config.max_pages]std.atomic.Value(?*Page) =
            @splat(std.atomic.Value(?*Page).init(null));
        var page_metas: [Config.max_pages]PageMeta = @splat(.{});
        var route_metas: [Config.max_routes]RouteSlot = @splat(.{});

        var direct_routes_plus_one: [Config.direct_route_cap]std.atomic.Value(u16) =
            @splat(std.atomic.Value(u16).init(0));
        var overflow_routes: std.AutoHashMapUnmanaged(Key, u16) = .{};

        var free_page_ids: [Config.max_pages]u16 = @splat(0);
        var free_page_count: usize = 0;
        var next_fresh_page_id: usize = 0;
        var max_touched_page_id: u16 = 0;

        var free_route_ids: [Config.max_routes]u16 = @splat(0);
        var free_route_count: usize = 0;
        var next_fresh_route_id: usize = 0;
        var max_touched_route_id: u16 = 0;

        inline fn packStamp(state: SlotState, tag: bool, generation: Gen) u32 {
            return (@as(u32, @backingInt(state)) << 29) |
                (@as(u32, @intFromBool(tag)) << 28) |
                (@as(u32, generation) & GEN_MASK);
        }

        inline fn stampState(stamp: u32) SlotState {
            const raw: u3 = @truncate(stamp >> 29);
            return switch (raw) {
                0 => .free,
                1 => .reserved,
                2 => .live,
                3 => .revoked,
                4 => .reclaiming,
                5 => .retired,
                else => .free,
            };
        }

        fn storeAtomicWords(comptime ValueType: type, comptime WORDS: usize, slots: *[WORDS]std.atomic.Value(Word), val: ValueType) void {
            if (comptime WORDS == 0) return;
            const raw_words = encodeWords(ValueType, val);
            for (slots, raw_words) |*slot, word| {
                slot.store(word, .release);
            }
        }

        fn loadRawWords(comptime WORDS: usize, slots: *const [WORDS]std.atomic.Value(Word)) [WORDS]Word {
            var raw_words: [WORDS]Word = undefined;
            if (comptime WORDS == 0) return raw_words;
            for (&raw_words, slots) |*dst, *slot| {
                dst.* = slot.load(.acquire);
            }
            return raw_words;
        }

        inline fn storeRouteKey(rm: *RouteSlot, key: Key) void {
            storeAtomicWords(Key, KEY_WORDS, &rm.key_words, key);
        }

        inline fn loadRawRouteKey(rm: *const RouteSlot) [KEY_WORDS]Word {
            return loadRawWords(KEY_WORDS, &rm.key_words);
        }

        inline fn storeMeta(rm: *RouteSlot, meta: RouteMeta) void {
            storeAtomicWords(RouteMeta, META_WORDS, &rm.meta_words, meta);
        }

        inline fn loadRawMeta(rm: *const RouteSlot) [META_WORDS]Word {
            return loadRawWords(META_WORDS, &rm.meta_words);
        }

        fn keyIsDirect(key: Key) ?usize {
            if (comptime Config.direct_route_cap == 0) return null;
            if (comptime @typeInfo(Key) != .int) return null;
            if (key < 0) return null;
            const idx: u128 = @intCast(key);
            if (idx >= Config.direct_route_cap) return null;
            return @intCast(idx);
        }

        inline fn packSlotIdx(page_id: u16, offset: u6) u32 {
            return (@as(u32, page_id) << 6) | @as(u32, offset);
        }

        inline fn unpackPageId(packed_idx: u32) u16 {
            return @intCast(packed_idx >> 6);
        }

        inline fn unpackOffset(packed_idx: u32) u6 {
            return @intCast(packed_idx & 0x3F);
        }

        pub const Shard = struct {
            allocator: std.mem.Allocator,
            key: Key,
            route_id: u16,
            pages_head: ?*Page = null,
            free_head: u32 = SENTINEL_FREE,
            live_count: usize = 0,

            fn popFreeSlot(self: *Shard) ?Reservation {
                const head_packed = self.free_head;
                if (head_packed == SENTINEL_FREE) return null;
                const page_id = unpackPageId(head_packed);
                const offset = unpackOffset(head_packed);
                const page = page_ptrs[page_id].load(.monotonic) orelse return null;
                self.free_head = page.next_free[offset];
                page.next_free[offset] = SENTINEL_FREE;
                return .{
                    .page_id = page_id,
                    .offset = offset,
                    .generation = page.generations[offset],
                };
            }

            pub fn pushFreeSlotHead(self: *Shard, page_id: u16, offset: u6) void {
                const page = page_ptrs[page_id].load(.monotonic) orelse return;
                const packed_idx = packSlotIdx(page_id, offset);
                page.next_free[offset] = self.free_head;
                self.free_head = packed_idx;
            }

            fn allocPage(self: *Shard) ReserveError!void {
                const page = self.allocator.create(Page) catch return error.OutOfMemory;
                errdefer self.allocator.destroy(page);

                dir_mutex.lock();
                const page_id = acquirePageIdLocked() catch |err| {
                    dir_mutex.unlock();
                    return err;
                };
                if (page_id > max_touched_page_id) max_touched_page_id = page_id;

                page.* = .{
                    .payloads = undefined,
                    .pins = @splat(0),
                    .next_free = @splat(SENTINEL_FREE),
                    .states = @splat(.free),
                    .generations = @splat(1),
                    .tag_mask = 0,
                    .reserved_mask = 0,
                    .page_id = page_id,
                    .retired_count = 0,
                    .next_in_shard = self.pages_head,
                };
                self.pages_head = page;

                const meta = &page_metas[page_id];
                var i: usize = 0;
                while (i < SLOTS_PER_PAGE) : (i += 1) {
                    const prev_stamp = meta.stamps[i].load(.monotonic);
                    if (stampState(prev_stamp) == .retired) {
                        page.states[i] = .retired;
                        page.generations[i] = MAX_GEN;
                        page.retired_count += 1;
                        continue;
                    }
                    const prev_gen: Gen = @truncate(prev_stamp & GEN_MASK);
                    const init_gen: Gen = if (prev_gen == 0) 1 else prev_gen;
                    page.states[i] = .free;
                    page.generations[i] = init_gen;
                    meta.stamps[i].store(packStamp(.free, false, init_gen), .monotonic);
                }
                page_ptrs[page_id].store(page, .release);
                meta.route_plus_one.store(@as(u32, self.route_id) + 1, .release);
                dir_mutex.unlock();

                var rev_i: usize = SLOTS_PER_PAGE;
                while (rev_i > 0) {
                    rev_i -= 1;
                    if (page.states[rev_i] == .free) {
                        self.pushFreeSlotHead(page_id, @intCast(rev_i));
                    }
                }
            }

            fn acquireSlot(self: *Shard) ReserveError!Reservation {
                if (self.popFreeSlot()) |slot| return slot;
                try self.allocPage();
                return self.popFreeSlot() orelse error.HandleExhausted;
            }

            pub fn allocLive(self: *Shard, value: T, tag: bool) ReserveError!SlotRef {
                const slot = try self.acquireSlot();
                const page = page_ptrs[slot.page_id].load(.monotonic).?;
                page.payloads[slot.offset] = value;
                page.pins[slot.offset] = 0;
                page.states[slot.offset] = .live;
                page.setTag(slot.offset, tag);
                page.setReserved(slot.offset, false);
                self.live_count += 1;

                const stamp = packStamp(.live, tag, slot.generation);
                page_metas[slot.page_id].stamps[slot.offset].store(stamp, .release);
                return .{
                    .page_id = slot.page_id,
                    .offset = slot.offset,
                    .generation = slot.generation,
                    .tag = tag,
                };
            }

            fn reserveSlot(self: *Shard) ReserveError!SlotRef {
                const slot = try self.acquireSlot();
                const page = page_ptrs[slot.page_id].load(.monotonic).?;
                page.payloads[slot.offset] = undefined;
                page.pins[slot.offset] = 0;
                page.states[slot.offset] = .reserved;
                page.setTag(slot.offset, false);
                page.setReserved(slot.offset, true);

                page_metas[slot.page_id].stamps[slot.offset].store(
                    packStamp(.reserved, false, slot.generation),
                    .release,
                );
                return .{
                    .page_id = slot.page_id,
                    .offset = slot.offset,
                    .generation = slot.generation,
                    .tag = false,
                };
            }

            pub fn lookupLive(self: *const Shard, ref: SlotRef) ?LookupResult {
                if (ref.page_id >= Config.max_pages) return null;
                if (page_metas[ref.page_id].route_plus_one.load(.acquire) != @as(u32, self.route_id) + 1) return null;
                const page = page_ptrs[ref.page_id].load(.monotonic) orelse return null;
                if (page.states[ref.offset] != .live) return null;
                if (page.hasTag(ref.offset) != ref.tag) return null;
                if (page.generations[ref.offset] != ref.generation) return null;
                return .{
                    .page = page,
                    .offset = ref.offset,
                    .value = page.payloads[ref.offset],
                    .tag = ref.tag,
                };
            }

            pub fn pinLive(self: *Shard, ref: SlotRef) ?Pin {
                const found = self.lookupLive(ref) orelse return null;
                if (found.page.pins[found.offset] == std.math.maxInt(u32)) return null;
                found.page.pins[found.offset] += 1;
                return .{
                    .shard = self,
                    .page = found.page,
                    .page_id = ref.page_id,
                    .offset = found.offset,
                    .value = found.value,
                    .tag = found.tag,
                };
            }

            pub fn finishReclaim(self: *Shard, page_id: u16, offset: u6) void {
                if (page_id >= Config.max_pages) return;
                const page = page_ptrs[page_id].load(.monotonic) orelse return;
                if (page.states[offset] != .reclaiming) return;

                page.payloads[offset] = undefined;
                page.pins[offset] = 0;
                page.setTag(offset, false);
                page.setReserved(offset, false);

                const gen = page.generations[offset];
                if (gen >= MAX_GEN) {
                    page.states[offset] = .retired;
                    page.retired_count += 1;
                    page_metas[page_id].stamps[offset].store(packStamp(.retired, false, MAX_GEN), .release);
                    return;
                }

                const next_gen: Gen = gen + 1;
                page.generations[offset] = next_gen;
                page.states[offset] = .free;
                page_metas[page_id].stamps[offset].store(packStamp(.free, false, next_gen), .release);
                self.pushFreeSlotHead(page_id, offset);
            }

            pub fn beginRevoke(self: *Shard, ref: SlotRef) RevokeResult {
                return beginRevokeImpl(self, ref, true);
            }

            /// Revoke a live slot while deferring the `.reclaiming` stamp release store for unpinned immediate reclaims so non-final releases publish a single `.free` stamp store on finishReclaim.
            pub inline fn beginRevokeDeferredStamp(self: *Shard, ref: SlotRef) RevokeResult {
                return beginRevokeImpl(self, ref, false);
            }

            pub fn publishReclaimingStamp(_: *Shard, page_id: u16, offset: u6) void {
                if (page_id >= Config.max_pages) return;
                const page = page_ptrs[page_id].load(.monotonic) orelse return;
                page_metas[page_id].stamps[offset].store(
                    packStamp(.reclaiming, false, page.generations[offset]),
                    .release,
                );
            }

            inline fn beginRevokeImpl(self: *Shard, ref: SlotRef, comptime store_reclaiming_stamp: bool) RevokeResult {
                const found = self.lookupLive(ref) orelse return .not_found;
                const page = found.page;
                const offset = found.offset;
                const payload = page.payloads[offset];
                page.states[offset] = .revoked;
                if (self.live_count > 0) self.live_count -= 1;

                if (page.pins[offset] > 0) {
                    page_metas[ref.page_id].stamps[offset].store(
                        packStamp(.revoked, ref.tag, page.generations[offset]),
                        .release,
                    );
                    return .deferred;
                }

                page.states[offset] = .reclaiming;
                if (store_reclaiming_stamp) {
                    page_metas[ref.page_id].stamps[offset].store(
                        packStamp(.reclaiming, false, page.generations[offset]),
                        .release,
                    );
                }
                return .{ .reclaim = .{ .value = payload, .tag = ref.tag } };
            }

            /// Revoke all live/revoked slots, advance slot generations (retiring slots at MAX_GEN), and free all pages in place without reallocating the Shard or retiring its route.
            ///
            /// Infallible and allocation-free; O(1) no-op when no pages have been allocated.
            pub fn resetInPlace(
                self: *Shard,
                destroy_ctx: anytype,
                comptime destroyFn: anytype,
            ) void {
                if (self.pages_head == null) return;
                releaseShardPages(self, destroy_ctx, destroyFn);
                self.pages_head = null;
                self.free_head = SENTINEL_FREE;
                self.live_count = 0;
            }

            pub fn abortReclaim(self: *Shard, ref: SlotRef, item: ReclaimedItem) void {
                if (ref.page_id >= Config.max_pages) return;
                const page = page_ptrs[ref.page_id].load(.monotonic) orelse return;
                if (page.states[ref.offset] != .reclaiming or page.generations[ref.offset] != ref.generation) return;
                page.payloads[ref.offset] = item.value;
                page.pins[ref.offset] = 0;
                page.states[ref.offset] = .live;
                page.setTag(ref.offset, item.tag);
                self.live_count += 1;
                page_metas[ref.page_id].stamps[ref.offset].store(
                    packStamp(.live, item.tag, ref.generation),
                    .release,
                );
            }

            pub fn unpinShouldReclaim(pin: Pin) ?ReclaimedItem {
                const page = pin.page;
                std.debug.assert(page.pins[pin.offset] > 0);
                page.pins[pin.offset] -= 1;
                if (page.pins[pin.offset] == 0 and page.states[pin.offset] == .revoked) {
                    const value = page.payloads[pin.offset];
                    const tag = page.hasTag(pin.offset);
                    page.states[pin.offset] = .reclaiming;
                    page_metas[pin.page_id].stamps[pin.offset].store(
                        packStamp(.reclaiming, false, page.generations[pin.offset]),
                        .release,
                    );
                    return .{ .value = value, .tag = tag };
                }
                return null;
            }
        };

        fn acquirePageIdLocked() ReserveError!u16 {
            if (free_page_count > 0) {
                free_page_count -= 1;
                return free_page_ids[free_page_count];
            }
            if (next_fresh_page_id >= Config.max_pages) return error.HandleExhausted;
            const id: u16 = @intCast(next_fresh_page_id);
            next_fresh_page_id += 1;
            return id;
        }

        fn releasePageIdLocked(page_id: u16) void {
            if (free_page_count < Config.max_pages) {
                free_page_ids[free_page_count] = page_id;
                free_page_count += 1;
            }
        }

        fn acquireRouteIdLocked() ?u16 {
            if (free_route_count > 0) {
                free_route_count -= 1;
                return free_route_ids[free_route_count];
            }
            if (next_fresh_route_id >= Config.max_routes) return null;
            const id: u16 = @intCast(next_fresh_route_id);
            next_fresh_route_id += 1;
            return id;
        }

        fn releaseRouteIdLocked(route_id: u16) void {
            if (free_route_count < Config.max_routes) {
                free_route_ids[free_route_count] = route_id;
                free_route_count += 1;
            }
        }

        fn routeIdForKeyLocked(key: Key) ?u16 {
            if (comptime Config.direct_route_cap > 0) {
                if (keyIsDirect(key)) |idx| {
                    const raw = direct_routes_plus_one[idx].load(.acquire);
                    if (raw == 0) return null;
                    return raw - 1;
                }
            }
            return overflow_routes.get(key);
        }

        fn resetStaticTablesLocked() void {
            var r: usize = 0;
            const route_bound = @min(Config.max_routes, @as(usize, max_touched_route_id) + 1);
            while (r < route_bound) : (r += 1) {
                const rm = &route_metas[r];
                const addr = rm.shard_ptr.load(.monotonic);
                if (addr != 0) {
                    const shard: *Shard = @ptrFromInt(addr);
                    var page = shard.pages_head;
                    while (page) |cur| {
                        const next = cur.next_in_shard;
                        page_ptrs[cur.page_id].store(null, .release);
                        shard.allocator.destroy(cur);
                        page = next;
                    }
                    shard.allocator.destroy(shard);
                }
                rm.state.store(@backingInt(RouteState.free), .monotonic);
                rm.epoch.store(0, .monotonic);
                rm.shard_ptr.store(0, .monotonic);
                for (&rm.key_words) |*w| w.store(0, .monotonic);
                for (&rm.meta_words) |*w| w.store(0, .monotonic);
            }

            var p: usize = 0;
            const page_bound = @min(Config.max_pages, @as(usize, max_touched_page_id) + 1);
            while (p < page_bound) : (p += 1) {
                page_metas[p].route_plus_one.store(0, .monotonic);
                for (&page_metas[p].stamps) |*s| s.store(0, .monotonic);
                page_ptrs[p].store(null, .release);
            }

            if (Config.direct_route_cap > 0) {
                for (&direct_routes_plus_one) |*slot| slot.store(0, .monotonic);
            }
            free_page_count = 0;
            next_fresh_page_id = 0;
            max_touched_page_id = 0;
            free_route_count = 0;
            next_fresh_route_id = 0;
            max_touched_route_id = 0;
        }

        pub fn ensureInitialized(allocator: std.mem.Allocator) bool {
            if (initialized.load(.acquire)) return true;
            dir_mutex.lock();
            defer dir_mutex.unlock();
            if (initialized.load(.monotonic)) return true;
            dir_allocator = allocator;
            overflow_routes = .{};
            initialized.store(true, .release);
            return true;
        }

        pub fn init(allocator: std.mem.Allocator) void {
            dir_mutex.lock();
            defer dir_mutex.unlock();
            resetStaticTablesLocked();
            if (dir_allocator) |old_alloc| overflow_routes.deinit(old_alloc);
            dir_allocator = allocator;
            overflow_routes = .{};
            initialized.store(true, .release);
        }

        pub fn deinit() void {
            dir_mutex.lock();
            defer dir_mutex.unlock();
            initialized.store(false, .release);
            resetStaticTablesLocked();
            if (dir_allocator) |old_alloc| overflow_routes.deinit(old_alloc);
            overflow_routes = .{};
            dir_allocator = null;
        }

        pub fn isInitialized() bool {
            return initialized.load(.acquire);
        }

        pub const CreateShardError = error{ NotInitialized, DuplicateKey, OutOfMemory, HandleExhausted };

        /// Create a shard and return the typed failure so callers can map each cause explicitly.
        pub fn createShardTyped(allocator: std.mem.Allocator, key: Key, meta: RouteMeta) CreateShardError!*Shard {
            return createShardImpl(allocator, key, meta);
        }

        pub fn createShard(allocator: std.mem.Allocator, key: Key, meta: RouteMeta) ?*Shard {
            return createShardTyped(allocator, key, meta) catch null;
        }

        fn createShardImpl(allocator: std.mem.Allocator, key: Key, meta: RouteMeta) error{ NotInitialized, DuplicateKey, OutOfMemory, HandleExhausted }!*Shard {
            _ = ensureInitialized(allocator);

            const shard = try allocator.create(Shard);
            errdefer allocator.destroy(shard);

            dir_mutex.lock();
            defer dir_mutex.unlock();

            if (!initialized.load(.monotonic)) return error.NotInitialized;
            if (routeIdForKeyLocked(key) != null) return error.DuplicateKey;
            const route_id = acquireRouteIdLocked() orelse return error.HandleExhausted;
            errdefer releaseRouteIdLocked(route_id);
            if (route_id > max_touched_route_id) max_touched_route_id = route_id;

            shard.* = .{
                .allocator = allocator,
                .key = key,
                .route_id = route_id,
            };

            if (comptime Config.direct_route_cap > 0) {
                if (keyIsDirect(key)) |idx| {
                    direct_routes_plus_one[idx].store(route_id + 1, .seq_cst);
                } else {
                    const map_alloc = dir_allocator orelse allocator;
                    try overflow_routes.put(map_alloc, key, route_id);
                }
            } else {
                const map_alloc = dir_allocator orelse allocator;
                try overflow_routes.put(map_alloc, key, route_id);
            }

            const rm = &route_metas[route_id];
            const epoch = rm.epoch.load(.monotonic);
            rm.epoch.store(epoch +% 1, .seq_cst);
            storeRouteKey(rm, key);
            storeMeta(rm, meta);
            rm.shard_ptr.store(@intFromPtr(shard), .release);
            rm.state.store(@backingInt(RouteState.open), .release);
            rm.epoch.store(epoch +% 2, .seq_cst);
            return shard;
        }

        pub fn detachShard(key: Key, explicit_shard: ?*Shard) ?*Shard {
            dir_mutex.lock();
            defer dir_mutex.unlock();

            if (!initialized.load(.monotonic)) return null;
            var detached_route: ?u16 = null;
            if (explicit_shard) |s| {
                const route_id = s.route_id;
                if (route_id >= Config.max_routes) return explicit_shard;
                const rm = &route_metas[route_id];
                if (rm.state.load(.monotonic) != @backingInt(RouteState.open)) return explicit_shard;
                if (rm.shard_ptr.load(.monotonic) != @intFromPtr(s)) return explicit_shard;
                if (comptime Config.direct_route_cap > 0) {
                    if (keyIsDirect(key)) |idx| {
                        const raw = direct_routes_plus_one[idx].load(.monotonic);
                        if (raw == route_id + 1) direct_routes_plus_one[idx].store(0, .seq_cst);
                    } else if (overflow_routes.get(key) == route_id) {
                        _ = overflow_routes.remove(key);
                    }
                } else if (overflow_routes.get(key) == route_id) {
                    _ = overflow_routes.remove(key);
                }
                detached_route = route_id;
            } else {
                if (comptime Config.direct_route_cap > 0) {
                    if (keyIsDirect(key)) |idx| {
                        const raw = direct_routes_plus_one[idx].load(.monotonic);
                        if (raw != 0) {
                            detached_route = raw - 1;
                            direct_routes_plus_one[idx].store(0, .seq_cst);
                        }
                    } else if (overflow_routes.fetchRemove(key)) |kv| {
                        detached_route = kv.value;
                    }
                } else if (overflow_routes.fetchRemove(key)) |kv| {
                    detached_route = kv.value;
                }
            }

            const route_id = detached_route orelse return explicit_shard;
            const rm = &route_metas[route_id];
            const prev_state = rm.state.load(.monotonic);
            if (prev_state != @backingInt(RouteState.open)) return explicit_shard;
            const addr = rm.shard_ptr.load(.monotonic);
            const epoch = rm.epoch.load(.monotonic);
            rm.epoch.store(epoch +% 1, .seq_cst);
            rm.state.store(@backingInt(RouteState.closing), .seq_cst);
            rm.shard_ptr.store(0, .seq_cst);
            if (addr != 0) return @ptrFromInt(addr);
            return explicit_shard;
        }

        fn finishRouteRetireLocked(route_id: u16) void {
            const rm = &route_metas[route_id];
            const epoch = rm.epoch.load(.monotonic);
            if (comptime @sizeOf(Word) <= 4) {
                // On 32-bit targets, permanently retire a route slot before epoch can wrap back and cause ABA against a paused reader.
                if (epoch >= std.math.maxInt(Word) - 4) {
                    rm.state.store(@backingInt(RouteState.closing), .seq_cst);
                    return;
                }
            }
            rm.state.store(@backingInt(RouteState.free), .seq_cst);
            rm.epoch.store(if ((epoch & 1) != 0) epoch +% 1 else epoch +% 2, .seq_cst);
            releaseRouteIdLocked(route_id);
        }

        pub fn retireDetachedShard(
            shard: ?*Shard,
            route_only_id: ?u16,
            destroy_ctx: anytype,
            comptime destroyFn: anytype,
        ) void {
            if (shard == null) {
                if (route_only_id) |route_id| {
                    dir_mutex.lock();
                    const rm = &route_metas[route_id];
                    if (rm.state.load(.monotonic) != @backingInt(RouteState.free)) {
                        finishRouteRetireLocked(route_id);
                    }
                    dir_mutex.unlock();
                }
                return;
            }
            const s = shard.?;
            const route_id = s.route_id;
            releaseShardPages(s, destroy_ctx, destroyFn);
            dir_mutex.lock();
            finishRouteRetireLocked(route_id);
            dir_mutex.unlock();
            s.allocator.destroy(s);
        }

        fn releaseShardPages(
            s: *Shard,
            destroy_ctx: anytype,
            comptime destroyFn: anytype,
        ) void {
            var cur_page = s.pages_head;
            while (cur_page) |page| {
                const meta = &page_metas[page.page_id];
                var i: usize = 0;
                while (i < SLOTS_PER_PAGE) : (i += 1) {
                    const prev_state = page.states[i];
                    if (prev_state == .retired) {
                        meta.stamps[i].store(packStamp(.retired, false, MAX_GEN), .release);
                        continue;
                    }
                    const gen = page.generations[i];
                    const next_stamp: u32 = switch (prev_state) {
                        .free => packStamp(.free, false, gen),
                        .reserved, .live, .revoked, .reclaiming => if (gen >= MAX_GEN) blk: {
                            page.states[i] = .retired;
                            page.retired_count += 1;
                            break :blk packStamp(.retired, false, MAX_GEN);
                        } else packStamp(.free, false, gen + 1),
                        .retired => packStamp(.retired, false, MAX_GEN),
                    };
                    const live_or_revoked = (prev_state == .live or prev_state == .revoked);
                    if (live_or_revoked) {
                        const tag = page.hasTag(@intCast(i));
                        const payload = page.payloads[i];
                        page.states[i] = .reclaiming;
                        meta.stamps[i].store(next_stamp, .release);
                        destroyFn(destroy_ctx, payload, tag);
                    } else {
                        page.states[i] = .reclaiming;
                        meta.stamps[i].store(next_stamp, .release);
                    }
                }
                cur_page = page.next_in_shard;
            }

            dir_mutex.lock();
            cur_page = s.pages_head;
            while (cur_page) |page| {
                const has_usable = page.retired_count < SLOTS_PER_PAGE;
                page_metas[page.page_id].route_plus_one.store(0, .seq_cst);
                page_ptrs[page.page_id].store(null, .release);
                if (has_usable) releasePageIdLocked(page.page_id);
                cur_page = page.next_in_shard;
            }
            dir_mutex.unlock();

            var free_page = s.pages_head;
            while (free_page) |page| {
                const next = page.next_in_shard;
                s.allocator.destroy(page);
                free_page = next;
            }
        }

        inline fn resolveLiveSnapshot(
            ref: SlotRef,
            comptime want_key: bool,
            comptime want_meta: bool,
        ) ?struct {
            key: if (want_key) Key else void,
            meta: if (want_meta) RouteMeta else void,
            route_id: u16,
        } {
            if (!initialized.load(.acquire)) return null;
            if (ref.page_id >= Config.max_pages) return null;

            const pm = &page_metas[ref.page_id];
            const wanted = packStamp(.live, ref.tag, ref.generation);
            if (pm.stamps[ref.offset].load(.acquire) != wanted) return null;

            const route_raw = pm.route_plus_one.load(.acquire);
            if (route_raw == 0 or route_raw - 1 >= Config.max_routes) return null;
            const route_id: u16 = @intCast(route_raw - 1);

            const rm = &route_metas[route_id];
            const epoch_before = rm.epoch.load(.acquire);
            if ((epoch_before & 1) != 0) return null;
            if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
            const raw_key = if (want_key) loadRawRouteKey(rm) else undefined;
            const raw_meta = if (want_meta) loadRawMeta(rm) else undefined;

            if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
            if (rm.epoch.load(.acquire) != epoch_before) return null;
            if (pm.route_plus_one.load(.acquire) != route_raw) return null;
            if (pm.stamps[ref.offset].load(.acquire) != wanted) return null;

            return .{
                .key = if (want_key) decodeWords(Key, raw_key) else {},
                .meta = if (want_meta) decodeWords(RouteMeta, raw_meta) else {},
                .route_id = route_id,
            };
        }

        pub fn resolveMetadata(ref: SlotRef) ?ResolvedMeta {
            const snap = resolveLiveSnapshot(ref, true, true) orelse return null;
            return .{
                .key = snap.key,
                .meta = snap.meta,
                .route_id = snap.route_id,
                .page_id = ref.page_id,
                .offset = ref.offset,
                .generation = ref.generation,
                .tag = ref.tag,
            };
        }

        /// Resolve only the owning route key for a live SlotRef without copying RouteMeta words.
        pub inline fn keyForLiveRef(ref: SlotRef) ?Key {
            const snap = resolveLiveSnapshot(ref, true, false) orelse return null;
            return snap.key;
        }

        /// Resolve only the owning RouteMeta for a live SlotRef without copying metadata outside the route slot.
        pub inline fn metaForLiveRef(ref: SlotRef) ?RouteMeta {
            const snap = resolveLiveSnapshot(ref, false, true) orelse return null;
            return snap.meta;
        }

        pub fn routeMeta(key: Key) ?RouteMeta {
            if (!initialized.load(.acquire)) return null;
            const route_id: u16 = blk: {
                if (comptime Config.direct_route_cap > 0) {
                    if (keyIsDirect(key)) |idx| {
                        const raw = direct_routes_plus_one[idx].load(.acquire);
                        if (raw == 0 or raw - 1 >= Config.max_routes) return null;
                        break :blk raw - 1;
                    }
                }
                dir_mutex.lock();
                defer dir_mutex.unlock();
                if (!initialized.load(.monotonic)) return null;
                break :blk overflow_routes.get(key) orelse return null;
            };
            const rm = &route_metas[route_id];
            const epoch_before = rm.epoch.load(.acquire);
            if ((epoch_before & 1) != 0) return null;
            if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
            const raw_key = loadRawRouteKey(rm);
            const raw_meta = loadRawMeta(rm);
            if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
            if (rm.epoch.load(.acquire) != epoch_before) return null;
            if (!std.meta.eql(decodeWords(Key, raw_key), key)) return null;
            return decodeWords(RouteMeta, raw_meta);
        }

        pub fn shardForKey(key: Key) ?*Shard {
            if (!initialized.load(.acquire)) return null;
            if (comptime Config.direct_route_cap > 0) {
                if (keyIsDirect(key)) |idx| {
                    const raw = direct_routes_plus_one[idx].load(.acquire);
                    if (raw == 0 or raw - 1 >= Config.max_routes) return null;
                    const rm = &route_metas[raw - 1];
                    const epoch_before = rm.epoch.load(.acquire);
                    if ((epoch_before & 1) != 0) return null;
                    if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
                    const raw_key = loadRawRouteKey(rm);
                    const addr = rm.shard_ptr.load(.acquire);
                    if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
                    if (rm.epoch.load(.acquire) != epoch_before) return null;
                    if (!std.meta.eql(decodeWords(Key, raw_key), key)) return null;
                    return if (addr == 0) null else @ptrFromInt(addr);
                }
            }
            dir_mutex.lock();
            defer dir_mutex.unlock();
            if (!initialized.load(.monotonic)) return null;
            const route_id = routeIdForKeyLocked(key) orelse return null;
            const rm = &route_metas[route_id];
            if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
            const addr = rm.shard_ptr.load(.acquire);
            return if (addr == 0) null else @ptrFromInt(addr);
        }

        /// Resolve a slot ref and its owning shard, page, and route metadata.
        /// Caller must ensure external lifetime protection (e.g. verify owner thread via `metaForLiveRef` first) so the underlying Page/Shard cannot be freed concurrently.
        pub fn shardForRef(ref: SlotRef) ?FoundSlot {
            return shardForRefImpl(ref, false, 0);
        }

        /// Like `shardForRef`, but returns null unless the route's `owner_thread_id` equals `owner_thread_id`. The owner is compared inside the same epoch-validated snapshot and before any page memory is touched, so a caller that is the owner thread cannot race the teardown that frees that page.
        pub fn shardForRefIfOwner(ref: SlotRef, owner_thread_id: u64) ?FoundSlot {
            comptime {
                if (!@hasField(RouteMeta, "owner_thread_id")) {
                    @compileError("paged_slab shardForRefIfOwner requires an `owner_thread_id` RouteMeta field");
                }
            }
            return shardForRefImpl(ref, true, owner_thread_id);
        }

        inline fn shardForRefImpl(ref: SlotRef, comptime check_owner: bool, owner_thread_id: u64) ?FoundSlot {
            if (!initialized.load(.acquire)) return null;
            if (ref.page_id >= Config.max_pages) return null;

            const pm = &page_metas[ref.page_id];
            const wanted = packStamp(.live, ref.tag, ref.generation);
            if (pm.stamps[ref.offset].load(.acquire) != wanted) return null;

            const route_raw = pm.route_plus_one.load(.acquire);
            if (route_raw == 0 or route_raw - 1 >= Config.max_routes) return null;
            const rm = &route_metas[route_raw - 1];
            const epoch_before = rm.epoch.load(.acquire);
            if ((epoch_before & 1) != 0) return null;
            if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
            const raw_key = loadRawRouteKey(rm);
            const raw_meta = loadRawMeta(rm);
            const addr = rm.shard_ptr.load(.acquire);
            if (addr == 0) return null;

            if (rm.state.load(.acquire) != @backingInt(RouteState.open)) return null;
            if (rm.epoch.load(.acquire) != epoch_before) return null;
            if (pm.route_plus_one.load(.acquire) != route_raw) return null;
            if (pm.stamps[ref.offset].load(.acquire) != wanted) return null;
            const meta = decodeWords(RouteMeta, raw_meta);
            if (check_owner and @as(u64, meta.owner_thread_id) != owner_thread_id) return null;

            const page = page_ptrs[ref.page_id].load(.acquire) orelse return null;
            if (page.states[ref.offset] != .live or page.hasTag(ref.offset) != ref.tag or page.generations[ref.offset] != ref.generation) {
                return null;
            }
            return .{
                .shard = @ptrFromInt(addr),
                .page = page,
                .page_id = ref.page_id,
                .offset = ref.offset,
                .key = decodeWords(Key, raw_key),
                .meta = meta,
            };
        }

        pub fn reserveSlotForKey(key: Key) ReserveError!SlotRef {
            const shard = shardForKey(key) orelse return error.HandleExhausted;
            return shard.reserveSlot();
        }

        pub fn commitReservedSlot(ref: SlotRef, value: T) CommitError!void {
            if (!initialized.load(.acquire)) return error.RegistryUnavailable;
            if (ref.tag) return error.InvalidReservation;
            const page = if (ref.page_id < Config.max_pages) (page_ptrs[ref.page_id].load(.acquire) orelse return error.InvalidReservation) else return error.InvalidReservation;
            if (page.states[ref.offset] != .reserved or page.generations[ref.offset] != ref.generation) {
                return error.InvalidReservation;
            }
            const route_raw = page_metas[ref.page_id].route_plus_one.load(.acquire);
            if (route_raw == 0 or route_raw - 1 >= Config.max_routes) return error.InvalidReservation;
            const rm = &route_metas[route_raw - 1];
            const addr = rm.shard_ptr.load(.acquire);
            if (addr == 0) return error.InvalidReservation;
            const shard: *Shard = @ptrFromInt(addr);

            page.payloads[ref.offset] = value;
            page.pins[ref.offset] = 0;
            page.states[ref.offset] = .live;
            page.setTag(ref.offset, false);
            page.setReserved(ref.offset, false);
            shard.live_count += 1;

            page_metas[ref.page_id].stamps[ref.offset].store(
                packStamp(.live, false, ref.generation),
                .release,
            );
        }

        pub fn cancelReservedSlot(ref: SlotRef) void {
            if (!initialized.load(.acquire)) return;
            if (ref.tag) return;
            if (ref.page_id >= Config.max_pages) return;
            const page = page_ptrs[ref.page_id].load(.acquire) orelse return;
            if (page.states[ref.offset] != .reserved or page.generations[ref.offset] != ref.generation) return;

            const route_raw = page_metas[ref.page_id].route_plus_one.load(.acquire);
            if (route_raw == 0 or route_raw - 1 >= Config.max_routes) return;
            const rm = &route_metas[route_raw - 1];
            const addr = rm.shard_ptr.load(.acquire);
            if (addr == 0) return;
            const shard: *Shard = @ptrFromInt(addr);

            page.states[ref.offset] = .reclaiming;
            shard.finishReclaim(ref.page_id, ref.offset);
        }

        pub fn isReservedSlot(ref: SlotRef) bool {
            if (!initialized.load(.acquire)) return false;
            if (ref.tag or ref.page_id >= Config.max_pages) return false;
            return page_metas[ref.page_id].stamps[ref.offset].load(.acquire) ==
                packStamp(.reserved, false, ref.generation);
        }

        pub inline fn fromOpaque(ptr: ?*anyopaque) ?*Shard {
            const raw = ptr orelse return null;
            return @ptrCast(@alignCast(raw));
        }

        pub inline fn pagePtr(page_id: u16) ?*Page {
            if (page_id >= Config.max_pages) return null;
            return page_ptrs[page_id].load(.acquire);
        }

        fn requireTestBuild(comptime name: []const u8) void {
            if (!builtin.is_test) @compileError("paged_slab " ++ name ++ " is available only in test builds");
        }

        pub fn markRevokedAndStamp(page: *Page, offset: u6, gen: Gen, tag: bool) void {
            comptime requireTestBuild("markRevokedAndStamp");
            page.states[offset] = .revoked;
            page_metas[page.page_id].stamps[offset].store(packStamp(.revoked, tag, gen), .release);
        }

        pub fn restoreLiveAndDecrementPinForTesting(page: *Page, offset: u6) void {
            comptime requireTestBuild("restoreLiveAndDecrementPinForTesting");
            page.states[offset] = .live;
            if (page.pins[offset] > 0) page.pins[offset] -= 1;
            page_metas[page.page_id].stamps[offset].store(
                packStamp(.live, page.hasTag(offset), page.generations[offset]),
                .release,
            );
        }

        pub fn setSlotGenerationForTesting(ref: SlotRef, new_gen: Gen) ?SlotRef {
            comptime requireTestBuild("setSlotGenerationForTesting");
            const found = shardForRef(ref) orelse return null;
            found.page.generations[found.offset] = new_gen;
            page_metas[ref.page_id].stamps[found.offset].store(
                packStamp(.live, ref.tag, new_gen),
                .release,
            );
            return .{
                .page_id = ref.page_id,
                .offset = ref.offset,
                .generation = new_gen,
                .tag = ref.tag,
            };
        }
    };
}
