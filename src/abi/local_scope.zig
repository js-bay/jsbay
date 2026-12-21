//! Thread-confined stack local value scope and zero-boxing callback runtime for C ABI v2 hot paths.
//!
//! Primitive numbers, booleans, undefined, null, and <=6B UTF-8 strings travel inline as HyperValue values without touching any slot store or backend VM. Heap-backed JS values reside on stack-scoped LocalFrames indexed by non-wrapping 34-bit monotonic epoch tokens and O(1) direct 12-bit chunk indices up to 4094 slots; inline slots [0..127] avoid JSC JSValueProtect while >=128 stable 128-slot chunks maintain explicit VM protection until rewind or frame exit.

const std = @import("std");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const engine_thread = @import("../runtime/engine_thread.zig");
const js_scheduler = @import("../runtime/js_scheduler.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const api_value = @import("api_value.zig");
const property_keys = @import("property_keys.zig");
const api_backend = @import("api_backend.zig");
const value_buffers = @import("../value/buffers.zig");
const typed_eval = @import("../script/typed_eval.zig");
const utf16_backend = @import("../utf16_backend.zig");
const debugger = @import("../inspector/debugger.zig");
const host_wake = @import("js_event_loop").host_wake;
const hyper_value = @import("hyper_value");
const sso_api = @import("sso_api.zig");

const ActiveEngine = backend.ActiveEngine;
const HyperValue = hyper_value.Value;

pub const LOCAL_KIND_BITS: u64 = @as(u64, 0b01) << 20;
pub const LOCAL_KIND_MASK: u64 = @as(u64, 0b11) << 20;
pub const INLINE_SLOTS_CAP: usize = 128;
const CHUNK_SHIFT: usize = 7;
const CHUNK_SIZE: usize = 1 << CHUNK_SHIFT;
const CHUNK_MASK: usize = CHUNK_SIZE - 1;
const LocalHint = u12;
const HINT_SENTINEL: usize = std.math.maxInt(LocalHint);
pub const LocalToken = u34;
const TOKEN_BLOCK_SIZE: u64 = 64;
const MAX_LOCAL_TOKEN: LocalToken = std.math.maxInt(LocalToken);

var after_arg_resolved_hook_for_testing: ?*const fn (i32, usize) void = null;

pub fn setAfterArgResolvedHookForTesting(hook: ?*const fn (i32, usize) void) void {
    after_arg_resolved_hook_for_testing = hook;
}

pub const LocalScopeCallback = *const fn (u64, ?*anyopaque) callconv(.c) c_int;
pub const LocalCallback = *const fn (u64, ?*anyopaque, u64, usize, ?[*]const u64, *u64, *u64) callconv(.c) c_int;

var next_token_block = std.atomic.Value(u64).init(1);
var next_scope_block = std.atomic.Value(u64).init(0x1000);

threadlocal var tl_token_cur: u64 = 0;
threadlocal var tl_token_end: u64 = 0;
threadlocal var tl_scope_cur: u64 = 0;
threadlocal var tl_scope_end: u64 = 0;
threadlocal var top_local_frame: ?*LocalFrame = null;

fn allocLocalToken() ?LocalToken {
    if (tl_token_cur >= tl_token_end) {
        const raw_start = next_token_block.fetchAdd(TOKEN_BLOCK_SIZE, .monotonic);
        const mod_start = (raw_start % MAX_LOCAL_TOKEN) + 1;
        tl_token_cur = mod_start;
        tl_token_end = @min(mod_start + TOKEN_BLOCK_SIZE, @as(u64, MAX_LOCAL_TOKEN) + 1);
    }
    const tok = tl_token_cur;
    tl_token_cur += 1;
    return @intCast(tok);
}

fn allocScopeId() u64 {
    if (tl_scope_cur >= tl_scope_end) {
        const start = next_scope_block.fetchAdd(TOKEN_BLOCK_SIZE, .monotonic);
        tl_scope_cur = start;
        tl_scope_end = start + TOKEN_BLOCK_SIZE;
    }
    const id = tl_scope_cur;
    tl_scope_cur += 1;
    return id;
}

inline fn packLocalSlot(slot_idx: usize, token: LocalToken) u64 {
    const hint: LocalHint = @intCast(@min(slot_idx, HINT_SENTINEL));
    const lo8: u64 = @as(u64, token & 0xFF) << 12;
    const hi26: u64 = @as(u64, token >> 8) << 22;
    return hyper_value.TAG_HANDLE | LOCAL_KIND_BITS | hi26 | lo8 | @as(u64, hint);
}

const DecodedLocal = struct {
    hint: LocalHint,
    token: LocalToken,
};

inline fn decodeLocalSlot(raw: u64) ?DecodedLocal {
    if ((raw & hyper_value.TAG_MASK) != hyper_value.TAG_HANDLE) return null;
    if ((raw & LOCAL_KIND_MASK) != LOCAL_KIND_BITS) return null;
    const hint: LocalHint = @intCast(raw & 0xFFF);
    const lo: LocalToken = @intCast((raw >> 12) & 0xFF);
    const hi: LocalToken = @intCast((raw >> 22) & 0x3FF_FFFF);
    const token: LocalToken = lo | (hi << 8);
    if (token == 0) return null;
    return .{ .hint = hint, .token = token };
}

const FLAG_OWNED: u8 = 1 << 0;
const FLAG_IS_OBJ: u8 = 1 << 1;
const FLAG_IS_STR: u8 = 1 << 2;
const FLAG_JSC_STRING_REF: u8 = 1 << 3;

const SlotChunk = struct {
    vals: [CHUNK_SIZE]ActiveEngine.Value,
    tokens: [CHUNK_SIZE]LocalToken,
    flags: [CHUNK_SIZE]u8,
};

pub const LocalFrame = struct {
    scope_id: u64,
    prev: ?*LocalFrame,
    instance_id: i32,
    engine_generation: u64,
    allocator: std.mem.Allocator,
    ctx: ActiveEngine.Context,
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    shard: ?*api_value.ValueShard,
    in_turn: bool = false,
    turn_state: ?*TurnState = null,
    cursor: usize = 0,
    pinned_ceil: usize = 0,
    reclaiming: bool = false,
    has_gen: bool = false,
    rewind_epoch_dirty: bool = false,
    has_cleanup: bool = false,
    current_gen: LocalToken = 0,
    next_mark_epoch: u32 = 1,
    jsc_call_fn_ptr: ?*anyopaque = null,
    pending_json_local: u64 = 0,
    pending_json_bytes: ?[]u8 = null,
    inline_vals: [INLINE_SLOTS_CAP]ActiveEngine.Value = undefined,
    inline_tokens: [INLINE_SLOTS_CAP]LocalToken = undefined,
    inline_flags: [INLINE_SLOTS_CAP]u8 = undefined,
    chunks: std.ArrayList(*SlotChunk) = .empty,

    fn allocFrameToken(self: *LocalFrame, idx: usize) ?LocalToken {
        // Sequential slots < HINT_SENTINEL share one epoch until rewind; >= HINT_SENTINEL allocate unique tokens to avoid hint aliasing.
        if (idx >= HINT_SENTINEL or !self.has_gen or self.rewind_epoch_dirty) {
            const tok = allocLocalToken() orelse return null;
            if (idx < HINT_SENTINEL) {
                self.current_gen = tok;
                self.has_gen = true;
                self.rewind_epoch_dirty = false;
            }
            return tok;
        }
        return self.current_gen;
    }

    fn ensureChunkFor(self: *LocalFrame, idx: usize) ?*SlotChunk {
        const ovf_idx = idx - INLINE_SLOTS_CAP;
        const chunk_idx = ovf_idx >> CHUNK_SHIFT;
        while (self.chunks.items.len <= chunk_idx) {
            const chunk = self.allocator.create(SlotChunk) catch return null;
            self.chunks.append(self.allocator, chunk) catch {
                self.allocator.destroy(chunk);
                return null;
            };
            self.has_cleanup = true;
        }
        return self.chunks.items[chunk_idx];
    }

    fn deinitSlotsFrom(self: *LocalFrame, start: usize) void {
        const ctx = self.ctx;
        if (start < self.cursor) {
            self.rewind_epoch_dirty = true;
            self.clearPendingJson();
        }
        self.reclaiming = true;
        defer self.reclaiming = false;
        while (self.cursor > start) {
            self.cursor -= 1;
            const idx = self.cursor;
            if (idx >= INLINE_SLOTS_CAP) {
                const ovf_idx = idx - INLINE_SLOTS_CAP;
                const chunk = self.chunks.items[ovf_idx >> CHUNK_SHIFT];
                const off = ovf_idx & CHUNK_MASK;
                chunk.tokens[off] = 0;
                const v = chunk.vals[off];
                const flags = chunk.flags[off];
                chunk.flags[off] = 0;
                if (comptime backend.isJscApiBackend(backend.active_backend)) {
                    if ((flags & FLAG_JSC_STRING_REF) != 0) {
                        @import("../backend/jsc.zig").jsc.JSStringRelease(@ptrFromInt(@intFromPtr(v)));
                    } else if ((flags & FLAG_OWNED) != 0) ActiveEngine.freeValue(ctx, v);
                } else {
                    if ((flags & FLAG_OWNED) != 0) ActiveEngine.freeValue(ctx, v);
                }
            } else {
                self.inline_tokens[idx] = 0;
                const v = self.inline_vals[idx];
                const flags = self.inline_flags[idx];
                self.inline_flags[idx] = 0;
                if (comptime backend.isJscApiBackend(backend.active_backend)) {
                    if ((flags & FLAG_JSC_STRING_REF) != 0) {
                        @import("../backend/jsc.zig").jsc.JSStringRelease(@ptrFromInt(@intFromPtr(v)));
                    } else if ((flags & FLAG_OWNED) != 0) ActiveEngine.freeValue(ctx, v);
                    const slot_ptr: *volatile ActiveEngine.Value = &self.inline_vals[idx];
                    slot_ptr.* = null;
                } else {
                    if ((flags & FLAG_OWNED) != 0) ActiveEngine.freeValue(ctx, v);
                }
            }
        }
    }

    noinline fn deinitChunksSlow(self: *LocalFrame) void {
        for (self.chunks.items) |chunk| {
            self.allocator.destroy(chunk);
        }
        self.chunks.deinit(self.allocator);
    }

    pub inline fn deinitAll(self: *LocalFrame) void {
        if (!self.has_cleanup) return;
        if (self.pending_json_bytes) |buf| {
            self.allocator.free(buf);
            self.pending_json_bytes = null;
            self.pending_json_local = 0;
        }
        if (self.cursor != 0) self.deinitSlotsFrom(0);
        if (self.chunks.items.len != 0) self.deinitChunksSlow();
    }

    fn clearPendingJson(self: *LocalFrame) void {
        if (self.pending_json_bytes) |buf| {
            self.allocator.free(buf);
            self.pending_json_bytes = null;
            self.pending_json_local = 0;
        }
    }

    pub inline fn getJscCallFn(self: *LocalFrame) ?@import("../backend/jsc.zig").jsc.JSObjectRef {
        if (comptime !backend.isJscApiBackend(backend.active_backend)) return null;
        if (self.jsc_call_fn_ptr) |p| return @as(@import("../backend/jsc.zig").jsc.JSObjectRef, @ptrCast(p));
        const call_fn = @import("../backend/jsc/value.zig").functionCall(self.ctx) orelse return null;
        self.jsc_call_fn_ptr = @ptrCast(@constCast(call_fn));
        return call_fn;
    }

    fn pushBackendOwned(self: *LocalFrame, val: ActiveEngine.Value, owns_vm_ref: bool) ?u64 {
        return self.pushBackendWithFlags(val, if (owns_vm_ref) FLAG_OWNED else 0);
    }

    const ReservedSlot = struct {
        idx: usize,
        token: LocalToken,
    };

    fn reserveSlot(self: *LocalFrame) ?ReservedSlot {
        const idx = self.cursor;
        const token = self.allocFrameToken(idx) orelse return null;
        if (idx < INLINE_SLOTS_CAP) {
            self.inline_tokens[idx] = 0;
            self.inline_flags[idx] = 0;
            self.cursor = idx + 1;
            return .{ .idx = idx, .token = token };
        }
        const chunk = self.ensureChunkFor(idx) orelse return null;
        const off = (idx - INLINE_SLOTS_CAP) & CHUNK_MASK;
        chunk.tokens[off] = 0;
        chunk.flags[off] = 0;
        self.cursor = idx + 1;
        return .{ .idx = idx, .token = token };
    }

    fn commitReservedSlot(self: *LocalFrame, reserved: ReservedSlot, val: ActiveEngine.Value, base_flags: u8) u64 {
        if ((base_flags & (FLAG_OWNED | FLAG_JSC_STRING_REF)) != 0) self.has_cleanup = true;
        const idx = reserved.idx;
        if (idx < INLINE_SLOTS_CAP) {
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                const slot_ptr: *volatile ActiveEngine.Value = &self.inline_vals[idx];
                slot_ptr.* = val;
            } else {
                self.inline_vals[idx] = val;
            }
            self.inline_flags[idx] = base_flags;
            self.inline_tokens[idx] = reserved.token;
            return packLocalSlot(idx, reserved.token);
        }
        const ovf_idx = idx - INLINE_SLOTS_CAP;
        const chunk = self.chunks.items[ovf_idx >> CHUNK_SHIFT];
        const off = ovf_idx & CHUNK_MASK;
        chunk.vals[off] = val;
        chunk.tokens[off] = reserved.token;
        chunk.flags[off] = base_flags;
        return packLocalSlot(idx, reserved.token);
    }

    fn cancelReservedSlot(self: *LocalFrame, reserved: ReservedSlot) void {
        if (self.cursor != reserved.idx + 1) return;
        self.cursor = reserved.idx;
        if (reserved.idx >= INLINE_SLOTS_CAP) {
            const ovf_idx = reserved.idx - INLINE_SLOTS_CAP;
            const chunk = self.chunks.items[ovf_idx >> CHUNK_SHIFT];
            const off = ovf_idx & CHUNK_MASK;
            chunk.tokens[off] = 0;
            chunk.flags[off] = 0;
        } else {
            self.inline_tokens[reserved.idx] = 0;
            self.inline_flags[reserved.idx] = 0;
        }
    }

    fn pushBackendWithFlags(self: *LocalFrame, val: ActiveEngine.Value, base_flags: u8) ?u64 {
        const owns_vm_ref = (base_flags & FLAG_OWNED) != 0;
        if ((base_flags & (FLAG_OWNED | FLAG_JSC_STRING_REF)) != 0) self.has_cleanup = true;
        const idx = self.cursor;
        const token = self.allocFrameToken(idx) orelse {
            if (owns_vm_ref) ActiveEngine.freeValue(self.ctx, val);
            return null;
        };
        if (idx < INLINE_SLOTS_CAP) {
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                const slot_ptr: *volatile ActiveEngine.Value = &self.inline_vals[idx];
                slot_ptr.* = val;
                self.inline_flags[idx] = base_flags;
            } else {
                self.inline_vals[idx] = val;
                self.inline_flags[idx] = base_flags;
            }
            self.inline_tokens[idx] = token;
            self.cursor = idx + 1;
            return packLocalSlot(idx, token);
        }
        const chunk = self.ensureChunkFor(idx) orelse {
            if (owns_vm_ref) ActiveEngine.freeValue(self.ctx, val);
            return null;
        };
        var stored_val = val;
        var stored_flags = base_flags;
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            if (!owns_vm_ref and (base_flags & FLAG_JSC_STRING_REF) == 0) {
                stored_val = ActiveEngine.dupValue(self.ctx, val);
                stored_flags |= FLAG_OWNED;
            }
        }
        const off = (idx - INLINE_SLOTS_CAP) & CHUNK_MASK;
        chunk.vals[off] = stored_val;
        chunk.tokens[off] = token;
        chunk.flags[off] = stored_flags;
        self.cursor = idx + 1;
        return packLocalSlot(idx, token);
    }

    fn clearSlotOwnedFlag(self: *LocalFrame, slot_idx: usize) void {
        if (slot_idx < INLINE_SLOTS_CAP) {
            self.inline_flags[slot_idx] &= ~FLAG_OWNED;
            return;
        }
        const ovf_idx = slot_idx - INLINE_SLOTS_CAP;
        const chunk = self.chunks.items[ovf_idx >> CHUNK_SHIFT];
        chunk.flags[ovf_idx & CHUNK_MASK] &= ~FLAG_OWNED;
    }

    const ResolvedSlot = struct {
        val: ActiveEngine.Value,
        flags: u8,
        owner_frame: *LocalFrame,
        slot_idx: usize,
    };

    inline fn resolveSlotFast(self: *LocalFrame, decoded: DecodedLocal) ?ResolvedSlot {
        const hint: usize = decoded.hint;
        if (hint < INLINE_SLOTS_CAP and hint < self.cursor and self.inline_tokens[hint] == decoded.token) {
            return .{
                .val = self.inline_vals[hint],
                .flags = self.inline_flags[hint],
                .owner_frame = self,
                .slot_idx = hint,
            };
        }
        return self.resolveSlotSlow(decoded);
    }

    fn resolveSlot(self: *LocalFrame, decoded: DecodedLocal) ?ResolvedSlot {
        return self.resolveSlotFast(decoded);
    }

    noinline fn resolveSlotSlow(self: *LocalFrame, decoded: DecodedLocal) ?ResolvedSlot {
        var cur: ?*LocalFrame = self;
        while (cur) |f| : (cur = f.prev) {
            if (f.instance_id != self.instance_id or f.engine_generation != self.engine_generation) break;
            if (decoded.hint < HINT_SENTINEL) {
                const idx: usize = decoded.hint;
                if (idx < f.cursor) {
                    if (idx < INLINE_SLOTS_CAP) {
                        if (f.inline_tokens[idx] == decoded.token) {
                            return .{
                                .val = f.inline_vals[idx],
                                .flags = f.inline_flags[idx],
                                .owner_frame = f,
                                .slot_idx = idx,
                            };
                        }
                    } else {
                        const ovf_idx = idx - INLINE_SLOTS_CAP;
                        const chunk = f.chunks.items[ovf_idx >> CHUNK_SHIFT];
                        const off = ovf_idx & CHUNK_MASK;
                        if (chunk.tokens[off] == decoded.token) {
                            return .{
                                .val = chunk.vals[off],
                                .flags = chunk.flags[off],
                                .owner_frame = f,
                                .slot_idx = idx,
                            };
                        }
                    }
                }
            } else {
                var idx: usize = HINT_SENTINEL;
                while (idx < f.cursor) : (idx += 1) {
                    const ovf_idx = idx - INLINE_SLOTS_CAP;
                    const chunk = f.chunks.items[ovf_idx >> CHUNK_SHIFT];
                    const off = ovf_idx & CHUNK_MASK;
                    if (chunk.tokens[off] == decoded.token) {
                        return .{
                            .val = chunk.vals[off],
                            .flags = chunk.flags[off],
                            .owner_frame = f,
                            .slot_idx = idx,
                        };
                    }
                }
            }
        }
        return null;
    }
};

inline fn findActiveScope(scope_token: u64) ?*LocalFrame {
    if (scope_token == 0) return null;
    if (top_local_frame) |top| {
        if (top.scope_id == scope_token) return top;
        return findActiveScopeSlow(top.prev, scope_token);
    }
    return null;
}

noinline fn findActiveScopeSlow(start: ?*LocalFrame, scope_token: u64) ?*LocalFrame {
    var cur = start;
    while (cur) |frame| : (cur = frame.prev) {
        if (frame.scope_id == scope_token) return frame;
    }
    return null;
}

inline fn checkScopeOperationalWithFlags(frame: *LocalFrame, out_flags: *u32) c_int {
    if (host_wake.isNotifying() or frame.reclaiming or engine_thread.isBufferBorrowActive(frame.instance_id)) return 2; // INVALID_ARGUMENT
    const flags = frame.inst.op_flags.load(.acquire);
    if ((flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or frame.inst.generation != frame.engine_generation) return 4; // INSTANCE_NOT_FOUND
    if (frame.inst.loop.hasFailedFast()) return 8; // LOOP_FAILED
    if (!frame.in_turn and !engine_thread.canUseFastFrame(frame.thread_state)) return 4;
    out_flags.* = flags;
    return 0;
}

inline fn checkScopeOperational(frame: *LocalFrame, _: bool) c_int {
    var unused_flags: u32 = 0;
    return checkScopeOperationalWithFlags(frame, &unused_flags);
}

const TurnState = struct {
    prev: ?*TurnState = null,
    instance_id: i32,
    generation: u64,
    control_state: ?*runtime_control.InterruptState,
    terminated: bool = false,
    aborted_status: c_int = 0,
};

threadlocal var active_turn: ?*TurnState = null;

const JscTurnLaunch = struct {
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    turn_state: *TurnState,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
    cb_status: c_int = 4,
    entered: bool = false,
};

threadlocal var active_jsc_turn: ?*JscTurnLaunch = null;

fn jscTurnTrampoline(
    ctx_ref: @import("../backend/jsc.zig").jsc.JSContextRef,
    _: @import("../backend/jsc.zig").jsc.JSObjectRef,
    _: @import("../backend/jsc.zig").jsc.JSObjectRef,
    _: usize,
    _: [*c]const @import("../backend/jsc.zig").jsc.JSValueRef,
    _: [*c]@import("../backend/jsc.zig").jsc.JSValueRef,
) callconv(.c) @import("../backend/jsc.zig").jsc.JSValueRef {
    const m = @import("../backend/jsc.zig");
    if (active_jsc_turn) |launch| {
        launch.entered = true;
        launch.cb_status = runTurnScopeFrame(
            launch.inst,
            launch.thread_state,
            launch.ctx,
            launch.allocator,
            launch.turn_state,
            launch.callback,
            launch.user_data,
        );
    }
    return m.jsc.JSValueMakeUndefined(ctx_ref);
}

fn finishInterruptError(frame: *LocalFrame, out_exception: *u64) c_int {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        _ = m.qjs.JS_ThrowInternalError(frame.ctx, "Execution interrupted");
        const exc = m.qjs.JS_GetException(frame.ctx);
        if (frame.inst.isTeardownPendingAtomic()) {
            ActiveEngine.freeValue(frame.ctx, exc);
            return 4;
        }
        out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
        return 1;
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        const msg = common.jsStringFromSlice("Execution interrupted") orelse return 6;
        defer m.jsc.JSStringRelease(msg);
        const msg_val = m.jsc.JSValueMakeString(ctx_ref, msg) orelse return 6;
        var args = [_]m.jsc.JSValueRef{msg_val};
        var inner_exc: m.jsc.JSValueRef = null;
        const err_obj = m.jsc.JSObjectMakeError(ctx_ref, 1, &args, &inner_exc);
        if (frame.inst.isTeardownPendingAtomic()) return 4;
        const picked: m.jsc.JSValueRef = if (inner_exc != null) inner_exc else if (err_obj != null) @ptrCast(err_obj) else return 6;
        out_exception.* = captureOwnedBackendResult(frame, picked) orelse return 6;
        return 1;
    }
    return 7;
}

pub const OpExecution = struct {
    const BeginResult = union(enum) { ok: OpExecution, err: c_int };
    const Kind = union(enum) {
        turn: *TurnState,
        standalone: js_scheduler.Execution,
    };

    kind: Kind,
    frame: *LocalFrame,
    finished: bool = false,

    inline fn begin(frame: *LocalFrame, out_exception: *u64) BeginResult {
        return beginWithFlags(frame, frame.inst.op_flags.load(.acquire), out_exception);
    }

    pub inline fn beginWithFlags(frame: *LocalFrame, op_flags_snapshot: u32, out_exception: *u64) BeginResult {
        if (frame.in_turn) {
            const ts = frame.turn_state orelse return .{ .err = 4 };
            if (ts.terminated) return .{ .err = beginTurnTerminatedSlow(frame, ts, out_exception) };
            if ((op_flags_snapshot & instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
                if (ts.control_state) |ctrl| {
                    if (runtime_control.shouldAbortFast(ctrl)) return .{ .err = beginTurnAbortedSlow(frame, ts, out_exception) };
                }
            }
            return .{ .ok = .{ .kind = .{ .turn = ts }, .frame = frame } };
        }
        return beginStandaloneSlow(frame);
    }

    pub noinline fn beginTurnTerminatedSlow(frame: *LocalFrame, ts: *TurnState, out_exception: *u64) c_int {
        if (ts.aborted_status == 4 or !runtime_control.canEnterExecution(frame.instance_id)) {
            ts.aborted_status = 4;
            return 4;
        }
        return finishInterruptError(frame, out_exception);
    }

    pub noinline fn beginTurnAbortedSlow(frame: *LocalFrame, ts: *TurnState, out_exception: *u64) c_int {
        ts.terminated = true;
        if (!runtime_control.canEnterExecution(frame.instance_id)) {
            ts.aborted_status = 4;
            return 4;
        }
        const exc_status = finishInterruptError(frame, out_exception);
        ts.aborted_status = exc_status;
        return exc_status;
    }

    noinline fn beginStandaloneSlow(frame: *LocalFrame) BeginResult {
        const ex = js_scheduler.beginExecutionFast(frame.inst) orelse return .{ .err = 4 };
        return .{ .ok = .{ .kind = .{ .standalone = ex }, .frame = frame } };
    }

    pub inline fn finishOkOrTeardown(self: *OpExecution) bool {
        switch (self.kind) {
            .turn => |ts| {
                self.finished = true;
                if ((self.frame.inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0) {
                    ts.terminated = true;
                    ts.aborted_status = 4;
                    return false;
                }
                return true;
            },
            .standalone => return self.finishStandaloneSlow(),
        }
    }

    noinline fn finishStandaloneSlow(self: *OpExecution) bool {
        if (self.finished) return !self.frame.inst.isTeardownPendingAtomic();
        self.finished = true;
        const teardown = self.frame.inst.isTeardownPendingAtomic();
        switch (self.kind) {
            .standalone => |*ex| {
                if (!teardown) js_scheduler.checkpointAfterExecution(ex, self.frame.ctx) else ex.end();
            },
            .turn => {},
        }
        return !teardown and !self.frame.inst.isTeardownPendingAtomic();
    }

    inline fn noteException(self: *OpExecution) void {
        switch (self.kind) {
            .turn => |ts| {
                if (ts.control_state) |ctrl| {
                    if (runtime_control.shouldAbortFast(ctrl)) {
                        ts.terminated = true;
                    }
                }
            },
            .standalone => {},
        }
    }

    pub inline fn abortEarly(self: *OpExecution) void {
        if (self.finished) return;
        switch (self.kind) {
            .turn => return,
            .standalone => |*ex| {
                self.finished = true;
                ex.end();
            },
        }
    }
};

fn qjsInt32FromVal(raw: ActiveEngine.Value) i32 {
    const m = backend.ActiveEngineModule;
    if (comptime @hasField(m.qjs.JSValueUnion, "int32")) return raw.u.int32;
    return @bitCast(@as(u32, @truncate(raw.u.uint64)));
}

fn qjsMkValInt32(tag: i64, val: i32) ActiveEngine.Value {
    const m = backend.ActiveEngineModule;
    if (comptime @hasField(m.qjs.JSValueUnion, "int32")) {
        return .{ .u = .{ .int32 = val }, .tag = tag };
    }
    return .{ .u = .{ .uint64 = @as(u32, @bitCast(val)) }, .tag = tag };
}

inline fn boxQjsValue(frame: *LocalFrame, raw_val: ActiveEngine.Value, owned: bool) ?u64 {
    const m = backend.ActiveEngineModule;
    if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
        return switch (raw_val.tag) {
            m.qjs.JS_TAG_UNDEFINED => hyper_value.VAL_UNDEFINED.raw,
            m.qjs.JS_TAG_NULL => hyper_value.VAL_NULL.raw,
            m.qjs.JS_TAG_BOOL => HyperValue.fromBool(qjsInt32FromVal(raw_val) != 0).raw,
            m.qjs.JS_TAG_INT => HyperValue.fromInt32(qjsInt32FromVal(raw_val)).raw,
            m.qjs.JS_TAG_FLOAT64 => HyperValue.fromFloat(raw_val.u.float64).raw,
            else => boxQjsRefValue(frame, raw_val, owned),
        };
    }
    return boxQjsRefValue(frame, raw_val, owned);
}

noinline fn boxQjsRefValue(frame: *LocalFrame, raw_val: ActiveEngine.Value, owned: bool) ?u64 {
    const m = backend.ActiveEngineModule;
    const c = m.c_api;
    if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
        switch (raw_val.tag) {
            m.qjs.JS_TAG_STRING => {
                const v = if (owned) raw_val else c.jsbay_qjs_JS_DupValue(frame.ctx, raw_val);
                return frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_STR);
            },
            m.qjs.JS_TAG_OBJECT => {
                const v = if (owned) raw_val else c.jsbay_qjs_JS_DupValue(frame.ctx, raw_val);
                return frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_OBJ);
            },
            else => {
                const v = if (owned) raw_val else c.jsbay_qjs_JS_DupValue(frame.ctx, raw_val);
                return frame.pushBackendWithFlags(v, FLAG_OWNED);
            },
        }
    }
    if (c.jsIsUndefined(raw_val)) return hyper_value.VAL_UNDEFINED.raw;
    if (c.jsIsNull(raw_val)) return hyper_value.VAL_NULL.raw;
    if (ActiveEngine.isBool(frame.ctx, raw_val)) return HyperValue.fromBool(ActiveEngine.toBool(frame.ctx, raw_val) orelse false).raw;
    if (ActiveEngine.isNumber(frame.ctx, raw_val)) {
        const f = ActiveEngine.toFloat64(frame.ctx, raw_val) orelse 0;
        if (owned) c.jsbay_qjs_JS_FreeValue(frame.ctx, raw_val);
        return HyperValue.fromFloat(f).raw;
    }
    const v = if (owned) raw_val else c.jsbay_qjs_JS_DupValue(frame.ctx, raw_val);
    return frame.pushBackendWithFlags(v, FLAG_OWNED);
}

fn boxJscValue(frame: *LocalFrame, raw_val: ActiveEngine.Value) ?u64 {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const jsc_val = @import("../backend/jsc/value.zig");
    if (raw_val == null) return hyper_value.VAL_UNDEFINED.raw;
    if (common.isSentinel(raw_val)) return hyper_value.VAL_NULL.raw;
    if (comptime @sizeOf(usize) == 8) {
        if (jsc_val.hasVerifiedNanBox()) {
            if (jsc_val.decodeVerifiedPrimitive(raw_val)) |prim| return switch (prim) {
                .undefined => hyper_value.VAL_UNDEFINED.raw,
                .null_value => hyper_value.VAL_NULL.raw,
                .boolean => |b| HyperValue.fromBool(b).raw,
                .int32 => |i| HyperValue.fromInt32(i).raw,
                .float64 => |d| HyperValue.fromFloat(d).raw,
            };
        }
    }
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    return switch (m.jsc.JSValueGetType(ctx_ref, raw_val)) {
        m.jsc.kJSTypeUndefined => hyper_value.VAL_UNDEFINED.raw,
        m.jsc.kJSTypeNull => hyper_value.VAL_NULL.raw,
        m.jsc.kJSTypeBoolean => HyperValue.fromBool(m.jsc.JSValueToBoolean(ctx_ref, raw_val)).raw,
        m.jsc.kJSTypeNumber => blk: {
            var exc: m.jsc.JSValueRef = null;
            break :blk HyperValue.fromFloat(m.jsc.JSValueToNumber(ctx_ref, raw_val, &exc)).raw;
        },
        m.jsc.kJSTypeString => frame.pushBackendWithFlags(raw_val, FLAG_IS_STR),
        m.jsc.kJSTypeObject => frame.pushBackendWithFlags(raw_val, FLAG_IS_OBJ),
        else => frame.pushBackendWithFlags(raw_val, 0),
    };
}

/// Convert an owned backend return value (JSObjectCallAsFunction / JSObjectGetProperty / QJS JSValue) into a Local without unnecessary boxing or JSC Protect.
inline fn captureOwnedBackendResult(frame: *LocalFrame, raw_val: ActiveEngine.Value) ?u64 {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return boxQjsValue(frame, raw_val, true);
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        return boxJscValue(frame, raw_val);
    }
    _ = .{ frame, raw_val };
    return null;
}

/// Adopt a value produced by `api_backend` (already refcounted on QuickJS and `JSValueProtect`ed on JSC) into a Local without double-protecting on JSC.
fn captureProtectedBackendResult(frame: *LocalFrame, val: ActiveEngine.Value) ?u64 {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return boxQjsValue(frame, val, true);
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
        if (val == null) return hyper_value.VAL_UNDEFINED.raw;
        if (common.isSentinel(val)) return hyper_value.VAL_NULL.raw;
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        return switch (m.jsc.JSValueGetType(ctx_ref, val)) {
            m.jsc.kJSTypeUndefined, m.jsc.kJSTypeNull, m.jsc.kJSTypeBoolean, m.jsc.kJSTypeNumber => blk: {
                defer ActiveEngine.freeValue(frame.ctx, val);
                break :blk boxJscValue(frame, val);
            },
            m.jsc.kJSTypeString => frame.pushBackendWithFlags(val, FLAG_OWNED | FLAG_IS_STR),
            m.jsc.kJSTypeObject => frame.pushBackendWithFlags(val, FLAG_OWNED | FLAG_IS_OBJ),
            else => frame.pushBackendWithFlags(val, FLAG_OWNED),
        };
    }
    _ = .{ frame, val };
    return null;
}

inline fn boxBorrowedQjsVmArg(frame: *LocalFrame, raw_val: ActiveEngine.Value) ?u64 {
    const m = backend.ActiveEngineModule;
    const c = m.c_api;
    if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
        return switch (raw_val.tag) {
            m.qjs.JS_TAG_UNDEFINED => hyper_value.VAL_UNDEFINED.raw,
            m.qjs.JS_TAG_NULL => hyper_value.VAL_NULL.raw,
            m.qjs.JS_TAG_BOOL => HyperValue.fromBool(qjsInt32FromVal(raw_val) != 0).raw,
            m.qjs.JS_TAG_INT => HyperValue.fromInt32(qjsInt32FromVal(raw_val)).raw,
            m.qjs.JS_TAG_FLOAT64 => HyperValue.fromFloat(raw_val.u.float64).raw,
            // QuickJS holds caller `this_val` / `argv` rooted on the VM stack until the C callback returns, so borrowing without JS_DupValue/FLAG_OWNED is lifetime-safe while any retain/escape/return still duplicates.
            m.qjs.JS_TAG_STRING => frame.pushBackendWithFlags(raw_val, FLAG_IS_STR),
            m.qjs.JS_TAG_OBJECT => frame.pushBackendWithFlags(raw_val, FLAG_IS_OBJ),
            else => frame.pushBackendWithFlags(raw_val, 0),
        };
    }
    if (c.jsIsUndefined(raw_val)) return hyper_value.VAL_UNDEFINED.raw;
    if (c.jsIsNull(raw_val)) return hyper_value.VAL_NULL.raw;
    if (ActiveEngine.isBool(frame.ctx, raw_val)) return HyperValue.fromBool(ActiveEngine.toBool(frame.ctx, raw_val) orelse false).raw;
    if (ActiveEngine.isNumber(frame.ctx, raw_val)) {
        return HyperValue.fromFloat(ActiveEngine.toFloat64(frame.ctx, raw_val) orelse 0).raw;
    }
    return frame.pushBackendWithFlags(raw_val, 0);
}

/// Convert a borrowed VM value (e.g. callback receiver / argument) into a Local without modifying its VM reference count unless duplicated for heap storage.
pub inline fn boxBorrowedToLocal(frame: *LocalFrame, raw_val: ActiveEngine.Value) ?u64 {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return boxBorrowedQjsVmArg(frame, raw_val);
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        return boxJscValue(frame, raw_val);
    }
    _ = .{ frame, raw_val };
    return null;
}

fn finishTypeError(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    message: [:0]const u8,
    out_exception: *u64,
) c_int {
    const type_err = api_backend.typeError(frame.ctx, message);
    const ok = op_exec.finishOkOrTeardown();
    if (!ok) {
        switch (type_err) {
            .ok => |v| ActiveEngine.freeValue(frame.ctx, v),
            .exception => |v| ActiveEngine.freeValue(frame.ctx, v),
            .out_of_memory => {},
        }
        return 4;
    }
    switch (type_err) {
        .exception => |ev| {
            out_exception.* = frame.pushBackendOwned(ev, true) orelse return 6;
            return 1;
        },
        .ok => |v| {
            ActiveEngine.freeValue(frame.ctx, v);
            return 6;
        },
        .out_of_memory => return 6,
    }
}

const ResolvedOperand = struct {
    val: ActiveEngine.Value,
    needs_free: bool = false,
    is_obj: bool = false,
    is_str: bool = false,
    is_jsc_string_ref: bool = false,
    pin_frame: ?*LocalFrame = null,
    prev_pinned_ceil: usize = 0,
};

const ResolveOperandResult = union(enum) { ok: ResolvedOperand, stale, oom };

fn promoteJscStringSlot(owner: *LocalFrame, slot_idx: usize, raw_str_ptr: ActiveEngine.Value) ?ActiveEngine.Value {
    if (comptime !backend.isJscApiBackend(backend.active_backend)) {
        _ = .{ owner, slot_idx };
        return raw_str_ptr;
    }
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(owner.ctx);
    const js_str: m.jsc.JSStringRef = @ptrFromInt(@intFromPtr(raw_str_ptr));
    const val = m.jsc.JSValueMakeString(ctx_ref, js_str) orelse return null;
    if (slot_idx < INLINE_SLOTS_CAP) {
        const slot_ptr: *volatile ActiveEngine.Value = &owner.inline_vals[slot_idx];
        slot_ptr.* = val;
        owner.inline_flags[slot_idx] = (owner.inline_flags[slot_idx] & ~FLAG_JSC_STRING_REF) | FLAG_IS_STR;
        m.jsc.JSStringRelease(js_str);
        return val;
    }
    m.jsc.JSValueProtect(ctx_ref, val);
    const ovf_idx = slot_idx - INLINE_SLOTS_CAP;
    const chunk = owner.chunks.items[ovf_idx >> CHUNK_SHIFT];
    const off = ovf_idx & CHUNK_MASK;
    chunk.vals[off] = val;
    chunk.flags[off] = (chunk.flags[off] & ~FLAG_JSC_STRING_REF) | FLAG_OWNED | FLAG_IS_STR;
    m.jsc.JSStringRelease(js_str);
    return val;
}

inline fn resolveLocalOperandPinned(frame: *LocalFrame, raw: u64) ResolveOperandResult {
    return resolveLocalOperandImpl(frame, raw, true, false);
}

inline fn resolveLocalOperandUtf8Pinned(frame: *LocalFrame, raw: u64) ResolveOperandResult {
    return resolveLocalOperandImpl(frame, raw, true, true);
}

inline fn resolveLocalOperandImpl(frame: *LocalFrame, raw: u64, pin_slot: bool, comptime allow_jsc_str_ref: bool) ResolveOperandResult {
    if (raw == 0) return .stale;
    if (decodeLocalSlot(raw)) |decoded| {
        const found = frame.resolveSlotFast(decoded) orelse return .stale;
        var val = found.val;
        var flags = found.flags;
        var is_jsc_ref = false;
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            if ((flags & FLAG_JSC_STRING_REF) != 0) {
                if (allow_jsc_str_ref) {
                    is_jsc_ref = true;
                } else {
                    val = promoteJscStringSlot(found.owner_frame, found.slot_idx, val) orelse return .oom;
                    flags = (flags & ~FLAG_JSC_STRING_REF) | FLAG_IS_STR;
                }
            }
        }
        var pin_frame: ?*LocalFrame = null;
        var prev_pinned_ceil: usize = 0;
        if (pin_slot) {
            pin_frame = found.owner_frame;
            prev_pinned_ceil = found.owner_frame.pinned_ceil;
            const required_ceil = found.slot_idx + 1;
            if (found.owner_frame.pinned_ceil < required_ceil) {
                found.owner_frame.pinned_ceil = required_ceil;
            }
        }
        return .{ .ok = .{
            .val = val,
            .needs_free = false,
            .is_obj = (flags & FLAG_IS_OBJ) != 0,
            .is_str = is_jsc_ref or (flags & FLAG_IS_STR) != 0,
            .is_jsc_string_ref = is_jsc_ref,
            .pin_frame = pin_frame,
            .prev_pinned_ceil = prev_pinned_ceil,
        } };
    }
    const hv = HyperValue{ .raw = raw };
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (hv.isInt32()) return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32()) } };
            if (hv.isDouble()) return .{ .ok = .{ .val = .{ .u = .{ .float64 = hv.asFloat() }, .tag = m.qjs.JS_TAG_FLOAT64 } } };
            if (hv.isUndefined()) return .{ .ok = .{ .val = m.c_api.JS_UNDEFINED } };
            if (hv.isNull()) return .{ .ok = .{ .val = m.c_api.JS_NULL } };
            if (hv.isBool()) return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool())) } };
        }
    } else if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const jsc_val = @import("../backend/jsc/value.zig");
        if (comptime @sizeOf(usize) == 8) {
            if (jsc_val.hasVerifiedNanBox()) {
                if (hv.isInt32()) return .{ .ok = .{ .val = jsc_val.nanBoxInt32(hv.asInt32()) } };
                if (hv.isDouble()) return .{ .ok = .{ .val = jsc_val.nanBoxDouble(hv.asFloat()) } };
                if (hv.isUndefined()) return .{ .ok = .{ .val = jsc_val.NANBOX_UNDEFINED } };
                if (hv.isNull()) return .{ .ok = .{ .val = jsc_val.NANBOX_NULL } };
                if (hv.isBool()) return .{ .ok = .{ .val = if (hv.asBool()) jsc_val.NANBOX_TRUE else jsc_val.NANBOX_FALSE } };
            }
        }
    }
    return resolvePrimitiveOperandSlow(frame, raw, pin_slot);
}

noinline fn resolvePrimitiveOperandSlow(frame: *LocalFrame, raw: u64, pin_slot: bool) ResolveOperandResult {
    const hv = HyperValue{ .raw = raw };
    if (!hv.isPrimitive()) return .stale;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (hv.isUndefined()) return .{ .ok = .{ .val = m.c_api.JS_UNDEFINED } };
            if (hv.isNull()) return .{ .ok = .{ .val = m.c_api.JS_NULL } };
            if (hv.isBool()) return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool())) } };
            if (hv.isInt32()) return .{ .ok = .{ .val = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32()) } };
            if (hv.isDouble()) return .{ .ok = .{ .val = .{ .u = .{ .float64 = hv.asFloat() }, .tag = m.qjs.JS_TAG_FLOAT64 } } };
        }
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const jsc_val = @import("../backend/jsc/value.zig");
        if (comptime @sizeOf(usize) == 8) {
            if (jsc_val.hasVerifiedNanBox()) {
                if (hv.isUndefined()) return .{ .ok = .{ .val = jsc_val.NANBOX_UNDEFINED } };
                if (hv.isNull()) return .{ .ok = .{ .val = jsc_val.NANBOX_NULL } };
                if (hv.isBool()) return .{ .ok = .{ .val = if (hv.asBool()) jsc_val.NANBOX_TRUE else jsc_val.NANBOX_FALSE } };
                if (hv.isInt32()) return .{ .ok = .{ .val = jsc_val.nanBoxInt32(hv.asInt32()) } };
                if (hv.isDouble()) return .{ .ok = .{ .val = jsc_val.nanBoxDouble(hv.asFloat()) } };
            }
        }
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        if (hv.isUndefined()) return .{ .ok = .{ .val = m.jsc.JSValueMakeUndefined(ctx_ref) } };
        if (hv.isNull()) return .{ .ok = .{ .val = m.jsc.JSValueMakeNull(ctx_ref) } };
        if (hv.isBool()) return .{ .ok = .{ .val = m.jsc.JSValueMakeBoolean(ctx_ref, hv.asBool()) } };
        if (hv.isInt32()) return .{ .ok = .{ .val = m.jsc.JSValueMakeNumber(ctx_ref, @floatFromInt(hv.asInt32())) } };
        if (hv.isDouble()) return .{ .ok = .{ .val = m.jsc.JSValueMakeNumber(ctx_ref, hv.asFloat()) } };
    }
    if (hv.isUndefined()) return .{ .ok = .{ .val = ActiveEngine.undefinedValue(), .needs_free = false } };
    if (hv.isNull()) return .{ .ok = .{ .val = ActiveEngine.nullValue(), .needs_free = false } };
    if (hv.isBool()) return .{ .ok = .{ .val = ActiveEngine.newBoolVal(frame.ctx, hv.asBool()), .needs_free = false } };
    if (hv.isInt32()) return .{ .ok = .{ .val = ActiveEngine.newInt32Val(frame.ctx, hv.asInt32()), .needs_free = false } };
    if (hv.isDouble()) return .{ .ok = .{ .val = ActiveEngine.newFloat64Val(frame.ctx, hv.asFloat()), .needs_free = false } };
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const slice = sso_api.copyValidatedSso(hv, &sso_buf) orelse return .stale;
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            const m = @import("../backend/jsc.zig");
            const common = @import("../backend/jsc/common.zig");
            const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
            const js_str = common.jsStringFromSlice(slice) orelse return .oom;
            defer m.jsc.JSStringRelease(js_str);
            const str_val = m.jsc.JSValueMakeString(ctx_ref, js_str) orelse return .oom;
            if (pin_slot) {
                m.jsc.JSValueProtect(ctx_ref, str_val);
                return .{ .ok = .{ .val = str_val, .needs_free = true, .is_str = true } };
            }
            return .{ .ok = .{ .val = str_val, .needs_free = false, .is_str = true } };
        }
        const str_val = ActiveEngine.newStringVal(frame.ctx, slice);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            if (m.c_api.jsIsException(str_val)) {
                const exc = m.qjs.JS_GetException(frame.ctx);
                ActiveEngine.freeValue(frame.ctx, exc);
                return .oom;
            }
        }
        return .{ .ok = .{ .val = str_val, .needs_free = true, .is_str = true } };
    }
    return .stale;
}

inline fn freeOperand(ctx: ActiveEngine.Context, op: ResolvedOperand) void {
    if (op.pin_frame) |pf| {
        pf.pinned_ceil = op.prev_pinned_ceil;
    }
    if (op.needs_free) ActiveEngine.freeValue(ctx, op.val);
}

fn currentTurnForInstance(inst: *instance_map.EngineInstance) ?*TurnState {
    if (active_turn) |ts| {
        if (ts.instance_id == inst.instance_id and ts.generation == inst.generation) return ts;
    }
    return null;
}

fn runTurnScopeFrame(
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    turn_state: ?*TurnState,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
) c_int {
    var frame = LocalFrame{
        .scope_id = allocScopeId(),
        .prev = top_local_frame,
        .instance_id = inst.instance_id,
        .engine_generation = inst.generation,
        .allocator = allocator,
        .ctx = ctx,
        .inst = inst,
        .thread_state = thread_state,
        .shard = api_value.shardFromOpaque(inst.value_shard),
        .in_turn = turn_state != null,
        .turn_state = turn_state,
    };
    top_local_frame = &frame;
    defer {
        top_local_frame = frame.prev;
        frame.deinitAll();
    }
    return callback(frame.scope_id, user_data);
}

pub fn runWithScopeFrame(
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
) c_int {
    return runTurnScopeFrame(inst, thread_state, ctx, allocator, currentTurnForInstance(inst), callback, user_data);
}

pub fn runWithTurnFrame(
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
) c_int {
    // Nested turn on the same active instance shares the existing Turn and budget.
    if (currentTurnForInstance(inst)) |existing_turn| {
        if (existing_turn.terminated) return if (existing_turn.aborted_status != 0) existing_turn.aborted_status else 4;
        return runTurnScopeFrame(inst, thread_state, ctx, allocator, existing_turn, callback, user_data);
    }
    return runAdmittedOuterTurn(inst, thread_state, ctx, allocator, callback, user_data);
}

/// Execute an outermost Turn after admission and AccessFrame setup have already succeeded.
pub fn runAdmittedOuterTurn(
    inst: *instance_map.EngineInstance,
    thread_state: *engine_thread.InstanceThreadState,
    ctx: ActiveEngine.Context,
    allocator: std.mem.Allocator,
    callback: LocalScopeCallback,
    user_data: ?*anyopaque,
) c_int {
    var execution = js_scheduler.beginExecutionFast(inst) orelse return 4;
    var exec_closed = false;
    defer if (!exec_closed) execution.end();

    const ctrl = @atomicLoad(?*runtime_control.InterruptState, &inst.control_state, .acquire);
    var turn = TurnState{
        .prev = active_turn,
        .instance_id = inst.instance_id,
        .generation = inst.generation,
        .control_state = ctrl,
    };
    active_turn = &turn;
    defer active_turn = turn.prev;

    const cb_status: c_int = if ((comptime backend.isJscApiBackend(backend.active_backend)) and inst.execution_policy != .cooperative) blk: {
        const m = @import("../backend/jsc.zig");
        const jsc_val = @import("../backend/jsc/value.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
        const turn_fn = jsc_val.getOrCreateTurnTrampoline(@ptrCast(ctx), jscTurnTrampoline) orelse return 6;
        var launch = JscTurnLaunch{
            .inst = inst,
            .thread_state = thread_state,
            .ctx = ctx,
            .allocator = allocator,
            .turn_state = &turn,
            .callback = callback,
            .user_data = user_data,
        };
        const prev_launch = active_jsc_turn;
        active_jsc_turn = &launch;
        defer active_jsc_turn = prev_launch;
        var outer_exc: m.jsc.JSValueRef = null;
        _ = m.jsc.JSObjectCallAsFunction(ctx_ref, turn_fn, null, 0, null, &outer_exc);
        if (!launch.entered) {
            if (inst.isTeardownPendingAtomic()) return 4;
            turn.terminated = true;
            return if (outer_exc != null) 1 else 4;
        }
        if (outer_exc != null) turn.terminated = true;
        break :blk launch.cb_status;
    } else runTurnScopeFrame(inst, thread_state, ctx, allocator, &turn, callback, user_data);

    if (turn.terminated or inst.isTeardownPendingAtomic()) {
        execution.end();
        exec_closed = true;
        return cb_status;
    }
    js_scheduler.checkpointAfterExecution(&execution, ctx);
    exec_closed = true;
    return cb_status;
}

pub fn scopeMark(scope: u64, out_mark: *u64) c_int {
    out_mark.* = 0;
    const frame = findActiveScope(scope) orelse return 5; // STALE_VALUE
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    // Encode cursor (low 32) and non-zero scope signature (high 32) into opaque mark.
    if (frame.cursor > std.math.maxInt(u32)) return 6;
    const raw_sig: u32 = @truncate(frame.scope_id ^ (frame.scope_id >> 32) ^ 0xA5A5_5A5A);
    const sig: u32 = if (raw_sig == 0) 1 else raw_sig;
    out_mark.* = (@as(u64, sig) << 32) | @as(u64, @as(u32, @intCast(frame.cursor)));
    return 0;
}

pub fn scopeRewind(scope: u64, mark: u64) c_int {
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    const raw_sig: u32 = @truncate(frame.scope_id ^ (frame.scope_id >> 32) ^ 0xA5A5_5A5A);
    const expected_sig: u32 = if (raw_sig == 0) 1 else raw_sig;
    if (@as(u32, @truncate(mark >> 32)) != expected_sig or mark == 0) return 2;
    const target_cursor: usize = @intCast(@as(u32, @truncate(mark)));
    if (target_cursor > frame.cursor or target_cursor < frame.pinned_ceil) return 2;
    frame.deinitSlotsFrom(target_cursor);
    return 0;
}

pub fn scopeEscape(scope: u64, val: u64, out_escaped: *u64) c_int {
    out_escaped.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    const parent = frame.prev orelse return 2;
    if (parent.reclaiming) return 2;
    if (parent.instance_id != frame.instance_id or parent.engine_generation != frame.engine_generation) return 2;
    if (val == 0) return 5;
    if (decodeLocalSlot(val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return 5;
        const type_flags = found.flags & (FLAG_IS_OBJ | FLAG_IS_STR | FLAG_JSC_STRING_REF);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const duped = ActiveEngine.dupValue(parent.ctx, found.val);
            out_escaped.* = parent.pushBackendWithFlags(duped, FLAG_OWNED | type_flags) orelse return 6;
            return 0;
        }
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            if ((found.flags & FLAG_JSC_STRING_REF) != 0) {
                const m = @import("../backend/jsc.zig");
                const js_str: m.jsc.JSStringRef = @ptrFromInt(@intFromPtr(found.val));
                _ = m.jsc.JSStringRetain(js_str);
                out_escaped.* = parent.pushBackendWithFlags(found.val, FLAG_JSC_STRING_REF) orelse {
                    m.jsc.JSStringRelease(js_str);
                    return 6;
                };
                return 0;
            }
            out_escaped.* = parent.pushBackendWithFlags(found.val, type_flags) orelse return 6;
            return 0;
        }
        return 7;
    }
    const hv = HyperValue{ .raw = val };
    if (!hv.isPrimitive()) return 5;
    out_escaped.* = val;
    return 0;
}

pub fn localImport(scope: u64, value_handle: u64, out_local: *u64) c_int {
    out_local.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localImportWithFrame(frame, value_handle, out_local);
}

inline fn localImportWithFrame(frame: *LocalFrame, value_handle: u64, out_local: *u64) c_int {
    out_local.* = 0;
    const hv = HyperValue{ .raw = value_handle };
    if (hv.isEmpty()) return 5;
    if (hv.isPrimitive()) {
        out_local.* = value_handle;
        return 0;
    }
    const shard = frame.shard orelse api_value.shardForInstance(frame.instance_id) orelse return 5;
    const sv = api_value.readSlotValueInShard(shard, value_handle) orelse return 5;
    switch (sv) {
        .undefined => {
            out_local.* = hyper_value.VAL_UNDEFINED.raw;
            return 0;
        },
        .null_value => {
            out_local.* = hyper_value.VAL_NULL.raw;
            return 0;
        },
        .boolean => |b| {
            out_local.* = HyperValue.fromBool(b).raw;
            return 0;
        },
        .number => |n| {
            out_local.* = HyperValue.fromFloat(n).raw;
            return 0;
        },
        .backend => |bv| {
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                out_local.* = boxQjsValue(frame, bv, false) orelse return 6;
                return 0;
            }
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                out_local.* = boxJscValue(frame, bv) orelse return 6;
                return 0;
            }
            return 7;
        },
    }
}

pub fn localRetain(scope: u64, local_val: u64, out_value: *u64) c_int {
    out_value.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localRetainWithFrame(frame, local_val, out_value);
}

inline fn localRetainWithFrame(frame: *LocalFrame, local_val: u64, out_value: *u64) c_int {
    out_value.* = 0;
    const shard = frame.shard orelse api_value.shardForInstance(frame.instance_id) orelse return 5;
    if (local_val == 0) return 5;
    if (decodeLocalSlot(local_val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return 5;
        var val = found.val;
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            if ((found.flags & FLAG_JSC_STRING_REF) != 0) {
                val = promoteJscStringSlot(found.owner_frame, found.slot_idx, val) orelse return 6;
            }
        }
        const duped = ActiveEngine.dupValue(frame.ctx, val);
        out_value.* = api_value.putOwnedOnShard(shard, duped) orelse {
            ActiveEngine.freeValue(frame.ctx, duped);
            return 6;
        };
        return 0;
    }
    const hv = HyperValue{ .raw = local_val };
    if (!hv.isPrimitive()) return 5;
    if (hv.isUndefined()) {
        out_value.* = api_value.putScalarOnShard(shard, .undefined) orelse return 6;
        return 0;
    }
    if (hv.isNull()) {
        out_value.* = api_value.putScalarOnShard(shard, .null_value) orelse return 6;
        return 0;
    }
    if (hv.isBool()) {
        out_value.* = api_value.putScalarOnShard(shard, .{ .boolean = hv.asBool() }) orelse return 6;
        return 0;
    }
    if (hv.isInt32()) {
        out_value.* = api_value.putScalarOnShard(shard, .{ .number = @floatFromInt(hv.asInt32()) }) orelse return 6;
        return 0;
    }
    if (hv.isDouble()) {
        out_value.* = api_value.putScalarOnShard(shard, .{ .number = hv.asFloat() }) orelse return 6;
        return 0;
    }
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const slice = sso_api.copyValidatedSso(hv, &sso_buf) orelse return 5;
        const str_val = switch (api_backend.newString(frame.ctx, slice)) {
            .ok => |v| v,
            else => return 6,
        };
        out_value.* = api_value.putOwnedOnShard(shard, str_val) orelse {
            ActiveEngine.freeValue(frame.ctx, str_val);
            return 6;
        };
        return 0;
    }
    return 5;
}

pub fn localGlobal(scope: u64, out_global: *u64) c_int {
    out_global.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localGlobalWithFrame(frame, out_global);
}

inline fn localGlobalWithFrame(frame: *LocalFrame, out_global: *u64) c_int {
    out_global.* = 0;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const g = ActiveEngine.getGlobalObject(frame.ctx);
        out_global.* = frame.pushBackendWithFlags(g, FLAG_OWNED | FLAG_IS_OBJ) orelse return 6;
        return 0;
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const g = m.jsc.JSContextGetGlobalObject(@ptrCast(frame.ctx));
        out_global.* = frame.pushBackendWithFlags(g, FLAG_IS_OBJ) orelse return 6;
        return 0;
    }
    return 7;
}

pub fn localNewObject(scope: u64, out_obj: *u64) c_int {
    out_obj.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localNewObjectWithFrame(frame, out_obj);
}

inline fn localNewObjectWithFrame(frame: *LocalFrame, out_obj: *u64) c_int {
    out_obj.* = 0;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return switch (api_backend.newObject(frame.ctx)) {
            .ok => |v| blk: {
                out_obj.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_OBJ) orelse break :blk 6;
                break :blk 0;
            },
            .exception => |e| blk: {
                ActiveEngine.freeValue(frame.ctx, e);
                break :blk 6;
            },
            .out_of_memory => 6,
        };
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        if (api_backend.consumeConstructorFault()) return 6;
        const m = @import("../backend/jsc.zig");
        const obj = m.jsc.JSObjectMake(@ptrCast(frame.ctx), null, null) orelse return 6;
        out_obj.* = frame.pushBackendWithFlags(obj, FLAG_IS_OBJ) orelse return 6;
        return 0;
    }
    return 7;
}

pub fn localNewArray(scope: u64, out_arr: *u64) c_int {
    out_arr.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localNewArrayWithFrame(frame, out_arr);
}

inline fn localNewArrayWithFrame(frame: *LocalFrame, out_arr: *u64) c_int {
    out_arr.* = 0;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return switch (api_backend.newArray(frame.ctx, 0)) {
            .ok => |v| blk: {
                out_arr.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_OBJ) orelse break :blk 6;
                break :blk 0;
            },
            .exception => |e| blk: {
                ActiveEngine.freeValue(frame.ctx, e);
                break :blk 6;
            },
            .out_of_memory => 6,
        };
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        if (api_backend.consumeConstructorFault()) return 6;
        const m = @import("../backend/jsc.zig");
        var exc: m.jsc.JSValueRef = null;
        const arr = m.jsc.JSObjectMakeArray(@ptrCast(frame.ctx), 0, null, &exc) orelse return 6;
        if (exc != null) return 6;
        out_arr.* = frame.pushBackendWithFlags(arr, FLAG_IS_OBJ) orelse return 6;
        return 0;
    }
    return 7;
}

inline fn isAsciiSliceFast(bytes: []const u8) bool {
    var i: usize = 0;
    if (bytes.len >= 16) {
        const Vec = @Vector(16, u8);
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

pub fn localNewString(scope: u64, input: []const u8, out_local: *u64) c_int {
    out_local.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localNewStringWithFrame(frame, input, out_local);
}

inline fn localNewStringWithFrame(frame: *LocalFrame, input: []const u8, out_local: *u64) c_int {
    out_local.* = 0;
    if (input.len <= 6) {
        // Inline UTF-8 SSO validates and encodes <=6 bytes directly without entering any frame or backend VM.
        const sso = HyperValue.fromSso(input) orelse return 2;
        out_local.* = sso.raw;
        return 0;
    }
    const is_ascii = isAsciiSliceFast(input);
    if (!is_ascii and !std.unicode.utf8ValidateSlice(input)) return 2;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const res = if (is_ascii) api_backend.newAsciiString(frame.ctx, input) else api_backend.newString(frame.ctx, input);
        return switch (res) {
            .ok => |v| blk: {
                out_local.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_STR) orelse break :blk 6;
                break :blk 0;
            },
            .exception => |e| blk: {
                ActiveEngine.freeValue(frame.ctx, e);
                break :blk 6;
            },
            .out_of_memory => 6,
        };
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        if (api_backend.consumeConstructorFault()) return 6;
        const common = @import("../backend/jsc/common.zig");
        const js_str = common.jsStringFromSlice(input) orelse return 6;
        out_local.* = frame.pushBackendWithFlags(@ptrFromInt(@intFromPtr(js_str)), FLAG_JSC_STRING_REF) orelse {
            @import("../backend/jsc.zig").jsc.JSStringRelease(js_str);
            return 6;
        };
        return 0;
    }
    return 7;
}

pub fn localType(scope: u64, local_val: u64, out_kind: *c_int) c_int {
    out_kind.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    if (local_val == 0) return 5;
    if (decodeLocalSlot(local_val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return 5;
        const bv = found.val;
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            const m = @import("../backend/jsc.zig");
            const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
            if ((found.flags & FLAG_JSC_STRING_REF) != 0) {
                out_kind.* = 4;
                return 0;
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
            return 0;
        }
        out_kind.* = if (ActiveEngine.isUndefined(frame.ctx, bv)) 0 else if (ActiveEngine.isNull(frame.ctx, bv)) 1 else if (ActiveEngine.isBool(frame.ctx, bv)) 2 else if (ActiveEngine.isNumber(frame.ctx, bv)) 3 else if (ActiveEngine.isString(frame.ctx, bv)) 4 else if (ActiveEngine.isArray(frame.ctx, bv)) 6 else if (ActiveEngine.isFunction(frame.ctx, bv)) 7 else if (ActiveEngine.isSymbol(frame.ctx, bv)) 8 else if (ActiveEngine.isBigInt(frame.ctx, bv)) 9 else 5;
        return 0;
    }
    const hv = HyperValue{ .raw = local_val };
    if (!hv.isPrimitive()) return 5;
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
        if (sso_api.copyValidatedSso(hv, &sso_buf) == null) return 5;
        out_kind.* = 4;
    } else return 5;
    return 0;
}

pub fn localToBool(scope: u64, local_val: u64, out_flag: *bool) c_int {
    out_flag.* = false;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localToBoolWithFrame(frame, local_val, out_flag);
}

inline fn localToBoolWithFrame(frame: *LocalFrame, local_val: u64, out_flag: *bool) c_int {
    out_flag.* = false;
    if (local_val == 0) return 5;
    if (decodeLocalSlot(local_val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return 5;
        if ((found.flags & (FLAG_IS_OBJ | FLAG_IS_STR | FLAG_JSC_STRING_REF)) != 0) return 2;
        if (!ActiveEngine.isBool(frame.ctx, found.val)) return 2;
        out_flag.* = ActiveEngine.toBool(frame.ctx, found.val) orelse return 2;
        return 0;
    }
    const hv = HyperValue{ .raw = local_val };
    if (!hv.isPrimitive()) return 5;
    if (!hv.isBool()) return 2;
    out_flag.* = hv.asBool();
    return 0;
}

pub fn localToNumber(scope: u64, local_val: u64, out_num: *f64) c_int {
    out_num.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localToNumberWithFrame(frame, local_val, out_num);
}

inline fn localToNumberWithFrame(frame: *LocalFrame, local_val: u64, out_num: *f64) c_int {
    out_num.* = 0;
    if (local_val == 0) return 5;
    if (decodeLocalSlot(local_val)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return 5;
        if ((found.flags & (FLAG_IS_OBJ | FLAG_IS_STR | FLAG_JSC_STRING_REF)) != 0) return 2;
        if (!ActiveEngine.isNumber(frame.ctx, found.val)) return 2;
        out_num.* = ActiveEngine.toFloat64(frame.ctx, found.val) orelse return 2;
        return 0;
    }
    const hv = HyperValue{ .raw = local_val };
    if (!hv.isPrimitive()) return 5;
    if (!hv.isNumber()) return 2;
    out_num.* = hv.asFloat();
    return 0;
}

pub fn localToUtf8Into(scope: u64, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    out_len.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localToUtf8IntoWithFrame(frame, local_val, dst, capacity, out_len, out_exception);
}

inline fn localToUtf8IntoWithFrame(frame: *LocalFrame, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    out_len.* = 0;
    out_exception.* = 0;
    if (local_val == 0) return 5;
    const hv = HyperValue{ .raw = local_val };
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const bytes = sso_api.copyValidatedSso(hv, &sso_buf) orelse return 5;
        out_len.* = bytes.len;
        const out_ptr = dst orelse return 2;
        if (capacity < bytes.len) return 2;
        if (bytes.len > 0) @memcpy(out_ptr[0..bytes.len], bytes);
        return 0;
    }

    const op = switch (resolveLocalOperandUtf8Pinned(frame, local_val)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, op);

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const is_str = op.is_str or ActiveEngine.isString(frame.ctx, op.val);
        if (is_str) {
            const rc = m.c_api.jsbay_qjs_copy_utf8_into(op.val, dst, capacity, out_len);
            if (rc >= 0) return rc;
        }
        var op_exec: ?OpExecution = if (!is_str) switch (OpExecution.begin(frame, out_exception)) {
            .ok => |v| v,
            .err => |st| return st,
        } else null;
        defer if (op_exec) |*ox| ox.abortEarly();
        const str_val = if (is_str) op.val else m.qjs.JS_ToString(frame.ctx, op.val);
        if (m.c_api.jsIsException(str_val)) {
            if (op_exec) |*ox| ox.noteException();
            const exc = m.qjs.JS_GetException(frame.ctx);
            if (op_exec) |*ox| {
                if (!ox.finishOkOrTeardown()) {
                    ActiveEngine.freeValue(frame.ctx, exc);
                    return 4;
                }
            } else if (frame.inst.isTeardownPendingAtomic()) {
                ActiveEngine.freeValue(frame.ctx, exc);
                return 4;
            }
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        defer if (!is_str) m.c_api.jsbay_qjs_JS_FreeValue(frame.ctx, str_val);
        if (op_exec) |*ox| {
            if (!ox.finishOkOrTeardown()) return 4;
        } else if (frame.inst.isTeardownPendingAtomic()) return 4;
        var len: usize = 0;
        const cstr = m.qjs.JS_ToCStringLen(frame.ctx, &len, str_val) orelse {
            const exc = m.qjs.JS_GetException(frame.ctx);
            ActiveEngine.freeValue(frame.ctx, exc);
            return 6;
        };
        defer m.qjs.JS_FreeCString(frame.ctx, cstr);
        return switch (api_backend.copyValidatedUtf8(dst, capacity, out_len, cstr[0..len])) {
            .ok => 0,
            .buffer_too_small, .invalid_argument => 2,
        };
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
        if (op.is_jsc_string_ref) {
            const js_str: m.jsc.JSStringRef = @ptrFromInt(@intFromPtr(op.val));
            if (common.jsStringToUtf8Into(js_str, dst, capacity, out_len)) return 0;
            return 2;
        }
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        const is_str = op.is_str or (m.jsc.JSValueGetType(ctx_ref, op.val) == m.jsc.kJSTypeString);
        var op_exec: ?OpExecution = if (!is_str) switch (OpExecution.begin(frame, out_exception)) {
            .ok => |v| v,
            .err => |st| return st,
        } else null;
        defer if (op_exec) |*ox| ox.abortEarly();
        var exc: m.jsc.JSValueRef = null;
        const js_str = m.jsc.JSValueToStringCopy(ctx_ref, op.val, &exc);
        if (exc != null) {
            if (op_exec) |*ox| {
                ox.noteException();
                if (!ox.finishOkOrTeardown()) return 4;
            } else if (frame.inst.isTeardownPendingAtomic()) return 4;
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        const text = js_str orelse return 6;
        defer m.jsc.JSStringRelease(text);
        if (op_exec) |*ox| {
            if (!ox.finishOkOrTeardown()) return 4;
        } else if (frame.inst.isTeardownPendingAtomic()) return 4;
        if (common.jsStringToUtf8Into(text, dst, capacity, out_len)) return 0;
        return 2;
    }
    return 7;
}

fn jscCoerceObject(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    val: ActiveEngine.Value,
    out_exception: *u64,
) union(enum) { ok: @import("../backend/jsc.zig").jsc.JSObjectRef, status: c_int } {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    var exc: m.jsc.JSValueRef = null;
    const coerced = m.jsc.JSValueToObject(ctx_ref, val, &exc);
    if (exc != null) {
        op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return .{ .status = 4 };
        out_exception.* = captureOwnedBackendResult(frame, exc) orelse return .{ .status = 6 };
        return .{ .status = 1 };
    }
    if (coerced == null) {
        op_exec.abortEarly();
        return .{ .status = 6 };
    }
    return .{ .ok = coerced };
}

pub fn localGetKey(scope: u64, object_local: u64, key_handle: u64, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    var op_flags: u32 = 0;
    const status = checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return status;
    return localGetKeyWithFrame(frame, op_flags, object_local, key_handle, out_value, out_exception);
}

inline fn localGetKeyWithFrame(frame: *LocalFrame, op_flags: u32, object_local: u64, key_handle: u64, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const key_table = property_keys.tableFromOpaque(frame.inst.property_keys) orelse return 5;
    const key_pin = property_keys.pinInTable(key_table, key_handle) orelse return 5;
    defer key_pin.unpin(frame.ctx);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);

    var op_exec = switch (OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const raw = m.qjs.JS_GetProperty(frame.ctx, obj_op.val, @intCast(key_pin.backend_key.atom));
        const caught_exc: ?ActiveEngine.Value = if (m.c_api.jsIsException(raw)) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else ActiveEngine.freeValue(frame.ctx, raw);
            return 4;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        out_value.* = captureOwnedBackendResult(frame, raw) orelse return 6;
        return 0;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else switch (jscCoerceObject(frame, &op_exec, obj_op.val, out_exception)) {
            .ok => |obj| obj,
            .status => |st| return st,
        };
        const js_str: m.jsc.JSStringRef = @ptrFromInt(key_pin.backend_key.jsc_str);
        const val = m.jsc.JSObjectGetProperty(ctx_ref, target, js_str, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        if (val == null) return 6;
        out_value.* = captureOwnedBackendResult(frame, val) orelse return 6;
        return 0;
    }
    return 7;
}

pub fn localSetKey(scope: u64, object_local: u64, key_handle: u64, value_local: u64, out_exception: *u64) c_int {
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    var op_flags: u32 = 0;
    const status = checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return status;
    return localSetKeyWithFrame(frame, op_flags, object_local, key_handle, value_local, out_exception);
}

inline fn localSetKeyWithFrame(frame: *LocalFrame, op_flags: u32, object_local: u64, key_handle: u64, value_local: u64, out_exception: *u64) c_int {
    out_exception.* = 0;
    const key_table = property_keys.tableFromOpaque(frame.inst.property_keys) orelse return 5;
    const key_pin = property_keys.pinInTable(key_table, key_handle) orelse return 5;
    defer key_pin.unpin(frame.ctx);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);
    var val_op = switch (resolveLocalOperandPinned(frame, value_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, val_op);

    var op_exec = switch (OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const consumed_val = if (val_op.needs_free) val_op.val else ActiveEngine.dupValue(frame.ctx, val_op.val);
        // Transfer any temporary QJS ownership into JS_SetProperty before calling into the VM while preserving pinned_ceil unwind in defer.
        val_op.needs_free = false;
        const rc = m.qjs.JS_SetProperty(frame.ctx, obj_op.val, @intCast(key_pin.backend_key.atom), consumed_val);
        const caught_exc: ?ActiveEngine.Value = if (rc < 0) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc);
            return 4;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        return 0;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else switch (jscCoerceObject(frame, &op_exec, obj_op.val, out_exception)) {
            .ok => |obj| obj,
            .status => |st| return st,
        };
        const js_str: m.jsc.JSStringRef = @ptrFromInt(key_pin.backend_key.jsc_str);
        m.jsc.JSObjectSetProperty(ctx_ref, target, js_str, val_op.val, 0, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        return 0;
    }
    return 7;
}

pub fn localHasKey(scope: u64, object_local: u64, key_handle: u64, out_has: *bool, out_exception: *u64) c_int {
    out_has.* = false;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const key_table = property_keys.tableFromOpaque(frame.inst.property_keys) orelse return 5;
    const key_pin = property_keys.pinInTable(key_table, key_handle) orelse return 5;
    defer key_pin.unpin(frame.ctx);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);

    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (m.c_api.jsbay_qjs_JS_IsObject(obj_op.val) == 0) {
            return finishTypeError(frame, &op_exec, "cannot use 'in' operator on non-object", out_exception);
        }
        const res = m.qjs.JS_HasProperty(frame.ctx, obj_op.val, @intCast(key_pin.backend_key.atom));
        const caught_exc: ?ActiveEngine.Value = if (res < 0) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc);
            return 4;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        out_has.* = res != 0;
        return 0;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        if (!obj_op.is_obj and !m.jsc.JSValueIsObject(ctx_ref, obj_op.val)) {
            return finishTypeError(frame, &op_exec, "cannot use 'in' operator on non-object", out_exception);
        }
        const prop_val: m.jsc.JSValueRef = @ptrFromInt(key_pin.backend_key.jsc_val);
        const found = m.jsc.JSObjectHasPropertyForKey(ctx_ref, @ptrCast(@constCast(obj_op.val)), prop_val, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        out_has.* = found;
        return 0;
    }
    return 7;
}

const INLINE_ARGS_CAP: usize = 8;

const ResolvedArgs = struct {
    frame: *LocalFrame,
    argc: usize,
    stack_vals: [INLINE_ARGS_CAP]ActiveEngine.Value = undefined,
    stack_ops: [INLINE_ARGS_CAP]ResolvedOperand = undefined,
    heap_vals: std.ArrayList(ActiveEngine.Value) = .empty,
    heap_ops: std.ArrayList(ResolvedOperand) = .empty,
    resolved_count: usize = 0,

    fn slice(self: *const ResolvedArgs) []const ActiveEngine.Value {
        return if (self.argc <= INLINE_ARGS_CAP) self.stack_vals[0..self.argc] else self.heap_vals.items;
    }

    fn deinit(self: *ResolvedArgs) void {
        if (self.argc <= INLINE_ARGS_CAP) {
            var unwind_idx = self.resolved_count;
            while (unwind_idx > 0) {
                unwind_idx -= 1;
                freeOperand(self.frame.ctx, self.stack_ops[unwind_idx]);
            }
        } else {
            var unwind_idx = self.heap_ops.items.len;
            while (unwind_idx > 0) {
                unwind_idx -= 1;
                freeOperand(self.frame.ctx, self.heap_ops.items[unwind_idx]);
            }
        }
        self.heap_vals.deinit(self.frame.allocator);
        self.heap_ops.deinit(self.frame.allocator);
    }

    fn resolveInto(self: *ResolvedArgs, raw_args_opt: ?[*]const u64) c_int {
        const raw_args = raw_args_opt orelse return 0;
        if (self.argc <= INLINE_ARGS_CAP) {
            for (raw_args[0..self.argc], 0..) |raw_arg, idx| {
                const arg_op = switch (resolveLocalOperandPinned(self.frame, raw_arg)) {
                    .ok => |v| v,
                    .stale => return 5,
                    .oom => return 6,
                };
                self.stack_vals[idx] = arg_op.val;
                self.stack_ops[idx] = arg_op;
                self.resolved_count += 1;
            }
        } else {
            for (raw_args[0..self.argc]) |raw_arg| {
                const arg_op = switch (resolveLocalOperandPinned(self.frame, raw_arg)) {
                    .ok => |v| v,
                    .stale => return 5,
                    .oom => return 6,
                };
                self.heap_vals.append(self.frame.allocator, arg_op.val) catch {
                    freeOperand(self.frame.ctx, arg_op);
                    return 6;
                };
                self.heap_ops.append(self.frame.allocator, arg_op) catch {
                    _ = self.heap_vals.pop();
                    freeOperand(self.frame.ctx, arg_op);
                    return 6;
                };
                if (comptime @import("builtin").is_test) {
                    if (after_arg_resolved_hook_for_testing) |hook| hook(self.frame.instance_id, self.heap_ops.items.len);
                }
            }
        }
        return 0;
    }
};

pub fn localCallFixed(
    comptime argc: usize,
    scope: u64,
    fn_local: u64,
    this_local: u64,
    args_fixed: [argc]u64,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    var op_flags: u32 = 0;
    const status = checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return status;
    return localCallFixedWithFrame(argc, frame, op_flags, fn_local, this_local, args_fixed, out_value, out_exception);
}

inline fn resolveFixedArgToJsc(
    frame: *LocalFrame,
    raw_arg: u64,
    out_val: *@import("../backend/jsc.zig").jsc.JSValueRef,
    s_ops: []ResolvedOperand,
    pin_count: *usize,
) c_int {
    const jsc_val = @import("../backend/jsc/value.zig");
    if (comptime @sizeOf(usize) == 8) {
        if (jsc_val.hasVerifiedNanBox() and decodeLocalSlot(raw_arg) == null) {
            const hv = HyperValue{ .raw = raw_arg };
            if (hv.isInt32()) {
                out_val.* = jsc_val.nanBoxInt32(hv.asInt32());
                return 0;
            }
            if (hv.isDouble()) {
                out_val.* = jsc_val.nanBoxDouble(hv.asFloat());
                return 0;
            }
            if (hv.isUndefined()) {
                out_val.* = jsc_val.NANBOX_UNDEFINED;
                return 0;
            }
            if (hv.isNull()) {
                out_val.* = jsc_val.NANBOX_NULL;
                return 0;
            }
            if (hv.isBool()) {
                out_val.* = if (hv.asBool()) jsc_val.NANBOX_TRUE else jsc_val.NANBOX_FALSE;
                return 0;
            }
        }
    }
    const arg_op = switch (resolveLocalOperandPinned(frame, raw_arg)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    out_val.* = arg_op.val;
    if (arg_op.pin_frame != null or arg_op.needs_free) {
        s_ops[pin_count.*] = arg_op;
        pin_count.* += 1;
    }
    return 0;
}

inline fn resolveFixedArgToBackend(
    frame: *LocalFrame,
    raw_arg: u64,
    out_val: *ActiveEngine.Value,
    arg_ops: []ResolvedOperand,
    pin_count: *usize,
) c_int {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (decodeLocalSlot(raw_arg) == null) {
                const hv = HyperValue{ .raw = raw_arg };
                if (hv.isInt32()) {
                    out_val.* = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32());
                    return 0;
                }
                if (hv.isDouble()) {
                    out_val.* = .{ .u = .{ .float64 = hv.asFloat() }, .tag = m.qjs.JS_TAG_FLOAT64 };
                    return 0;
                }
                if (hv.isUndefined()) {
                    out_val.* = m.c_api.JS_UNDEFINED;
                    return 0;
                }
                if (hv.isNull()) {
                    out_val.* = m.c_api.JS_NULL;
                    return 0;
                }
                if (hv.isBool()) {
                    out_val.* = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool()));
                    return 0;
                }
            }
        }
    }
    const arg_op = switch (resolveLocalOperandPinned(frame, raw_arg)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    out_val.* = arg_op.val;
    if (arg_op.pin_frame != null or arg_op.needs_free) {
        arg_ops[pin_count.*] = arg_op;
        pin_count.* += 1;
    }
    return 0;
}

inline fn defaultUndefinedBackendValue(ctx: ActiveEngine.Context) ActiveEngine.Value {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) return backend.ActiveEngineModule.c_api.JS_UNDEFINED;
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const jsc_val = @import("../backend/jsc/value.zig");
        if (comptime @sizeOf(usize) == 8) {
            if (jsc_val.hasVerifiedNanBox()) return jsc_val.NANBOX_UNDEFINED;
        }
        return @import("../backend/jsc.zig").jsc.JSValueMakeUndefined(@ptrCast(ctx));
    }
    return ActiveEngine.undefinedValue();
}

inline fn localCallFixedWithFrame(
    comptime argc: usize,
    frame: *LocalFrame,
    op_flags: u32,
    fn_local: u64,
    this_local: u64,
    args_fixed: [argc]u64,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    out_value.* = 0;
    out_exception.* = 0;

    const fn_op = switch (resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, fn_op);

    const this_is_undef = this_local == hyper_value.VAL_UNDEFINED.raw;
    const this_op: ResolvedOperand = if (this_is_undef)
        .{ .val = defaultUndefinedBackendValue(frame.ctx) }
    else switch (resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer if (!this_is_undef) freeOperand(frame.ctx, this_op);

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const jsc_mod = @import("../backend/jsc.zig");
        if (this_is_undef or (!this_op.is_obj and (this_op.val == null or !jsc_mod.jsc.JSValueIsObject(@ptrCast(frame.ctx), this_op.val)))) {
            if (comptime argc == 0) {
                const s_args = [_]jsc_mod.jsc.JSValueRef{this_op.val};
                return executeJscCallWithFunctionCallFlags(frame, op_flags, fn_op, &s_args, out_value, out_exception);
            }
            var s_ops: [argc]ResolvedOperand = undefined;
            var s_args: [1 + argc]jsc_mod.jsc.JSValueRef = undefined;
            s_args[0] = this_op.val;
            var pin_count: usize = 0;
            defer {
                var idx = pin_count;
                while (idx > 0) {
                    idx -= 1;
                    freeOperand(frame.ctx, s_ops[idx]);
                }
            }
            inline for (0..argc) |idx| {
                const rc = resolveFixedArgToJsc(frame, args_fixed[idx], &s_args[1 + idx], &s_ops, &pin_count);
                if (rc != 0) return rc;
            }
            return executeJscCallWithFunctionCallFlags(frame, op_flags, fn_op, &s_args, out_value, out_exception);
        }
    }

    if (comptime argc == 0) {
        return executeLocalCallFlags(frame, op_flags, 0, fn_op, this_op, this_is_undef, &.{}, out_value, out_exception);
    }

    var arg_vals: [argc]ActiveEngine.Value = undefined;
    var arg_ops: [argc]ResolvedOperand = undefined;
    var pin_count: usize = 0;
    defer {
        var idx = pin_count;
        while (idx > 0) {
            idx -= 1;
            freeOperand(frame.ctx, arg_ops[idx]);
        }
    }
    inline for (0..argc) |idx| {
        const rc = resolveFixedArgToBackend(frame, args_fixed[idx], &arg_vals[idx], &arg_ops, &pin_count);
        if (rc != 0) return rc;
    }
    return executeLocalCallFlags(frame, op_flags, 0, fn_op, this_op, this_is_undef, &arg_vals, out_value, out_exception);
}

pub const CALL_FLAG_SLOPPY_THIS: u32 = 1 << 0;

pub fn localCall(scope: u64, fn_local: u64, this_local: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) c_int {
    return localCallWithBehaviorFlags(scope, fn_local, this_local, args, argc, 0, out_value, out_exception);
}

pub fn localCallWithBehaviorFlags(scope: u64, fn_local: u64, this_local: u64, args: ?[*]const u64, argc: usize, call_flags: u32, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    if ((call_flags & ~CALL_FLAG_SLOPPY_THIS) != 0) return 2;
    if (args == null and argc != 0) return 2;
    const frame = findActiveScope(scope) orelse return 5;
    var op_flags: u32 = 0;
    const status = checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return status;
    return localCallWithFrame(frame, op_flags, call_flags, fn_local, this_local, args, argc, out_value, out_exception);
}

inline fn localCallWithFrame(frame: *LocalFrame, op_flags: u32, call_flags: u32, fn_local: u64, this_local: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;

    const fn_op = switch (resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, fn_op);
    if (argc > 4) {
        return localCallManySlow(frame, op_flags, call_flags, fn_op, this_local, args, argc, out_value, out_exception);
    }

    const this_is_undef = this_local == hyper_value.VAL_UNDEFINED.raw;
    const sloppy_this = (call_flags & CALL_FLAG_SLOPPY_THIS) != 0;
    const this_op: ResolvedOperand = if (this_is_undef)
        .{ .val = defaultUndefinedBackendValue(frame.ctx) }
    else switch (resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer if (!this_is_undef) freeOperand(frame.ctx, this_op);

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const jsc_mod = @import("../backend/jsc.zig");
        if ((!sloppy_this and this_is_undef) or (!this_is_undef and !this_op.is_obj and (this_op.val == null or !jsc_mod.jsc.JSValueIsObject(@ptrCast(frame.ctx), this_op.val)))) {
            var s_ops: [4]ResolvedOperand = undefined;
            var s_args: [5]jsc_mod.jsc.JSValueRef = undefined;
            s_args[0] = this_op.val;
            var pin_count: usize = 0;
            defer {
                var idx = pin_count;
                while (idx > 0) {
                    idx -= 1;
                    freeOperand(frame.ctx, s_ops[idx]);
                }
            }
            if (argc > 0) {
                const raw_args = args.?;
                for (raw_args[0..argc], 0..) |raw_arg, idx| {
                    const rc = resolveFixedArgToJsc(frame, raw_arg, &s_args[1 + idx], &s_ops, &pin_count);
                    if (rc != 0) return rc;
                }
            }
            return executeJscCallWithFunctionCallFlags(frame, op_flags, fn_op, s_args[0 .. 1 + argc], out_value, out_exception);
        }
    }

    var arg_vals: [4]ActiveEngine.Value = undefined;
    var arg_ops: [4]ResolvedOperand = undefined;
    var pin_count: usize = 0;
    defer {
        var idx = pin_count;
        while (idx > 0) {
            idx -= 1;
            freeOperand(frame.ctx, arg_ops[idx]);
        }
    }
    if (argc > 0) {
        const raw_args = args.?;
        for (raw_args[0..argc], 0..) |raw_arg, idx| {
            const rc = resolveFixedArgToBackend(frame, raw_arg, &arg_vals[idx], &arg_ops, &pin_count);
            if (rc != 0) return rc;
        }
    }
    return executeLocalCallFlags(frame, op_flags, call_flags, fn_op, this_op, this_is_undef, arg_vals[0..argc], out_value, out_exception);
}

inline fn executeJscCallWithFunctionCallFlags(
    frame: *LocalFrame,
    op_flags: u32,
    fn_op: ResolvedOperand,
    s_args: []const @import("../backend/jsc.zig").jsc.JSValueRef,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    var op_exec = switch (OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
    if (!fn_op.is_obj and !m.jsc.JSValueIsObject(ctx_ref, fn_op.val)) {
        return finishTypeError(frame, &op_exec, "value is not callable", out_exception);
    }
    const target: m.jsc.JSObjectRef = @ptrCast(@constCast(fn_op.val));
    const call_fn = frame.getJscCallFn() orelse return 6;
    var exc: m.jsc.JSValueRef = null;
    const ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, target, s_args.len, s_args.ptr, &exc);
    if (exc != null) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) return 4;
    if (exc != null) {
        out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
        return 1;
    }
    if (ret == null) return 6;
    out_value.* = captureOwnedBackendResult(frame, ret) orelse return 6;
    return 0;
}

noinline fn localCallManySlow(
    frame: *LocalFrame,
    op_flags: u32,
    call_flags: u32,
    fn_op: ResolvedOperand,
    this_local: u64,
    args: ?[*]const u64,
    argc: usize,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    const this_op = switch (resolveLocalOperandPinned(frame, this_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, this_op);

    var resolved = ResolvedArgs{ .frame = frame, .argc = argc };
    defer resolved.deinit();
    const resolve_status = resolved.resolveInto(args);
    if (resolve_status != 0) return resolve_status;
    return executeLocalCallFlags(frame, op_flags, call_flags, fn_op, this_op, this_local == hyper_value.VAL_UNDEFINED.raw, resolved.slice(), out_value, out_exception);
}

inline fn executeLocalCallFlags(
    frame: *LocalFrame,
    op_flags: u32,
    call_flags: u32,
    fn_op: ResolvedOperand,
    this_op: ResolvedOperand,
    this_is_undef: bool,
    call_args: []const ActiveEngine.Value,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    var op_exec = switch (OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const argv_ptr: [*c]m.qjs.JSValue = if (call_args.len == 0) null else @ptrCast(@constCast(call_args.ptr));
        const raw = m.qjs.JS_Call(frame.ctx, fn_op.val, this_op.val, @intCast(call_args.len), argv_ptr);
        const caught_exc: ?ActiveEngine.Value = if (m.c_api.jsIsException(raw)) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else ActiveEngine.freeValue(frame.ctx, raw);
            return 4;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        out_value.* = captureOwnedBackendResult(frame, raw) orelse return 6;
        return 0;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        if (!fn_op.is_obj and !m.jsc.JSValueIsObject(ctx_ref, fn_op.val)) {
            return finishTypeError(frame, &op_exec, "value is not callable", out_exception);
        }
        const target: m.jsc.JSObjectRef = @ptrCast(@constCast(fn_op.val));
        const sloppy_this = (call_flags & CALL_FLAG_SLOPPY_THIS) != 0;
        var exc: m.jsc.JSValueRef = null;
        var ret: m.jsc.JSValueRef = null;
        if (this_is_undef and sloppy_this) {
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, target, null, call_args.len, call_args.ptr, &exc);
        } else if (!this_is_undef and (this_op.is_obj or (this_op.val != null and m.jsc.JSValueIsObject(ctx_ref, this_op.val)))) {
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, target, @ptrCast(@constCast(this_op.val)), call_args.len, call_args.ptr, &exc);
        } else {
            const call_fn = frame.getJscCallFn() orelse return 6;
            if (call_args.len <= 4) {
                var s_args: [5]m.jsc.JSValueRef = undefined;
                s_args[0] = this_op.val;
                for (call_args, 0..) |a, idx| s_args[1 + idx] = a;
                ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, target, 1 + call_args.len, &s_args, &exc);
            } else {
                const call_inline_cap = INLINE_ARGS_CAP + 1;
                var s_args: [call_inline_cap]m.jsc.JSValueRef = undefined;
                var h_args = std.ArrayList(m.jsc.JSValueRef).empty;
                defer h_args.deinit(frame.allocator);
                const eff_args: []const m.jsc.JSValueRef = if (call_args.len <= INLINE_ARGS_CAP) blk: {
                    s_args[0] = this_op.val;
                    @memcpy(s_args[1 .. 1 + call_args.len], call_args);
                    break :blk s_args[0 .. 1 + call_args.len];
                } else blk: {
                    h_args.ensureTotalCapacityPrecise(frame.allocator, call_args.len + 1) catch return 6;
                    h_args.appendAssumeCapacity(this_op.val);
                    h_args.appendSliceAssumeCapacity(call_args);
                    break :blk h_args.items;
                };
                ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, target, eff_args.len, eff_args.ptr, &exc);
            }
        }
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        if (ret == null) return 6;
        out_value.* = captureOwnedBackendResult(frame, ret) orelse return 6;
        return 0;
    }

    return 7;
}

pub fn localGetIndex(scope: u64, object_local: u64, index: u32, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    var op_flags: u32 = 0;
    const status = checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return status;
    return localGetIndexWithFrame(frame, op_flags, object_local, index, out_value, out_exception);
}

inline fn localGetIndexWithFrame(frame: *LocalFrame, op_flags: u32, object_local: u64, index: u32, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);

    var op_exec = switch (OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const raw = m.qjs.JS_GetPropertyUint32(frame.ctx, obj_op.val, index);
        const caught_exc: ?ActiveEngine.Value = if (m.c_api.jsIsException(raw)) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else ActiveEngine.freeValue(frame.ctx, raw);
            return 4;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        out_value.* = captureOwnedBackendResult(frame, raw) orelse return 6;
        return 0;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else switch (jscCoerceObject(frame, &op_exec, obj_op.val, out_exception)) {
            .ok => |obj| obj,
            .status => |st| return st,
        };
        const val = m.jsc.JSObjectGetPropertyAtIndex(ctx_ref, target, index, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        if (val == null) return 6;
        out_value.* = captureOwnedBackendResult(frame, val) orelse return 6;
        return 0;
    }
    return 7;
}

pub fn localSetIndex(scope: u64, object_local: u64, index: u32, value_local: u64, out_exception: *u64) c_int {
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    return localSetIndexWithFrame(frame, object_local, index, value_local, out_exception);
}

inline fn localSetIndexWithFrame(frame: *LocalFrame, object_local: u64, index: u32, value_local: u64, out_exception: *u64) c_int {
    out_exception.* = 0;
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);
    var val_op = switch (resolveLocalOperandPinned(frame, value_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, val_op);

    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const consumed_val = if (val_op.needs_free) val_op.val else ActiveEngine.dupValue(frame.ctx, val_op.val);
        val_op.needs_free = false;
        const rc = m.qjs.JS_SetPropertyUint32(frame.ctx, obj_op.val, index, consumed_val);
        const caught_exc: ?ActiveEngine.Value = if (rc < 0) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc);
            return 4;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        return 0;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else switch (jscCoerceObject(frame, &op_exec, obj_op.val, out_exception)) {
            .ok => |obj| obj,
            .status => |st| return st,
        };
        m.jsc.JSObjectSetPropertyAtIndex(ctx_ref, target, index, val_op.val, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        return 0;
    }
    return 7;
}

pub fn localConstruct(scope: u64, fn_local: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    if (args == null and argc != 0) return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const fn_op = switch (resolveLocalOperandPinned(frame, fn_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, fn_op);

    var resolved = ResolvedArgs{ .frame = frame, .argc = argc };
    defer resolved.deinit();
    const resolve_status = resolved.resolveInto(args);
    if (resolve_status != 0) return resolve_status;
    const ctor_args = resolved.slice();

    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const argv_ptr: [*c]m.qjs.JSValue = @ptrCast(@constCast(if (ctor_args.len == 0) null else ctor_args.ptr));
        const raw = m.qjs.JS_CallConstructor(frame.ctx, fn_op.val, @intCast(ctor_args.len), argv_ptr);
        const caught_exc: ?ActiveEngine.Value = if (m.c_api.jsIsException(raw)) m.qjs.JS_GetException(frame.ctx) else null;
        if (caught_exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) {
            if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else ActiveEngine.freeValue(frame.ctx, raw);
            return 4;
        }
        if (caught_exc) |exc| {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        out_value.* = captureOwnedBackendResult(frame, raw) orelse return 6;
        return 0;
    }

    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        if ((!fn_op.is_obj and !m.jsc.JSValueIsObject(ctx_ref, fn_op.val)) or !m.jsc.JSObjectIsConstructor(ctx_ref, @ptrCast(@constCast(fn_op.val)))) {
            return finishTypeError(frame, &op_exec, "value is not a constructor", out_exception);
        }
        var exc: m.jsc.JSValueRef = null;
        const ret = m.jsc.JSObjectCallAsConstructor(ctx_ref, @ptrCast(@constCast(fn_op.val)), ctor_args.len, ctor_args.ptr, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        if (ret == null) return 6;
        out_value.* = captureOwnedBackendResult(frame, ret) orelse return 6;
        return 0;
    }
    return 7;
}

pub fn localNewJson(scope: u64, input: []const u8, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const is_ascii_no_nul = if (comptime backend.isJscApiBackend(backend.active_backend))
        @import("../backend/jsc/common.zig").isAsciiNoNul(input)
    else
        isAsciiSliceFast(input);
    if (!is_ascii_no_nul and !std.unicode.utf8ValidateSlice(input)) return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    const parsed = api_backend.parseJsonLocalClassified(frame.allocator, frame.ctx, input, is_ascii_no_nul);
    if (!op_exec.finishOkOrTeardown()) {
        switch (parsed) {
            .ok => |v| if (comptime !backend.isJscApiBackend(backend.active_backend)) ActiveEngine.freeValue(frame.ctx, v),
            .exception => |e| ActiveEngine.freeValue(frame.ctx, e),
            .out_of_memory => {},
        }
        return 4;
    }
    return switch (parsed) {
        .ok => |v| blk: {
            out_value.* = captureOwnedBackendResult(frame, v) orelse break :blk 6;
            break :blk 0;
        },
        .exception => |e| blk: {
            out_exception.* = captureProtectedBackendResult(frame, e) orelse break :blk 6;
            break :blk 1;
        },
        .out_of_memory => 6,
    };
}

pub fn localToJsonInto(scope: u64, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    out_len.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localToJsonIntoWithFrame(frame, local_val, dst, capacity, out_len, out_exception);
}

inline fn localToJsonIntoWithFrame(frame: *LocalFrame, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    out_len.* = 0;
    out_exception.* = 0;
    if (local_val == hyper_value.VAL_UNDEFINED.raw) return 2;

    const val_op = switch (resolveLocalOperandImpl(frame, local_val, false, false)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, val_op);

    if (frame.pending_json_bytes) |cached| {
        if (frame.pending_json_local == local_val) {
            if (dst) |out_ptr| {
                if (capacity >= cached.len) {
                    if (cached.len > 0) @memcpy(out_ptr[0..cached.len], cached);
                    out_len.* = cached.len;
                    frame.clearPendingJson();
                    return 0;
                }
            }
            out_len.* = cached.len;
            return 2;
        }
        frame.clearPendingJson();
    }

    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    const known_primitive = val_op.is_str or blk: {
        if (decodeLocalSlot(local_val) != null) break :blk false;
        const hv = HyperValue{ .raw = local_val };
        break :blk hv.isNull() or hv.isBool() or hv.isNumber() or hv.isSso();
    };
    var cached_retry: ?[]u8 = null;
    const res = api_backend.toJsonIntoCachedWithHint(frame.allocator, frame.ctx, val_op.val, val_op.is_obj, known_primitive, dst, capacity, out_len, &cached_retry);
    if (res == .exception) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (cached_retry) |buf| frame.allocator.free(buf);
        if (res == .exception) ActiveEngine.freeValue(frame.ctx, res.exception);
        return 4;
    }
    if (res == .buffer_too_small) {
        if (cached_retry) |buf| {
            frame.clearPendingJson();
            frame.pending_json_local = local_val;
            frame.pending_json_bytes = buf;
            frame.has_cleanup = true;
        }
        return 2;
    }
    if (cached_retry) |buf| frame.allocator.free(buf);
    return switch (res) {
        .ok => 0,
        .buffer_too_small, .invalid_argument => 2,
        .out_of_memory => 6,
        .exception => |e| blk: {
            out_exception.* = captureProtectedBackendResult(frame, e) orelse break :blk 6;
            break :blk 1;
        },
    };
}

pub fn localNewArrayBuffer(scope: u64, data: ?[*]const u8, len: usize, out_value: *u64) c_int {
    out_value.* = 0;
    const bytes: []const u8 = if (data) |ptr| ptr[0..len] else if (len == 0) "" else return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const val = @import("../backend/jsc/value.zig").newArrayBufferUnprotectedVal(frame.ctx, bytes) orelse return 6;
        out_value.* = frame.pushBackendWithFlags(val, FLAG_IS_OBJ) orelse return 6;
        return 0;
    }
    return switch (api_backend.newArrayBuffer(frame.ctx, bytes)) {
        .ok => |v| blk: {
            out_value.* = frame.pushBackendWithFlags(v, FLAG_OWNED | FLAG_IS_OBJ) orelse break :blk 6;
            break :blk 0;
        },
        .exception => |e| blk: {
            ActiveEngine.freeValue(frame.ctx, e);
            break :blk 6;
        },
        .out_of_memory => 6,
    };
}

pub const LocalBytesDeallocatorFn = ?*const fn (?*anyopaque, ?*anyopaque, usize) callconv(.c) void;
pub const LocalBufferBorrowFn = ?*const fn ([*]const u8, usize, ?*anyopaque) callconv(.c) c_int;

pub fn localNewArrayBufferNoCopy(
    scope: u64,
    bytes: ?*anyopaque,
    len: usize,
    deallocator: LocalBytesDeallocatorFn,
    user_data: ?*anyopaque,
    out_value: *u64,
) c_int {
    out_value.* = 0;
    if (len == 0) {
        if (deallocator) |dealloc| dealloc(user_data, bytes, 0);
        return localNewArrayBuffer(scope, null, 0, out_value);
    }
    if (bytes == null) {
        if (deallocator) |dealloc| dealloc(user_data, bytes, len);
        return 2;
    }
    const frame = findActiveScope(scope) orelse {
        if (deallocator) |dealloc| dealloc(user_data, bytes, len);
        return 5;
    };
    const status = checkScopeOperational(frame, false);
    if (status != 0) {
        if (deallocator) |dealloc| dealloc(user_data, bytes, len);
        return status;
    }
    const reserved = frame.reserveSlot() orelse {
        if (deallocator) |dealloc| dealloc(user_data, bytes, len);
        return 6;
    };
    const byte_ptr: [*]u8 = @ptrCast(bytes.?);
    const fin: ?value_buffers.BufferFinalizer = if (deallocator) |d| @ptrCast(d) else null;
    if (value_buffers.newArrayBufferFromBytesInContext(frame.ctx, byte_ptr, len, fin, user_data)) |val| {
        out_value.* = frame.commitReservedSlot(reserved, val, FLAG_OWNED | FLAG_IS_OBJ);
        return 0;
    }
    frame.cancelReservedSlot(reserved);
    return 6;
}

pub fn localCopyBufferInto(scope: u64, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    out_len.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return localCopyBufferIntoWithFrame(frame, local_val, dst, capacity, out_len, out_exception);
}

inline fn localCopyBufferIntoWithFrame(frame: *LocalFrame, local_val: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    out_len.* = 0;
    out_exception.* = 0;
    const val_op = switch (resolveLocalOperandImpl(frame, local_val, false, false)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, val_op);

    switch (api_backend.copyBufferIntoWithKnownObj(frame.ctx, val_op.val, val_op.is_obj, dst, capacity, out_len)) {
        .ok => return 0,
        .buffer_too_small, .invalid_argument => return 2,
        .out_of_memory => return 6,
        .exception => |e| {
            if (frame.inst.isTeardownPendingAtomic()) {
                ActiveEngine.freeValue(frame.ctx, e);
                return 4;
            }
            out_exception.* = captureProtectedBackendResult(frame, e) orelse return 6;
            return 1;
        },
    }
}

pub fn localWithBufferBytes(scope: u64, local_val: u64, callback: LocalBufferBorrowFn, user_data: ?*anyopaque, out_exception: *u64) c_int {
    out_exception.* = 0;
    const cb = callback orelse return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    const val_op = switch (resolveLocalOperandImpl(frame, local_val, false, false)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, val_op);

    var borrowed = switch (api_backend.acquireBorrowedBuffer(frame.ctx, val_op.val, val_op.is_obj)) {
        .ok => |b| b,
        .invalid_argument => return 2,
        .out_of_memory => return 6,
        .exception => |e| {
            if (frame.inst.isTeardownPendingAtomic()) {
                ActiveEngine.freeValue(frame.ctx, e);
                return 4;
            }
            out_exception.* = captureProtectedBackendResult(frame, e) orelse return 6;
            return 1;
        },
    };
    defer borrowed.deinit(frame.ctx);
    var borrow_guard = engine_thread.BufferBorrowGuard{ .instance_id = frame.instance_id };
    borrow_guard.enter();
    defer borrow_guard.exit();
    const ptr: [*]const u8 = if (borrowed.bytes.len == 0) @ptrFromInt(@alignOf(u8)) else borrowed.bytes.ptr;
    const rc = cb(ptr, borrowed.bytes.len, user_data);
    return if (rc == 1) 2 else rc;
}

fn materializeForVmReturn(frame: *LocalFrame, raw_local: u64) union(enum) { ok: ActiveEngine.Value, invalid, oom } {
    if (raw_local == 0) return .invalid;
    if (decodeLocalSlot(raw_local)) |decoded| {
        const found = frame.resolveSlot(decoded) orelse return .invalid;
        var val = found.val;
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            if (found.owner_frame == frame and (found.flags & FLAG_OWNED) != 0) {
                frame.clearSlotOwnedFlag(found.slot_idx);
                return .{ .ok = val };
            }
            return .{ .ok = ActiveEngine.dupValue(frame.ctx, val) };
        }
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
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
    if (top_local_frame) |outer| {
        if (outer.instance_id == instance_id) {
            inst_ptr = outer.inst;
            state_ptr = outer.thread_state;
            inherited_in_turn = outer.in_turn;
            inherited_turn = outer.turn_state;
        }
    }
    const inst = inst_ptr orelse instance_map.getInstance(instance_id) orelse return .{ .error_message = "native binding is gone" };
    const thread_state = state_ptr orelse engine_thread.threadStateForFastPath(instance_id) orelse return .{ .error_message = "native binding is gone" };
    if (inherited_turn == null and active_turn != null) {
        inherited_turn = currentTurnForInstance(inst);
        inherited_in_turn = inherited_turn != null;
    }

    var frame = LocalFrame{
        .scope_id = allocScopeId(),
        .prev = top_local_frame,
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
    top_local_frame = &frame;
    defer {
        top_local_frame = frame.prev;
        frame.deinitAll();
    }
    return runLocalCallbackInFrame(&frame, frame.scope_id, allocator, callback, user_data, this_val, args);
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
        const heap_locals = allocator.alloc(u64, args.len) catch return .{ .error_message = "out of memory" };
        defer allocator.free(heap_locals);
        for (args, 0..) |arg, idx| {
            heap_locals[idx] = boxBorrowedToLocal(frame, arg) orelse return .{ .error_message = "out of memory" };
        }
        rc = callback(cb_scope_id, user_data, this_local, args.len, heap_locals.ptr, &out_local, &exc_local);
    }

    if (rc == 0 and out_local != 0 and exc_local == 0) {
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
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

fn finishBackendResult(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    res: api_backend.Result,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    if (res == .exception) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        switch (res) {
            .ok => |v| ActiveEngine.freeValue(frame.ctx, v),
            .exception => |e| ActiveEngine.freeValue(frame.ctx, e),
            .out_of_memory => {},
        }
        return 4;
    }
    return switch (res) {
        .ok => |v| blk: {
            out_value.* = captureProtectedBackendResult(frame, v) orelse break :blk 6;
            break :blk 0;
        },
        .exception => |e| blk: {
            out_exception.* = captureProtectedBackendResult(frame, e) orelse break :blk 6;
            break :blk 1;
        },
        .out_of_memory => 6,
    };
}

fn finishBackendBool(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    res: api_backend.BoolResult,
    out_flag: *bool,
    out_exception: *u64,
) c_int {
    if (res == .exception) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (res == .exception) ActiveEngine.freeValue(frame.ctx, res.exception);
        return 4;
    }
    return switch (res) {
        .ok => |flag| blk: {
            out_flag.* = flag;
            break :blk 0;
        },
        .exception => |e| blk: {
            out_exception.* = captureProtectedBackendResult(frame, e) orelse break :blk 6;
            break :blk 1;
        },
        .out_of_memory => 6,
    };
}

fn noEmbeddedNul(bytes: []const u8) bool {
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
) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return 2;
    if (!noEmbeddedNul(cache_dir) or !noEmbeddedNul(cache_version)) return 2;
    if ((cache_dir.len == 0) != (cache_version.len == 0)) return 2;
    if (out_cache_hit) |hit| hit.* = false;

    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    return localEvaluateWithFrame(frame, source, filename, cache_dir, cache_version, out_cache_hit, out_value, out_exception);
}

inline fn localEvaluateWithFrame(
    frame: *LocalFrame,
    source: []const u8,
    filename: []const u8,
    cache_dir: []const u8,
    cache_version: []const u8,
    out_cache_hit: ?*bool,
    out_value: *u64,
    out_exception: *u64,
) c_int {
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    debugger.noteScript(frame.instance_id, filename, source);
    debugger.clearExceptionHold(frame.instance_id);
    const result = typed_eval.evaluateForInstance(frame.ctx, frame.inst, source, filename, cache_dir, cache_version);
    if (result.exception != null) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (result.value) |v| ActiveEngine.freeValue(frame.ctx, v);
        if (result.exception) |e| ActiveEngine.freeValue(frame.ctx, e);
        return 4;
    }
    if (out_cache_hit) |hit| hit.* = result.cache_hit;
    if (result.out_of_memory) return 6;
    if (result.exception) |exc| {
        out_exception.* = captureProtectedBackendResult(frame, exc) orelse return 6;
        return 1;
    }
    if (result.value) |val| {
        out_value.* = captureProtectedBackendResult(frame, val) orelse return 6;
        return 0;
    }
    return 6;
}

pub fn localNewError(scope: u64, message: []const u8, out_value: *u64) c_int {
    out_value.* = 0;
    if (!std.unicode.utf8ValidateSlice(message)) return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return switch (api_backend.newError(frame.ctx, message)) {
        .ok => |v| blk: {
            out_value.* = captureProtectedBackendResult(frame, v) orelse break :blk 6;
            break :blk 0;
        },
        .exception => |e| blk: {
            ActiveEngine.freeValue(frame.ctx, e);
            break :blk 6;
        },
        .out_of_memory => 6,
    };
}

pub fn localNewStringUtf16(scope: u64, units_ptr: ?[*]const u16, len: usize, out_value: *u64) c_int {
    out_value.* = 0;
    const units: []const u16 = if (units_ptr) |ptr| ptr[0..len] else if (len == 0) &.{} else return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    return switch (utf16_backend.newStringUtf16(frame.ctx, units)) {
        .ok => |v| blk: {
            out_value.* = captureProtectedBackendResult(frame, v) orelse break :blk 6;
            break :blk 0;
        },
        .exception => |e| blk: {
            ActiveEngine.freeValue(frame.ctx, e);
            break :blk 6;
        },
        .out_of_memory => 6,
    };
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
) c_int {
    out_data.* = null;
    out_len.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, false);
    if (status != 0) return status;
    if (local_val == 0) return 5;
    const hv = HyperValue{ .raw = local_val };
    if (hv.isSso()) {
        var sso_buf: [6]u8 = undefined;
        const slice = sso_api.copyValidatedSso(hv, &sso_buf) orelse return 5;
        const units = utf8ToOwnedUtf16(allocator, slice) orelse return 6;
        out_data.* = units.ptr;
        out_len.* = units.len;
        return 0;
    }
    const op = switch (resolveLocalOperandUtf8Pinned(frame, local_val)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, op);

    const is_str = op.is_str or ActiveEngine.isString(frame.ctx, op.val);
    var op_exec: ?OpExecution = if (!is_str) switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    } else null;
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
        return 4;
    }
    return switch (result) {
        .ok => |units| blk: {
            out_data.* = units.ptr;
            out_len.* = units.len;
            break :blk 0;
        },
        .exception => |exc| blk: {
            out_exception.* = captureProtectedBackendResult(frame, exc) orelse break :blk 6;
            break :blk 1;
        },
        .out_of_memory => 6,
        .invalid_argument => 2,
    };
}

pub fn localGet(scope: u64, object_local: u64, key: []const u8, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(key) or !noEmbeddedNul(key)) return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        if (api_backend.consumeKeyFault()) return 6;
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        const js_str = common.jsStringFromSlice(key) orelse return 6;
        defer m.jsc.JSStringRelease(js_str);
        var op_exec = switch (OpExecution.begin(frame, out_exception)) {
            .ok => |v| v,
            .err => |st| return st,
        };
        defer op_exec.abortEarly();
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else switch (jscCoerceObject(frame, &op_exec, obj_op.val, out_exception)) {
            .ok => |obj| obj,
            .status => |st| return st,
        };
        const val = m.jsc.JSObjectGetProperty(ctx_ref, target, js_str, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        if (val == null) return 6;
        out_value.* = captureOwnedBackendResult(frame, val) orelse return 6;
        return 0;
    }
    var key_scratch = LocalKeyScratch.init(frame.allocator, key) orelse return 6;
    defer key_scratch.deinit(frame.allocator);
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();
    return finishBackendResult(frame, &op_exec, api_backend.get(frame.ctx, obj_op.val, key_scratch.slice()), out_value, out_exception);
}

pub fn localSet(scope: u64, object_local: u64, key: []const u8, value_local: u64, out_exception: *u64) c_int {
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(key) or !noEmbeddedNul(key)) return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);
    var val_op = switch (resolveLocalOperandPinned(frame, value_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, val_op);
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        if (api_backend.consumeKeyFault()) return 6;
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        const js_str = common.jsStringFromSlice(key) orelse return 6;
        defer m.jsc.JSStringRelease(js_str);
        var op_exec = switch (OpExecution.begin(frame, out_exception)) {
            .ok => |v| v,
            .err => |st| return st,
        };
        defer op_exec.abortEarly();
        var exc: m.jsc.JSValueRef = null;
        const target: m.jsc.JSObjectRef = if (obj_op.is_obj)
            @ptrCast(@constCast(obj_op.val))
        else switch (jscCoerceObject(frame, &op_exec, obj_op.val, out_exception)) {
            .ok => |obj| obj,
            .status => |st| return st,
        };
        m.jsc.JSObjectSetProperty(ctx_ref, target, js_str, val_op.val, 0, &exc);
        if (exc != null) op_exec.noteException();
        if (!op_exec.finishOkOrTeardown()) return 4;
        if (exc != null) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
            return 1;
        }
        return 0;
    }
    var key_scratch = LocalKeyScratch.init(frame.allocator, key) orelse return 6;
    defer key_scratch.deinit(frame.allocator);
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();
    const consumed_val = if (val_op.needs_free) val_op.val else ActiveEngine.dupValue(frame.ctx, val_op.val);
    val_op.needs_free = false;
    var dummy: u64 = 0;
    const rc = finishBackendResult(frame, &op_exec, api_backend.set(frame.ctx, obj_op.val, key_scratch.slice(), consumed_val), &dummy, out_exception);
    return rc;
}

pub fn localHas(scope: u64, object_local: u64, key: []const u8, out_has: *bool, out_exception: *u64) c_int {
    out_has.* = false;
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(key) or !noEmbeddedNul(key)) return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);
    var key_scratch = LocalKeyScratch.init(frame.allocator, key) orelse return 6;
    defer key_scratch.deinit(frame.allocator);
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();
    return finishBackendBool(frame, &op_exec, api_backend.has(frame.ctx, obj_op.val, key_scratch.slice()), out_has, out_exception);
}

pub fn localDelete(scope: u64, object_local: u64, key: []const u8, out_deleted: *bool, out_exception: *u64) c_int {
    out_deleted.* = false;
    out_exception.* = 0;
    if (!std.unicode.utf8ValidateSlice(key) or !noEmbeddedNul(key)) return 2;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);
    var key_scratch = LocalKeyScratch.init(frame.allocator, key) orelse return 6;
    defer key_scratch.deinit(frame.allocator);
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();
    return finishBackendBool(frame, &op_exec, api_backend.delete(frame.ctx, obj_op.val, key_scratch.slice()), out_deleted, out_exception);
}

pub fn localDeleteKey(scope: u64, object_local: u64, key_handle: u64, out_deleted: *bool, out_exception: *u64) c_int {
    out_deleted.* = false;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const key_table = property_keys.tableFromOpaque(frame.inst.property_keys) orelse return 5;
    const key_pin = property_keys.pinInTable(key_table, key_handle) orelse return 5;
    defer key_pin.unpin(frame.ctx);
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();
    return finishBackendBool(frame, &op_exec, api_backend.deleteKey(frame.ctx, obj_op.val, key_pin.backend_key), out_deleted, out_exception);
}

pub fn localKeys(scope: u64, object_local: u64, out_array: *u64, out_exception: *u64) c_int {
    out_array.* = 0;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const obj_op = switch (resolveLocalOperandPinned(frame, object_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, obj_op);
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();
    return finishBackendResult(frame, &op_exec, api_backend.keys(frame.ctx, obj_op.val), out_array, out_exception);
}

pub fn localInstanceOf(scope: u64, value_local: u64, ctor_local: u64, out_result: *bool, out_exception: *u64) c_int {
    out_result.* = false;
    out_exception.* = 0;
    const frame = findActiveScope(scope) orelse return 5;
    const status = checkScopeOperational(frame, true);
    if (status != 0) return status;
    const val_op = switch (resolveLocalOperandPinned(frame, value_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, val_op);
    const ctor_op = switch (resolveLocalOperandPinned(frame, ctor_local)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    defer freeOperand(frame.ctx, ctor_op);
    var op_exec = switch (OpExecution.begin(frame, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();
    return finishBackendBool(frame, &op_exec, api_backend.instanceOf(frame.ctx, val_op.val, ctor_op.val), out_result, out_exception);
}

pub const BatchOp = extern struct {
    opcode: u8 = 0,
    argc: u8 = 0,
    reg_mask: u8 = 0,
    flags: u8 = 0,
    aux: u32 = 0,
    dst_reg: u16 = DISCARD_REG,
    out_slot: u16 = 0,
    _pad: u32 = 0,
    key: u64 = 0,
    target: u64 = 0,
    this_or_val: u64 = 0,
    args: [4]u64 = .{ 0, 0, 0, 0 },

    pub const DISCARD_REG: u16 = 0xFFFF;
    pub const OP_NOP: u8 = 0;
    pub const OP_NEW_OBJECT: u8 = 1;
    pub const OP_NEW_ARRAY: u8 = 2;
    pub const OP_GET_KEY: u8 = 3;
    pub const OP_SET_KEY: u8 = 4;
    pub const OP_GET_INDEX: u8 = 5;
    pub const OP_SET_INDEX: u8 = 6;
    pub const OP_CALL: u8 = 7;
    pub const OP_CALL_KEY: u8 = 8;

    pub const REG_TARGET: u8 = 1 << 0;
    pub const REG_THIS: u8 = 1 << 1;
    pub const REG_ARG0: u8 = 1 << 2;
    pub const REG_ARG1: u8 = 1 << 3;
    pub const REG_ARG2: u8 = 1 << 4;
    pub const REG_ARG3: u8 = 1 << 5;

    pub const FLAG_OUT_LOCAL: u8 = 1 << 0;
    pub const FLAG_SLOPPY_THIS: u8 = 1 << 1;

    comptime {
        if (@sizeOf(BatchOp) != 72) @compileError("BatchOp must match jsbay_batch_op_t (72 bytes)");
    }
};

const BATCH_REG_LIVE: u8 = 1 << 0;
const BATCH_REG_OWNED: u8 = 1 << 1;
const BATCH_REG_IS_OBJ: u8 = 1 << 2;
const BATCH_REG_IS_STR: u8 = 1 << 3;
const INLINE_BATCH_REGS: usize = 32;

const BatchReg = struct {
    val: ActiveEngine.Value = undefined,
    flags: u8 = 0,
};

noinline fn freeBatchRegsSlow(ctx: ActiveEngine.Context, regs: []BatchReg) void {
    for (regs) |*r| {
        if ((r.flags & BATCH_REG_OWNED) != 0) ActiveEngine.freeValue(ctx, r.val);
        r.flags = 0;
    }
}

noinline fn boxBatchRawToLocal(frame: *LocalFrame, regs: []const BatchReg, dst_reg: u16, fallback_raw: ActiveEngine.Value, fallback_is_owned: bool) ?u64 {
    if (dst_reg != BatchOp.DISCARD_REG) {
        const reg = regs[dst_reg];
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            return boxQjsValue(frame, reg.val, false);
        }
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            return boxJscValue(frame, reg.val);
        }
        return null;
    }
    if (fallback_is_owned) {
        return captureProtectedBackendResult(frame, fallback_raw);
    }
    return captureOwnedBackendResult(frame, fallback_raw);
}

inline fn storeRawIntoBatchReg(frame: *LocalFrame, reg: *BatchReg, raw: ActiveEngine.Value, already_owned: bool, comptime known_obj: bool, out_consumed_own: *bool) bool {
    out_consumed_own.* = false;
    var next_flags: u8 = BATCH_REG_LIVE;
    var stored = raw;
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        if (comptime known_obj) {
            next_flags |= BATCH_REG_OWNED | BATCH_REG_IS_OBJ;
        } else if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            switch (raw.tag) {
                m.qjs.JS_TAG_UNDEFINED, m.qjs.JS_TAG_NULL, m.qjs.JS_TAG_BOOL, m.qjs.JS_TAG_INT, m.qjs.JS_TAG_FLOAT64 => {},
                m.qjs.JS_TAG_STRING => next_flags |= BATCH_REG_OWNED | BATCH_REG_IS_STR,
                m.qjs.JS_TAG_OBJECT => next_flags |= BATCH_REG_OWNED | BATCH_REG_IS_OBJ,
                else => next_flags |= BATCH_REG_OWNED,
            }
        } else {
            next_flags |= BATCH_REG_OWNED;
        }
        out_consumed_own.* = (next_flags & BATCH_REG_OWNED) != 0;
    } else if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const jsc_val = @import("../backend/jsc/value.zig");
        const common = @import("../backend/jsc/common.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        if (comptime known_obj) {
            if (!already_owned) m.jsc.JSValueProtect(ctx_ref, raw);
            out_consumed_own.* = already_owned;
            next_flags |= BATCH_REG_OWNED | BATCH_REG_IS_OBJ;
        } else if (raw != null and !common.isSentinel(raw)) {
            const is_prim = (comptime @sizeOf(usize) == 8) and jsc_val.hasVerifiedNanBox() and jsc_val.decodeVerifiedPrimitive(raw) != null;
            if (!is_prim) {
                switch (m.jsc.JSValueGetType(ctx_ref, raw)) {
                    m.jsc.kJSTypeUndefined, m.jsc.kJSTypeNull, m.jsc.kJSTypeBoolean, m.jsc.kJSTypeNumber => {},
                    m.jsc.kJSTypeString => {
                        if (!already_owned) m.jsc.JSValueProtect(ctx_ref, raw);
                        out_consumed_own.* = already_owned;
                        next_flags |= BATCH_REG_OWNED | BATCH_REG_IS_STR;
                    },
                    m.jsc.kJSTypeObject => {
                        if (!already_owned) m.jsc.JSValueProtect(ctx_ref, raw);
                        out_consumed_own.* = already_owned;
                        next_flags |= BATCH_REG_OWNED | BATCH_REG_IS_OBJ;
                    },
                    else => {
                        if (!already_owned) m.jsc.JSValueProtect(ctx_ref, raw);
                        out_consumed_own.* = already_owned;
                        next_flags |= BATCH_REG_OWNED;
                    },
                }
            } else if (already_owned) {
                ActiveEngine.freeValue(frame.ctx, raw);
                out_consumed_own.* = true;
            }
        }
    }
    if ((reg.flags & BATCH_REG_OWNED) != 0) ActiveEngine.freeValue(frame.ctx, reg.val);
    reg.* = .{ .val = stored, .flags = next_flags };
    _ = &stored;
    return true;
}

inline fn finishBatchProducedValueWithKind(
    frame: *LocalFrame,
    regs: []BatchReg,
    regs_written: *bool,
    op: *const BatchOp,
    out_locals_slice: []u64,
    raw: ActiveEngine.Value,
    already_owned: bool,
    comptime known_obj: bool,
) c_int {
    const wants_out = (op.flags & BatchOp.FLAG_OUT_LOCAL) != 0;
    if (op.dst_reg != BatchOp.DISCARD_REG) {
        regs_written.* = true;
        var consumed_own = false;
        _ = storeRawIntoBatchReg(frame, &regs[op.dst_reg], raw, already_owned, known_obj, &consumed_own);
        if (already_owned and !consumed_own) ActiveEngine.freeValue(frame.ctx, raw);
        if (wants_out) {
            out_locals_slice[op.out_slot] = boxBatchRawToLocal(frame, regs, op.dst_reg, raw, false) orelse return 6;
        }
        return 0;
    }
    if (wants_out) {
        out_locals_slice[op.out_slot] = (if (already_owned) captureProtectedBackendResult(frame, raw) else captureOwnedBackendResult(frame, raw)) orelse return 6;
        return 0;
    }
    if (already_owned or comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        ActiveEngine.freeValue(frame.ctx, raw);
    }
    return 0;
}

inline fn finishBatchProducedValue(
    frame: *LocalFrame,
    regs: []BatchReg,
    regs_written: *bool,
    op: *const BatchOp,
    out_locals_slice: []u64,
    raw: ActiveEngine.Value,
    already_owned: bool,
) c_int {
    return finishBatchProducedValueWithKind(frame, regs, regs_written, op, out_locals_slice, raw, already_owned, false);
}

const LastBatchKey = struct {
    const CAP = 4;
    const Entry = struct {
        id: u64 = 0,
        pin: property_keys.KeyPin = undefined,
        active: bool = false,
    };
    entries: [CAP]Entry = @splat(.{}),
    next_evict: u8 = 0,

    inline fn resolve(self: *LastBatchKey, kt: *property_keys.KeyTable, ctx: ActiveEngine.Context, key_id: u64) ?property_keys.BackendKey {
        inline for (0..CAP) |idx| {
            if (self.entries[idx].active and self.entries[idx].id == key_id) {
                return self.entries[idx].pin.backend_key;
            }
        }
        return self.resolveMiss(kt, ctx, key_id);
    }

    noinline fn resolveMiss(self: *LastBatchKey, kt: *property_keys.KeyTable, ctx: ActiveEngine.Context, key_id: u64) ?property_keys.BackendKey {
        const pinned = property_keys.pinInTable(kt, key_id) orelse return null;
        inline for (0..CAP) |idx| {
            if (!self.entries[idx].active) {
                self.entries[idx] = .{ .id = key_id, .pin = pinned, .active = true };
                return pinned.backend_key;
            }
        }
        const slot = self.next_evict;
        self.next_evict = (slot + 1) & (CAP - 1);
        if (self.entries[slot].active) self.entries[slot].pin.unpin(ctx);
        self.entries[slot] = .{ .id = key_id, .pin = pinned, .active = true };
        return pinned.backend_key;
    }

    inline fn release(self: *LastBatchKey, ctx: ActiveEngine.Context) void {
        inline for (0..CAP) |idx| {
            if (self.entries[idx].active) {
                self.entries[idx].pin.unpin(ctx);
                self.entries[idx].active = false;
            }
        }
        self.next_evict = 0;
    }
};

inline fn resolveBatchFast(
    frame: *LocalFrame,
    regs: []const BatchReg,
    is_reg: bool,
    raw_operand: u64,
    out_val: *ActiveEngine.Value,
    out_is_obj: *bool,
    out_needs_free: *bool,
) c_int {
    out_needs_free.* = false;
    if (is_reg) {
        if (raw_operand >= regs.len) return 2;
        const idx: usize = @intCast(raw_operand);
        const r = regs[idx];
        if ((r.flags & BATCH_REG_LIVE) == 0) return 2;
        out_val.* = r.val;
        out_is_obj.* = (r.flags & BATCH_REG_IS_OBJ) != 0;
        return 0;
    }
    if (decodeLocalSlot(raw_operand) == null) {
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            if (comptime @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
                const hv = HyperValue{ .raw = raw_operand };
                if (hv.isInt32()) {
                    out_val.* = qjsMkValInt32(m.qjs.JS_TAG_INT, hv.asInt32());
                    out_is_obj.* = false;
                    return 0;
                }
                if (hv.isDouble()) {
                    out_val.* = .{ .u = .{ .float64 = hv.asFloat() }, .tag = m.qjs.JS_TAG_FLOAT64 };
                    out_is_obj.* = false;
                    return 0;
                }
                if (hv.isUndefined()) {
                    out_val.* = m.c_api.JS_UNDEFINED;
                    out_is_obj.* = false;
                    return 0;
                }
                if (hv.isNull()) {
                    out_val.* = m.c_api.JS_NULL;
                    out_is_obj.* = false;
                    return 0;
                }
                if (hv.isBool()) {
                    out_val.* = qjsMkValInt32(m.qjs.JS_TAG_BOOL, @intFromBool(hv.asBool()));
                    out_is_obj.* = false;
                    return 0;
                }
            }
        } else if (comptime backend.isJscApiBackend(backend.active_backend) and @sizeOf(usize) == 8) {
            const jsc_val = @import("../backend/jsc/value.zig");
            if (jsc_val.hasVerifiedNanBox()) {
                const hv = HyperValue{ .raw = raw_operand };
                if (hv.isInt32()) {
                    out_val.* = jsc_val.nanBoxInt32(hv.asInt32());
                    out_is_obj.* = false;
                    return 0;
                }
                if (hv.isDouble()) {
                    out_val.* = jsc_val.nanBoxDouble(hv.asFloat());
                    out_is_obj.* = false;
                    return 0;
                }
                if (hv.isUndefined()) {
                    out_val.* = jsc_val.NANBOX_UNDEFINED;
                    out_is_obj.* = false;
                    return 0;
                }
                if (hv.isNull()) {
                    out_val.* = jsc_val.NANBOX_NULL;
                    out_is_obj.* = false;
                    return 0;
                }
                if (hv.isBool()) {
                    out_val.* = if (hv.asBool()) jsc_val.NANBOX_TRUE else jsc_val.NANBOX_FALSE;
                    out_is_obj.* = false;
                    return 0;
                }
            }
        }
    }
    const resolved = switch (resolveLocalOperandImpl(frame, raw_operand, false, false)) {
        .ok => |v| v,
        .stale => return 5,
        .oom => return 6,
    };
    out_val.* = resolved.val;
    out_is_obj.* = resolved.is_obj;
    out_needs_free.* = resolved.needs_free;
    return 0;
}

noinline fn finishBatchOpFailure(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    caught_exc: ?ActiveEngine.Value,
    extra_raw: ?ActiveEngine.Value,
    out_exception: *u64,
) c_int {
    if (caught_exc != null) op_exec.noteException();
    if (!op_exec.finishOkOrTeardown()) {
        if (caught_exc) |exc| ActiveEngine.freeValue(frame.ctx, exc) else if (extra_raw) |raw| ActiveEngine.freeValue(frame.ctx, raw);
        return 4;
    }
    if (caught_exc) |exc| {
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
        } else {
            out_exception.* = captureOwnedBackendResult(frame, exc) orelse return 6;
        }
        return 1;
    }
    return 0;
}

pub fn localExecBatch(
    scope: u64,
    ops_ptr: ?[*]const BatchOp,
    count: usize,
    out_locals_ptr: ?[*]u64,
    out_locals_len: usize,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    out_exception.* = 0;
    if (out_completed) |c| c.* = 0;
    if (out_locals_ptr == null and out_locals_len != 0) return 2;
    if (count == 0) return 0;
    const raw_ops = ops_ptr orelse return 2;
    const frame = findActiveScope(scope) orelse return 5;
    var op_flags: u32 = 0;
    const status = checkScopeOperationalWithFlags(frame, &op_flags);
    if (status != 0) return status;
    var empty_locals = [_]u64{};
    const out_locals: []u64 = if (out_locals_ptr) |p| p[0..out_locals_len] else &empty_locals;
    return localExecBatchWithFrame(frame, op_flags, raw_ops[0..count], out_locals, out_completed, out_exception);
}

fn localExecBatchWithFrame(
    frame: *LocalFrame,
    op_flags: u32,
    ops: []const BatchOp,
    out_locals: []u64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    out_exception.* = 0;
    if (out_completed) |c| c.* = 0;
    if (ops.len == 0) return 0;

    var uses_regs = ops.len <= INLINE_BATCH_REGS;
    if (!uses_regs) {
        for (ops) |op| {
            if (op.reg_mask != 0 or op.dst_reg != BatchOp.DISCARD_REG) {
                uses_regs = true;
                break;
            }
        }
    }
    var regs_written = false;
    var empty_regs = [_]BatchReg{};
    var stack_regs: [INLINE_BATCH_REGS]BatchReg = undefined;
    var heap_regs: ?[]BatchReg = null;
    const regs: []BatchReg = if (!uses_regs)
        &empty_regs
    else if (ops.len <= INLINE_BATCH_REGS) blk: {
        for (stack_regs[0..ops.len]) |*r| r.flags = 0;
        break :blk stack_regs[0..ops.len];
    } else blk: {
        const buf = frame.allocator.alloc(BatchReg, ops.len) catch return 6;
        for (buf) |*r| r.flags = 0;
        heap_regs = buf;
        break :blk buf;
    };
    defer {
        if (regs_written) freeBatchRegsSlow(frame.ctx, regs);
        if (heap_regs) |buf| frame.allocator.free(buf);
    }

    var op_exec = switch (OpExecution.beginWithFlags(frame, op_flags, out_exception)) {
        .ok => |v| v,
        .err => |st| return st,
    };
    defer op_exec.abortEarly();

    const prev_batch_pinned = frame.pinned_ceil;
    if (frame.pinned_ceil < frame.cursor) frame.pinned_ceil = frame.cursor;
    defer frame.pinned_ceil = @min(prev_batch_pinned, frame.cursor);

    var last_key = LastBatchKey{};
    defer last_key.release(frame.ctx);

    const key_table = property_keys.tableFromOpaque(frame.inst.property_keys);
    var idx: usize = 0;
    while (idx < ops.len) : (idx += 1) {
        const op: *const BatchOp = &ops[idx];
        if (idx > 0 and op.opcode >= BatchOp.OP_GET_KEY) {
            const cur_flags = frame.inst.op_flags.load(.acquire);
            if (frame.reclaiming or (cur_flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0 or frame.inst.generation != frame.engine_generation) {
                if (out_completed) |c| c.* = idx;
                return 4;
            }
            if (frame.in_turn) {
                const ts = frame.turn_state orelse {
                    if (out_completed) |c| c.* = idx;
                    return 4;
                };
                if (ts.terminated) {
                    if (out_completed) |c| c.* = idx;
                    return OpExecution.beginTurnTerminatedSlow(frame, ts, out_exception);
                }
                if ((cur_flags & instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
                    if (ts.control_state) |ctrl| {
                        if (runtime_control.shouldAbortFast(ctrl)) {
                            if (out_completed) |c| c.* = idx;
                            return OpExecution.beginTurnAbortedSlow(frame, ts, out_exception);
                        }
                    }
                }
            }
        }
        const allowed_flags: u8 = if (op.opcode == BatchOp.OP_CALL) (BatchOp.FLAG_OUT_LOCAL | BatchOp.FLAG_SLOPPY_THIS) else BatchOp.FLAG_OUT_LOCAL;
        if ((op.flags & ~allowed_flags) != 0) {
            if (out_completed) |c| c.* = idx;
            return 2;
        }
        if (op.dst_reg != BatchOp.DISCARD_REG and op.dst_reg >= regs.len) {
            if (out_completed) |c| c.* = idx;
            return 2;
        }
        if ((op.flags & BatchOp.FLAG_OUT_LOCAL) != 0 and op.out_slot >= out_locals.len) {
            if (out_completed) |c| c.* = idx;
            return 2;
        }

        const step_rc = execSingleBatchOp(frame, &op_exec, regs, &regs_written, op, out_locals, key_table, &last_key, out_exception);
        if (step_rc != 0) {
            if (out_completed) |c| c.* = idx;
            return step_rc;
        }
    }

    if (!op_exec.finishOkOrTeardown()) {
        if (out_completed) |c| c.* = ops.len;
        return 4;
    }
    if (out_completed) |c| c.* = ops.len;
    return 0;
}

inline fn execSingleBatchOp(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    regs: []BatchReg,
    regs_written: *bool,
    op: *const BatchOp,
    out_locals: []u64,
    key_table: ?*property_keys.KeyTable,
    last_key: *LastBatchKey,
    out_exception: *u64,
) c_int {
    switch (op.opcode) {
        BatchOp.OP_NOP => {
            if ((op.flags & BatchOp.FLAG_OUT_LOCAL) != 0) return 2;
            return 0;
        },
        BatchOp.OP_NEW_OBJECT => {
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                return switch (api_backend.newObject(frame.ctx)) {
                    .ok => |v| finishBatchProducedValueWithKind(frame, regs, regs_written, op, out_locals, v, false, true),
                    .exception => |e| finishBatchOpFailure(frame, op_exec, e, null, out_exception),
                    .out_of_memory => 6,
                };
            }
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                if (api_backend.consumeConstructorFault()) return 6;
                const m = @import("../backend/jsc.zig");
                const obj = m.jsc.JSObjectMake(@ptrCast(frame.ctx), null, null) orelse return 6;
                return finishBatchProducedValueWithKind(frame, regs, regs_written, op, out_locals, obj, false, true);
            }
            return 7;
        },
        BatchOp.OP_NEW_ARRAY => {
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                return switch (api_backend.newArray(frame.ctx, 0)) {
                    .ok => |v| finishBatchProducedValueWithKind(frame, regs, regs_written, op, out_locals, v, false, true),
                    .exception => |e| finishBatchOpFailure(frame, op_exec, e, null, out_exception),
                    .out_of_memory => 6,
                };
            }
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                if (api_backend.consumeConstructorFault()) return 6;
                const m = @import("../backend/jsc.zig");
                var exc: m.jsc.JSValueRef = null;
                const arr = m.jsc.JSObjectMakeArray(@ptrCast(frame.ctx), 0, null, &exc) orelse return 6;
                if (exc != null) return finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
                return finishBatchProducedValueWithKind(frame, regs, regs_written, op, out_locals, arr, false, true);
            }
            return 7;
        },
        BatchOp.OP_GET_KEY => {
            const kt = key_table orelse return 5;
            const backend_key = last_key.resolve(kt, frame.ctx, op.key) orelse return 5;
            var obj_val: ActiveEngine.Value = undefined;
            var obj_is_obj = false;
            var obj_free = false;
            const rc = resolveBatchFast(frame, regs, (op.reg_mask & BatchOp.REG_TARGET) != 0, op.target, &obj_val, &obj_is_obj, &obj_free);
            if (rc != 0) return rc;
            defer if (obj_free) ActiveEngine.freeValue(frame.ctx, obj_val);
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                const m = backend.ActiveEngineModule;
                const raw = m.qjs.JS_GetProperty(frame.ctx, obj_val, @intCast(backend_key.atom));
                if (m.c_api.jsIsException(raw)) {
                    return finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
                }
                return finishBatchProducedValue(frame, regs, regs_written, op, out_locals, raw, false);
            }
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                const m = @import("../backend/jsc.zig");
                const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
                var exc: m.jsc.JSValueRef = null;
                const target: m.jsc.JSObjectRef = if (obj_is_obj)
                    @ptrCast(@constCast(obj_val))
                else switch (jscCoerceObject(frame, op_exec, obj_val, out_exception)) {
                    .ok => |obj| obj,
                    .status => |st| return st,
                };
                const js_str: m.jsc.JSStringRef = @ptrFromInt(backend_key.jsc_str);
                const val = m.jsc.JSObjectGetProperty(ctx_ref, target, js_str, &exc);
                if (exc != null) return finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
                if (val == null) return 6;
                return finishBatchProducedValue(frame, regs, regs_written, op, out_locals, val, false);
            }
            return 7;
        },
        BatchOp.OP_SET_KEY => {
            if ((op.flags & BatchOp.FLAG_OUT_LOCAL) != 0) return 2;
            const kt = key_table orelse return 5;
            const backend_key = last_key.resolve(kt, frame.ctx, op.key) orelse return 5;
            var obj_val: ActiveEngine.Value = undefined;
            var obj_is_obj = false;
            var obj_free = false;
            var rc = resolveBatchFast(frame, regs, (op.reg_mask & BatchOp.REG_TARGET) != 0, op.target, &obj_val, &obj_is_obj, &obj_free);
            if (rc != 0) return rc;
            defer if (obj_free) ActiveEngine.freeValue(frame.ctx, obj_val);
            var prop_val: ActiveEngine.Value = undefined;
            var prop_is_obj = false;
            var prop_free = false;
            rc = resolveBatchFast(frame, regs, (op.reg_mask & BatchOp.REG_THIS) != 0, op.this_or_val, &prop_val, &prop_is_obj, &prop_free);
            if (rc != 0) return rc;
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                const m = backend.ActiveEngineModule;
                const consumed_val = if (prop_free) prop_val else ActiveEngine.dupValue(frame.ctx, prop_val);
                const set_rc = m.qjs.JS_SetProperty(frame.ctx, obj_val, @intCast(backend_key.atom), consumed_val);
                if (set_rc < 0) return finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), null, out_exception);
                return 0;
            }
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                defer if (prop_free) ActiveEngine.freeValue(frame.ctx, prop_val);
                const m = @import("../backend/jsc.zig");
                const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
                var exc: m.jsc.JSValueRef = null;
                const target: m.jsc.JSObjectRef = if (obj_is_obj)
                    @ptrCast(@constCast(obj_val))
                else switch (jscCoerceObject(frame, op_exec, obj_val, out_exception)) {
                    .ok => |obj| obj,
                    .status => |st| return st,
                };
                const js_str: m.jsc.JSStringRef = @ptrFromInt(backend_key.jsc_str);
                m.jsc.JSObjectSetProperty(ctx_ref, target, js_str, prop_val, 0, &exc);
                if (exc != null) return finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
                return 0;
            }
            if (prop_free) ActiveEngine.freeValue(frame.ctx, prop_val);
            return 7;
        },
        BatchOp.OP_GET_INDEX => {
            var obj_val: ActiveEngine.Value = undefined;
            var obj_is_obj = false;
            var obj_free = false;
            const rc = resolveBatchFast(frame, regs, (op.reg_mask & BatchOp.REG_TARGET) != 0, op.target, &obj_val, &obj_is_obj, &obj_free);
            if (rc != 0) return rc;
            defer if (obj_free) ActiveEngine.freeValue(frame.ctx, obj_val);
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                const m = backend.ActiveEngineModule;
                const raw = m.qjs.JS_GetPropertyUint32(frame.ctx, obj_val, op.aux);
                if (m.c_api.jsIsException(raw)) {
                    return finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
                }
                return finishBatchProducedValue(frame, regs, regs_written, op, out_locals, raw, false);
            }
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                const m = @import("../backend/jsc.zig");
                const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
                var exc: m.jsc.JSValueRef = null;
                const target: m.jsc.JSObjectRef = if (obj_is_obj)
                    @ptrCast(@constCast(obj_val))
                else switch (jscCoerceObject(frame, op_exec, obj_val, out_exception)) {
                    .ok => |obj| obj,
                    .status => |st| return st,
                };
                const val = m.jsc.JSObjectGetPropertyAtIndex(ctx_ref, target, op.aux, &exc);
                if (exc != null) return finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
                if (val == null) return 6;
                return finishBatchProducedValue(frame, regs, regs_written, op, out_locals, val, false);
            }
            return 7;
        },
        BatchOp.OP_SET_INDEX => {
            if ((op.flags & BatchOp.FLAG_OUT_LOCAL) != 0) return 2;
            var obj_val: ActiveEngine.Value = undefined;
            var obj_is_obj = false;
            var obj_free = false;
            var rc = resolveBatchFast(frame, regs, (op.reg_mask & BatchOp.REG_TARGET) != 0, op.target, &obj_val, &obj_is_obj, &obj_free);
            if (rc != 0) return rc;
            defer if (obj_free) ActiveEngine.freeValue(frame.ctx, obj_val);
            var prop_val: ActiveEngine.Value = undefined;
            var prop_is_obj = false;
            var prop_free = false;
            rc = resolveBatchFast(frame, regs, (op.reg_mask & BatchOp.REG_THIS) != 0, op.this_or_val, &prop_val, &prop_is_obj, &prop_free);
            if (rc != 0) return rc;
            if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                const m = backend.ActiveEngineModule;
                const consumed_val = if (prop_free) prop_val else ActiveEngine.dupValue(frame.ctx, prop_val);
                const set_rc = m.qjs.JS_SetPropertyUint32(frame.ctx, obj_val, op.aux, consumed_val);
                if (set_rc < 0) return finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), null, out_exception);
                return 0;
            }
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                defer if (prop_free) ActiveEngine.freeValue(frame.ctx, prop_val);
                const m = @import("../backend/jsc.zig");
                const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
                var exc: m.jsc.JSValueRef = null;
                const target: m.jsc.JSObjectRef = if (obj_is_obj)
                    @ptrCast(@constCast(obj_val))
                else switch (jscCoerceObject(frame, op_exec, obj_val, out_exception)) {
                    .ok => |obj| obj,
                    .status => |st| return st,
                };
                m.jsc.JSObjectSetPropertyAtIndex(ctx_ref, target, op.aux, prop_val, &exc);
                if (exc != null) return finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
                return 0;
            }
            if (prop_free) ActiveEngine.freeValue(frame.ctx, prop_val);
            return 7;
        },
        BatchOp.OP_CALL, BatchOp.OP_CALL_KEY => {
            return execBatchCallOp(frame, op_exec, regs, regs_written, op, out_locals, key_table, last_key, out_exception);
        },
        else => return 2,
    }
}

noinline fn execBatchCallOp(
    frame: *LocalFrame,
    op_exec: *OpExecution,
    regs: []BatchReg,
    regs_written: *bool,
    op: *const BatchOp,
    out_locals: []u64,
    key_table: ?*property_keys.KeyTable,
    last_key: *LastBatchKey,
    out_exception: *u64,
) c_int {
    if (op.argc > 4) return 2;
    const argc: usize = op.argc;
    var arg_vals: [4]ActiveEngine.Value = undefined;
    var free_mask: u8 = 0;
    defer if (free_mask != 0) {
        var fi: usize = 0;
        while (fi < argc) : (fi += 1) {
            if ((free_mask & (@as(u8, 1) << @intCast(fi))) != 0) ActiveEngine.freeValue(frame.ctx, arg_vals[fi]);
        }
    };
    var arg_i: usize = 0;
    while (arg_i < argc) : (arg_i += 1) {
        var a_is_obj = false;
        var a_free = false;
        const bit: u8 = @as(u8, 1) << @intCast(2 + arg_i);
        const rc = resolveBatchFast(frame, regs, (op.reg_mask & bit) != 0, op.args[arg_i], &arg_vals[arg_i], &a_is_obj, &a_free);
        if (rc != 0) return rc;
        if (a_free) free_mask |= @as(u8, 1) << @intCast(arg_i);
    }

    if (op.opcode == BatchOp.OP_CALL_KEY) {
        const kt = key_table orelse return 5;
        const backend_key = last_key.resolve(kt, frame.ctx, op.key) orelse return 5;
        var obj_val: ActiveEngine.Value = undefined;
        var obj_is_obj = false;
        var obj_free = false;
        const rc = resolveBatchFast(frame, regs, (op.reg_mask & BatchOp.REG_TARGET) != 0, op.target, &obj_val, &obj_is_obj, &obj_free);
        if (rc != 0) return rc;
        defer if (obj_free) ActiveEngine.freeValue(frame.ctx, obj_val);
        if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
            const m = backend.ActiveEngineModule;
            const fn_val = m.qjs.JS_GetProperty(frame.ctx, obj_val, @intCast(backend_key.atom));
            if (m.c_api.jsIsException(fn_val)) return finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), fn_val, out_exception);
            defer m.c_api.jsbay_qjs_JS_FreeValue(frame.ctx, fn_val);
            const argv_ptr: [*c]m.qjs.JSValue = if (argc == 0) null else @ptrCast(@constCast(&arg_vals));
            const raw = m.qjs.JS_Call(frame.ctx, fn_val, obj_val, @intCast(argc), argv_ptr);
            if (m.c_api.jsIsException(raw)) return finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
            return finishBatchProducedValue(frame, regs, regs_written, op, out_locals, raw, false);
        }
        if (comptime backend.isJscApiBackend(backend.active_backend)) {
            const m = @import("../backend/jsc.zig");
            const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
            var exc: m.jsc.JSValueRef = null;
            const target_obj: m.jsc.JSObjectRef = if (obj_is_obj)
                @ptrCast(@constCast(obj_val))
            else switch (jscCoerceObject(frame, op_exec, obj_val, out_exception)) {
                .ok => |obj| obj,
                .status => |st| return st,
            };
            const js_str: m.jsc.JSStringRef = @ptrFromInt(backend_key.jsc_str);
            const fn_val = m.jsc.JSObjectGetProperty(ctx_ref, target_obj, js_str, &exc);
            if (exc != null) return finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
            if (fn_val == null or !m.jsc.JSValueIsObject(ctx_ref, fn_val)) {
                return finishTypeError(frame, op_exec, "value is not callable", out_exception);
            }
            const ret = m.jsc.JSObjectCallAsFunction(ctx_ref, @ptrCast(@constCast(fn_val)), target_obj, argc, if (argc == 0) null else &arg_vals, &exc);
            if (exc != null) return finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
            return finishBatchProducedValue(frame, regs, regs_written, op, out_locals, ret, false);
        }
        return 7;
    }

    var fn_val: ActiveEngine.Value = undefined;
    var fn_is_obj = false;
    var fn_free = false;
    var rc = resolveBatchFast(frame, regs, (op.reg_mask & BatchOp.REG_TARGET) != 0, op.target, &fn_val, &fn_is_obj, &fn_free);
    if (rc != 0) return rc;
    defer if (fn_free) ActiveEngine.freeValue(frame.ctx, fn_val);
    const this_is_reg = (op.reg_mask & BatchOp.REG_THIS) != 0;
    const this_is_undef = !this_is_reg and op.this_or_val == hyper_value.VAL_UNDEFINED.raw;
    var this_val: ActiveEngine.Value = undefined;
    var this_is_obj = false;
    var this_free = false;
    if (this_is_undef) {
        this_val = defaultUndefinedBackendValue(frame.ctx);
    } else {
        rc = resolveBatchFast(frame, regs, this_is_reg, op.this_or_val, &this_val, &this_is_obj, &this_free);
        if (rc != 0) return rc;
    }
    defer if (this_free) ActiveEngine.freeValue(frame.ctx, this_val);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const argv_ptr: [*c]m.qjs.JSValue = if (argc == 0) null else @ptrCast(@constCast(&arg_vals));
        const raw = m.qjs.JS_Call(frame.ctx, fn_val, this_val, @intCast(argc), argv_ptr);
        if (m.c_api.jsIsException(raw)) return finishBatchOpFailure(frame, op_exec, m.qjs.JS_GetException(frame.ctx), raw, out_exception);
        return finishBatchProducedValue(frame, regs, regs_written, op, out_locals, raw, false);
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(frame.ctx);
        if (!fn_is_obj and (fn_val == null or !m.jsc.JSValueIsObject(ctx_ref, fn_val))) {
            return finishTypeError(frame, op_exec, "value is not callable", out_exception);
        }
        const fn_obj: m.jsc.JSObjectRef = @ptrCast(@constCast(fn_val));
        const sloppy_this = (op.flags & BatchOp.FLAG_SLOPPY_THIS) != 0;
        var exc: m.jsc.JSValueRef = null;
        var ret: m.jsc.JSValueRef = null;
        if (sloppy_this and (this_is_undef or (!this_is_obj and (this_val == null or m.jsc.JSValueIsUndefined(ctx_ref, this_val))))) {
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, fn_obj, null, argc, if (argc == 0) null else &arg_vals, &exc);
        } else if (!this_is_undef and (this_is_obj or (this_val != null and m.jsc.JSValueIsObject(ctx_ref, this_val)))) {
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, fn_obj, @ptrCast(@constCast(this_val)), argc, if (argc == 0) null else &arg_vals, &exc);
        } else {
            const call_fn = frame.getJscCallFn() orelse return 6;
            var s_args: [5]m.jsc.JSValueRef = undefined;
            s_args[0] = this_val;
            for (arg_vals[0..argc], 0..) |a, ai| s_args[1 + ai] = a;
            ret = m.jsc.JSObjectCallAsFunction(ctx_ref, call_fn, fn_obj, 1 + argc, &s_args, &exc);
        }
        if (exc != null) return finishBatchOpFailure(frame, op_exec, exc, null, out_exception);
        return finishBatchProducedValue(frame, regs, regs_written, op, out_locals, ret, false);
    }
    return 7;
}

const LocalBatchOp = BatchOp;

pub const zig_scope = struct {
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

    pub const Local = u64;
    pub const Key = u64;
    pub const Persistent = u64;
    pub const BatchOp = LocalBatchOp;
    pub const undefined_local: Local = hyper_value.VAL_UNDEFINED.raw;
    pub const null_local: Local = hyper_value.VAL_NULL.raw;

    pub fn statusToError(status: c_int) ScopeError!void {
        return switch (status) {
            0 => {},
            1 => error.Exception,
            2 => error.InvalidArgument,
            3 => error.WrongThread,
            4 => error.InstanceNotFound,
            5 => error.StaleValue,
            6 => error.OutOfMemory,
            7 => error.Unsupported,
            8 => error.LoopFailed,
            else => error.InvalidArgument,
        };
    }

    pub const Scope = struct {
        frame: *LocalFrame,
        last_exception: Local = 0,

        pub inline fn handle(self: *const Scope) u64 {
            return self.frame.scope_id;
        }

        inline fn finishValueCall(self: *Scope, status: c_int, out_val: u64, exc: u64) ScopeError!Local {
            self.last_exception = exc;
            try statusToError(status);
            return out_val;
        }

        inline fn finishVoidCall(self: *Scope, status: c_int, exc: u64) ScopeError!void {
            self.last_exception = exc;
            return statusToError(status);
        }

        pub inline fn global(self: *Scope) ScopeError!Local {
            var out: u64 = 0;
            try statusToError(localGlobalWithFrame(self.frame, &out));
            return out;
        }

        pub inline fn newObject(self: *Scope) ScopeError!Local {
            var out: u64 = 0;
            try statusToError(localNewObjectWithFrame(self.frame, &out));
            return out;
        }

        pub inline fn newArray(self: *Scope) ScopeError!Local {
            var out: u64 = 0;
            try statusToError(localNewArrayWithFrame(self.frame, &out));
            return out;
        }

        pub inline fn newString(self: *Scope, input: []const u8) ScopeError!Local {
            var out: u64 = 0;
            try statusToError(localNewStringWithFrame(self.frame, input, &out));
            return out;
        }

        pub inline fn retain(self: *Scope, val: Local) ScopeError!Persistent {
            var out: u64 = 0;
            try statusToError(localRetainWithFrame(self.frame, val, &out));
            return out;
        }

        pub inline fn importValue(self: *Scope, val: Persistent) ScopeError!Local {
            var out: u64 = 0;
            try statusToError(localImportWithFrame(self.frame, val, &out));
            return out;
        }

        pub inline fn eval(self: *Scope, source: []const u8, filename: []const u8) ScopeError!Local {
            if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return error.InvalidArgument;
            try statusToError(checkScopeOperational(self.frame, true));
            var out: u64 = 0;
            var exc: u64 = 0;
            const rc = localEvaluateWithFrame(self.frame, source, filename, "", "", null, &out, &exc);
            return self.finishValueCall(rc, out, exc);
        }

        pub inline fn getKey(self: *Scope, obj: Local, key: Key) ScopeError!Local {
            var op_flags: u32 = 0;
            try statusToError(checkScopeOperationalWithFlags(self.frame, &op_flags));
            var out: u64 = 0;
            var exc: u64 = 0;
            return self.finishValueCall(localGetKeyWithFrame(self.frame, op_flags, obj, key, &out, &exc), out, exc);
        }

        pub inline fn setKey(self: *Scope, obj: Local, key: Key, val: Local) ScopeError!void {
            var op_flags: u32 = 0;
            try statusToError(checkScopeOperationalWithFlags(self.frame, &op_flags));
            var exc: u64 = 0;
            return self.finishVoidCall(localSetKeyWithFrame(self.frame, op_flags, obj, key, val, &exc), exc);
        }

        pub inline fn getIndex(self: *Scope, obj: Local, index: u32) ScopeError!Local {
            var op_flags: u32 = 0;
            try statusToError(checkScopeOperationalWithFlags(self.frame, &op_flags));
            var out: u64 = 0;
            var exc: u64 = 0;
            return self.finishValueCall(localGetIndexWithFrame(self.frame, op_flags, obj, index, &out, &exc), out, exc);
        }

        pub inline fn setIndex(self: *Scope, obj: Local, index: u32, val: Local) ScopeError!void {
            try statusToError(checkScopeOperational(self.frame, true));
            var exc: u64 = 0;
            return self.finishVoidCall(localSetIndexWithFrame(self.frame, obj, index, val, &exc), exc);
        }

        pub inline fn callFixed(self: *Scope, comptime argc: usize, func: Local, this_val: Local, args: [argc]Local) ScopeError!Local {
            var op_flags: u32 = 0;
            try statusToError(checkScopeOperationalWithFlags(self.frame, &op_flags));
            var out: u64 = 0;
            var exc: u64 = 0;
            return self.finishValueCall(localCallFixedWithFrame(argc, self.frame, op_flags, func, this_val, args, &out, &exc), out, exc);
        }

        pub inline fn call(self: *Scope, func: Local, this_val: Local, args: []const Local) ScopeError!Local {
            var op_flags: u32 = 0;
            try statusToError(checkScopeOperationalWithFlags(self.frame, &op_flags));
            var out: u64 = 0;
            var exc: u64 = 0;
            const ptr: ?[*]const u64 = if (args.len == 0) null else args.ptr;
            return self.finishValueCall(localCallWithFrame(self.frame, op_flags, func, this_val, ptr, args.len, &out, &exc), out, exc);
        }

        pub inline fn execBatch(self: *Scope, ops: []const LocalBatchOp, out_locals: []Local, out_completed: ?*usize) ScopeError!void {
            if (out_completed) |c| c.* = 0;
            if (ops.len == 0) return;
            var op_flags: u32 = 0;
            try statusToError(checkScopeOperationalWithFlags(self.frame, &op_flags));
            var exc: u64 = 0;
            return self.finishVoidCall(localExecBatchWithFrame(self.frame, op_flags, ops, out_locals, out_completed, &exc), exc);
        }

        pub inline fn toNumber(self: *Scope, val: Local) ScopeError!f64 {
            var out: f64 = 0;
            try statusToError(localToNumberWithFrame(self.frame, val, &out));
            return out;
        }

        pub inline fn toBool(self: *Scope, val: Local) ScopeError!bool {
            var out: bool = false;
            try statusToError(localToBoolWithFrame(self.frame, val, &out));
            return out;
        }

        pub inline fn toUtf8Into(self: *Scope, val: Local, dst: []u8) ScopeError!usize {
            var len: usize = 0;
            var exc: u64 = 0;
            const rc = localToUtf8IntoWithFrame(self.frame, val, dst.ptr, dst.len, &len, &exc);
            self.last_exception = exc;
            try statusToError(rc);
            return len;
        }

        pub inline fn toJsonInto(self: *Scope, val: Local, dst: []u8) ScopeError!usize {
            try statusToError(checkScopeOperational(self.frame, false));
            var len: usize = 0;
            var exc: u64 = 0;
            const rc = localToJsonIntoWithFrame(self.frame, val, dst.ptr, dst.len, &len, &exc);
            self.last_exception = exc;
            try statusToError(rc);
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
        instance_id: i32,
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
            @import("../c_api.zig").jsbay_engine_with_turn(@intCast(instance_id), State.run, &state)
        else
            @import("../c_api.zig").jsbay_engine_with_local_scope(@intCast(instance_id), State.run, &state);
        try statusToError(status);
        if (state.err) |err| return err;
    }

    pub fn withTurn(instance_id: i32, context: anytype, comptime callback: fn (*Scope, @TypeOf(context)) anyerror!void) !void {
        return enterTypedScope(instance_id, true, context, callback);
    }

    pub fn withLocalScope(instance_id: i32, context: anytype, comptime callback: fn (*Scope, @TypeOf(context)) anyerror!void) !void {
        return enterTypedScope(instance_id, false, context, callback);
    }
};

pub const plan_host = struct {
    pub const LocalFrame = @import("local_scope.zig").LocalFrame;
    pub const OpExecution = @import("local_scope.zig").OpExecution;
    pub const BatchReg = @import("local_scope.zig").BatchReg;
    pub const BATCH_REG_LIVE = @import("local_scope.zig").BATCH_REG_LIVE;
    pub const BATCH_REG_OWNED = @import("local_scope.zig").BATCH_REG_OWNED;
    pub const ResolvedOperand = @import("local_scope.zig").ResolvedOperand;
    pub const INLINE_BATCH_REGS = @import("local_scope.zig").INLINE_BATCH_REGS;
    pub const findActiveScope = @import("local_scope.zig").findActiveScope;
    pub const checkScopeOperationalWithFlags = @import("local_scope.zig").checkScopeOperationalWithFlags;
    pub const decodeLocalSlot = @import("local_scope.zig").decodeLocalSlot;
    pub const freeBatchRegsSlow = @import("local_scope.zig").freeBatchRegsSlow;
    pub const resolveBatchFast = @import("local_scope.zig").resolveBatchFast;
    pub const finishBatchProducedValueWithKind = @import("local_scope.zig").finishBatchProducedValueWithKind;
    pub const finishBatchOpFailure = @import("local_scope.zig").finishBatchOpFailure;
    pub const finishTypeError = @import("local_scope.zig").finishTypeError;
    pub const defaultUndefinedBackendValue = @import("local_scope.zig").defaultUndefinedBackendValue;
    pub const jscCoerceObject = @import("local_scope.zig").jscCoerceObject;
    pub const resolveLocalOperandPinned = @import("local_scope.zig").resolveLocalOperandPinned;
    pub const freeOperand = @import("local_scope.zig").freeOperand;
    pub const qjsInt32FromVal = @import("local_scope.zig").qjsInt32FromVal;
};
