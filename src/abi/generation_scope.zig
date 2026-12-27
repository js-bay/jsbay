const engine_thread = @import("../runtime/owner_admission.zig");
const host_wake = @import("js_event_loop").host_wake;
const instance_map = @import("../runtime/instance_map.zig");
const engine_handle = @import("engine_handle.zig");

pub fn run(
    comptime Operations: type,
    invalid_argument: c_int,
    instance_not_found: c_int,
    ok_status: c_int,
    engine_raw: u64,
    callback: ?*const fn (?*anyopaque) callconv(.c) void,
    user_data: ?*anyopaque,
) c_int {
    const cb = callback orelse return invalid_argument;
    if (host_wake.isNotifying()) return invalid_argument;
    const decoded = engine_handle.decode(engine_raw) orelse return instance_not_found;
    const id = decoded.id;
    const generation = decoded.generation;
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
