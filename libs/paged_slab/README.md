# paged_slab

`paged_slab` is a generic 64-slot structure-of-arrays (`SoA`) paged generational slab directory with lock-free cross-thread metadata validation. It depends on `wake_loop` and the Zig standard library, and contains no JavaScript engine or host bridge dependencies.

## Design

- **Sharded 64-slot SoA pages (`Page`)**: Each route key owns an isolated `Shard` whose slots live in stable 64-slot `Page` allocations with separate `payloads`, `pins`, `next_free`, `states`, and `generations` arrays plus 64-bit `tag_mask` and `reserved_mask` bitsets.
- **Static metadata tables (`PageMeta`, `RouteSlot`)**: Page slot stamps, owning route indices, route states, seqlock epochs, and caller-defined `RouteMeta` words live in static storage and are never freed, so concurrent readers validate coordinates and route metadata without dereferencing freed `Page` or `Shard` memory.
- **Generational ABA protection**: Each slot carries a `Config.gen_bits` generation counter (2 to 26 bits). Reclaimed slots advance their generation; once a slot reaches `MAX_GEN`, it transitions to `.retired` instead of wrapping.
- **Deferred revocation and pinning**: `Shard.pinLive` increments a slot's pin count while borrowed; `Shard.beginRevoke` either returns `.reclaim` immediately or returns `.deferred` until the last `Shard.unpinShouldReclaim` drops the pin count to zero, followed by `Shard.finishReclaim`.
- **Two-phase slot reservation**: `Directory.reserveSlotForKey` reserves a slot before construction, and `commitReservedSlot` or `cancelReservedSlot` finalizes or rolls back the reservation.

## Configuration

`Directory(comptime T: type, comptime RouteMeta: type, comptime Config: DirectoryConfig)` specializes one directory namespace:

- `Key: type = i32`: Route lookup key (at most 64 bytes). Integer keys in `0 ..< direct_route_cap` use lock-free direct atomic lookup; other keys use an overflow map.
- `max_pages: usize = 8192`: Maximum static page slots (`1 .. 16384`).
- `max_routes: usize = 8192`: Maximum concurrent route slots (`1 .. 65534`).
- `direct_route_cap: usize = 4096`: Direct integer-indexed route table capacity (`0` disables direct indexing).
- `gen_bits: u6 = 25`: Generation bit width per slot (`2 .. 26`).
- `RouteMeta`: Caller-defined metadata stored per route (at most 64 bytes).

## Usage

```zig
const std = @import("std");
const paged_slab = @import("paged_slab");

const RouteMeta = struct {
    gen: u64,
    tid: u64,
};

const Dir = paged_slab.Directory(u64, RouteMeta, .{
    .max_pages = 512,
    .max_routes = 64,
    .direct_route_cap = 64,
    .gen_bits = 25,
});

pub fn example(allocator: std.mem.Allocator) !void {
    Dir.init(allocator);
    defer Dir.deinit();

    const shard = Dir.createShard(allocator, 1, .{ .gen = 1, .tid = 42 }) orelse return error.OutOfMemory;
    const ref = try shard.allocLive(777, false);

    if (Dir.resolveMetadata(ref)) |resolved| {
        _ = resolved.meta;
    }

    switch (shard.beginRevoke(ref)) {
        .reclaim => |item| {
            _ = item.value;
            shard.finishReclaim(ref.page_id, ref.offset);
        },
        .deferred, .not_found => {},
    }

    const detached = Dir.detachShard(1, shard);
    Dir.retireDetachedShard(detached, null, {}, struct {
        fn destroy(_: void, _: u64, _: bool) void {}
    }.destroy);
}
```

## Testing and benchmarks

Run the package tests, benchmarks, and formatting check from `libs/paged_slab`:

```sh
zig build test
zig build bench
zig build test-fmt
```
