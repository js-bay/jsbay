//! Paged thread-confined handle store for primary public C ABI values built on paged_slab.
//!
//! Each engine instance owns a paged_slab Shard divided into stable 64-slot SoA pages. Static page and route metadata delegate to paged_slab so cross-thread callers validate handle ownership and staleness in O(1) without touching shard memory or taking global locks.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("wake_loop");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const sso_api = @import("sso_api.zig");
const OwnedValue = @import("../value/root.zig").OwnedValue;
const hyper_value = @import("js_value.zig");
const paged_slab = @import("paged_slab");
const HandleCodec = @import("handle_codec.zig").HandleCodec;

const ActiveEngine = backend.ActiveEngine;

pub const HyperValue = hyper_value.Value;

pub const MAX_PAGES: usize = 16384;
pub const SLOTS_PER_PAGE: usize = paged_slab.SLOTS_PER_PAGE;
pub const MAX_ROUTES: usize = 8192;
pub const DIRECT_ROUTE_CAP: usize = 8192;
pub const MAX_GENERATION: u25 = std.math.maxInt(u25);

pub const DecodedHandle = struct {
    page_id: u16,
    offset: u6,
    generation: u25,
    borrowed: bool,
};

pub const Entry = struct {
    instance_id: i32,
    value: ActiveEngine.Value,
    borrowed: bool = false,
    reserved: bool = false,
};

pub const ResolvedMeta = struct {
    instance_id: i32,
    engine_generation: u64,
    owner_thread_id: u64,
    route_id: u16,
    page_id: u16,
    offset: u6,
    generation: u25,
    borrowed: bool,
};

pub const SlotValue = union(enum) {
    undefined,
    null_value,
    boolean: bool,
    number: f64,
    backend: ActiveEngine.Value,
};

const ValueRouteMeta = struct {
    instance_id: i32,
    turn_route_id: u16 = std.math.maxInt(u16),
    engine_generation: u64,
    owner_thread_id: u64,
};

const Dir = paged_slab.Directory(SlotValue, ValueRouteMeta, .{
    .max_pages = MAX_PAGES,
    .max_routes = MAX_ROUTES,
    .direct_route_cap = DIRECT_ROUTE_CAP,
    .gen_bits = 25,
});

const Codec = HandleCodec(Dir, 0b00, true);

pub const ValueShard = Dir.Shard;

pub const SlotPin = struct {
    inner: ?Dir.Pin = null,
    page_id: u16,
    offset: u6,
    value: ActiveEngine.Value,
    has_slot: bool = true,
    owns_materialized: bool = false,

    pub fn unpin(self: SlotPin, ctx: ActiveEngine.Context) void {
        if (!self.has_slot) {
            if (self.owns_materialized) ActiveEngine.freeValue(ctx, self.value);
            return;
        }
        const pin = self.inner orelse return;
        if (Dir.Shard.unpinShouldReclaim(pin)) |item| {
            if (!item.tag and item.value == .backend) {
                ActiveEngine.freeValue(ctx, item.value.backend);
            }
            pin.shard.finishReclaim(pin.page_id, pin.offset);
        }
    }
};

var create_mu: sync.Mutex = .{};

pub inline fn decodeHandle(raw: u64) ?DecodedHandle {
    const d = Codec.decode(raw) orelse return null;
    return .{
        .page_id = d.page_id,
        .offset = d.offset,
        .generation = d.generation,
        .borrowed = d.tag,
    };
}

pub const HandleRef = Codec.Decoded;

pub inline fn decodeHandleRef(raw: u64) ?HandleRef {
    return Codec.decode(raw);
}

pub const FastRouteInfo = struct {
    instance_id: i32,
    turn_route_id: u16,
};

pub inline fn instanceForRef(ref: Dir.SlotRef) ?i32 {
    return Dir.keyForLiveRef(ref);
}

pub inline fn fastRouteForRef(ref: Dir.SlotRef) ?FastRouteInfo {
    const meta = Dir.metaForLiveRef(ref) orelse return null;
    return .{
        .instance_id = meta.instance_id,
        .turn_route_id = meta.turn_route_id,
    };
}

/// Ensure the value registry is initialized with the supplied allocator; returns true as a thread-safe no-op if already initialized.
pub fn ensureInitialized(allocator: std.mem.Allocator) bool {
    return Dir.ensureInitialized(allocator);
}

/// Reset and reinitialize the value registry lifecycle with an explicitly supplied allocator (e.g. for test suites).
pub fn init(allocator: std.mem.Allocator) void {
    Dir.init(allocator);
}

/// Reset and deinitialize the registry, releasing all slot and owner memory back to the supplied allocator.
pub fn deinit() void {
    Dir.deinit();
}

pub fn isInitialized() bool {
    return Dir.isInitialized();
}

pub const NoteCreatedError = error{ OutOfMemory, Failed };

/// Allocate and publish a thread-confined ValueShard for a newly created instance.
pub fn noteCreated(instance_id: i32) bool {
    noteCreatedImpl(instance_id, null) catch return false;
    return true;
}

/// Allocate and publish a thread-confined ValueShard bound strictly to the caller's instance creation generation.
pub fn noteCreatedForGeneration(instance_id: i32, expected_generation: u64) bool {
    noteCreatedForGenerationTyped(instance_id, expected_generation) catch return false;
    return true;
}

/// Same as noteCreatedForGeneration, but returns the shard creation failure instead of a thread-local flag.
pub fn noteCreatedForGenerationTyped(instance_id: i32, expected_generation: u64) NoteCreatedError!void {
    return noteCreatedImpl(instance_id, expected_generation);
}

fn noteCreatedImpl(instance_id: i32, expected_generation: ?u64) NoteCreatedError!void {
    const lease = instance_map.beginControlPlane(instance_id) orelse return error.Failed;
    defer lease.end();
    if (expected_generation) |gen| {
        if (lease.inst.generation != gen) return error.Failed;
    }
    return createShardForInstance(lease.inst);
}

pub const Publication = struct {
    pub fn init(inst: *instance_map.EngineInstance) instance_map.InsertError!void {
        createShardForInstance(inst) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Failed => error.InsertRejected,
        };
    }

    pub fn rollback(inst: *instance_map.EngineInstance) void {
        const shard = shardForInst(inst) orelse unreachable;
        @atomicStore(?*anyopaque, &inst.value_shard, null, .release);
        const detached = Dir.detachShard(inst.instance_id, shard);
        Dir.retireDetachedShard(detached, shard.route_id, inst.engine_handles.ctx, destroySlotPayload);
        @import("../runtime/turn_directory.zig").discardUnusedRoute(inst.instance_id, inst.generation);
    }
};

/// The caller owns the instance lifetime through publication or a control-plane lease.
fn createShardForInstance(inst: *instance_map.EngineInstance) NoteCreatedError!void {
    const instance_id = inst.instance_id;
    const owner_tid: u64 = @intCast(std.Thread.getCurrentId());
    create_mu.lock();
    defer create_mu.unlock();

    const turn_directory = @import("../runtime/turn_directory.zig");
    const route = turn_directory.reserveRouteForInstance(instance_id, inst.generation) orelse return error.OutOfMemory;
    errdefer if (route.created) turn_directory.discardUnusedRoute(instance_id, inst.generation);
    const shard = Dir.createShardTyped(inst.allocator, instance_id, .{
        .instance_id = instance_id,
        .turn_route_id = route.id,
        .engine_generation = inst.generation,
        .owner_thread_id = owner_tid,
    }) catch |err| return switch (err) {
        error.OutOfMemory, error.HandleExhausted => error.OutOfMemory,
        error.NotInitialized, error.DuplicateKey => error.Failed,
    };
    @atomicStore(?*anyopaque, &inst.value_shard, shard, .release);
}

fn destroySlotPayload(ctx_opt: ?ActiveEngine.Context, sv: SlotValue, tag: bool) void {
    if (!tag and sv == .backend) {
        if (ctx_opt) |ctx| ActiveEngine.freeValue(ctx, sv.backend);
    }
}

/// Reset all retained value handles in an instance's shard before replacing its backend context.
/// O(1) no-op when no value pages have been allocated on this shard.
pub fn resetShardForInstance(inst: *instance_map.EngineInstance) NoteCreatedError!void {
    if (shardForInst(inst)) |shard| {
        if (shard.pages_head == null) return;
        @atomicStore(?*anyopaque, &inst.value_shard, null, .release);
        const detached = Dir.detachShard(inst.instance_id, shard);
        Dir.retireDetachedShard(detached, shard.route_id, inst.engine_handles.ctx, destroySlotPayload);
    }
    return createShardForInstance(inst);
}

/// Drop all public API state for an instance before its backend context dies. Never allocates heap memory during teardown.
pub fn dropInstance(instance_id: i32) void {
    const detached = Dir.detachShard(instance_id, null);
    if (instance_map.getInstance(instance_id)) |inst| @atomicStore(?*anyopaque, &inst.value_shard, null, .release);
    const ptrs = instance_map.getPtrs(instance_id);
    Dir.retireDetachedShard(detached, if (detached) |s| s.route_id else null, if (ptrs) |p| p.ctx else null, destroySlotPayload);
}

/// Validate and extract route/owner/instance metadata for a live public handle without touching shard or page heap memory.
pub fn resolveMetadata(raw: u64) ?ResolvedMeta {
    const d = Codec.decode(raw) orelse return null;
    const m = Dir.resolveMetadata(d.ref) orelse return null;
    return .{
        .instance_id = m.meta.instance_id,
        .engine_generation = m.meta.engine_generation,
        .owner_thread_id = m.meta.owner_thread_id,
        .route_id = m.route_id,
        .page_id = m.page_id,
        .offset = m.offset,
        .generation = @intCast(m.generation),
        .borrowed = m.tag,
    };
}

/// Cast an opaque EngineInstance shard pointer to a typed *ValueShard.
pub inline fn shardFromOpaque(ptr: ?*anyopaque) ?*ValueShard {
    return Dir.fromOpaque(ptr);
}

pub inline fn shardForInstance(instance_id: i32) ?*ValueShard {
    return Dir.shardForKey(instance_id);
}

pub inline fn shardForInst(inst: *const instance_map.EngineInstance) ?*ValueShard {
    return shardFromOpaque(@atomicLoad(?*anyopaque, &inst.value_shard, .acquire));
}

pub fn validateCreatedValue(ctx: ActiveEngine.Context, val: ActiveEngine.Value) ?ActiveEngine.Value {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        if (ActiveEngine.jsIsException(val)) {
            const exc = backend.ActiveEngineModule.qjs.JS_GetException(ctx);
            ActiveEngine.freeValue(ctx, exc);
            return null;
        }
        return val;
    }
    if (val == null) return null;
    return val;
}

pub fn validateDuplicatedValue(ctx: ActiveEngine.Context, original: ActiveEngine.Value, duped: ActiveEngine.Value) ?ActiveEngine.Value {
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        return validateCreatedValue(ctx, duped);
    }
    if (duped == null and original != null) return null;
    return duped;
}

fn materializeSlotValue(ctx: ActiveEngine.Context, val: SlotValue) ?ActiveEngine.Value {
    return switch (val) {
        .undefined => ActiveEngine.undefinedValue(),
        .null_value => ActiveEngine.nullValue(),
        .boolean => |b| validateCreatedValue(ctx, ActiveEngine.newBoolVal(ctx, b)),
        .number => |n| validateCreatedValue(ctx, ActiveEngine.newFloat64Val(ctx, n)),
        .backend => |v| v,
    };
}

/// Resolve a live handle directly inside a known shard, duplicating a backend reference for caller use.
pub fn getLiveValue(shard: *ValueShard, ctx: ActiveEngine.Context, handle: u64) ?ActiveEngine.Value {
    const d = Codec.decode(handle) orelse return null;
    const found = shard.lookupLive(d.ref) orelse return null;
    return switch (found.value) {
        .backend => |v| validateDuplicatedValue(ctx, v, ActiveEngine.dupValue(ctx, v)),
        else => |sv| materializeSlotValue(ctx, sv),
    };
}

/// Inspect a live slot's value directly within an admitted shard (zero backend call for host scalars).
pub inline fn readSlotValueInShard(shard: *ValueShard, handle: u64) ?SlotValue {
    const d = Codec.decode(handle) orelse return null;
    const found = shard.lookupLive(d.ref) orelse return null;
    return found.value;
}

/// Owner OS thread id recorded at create, or null if the instance is unknown / already dropped.
pub inline fn ownerThreadId(instance_id: i32) ?u64 {
    const meta = Dir.routeMeta(instance_id) orelse return null;
    return meta.owner_thread_id;
}

/// Public Value operations use this to enforce the owner-thread contract.
pub inline fn isOwner(instance_id: i32) bool {
    const tid = ownerThreadId(instance_id) orelse return false;
    return tid == @import("../runtime/owner_admission.zig").currentThreadIdFast();
}

/// True while noteCreated has recorded an owner and dropInstance has not yet cleared it.
pub inline fn hasOwner(instance_id: i32) bool {
    return ownerThreadId(instance_id) != null;
}

pub inline fn instanceFor(value: u64) ?i32 {
    const meta = resolveMetadata(value) orelse return null;
    return meta.instance_id;
}

fn entryFromSlotValue(instance_id: i32, sv: SlotValue) ?ActiveEngine.Value {
    return switch (sv) {
        .backend => |v| v,
        .undefined => ActiveEngine.undefinedValue(),
        .null_value => ActiveEngine.nullValue(),
        else => blk: {
            const ptrs = instance_map.getPtrs(instance_id) orelse return null;
            break :blk materializeSlotValue(ptrs.ctx, sv);
        },
    };
}

pub fn get(value: u64) ?Entry {
    const d = Codec.decode(value) orelse return null;
    const cur_tid: u64 = @intCast(std.Thread.getCurrentId());
    const found = Dir.shardForRefIfOwner(d.ref, cur_tid) orelse return null;
    return .{
        .instance_id = found.meta.instance_id,
        .value = entryFromSlotValue(found.meta.instance_id, found.page.payloads[found.offset]) orelse return null,
        .borrowed = found.page.hasTag(found.offset),
        .reserved = false,
    };
}

/// Pin a live handle in the caller's already-admitted ValueShard without duplicating its backend value.
pub inline fn pinInShard(shard: *ValueShard, ctx: ActiveEngine.Context, handle: u64) ?SlotPin {
    const d = Codec.decode(handle) orelse return null;
    const found = shard.lookupLive(d.ref) orelse return null;
    switch (found.value) {
        .backend => |v| {
            if (found.page.pins[found.offset] == std.math.maxInt(u32)) return null;
            found.page.pins[found.offset] += 1;
            return .{
                .inner = .{
                    .shard = shard,
                    .page = found.page,
                    .page_id = d.page_id,
                    .offset = found.offset,
                    .value = found.value,
                    .tag = found.tag,
                },
                .page_id = d.page_id,
                .offset = found.offset,
                .value = v,
                .has_slot = true,
                .owns_materialized = false,
            };
        },
        else => |sv| return .{
            .inner = null,
            .page_id = d.page_id,
            .offset = found.offset,
            .value = materializeSlotValue(ctx, sv) orelse return null,
            .has_slot = false,
            .owns_materialized = true,
        },
    }
}

/// Store an unboxed scalar SlotValue directly on an owner-thread shard without touching backend APIs.
pub inline fn putScalarOnShard(shard: *ValueShard, scalar: SlotValue) ?u64 {
    const ref = shard.allocLive(scalar, false) catch return null;
    return Codec.encode(ref);
}

/// Store an owned backend value directly on an owner-thread shard without global locking.
pub inline fn putOwnedOnShard(shard: *ValueShard, value: ActiveEngine.Value) ?u64 {
    const ref = shard.allocLive(.{ .backend = value }, false) catch return null;
    return Codec.encode(ref);
}

/// Store an owned backend value. The caller transfers its reference here.
pub fn putOwned(instance_id: i32, value: ActiveEngine.Value) ?u64 {
    const shard = shardForInstance(instance_id) orelse return null;
    return putOwnedOnShard(shard, value);
}

pub const ReserveHandleError = paged_slab.ReserveError;

pub const CommitError = paged_slab.CommitError;

pub const ReservedHandle = struct {
    handle: u64,

    pub fn commit(self: ReservedHandle, owned: *OwnedValue) CommitError!void {
        const d = Codec.decode(self.handle) orelse return error.InvalidReservation;
        const backend_val = owned.borrow();
        try Dir.commitReservedSlot(d.ref, .{ .backend = backend_val });
        _ = owned.release();
    }

    pub fn cancel(self: ReservedHandle) void {
        const d = Codec.decode(self.handle) orelse return;
        Dir.cancelReservedSlot(d.ref);
    }
};

/// Reserve a handle and actual table slot in advance so publishing can never fail with out-of-memory or capacity race.
pub fn reserveHandle(instance_id: i32) ReserveHandleError!ReservedHandle {
    const ref = try Dir.reserveSlotForKey(instance_id);
    return .{ .handle = Codec.encode(ref) };
}

pub inline fn putBorrowedOnShard(shard: *ValueShard, value: ActiveEngine.Value) ?u64 {
    const ref = shard.allocLive(.{ .backend = value }, true) catch return null;
    return Codec.encode(ref);
}

/// Publish a callback-local view without acquiring a backend reference. The trampoline revokes it before returning to JavaScript; callers can retain it to obtain an ordinary owned handle.
pub fn putBorrowed(instance_id: i32, value: ActiveEngine.Value) ?u64 {
    const shard = shardForInstance(instance_id) orelse return null;
    return putBorrowedOnShard(shard, value);
}

pub fn revokeBorrowedOnShard(shard: *ValueShard, value: u64) void {
    const d = Codec.decode(value) orelse return;
    if (!d.tag) return;
    switch (shard.beginRevokeDeferredStamp(d.ref)) {
        .not_found, .deferred => {},
        .reclaim => shard.finishReclaim(d.page_id, d.offset),
    }
}

pub fn revokeBorrowed(value: u64) void {
    const d = Codec.decode(value) orelse return;
    if (!d.tag) return;
    const cur_tid: u64 = @intCast(std.Thread.getCurrentId());
    const found = Dir.shardForRefIfOwner(d.ref, cur_tid) orelse return;
    revokeBorrowedOnShard(found.shard, value);
}

fn takeOwnedFromLocation(shard: *ValueShard, ref: Dir.SlotRef, known_ctx: ?ActiveEngine.Context) ?Entry {
    return switch (shard.beginRevoke(ref)) {
        .not_found => null,
        .deferred => |blk| blk: {
            _ = blk;
            const page = Dir.pagePtr(ref.page_id) orelse break :blk null;
            const sv = page.payloads[ref.offset];
            if (sv != .backend) break :blk null;
            const ctx = known_ctx orelse (instance_map.getPtrs(shard.key) orelse break :blk null).ctx;
            const dup = validateDuplicatedValue(ctx, sv.backend, ActiveEngine.dupValue(ctx, sv.backend)) orelse break :blk null;
            break :blk .{
                .instance_id = shard.key,
                .value = dup,
                .borrowed = false,
                .reserved = false,
            };
        },
        .reclaim => |item| blk: {
            switch (item.value) {
                .backend => |backend_val| {
                    shard.finishReclaim(ref.page_id, ref.offset);
                    break :blk .{
                        .instance_id = shard.key,
                        .value = backend_val,
                        .borrowed = false,
                        .reserved = false,
                    };
                },
                else => |sv| {
                    defer shard.finishReclaim(ref.page_id, ref.offset);
                    const ctx = known_ctx orelse (instance_map.getPtrs(shard.key) orelse break :blk null).ctx;
                    const materialized = materializeSlotValue(ctx, sv) orelse break :blk null;
                    break :blk .{
                        .instance_id = shard.key,
                        .value = materialized,
                        .borrowed = false,
                        .reserved = false,
                    };
                },
            }
        },
    };
}

/// Remove an owned reference for transfer back into a backend callback.
pub fn takeOwned(value: u64) ?Entry {
    const h = Codec.decode(value) orelse return null;
    if (h.tag) return null;
    const cur_tid: u64 = @intCast(std.Thread.getCurrentId());
    const found = Dir.shardForRefIfOwner(h.ref, cur_tid) orelse return null;
    return takeOwnedFromLocation(found.shard, h.ref, null);
}

fn synthesizePrimitive(instance_id: i32, val: HyperValue) ?Entry {
    switch (val.view()) {
        .undefined => return .{ .instance_id = instance_id, .value = ActiveEngine.undefinedValue() },
        .null_value => return .{ .instance_id = instance_id, .value = ActiveEngine.nullValue() },
        .boolean => |b| {
            const ptrs = instance_map.getPtrs(instance_id) orelse return null;
            const v = validateCreatedValue(ptrs.ctx, ActiveEngine.newBoolVal(ptrs.ctx, b)) orelse return null;
            return .{ .instance_id = instance_id, .value = v };
        },
        .int32 => |i| {
            const ptrs = instance_map.getPtrs(instance_id) orelse return null;
            const v = validateCreatedValue(ptrs.ctx, ActiveEngine.newInt32Val(ptrs.ctx, i)) orelse return null;
            return .{ .instance_id = instance_id, .value = v };
        },
        .double => |d| {
            const ptrs = instance_map.getPtrs(instance_id) orelse return null;
            const v = validateCreatedValue(ptrs.ctx, ActiveEngine.newFloat64Val(ptrs.ctx, d)) orelse return null;
            return .{ .instance_id = instance_id, .value = v };
        },
        .sso => {
            const ptrs = instance_map.getPtrs(instance_id) orelse return null;
            var sso_buf: [6]u8 = undefined;
            const slice = sso_api.copyValidatedSso(val, &sso_buf) orelse return null;
            const v = validateCreatedValue(ptrs.ctx, ActiveEngine.newStringVal(ptrs.ctx, slice)) orelse return null;
            return .{ .instance_id = instance_id, .value = v };
        },
        .empty, .handle, .packed_handle, .malformed => return null,
    }
}

/// Validate handle ownership against expected_instance_id BEFORE mutating any slot, preventing callbacks from consuming foreign handles.
pub fn takeOwnedForCallback(expected_instance_id: i32, expected_ctx: ActiveEngine.Context, value: u64) union(enum) { ok: Entry, foreign, invalid } {
    const val = HyperValue{ .raw = value };
    if (val.isEmpty()) return .invalid;
    if (val.isHandle()) {
        const h = Codec.decode(value) orelse return .invalid;
        const cur_tid: u64 = @intCast(std.Thread.getCurrentId());
        const found = Dir.shardForRefIfOwner(h.ref, cur_tid) orelse {
            if (Dir.metaForLiveRef(h.ref)) |meta| {
                if (meta.instance_id != expected_instance_id) return .foreign;
            }
            return .invalid;
        };
        if (found.key != expected_instance_id) return .foreign;
        if (h.tag) return .invalid;
        return if (takeOwnedFromLocation(found.shard, h.ref, expected_ctx)) |entry|
            .{ .ok = entry }
        else
            .invalid;
    }
    return if (synthesizePrimitive(expected_instance_id, val)) |entry| .{ .ok = entry } else .invalid;
}

/// Remove an owned reference for transfer back into a backend callback, synthesizing an entry for unboxed primitives.
pub fn takeOwnedOrSynthesize(instance_id: i32, value: u64) ?Entry {
    const val = HyperValue{ .raw = value };
    if (val.isEmpty()) return null;
    if (val.isHandle()) return takeOwned(value);
    return synthesizePrimitive(instance_id, val);
}

pub fn freeTaken(entry: Entry) void {
    if (instance_map.getPtrs(entry.instance_id)) |ptrs| ActiveEngine.freeValue(ptrs.ctx, entry.value);
}

pub const RetainResult = union(enum) {
    ok: u64,
    stale,
    out_of_memory,
};

/// Duplicate a backend value from a pre-decoded SlotRef within an already-admitted shard.
pub inline fn retainRefInShardResult(shard: *ValueShard, ctx: ActiveEngine.Context, ref: Dir.SlotRef) RetainResult {
    const found = shard.lookupLive(ref) orelse return .stale;
    return switch (found.value) {
        .backend => |v| blk: {
            const duplicate = validateDuplicatedValue(ctx, v, ActiveEngine.dupValue(ctx, v)) orelse break :blk .out_of_memory;
            const h = putOwnedOnShard(shard, duplicate) orelse {
                ActiveEngine.freeValue(ctx, duplicate);
                break :blk .out_of_memory;
            };
            break :blk .{ .ok = h };
        },
        else => |sv| if (putScalarOnShard(shard, sv)) |h| .{ .ok = h } else .out_of_memory,
    };
}

pub inline fn retainRefInShard(shard: *ValueShard, ctx: ActiveEngine.Context, ref: Dir.SlotRef) RetainResult {
    return retainRefInShardResult(shard, ctx, ref);
}

/// Duplicate a backend value within an already-admitted shard and store the duplicate as a new handle.
pub fn retainInShard(shard: *ValueShard, ctx: ActiveEngine.Context, value: u64) ?u64 {
    const val = HyperValue{ .raw = value };
    if (val.isPrimitive()) return value;
    const d = Codec.decode(value) orelse return null;
    return switch (retainRefInShard(shard, ctx, d.ref)) {
        .ok => |h| h,
        .stale, .out_of_memory => null,
    };
}

/// Duplicate a backend value and store the duplicate as a new handle.
pub fn retainResult(value: u64) RetainResult {
    const val = HyperValue{ .raw = value };
    if (val.isPrimitive()) return .{ .ok = value };
    const d = Codec.decode(value) orelse return .stale;
    const cur_tid: u64 = @intCast(std.Thread.getCurrentId());
    const found = Dir.shardForRefIfOwner(d.ref, cur_tid) orelse return .stale;
    const sv = found.page.payloads[found.offset];
    if (sv != .backend) return if (putScalarOnShard(found.shard, sv)) |h| .{ .ok = h } else .out_of_memory;
    const ctx = (instance_map.getPtrs(found.meta.instance_id) orelse return .stale).ctx;
    const duplicate = validateDuplicatedValue(ctx, sv.backend, ActiveEngine.dupValue(ctx, sv.backend)) orelse return .out_of_memory;
    const h = putOwnedOnShard(found.shard, duplicate) orelse {
        ActiveEngine.freeValue(ctx, duplicate);
        return .out_of_memory;
    };
    return .{ .ok = h };
}

pub fn retain(value: u64) ?u64 {
    return switch (retainResult(value)) {
        .ok => |h| h,
        .stale, .out_of_memory => null,
    };
}

pub const RevokeRefResult = Dir.RevokeResult;

pub inline fn beginRevokeRef(shard: *ValueShard, ref: Dir.SlotRef) RevokeRefResult {
    return shard.beginRevoke(ref);
}

pub inline fn beginRevokeFastRef(shard: *ValueShard, ref: Dir.SlotRef) RevokeRefResult {
    return shard.beginRevokeDeferredStamp(ref);
}

pub inline fn publishReclaimingRef(shard: *ValueShard, ref: Dir.SlotRef) void {
    shard.publishReclaimingStamp(ref.page_id, ref.offset);
}

pub inline fn finishReclaimRef(shard: *ValueShard, ref: Dir.SlotRef) void {
    shard.finishReclaim(ref.page_id, ref.offset);
}

pub inline fn abortReclaimRef(shard: *ValueShard, ref: Dir.SlotRef, item: Dir.ReclaimedItem) void {
    shard.abortReclaim(ref, item);
}

/// Release a public owned SlotRef on an admitted shard, deferring freeValue until active_pins drops to zero.
pub inline fn releaseRefInShard(shard: *ValueShard, ctx: ActiveEngine.Context, ref: Dir.SlotRef) bool {
    if (ref.tag) return false;
    return switch (shard.beginRevokeDeferredStamp(ref)) {
        .not_found => false,
        .deferred => true,
        .reclaim => |item| blk: {
            if (item.value == .backend) {
                if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
                    if (!ActiveEngine.tryFreeNonFinal(item.value.backend)) {
                        shard.publishReclaimingStamp(ref.page_id, ref.offset);
                        ActiveEngine.freeValue(ctx, item.value.backend);
                    }
                } else {
                    shard.publishReclaimingStamp(ref.page_id, ref.offset);
                    ActiveEngine.freeValue(ctx, item.value.backend);
                }
            }
            shard.finishReclaim(ref.page_id, ref.offset);
            break :blk true;
        },
    };
}

/// Release a public owned handle on an admitted shard, deferring freeValue until active_pins drops to zero.
pub fn releaseInShard(shard: *ValueShard, ctx: ActiveEngine.Context, value: u64) bool {
    const d = Codec.decode(value) orelse return false;
    return releaseRefInShard(shard, ctx, d.ref);
}

pub fn release(value: u64) bool {
    const val = HyperValue{ .raw = value };
    if (val.isPrimitive()) return true;
    const d = Codec.decode(value) orelse return false;
    if (d.tag) return false;
    const cur_tid: u64 = @intCast(std.Thread.getCurrentId());
    const found = Dir.shardForRefIfOwner(d.ref, cur_tid) orelse return false;
    if (found.page.payloads[d.offset] != .backend) {
        return switch (found.shard.beginRevoke(d.ref)) {
            .not_found => false,
            .deferred => true,
            .reclaim => blk: {
                found.shard.finishReclaim(d.page_id, d.offset);
                break :blk true;
            },
        };
    }
    const ctx = (instance_map.getPtrs(found.meta.instance_id) orelse return false).ctx;
    return switch (found.shard.beginRevoke(d.ref)) {
        .not_found => false,
        .deferred => true,
        .reclaim => |item| blk: {
            if (item.value == .backend) ActiveEngine.freeValue(ctx, item.value.backend);
            found.shard.finishReclaim(d.page_id, d.offset);
            break :blk true;
        },
    };
}

pub fn isBorrowed(value: u64) bool {
    const meta = resolveMetadata(value) orelse return false;
    return meta.borrowed;
}

pub fn isReserved(value: u64) bool {
    const d = Codec.decode(value) orelse return false;
    return Dir.isReservedSlot(d.ref);
}

pub fn setSlotGenerationForTesting(handle: u64, generation: u25) ?u64 {
    if (!builtin.is_test) return null;
    const d = Codec.decode(handle) orelse return null;
    const cur_tid: u64 = @intCast(std.Thread.getCurrentId());
    if (Dir.shardForRefIfOwner(d.ref, cur_tid) == null) return null;
    const updated = Dir.setSlotGenerationForTesting(d.ref, generation) orelse return null;
    return Codec.encode(updated);
}

test "api_value: handle reservation, commit, cancel, and access invariants" {
    init(std.testing.allocator);
    defer deinit();

    const instance_id: i32 = 98_765;
    // Create through raw Directory when no EngineInstance exists in isolated unit test.
    const shard = Dir.createShard(std.testing.allocator, instance_id, .{
        .instance_id = instance_id,
        .engine_generation = 0,
        .owner_thread_id = @intCast(std.Thread.getCurrentId()),
    }).?;
    _ = shard;
    defer dropInstance(instance_id);

    const reserved = try reserveHandle(instance_id);
    try std.testing.expect(reserved.handle != 0);
    try std.testing.expect(get(reserved.handle) == null);
    try std.testing.expect(instanceFor(reserved.handle) == null);
    try std.testing.expect(!release(reserved.handle));
    try std.testing.expect(takeOwned(reserved.handle) == null);

    var owned = OwnedValue.init(undefined, ActiveEngine.nullValue());
    try reserved.commit(&owned);

    const entry = get(reserved.handle);
    try std.testing.expect(entry != null);
    try std.testing.expect(!entry.?.reserved);
    try std.testing.expectEqual(instance_id, entry.?.instance_id);

    const taken = takeOwned(reserved.handle);
    try std.testing.expect(taken != null);
    try std.testing.expectEqual(instance_id, taken.?.instance_id);
    try std.testing.expect(get(reserved.handle) == null);

    const reserved2 = try reserveHandle(instance_id);
    try std.testing.expect(reserved2.handle != 0);
    reserved2.cancel();
    try std.testing.expect(get(reserved2.handle) == null);
    try std.testing.expect(takeOwned(reserved2.handle) == null);

    const reserved3 = try reserveHandle(instance_id);
    dropInstance(instance_id);
    reserved3.cancel();
    try std.testing.expect(get(reserved3.handle) == null);

    var dead_owned = OwnedValue.init(undefined, ActiveEngine.nullValue());
    try std.testing.expectError(error.InvalidReservation, reserved3.commit(&dead_owned));
    try std.testing.expect(retain(reserved.handle) == null);

    deinit();
    try std.testing.expectError(error.RegistryUnavailable, reserved.commit(&dead_owned));
    init(std.testing.allocator);
}

test "api_value: concurrent ensureInitialized is idempotent and preserves registrations" {
    init(std.testing.allocator);
    defer deinit();

    const Worker = struct {
        fn run(alloc: std.mem.Allocator) void {
            var i: usize = 0;
            while (i < 50) : (i += 1) {
                _ = ensureInitialized(alloc);
            }
        }
    };

    const thread1 = try std.Thread.spawn(.{}, Worker.run, .{std.testing.allocator});
    const thread2 = try std.Thread.spawn(.{}, Worker.run, .{std.testing.allocator});
    const thread3 = try std.Thread.spawn(.{}, Worker.run, .{std.testing.allocator});

    Worker.run(std.testing.allocator);

    thread1.join();
    thread2.join();
    thread3.join();

    try std.testing.expect(isInitialized());
    const instance_id: i32 = 12_345;
    _ = Dir.createShard(std.testing.allocator, instance_id, .{
        .instance_id = instance_id,
        .engine_generation = 0,
        .owner_thread_id = @intCast(std.Thread.getCurrentId()),
    }).?;
    defer dropInstance(instance_id);
    try std.testing.expect(isOwner(instance_id));
}

test "api_value: distinct instances sharing 12-bit id residue remain isolated and pinned slots defer reclaim across page growth" {
    init(std.testing.allocator);
    defer deinit();

    const id1: i32 = 1;
    const id2: i32 = 4097;
    const tid: u64 = @intCast(std.Thread.getCurrentId());
    const shard1 = Dir.createShard(std.testing.allocator, id1, .{ .instance_id = id1, .engine_generation = 0, .owner_thread_id = tid }).?;
    defer dropInstance(id1);
    _ = Dir.createShard(std.testing.allocator, id2, .{ .instance_id = id2, .engine_generation = 0, .owner_thread_id = tid }).?;
    defer dropInstance(id2);

    const h1 = putOwned(id1, ActiveEngine.nullValue()) orelse return error.OutOfMemory;
    const h2 = putOwned(id2, ActiveEngine.nullValue()) orelse return error.OutOfMemory;
    try std.testing.expectEqual(@as(?i32, id1), instanceFor(h1));
    try std.testing.expectEqual(@as(?i32, id2), instanceFor(h2));

    const pin = pinInShard(shard1, undefined, h1) orelse return error.TestUnexpectedResult;
    const page = Dir.pagePtr(pin.page_id).?;
    try std.testing.expectEqual(@as(u32, 1), page.pins[pin.offset]);
    Dir.markRevokedAndStamp(page, pin.offset, page.generations[pin.offset], false);
    try std.testing.expect(get(h1) == null);

    var handles: [SLOTS_PER_PAGE + 8]u64 = undefined;
    for (&handles) |*slot_h| {
        slot_h.* = putOwnedOnShard(shard1, ActiveEngine.nullValue()) orelse return error.OutOfMemory;
        const dec = decodeHandle(slot_h.*).?;
        try std.testing.expect(!(dec.page_id == pin.page_id and dec.offset == pin.offset));
    }

    Dir.restoreLiveAndDecrementPinForTesting(page, pin.offset);
}

test "api_value: same-id recreate invalidates prior handles and max generation retires slot" {
    init(std.testing.allocator);
    defer deinit();

    const id: i32 = 17;
    const tid: u64 = @intCast(std.Thread.getCurrentId());
    _ = Dir.createShard(std.testing.allocator, id, .{ .instance_id = id, .engine_generation = 0, .owner_thread_id = tid }).?;
    const h_old = putOwned(id, ActiveEngine.nullValue()) orelse return error.OutOfMemory;
    try std.testing.expect(get(h_old) != null);
    dropInstance(id);

    _ = Dir.createShard(std.testing.allocator, id, .{ .instance_id = id, .engine_generation = 0, .owner_thread_id = tid }).?;
    defer dropInstance(id);
    const h_new = putOwned(id, ActiveEngine.nullValue()) orelse return error.OutOfMemory;
    try std.testing.expect(get(h_old) == null);
    try std.testing.expect(get(h_new) != null);
    const h_max = setSlotGenerationForTesting(h_new, MAX_GENERATION) orelse return error.TestUnexpectedResult;
    const taken = takeOwned(h_max);
    try std.testing.expect(taken != null);
    try std.testing.expect(get(h_max) == null);

    const h_next = putOwned(id, ActiveEngine.nullValue()) orelse return error.OutOfMemory;
    const dec_prev = decodeHandle(h_max).?;
    const dec_next = decodeHandle(h_next).?;
    try std.testing.expect(!(dec_prev.page_id == dec_next.page_id and dec_prev.offset == dec_next.offset));
}

test "api_value: foreign thread rejects live handles via static metadata without mutating slot" {
    init(std.testing.allocator);
    defer deinit();

    const id: i32 = 23;
    const tid: u64 = @intCast(std.Thread.getCurrentId());
    _ = Dir.createShard(std.testing.allocator, id, .{ .instance_id = id, .engine_generation = 1, .owner_thread_id = tid }).?;
    defer dropInstance(id);

    const h_owned = putOwned(id, ActiveEngine.nullValue()) orelse return error.OutOfMemory;
    const h_borrowed = putBorrowed(id, ActiveEngine.nullValue()) orelse return error.OutOfMemory;
    const d_owned = decodeHandleRef(h_owned).?;
    const d_borrowed = decodeHandleRef(h_borrowed).?;

    const Ctx = struct {
        owned: u64,
        borrowed: u64,
        expected_id: i32,
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    };
    var ctx = Ctx{ .owned = h_owned, .borrowed = h_borrowed, .expected_id = id };

    const worker = try std.Thread.spawn(.{}, struct {
        fn run(c: *Ctx) void {
            if (get(c.owned) != null) c.failed.store(true, .release);
            if (get(c.borrowed) != null) c.failed.store(true, .release);
            if (retain(c.owned) != null) c.failed.store(true, .release);
            if (release(c.owned)) c.failed.store(true, .release);
            if (takeOwned(c.owned) != null) c.failed.store(true, .release);
            revokeBorrowed(c.borrowed);
            switch (takeOwnedForCallback(c.expected_id, undefined, c.owned)) {
                .invalid => {},
                else => c.failed.store(true, .release),
            }
            switch (takeOwnedForCallback(c.expected_id + 1, undefined, c.owned)) {
                .foreign => {},
                else => c.failed.store(true, .release),
            }
        }
    }.run, .{&ctx});
    worker.join();

    try std.testing.expect(!ctx.failed.load(.acquire));
    try std.testing.expect(Dir.resolveMetadata(d_owned.ref) != null);
    try std.testing.expect(Dir.resolveMetadata(d_borrowed.ref) != null);
    try std.testing.expect(get(h_owned) != null);
    try std.testing.expect(get(h_borrowed) != null);
}
