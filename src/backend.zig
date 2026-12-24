//! Backend selection — comptime type alias for the active JS engine.

const build_options = @import("build_options");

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

/// Declarations guaranteed to exist on every backend facade struct.
/// Verified at compile time for ActiveEngine.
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

pub fn assertBackendContract(comptime BackendStruct: type) void {
    inline for (required_backend_decls) |decl_name| {
        if (!@hasDecl(BackendStruct, decl_name)) {
            @compileError("ActiveEngine backend is missing required declaration: " ++ decl_name);
        }
    }
}

comptime {
    assertBackendContract(ActiveEngine);
}

/// Comptime capability traits for the active backend, used by shared layers
/// instead of ad-hoc backend tag comparisons.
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
