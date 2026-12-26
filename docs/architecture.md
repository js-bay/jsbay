# Architecture

JS Bay presents one Zig and C-facing runtime API over QuickJS, QuickJS-NG, JavaScriptCore, OpenHarmony JSVM, V8, and experimental Escargot/Hermes backends. Build options select one statically linked backend (`-Dbackend=`) in `src/backend.zig` at build time rather than loading runtime plug-ins. `src/root.zig` is the public Zig entry point, and `src/engine.zig` owns instance creation, evaluation, event-loop progress, and destruction.

## Package boundaries

The root package uses nine repository-local packages: `libs/zev`, `libs/js_event_loop`, `libs/inspector`, `libs/inspector_transport`, `libs/bytecode_cache`, `libs/commonjs`, `libs/simd_utf`, `libs/debug_gate`, and `libs/paged_slab`, plus the external `hyper_value` package. The public Zig module exposes the `simd_utf` utility. The `test-packages` build target runs the local package suites. The separate `test-state-tcas` target runs a harness for the external `state_tcas` dependency. `inspector_transport` depends on `inspector`, and `bytecode_cache` and `commonjs` have no JavaScript-engine dependency. Package READMEs describe generic APIs and standalone usage where available.

`libs/inspector` defines CDP state and the transport interface. `src/inspector/` supplies this engine's operations. `libs/inspector_transport` is an optional loopback HTTP/WebSocket transport and does not define Inspector semantics.

`libs/commonjs` manages canonical IDs, loading transactions, cyclic partial exports, instance caching, and cache-reference release through loader, execution, and reference callbacks. `src/script/cjs/` handles VM wrapper execution, per-module `require` closures, native registration, bytecode policy, admission, and teardown timing. The package has no engine-wide Host, backend, or instance map. See the [standalone contract](../libs/commonjs/README.md). It is maintained in this repository and is not published separately.

`libs/paged_slab` provides a generic 64-slot structure-of-arrays (`SoA`) generational slab directory (`Directory(T, RouteMeta, Config)`) with lock-free cross-thread metadata stamps and epoch-fenced route slots in static storage. It backs persistent C ABI value handles in `src/abi/api_value.zig` and per-instance pre-interned property keys in `src/abi/property_keys.zig`. See [paged_slab](../libs/paged_slab/README.md).

## Runtime model

An instance has one owner thread. Evaluation and value access run there. Cross-thread work uses dispatch and callback mechanisms and must not retain backend values across the boundary. Destruction closes new public work before active callbacks unwind.

Zev owns OS waiting, wakeups, timer deadlines, and snapshots of ready notifier and timer callbacks. The JavaScript event-loop scheduler owns task priority, checkpoints, execution budgets, and host ticks; it decides which JavaScript work runs in each turn. Each turn starts at most one queued JavaScript task and drains its microtasks. Timers, native tasks, and thread-safe function calls share that boundary.

`EngineConfig.module_loader` is the ES module-loader contract. QuickJS backends use resolve and load callbacks; supported Apple targets use a private Objective-C bridge. Source storage returned by `load` must remain valid after the callback returns. See [the API contract](api-contract.md) for opaque-value ownership and [runtime limits](runtime-limits.md) for resource controls.

## Source layout

Root-level `src/` files are public facades or build/test entry points, including:

```text
root.zig  engine.zig  backend.zig  types.zig  c_api.zig
c_api_bind_async.zig  c_api_bytecode.zig  c_api_local.zig  c_api_loop.zig  c_api_value.zig
internal_tools.zig  test262_host.zig  test_api.zig  cjs_component_tests.zig  utf16_backend.zig
```

All new implementation files belong to one of these directories.

| Directory | Responsibility |
| --- | --- |
| `backend/` | A backend facade and engine-specific implementation. |
| `abi/` | C-compatible values, scoped local frames, property keys, callbacks, and opaque handles. |
| `platform/` | Platform compatibility, low-level I/O, synchronization, and stack probing. |
| `runtime/` | Instance state, owner-thread checks, turn admission gate, dispatch, scheduling, timers, async work, and limits. |
| `inspector/` | Engine-side CDP integration. Protocol state and network transport stay in `libs/`. |
| `value/` | Values, references, host objects, buffers, symbols, and native-handle lifetime. |
| `script/` | Evaluation, modules, bytecode, and persistent-cache integration. |
| `tests/` | Root-package Zig tests. Consumer and platform tests are in the repository-level `tests/`. |

Supported single-backend build targets are `quickjs_ng`, `quickjs`, `jsc`, `jsvm`, `v8`, `escargot`, and `hermes`. A backend facade at `src/backend/<name>.zig` selects and exports the implementation below `src/backend/<name>/`. Shared QuickJS-family C and Zig support belongs in `src/backend/quickjs_common/`; it must not acquire a JSC dependency.

Do not add root-level forwarding files or move engine implementation into a standalone package merely to shorten imports. Directory placement follows ownership and dependency boundaries, not file size.

Within `src/abi/` and `src/runtime/`, the Turn and LocalScope C ABI path separates handle encoding, stack-scoped locals, pre-interned property keys, and generation-fenced fast-path admission:

- `src/abi/js_value.zig` binds the external `hyper_value` NaN-boxing core to the JS Bay 8-tag ABI (`0xFFF8..0xFFFF`), `undefined`/`null` sentinels, and up to 6-byte UTF-8 SSO strings.
- `src/abi/handle_codec.zig` defines `HandleCodec`, packing `paged_slab.SlotRef` page, offset, generation, and tag bits into 64-bit `TAG_HANDLE` words.
- `src/abi/local_scope.zig` implements `jsbay_engine_with_local_scope`, `jsbay_engine_with_turn`, stack-scoped `LocalFrame` storage (128 inline slots plus 128-slot overflow chunks), inline `js_value` primitives and up to 6-byte UTF-8 SSO strings, mark/rewind/escape operations, `jsbay_local_*` calls, and zero-boxing `jsbay_engine_bind_local` callbacks.
- `src/abi/property_keys.zig` interns instance-bound property keys (`JSAtom` on QuickJS backends and protected `JSStringRef`/`JSValueRef` on JavaScriptCore) inside a per-instance `paged_slab` directory.
- `src/runtime/turn_directory.zig` maintains a static `.bss` generation-fenced gate so owner-thread `jsbay_engine_with_turn`, `jsbay_value_retain`, and `jsbay_value_release` fast paths pin and enter an admitted instance without touching global registry locks.

## QuickJS-family sharing

The QuickJS and QuickJS-NG facades specialize shared algorithms with their own native API namespace. Buffers, collections, dates, bytecode, CommonJS evaluation, ES module loading, external values, host function marshalling, job hooks, symbols, timers, weak finalizer callbacks, DataView windows, typed error construction and host-object own-key ordering share implementation without sharing native declarations. DataView and Error predicates stay in the facades because their native signatures differ. Diagnostic console serialization is shared in `src/inspector/backends/quickjs_console.zig`; normal console formatting remains backend policy.

Each facade creates one specialization. External class IDs and mutexes, host binding slots, runtime cleanup maps, weak callback counters and error-construction thread-local depth are declared inside the specialization, not in the shared file namespace. Callback and payload types stay tied to the supplied C API. Instance lookup, host-value types, native handles, async stacks, timer scheduling, exception formatting and execution admission are explicit collaborators where used; no shared helper selects an active backend or receives an engine-wide Host.

Native declarations, lifecycle/admission, value dispatch, rejection coordination, host-object exotic methods, weak references and runtime-limit adapters remain backend-owned. They contain native ABI or policy differences: process-wide versus per-runtime class IDs; native versus installed microtasks; array, equality and constructor predicates; rejection callback boolean representation and uncatchable errors; property-descriptor field types; strict-equality entry points; and unlimited-memory sentinel normalization. These are not cross-engine implementations. Bytecode fingerprints include both the backend adapter and shared bytecode implementation.
