//! Backend-typed facade for shared QuickJS-NG backend lifecycle and execution state.

const c = @import("c_api.zig");
const exec = @import("exec.zig");
const value_mixin = @import("value.zig");
const exception = @import("exception.zig");
const console_cb = @import("console.zig");
const timers_cb = @import("timers.zig");
const jobs_cb = @import("jobs.zig");
const stack_budget = @import("../../platform/stack_budget.zig");
const types = @import("../../types.zig");

const shared = @import("../quickjs_common/lifecycle.zig").create(
    c,
    exec,
    value_mixin,
    exception,
    console_cb,
    timers_cb,
    jobs_cb,
    stack_budget,
    types,
    false,
);

pub const QuickJsNgBackend = shared.Backend;

pub const debug_state_installs = exec.debug_state_installs;
pub const debug_state_frees = exec.debug_state_frees;
pub const cross_thread_reentry_msg = exec.cross_thread_reentry_msg;
pub const execStateOpaque = exec.execStateOpaque;
pub const enterJs = exec.enterJs;
pub const enterJsWithStateOpaque = exec.enterJsWithStateOpaque;
pub const enterJsWithStateOpaqueTid = exec.enterJsWithStateOpaqueTid;
pub const leaveJs = exec.leaveJs;
pub const leaveJsWithStateOpaque = exec.leaveJsWithStateOpaque;
pub const suspendJsOwner = exec.suspendJsOwner;
pub const resumeJsOwner = exec.resumeJsOwner;
pub const syncStackTopForJs = exec.syncStackTopForJs;
pub const debugStackAnchorThread = exec.debugStackAnchorThread;
pub const debugStackAnchorSp = exec.debugStackAnchorSp;
pub const processPendingJobsImpl = exec.processPendingJobsImpl;
pub const takePendingJobDrainInterrupted = exec.takePendingJobDrainInterrupted;
