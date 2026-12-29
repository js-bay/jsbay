//! Thread-confined stack local value scope and zero-boxing callback runtime for C ABI v2 hot paths.
//!
//! Primitive numbers, booleans, undefined, null, and <=6B UTF-8 strings travel inline as HyperValue values without touching any slot store or backend VM. Heap-backed JS values reside on stack-scoped LocalFrames indexed by non-wrapping 34-bit monotonic epoch tokens and O(1) direct 12-bit chunk indices up to 4094 slots; inline slots [0..127] avoid JSC JSValueProtect while >=128 stable 128-slot chunks maintain explicit VM protection until rewind or frame exit.

const std = @import("std");
const builtin = @import("builtin");
pub const backend = @import("../backend.zig");
pub const instance_map = @import("../runtime/instance_map.zig");
pub const engine_thread = @import("../runtime/owner_admission.zig");
pub const js_scheduler = @import("../runtime/js_scheduler.zig");
pub const runtime_control = @import("../runtime/runtime_control.zig");
pub const api_value = @import("api_value.zig");
const property_keys = @import("property_keys.zig");
pub const api_backend = @import("api_backend.zig");
pub const value_buffers = @import("../value/buffers.zig");
const typed_eval = @import("../script/typed_eval.zig");
const utf16_backend = @import("../utf16_backend.zig");
const debugger = @import("../inspector/debugger.zig");
pub const host_wake = @import("js_event_loop").host_wake;
pub const hyper_value = @import("js_value.zig");
pub const sso_api = @import("sso_api.zig");

pub const ActiveEngine = backend.ActiveEngine;
pub const HyperValue = hyper_value.Value;

pub const LOCAL_KIND_BITS: u64 = @as(u64, 0b01) << 20;
pub const LOCAL_KIND_MASK: u64 = @as(u64, 0b11) << 20;
pub const INLINE_SLOTS_CAP: usize = 128;
pub const CHUNK_SHIFT: usize = 7;
pub const CHUNK_SIZE: usize = 1 << CHUNK_SHIFT;
pub const CHUNK_MASK: usize = CHUNK_SIZE - 1;
pub const LocalHint = u12;
pub const HINT_SENTINEL: usize = std.math.maxInt(LocalHint);
pub const LocalToken = u34;
pub const TOKEN_BLOCK_SIZE: u64 = 64;
pub const MAX_LOCAL_TOKEN: LocalToken = std.math.maxInt(LocalToken);

pub var after_arg_resolved_hook_for_testing: ?*const fn (i32, usize) void = null;

pub fn setAfterArgResolvedHookForTesting(hook: ?*const fn (i32, usize) void) void {
    if (!builtin.is_test) return;
    after_arg_resolved_hook_for_testing = hook;
}

pub const local_encoding = @import("local_encoding.zig");
pub const ScopeError = local_encoding.ScopeError;
pub const FrameError = local_encoding.FrameError;
pub const statusToScopeError = local_encoding.statusToScopeError;
pub const LocalScopeCallback = local_encoding.LocalScopeCallback;
pub const LocalCallback = local_encoding.LocalCallback;
pub const allocLocalTokenFromCounter = local_encoding.allocLocalTokenFromCounter;
pub const allocLocalToken = local_encoding.allocLocalToken;
pub const allocScopeId = local_encoding.allocScopeId;
pub const packLocalSlot = local_encoding.packLocalSlot;
pub const DecodedLocal = local_encoding.DecodedLocal;
pub const decodeLocalSlot = local_encoding.decodeLocalSlot;
pub const FLAG_OWNED = local_encoding.FLAG_OWNED;
pub const FLAG_IS_OBJ = local_encoding.FLAG_IS_OBJ;
pub const FLAG_IS_STR = local_encoding.FLAG_IS_STR;
pub const FLAG_JSC_STRING_REF = local_encoding.FLAG_JSC_STRING_REF;
pub const FLAG_IS_ARRAY_BUFFER = local_encoding.FLAG_IS_ARRAY_BUFFER;
pub const local_frame = @import("local_frame.zig");
pub const SlotChunk = local_frame.SlotChunk;
pub const LocalFrame = local_frame.LocalFrame;
pub const findActiveScope = local_frame.findActiveScope;
pub const checkScopeOperationalWithFlags = local_frame.checkScopeOperationalWithFlags;
pub const checkScopeOperational = local_frame.checkScopeOperational;

pub const local_turn = @import("local_turn.zig");
pub const TurnState = local_turn.TurnState;
pub const JscTurnLaunch = local_turn.JscTurnLaunch;
pub const jscTurnTrampoline = local_turn.jscTurnTrampoline;
pub const isBridgeLocalBackend = local_turn.isBridgeLocalBackend;
pub const isHandleLocalBackend = local_turn.isHandleLocalBackend;
pub const BridgeLocalValC = local_turn.BridgeLocalValC;
pub const BridgeTurnLaunch = local_turn.BridgeTurnLaunch;
pub const bridgeTurnTrampoline = local_turn.bridgeTurnTrampoline;
pub const finishInterruptError = local_turn.finishInterruptError;
pub const OpExecution = local_turn.OpExecution;
pub const currentTurnForInstance = local_turn.currentTurnForInstance;
pub const runTurnScopeFrame = local_turn.runTurnScopeFrame;
pub const runWithScopeFrame = local_turn.runWithScopeFrame;
pub const runWithTurnFrame = local_turn.runWithTurnFrame;
pub const runAdmittedOuterTurn = local_turn.runAdmittedOuterTurn;

pub const local_backend_adapt = @import("local_backend_adapt.zig");
pub const resolvePrimitiveOperandSlow = local_backend_adapt.resolvePrimitiveOperandSlow;
pub const qjsInt32FromVal = local_backend_adapt.qjsInt32FromVal;
pub const qjsMkValInt32 = local_backend_adapt.qjsMkValInt32;
pub const boxQjsValue = local_backend_adapt.boxQjsValue;
pub const boxJscValue = local_backend_adapt.boxJscValue;
pub const boxBridgeValue = local_backend_adapt.boxBridgeValue;
pub const captureOwnedBackendResult = local_backend_adapt.captureOwnedBackendResult;
pub const captureProtectedBackendResult = local_backend_adapt.captureProtectedBackendResult;
pub const boxBorrowedQjsVmArg = local_backend_adapt.boxBorrowedQjsVmArg;
pub const boxBorrowedToLocal = local_backend_adapt.boxBorrowedToLocal;
pub const finishTypeError = local_backend_adapt.finishTypeError;
pub const ResolvedOperand = local_backend_adapt.ResolvedOperand;
pub const ResolveOperandResult = local_backend_adapt.ResolveOperandResult;
pub const promoteJscStringSlot = local_backend_adapt.promoteJscStringSlot;
pub const resolveLocalOperandPinned = local_backend_adapt.resolveLocalOperandPinned;
pub const resolveLocalOperandUtf8Pinned = local_backend_adapt.resolveLocalOperandUtf8Pinned;
pub const resolveLocalOperandImpl = local_backend_adapt.resolveLocalOperandImpl;
pub const freeOperand = local_backend_adapt.freeOperand;
pub fn scopeMark(scope: u64, out_mark: *u64) ScopeError!void {
    out_mark.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    // Encode cursor (low 32) and non-zero scope signature (high 32) into opaque mark.
    if (frame.cursor > std.math.maxInt(u32)) return error.OutOfMemory;
    const raw_sig: u32 = @truncate(frame.scope_id ^ (frame.scope_id >> 32) ^ 0xA5A5_5A5A);
    const sig: u32 = if (raw_sig == 0) 1 else raw_sig;
    out_mark.* = (@as(u64, sig) << 32) | @as(u64, @as(u32, @intCast(frame.cursor)));
}

pub fn scopeRewind(scope: u64, mark: u64) ScopeError!void {
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const raw_sig: u32 = @truncate(frame.scope_id ^ (frame.scope_id >> 32) ^ 0xA5A5_5A5A);
    const expected_sig: u32 = if (raw_sig == 0) 1 else raw_sig;
    if (@as(u32, @truncate(mark >> 32)) != expected_sig or mark == 0) return error.InvalidArgument;
    const target_cursor: usize = @intCast(@as(u32, @truncate(mark)));
    if (target_cursor > frame.cursor or target_cursor < frame.pinned_ceil) return error.InvalidArgument;
    frame.deinitSlotsFrom(target_cursor);
}

pub fn scopeEscape(scope: u64, val: u64, out_escaped: *u64) ScopeError!void {
    out_escaped.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const parent = frame.prev orelse return error.InvalidArgument;
    if (parent.reclaiming) return error.InvalidArgument;
    if (parent.instance_id != frame.instance_id or parent.engine_generation != frame.engine_generation) return error.InvalidArgument;
    if (val == 0) return error.StaleValue;
    if (decodeLocalSlot(val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return error.StaleValue;
        const type_flags = found.flags & (FLAG_IS_OBJ | FLAG_IS_STR | FLAG_JSC_STRING_REF | FLAG_IS_ARRAY_BUFFER);
        if (comptime backend.active_traits.uses_quickjs_c_api or isHandleLocalBackend()) {
            const duped = ActiveEngine.dupValue(parent.ctx, found.val);
            if (comptime isHandleLocalBackend()) {
                if (duped == null and !ActiveEngine.isUndefined(parent.ctx, found.val)) return error.OutOfMemory;
            }
            out_escaped.* = parent.pushBackendWithFlags(duped, FLAG_OWNED | type_flags) orelse return error.OutOfMemory;
            return;
        }
        if (comptime backend.active_traits.uses_jsc_c_api) {
            if ((found.flags & FLAG_JSC_STRING_REF) != 0) {
                const m = @import("../backend/jsc.zig");
                const js_str: m.jsc.JSStringRef = @ptrFromInt(@intFromPtr(found.val));
                _ = m.jsc.JSStringRetain(js_str);
                out_escaped.* = parent.pushBackendWithFlags(found.val, FLAG_JSC_STRING_REF) orelse {
                    m.jsc.JSStringRelease(js_str);
                    return error.OutOfMemory;
                };
                return;
            }
            out_escaped.* = parent.pushBackendWithFlags(found.val, type_flags) orelse return error.OutOfMemory;
            return;
        }
        return error.Unsupported;
    }
    const hv = HyperValue{ .raw = val };
    if (!hv.isPrimitive()) return error.StaleValue;
    out_escaped.* = val;
}

pub fn localImport(scope: u64, value_handle: u64, out_local: *u64) ScopeError!void {
    out_local.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localImportWithFrame(frame, value_handle, out_local);
}

pub inline fn localImportWithFrame(frame: *LocalFrame, value_handle: u64, out_local: *u64) ScopeError!void {
    out_local.* = 0;
    const hv = HyperValue{ .raw = value_handle };
    if (hv.isEmpty()) return error.StaleValue;
    if (hv.isPrimitive()) {
        out_local.* = value_handle;
        return;
    }
    const shard = frame.shard orelse api_value.shardForInstance(frame.instance_id) orelse return error.StaleValue;
    const sv = api_value.readSlotValueInShard(shard, value_handle) orelse return error.StaleValue;
    switch (sv) {
        .undefined => out_local.* = hyper_value.VAL_UNDEFINED.raw,
        .null_value => out_local.* = hyper_value.VAL_NULL.raw,
        .boolean => |b| out_local.* = HyperValue.fromBool(b).raw,
        .number => |n| out_local.* = HyperValue.fromFloat(n).raw,
        .backend => |bv| {
            if (comptime backend.active_traits.uses_quickjs_c_api) {
                out_local.* = boxQjsValue(frame, bv, false) orelse return error.OutOfMemory;
                return;
            }
            if (comptime backend.active_traits.uses_jsc_c_api) {
                out_local.* = boxJscValue(frame, bv) orelse return error.OutOfMemory;
                return;
            }
            if (comptime isHandleLocalBackend()) {
                const duped = ActiveEngine.dupValue(frame.ctx, bv);
                if (duped == null and !ActiveEngine.isUndefined(frame.ctx, bv)) return error.OutOfMemory;
                out_local.* = boxBridgeValue(frame, duped, true) orelse return error.OutOfMemory;
                return;
            }
            return error.Unsupported;
        },
    }
}

pub fn localRetain(scope: u64, local_val: u64, out_value: *u64) ScopeError!void {
    out_value.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localRetainWithFrame(frame, local_val, out_value);
}

pub inline fn localRetainWithFrame(frame: *LocalFrame, local_val: u64, out_value: *u64) ScopeError!void {
    out_value.* = 0;
    const shard = frame.shard orelse api_value.shardForInstance(frame.instance_id) orelse return error.StaleValue;
    if (local_val == 0) return error.StaleValue;
    if (decodeLocalSlot(local_val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return error.StaleValue;
        var val = found.val;
        if (comptime backend.active_traits.uses_jsc_c_api) {
            if ((found.flags & FLAG_JSC_STRING_REF) != 0) {
                val = promoteJscStringSlot(found.owner_frame, found.slot_idx, val) orelse return error.OutOfMemory;
            }
        }
        const duped = api_value.validateDuplicatedValue(frame.ctx, val, ActiveEngine.dupValue(frame.ctx, val)) orelse return error.OutOfMemory;
        out_value.* = api_value.putOwnedOnShard(shard, duped) orelse {
            ActiveEngine.freeValue(frame.ctx, duped);
            return error.OutOfMemory;
        };
        return;
    }
    const hv = HyperValue{ .raw = local_val };
    if (!hv.isPrimitive()) return error.StaleValue;
    if (hv.isUndefined()) {
        out_value.* = api_value.putScalarOnShard(shard, .undefined) orelse return error.OutOfMemory;
        return;
    }
    if (hv.isNull()) {
        out_value.* = api_value.putScalarOnShard(shard, .null_value) orelse return error.OutOfMemory;
        return;
    }
    if (hv.isBool()) {
        out_value.* = api_value.putScalarOnShard(shard, .{ .boolean = hv.asBool() }) orelse return error.OutOfMemory;
        return;
    }
    if (hv.isInt32()) {
        out_value.* = api_value.putScalarOnShard(shard, .{ .number = @floatFromInt(hv.asInt32()) }) orelse return error.OutOfMemory;
        return;
    }
    if (hv.isDouble()) {
        out_value.* = api_value.putScalarOnShard(shard, .{ .number = hv.asFloat() }) orelse return error.OutOfMemory;
        return;
    }
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const slice = sso_api.copyValidatedSso(hv, &sso_buf) orelse return error.StaleValue;
        const str_val = switch (api_backend.newString(frame.ctx, slice)) {
            .ok => |v| v,
            else => return error.OutOfMemory,
        };
        out_value.* = api_value.putOwnedOnShard(shard, str_val) orelse {
            ActiveEngine.freeValue(frame.ctx, str_val);
            return error.OutOfMemory;
        };
        return;
    }
    return error.StaleValue;
}

pub fn localGlobal(scope: u64, out_global: *u64) ScopeError!void {
    out_global.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localGlobalWithFrame(frame, out_global);
}

pub inline fn localGlobalWithFrame(frame: *LocalFrame, out_global: *u64) ScopeError!void {
    out_global.* = 0;
    if (comptime backend.active_traits.uses_quickjs_c_api or isHandleLocalBackend()) {
        const g = ActiveEngine.getGlobalObject(frame.ctx);
        if (comptime isHandleLocalBackend()) if (g == null) return error.OutOfMemory;
        out_global.* = frame.pushBackendWithFlags(g, FLAG_OWNED | FLAG_IS_OBJ) orelse return error.OutOfMemory;
        return;
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = @import("../backend/jsc.zig");
        const g = m.jsc.JSContextGetGlobalObject(@ptrCast(frame.ctx));
        out_global.* = frame.pushBackendWithFlags(g, FLAG_IS_OBJ) orelse return error.OutOfMemory;
        return;
    }
    return error.Unsupported;
}

pub fn localNewObject(scope: u64, out_obj: *u64) ScopeError!void {
    out_obj.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localNewObjectWithFrame(frame, out_obj);
}

pub inline fn localNewObjectWithFrame(frame: *LocalFrame, out_obj: *u64) ScopeError!void {
    out_obj.* = 0;
    if (comptime backend.active_traits.uses_quickjs_c_api or isHandleLocalBackend()) {
        switch (api_backend.newObject(frame.ctx)) {
            .ok => |v| out_obj.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_OBJ) orelse return error.OutOfMemory,
            .exception => |e| {
                ActiveEngine.freeValue(frame.ctx, e);
                return error.OutOfMemory;
            },
            .out_of_memory => return error.OutOfMemory,
        }
        return;
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        if (api_backend.consumeConstructorFault()) return error.OutOfMemory;
        const m = @import("../backend/jsc.zig");
        const obj = m.jsc.JSObjectMake(@ptrCast(frame.ctx), null, null) orelse return error.OutOfMemory;
        out_obj.* = frame.pushBackendWithFlags(obj, FLAG_IS_OBJ) orelse return error.OutOfMemory;
        return;
    }
    return error.Unsupported;
}

pub fn localNewArray(scope: u64, out_arr: *u64) ScopeError!void {
    out_arr.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localNewArrayWithFrame(frame, out_arr);
}

pub inline fn localNewArrayWithFrame(frame: *LocalFrame, out_arr: *u64) ScopeError!void {
    out_arr.* = 0;
    if (comptime backend.active_traits.uses_quickjs_c_api or isHandleLocalBackend()) {
        switch (api_backend.newArray(frame.ctx, 0)) {
            .ok => |v| out_arr.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_OBJ) orelse return error.OutOfMemory,
            .exception => |e| {
                ActiveEngine.freeValue(frame.ctx, e);
                return error.OutOfMemory;
            },
            .out_of_memory => return error.OutOfMemory,
        }
        return;
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        if (api_backend.consumeConstructorFault()) return error.OutOfMemory;
        const m = @import("../backend/jsc.zig");
        var exc: m.jsc.JSValueRef = null;
        const arr = m.jsc.JSObjectMakeArray(@ptrCast(frame.ctx), 0, null, &exc) orelse return error.OutOfMemory;
        if (exc != null) return error.OutOfMemory;
        out_arr.* = frame.pushBackendWithFlags(arr, FLAG_IS_OBJ) orelse return error.OutOfMemory;
        return;
    }
    return error.Unsupported;
}

pub inline fn isAsciiSliceFast(bytes: []const u8) bool {
    var i: usize = 0;
    if (bytes.len >= 16) {
        const Vec = @Vector(16, u8);
        if (@reduce(.Or, @as(Vec, bytes[0..16].*)) >= 0x80) return false;
        i = 16;
        while (i + 64 <= bytes.len) {
            const limit = @min(i + 1024, bytes.len);
            var a0: Vec = @splat(0);
            var a1: Vec = @splat(0);
            var a2: Vec = @splat(0);
            var a3: Vec = @splat(0);
            while (i + 64 <= limit) : (i += 64) {
                a0 |= bytes[i..][0..16].*;
                a1 |= bytes[i + 16 ..][0..16].*;
                a2 |= bytes[i + 32 ..][0..16].*;
                a3 |= bytes[i + 48 ..][0..16].*;
            }
            if (@reduce(.Or, (a0 | a1) | (a2 | a3)) >= 0x80) return false;
        }
        var acc: Vec = @splat(0);
        while (i + 16 <= bytes.len) : (i += 16) {
            acc |= bytes[i..][0..16].*;
        }
        if (@reduce(.Or, acc) >= 0x80) return false;
    }
    var tail: u8 = 0;
    while (i < bytes.len) : (i += 1) tail |= bytes[i];
    return tail < 0x80;
}

pub fn localNewString(scope: u64, input: []const u8, out_local: *u64) ScopeError!void {
    out_local.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localNewStringWithFrame(frame, input, out_local);
}

pub inline fn localNewStringWithFrame(frame: *LocalFrame, input: []const u8, out_local: *u64) ScopeError!void {
    out_local.* = 0;
    if (input.len <= 6) {
        // Inline UTF-8 SSO validates and encodes <=6 bytes directly without entering any frame or backend VM.
        const sso = HyperValue.fromSso(input) orelse return error.InvalidArgument;
        out_local.* = sso.raw;
        return;
    }
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        switch (api_backend.newValidatedUtf8StringQjs(frame.ctx, input)) {
            .ok => |v| out_local.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_STR) orelse return error.OutOfMemory,
            .invalid_argument => return error.InvalidArgument,
            .out_of_memory => return error.OutOfMemory,
        }
        return;
    }
    if (comptime backend.active_traits.uses_jsc_c_api) {
        if (api_backend.peekConstructorFaultForTesting()) {
            if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidArgument;
            _ = api_backend.consumeConstructorFault();
            return error.OutOfMemory;
        }
        const common = @import("../backend/jsc/common.zig");
        switch (common.jsStringFromUtf8Checked(input)) {
            .ok => |js_str| {
                out_local.* = frame.pushBackendWithFlags(@ptrFromInt(@intFromPtr(js_str)), FLAG_JSC_STRING_REF) orelse {
                    @import("../backend/jsc.zig").jsc.JSStringRelease(js_str);
                    return error.OutOfMemory;
                };
            },
            .invalid_argument => return error.InvalidArgument,
            .out_of_memory => return error.OutOfMemory,
        }
        return;
    }
    const is_ascii = isAsciiSliceFast(input);
    if (!is_ascii and !std.unicode.utf8ValidateSlice(input)) return error.InvalidArgument;
    if (comptime isHandleLocalBackend()) {
        const res = if (is_ascii) api_backend.newAsciiString(frame.ctx, input) else api_backend.newString(frame.ctx, input);
        switch (res) {
            .ok => |v| out_local.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_STR) orelse return error.OutOfMemory,
            .exception => |e| {
                ActiveEngine.freeValue(frame.ctx, e);
                return error.OutOfMemory;
            },
            .out_of_memory => return error.OutOfMemory,
        }
        return;
    }
    return error.Unsupported;
}

pub fn localType(scope: u64, local_val: u64, out_kind: *c_int) ScopeError!void {
    out_kind.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    if (local_val == 0) return error.StaleValue;
    if (decodeLocalSlot(local_val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return error.StaleValue;
        const bv = found.val;
        if (comptime backend.active_traits.uses_jsc_c_api) {
            const m = @import("../backend/jsc.zig");
            const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
            if ((found.flags & FLAG_JSC_STRING_REF) != 0) {
                out_kind.* = 4;
                return;
            }
            const t = if ((found.flags & FLAG_IS_OBJ) != 0) m.jsc.kJSTypeObject else if ((found.flags & FLAG_IS_STR) != 0) m.jsc.kJSTypeString else m.jsc.JSValueGetType(ctx_ref, bv);
            out_kind.* = switch (t) {
                m.jsc.kJSTypeUndefined => 0,
                m.jsc.kJSTypeNull => 1,
                m.jsc.kJSTypeBoolean => 2,
                m.jsc.kJSTypeNumber => 3,
                m.jsc.kJSTypeString => 4,
                m.jsc.kJSTypeObject => if (m.jsc.JSValueIsArray(ctx_ref, bv)) 6 else if (m.jsc.JSObjectIsFunction(ctx_ref, @ptrCast(@constCast(bv)))) 7 else 5,
                m.jsc.kJSTypeSymbol => 8,
                m.jsc.kJSTypeBigInt => 9,
                else => 5,
            };
            return;
        }
        out_kind.* = if (ActiveEngine.isUndefined(frame.ctx, bv)) 0 else if (ActiveEngine.isNull(frame.ctx, bv)) 1 else if (ActiveEngine.isBool(frame.ctx, bv)) 2 else if (ActiveEngine.isNumber(frame.ctx, bv)) 3 else if (ActiveEngine.isString(frame.ctx, bv)) 4 else if (ActiveEngine.isArray(frame.ctx, bv)) 6 else if (ActiveEngine.isFunction(frame.ctx, bv)) 7 else if (ActiveEngine.isSymbol(frame.ctx, bv)) 8 else if (ActiveEngine.isBigInt(frame.ctx, bv)) 9 else 5;
        return;
    }
    const hv = HyperValue{ .raw = local_val };
    if (!hv.isPrimitive()) return error.StaleValue;
    if (hv.isUndefined()) {
        out_kind.* = 0;
    } else if (hv.isNull()) {
        out_kind.* = 1;
    } else if (hv.isBool()) {
        out_kind.* = 2;
    } else if (hv.isNumber()) {
        out_kind.* = 3;
    } else if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        if (sso_api.copyValidatedSso(hv, &sso_buf) == null) return error.StaleValue;
        out_kind.* = 4;
    } else return error.StaleValue;
}

pub fn localToBool(scope: u64, local_val: u64, out_flag: *bool) ScopeError!void {
    out_flag.* = false;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localToBoolWithFrame(frame, local_val, out_flag);
}

pub inline fn localToBoolWithFrame(frame: *LocalFrame, local_val: u64, out_flag: *bool) ScopeError!void {
    out_flag.* = false;
    if (local_val == 0) return error.StaleValue;
    if ((local_val & ~@as(u64, 1)) == hyper_value.VAL_FALSE.raw) {
        out_flag.* = (local_val & 1) != 0;
        return;
    }
    if (decodeLocalSlot(local_val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return error.StaleValue;
        if ((found.flags & (FLAG_IS_OBJ | FLAG_IS_STR | FLAG_JSC_STRING_REF)) != 0) return error.InvalidArgument;
        if (!ActiveEngine.isBool(frame.ctx, found.val)) return error.InvalidArgument;
        out_flag.* = ActiveEngine.toBool(frame.ctx, found.val) orelse return error.InvalidArgument;
        return;
    }
    const hv = HyperValue{ .raw = local_val };
    if (!hv.isPrimitive()) return error.StaleValue;
    return error.InvalidArgument;
}

pub fn localToNumber(scope: u64, local_val: u64, out_num: *f64) ScopeError!void {
    out_num.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localToNumberWithFrame(frame, local_val, out_num);
}

pub inline fn localToNumberWithFrame(frame: *LocalFrame, local_val: u64, out_num: *f64) ScopeError!void {
    out_num.* = 0;
    if (local_val == 0) return error.StaleValue;
    const hv = HyperValue{ .raw = local_val };
    if (hv.isInt32()) {
        out_num.* = @floatFromInt(hv.asInt32());
        return;
    }
    if (hv.isDouble()) {
        out_num.* = @bitCast(local_val);
        return;
    }
    if (decodeLocalSlot(local_val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return error.StaleValue;
        if ((found.flags & (FLAG_IS_OBJ | FLAG_IS_STR | FLAG_JSC_STRING_REF)) != 0) return error.InvalidArgument;
        if (!ActiveEngine.isNumber(frame.ctx, found.val)) return error.InvalidArgument;
        out_num.* = ActiveEngine.toFloat64(frame.ctx, found.val) orelse return error.InvalidArgument;
        return;
    }
    if (!hv.isPrimitive()) return error.StaleValue;
    return error.InvalidArgument;
}

pub fn localToUtf8Into(scope: u64, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) ScopeError!void {
    out_len.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    return localToUtf8IntoWithFrame(frame, local_val, dst, capacity, out_len, out_exception);
}

pub inline fn localToUtf8IntoWithFrame(frame: *LocalFrame, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) ScopeError!void {
    out_len.* = 0;
    out_exception.* = 0;
    if (local_val == 0) return error.StaleValue;
    const hv = HyperValue{ .raw = local_val };
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const bytes = sso_api.copyValidatedSso(hv, &sso_buf) orelse return error.StaleValue;
        out_len.* = bytes.len;
        const out_ptr = dst orelse return error.InvalidArgument;
        if (capacity < bytes.len) return error.InvalidArgument;
        if (bytes.len > 0) @memcpy(out_ptr[0..bytes.len], bytes);
        return;
    }

    // Fast path for inline QuickJS FLAG_IS_STR slots: copy directly without pinning or operand wrapping.
    if (comptime backend.active_traits.uses_quickjs_c_api) {
        if (decodeLocalSlot(local_val)) |decoded| {
            const hint: usize = decoded.hint;
            if (hint < INLINE_SLOTS_CAP and hint < frame.cursor and frame.inline_tokens[hint] == decoded.token and (frame.inline_flags[hint] & FLAG_IS_STR) != 0) {
                if (frame.pending_utf8_bytes != null) frame.clearPendingUtf8();
                const m = backend.ActiveEngineModule;
                const rc = m.c_api.jsbay_qjs_copy_utf8_into(frame.inline_vals[hint], dst, capacity, out_len);
                if (rc >= 0) return statusToScopeError(rc);
            }
        }
    }

    const op = switch (resolveLocalOperandUtf8Pinned(frame, local_val)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, op);

    if (frame.pending_utf8_bytes) |cached| {
        if (frame.pending_utf8_local == local_val) {
            if (dst) |out_ptr| {
                if (capacity >= cached.len) {
                    if (cached.len > 0) @memcpy(out_ptr[0..cached.len], cached);
                    out_len.* = cached.len;
                    frame.clearPendingUtf8();
                    return;
                }
            }
            out_len.* = cached.len;
            return error.InvalidArgument;
        }
        frame.clearPendingUtf8();
    }

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        const is_str = op.is_str or ActiveEngine.isString(frame.ctx, op.val);
        if (is_str) {
            const rc = m.c_api.jsbay_qjs_copy_utf8_into(op.val, dst, capacity, out_len);
            if (rc >= 0) return statusToScopeError(rc);
        }
        var op_exec: ?OpExecution = if (!is_str) try OpExecution.begin(frame, out_exception) else null;
        defer if (op_exec) |*ox| ox.abortEarly();
        const str_val = if (is_str) op.val else m.qjs.JS_ToString(frame.ctx, op.val);
        if (m.c_api.jsIsException(str_val)) {
            if (op_exec) |*ox| ox.noteException();
            const exc = m.qjs.JS_GetException(frame.ctx);
            if (op_exec) |*ox| {
                if (!ox.finishOkOrTeardown()) {
                    ActiveEngine.freeValue(frame.ctx, exc);
                    return error.InstanceNotFound;
                }
            } else if (frame.inst.isTeardownPendingAtomic()) {
                ActiveEngine.freeValue(frame.ctx, exc);
                return error.InstanceNotFound;
            }
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        defer if (!is_str) m.c_api.jsbay_qjs_JS_FreeValue(frame.ctx, str_val);
        if (op_exec) |*ox| {
            if (!ox.finishOkOrTeardown()) return error.InstanceNotFound;
        } else if (frame.inst.isTeardownPendingAtomic()) return error.InstanceNotFound;
        var len: usize = 0;
        const cstr = m.qjs.JS_ToCStringLen(frame.ctx, &len, str_val) orelse {
            const exc = m.qjs.JS_GetException(frame.ctx);
            ActiveEngine.freeValue(frame.ctx, exc);
            return error.OutOfMemory;
        };
        defer m.qjs.JS_FreeCString(frame.ctx, cstr);
        return switch (api_backend.copyValidatedUtf8(dst, capacity, out_len, cstr[0..len])) {
            .ok => {},
            .buffer_too_small => {
                if (!is_str and out_len.* > 0) {
                    const cached = frame.allocator.alloc(u8, out_len.*) catch return error.OutOfMemory;
                    var cached_len: usize = 0;
                    if (api_backend.copyValidatedUtf8(cached.ptr, cached.len, &cached_len, cstr[0..len]) != .ok) {
                        frame.allocator.free(cached);
                        return error.InvalidArgument;
                    }
                    const stored = if (cached_len == cached.len) cached else blk: {
                        const exact = frame.allocator.dupe(u8, cached[0..cached_len]) catch {
                            frame.allocator.free(cached);
                            return error.OutOfMemory;
                        };
                        frame.allocator.free(cached);
                        break :blk exact;
                    };
                    frame.clearPendingUtf8();
                    frame.pending_utf8_local = local_val;
                    frame.pending_utf8_bytes = stored;
                    frame.has_cleanup = true;
                }
                return error.InvalidArgument;
            },
            .invalid_argument => error.InvalidArgument,
        };
    }

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
        if (op.is_jsc_string_ref) {
            const js_str: m.jsc.JSStringRef = @ptrFromInt(@intFromPtr(op.val));
            if (common.jsStringToUtf8Into(js_str, dst, capacity, out_len)) return;
            return error.InvalidArgument;
        }
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        const is_str = op.is_str or (m.jsc.JSValueGetType(ctx_ref, op.val) == m.jsc.kJSTypeString);
        var op_exec: ?OpExecution = if (!is_str) try OpExecution.begin(frame, out_exception) else null;
        defer if (op_exec) |*ox| ox.abortEarly();
        var exc: m.jsc.JSValueRef = null;
        const js_str = m.jsc.JSValueToStringCopy(ctx_ref, op.val, &exc);
        if (exc != null) {
            if (op_exec) |*ox| {
                ox.noteException();
                if (!ox.finishOkOrTeardown()) return error.InstanceNotFound;
            } else if (frame.inst.isTeardownPendingAtomic()) return error.InstanceNotFound;
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        const text = js_str orelse return error.OutOfMemory;
        defer m.jsc.JSStringRelease(text);
        if (op_exec) |*ox| {
            if (!ox.finishOkOrTeardown()) return error.InstanceNotFound;
        } else if (frame.inst.isTeardownPendingAtomic()) return error.InstanceNotFound;
        if (common.jsStringToUtf8Into(text, dst, capacity, out_len)) return;
        if (!is_str and out_len.* > 0 and (dst == null or capacity < out_len.*)) {
            const cached = frame.allocator.alloc(u8, out_len.*) catch return error.OutOfMemory;
            var cached_len: usize = 0;
            if (!common.jsStringToUtf8Into(text, cached.ptr, cached.len, &cached_len)) {
                frame.allocator.free(cached);
                return error.InvalidArgument;
            }
            const stored = if (cached_len == cached.len) cached else blk: {
                const exact = frame.allocator.dupe(u8, cached[0..cached_len]) catch {
                    frame.allocator.free(cached);
                    return error.OutOfMemory;
                };
                frame.allocator.free(cached);
                break :blk exact;
            };
            frame.clearPendingUtf8();
            frame.pending_utf8_local = local_val;
            frame.pending_utf8_bytes = stored;
            frame.has_cleanup = true;
        }
        return error.InvalidArgument;
    }
    if (comptime isBridgeLocalBackend()) {
        return bridgeToUtf8Into(frame, local_val, op.val, op.is_str, dst, capacity, out_len, out_exception);
    }
    if (comptime backend.active_backend == .escargot) {
        return escargotToUtf8Into(frame, local_val, op.val, op.is_str, dst, capacity, out_len, out_exception);
    }
    return error.Unsupported;
}

pub fn escargotOpResult(result: @import("../backend/escargot/c_api.zig").OpResult) api_backend.Result {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.value != null) return .{ .ok = result.value };
    return .out_of_memory;
}

fn escargotBoolResult(result: @import("../backend/escargot/c_api.zig").BoolOpResult) api_backend.BoolResult {
    if (result.exception != null) return .{ .exception = result.exception };
    if (result.oom) return .out_of_memory;
    return .{ .ok = result.value };
}

fn escargotStringUtf8(frame: *LocalFrame, v: ActiveEngine.Value) ?[]u8 {
    const c = @import("../backend/escargot/c_api.zig");
    var len: usize = 0;
    const ptr = c.escargot_value_to_utf8_n(frame.ctx, v, &len) orelse return null;
    defer std.c.free(ptr);
    return frame.allocator.dupe(u8, ptr[0..len]) catch null;
}

/// Writes the string form of an Escargot value as UTF-8, caching converted non-string results when the destination is too small.
fn escargotToUtf8Into(
    frame: *LocalFrame,
    local_val: u64,
    val: ActiveEngine.Value,
    is_str_hint: bool,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_exception: *u64,
) ScopeError!void {
    const c = @import("../backend/escargot/c_api.zig");
    const is_str = is_str_hint or ActiveEngine.isString(frame.ctx, val);
    var owned_str: ActiveEngine.Value = null;
    defer if (owned_str) |sv| ActiveEngine.freeValue(frame.ctx, sv);
    var str_val = val;
    if (!is_str) {
        var op_exec = try OpExecution.begin(frame, out_exception);
        defer op_exec.abortEarly();
        const str_res = c.escargot_value_to_string_result(frame.ctx, val);
        if (str_res.exception != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (str_res.exception != null) ActiveEngine.freeValue(frame.ctx, str_res.exception) else ActiveEngine.freeValue(frame.ctx, str_res.value);
            return error.InstanceNotFound;
        }
        if (str_res.exception != null) {
            out_exception.* = captureOwnedBackendResult(frame, str_res.exception) orelse return error.OutOfMemory;
            return error.Exception;
        }
        str_val = str_res.value orelse return error.OutOfMemory;
        owned_str = str_val;
    } else if (frame.inst.isTeardownPendingAtomic()) {
        return error.InstanceNotFound;
    }
    const bytes = escargotStringUtf8(frame, str_val) orelse return error.OutOfMemory;
    defer frame.allocator.free(bytes);
    switch (api_backend.copyValidatedUtf8(dst, capacity, out_len, bytes)) {
        .ok => return,
        .invalid_argument => return error.InvalidArgument,
        .buffer_too_small => {
            if (!is_str and out_len.* > 0 and (dst == null or capacity < out_len.*)) {
                const cached = frame.allocator.dupe(u8, bytes) catch return error.OutOfMemory;
                frame.clearPendingUtf8();
                frame.pending_utf8_local = local_val;
                frame.pending_utf8_bytes = cached;
                frame.has_cleanup = true;
            }
            return error.InvalidArgument;
        },
    }
}

inline fn bridgeStringCopyUtf8Into(ctx: ActiveEngine.Context, v: ActiveEngine.Value, dst: ?[*]u8, capacity: usize, out_len: *usize) c_int {
    return if (comptime backend.isV8Backend(backend.active_backend))
        @import("../backend/v8/c_api.zig").v8_string_copy_utf8_into(ctx, v, dst, capacity, out_len)
    else if (comptime backend.isHermesBackend(backend.active_backend))
        @import("../backend/hermes/local_ops.zig").stringCopyUtf8Into(ctx, v, dst, capacity, out_len)
    else
        @import("../backend/jsvm/c_api.zig").jsvm_string_copy_utf8_into(ctx, v, dst, capacity, out_len);
}

fn bridgeToUtf8Into(
    frame: *LocalFrame,
    local_val: u64,
    val: ActiveEngine.Value,
    is_str_hint: bool,
    dst: ?[*]u8,
    capacity: usize,
    out_len: *usize,
    out_exception: *u64,
) ScopeError!void {
    const is_str = is_str_hint or ActiveEngine.isString(frame.ctx, val);
    if (is_str) {
        const rc = bridgeStringCopyUtf8Into(frame.ctx, val, dst, capacity, out_len);
        if (rc == 0) return;
        if (rc >= 0) return statusToScopeError(rc);
    }
    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();
    const str_res = if (comptime backend.isV8Backend(backend.active_backend))
        @import("../backend/v8/c_api.zig").v8_value_to_string_result(frame.ctx, val)
    else if (comptime backend.isHermesBackend(backend.active_backend))
        @import("../backend/hermes/c_api.zig").hermes_value_to_string_result(frame.ctx, val)
    else
        @import("../backend/jsvm/c_api.zig").jsvm_value_to_string_result(frame.ctx, val);
    if (str_res.exception != null) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (str_res.exception != null) ActiveEngine.freeValue(frame.ctx, str_res.exception) else ActiveEngine.freeValue(frame.ctx, str_res.value);
        return error.InstanceNotFound;
    }
    if (str_res.exception != null) {
        out_exception.* = captureOwnedBackendResult(frame, str_res.exception) orelse return error.OutOfMemory;
        return error.Exception;
    }
    const str_val = str_res.value orelse return error.OutOfMemory;
    defer ActiveEngine.freeValue(frame.ctx, str_val);
    const rc = bridgeStringCopyUtf8Into(frame.ctx, str_val, dst, capacity, out_len);
    if (rc == 0) return;
    if (rc == 6) return error.OutOfMemory;
    if ((rc == 2 or rc == -1) and out_len.* > 0 and (dst == null or capacity < out_len.*)) {
        const cached = frame.allocator.alloc(u8, out_len.*) catch return error.OutOfMemory;
        var cached_len: usize = 0;
        const rc2 = bridgeStringCopyUtf8Into(frame.ctx, str_val, cached.ptr, cached.len, &cached_len);
        if (rc2 != 0) {
            frame.allocator.free(cached);
            return if (rc2 == 6) error.OutOfMemory else error.InvalidArgument;
        }
        const stored = if (cached_len == cached.len) cached else blk: {
            const exact = frame.allocator.dupe(u8, cached[0..cached_len]) catch {
                frame.allocator.free(cached);
                return error.OutOfMemory;
            };
            frame.allocator.free(cached);
            break :blk exact;
        };
        frame.clearPendingUtf8();
        frame.pending_utf8_local = local_val;
        frame.pending_utf8_bytes = stored;
        frame.has_cleanup = true;
        return error.InvalidArgument;
    }
    return statusToScopeError(rc);
}

fn handleBridgeBoolResult(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    res: anytype,
    out_has: *bool,
    out_exception: *u64,
) ScopeError!void {
    if (res.exception != null) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (res.exception != null) ActiveEngine.freeValue(frame.ctx, res.exception);
        return error.InstanceNotFound;
    }
    if (res.exception != null) {
        out_exception.* = captureOwnedBackendResult(frame, res.exception) orelse return error.OutOfMemory;
        return error.Exception;
    }
    if (comptime @hasField(@TypeOf(res), "oom")) {
        if (res.oom) return error.OutOfMemory;
    }
    out_has.* = res.value;
}

pub inline fn resolveLocalToBridgeVal(
    frame: *LocalFrame,
    raw: u64,
    out_bv: *BridgeLocalValC,
    out_op: *ResolvedOperand,
    out_need_free: *bool,
) ScopeError!void {
    out_need_free.* = false;
    if (decodeLocalSlot(raw) != null) {
        const op = switch (resolveLocalOperandPinned(frame, raw)) {
            .ok => |v| v,
            .stale => return error.StaleValue,
            .oom => return error.OutOfMemory,
        };
        if (op.pin_frame != null or op.needs_free) {
            out_op.* = op;
            out_need_free.* = true;
        }
        out_bv.* = .{
            .kind = 0,
            .payload = @intFromPtr(op.val),
            .type_kind = if (op.is_str) 1 else if (op.is_obj) 2 else 0,
        };
        return;
    }
    const hv = HyperValue{ .raw = raw };
    if (!hv.isPrimitive()) return error.StaleValue;
    if (hv.isUndefined()) {
        out_bv.* = .{ .kind = 1 };
        return;
    }
    if (hv.isNull()) {
        out_bv.* = .{ .kind = 2 };
        return;
    }
    if (hv.isBool()) {
        out_bv.* = .{ .kind = 3, .payload = @intFromBool(hv.asBool()) };
        return;
    }
    if (hv.isInt32()) {
        out_bv.* = .{ .kind = 5, .payload = @as(u32, @bitCast(hv.asInt32())) };
        return;
    }
    if (hv.isDouble()) {
        out_bv.* = .{ .kind = 4, .payload = @bitCast(hv.asFloat()) };
        return;
    }
    const op = switch (resolvePrimitiveOperandSlow(frame, raw, false)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    out_op.* = op;
    out_need_free.* = true;
    out_bv.* = .{
        .kind = 0,
        .payload = @intFromPtr(op.val),
        .type_kind = if (op.is_str) 1 else if (op.is_obj) 2 else 0,
    };
}

inline fn bridgeResultHandle(res: BridgeLocalValC) ActiveEngine.Value {
    return @ptrFromInt(@as(usize, @truncate(res.payload)));
}

inline fn captureBridgeLocalValue(frame: *LocalFrame, res: BridgeLocalValC) ?u64 {
    return switch (res.kind) {
        1 => hyper_value.VAL_UNDEFINED.raw,
        2 => hyper_value.VAL_NULL.raw,
        3 => HyperValue.fromBool(res.payload != 0).raw,
        4 => HyperValue.fromFloat(@bitCast(res.payload)).raw,
        5 => HyperValue.fromInt32(@bitCast(@as(u32, @truncate(res.payload)))).raw,
        0 => blk: {
            const handle = bridgeResultHandle(res);
            const tflag: u8 = switch (res.type_kind) {
                1 => FLAG_IS_STR,
                2 => FLAG_IS_OBJ,
                else => 0,
            };
            break :blk frame.pushBackendWithFlags(handle, FLAG_OWNED | tflag);
        },
        else => null,
    };
}

pub fn finishBridgeLocalResult(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    res: BridgeLocalValC,
    out_value: ?*u64,
    out_exception: *u64,
) ScopeError!void {
    if (res.status == 1) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if ((res.status == 0 or res.status == 1) and res.kind == 0) {
            ActiveEngine.freeValue(frame.ctx, bridgeResultHandle(res));
        }
        return error.InstanceNotFound;
    }
    switch (res.status) {
        0 => {
            if (out_value) |dst_val| {
                dst_val.* = captureBridgeLocalValue(frame, res) orelse return error.OutOfMemory;
            } else if (res.kind == 0) {
                ActiveEngine.freeValue(frame.ctx, bridgeResultHandle(res));
            }
        },
        1 => {
            out_exception.* = captureBridgeLocalValue(frame, res) orelse return error.OutOfMemory;
            return error.Exception;
        },
        2 => return error.OutOfMemory,
        else => return error.InvalidArgument,
    }
}

inline fn boxBridgeBorrowedVal(frame: *LocalFrame, bv: BridgeLocalValC) ?u64 {
    return switch (bv.kind) {
        1 => hyper_value.VAL_UNDEFINED.raw,
        2 => hyper_value.VAL_NULL.raw,
        3 => HyperValue.fromBool(bv.payload != 0).raw,
        4 => HyperValue.fromFloat(@bitCast(bv.payload)).raw,
        5 => HyperValue.fromInt32(@bitCast(@as(u32, @truncate(bv.payload)))).raw,
        0 => blk: {
            const handle = bridgeResultHandle(bv);
            const tflag: u8 = switch (bv.type_kind) {
                1 => FLAG_IS_STR,
                2 => FLAG_IS_OBJ,
                else => 0,
            };
            break :blk frame.pushBackendWithFlags(handle, tflag);
        },
        else => null,
    };
}

fn materializeBridgeLocalResult(frame: *LocalFrame, raw_local: u64, status: u8) BridgeLocalValC {
    if (raw_local == 0) return .{ .status = 3 };
    if (decodeLocalSlot(raw_local) == null) {
        const hv = HyperValue{ .raw = raw_local };
        if (!hv.isPrimitive()) return .{ .status = 3 };
        if (hv.isUndefined()) return .{ .status = status, .kind = 1 };
        if (hv.isNull()) return .{ .status = status, .kind = 2 };
        if (hv.isBool()) return .{ .status = status, .kind = 3, .payload = @intFromBool(hv.asBool()) };
        if (hv.isInt32()) return .{ .status = status, .kind = 5, .payload = @as(u32, @bitCast(hv.asInt32())) };
        if (hv.isDouble()) return .{ .status = status, .kind = 4, .payload = @bitCast(hv.asFloat()) };
    }
    return switch (materializeForVmReturn(frame, raw_local)) {
        .ok => |val| .{ .status = status, .kind = 0, .payload = @intFromPtr(val) },
        .invalid => .{ .status = 3 },
        .oom => .{ .status = 2 },
    };
}

pub fn jscCoerceObject(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    val: ActiveEngine.Value,
    out_exception: *u64,
) ScopeError!@import("../backend/jsc.zig").jsc.JSObjectRef {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    var exc: m.jsc.JSValueRef = null;
    const coerced = m.jsc.JSValueToObject(ctx_ref, val, &exc);
    if (exc != null) {
        op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
        out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
        return error.Exception;
    }
    if (coerced == null) {
        op_exec.abortEarly();
        return error.OutOfMemory;
    }
    return coerced;
}

pub fn localGetKey(scope: u64, object_local: u64, key_handle: u64, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    const op_flags = try checkScopeOperationalWithFlags(frame);
    return localGetKeyWithFrame(frame, op_flags, object_local, key_handle, out_value, out_exception);
}

pub inline fn localGetKeyWithFrame(frame: *LocalFrame, op_flags: u32, object_local: u64, key_handle: u64, out_value: *u64, out_exception: *u64) ScopeError!void {
    out_value.* = 0;
    out_exception.* = 0;
    const key_table = property_keys.tableForInst(frame.inst) orelse return error.StaleValue;
    const key_pin = property_keys.pinInTable(key_table, key_handle) orelse return error.StaleValue;
    defer key_pin.unpin(frame.ctx);
    if (comptime isBridgeLocalBackend()) {
        var obj_bv: BridgeLocalValC = undefined;
        var obj_op: ResolvedOperand = undefined;
        var need_free = false;
        try resolveLocalToBridgeVal(frame, object_local, &obj_bv, &obj_op, &need_free);
        defer if (need_free) freeOperand(frame.ctx, obj_op);
        var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
        defer op_exec.abortEarly();
        const res = if (comptime backend.isV8Backend(backend.active_backend))
            @import("../backend/v8/c_api.zig").v8_get_key_local(frame.ctx, obj_bv, key_pin.backend_key.ptr)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            @import("../backend/hermes/local_ops.zig").getKeyLocal(frame.ctx, obj_bv, key_pin.backend_key.ptr)
        else
            @import("../backend/jsvm/c_api.zig").jsvm_get_key_local(frame.ctx, obj_bv, key_pin.backend_key.ptr);
        return finishBridgeLocalResult(frame, &op_exec, res, out_value, out_exception);
    }
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);

    var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        const raw = m.qjs.JS_GetProperty(frame.ctx, obj_op.val, @intCast(key_pin.backend_key.atom));
        const caught_exc: ?ActiveEngine.Value = if (m.c_api.jsIsException(raw)) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else ActiveEngine.freeValue(frame.ctx, raw);
            return error.InstanceNotFound;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        out_value.* = captureOwnedBackendResult(frame, raw) orelse return error.OutOfMemory;
        return;
    }

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else
            try jscCoerceObject(frame, &op_exec, obj_op.val, out_exception);
        const js_str: m.jsc.JSStringRef = @ptrFromInt(key_pin.backend_key.jsc_str);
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
    if (comptime backend.active_backend == .escargot) {
        const c = @import("../backend/escargot/c_api.zig");
        const key_ptr: ?[*]const u8 = if (key_pin.backend_key.ptr) |kp| @ptrCast(kp) else null;
        const key_len: usize = key_pin.backend_key.atom;
        return finishBackendResult(frame, &op_exec, escargotOpResult(c.escargot_get_property_n_result(frame.ctx, obj_op.val, key_ptr, key_len)), out_value, out_exception);
    }
    return error.Unsupported;
}

pub fn localSetKey(scope: u64, object_local: u64, key_handle: u64, value_local: u64, out_exception: *u64) ScopeError!void {
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    const op_flags = try checkScopeOperationalWithFlags(frame);
    return localSetKeyWithFrame(frame, op_flags, object_local, key_handle, value_local, out_exception);
}

pub inline fn localSetKeyWithFrame(frame: *LocalFrame, op_flags: u32, object_local: u64, key_handle: u64, value_local: u64, out_exception: *u64) ScopeError!void {
    out_exception.* = 0;
    const key_table = property_keys.tableForInst(frame.inst) orelse return error.StaleValue;
    const key_pin = property_keys.pinInTable(key_table, key_handle) orelse return error.StaleValue;
    defer key_pin.unpin(frame.ctx);
    if (comptime isBridgeLocalBackend()) {
        var obj_bv: BridgeLocalValC = undefined;
        var obj_op: ResolvedOperand = undefined;
        var obj_free = false;
        try resolveLocalToBridgeVal(frame, object_local, &obj_bv, &obj_op, &obj_free);
        defer if (obj_free) freeOperand(frame.ctx, obj_op);
        var val_bv: BridgeLocalValC = undefined;
        var val_op: ResolvedOperand = undefined;
        var val_free = false;
        try resolveLocalToBridgeVal(frame, value_local, &val_bv, &val_op, &val_free);
        defer if (val_free) freeOperand(frame.ctx, val_op);
        var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
        defer op_exec.abortEarly();
        const res = if (comptime backend.isV8Backend(backend.active_backend))
            @import("../backend/v8/c_api.zig").v8_set_key_local(frame.ctx, obj_bv, key_pin.backend_key.ptr, val_bv)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            @import("../backend/hermes/local_ops.zig").setKeyLocal(frame.ctx, obj_bv, key_pin.backend_key.ptr, val_bv)
        else
            @import("../backend/jsvm/c_api.zig").jsvm_set_key_local(frame.ctx, obj_bv, key_pin.backend_key.ptr, val_bv);
        return finishBridgeLocalResult(frame, &op_exec, res, null, out_exception);
    }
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

    var op_exec = try OpExecution.beginWithFlags(frame, op_flags, out_exception);
    defer op_exec.abortEarly();

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        const consumed_val = if (val_op.needs_free) val_op.val else ActiveEngine.dupValue(frame.ctx, val_op.val);
        // Transfer any temporary QJS ownership into JS_SetProperty before calling into the VM while preserving pinned_ceil unwind in defer.
        val_op.needs_free = false;
        const rc = m.qjs.JS_SetProperty(frame.ctx, obj_op.val, @intCast(key_pin.backend_key.atom), consumed_val);
        const caught_exc: ?ActiveEngine.Value = if (rc < 0) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc);
            return error.InstanceNotFound;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        return;
    }

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = @import("../backend/jsc.zig");
        const set_strict = frame.getJscSetStrict() orelse return error.OutOfMemory;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        // Reuse the JSValueProtect-ed JSValueRef already held by PropertyKey (pinned until defer unpin).
        std.debug.assert(key_pin.backend_key.jsc_val != 0);
        const key_val: m.jsc.JSValueRef = @ptrFromInt(key_pin.backend_key.jsc_val);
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
    if (comptime backend.active_backend == .escargot) {
        const c = @import("../backend/escargot/c_api.zig");
        const key_ptr: ?[*]const u8 = if (key_pin.backend_key.ptr) |kp| @ptrCast(kp) else null;
        const key_len: usize = key_pin.backend_key.atom;
        var dummy: u64 = 0;
        return finishBackendResult(frame, &op_exec, escargotOpResult(c.escargot_set_property_n_result(frame.ctx, obj_op.val, key_ptr, key_len, val_op.val)), &dummy, out_exception);
    }
    return error.Unsupported;
}

pub fn localHasKey(scope: u64, object_local: u64, key_handle: u64, out_has: *bool, out_exception: *u64) ScopeError!void {
    out_has.* = false;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return error.StaleValue;
    try checkScopeOperational(frame);
    const key_table = property_keys.tableForInst(frame.inst) orelse return error.StaleValue;
    const key_pin = property_keys.pinInTable(key_table, key_handle) orelse return error.StaleValue;
    defer key_pin.unpin(frame.ctx);
    if (comptime isBridgeLocalBackend()) {
        var obj_bv: BridgeLocalValC = undefined;
        var obj_op: ResolvedOperand = undefined;
        var need_free = false;
        try resolveLocalToBridgeVal(frame, object_local, &obj_bv, &obj_op, &need_free);
        defer if (need_free) freeOperand(frame.ctx, obj_op);
        var op_exec = try OpExecution.begin(frame, out_exception);
        defer op_exec.abortEarly();
        const res = if (comptime backend.isV8Backend(backend.active_backend))
            @import("../backend/v8/c_api.zig").v8_has_key_local(frame.ctx, obj_bv, key_pin.backend_key.ptr)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            @import("../backend/hermes/local_ops.zig").hasKeyLocal(frame.ctx, obj_bv, key_pin.backend_key.ptr)
        else
            @import("../backend/jsvm/c_api.zig").jsvm_has_key_local(frame.ctx, obj_bv, key_pin.backend_key.ptr);
        return handleBridgeBoolResult(frame, &op_exec, res, out_has, out_exception);
    }
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return error.StaleValue,
        .oom => return error.OutOfMemory,
    };
    defer freeOperand(frame.ctx, obj_op);

    var op_exec = try OpExecution.begin(frame, out_exception);
    defer op_exec.abortEarly();

    if (comptime backend.active_traits.uses_quickjs_c_api) {
        const m = backend.ActiveEngineModule;
        if (m.c_api.jsbay_qjs_JS_IsObject(obj_op.val) == 0) {
            return finishTypeError(frame, &op_exec, "cannot use 'in' operator on non-object", out_exception);
        }
        const res = m.qjs.JS_HasProperty(frame.ctx, obj_op.val, @intCast(key_pin.backend_key.atom));
        const caught_exc: ?ActiveEngine.Value = if (res < 0) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc);
            return error.InstanceNotFound;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        out_has.* = res != 0;
        return;
    }

    if (comptime backend.active_traits.uses_jsc_c_api) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        if (!obj_op.is_obj and !m.jsc.JSValueIsObject(ctx_ref, obj_op.val)) {
            return finishTypeError(frame, &op_exec, "cannot use 'in' operator on non-object", out_exception);
        }
        const prop_val: m.jsc.JSValueRef = @ptrFromInt(key_pin.backend_key.jsc_val);
        const found = m.jsc.JSObjectHasPropertyForKey(ctx_ref, @ptrCast(@constCast(obj_op.val)), prop_val, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return error.InstanceNotFound;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
            return error.Exception;
        }
        out_has.* = found;
        return;
    }
    if (comptime isBridgeLocalBackend()) {
        if (!obj_op.is_obj and !ActiveEngine.isObjectVal(frame.ctx, obj_op.val)) {
            return finishTypeError(frame, &op_exec, "cannot use 'in' operator on non-object", out_exception);
        }
        const res = if (comptime backend.isV8Backend(backend.active_backend))
            @import("../backend/v8/c_api.zig").v8_has_key_result(frame.ctx, obj_op.val, key_pin.backend_key.ptr)
        else if (comptime backend.isHermesBackend(backend.active_backend))
            @import("../backend/hermes/c_api.zig").hermes_has_atom_result(frame.ctx, obj_op.val, key_pin.backend_key.ptr)
        else
            @import("../backend/jsvm/c_api.zig").jsvm_has_key_result(frame.ctx, obj_op.val, key_pin.backend_key.ptr);
        return handleBridgeBoolResult(frame, &op_exec, res, out_has, out_exception);
    }
    if (comptime backend.active_backend == .escargot) {
        const c = @import("../backend/escargot/c_api.zig");
        const key_ptr: ?[*]const u8 = if (key_pin.backend_key.ptr) |kp| @ptrCast(kp) else null;
        const key_len: usize = key_pin.backend_key.atom;
        return finishBackendBool(frame, &op_exec, escargotBoolResult(c.escargot_has_n_result(frame.ctx, obj_op.val, key_ptr, key_len)), out_has, out_exception);
    }
    return error.Unsupported;
}

pub const INLINE_ARGS_CAP: usize = 8;

pub const local_call_ops = @import("local_call_ops.zig");
pub const ResolvedArgs = local_call_ops.ResolvedArgs;
pub const localCallFixed = local_call_ops.localCallFixed;
pub const resolveFixedArgToJsc = local_call_ops.resolveFixedArgToJsc;
pub const resolveFixedArgToBackend = local_call_ops.resolveFixedArgToBackend;
pub const defaultUndefinedBackendValue = local_call_ops.defaultUndefinedBackendValue;
pub const localCallFixedWithFrame = local_call_ops.localCallFixedWithFrame;
pub const CALL_FLAG_SLOPPY_THIS = local_call_ops.CALL_FLAG_SLOPPY_THIS;
pub const localCall = local_call_ops.localCall;
pub const localCallWithBehaviorFlags = local_call_ops.localCallWithBehaviorFlags;
pub const localCallWithFrame = local_call_ops.localCallWithFrame;
pub const executeJscCallWithFunctionCallFlags = local_call_ops.executeJscCallWithFunctionCallFlags;
pub const executeLocalCallFlags = local_call_ops.executeLocalCallFlags;
pub const BridgeResolvedArgs = local_call_ops.BridgeResolvedArgs;
pub const executeBridgeCallSlice = local_call_ops.executeBridgeCallSlice;
pub const localGetIndex = local_call_ops.localGetIndex;
pub const localGetIndexWithFrame = local_call_ops.localGetIndexWithFrame;
pub const localSetIndex = local_call_ops.localSetIndex;
pub const localSetIndexWithFrame = local_call_ops.localSetIndexWithFrame;
pub const localConstruct = local_call_ops.localConstruct;
pub const localNewJson = local_call_ops.localNewJson;
pub const localToJsonInto = local_call_ops.localToJsonInto;
pub const localToJsonIntoWithFrame = local_call_ops.localToJsonIntoWithFrame;
pub const localNewArrayBuffer = local_call_ops.localNewArrayBuffer;
pub const LocalBytesDeallocatorFn = local_call_ops.LocalBytesDeallocatorFn;
pub const LocalBufferBorrowFn = local_call_ops.LocalBufferBorrowFn;
pub const localNewArrayBufferNoCopy = local_call_ops.localNewArrayBufferNoCopy;
pub const localCopyBufferInto = local_call_ops.localCopyBufferInto;
pub const localCopyBufferIntoWithFrame = local_call_ops.localCopyBufferIntoWithFrame;
pub const localWithBufferBytes = local_call_ops.localWithBufferBytes;
fn materializeForVmReturn(frame: *LocalFrame, raw_local: u64) union(enum) { ok: ActiveEngine.Value, invalid, oom } {
    if (raw_local == 0) return .invalid;
    if (decodeLocalSlot(raw_local)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return .invalid;
        var val = found.val;
        if (comptime backend.active_traits.uses_quickjs_c_api or isHandleLocalBackend()) {
            if (found.owner_frame == frame and (found.flags & FLAG_OWNED) != 0) {
                frame.clearSlotOwnedFlag(found.slot_idx);
                return .{ .ok = val };
            }
            const duped = api_value.validateDuplicatedValue(frame.ctx, val, ActiveEngine.dupValue(frame.ctx, val)) orelse return .oom;
            return .{ .ok = duped };
        }
        if (comptime backend.active_traits.uses_jsc_c_api) {
            if ((found.flags & FLAG_JSC_STRING_REF) != 0) {
                val = promoteJscStringSlot(found.owner_frame, found.slot_idx, val) orelse return .oom;
            }
        }
        return .{ .ok = val };
    }
    return switch (resolveLocalOperandImpl(frame, raw_local, false, false)) {
        .ok => |v| .{ .ok = v.val },
        .stale => .invalid,
        .oom => .oom,
    };
}

/// Convert a Local returned by a zero-boxing host callback into an owned backend JSValue for QuickJS/JSC VM return.
pub fn runLocalCallback(
    ctx: ActiveEngine.Context,
    instance_id: i32,
    allocator: std.mem.Allocator,
    shard: ?*api_value.ValueShard,
    callback: LocalCallback,
    user_data: ?*anyopaque,
    this_val: ActiveEngine.Value,
    args: []const ActiveEngine.Value,
) @TypeOf(runLocalCallbackBound(ctx, instance_id, allocator, shard, null, null, callback, user_data, this_val, args)) {
    return runLocalCallbackBound(ctx, instance_id, allocator, shard, null, null, callback, user_data, this_val, args);
}

const LocalCallbackOutcome = union(enum) {
    ok: ActiveEngine.Value,
    exception: ActiveEngine.Value,
    error_message: [*:0]const u8,
};

pub fn runBridgeLocalCallbackBound(
    ctx: ActiveEngine.Context,
    instance_id: i32,
    allocator: std.mem.Allocator,
    shard: ?*api_value.ValueShard,
    bound_inst: ?*instance_map.EngineInstance,
    bound_state: ?*engine_thread.InstanceThreadState,
    callback: LocalCallback,
    user_data: ?*anyopaque,
    this_val: BridgeLocalValC,
    args: []const BridgeLocalValC,
) BridgeLocalValC {
    var inst_ptr: ?*instance_map.EngineInstance = bound_inst;
    var state_ptr: ?*engine_thread.InstanceThreadState = bound_state;
    var inherited_in_turn = false;
    var inherited_turn: ?*TurnState = null;
    const tl_ptr = &local_frame.tl;
    if (tl_ptr.top_frame) |outer| {
        if (outer.instance_id == instance_id) {
            inst_ptr = outer.inst;
            state_ptr = outer.thread_state;
            inherited_in_turn = outer.in_turn;
            inherited_turn = outer.turn_state;
        }
    }
    const inst = inst_ptr orelse instance_map.getInstance(instance_id) orelse return .{ .status = 3 };
    const thread_state = state_ptr orelse engine_thread.threadStateForFastPath(instance_id) orelse return .{ .status = 3 };
    if (inherited_turn == null and tl_ptr.active_turn != null) {
        inherited_turn = currentTurnForInstance(inst);
        inherited_in_turn = inherited_turn != null;
    }

    var frame = LocalFrame{
        .scope_id = allocScopeId(),
        .prev = tl_ptr.top_frame,
        .instance_id = instance_id,
        .engine_generation = inst.generation,
        .allocator = allocator,
        .ctx = ctx,
        .inst = inst,
        .thread_state = thread_state,
        .shard = shard,
        .in_turn = inherited_in_turn,
        .turn_state = inherited_turn,
    };
    tl_ptr.top_frame = &frame;
    defer {
        tl_ptr.top_frame = frame.prev;
        frame.deinitAll();
    }
    const this_local = boxBridgeBorrowedVal(&frame, this_val) orelse return .{ .status = 2 };
    var out_local: u64 = 0;
    var exc_local: u64 = 0;
    var rc: c_int = undefined;
    if (args.len == 0) {
        rc = callback(frame.scope_id, user_data, this_local, 0, null, &out_local, &exc_local);
    } else if (args.len <= INLINE_ARGS_CAP) {
        var stack_locals: [INLINE_ARGS_CAP]u64 = undefined;
        for (args, 0..) |arg, idx| {
            stack_locals[idx] = boxBridgeBorrowedVal(&frame, arg) orelse return .{ .status = 2 };
        }
        rc = callback(frame.scope_id, user_data, this_local, args.len, &stack_locals, &out_local, &exc_local);
    } else {
        const heap_locals = allocator.alloc(u64, args.len) catch return .{ .status = 2 };
        defer allocator.free(heap_locals);
        for (args, 0..) |arg, idx| {
            heap_locals[idx] = boxBridgeBorrowedVal(&frame, arg) orelse return .{ .status = 2 };
        }
        rc = callback(frame.scope_id, user_data, this_local, args.len, heap_locals.ptr, &out_local, &exc_local);
    }
    if (rc == 0 and out_local != 0 and exc_local == 0) {
        return materializeBridgeLocalResult(&frame, out_local, 0);
    }
    if (rc == 1 and out_local == 0 and exc_local != 0) {
        return materializeBridgeLocalResult(&frame, exc_local, 1);
    }
    return .{ .status = 3 };
}

pub fn runLocalCallbackBound(
    ctx: ActiveEngine.Context,
    instance_id: i32,
    allocator: std.mem.Allocator,
    shard: ?*api_value.ValueShard,
    bound_inst: ?*instance_map.EngineInstance,
    bound_state: ?*engine_thread.InstanceThreadState,
    callback: LocalCallback,
    user_data: ?*anyopaque,
    this_val: ActiveEngine.Value,
    args: []const ActiveEngine.Value,
) LocalCallbackOutcome {
    var inst_ptr: ?*instance_map.EngineInstance = bound_inst;
    var state_ptr: ?*engine_thread.InstanceThreadState = bound_state;
    var inherited_in_turn = false;
    var inherited_turn: ?*TurnState = null;
    const tl_ptr = &local_frame.tl;
    if (tl_ptr.top_frame) |outer| {
        if (outer.instance_id == instance_id) {
            inst_ptr = outer.inst;
            state_ptr = outer.thread_state;
            inherited_in_turn = outer.in_turn;
            inherited_turn = outer.turn_state;
        }
    }
    const inst = inst_ptr orelse instance_map.getInstance(instance_id) orelse return .{ .error_message = "native binding is gone" };
    const thread_state = state_ptr orelse engine_thread.threadStateForFastPath(instance_id) orelse return .{ .error_message = "native binding is gone" };
    if (inherited_turn == null and tl_ptr.active_turn != null) {
        inherited_turn = currentTurnForInstance(inst);
        inherited_in_turn = inherited_turn != null;
    }

    var frame = LocalFrame{
        .scope_id = allocScopeId(),
        .prev = tl_ptr.top_frame,
        .instance_id = instance_id,
        .engine_generation = inst.generation,
        .allocator = allocator,
        .ctx = ctx,
        .inst = inst,
        .thread_state = thread_state,
        .shard = shard,
        .in_turn = inherited_in_turn,
        .turn_state = inherited_turn,
    };
    tl_ptr.top_frame = &frame;
    defer {
        tl_ptr.top_frame = frame.prev;
        frame.deinitAll();
    }
    return runLocalCallbackInFrame(&frame, frame.scope_id, allocator, callback, user_data, this_val, args);
}

noinline fn runLocalCallbackManyArgs(
    frame: *LocalFrame,
    cb_scope_id: u64,
    allocator: std.mem.Allocator,
    callback: LocalCallback,
    user_data: ?*anyopaque,
    this_local: u64,
    args: []const ActiveEngine.Value,
    out_local: *u64,
    exc_local: *u64,
) ?c_int {
    if (args.len <= INLINE_ARGS_CAP) {
        var stack_locals: [INLINE_ARGS_CAP]u64 = undefined;
        for (args, 0..) |arg, idx| {
            stack_locals[idx] = boxBorrowedToLocal(frame, arg) orelse return null;
        }
        return callback(cb_scope_id, user_data, this_local, args.len, &stack_locals, out_local, exc_local);
    }
    const heap_locals = allocator.alloc(u64, args.len) catch return null;
    defer allocator.free(heap_locals);
    for (args, 0..) |arg, idx| {
        heap_locals[idx] = boxBorrowedToLocal(frame, arg) orelse return null;
    }
    return callback(cb_scope_id, user_data, this_local, args.len, heap_locals.ptr, out_local, exc_local);
}

inline fn runLocalCallbackInFrame(
    frame: *LocalFrame,
    cb_scope_id: u64,
    allocator: std.mem.Allocator,
    callback: LocalCallback,
    user_data: ?*anyopaque,
    this_val: ActiveEngine.Value,
    args: []const ActiveEngine.Value,
) LocalCallbackOutcome {
    const this_local = boxBorrowedToLocal(frame, this_val) orelse return .{ .error_message = "out of memory" };
    var out_local: u64 = 0;
    var exc_local: u64 = 0;
    var rc: c_int = undefined;
    if (args.len == 0) {
        rc = callback(cb_scope_id, user_data, this_local, 0, null, &out_local, &exc_local);
    } else if (args.len <= 8) {
        var stack_locals: [8]u64 = undefined;
        for (args, 0..) |arg, idx| {
            stack_locals[idx] = boxBorrowedToLocal(frame, arg) orelse return .{ .error_message = "out of memory" };
        }
        rc = callback(cb_scope_id, user_data, this_local, args.len, &stack_locals, &out_local, &exc_local);
    } else {
        rc = runLocalCallbackManyArgs(frame, cb_scope_id, allocator, callback, user_data, this_local, args, &out_local, &exc_local) orelse return .{ .error_message = "out of memory" };
    }

    if (rc == 0 and out_local != 0 and exc_local == 0) {
        if (comptime backend.active_traits.uses_quickjs_c_api) {
            if (out_local == hyper_value.VAL_UNDEFINED.raw) return .{ .ok = backend.ActiveEngineModule.c_api.JS_UNDEFINED };
            const m = backend.ActiveEngineModule;
            if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
                if (decodeLocalSlot(out_local) == null) {
                    const hv = HyperValue{ .raw = out_local };
                    if (hv.isInt32()) return .{ .ok = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32()) };
                    if (hv.isDouble()) return .{ .ok = .{ .u = .{ .float64 = hv.asFloat() }, .tag = m.qjs.JS_TAG_FLOAT64 } };
                    if (hv.isNull()) return .{ .ok = m.c_api.JS_NULL };
                    if (hv.isBool()) return .{ .ok = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool())) };
                }
            }
        }
        return switch (materializeForVmReturn(frame, out_local)) {
            .ok => |val| .{ .ok = val },
            .invalid => .{ .error_message = "invalid native callback result" },
            .oom => .{ .error_message = "out of memory" },
        };
    }
    if (rc == 1 and out_local == 0 and exc_local != 0) {
        return switch (materializeForVmReturn(frame, exc_local)) {
            .ok => |val| .{ .exception = val },
            .invalid => .{ .error_message = "invalid native callback exception" },
            .oom => .{ .error_message = "out of memory" },
        };
    }
    return .{ .error_message = "native callback returned invalid status" };
}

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

fn finishBackendBool(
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
            const m = @import("../backend/jsc.zig");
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
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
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
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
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

noinline fn finishBatchOpFailure(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    caught_exc: ?ActiveEngine.Value,
    extra_raw: ?ActiveEngine.Value,
    out_exception: *u64,
) ScopeError {
    if (caught_exc != null) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else if (extra_raw) |raw| ActiveEngine.freeValue(frame.ctx, raw);
        return error.InstanceNotFound;
    }
    if (caught_exc) |exc| {
        out_exception.* = captureOwnedBackendResult(frame, exc) orelse return error.OutOfMemory;
        return error.Exception;
    }
    return error.InvalidArgument;
}

pub const zig_scope = @import("local_zig_scope.zig");

pub const plan_host = struct {
    pub const LocalFrame = @import("local_scope.zig").LocalFrame;
    pub const OpExecution = @import("local_scope.zig").OpExecution;
    pub const ResolvedOperand = @import("local_scope.zig").ResolvedOperand;
    pub const findActiveScope = @import("local_scope.zig").findActiveScope;
    pub const checkScopeOperationalWithFlags = @import("local_scope.zig").checkScopeOperationalWithFlags;
    pub const finishBatchOpFailure = @import("local_scope.zig").finishBatchOpFailure;
    pub const finishTypeError = @import("local_scope.zig").finishTypeError;
    pub const defaultUndefinedBackendValue = @import("local_scope.zig").defaultUndefinedBackendValue;
    pub const resolveLocalOperandPinned = @import("local_scope.zig").resolveLocalOperandPinned;
    pub const freeOperand = @import("local_scope.zig").freeOperand;
    pub const qjsInt32FromVal = @import("local_scope.zig").qjsInt32FromVal;
};

test "local_scope: token counter rejects exhaustion instead of wrapping" {
    var counter = std.atomic.Value(u64).init(@as(u64, MAX_LOCAL_TOKEN) - 1);
    var cur: u64 = 0;
    var end: u64 = 0;
    try std.testing.expectEqual(@as(?LocalToken, MAX_LOCAL_TOKEN - 1), allocLocalTokenFromCounter(&counter, &cur, &end));
    try std.testing.expectEqual(@as(?LocalToken, MAX_LOCAL_TOKEN), allocLocalTokenFromCounter(&counter, &cur, &end));
    try std.testing.expectEqual(@as(?LocalToken, null), allocLocalTokenFromCounter(&counter, &cur, &end));
    try std.testing.expectEqual(@as(u64, MAX_LOCAL_TOKEN) + 1, counter.load(.monotonic));
}
