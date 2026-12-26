//! Unit tests for the ABI baseline and c_allocator ratchet checks.
const std = @import("std");
const abi_baseline = @import("abi_baseline.zig");

test "ABI root exports and c_allocator baseline hold on repository" {
    const testing = std.testing;
    try abi_baseline.checkRootExports(testing.allocator, testing.io);
    try abi_baseline.checkAllocatorRatchet(testing.allocator, testing.io);
}

test "ABI baseline checks reject dropped symbol, dropped export, namespace mismatch, and c_allocator bypasses" {
    const testing = std.testing;
    var symbols = std.StringHashMap(void).init(testing.allocator);
    defer symbols.deinit();
    for (abi_baseline.baseline_c_symbols) |sym| {
        if (!std.mem.eql(u8, sym, "jsbay_value_retain")) try symbols.put(sym, {});
    }
    try testing.expectError(error.PolicyFailure, abi_baseline.checkBaselineHeaders(&symbols));

    try testing.expectError(error.PolicyFailure, abi_baseline.checkRootExportsSource(testing.allocator, "pub const types = @import(\"types.zig\");\n"));
    try testing.expectError(error.PolicyFailure, abi_baseline.checkNestedExportsSource(testing.allocator, "pub const c_api = struct {};\n", "pub const BridgeAtom = enum(u4) {};\n"));
    try testing.expectError(error.PolicyFailure, abi_baseline.checkNestedExportsSource(
        testing.allocator,
        "pub fn postTask() void {}\npub const c_api = struct {};\npub const dispatch = struct {};\npub const tsfn = struct {};\n",
        "pub const BridgeAtom = enum(u4) {};\n",
    ));
    try testing.expectError(error.PolicyFailure, abi_baseline.checkAllocatorFileCount("src/runtime/new_module.zig", 1));
    try testing.expectError(error.PolicyFailure, abi_baseline.checkAllocatorFileCount("src/engine.zig", 999));
    try testing.expectEqual(@as(usize, 4), abi_baseline.countNonCommentCAllocator("const q = '\"'; const url = \"https://x\"; _ = std.heap.c_allocator; _ = std.heap.c_allocator; _ = std.heap.raw_c_allocator; _ = process_allocator.allocator; // c_allocator process_allocator\n"));
    try testing.expect(!abi_baseline.isTestSourceFileName("attestation.zig"));
    try testing.expect(abi_baseline.isTestSourceFileName("foo_tests.zig"));
}
