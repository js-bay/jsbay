//! Centralized public C ABI status codes and exhaustive ScopeError mapping.

const std = @import("std");

pub const API_OK: c_int = 0;
pub const API_EXCEPTION: c_int = 1;
pub const API_INVALID_ARGUMENT: c_int = 2;
pub const API_WRONG_THREAD: c_int = 3;
pub const API_INSTANCE_NOT_FOUND: c_int = 4;
pub const API_STALE_VALUE: c_int = 5;
pub const API_OUT_OF_MEMORY: c_int = 6;
pub const API_UNSUPPORTED: c_int = 7;
pub const API_LOOP_FAILED: c_int = 8;

pub const ScopeError = error{
    Exception,
    InvalidArgument,
    WrongThread,
    InstanceNotFound,
    StaleValue,
    OutOfMemory,
    Unsupported,
    LoopFailed,
};

pub const FrameError = ScopeError;

pub fn scopeErrorToStatus(err: ScopeError) c_int {
    return switch (err) {
        error.Exception => API_EXCEPTION,
        error.InvalidArgument => API_INVALID_ARGUMENT,
        error.WrongThread => API_WRONG_THREAD,
        error.InstanceNotFound => API_INSTANCE_NOT_FOUND,
        error.StaleValue => API_STALE_VALUE,
        error.OutOfMemory => API_OUT_OF_MEMORY,
        error.Unsupported => API_UNSUPPORTED,
        error.LoopFailed => API_LOOP_FAILED,
    };
}

pub fn statusToScopeError(status: c_int) ScopeError!void {
    return switch (status) {
        API_OK => {},
        API_EXCEPTION => error.Exception,
        API_INVALID_ARGUMENT => error.InvalidArgument,
        API_WRONG_THREAD => error.WrongThread,
        API_INSTANCE_NOT_FOUND => error.InstanceNotFound,
        API_STALE_VALUE => error.StaleValue,
        API_OUT_OF_MEMORY => error.OutOfMemory,
        API_UNSUPPORTED => error.Unsupported,
        API_LOOP_FAILED => error.LoopFailed,
        else => error.InvalidArgument,
    };
}

test "abi status: exhaustive bidirectional ScopeError mapping" {
    try statusToScopeError(API_OK);
    const cases = [_]struct { err: ScopeError, code: c_int }{
        .{ .err = error.Exception, .code = API_EXCEPTION },
        .{ .err = error.InvalidArgument, .code = API_INVALID_ARGUMENT },
        .{ .err = error.WrongThread, .code = API_WRONG_THREAD },
        .{ .err = error.InstanceNotFound, .code = API_INSTANCE_NOT_FOUND },
        .{ .err = error.StaleValue, .code = API_STALE_VALUE },
        .{ .err = error.OutOfMemory, .code = API_OUT_OF_MEMORY },
        .{ .err = error.Unsupported, .code = API_UNSUPPORTED },
        .{ .err = error.LoopFailed, .code = API_LOOP_FAILED },
    };
    for (cases) |tc| {
        try std.testing.expectEqual(tc.code, scopeErrorToStatus(tc.err));
        try std.testing.expectError(tc.err, statusToScopeError(tc.code));
    }
    try std.testing.expectError(error.InvalidArgument, statusToScopeError(-1));
    try std.testing.expectError(error.InvalidArgument, statusToScopeError(99));
}
