//! Host bridge protocol atoms with compile-time static string map dispatch.

const std = @import("std");

/// Standard host bridge atoms recognized in high-frequency event routing.
pub const BridgeAtom = enum(u4) {
    publish = 0,
    invoke = 1,
    onMessage = 2,
    subscribe = 3,
    unsubscribe = 4,
    addEventListener = 5,
    removeEventListener = 6,
    dispatchEvent = 7,
    postMessage = 8,
    ready = 9,
    @"error" = 10,
    close = 11,
    open = 12,
    data = 13,
    status = 14,
    init = 15,
};

pub const BRIDGE_ATOM_NAMES = [_][]const u8{
    "publish",
    "invoke",
    "onMessage",
    "subscribe",
    "unsubscribe",
    "addEventListener",
    "removeEventListener",
    "dispatchEvent",
    "postMessage",
    "ready",
    "error",
    "close",
    "open",
    "data",
    "status",
    "init",
};

const BridgeAtomMap = std.StaticStringMap(BridgeAtom).initComptime(.{
    .{ "publish", .publish },
    .{ "invoke", .invoke },
    .{ "onMessage", .onMessage },
    .{ "subscribe", .subscribe },
    .{ "unsubscribe", .unsubscribe },
    .{ "addEventListener", .addEventListener },
    .{ "removeEventListener", .removeEventListener },
    .{ "dispatchEvent", .dispatchEvent },
    .{ "postMessage", .postMessage },
    .{ "ready", .ready },
    .{ "error", .@"error" },
    .{ "close", .close },
    .{ "open", .open },
    .{ "data", .data },
    .{ "status", .status },
    .{ "init", .init },
});

/// Compatibility matcher preserving `BridgeAtomMatcher.match(str) ?usize` without compile-time hashing.
pub const BridgeAtomMatcher = struct {
    pub const KEYS: []const []const u8 = &BRIDGE_ATOM_NAMES;

    pub inline fn match(str: []const u8) ?usize {
        const atom = BridgeAtomMap.get(str) orelse return null;
        return @backingInt(atom);
    }
};

/// Resolve a bridge event or method name into an enum atom with zero allocations.
pub inline fn matchBridgeAtom(str: []const u8) ?BridgeAtom {
    return BridgeAtomMap.get(str);
}

test "bridge_atoms: static string map lookup matches all protocol atoms" {
    for (BRIDGE_ATOM_NAMES, 0..) |name, expected_idx| {
        const resolved = matchBridgeAtom(name);
        try std.testing.expect(resolved != null);
        try std.testing.expectEqual(expected_idx, @backingInt(resolved.?));
        try std.testing.expectEqual(@as(?usize, expected_idx), BridgeAtomMatcher.match(name));
    }
    try std.testing.expect(matchBridgeAtom("unknownMethod") == null);
    try std.testing.expect(matchBridgeAtom("") == null);
    try std.testing.expect(BridgeAtomMatcher.match("unknownMethod") == null);
    try std.testing.expect(BridgeAtomMatcher.match("") == null);
}
