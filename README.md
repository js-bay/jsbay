<p align="center">
  <img src="./assets/banner.svg" alt="JS Bay — Embed JavaScript engines" width="820">
</p>

# JS Bay

[![QuickJS and QuickJS-NG compiled Zig line coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fjs-bay%2Fjsbay%2Fcoverage-badge%2Fcoverage.json)](https://github.com/js-bay/jsbay/actions/workflows/ci.yml)

JS Bay is a Zig package and a typed C ABI for embedding JavaScript engines. Each build links one backend. Choose QuickJS (default), QuickJS-NG, JavaScriptCore on Apple platforms, JSVM on OpenHarmony, or V8 with an external installation. See [backend selection](docs/embedding.md#backend-selection) for build options and [capabilities](docs/capability.md) for experimental Escargot and Hermes builds.

**Experimental (pre-1.0):** JS Bay is still experimental. Public APIs, headers, and build options may change significantly before 1.0, and compatibility migration guides are not provided. Rebuild consumers against the matching headers and libraries for each release.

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

Run `bash bench/run.sh --backends=quickjs_ng` to compare native calls with the C ABI. The batch suite (`bash bench/interop/run-batch.sh all`) has six runners across the C ABI, Swift, Objective-C, Kotlin/JVM, Node-API, and Harmony N-API. Swift and Objective-C run only on macOS. See [performance](docs/performance.md) for measurement methods and regression checks.

Representative peer highlights (Apple M6, `16 GiB RAM`, macOS `27.2.1`, Zig `0.17.0`, `ReleaseFast` / `-O3`, median/P50 ns/op, lower is better):

**QuickJS (bellard, 16–18 samples, default `-Dinspector=true`)**

| Workload | Native QJS | ScriptX | libjs (C) | jsbay | vs ScriptX |
|---|---:|---:|---:|---:|---:|
| `call_js_0` (no-rewind) | 9.8 | 25.5 | 36.5 | **16.9** | 0.66x |
| `call_js_4` (no-rewind) | 16.6 | 44.1 | 44.5 | **27.5** | 0.62x |
| `callback_host_add` | 15.6 | 34.6 | 35.4 | 42.5 | 1.23x |
| `property_get_hit` (no-rewind) | 2.0 | 19.7 | 30.5 | **11.9** | 0.60x |
| `property_get_miss` | 2.0 | 40.6 | N/A | **10.4** | 0.26x |
| `property_set_overwrite` | 1.5 | 20.3 | 31.0 | **9.5** | 0.47x |
| `str_16k_utf8_mix` (mixed UTF-8) | 20,498.2 | 20,582.9 | N/A | **10,878.6** | 0.53x |
| `string_roundtrip_16k` (ASCII SIMD) | 3,952.0 | 3,943.3 | 3,960.6 | **717.4** | 0.18x |
| `game_frame_bin_4k` (`-Dinspector=true`) | 2,290.0 | 2,464.5 | 1,834.6 | **2,298.9** | 0.93x |
| `game_frame_bin_4k` (`-Dinspector=false`)* | 1,819.6 | 2,081.8 | 1,885.1 | **1,901.8** | 0.91x |
| `touch_120hz_cold` (host bridge) | 939.5 | 1,131.3 | — | **1,084.5** | 0.96x |
| `sync_invoke_kv_storm` (host bridge) | 744.6 | 925.6 | — | **801.5** | 0.87x |

**macOS JavaScriptCore (16–18 samples)**

| Workload | Native JSC | ScriptX | libjs (C) | Meta JSI | jsbay (Coop) | vs ScriptX |
|---|---:|---:|---:|---:|---:|---:|
| `call_js_0` (no-rewind) | 59.7 | 110.6 | 168.4 | 62.4 | **45.5** | 0.41x |
| `callback_host_noop` | 24.2 | 47.8 | 144.0 | 68.4 | **45.9** | 0.96x |
| `callback_host_add` | 58.4 | 93.6 | 179.0 | 105.3 | **55.6** | 0.59x |
| `property_get_hit` (no-rewind) | 55.3 | 60.3 | 110.5 | 58.5 | **39.0** | 0.65x |
| `property_set_overwrite` | 31.2 | 36.8 | 84.6 | 32.3 | 50.8 | 1.38x |
| `vm_str_16k_utf8_mix` (mixed UTF-8) | 11,230.2 | 12,021.8 | 14,494.8 | 12,002.6 | **10,738.1** | 0.89x |
| `vm_string_roundtrip_16k` (ASCII) | 6,221.1 | 6,949.8 | 11,944.0 | 7,492.3 | **2,728.1** | 0.39x |
| `touch_120hz_cold` (host bridge) | 381.3 | 645.1 | — | — | **469.3** | 0.73x |
| `touch_burst_8_in_turn` (host bridge) | 3,042.0 | 5,004.1 | — | — | **3,487.2** | 0.70x |
| `sync_invoke_kv_storm` (host bridge) | 320.5 | 622.8 | — | — | **444.9** | 0.71x |

**Memory footprint (isolated process `phys_footprint` delta, median of 3 runs, KB)**

| Backend | Peer | `idle_1` | `idle_16` | Marginal / engine | `workload_1` |
|---|---|---:|---:|---:|---:|
| QuickJS | Native QJS | 160.0 | 2,576.0 | 161.1 | 448.0 |
| QuickJS | ScriptX | 240.0 | 2,800.0 | 170.7 | 496.0 |
| QuickJS | libjs (C) | 176.0 | 2,816.0 | 176.0 | 416.0 |
| QuickJS | jsbay (`-Dinspector=true`) | 1,136.0 | 3,760.0 | 174.9 | 1,456.0 |
| QuickJS | jsbay (`-Dinspector=false`) | 1,120.0 | 3,728.0 | 173.9 | 1,376.0 |
| JSC | Native JSC | 2,480.1 | 13,856.1 | 758.4 | 2,864.1 |
| JSC | ScriptX | 2,480.1 | 13,984.1 | 766.9 | 2,832.1 |
| JSC | libjs (C) | 2,496.1 | 14,032.1 | 769.1 | 2,880.1 |
| JSC | Meta JSI | 2,512.1 | 13,888.1 | 758.4 | 2,896.1 |
| JSC | jsbay | 3,632.1 | 16,800.1 | 877.9 | 4,000.2 |

**Native wiring layers vs Native (`n=1024`, best of 5 samples, ns/row, lower is better)**

| Layer | `quickjs_ng` `turn_loop` | `quickjs_ng` `rec_many` | `quickjs_ng` `call_many` | `jsc` `turn_loop` | `jsc` `rec_many` | `jsc` `call_many` |
|---|---:|---:|---:|---:|---:|---:|
| Native C API | 46.3 | 46.5 | 10.9 | 149.2 | 124.1 | 35.8 |
| `c_abi` | 83.2 (1.80x) | 48.4 (1.04x) | 14.6 (1.34x) | 163.6 (1.10x) | 93.4 (0.75x) | 28.3 (0.79x) |
| `objc` | 128.0 (2.76x) | 48.2 (1.04x) | 16.7 (1.53x) | 206.8 (1.39x) | 93.4 (0.75x) | 28.3 (0.79x) |
| `swift` | 209.2 (4.52x) | 47.7 (1.03x) | 13.2 (1.21x) | 294.4 (1.97x) | 93.3 (0.75x) | 28.7 (0.80x) |
| `jvm_kotlin` | 102.6 (2.22x) | 53.5 (1.15x) | 14.6 (1.34x) | 135.4 (0.91x) | 74.5 (0.60x) | 23.1 (0.65x) |
| `node_napi` (TA)† | 170.7 (3.69x) | 49.5 (1.06x) | 14.3 (1.31x) | 261.0 (1.75x) | 87.3 (0.70x) | 26.0 (0.73x) |
| `harmony_napi` (host Node.js, TA)† | 172.7 (3.73x) | 48.6 (1.05x) | 13.7 (1.26x) | 261.6 (1.75x) | 87.2 (0.70x) | 26.2 (0.73x) |

On a HarmonyOS 7.0.1 arm64 emulator (`quickjs_ng`, `n=1024`), `c_abi` vs Native runs `turn_loop` `107.9` vs `46.8 ns` (`2.31x`), `record_call_many` `48.8` vs `46.3 ns` (`1.05x`), and `call_many` `10.7` vs `8.8 ns` (`1.22x`).

Notes: Latency tables show median (`P50`) ns/op for peers and best-of-5 ns/row for wiring layers; ratios are rounded from the displayed values. `jsbay`, `ScriptX`, and `Meta JSI` hold a batch scope/turn while `libjs` opens and closes a handle scope per op. QuickJS `property_get_miss` pre-interns `JSAtom` on Native; `string_roundtrip_16k` uses `jsbay`'s ASCII SIMD path (compare `str_16k_utf8_mix` for mixed UTF-8). `jsbay` beats the public Native C API on `str_16k_utf8_mix` via single-pass UTF-8 transcoding/direct copy (vs `JS_NewStringLen` + `JS_ToCStringLen`), and on several JSC rows via verified NaN-boxing and SIMD UTF-16 `JSStringGetCharactersPtr` reads (vs public `JSValueMakeNumber`/`JSStringGetUTF8CString`); `jvm_kotlin` ran in a separate JVM process with independent JSC JIT tier-up timing. \*On QuickJS, default `-Dinspector=true` enables bytecode debugger hooks; `libjs` (`libqjs`) links `bellard/quickjs#e585640` with patches 001–018 and no inspector hooks, so the `-Dinspector=false` row reflects a separate run with its matched baselines. On JSC, `jsbay` preserves strict-mode `TypeError` semantics on `property_set_overwrite` (non-writable/frozen targets throw), whereas Native, ScriptX, and JSI call sloppy `JSObjectSetProperty`; `vm_str_16k_utf8_mix` and `vm_string_roundtrip_16k` pass through JS `__strTouch` on all peers. The tables show representative host-bridge rows; across all 8 host-bridge scenarios tested in the external peer suite, `jsbay` matched or beat ScriptX on 8/8 QuickJS cases (`0.87x–1.00x`) and `jsbay (Coop)` beat ScriptX on 8/8 JSC cases (`0.70x–0.98x`). Memory figures measure macOS `phys_footprint` delta per fresh process: `jsbay` shows a ~976 KB one-time delta on first engine creation (matching its ~6.9 MB static `__bss` runtime tables faulted in on first use); marginal per-engine cost (`(idle_16 - idle_1) / 15`) matches `ScriptX`/`libjs` on QuickJS (`174.9` vs `170.7–176.0 KB`) and is ~+110 KB (+15%) higher on JSC (`877.9` vs `758.4–769.1 KB`). †In wiring-layer batch runs (`bench/interop/batch/`), the standalone Native C API baseline converts return values on the final row only for `call_many`/`rec_many` (matching fused `*_many_f64`) and uses `JSObjectSetPropertyForKey` on JSC; `node_batch.cjs` and `harmony_batch.cjs` hoist `scope.mark()` outside the inner loop so `n=1024` runs stay below the 65,536 mark limit (retained per contract). The `c_abi`, `objc`, `swift` (compiled with `-whole-module-optimization`), `node_napi`, and `harmony_napi` rows were re-measured against the existing standalone Native C API baseline; `jvm_kotlin` retains its earlier measurement. See [testing](docs/testing.md) and [performance](docs/performance.md) for runner platforms and prerequisites.

## C API and SDK checks

See the testing guide for the [C API and SDK checks](docs/testing.md#sdk-abi-source-gate-subset) and [native Buffer consumer tests](docs/testing.md#native-buffer-boundary-consumers), including what they cannot verify.

## License

JS Bay is licensed under the [MIT License](LICENSE). Bundled artifacts and source releases include [third-party notices](THIRD_PARTY_NOTICES.md).

## Independent local packages

The repository contains five local packages: `js_event_loop`, `inspector`, `commonjs`, `simd_utf`, and `paged_slab`. `zig build test-packages --summary all` runs their tests and the external `cdp_transport` suite. Each local package can also be tested from its `libs/<name>` directory. `wake_loop` and `hyper_value` are maintained as standalone external package dependencies, and `zig build test-state-tcas` runs the separate `state_tcas` harness. Generic CommonJS loader and registry tests are in `libs/commonjs`; tests that require an engine are in `src/tests/cjs_tests.zig`. The `simd_utf` module is public; the engine provides the CJS API. See [architecture](docs/architecture.md).
