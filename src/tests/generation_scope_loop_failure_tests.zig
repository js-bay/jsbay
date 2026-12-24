const std = @import("std");
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const generation_scope = @import("../abi/generation_scope.zig");
const instance_map = @import("../runtime/instance_map.zig");
const helpers = @import("test_helpers.zig");

const FailedLoopHost = struct {
    fn schedule(_: ?*anyopaque, _: u64, _: *const fn (?*anyopaque) callconv(.c) void, _: ?*anyopaque) callconv(.c) bool {
        return false;
    }

    fn cancel(_: ?*anyopaque) callconv(.c) void {}
};

const GenerationScopeProbe = struct {
    called: bool = false,

    fn callback(user_data: ?*anyopaque) callconv(.c) void {
        const self: *GenerationScopeProbe = @ptrCast(@alignCast(user_data.?));
        self.called = true;
    }
};
