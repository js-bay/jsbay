//! Backend selection — comptime type alias for the active JS engine.

const std = @import("std");
const build_options = @import("build_options");
const types = @import("types.zig");

pub const BackendType = @TypeOf(build_options.backend);

pub const active_backend = build_options.backend;

/// Whether the engine exposes the QuickJS C-value API used by these shared host capabilities.
pub fn isQuickJsApiBackend(tag: BackendType) bool {
    return tag == .quickjs or tag == .quickjs_ng;
}

/// Apple JavaScriptCore C API backend only (not Escargot/Hermes).
pub fn isJscApiBackend(tag: BackendType) bool {
    return tag == .jsc;
}

pub fn isEscargotBackend(tag: BackendType) bool {
    return tag == .escargot;
}

pub fn isHermesBackend(tag: BackendType) bool {
    return tag == .hermes;
}

pub fn isV8Backend(tag: BackendType) bool {
    return tag == .v8;
}

pub fn isJsvmBackend(tag: BackendType) bool {
    return tag == .jsvm;
}

/// Pointer-handle value backends that are not QuickJS (JSC, Escargot, Hermes, JSVM, V8).
pub fn isPointerValueBackend(tag: BackendType) bool {
    return tag == .jsc or tag == .escargot or tag == .hermes or tag == .jsvm or tag == .v8;
}

/// Whether this engine exposes the bytecode debugger hooks used by debugger.zig.
pub fn supportsDebugger(tag: BackendType) bool {
    return isQuickJsApiBackend(tag) or tag == .escargot;
}

/// Spike engines: gate advanced features until the native facade is complete.
pub fn isSpikeBackend(tag: BackendType) bool {
    return tag == .escargot or tag == .hermes or tag == .v8;
}

/// Whether the backend can retain compiler-assigned source identities for Debugger.scriptParsed and Debugger.getScriptSource.
pub fn supportsSourceJournal(tag: BackendType) bool {
    return isQuickJsApiBackend(tag) or tag == .escargot;
}

pub const ActiveEngine = Engine(active_backend);
pub const ActiveEngineModule = EngineModule(active_backend);

pub fn Engine(comptime tag: BackendType) type {
    return switch (tag) {
        .quickjs => @import("backend/quickjs.zig").QuickJsBackend,
        .quickjs_ng => @import("backend/quickjs_ng.zig").QuickJsNgBackend,
        .jsc => @import("backend/jsc.zig").JscBackend,
        .escargot => @import("backend/escargot.zig").EscargotBackend,
        .hermes => @import("backend/hermes.zig").HermesBackend,
        .jsvm => @import("backend/jsvm.zig").JsvmBackend,
        .v8 => @import("backend/v8.zig").V8Backend,
    };
}

/// Access the raw backend file module (includes file-level declarations like `qjs`, `jsc`, etc.)
pub fn EngineModule(comptime tag: BackendType) type {
    return switch (tag) {
        .quickjs => @import("backend/quickjs.zig"),
        .quickjs_ng => @import("backend/quickjs_ng.zig"),
        .jsc => @import("backend/jsc.zig"),
        .escargot => @import("backend/escargot.zig"),
        .hermes => @import("backend/hermes.zig"),
        .jsvm => @import("backend/jsvm.zig"),
        .v8 => @import("backend/v8.zig"),
    };
}

/// C ABI `jsbay_backend_t` values (keep in sync with include/jsbay.h).
pub const BackendC = enum(c_int) {
    quickjs_ng = 1,
    quickjs = 2,
    jsc = 3,
    escargot = 4,
    hermes = 5,
    jsvm = 6,
    v8 = 7,
    _,
};

pub fn libraryBackendC() BackendC {
    return switch (active_backend) {
        .quickjs_ng => .quickjs_ng,
        .quickjs => .quickjs,
        .jsc => .jsc,
        .escargot => .escargot,
        .hermes => .hermes,
        .jsvm => .jsvm,
        .v8 => .v8,
    };
}

pub fn backendToC(tag: BackendType) BackendC {
    return switch (tag) {
        .quickjs_ng => .quickjs_ng,
        .quickjs => .quickjs,
        .jsc => .jsc,
        .escargot => .escargot,
        .hermes => .hermes,
        .jsvm => .jsvm,
        .v8 => .v8,
    };
}

/// Capability bits for `jsbay_engine_capabilities_t.flags` (docs/embedding.md rows + draft §3.2).
pub const CapabilityFlags = struct {
    pub const heap_stack_limit: u32 = 1 << 0;
    pub const heap_usage_snapshot: u32 = 1 << 1;
    pub const interrupt_deadline: u32 = 1 << 2;
    pub const explicit_bytecode: u32 = 1 << 3;
    pub const persistent_bytecode_cache: u32 = 1 << 4;
    pub const cdp_source_debugger: u32 = 1 << 5;
    pub const safari_web_inspector: u32 = 1 << 6;
};

/// Derive capability flags from existing backend predicates / branches — not a parallel myth table.
pub fn libraryCapabilityFlags() u32 {
    return capabilityFlagsForInstance(active_backend, false);
}

/// Derive instance capabilities including per-instance cooperative execution policy.
pub fn capabilityFlagsForInstance(tag: BackendType, cooperative: bool) u32 {
    var flags: u32 = 0;
    // Interrupt + execution deadline only when mid-script requestInterrupt is real (QJS interrupt handler / JSC time-limit / V8 TerminateExecution). Escargot/Hermes/JSVM and cooperative instances refuse requestInterrupt — clear CAP_INTERRUPT_DEADLINE so capability discovery matches runtime_control.supportsMidScriptUserInterrupt.
    const interrupt_supported = !cooperative and ((!isSpikeBackend(tag) and tag != .jsvm and (tag != .jsc or
        @import("backend/jsc/polling_config.zig").supportsInterrupt())) or isV8Backend(tag));
    if (interrupt_supported) {
        flags |= CapabilityFlags.interrupt_deadline;
    }
    if (isQuickJsApiBackend(tag)) {
        // setMemoryLimit returns false on JSC; QJS fills MemoryUsage, JSC zeros.
        flags |= CapabilityFlags.heap_stack_limit;
        flags |= CapabilityFlags.heap_usage_snapshot;
        // Typed bytecode and cache evaluation use the primary typed context.
        flags |= CapabilityFlags.explicit_bytecode;
        if (build_options.bytecode_cache) {
            flags |= CapabilityFlags.persistent_bytecode_cache;
        }
    } else if (tag == .jsvm) {
        flags |= CapabilityFlags.heap_usage_snapshot;
    } else if (isV8Backend(tag)) {
        // V8 exposes Isolate heap stats cleanly, while dynamic mid-runtime memory limits remain unsupported (create-time max_heap_size is separate).
        flags |= CapabilityFlags.heap_usage_snapshot;
        flags |= CapabilityFlags.explicit_bytecode;
        if (build_options.bytecode_cache) {
            flags |= CapabilityFlags.persistent_bytecode_cache;
        }
    }
    if ((supportsDebugger(tag) or isHermesBackend(tag) or isV8Backend(tag)) and build_options.inspector) {
        flags |= CapabilityFlags.cdp_source_debugger;
    }
    if (tag == .jsc) {
        flags |= CapabilityFlags.safari_web_inspector;
    }
    return flags;
}

/// Declarations guaranteed to exist on every backend facade struct. Verified at compile time for ActiveEngine.
pub const required_backend_decls = [_][]const u8{
    "Context",
    "MapForEachFn",
    "Runtime",
    "SetForEachFn",
    "Value",
    "callFunction",
    "callFunctionNoArgs",
    "dataViewInfo",
    "dupValue",
    "eval",
    "evalDiscardingResult",
    "freeContext",
    "freeRuntime",
    "freeValue",
    "getArrayBufferSliceVal",
    "getContextOpaque",
    "getGlobalObject",
    "getIndex",
    "getLength",
    "getPropertyVal",
    "getTypedArrayBytesVal",
    "hasPendingCheckpointWork",
    "hasProperty",
    "instanceIdFromCtx",
    "isArray",
    "isArrayBufferVal",
    "isBigInt",
    "isBool",
    "isDataView",
    "isDate",
    "isFunction",
    "isMap",
    "isNull",
    "isNumber",
    "isObjectVal",
    "isSet",
    "isString",
    "isSymbol",
    "isTypedArrayVal",
    "isUndefined",
    "jsonParseVal",
    "jsonStringify",
    "jsonStringifyVal",
    "mapForEach",
    "mapSet",
    "mapSetToJson",
    "mapSize",
    "newArray",
    "newArrayBufferCopyVal",
    "newArrayBufferNoCopyVal",
    "newBigIntI64",
    "newBigIntU64",
    "newBoolVal",
    "newContext",
    "newDataViewFromBuffer",
    "newDate",
    "newFloat64Val",
    "newInt32Val",
    "newMap",
    "newMapFromJson",
    "newNullVal",
    "newObject",
    "newRuntime",
    "newSet",
    "newSetFromJson",
    "newStringVal",
    "newTypedArrayFromBufferVal",
    "newUndefinedVal",
    "nullValue",
    "processPendingJobs",
    "registerConsole",
    "registerTimers",
    "runGc",
    "sameValue",
    "setAdd",
    "setContextOpaque",
    "setForEach",
    "setMaxStackSize",
    "setPropertyStr",
    "setSize",
    "toBigIntI64",
    "toBigIntU64",
    "toBool",
    "toDateMs",
    "toFloat64",
    "toInt32",
    "undefinedValue",
    "valueToString",
    "valueToStringAlloc",
    "valueToStringVal",
};

fn assertTypeDecl(comptime BackendStruct: type, comptime decl_name: []const u8) void {
    if (!@hasDecl(BackendStruct, decl_name)) {
        @compileError("ActiveEngine backend is missing required type declaration: " ++ decl_name);
    }
    if (@TypeOf(@field(BackendStruct, decl_name)) != type) {
        @compileError("ActiveEngine backend declaration must be a type: " ++ decl_name);
    }
}

fn assertFnExact(comptime BackendStruct: type, comptime decl_name: []const u8, comptime ExpectedFn: type) void {
    if (!@hasDecl(BackendStruct, decl_name)) {
        @compileError("ActiveEngine backend is missing required function: " ++ decl_name);
    }
    const Actual = @TypeOf(@field(BackendStruct, decl_name));
    const actual_info = @typeInfo(Actual);
    if (actual_info != .@"fn") {
        @compileError("ActiveEngine backend declaration must be a function: " ++ decl_name);
    }
    const a = actual_info.@"fn";
    const e = @typeInfo(ExpectedFn).@"fn";
    if (a.attrs.@"callconv" != .auto and a.attrs.@"callconv" != .@"inline") {
        @compileError("ActiveEngine backend function calling convention mismatch for " ++ decl_name ++ ": got " ++ @typeName(Actual));
    }
    if (a.param_types.len != e.param_types.len or a.return_type != e.return_type) {
        @compileError("ActiveEngine backend function signature mismatch for " ++ decl_name ++
            ": expected " ++ @typeName(ExpectedFn) ++ ", got " ++ @typeName(Actual));
    }
    inline for (e.param_types, 0..) |ep, i| {
        if (a.param_types[i] != ep) {
            @compileError("ActiveEngine backend function parameter mismatch for " ++ decl_name ++
                ": expected " ++ @typeName(ExpectedFn) ++ ", got " ++ @typeName(Actual));
        }
    }
}

fn assertFnCoercibleReturn(comptime BackendStruct: type, comptime decl_name: []const u8, comptime ExpectedParams: []const type, comptime TargetRet: type) void {
    if (!@hasDecl(BackendStruct, decl_name)) {
        @compileError("ActiveEngine backend is missing required function: " ++ decl_name);
    }
    const info = @typeInfo(@TypeOf(@field(BackendStruct, decl_name)));
    if (info != .@"fn") {
        @compileError("ActiveEngine backend declaration must be a function: " ++ decl_name);
    }
    const f = info.@"fn";
    if (f.param_types.len != ExpectedParams.len) {
        @compileError("ActiveEngine backend parameter count mismatch for " ++ decl_name);
    }
    inline for (ExpectedParams, 0..) |P, i| {
        if (f.param_types[i] != P) {
            @compileError("ActiveEngine backend parameter type mismatch for " ++ decl_name);
        }
    }
    const Ret = f.return_type orelse @compileError("ActiveEngine backend return type missing for " ++ decl_name);
    if (Ret != TargetRet) {
        // Allow mutable-pointer object handle (e.g., JSC JSObjectRef) when it coerces directly to Value (JSValueRef).
        _ = @as(TargetRet, @as(Ret, undefined));
    }
}

fn isOptionalByteSlice(comptime T: type) bool {
    return T == ?[]const u8 or T == ?[]u8;
}

fn assertOptionalByteSliceReturn(comptime BackendStruct: type, comptime decl_name: []const u8, comptime ExpectedParams: []const type) void {
    if (!@hasDecl(BackendStruct, decl_name)) {
        @compileError("ActiveEngine backend is missing required function: " ++ decl_name);
    }
    const info = @typeInfo(@TypeOf(@field(BackendStruct, decl_name)));
    if (info != .@"fn") {
        @compileError("ActiveEngine backend declaration must be a function: " ++ decl_name);
    }
    const f = info.@"fn";
    if (f.param_types.len != ExpectedParams.len) {
        @compileError("ActiveEngine backend parameter count mismatch for " ++ decl_name);
    }
    inline for (ExpectedParams, 0..) |P, i| {
        if (f.param_types[i] != P) {
            @compileError("ActiveEngine backend parameter type mismatch for " ++ decl_name);
        }
    }
    const Ret = f.return_type orelse @compileError("ActiveEngine backend return type missing for " ++ decl_name);
    if (!isOptionalByteSlice(Ret)) {
        @compileError("ActiveEngine backend return type mismatch for " ++ decl_name ++
            ": expected ?[]const u8 or ?[]u8, got " ++ @typeName(Ret));
    }
}

fn assertOptionalOrSameReturn(comptime BackendStruct: type, comptime decl_name: []const u8, comptime ExpectedParams: []const type, comptime Inner: type) void {
    if (!@hasDecl(BackendStruct, decl_name)) {
        @compileError("ActiveEngine backend is missing required function: " ++ decl_name);
    }
    const info = @typeInfo(@TypeOf(@field(BackendStruct, decl_name)));
    if (info != .@"fn") {
        @compileError("ActiveEngine backend declaration must be a function: " ++ decl_name);
    }
    const f = info.@"fn";
    if (f.param_types.len != ExpectedParams.len) {
        @compileError("ActiveEngine backend parameter count mismatch for " ++ decl_name);
    }
    inline for (ExpectedParams, 0..) |P, i| {
        if (f.param_types[i] != P) {
            @compileError("ActiveEngine backend parameter type mismatch for " ++ decl_name);
        }
    }
    const Ret = f.return_type orelse @compileError("ActiveEngine backend return type missing for " ++ decl_name);
    const ok = Ret == ?Inner or (Ret == Inner and @typeInfo(Inner) == .optional);
    if (!ok) {
        @compileError("ActiveEngine backend return type mismatch for " ++ decl_name ++ ": got " ++ @typeName(Ret));
    }
}

fn assertOptionalStructField(comptime T: type, comptime field_name: []const u8, comptime FieldType: type, comptime decl_name: []const u8) void {
    const opt = @typeInfo(T);
    if (opt != .optional) {
        @compileError("ActiveEngine backend return type must be optional for " ++ decl_name);
    }
    const child = opt.optional.child;
    if (@typeInfo(child) != .@"struct" or !@hasField(child, field_name)) {
        @compileError("ActiveEngine backend return struct for " ++ decl_name ++ " missing field: " ++ field_name);
    }
    if (@FieldType(child, field_name) != FieldType) {
        @compileError("ActiveEngine backend return struct field type mismatch for " ++ decl_name ++ "." ++ field_name);
    }
}

pub fn assertBackendContract(comptime BackendStruct: type) void {
    // 1. Verify required type declarations and C callback typedefs.
    assertTypeDecl(BackendStruct, "Runtime");
    assertTypeDecl(BackendStruct, "Context");
    assertTypeDecl(BackendStruct, "Value");
    assertTypeDecl(BackendStruct, "MapForEachFn");
    assertTypeDecl(BackendStruct, "SetForEachFn");

    const R = BackendStruct.Runtime;
    const C = BackendStruct.Context;
    const V = BackendStruct.Value;
    const MapFn = BackendStruct.MapForEachFn;
    const SetFn = BackendStruct.SetForEachFn;

    if (MapFn != fn (C, ?*anyopaque, V, V) callconv(.c) bool) {
        @compileError("ActiveEngine backend MapForEachFn signature mismatch: got " ++ @typeName(MapFn));
    }
    if (SetFn != fn (C, ?*anyopaque, V) callconv(.c) bool) {
        @compileError("ActiveEngine backend SetForEachFn signature mismatch: got " ++ @typeName(SetFn));
    }

    // 2. Verify every required function declaration's exact signature.
    assertOptionalOrSameReturn(BackendStruct, "newRuntime", &.{}, R);
    assertOptionalOrSameReturn(BackendStruct, "newContext", &.{R}, C);
    assertFnExact(BackendStruct, "freeContext", fn (C) void);
    assertFnExact(BackendStruct, "freeRuntime", fn (R) void);
    assertFnExact(BackendStruct, "runGc", fn (R) void);
    assertFnExact(BackendStruct, "setMaxStackSize", fn (R, usize) void);
    assertFnExact(BackendStruct, "setContextOpaque", fn (C, ?*anyopaque) void);
    assertFnExact(BackendStruct, "getContextOpaque", fn (C) ?*anyopaque);
    assertFnExact(BackendStruct, "instanceIdFromCtx", fn (C) i32);
    assertFnExact(BackendStruct, "registerConsole", fn (C) void);
    assertFnExact(BackendStruct, "registerTimers", fn (C) void);
    assertFnExact(BackendStruct, "hasPendingCheckpointWork", fn (C) bool);
    assertFnExact(BackendStruct, "processPendingJobs", fn (C) void);

    assertFnExact(BackendStruct, "eval", fn (C, []const u8, []const u8) types.EvalResult);
    assertFnExact(BackendStruct, "evalDiscardingResult", fn (C, []const u8, []const u8) types.EvalResult);
    assertFnExact(BackendStruct, "callFunction", fn (C, V, V, []const V) ?V);
    assertFnExact(BackendStruct, "callFunctionNoArgs", fn (C, V) ?[]const u8);

    assertFnExact(BackendStruct, "undefinedValue", fn () V);
    assertFnExact(BackendStruct, "nullValue", fn () V);
    assertFnExact(BackendStruct, "newUndefinedVal", fn (C) V);
    assertFnExact(BackendStruct, "newNullVal", fn (C) V);
    assertFnExact(BackendStruct, "newBoolVal", fn (C, bool) V);
    assertFnExact(BackendStruct, "newInt32Val", fn (C, i32) V);
    assertFnExact(BackendStruct, "newFloat64Val", fn (C, f64) V);
    assertFnExact(BackendStruct, "newStringVal", fn (C, []const u8) V);
    assertFnCoercibleReturn(BackendStruct, "newObject", &.{C}, V);
    assertFnExact(BackendStruct, "newArray", fn (C, u32) ?V);
    assertFnCoercibleReturn(BackendStruct, "getGlobalObject", &.{C}, V);
    assertFnExact(BackendStruct, "dupValue", fn (C, V) V);
    assertFnExact(BackendStruct, "freeValue", fn (C, V) void);
    assertFnExact(BackendStruct, "sameValue", fn (C, V, V) bool);

    assertFnExact(BackendStruct, "isUndefined", fn (C, V) bool);
    assertFnExact(BackendStruct, "isNull", fn (C, V) bool);
    assertFnExact(BackendStruct, "isBool", fn (C, V) bool);
    assertFnExact(BackendStruct, "isNumber", fn (C, V) bool);
    assertFnExact(BackendStruct, "isString", fn (C, V) bool);
    assertFnExact(BackendStruct, "isSymbol", fn (C, V) bool);
    assertFnExact(BackendStruct, "isObjectVal", fn (C, V) bool);
    assertFnExact(BackendStruct, "isArray", fn (C, V) bool);
    assertFnExact(BackendStruct, "isFunction", fn (C, V) bool);
    assertFnExact(BackendStruct, "isDate", fn (C, V) bool);
    assertFnExact(BackendStruct, "isBigInt", fn (C, V) bool);
    assertFnExact(BackendStruct, "isMap", fn (C, V) bool);
    assertFnExact(BackendStruct, "isSet", fn (C, V) bool);
    assertFnExact(BackendStruct, "isDataView", fn (C, V) bool);
    assertFnExact(BackendStruct, "isArrayBufferVal", fn (C, V) bool);
    assertFnExact(BackendStruct, "isTypedArrayVal", fn (C, V) bool);

    assertFnExact(BackendStruct, "toBool", fn (C, V) ?bool);
    assertFnExact(BackendStruct, "toInt32", fn (C, V) ?i32);
    assertFnExact(BackendStruct, "toFloat64", fn (C, V) ?f64);
    assertFnExact(BackendStruct, "toDateMs", fn (C, V) ?i64);
    assertFnExact(BackendStruct, "toBigIntI64", fn (C, V) ?i64);
    assertFnExact(BackendStruct, "toBigIntU64", fn (C, V) ?u64);
    assertFnExact(BackendStruct, "newDate", fn (C, i64) V);
    assertFnExact(BackendStruct, "newBigIntI64", fn (C, i64) V);
    assertFnExact(BackendStruct, "newBigIntU64", fn (C, u64) V);

    assertFnExact(BackendStruct, "getPropertyVal", fn (C, V, [*:0]const u8) ?V);
    assertFnExact(BackendStruct, "setPropertyStr", fn (C, V, [*:0]const u8, V) void);
    assertFnExact(BackendStruct, "hasProperty", fn (C, V, [*:0]const u8) bool);
    assertFnExact(BackendStruct, "getIndex", fn (C, V, u32) ?V);
    assertFnExact(BackendStruct, "getLength", fn (C, V) ?u32);

    assertOptionalByteSliceReturn(BackendStruct, "valueToString", &.{ C, V });
    assertFnExact(BackendStruct, "valueToStringAlloc", fn (std.mem.Allocator, C, V) ?[]u8);
    assertOptionalByteSliceReturn(BackendStruct, "valueToStringVal", &.{ C, V });
    assertOptionalByteSliceReturn(BackendStruct, "jsonStringify", &.{ C, V });
    assertOptionalByteSliceReturn(BackendStruct, "jsonStringifyVal", &.{ C, V });
    assertFnExact(BackendStruct, "jsonParseVal", fn (C, []const u8) ?V);

    assertFnExact(BackendStruct, "mapSetToJson", fn (C, V) ?[]const u8);
    assertFnExact(BackendStruct, "newMapFromJson", fn (C, []const u8) V);
    assertFnExact(BackendStruct, "newSetFromJson", fn (C, []const u8) V);
    assertFnExact(BackendStruct, "mapSize", fn (C, V) ?usize);
    assertFnExact(BackendStruct, "setSize", fn (C, V) ?usize);
    assertFnExact(BackendStruct, "newMap", fn (C) V);
    assertFnExact(BackendStruct, "newSet", fn (C) V);
    assertFnExact(BackendStruct, "mapSet", fn (C, V, V, V) bool);
    assertFnExact(BackendStruct, "setAdd", fn (C, V, V) bool);
    assertFnExact(BackendStruct, "mapForEach", fn (C, V, ?*anyopaque, *const MapFn) bool);
    assertFnExact(BackendStruct, "setForEach", fn (C, V, ?*anyopaque, *const SetFn) bool);

    assertFnExact(BackendStruct, "getArrayBufferSliceVal", fn (C, V) ?[]u8);
    assertFnExact(BackendStruct, "newArrayBufferCopyVal", fn (C, []const u8) V);
    assertFnExact(BackendStruct, "newDataViewFromBuffer", fn (C, V, usize, usize) V);

    // Structural checks for backend-family variants (dataViewInfo, getTypedArrayBytesVal, newArrayBufferNoCopyVal, newTypedArrayFromBufferVal).
    {
        const dv_info = @typeInfo(@TypeOf(@field(BackendStruct, "dataViewInfo"))).@"fn";
        if (dv_info.param_types.len != 2 or dv_info.param_types[0] != C or dv_info.param_types[1] != V) {
            @compileError("ActiveEngine backend dataViewInfo parameter mismatch");
        }
        const DvRet = dv_info.return_type.?;
        assertOptionalStructField(DvRet, "bytes", []u8, "dataViewInfo");
        assertOptionalStructField(DvRet, "byte_offset", usize, "dataViewInfo");
        assertOptionalStructField(DvRet, "byte_length", usize, "dataViewInfo");
    }
    {
        const ta_info = @typeInfo(@TypeOf(@field(BackendStruct, "getTypedArrayBytesVal"))).@"fn";
        if (ta_info.param_types.len != 2 or ta_info.param_types[0] != C or ta_info.param_types[1] != V) {
            @compileError("ActiveEngine backend getTypedArrayBytesVal parameter mismatch");
        }
        const TaRet = ta_info.return_type.?;
        assertOptionalStructField(TaRet, "bytes", []u8, "getTypedArrayBytesVal");
        assertOptionalStructField(TaRet, "kind", c_int, "getTypedArrayBytesVal");
    }
    {
        const nc_info = @typeInfo(@TypeOf(@field(BackendStruct, "newArrayBufferNoCopyVal"))).@"fn";
        if (nc_info.param_types.len != 4 or nc_info.param_types[0] != C or nc_info.param_types[1] != []u8 or nc_info.param_types[3] != ?*anyopaque or nc_info.return_type != V) {
            @compileError("ActiveEngine backend newArrayBufferNoCopyVal signature mismatch");
        }
    }
    {
        const nt_type = @TypeOf(@field(BackendStruct, "newTypedArrayFromBufferVal"));
        if (nt_type != fn (C, c_int, V) V and nt_type != fn (C, V, c_int, usize, usize) V) {
            @compileError("ActiveEngine backend newTypedArrayFromBufferVal signature mismatch: got " ++ @typeName(nt_type));
        }
    }

    // Keep required_backend_decls in lockstep with the contract checks above.
    inline for (required_backend_decls) |decl_name| {
        if (!@hasDecl(BackendStruct, decl_name)) {
            @compileError("ActiveEngine backend is missing required declaration: " ++ decl_name);
        }
    }
}

comptime {
    assertBackendContract(ActiveEngine);
}

/// Comptime capability traits for the active backend, used by shared layers instead of ad-hoc backend tag comparisons.
pub const Traits = struct {
    uses_quickjs_c_api: bool,
    uses_jsc_c_api: bool,
    uses_bridge_rooted_values: bool,
    uses_bridge_local_bind: bool,
    uses_spike_throw: bool,
    supports_persistent_bytecode_cache: bool,
    supports_v8_interrupt: bool,
    supports_jsc_interrupt: bool,
    supports_hermes_watchdog: bool,
    supports_jsc_remote_inspector: bool,
    supports_quickjs_vm_entry: bool,
};

pub fn traitsFor(comptime tag: BackendType) Traits {
    return .{
        .uses_quickjs_c_api = isQuickJsApiBackend(tag),
        .uses_jsc_c_api = isJscApiBackend(tag),
        .uses_bridge_rooted_values = tag == .hermes or tag == .jsvm or tag == .v8,
        .uses_bridge_local_bind = tag == .v8 or tag == .jsvm,
        .uses_spike_throw = isSpikeBackend(tag) or tag == .jsvm,
        .supports_persistent_bytecode_cache = isQuickJsApiBackend(tag) or tag == .v8,
        .supports_v8_interrupt = tag == .v8,
        .supports_jsc_interrupt = tag == .jsc,
        .supports_hermes_watchdog = tag == .hermes,
        .supports_jsc_remote_inspector = tag == .jsc,
        .supports_quickjs_vm_entry = isQuickJsApiBackend(tag),
    };
}

pub const active_traits: Traits = traitsFor(active_backend);

pub fn takePendingJobDrainInterrupted(ctx: ActiveEngine.Context) bool {
    if (comptime isQuickJsApiBackend(active_backend)) {
        return ActiveEngineModule.takePendingJobDrainInterrupted(ctx);
    }
    return false;
}

pub fn newInterruptedError(ctx: ActiveEngine.Context) ActiveEngine.Value {
    if (comptime isQuickJsApiBackend(active_backend)) {
        _ = ActiveEngineModule.qjs.JS_ThrowInternalError(ctx, "interrupted");
        return ActiveEngineModule.qjs.JS_GetException(ctx);
    }
    return ActiveEngine.newStringVal(ctx, "InternalError: interrupted");
}

/// Concrete backend native entry points for the ABI layer. Declarations are analyzed lazily, so only the active backend's branches reference them.
pub const native = struct {
    pub const escargot = @import("backend/escargot/c_api.zig");
    pub const hermes = @import("backend/hermes/c_api.zig");
    pub const hermes_local_ops = @import("backend/hermes/local_ops.zig");
    pub const jsc = @import("backend/jsc.zig");
    pub const jsc_c = @import("backend/jsc/jsc_c.zig");
    pub const jsc_common = @import("backend/jsc/common.zig");
    pub const jsc_object_intrinsics = @import("backend/jsc/object_intrinsics.zig");
    pub const jsc_value = @import("backend/jsc/value.zig");
    pub const jsc_weak = @import("backend/jsc/weak.zig");
    pub const jsvm = @import("backend/jsvm/c_api.zig");
    pub const v8 = @import("backend/v8/c_api.zig");
};
