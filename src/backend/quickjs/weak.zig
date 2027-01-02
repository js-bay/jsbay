//! Backend-typed facade for shared weak reference support.

const c = @import("c_api.zig");
const reference_mod = @import("../../value/reference.zig");

const shared = @import("../quickjs_common/weak.zig").create(c, reference_mod, false);

pub const jsbay_qjsWeakAttach = shared.jsbay_qjsWeakAttach;
pub const jsbay_qjsWeakGetLive = shared.jsbay_qjsWeakGetLive;
pub const jsbay_qjsWeakRelease = shared.jsbay_qjsWeakRelease;
pub const jsbay_qjsRootProtect = shared.jsbay_qjsRootProtect;
pub const jsbay_qjsRootUnprotect = shared.jsbay_qjsRootUnprotect;
pub const jsbay_qjsStrictEqual = shared.jsbay_qjsStrictEqual;
pub const captureWeakRefIntrinsics = shared.captureWeakRefIntrinsics;
pub const releaseWeakRefIntrinsics = shared.releaseWeakRefIntrinsics;
