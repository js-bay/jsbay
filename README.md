<p align="center">
  <img src="./assets/banner.svg" alt="JS Bay — Embed JavaScript engines" width="820">
</p>

# JS Bay

[![QuickJS and QuickJS-NG compiled Zig line coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fjs-bay%2Fjsbay%2Fcoverage-badge%2Fcoverage.json)](https://github.com/js-bay/jsbay/actions/workflows/ci.yml)

JS Bay is a Zig package and a typed C ABI for embedding JavaScript engines. Each build links one backend. Choose QuickJS (default), QuickJS-NG, JavaScriptCore on Apple platforms, JSVM on OpenHarmony, or V8 with an external installation. See [backend selection](docs/embedding.md#backend-selection) for build options and [capabilities](docs/capability.md) for experimental Escargot and Hermes builds.

**Upgrading from 0.1.5?** For the upcoming 0.2.0 release, recompile and relink C consumers against the 0.2.0 headers and library. See the [0.2.0 migration guide](docs/migration-0-2.md).

## Quick start

Use Zig 0.17 and clone vendor submodules:

```sh
git submodule update --init --recursive
zig build -Dbackend=quickjs_ng
zig build test -Dbackend=quickjs_ng
```

The quick start selects QuickJS-NG. For prebuilt libraries and linker settings, see [installation](docs/embedding.md#installation-and-linking).

The public C header is [`include/jsbay.h`](include/jsbay.h). Create and use each engine on one owner thread, prefer `jsbay_engine_with_turn` or `jsbay_engine_with_local_scope` for scoped local values and host calls, release every owned `jsbay_value_t`, and destroy the engine on that same thread. `jsbay_engine_request_interrupt` and `jsbay_engine_stop_loop` are the ordinary cross-thread controls.

```c
#include "jsbay.h"

int main(void) {
    const uint8_t source[] = "1 + 2";
    const uint8_t filename[] = "app.js";
    jsbay_value_t value = 0;
    jsbay_value_t exception = 0;
    jsbay_engine_t engine = JSBAY_ENGINE_INVALID;

    if (jsbay_engine_create(NULL, &engine) != JSBAY_OK) return 1;
    jsbay_status_t status = jsbay_engine_evaluate(
        engine,
        (jsbay_utf8_t){source, sizeof(source) - 1},
        (jsbay_utf8_t){filename, sizeof(filename) - 1},
        NULL, &value, &exception);
    if (status == JSBAY_OK) jsbay_value_release(value);
    if (status == JSBAY_EXCEPTION) jsbay_value_release(exception);
    jsbay_engine_destroy(engine);
    return status == JSBAY_OK ? 0 : 1;
}
```

The JavaScript event loop owns its monotonic clock, timers, waiting, and wakeups. Call `jsbay_engine_run_loop` on a dedicated owner thread, or let the SDK connect it to the platform owner thread. `jsbay_engine_stop_loop` is thread-safe. Each queued JavaScript task finishes with a microtask checkpoint; callers do not supply timestamps or compute deadlines.

## SDKs and integration

The Android, Apple, .NET, Harmony, and Node.js SDKs wrap the same C ABI. The [release workflow](docs/release.md) packages desktop static libraries, Apple XCFrameworks, Android AARs, Harmony HARs, and Node.js addons for selected targets. For .NET, build the managed assembly and supply a matching native library. Each SDK guide covers installation and source builds.

- [Android](sdk/android)
- [Apple](sdk/apple)
- [.NET](sdk/dotnet)
- [Harmony](sdk/harmony) — OHPM installation, app configuration, and Worker example
- [Node.js](sdk/node)

Native operations that finish later can return a Promise through [`include/jsbay_async.h`](include/jsbay_async.h). The host submits copied result data from its completion thread, and the engine settles the Promise on its owner thread. See [native asynchronous calls](docs/native-async.md). The [Node.js SDK](sdk/node) provides `evaluateAsync` and `bindAsync` with direct value conversion and automatic event-loop attachment.

Read [the API contract](docs/api-contract.md) before implementing a binding or callback. It explains who owns each value, how errors are reported, which thread may call each function, and how callbacks, caches, and native calls work. [Embedding](docs/embedding.md) explains how to create, use, and destroy an engine.

## Documentation

Start with the [documentation index](docs/readme.md). The most commonly needed guides are [embedding](docs/embedding.md), [runtime limits](docs/runtime-limits.md), [backend selection](docs/embedding.md#backend-selection), and [Inspector setup](docs/inspector.md).

## Performance

Run `bash bench/run.sh --backends=quickjs_ng` to compare native calls with the C ABI. The batch suite (`bash bench/interop/run-batch.sh all`) has six runners across the C ABI, Swift, Objective-C, Kotlin/JVM, Node-API, and Harmony N-API. Swift and Objective-C run only on macOS. See [performance](docs/performance.md) for results, measurement methods, and regression checks.

## C API and SDK checks

See the testing guide for the [C API and SDK checks](docs/testing.md#sdk-abi-source-gate-subset) and [native Buffer consumer tests](docs/testing.md#native-buffer-boundary-consumers), including what they cannot verify.

## License

JS Bay is licensed under the [MIT License](LICENSE). Bundled artifacts and source releases include [third-party notices](THIRD_PARTY_NOTICES.md).

## Independent local packages

The repository contains nine local packages: `zev`, `js_event_loop`, `inspector`, `inspector_transport`, `bytecode_cache`, `commonjs`, `simd_utf`, `debug_gate`, and `paged_slab`. `zig build test-packages --summary all` runs their tests; each package can also be tested from its `libs/<name>` directory. `hyper_value` is maintained as a standalone external package dependency, and `zig build test-state-tcas` runs the separate `state_tcas` harness. Generic CommonJS loader and registry tests are in `libs/commonjs`; tests that require an engine are in `src/tests/cjs_tests.zig`. The `simd_utf` module is public; the engine provides the CJS API. See [architecture](docs/architecture.md).
