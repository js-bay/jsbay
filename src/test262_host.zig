//! Test262 subprocess instrumentation, excluded from the distributed core.
const api = @import("root.zig");
const engine_handle = @import("abi/engine_handle.zig");
var unhandled: usize = 0;

fn rejection(_: i32, handled: bool, _: [*]const u8, _: usize, _: ?*anyopaque) callconv(.c) void {
    if (!handled) unhandled += 1;
}

pub export fn jsbay_test262_watch(engine: u64) bool {
    unhandled = 0;
    const decoded = engine_handle.resolve(engine) orelse return false;
    return api.promise.setRejectionTracker(decoded.id, rejection, null);
}

pub export fn jsbay_test262_unhandled() usize {
    return unhandled;
}

comptime {
    _ = api.c_api;
}
