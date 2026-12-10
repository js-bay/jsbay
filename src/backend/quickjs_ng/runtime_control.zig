//! Backend-typed facade for shared runtime control support.

const io = @import("../../platform/io.zig");
const sample_hook = @import("../../inspector/sample_hook.zig");
const c = @import("c_api.zig");

const shared = @import("../quickjs_common/runtime_control.zig").create(c, io, sample_hook, false);

pub const QjsInterruptState = shared.QjsInterruptState;
pub const QjsMemoryUsageSnapshot = shared.QjsMemoryUsageSnapshot;
pub const qjsInstallInterruptHandler = shared.qjsInstallInterruptHandler;
pub const qjsUninstallInterruptHandler = shared.qjsUninstallInterruptHandler;
pub const qjsRunGc = shared.qjsRunGc;
pub const qjsSetMemoryLimit = shared.qjsSetMemoryLimit;
pub const qjsMemoryUsage = shared.qjsMemoryUsage;
