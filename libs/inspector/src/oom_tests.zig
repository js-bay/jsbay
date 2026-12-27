//! Allocation-failure sweeps for the Inspector object table.
//!
//! The host counts every engine value reference, so each sweep also proves that a failed retain hands its duplicate back and that the table's maps never disagree about which objects exist.

const std = @import("std");
const inspector = @import("inspector");
const testing = std.testing;

const SpinMutex = struct {
    locked: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *SpinMutex) void {
        std.debug.assert(!self.locked.load(.monotonic));
    }

    pub fn lock(self: *SpinMutex) void {
        while (self.locked.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    pub fn unlock(self: *SpinMutex) void {
        self.locked.store(false, .release);
    }
};

const Engine = struct {
    live_references: isize = 0,
};

const CountingHost = struct {
    pub const sync = struct {
        pub const Mutex = SpinMutex;
    };
    pub const backend = struct {
        pub const ActiveEngine = struct {
            pub const Context = *Engine;
            pub const Value = usize;

            pub fn dupValue(ctx: Context, value: Value) Value {
                ctx.live_references += 1;
                return value;
            }

            pub fn freeValue(ctx: Context, _: Value) void {
                ctx.live_references -= 1;
            }
        };
    };
};

const ObjectTable = inspector.modules.object_table(CountingHost).ObjectTable;

const Op = enum { retain_grouped, retain_plain, retain_console, retain_console_child, grant_lease };
const op_count = std.enums.values(Op).len;

const Hits = struct {
    runs: usize = 0,
    completed: usize = 0,
    failed: [op_count]usize = @splat(0),
};

fn expectConsistent(table: *ObjectTable, engine: *const Engine) !void {
    try testing.expectEqual(@as(isize, @intCast(table.entries.count())), engine.live_references);
    var groups = table.groups.keyIterator();
    while (groups.next()) |id| try testing.expect(table.entries.contains(id.*));
    var objects = table.console_objects.keyIterator();
    while (objects.next()) |id| try testing.expect(table.entries.contains(id.*));
    var cache = table.console_cache.keyIterator();
    while (cache.next()) |id| try testing.expect(table.console_objects.contains(id.*));
}

const Snapshot = struct {
    entries: usize,
    groups: usize,
    console_objects: usize,
    console_cache: usize,
    console_leases: usize,
    leased_ids: usize,
    closed_sessions: usize,
    live_refs: isize,

    fn take(table: *const ObjectTable, engine: *const Engine) Snapshot {
        var leased_ids: usize = 0;
        var closed_sessions: usize = 0;
        var sessions = table.console_leases.valueIterator();
        while (sessions.next()) |set| {
            leased_ids += set.ids.count();
            if (set.closed) closed_sessions += 1;
        }
        return .{
            .entries = table.entries.count(),
            .groups = table.groups.count(),
            .console_objects = table.console_objects.count(),
            .console_cache = table.console_cache.count(),
            .console_leases = table.console_leases.count(),
            .leased_ids = leased_ids,
            .closed_sessions = closed_sessions,
            .live_refs = engine.live_references,
        };
    }

    fn expectEqual(before: Snapshot, table: *const ObjectTable, engine: *const Engine) !void {
        const after = Snapshot.take(table, engine);
        try testing.expectEqual(before.entries, after.entries);
        try testing.expectEqual(before.groups, after.groups);
        try testing.expectEqual(before.console_objects, after.console_objects);
        try testing.expectEqual(before.console_cache, after.console_cache);
        try testing.expectEqual(before.console_leases, after.console_leases);
        try testing.expectEqual(before.leased_ids, after.leased_ids);
        try testing.expectEqual(before.closed_sessions, after.closed_sessions);
        try testing.expectEqual(before.live_refs, after.live_refs);
    }
};

fn failedAt(table: *ObjectTable, engine: *const Engine, before: Snapshot, hits: *Hits, op: Op) anyerror {
    hits.failed[@backingInt(op)] += 1;
    before.expectEqual(table, engine) catch |err| return err;
    expectConsistent(table, engine) catch |err| return err;
    return error.OutOfMemory;
}

fn scenario(table: *ObjectTable, engine: *Engine, hits: *Hits) !void {
    // The first retain on each map allocates its storage, so the order below makes every entry point fail at least once.
    var before = Snapshot.take(table, engine);
    const plain = table.retain(engine, 12, null) orelse return failedAt(table, engine, before, hits, .retain_plain);
    try expectConsistent(table, engine);
    before = Snapshot.take(table, engine);
    const grouped = table.retain(engine, 11, "group") orelse return failedAt(table, engine, before, hits, .retain_grouped);
    try expectConsistent(table, engine);
    // More objects than one small hash map holds, so later retains and the lease grant must grow their maps.
    var console_ids: [8]u64 = undefined;
    for (&console_ids, 0..) |*id, i| {
        before = Snapshot.take(table, engine);
        id.* = table.retainConsole(engine, 20 + i, if (i == 0) "console-group" else null) orelse return failedAt(table, engine, before, hits, .retain_console);
        try expectConsistent(table, engine);
    }
    before = Snapshot.take(table, engine);
    const child_a = table.retainConsoleChild(engine, 7, 15) orelse return failedAt(table, engine, before, hits, .retain_console_child);
    try expectConsistent(table, engine);
    before = Snapshot.take(table, engine);
    const child_b = table.retainConsoleChild(engine, 8, 16) orelse return failedAt(table, engine, before, hits, .retain_console_child);
    try expectConsistent(table, engine);

    before = Snapshot.take(table, engine);
    table.grantConsoleLease(7, &console_ids) catch |err| {
        if (err != error.OutOfMemory) return err;
        // A failed grant reserves capacity before inserting anything, so the session keeps exactly the lease it already held.
        const held = table.console_leases.getPtr(7) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, 1), held.ids.count());
        try testing.expect(held.ids.contains(child_a));
        return failedAt(table, engine, before, hits, .grant_lease);
    };
    try expectConsistent(table, engine);
    for (console_ids) |id| try testing.expect(table.getForSession(7, id) != null);
    try testing.expect(table.getForSession(7, child_a) != null);
    try testing.expect(table.getForSession(8, child_b) != null);
    try testing.expect(table.getForSession(8, console_ids[0]) == null);

    try testing.expect(table.release(engine, grouped));
    try testing.expectEqual(@as(usize, 0), table.releaseGroup(engine, "group"));
    table.releaseConsoleSession(engine, 7);
    try expectConsistent(table, engine);
    table.releaseConsoleCache(engine, &console_ids);
    try expectConsistent(table, engine);
    table.discardConsole(engine);
    try expectConsistent(table, engine);
    try testing.expect(table.get(plain) != null);
}

fn exerciseObjectTable(allocator: std.mem.Allocator, hits: *Hits) !void {
    hits.runs += 1;
    var engine = Engine{};
    var table = ObjectTable.init(allocator);
    const outcome = scenario(&table, &engine, hits);
    table.deinit(&engine);
    try testing.expectEqual(@as(isize, 0), engine.live_references);
    try outcome;
    hits.completed += 1;
}

test "object table releases every partial allocation failure" {
    var hits = Hits{};
    try testing.checkAllAllocationFailures(testing.allocator, exerciseObjectTable, .{&hits});
    try testing.expect(hits.completed >= 1);
    // Each retaining entry point must have been failed at least once, otherwise the sweep proves nothing about it.
    for (std.enums.values(Op)) |op| try testing.expect(hits.failed[@backingInt(op)] > 0);
}
