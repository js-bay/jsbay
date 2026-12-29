//! Install pointer+length host functions on Escargot/Hermes globals (engine_thread hostInstall). Same HostValue ABI as QuickJS/JSC host_abi; trampoline uses ActiveEngine makeNativeFunction.
//!
//! Escargot: Context is thread-affine (Shell creates VM per worker thread). Creating Context on the calling thread then evaluating host globals on the engine thread SEGV's in AtomicString/GC. hostInstall is same-thread only on Escargot: refuse when the engine thread is already running; threadStart refuses if hosts are already installed. Full "create Context on ET" would be a large lifecycle refactor — diminishing returns.

const std = @import("std");
const sync = @import("wake_loop");
const backend = @import("../backend.zig");
const instance_map = @import("../runtime/instance_map.zig");
const host_value = @import("host_value.zig");

const Binding = struct {
    allocator: std.mem.Allocator,
    instance_id: i32,
    func: host_value.HostFn,
    user_data: ?*anyopaque,
    name: [:0]u8,
    alive: bool,
};

const Gen = switch (@bitSizeOf(usize)) {
    64 => u32,
    32 => u16,
    else => @compileError("unsupported pointer width"),
};
const slot_bits = @bitSizeOf(Gen);
const slot_mask: usize = (@as(usize, 1) << slot_bits) - 1;
const max_gen: Gen = std.math.maxInt(Gen);

const SlotEntry = struct {
    binding: ?*Binding = null,
    generation: Gen = 1,
    next_free: ?usize = null,
};

const DecodedToken = struct {
    slot: usize,
    generation: Gen,
};

fn packToken(slot: usize, generation: Gen) usize {
    return (@as(usize, generation) << slot_bits) | slot;
}

fn unpackToken(token: usize) DecodedToken {
    return .{
        .slot = token & slot_mask,
        .generation = @intCast(token >> slot_bits),
    };
}

var mutex: sync.Mutex = .{};
// Process-global slot table uses a fixed lifetime allocator while each Binding uses its instance allocator.
const slots_allocator: std.mem.Allocator = std.heap.c_allocator;
var slots: std.ArrayList(SlotEntry) = .empty;
var free_head: ?usize = null;

/// True when this instance still has a live spike_host_abi binding.
pub fn hasBindings(instance_id: i32) bool {
    mutex.lock();
    defer mutex.unlock();
    for (slots.items) |entry| {
        const binding = entry.binding orelse continue;
        if (binding.instance_id == instance_id and binding.alive) return true;
    }
    return false;
}

pub fn install(
    instance_id: i32,
    name: []const u8,
    func: host_value.HostFn,
    user_data: ?*anyopaque,
) bool {
    if (comptime !backend.isSpikeBackend(backend.active_backend) and !backend.isJsvmBackend(backend.active_backend)) return false;
    const inst = instance_map.getInstance(instance_id) orelse return false;
    const alloc = inst.allocator;
    const ptrs = instance_map.getPtrs(instance_id) orelse return false;
    const ctx = ptrs.ctx;

    const name_z = alloc.allocSentinel(u8, name.len, 0) catch return false;
    @memcpy(name_z, name);

    const binding = alloc.create(Binding) catch {
        alloc.free(name_z);
        return false;
    };
    binding.* = .{
        .allocator = alloc,
        .instance_id = instance_id,
        .func = func,
        .user_data = user_data,
        .name = name_z,
        .alive = true,
    };

    mutex.lock();
    const slot_info: DecodedToken = blk: {
        if (free_head) |idx| {
            free_head = slots.items[idx].next_free;
            slots.items[idx].next_free = null;
            slots.items[idx].binding = binding;
            break :blk .{ .slot = idx, .generation = slots.items[idx].generation };
        }
        const idx = slots.items.len;
        if (idx > slot_mask) {
            mutex.unlock();
            alloc.free(name_z);
            alloc.destroy(binding);
            return false;
        }
        slots.append(slots_allocator, .{ .binding = binding, .generation = 1, .next_free = null }) catch {
            mutex.unlock();
            alloc.free(name_z);
            alloc.destroy(binding);
            return false;
        };
        break :blk .{ .slot = idx, .generation = 1 };
    };
    mutex.unlock();

    const ud: ?*anyopaque = @ptrFromInt(packToken(slot_info.slot, slot_info.generation));
    const js_fn = backend.ActiveEngine.makeNativeFunction(ctx, name, &trampoline, ud) orelse {
        killSlot(slot_info.slot, slot_info.generation);
        return false;
    };
    const global = backend.ActiveEngine.getGlobalObject(ctx);
    // defineDataProperty: Escargot/Hermes both refuse non-configurable globals (e.g. Infinity). Checking the op result and killSlot on failure keeps hasBindings/threadStart honest. (Hermes setProperty is sloppy-Put and can silently "succeed" without replacing Infinity.)
    const installed = backend.ActiveEngine.defineDataProperty(ctx, global, name_z.ptr, js_fn, true);
    backend.ActiveEngine.freeValue(ctx, js_fn);
    backend.ActiveEngine.freeValue(ctx, global);
    if (!installed) {
        killSlot(slot_info.slot, slot_info.generation);
        return false;
    }
    return true;
}

fn retireSlotLocked(slot: usize, entry: *SlotEntry, binding: *Binding) void {
    binding.alive = false;
    binding.allocator.free(binding.name);
    binding.allocator.destroy(binding);
    entry.binding = null;
    if (entry.generation < max_gen) {
        entry.generation += 1;
        entry.next_free = free_head;
        free_head = slot;
    }
}

pub fn releaseInstance(instance_id: i32) void {
    mutex.lock();
    defer mutex.unlock();
    for (slots.items, 0..) |*entry, slot| {
        const binding = entry.binding orelse continue;
        if (binding.instance_id != instance_id) continue;
        retireSlotLocked(slot, entry, binding);
    }
}

fn killSlot(slot: usize, generation: Gen) void {
    mutex.lock();
    defer mutex.unlock();
    if (slot >= slots.items.len) return;
    const entry = &slots.items[slot];
    if (entry.generation != generation) return;
    const binding = entry.binding orelse return;
    retireSlotLocked(slot, entry, binding);
}

const CopiedCall = struct {
    func: host_value.HostFn,
    user_data: ?*anyopaque,
    instance_id: i32,
};

fn lookup(slot: usize, generation: Gen) ?CopiedCall {
    mutex.lock();
    defer mutex.unlock();
    if (slot >= slots.items.len) return null;
    const entry = &slots.items[slot];
    if (entry.generation != generation) return null;
    const binding = entry.binding orelse return null;
    if (!binding.alive) return null;
    return .{
        .func = binding.func,
        .user_data = binding.user_data,
        .instance_id = binding.instance_id,
    };
}

fn throwMsg(ctx: backend.ActiveEngine.Context, message: [*:0]const u8) backend.ActiveEngine.Value {
    if (comptime backend.active_backend == .escargot) {
        @import("../backend/escargot/c_api.zig").escargot_throw(ctx, message);
        return null;
    }
    if (comptime backend.active_backend == .hermes) {
        @import("../backend/hermes/c_api.zig").hermes_throw(ctx, message);
        return null;
    }
    if (comptime backend.active_backend == .jsvm) {
        @import("../backend/jsvm/c_api.zig").jsvm_throw(ctx, message);
        return null;
    }
    if (comptime backend.active_backend == .v8) {
        @import("../backend/v8/c_api.zig").v8_throw(ctx, message);
        return null;
    }
    return null;
}

fn trampoline(
    ctx: backend.ActiveEngine.Context,
    _: backend.ActiveEngine.Value,
    args: ?[*]const backend.ActiveEngine.Value,
    argc: usize,
    user_data: ?*anyopaque,
) callconv(.c) backend.ActiveEngine.Value {
    const token = @intFromPtr(user_data orelse return throwMsg(ctx, "host binding is gone"));
    if (token == 0) return throwMsg(ctx, "host binding is gone");
    const decoded = unpackToken(token);
    const call = lookup(decoded.slot, decoded.generation) orelse return throwMsg(ctx, "host binding is gone");

    const call_alloc = if (instance_map.getInstance(call.instance_id)) |inst| inst.allocator else return throwMsg(ctx, "host binding is gone");
    var small: [8]host_value.HostValue = undefined;
    var owned_strings: [8]?[]u8 = @splat(null);
    var heap_args: ?[]host_value.HostValue = null;
    var heap_strs: ?[]?[]u8 = null;
    defer {
        if (heap_strs) |hs| {
            for (hs) |s| if (s) |b| call_alloc.free(b);
            call_alloc.free(hs);
        } else {
            for (owned_strings) |s| if (s) |b| call_alloc.free(b);
        }
        if (heap_args) |ha| call_alloc.free(ha);
    }

    const hv: []host_value.HostValue = if (argc <= small.len)
        small[0..argc]
    else blk: {
        heap_args = call_alloc.alloc(host_value.HostValue, argc) catch
            return throwMsg(ctx, "out of memory");
        break :blk heap_args.?;
    };
    const strs: []?[]u8 = if (argc <= owned_strings.len)
        owned_strings[0..argc]
    else blk: {
        heap_strs = call_alloc.alloc(?[]u8, argc) catch
            return throwMsg(ctx, "out of memory");
        @memset(heap_strs.?, null);
        break :blk heap_strs.?;
    };

    var i: usize = 0;
    while (i < argc) : (i += 1) {
        host_value.clear(&hv[i]);
        strs[i] = null;
        const val = if (args) |a| a[i] else null;
        if (backend.ActiveEngine.isNumber(ctx, val)) {
            if (backend.ActiveEngine.toFloat64(ctx, val)) |number| {
                hv[i] = .{
                    .tag = host_value.tag_number,
                    .reserved = 0,
                    .number = number,
                    .ptr = null,
                    .len = 0,
                };
            }
        } else if (backend.ActiveEngine.isString(ctx, val)) {
            const bytes = backend.ActiveEngine.valueToStringAlloc(call_alloc, ctx, val) orelse
                return throwMsg(ctx, "out of memory");
            strs[i] = bytes;
            hv[i] = .{
                .tag = host_value.tag_string,
                .reserved = 0,
                .number = 0,
                .ptr = bytes.ptr,
                .len = bytes.len,
            };
        }
    }

    var out: host_value.HostValue = undefined;
    host_value.clear(&out);
    const argv_ptr: ?[*]const host_value.HostValue = if (argc == 0) null else hv.ptr;
    const argc_u32 = std.math.cast(u32, argc) orelse return throwMsg(ctx, "too many arguments");
    const rc = call.func(call.instance_id, call.user_data, argc_u32, argv_ptr, &out);
    if (rc != 0) return throwMsg(ctx, "host function failed");

    // See runtime_control.softRearmHermesStopAfterHost — peel destroy-defer on Hermes.
    @import("../runtime/runtime_control.zig").softRearmHermesStopAfterHost(call.instance_id);

    return switch (out.tag) {
        host_value.tag_undefined => backend.ActiveEngine.undefinedValue(),
        host_value.tag_number => @import("api_value.zig").validateCreatedValue(ctx, backend.ActiveEngine.newFloat64Val(ctx, out.number)) orelse throwMsg(ctx, "out of memory"),
        host_value.tag_string => blk: {
            const slice: []const u8 = if (out.len == 0 or out.ptr == null)
                ""
            else
                out.ptr.?[0..out.len];
            break :blk @import("api_value.zig").validateCreatedValue(ctx, backend.ActiveEngine.newStringVal(ctx, slice)) orelse throwMsg(ctx, "out of memory");
        },
        else => backend.ActiveEngine.undefinedValue(),
    };
}

test "spike_host_abi: stale killSlot generation cannot retire reused slot" {
    const Dummy = struct {
        fn call(_: i32, _: ?*anyopaque, _: u32, _: ?[*]const host_value.HostValue, _: *host_value.HostValue) callconv(.c) c_int {
            return 0;
        }
    };
    const alloc = std.testing.allocator;
    const saved_slots = slots;
    const saved_free_head = free_head;
    slots = .empty;
    free_head = null;
    defer {
        slots.deinit(alloc);
        slots = saved_slots;
        free_head = saved_free_head;
    }
    const b1 = try alloc.create(Binding);
    b1.* = .{ .allocator = alloc, .instance_id = 9001, .name = try alloc.dupeSentinel(u8, "f1", 0), .func = Dummy.call, .user_data = null, .alive = true };
    mutex.lock();
    const slot_idx = slots.items.len;
    try slots.append(alloc, .{ .binding = b1, .generation = 1, .next_free = null });
    mutex.unlock();

    releaseInstance(9001);

    const b2 = try alloc.create(Binding);
    b2.* = .{ .allocator = alloc, .instance_id = 9002, .name = try alloc.dupeSentinel(u8, "f2", 0), .func = Dummy.call, .user_data = null, .alive = true };
    mutex.lock();
    const reused_slot = free_head.?;
    free_head = slots.items[reused_slot].next_free;
    slots.items[reused_slot].binding = b2;
    slots.items[reused_slot].next_free = null;
    const new_gen = slots.items[reused_slot].generation;
    mutex.unlock();

    try std.testing.expectEqual(slot_idx, reused_slot);
    try std.testing.expectEqual(@as(Gen, 2), new_gen);
    // Stale rollback from the previous occupant must be a no-op.
    killSlot(reused_slot, 1);
    try std.testing.expect(lookup(reused_slot, new_gen) != null);
    // Matching generation retires the new binding cleanly.
    killSlot(reused_slot, new_gen);
    try std.testing.expect(lookup(reused_slot, new_gen) == null);
}
