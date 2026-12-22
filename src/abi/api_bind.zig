//! Native-function bridge for the typed public C ABI.
//!
//! Bindings deliberately survive replacement of their global property: an old function can still be held by JavaScript.  They are released only during runtime teardown, after no callback can remain on the JS stack.

const std = @import("std");
const sync = @import("zev");
const backend = @import("../backend.zig");
const api_value = @import("api_value.zig");
const qjs = backend.ActiveEngineModule.qjs;
const jsc = @import("../backend/jsc/jsc_c.zig");

pub const Callback = *const fn (i32, ?*anyopaque, u64, usize, ?[*]const u64, *u64, *u64) callconv(.c) c_int;
pub const Finalize = *const fn (?*anyopaque) callconv(.c) void;

pub const Binding = struct {
    instance_id: i32,
    allocator: std.mem.Allocator,
    callback: Callback,
    user_data: ?*anyopaque,
    finalize: ?Finalize,
    name: [:0]u8,
    alive: bool = true,
    committed: bool = false,
    aborted: bool = false,
    retired: bool = false,
    function_key: usize = 0,
    // JSC bindings own a root distinct from the caller-owned return Value.
    jsc_ctx: ?backend.ActiveEngine.Context = null,
    jsc_root: ?backend.ActiveEngine.Value = null,
};

pub const Installed = struct { function: backend.ActiveEngine.Value, binding: *Binding };
pub const InstallResult = union(enum) { installed: Installed, exception: backend.ActiveEngine.Value, out_of_memory };

var mutex: sync.Mutex = .{};
var bindings: std.ArrayList(?*Binding) = .empty;
const INLINE_HANDLES_CAP: usize = 8;
var jsc_mic_key: usize = 0;
var jsc_mic_binding: ?Binding = null;

fn statusException(ctx: backend.ActiveEngine.Context, message: [*:0]const u8) backend.ActiveEngine.Value {
    _ = backend.ActiveEngineModule.qjs.JS_ThrowTypeError(ctx, message);
    return backend.ActiveEngineModule.c_api.JS_EXCEPTION;
}

pub fn install(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, callback: Callback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    if (comptime backend.isJscApiBackend(backend.active_backend)) return jscInstall(alloc, id, ctx, name, callback, user_data, finalize);
    if (comptime backend.isSpikeBackend(backend.active_backend) or backend.isJsvmBackend(backend.active_backend)) {
        return spikeInstall(alloc, id, ctx, name, callback, user_data, finalize);
    }
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) {
        _ = .{ alloc, id, ctx, name, callback, user_data, finalize };
        return .out_of_memory;
    }
    const m = backend.ActiveEngineModule;
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return .out_of_memory;
    const binding = alloc.create(Binding) catch {
        alloc.free(name_z);
        return .out_of_memory;
    };
    binding.* = .{ .instance_id = id, .allocator = alloc, .callback = callback, .user_data = user_data, .finalize = finalize, .name = name_z };
    mutex.lock();
    const slot = bindings.items.len;
    if (slot > std.math.maxInt(i32)) {
        mutex.unlock();
        alloc.free(name_z);
        alloc.destroy(binding);
        return .out_of_memory;
    }
    bindings.append(std.heap.c_allocator, binding) catch {
        mutex.unlock();
        alloc.free(name_z);
        alloc.destroy(binding);
        return .out_of_memory;
    };
    mutex.unlock();

    const data = m.c_api.jsbay_qjs_JS_NewInt32(ctx, @intCast(slot));
    if (m.c_api.jsIsException(data)) {
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, m.qjs.JS_GetException(ctx));
        kill(slot);
        return .out_of_memory;
    }
    defer m.c_api.jsbay_qjs_JS_FreeValue(ctx, data);
    const function = m.c_api.jsbay_qjs_JS_NewCFunctionData(ctx, &trampoline, name_z.ptr, 0, data);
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
        kill(slot);
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    const published = m.qjs.JS_GetPropertyStr(ctx, global, name_z.ptr);
    if (m.c_api.jsIsException(published)) {
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, global);
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, function);
        kill(slot);
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    const matches = m.weak.jsbay_qjsStrictEqual(ctx, published, function);
    m.c_api.jsbay_qjs_JS_FreeValue(ctx, published);
    if (!matches) {
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, global);
        m.c_api.jsbay_qjs_JS_FreeValue(ctx, function);
        kill(slot);
        _ = m.qjs.JS_ThrowTypeError(ctx, "native binding was not published");
        return .{ .exception = m.qjs.JS_GetException(ctx) };
    }
    m.c_api.jsbay_qjs_JS_FreeValue(ctx, global);
    return .{ .installed = .{ .function = function, .binding = binding } };
}

fn releaseJscRoot(binding: *Binding) void {
    if (comptime !backend.isJscApiBackend(backend.active_backend)) return;
    const ctx = binding.jsc_ctx orelse return;
    const root = binding.jsc_root orelse return;
    binding.jsc_root = null;
    @import("../backend/jsc.zig").jsc.JSValueUnprotect(@ptrCast(ctx), root);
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
    const slot = bindings.items.len;
    if (slot > std.math.maxInt(i32)) return null;
    bindings.append(std.heap.c_allocator, binding) catch return null;
    return slot;
}

fn spikeThrow(ctx: backend.ActiveEngine.Context, message: [*:0]const u8) backend.ActiveEngine.Value {
    if (comptime backend.active_backend == .escargot) {
        @import("../backend/escargot/c_api.zig").escargot_throw(ctx, message);
        return null;
    }
    if (comptime backend.active_backend == .hermes) @import("../backend/hermes/c_api.zig").hermes_throw(ctx, message);
    if (comptime backend.active_backend == .jsvm) @import("../backend/jsvm/c_api.zig").jsvm_throw(ctx, message);
    if (comptime backend.active_backend == .v8) @import("../backend/v8/c_api.zig").v8_throw(ctx, message);
    return null;
}

fn spikeThrowValue(ctx: backend.ActiveEngine.Context, exception: backend.ActiveEngine.Value) backend.ActiveEngine.Value {
    if (comptime backend.isSpikeBackend(backend.active_backend) or backend.isJsvmBackend(backend.active_backend)) {
        if (comptime backend.active_backend == .escargot) {
            @import("../backend/escargot/c_api.zig").escargot_throw_value(ctx, exception);
        } else if (comptime backend.active_backend == .v8) {
            const api = @import("../backend/v8/c_api.zig");
            if (!api.v8_take_throw_value(ctx, exception)) {
                backend.ActiveEngine.freeValue(ctx, exception);
                api.v8_throw_static(ctx, "native callback exception transfer failed");
            }
        } else if (comptime backend.active_backend == .hermes) {
            const api = @import("../backend/hermes/c_api.zig");
            if (!api.hermes_take_throw_value(ctx, exception)) {
                backend.ActiveEngine.freeValue(ctx, exception);
                api.hermes_throw_static(ctx, "native callback exception transfer failed");
            }
        } else {
            const api = @import("../backend/jsvm/c_api.zig");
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

fn spikeInstall(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, callback: Callback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return .out_of_memory;
    const binding = alloc.create(Binding) catch {
        alloc.free(name_z);
        return .out_of_memory;
    };
    binding.* = .{ .instance_id = id, .allocator = alloc, .callback = callback, .user_data = user_data, .finalize = finalize, .name = name_z };
    const slot = addBinding(binding) orelse {
        alloc.free(name_z);
        alloc.destroy(binding);
        return .out_of_memory;
    };
    // Pack slot+1 so slot 0 is not a null user_data.
    const slot_ud: ?*anyopaque = @ptrFromInt(slot + 1);
    const function = backend.ActiveEngine.makeNativeFunction(ctx, name, &spikeTrampoline, slot_ud) orelse {
        kill(slot);
        return .out_of_memory;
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
            kill(slot);
            return .{ .exception = exception };
        },
        .out_of_memory => {
            backend.ActiveEngine.freeValue(ctx, returned);
            kill(slot);
            return .out_of_memory;
        },
    }
    const published = backend.ActiveEngine.getPropertyVal(ctx, global, name_z.ptr) orelse {
        backend.ActiveEngine.freeValue(ctx, returned);
        kill(slot);
        return .out_of_memory;
    };
    defer backend.ActiveEngine.freeValue(ctx, published);
    if (!backend.ActiveEngine.sameValue(ctx, published, returned)) {
        backend.ActiveEngine.freeValue(ctx, returned);
        kill(slot);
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
    defer if (heap_handles) |h| std.heap.c_allocator.free(h);
    const handles_slice = if (argc <= INLINE_HANDLES_CAP)
        stack_handles[0..argc]
    else blk: {
        const h = std.heap.c_allocator.alloc(u64, argc) catch return spikeThrow(ctx, "out of memory");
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
    const rc = binding.callback(binding.instance_id, binding.user_data, borrowed_this, argc, if (argc == 0) null else handles_slice.ptr, &result, &thrown);
    if (rc == 0 and result != 0 and thrown == 0) {
        const owned = api_value.takeOwnedOrSynthesize(binding.instance_id, result) orelse return spikeThrow(ctx, "invalid native callback result");
        if (owned.instance_id != binding.instance_id) {
            api_value.freeTaken(owned);
            return spikeThrow(ctx, "native callback returned foreign value");
        }
        return owned.value;
    }
    if (rc == 1 and result == 0 and thrown != 0) {
        const owned = api_value.takeOwnedOrSynthesize(binding.instance_id, thrown) orelse return spikeThrow(ctx, "invalid native callback exception");
        if (owned.instance_id != binding.instance_id) {
            api_value.freeTaken(owned);
            return spikeThrow(ctx, "native callback returned foreign exception");
        }
        // Transfer the owned exception into the spike bridge pending-throw slot (value, not string).
        return spikeThrowValue(ctx, owned.value);
    }
    // destroy-during-trap returns INVALID_ARGUMENT with empty outs — surface as a throw; caller APIs see a dead instance.
    return spikeThrow(ctx, "native callback returned invalid status");
}

fn jscInstall(alloc: std.mem.Allocator, id: i32, ctx: backend.ActiveEngine.Context, name: []const u8, callback: Callback, user_data: ?*anyopaque, finalize: ?Finalize) InstallResult {
    const m = @import("../backend/jsc.zig");
    const ctx_ref: m.jsc.JSContextRef = @ptrCast(ctx);
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return .out_of_memory;
    const js_name = @import("../backend/jsc/common.zig").jsStringFromSlice(name) orelse {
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
    binding.* = .{ .instance_id = id, .allocator = alloc, .callback = callback, .user_data = user_data, .finalize = finalize, .name = name_z, .function_key = @intFromPtr(function), .jsc_ctx = ctx, .jsc_root = function };
    _ = addBinding(binding) orelse {
        releaseJscRoot(binding);
        alloc.free(name_z);
        alloc.destroy(binding);
        return .out_of_memory;
    };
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
    if (!@import("../backend/jsc/weak.zig").jsbay_qjsStrictEqual(ctx_ref, published, function)) {
        // JSObjectSetProperty is intentionally non-strict.  A readonly global can therefore ignore the assignment without throwing.  Use JSC's direct Error constructor, rather than a mutable global constructor.
        const failed = @import("../backend/jsc/common.zig").throwError(ctx_ref, &exception, "native binding was not published");
        m.jsc.JSValueProtect(ctx_ref, failed);
        killFunction(binding.function_key);
        return .{ .exception = failed };
    }
    // Transfer a second root to apiStore()/the returned public Value.
    m.jsc.JSValueProtect(ctx_ref, function);
    return .{ .installed = .{ .function = function, .binding = binding } };
}

pub fn commit(binding: *Binding) void {
    mutex.lock();
    defer mutex.unlock();
    if (binding.alive) binding.committed = true;
}

/// Failed C API binding does not transfer user_data. Leave any function that escaped through an accessor as a tombstone so it rejects safely.
pub fn abort(binding: *Binding) void {
    mutex.lock();
    if (jsc_mic_key == binding.function_key) {
        jsc_mic_key = 0;
        jsc_mic_binding = null;
    }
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
    mutex.lock();
    defer mutex.unlock();
    const binding = if (slot < bindings.items.len) bindings.items[slot] else null;
    const live = binding orelse return null;
    if (!live.alive) return null;
    return live.*;
}

fn kill(slot: usize) void {
    mutex.lock();
    const binding = if (slot < bindings.items.len) bindings.items[slot] else null;
    if (slot < bindings.items.len) bindings.items[slot] = null;
    if (binding) |item| {
        if (jsc_mic_key == item.function_key) {
            jsc_mic_key = 0;
            jsc_mic_binding = null;
        }
    }
    mutex.unlock();
    if (binding) |item| destroyBinding(item, false);
}

fn killFunction(key: usize) void {
    mutex.lock();
    if (jsc_mic_key == key) {
        jsc_mic_key = 0;
        jsc_mic_binding = null;
    }
    var retired: ?*Binding = null;
    for (bindings.items) |*entry| {
        const binding = entry.* orelse continue;
        if (binding.function_key == key) {
            retired = binding;
            entry.* = null;
            break;
        }
    }
    mutex.unlock();
    if (retired) |item| destroyBinding(item, false);
}

pub fn dropInstance(id: i32) void {
    // Detach one binding at a time so teardown never allocates.  A finalizer is arbitrary host code and therefore always runs after releasing the registry lock.
    mutex.lock();
    if (jsc_mic_binding) |b| {
        if (b.instance_id == id) {
            jsc_mic_key = 0;
            jsc_mic_binding = null;
        }
    }
    mutex.unlock();
    while (true) {
        mutex.lock();
        var retired: ?*Binding = null;
        var provisional: ?*Binding = null;
        for (bindings.items) |*entry| {
            const binding = entry.* orelse continue;
            if (binding.instance_id != id) continue;
            entry.* = null;
            // An accessor can request destroy while install() is still waiting to publish its function handle.  The caller will shortly abort that provisional binding, so preserve its allocation until then.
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

fn trampoline(ctx: ?*qjs.JSContext, this_value: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue, _: c_int, func_data: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const m = backend.ActiveEngineModule;
    var slot_i64: i64 = 0;
    if (m.qjs.JS_ToInt64(ctx, &slot_i64, func_data[0]) < 0 or slot_i64 < 0) return m.c_api.JS_EXCEPTION;
    const binding = copy(@intCast(slot_i64)) orelse return statusException(ctx, "native binding is gone");
    const count: usize = if (argc > 0) @intCast(argc) else 0;
    const borrowed_this = api_value.putBorrowed(binding.instance_id, this_value) orelse return m.qjs.JS_ThrowOutOfMemory(ctx);
    defer api_value.revokeBorrowed(borrowed_this);
    var stack_handles: [INLINE_HANDLES_CAP]u64 = undefined;
    var heap_handles: ?[]u64 = null;
    defer if (heap_handles) |h| std.heap.c_allocator.free(h);
    const handles_slice = if (count <= INLINE_HANDLES_CAP)
        stack_handles[0..count]
    else blk: {
        const h = std.heap.c_allocator.alloc(u64, count) catch return m.qjs.JS_ThrowOutOfMemory(ctx);
        heap_handles = h;
        break :blk h;
    };
    var borrowed_count: usize = 0;
    defer for (handles_slice[0..borrowed_count]) |handle| api_value.revokeBorrowed(handle);
    while (borrowed_count < count) : (borrowed_count += 1) {
        const handle = api_value.putBorrowed(binding.instance_id, argv[borrowed_count]) orelse return m.qjs.JS_ThrowOutOfMemory(ctx);
        handles_slice[borrowed_count] = handle;
    }
    var result: u64 = 0;
    var exception: u64 = 0;
    const rc = binding.callback(binding.instance_id, binding.user_data, borrowed_this, count, if (count == 0) null else handles_slice.ptr, &result, &exception);
    if (rc == 0 and result != 0 and exception == 0) {
        const value = api_value.takeOwnedOrSynthesize(binding.instance_id, result) orelse return statusException(ctx, "invalid native callback result");
        if (value.instance_id != binding.instance_id) {
            api_value.freeTaken(value);
            return statusException(ctx, "native callback returned foreign value");
        }
        return value.value;
    }
    if (rc == 1 and result == 0 and exception != 0) {
        const thrown = api_value.takeOwnedOrSynthesize(binding.instance_id, exception) orelse return statusException(ctx, "invalid native callback exception");
        if (thrown.instance_id != binding.instance_id) {
            api_value.freeTaken(thrown);
            return statusException(ctx, "native callback returned foreign exception");
        }
        return m.qjs.JS_Throw(ctx, thrown.value);
    }
    return statusException(ctx, "native callback returned invalid status");
}

fn jscTrampoline(ctx: jsc.JSContextRef, function: jsc.JSObjectRef, this_value: jsc.JSObjectRef, argc: usize, argv: [*c]const jsc.JSValueRef, exception: [*c]jsc.JSValueRef) callconv(.c) jsc.JSValueRef {
    const m = @import("../backend/jsc.zig");
    const common = @import("../backend/jsc/common.zig");
    const key = @intFromPtr(function orelse return common.throwError(ctx, exception, "native binding is gone"));
    var binding: ?Binding = null;
    mutex.lock();
    if (jsc_mic_key == key) {
        if (jsc_mic_binding) |b| {
            if (b.alive) binding = b;
        }
    }
    if (binding == null) {
        for (bindings.items) |entry| {
            const item = entry orelse continue;
            if (item.function_key == key and item.alive) {
                binding = item.*;
                jsc_mic_key = key;
                jsc_mic_binding = binding;
                break;
            }
        }
    }
    mutex.unlock();
    const live = binding orelse return common.throwError(ctx, exception, "native binding is gone");
    const borrowed_this = api_value.putBorrowed(live.instance_id, this_value) orelse return common.throwError(ctx, exception, "out of memory");
    defer api_value.revokeBorrowed(borrowed_this);
    var stack_handles: [INLINE_HANDLES_CAP]u64 = undefined;
    var heap_handles: ?[]u64 = null;
    defer if (heap_handles) |h| std.heap.c_allocator.free(h);
    const handles_slice = if (argc <= INLINE_HANDLES_CAP)
        stack_handles[0..argc]
    else blk: {
        const h = std.heap.c_allocator.alloc(u64, argc) catch return common.throwError(ctx, exception, "out of memory");
        heap_handles = h;
        break :blk h;
    };
    var borrowed_count: usize = 0;
    defer for (handles_slice[0..borrowed_count]) |handle| api_value.revokeBorrowed(handle);
    while (borrowed_count < argc) : (borrowed_count += 1) {
        const handle = api_value.putBorrowed(live.instance_id, argv[borrowed_count]) orelse return common.throwError(ctx, exception, "out of memory");
        handles_slice[borrowed_count] = handle;
    }
    var result: u64 = 0;
    var thrown: u64 = 0;
    const rc = live.callback(live.instance_id, live.user_data, borrowed_this, argc, if (argc == 0) null else handles_slice.ptr, &result, &thrown);
    if (rc == 0 and result != 0 and thrown == 0) {
        const owned = api_value.takeOwnedOrSynthesize(live.instance_id, result) orelse return common.throwError(ctx, exception, "invalid native callback result");
        if (owned.instance_id != live.instance_id) {
            api_value.freeTaken(owned);
            return common.throwError(ctx, exception, "native callback returned foreign value");
        }
        const raw = common.liftValue(ctx, owned.value);
        backend.ActiveEngine.freeValue(@ptrCast(@constCast(ctx)), owned.value);
        return raw;
    }
    if (rc == 1 and result == 0 and thrown != 0) {
        const owned = api_value.takeOwnedOrSynthesize(live.instance_id, thrown) orelse return common.throwError(ctx, exception, "invalid native callback exception");
        if (owned.instance_id != live.instance_id) {
            api_value.freeTaken(owned);
            return common.throwError(ctx, exception, "native callback returned foreign exception");
        }
        exception.* = common.liftValue(ctx, owned.value);
        backend.ActiveEngine.freeValue(@ptrCast(@constCast(ctx)), owned.value);
        return m.jsc.JSValueMakeUndefined(ctx);
    }
    return common.throwError(ctx, exception, "native callback returned invalid status");
}
