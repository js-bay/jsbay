const engine = @import("../engine.zig");
const engine_thread = @import("../runtime/engine_thread.zig");
const host_wake = @import("js_event_loop").host_wake;
const instance_map = @import("../runtime/instance_map.zig");

pub fn run(
    comptime Operations: type,
    invalid_argument: c_int,
    instance_not_found: c_int,
    ok_status: c_int,
    instance_id: c_int,
    generation: u64,
    callback: ?*const fn (?*anyopaque) callconv(.c) void,
    user_data: ?*anyopaque,
) c_int {
    const cb = callback orelse return invalid_argument;
    if (host_wake.isNotifying()) return invalid_argument;
    const id: i32 = @intCast(instance_id);
    if (engine_thread.isBufferBorrowActive(id)) return invalid_argument;
    if (instance_map.generationOf(id) != generation) return instance_not_found;
    var op = switch (Operations.beginGenerationScopeOp(id, generation)) {
        .status => |status| return if (instance_map.generationOf(id) != generation) instance_not_found else status,
        .ok => |value| value,
    };
    defer op.deinit();
    if (op.generation != generation) return instance_not_found;
    Operations.runWithApiScope(&op, cb, user_data);
    return ok_status;
}

pub export fn jsbay_engine_destroy_generation(instance_id: c_int, generation: u64) void {
    const id: i32 = @intCast(instance_id);
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return;
    engine.destroyGeneration(id, generation);
}
