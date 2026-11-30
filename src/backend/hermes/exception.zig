//! Typed asynchronous-error observer for Hermes.
//!
//! The production C API (`jsbay_engine_set_error_observer`) is already tested as supported
//! on Hermes (only JSC is allowed to return JSBAY_UNSUPPORTED). Rejection events come from
//! the InternalBytecode hook with promise+reason values; timer / queueMicrotask throws are
//! reported as `async_uncaught` by the host timer path. Interrupt and time-limit deferral
//! match the QuickJS observer contract: keep pending events, stay quiet until recovery.

const c_api = @import("c_api.zig");
const types = @import("../../types.zig");
const api_value = @import("../../abi/api_value.zig");
const control = @import("../../runtime/runtime_control.zig");
const instances = @import("../../runtime/instance_map.zig");

const Context = c_api.Context;
const Value = c_api.Value;

const StoredObserver = struct {
    func: types.ErrorObserver,
    userdata: ?*anyopaque,
};

fn copyObserver(instance_id: i32) ?StoredObserver {
    const inst = instances.getInstance(instance_id) orelse return null;
    const func = inst.error_observer orelse return null;
    return .{ .func = func, .userdata = inst.error_observer_userdata };
}

pub fn shouldDefer(instance_id: i32) bool {
    if (control.isInterruptRequested(instance_id) or control.isStopRequested(instance_id) or control.isHostDeferRequested(instance_id)) return true;
    return if (control.remainingEffectiveExecutionLimitMillis(instance_id)) |remaining| remaining == 0 else false;
}

fn shouldDeferC(instance_id: i32) callconv(.c) bool {
    return shouldDefer(instance_id);
}

fn dispatchError(instance_id: i32, kind: types.ErrorKind, promise: Value, reason: Value) bool {
    if (shouldDefer(instance_id)) return false;
    const target = copyObserver(instance_id) orelse return true;
    const promise_handle = if (kind == .async_uncaught) 0 else (if (promise != null) api_value.putBorrowed(instance_id, promise) orelse return true else 0);
    defer if (promise_handle != 0) api_value.revokeBorrowed(promise_handle);
    const value_handle = if (reason != null) api_value.putBorrowed(instance_id, reason) orelse return true else 0;
    defer if (value_handle != 0) api_value.revokeBorrowed(value_handle);
    var event = types.ErrorEvent{
        .struct_size = @sizeOf(types.ErrorEvent),
        .kind = kind,
        .instance_id = instance_id,
        .promise = promise_handle,
        .value = value_handle,
    };
    target.func(&event, target.userdata);
    return true;
}

fn onObserver(instance_id: i32, kind: i32, promise: Value, reason: Value, _: ?*anyopaque) callconv(.c) bool {
    const k: types.ErrorKind = @fromBackingInt(@intCast(kind));
    return dispatchError(instance_id, k, promise, reason);
}

/// Notify the typed observer of an asynchronous uncaught exception. The caller retains ownership of `value`.
pub fn reportAsyncUncaught(_: ?*Context, instance_id: i32, value: Value) void {
    if (shouldDefer(instance_id)) return;
    _ = dispatchError(instance_id, .async_uncaught, null, value);
}

pub fn setErrorObserver(ctx: ?*Context, instance_id: i32, observer: ?types.ErrorObserver, userdata: ?*anyopaque) bool {
    return setErrorObserverWithRegistration(ctx, instance_id, observer, userdata, c_api.hermes_set_error_observer);
}

const RegisterObserverFn = *const fn (
    ?*Context,
    i32,
    ?c_api.ErrorObserverFn,
    ?c_api.ShouldDeferFn,
    ?*anyopaque,
) callconv(.c) bool;

fn setErrorObserverWithRegistration(
    ctx: ?*Context,
    instance_id: i32,
    observer: ?types.ErrorObserver,
    userdata: ?*anyopaque,
    register: RegisterObserverFn,
) bool {
    const c = ctx orelse return false;
    const inst = instances.getInstance(instance_id) orelse return false;
    const fn_ptr: ?c_api.ErrorObserverFn = if (observer != null) &onObserver else null;
    const defer_ptr: ?c_api.ShouldDeferFn = if (observer != null) &shouldDeferC else null;
    if (!register(c, instance_id, fn_ptr, defer_ptr, null)) return false;
    inst.error_observer = observer;
    inst.error_observer_userdata = if (observer != null) userdata else null;
    return true;
}

fn testObserver(_: *const types.ErrorEvent, _: ?*anyopaque) callconv(.c) void {}

fn rejectObserverRegistration(
    _: ?*Context,
    _: i32,
    _: ?c_api.ErrorObserverFn,
    _: ?c_api.ShouldDeferFn,
    _: ?*anyopaque,
) callconv(.c) bool {
    return false;
}

test "failed Hermes observer registration preserves the active observer" {
    const backend = @import("../../backend.zig");
    if (comptime !backend.isHermesBackend(backend.active_backend)) return error.SkipZigTest;

    const testing = @import("std").testing;
    const engine = @import("../../engine.zig");
    const helpers = @import("../../tests/test_helpers.zig");
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);

    var first_userdata: u8 = 1;
    var rejected_userdata: u8 = 2;
    const ctx = engine.getContext(id);
    try testing.expect(setErrorObserver(ctx, id, &testObserver, &first_userdata));

    try testing.expect(!setErrorObserverWithRegistration(ctx, id, &testObserver, &rejected_userdata, &rejectObserverRegistration));
    const active = copyObserver(id) orelse return error.MissingObserver;
    try testing.expect(active.func == &testObserver);
    try testing.expect(active.userdata == &first_userdata);
}

pub fn dropObserver(instance_id: i32) void {
    const inst = instances.getInstance(instance_id) orelse return;
    inst.error_observer = null;
    inst.error_observer_userdata = null;
}
