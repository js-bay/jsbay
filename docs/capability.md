# Backend capabilities

Select one backend per build with `-Dbackend=<name>`. The default is `quickjs`. Escargot and Hermes are experimental. See [production gaps](production-gaps.md) for their build requirements and lifecycle risks.

**Supported** means JS Bay implements the listed operation. **Partial** means the operation has a narrower scope or depends on a platform feature. **Unsupported** means the backend lacks that operation through JS Bay. **Unverified** means compatibility on the specified target is unknown.

| Capability | `quickjs` | `quickjs_ng` | `jsc` | `jsvm` | `v8` | `escargot` | `hermes` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Script evaluation and object operations | Supported | Supported | Supported | Supported | Supported | Supported | Supported |
| Promises and host-created deferred values | Supported | Supported | Supported | Supported | Supported | Supported | Supported |
| Host rejection tracking | Supported | Supported | Unsupported | Unsupported | Supported | Supported | Supported |
| CommonJS source and `require` | Supported | Supported | Supported | Supported | Supported | Supported | Supported |
| ES modules with Zig `ModuleLoader` | Supported | Supported | Partial | Unsupported | Supported | Supported | Partial |
| Explicit bytecode compilation and execution | Supported | Supported | Unsupported | Unsupported | Supported | Unsupported | Partial |
| Persistent cache for typed evaluation | Supported | Supported | Unsupported | Unsupported | Supported | Unsupported | Unsupported |
| CommonJS bytecode cache | Supported | Supported | Unsupported | Unsupported | Supported | Unsupported | Unsupported |
| Creation option `max_heap_size` | Unsupported | Unsupported | Unsupported | Partial | Supported | Unsupported | Supported |
| Runtime `setMemoryLimit` | Supported | Supported | Unsupported | Unsupported | Unsupported | Unsupported | Unsupported |
| Heap usage statistics | Supported | Supported | Unsupported | Supported | Supported | Partial | Partial |
| User interrupt during script execution | Supported | Supported | Partial | Unsupported | Supported | Unsupported | Unsupported |
| In-process CDP inspection | Supported | Supported | Partial | Partial | Supported | Supported | Supported |
| In-process CDP source debugging | Supported | Supported | Unsupported | Unsupported | Supported | Supported | Supported |

## Build and instance options

Use `jsbay_library_capabilities` for the linked backend and `jsbay_engine_capabilities` for a live instance. The table assumes a non-cooperative instance with Inspector and bytecode caching enabled. Cooperative execution clears `JSBAY_CAP_INTERRUPT_DEADLINE`. JSC requires polling traps for interrupts and nonzero execution deadlines. See [embedding](embedding.md) for platform options.

The `max_heap_size` row describes the creation option only. QuickJS and QuickJS-NG use `setMemoryLimit` after creation. Passing zero to that setter removes the limit. Only these two backends advertise `JSBAY_CAP_HEAP_STACK_LIMIT`.

JSC uses the system framework on Apple targets. JSVM requires an OpenHarmony target and `-Dohos-sysroot`. V8 uses `-Dv8-install` or `JSBAY_V8_INSTALL` to locate its native libraries. JSC and JSVM expose limited CDP domains without an in-process source debugger. See [Inspector](inspector.md) for Safari and the external JSC bridge. Inspector compatibility on physical iOS 26.5 devices remains **Unverified**.

## Memory and interruption

Set `EngineConfig.max_heap_size` in Zig or `jsbay_engine_options_t.max_heap_size` in `jsbay_engine_create` in C. JSVM passes a nonzero value to `JSVM_CreateVMOptions.maxOldGenerationSize`, which limits the old generation only. V8 uses `ConfigureDefaultsFromHeapSize`. Hermes sets `GCConfig.MaxHeapSize` and lowers the initial heap size if needed. A zero Hermes option uses `-Dhermes-max-heap`, with the Hermes default of 3 GiB when both are zero. These settings leave native allocations and process memory outside their scope.

Zig `setMemoryLimit` and `requestInterrupt` return `bool`. The C functions `jsbay_engine_set_memory_limit` and `jsbay_engine_request_interrupt` return `jsbay_status_t`. For a valid live instance, an accepted operation returns `true` in Zig or `JSBAY_OK` in C. An unsupported operation returns `false` in Zig or `JSBAY_UNSUPPORTED` in C. See [runtime limits](runtime-limits.md) for deadline and cancellation behavior.

Escargot and Hermes can accept a user interrupt to stop pending job drains and asynchronous error delivery when a typed error observer is registered. Hermes also requires non-cooperative execution. Neither backend interrupts a running script through this request. Hermes can interrupt execution during stop or destroy.

Escargot reports total and heap sizes. Hermes reports allocated bytes and heap size. These estimates populate `malloc_size` and `memory_used_size` without the detailed QuickJS counters. JSVM uses `OH_JSVM_GetHeapStatistics`.

## Modules and bytecode

JSC module loading depends on the Objective-C bridge on supported Apple targets. Escargot uses its native module loader. Hermes transforms ES modules into CommonJS and handles top-level `await` with an async wrapper. Some import attributes are unsupported. The stable C ABI has no general module-loader registration.

The QuickJS backends use their own bytecode formats. V8 uses `ScriptCompiler::CachedData`. Hermes compiles `.hbc` with `hermesc` and runs it through JSI. Set `JSBAY_HERMESC` to override compiler discovery. Hermes implements explicit bytecode operations but leaves the `JSBAY_CAP_EXPLICIT_BYTECODE` and `JSBAY_CAP_PERSISTENT_BYTECODE_CACHE` clear. Typed evaluation and CommonJS loading use source on Hermes.

## Host integration

The Escargot and Hermes binding path uses `spikeInstallEx` in `src/abi/api_bind.zig` for callbacks including `jsbay_engine_bind_local`. Keep Escargot context access on its creating thread. Both backends support native handle methods, with finalizer timing limits described in [production gaps](production-gaps.md).

Hermes queues rejection candidates through `HermesInternal.enablePromiseRejectionTracker` and flushes them after microtask draining. A handler attached before reporting can cancel the candidate. JSVM's `jsvm_set_rejection_tracker` returns `false`. JSC can track host-created promises separately from rejection reporting.

Internally, Zig `engine.destroy(instance_id)` returns without destroying a runtime again once the instance is gone. The C ABI uses a generation-bearing handle. Repeating `jsbay_engine_destroy` on a destroyed handle returns `JSBAY_INSTANCE_NOT_FOUND`.
