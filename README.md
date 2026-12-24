<p align="center">
  <img src="./assets/banner.svg" alt="JS Bay — Embed JavaScript engines" width="820">
</p>

# JS Bay

[![QuickJS and QuickJS-NG compiled Zig line coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fjs-bay%2Fjsbay%2Fcoverage-badge%2Fcoverage.json)](https://github.com/js-bay/jsbay/actions/workflows/ci.yml)

JS Bay is a Zig package and typed C ABI for embedding QuickJS-NG, QuickJS, JavaScriptCore, OpenHarmony JSVM, or V8. Choose statically linked backends at build time; multi-engine packs select a backend at instance creation. The C API and platform SDKs share the same instance, value, timer, and callback model.

### Supported engines

| Engine | Upstream | Pin |
|--------|----------|-----|
| QuickJS-NG | [quickjs-ng/quickjs](https://github.com/quickjs-ng/quickjs) | [v0.17.0](https://github.com/quickjs-ng/quickjs/releases/tag/v0.17.0) · [`6d46d07`](https://github.com/quickjs-ng/quickjs/tree/6d46d07d04041b40f4f49eaa7fdebe44c314c699) |
| QuickJS (default) | [bellard/quickjs](https://github.com/bellard/quickjs) | [`e2dc3ebb`](https://github.com/bellard/quickjs/tree/e2dc3ebbd874385fbcd48243acad5c8e98c4d451) |
| JavaScriptCore | [WebKit / JavaScriptCore](https://developer.apple.com/documentation/javascriptcore) | System framework on Apple targets (`-Dbackend=jsc`) |
| JSVM | [OpenHarmony JSVM C API](https://gitee.com/openharmony/docs) | System `libjsvm.so` on OpenHarmony targets (`-Dbackend=jsvm`) |
| V8 | [v8/v8](https://chromium.googlesource.com/v8/v8.git) | Local V8 install prefix (`-Dbackend=v8 -Dv8-install=...`) |

Experimental spikes (not a stable ABI; see [docs/capability.md](docs/capability.md)):

| Engine | Upstream | Pin |
|--------|----------|-----|
| Escargot | [Samsung/escargot](https://github.com/Samsung/escargot) | [`ffd9b77a`](https://github.com/Samsung/escargot/tree/ffd9b77ac17598c161d760d7bbe15bfca9179f02) |
| Hermes | [facebook/hermes](https://github.com/facebook/hermes) | [`9a51f48d`](https://github.com/facebook/hermes/tree/9a51f48dcbccf0eddd0b67c687d17b3ab4cede58) |

Pins match the `vendor/*` git submodules and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Quick start

Use Zig 0.17 and clone vendor submodules:

```sh
git submodule update --init --recursive
zig build -Dbackend=quickjs_ng
zig build test -Dbackend=quickjs_ng
```

Unconfigured `zig build` defaults to QuickJS. The quick start above selects QuickJS-NG explicitly. Mainline multi-pack builds (`-Dbackends=`) support `quickjs_ng`, `quickjs`, and `jsc`; JavaScriptCore requires an Apple target. Single-backend targets also include `-Dbackend=jsvm` (requires an OpenHarmony target and `-Dohos-sysroot=...`) and `-Dbackend=v8` (requires `-Dv8-install=...` or `JSBAY_V8_INSTALL`).

The public C header is [`include/jsbay.h`](include/jsbay.h). Create and use each engine on one owner thread, prefer `jsbay_engine_with_turn` or `jsbay_engine_with_local_scope` for scoped local values and host calls, release every owned `jsbay_value_t`, and destroy the engine on that same thread. `jsbay_engine_request_interrupt` and `jsbay_engine_stop_loop` are the ordinary cross-thread controls.

```c
#include "jsbay.h"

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
```

The JavaScript event loop owns its monotonic clock, timers, waiting, and wakeups. Call `jsbay_engine_run_loop` on a dedicated owner thread, or let the SDK connect it to the platform owner thread. `jsbay_engine_stop_loop` is thread-safe. Each queued JavaScript task finishes with a microtask checkpoint; callers do not supply timestamps or compute deadlines.

## SDKs and integration

The Android, Apple, .NET, Harmony, and Node.js SDKs wrap the same typed C ABI. Installation and platform build details are in their SDK directories.

- [Android](sdk/android)
- [Apple](sdk/apple)
- [.NET](sdk/dotnet)
- [Harmony](sdk/harmony) — OHPM installation, app configuration, and Worker example
- [Node.js](sdk/node)

Native operations that finish later can return a Promise through [`include/jsbay_async.h`](include/jsbay_async.h). The host submits copied result data from its completion thread, and the engine settles the Promise on its owner thread. See [native asynchronous calls](docs/native-async.md). The [Node.js SDK](sdk/node) provides `evaluateAsync` and `bindAsync` with direct value conversion and automatic event-loop attachment.

Read [the API contract](docs/api-contract.md) before implementing a binding or callback. It explains who owns each value, how errors are reported, which thread may call each function, and how callbacks, caches, and native calls work. [Embedding](docs/embedding.md) explains how to create, use, and destroy an engine.

## Documentation

Start with the [documentation index](docs/readme.md). The most commonly needed guides are [embedding](docs/embedding.md), [runtime limits](docs/runtime-limits.md), [backend selection](docs/embedding.md#backend-selection), and [Inspector setup](docs/inspector.md).

## Experimental and target-specific backends

`-Dbackend=escargot` and `-Dbackend=hermes` are experimental and do not have a stable ABI; their sources are submodules in `vendor/escargot` and `vendor/hermes`, and install prefixes stay local and gitignored. `-Dbackend=jsvm` targets OpenHarmony NDK API 12+ (`-Dohos-sysroot=…`), and `-Dbackend=v8` links an external V8 installation (`-Dv8-install=…` or `JSBAY_V8_INSTALL`). See [capabilities and build notes](docs/capability.md).

## Performance

JS Bay ships a paired native-versus-ABI microbenchmark suite (`bench/run.sh`), cross-SDK batch scaling benchmarks (`bench/interop/run-batch.sh`), and regression-diff tooling (`make bench-diff`). On Apple M4 (`ReleaseFast`, 15 samples), hot scoped Turn calls add `4.1ns`–`14.7ns` over raw QuickJS-NG C calls, and `callMany` / `recordCallMany` batch APIs collapse 1024-row cross-language overhead across C, Swift, Objective-C, Kotlin/JVM, Node N-API, and Harmony N-API down to `15.8ns`–`21.1ns` (`call_many`) and `60.8ns`–`69.4ns` (`record_call_many`) per row:

| Layer / Metric (`quickjs_ng`, Apple M4) | Measured P50 / Per-Row | Paired Native / Baseline Comparison | Command |
|---|---:|---:|---|
| `call_js_0_norewind` (C ABI vs native) | 20.7ns | +7.6ns (1.58x native 13.1ns) | `bash bench/run.sh --backends=quickjs_ng` |
| `callback_host_add_f64` (C ABI vs native) | 27.6ns | +4.1ns (1.17x native 23.5ns) | `bash bench/run.sh --backends=quickjs_ng` |
| `property_get_hit_scoped` (C ABI) | 12.7ns | `78.7M ops/sec` | `bash bench/run.sh --backends=quickjs_ng` |
| `arraybuffer_nocopy_64k` (zero-copy) | 58.5ns | +28.3ns (1.94x native 30.2ns) | `bash bench/run.sh --backends=quickjs_ng` |
| SDK `call_many` (N = 1024, all 6 SDKs) | 15.8ns–21.1ns/row | 5.8x–25.4x faster than `turn_loop` | `bash bench/interop/run-batch.sh all` |
| Same-host regression check | <= 15% + IQR guard | Auto-matched `bench/baselines/*.json` | `make bench-diff BASE=main` |

See [performance and regression gating](docs/performance.md) for full `quickjs_ng` / `quickjs` / `jsc` tables, cross-SDK batch scaling, and CI/local regression gates.

## C API and SDK checks

See the testing guide for the [C API and SDK checks](docs/testing.md#sdk-abi-source-gate-subset) and [native Buffer consumer tests](docs/testing.md#native-buffer-boundary-consumers), including what they cannot verify.

## License

JS Bay is licensed under the [MIT License](LICENSE). Bundled artifacts and source releases include [third-party notices](THIRD_PARTY_NOTICES.md).

## Independent local packages

The repository contains eleven local packages: `zev`, `js_event_loop`, `inspector`, `inspector_transport`, `bytecode_cache`, `commonjs`, `hyper_value`, `cmph`, `simd_utf`, `debug_gate`, and `paged_slab`. `zig build test-packages --summary all` runs their tests; each package can also be tested from its `libs/<name>` directory. Run `zig build test-state-tcas` for the separate `state_tcas` harness. Generic CommonJS loader and registry tests are in `libs/commonjs`; tests that require an engine are in `src/tests/cjs_tests.zig`. The `cmph` and `simd_utf` modules are public; the engine provides the CJS API. See [architecture](docs/architecture.md).
