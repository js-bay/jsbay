# Embedding

## Backend selection

Build with `-Dbackend=quickjs_ng`, `-Dbackend=quickjs`, `-Dbackend=jsc`, `-Dbackend=jsvm` (OpenHarmony targets), or `-Dbackend=v8` (local V8 prefix). All backends support engine lifecycle, ordinary evaluation, values, host objects, timers, references, finalizers, explicit GC, and the common C ABI.

`jsbay_library_capabilities` describes the linked backend (`-Dbackend=`). Call `jsbay_engine_capabilities` for a live instance when per-instance options such as `JSBAY_EXECUTION_COOPERATIVE` can narrow reported flags (for example, clearing `JSBAY_CAP_INTERRUPT_DEADLINE`).

| Capability | JSC | QuickJS | QuickJS-NG | JSVM | V8 |
| --- | --- | --- | --- | --- | --- |
| Configurable JavaScript stack and heap limit | No public heap or stack limit | Yes | Yes | No runtime setter | Create-time `max_heap_size` only |
| Heap usage snapshot | No supported engine snapshot | Yes | Yes | Yes | Yes |
| Interrupt and execution deadline | Platform-dependent integration | Yes | Yes | No mid-script interrupt | Yes |
| ES modules with `ModuleLoader` | Private bridge on supported Apple platforms | Resolve and load callbacks | Resolve and load callbacks | No | Resolve and load callbacks |
| CommonJS bytecode and persistent bytecode cache | Source fallback only | Yes | Yes | Source fallback only | Yes (`CachedData`) |
| CDP source debugging | No | Native location hooks (when inspector enabled) | Native location hooks (when inspector enabled) | No | Native V8 Inspector |
| CDP Runtime and Performance | Partial | Partial | Partial | Runtime + Performance | Native Runtime + Profiler; shared Performance |
| Safari Web Inspector | JSC only | No | No | No | No |

`setMemoryLimit(engine, 0)` means unlimited through the common API. QuickJS needs an adapter because its native zero means a zero-byte limit; QuickJS-NG already treats zero as unlimited. JSVM returns `false` from `setMemoryLimit`; V8 returns `false` from `setMemoryLimit` and accepts create-time `EngineConfig.max_heap_size` (`jsbay_engine_create`). Engine limits are not process-memory limits. [Runtime limits](runtime-limits.md) explains the admission and isolation boundaries; [Inspector](inspector.md) describes its optional build switches and protocol limits.

## JavaScriptCore polling on macOS arm64

The C ABI sets `JSC_usePollingTraps=true` in the native process environment when it is unset, immediately before JS Bay creates its first JavaScriptCore context group. An explicit `true`, `yes`, or `1` enables interrupt and non-zero execution deadlines; `false`, `no`, or `0` leaves ordinary evaluation available but disables those controls. Zero-valued limits can still clear a deadline. `cancel` and `beginShutdown` still handle queued work and native waits, but cannot interrupt a running unbounded script when polling traps are disabled, so closing its engine may wait indefinitely.

The setting is process-wide and child processes inherit it when launched with the default environment. JavaScriptCore freezes its options on first use, so embedded hosts must configure it before any JavaScriptCore API call. The C ABI cannot inspect whether an external component already initialized JavaScriptCore with a different option. Other option values cause JS Bay runtime creation to fail.

Before JS Bay creates its first JavaScriptCore context group, `jsbay_library_capabilities` reports a preview from the current native environment without freezing the option. The result can change if the environment changes before runtime creation. After the first JS Bay context group is prepared, capability reporting uses that fixed core decision.

## Zig

Import `jsbay`, choose a backend with `-Dbackend=quickjs_ng`, `quickjs`, `jsc`, `jsvm` (with `-Dtarget=…-ohos` and `-Dohos-sysroot=…`), or `v8` (with `-Dv8-install=…`), then use the typed `jsbay.c_api` namespace. The library allocates an opaque `jsbay_engine_t` handle for each engine; pass that handle to every later call.

```zig
const js = @import("jsbay");

var engine: u64 = 0;
if (js.c_api.jsbay_engine_create(null, &engine) != 0) return error.EngineCreateFailed;
defer _ = js.c_api.jsbay_engine_destroy(engine);
```

The public Zig API mirrors the typed C ABI. Owner-thread observability includes `jsbay_engine_get_memory_usage`, `jsbay_engine_run_gc`, and `jsbay_engine_set_event_handler` (see [host-isolation.md](host-isolation.md)). Use `js.c_api.jsbay_engine_evaluate` for top-level evaluation, `js.c_api.jsbay_engine_with_turn` or `js.c_api.jsbay_engine_with_local_scope` for scoped local operations (`jsbay_local_*`), `js.c_api.jsbay_key_create` / `js.c_api.jsbay_key_release` for pre-interned property keys, and `js.c_api.jsbay_value_release` to release every persistent `jsbay_value_t`. The header and [api-contract.md](api-contract.md) define output ownership and exceptions.

## Thread and lifetime rules

Create, evaluate, run the loop, access values, and release values on the owner thread. Prefer destroying there too; `jsbay_engine_destroy` also supports a joining control-thread call as described in the [API contract](api-contract.md#instances-and-threads). Do not send value handles to another thread. Cross-thread controls and queued submissions are listed in the contract. For native Promise completion, send only the request ID and copied result data through `jsbay_async_complete`; the synchronous-native extension has its separate completion API.

`destroy` closes the instance to new public work. If it is called from JavaScript or a native callback, cleanup may wait until the callback unwinds. A destroyed value or engine handle is never valid again; a stale handle is rejected rather than reaching a later engine.

The advanced `reference` helpers are available to Zig consumers that need retained backend values. Release or deinitialize those references on the owner thread.

## Event-loop progress

The JavaScript event loop owns its monotonic clock, timers, waiting, and wakeups. Call `jsbay_engine_run_loop` on a dedicated owner thread, or let the SDK connect it to the platform owner thread. `jsbay_engine_stop_loop` is thread-safe. Each queued JavaScript task finishes with a microtask checkpoint; callers do not supply timestamps or compute deadlines.

### Host execution windows and per-entry budgets

`setExecutionTimeLimit` and `setExecutionBudget` protect different boundaries. The C entry points are `jsbay_engine_set_execution_time_limit` and `jsbay_engine_set_execution_budget`; Kotlin, Swift, and ArkTS expose the corresponding Engine methods. Both accept a duration in milliseconds, and `0` disables that particular limit.

An execution time limit stores a single monotonic deadline when the setter is called. If a host frame has 6 ms remaining, set the time limit to that remaining duration once before dispatching JavaScript work for the frame. Multiple evaluations, callbacks, and other VM entries share that deadline; starting another entry does not refresh it. Clear the limit when leaving the host execution window, including error paths, or replace it when starting the next window. The setter accepts a remaining duration, not a host clock timestamp.

An execution budget starts a fresh deadline at each outer VM entry. Nested entries share that entry's deadline, and the next outer entry receives a fresh budget. A 50 ms entry budget therefore cannot enforce a shared 6 ms frame window. Configure both when the host needs both protections: the earlier active deadline wins, including synchronous bridge waits. Changing or disabling one limit does not disable the other.

Deadlines are cooperative interruption requests, not real-time scheduling guarantees. Deadlines expire automatically and do not latch a persistent interrupt flag. Setting a fresh non-zero execution time limit or budget establishes a new execution window and automatically clears pending user interrupts. Watchdog precision varies across backends: QuickJS checks interrupts at bytecode safe points (every ~10,000 opcode ticks, sub-millisecond in compute loops); JavaScriptCore (JSC) relies on a watchdog timer checking thread CPU time at `min(remaining, 50ms)` intervals (clamped to a 5 ms floor), during which no checks occur during foreign host callbacks. Arbitrary native work that has not returned to an interrupt or synchronous-wait boundary cannot be preempted. Run JavaScript off the UI thread even when a host supplies frame limits.

Do not run a second scheduler for the same instance.

## C and SDKs

The stable C declarations are in `include/jsbay.h`, with optional native-call extensions in `include/jsbay_async.h` and `include/jsbay_sync.h`. Android, Apple, .NET, Harmony, and [Node.js](../sdk/node/README.md) wrap that ABI; their READMEs provide installation and linker settings. Handle-based bindings require explicit release of persistent owned `Value` handles and `PropertyKey` handles. The Node.js SDK copies supported values into the receiving runtime instead of exposing `jsbay_value_t` handles.

Use `jsbay_engine_with_turn` when running a batch of `jsbay_local_*` calls on an instance: it shares one VM entry, execution budget, and outermost microtask checkpoint, amortizing JavaScriptCore locking across the batch. Use `jsbay_engine_with_local_scope` when performing 1-2 standalone local calls on JavaScriptCore without needing an outer VM trampoline (microtasks drain per local call unless already inside an active turn). Use `jsbay_scope_mark` and `jsbay_scope_rewind` inside loops to reclaim temporary heap-backed locals, `jsbay_scope_escape` to promote a local to a parent scope, and `jsbay_local_retain` / `jsbay_local_import` to bridge between `jsbay_local_t` and persistent `jsbay_value_t` handles.

Create an engine on its owner thread, use it there, release every owned `jsbay_value_t` and `jsbay_key_t`, then destroy it there. Garbage-collector finalizers must schedule owner-thread cleanup rather than directly calling destroy or value-release APIs. In Node.js, use `Engine.create()` and close the engine in `finally`; the SDK attaches the engine loop to Node.js and handles fallback disposal during garbage collection or environment shutdown.

All C text input is length-delimited UTF-8. `data == NULL && len == 0` is an empty string; a null pointer with a nonzero length is invalid. Extract strings, JSON, and buffer bytes into caller storage with `jsbay_local_to_utf8_into`, `jsbay_local_to_json_into`, and `jsbay_local_copy_buffer_into` without heap allocation; `jsbay_local_copy_buffer_into` keeps source `ArrayBuffer` instances transferable on JavaScriptCore. Use `jsbay_local_with_buffer_bytes` for zero-copy read borrowing only when the callback will not re-enter the engine, allocate JS objects, run GC, rewind scope, or destroy the instance, keeping in mind that borrowing permanently pins the underlying `ArrayBuffer` on JavaScriptCore (making later `ArrayBuffer.prototype.transfer` calls copy rather than detach). Library-allocated `jsbay_utf16_buffer_t` or `jsbay_bytes_t` outputs must be freed once via `jsbay_free_utf16` or `jsbay_free_bytes`. Check every `jsbay_status_t`; a JavaScript exception is an owned value, not necessarily a string.

## Modules and native functions

The stable C ABI has no general module-loader registration. Use its normal evaluation entry point and configure any application-specific loading outside the runtime. Local callbacks bound with `jsbay_engine_bind_local` receive scoped `jsbay_local_t` arguments valid for that callback frame; copy ordinary data before starting asynchronous work, or promote a local handle with `jsbay_local_retain` (or `jsbay_value_retain` on an existing persistent handle) when it must outlive the callback.

Choose [native asynchronous calls](native-async.md) when JavaScript should receive a Promise and continue running. Choose [synchronous native calls](native-sync.md) when JavaScript must wait for a native result before returning. The synchronous API blocks its owner without pumping either runtime, so its completion must not depend on that same owner queue. Node.js `bindAsync` uses the Promise interface and accepts host values, Promises, or thenables.

The C and SDK contract, including ownership and status semantics, is in [api-contract.md](api-contract.md).

## Experimental Escargot / Hermes (spike)

These backends are **not** production-default. Hard rules:

- **Escargot host context affinity**: Escargot `Context` is **thread-affine** and must be used on its owner thread.
- **`jsbay_engine_request_interrupt`**: neither Escargot nor Hermes aborts a running script mid-way via user `request_interrupt` (`JSBAY_CAP_INTERRUPT_DEADLINE` is unset). However, when a typed error observer is registered (and on Hermes when the instance is not cooperative), `jsbay_engine_request_interrupt` accepts and latches the request (returning `JSBAY_OK` / `true` in Zig) to stop pending job drains and asynchronous error delivery; without an error observer it returns `JSBAY_UNSUPPORTED` (`false` in Zig). Hermes stop/destroy still cancels a running script via its lifecycle interrupt.
- **`jsbay_engine_set_memory_limit`**: always returns `JSBAY_UNSUPPORTED` on spike. Hermes create-time heap: `jsbay_engine_create` / Zig `EngineConfig.max_heap_size` / `-Dhermes-max-heap`.
- Rebuild prefixes: `scripts/rebuild-icu-prefix.sh`, `scripts/rebuild-hermes-install.sh`, `scripts/rebuild-escargot-install.sh`. See [capability.md](capability.md).
