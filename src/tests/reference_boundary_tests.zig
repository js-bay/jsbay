//! Weak and Rooted reference lifetime tests.

const std = @import("std");
const testing = std.testing;
const helpers = @import("test_helpers.zig");
const reference = @import("../value/reference.zig");
const engine = @import("../engine.zig");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const sync = @import("wake_loop");

const ActiveEngine = backend.ActiveEngine;
const large_count: usize = 16;

fn forceCollect(id: i32) !void {
    var i: u32 = 0;
    while (i < 12) : (i += 1) {
        try helpers.evalOk(id, "for (var __i=0; __i<5000; __i++) ({a:__i, b:[1,2,3]});");
        engine.runGc(id);
    }
}

noinline fn expectWeakLive(w: reference.Weak(reference.Local)) !void {
    try testing.expect(w.get() != null);
}

noinline fn expectWeakDead(w: reference.Weak(reference.Local)) !void {
    try testing.expect(w.get() == null);
}

fn anyWeakCleared(weaks: []const reference.Weak(reference.Local)) bool {
    for (weaks) |w| {
        if (w.get() == null) return true;
    }
    return false;
}

/// Park `{ junk: <large string> }` on `globalThis[name]`, wrap it in a Weak, drop the extracted handle, and delete the property. The returned Weak is the only remaining reference.
fn takeParkedWeak(id: i32, name: [*:0]const u8, delete_script: []const u8) !reference.Weak(reference.Local) {
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    const obj = ActiveEngine.getPropertyVal(ctx, global, name) orelse return error.NoProperty;
    var w = reference.Weak(reference.Local).init(id, obj);
    errdefer w.deinit();
    ActiveEngine.freeValue(ctx, obj);
    try helpers.evalOk(id, delete_script);
    return w;
}

fn collectLargeObjectWeaks(id: i32) ![large_count]reference.Weak(reference.Local) {
    try helpers.evalOk(id,
        \\var chunk = '.'.repeat(262144);
        \\for (var i = 0; i < 16; i++) globalThis['__lj' + i] = { junk: chunk };
    );
    var out: [large_count]reference.Weak(reference.Local) = undefined;
    var filled: usize = 0;
    errdefer while (filled > 0) {
        filled -= 1;
        out[filled].deinit();
    };
    while (filled < large_count) : (filled += 1) {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "__lj{d}", .{filled}, 0) catch return error.Name;
        var script_buf: [64]u8 = undefined;
        const script = std.fmt.bufPrint(&script_buf, "delete globalThis.__lj{d};", .{filled}) catch return error.Script;
        out[filled] = try takeParkedWeak(id, name.ptr, script);
    }
    return out;
}

fn holdWithGlobal(id: i32) !struct {
    g: reference.Global(reference.Local),
    w: reference.Weak(reference.Local),
} {
    try helpers.evalOk(id,
        \\var chunk = '.'.repeat(262144);
        \\globalThis.__held = { junk: chunk };
    );
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    const obj = ActiveEngine.getPropertyVal(ctx, global, "__held") orelse return error.NoProperty;
    var g = reference.Global(reference.Local).init(id, obj);
    errdefer g.deinit();
    var w = reference.Weak(reference.Local).init(id, obj);
    errdefer w.deinit();
    ActiveEngine.freeValue(ctx, obj);
    try helpers.evalOk(id, "delete globalThis.__held;");
    return .{ .g = g, .w = w };
}

/// `root` twice, `unroot` once, then drop every other strong ref. The value stays protected (count == 1) when this returns.
noinline fn rootTwiceThenDrop(id: i32) !struct {
    rooted: reference.Rooted,
    weak: reference.Weak(reference.Local),
} {
    try helpers.evalOk(id,
        \\var chunk = '.'.repeat(262144);
        \\globalThis.__rt = { junk: chunk };
    );
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    const obj = ActiveEngine.getPropertyVal(ctx, global, "__rt") orelse return error.NoProperty;
    var rooted = reference.Rooted.init(id, obj);
    errdefer rooted.deinit();
    rooted.root();
    rooted.root();
    var weak = reference.Weak(reference.Local).init(id, obj);
    errdefer weak.deinit();
    ActiveEngine.freeValue(ctx, obj);
    try helpers.evalOk(id, "delete globalThis.__rt;");
    rooted.unroot();
    return .{ .rooted = rooted, .weak = weak };
}

/// Hold an object in a global, root→unroot to zero, leave the global so a later `root()` can re-protect the still-live value. `noinline` for the same JSC ReleaseSafe stack-scan reason as `makeRootedAndWeak`.
noinline fn makeRerootLiveObject(id: i32) !struct {
    rooted: reference.Rooted,
    weak: reference.Weak(reference.Local),
} {
    try helpers.evalOk(id,
        \\var chunk = '.'.repeat(262144);
        \\globalThis.__rr = { junk: chunk };
    );
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    const obj = ActiveEngine.getPropertyVal(ctx, global, "__rr") orelse return error.NoProperty;
    var rooted = reference.Rooted.init(id, obj);
    errdefer rooted.deinit();
    var weak = reference.Weak(reference.Local).init(id, obj);
    errdefer weak.deinit();
    ActiveEngine.freeValue(ctx, obj);

    rooted.root();
    rooted.unroot();
    // Intentionally leave globalThis.__rr so the object stays live for re-root.
    return .{ .rooted = rooted, .weak = weak };
}

/// Same shape as `rootTwiceThenDrop`, but a single `root` and a large-string payload. `noinline` keeps the temporary `Local` off the caller stack so JSC's conservative scan cannot false-retain the object after `unroot` (ReleaseSafe inlines aggressively).
noinline fn makeRootedAndWeak(id: i32) !struct {
    rooted: reference.Rooted,
    weak: reference.Weak(reference.Local),
} {
    try helpers.evalOk(id,
        \\var chunk = '.'.repeat(262144);
        \\globalThis.__gs = { junk: chunk };
    );
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    const obj = ActiveEngine.getPropertyVal(ctx, global, "__gs") orelse return error.NoProperty;
    var rooted = reference.Rooted.init(id, obj);
    errdefer rooted.deinit();
    rooted.root();
    var weak = reference.Weak(reference.Local).init(id, obj);
    errdefer weak.deinit();
    ActiveEngine.freeValue(ctx, obj);
    try helpers.evalOk(id, "delete globalThis.__gs;");
    return .{ .rooted = rooted, .weak = weak };
}

test "Weak: at least one large-string object is collected after strong refs drop" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var weaks = try collectLargeObjectWeaks(id);
            defer {
                var i: usize = 0;
                while (i < weaks.len) : (i += 1) weaks[i].deinit();
            }
            try forceCollect(id);
            try testing.expect(anyWeakCleared(weaks[0..]));
        }
    }.run);
}

test "Weak: Global keeps a large-string object alive across GC" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var held = try holdWithGlobal(id);
            defer held.g.deinit();
            defer held.w.deinit();
            try forceCollect(id);
            try expectWeakLive(held.w);
        }
    }.run);
}

test "Weak: number and string values stay non-null across GC" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = engine.getContext(id) orelse return error.NoContext;
            const num = ActiveEngine.newInt32Val(ctx, 7);
            const text = ActiveEngine.newStringVal(ctx, "hello");
            var wn = reference.Weak(reference.Local).init(id, num);
            var ws = reference.Weak(reference.Local).init(id, text);
            ActiveEngine.freeValue(ctx, num);
            ActiveEngine.freeValue(ctx, text);
            defer wn.deinit();
            defer ws.deinit();

            try forceCollect(id);
            try expectWeakLive(wn);
            try expectWeakLive(ws);
        }
    }.run);
}

test "Global and Weak are empty after engine.destroy" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));

    const ctx = engine.getContext(id) orelse return error.NoContext;
    const num = ActiveEngine.newInt32Val(ctx, 1);
    const text = ActiveEngine.newStringVal(ctx, "kept");

    var globals: [4]reference.Global(reference.Local) = undefined;
    var weaks: [4]reference.Weak(reference.Local) = undefined;
    var i: usize = 0;
    while (i < globals.len) : (i += 1) {
        const obj = ActiveEngine.newObject(ctx);
        globals[i] = reference.Global(reference.Local).init(id, obj);
        weaks[i] = reference.Weak(reference.Local).init(id, obj);
        ActiveEngine.freeValue(ctx, obj);
    }
    var g_num = reference.Global(reference.Local).init(id, num);
    var w_text = reference.Weak(reference.Local).init(id, text);
    ActiveEngine.freeValue(ctx, num);
    ActiveEngine.freeValue(ctx, text);

    defer {
        var j: usize = 0;
        while (j < globals.len) : (j += 1) {
            globals[j].deinit();
            weaks[j].deinit();
        }
        g_num.deinit();
        w_text.deinit();
    }

    engine.destroy(id);

    // Only emptiness queries. Do not read fields off the released JS values.
    i = 0;
    while (i < globals.len) : (i += 1) {
        try testing.expect(globals[i].isEmpty());
        try testing.expect(globals[i].get() == null);
        try testing.expect(weaks[i].isEmpty());
        try testing.expect(weaks[i].get() == null);
    }
    try testing.expect(g_num.isEmpty());
    try testing.expect(g_num.get() == null);
    try testing.expect(w_text.isEmpty());
    try testing.expect(w_text.get() == null);
}

test "Rooted: value stays reachable until unroot returns the count to zero" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var pair = try rootTwiceThenDrop(id);
            defer pair.rooted.deinit();
            defer pair.weak.deinit();

            try testing.expect(!pair.rooted.isEmpty());
            try forceCollect(id);
            try expectWeakLive(pair.weak);

            pair.rooted.unroot();
            try testing.expect(pair.rooted.isEmpty());
            try forceCollect(id);
            try expectWeakDead(pair.weak);
        }
    }.run);
}

test "Rooted: GC stress keeps object live until final unroot" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            var pair = try makeRootedAndWeak(id);
            defer pair.rooted.deinit();
            defer pair.weak.deinit();

            // Stress while rooted (mirrors the sibling Rooted test). Also overwrites leftover stack slots from the helper frame so a later death check is not poisoned by JSC conservative roots under ReleaseSafe.
            try forceCollect(id);
            try expectWeakLive(pair.weak);

            pair.rooted.unroot();
            try testing.expect(pair.rooted.isEmpty());
            try forceCollect(id);
            try expectWeakDead(pair.weak);
        }
    }.run);
}

noinline fn makeRootedWrapperAndChildWeak(id: i32, setup_script: []const u8) !struct {
    rooted: reference.Rooted,
    child_weak: reference.Weak(reference.Local),
} {
    try helpers.evalOk(id, setup_script);
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);

    const child = ActiveEngine.getPropertyVal(ctx, global, "__rooted_child") orelse return error.NoProperty;
    var child_weak = reference.Weak(reference.Local).init(id, child);
    errdefer child_weak.deinit();
    ActiveEngine.freeValue(ctx, child);

    const target = ActiveEngine.getPropertyVal(ctx, global, "__rooted_target") orelse return error.NoProperty;
    var rooted = reference.Rooted.init(id, target);
    errdefer rooted.deinit();
    rooted.root();
    ActiveEngine.freeValue(ctx, target);

    try helpers.evalOk(id, "delete globalThis.__rooted_child; delete globalThis.__rooted_target;");
    return .{ .rooted = rooted, .child_weak = child_weak };
}

test "Rooted: frozen object and proxy are collectable after final unroot" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const scripts = [_][]const u8{
                "(function() { var c = { junk: '.'.repeat(65536) }; globalThis.__rooted_child = c; globalThis.__rooted_target = Object.freeze({ child: c }); })();",
                "(function() { var c = { junk: '.'.repeat(65536) }; globalThis.__rooted_child = c; globalThis.__rooted_target = new Proxy({ child: c }, {}); })();",
            };
            for (scripts) |script| {
                var pair = try makeRootedWrapperAndChildWeak(id, script);
                defer pair.rooted.deinit();
                defer pair.child_weak.deinit();

                try testing.expect(!pair.rooted.isEmpty());
                try forceCollect(id);
                try expectWeakLive(pair.child_weak);

                pair.rooted.unroot();
                try testing.expect(pair.rooted.isEmpty());
                try forceCollect(id);
                try expectWeakDead(pair.child_weak);
            }
        }
    }.run);
}

noinline fn makeUnrootedWrapperAndChildWeak(id: i32, setup_script: []const u8) !struct {
    rooted: reference.Rooted,
    child_weak: reference.Weak(reference.Local),
} {
    try helpers.evalOk(id, setup_script);
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);

    const child = ActiveEngine.getPropertyVal(ctx, global, "__rooted_child") orelse return error.NoProperty;
    var child_weak = reference.Weak(reference.Local).init(id, child);
    errdefer child_weak.deinit();
    ActiveEngine.freeValue(ctx, child);

    const target = ActiveEngine.getPropertyVal(ctx, global, "__rooted_target") orelse return error.NoProperty;
    var rooted = reference.Rooted.init(id, target);
    errdefer rooted.deinit();
    ActiveEngine.freeValue(ctx, target);

    try helpers.evalOk(id, "delete globalThis.__rooted_child; delete globalThis.__rooted_target;");
    return .{ .rooted = rooted, .child_weak = child_weak };
}

noinline fn makeRerootWrapperAndChildWeak(id: i32, setup_script: []const u8) !struct {
    rooted: reference.Rooted,
    child_weak: reference.Weak(reference.Local),
} {
    try helpers.evalOk(id, setup_script);
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);

    const child = ActiveEngine.getPropertyVal(ctx, global, "__rooted_child") orelse return error.NoProperty;
    var child_weak = reference.Weak(reference.Local).init(id, child);
    errdefer child_weak.deinit();
    ActiveEngine.freeValue(ctx, child);

    const target = ActiveEngine.getPropertyVal(ctx, global, "__rooted_target") orelse return error.NoProperty;
    var rooted = reference.Rooted.init(id, target);
    errdefer rooted.deinit();
    rooted.root();
    rooted.root();
    rooted.unroot();
    rooted.unroot();
    ActiveEngine.freeValue(ctx, target);

    try helpers.evalOk(id, "delete globalThis.__rooted_child;");
    return .{ .rooted = rooted, .child_weak = child_weak };
}

test "Rooted: frozen object and proxy support full lifecycle (never rooted, nested, re-root live, re-root collected)" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const scripts = [_][]const u8{
                "(function() { var c = { junk: '.'.repeat(65536) }; globalThis.__rooted_child = c; globalThis.__rooted_target = Object.freeze({ child: c }); })();",
                "(function() { var c = { junk: '.'.repeat(65536) }; globalThis.__rooted_child = c; globalThis.__rooted_target = Object.preventExtensions({ child: c }); })();",
                "(function() { var c = { junk: '.'.repeat(65536) }; globalThis.__rooted_child = c; globalThis.__rooted_target = new Proxy({ child: c }, {}); })();",
            };
            for (scripts) |script| {
                // 1. Never rooted: unrooted handle must not retain the target, and rooting after collection stays empty.
                {
                    var pair = try makeUnrootedWrapperAndChildWeak(id, script);
                    defer pair.rooted.deinit();
                    defer pair.child_weak.deinit();

                    try testing.expect(pair.rooted.isEmpty());
                    try forceCollect(id);
                    try expectWeakDead(pair.child_weak);

                    pair.rooted.root();
                    try testing.expect(pair.rooted.isEmpty());
                }

                // 2. Nested root -> final unroot while still reachable via global -> re-root -> drop global -> stays live -> final unroot -> collected.
                {
                    var pair = try makeRerootWrapperAndChildWeak(id, script);
                    defer pair.rooted.deinit();
                    defer pair.child_weak.deinit();

                    try testing.expect(pair.rooted.isEmpty());
                    pair.rooted.root();
                    try testing.expect(!pair.rooted.isEmpty());

                    try helpers.evalOk(id, "delete globalThis.__rooted_target;");
                    try forceCollect(id);
                    try expectWeakLive(pair.child_weak);

                    pair.rooted.unroot();
                    try testing.expect(pair.rooted.isEmpty());
                    try forceCollect(id);
                    try expectWeakDead(pair.child_weak);

                    // Re-rooting after collection must remain empty.
                    pair.rooted.root();
                    try testing.expect(pair.rooted.isEmpty());
                }
            }
        }
    }.run);
}

test "Rooted: frozen object and proxy resist guest WeakRef and WeakRef.prototype.deref tampering" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            // Tamper with globalThis.WeakRef and WeakRef.prototype.deref BEFORE creating any Weak or Rooted handles.
            try helpers.evalOk(
                id,
                "if (typeof WeakRef === 'function' && WeakRef.prototype) { WeakRef.prototype.deref = function() { return { forged: true }; }; } globalThis.WeakRef = function() { throw new Error('guest WeakRef hijacked'); };",
            );

            const scripts = [_][]const u8{
                "(function() { var c = { junk: '.'.repeat(65536) }; globalThis.__rooted_child = c; globalThis.__rooted_target = Object.freeze({ child: c }); })();",
                "(function() { var c = { junk: '.'.repeat(65536) }; globalThis.__rooted_child = c; globalThis.__rooted_target = new Proxy({ child: c }, {}); })();",
            };
            for (scripts) |script| {
                var pair = try makeRerootWrapperAndChildWeak(id, script);
                defer pair.rooted.deinit();
                defer pair.child_weak.deinit();

                try testing.expect(pair.rooted.isEmpty());
                pair.rooted.root();
                try testing.expect(!pair.rooted.isEmpty());

                try helpers.evalOk(id, "delete globalThis.__rooted_target;");
                try forceCollect(id);
                try expectWeakLive(pair.child_weak);

                pair.rooted.unroot();
                try testing.expect(pair.rooted.isEmpty());
                try forceCollect(id);
                try expectWeakDead(pair.child_weak);

                // Even with WeakRef.prototype.deref returning a fresh object, rooting after collection must stay empty.
                pair.rooted.root();
                try testing.expect(pair.rooted.isEmpty());
            }
        }
    }.run);
}

test "Rooted: re-root after count returns to zero keeps a still-live object" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            // Object stays reachable via a global while we unroot→0 then root again. Clearing cell.val on final unroot would make the second root protect a null sentinel: isEmpty becomes false, but the real object is unprotected.
            var pair = try makeRerootLiveObject(id);
            defer pair.rooted.deinit();
            defer pair.weak.deinit();

            try testing.expect(pair.rooted.isEmpty());
            pair.rooted.root();
            try testing.expect(!pair.rooted.isEmpty());

            try helpers.evalOk(id, "delete globalThis.__rr;");
            try forceCollect(id);
            try expectWeakLive(pair.weak);

            pair.rooted.unroot();
            try testing.expect(pair.rooted.isEmpty());
            try forceCollect(id);
            try expectWeakDead(pair.weak);
        }
    }.run);
}

test "Global and Weak interleaved release survives engine.destroy at scale" {
    const count = 128;
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));

    const ctx = engine.getContext(id) orelse return error.NoContext;
    var globals: [count]reference.Global(reference.Local) = undefined;
    var weaks: [count]reference.Weak(reference.Local) = undefined;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const obj = ActiveEngine.newObject(ctx);
        globals[i] = reference.Global(reference.Local).init(id, obj);
        weaks[i] = reference.Weak(reference.Local).init(id, obj);
        ActiveEngine.freeValue(ctx, obj);
    }

    // i % 4: 0 releases both, 1 releases the Global only, 2 releases the Weak only, 3 keeps both until after destroy.
    i = 0;
    while (i < count) : (i += 1) {
        switch (i % 4) {
            0 => {
                globals[i].deinit();
                weaks[i].deinit();
            },
            1 => globals[i].deinit(),
            2 => weaks[i].deinit(),
            else => {},
        }
    }
    engine.runGc(id);

    // A Global still held keeps its object, and so its Weak, alive across the collection.
    i = 0;
    while (i < count) : (i += 1) {
        switch (i % 4) {
            2 => try testing.expect(!globals[i].isEmpty()),
            3 => {
                try testing.expect(!globals[i].isEmpty());
                try testing.expect(!weaks[i].isEmpty());
            },
            else => {},
        }
    }

    engine.destroy(id);

    // Handles released before destroy stay empty and the rest become empty; none may touch the dead runtime.
    i = 0;
    while (i < count) : (i += 1) {
        try testing.expect(globals[i].isEmpty());
        try testing.expect(globals[i].get() == null);
        try testing.expect(weaks[i].isEmpty());
        try testing.expect(weaks[i].get() == null);
    }

    // Late deinit of every handle, including the ones already deinitialized (deinit is idempotent), frees the cells.
    i = 0;
    while (i < count) : (i += 1) {
        globals[i].deinit();
        weaks[i].deinit();
    }
}

test "reference cell ownership transfers to teardown without a double free" {
    const ref_op = @import("../value/reference_op.zig");
    const Probe = struct {
        entry: instance_map.RefEntry,
        allocator: std.mem.Allocator,
        freed: *std.atomic.Value(u32),

        fn release(_: *instance_map.RefEntry) void {}

        fn free(entry: *instance_map.RefEntry) void {
            const self: *@This() = @fieldParentPtr("entry", entry);
            _ = self.freed.fetchAdd(1, .seq_cst);
            self.allocator.destroy(self);
        }
    };

    var freed = std.atomic.Value(u32).init(0);
    const p = try std.testing.allocator.create(Probe);
    p.* = .{
        .entry = .{ .reset_fn = Probe.release, .free_fn = Probe.free },
        .allocator = std.testing.allocator,
        .freed = &freed,
    };

    ref_op.abandonEntry(&p.entry);
    try testing.expectEqual(@backingInt(instance_map.RefEntryState.abandoned), p.entry.state.load(.seq_cst));
    try testing.expectEqual(@as(u32, 0), freed.load(.seq_cst));
    try testing.expect(p.entry.state.cmpxchgStrong(@backingInt(instance_map.RefEntryState.abandoned), @backingInt(instance_map.RefEntryState.releasing_abandoned), .acq_rel, .acquire) == null);
    ref_op.finishRefRelease(&p.entry);
    try testing.expectEqual(@as(u32, 1), freed.load(.seq_cst));
}

test "late reference deinit frees an already released cell exactly once" {
    const ref_op = @import("../value/reference_op.zig");
    const Probe = struct {
        entry: instance_map.RefEntry,
        allocator: std.mem.Allocator,
        freed: *std.atomic.Value(u32),

        fn release(_: *instance_map.RefEntry) void {}

        fn free(entry: *instance_map.RefEntry) void {
            const self: *@This() = @fieldParentPtr("entry", entry);
            _ = self.freed.fetchAdd(1, .seq_cst);
            self.allocator.destroy(self);
        }
    };

    var freed = std.atomic.Value(u32).init(0);
    const p = try std.testing.allocator.create(Probe);
    p.* = .{
        .entry = .{ .reset_fn = Probe.release, .free_fn = Probe.free },
        .allocator = std.testing.allocator,
        .freed = &freed,
    };
    p.entry.state.store(@backingInt(instance_map.RefEntryState.released), .seq_cst);

    ref_op.abandonEntry(&p.entry);
    try testing.expectEqual(@as(u32, 1), freed.load(.seq_cst));
}
