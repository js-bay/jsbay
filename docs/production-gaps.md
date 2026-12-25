# Escargot / Hermes — production gaps vs mainline backends

The gaps below are ranked by their impact on embedding hosts. Escargot and Hermes remain experimental backends and are not production-ready; see the [capability matrix](capability.md) for current support across all backends (`quickjs`, `quickjs_ng`, `jsc`, `jsvm`, `v8`, `escargot`, and `hermes`).

## Required before production use

| Gap | Impact | Location | Status |
|-----|--------|----------|--------|
| CommonJS loading (`require`) | Running a host script or bundle | `src/script/cjs.zig`, backend `evalValue` + `makeNativeFunction` | Escargot and Hermes load CommonJS text but do not support the QuickJS-format CommonJS bytecode cache |
| Throwing errors from host callbacks | Catching an error from a native callback in JavaScript | `src/value/errors.zig`, `*Backend.throwError` → `*_throw` | Works through `pending_throw`; the error kind is not passed through the bridge |
| Stable Hermes host errors | Errors from `NativeResult.err`, missing CommonJS modules, and value `.err` | `libhermes_bridge.so` + `throw jsi::JSError` | Works when the bridge and Hermes use the same `libstdc++` and `libgcc_s` libraries |
| Native handles | Objects created by the host that JavaScript can call | `*/native_handle.zig` + ExtraData/NativeState; MethodBox `*_dup` on setMethod | Method `this` binding works; finalizers run during teardown |
| C API behavior on an engine thread | Multiple instances and host callbacks from other threads | Smoke and full test suites | Hermes passes host install, deferred destroy, nested calls, filenames, and after-stop cases. Escargot skips host install and dispatch cases because its Context must stay on one thread. |
| Heap limits and interrupts | Limiting memory and stopping scripts | `runtime_control` | Hermes can stop a running script during stop or destroy. User `requestInterrupt` cannot stop a running script on either backend. `setMemoryLimit` returns false for Escargot and Hermes. Hermes accepts a heap limit at creation through Zig or `jsbay_engine_create`; memory usage reports are approximate. |

## Useful improvements

| Gap | Location |
|-----|----------|
| Track unhandled Promise rejections in Hermes | `HermesInternal.enablePromiseRejectionTracker` and flush after the job queue drains; report module errors with `hermes_report_unhandled_rejection` |
| Complete Hermes module loading | Top-level `await` uses an async wrapper and `awaitThenable`; sticky failures and JSON import attributes have special handling; other shim limits remain |
| Hermes object operations | The `object_ops` suite passes, including destroy-during-trap through `api_bind.spikeInstall` |
| Buffer copying and transfer | C `copyBuffer` is imported and exotic getters pass; `ArrayBuffer.resize` remains unavailable because Hermes has no native `.resize` |
| Inspector / CDP | Execution debugging works on non-JSC engines. Optional commands and parameters differ by backend; see [Inspector](inspector.md) and `/json/protocol`. |

## Longer-term work

| Gap | Notes |
|-----|-------|
| Escargot on-disk bytecode | No public blob API |
| Hermes async / async-gen fixtures | Stripped in this Hermes build |
| Run weak and external finalizers during garbage collection | They currently run only during teardown |
| Escargot interrupt (permanent) | `EscargotPublic` has no interrupt / ExecutionTimeLimit / async-break API; approximate only at job/host boundaries |
| Runtime heap limits | Escargot and Hermes return false from `setMemoryLimit`. Escargot has no heap-cap API. Hermes has no runtime setter; use `EngineConfig.max_heap_size` or `-Dhermes-max-heap` to set `GCConfig.MaxHeapSize` at creation. |
| Hermes create-time MaxHeapSize | `hermes_runtime_new(max)` + `EngineConfig` + `jsbay_engine_create`; `0` → `-Dhermes-max-heap` → 3GiB |
| Stop-script behavior for `requestInterrupt` | Neither experimental backend supports mid-script user interruption (`supportsMidScriptUserInterrupt` is `false`; `requestInterrupt` returns `false` unless a typed error observer is registered to latch job-drain/async-error stopping on Escargot or non-cooperative Hermes). Hermes can still stop a running script during stop or destroy. |
| Fresh-clone rebuild scripts | `scripts/rebuild-icu-prefix.sh`, `scripts/rebuild-hermes-install.sh`, and `scripts/rebuild-escargot-install.sh` |
| Accurate memory readings | The fields do not match QuickJS's layout; `malloc_size` is an estimate of heap or allocated memory. `setMemoryLimit` remains unsupported. |
| CI coverage and stable ABI | Needed before calling a backend production-ready |

## Current backend limitations

- Escargot: no mid-script interrupt API; Context is thread-affine (host/dispatch engine-thread cases are skipped); no on-disk bytecode blob; `setMemoryLimit` always false; finalize/weak paths are teardown-forced; ET×host hard rejects remain.
- Hermes: user `requestInterrupt` does not arm sticky mid-script stop; `setMemoryLimit` always false (use create-time `MaxHeapSize`); no native `ArrayBuffer.resize`; ESM is a host-side transform with remaining shim limits; async/async-generator fixtures are stripped in this build; finalize/weak paths are teardown-forced.
- System JavaScriptCore: the iOS 26.5 Simulator runtime (23F77) can terminate during normal context or VM teardown after a remote Inspector frontend has connected and detached, even without debugger commands. See [the Inspector limitation](inspector.md#ios-265-system-javascriptcore-teardown-limitation); physical iOS compatibility is unverified.
- Neither backend is in the mainline CI matrix; treat capability and gap docs as the contract until a production tag.

## Verify

Rebuild install prefixes and bridges from a clean checkout when needed:

```bash
./scripts/rebuild-icu-prefix.sh
./scripts/rebuild-escargot-install.sh
./scripts/rebuild-hermes-install.sh
```

Then run the engine suite with backend-specific link flags (paths are local install prefixes under `vendor/`):

```bash
zig build test-engine -Dbackend=escargot -Dlibstdcxx="$JSBAY_LIBSTDCXX"
zig build test-engine -Dbackend=hermes -Dlibstdcxx="$JSBAY_LIBSTDCXX" -Dicu-lib-dir="$JSBAY_ICU_LIB_DIR"
```

`JSBAY_LIBSTDCXX` should point at a libstdc++ static archive compatible with the bridge; `JSBAY_ICU_LIB_DIR` defaults to `vendor/icu-prefix/lib` after the ICU rebuild script. Install prefixes live under `vendor/{escargot,hermes}-install`. Rebuild Escargot `escargot_bridge.o` after bridge edits; rebuild Hermes `libhermes_bridge.so` after bridge edits (do not link a Hermes bridge `.o` into Zig).

### Escargot mid-script interrupt — permanent gap

Pinned `vendor/escargot-install/include/EscargotPublic.h` and `vendor/escargot/src/api/*` expose no `interrupt` / `Interrupt` / `ExecutionTimeLimit` / `asyncBreak` / `shouldStop` symbols. Public surface covers `Memory::gc` / `heapSize` / `totalSize` / `setGCFrequency`, Evaluator, and VMInstance Promise hooks. Hermes has `IHermes::asyncTriggerTimeout` + `watchTimeLimit` + bytecode `AsyncBreakCheck`. Mid-script `requestInterrupt` is impossible without upstream Escargot changes; `skipSpikeNeedsNativeInterrupt` is permanent.

### Categories of skipped tests

| Class | Hermes | Escargot |
|-------|--------|----------|
| Permanent | `ArrayBuffer.resize`; CJS bytecode cache; spike-wide dataview/exception/engine/cjs cuts; transfer tight cap; ESM build cuts | EtHost (Context thread affinity); NativeInterrupt; DestroyDefer (bdwgc ABRT); no bytecode blob; same spike-wide cuts |
| Needs upstream or large refactor | native `setMemoryLimit` / resize | DestroyDefer lifecycle; per-ET Context for EtHost; public interrupt API |
