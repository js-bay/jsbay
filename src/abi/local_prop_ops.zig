//! Local scope evaluation, UTF-16 string conversion, error construction, and dynamic property operations.
const std = @import("std");
const backend_native = @import("../backend.zig").native;
const ls = @import("local_scope.zig");
const backend = ls.backend;
const ActiveEngine = ls.ActiveEngine;
const HyperValue = ls.HyperValue;
const ScopeError = ls.ScopeError;
const LocalFrame = ls.LocalFrame;
const OpExecution = ls.OpExecution;
const findActiveScope = ls.findActiveScope;
const checkScopeOperational = ls.checkScopeOperational;
const checkScopeOperationalWithFlags = ls.checkScopeOperationalWithFlags;
const api_backend = ls.api_backend;
const property_keys = @import("property_keys.zig");
const typed_eval = @import("../script/typed_eval.zig");
const utf16_backend = @import("../utf16_backend.zig");
const debugger = @import("../inspector/debugger.zig");
const instance_map = ls.instance_map;
const runtime_control = ls.runtime_control;
const sso_api = ls.sso_api;
const resolveLocalOperandPinned = ls.resolveLocalOperandPinned;
const resolveLocalOperandUtf8Pinned = ls.resolveLocalOperandUtf8Pinned;
const resolveLocalOperand = ls.resolveLocalOperand;
const freeOperand = ls.freeOperand;
const captureOwnedBackendResult = ls.captureOwnedBackendResult;
const captureProtectedBackendResult = ls.captureProtectedBackendResult;
const isBridgeLocalBackend = ls.isBridgeLocalBackend;
const resolveLocalToBridgeVal = ls.resolveLocalToBridgeVal;
const finishBridgeLocalResult = ls.finishBridgeLocalResult;
const handleBridgeBoolResult = ls.handleBridgeBoolResult;
const escargotOpResult = ls.escargotOpResult;
const escargotBoolResult = ls.escargotBoolResult;
const jscCoerceObject = ls.jscCoerceObject;
const finishTypeError = ls.finishTypeError;
const finishInterruptError = ls.finishInterruptError;
const decodeLocalSlot = ls.decodeLocalSlot;
const FLAG_IS_STR = ls.FLAG_IS_STR;
const FLAG_JSC_STRING_REF = ls.FLAG_JSC_STRING_REF;

const LocalKeyScratch = struct {
    stack: [128]u8 = undefined,
    heap: ?[:0]u8 = null,
    len: usize = 0,

    fn init(allocator: std.mem.Allocator, key: []const u8) ?LocalKeyScratch {
        if (api_backend.consumeKeyFault()) return null;
        if (key.len < 128) {
            var out = LocalKeyScratch{ .len = key.len };
            if (key.len > 0) @memcpy(out.stack[0..key.len], key);
            out.stack[key.len] = 0;
            return out;
        }
        const owned = allocator.dupeSentinel(u8, key, 0) catch return null;
        return .{ .heap = owned, .len = key.len };
    }

    fn slice(self: *const LocalKeyScratch) [:0]const u8 {
        if (self.heap) |owned| return owned;
        return self.stack[0..self.len :0];
    }

    fn deinit(self: *const LocalKeyScratch, allocator: std.mem.Allocator) void {
        if (self.heap) |owned| allocator.free(owned);
    }
};

pub fn finishBackendResult(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    res: api_backend.Result,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    if (res == .exception) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        switch (res) {
            .ok => |v| ActiveEngine.freeValue(frame.ctx, v),
            .exception => |e| ActiveEngine.freeValue(frame.ctx, e),
            .out_of_memory => {},
        }
        return error.InstanceNotFound;
    }
    switch (res) {
        .ok => |v| out_value.* = captureProtectedBackendResult(frame, v) orelse return error.OutOfMemory,
        .exception => |e| {
            out_exception.* = captureProtectedBackendResult(frame, e) orelse return error.OutOfMemory;
            return error.Exception;
        },
        .out_of_memory => return error.OutOfMemory,
    }
}

pub fn finishBackendBool(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    res: api_backend.BoolResult,
    out_flag: *bool,
    out_exception: *u64,
) ScopeError!void {
    if (res == .exception) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (res == .exception) ActiveEngine.freeValue(frame.ctx, res.exception);
        return error.InstanceNotFound;
    }
    switch (res) {
        .ok => |flag| out_flag.* = flag,
        .exception => |e| {
            out_exception.* = captureProtectedBackendResult(frame, e) orelse return error.OutOfMemory;
            return error.Exception;
        },
        .out_of_memory => return error.OutOfMemory,
    }
}

pub fn noEmbeddedNul(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) == null;
}

pub fn localEvaluate(
    scope: u64,
    source: []const u8,
    filename: []const u8,
    cache_dir: []const u8,
    cache_version: []const u8,
    out_cache_hit: ?*bool,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return error.InvalidArgument;
    if (!noEmbeddedNul(cache_dir) or !noEmbeddedNul(cache_version)) return error.InvalidArgument;
    if ((cache_dir.len == 0) != (cache_version.len == 0)) return error.InvalidArgument;
    if (out_cache_hit) |hit| hit.* = false;

    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localEvaluateWithFrame(frame, source, filename, cache_dir, cache_version, out_cache_hit, out_value, out_exception);
}

pub inline fn localEvaluateWithFrame(
    frame: *LocalFrame,
    source: []const u8,
    filename: []const u8,
    cache_dir: []const u8,
    cache_version: []const u8,
    out_cache_hit: ?*bool,
    out_value: *u64,
    out_exception: *u64,
) ScopeError!void {
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();

    debugger.noteScript(frame.instance_id, filename, source);
    debugger.clearExceptionHold(frame.instance_id);
    const result = typed_eval.evaluateForInstance(frame.ctx, frame.inst, source, filename, cache_dir, cache_version);
    if (result.exception != null) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (result.value) |v| ActiveEngine.freeValue(frame.ctx, v);
        if (result.exception) |e| ActiveEngine.freeValue(frame.ctx, e);
        return error.InstanceNotFound;
    }
    if (out_cache_hit) |hit| hit.* = result.cache_hit;
    if (result.out_of_memory) return error.OutOfMemory;
    if (result.exception) |exc| {
        out_exception.* = captureProtectedBackendResult(frame, exc) orelse return error.OutOfMemory;
        return error.Exception;
    }
    if (result.value) |val| {
        out_value.* = captureProtectedBackendResult(frame, val) orelse return error.OutOfMemory;
        return;
    }
    return error.OutOfMemory;
}

pub fn localNewError(scope: u64, message: []const u8, out_value: *u64) ScopeError!void {
    out_value.* = 0;
    if (!std.unicode.utf8ValidateSlice(message)) return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    switch (api_backend.newError(frame.ctx, message)) {
        .ok => |v| out_value.* = captureProtectedBackendResult(frame, v) orelse return error.OutOfMemory,
        .exception => |e| {
            ActiveEngine.freeValue(frame.ctx, e);
            return error.OutOfMemory;
        },
        .out_of_memory => return error.OutOfMemory,
    }
}

pub fn localNewStringUtf16(scope: u64, units_ptr: ?[*]const u16, len: usize, out_value: *u64) ScopeError!void {
    out_value.* = 0;
    const units: []const u16 = if (units_ptr) |ptr| ptr[0..len] else if (len == 0) &.{} else return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    switch (utf16_backend.newStringUtf16(frame.ctx, units)) {
        .ok => |v| out_value.* = captureProtectedBackendResult(frame, v) orelse return error.OutOfMemory,
        .exception => |e| {
            ActiveEngine.freeValue(frame.ctx, e);
            return error.OutOfMemory;
        },
        .out_of_memory => return error.OutOfMemory,
    }
}

fn utf8ToOwnedUtf16(allocator: std.mem.Allocator, bytes: []const u8) ?[]u16 {
    const units = std.unicode.utf8ToUtf16LeAlloc(allocator, bytes) catch return null;
    if (@import("builtin").cpu.arch.endian() == .big) {
        for (units) |*unit| unit.* = std.mem.littleToNative(u16, unit.*);
    }
    return units;
}

pub fn localToUtf16(
    allocator: std.mem.Allocator,
    scope: u64,
    local_val: u64,
    out_data: *?[*]u16,
    out_len: *usize,
    out_exception: *u64,
) ScopeError!void {
    out_data.* = null;
    out_len.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    if (local_val == 0) return error.StaleValue;
    const hv = HyperValue{ .raw = local_val };
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const slice = sso_api.copyValidatedSso(hv, &sso_buf) orelse return error.StaleValue;
        const units = utf8ToOwnedUtf16(allocator, slice) orelse return error.OutOfMemory;
        out_data.* = units.ptr;
        out_len.* = units.len;
        return;
    }
    const op = switch (resolveLocalOperandUtf8Pinned(frame, local_val)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, op);

    if (comptime backend.active_traits.uses_jsc_c_api) {
        if (op.is_jsc_string_ref) {
            const m = backend_native.jsc;
            const js_str: m.jsc.JSStringRef = @ptrFromInt(@intFromPtr(op.val));
            const len = m.jsc.JSStringGetLength(js_str);
            const units = allocator.alloc(u16, len) catch return error.OutOfMemory;
            if (len > 0) {
                const chars = m.jsc.JSStringGetCharactersPtr(js_str) orelse {
                    allocator.free(units);
                    return error.OutOfMemory;
                };
                @memcpy(units, chars[0..len]);
            }
            out_data.* = units.ptr;
            out_len.* = len;
            return;
        }
    }

    const is_str = op.is_str or ActiveEngine.isString(frame.ctx, op.val);
    var op_exec: ?OpExecution = if (!is_str) try OpExecution.begin(frame, out_exception) else null;
    defer if (op_exec) |*ox| ox.abortEarly();

    const result = utf16_backend.toUtf16(allocator, frame.ctx, op.val);
    if (result == .exception) {
        if (op_exec) |*ox| ox.noteException();
    }
    const teardown = if (op_exec) |*ox| !ox.finishOkOrTeardown() else frame.inst.isTeardownPendingAtomic();
    if (teardown) {
        switch (result) {
            .ok => |units| allocator.free(units),
            .exception => |exc| ActiveEngine.freeValue(frame.ctx, exc),
            else => {},
        }
        return error.InstanceNotFound;
    }
    switch (result) {
        .ok => |units| {
            out_data.* = units.ptr;
            out_len.* = units.len;
        },
        .exception => |exc| {
            out_exception.* = captureProtectedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        },
        .out_of_memory => return error.OutOfMemory,
        .invalid_argument => return error.InvalidArgument,
    }
}

pub fn localGet(scope: u64, object_local: u64, key: []const u8, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(key) or !noEmbeddedNul(key)) return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);
    if (comptime backend.active_traits.uses_jsc_c_api) {
        if (api_backend.consumeKeyFault()) return error.OutOfMemory;
        const m = backend_native.jsc;
        const common = backend_native.jsc_common;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        const js_str = common.jsStringFromSlice(key) orelse return error.OutOfMemory;
        defer m.jsc.JSStringRelease(js_str);
        var op_exec = try OpExecution.begin(frame, out_exception);
        defer op_exec.abortEarly();
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else
            try jscCoerceObject(frame, &op_exec, obj_op.val, out_exception);
        const val = m.jsc.JSObjectGetProperty(ctx_ref, target, js_str, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        if (val == null) return error.OutOfMemory;
        out_value.* = captureOwnedBackendResult(frame, val) orelse return error.OutOfMemory;
        return;
    }
    var key_scratch = LocalKeyScratch.init(frame.allocator, key) orelse return error.OutOfMemory;
    defer key_scratch.deinit(frame.allocator);
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();
    return finishBackendResult(frame, &op_exec, api_backend.get(frame.ctx, obj_op.val, key_scratch.slice()), out_value, out_exception);
}

pub fn localSet(scope: u64, object_local: u64, key: []const u8, value_local: u64, out_exception: *u64) ScopeError!void {
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(key) or !noEmbeddedNul(key)) return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);
    var val_op = switch (resolveLocalOperandPinned(frame, value_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, val_op);
    if (comptime backend.active_traits.uses_jsc_c_api) {
        if (api_backend.consumeKeyFault()) return error.OutOfMemory;
        const m = backend_native.jsc;
        const common = backend_native.jsc_common;
        const set_strict = frame.getJscSetStrict() orelse return error.OutOfMemory;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        const js_str = common.jsStringFromSlice(key) orelse return error.OutOfMemory;
        defer m.jsc.JSStringRelease(js_str);
        var op_exec = try OpExecution.begin(frame, out_exception);
        defer op_exec.abortEarly();
        var exc: m.jsc.JSValueRef = null;
        const key_val = m.jsc.JSValueMakeString(ctx_ref, js_str);
        const call_args = [_]m.jsc.JSValueRef{ obj_op.val, key_val, val_op.val };
        _ = m.jsc.JSObjectCallAsFunction(ctx_ref, set_strict, null, call_args.len, &call_args, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        return;
    }
    var key_scratch = LocalKeyScratch.init(frame.allocator, key) orelse return error.OutOfMemory;
    defer key_scratch.deinit(frame.allocator);
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();
    const consumed_val = if (val_op.needs_free) val_op.val else ActiveEngine.dupValue(frame.ctx, val_op.val);
    val_op.needs_free = false;
    var dummy: u64 = 0;
    return finishBackendResult(frame, &op_exec, api_backend.set(frame.ctx, obj_op.val, key_scratch.slice(), consumed_val), &dummy, out_exception);
}

pub fn localHas(scope: u64, object_local: u64, key: []const u8, out_has: *bool, out_exception: *u64) ScopeError!void {
    out_has.* = false;
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(key) or !noEmbeddedNul(key)) return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);
    var key_scratch = LocalKeyScratch.init(frame.allocator, key) orelse return error.OutOfMemory;
    defer key_scratch.deinit(frame.allocator);
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();
    return finishBackendBool(frame, &op_exec, api_backend.has(frame.ctx, obj_op.val, key_scratch.slice()), out_has, out_exception);
}

pub fn localDelete(scope: u64, object_local: u64, key: []const u8, out_deleted: *bool, out_exception: *u64) ScopeError!void {
    out_deleted.* = false;
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(key) or !noEmbeddedNul(key)) return error.InvalidArgument;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);
    var key_scratch = LocalKeyScratch.init(frame.allocator, key) orelse return error.OutOfMemory;
    defer key_scratch.deinit(frame.allocator);
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();
    return finishBackendBool(frame, &op_exec, api_backend.delete(frame.ctx, obj_op.val, key_scratch.slice()), out_deleted, out_exception);
}

pub fn localDeleteKey(scope: u64, object_local: u64, key_handle: u64, out_deleted: *bool, out_exception: *u64) ScopeError!void {
    out_deleted.* = false;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const key_table = property_keys.tableForInst(frame.inst) orelse return error.StaleValue;
    const key_pin = property_keys.pinInTable(key_table, key_handle) orelse return error.StaleValue;
    defer key_pin.unpin(frame.ctx);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();
    return finishBackendBool(frame, &op_exec, api_backend.deleteKey(frame.ctx, obj_op.val, key_pin.backend_key), out_deleted, out_exception);
}

pub fn localKeys(scope: u64, object_local: u64, out_array: *u64, out_exception: *u64) ScopeError!void {
    out_array.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();
    return finishBackendResult(frame, &op_exec, api_backend.keys(frame.ctx, obj_op.val), out_array, out_exception);
}

pub fn localInstanceOf(scope: u64, value_local: u64, ctor_local: u64, out_result: *bool, out_exception: *u64) ScopeError!void {
    out_result.* = false;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const val_op = switch (resolveLocalOperandPinned(frame, value_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, val_op);
    const ctor_op = switch (resolveLocalOperandPinned(frame, ctor_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, ctor_op);
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();
    return finishBackendBool(frame, &op_exec, api_backend.instanceOf(frame.ctx, val_op.val, ctor_op.val), out_result, out_exception);
}
