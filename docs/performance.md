# Performance

Measure the public path when comparing user-visible work:

```sh
make benchmark-interop RUNNER=c_abi BACKEND=quickjs_ng
```

The command writes one JSON record with the source fingerprint, toolchain, host details, payload, warmup, iterations, and elapsed time.

## Engine and C ABI microbenchmark suite

Run the paired native-versus-ABI microbenchmark suite across `quickjs_ng`, `quickjs`, and Darwin `jsc`:

```sh
bash bench/run.sh
bash bench/run.sh --quick --backends=quickjs_ng,jsc
zig build bench -Dbackend=quickjs_ng -Doptimize=ReleaseFast -- --samples=15
zig build bench -Dbackend=quickjs_ng -Doptimize=ReleaseFast -- --mode=compare --json
```

The suite links the shipped `libjsbay` C ABI (`include/jsbay.h`, `include/jsbay_async.h`, `include/jsbay_bytecode.h`) alongside direct native engine bindings (`quickjs.h` and `jsbay_qjs_*` wrappers on the QuickJS family via `bench/native_backend.zig`, and `JavaScriptCore` on macOS via `bench/native_jsc.zig`). `jsbay` workloads exercise the Turn and LocalScope C ABI (`jsbay_engine_with_turn`, `jsbay_engine_with_local_scope`, `jsbay_local_*`, `jsbay_key_*`, `jsbay_scope_mark` / `jsbay_scope_rewind`, and `jsbay_engine_bind_local`), while every workload separates one-time setup, calibrated multi-sample measurement, and post-loop checksum or invocation-count verification so script parsing does not pollute runtime dispatch numbers.

Each measured operation warms up, calibrates a batch size near the target sample window, alternates native and `jsbay` sample rounds, and reports `P50`, `P95`, `P99` (when at least 20 samples are collected), `MAD`, `IQR`, throughput (`ops/sec` and `MiB/s` for sized payloads), and paired overhead (`jsbay - native` and `jsbay / native`). Capabilities absent from a backend such as explicit bytecode or heap-usage snapshots on JavaScriptCore are explicitly reported as `unsupported` rather than approximated.

The suite covers six workload groups:

- `calls`: `call_js_0`, `call_js_1`, `call_js_4`, `call_js_generic_1`, `call_js_1_scoped` (via `jsbay_engine_with_local_scope`), `callback_host_noop`, `callback_host_add`, `callback_host_varargs`, and `callback_host_json` using precompiled driver functions and `jsbay_engine_bind_local`.
- `objects`: `object_create_release`, `property_get_hit`, `property_get_hit_scoped` (using `jsbay_key_create` and `jsbay_local_get_key` inside `jsbay_engine_with_turn`), `property_get_miss`, `property_set_overwrite`, and isolated fresh-object `property_set_new`.
- `values`: `handle_retain_release`, `string_roundtrip_16b`, `string_roundtrip_16k`, `string_sso_6b` (inline 6-byte SSO local strings), `arraybuffer_copy_4k`, `arraybuffer_copy_64k`, `arraybuffer_nocopy_64k`, `json_parse_small`, and `json_stringify_small`.
- `eval`: `eval_cold_expr`, `eval_compute_loop`, `bytecode_compile`, `bytecode_run`, `eval_cache_miss`, and `eval_cache_hit`.
- `async`: `promise_create_settle` and `promise_then_drain` with pre-installed promise handlers and drain verification.
- `lifecycle`: `engine_lifecycle`, `memory_footprint_gc` (`jsbay_engine_run_gc` timing plus per-live-object heap delta), and `mixed_bridge_churn`.

`bench/main.zig` accepts `--json`, `--quick`, `--samples=N` (1 to 101), `--mode=all|compare|jsbay|native`, `--filter=<substr>`, and `--list`. `bench/run.sh` wraps those options with `--backends=a,b`, `--out-dir=<dir>`, `--baseline=<file.jsonl>`, and `--threshold-pct=15`, writing aggregated schema v2 JSONL records (`results.jsonl`) and a cross-backend Markdown summary (`report.md`) to `--out-dir` (or a temporary directory). Compare two runs with noise-aware IQR gating via `bench/compare.mjs` (`--report`, `--baseline`, `--candidate`, `--markdown`, `--threshold-pct=15`, `--no-fail`, `--allow-mismatch`):

```sh
node bench/compare.mjs --baseline base/results.jsonl --candidate cand/results.jsonl --threshold-pct=15
```

`make benchmark-suite` runs the full cross-backend runner with `ReleaseFast`.

For standalone container and mechanical-sympathy microbenchmarks outside the engine suite, run `zig build bench-roi -Doptimize=ReleaseFast` (`bench/mechanical_sympathy.zig`) or the `libs/paged_slab` package benchmark target (`(cd libs/paged_slab && zig build bench)`), which measures `paged_slab.pinLive+unpin`, `paged_slab.resolveMetadata`, and `paged_slab.allocLive+revoke`.

## Public interop benchmarks

`make benchmark-interop` builds the selected public consumer in a temporary directory and prints one JSON record. It does not write to `zig-out`.

```sh
make benchmark-interop RUNNER=c_abi BACKEND=quickjs_ng
make benchmark-interop RUNNER=swift BACKEND=jsc
make benchmark-interop RUNNER=jvm_kotlin BACKEND=quickjs_ng
make benchmark-interop RUNNER=harmony_arkts_check BACKEND=quickjs_ng
```

The ordinary interop benchmarks time `c_abi`, `csharp`, `jvm_kotlin`, `jvm_java`, `swift`, `objc`, and `harmony_host_napi`. `harmony_arkts_check` and `harmony_typescript_check` compile entry points without timing them. `bench/interop/run.sh` defines toolchain requirements and runner selection.

Each measured runner evaluates code, calls a host callback, converts JSON text, copies a 4 KiB buffer, and creates/evaluates/destroys an engine. A failed operation, invalid result, or unavailable required tool fails the command instead of emitting a partial record. JVM output is not an Android measurement, and the Node-hosted Harmony runner is not an ArkTS device measurement.

Set `SAMPLES` (default `1`) to collect multiple interop runs and take the per-operation median `elapsed_ns` and derived `ns_per_op` while still emitting a single JSON record:

```sh
SAMPLES=3 make benchmark-interop RUNNER=c_abi BACKEND=quickjs_ng
```

The batch runner measures per-row scaling across unfused and fused `TurnScope` paths (`turn_loop`, `record_call_loop`, `record_call_many`, and `call_many`) on the C ABI and host SDK bindings. It supports `c_abi`, `jvm_kotlin`, `node_napi`, and `harmony_napi`, plus `swift` and `objc` on macOS. The `all` selection runs the applicable set. The .NET runner `csharp` is available only for ordinary interop benchmarks.

```sh
BACKEND=quickjs_ng bash bench/interop/run-batch.sh all
BACKEND=jsc bash bench/interop/run-batch.sh swift
```

## Same-host A/B benchmark regression check

To compare paired engine and C ABI workloads (`zig build bench -- --json`) between a base revision and the current working tree on the same machine, run `make bench-diff` or `scripts/bench-diff.sh`:

```sh
make bench-diff BASE=main BACKEND=quickjs_ng SAMPLES=3 THRESHOLD=15
make bench-diff BASE=main FILTER=eval_ WARN_ONLY=1
bash scripts/bench-diff.sh --base main --samples 3 --baseline bench/baselines/apple-m4-quickjs_ng-releasefast.json
```

`scripts/bench-diff.sh` checks out `BASE` in a temporary git worktree, builds and runs `zig build bench -Doptimize=ReleaseFast -- --json` for `SAMPLES` rounds on `BASE` and the current working tree, including uncommitted changes, aggregates schema v2 `p50_ns` and `iqr_ns` medians per `(workload, path)` (and legacy schema v1 `ns_per_op` records), and prints `workload | base median ns/op | head median ns/op | delta% | status`. Any non-skipped workload whose median slows down beyond `THRESHOLD` percent (and exceeds the `max(5ns, base_iqr + head_iqr)` noise floor when `iqr_ns` is present) is marked `REGRESSION` and causes a non-zero exit unless `--warn-only` (or `WARN_ONLY=1`) is set.

Reference hardware baselines live under `bench/baselines/*.json` (used by `scripts/bench-diff.sh`) and `bench/baselines/apple-m4-releasefast.jsonl` (used by `bench/run.sh --baseline=...` and `bench/compare.mjs`). When `--baseline <file>` is passed or a matching file exists in `bench/baselines/`, `scripts/bench-diff.sh` matches `cpu_model`, `backend`, and `optimize` against the current host configuration and skips numeric baseline assertions with a clear message if the fingerprint does not match.

## Recorded baselines and cross-comparison (Apple M4, ReleaseFast)

All baseline tables below were measured on `Darwin arm64` (`Apple M4`, `ReleaseFast`, `samples=15` for `bench/run.sh` and `n=1024` for `bench/interop/run-batch.sh`). Re-run on identical hardware before comparing numeric latencies.

### Paired native C API vs JS Bay C ABI

| Workload | `quickjs_ng` jsbay P50 | `quickjs_ng` Native P50 | `quickjs_ng` Overhead | `jsc` jsbay P50 | `jsc` Native P50 | `jsc` Overhead |
|---|---:|---:|---:|---:|---:|---:|
| `call_js_0_norewind` | 20.7ns | 13.1ns | +7.6ns (1.58x) | 102.0ns | 38.5ns | +63.5ns (2.65x) |
| `call_js_0` | 24.7ns | 13.0ns | +11.6ns (1.89x) | 104.2ns | 38.2ns | +66.0ns (2.73x) |
| `call_js_1` | 29.9ns | 15.2ns | +14.7ns (1.97x) | 117.0ns | 40.4ns | +76.6ns (2.89x) |
| `callback_host_add_f64` | 27.6ns | 23.5ns | +4.1ns (1.17x) | 39.9ns | 72.7ns | -32.8ns (0.55x) |
| `property_get_hit_key_paired` | 12.8ns | 2.8ns | +10.0ns (4.56x) | 39.5ns | 31.4ns | +8.1ns (1.26x) |
| `property_set_overwrite_key_paired` | 14.0ns | 3.9ns | +10.1ns (3.62x) | 41.9ns | 32.0ns | +9.9ns (1.31x) |
| `string_roundtrip_16b` | 31.2ns | 13.3ns | +17.9ns (2.35x) | 73.0ns | 133.7ns | -60.6ns (0.55x) |
| `arraybuffer_copy_4k` | 199.6ns | 183.0ns | +16.6ns (1.09x) | 465.8ns | 319.6ns | +146.2ns (1.46x) |
| `arraybuffer_nocopy_64k` | 58.5ns | 30.2ns | +28.3ns (1.94x) | 1087.9ns | 884.6ns | +203.3ns (1.23x) |
| `json_parse_small` | 841.9ns | 890.6ns | -48.7ns (0.95x) | 305.8ns | 281.2ns | +24.6ns (1.09x) |

### Cross-backend JS Bay P50 comparison

| Workload | `quickjs_ng` | `quickjs` | `jsc` |
|---|---:|---:|---:|
| `call_js_0_norewind` | 20.7ns | 18.2ns | 102.0ns |
| `call_js_0_sloppy` | 29.0ns | 26.3ns | 49.2ns |
| `call_many_f64` | 23.7ns | 22.3ns | 44.3ns |
| `callback_host_add_f64` | 27.6ns | 23.9ns | 39.9ns |
| `property_get_hit_scoped` | 12.7ns | 12.8ns | 40.3ns |
| `record_call_many_f64` | 123.3ns | 119.7ns | 212.9ns |
| `string_sso_6b` | 21.1ns | 20.6ns | 22.3ns |
| `arraybuffer_nocopy_64k` | 58.5ns | 95.4ns | 1087.9ns |
| `json_parse_small` | 841.9ns | 808.0ns | 305.8ns |
| `eval_compute_loop` | 6370.2ns | 6418.1ns | 1731.1ns |

### C ABI and SDK batch scaling (`quickjs_ng`, N = 1024, ns/row)

| Runner | `turn_loop` | `record_call_loop` | `record_call_many` | `call_many` | Speedup (`turn_loop` / `call_many`) |
|---|---:|---:|---:|---:|---:|
| `c_abi` | 117.1ns | 95.3ns | 62.8ns | 20.3ns | 5.8x |
| `swift` | 402.2ns | 196.8ns | 63.3ns | 15.8ns | 25.4x |
| `objc` | 282.2ns | 157.6ns | 60.9ns | 20.3ns | 13.9x |
| `jvm_kotlin` | 127.5ns | 241.4ns | 61.6ns (DirectBuffer 60.8ns) | 21.1ns | 6.1x |
| `node_napi` (TypedArray) | 253.7ns | 201.1ns | 69.4ns | 20.7ns | 12.2x |
| `harmony_napi` (TypedArray) | 257.9ns | 198.9ns | 62.2ns | 17.0ns | 15.1x |

### External wrapper comparison methodology

Keep comparisons against external language wrappers or alternative embedders in an external benchmark harness outside this repository tree. Build all candidates in `ReleaseFast` / `-O3` on the same pinned machine, match underlying JS engine versions and payload sizes, run warmup + multi-sample alternating rounds (`>= 15` samples), verify checksums on every row, and report median `P50`, `P95`, and `IQR` alongside direct native C/JSC API baselines so FFI and abstraction overhead stay transparent.

## Regression prevention layers

1. **CI contracts**. The macOS CI job runs `tests/benchmark_suite_contract.sh` to check benchmark output and comparator behavior. On `main` pushes and `full-ci` pull requests it also runs `zig build bench-compile`. Extended macOS runs the host interop contract. The provisioned Harmony SDK job runs the ArkTS checks.
2. **Noise-guarded cross-backend comparison**: `bash bench/run.sh --backends=quickjs_ng,quickjs,jsc --samples=15 --baseline=bench/baselines/apple-m4-releasefast.jsonl --threshold-pct=15` gates both raw `jsbay` latency and paired `ABI - Native` delta with an `IQR` noise band (`deltaPct > 15% && deltaNs > max(5ns, base_iqr + cand_iqr)`).
3. **Same-host A/B revision diff (`make bench-diff`)**: `scripts/bench-diff.sh` runs repeated `ReleaseFast` rounds in the current working tree, including uncommitted changes, and on `BASE` in an isolated worktree and automatically checks any hardware-fingerprinted baseline under `bench/baselines/*.json` (`cpu_model`, `backend`, `optimize`).
4. **Manual release check**. Before publishing, maintainers run `make bench-diff` and `bench/run.sh --baseline=...` on dedicated hardware. The Release workflow does not run these comparisons. Update `bench/baselines/` only when measurements on matching hardware justify a new baseline.

Use `zig build bench -Dbackend=quickjs_ng -Doptimize=ReleaseFast` to compare direct engine calls with the C ABI. Use the interop runners to include SDK conversion costs. To compare inspector build configurations, use `bash bench/measure-diagnostics.sh OUTPUT_DIRECTORY quickjs_ng`; it preserves commands, artifacts, and exit codes in `OUTPUT_DIRECTORY`.

To measure debugger execution states with the QuickJS-NG backend, use `bash bench/measure-debugger.sh NEW_OUTPUT_DIRECTORY quickjs_ng` on a POSIX host with Node.js 24 or newer, Zig, and a C compiler. The output directory must not exist. The contract test also requires `jq`. The command takes five samples per state, starts the same inspector listener, and compiles the same script for every state. `cold` has no CDP client, `enabled` sends `Debugger.enable`, `unmatched` installs one resolved but unexecuted breakpoint, and `conditional` installs an executed breakpoint whose condition increments a global counter then returns `false`. `report.json` contains raw samples, medians, source and artifact fingerprints, compiler metadata, and condition-hit evidence; command logs are stored in `work/*.log`. It measures a precompiled function call on the engine owner thread; it does not time `Runtime.evaluate`.

Inspector and CDP runtime state are independent from Zig optimization mode. ReleaseFast builds support breakpoints. Zig `std.debug.assert` can provide optimization assumptions in unsafe modes; it is separate from C `NDEBUG` behavior.

Compare records produced on the same host with the same backend, optimization mode, runner, and payload. Time for a full operation cannot identify the cost of one internal step. Profile first, then validate a change through the same public operation.

## Bytecode cache policy

Cache entries are keyed by source, filename, caller version, and build fingerprint. Opted-in named scripts use the cache at any size, including small statement scripts. The implementation has no directory quota or eviction policy; hosts should store entries in an app-private directory and remove obsolete versions according to their own storage policy. Cache read or write failures fall back to source execution. A cached script that throws must not be executed again as a fallback.
