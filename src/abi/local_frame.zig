//! LocalFrame lifecycle, chunked slot storage, and active scope lookup.
const std = @import("std");
const backend_native = @import("../backend.zig").native;
const builtin = @import("builtin");
const ls = @import("local_scope.zig");
const backend = ls.backend;
const instance_map = ls.instance_map;
const engine_thread = ls.engine_thread;
const api_value = ls.api_value;
const host_wake = ls.host_wake;
const ActiveEngine = ls.ActiveEngine;
const INLINE_SLOTS_CAP = ls.INLINE_SLOTS_CAP;
const CHUNK_SHIFT = ls.CHUNK_SHIFT;
const CHUNK_SIZE = ls.CHUNK_SIZE;
const CHUNK_MASK = ls.CHUNK_MASK;
const HINT_SENTINEL = ls.HINT_SENTINEL;
const LocalToken = ls.LocalToken;
const ScopeError = ls.ScopeError;
const allocLocalToken = ls.allocLocalToken;
const packLocalSlot = ls.packLocalSlot;
const DecodedLocal = ls.DecodedLocal;
const FLAG_OWNED = ls.FLAG_OWNED;
const FLAG_IS_STR = ls.FLAG_IS_STR;
const FLAG_JSC_STRING_REF = ls.FLAG_JSC_STRING_REF;
const TurnState = ls.TurnState;

pub const ThreadState = struct {
    top_frame: ?*LocalFrame = null,
    active_turn: ?*TurnState = null,
    reclaiming_depth: u32 = 0,
};

pub threadlocal var tl: ThreadState = .{};

pub const SlotChunk = struct {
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
    jsc_call_fn_ptr: if (backend.active_traits.uses_jsc_c_api) ?*anyopaque else void = if (backend.active_traits.uses_jsc_c_api) null else {},
    jsc_set_strict_ptr: if (backend.active_traits.uses_jsc_c_api) ?*anyopaque else void = if (backend.active_traits.uses_jsc_c_api) null else {},
    mutation_epoch: u64 = 0,
    pending_json_local: u64 = 0,
    pending_json_epoch: u64 = 0,
    pending_json_bytes: ?[]u8 = null,
    pending_utf8_local: u64 = 0,
    pending_utf8_epoch: u64 = 0,
    pending_utf8_bytes: ?[]u8 = null,
    inline_vals: [INLINE_SLOTS_CAP]ActiveEngine.Value = undefined,
    inline_tokens: [INLINE_SLOTS_CAP]LocalToken = undefined,
    inline_flags: [INLINE_SLOTS_CAP]u8 = undefined,
    chunks: std.ArrayList(*SlotChunk) = .empty,

    pub fn allocFrameToken(self: *LocalFrame, idx: usize) ?LocalToken {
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

    pub fn ensureChunkFor(self: *LocalFrame, idx: usize) ?*SlotChunk {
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

    pub fn deinitSlotsFrom(self: *LocalFrame, start: usize) void {
        if (start >= self.cursor) return;
        self.rewind_epoch_dirty = true;
        // Fast path when no slot owns a VM ref, JSC string ref, pending buffer, or overflow chunk.
        if (!self.has_cleanup and self.cursor <= INLINE_SLOTS_CAP) {
            while (self.cursor > start) {
                self.cursor -= 1;
                const idx = self.cursor;
                self.inline_tokens[idx] = 0;
                self.inline_flags[idx] = 0;
                if (comptime backend.active_traits.uses_jsc_c_api) {
                    const slot_ptr: *volatile ActiveEngine.Value = &self.inline_vals[idx];
                    slot_ptr.* = null;
                }
            }
            return;
        }
        const ctx = self.ctx;
        if (self.pending_json_bytes != null) self.clearPendingJson();
        if (self.pending_utf8_bytes != null) self.clearPendingUtf8();
        if (comptime backend.active_traits.uses_quickjs_c_api) {
            if (self.cursor <= INLINE_SLOTS_CAP) {
                const end = self.cursor;
                var needs_reclaim = false;
                for (self.inline_flags[start..end]) |f| {
                    if ((f & FLAG_OWNED) != 0 and (f & FLAG_IS_STR) == 0) {
                        needs_reclaim = true;
                        break;
                    }
                }
                self.cursor = start;
                @memset(self.inline_tokens[start..end], 0);
                if (!needs_reclaim) {
                    backend.ActiveEngineModule.c_api.jsbay_qjs_free_inline_slots(
                        ctx,
                        &self.inline_vals,
                        &self.inline_flags,
                        start,
                        end,
                    );
                    return;
                }
                const tl_ptr = &tl;
                self.reclaiming = true;
                tl_ptr.reclaiming_depth += 1;
                defer {
                    tl_ptr.reclaiming_depth -= 1;
                    self.reclaiming = false;
                }
                backend.ActiveEngineModule.c_api.jsbay_qjs_free_inline_slots(
                    ctx,
                    &self.inline_vals,
                    &self.inline_flags,
                    start,
                    end,
                );
                return;
            }
        }
        const tl_ptr = &tl;
        self.reclaiming = true;
        tl_ptr.reclaiming_depth += 1;
        defer {
            tl_ptr.reclaiming_depth -= 1;
            self.reclaiming = false;
        }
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
                if (comptime backend.active_traits.uses_jsc_c_api) {
                    if ((flags & FLAG_JSC_STRING_REF) != 0) {
                        backend_native.jsc.jsc.JSStringRelease(@ptrFromInt(@intFromPtr(v)));
                    } else if ((flags & FLAG_OWNED) != 0) ActiveEngine.freeValue(ctx, v);
                } else {
                    if ((flags & FLAG_OWNED) != 0) ActiveEngine.freeValue(ctx, v);
                }
            } else {
                self.inline_tokens[idx] = 0;
                const v = self.inline_vals[idx];
                const flags = self.inline_flags[idx];
                self.inline_flags[idx] = 0;
                if (comptime backend.active_traits.uses_jsc_c_api) {
                    if ((flags & FLAG_JSC_STRING_REF) != 0) {
                        backend_native.jsc.jsc.JSStringRelease(@ptrFromInt(@intFromPtr(v)));
                    } else if ((flags & FLAG_OWNED) != 0) ActiveEngine.freeValue(ctx, v);
                    const slot_ptr: *volatile ActiveEngine.Value = &self.inline_vals[idx];
                    slot_ptr.* = null;
                } else if (comptime backend.active_traits.uses_quickjs_c_api) {
                    if ((flags & FLAG_OWNED) != 0) {
                        const m = backend.ActiveEngineModule;
                        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag")) {
                            if (v.tag < 0) ActiveEngine.freeValue(ctx, v);
                        } else {
                            ActiveEngine.freeValue(ctx, v);
                        }
                    }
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
            self.pending_json_epoch = 0;
        }
        if (self.pending_utf8_bytes) |buf| {
            self.allocator.free(buf);
            self.pending_utf8_bytes = null;
            self.pending_utf8_local = 0;
            self.pending_utf8_epoch = 0;
        }
        if (self.cursor != 0) self.deinitSlotsFrom(0);
        if (self.chunks.items.len != 0) self.deinitChunksSlow();
    }

    pub inline fn bumpMutationEpoch(self: *LocalFrame) void {
        self.mutation_epoch +%= 1;
        var cur = self.prev;
        while (cur) |f| : (cur = f.prev) {
            if (f.instance_id == self.instance_id) f.mutation_epoch +%= 1;
        }
    }

    pub fn clearPendingJson(self: *LocalFrame) void {
        if (self.pending_json_bytes) |buf| {
            self.allocator.free(buf);
            self.pending_json_bytes = null;
            self.pending_json_local = 0;
            self.pending_json_epoch = 0;
        }
    }

    pub fn clearPendingUtf8(self: *LocalFrame) void {
        if (self.pending_utf8_bytes) |buf| {
            self.allocator.free(buf);
            self.pending_utf8_bytes = null;
            self.pending_utf8_local = 0;
            self.pending_utf8_epoch = 0;
        }
    }

    pub inline fn getJscCallFn(self: *LocalFrame) ?backend_native.jsc.jsc.JSObjectRef {
        if (comptime !backend.active_traits.uses_jsc_c_api) return null;
        if (self.jsc_call_fn_ptr) |p| return @as(backend_native.jsc.jsc.JSObjectRef, @ptrCast(p));
        const call_fn = backend_native.jsc_value.functionCall(self.ctx) orelse return null;
        self.jsc_call_fn_ptr = @ptrCast(@constCast(call_fn));
        return call_fn;
    }

    pub inline fn getJscSetStrict(self: *LocalFrame) ?backend_native.jsc.jsc.JSObjectRef {
        if (comptime !backend.active_traits.uses_jsc_c_api) return null;
        if (self.jsc_set_strict_ptr) |p| return @as(backend_native.jsc.jsc.JSObjectRef, @ptrCast(p));
        const intrinsics = backend_native.jsc_object_intrinsics.get(@ptrCast(self.ctx)) orelse return null;
        self.jsc_set_strict_ptr = @ptrCast(@constCast(intrinsics.set_strict));
        return intrinsics.set_strict;
    }

    pub fn pushBackendOwned(self: *LocalFrame, val: ActiveEngine.Value, owns_vm_ref: bool) ?u64 {
        return self.pushBackendWithFlags(val, if (owns_vm_ref) FLAG_OWNED else 0);
    }

    const ReservedSlot = struct {
        idx: usize,
        token: LocalToken,
    };

    pub fn reserveSlot(self: *LocalFrame) ?ReservedSlot {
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

    pub fn commitReservedSlot(self: *LocalFrame, reserved: ReservedSlot, val: ActiveEngine.Value, base_flags: u8) u64 {
        if ((base_flags & (FLAG_OWNED | FLAG_JSC_STRING_REF)) != 0) self.has_cleanup = true;
        const idx = reserved.idx;
        if (idx < INLINE_SLOTS_CAP) {
            if (comptime backend.active_traits.uses_jsc_c_api) {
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

    pub fn cancelReservedSlot(self: *LocalFrame, reserved: ReservedSlot) void {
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

    pub fn pushBackendWithFlags(self: *LocalFrame, val: ActiveEngine.Value, base_flags: u8) ?u64 {
        const owns_vm_ref = (base_flags & FLAG_OWNED) != 0;
        if ((base_flags & (FLAG_OWNED | FLAG_JSC_STRING_REF)) != 0) self.has_cleanup = true;
        const idx = self.cursor;
        const token = self.allocFrameToken(idx) orelse {
            if (owns_vm_ref) ActiveEngine.freeValue(self.ctx, val);
            return null;
        };
        if (idx < INLINE_SLOTS_CAP) {
            if (comptime backend.active_traits.uses_jsc_c_api) {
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
        if (comptime backend.active_traits.uses_jsc_c_api) {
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

    pub fn clearSlotOwnedFlag(self: *LocalFrame, slot_idx: usize) void {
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

    pub inline fn resolveSlotFast(self: *LocalFrame, decoded: DecodedLocal) ?ResolvedSlot {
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

    pub fn resolveSlot(self: *LocalFrame, decoded: DecodedLocal) ?ResolvedSlot {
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

pub inline fn findActiveScope(scope_token: u64) ?*LocalFrame {
    if (scope_token == 0) return null;
    if (tl.top_frame) |top| {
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

noinline fn hasReclaimingFrameForInstance(instance_id: i32) bool {
    var cur = tl.top_frame;
    while (cur) |f| : (cur = f.prev) {
        if (f.reclaiming and f.instance_id == instance_id) return true;
    }
    return false;
}

pub inline fn checkScopeOperationalWithFlags(frame: *LocalFrame) ScopeError!u32 {
    if (host_wake.isNotifying() or frame.reclaiming or (tl.reclaiming_depth != 0 and hasReclaimingFrameForInstance(frame.instance_id)) or engine_thread.isBufferBorrowActive(frame.instance_id)) return error.InvalidArgument;
    const flags = frame.inst.op_flags.load(.acquire);
    if ((flags & (instance_map.EngineInstance.OP_FLAG_TEARDOWN | instance_map.EngineInstance.OP_FLAG_LOOP_FAILED)) != 0) {
        @branchHint(.cold);
        if ((flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0) return error.InstanceNotFound;
        return error.LoopFailed;
    }
    if (frame.inst.generation != frame.engine_generation) {
        @branchHint(.cold);
        return error.InstanceNotFound;
    }
    if (!frame.in_turn and !engine_thread.canUseFastFrame(frame.thread_state)) return error.InstanceNotFound;
    return flags;
}

pub inline fn checkScopeOperational(frame: *LocalFrame) ScopeError!void {
    _ = try checkScopeOperationalWithFlags(frame);
}
