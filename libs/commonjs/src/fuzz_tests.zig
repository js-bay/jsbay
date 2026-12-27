//! Stateful Smith fuzzer for commonjs.Registry reentrancy, cycle resolution, and OOM rollback invariants.

const std = @import("std");
const commonjs = @import("root.zig");

const FuzzOps = struct {
    const Cell = struct {
        refs: usize = 0,
        exports: ?*Cell = null,
        in_pool: bool = false,
    };

    const FaultMode = enum(u8) {
        none,
        oom_exports,
        oom_module,
        fail_execute,
        missing_load,
        reenter_load,
        reenter_exports,
        reenter_module,
        clear_during_execute,
        inspect_cycle,
    };

    const Probe = struct {
        allocator: std.mem.Allocator,
        registry: *commonjs.Registry(FuzzOps),
        live_cells: std.ArrayListUnmanaged(*Cell) = .empty,
        fault: FaultMode = .none,
        reenter_target: usize = 0,
        depth: u8 = 0,

        fn deinit(self: *Probe) void {
            for (self.live_cells.items) |cell| {
                std.debug.assert(cell.refs == 0);
                self.allocator.destroy(cell);
            }
            self.live_cells.deinit(self.allocator);
        }

        fn allocCell(self: *Probe) error{OutOfMemory}!*Cell {
            const cell = try self.allocator.create(Cell);
            errdefer self.allocator.destroy(cell);
            cell.* = .{ .refs = 1, .exports = null, .in_pool = true };
            try self.live_cells.append(self.allocator, cell);
            return cell;
        }
    };

    pub const Context = *Probe;
    pub const Value = *Cell;

    pub fn newExports(ctx: Context) error{OutOfMemory}!Value {
        if (ctx.fault == .oom_exports) {
            ctx.fault = .none;
            return error.OutOfMemory;
        }
        if (ctx.fault == .reenter_exports and ctx.depth < 3) {
            ctx.fault = .none;
            try triggerReenter(ctx);
        }
        return ctx.allocCell();
    }

    pub fn retain(_: Context, value: Value) Value {
        std.debug.assert(value.refs > 0);
        value.refs += 1;
        return value;
    }

    pub fn release(ctx: Context, value: Value) void {
        std.debug.assert(value.refs > 0);
        value.refs -= 1;
        if (value.refs == 0) {
            if (value.exports) |exp| {
                value.exports = null;
                release(ctx, exp);
            }
        }
    }

    pub fn newModule(ctx: Context, exports: Value) error{OutOfMemory}!Value {
        if (ctx.fault == .oom_module) {
            ctx.fault = .none;
            return error.OutOfMemory;
        }
        if (ctx.fault == .reenter_module and ctx.depth < 3) {
            ctx.fault = .none;
            try triggerReenter(ctx);
        }
        const mod = try ctx.allocCell();
        mod.exports = retain(ctx, exports);
        return mod;
    }

    pub fn readExports(ctx: Context, module: Value) error{CallFailed}!Value {
        return retain(ctx, module.exports.?);
    }

    fn execute(ctx: Context, alloc: std.mem.Allocator, _: []const u8, id: []const u8, _: []const u8, initial: Value, module: Value) commonjs.ExecutionError!Value {
        std.debug.assert(module.exports.? == initial);
        const mode = ctx.fault;
        if (mode == .inspect_cycle and ctx.depth < 3) {
            ctx.fault = .none;
            ctx.depth += 1;
            defer ctx.depth -= 1;
            const vtable = commonjs.LoaderVTable{ .load = load };
            const loader = commonjs.Loader{ .vtable = &vtable, .user_data = ctx };
            const partial = ctx.registry.require(ctx, alloc, &loader, execute, id, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CallFailed,
            };
            release(ctx, partial);
        } else if (mode == .clear_during_execute) {
            ctx.fault = .none;
            ctx.registry.clear(ctx);
        } else if (mode == .fail_execute) {
            ctx.fault = .none;
            return error.Compile;
        }
        return ctx.allocCell();
    }

    fn triggerReenter(ctx: Context) error{OutOfMemory}!void {
        ctx.depth += 1;
        defer ctx.depth -= 1;
        const names = [_][]const u8{ "m0", "m1", "m2", "m3", "m4" };
        const target = names[ctx.reenter_target % names.len];
        const vtable = commonjs.LoaderVTable{ .load = load };
        const loader = commonjs.Loader{ .vtable = &vtable, .user_data = ctx };
        const val = ctx.registry.require(ctx, ctx.allocator, &loader, execute, target, "parent") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        release(ctx, val);
    }

    fn load(data: ?*anyopaque, _: [*:0]const u8, out: *commonjs.LoadResult) callconv(.c) bool {
        if (data) |ptr| {
            const ctx: Context = @ptrCast(@alignCast(ptr));
            if (ctx.fault == .missing_load) {
                ctx.fault = .none;
                return false;
            }
            if (ctx.fault == .reenter_load and ctx.depth < 3) {
                ctx.fault = .none;
                triggerReenter(ctx) catch return false;
            }
        }
        out.* = .{ .source = "source", .source_len = 6 };
        return true;
    }
};

fn fuzzRegistrySequence(_: void, smith: *std.testing.Smith) !void {
    var ops_buf: [64]u8 = undefined;
    const len = smith.slice(&ops_buf);
    const steps = ops_buf[0..len];

    const alloc = std.testing.allocator;
    var registry = commonjs.Registry(FuzzOps).init(alloc);
    defer registry.deinitStorage();

    var probe = FuzzOps.Probe{ .allocator = alloc, .registry = &registry };
    defer probe.deinit();

    var held: [8]?FuzzOps.Value = @splat(null);
    defer for (held) |item| if (item) |v| FuzzOps.release(&probe, v);

    const names = [_][]const u8{ "m0", "m1", "m2", "m3", "m4" };
    const vtable = commonjs.LoaderVTable{ .load = FuzzOps.load };
    const loader = commonjs.Loader{ .vtable = &vtable, .user_data = &probe };

    var i: usize = 0;
    while (i + 1 < steps.len) : (i += 2) {
        const op = steps[i] % 4;
        const arg = steps[i + 1];
        switch (op) {
            0, 1 => {
                const mod_name = names[arg % names.len];
                const fault_idx = (arg >> 3) % 10;
                probe.fault = @fromBackingInt(@intCast(fault_idx));
                probe.reenter_target = (arg >> 6) % names.len;
                if (registry.require(&probe, alloc, &loader, FuzzOps.execute, mod_name, "root")) |val| {
                    const slot = arg % held.len;
                    if (held[slot]) |old| FuzzOps.release(&probe, old);
                    held[slot] = val;
                } else |_| {}
                probe.fault = .none;
            },
            2 => registry.clear(&probe),
            3 => {
                const slot = arg % held.len;
                if (held[slot]) |old| {
                    FuzzOps.release(&probe, old);
                    held[slot] = null;
                }
            },
            else => unreachable,
        }
    }

    registry.clear(&probe);
    for (&held) |*item| {
        if (item.*) |v| {
            FuzzOps.release(&probe, v);
            item.* = null;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), registry.in_flight);
}

fn seed(comptime body: []const u8) []const u8 {
    const Storage = struct {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, body.len))) ++ body[0..body.len].*;
    };
    return &Storage.bytes;
}

test "fuzz commonjs registry: reentrant require, clear, and OOM sequences preserve refcounts" {
    try std.testing.fuzz({}, fuzzRegistrySequence, .{
        .corpus = &.{
            seed(""),
            seed("\x00\x00\x00\x01\x02\x00\x03\x00"),
            seed("\x00\x40\x01\x48\x02\x00\x00\x20"),
            seed("\x00\x10\x00\x18\x00\x28\x02\x00"),
        },
    });
}
