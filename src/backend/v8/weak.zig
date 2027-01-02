//! True-weak references for the V8 backend via `v8::Global::SetWeak`.
//!
//! Polling model (JSC-like): the weak handle stays alive until `jsbay_qjsWeakRelease`.
//!
//! Collection flips an internal flag; `getLive` returns null afterwards. No extra WatcherData retain for a finalizer — only the WeakCell holds a WatcherData ref.

const reference_mod = @import("../../value/reference.zig");
const c_api = @import("c_api.zig");
const lifecycle = @import("lifecycle.zig");
const value_mod = @import("value.zig");

pub fn jsbay_qjsWeakAttach(ctx: lifecycle.Context, cell: *reference_mod.WeakCell, target: value_mod.Value) bool {
    if (ctx == null or target == null or !c_api.v8_is_object(target)) return false;
    const wd = reference_mod.WatcherData.create(cell.allocator) orelse return false;
    const weak_ref = c_api.v8_weak_ref_create(ctx, target) orelse {
        wd.release();
        return false;
    };
    wd.native_handle = weak_ref;
    cell.watcher = wd;
    return true;
}

pub fn jsbay_qjsWeakGetLive(ctx: lifecycle.Context, cell: *reference_mod.WeakCell) ?value_mod.Value {
    const wd = cell.watcher orelse return null;
    if (wd.isCollected()) return null;
    const weak_ref = wd.native_handle orelse return null;
    const live = c_api.v8_weak_ref_get_live(ctx, weak_ref);
    if (live == null) {
        if (c_api.v8_weak_ref_is_collected(weak_ref)) {
            wd.markCollected();
        }
        return null;
    }
    return live;
}

pub fn jsbay_qjsWeakRelease(ctx: lifecycle.Context, cell: *reference_mod.WeakCell) void {
    const wd = cell.watcher orelse return;
    cell.watcher = null;
    if (wd.native_handle) |weak_ref| {
        c_api.v8_weak_ref_release(ctx, weak_ref);
        wd.native_handle = null;
    }
    wd.release();
}
