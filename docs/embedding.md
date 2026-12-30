# Embedding

## Installation and linking

For C, download a [release archive](https://github.com/js-bay/jsbay/releases) matching your target and backend, or build a static library with `zig build -Dlibrary-only=true -Dbackend=quickjs_ng`. Use the headers from the same build. For a Linux QuickJS-NG archive, run this from its extracted root. For a source build, use `zig-out/lib/libjsbay.a` in place of `lib/libjsbay.a`.

```sh
cc -std=c11 -Iinclude app.c lib/libjsbay.a -lm -pthread -o app
```

On macOS, add `-framework Foundation -framework JavaScriptCore -lobjc -fsanitize=undefined` as in the [desktop consumer check](../tests/ci/release-desktop-consumer.sh). For Zig, see [package installation and linking](release.md#zig-package). For SDKs, see the [platform guides](../README.md#sdks-and-integration). Because JS Bay is pre-1.0, rebuild consumers against the matching headers for each release.

## Backend selection

Build with `-Dbackend=quickjs_ng`, `-Dbackend=quickjs`, `-Dbackend=jsc`, `-Dbackend=jsvm` (OpenHarmony targets), or `-Dbackend=v8` (local V8 prefix). All backends support engine lifecycle, ordinary evaluation, values, host objects, timers, references, finalizers, explicit GC, and the common C ABI.

`jsbay_library_capabilities` describes the linked backend (`-Dbackend=`). Call `jsbay_engine_capabilities` for a live instance when per-instance options such as `JSBAY_EXECUTION_COOPERATIVE` can narrow reported flags (for example, clearing `JSBAY_CAP_INTERRUPT_DEADLINE`).

| Capability | JSC | QuickJS | QuickJS-NG | JSVM | V8 |
| --- | --- | --- | --- | --- | --- |
| Configurable JavaScript stack and heap limit | No public heap or stack limit | Yes | Yes | Create-time old generation only | Create-time `max_heap_size` only |
| Heap usage snapshot | No supported engine snapshot | Yes | Yes | Yes | Yes |
| Interrupt and execution deadline | Platform-dependent integration | Yes | Yes | No mid-script interrupt | Yes |
| ES modules with `ModuleLoader` | Private bridge on supported Apple platforms | Resolve and load callbacks | Resolve and load callbacks | No | Resolve and load callbacks |
| CommonJS bytecode and persistent bytecode cache | Source fallback only | Yes | Yes | Source fallback only | Yes (`CachedData`) |
| CDP source debugging | No | Native location hooks (when inspector enabled) | Native location hooks (when inspector enabled) | No | Native V8 Inspector |
| CDP Runtime and Performance | Partial | Partial | Partial | Runtime + Performance | Native Runtime + Profiler; shared Performance |
| Safari Web Inspector | JSC only | No | No | No | No |

For QuickJS and QuickJS-NG, `setMemoryLimit(engine, 0)` removes the runtime heap cap. V8 and JSVM accept `max_heap_size` at creation. JSVM maps a positive value to `JSVM_CreateVMOptions.maxOldGenerationSize`, which limits the old generation only. Zero keeps the backend default. See [runtime limits](runtime-limits.md) for memory and admission rules and [Inspector](inspector.md) for debugging support.

## JavaScriptCore polling on macOS arm64

The C ABI sets `JSC_usePollingTraps=true` in the native process environment when it is unset, immediately before JS Bay creates its first JavaScriptCore context group. An explicit `true`, `yes`, or `1` enables interrupt and non-zero execution deadlines; `false`, `no`, or `0` leaves ordinary evaluation available but disables those controls. Zero-valued limits can still clear a deadline. `cancel` and `beginShutdown` still handle queued work and native waits, but cannot interrupt a running unbounded script when polling traps are disabled, so closing its engine may wait indefinitely.

The setting is process-wide and child processes inherit it when launched with the default environment. JavaScriptCore freezes its options on first use, so embedded hosts must configure it before any JavaScriptCore API call. The C ABI cannot inspect whether an external component already initialized JavaScriptCore with a different option. Other option values cause JS Bay runtime creation to fail.

Before JS Bay creates its first JavaScriptCore context group, `jsbay_library_capabilities` reports a preview from the current native environment without freezing the option. The result can change if the environment changes before runtime creation. After the first JS Bay context group is prepared, capability reporting uses that fixed core decision.

## Zig

Import `jsbay` and use its typed `jsbay.c_api` namespace. The library allocates an opaque engine handle for subsequent calls.

```zig
const js = @import("jsbay");

var engine: u64 = 0;
if (js.c_api.jsbay_engine_create(null, &engine) != 0) return error.EngineCreateFailed;
defer _ = js.c_api.jsbay_engine_destroy(engine);
```

For thread rules, ownership, callbacks, and errors, see the [API contract](api-contract.md). Zig consumers using the advanced `reference` helpers must release or deinitialize their references on the owner thread.

## Event-loop progress

The JavaScript event loop owns its monotonic clock, timers, waiting, and wakeups. Call `jsbay_engine_run_loop` on a dedicated owner thread, or let the SDK connect it to the platform owner thread. `jsbay_engine_stop_loop` is thread-safe. Each queued JavaScript task finishes with a microtask checkpoint; callers do not supply timestamps or compute deadlines.

### Host execution windows and per-entry budgets

`setExecutionTimeLimit` and `setExecutionBudget` protect different boundaries. The C entry points are `jsbay_engine_set_execution_time_limit` and `jsbay_engine_set_execution_budget`; Kotlin, Swift, and ArkTS expose the corresponding Engine methods. Both accept a duration in milliseconds, and `0` disables that particular limit.

An execution time limit stores a single monotonic deadline when the setter is called. If a host frame has 6 ms remaining, set the time limit to that remaining duration once before dispatching JavaScript work for the frame. Multiple evaluations, callbacks, and other VM entries share that deadline; starting another entry does not refresh it. Clear the limit when leaving the host execution window, including error paths, or replace it when starting the next window. The setter accepts a remaining duration, not a host clock timestamp.

An execution budget starts a fresh deadline at each outer VM entry. Nested entries share that entry's deadline, and the next outer entry receives a fresh budget. A 50 ms entry budget therefore cannot enforce a shared 6 ms frame window. Configure both when the host needs both protections: the earlier active deadline wins, including synchronous bridge waits. Changing or disabling one limit does not disable the other.

Deadlines are cooperative interruption requests, not real-time scheduling guarantees. Deadlines expire automatically and do not latch a persistent interrupt flag. Setting a fresh non-zero execution time limit or budget establishes a new execution window and automatically clears pending user interrupts. Watchdog precision varies across backends: QuickJS checks interrupts at bytecode safe points (every ~10,000 opcode ticks, sub-millisecond in compute loops); JavaScriptCore (JSC) relies on a watchdog timer checking thread CPU time at `min(remaining, 50ms)` intervals (clamped to a 5 ms floor), during which no checks occur during foreign host callbacks. Arbitrary native work that has not returned to an interrupt or synchronous-wait boundary cannot be preempted. Run JavaScript off the UI thread even when a host supplies frame limits.

Do not run a second scheduler for the same instance.

## C and SDKs

Include `jsbay.h` for the core API. The optional headers `jsbay_async.h`, `jsbay_sync.h`, and `jsbay_bytecode.h` cover native Promises, synchronous native calls, and trusted bytecode. In Node.js, create an engine with `Engine.create()` and close it in `finally`.

Use `jsbay_engine_with_turn` to batch local operations under one execution budget and microtask checkpoint. For isolated local operations, `jsbay_engine_with_local_scope` opens a scope without an outer VM entry. See [value ownership](api-contract.md#value-ownership) for local handles, persistent values, keys, and borrowing.

`jsbay_local_to_utf8_into`, `jsbay_local_to_json_into`, and `jsbay_local_copy_buffer_into` write into caller storage. This avoids allocating a return buffer. Type conversion and VM transcoding may still allocate. On JavaScriptCore, copying buffer bytes preserves transferability. Borrowing the backing pointer with `jsbay_local_with_buffer_bytes` pins the buffer.

## Modules and native functions

The stable C ABI has no general module-loader registration. Configure application-specific loading outside the runtime. For `jsbay_engine_bind_local` callbacks, copy inputs before starting asynchronous work. See the [callback lifetime rules](api-contract.md#value-ownership) for retaining values on the owner thread.

Choose [native asynchronous calls](native-async.md) when JavaScript should receive a Promise and continue running. Choose [synchronous native calls](native-sync.md) when JavaScript must wait for a native result before returning. The synchronous API blocks its owner without pumping either runtime, so its completion must not depend on that same owner queue. Node.js `bindAsync` uses the Promise interface and accepts host values, Promises, or thenables.

## Experimental Escargot / Hermes (spike)

These backends are **not** production-default. Hard rules:

- **Escargot host context affinity**: Escargot `Context` is **thread-affine** and must be used on its owner thread.
- **`jsbay_engine_request_interrupt`**: neither Escargot nor Hermes aborts a running script mid-way via user `request_interrupt` (`JSBAY_CAP_INTERRUPT_DEADLINE` is unset). However, when a typed error observer is registered (and on Hermes when the instance is not cooperative), `jsbay_engine_request_interrupt` accepts and latches the request (returning `JSBAY_OK` / `true` in Zig) to stop pending job drains and asynchronous error delivery; without an error observer it returns `JSBAY_UNSUPPORTED` (`false` in Zig). Hermes stop/destroy still cancels a running script via its lifecycle interrupt.
- **`jsbay_engine_set_memory_limit`**: always returns `JSBAY_UNSUPPORTED` on spike. Hermes create-time heap: `jsbay_engine_create` / Zig `EngineConfig.max_heap_size` / `-Dhermes-max-heap`.
- Rebuild prefixes: `scripts/rebuild-icu-prefix.sh`, `scripts/rebuild-hermes-install.sh`, `scripts/rebuild-escargot-install.sh`. See [capability.md](capability.md).
