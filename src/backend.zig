//! Backend selection — comptime type alias for the active JS engine.

const build_options = @import("build_options");

pub const BackendType = @TypeOf(build_options.backend);

pub const active_backend = build_options.backend;

/// Bitmask of engines linked into this artifact (`-Dbackends=` / single `-Dbackend=`).
pub const packed_backend_bits: u32 = build_options.packed_backend_bits;
pub const multi_pack: bool = build_options.multi_pack;

pub fn isPacked(tag: BackendType) bool {
    const bit: u32 = switch (tag) {
        .quickjs_ng => 1 << 0,
        .quickjs => 1 << 1,
        .jsc => 1 << 2,
        .escargot => 1 << 3,
        .hermes => 1 << 4,
        .jsvm => 1 << 5,
        .v8 => 1 << 6,
    };
    return (packed_backend_bits & bit) != 0;
}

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
    primary = 0,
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

/// Map a C backend tag to Zig. `primary` (0) resolves to the pack primary. Unknown integers return null.
pub fn backendFromC(raw: c_int) ?BackendType {
    if (raw == @backingInt(BackendC.primary)) return active_backend;
    return switch (raw) {
        @backingInt(BackendC.quickjs_ng) => .quickjs_ng,
        @backingInt(BackendC.quickjs) => .quickjs,
        @backingInt(BackendC.jsc) => .jsc,
        @backingInt(BackendC.escargot) => .escargot,
        @backingInt(BackendC.hermes) => .hermes,
        @backingInt(BackendC.jsvm) => .jsvm,
        @backingInt(BackendC.v8) => .v8,
        else => null,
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
    return capabilityFlagsFor(active_backend, true);
}

/// Derive capabilities for an instance using the selected backend and primary-only public API limits.
pub fn capabilityFlagsFor(tag: BackendType, primary: bool) u32 {
    return capabilityFlagsForInstance(tag, primary, false);
}

/// Derive instance capabilities including per-instance cooperative execution policy.
pub fn capabilityFlagsForInstance(tag: BackendType, primary: bool, cooperative: bool) u32 {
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
        if (primary) flags |= CapabilityFlags.explicit_bytecode;
        if (primary and build_options.bytecode_cache) {
            flags |= CapabilityFlags.persistent_bytecode_cache;
        }
    } else if (tag == .jsvm) {
        flags |= CapabilityFlags.heap_usage_snapshot;
    } else if (isV8Backend(tag)) {
        // V8 exposes Isolate heap stats cleanly, while dynamic mid-runtime memory limits remain unsupported (create-time max_heap_size is separate).
        flags |= CapabilityFlags.heap_usage_snapshot;
        if (primary) flags |= CapabilityFlags.explicit_bytecode;
        if (primary and build_options.bytecode_cache) {
            flags |= CapabilityFlags.persistent_bytecode_cache;
        }
    }
    if (primary and (supportsDebugger(tag) or isHermesBackend(tag) or isV8Backend(tag)) and build_options.inspector) {
        flags |= CapabilityFlags.cdp_source_debugger;
    }
    if (primary and tag == .jsc) {
        flags |= CapabilityFlags.safari_web_inspector;
    }
    return flags;
}
