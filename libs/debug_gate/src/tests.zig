const std = @import("std");
const testing = std.testing;
const debug_gate = @import("debug_gate");
const AtomicGate = debug_gate.AtomicGate;
const GateFlags = debug_gate.GateFlags;
const ScriptBitMatrix = debug_gate.ScriptBitMatrix;
const LinePack = debug_gate.LinePack;
const BitMatrix = debug_gate.BitMatrix;
const BitMatrixIterator = debug_gate.BitMatrixIterator;

test "AtomicGate: basic transitions and flags" {
    var gate = AtomicGate.init(GateFlags.NONE);
    try testing.expect(!gate.isActive());

    gate.setFlags(GateFlags.GLOBAL_PAUSE);
    try testing.expect(gate.isActive());
    try testing.expect((gate.raw() & GateFlags.GLOBAL_PAUSE) != 0);

    gate.clearFlags(GateFlags.GLOBAL_PAUSE);
    try testing.expect(!gate.isActive());

    gate.setFlags(GateFlags.STEP_OVER | GateFlags.HAS_RESOLVED_BP);
    try testing.expect(gate.isActive());
    try testing.expect((gate.raw() & GateFlags.STEP_OVER) != 0);
    try testing.expect((gate.raw() & GateFlags.HAS_RESOLVED_BP) != 0);

    gate.store(GateFlags.NONE);
    try testing.expect(!gate.isActive());
}

test "AtomicGate: evaluateLocationWork decision rules" {
    var gate = AtomicGate.init(GateFlags.NONE);
    var matrix = ScriptBitMatrix.init();

    // No flags active: false for all
    try testing.expect(!gate.evaluateLocationWork(1, &matrix));
    try testing.expect(!gate.evaluateLocationWork(2, &matrix));

    // Global pause active: true for all
    gate.setFlags(GateFlags.GLOBAL_PAUSE);
    try testing.expect(gate.evaluateLocationWork(1, &matrix));
    try testing.expect(gate.evaluateLocationWork(2, &matrix));

    // Inhibit flags: SUPPRESS overrides global pause
    gate.setFlags(GateFlags.SUPPRESS);
    try testing.expect(!gate.evaluateLocationWork(1, &matrix));
    gate.clearFlags(GateFlags.SUPPRESS);
    try testing.expect(gate.evaluateLocationWork(1, &matrix));
    gate.clearFlags(GateFlags.GLOBAL_PAUSE);

    // Exception hold active: true for all
    gate.setFlags(GateFlags.EXCEPTION_HOLD);
    try testing.expect(gate.evaluateLocationWork(1, &matrix));
    gate.clearFlags(GateFlags.EXCEPTION_HOLD);

    // Cold attach active: true for all
    gate.setFlags(GateFlags.COLD_ATTACH);
    try testing.expect(gate.evaluateLocationWork(1, &matrix));
    gate.clearFlags(GateFlags.COLD_ATTACH);

    // Script-isolated mode: only script 42 has a breakpoint
    gate.setFlags(GateFlags.HAS_RESOLVED_BP);
    matrix.set(42);

    try testing.expect(gate.evaluateLocationWork(42, &matrix));
    try testing.expect(!gate.evaluateLocationWork(1, &matrix));
    try testing.expect(!gate.evaluateLocationWork(43, &matrix));
}

test "ScriptBitMatrix: operations and hardware intrinsics" {
    var matrix = ScriptBitMatrix.init();
    try testing.expect(matrix.isAllZero());
    try testing.expectEqual(@as(usize, 0), matrix.count());
    try testing.expect(matrix.firstActive() == null);

    // Set bit 0, 63, 64, 255
    matrix.set(0);
    matrix.set(63);
    matrix.set(64);
    matrix.set(255);

    try testing.expect(!matrix.isAllZero());
    try testing.expectEqual(@as(usize, 4), matrix.count());
    try testing.expect(matrix.has(0));
    try testing.expect(matrix.has(63));
    try testing.expect(matrix.has(64));
    try testing.expect(matrix.has(255));
    try testing.expect(!matrix.has(1));
    try testing.expect(!matrix.has(65));

    // firstActive should be 0
    try testing.expectEqual(@as(u32, 0), matrix.firstActive().?);

    matrix.unset(0);
    try testing.expect(!matrix.has(0));
    try testing.expectEqual(@as(u32, 63), matrix.firstActive().?);
    try testing.expectEqual(@as(usize, 3), matrix.count());

    matrix.clear();
    try testing.expect(matrix.isAllZero());
    try testing.expectEqual(@as(usize, 0), matrix.count());
}

test "ScriptBitMatrix: population count across all words without overflow" {
    var matrix = ScriptBitMatrix.init();
    matrix.words = [_]u64{ std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64) };
    try testing.expectEqual(@as(usize, 256), matrix.count());

    matrix.words[0] = std.math.maxInt(u64);
    matrix.words[1] = std.math.maxInt(u64);
    matrix.words[2] = 0;
    matrix.words[3] = 0;
    try testing.expectEqual(@as(usize, 128), matrix.count());
}

test "LinePack: non-uniform distribution and strict binary search correctness" {
    const alloc = testing.allocator;
    var builder = LinePack.Builder.init(64);
    defer builder.deinit(alloc);

    // Non-uniform checkpoint insertions across PC 0, 65, 500, 570, and 1200.
    try builder.maybeAddCheckpoint(alloc, 0, 1, 1, 0);
    try builder.maybeAddCheckpoint(alloc, 65, 5, 1, 10);
    try builder.maybeAddCheckpoint(alloc, 500, 20, 1, 50);
    try builder.maybeAddCheckpoint(alloc, 570, 25, 1, 80);
    try builder.maybeAddCheckpoint(alloc, 1200, 80, 1, 200);

    var pack = try builder.finish(alloc);
    defer pack.deinit(alloc);

    try testing.expectEqual(@as(usize, 5), pack.checkpoints.len);

    // Target PC = 0 -> Anchor PC = 0
    try testing.expectEqual(@as(u32, 0), pack.findAnchor(0).pc);

    // Target PC = 50 -> Anchor PC = 0 (since next is 65)
    try testing.expectEqual(@as(u32, 0), pack.findAnchor(50).pc);

    // Target PC = 65 -> Anchor PC = 65
    try testing.expectEqual(@as(u32, 65), pack.findAnchor(65).pc);

    // Target PC = 200 -> Anchor PC = 65 (huge gap before 500)
    try testing.expectEqual(@as(u32, 65), pack.findAnchor(200).pc);

    // Target PC = 499 -> Anchor PC = 65
    try testing.expectEqual(@as(u32, 65), pack.findAnchor(499).pc);

    // Target PC = 500 -> Anchor PC = 500
    try testing.expectEqual(@as(u32, 500), pack.findAnchor(500).pc);

    // Target PC = 580 -> Anchor PC = 570
    try testing.expectEqual(@as(u32, 570), pack.findAnchor(580).pc);

    // Target PC = 5000 -> Anchor PC = 1200
    try testing.expectEqual(@as(u32, 1200), pack.findAnchor(5000).pc);
}

test "LinePack: anchor falls back to baseline when target precedes first checkpoint" {
    const alloc = testing.allocator;
    var builder = LinePack.Builder.init(64);
    defer builder.deinit(alloc);

    try builder.maybeAddCheckpoint(alloc, 100, 10, 1, 50);
    try builder.maybeAddCheckpoint(alloc, 200, 20, 1, 100);

    var pack = try builder.finish(alloc);
    defer pack.deinit(alloc);

    const anchor = pack.findAnchor(50);
    try testing.expectEqual(@as(u32, 0), anchor.pc);
    try testing.expectEqual(@as(u32, 1), anchor.line);
}

test "BitMatrix: routing and iteration" {
    const active: u64 = 0b1010_1100;
    const filter: u64 = 0b0010_1000;
    var it = BitMatrixIterator.init(active, filter);
    try testing.expectEqual(@as(?u6, 3), it.next());
    try testing.expectEqual(@as(?u6, 5), it.next());
    try testing.expectEqual(@as(?u6, null), it.next());
    try testing.expectEqual(@as(?u6, 3), BitMatrix.firstMatching(active, filter));
    try testing.expectEqual(@as(?u6, 5), BitMatrix.nextMatching(active, filter, 4));
    try testing.expectEqual(@as(u7, 2), BitMatrix.countMatching(active, filter));
}
