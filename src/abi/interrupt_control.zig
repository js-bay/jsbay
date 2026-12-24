const runtime_control = @import("../runtime/runtime_control.zig");
const instance_map = @import("../runtime/instance_map.zig");
const native_sync = @import("js_event_loop").native_sync;
const engine_events = @import("../runtime/engine_events.zig");
const engine_handle = @import("engine_handle.zig");

const OK: c_int = 0;
const INSTANCE_NOT_FOUND: c_int = 4;
const UNSUPPORTED: c_int = 7;

/// Thread-safe control-plane interrupt request. Refuses stale handles and pins the instance until recorded.
pub export fn jsbay_engine_request_interrupt(engine_raw: u64) c_int {
    const decoded = engine_handle.decode(engine_raw) orelse return INSTANCE_NOT_FOUND;
    const lease = instance_map.beginControlPlane(decoded.id) orelse return INSTANCE_NOT_FOUND;
    defer lease.end();
    if (lease.inst.generation != decoded.generation) return INSTANCE_NOT_FOUND;
    const accepted = runtime_control.requestInterrupt(decoded.id);
    if (!accepted) {
        return if (lease.inst.execution_policy == .cooperative) UNSUPPORTED else INSTANCE_NOT_FOUND;
    }
    native_sync.cancelForInstance(decoded.id);
    engine_events.fireInterrupted(decoded.id, 0, "interrupt requested");
    return OK;
}
