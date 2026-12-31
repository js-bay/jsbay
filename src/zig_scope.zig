//! Zero-C-ABI typed Zig local scope surface backed directly by LocalFrame.
const std = @import("std");
const hyper_value = @import("abi/js_value.zig");
const ls = @import("abi/local_scope.zig");
const HyperValue = ls.HyperValue;
const checkScopeOperationalWithFlags = ls.checkScopeOperationalWithFlags;
const checkScopeOperational = ls.checkScopeOperational;
const localCallFixedWithFrame = ls.localCallFixedWithFrame;
const noEmbeddedNul = ls.noEmbeddedNul;

const FrameError = ls.FrameError;
const LocalFrame = ls.LocalFrame;
const statusToScopeError = ls.statusToScopeError;
const findActiveScope = ls.findActiveScope;
const localGlobalWithFrame = ls.localGlobalWithFrame;
const localNewObjectWithFrame = ls.localNewObjectWithFrame;
const localNewArrayWithFrame = ls.localNewArrayWithFrame;
const localNewStringWithFrame = ls.localNewStringWithFrame;
const localRetainWithFrame = ls.localRetainWithFrame;
const localImportWithFrame = ls.localImportWithFrame;
const localGetKeyWithFrame = ls.localGetKeyWithFrame;
const localSetKeyWithFrame = ls.localSetKeyWithFrame;
const localGetIndexWithFrame = ls.localGetIndexWithFrame;
const localSetIndexWithFrame = ls.localSetIndexWithFrame;
const localCallWithFrame = ls.localCallWithFrame;
const localEvaluateWithFrame = ls.localEvaluateWithFrame;
const localToBoolWithFrame = ls.localToBoolWithFrame;
const localToNumberWithFrame = ls.localToNumberWithFrame;
const localToUtf8IntoWithFrame = ls.localToUtf8IntoWithFrame;
const localToJsonIntoWithFrame = ls.localToJsonIntoWithFrame;

pub const ScopeError = FrameError;
pub const Local = u64;
pub const Key = u64;
pub const Persistent = u64;
pub const undefined_local: Local = hyper_value.VAL_UNDEFINED.raw;
pub const null_local: Local = hyper_value.VAL_NULL.raw;
pub const statusToError = statusToScopeError;

pub const Scope = struct {
    frame: *LocalFrame,
    last_exception: Local = 0,

    pub inline fn handle(self: *const Scope) u64 {
        return self.frame.scope_id;
    }

    pub inline fn global(self: *Scope) FrameError!Local {
        try checkScopeOperational(self.frame);
        var out: u64 = 0;
        try localGlobalWithFrame(self.frame, &out);
        return out;
    }

    pub inline fn newObject(self: *Scope) FrameError!Local {
        try checkScopeOperational(self.frame);
        var out: u64 = 0;
        try localNewObjectWithFrame(self.frame, &out);
        return out;
    }

    pub inline fn newArray(self: *Scope) FrameError!Local {
        try checkScopeOperational(self.frame);
        var out: u64 = 0;
        try localNewArrayWithFrame(self.frame, &out);
        return out;
    }

    pub inline fn newString(self: *Scope, input: []const u8) FrameError!Local {
        try checkScopeOperational(self.frame);
        var out: u64 = 0;
        try localNewStringWithFrame(self.frame, input, &out);
        return out;
    }

    pub inline fn retain(self: *Scope, val: Local) FrameError!Persistent {
        try checkScopeOperational(self.frame);
        var out: u64 = 0;
        try localRetainWithFrame(self.frame, val, &out);
        return out;
    }

    pub inline fn importValue(self: *Scope, val: Persistent) FrameError!Local {
        try checkScopeOperational(self.frame);
        var out: u64 = 0;
        try localImportWithFrame(self.frame, val, &out);
        return out;
    }

    pub inline fn eval(self: *Scope, source: []const u8, filename: []const u8) FrameError!Local {
        self.last_exception = 0;
        if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return error.InvalidArgument;
        try checkScopeOperational(self.frame);
        var out: u64 = 0;
        var exc: u64 = 0;
        localEvaluateWithFrame(self.frame, source, filename, "", "", null, &out, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
        return out;
    }

    pub inline fn getKey(self: *Scope, obj: Local, key: Key) FrameError!Local {
        self.last_exception = 0;
        const op_flags = try checkScopeOperationalWithFlags(self.frame);
        var out: u64 = 0;
        var exc: u64 = 0;
        localGetKeyWithFrame(self.frame, op_flags, obj, key, &out, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
        return out;
    }

    pub inline fn setKey(self: *Scope, obj: Local, key: Key, val: Local) FrameError!void {
        self.last_exception = 0;
        const op_flags = try checkScopeOperationalWithFlags(self.frame);
        var exc: u64 = 0;
        localSetKeyWithFrame(self.frame, op_flags, obj, key, val, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
    }

    pub inline fn getIndex(self: *Scope, obj: Local, index: u32) FrameError!Local {
        self.last_exception = 0;
        const op_flags = try checkScopeOperationalWithFlags(self.frame);
        var out: u64 = 0;
        var exc: u64 = 0;
        localGetIndexWithFrame(self.frame, op_flags, obj, index, &out, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
        return out;
    }

    pub inline fn setIndex(self: *Scope, obj: Local, index: u32, val: Local) FrameError!void {
        self.last_exception = 0;
        try checkScopeOperational(self.frame);
        var exc: u64 = 0;
        localSetIndexWithFrame(self.frame, obj, index, val, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
    }

    pub inline fn callFixed(self: *Scope, comptime argc: usize, func: Local, this_val: Local, args: [argc]Local) FrameError!Local {
        self.last_exception = 0;
        const op_flags = try checkScopeOperationalWithFlags(self.frame);
        var out: u64 = 0;
        var exc: u64 = 0;
        localCallFixedWithFrame(argc, self.frame, op_flags, func, this_val, args, &out, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
        return out;
    }

    pub inline fn call(self: *Scope, func: Local, this_val: Local, args: []const Local) FrameError!Local {
        self.last_exception = 0;
        const op_flags = try checkScopeOperationalWithFlags(self.frame);
        var out: u64 = 0;
        var exc: u64 = 0;
        const ptr: ?[*]const u64 = if (args.len == 0) null else args.ptr;
        localCallWithFrame(self.frame, op_flags, 0, func, this_val, ptr, args.len, &out, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
        return out;
    }

    pub inline fn toNumber(self: *Scope, val: Local) FrameError!f64 {
        try checkScopeOperational(self.frame);
        var out: f64 = 0;
        try localToNumberWithFrame(self.frame, val, &out);
        return out;
    }

    pub inline fn toBool(self: *Scope, val: Local) FrameError!bool {
        try checkScopeOperational(self.frame);
        var out: bool = false;
        try localToBoolWithFrame(self.frame, val, &out);
        return out;
    }

    pub inline fn toUtf8Into(self: *Scope, val: Local, dst: []u8) FrameError!usize {
        self.last_exception = 0;
        try checkScopeOperational(self.frame);
        var len: usize = 0;
        var exc: u64 = 0;
        localToUtf8IntoWithFrame(self.frame, val, dst.ptr, dst.len, &len, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
        return len;
    }

    pub inline fn toJsonInto(self: *Scope, val: Local, dst: []u8) FrameError!usize {
        self.last_exception = 0;
        try checkScopeOperational(self.frame);
        var len: usize = 0;
        var exc: u64 = 0;
        localToJsonIntoWithFrame(self.frame, val, dst.ptr, dst.len, &len, &exc) catch |err| {
            self.last_exception = exc;
            return err;
        };
        return len;
    }

    pub inline fn int32(v: i32) Local {
        return HyperValue.fromInt32(v).raw;
    }

    pub inline fn float64(v: f64) Local {
        return HyperValue.fromFloat(v).raw;
    }

    pub inline fn boolean(v: bool) Local {
        return HyperValue.fromBool(v).raw;
    }
};

fn enterTypedScope(
    engine_handle: u64,
    comptime as_turn: bool,
    context: anytype,
    comptime callback: fn (*Scope, @TypeOf(context)) anyerror!void,
) !void {
    const Ctx = @TypeOf(context);
    const State = struct {
        ctx: Ctx,
        err: ?anyerror = null,
        fn run(scope_id: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return 2));
            const frame = findActiveScope(scope_id) orelse return 5;
            var typed_scope = Scope{ .frame = frame };
            callback(&typed_scope, self.ctx) catch |err| {
                self.err = err;
                return 0;
            };
            return 0;
        }
    };
    var state = State{ .ctx = context };
    const status = if (as_turn)
        @import("c_api.zig").jsbay_engine_with_turn(engine_handle, State.run, &state)
    else
        @import("c_api.zig").jsbay_engine_with_local_scope(engine_handle, State.run, &state);
    try statusToError(status);
    if (state.err) |err| return err;
}

pub fn withTurn(engine_handle: u64, context: anytype, comptime callback: fn (*Scope, @TypeOf(context)) anyerror!void) !void {
    return enterTypedScope(engine_handle, true, context, callback);
}

pub fn withLocalScope(engine_handle: u64, context: anytype, comptime callback: fn (*Scope, @TypeOf(context)) anyerror!void) !void {
    return enterTypedScope(engine_handle, false, context, callback);
}
