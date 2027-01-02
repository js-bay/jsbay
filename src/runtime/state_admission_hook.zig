const builtin = @import("builtin");

var hook_for_testing: ?*const fn (?*anyopaque) void = null;
var data_for_testing: ?*anyopaque = null;

pub fn setForTesting(hook: ?*const fn (?*anyopaque) void, data: ?*anyopaque) void {
    if (!builtin.is_test) return;
    hook_for_testing = hook;
    data_for_testing = data;
}

pub fn run() void {
    if (!builtin.is_test) return;
    const hook = hook_for_testing;
    const data = data_for_testing;
    if (hook) |callback| callback(data);
}
