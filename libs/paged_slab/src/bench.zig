//! Standalone benchmark for paged_slab owner alloc/lookup/revoke and cross-thread metadata validation.

const std = @import("std");
const paged_slab = @import("paged_slab");

const BenchMeta = struct {
    tid: u64,
};

const Dir = paged_slab.Directory(u64, BenchMeta, .{
    .max_pages = 512,
    .max_routes = 64,
    .direct_route_cap = 64,
});

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn noopDestroy(_: void, _: u64, _: bool) void {}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    Dir.init(allocator);
    defer Dir.deinit();

    const shard = Dir.createShard(allocator, 0, .{ .tid = 1 }) orelse return error.OutOfMemory;
    defer {
        const detached = Dir.detachShard(0, shard);
        Dir.retireDetachedShard(detached, null, {}, noopDestroy);
    }

    const iters: usize = 5_000_000;
    const ref = try shard.allocLive(1234, false);

    {
        var acc: u64 = 0;
        const start = nowNs();
        for (0..iters) |_| {
            const p = shard.pinLive(ref).?;
            acc +%= p.value;
            _ = Dir.Shard.unpinShouldReclaim(p);
        }
        const elapsed = nowNs() - start;
        std.mem.doNotOptimizeAway(acc);
        std.debug.print("paged_slab.pinLive+unpin: {d:.3} ns/op\n", .{@as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(iters))});
    }

    {
        var acc: u64 = 0;
        const start = nowNs();
        for (0..iters) |_| {
            const meta = Dir.resolveMetadata(ref).?;
            acc +%= meta.meta.tid;
        }
        const elapsed = nowNs() - start;
        std.mem.doNotOptimizeAway(acc);
        std.debug.print("paged_slab.resolveMetadata: {d:.3} ns/op\n", .{@as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(iters))});
    }

    {
        var acc: u64 = 0;
        const start = nowNs();
        for (0..iters) |i| {
            const item = try shard.allocLive(i, false);
            switch (shard.beginRevoke(item)) {
                .reclaim => |r| {
                    acc +%= r.value;
                    shard.finishReclaim(item.page_id, item.offset);
                },
                else => unreachable,
            }
        }
        const elapsed = nowNs() - start;
        std.mem.doNotOptimizeAway(acc);
        std.debug.print("paged_slab.allocLive+revoke: {d:.3} ns/op\n", .{@as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(iters))});
    }
}
