//! Backend-typed facade for shared exotic host object support.

const host_value = @import("../../abi/host_value.zig");
const c = @import("c_api.zig");

const shared = @import("../quickjs_common/host_object.zig").create(c, host_value, false);

pub const GetFn = shared.GetFn;
pub const SetFn = shared.SetFn;
pub const NamesFn = shared.NamesFn;
pub const FinalizeFn = shared.FinalizeFn;
pub const create = shared.createObject;
