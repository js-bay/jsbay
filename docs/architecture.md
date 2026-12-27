# Architecture

JS Bay presents one Zig and C-facing runtime API over QuickJS, QuickJS-NG, JavaScriptCore, OpenHarmony JSVM, V8, and experimental Escargot/Hermes backends. Build options select one statically linked backend (`-Dbackend=`) in `src/backend.zig` at build time rather than loading runtime plug-ins. `src/root.zig` is the public Zig entry point, and `src/engine.zig` owns instance creation, evaluation, event-loop progress, and destruction.

## Package boundaries

The root package uses nine local packages (`libs/zev`, `libs/js_event_loop`, `libs/inspector`, `libs/inspector_transport`, `libs/bytecode_cache`, `libs/commonjs`, `libs/simd_utf`, `libs/debug_gate` and `libs/paged_slab`). [`libs/zev`](../libs/zev/readme.md) adapts `wake_loop` v0.1.0. The public Zig module exposes `simd_utf`. The `test-packages` target runs the local package suites. The separate `test-state-tcas` target runs a harness for the external `state_tcas` dependency.

`libs/inspector` defines CDP state and the transport interface. `src/inspector/` supplies this engine's operations. `libs/inspector_transport` is an optional loopback HTTP/WebSocket transport and does not define Inspector semantics.

`libs/commonjs` manages canonical IDs, loading transactions, cyclic partial exports, instance caching, and cache-reference release through loader, execution, and reference callbacks. `src/script/cjs/` handles VM wrapper execution, per-module `require` closures, native registration, bytecode policy, admission, and teardown timing. The package only depends on its callbacks for engine operations. See the [standalone contract](../libs/commonjs/readme.md). It is maintained in this repository and is not published separately.

`libs/paged_slab` provides a generic 64-slot structure-of-arrays (`SoA`) generational slab directory (`Directory(T, RouteMeta, Config)`) with lock-free cross-thread metadata stamps and epoch-fenced route slots in static storage. It backs persistent C ABI value handles in `src/abi/api_value.zig` and per-instance pre-interned property keys in `src/abi/property_keys.zig`. See [paged_slab](../libs/paged_slab/README.md).

## Runtime model

An instance has one owner thread. Evaluation and value access run there. Cross-thread work uses dispatch and callback mechanisms and must not retain backend values across the boundary. Destruction closes new public work before active callbacks unwind.

`libs/zev` re-exports `wake_loop` types for waiting, notifications and timers. The [JavaScript event loop](../libs/js_event_loop/readme.md) uses them to drive task selection and microtask checkpoints. Each turn starts at most one queued JavaScript task and drains its microtasks. The scheduler rotates among host scripts, native dispatch, thread-safe function calls and timers.

The owner loop runs submitted scripts through `jsbay_engine_run_loop` or `jsbay_engine_attach_loop`. Successful submissions discard the result without string conversion or prototype lookups. Nested VM entries and the turn's microtask checkpoint share one execution budget. The next queued task starts a fresh budget. See the [submission contract](api-contract.md#queued-submissions-and-shutdown) and [execution limits](embedding.md#host-execution-windows-and-per-entry-budgets).

`EngineConfig.module_loader` is the ES module-loader contract. QuickJS backends use resolve and load callbacks; supported Apple targets use a private Objective-C bridge. Source storage returned by `load` must remain valid after the callback returns. See [the API contract](api-contract.md) for opaque-value ownership and [runtime limits](runtime-limits.md) for resource controls.

## Source layout

Root-level `src/` files include public facades and build and test entry points.

```text
root.zig  engine.zig  backend.zig  types.zig  c_api.zig
c_api_bind_async.zig  c_api_bytecode.zig  c_api_local.zig  c_api_loop.zig  c_api_value.zig
internal_tools.zig  test262_host.zig  test_api.zig  cjs_component_tests.zig  utf16_backend.zig
```

Place implementation files in the directory that owns their dependencies and avoid root-level forwarding files.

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

The C ABI uses the following modules to manage local scopes, handles and instance lifetimes.

- `src/abi/js_value.zig` adapts `hyper_value` v0.3.0 to the JS Bay 64-bit NaN-boxed ABI. The eight prefixes span `0xFFF8` through `0xFFFF`. `0xFFFD` is reserved and unassigned. The encoding includes `undefined`, `null` and inline UTF-8 strings of up to six bytes.
- `src/abi/handle_codec.zig` defines `HandleCodec`, packing `paged_slab.SlotRef` page, offset, generation, and tag bits into 64-bit `TAG_HANDLE` words.
- `src/abi/local_scope.zig` exposes scoped value operations, including mark, rewind, escape and local callbacks. `local_frame.zig` manages active frames with 128 inline slots and 128-slot overflow chunks. `local_encoding.zig` allocates scope IDs and packs slot indices with tokens. `local_turn.zig` manages turn entry, nested scopes and operation completion. `local_call_ops.zig` handles calls, construction, indexed access, JSON and buffers.
- `src/abi/property_keys.zig` interns instance-bound property keys (`JSAtom` on QuickJS backends and protected `JSStringRef`/`JSValueRef` on JavaScriptCore) inside a per-instance `paged_slab` directory.
- `src/abi/engine_handle_codec.zig` packs a nonzero generation into the upper 32 bits of `jsbay_engine_t` and the instance ID into the lower 32 bits. Zero is invalid.
- `src/runtime/instance_map.zig` publishes each instance atomically with respect to registry readers. `insertWith` assigns a generation and finishes initialization under the registry mutex before marking the instance live and inserting it. Failed initialization leaves no visible entry.
- Teardown closes admission for that generation before releasing runtime state. The registry rejects new work, publishes `teardown_pending` with release ordering and closes the matching gate in `src/runtime/turn_directory.zig`. Existing leases can finish. The gate lets owner-thread turns and value retain and release operations pin a live instance without taking the registry mutex.

## QuickJS-family sharing

The QuickJS and QuickJS-NG facades specialize shared algorithms with their own native API namespace. Buffers, collections, dates, bytecode, CommonJS evaluation, ES module loading, external values, host function marshalling, job hooks, symbols, timers, weak finalizer callbacks, DataView windows, typed error construction and host-object own-key ordering share implementation without sharing native declarations. DataView and Error predicates stay in the facades because their native signatures differ. Diagnostic console serialization is shared in `src/inspector/backends/quickjs_console.zig`; normal console formatting remains backend policy.

Each facade creates one specialization. External class IDs and mutexes, host binding slots, runtime cleanup maps, weak callback counters and error-construction thread-local depth are declared inside the specialization, not in the shared file namespace. Callback and payload types stay tied to the supplied C API. Instance lookup, host-value types, native handles, async stacks, timer scheduling, exception formatting and execution admission are explicit collaborators where used; no shared helper selects an active backend or receives an engine-wide Host.

Native declarations, lifecycle/admission, value dispatch, rejection coordination, host-object exotic methods, weak references and runtime-limit adapters remain backend-owned. They contain native ABI or policy differences: process-wide versus per-runtime class IDs; native versus installed microtasks; array, equality and constructor predicates; rejection callback boolean representation and uncatchable errors; property-descriptor field types; strict-equality entry points; and unlimited-memory sentinel normalization. These are not cross-engine implementations. Bytecode fingerprints include both the backend adapter and shared bytecode implementation.
