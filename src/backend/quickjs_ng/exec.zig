//! Backend-typed facade for shared execution state and job drain.

const c = @import("c_api.zig");
const exception = @import("exception.zig");
const stack_budget = @import("../../platform/stack_budget.zig");
const runtime_control = @import("../../runtime/runtime_control.zig");
const scheduler_gate = @import("../../runtime/scheduler_gate.zig");
const inspector_exceptions = @import("../../inspector/root.zig").exceptions;

const shared = @import("../quickjs_common/exec_state.zig").create(
    c,
    exception,
    stack_budget,
    runtime_control,
    scheduler_gate,
    inspector_exceptions,
);

pub const ExecState = shared.ExecState;
pub const execState = shared.execState;
pub const execStateOpaque = shared.execStateOpaque;
pub const anchorFrame = shared.anchorFrame;
pub const updateStackBudget = shared.updateStackBudget;
pub const cross_thread_reentry_msg = shared.cross_thread_reentry_msg;
pub const enterJs = shared.enterJs;
pub const enterJsWithStateOpaque = shared.enterJsWithStateOpaque;
pub const enterJsWithStateOpaqueTid = shared.enterJsWithStateOpaqueTid;
pub const leaveJs = shared.leaveJs;
pub const leaveJsWithStateOpaque = shared.leaveJsWithStateOpaque;
pub const suspendJsOwner = shared.suspendJsOwner;
pub const resumeJsOwner = shared.resumeJsOwner;
pub const syncStackTopForJs = shared.syncStackTopForJs;
pub const debugStackAnchorThread = shared.debugStackAnchorThread;
pub const debugStackAnchorSp = shared.debugStackAnchorSp;
pub const processPendingJobsImpl = shared.processPendingJobsImpl;
pub const takePendingJobDrainInterrupted = shared.takePendingJobDrainInterrupted;
pub const debug_state_installs = &shared.debug_state_installs;
pub const debug_state_frees = &shared.debug_state_frees;
