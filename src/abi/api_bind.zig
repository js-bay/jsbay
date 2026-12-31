//! Native-function bridge for the typed public C ABI.
//!
//! Bindings deliberately survive replacement of their global property: an old function can still be held by JavaScript.  They are released only during runtime teardown, after no callback can remain on the JS stack.

const std = @import("std");
const backend_native = @import("../backend.zig").native;
const sync = @import("wake_loop");
const backend = @import("../backend.zig");
const api_value = @import("api_value.zig");
const local_scope = @import("local_scope.zig");
const instance_map = @import("../runtime/instance_map.zig");
const engine_thread = @import("../runtime/owner_admission.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const jsc_val_mod = backend_native.jsc_value;
const qjs = backend.ActiveEngineModule.qjs;
const jsc = backend_native.jsc_c;

pub const Callback = *const fn (i32, ?*anyopaque, u64, usize, ?[*]const u64, *u64, *u64) callconv(.c) c_int;
pub const LocalCallback = local_scope.LocalCallback;
pub const LocalF64Callback = *const fn (?*anyopaque, usize, ?[*]const f64, *f64) callconv(.c) c_int;
pub const Finalize = *const fn (?*anyopaque) callconv(.c) void;

pub const Binding = struct {
    instance_id: i32,
    allocator: std.mem.Allocator,
    shard: ?*api_value.ValueShard = null,
    inst: ?*instance_map.EngineInstance = null,
    thread_state: ?*engine_thread.InstanceThreadState = null,
    callback: ?Callback = null,
    local_callback: ?LocalCallback = null,
    f64_callback: ?LocalF64Callback = null,
    user_data: ?*anyopaque,
    finalize: ?Finalize,
    name: [:0]u8,
    alive: bool = true,
    committed: bool = false,
    aborted: bool = false,
    retired: bool = false,
    slot_id: usize = 0,
    function_key: usize = 0,
    vm_ctx: ?backend.ActiveEngine.Context = null,
    // JSC bindings own a root distinct from the caller-owned return Value.
    jsc_root: ?backend.ActiveEngine.Value = null,
};

pub const Installed = struct { function: backend.ActiveEngine.Value, binding: *Binding };
pub const InstallResult = union(enum) { installed: Installed, exception: backend.ActiveEngine.Value, out_of_memory };

var mutex: sync.Mutex = .{};
var initialized = std.atomic.Value(bool).init(false);
var registry_allocator: ?std.mem.Allocator = null;
const SlotEntry = union(enum) {
    empty,
    active: *Binding,
    // Failed publish attempts can leave an escaped JS function referencing this slot index;
    // keep the slot tombstoned until the owning instance is destroyed.
    tombstone: i32,
};
var bindings: std.ArrayList(SlotEntry) = .empty;
var jsc_bindings: std.AutoHashMapUnmanaged(usize, *Binding) = .{};

pub fn ensureInitialized(allocator: std.mem.Allocator) void {
    if (initialized.load(.acquire)) return;
    mutex.lock();
    defer mutex.unlock();
    if (registry_allocator == null) registry_allocator = allocator;
    initialized.store(true, .release);
}
var binding_epoch = @import("../platform/atomic64.zig").Value(u64).init(1);
const INLINE_HANDLES_CAP: usize = 8;
const TL_CACHE_SIZE: usize = 64;

const BindingCache = struct {
    epoch: u64 = 0,
    tags: [TL_CACHE_SIZE]usize = std.mem.zeroes([TL_CACHE_SIZE]usize),
    bindings: [TL_CACHE_SIZE]*const Binding = undefined,
};

threadlocal var tl_jsc: BindingCache = .{};
threadlocal var tl_qjs: BindingCache = .{};

fn lookupJscBinding(key: usize) ?*const Binding {
    const epoch = binding_epoch.load(.acquire);
    const cache = &tl_jsc;
    if (cache.epoch != epoch) {
        @memset(&cache.tags, 0);
        cache.epoch = epoch;
    }
    const idx = (key >> 4) & (TL_CACHE_SIZE - 1);
    if (cache.tags[idx] == key) {
        const cached = cache.bindings[idx];
        if (cached.alive and cached.committed) return cached;
    }
    mutex.lock();
    defer mutex.unlock();
    const item = jsc_bindings.get(key) orelse return null;
    if (!item.alive or !item.committed) return null;
    if (binding_epoch.load(.acquire) == cache.epoch) {
        cache.tags[idx] = key;
        cache.bindings[idx] = item;
    }
    return item;
}

inline fn lookupQjsBindingPtr(slot: usize) ?*const Binding {
    const epoch = binding_epoch.load(.acquire);
    const cache = &tl_qjs;
    if (cache.epoch != epoch) {
        @memset(&cache.tags, 0);
        cache.epoch = epoch;
    }
    const tag = slot +% 1;
    const idx = slot & (TL_CACHE_SIZE - 1);
    if (tag != 0 and cache.tags[idx] == tag) {
        const cached = cache.bindings[idx];
        if (cached.alive and cached.committed) return cached;
    }
    mutex.lock();
    defer mutex.unlock();
    const item: ?*Binding = if (slot < bindings.items.len) switch (bindings.items[slot]) {
        .active => |b| b,
        .empty, .tombstone => null,
    } else null;
    const active = item orelse return null;
    if (!active.alive or !active.committed) return null;
    if (tag != 0 and binding_epoch.load(.acquire) == cache.epoch) {
        cache.tags[idx] = tag;
        cache.bindings[idx] = active;
    }
    return active;
}

fn lookupQjsBinding(slot: usize) ?Binding {
    return if (lookupQjsBindingPtr(slot)) |item| item.* else null;
}

fn statusException(ctx: backend.ActiveEngine.Context, message: [*:0]const u8) backend.ActiveEngine.Value {
    _ = backend.ActiveEngineModule.qjs.JS_ThrowTypeError(ctx, message);
    return backend.ActiveEngineModule.c_api.JS_EXCEPTION;
}

pub fn install(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, callback: Callback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    return installImpl(alloc, id, ctx, name, callback, null, null, user_data, finalize);
}

pub fn installLocal(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, local_callback: LocalCallback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    return installImpl(alloc, id, ctx, name, null, local_callback, null, user_data, finalize);
}

pub fn installLocalF64(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, f64_callback: LocalF64Callback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    return installImpl(alloc, id, ctx, name, null, null, f64_callback, user_data, finalize);
}

fn installImpl(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, callback: ?Callback, local_callback: ?LocalCallback, f64_callback: ?LocalF64Callback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    ensureInitialized(alloc);
    if (comptime backend.active_traits.uses_jsc_c_api) return jscInstall(alloc, id, ctx, name, callback, local_callback, f64_callback, user_data, finalize);
    if (comptime backend.active_traits.uses_bridge_local_bind) {
        return spikeInstallEx(alloc, id, ctx, name, callback, local_callback, f64_callback, user_data, finalize);
    }
    if (comptime backend.isSpikeBackend(backend.active_backend)) {
        return spikeInstallEx(alloc, id, ctx, name, callback, local_callback, f64_callback, user_data, finalize);
    }
    if (comptime !backend.active_traits.uses_quickjs_c_api) {
        _ = .{ alloc, id, ctx, name, callback, local_callback, f64_callback, user_data, finalize };
        return .out_of_memory;
    }
    const m = backend.ActiveEngineModule;
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return .out_of_memory;
    const binding = alloc.create(Binding) catch {
        alloc.free(name_z);
        return .out_of_memory;
    };
    binding.* = .{
        .instance_id = id,
        .allocator = alloc,
        .shard = api_value.shardForInstance(id),
        .inst = instance_map.getInstance(id),
        .thread_state = engine_thread.threadStateForFastPath(id),
        .callback = callback,
        .local_callback = local_callback,
        .f64_callback = f64_callback,
        .user_data = user_data,
        .finalize = finalize,
        .name = name_z,
        .vm_ctx = ctx,
    };
    mutex.lock();
    const slot = blk: {
        for (bindings.items, 0..) |*entry, idx| {
            if (entry.* == .empty) {
                entry.* = .{ .active = binding };
                break :blk idx;
            }
        }
        const next = bindings.items.len;
        if (next > std.math.maxInt(i32)) {
            mutex.unlock();
            alloc.free(name_z);
            alloc.destroy(binding);
            return .out_of_memory;
        }
        const reg_alloc = registry_allocator orelse alloc;
        bindings.append(reg_alloc, .{ .active = binding }) catch {
            mutex.unlock();
            alloc.free(name_z);
            alloc.destroy(binding);
            return .out_of_memory;
        };
        break :blk next;
    };
    binding.slot_id = slot;
    mutex.unlock();

    // QuickJS stores the magic parameter in int16_t; fall back to closure func_data above INT16_MAX.
    const function = if (f64_callback != null and slot <= std.math.maxInt(i16))
        m.c_api.jsbay_qjs_JS_NewCFunctionMagic(ctx, &localF64MagicTrampoline, name_z.ptr, 0, m.qjs.JS_CFUNC_generic_magic, @intCast(slot))
    else if (local_callback != null and slot <= std.math.maxInt(i16))
        m.c_api.jsbay_qjs_JS_NewCFunctionMagic(ctx, &localMagicTrampoline, name_z.ptr, 0, m.qjs.JS_CFUNC_generic_magic, @intCast(slot))
    else blk: {
        const data = m.c_api.jsbay_qjs_JS_NewInt32(ctx, @intCast(slot));
        if (m.c_api.jsIsException(data)) {
            m.c_api.jsbay_qjs_JS_FreeValue(ctx, m.qjs.JS_GetException(ctx));
            kill(slot);
            return .out_of_memory;
        }
        defer m.c_api.jsbay_qjs_JS_FreeValue(ctx, data);
        break :blk m.c_api.jsbay_qjs_JS_NewCFunctionData(ctx, &trampoline, name_z.ptr, 0, data);
    };
    if (m.c_api.jsIsException(function)) {
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, m.qjs.JS_GetException(ctx));
        kill(slot);
        return .out_of_memory;
    }
    const global = m.qjs.JS_GetGlobalObject(ctx);
    const function_copy = m.c_api.jsbay_qjs_JS_DupValue(ctx, function);
    if (m.qjs.JS_SetPropertyStr(ctx, global, name_z.ptr, function_copy) < 0) {
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, global);
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, function);
        tombstone(slot);
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    const published = m.qjs.JS_GetPropertyStr(ctx, global, name_z.ptr);
    if (m.c_api.jsIsException(published)) {
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, global);
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, function);
        tombstone(slot);
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    const matches = m.weak.jsbay_qjsStrictEqual(ctx, published, function);
    m.c_api.jsbay_qjs_JS_FreeValue(ctx, published);
    if (!matches) {
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, global);
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, function);
        tombstone(slot);
        _ = m.qjs.JS_ThrowTypeError(ctx, "native binding was not published");
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    m.c_api.jsbay_qjs_JS_FreeValue(ctx, global);
    return .{ .installed = .{ .function = function, .binding = binding } };
}

fn releaseJscRoot(binding: *Binding) void {
    if (comptime !backend.active_traits.uses_jsc_c_api) return;
    const ctx = binding.vm_ctx orelse return;
    const root = binding.jsc_root orelse return;
    binding.jsc_root = null;
    backend_native.jsc.jsc.JSValueUnprotect(@ptrCast(ctx), root);
}

fn destroyBinding(binding: *Binding, run_finalize: bool) void {
    releaseJscRoot(binding);
    if (run_finalize and binding.committed) if (binding.finalize) |finalize| finalize(binding.user_data);
    binding.allocator.free(binding.name);
    binding.allocator.destroy(binding);
}

fn addBinding(binding: *Binding) ?usize {
    mutex.lock();
    defer mutex.unlock();
    for (bindings.items, 0..) |*entry, idx| {
        if (entry.* == .empty) {
            entry.* = .{ .active = binding };
            return idx;
        }
    }
    const slot = bindings.items.len;
    if (slot > std.math.maxInt(i32)) return null;
    const reg_alloc = registry_allocator orelse binding.allocator;
    bindings.append(reg_alloc, .{ .active = binding }) catch return null;
    return slot;
}

fn spikeThrow(ctx: backend.ActiveEngine.Context, message: [*:0]const u8) backend.ActiveEngine.Value {
    if (comptime backend.active_backend == .escargot) {
        backend_native.escargot.escargot_throw(ctx, message);
        return null;
    }
    if (comptime backend.active_backend == .hermes) backend_native.hermes.hermes_throw(ctx, message);
    if (comptime backend.active_backend == .jsvm) backend_native.jsvm.jsvm_throw(ctx, message);
    if (comptime backend.active_backend == .v8) backend_native.v8.v8_throw(ctx, message);
    return null;
}

fn spikeThrowValue(ctx: backend.ActiveEngine.Context, exception: backend.ActiveEngine.Value) backend.ActiveEngine.Value {
    if (comptime backend.active_traits.uses_spike_throw) {
        if (comptime backend.active_backend == .escargot) {
            backend_native.escargot.escargot_throw_value(ctx, exception);
        } else if (comptime backend.active_backend == .v8) {
            const api = backend_native.v8;
            if (!api.v8_take_throw_value(ctx, exception)) {
                backend.ActiveEngine.freeValue(ctx, exception);
                api.v8_throw_static(ctx, "native callback exception transfer failed");
            }
        } else if (comptime backend.active_backend == .hermes) {
            const api = backend_native.hermes;
            if (!api.hermes_take_throw_value(ctx, exception)) {
                backend.ActiveEngine.freeValue(ctx, exception);
                api.hermes_throw_static(ctx, "native callback exception transfer failed");
            }
        } else {
            const api = backend_native.jsvm;
            if (!api.jsvm_take_throw_value(ctx, exception)) {
                backend.ActiveEngine.freeValue(ctx, exception);
                api.jsvm_throw_static(ctx, "native callback exception transfer failed");
            }
        }
        return null;
    }
    backend.ActiveEngine.freeValue(ctx, exception);
    return null;
}

fn spikeInstallEx(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, callback: ?Callback, local_callback: ?LocalCallback, f64_callback: ?LocalF64Callback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return .out_of_memory;
    const binding = alloc.create(Binding) catch {
        alloc.free(name_z);
        return .out_of_memory;
    };
    binding.* = .{
        .instance_id = id,
        .allocator = alloc,
        .shard = api_value.shardForInstance(id),
        .inst = instance_map.getInstance(id),
        .thread_state = engine_thread.threadStateForFastPath(id),
        .callback = callback,
        .local_callback = local_callback,
        .f64_callback = f64_callback,
        .user_data = user_data,
        .finalize = finalize,
        .name = name_z,
        .vm_ctx = ctx,
    };
    const slot = addBinding(binding) orelse {
        alloc.free(name_z);
        alloc.destroy(binding);
        return .out_of_memory;
    };
    binding.slot_id = slot;
    // Pack slot+1 so slot 0 is not a null user_data.
    const slot_ud: ?*anyopaque = @ptrFromInt(slot + 1);
    const function = if (f64_callback) |f64_cb| blk: {
        if (comptime backend.isV8Backend(backend.active_backend)) {
            break :blk backend_native.v8.v8_make_f64_function_ex(ctx, name_z.ptr, f64_cb, &spikeF64AbortCheck, slot_ud, user_data, null) orelse {
                kill(slot);
                return .out_of_memory;
            };
        }
        if (comptime backend.isJsvmBackend(backend.active_backend)) {
            break :blk backend_native.jsvm.jsvm_make_f64_function_ex(ctx, name_z.ptr, f64_cb, &spikeF64AbortCheck, slot_ud, user_data, null) orelse {
                kill(slot);
                return .out_of_memory;
            };
        }
        if (comptime backend.active_backend == .escargot) {
            break :blk backend.ActiveEngine.makeNativeFunction(ctx, name, &spikeEscargotF64Trampoline, slot_ud) orelse {
                kill(slot);
                return .out_of_memory;
            };
        }
        if (comptime backend.isHermesBackend(backend.active_backend)) {
            break :blk backend.ActiveEngine.makeNativeFunction(ctx, name, &spikeHermesF64Trampoline, slot_ud) orelse {
                kill(slot);
                return .out_of_memory;
            };
        }
        kill(slot);
        return .out_of_memory;
    } else if (local_callback != null and (comptime backend.active_traits.uses_bridge_local_bind)) blk: {
        if (comptime backend.isV8Backend(backend.active_backend)) {
            break :blk backend_native.v8.v8_make_local_function_ex(ctx, name_z.ptr, &spikeBridgeLocalTrampoline, slot_ud, null) orelse {
                kill(slot);
                return .out_of_memory;
            };
        }
        break :blk backend_native.jsvm.jsvm_make_local_function_ex(ctx, name_z.ptr, &spikeBridgeLocalTrampoline, slot_ud, null) orelse {
            kill(slot);
            return .out_of_memory;
        };
    } else blk: {
        const tramp = if (local_callback != null) &spikeLocalTrampoline else &spikeTrampoline;
        break :blk backend.ActiveEngine.makeNativeFunction(ctx, name, tramp, slot_ud) orelse {
            kill(slot);
            return .out_of_memory;
        };
    };
    binding.function_key = @intFromPtr(function);
    const global = backend.ActiveEngine.getGlobalObject(ctx);
    if (global == null) {
        backend.ActiveEngine.freeValue(ctx, function);
        kill(slot);
        return .out_of_memory;
    }
    defer backend.ActiveEngine.freeValue(ctx, global);
    // Hermes/Escargot setPropertyStr consumes `function`; dup the public handle first.
    const returned = backend.ActiveEngine.dupValue(ctx, function);
    if (returned == null) {
        backend.ActiveEngine.freeValue(ctx, function);
        kill(slot);
        return .out_of_memory;
    }
    const api_backend = @import("api_backend.zig");
    const set_res = api_backend.set(ctx, global, name_z, function);
    switch (set_res) {
        .ok => |ok_val| backend.ActiveEngine.freeValue(ctx, ok_val),
        .exception => |exception| {
            backend.ActiveEngine.freeValue(ctx, returned);
            tombstone(slot);
            return .{ .exception = exception };
        },
        .out_of_memory => {
            backend.ActiveEngine.freeValue(ctx, returned);
            tombstone(slot);
            return .out_of_memory;
        },
    }
    const published = switch (api_backend.get(ctx, global, name_z)) {
        .ok => |v| v,
        .exception => |exception| {
            backend.ActiveEngine.freeValue(ctx, returned);
            tombstone(slot);
            return .{ .exception = exception };
        },
        .out_of_memory => {
            backend.ActiveEngine.freeValue(ctx, returned);
            tombstone(slot);
            return .out_of_memory;
        },
    };
    defer backend.ActiveEngine.freeValue(ctx, published);
    if (!backend.ActiveEngine.sameValue(ctx, published, returned)) {
        backend.ActiveEngine.freeValue(ctx, returned);
        tombstone(slot);
        const err = api_backend.newError(ctx, "native binding was not published");
        return switch (err) {
            .ok => |ev| .{ .exception = ev },
            .exception => |exception| .{ .exception = exception },
            .out_of_memory => .out_of_memory,
        };
    }
    return .{ .installed = .{ .function = returned, .binding = binding } };
}

fn spikeTrampoline(ctx: backend.ActiveEngine.Context, this_val: backend.ActiveEngine.Value, args: ?[*]const backend.ActiveEngine.Value, argc: usize, user_data: ?*anyopaque) callconv(.c) backend.ActiveEngine.Value {
    // ActiveEngine.Context is already ?*c_api.Context (NativeFn first arg).
    const slot_addr = @intFromPtr(user_data orelse {
        return spikeThrow(ctx, "native binding is gone");
    });
    if (slot_addr == 0) return spikeThrow(ctx, "native binding is gone");
    const slot = slot_addr - 1;
    const binding = copy(slot) orelse return spikeThrow(ctx, "native binding is gone");
    const borrowed_this = api_value.putBorrowed(binding.instance_id, this_val) orelse return spikeThrow(ctx, "out of memory");
    defer api_value.revokeBorrowed(borrowed_this);
    var stack_handles: [INLINE_HANDLES_CAP]u64 = undefined;
    var heap_handles: ?[]u64 = null;
    defer if (heap_handles) |h| binding.allocator.free(h);
    const handles_slice = if (argc <= INLINE_HANDLES_CAP)
        stack_handles[0..argc]
    else blk: {
        const h = binding.allocator.alloc(u64, argc) catch return spikeThrow(ctx, "out of memory");
        heap_handles = h;
        break :blk h;
    };
    var borrowed_count: usize = 0;
    defer for (handles_slice[0..borrowed_count]) |handle| api_value.revokeBorrowed(handle);
    while (borrowed_count < argc) : (borrowed_count += 1) {
        const arg = if (args) |a| a[borrowed_count] else null;
        const handle = api_value.putBorrowed(binding.instance_id, arg) orelse return spikeThrow(ctx, "out of memory");
        handles_slice[borrowed_count] = handle;
    }
    var result: u64 = 0;
    var thrown: u64 = 0;
    const rc = binding.callback.?(binding.instance_id, binding.user_data, borrowed_this, argc, if (argc == 0) null else handles_slice.ptr, &result, &thrown);
    if (rc == 0 and result != 0 and thrown == 0) {
        switch (api_value.takeOwnedForCallback(binding.instance_id, ctx, result)) {
            .ok => |owned| return owned.value,
            .foreign => return spikeThrow(ctx, "native callback returned foreign value"),
            .invalid => return spikeThrow(ctx, "invalid native callback result"),
        }
    }
    if (rc == 1 and result == 0 and thrown != 0) {
        switch (api_value.takeOwnedForCallback(binding.instance_id, ctx, thrown)) {
            .ok => |owned| return spikeThrowValue(ctx, owned.value),
            .foreign => return spikeThrow(ctx, "native callback returned foreign exception"),
            .invalid => return spikeThrow(ctx, "invalid native callback exception"),
        }
    }
    // destroy-during-trap returns INVALID_ARGUMENT with empty outs — surface as a throw; caller APIs see a dead instance.
    return spikeThrow(ctx, "native callback returned invalid status");
}

fn spikeF64AbortCheck(slot_ud: ?*anyopaque) callconv(.c) ?[*:0]const u8 {
    const slot_addr = @intFromPtr(slot_ud orelse return "native binding is gone");
    if (slot_addr == 0) return "native binding is gone";
    const binding = lookupQjsBindingPtr(slot_addr - 1) orelse return "native binding is gone";
    return bindingAbortCheck(binding);
}

fn spikeEscargotF64Trampoline(ctx: backend.ActiveEngine.Context, this_val: backend.ActiveEngine.Value, args: ?[*]const backend.ActiveEngine.Value, argc: usize, user_data: ?*anyopaque) callconv(.c) backend.ActiveEngine.Value {
    _ = this_val;
    const slot_addr = @intFromPtr(user_data orelse return spikeThrow(ctx, "native binding is gone"));
    if (slot_addr == 0) return spikeThrow(ctx, "native binding is gone");
    const binding = lookupQjsBindingPtr(slot_addr - 1) orelse return spikeThrow(ctx, "native binding is gone");
    if (bindingAbortCheck(binding)) |msg| return spikeThrow(ctx, msg);
    const f64_cb = binding.f64_callback orelse return spikeThrow(ctx, "native binding is gone");
    var stack_args: [8]f64 = undefined;
    var heap_args: ?[]f64 = null;
    defer if (heap_args) |h| binding.allocator.free(h);
    const args_slice = if (argc <= stack_args.len) stack_args[0..argc] else blk: {
        const h = binding.allocator.alloc(f64, argc) catch return spikeThrow(ctx, "out of memory");
        heap_args = h;
        break :blk h;
    };
    var coerced = false;
    for (0..argc) |i| {
        const raw = args.?[i];
        if (backend.ActiveEngine.isUndefined(ctx, raw)) {
            // ToNumber(undefined) is NaN; the Zig helper reports the null undefined sentinel as a failed conversion.
            coerced = true;
            args_slice[i] = std.math.nan(f64);
            continue;
        }
        if (!backend.ActiveEngine.isNumber(ctx, raw)) coerced = true;
        // A failed conversion leaves the thrown value pending; the native trampoline rethrows it.
        args_slice[i] = backend.ActiveEngine.toFloat64(ctx, raw) orelse return null;
    }
    if (coerced) if (bindingAbortCheck(binding)) |msg| return spikeThrow(ctx, msg);
    var out_val: f64 = 0;
    const rc = f64_cb(binding.user_data, argc, if (argc == 0) null else args_slice.ptr, &out_val);
    if (rc == 0) {
        const boxed = backend.ActiveEngine.newFloat64Val(ctx, out_val);
        if (boxed == null) return spikeThrow(ctx, "out of memory");
        return boxed;
    }
    return spikeThrow(ctx, "native f64 callback failed");
}

fn spikeHermesF64Trampoline(ctx: backend.ActiveEngine.Context, this_val: backend.ActiveEngine.Value, args: ?[*]const backend.ActiveEngine.Value, argc: usize, user_data: ?*anyopaque) callconv(.c) backend.ActiveEngine.Value {
    _ = this_val;
    const slot_addr = @intFromPtr(user_data orelse return spikeThrow(ctx, "native binding is gone"));
    if (slot_addr == 0) return spikeThrow(ctx, "native binding is gone");
    const binding = lookupQjsBindingPtr(slot_addr - 1) orelse return spikeThrow(ctx, "native binding is gone");
    if (bindingAbortCheck(binding)) |msg| return spikeThrow(ctx, msg);
    const f64_cb = binding.f64_callback orelse return spikeThrow(ctx, "native binding is gone");
    var stack_args: [8]f64 = undefined;
    var heap_args: ?[]f64 = null;
    defer if (heap_args) |h| binding.allocator.free(h);
    const args_slice = if (argc <= stack_args.len) stack_args[0..argc] else blk: {
        const h = binding.allocator.alloc(f64, argc) catch return spikeThrow(ctx, "out of memory");
        heap_args = h;
        break :blk h;
    };
    var coerced = false;
    for (0..argc) |i| {
        const raw = args.?[i];
        if (backend.ActiveEngine.isUndefined(ctx, raw)) {
            coerced = true;
            args_slice[i] = std.math.nan(f64);
            continue;
        }
        if (!backend.ActiveEngine.isNumber(ctx, raw)) coerced = true;
        // A failed conversion leaves the thrown value pending; the native trampoline rethrows it.
        args_slice[i] = backend.ActiveEngine.toFloat64(ctx, raw) orelse return null;
    }
    if (coerced) if (bindingAbortCheck(binding)) |msg| return spikeThrow(ctx, msg);
    var out_val: f64 = 0;
    const rc = f64_cb(binding.user_data, argc, if (argc == 0) null else args_slice.ptr, &out_val);
    if (rc == 0) {
        const boxed = backend.ActiveEngine.newFloat64Val(ctx, out_val);
        if (boxed == null) return spikeThrow(ctx, "out of memory");
        return boxed;
    }
    return spikeThrow(ctx, "native f64 callback failed");
}

fn spikeLocalTrampoline(ctx: backend.ActiveEngine.Context, this_val: backend.ActiveEngine.Value, args: ?[*]const backend.ActiveEngine.Value, argc: usize, user_data: ?*anyopaque) callconv(.c) backend.ActiveEngine.Value {
    const slot_addr = @intFromPtr(user_data orelse return spikeThrow(ctx, "native binding is gone"));
    if (slot_addr == 0) return spikeThrow(ctx, "native binding is gone");
    const slot = slot_addr - 1;
    const binding = lookupQjsBindingPtr(slot) orelse return spikeThrow(ctx, "native binding is gone");
    const local_cb = binding.local_callback orelse return spikeThrow(ctx, "native binding is gone");
    const arg_slice: []const backend.ActiveEngine.Value = if (argc == 0 or args == null) &[_]backend.ActiveEngine.Value{} else args.?[0..argc];
    return switch (local_scope.runLocalCallbackBound(ctx, binding.instance_id, binding.allocator, binding.shard, binding.inst, binding.thread_state, local_cb, binding.user_data, this_val, arg_slice)) {
        .ok => |val| val,
        .exception => |exc| spikeThrowValue(ctx, exc),
        .error_message => |msg| spikeThrow(ctx, msg),
    };
}

fn spikeBridgeLocalTrampoline(
    ctx: backend.ActiveEngine.Context,
    this_val: *const local_scope.BridgeLocalValC,
    args: ?[*]const local_scope.BridgeLocalValC,
    argc: usize,
    user_data: ?*anyopaque,
) callconv(.c) local_scope.BridgeLocalValC {
    const slot_addr = @intFromPtr(user_data orelse return .{ .status = 3 });
    if (slot_addr == 0) return .{ .status = 3 };
    const slot = slot_addr - 1;
    const binding = copy(slot) orelse return .{ .status = 3 };
    const local_cb = binding.local_callback orelse return .{ .status = 3 };
    const arg_slice: []const local_scope.BridgeLocalValC = if (argc == 0 or args == null) &.{} else args.?[0..argc];
    return local_scope.runBridgeLocalCallbackBound(ctx, binding.instance_id, binding.allocator, binding.shard, binding.inst, binding.thread_state, local_cb, binding.user_data, this_val.*, arg_slice);
}

fn jscInstall(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, callback: ?Callback, local_callback: ?LocalCallback, f64_callback: ?LocalF64Callback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    const m = backend_native.jsc;
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return .out_of_memory;
    const js_name = backend_native.jsc_common.jsStringFromSlice(name) orelse {
        alloc.free(name_z);
        return .out_of_memory;
    };
    defer m.jsc.JSStringRelease(js_name);
    const function = m.jsc.JSObjectMakeFunctionWithCallback(ctx_ref, js_name, &jscTrampoline) orelse {
        alloc.free(name_z);
        return .out_of_memory;
    };
    const binding = alloc.create(Binding) catch {
        alloc.free(name_z);
        return .out_of_memory;
    };
    // The binding table must root the function independently of the Value returned to the C caller. A released public handle must not make an escaped global function collectible or let its address be reused.
    m.jsc.JSValueProtect(ctx_ref, function);
    binding.* = .{
        .instance_id = id,
        .allocator = alloc,
        .shard = api_value.shardForInstance(id),
        .inst = instance_map.getInstance(id),
        .thread_state = engine_thread.threadStateForFastPath(id),
        .callback = callback,
        .local_callback = local_callback,
        .f64_callback = f64_callback,
        .user_data = user_data,
        .finalize = finalize,
        .name = name_z,
        .function_key = @intFromPtr(function),
        .vm_ctx = ctx,
        .jsc_root = function,
    };
    mutex.lock();
    const jsc_slot = bindings.items.len;
    const jsc_reg_ok = blk: {
        if (jsc_slot > std.math.maxInt(i32)) break :blk false;
        const reg_alloc = registry_allocator orelse alloc;
        bindings.append(reg_alloc, .{ .active = binding }) catch break :blk false;
        jsc_bindings.put(reg_alloc, binding.function_key, binding) catch {
            _ = bindings.pop();
            break :blk false;
        };
        binding.slot_id = jsc_slot;
        break :blk true;
    };
    mutex.unlock();
    if (!jsc_reg_ok) {
        releaseJscRoot(binding);
        alloc.free(name_z);
        alloc.destroy(binding);
        return .out_of_memory;
    }
    const global = m.jsc.JSContextGetGlobalObject(ctx_ref);
    var exception: m.jsc.JSValueRef = null;
    m.jsc.JSObjectSetProperty(ctx_ref, global, js_name, function, 0, &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        killFunction(binding.function_key);
        return .{ .exception = exception };
    }
    const published = m.jsc.JSObjectGetProperty(ctx_ref, global, js_name, &exception);
    if (exception != null) {
        m.jsc.JSValueProtect(ctx_ref, exception);
        killFunction(binding.function_key);
        return .{ .exception = exception };
    }
    if (published == null) {
        killFunction(binding.function_key);
        return .out_of_memory;
    }
    if (!backend_native.jsc_weak.jsbay_qjsStrictEqual(ctx_ref, published, function)) {
        // JSObjectSetProperty is intentionally non-strict.  A readonly global can therefore ignore the assignment without throwing.  Use JSC's direct Error constructor, rather than a mutable global constructor.
        _ = backend_native.jsc_common.throwError(ctx_ref, &exception, "native binding was not published");
        killFunction(binding.function_key);
        if (exception == null) return .out_of_memory;
        m.jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    // Transfer a second root to apiStore()/the returned public Value.
    m.jsc.JSValueProtect(ctx_ref, function);
    return .{ .installed = .{ .function = function, .binding = binding } };
}

pub fn commit(binding: *Binding) void {
    mutex.lock();
    defer mutex.unlock();
    if (binding.alive) {
        binding.committed = true;
        _ = binding_epoch.fetchAdd(1, .seq_cst);
    }
}

/// Failed C API binding does not transfer user_data. Leave any function that escaped through an accessor as a tombstone so it rejects safely.
pub fn abort(binding: *Binding) void {
    mutex.lock();
    _ = binding_epoch.fetchAdd(1, .seq_cst);
    if (binding.function_key != 0) _ = jsc_bindings.remove(binding.function_key);
    if (binding.retired) {
        mutex.unlock();
        binding.allocator.free(binding.name);
        binding.allocator.destroy(binding);
        return;
    }
    if (!binding.alive) {
        mutex.unlock();
        return;
    }
    binding.alive = false;
    binding.aborted = true;
    mutex.unlock();
}

fn copy(slot: usize) ?Binding {
    return lookupQjsBinding(slot);
}

fn kill(slot: usize) void {
    mutex.lock();
    _ = binding_epoch.fetchAdd(1, .seq_cst);
    const binding: ?*Binding = if (slot < bindings.items.len) switch (bindings.items[slot]) {
        .active => |b| b,
        .empty, .tombstone => null,
    } else null;
    if (slot < bindings.items.len) bindings.items[slot] = .empty;
    if (binding) |item| {
        if (item.function_key != 0) _ = jsc_bindings.remove(item.function_key);
    }
    mutex.unlock();
    if (binding) |item| destroyBinding(item, false);
}

fn tombstone(slot: usize) void {
    mutex.lock();
    _ = binding_epoch.fetchAdd(1, .seq_cst);
    const binding: ?*Binding = if (slot < bindings.items.len) switch (bindings.items[slot]) {
        .active => |b| b,
        .empty, .tombstone => null,
    } else null;
    if (slot < bindings.items.len) {
        bindings.items[slot] = if (binding) |item| .{ .tombstone = item.instance_id } else .empty;
    }
    if (binding) |item| {
        if (item.function_key != 0) _ = jsc_bindings.remove(item.function_key);
    }
    mutex.unlock();
    if (binding) |item| destroyBinding(item, false);
}

fn killFunction(key: usize) void {
    mutex.lock();
    _ = binding_epoch.fetchAdd(1, .seq_cst);
    _ = jsc_bindings.remove(key);
    var retired: ?*Binding = null;
    for (bindings.items) |*entry| {
        const binding = switch (entry.*) {
            .active => |b| b,
            .empty, .tombstone => continue,
        };
        if (binding.function_key == key) {
            retired = binding;
            entry.* = .empty;
            break;
        }
    }
    mutex.unlock();
    if (retired) |item| destroyBinding(item, false);
}

/// Update cached ValueShard pointers on every surviving binding for an instance (e.g. during reset_globals) and invalidate thread-local caches.
pub fn refreshShardForInstance(id: i32, new_shard: ?*api_value.ValueShard) void {
    mutex.lock();
    defer mutex.unlock();
    _ = binding_epoch.fetchAdd(1, .seq_cst);
    for (bindings.items) |entry| {
        switch (entry) {
            .active => |binding| {
                if (binding.instance_id == id) binding.shard = new_shard;
            },
            .empty, .tombstone => {},
        }
    }
}

pub fn dropInstance(id: i32) void {
    // Detach one binding at a time so teardown never allocates. A finalizer is arbitrary host code and therefore always runs after releasing the registry lock.
    _ = binding_epoch.fetchAdd(1, .seq_cst);
    while (true) {
        mutex.lock();
        var retired: ?*Binding = null;
        var provisional: ?*Binding = null;
        for (bindings.items) |*entry| {
            switch (entry.*) {
                .empty => continue,
                .tombstone => |tid| {
                    if (tid == id) entry.* = .empty;
                    continue;
                },
                .active => {},
            }
            const binding = entry.active;
            if (binding.instance_id != id) continue;
            entry.* = .empty;
            if (binding.function_key != 0) _ = jsc_bindings.remove(binding.function_key);
            // An accessor can request destroy while install() is still waiting to publish its function handle. The caller will shortly abort that provisional binding, so preserve its allocation until then.
            if (!binding.committed and !binding.aborted) {
                binding.alive = false;
                binding.retired = true;
                provisional = binding;
                continue;
            }
            retired = binding;
            break;
        }
        mutex.unlock();
        if (provisional) |binding| releaseJscRoot(binding);
        const binding = retired orelse {
            if (provisional != null) continue;
            break;
        };
        destroyBinding(binding, true);
    }
}

noinline fn bindingAbortCheckSlow(inst: *const instance_map.EngineInstance, flags: u32) ?[*:0]const u8 {
    @branchHint(.cold);
    if ((flags & instance_map.EngineInstance.OP_FLAG_TEARDOWN) != 0) return "native binding is gone";
    if ((flags & instance_map.EngineInstance.OP_FLAG_ABORT) != 0) {
        if (inst.control_state) |ctrl| if (runtime_control.shouldAbortFast(ctrl)) return "execution interrupted";
    }
    return null;
}

inline fn bindingAbortCheck(binding: *const Binding) ?[*:0]const u8 {
    if (binding.inst) |inst| {
        const flags = inst.op_flags.load(.acquire);
        if (flags == 0) return null;
        return bindingAbortCheckSlow(inst, flags);
    }
    return null;
}

noinline fn dispatchQjsF64Many(ctx: ?*qjs.JSContext, count: usize, argv: [*c]qjs.JSValue, binding: *const Binding, f64_cb: LocalF64Callback) qjs.JSValue {
    @branchHint(.cold);
    const m = backend.ActiveEngineModule;
    const heap_args = binding.allocator.alloc(f64, count) catch return m.qjs.JS_ThrowOutOfMemory(ctx);
    defer binding.allocator.free(heap_args);
    var coerced = false;
    for (0..count) |i| {
        const raw = argv[i];
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (raw.tag == m.qjs.JS_TAG_INT) {
                heap_args[i] = @floatFromInt(local_scope.plan_host.qjsInt32FromVal(raw));
                continue;
            }
            if (raw.tag == m.qjs.JS_TAG_FLOAT64) {
                heap_args[i] = raw.u.float64;
                continue;
            }
        }
        coerced = true;
        var d: f64 = 0;
        if (m.qjs.JS_ToFloat64(ctx, &d, raw) < 0) return m.c_api.JS_EXCEPTION;
        heap_args[i] = d;
    }
    if (coerced) if (bindingAbortCheck(binding)) |msg| return statusException(ctx, msg);
    var out_val: f64 = 0;
    const rc = f64_cb(binding.user_data, count, heap_args.ptr, &out_val);
    if (rc == 0) {
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64") and @hasField(m.qjs.JSValueUnion, "int32")) {
            if (out_val >= -2147483648.0 and out_val <= 2147483647.0) {
                const iv: i32 = @intFromFloat(out_val);
                if (@as(f64, @floatFromInt(iv)) == out_val and @as(u64, @bitCast(out_val)) != @as(u64, @bitCast(@as(f64, -0.0)))) {
                    return .{ .u = .{ .int32 = iv }, .tag = m.qjs.JS_TAG_INT };
                }
            }
            return .{ .u = .{ .float64 = out_val }, .tag = m.qjs.JS_TAG_FLOAT64 };
        }
        return m.qjs.JS_NewFloat64(ctx, out_val);
    }
    if (rc == -2) return m.qjs.JS_ThrowOutOfMemory(ctx);
    return statusException(ctx, "native f64 callback failed");
}

inline fn dispatchQjsF64(ctx: ?*qjs.JSContext, argc: c_int, argv: [*c]qjs.JSValue, binding: *const Binding) qjs.JSValue {
    const m = backend.ActiveEngineModule;
    if (bindingAbortCheck(binding)) |msg| return statusException(ctx, msg);
    const f64_cb = binding.f64_callback orelse return statusException(ctx, "native binding is gone");
    const count: usize = if (argc > 0) @intCast(argc) else 0;
    if (count > INLINE_HANDLES_CAP) return dispatchQjsF64Many(ctx, count, argv, binding, f64_cb);
    var stack_args: [INLINE_HANDLES_CAP]f64 = undefined;
    const args_slice = stack_args[0..count];
    var coerced = false;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const raw = argv[i];
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64")) {
            if (raw.tag == m.qjs.JS_TAG_INT) {
                args_slice[i] = @floatFromInt(local_scope.plan_host.qjsInt32FromVal(raw));
                continue;
            }
            if (raw.tag == m.qjs.JS_TAG_FLOAT64) {
                args_slice[i] = raw.u.float64;
                continue;
            }
        }
        coerced = true;
        var d: f64 = 0;
        if (m.qjs.JS_ToFloat64(ctx, &d, raw) < 0) return m.c_api.JS_EXCEPTION;
        args_slice[i] = d;
    }
    if (coerced) if (bindingAbortCheck(binding)) |msg| return statusException(ctx, msg);
    var out_val: f64 = 0;
    const rc = f64_cb(binding.user_data, count, if (count == 0) null else args_slice.ptr, &out_val);
    if (rc == 0) {
        if (comptime @typeInfo(m.qjs.JSValue) == .@"struct" and @hasField(m.qjs.JSValue, "tag") and @hasField(m.qjs.JSValueUnion, "float64") and @hasField(m.qjs.JSValueUnion, "int32")) {
            if (out_val >= -2147483648.0 and out_val <= 2147483647.0) {
                const iv: i32 = @intFromFloat(out_val);
                if (@as(f64, @floatFromInt(iv)) == out_val and @as(u64, @bitCast(out_val)) != @as(u64, @bitCast(@as(f64, -0.0)))) {
                    return .{ .u = .{ .int32 = iv }, .tag = m.qjs.JS_TAG_INT };
                }
            }
            return .{ .u = .{ .float64 = out_val }, .tag = m.qjs.JS_TAG_FLOAT64 };
        }
        return m.qjs.JS_NewFloat64(ctx, out_val);
    }
    return statusException(ctx, "native f64 callback failed");
}

inline fn dispatchQjsLocal(ctx: ?*qjs.JSContext, this_value: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue, binding: *const Binding) qjs.JSValue {
    if (binding.f64_callback != null) return dispatchQjsF64(ctx, argc, argv, binding);
    const m = backend.ActiveEngineModule;
    const local_cb = binding.local_callback orelse return statusException(ctx, "native binding is gone");
    const count: usize = if (argc > 0) @intCast(argc) else 0;
    const arg_slice: []const backend.ActiveEngine.Value = if (count == 0 or argv == null) &[_]backend.ActiveEngine.Value{} else argv[0..count];
    return switch (local_scope.runLocalCallbackBound(ctx, binding.instance_id, binding.allocator, binding.shard, binding.inst, binding.thread_state, local_cb, binding.user_data, this_value, arg_slice)) {
        .ok => |val| val,
        .exception => |exc| m.qjs.JS_Throw(ctx, exc),
        .error_message => |msg| statusException(ctx, msg),
    };
}

fn localF64MagicTrampoline(ctx: ?*qjs.JSContext, _: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue, magic: c_int) callconv(.c) qjs.JSValue {
    if (magic < 0) return statusException(ctx, "invalid native binding slot");
    const binding = lookupQjsBindingPtr(@intCast(magic)) orelse return statusException(ctx, "native binding is gone");
    if (binding.vm_ctx != ctx) return statusException(ctx, "native binding is gone");
    return dispatchQjsF64(ctx, argc, argv, binding);
}

fn localMagicTrampoline(ctx: ?*qjs.JSContext, this_value: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue, magic: c_int) callconv(.c) qjs.JSValue {
    if (magic < 0) return statusException(ctx, "invalid native binding slot");
    const binding = lookupQjsBindingPtr(@intCast(magic)) orelse return statusException(ctx, "native binding is gone");
    if (binding.vm_ctx != ctx) return statusException(ctx, "native binding is gone");
    const m = backend.ActiveEngineModule;
    const local_cb = binding.local_callback orelse return statusException(ctx, "native binding is gone");
    const count: usize = if (argc > 0) @intCast(argc) else 0;
    const arg_slice: []const backend.ActiveEngine.Value = if (count == 0 or argv == null) &[_]backend.ActiveEngine.Value{} else argv[0..count];
    return switch (local_scope.runLocalCallbackBound(ctx, binding.instance_id, binding.allocator, binding.shard, binding.inst, binding.thread_state, local_cb, binding.user_data, this_value, arg_slice)) {
        .ok => |val| val,
        .exception => |exc| m.qjs.JS_Throw(ctx, exc),
        .error_message => |msg| statusException(ctx, msg),
    };
}

fn trampoline(ctx: ?*qjs.JSContext, this_value: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue, _: c_int, func_data: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const m = backend.ActiveEngineModule;
    var slot_i64: i64 = 0;
    if (m.qjs.JS_ToInt64(ctx, &slot_i64, func_data[0]) < 0) return m.c_api.JS_EXCEPTION;
    if (slot_i64 < 0) return statusException(ctx, "invalid native binding slot");
    const binding = lookupQjsBindingPtr(@intCast(slot_i64)) orelse return statusException(ctx, "native binding is gone");
    if (binding.vm_ctx != ctx) return statusException(ctx, "native binding is gone");
    const count: usize = if (argc > 0) @intCast(argc) else 0;
    if (binding.local_callback != null or binding.f64_callback != null) {
        return dispatchQjsLocal(ctx, this_value, argc, argv, binding);
    }
    const cb = binding.callback orelse return statusException(ctx, "native binding is gone");
    const borrowed_this = if (binding.shard) |shard|
        api_value.putBorrowedOnShard(shard, this_value) orelse return m.qjs.JS_ThrowOutOfMemory(ctx)
    else
        api_value.putBorrowed(binding.instance_id, this_value) orelse return m.qjs.JS_ThrowOutOfMemory(ctx);
    defer if (binding.shard) |shard| api_value.revokeBorrowedOnShard(shard, borrowed_this) else api_value.revokeBorrowed(borrowed_this);
    var stack_handles: [INLINE_HANDLES_CAP]u64 = undefined;
    var heap_handles: ?[]u64 = null;
    defer if (heap_handles) |h| binding.allocator.free(h);
    const handles_slice = if (count <= INLINE_HANDLES_CAP)
        stack_handles[0..count]
    else blk: {
        const h = binding.allocator.alloc(u64, count) catch return m.qjs.JS_ThrowOutOfMemory(ctx);
        heap_handles = h;
        break :blk h;
    };
    var borrowed_count: usize = 0;
    defer for (handles_slice[0..borrowed_count]) |handle| {
        if (binding.shard) |shard| api_value.revokeBorrowedOnShard(shard, handle) else api_value.revokeBorrowed(handle);
    };
    while (borrowed_count < count) : (borrowed_count += 1) {
        const handle = if (binding.shard) |shard|
            api_value.putBorrowedOnShard(shard, argv[borrowed_count]) orelse return m.qjs.JS_ThrowOutOfMemory(ctx)
        else
            api_value.putBorrowed(binding.instance_id, argv[borrowed_count]) orelse return m.qjs.JS_ThrowOutOfMemory(ctx);
        handles_slice[borrowed_count] = handle;
    }
    var result: u64 = 0;
    var exception: u64 = 0;
    const rc = cb(binding.instance_id, binding.user_data, borrowed_this, count, if (count == 0) null else handles_slice.ptr, &result, &exception);
    if (rc == 0 and result != 0 and exception == 0) {
        switch (api_value.takeOwnedForCallback(binding.instance_id, ctx, result)) {
            .ok => |value| return value.value,
            .foreign => return statusException(ctx, "native callback returned foreign value"),
            .invalid => return statusException(ctx, "invalid native callback result"),
        }
    }
    if (rc == 1 and result == 0 and exception != 0) {
        switch (api_value.takeOwnedForCallback(binding.instance_id, ctx, exception)) {
            .ok => |thrown| return m.qjs.JS_Throw(ctx, thrown.value),
            .foreign => return statusException(ctx, "native callback returned foreign exception"),
            .invalid => return statusException(ctx, "invalid native callback exception"),
        }
    }
    return statusException(ctx, "native callback returned invalid status");
}

fn dispatchJscF64(ctx: jsc.JSContextRef, argc: usize, argv: [*c]const jsc.JSValueRef, exception: [*c]jsc.JSValueRef, live: *const Binding) jsc.JSValueRef {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
    if (bindingAbortCheck(live)) |msg| return common.throwError(ctx, exception, std.mem.span(msg));
    const f64_cb = live.f64_callback orelse return common.throwError(ctx, exception, "native binding is gone");
    var stack_args: [INLINE_HANDLES_CAP]f64 = undefined;
    var heap_args: ?[]f64 = null;
    defer if (heap_args) |h| live.allocator.free(h);
    const args_slice = if (argc <= INLINE_HANDLES_CAP)
        stack_args[0..argc]
    else blk: {
        const h = live.allocator.alloc(f64, argc) catch return common.throwError(ctx, exception, "out of memory");
        heap_args = h;
        break :blk h;
    };
    var coerced = false;
    var i: usize = 0;
    while (i < argc) : (i += 1) {
        const raw = argv[i];
        if ((comptime @sizeOf(usize) == 8) and jsc_val_mod.hasVerifiedNanBox()) {
            if (jsc_val_mod.decodeVerifiedPrimitive(raw)) |prim| switch (prim) {
                .int32 => |iv| {
                    args_slice[i] = @floatFromInt(iv);
                    continue;
                },
                .float64 => |dv| {
                    args_slice[i] = dv;
                    continue;
                },
                else => {},
            };
        }
        coerced = true;
        var inner_exc: m.jsc.JSValueRef = null;
        const d = m.jsc.JSValueToNumber(ctx, raw, &inner_exc);
        if (inner_exc != null) {
            exception.* = inner_exc;
            return m.jsc.JSValueMakeUndefined(ctx);
        }
        args_slice[i] = d;
    }
    if (coerced) if (bindingAbortCheck(live)) |msg| return common.throwError(ctx, exception, std.mem.span(msg));
    var out_val: f64 = 0;
    const rc = f64_cb(live.user_data, argc, if (argc == 0) null else args_slice.ptr, &out_val);
    if (rc == 0) {
        if ((comptime @sizeOf(usize) == 8) and jsc_val_mod.hasVerifiedNanBox()) return jsc_val_mod.nanBoxDouble(out_val);
        return m.jsc.JSValueMakeNumber(ctx, out_val);
    }
    return common.throwError(ctx, exception, "native f64 callback failed");
}

fn jscTrampoline(ctx: jsc.JSContextRef, function: jsc.JSObjectRef, this_value: jsc.JSObjectRef, argc: usize, argv: [*c]const jsc.JSValueRef, exception: [*c]jsc.JSValueRef) callconv(.c) jsc.JSValueRef {
    const m = backend_native.jsc;
    const common = backend_native.jsc_common;
    const key = @intFromPtr(function orelse return common.throwError(ctx, exception, "native binding is gone"));
    const live = lookupJscBinding(key) orelse return common.throwError(ctx, exception, "native binding is gone");
    const ctx_ptr: backend.ActiveEngine.Context = @ptrCast(@constCast(ctx));
    if (live.vm_ctx != ctx_ptr) return common.throwError(ctx, exception, "native binding is gone");
    if (live.f64_callback != null) return dispatchJscF64(ctx, argc, argv, exception, live);
    if (live.local_callback) |local_cb| {
        const raw_args: [*c]const jsc.JSValueRef = argv;
        const arg_slice: []const backend.ActiveEngine.Value = if (argc == 0 or raw_args == null) &[_]backend.ActiveEngine.Value{} else raw_args[0..argc];
        return switch (local_scope.runLocalCallbackBound(ctx_ptr, live.instance_id, live.allocator, live.shard, live.inst, live.thread_state, local_cb, live.user_data, this_value, arg_slice)) {
            .ok => |val| val,
            .exception => |exc| blk: {
                exception.* = exc;
                break :blk m.jsc.JSValueMakeUndefined(ctx);
            },
            .error_message => |msg| common.throwError(ctx, exception, std.mem.span(msg)),
        };
    }
    const cb = live.callback orelse return common.throwError(ctx, exception, "native binding is gone");
    const borrowed_this = if (live.shard) |shard|
        api_value.putBorrowedOnShard(shard, this_value) orelse return common.throwError(ctx, exception, "out of memory")
    else
        api_value.putBorrowed(live.instance_id, this_value) orelse return common.throwError(ctx, exception, "out of memory");
    defer if (live.shard) |shard| api_value.revokeBorrowedOnShard(shard, borrowed_this) else api_value.revokeBorrowed(borrowed_this);
    var stack_handles: [INLINE_HANDLES_CAP]u64 = undefined;
    var heap_handles: ?[]u64 = null;
    defer if (heap_handles) |h| live.allocator.free(h);
    const handles_slice = if (argc <= INLINE_HANDLES_CAP)
        stack_handles[0..argc]
    else blk: {
        const h = live.allocator.alloc(u64, argc) catch return common.throwError(ctx, exception, "out of memory");
        heap_handles = h;
        break :blk h;
    };
    var borrowed_count: usize = 0;
    defer for (handles_slice[0..borrowed_count]) |handle| {
        if (live.shard) |shard| api_value.revokeBorrowedOnShard(shard, handle) else api_value.revokeBorrowed(handle);
    };
    while (borrowed_count < argc) : (borrowed_count += 1) {
        const handle = if (live.shard) |shard|
            api_value.putBorrowedOnShard(shard, argv[borrowed_count]) orelse return common.throwError(ctx, exception, "out of memory")
        else
            api_value.putBorrowed(live.instance_id, argv[borrowed_count]) orelse return common.throwError(ctx, exception, "out of memory");
        handles_slice[borrowed_count] = handle;
    }
    var result: u64 = 0;
    var thrown: u64 = 0;
    const rc = cb(live.instance_id, live.user_data, borrowed_this, argc, if (argc == 0) null else handles_slice.ptr, &result, &thrown);
    if (rc == 0 and result != 0 and thrown == 0) {
        switch (api_value.takeOwnedForCallback(live.instance_id, ctx_ptr, result)) {
            .ok => |owned| {
                const raw = common.liftValue(ctx, owned.value);
                backend.ActiveEngine.freeValue(ctx_ptr, owned.value);
                return raw;
            },
            .foreign => return common.throwError(ctx, exception, "native callback returned foreign value"),
            .invalid => return common.throwError(ctx, exception, "invalid native callback result"),
        }
    }
    if (rc == 1 and result == 0 and thrown != 0) {
        switch (api_value.takeOwnedForCallback(live.instance_id, ctx_ptr, thrown)) {
            .ok => |owned| {
                exception.* = common.liftValue(ctx, owned.value);
                backend.ActiveEngine.freeValue(ctx_ptr, owned.value);
                return m.jsc.JSValueMakeUndefined(ctx);
            },
            .foreign => return common.throwError(ctx, exception, "native callback returned foreign exception"),
            .invalid => return common.throwError(ctx, exception, "invalid native callback exception"),
        }
    }
    return common.throwError(ctx, exception, "native callback returned invalid status");
}
