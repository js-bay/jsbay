//! OpenHarmony JSVM backend facade implementing the shared engine and value surface.

const std = @import("std");
const lifecycle = @import("jsvm/lifecycle.zig");
const value_mod = @import("jsvm/value.zig");
pub const c_api = @import("jsvm/c_api.zig");
const console_mod = @import("jsvm/console.zig");
const timers_mod = @import("jsvm/timers.zig");

pub const c_api_mod = c_api;

pub const JsvmBackend = struct {
    pub const Runtime = lifecycle.Runtime;
    pub const Context = lifecycle.Context;
    pub const Value = value_mod.Value;

    pub const newRuntime = lifecycle.newRuntime;
    pub const newRuntimeWithMaxHeap = lifecycle.newRuntimeWithMaxHeap;
    pub const setMaxStackSize = lifecycle.setMaxStackSize;
    pub const newContext = lifecycle.newContext;
    pub const freeContext = lifecycle.freeContext;
    pub const freeRuntime = lifecycle.freeRuntime;
    pub const runGc = lifecycle.runGc;
    pub const heapStats = lifecycle.heapStats;
    pub const eval = lifecycle.eval;
    pub const evalDiscardingResult = lifecycle.evalDiscardingResult;
    pub const hasPendingCheckpointWork = lifecycle.hasPendingCheckpointWork;
    pub const processPendingJobs = lifecycle.processPendingJobs;

    pub fn setContextOpaque(ctx: Context, ptr: ?*anyopaque) void {
        c_api.jsvm_context_set_opaque(ctx, ptr);
    }

    pub fn getContextOpaque(ctx: Context) ?*anyopaque {
        return c_api.jsvm_context_get_opaque(ctx);
    }

    pub fn instanceIdFromCtx(ctx: Context) i32 {
        const p = getContextOpaque(ctx) orelse return 0;
        return @bitCast(@as(u32, @truncate(@intFromPtr(p))));
    }

    pub const registerConsole = console_mod.registerConsole;
    pub const registerTimers = timers_mod.registerTimers;

    pub const undefinedValue = value_mod.undefinedValue;
    pub const nullValue = value_mod.nullValue;
    pub const dupValue = value_mod.dupValue;
    pub const freeValue = value_mod.freeValue;
    pub const isFunction = value_mod.isFunction;
    pub const isConstructor = value_mod.isConstructor;
    pub const callFunctionNoArgs = value_mod.callFunctionNoArgs;
    pub const getGlobalObject = value_mod.getGlobalObject;
    pub const newObject = value_mod.newObject;

    pub fn setProperty(ctx: Context, obj: Value, key: []const u8, val: Value) bool {
        if (std.mem.indexOfScalar(u8, key, 0) != null) return false;
        var buf: [512]u8 = undefined;
        if (key.len >= buf.len) return false;
        @memcpy(buf[0..key.len], key);
        buf[key.len] = 0;
        return c_api.jsvm_set_property(ctx, obj, @ptrCast(&buf), val);
    }

    pub const setPropertyStr = value_mod.setPropertyStr;

    pub fn makeFunction(_: Context, _: anytype, _: anytype) Value {
        return null;
    }

    pub const makeNativeFunction = value_mod.makeFunction;
    pub const evalValue = value_mod.evalValue;

    pub fn makeStringValue(ctx: Context, s: []const u8) Value {
        return value_mod.newStringVal(ctx, s);
    }

    pub fn throwError(ctx: Context, message: []const u8) Value {
        var buf: [1024]u8 = undefined;
        if (message.len >= buf.len) return null;
        @memcpy(buf[0..message.len], message);
        buf[message.len] = 0;
        c_api.jsvm_throw(ctx, @ptrCast(&buf));
        return null;
    }

    pub fn jsStringFromSlice(_: []const u8) ?*anyopaque {
        return null;
    }

    pub fn jsStringToOwned(_: ?*anyopaque) ?[]u8 {
        return null;
    }

    pub fn valueToString(ctx: Context, v: Value) ?[]u8 {
        var len: usize = 0;
        const p = c_api.jsvm_value_to_utf8_n(ctx, v, &len) orelse return null;
        return lifecycle.takeOwnedMallocBytes(p, len);
    }

    pub fn jsonStringify(ctx: Context, v: Value) ?[]u8 {
        return value_mod.jsonStringifyVal(ctx, v);
    }

    pub fn jsonParse(ctx: Context, s: []const u8) ?Value {
        return value_mod.jsonParseVal(ctx, s);
    }

    pub fn formatException(ctx: Context, v: Value) ?[]u8 {
        return valueToString(ctx, v);
    }

    pub const isUndefined = value_mod.isUndefined;
    pub const isNull = value_mod.isNull;
    pub const isBool = value_mod.isBool;
    pub const isNumber = value_mod.isNumber;
    pub const isString = value_mod.isString;
    pub const isSymbol = value_mod.isSymbol;
    pub const isObjectVal = value_mod.isObjectVal;
    pub const isArray = value_mod.isArray;
    pub const sameValue = value_mod.sameValue;
    pub const strictEqual = value_mod.strictEqual;
    pub const toBool = value_mod.toBool;
    pub const toInt32 = value_mod.toInt32;
    pub const toFloat64 = value_mod.toFloat64;
    pub const newBoolVal = value_mod.newBoolVal;
    pub const newInt32Val = value_mod.newInt32Val;
    pub const newFloat64Val = value_mod.newFloat64Val;
    pub const newStringVal = value_mod.newStringVal;
    pub const newStringValUtf16 = value_mod.newStringValUtf16;
    pub const newNullVal = value_mod.newNullVal;
    pub const newUndefinedVal = value_mod.newUndefinedVal;
    pub const newArray = value_mod.newArray;
    pub const getPropertyVal = value_mod.getPropertyVal;
    pub const hasProperty = value_mod.hasProperty;
    pub const getIndex = value_mod.getIndex;
    pub const getIndexKeepUndefined = value_mod.getIndexKeepUndefined;
    pub const setIndex = value_mod.setIndex;
    pub const setLength = value_mod.setLength;
    pub const defineDataProperty = value_mod.defineDataProperty;
    pub const newSymbol = value_mod.newSymbol;
    pub const symbolFor = value_mod.symbolFor;
    pub const getLength = value_mod.getLength;
    pub const callFunction = value_mod.callFunction;
    pub const jsonParseVal = value_mod.jsonParseVal;
    pub const jsonStringifyVal = value_mod.jsonStringifyVal;
    pub const valueToStringAlloc = value_mod.valueToStringAlloc;
    pub const valueToUtf16Alloc = value_mod.valueToUtf16Alloc;
    pub const valueToStringVal = value_mod.valueToStringVal;
    pub const isArrayBufferVal = value_mod.isArrayBufferVal;
    pub const isTypedArrayVal = value_mod.isTypedArrayVal;
    pub const getArrayBufferSliceVal = value_mod.getArrayBufferSliceVal;
    pub const getTypedArrayBytesVal = value_mod.getTypedArrayBytesVal;
    pub const newArrayBufferCopyVal = value_mod.newArrayBufferCopyVal;
    pub const newArrayBufferNoCopyVal = value_mod.newArrayBufferNoCopyVal;
    pub const newTypedArrayFromBufferVal = value_mod.newTypedArrayFromBufferVal;

    pub fn isDate(ctx: Context, v: Value) bool {
        return c_api.jsvm_is_date(ctx, v);
    }

    pub fn toDateMs(ctx: Context, v: Value) ?i64 {
        if (!isDate(ctx, v)) return null;
        var out: i64 = 0;
        if (!c_api.jsvm_date_to_ms(ctx, v, &out)) return null;
        return out;
    }

    pub fn newDate(ctx: Context, ms: i64) Value {
        return c_api.jsvm_new_date(ctx, ms);
    }

    pub fn isBigInt(ctx: Context, v: Value) bool {
        return c_api.jsvm_is_bigint(ctx, v);
    }

    pub fn toBigIntI64(ctx: Context, v: Value) ?i64 {
        var out: i64 = 0;
        if (!c_api.jsvm_bigint_to_i64(ctx, v, &out)) return null;
        return out;
    }

    pub fn toBigIntU64(ctx: Context, v: Value) ?u64 {
        var out: u64 = 0;
        if (!c_api.jsvm_bigint_to_u64(ctx, v, &out)) return null;
        return out;
    }

    pub fn newBigIntI64(ctx: Context, v: i64) Value {
        return c_api.jsvm_new_bigint_i64(ctx, v);
    }

    pub fn newBigIntU64(ctx: Context, v: u64) Value {
        return c_api.jsvm_new_bigint_u64(ctx, v);
    }

    pub fn isMap(ctx: Context, v: Value) bool {
        return c_api.jsvm_is_map(ctx, v);
    }

    pub fn isSet(ctx: Context, v: Value) bool {
        return c_api.jsvm_is_set(ctx, v);
    }

    pub fn mapSetToJson(ctx: Context, v: Value) ?[]const u8 {
        var len: usize = 0;
        const p = blk: {
            if (isSet(ctx, v)) break :blk c_api.jsvm_set_to_json(ctx, v, &len);
            break :blk c_api.jsvm_map_to_json(ctx, v, &len);
        };
        return lifecycle.takeOwnedMallocBytes(p, len);
    }

    pub fn newMapFromJson(ctx: Context, json: []const u8) Value {
        const ptr: [*]const u8 = if (json.len > 0) json.ptr else @as([*]const u8, @ptrCast(""));
        return c_api.jsvm_new_map_from_json(ctx, ptr, json.len);
    }

    pub fn newSetFromJson(ctx: Context, json: []const u8) Value {
        const ptr: [*]const u8 = if (json.len > 0) json.ptr else @as([*]const u8, @ptrCast(""));
        return c_api.jsvm_new_set_from_json(ctx, ptr, json.len);
    }

    pub fn mapSize(ctx: Context, v: Value) ?usize {
        if (!isMap(ctx, v)) return null;
        const sz = c_api.jsvm_map_size(ctx, v);
        return if (sz == std.math.maxInt(usize)) null else sz;
    }

    pub fn setSize(ctx: Context, v: Value) ?usize {
        if (!isSet(ctx, v)) return null;
        const sz = c_api.jsvm_set_size(ctx, v);
        return if (sz == std.math.maxInt(usize)) null else sz;
    }

    pub fn newMap(ctx: Context) Value {
        return c_api.jsvm_new_map(ctx);
    }

    pub fn newSet(ctx: Context) Value {
        return c_api.jsvm_new_set(ctx);
    }

    pub fn mapSet(ctx: Context, map: Value, key: Value, value: Value) bool {
        return c_api.jsvm_map_set(ctx, map, key, value);
    }

    pub fn setAdd(ctx: Context, set: Value, value: Value) bool {
        return c_api.jsvm_set_add(ctx, set, value);
    }

    pub fn isDataView(ctx: Context, v: Value) bool {
        return c_api.jsvm_is_data_view(ctx, v);
    }

    pub fn dataViewInfo(ctx: Context, v: Value) ?struct { bytes: []u8, byte_offset: usize, byte_length: usize } {
        var off: usize = 0;
        var len: usize = 0;
        var buflen: usize = 0;
        const ptr = c_api.jsvm_data_view_data(ctx, v, &off, &len, &buflen) orelse return null;
        return .{ .bytes = ptr[0..buflen], .byte_offset = off, .byte_length = len };
    }

    pub fn newDataViewFromBuffer(ctx: Context, ab: Value, byte_offset: usize, byte_length: usize) Value {
        return c_api.jsvm_new_data_view(ctx, ab, byte_offset, byte_length);
    }

    pub const MapForEachFn = fn (
        ctx: Context,
        cb_ctx: ?*anyopaque,
        key: Value,
        value: Value,
    ) callconv(.c) bool;

    pub const SetForEachFn = fn (
        ctx: Context,
        cb_ctx: ?*anyopaque,
        value: Value,
    ) callconv(.c) bool;

    pub fn mapForEach(ctx: Context, map: Value, cb_ctx: ?*anyopaque, cb: *const MapForEachFn) bool {
        return c_api.jsvm_map_foreach(ctx, map, cb_ctx, @ptrCast(cb));
    }

    pub fn setForEach(ctx: Context, set: Value, cb_ctx: ?*anyopaque, cb: *const SetForEachFn) bool {
        return c_api.jsvm_set_foreach(ctx, set, cb_ctx, @ptrCast(cb));
    }
};

const bytecode_mod = @import("jsvm/bytecode.zig");
pub const jsvmCompileBytecode = bytecode_mod.jsvmCompileBytecode;
pub const jsvmRunBytecode = bytecode_mod.jsvmRunBytecode;

const module_mod = @import("jsvm/module.zig");
pub const installModuleLoader = module_mod.installModuleLoader;
pub const uninstallModuleLoader = module_mod.uninstallModuleLoader;
pub const jsvmEvalModule = module_mod.jsvmEvalModule;
pub const jsvmImportModule = module_mod.jsvmImportModule;

pub fn jsbay_qjsWeakAttach(ctx: lifecycle.Context, cell: *@import("../value/reference.zig").WeakCell, target: value_mod.Value) bool {
    const reference_mod = @import("../value/reference.zig");
    if (ctx == null or target == null or !c_api.jsvm_is_object(ctx, target)) return false;
    const wd = reference_mod.WatcherData.create(cell.allocator) orelse return false;
    // +1 for the WeakCell and +1 for the native finalizer callback.
    wd.retain();
    const weak_ref = c_api.jsvm_weak_ref_create(ctx, target, wd, reference_mod.weakFinalizerCallback) orelse {
        wd.release();
        wd.release();
        return false;
    };
    wd.native_handle = weak_ref;
    cell.watcher = wd;
    return true;
}

pub fn jsbay_qjsWeakGetLive(ctx: lifecycle.Context, cell: *@import("../value/reference.zig").WeakCell) ?value_mod.Value {
    const wd = cell.watcher orelse return null;
    if (wd.target_collected) return null;
    const weak_ref = wd.native_handle orelse return null;
    const live = c_api.jsvm_weak_ref_get_live(ctx, weak_ref);
    if (live == null) {
        wd.target_collected = true;
        return null;
    }
    return live;
}

pub fn jsbay_qjsWeakRelease(ctx: lifecycle.Context, cell: *@import("../value/reference.zig").WeakCell) void {
    const wd = cell.watcher orelse return;
    cell.watcher = null;
    if (wd.native_handle) |weak_ref| {
        c_api.jsvm_weak_ref_release(ctx, weak_ref);
        wd.native_handle = null;
    }
    wd.release();
}
