//! JS-to-native local callback dispatch and VM return materialization.
const std = @import("std");
const ls = @import("local_scope.zig");
const backend = ls.backend;
const ActiveEngine = ls.ActiveEngine;
const hyper_value = ls.hyper_value;
const HyperValue = ls.HyperValue;
const allocScopeId = ls.allocScopeId;
const resolveLocalOperandImpl = ls.resolveLocalOperandImpl;
const local_frame = ls.local_frame;
const LocalFrame = ls.LocalFrame;
const promoteJscStringSlot = ls.promoteJscStringSlot;
const INLINE_ARGS_CAP = ls.INLINE_ARGS_CAP;
const LocalCallback = ls.LocalCallback;
const BridgeLocalValC = ls.BridgeLocalValC;
const TurnState = ls.TurnState;
const decodeLocalSlot = ls.decodeLocalSlot;
const isHandleLocalBackend = ls.isHandleLocalBackend;
const isBridgeLocalBackend = ls.isBridgeLocalBackend;
const FLAG_OWNED = ls.FLAG_OWNED;
const FLAG_JSC_STRING_REF = ls.FLAG_JSC_STRING_REF;
const api_value = ls.api_value;
const boxBorrowedValue = ls.boxBorrowedValue;
const boxBorrowedToLocal = ls.boxBorrowedToLocal;
const boxBridgeBorrowedVal = ls.boxBridgeBorrowedVal;
const materializeBridgeLocalResult = ls.materializeBridgeLocalResult;
const resolvePrimitiveOperandSlow = ls.resolvePrimitiveOperandSlow;
const qjsMkValInt32 = ls.qjsMkValInt32;
const currentTurnForInstance = ls.currentTurnForInstance;
const instance_map = ls.instance_map;
const engine_thread = ls.engine_thread;
const runtime_control = ls.runtime_control;
const api_backend = ls.api_backend;

pub fn materializeForVmReturn(frame: *LocalFrame, raw_local: u64) union(enum) { ok: ActiveEngine.Value, invalid, oom } {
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
        frame.deinitAll();
        tl_ptr.top_frame = frame.prev;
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
        frame.deinitAll();
        tl_ptr.top_frame = frame.prev;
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
    } else if (args.len <= INLINE_ARGS_CAP) {
        var stack_locals: [INLINE_ARGS_CAP]u64 = undefined;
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
            if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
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
