//! Per-instance pre-interned property key table built on the standalone paged_slab directory.
//!
//! Property keys intern a QuickJS JSAtom or JSC JSStringRef once and attach it to a paged generational table bound to a single EngineInstance lifetime. Cross-thread staleness checks delegate to paged_slab without touching shard memory.

const std = @import("std");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const paged_slab = @import("paged_slab");
const HandleCodec = @import("handle_codec.zig").HandleCodec;

const ActiveEngine = backend.ActiveEngine;

pub const KEY_KIND_BITS: u64 = @as(u64, 0b10) << 20;
pub const KEY_KIND_MASK: u64 = @as(u64, 0b11) << 20;
pub const MAX_KEY_PAGES: usize = 4096;
pub const KEYS_PER_PAGE: usize = 64;
pub const MAX_KEY_ROUTES: usize = 8192;
pub const MAX_KEY_GEN: u26 = std.math.maxInt(u26);

pub const DecodedKey = struct {
    page_id: u14,
    offset: u6,
    generation: u26,
};

pub const ResolvedKeyMeta = struct {
    instance_id: i32,
    engine_generation: u64,
    owner_thread_id: u64,
    route_id: u16,
    page_id: u14,
    offset: u6,
    generation: u26,
};

pub const BackendKey = struct {
    atom: u32 = 0,
    jsc_str: usize = 0,
    jsc_val: usize = 0,
    ptr: ?*anyopaque = null,
};

const KeyRouteMeta = struct {
    instance_id: i32,
    engine_generation: u64,
    owner_thread_id: u64,
};

const Dir = paged_slab.Directory(BackendKey, KeyRouteMeta, .{
    .max_pages = MAX_KEY_PAGES,
    .max_routes = MAX_KEY_ROUTES,
    .direct_route_cap = 0,
    .gen_bits = 26,
});

const Codec = HandleCodec(Dir, 0b10, false);

pub const KeyTable = Dir.Shard;

pub const KeyPin = struct {
    inner: Dir.Pin,
    backend_key: BackendKey,

    noinline fn unpinReclaimSlow(pin: Dir.Pin, ctx: ActiveEngine.Context) void {
        if (Dir.Shard.unpinShouldReclaim(pin)) |item| {
            freeBackendKey(pin.shard.allocator, ctx, item.value);
            pin.shard.finishReclaim(pin.page_id, pin.offset);
        }
    }

    pub inline fn unpin(self: KeyPin, ctx: ActiveEngine.Context) void {
        const page = self.inner.page;
        const off = self.inner.offset;
        std.debug.assert(page.pins[off] > 0);
        if (page.pins[off] == 1 and page.states[off] == .revoked) {
            unpinReclaimSlow(self.inner, ctx);
            return;
        }
        page.pins[off] -= 1;
    }
};

var init_mu: @import("wake_loop").Mutex = .{};

pub inline fn decodeKey(raw: u64) ?DecodedKey {
    const d = Codec.decode(raw) orelse return null;
    return .{
        .page_id = @intCast(d.page_id),
        .offset = d.offset,
        .generation = d.generation,
    };
}

fn isAsciiSlice(bytes: []const u8) bool {
    for (bytes) |ch| {
        if (ch >= 0x80) return false;
    }
    return true;
}

fn allocBackendKey(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, name: []const u8) ?BackendKey {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        const m = backend.ActiveEngineModule;
        const c = m.c_api;
        if (isAsciiSlice(name)) {
            const atom = m.qjs.JS_NewAtomLen(ctx, name.ptr, name.len);
            if (atom == 0) {
                ActiveEngine.freeValue(ctx, m.qjs.JS_GetException(ctx));
                return null;
            }
            return .{ .atom = @intCast(atom) };
        }
        // QuickJS JS_NewAtomLen probes raw UTF-8 bytes directly and can alias Latin-1 atoms. Construct a proper JS string first for non-ASCII keys so JS_ValueToAtom canonicalizes UTF-16 code units.
        const str_val = m.qjs.JS_NewStringLen(ctx, name.ptr, name.len);
        if (c.jsIsException(str_val)) {
            ActiveEngine.freeValue(ctx, m.qjs.JS_GetException(ctx));
            return null;
        }
        defer ActiveEngine.freeValue(ctx, str_val);
        const atom = m.qjs.JS_ValueToAtom(ctx, str_val);
        if (atom == 0) {
            ActiveEngine.freeValue(ctx, m.qjs.JS_GetException(ctx));
            return null;
        }
        return .{ .atom = @intCast(atom) };
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const common = @import("../backend/jsc/common.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
        const js_str = common.jsStringFromSlice(name) orelse return null;
        const prop_val = m.jsc.JSValueMakeString(ctx_ref, js_str);
        if (prop_val == null) {
            m.jsc.JSStringRelease(js_str);
            return null;
        }
        m.jsc.JSValueProtect(ctx_ref, prop_val);
        return .{
            .jsc_str = @intFromPtr(js_str),
            .jsc_val = @intFromPtr(prop_val),
        };
    }
    if (comptime backend.isV8Backend(backend.active_backend)) {
        const ptr = @import("../backend/v8/c_api.zig").v8_key_create(ctx, name.ptr, name.len) orelse return null;
        return .{ .ptr = ptr };
    }
    if (comptime backend.active_backend == .escargot) {
        // Escargot atoms are not exposed through the bridge, so a key keeps an owned copy of its UTF-8 bytes and length.
        const len_u32 = std.math.cast(u32, name.len) orelse return null;
        const stored = allocator.alloc(u8, name.len + 1) catch return null;
        if (name.len > 0) @memcpy(stored[0..name.len], name);
        stored[name.len] = 0;
        return .{ .atom = len_u32, .ptr = stored.ptr };
    }
    if (comptime backend.isJsvmBackend(backend.active_backend)) {
        const ptr_arg: [*]const u8 = if (name.len > 0) name.ptr else @as([*]const u8, @ptrCast(""));
        const ptr = @import("../backend/jsvm/c_api.zig").jsvm_key_create(ctx, ptr_arg, name.len) orelse return null;
        return .{ .ptr = ptr };
    }
    if (comptime backend.isHermesBackend(backend.active_backend)) {
        const ptr_arg: [*]const u8 = if (name.len > 0) name.ptr else @as([*]const u8, @ptrCast(""));
        const ptr = @import("../backend/hermes/c_api.zig").hermes_atom_new(ctx, ptr_arg, name.len) orelse return null;
        return .{ .ptr = ptr };
    }
    _ = .{ ctx, name };
    unreachable;
}

fn freeBackendKey(allocator: std.mem.Allocator, ctx: ActiveEngine.Context, bk: BackendKey) void {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        if (bk.atom != 0) backend.ActiveEngineModule.qjs.JS_FreeAtom(ctx, @intCast(bk.atom));
        return;
    }
    if (comptime backend.isJscApiBackend(backend.active_backend)) {
        const m = @import("../backend/jsc.zig");
        const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
        if (bk.jsc_val != 0) m.jsc.JSValueUnprotect(ctx_ref, @ptrFromInt(bk.jsc_val));
        if (bk.jsc_str != 0) m.jsc.JSStringRelease(@ptrFromInt(bk.jsc_str));
        return;
    }
    if (comptime backend.isV8Backend(backend.active_backend)) {
        if (bk.ptr) |p| @import("../backend/v8/c_api.zig").v8_key_free(ctx, p);
        return;
    }
    if (comptime backend.isJsvmBackend(backend.active_backend)) {
        if (bk.ptr) |p| @import("../backend/jsvm/c_api.zig").jsvm_key_free(ctx, p);
        return;
    }
    if (comptime backend.active_backend == .escargot) {
        if (bk.ptr) |p| {
            const stored: [*]u8 = @ptrCast(p);
            allocator.free(stored[0 .. bk.atom + 1]);
        }
        return;
    }
    if (comptime backend.isHermesBackend(backend.active_backend)) {
        @import("../backend/hermes/c_api.zig").hermes_atom_free(bk.ptr);
        return;
    }
    _ = .{ ctx, bk };
}

pub fn tableFromOpaque(ptr: ?*anyopaque) ?*KeyTable {
    return Dir.fromOpaque(ptr);
}

pub fn ensureInitialized(allocator: std.mem.Allocator) bool {
    return Dir.ensureInitialized(allocator);
}

pub inline fn tableForInst(inst: *const instance_map.EngineInstance) ?*KeyTable {
    return tableFromOpaque(@atomicLoad(?*anyopaque, &inst.property_keys, .acquire));
}

/// Return the instance's KeyTable, lazily allocating it on inst.allocator under its owner admission.
pub fn ensureTableForInstance(inst: *instance_map.EngineInstance) ?*KeyTable {
    if (tableFromOpaque(@atomicLoad(?*anyopaque, &inst.property_keys, .acquire))) |t| return t;
    init_mu.lock();
    defer init_mu.unlock();
    if (tableFromOpaque(@atomicLoad(?*anyopaque, &inst.property_keys, .acquire))) |t| return t;
    if (!Dir.isInitialized()) return null;
    const tid: u64 = @intCast(std.Thread.getCurrentId());
    const table = Dir.createShard(inst.allocator, inst.instance_id, .{
        .instance_id = inst.instance_id,
        .engine_generation = inst.generation,
        .owner_thread_id = tid,
    }) orelse return null;
    @atomicStore(?*anyopaque, &inst.property_keys, table, .release);
    return table;
}

/// Create an interned key for an admitted primary-backend instance on its owner thread.
pub fn createKey(table: *KeyTable, ctx: ActiveEngine.Context, name: []const u8) error{ OutOfMemory, Unsupported }!u64 {
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend) and !backend.isJscApiBackend(backend.active_backend) and !backend.isV8Backend(backend.active_backend) and !backend.isJsvmBackend(backend.active_backend) and backend.active_backend != .escargot and !backend.isHermesBackend(backend.active_backend)) {
        return error.Unsupported;
    }
    const bk = allocBackendKey(table.allocator, ctx, name) orelse return error.OutOfMemory;
    const ref = table.allocLive(bk, false) catch {
        freeBackendKey(table.allocator, ctx, bk);
        return error.OutOfMemory;
    };
    return Codec.encode(ref);
}

/// Validate key metadata across threads without touching table or page heap memory.
pub fn resolveMetadata(raw: u64) ?ResolvedKeyMeta {
    const d = Codec.decode(raw) orelse return null;
    const m = Dir.resolveMetadata(d.ref) orelse return null;
    return .{
        .instance_id = m.meta.instance_id,
        .engine_generation = m.meta.engine_generation,
        .owner_thread_id = m.meta.owner_thread_id,
        .route_id = m.route_id,
        .page_id = @intCast(m.page_id),
        .offset = m.offset,
        .generation = @intCast(m.generation),
    };
}

/// Pin an interned key in an already-admitted KeyTable for the duration of a property access.
pub inline fn pinInTable(table: *KeyTable, key: u64) ?KeyPin {
    const d = Codec.decode(key) orelse return null;
    const p = table.pinLive(d.ref) orelse return null;
    return .{
        .inner = p,
        .backend_key = p.value,
    };
}

/// Release a live key on an already-admitted owner KeyTable, deferring backend cleanup if pinned.
pub fn releaseInTable(table: *KeyTable, ctx: ActiveEngine.Context, key: u64) bool {
    const d = Codec.decode(key) orelse return false;
    return switch (table.beginRevoke(d.ref)) {
        .not_found => false,
        .deferred => true,
        .reclaim => |item| blk: {
            freeBackendKey(table.allocator, ctx, item.value);
            table.finishReclaim(d.page_id, d.offset);
            break :blk true;
        },
    };
}

const DestroyKeyContext = struct {
    allocator: std.mem.Allocator,
    ctx: ?ActiveEngine.Context,
};

fn destroyKeyPayload(dctx: DestroyKeyContext, bk: BackendKey, _: bool) void {
    if (comptime backend.active_backend == .escargot) {
        if (bk.ptr) |p| {
            const stored: [*]u8 = @ptrCast(p);
            dctx.allocator.free(stored[0 .. bk.atom + 1]);
        }
        return;
    }
    if (dctx.ctx) |ctx| freeBackendKey(dctx.allocator, ctx, bk);
}

/// Release all interned property keys for an instance before freeContext / freeRuntime runs. Never allocates heap memory.
pub fn dropInstance(instance_id: i32) void {
    const inst = instance_map.getInstance(instance_id) orelse return;
    const table = tableFromOpaque(@atomicLoad(?*anyopaque, &inst.property_keys, .acquire)) orelse return;
    @atomicStore(?*anyopaque, &inst.property_keys, null, .release);
    const ptrs = instance_map.getPtrs(instance_id);
    const dctx: DestroyKeyContext = .{
        .allocator = table.allocator,
        .ctx = if (ptrs) |p| p.ctx else null,
    };
    const detached = Dir.detachShard(instance_id, table);
    Dir.retireDetachedShard(detached, table.route_id, dctx, destroyKeyPayload);
}
