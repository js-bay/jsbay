//! Standalone tests and shrunk-generation ABA fuzzing for paged_slab.

const std = @import("std");
const paged_slab = @import("paged_slab");

const TestMeta = struct {
    gen: u64,
    tid: u64,
};

const TestDir = paged_slab.Directory(u64, TestMeta, .{
    .gen_bits = 4,
    .max_pages = 32,
    .max_routes = 32,
    .direct_route_cap = 16,
});

const DestroyCounter = struct {
    count: usize = 0,
    last_value: u64 = 0,

    fn destroy(self: *DestroyCounter, val: u64, tag: bool) void {
        if (!tag) {
            self.count += 1;
            self.last_value = val;
        }
    }
};

test "paged_slab: reserve, commit, cancel, pin, revoke, unpin, and generation retirement" {
    TestDir.init(std.testing.allocator);
    defer TestDir.deinit();

    const shard = TestDir.createShard(std.testing.allocator, 1, .{ .gen = 100, .tid = 42 }).?;

    const res_ref = try TestDir.reserveSlotForKey(1);
    try std.testing.expect(TestDir.isReservedSlot(res_ref));
    try std.testing.expect(TestDir.resolveMetadata(res_ref) == null);
    try TestDir.commitReservedSlot(res_ref, 777);
    try std.testing.expect(!TestDir.isReservedSlot(res_ref));

    const meta = TestDir.resolveMetadata(res_ref) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 1), meta.key);
    try std.testing.expectEqual(@as(u64, 100), meta.meta.gen);
    try std.testing.expectEqual(@as(u64, 42), meta.meta.tid);
    try std.testing.expect(!meta.tag);

    const cancel_ref = try TestDir.reserveSlotForKey(1);
    TestDir.cancelReservedSlot(cancel_ref);
    try std.testing.expect(TestDir.resolveMetadata(cancel_ref) == null);

    const pin = shard.pinLive(res_ref) orelse return error.TestUnexpectedResult;
    try std.testing.expect(shard.beginRevoke(res_ref) == .deferred);
    try std.testing.expect(TestDir.resolveMetadata(res_ref) == null);
    var dc = DestroyCounter{};
    if (TestDir.Shard.unpinShouldReclaim(pin)) |item| {
        dc.destroy(item.value, item.tag);
        shard.finishReclaim(pin.page_id, pin.offset);
    }
    try std.testing.expectEqual(@as(usize, 1), dc.count);
    try std.testing.expectEqual(@as(u64, 777), dc.last_value);

    const detached = TestDir.detachShard(1, shard);
    TestDir.retireDetachedShard(detached, null, &dc, DestroyCounter.destroy);

    const shard2 = TestDir.createShard(std.testing.allocator, 1, .{ .gen = 101, .tid = 42 }).?;
    const reused_ref = try shard2.allocLive(888, false);
    try std.testing.expectEqual(res_ref.page_id, reused_ref.page_id);
    try std.testing.expectEqual(res_ref.offset, reused_ref.offset);
    try std.testing.expect(reused_ref.generation > res_ref.generation);
    try std.testing.expect(TestDir.resolveMetadata(res_ref) == null);
    try std.testing.expect(shard2.lookupLive(res_ref) == null);
    const detached2 = TestDir.detachShard(1, shard2);
    TestDir.retireDetachedShard(detached2, null, &dc, DestroyCounter.destroy);
}

test "paged_slab: shrunk-generation fuzzing prevents ABA, double free, and tagged skips" {
    TestDir.init(std.testing.allocator);
    defer TestDir.deinit();

    const Record = struct {
        ref: TestDir.SlotRef,
        expected: u64,
        tag: bool,
        alive: bool,
        pin: ?TestDir.Pin,
    };

    var prng = std.Random.DefaultPrng.init(0x5A17_C0DE);
    const rng = prng.random();

    var inst_id: i32 = 1;
    var gen: u64 = 1;
    var shard = TestDir.createShard(std.testing.allocator, inst_id, .{ .gen = gen, .tid = 1 }).?;
    var active: std.ArrayListUnmanaged(Record) = .empty;
    defer active.deinit(std.testing.allocator);

    var live_expected: usize = 0;
    var destroyed_expected: usize = 0;
    var dc = DestroyCounter{};

    var step: usize = 0;
    while (step < 1500) : (step += 1) {
        const op = rng.uintLessThan(u8, 100);
        if (op < 35 and active.items.len < 120) {
            const val: u64 = rng.intRangeAtMost(u64, 1, 999);
            const tag = rng.boolean();
            if (shard.allocLive(val, tag)) |ref| {
                if (!tag) live_expected += 1;
                try active.append(std.testing.allocator, .{
                    .ref = ref,
                    .expected = val,
                    .tag = tag,
                    .alive = true,
                    .pin = null,
                });
            } else |_| {}
        } else if (op < 55 and active.items.len > 0) {
            const idx = rng.uintLessThan(usize, active.items.len);
            const rec = &active.items[idx];
            if (rec.pin == null) {
                const pinned = shard.pinLive(rec.ref);
                if (rec.alive) {
                    try std.testing.expect(pinned != null);
                    try std.testing.expectEqual(rec.expected, pinned.?.value);
                    rec.pin = pinned;
                } else {
                    try std.testing.expect(pinned == null);
                }
            } else {
                const pin = rec.pin.?;
                rec.pin = null;
                if (TestDir.Shard.unpinShouldReclaim(pin)) |item| {
                    if (!item.tag) {
                        dc.destroy(item.value, item.tag);
                        destroyed_expected += 1;
                    }
                    shard.finishReclaim(pin.page_id, pin.offset);
                }
            }
        } else if (op < 80 and active.items.len > 0) {
            const idx = rng.uintLessThan(usize, active.items.len);
            const rec = &active.items[idx];
            const res = shard.beginRevoke(rec.ref);
            if (rec.alive) {
                rec.alive = false;
                switch (res) {
                    .not_found => return error.TestUnexpectedResult,
                    .deferred => {},
                    .reclaim => |item| {
                        if (!item.tag) {
                            dc.destroy(item.value, item.tag);
                            destroyed_expected += 1;
                        }
                        shard.finishReclaim(rec.ref.page_id, rec.ref.offset);
                    },
                }
            } else {
                try std.testing.expect(res == .not_found);
            }
        } else if (op < 95 and active.items.len > 0) {
            const idx = rng.uintLessThan(usize, active.items.len);
            const rec = &active.items[idx];
            const meta = TestDir.resolveMetadata(rec.ref);
            if (rec.alive) {
                try std.testing.expect(meta != null);
                try std.testing.expectEqual(inst_id, meta.?.key);
            } else {
                try std.testing.expect(meta == null);
            }
        } else if (step % 250 == 0) {
            for (active.items) |*rec| {
                if (rec.pin) |pin| {
                    rec.pin = null;
                    if (TestDir.Shard.unpinShouldReclaim(pin)) |item| {
                        if (!item.tag) {
                            dc.destroy(item.value, item.tag);
                            destroyed_expected += 1;
                        }
                        shard.finishReclaim(pin.page_id, pin.offset);
                    }
                }
            }
            const detached = TestDir.detachShard(inst_id, shard);
            TestDir.retireDetachedShard(detached, null, &dc, DestroyCounter.destroy);
            active.clearRetainingCapacity();
            inst_id = @mod(inst_id, 5) + 1;
            gen += 1;
            shard = TestDir.createShard(std.testing.allocator, inst_id, .{ .gen = gen, .tid = 1 }).?;
        }
    }

    for (active.items) |*rec| {
        if (rec.pin) |pin| {
            if (TestDir.Shard.unpinShouldReclaim(pin)) |item| {
                if (!item.tag) {
                    dc.destroy(item.value, item.tag);
                    destroyed_expected += 1;
                }
                shard.finishReclaim(pin.page_id, pin.offset);
            }
        }
    }
    const detached = TestDir.detachShard(inst_id, shard);
    TestDir.retireDetachedShard(detached, null, &dc, DestroyCounter.destroy);
    try std.testing.expectEqual(live_expected, dc.count);
}

test "paged_slab: LIFO free list reuses most recently freed slot and retirement counter tracks retired pages" {
    TestDir.init(std.testing.allocator);
    defer TestDir.deinit();

    const shard = TestDir.createShard(std.testing.allocator, 10, .{ .gen = 1, .tid = 1 }).?;
    const r0 = try shard.allocLive(100, false);
    const r1 = try shard.allocLive(101, false);
    const r2 = try shard.allocLive(102, false);
    try std.testing.expectEqual(@as(u6, 0), r0.offset);
    try std.testing.expectEqual(@as(u6, 1), r1.offset);
    try std.testing.expectEqual(@as(u6, 2), r2.offset);

    try std.testing.expect(shard.beginRevokeDeferredStamp(r1) == .reclaim);
    shard.finishReclaim(r1.page_id, r1.offset);
    try std.testing.expect(shard.beginRevokeDeferredStamp(r2) == .reclaim);
    shard.finishReclaim(r2.page_id, r2.offset);

    // LIFO free list pops slot 2 before slot 1.
    const reuse_a = try shard.allocLive(202, false);
    const reuse_b = try shard.allocLive(201, false);
    try std.testing.expectEqual(r2.offset, reuse_a.offset);
    try std.testing.expectEqual(r1.offset, reuse_b.offset);

    const meta = TestDir.metaForLiveRef(reuse_a) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), meta.gen);

    // Retire slot 0 and confirm page retired_count increments accurately.
    const maxed = TestDir.setSlotGenerationForTesting(r0, TestDir.MAX_GEN) orelse return error.TestUnexpectedResult;
    try std.testing.expect(shard.beginRevokeDeferredStamp(maxed) == .reclaim);
    shard.finishReclaim(maxed.page_id, maxed.offset);
    const page = TestDir.pagePtr(r0.page_id).?;
    try std.testing.expectEqual(@as(u8, 1), page.retired_count);

    var dc = DestroyCounter{};
    const detached = TestDir.detachShard(10, shard);
    TestDir.retireDetachedShard(detached, null, &dc, DestroyCounter.destroy);
}

test "paged_slab: double detachShard preserves even epoch parity for recycled route" {
    TestDir.init(std.testing.allocator);
    defer TestDir.deinit();

    const shard_a = TestDir.createShard(std.testing.allocator, 1, .{ .gen = 1, .tid = 1 }).?;
    const route_a = shard_a.route_id;
    const detached1 = TestDir.detachShard(1, shard_a);
    const detached2 = TestDir.detachShard(1, shard_a);
    try std.testing.expectEqual(detached1, detached2);

    var dc = DestroyCounter{};
    TestDir.retireDetachedShard(detached1, null, &dc, DestroyCounter.destroy);

    const shard_b = TestDir.createShard(std.testing.allocator, 2, .{ .gen = 2, .tid = 2 }).?;
    defer {
        const d = TestDir.detachShard(2, shard_b);
        TestDir.retireDetachedShard(d, null, &dc, DestroyCounter.destroy);
    }
    try std.testing.expectEqual(route_a, shard_b.route_id);
    const ref_b = try shard_b.allocLive(42, false);
    const meta_b = TestDir.resolveMetadata(ref_b) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 2), meta_b.key);
    try std.testing.expectEqual(@as(u64, 2), meta_b.meta.gen);
}

test "paged_slab: double detachShard on overflow route does not remove replacement shard" {
    const OverflowDir = paged_slab.Directory(u64, TestMeta, .{
        .Key = i32,
        .max_pages = 16,
        .max_routes = 8,
        .direct_route_cap = 0,
        .gen_bits = 4,
    });
    OverflowDir.init(std.testing.allocator);
    defer OverflowDir.deinit();

    const shard_a = OverflowDir.createShard(std.testing.allocator, 99, .{ .gen = 1, .tid = 1 }).?;
    var stale_copy = shard_a.*;
    const route_a = shard_a.route_id;
    const detached_a = OverflowDir.detachShard(99, shard_a);
    const shard_b = OverflowDir.createShard(std.testing.allocator, 99, .{ .gen = 2, .tid = 2 }).?;
    // Second detach on already-detached shard_a must not remove shard_b's overflow entry.
    _ = OverflowDir.detachShard(99, shard_a);
    try std.testing.expectEqual(shard_b, OverflowDir.shardForKey(99).?);

    // Retire shard_b then shard_a so LIFO free_route_ids hands route_a straight to shard_c with the same key;
    // detaching a stale pointer carrying route_a must check shard_ptr before touching overflow_routes.
    var dc = DestroyCounter{};
    const detached_b = OverflowDir.detachShard(99, shard_b);
    OverflowDir.retireDetachedShard(detached_b, null, &dc, DestroyCounter.destroy);
    OverflowDir.retireDetachedShard(detached_a, null, &dc, DestroyCounter.destroy);

    const shard_c = OverflowDir.createShard(std.testing.allocator, 99, .{ .gen = 3, .tid = 3 }).?;
    try std.testing.expectEqual(route_a, shard_c.route_id);
    _ = OverflowDir.detachShard(99, &stale_copy);
    try std.testing.expectEqual(shard_c, OverflowDir.shardForKey(99).?);

    const detached_c = OverflowDir.detachShard(99, shard_c);
    OverflowDir.retireDetachedShard(detached_c, null, &dc, DestroyCounter.destroy);
}

test "paged_slab: keyForLiveRef and metaForLiveRef never misroute stale ref to new owner" {
    TestDir.init(std.testing.allocator);
    defer TestDir.deinit();

    const Shared = struct {
        ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        live_hit_seen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stale_raw: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        has_stale: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        probes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        key_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        meta_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        misrouted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    };
    var shared = Shared{};

    var reader_opt: ?std.Thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Shared) void {
            s.ready.store(true, .release);
            var local_probes: usize = 0;
            var local_key_hits: usize = 0;
            var local_meta_hits: usize = 0;
            while (!s.stop.load(.acquire)) {
                if (!s.has_stale.load(.acquire)) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                const raw = s.stale_raw.load(.acquire);
                const ref: TestDir.SlotRef = .{
                    .page_id = @intCast((raw >> 6) & 0x3FFF),
                    .offset = @intCast(raw & 0x3F),
                    .generation = @intCast((raw >> 20) & TestDir.MAX_GEN),
                    .tag = false,
                };
                if (TestDir.keyForLiveRef(ref)) |k| {
                    local_key_hits += 1;
                    if (k == 200) s.misrouted.store(true, .release);
                }
                if (TestDir.metaForLiveRef(ref)) |m| {
                    local_meta_hits += 1;
                    if (m.gen == 2) s.misrouted.store(true, .release);
                }
                local_probes += 1;
                if (local_key_hits > 0 and local_meta_hits > 0) {
                    s.live_hit_seen.store(true, .release);
                }
            }
            s.probes.store(local_probes, .release);
            s.key_hits.store(local_key_hits, .release);
            s.meta_hits.store(local_meta_hits, .release);
        }
    }.run, .{&shared});
    defer {
        shared.stop.store(true, .release);
        if (reader_opt) |t| t.join();
    }

    {
        var attempts: usize = 0;
        while (!shared.ready.load(.acquire)) : (attempts += 1) {
            if (attempts >= 2_000_000) return error.TimedOut;
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
    }

    var dc = DestroyCounter{};
    // Wait until the reader thread observes both live key and meta hits before retiring the warmup shard.
    {
        const shard_live = TestDir.createShard(std.testing.allocator, 100, .{ .gen = 1, .tid = 1 }).?;
        const ref_live = try shard_live.allocLive(111, false);
        const packed_live: u32 = (@as(u32, ref_live.generation) << 20) | (@as(u32, ref_live.page_id) << 6) | @as(u32, ref_live.offset);
        shared.stale_raw.store(packed_live, .release);
        shared.has_stale.store(true, .release);
        var attempts: usize = 0;
        while (!shared.live_hit_seen.load(.acquire)) : (attempts += 1) {
            if (attempts >= 2_000_000) return error.TimedOut;
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
        const detached_live = TestDir.detachShard(100, shard_live);
        TestDir.retireDetachedShard(detached_live, null, &dc, DestroyCounter.destroy);
    }

    for (0..4000) |_| {
        const shard_a = TestDir.createShard(std.testing.allocator, 100, .{ .gen = 1, .tid = 1 }).?;
        const ref_a = try shard_a.allocLive(111, false);
        const packed_a: u32 = (@as(u32, ref_a.generation) << 20) | (@as(u32, ref_a.page_id) << 6) | @as(u32, ref_a.offset);
        shared.stale_raw.store(packed_a, .release);
        shared.has_stale.store(true, .release);

        const detached_a = TestDir.detachShard(100, shard_a);
        TestDir.retireDetachedShard(detached_a, null, &dc, DestroyCounter.destroy);

        const shard_b = TestDir.createShard(std.testing.allocator, 200, .{ .gen = 2, .tid = 2 }).?;
        _ = try shard_b.allocLive(222, false);
        const detached_b = TestDir.detachShard(200, shard_b);
        TestDir.retireDetachedShard(detached_b, null, &dc, DestroyCounter.destroy);
    }

    shared.stop.store(true, .release);
    if (reader_opt) |t| {
        t.join();
        reader_opt = null;
    }
    try std.testing.expect(shared.probes.load(.acquire) > 0);
    try std.testing.expect(shared.key_hits.load(.acquire) > 0);
    try std.testing.expect(shared.meta_hits.load(.acquire) > 0);
    try std.testing.expect(!shared.misrouted.load(.acquire));
}

const PaddedMeta = struct {
    instance_id: i32,
    owner_thread_id: u64,
    route_hint: u16,
};

const OwnerDir = paged_slab.Directory(u64, PaddedMeta, .{
    .max_pages = 16,
    .max_routes = 8,
    .direct_route_cap = 4,
    .gen_bits = 4,
});

fn poisonedPadded(comptime T: type, fields: T) T {
    var value: T = undefined;
    @memset(std.mem.asBytes(&value), 0xAA);
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        @field(value, name) = @field(fields, name);
    }
    return value;
}

test "paged_slab: route words ignore struct padding and round-trip fields" {
    const Padded = struct { a: i32, b: u64, c: u16 };
    const fields: Padded = .{ .a = -7, .b = 0x1122_3344_5566_7788, .c = 0xBEEF };

    const from_poisoned = paged_slab.encodeWords(Padded, poisonedPadded(Padded, fields));
    const from_zeroed = paged_slab.encodeWords(Padded, fields);
    try std.testing.expectEqualSlices(paged_slab.Word, &from_zeroed, &from_poisoned);

    // Every byte outside a field must be zero.
    const bytes = std.mem.sliceAsBytes(from_poisoned[0..]);
    var covered: [@sizeOf([paged_slab.wordCount(Padded)]paged_slab.Word)]bool = @splat(false);
    inline for (@typeInfo(Padded).@"struct".field_names, @typeInfo(Padded).@"struct".field_types) |name, FieldT| {
        const off = @offsetOf(Padded, name);
        for (off..off + @sizeOf(FieldT)) |i| covered[i] = true;
    }
    for (bytes, covered) |byte, is_field| {
        if (!is_field) try std.testing.expectEqual(@as(u8, 0), byte);
    }

    try std.testing.expectEqual(fields, paged_slab.decodeWords(Padded, from_poisoned));
}

test "paged_slab: route words support nested arrays, enums, bools, and optional pointers" {
    const Mode = enum(u8) { a, b, c };
    const Nested = struct { id: u8, flag: bool };
    const Mixed = struct {
        mode: Mode,
        pair: [2]Nested,
        ptr: ?*anyopaque,
        wide: u128,
        signed: i64,
    };
    var target: u8 = 0;
    const value: Mixed = .{
        .mode = .c,
        .pair = .{ .{ .id = 3, .flag = true }, .{ .id = 9, .flag = false } },
        .ptr = &target,
        .wide = (@as(u128, 1) << 100) | 5,
        .signed = -123456789,
    };
    const words = paged_slab.encodeWords(Mixed, poisonedPadded(Mixed, value));
    try std.testing.expectEqual(value, paged_slab.decodeWords(Mixed, words));
    try std.testing.expectEqual(@as(usize, 0), paged_slab.wordCount(void));
}

test "paged_slab: padded route meta round-trips through createShard and resolveMetadata" {
    OwnerDir.init(std.testing.allocator);
    defer OwnerDir.deinit();

    const shard = OwnerDir.createShard(std.testing.allocator, 2, poisonedPadded(PaddedMeta, .{
        .instance_id = -42,
        .owner_thread_id = 0xFEED_FACE_CAFE_BEEF,
        .route_hint = 513,
    })).?;
    const ref = try shard.allocLive(1, false);

    const resolved = OwnerDir.resolveMetadata(ref) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, -42), resolved.meta.instance_id);
    try std.testing.expectEqual(@as(u64, 0xFEED_FACE_CAFE_BEEF), resolved.meta.owner_thread_id);
    try std.testing.expectEqual(@as(u16, 513), resolved.meta.route_hint);
    try std.testing.expectEqual(@as(i32, 2), resolved.key);

    var dc = DestroyCounter{};
    const detached = OwnerDir.detachShard(2, shard);
    OwnerDir.retireDetachedShard(detached, null, &dc, DestroyCounter.destroy);
}

test "paged_slab: shardForRefIfOwner validates owner before exposing the shard" {
    OwnerDir.init(std.testing.allocator);
    defer OwnerDir.deinit();

    const owner: u64 = 0x1234_5678_9ABC_DEF0;
    const shard = OwnerDir.createShard(std.testing.allocator, 1, .{
        .instance_id = 1,
        .owner_thread_id = owner,
        .route_hint = 0,
    }).?;
    const ref = try shard.allocLive(77, false);

    const found = OwnerDir.shardForRefIfOwner(ref, owner) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(shard, found.shard);
    try std.testing.expectEqual(owner, found.meta.owner_thread_id);
    try std.testing.expectEqual(@as(u64, 77), found.page.payloads[ref.offset]);
    try std.testing.expect(OwnerDir.shardForRefIfOwner(ref, owner +% 1) == null);

    // The unconditional lookup keeps working for the same ref.
    try std.testing.expect(OwnerDir.shardForRef(ref) != null);

    // A stale ref never resolves, even for the right owner.
    switch (shard.beginRevoke(ref)) {
        .reclaim => shard.finishReclaim(ref.page_id, ref.offset),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(OwnerDir.shardForRefIfOwner(ref, owner) == null);

    var dc = DestroyCounter{};
    const detached = OwnerDir.detachShard(1, shard);
    OwnerDir.retireDetachedShard(detached, null, &dc, DestroyCounter.destroy);
}

test "paged_slab: reused route slot keeps metadata resolvable on every cycle" {
    OwnerDir.init(std.testing.allocator);
    defer OwnerDir.deinit();

    // Repeated create/retire cycles reuse the same route slot and advance its epoch.
    var cycle: usize = 0;
    while (cycle < 64) : (cycle += 1) {
        const shard = OwnerDir.createShard(std.testing.allocator, 1, .{
            .instance_id = @intCast(cycle),
            .owner_thread_id = cycle,
            .route_hint = 0,
        }).?;
        const ref = try shard.allocLive(cycle, false);
        const resolved = OwnerDir.resolveMetadata(ref) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, cycle), resolved.meta.owner_thread_id);
        var dc = DestroyCounter{};
        const detached = OwnerDir.detachShard(1, shard);
        OwnerDir.retireDetachedShard(detached, null, &dc, DestroyCounter.destroy);
    }
}

test "paged_slab: encodeWords and decodeWords handle under-aligned extern struct fields" {
    const UnderAligned = extern struct {
        tag: u8,
        value: u32 align(1),
    };
    const input = UnderAligned{ .tag = 0x5A, .value = 0x1234_5678 };
    const words = paged_slab.encodeWords(UnderAligned, input);
    const decoded = paged_slab.decodeWords(UnderAligned, words);
    try std.testing.expectEqual(input.tag, decoded.tag);
    try std.testing.expectEqual(input.value, decoded.value);
}

test "paged_slab: resetInPlace is allocation-free, invalidates old handles, and prevents generation wraparound" {
    const ToggleAllocator = struct {
        backing: std.mem.Allocator,
        fail: bool = false,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail) return null;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail and new_len > memory.len) return false;
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail and new_len > memory.len) return null;
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    TestDir.init(std.testing.allocator);
    defer TestDir.deinit();

    var toggle = ToggleAllocator{ .backing = std.testing.allocator };
    const shard = TestDir.createShard(toggle.allocator(), 7, .{ .gen = 1, .tid = 1 }).?;
    defer {
        toggle.fail = false;
        const detached = TestDir.detachShard(7, shard);
        var cleanup_dc = DestroyCounter{};
        TestDir.retireDetachedShard(detached, null, &cleanup_dc, DestroyCounter.destroy);
    }

    var dc = DestroyCounter{};
    const first_ref = try shard.allocLive(111, false);
    const second_ref = try shard.allocLive(222, false);
    try std.testing.expect(TestDir.resolveMetadata(first_ref) != null);

    // Block all allocations: resetInPlace must succeed without allocating and keep the shard open.
    toggle.fail = true;
    shard.resetInPlace(&dc, DestroyCounter.destroy);
    try std.testing.expectEqual(@as(usize, 2), dc.count);
    try std.testing.expect(shard.pages_head == null);
    try std.testing.expectEqual(@as(usize, 0), shard.live_count);
    try std.testing.expectEqual(shard, TestDir.shardForKey(7).?);
    try std.testing.expect(TestDir.resolveMetadata(first_ref) == null);
    try std.testing.expect(TestDir.resolveMetadata(second_ref) == null);
    try std.testing.expect(shard.lookupLive(first_ref) == null);
    // Resetting an already-empty shard is an allocation-free no-op.
    shard.resetInPlace(&dc, DestroyCounter.destroy);
    try std.testing.expectEqual(@as(usize, 2), dc.count);

    // Re-enable allocation and exhaust slot 0's 4-bit generation (MAX_GEN = 15) across repeated resets.
    //
    // Every historical handle must stay invalid and slot 0 must retire instead of wrapping around.
    toggle.fail = false;
    var seen_refs: [16]TestDir.SlotRef = undefined;
    var seen_count: usize = 0;
    seen_refs[seen_count] = first_ref;
    seen_count += 1;

    var cycle: usize = 0;
    while (cycle < 15) : (cycle += 1) {
        const ref = try shard.allocLive(1000 + cycle, false);
        if (cycle < 14) {
            try std.testing.expectEqual(first_ref.page_id, ref.page_id);
            try std.testing.expectEqual(first_ref.offset, ref.offset);
            try std.testing.expect(ref.generation > seen_refs[seen_count - 1].generation);
            seen_refs[seen_count] = ref;
            seen_count += 1;
        } else {
            // Slot 0 reached MAX_GEN and retired; allocation must move on without wrapping generation.
            try std.testing.expect(ref.page_id != first_ref.page_id or ref.offset != first_ref.offset);
        }
        for (seen_refs[0 .. seen_count - 1]) |old_ref| {
            try std.testing.expect(TestDir.resolveMetadata(old_ref) == null);
            try std.testing.expect(shard.lookupLive(old_ref) == null);
        }
        toggle.fail = true;
        shard.resetInPlace(&dc, DestroyCounter.destroy);
        toggle.fail = false;
    }
}
