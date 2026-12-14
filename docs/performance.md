# Performance

Measure the public path when comparing user-visible work:

```sh
make benchmark-interop RUNNER=c_abi BACKEND=quickjs_ng
```

The command writes one JSON record with the source fingerprint, toolchain, host details, payload, warmup, iterations, and elapsed time.

## Public interop benchmarks

`make benchmark-interop` builds the selected public consumer in a temporary directory and prints one JSON record. It does not write to `zig-out`.

```sh
make benchmark-interop RUNNER=c_abi BACKEND=quickjs_ng
make benchmark-interop RUNNER=swift BACKEND=jsc
make benchmark-interop RUNNER=jvm_kotlin BACKEND=quickjs_ng
make benchmark-interop RUNNER=harmony_arkts_check BACKEND=quickjs_ng
```

Measured runners are `c_abi`, `csharp`, `jvm_kotlin`, `jvm_java`, `swift`, `objc`, and `harmony_host_napi`. `harmony_arkts_check` and `harmony_typescript_check` compile entry points without timing them. `bench/interop/run.sh` defines toolchain requirements and runner selection.

Each measured runner evaluates code, calls a host callback, converts JSON text, copies a 4 KiB buffer, and creates/evaluates/destroys an engine. A failed operation, invalid result, or unavailable required tool fails the command instead of emitting a partial record. JVM output is not an Android measurement, and the Node-hosted Harmony runner is not an ArkTS device measurement.

Set `SAMPLES` (default `1`) to collect multiple interop runs and take the per-operation median `elapsed_ns` and derived `ns_per_op` while still emitting a single JSON record:

```sh
SAMPLES=3 make benchmark-interop RUNNER=c_abi BACKEND=quickjs_ng
```

## Same-host A/B benchmark regression check

To compare internal engine workloads (`zig build bench -- --json`) between a base revision and the current working tree on the same machine, run `make bench-diff` or `scripts/bench-diff.sh`:

```sh
make bench-diff BASE=main BACKEND=quickjs_ng SAMPLES=3 THRESHOLD=15
make bench-diff BASE=main FILTER=eval_ WARN_ONLY=1
bash scripts/bench-diff.sh --base main --samples 3 --baseline bench/baselines/apple-m4-quickjs_ng-releasefast.json
```

`scripts/bench-diff.sh` checks out `BASE` in a temporary git worktree, builds and runs `zig build bench -Doptimize=ReleaseFast -- --json` for `SAMPLES` rounds on `BASE` and `HEAD`, takes each workload's median `ns_per_op`, and prints `workload | base median ns/op | head median ns/op | delta% | status`. Any non-skipped workload whose median slows down by more than `THRESHOLD` percent is marked `REGRESSION` and causes a non-zero exit unless `--warn-only` (or `WARN_ONLY=1`) is set.

Reference hardware baselines live under `bench/baselines/*.json`. When `--baseline <file>` is passed or a matching file exists in `bench/baselines/`, `scripts/bench-diff.sh` matches `cpu_model`, `backend`, and `optimize` against the current host configuration and skips numeric baseline assertions with a clear message if the fingerprint does not match.

For engine-internal investigation, use `zig build bench -Dbackend=quickjs_ng -Doptimize=ReleaseFast`. It does not include C ABI or SDK conversion costs. To compare inspector build configurations, use `bash bench/measure-diagnostics.sh OUTPUT_DIRECTORY quickjs_ng`; it preserves commands, artifacts, and exit codes in `OUTPUT_DIRECTORY`.

To measure debugger execution states with the QuickJS-NG backend, use `bash bench/measure-debugger.sh NEW_OUTPUT_DIRECTORY quickjs_ng` on a POSIX host with Node.js 24 or newer, Zig, and a C compiler. The output directory must not exist. The contract test also requires `jq`. The command takes five samples per state, starts the same inspector listener, and compiles the same script for every state. `cold` has no CDP client, `enabled` sends `Debugger.enable`, `unmatched` installs one resolved but unexecuted breakpoint, and `conditional` installs an executed breakpoint whose condition increments a global counter then returns `false`. `report.json` contains raw samples, medians, source and artifact fingerprints, compiler metadata, and condition-hit evidence; command logs are stored in `work/*.log`. It measures a precompiled function call on the engine owner thread; it does not time `Runtime.evaluate`.

Inspector and CDP runtime state are independent from Zig optimization mode. ReleaseFast builds support breakpoints. Zig `std.debug.assert` can provide optimization assumptions in unsafe modes; it is separate from C `NDEBUG` behavior.

Compare records produced on the same host with the same backend, optimization mode, runner, and payload. Time for a full operation cannot identify the cost of one internal step. Profile first, then validate a change through the same public operation.

## Bytecode cache policy

Cache entries are keyed by source, filename, caller version, and build fingerprint. Opted-in named scripts use the cache at any size, including small statement scripts. The implementation has no directory quota or eviction policy; hosts should store entries in an app-private directory and remove obsolete versions according to their own storage policy. Cache read or write failures fall back to source execution. A cached script that throws must not be executed again as a fallback.
