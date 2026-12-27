# Escargot / Hermes experimental backend risks

This page lists known risks in the experimental Escargot and Hermes backends (`-Dbackend=escargot|hermes`). Neither backend is ready for production. See [capabilities](capability.md) and [remaining work](production-gaps.md).

## Correctness

| Severity | Finding | Mitigation / note |
|----------|---------|-------------------|
| Blocker (before production use) | Escargot `Context` is tied to its creating thread. Calling `hostInstall`, AtomicString, or GC from another thread can crash. Same-thread checks and skipping `skipEscargotEtHost` tests avoid the crash; they do not make cross-thread calls safe. | Keep Escargot context and host calls on one thread. Passing tests do not prove full C ABI support. |
| Blocker (script cancellation) | `requestInterrupt` cannot stop a running script on either backend. Escargot has no public interrupt hook. Hermes does not arm `asyncTriggerTimeout` for user interrupt requests; stop and destroy use `requestStopInterrupt`. `supportsMidScriptUserInterrupt` is `false`; `requestInterrupt` returns `false` unless a typed error observer is registered (and on Hermes when the instance is non-cooperative) to latch pending job-drain and async-error stopping. | Keep `JSBAY_CAP_INTERRUPT_DEADLINE` unset and return `false` unless observer-latched job-drain stopping applies. |
| Major | Hermes `asyncTriggerTimeout` leaves a sticky timeout AsyncBreak that can affect a later evaluation. An internal host-callback exit helper drains that bit and rearms the watchdog when a stop is pending. | Ensure new internal host-exit paths use the soft-rearm helper; it is not a host-facing API. |
| Major | `native_handle` and external-object finalizers run during teardown, not promptly when garbage collection finds an object unreachable. | Do not describe these finalizers as matching QuickJS garbage-collection behavior. |
| Major | Escargot's `DestroyDefer` path (destroying from a host callback during direct evaluation) aborts under bdwgc. Skipping the test avoids the crash but does not fix it. | Keep this test skipped until the destruction path is fixed. |
| Minor | Hermes transfer polyfill: source `byteLength` may stay non-zero after detach. | Documented quirk. |
| Minor | Hermes bytecode error stacks may lack filename (SkipZigTest). | Treat as partial. |
| Minor | No Hermes `ArrayBuffer.resize` (permanent Skips). | Do not fake-resize. |

## API and ABI limitations

| Severity | Finding | Mitigation / note |
|----------|---------|-------------------|
| Major | `setMemoryLimit` always returns `JSBAY_UNSUPPORTED`. Hermes heap cap is create-time `GCConfig.MaxHeapSize` via Zig `EngineConfig` / `-Dhermes-max-heap` / `jsbay_engine_options_t.max_heap_size` passed to `jsbay_engine_create`. | Document; C hosts set the heap cap in the create options. |
| Major | Soft `getMemoryUsage` reuses fields (`malloc_size` ← heap/allocated); not QuickJS layout. | Observation-only; warn SDK consumers. |
| Major | Hermes ESM is a host shim (not native module codegen); CJS is text-only (no QJS bytecode CJS cache). | Keep capability rows partial / text-only. |
| Major | Running the full owner-thread/C ABI suite ≠ all green across spike backends: Hermes is mostly green; Escargot has EtHost / Interrupt / DestroyDefer skips. | Publish Skip class tables, not only pass counts. |

## Build / CI / portability

| Severity | Finding | Mitigation / note |
|----------|---------|-------------------|
| Blocker (fresh checkout) | The generated `vendor/{escargot,hermes}-install` and `icu-prefix` directories are ignored by Git. The submodules alone are not enough to build either backend. | Run `scripts/rebuild-icu-prefix.sh`, `scripts/rebuild-escargot-install.sh`, and `scripts/rebuild-hermes-install.sh` or use CI artifacts. |
| Major | Escargot needs THREADING + GNU2 TLS cmake flags; Zig test binary uses `use_lld=false` in one place. | Keep rebuild script authoritative. |
| Major | Hermes bridge must be `libhermes_bridge.so` sharing EH with hermesvm; Zig link needs `JSBAY_LIBSTDCXX` + `JSBAY_ICU_LIB_DIR` (not libc++). | Document toolchain matrix. |
| Major | `build.zig.zon` does not publish spike vendor trees; keep install trees out of zon paths. | Do not pollute the default backend. |
| Minor | Source pin SHAs must match submodule HEADs; bumping sources requires rebuild of install prefixes. | Keep capability pin table in sync. |

## Product / merge risks

| Severity | Finding | Mitigation / note |
|----------|---------|-------------------|
| Blocker | These backends use the public `jsbay_*` ABI. Keep that ABI name when adding them. | Do not add a separate product name to the source tree. |
| Major | Readers may mistake a capability table for a production support promise. | Label the backends experimental and link to the remaining gaps. |
| Major | Escargot is LGPL; Hermes/ICU need LICENSE redistribution with linked artifacts. | Compliance is a merge blocker. |
| Minor | Brand icons for upstream engines need careful trademark use. | Attribution; caution in marketing. |
| Minor | No CI job runs escargot/hermes yet. | Add optional/nightly before claiming mainline green covers the spike. |

## Android

An Android NDK and emulator smoke test can evaluate basic scripts with QuickJS, Escargot, and Hermes, and can run `check-c-abi` on the host. The emulator does not run the full test suite. See [Android build status](android-box-status.md).

## Top blockers before mainline / production claims

1. A fresh checkout needs generated install directories, ICU, and toolchain setup in addition to the submodules.
2. Neither backend can abort a running script mid-way through user `requestInterrupt` (`requestInterrupt` returns `false` unless a typed error observer is registered to latch pending job-drain and async-error stopping on Escargot or non-cooperative Hermes).
3. Escargot cannot safely use its context and host calls across threads; skipping the test does not fix this.
4. Escargot LGPL + missing CI.
5. C ABI heap cap is set through `jsbay_engine_options_t.max_heap_size` in `jsbay_engine_create`.

Most remaining gaps need changes to the upstream engines or to JS Bay's design. Making more skipped tests pass will not address those gaps by itself.
