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
