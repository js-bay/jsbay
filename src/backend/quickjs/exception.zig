//! Backend-typed facade for shared exception formatting and promise rejection tracking.

const c = @import("c_api.zig");
const backend_mod = @import("../../backend.zig");
const runtime_control = @import("../../runtime/runtime_control.zig");
const api_value = @import("../../abi/api_value.zig");
const types = @import("../../types.zig");
const inspector_exceptions = @import("../../inspector/root.zig").exceptions;

const shared = @import("../quickjs_common/exception.zig").create(
    c,
    backend_mod,
    runtime_control,
    api_value,
    types,
    inspector_exceptions,
    false,
    false,
);

pub const getAndFormatException = shared.getAndFormatException;
pub const formatExceptionValue = shared.formatExceptionValue;
pub const jsonStringify = shared.jsonStringify;
pub const valueToStringAlloc = shared.valueToStringAlloc;
pub const valueToString = shared.valueToString;
pub const RejectionTracker = shared.RejectionTracker;
pub const reportAsyncUncaught = shared.reportAsyncUncaught;
pub const setRejectionTracker = shared.setRejectionTracker;
pub const setErrorObserver = shared.setErrorObserver;
pub const ensureRejectionTracker = shared.ensureRejectionTracker;
pub const hasAnyQueuedRejections = shared.hasAnyQueuedRejections;
pub const clearPendingException = shared.clearPendingException;
pub const flushPendingRejections = shared.flushPendingRejections;
pub const dropRejectionState = shared.dropRejectionState;
pub const forgetRejectionRuntime = shared.forgetRejectionRuntime;

test {
    _ = shared;
}
