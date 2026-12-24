# Testing

## CI

CI has four layers. Device tests run only when their provisioned workflows are dispatched. Workflow files describe configured checks; inspect the completed run to determine whether they passed.

Pull-request CI uses a fast `scope` job to route checks by changed paths (or runs the full matrix on `main` pushes and pull requests labeled `full-ci`). It keeps `quickjs`, `quickjs_ng`, the five GC-stress contracts, `check-c-abi`, `check-c-allocator`, and macOS `jsc` plus `-Dbackends=quickjs_ng,jsc` multi-pack checks on pull requests while deferring coverage shards, `linux-engine-extras`, Test262 subsets, and untouched platform SDK jobs to `main` pushes or matching path changes. [`setup-zig`](../.github/actions/setup-zig/action.yml) restores `.zig-cache` with a separate `cache-scope` for each job.

| Layer | Entry | Coverage |
| --- | --- | --- |
| Pull requests and main | [`ci.yml`](../.github/workflows/ci.yml) | `scope` classifies changed paths (or enables `full_ci` on `main` pushes and `full-ci` PR labels). `linux` governance (`privacy`, `test-fmt`, `check-c-abi`, `check-c-allocator`, `check-docs`, `check-tooling`, plus tools/packages/state_tcas/portable SDK quality when not docs-only, and `actionlint` when workflow/script paths change). `linux-coverage-shard` and `linux-coverage` run on `main` pushes to collect and merge QuickJS and QuickJS-NG kcov reports for the coverage badge without blocking pull requests. `linux-engine` matrix (`quickjs_ng`, `quickjs`) runs on core changes (engine tests, public/Node/Harmony/.NET consumers, Inspector end-to-end, the 5 `quickjs_ng` GC-stress contracts, and classic QuickJS Test262 on `main` or `full-ci`), while `linux-engine-extras` runs on `main` pushes or `full-ci`. `linux-android` runs on `main` pushes or Android/ABI/build changes. `macos` runs on core or Apple changes (Darwin tool/package checks, Apple SDK quality, `jsc` engine and consumer suites, and dual-pack `-Dbackends=quickjs_ng,jsc`, deferring duplicate `quickjs_ng` and Test262 steps to `main` or `full-ci`). `macos-ios`, `windows`, and `node-npm-packages` run on `main` pushes or matching platform/ABI changes. CI jobs selectively initialize only `vendor/quickjs` and `vendor/quickjs-ng` submodules; `jsvm` compiles for `aarch64-linux-ohos`, `v8` validates against a system V8 install (via `-Dv8-install` or `JSBAY_V8_INSTALL`), and `escargot` / `hermes` remain isolated in-tree without gating mainline CI. |
| Daily and manual extension | [`extended-tests.yml`](../.github/workflows/extended-tests.yml) | One job per runner image (`linux`, `linux-arm`, `macos`, `macos-intel`, `windows`, `windows-arm`): native backends/optimize variants, stress/GC/OOM, zev contention/TSan, Android ART API 24+35 and the Linux NDK release AAR (linux), classic QuickJS ReleaseSafe public consumer and inspector-disabled rebuild (linux), Darwin quickjs_ng transport-off / inspector-disabled / dispatch / Test262, the quickjs_ng three-slice XCFramework, plus diagnostic/benchmark contracts (macos) |
| Release acceptance | [`release.yml`](../.github/workflows/release.yml) | L1 desktop libs one job per runner image; L2 Apple backends sequential on macos; L2 Android kept as its own skippable job; assemble + tag publish stay separate. Consumers, licenses, ABI, version, commit, backend and checksums checked |
| Provisioned runners | [`device-tests.yml`](../.github/workflows/device-tests.yml) | Manually dispatched Android and iOS device tests, or Harmony SDK HAR validation without device execution; each uses a separate self-hosted runner. |

The reusable [`mobile-tests.yml`](../.github/workflows/mobile-tests.yml) defines Android Emulator and iOS Simulator jobs for manual `workflow_dispatch`, including a full `build-apple.sh` XCFramework build. Extended `linux` runs Android ART and R8 consumers on API 24 and API 35 and builds the Linux NDK core and release AAR. Pull-request `linux-android` builds the native core, compiles and runs Java/Kotlin host JNI consumers with strict JNI checks, runs R8 consumers, builds the AAR, and runs Android Lint on Ubuntu. The `macos` job runs the Darwin HotSpot UBSan signal probe.

Pull-request `macos-ios` boots an available iPhone simulator while compiling the JSC CDP bridge demo, then runs `JSBAY_APPLE_SMOKE=simulator`. That smoke builds only the host-architecture simulator slice. Daily extended `macos` builds the full QuickJS-NG XCFramework and runs simulator smoke. Android Emulator tests do not cover ARM64 hardware. Simulator tests do not run on a physical iPhone. Harmony host N-API tests do not run a device Worker against the HAR.

[`sdk-quality.yml`](../.github/workflows/sdk-quality.yml) runs `Harmony local gate checks` on pull requests and main pushes. Its manually dispatched `harmony_hosted` job attempts a HAR build on a GitHub-hosted runner, and its `harmony` job runs the official formatter, linter, and HAR build on a provisioned self-hosted runner. The Harmony job in [`device-tests.yml`](../.github/workflows/device-tests.yml) builds the matching native core, compiles ArkTS fixtures, and stages a HAR; it does not run an HAP on a device. Portable and Apple SDK quality checks run in their platform CI jobs.

Repository-tool and six independent package suites (`zev`, `js_event_loop`, `inspector`, `inspector_transport`, `bytecode_cache`, `commonjs`) run directly in the PR `linux` package loop, while `zig build test-packages` (and `zig build test`) runs all eleven local package suites including `hyper_value`, `cmph`, `simd_utf`, `debug_gate`, and `paged_slab` plus `state_tcas`. Full `test-tools` also runs on daily extended `linux`, and the six-package loop also runs on daily extended `linux-arm`. PR `macos` runs `-Dtool-tests=darwin` plus `zev`, `js_event_loop`, and `inspector_transport`, while pure-portable packages (`inspector`, `bytecode_cache`, `commonjs`) and cross-platform tool contract negatives stay covered on PR `linux` (leaving `check-c-abi` host header checks on PR `macos`). Backend steps use `test-engine`, which excludes those package suites. Harmony host facade tests already execute the native host consumer, so CI invokes the facade entry once.

Local path-routed fast verification uses `make fast` (`scripts/quality/fast-check.sh`), which runs `test-fmt`, `privacy`, `check-docs`/`check-tooling` when applicable, plus `check-c-abi`, `check-c-allocator`, `quickjs_ng` engine and GC-stress probes (and Darwin `jsc` / multi-pack probes) when core sources change. The governance and coverage helper scripts (`scripts/quality/pawl-ratchet.sh`, `scripts/check-comment-prose.mjs`) remain available for manual checks and `main`-push coverage reporting.

The Linux coverage shards build and run the QuickJS and QuickJS-NG engine test binaries with LLVM debug information and kcov 43 or 44 in parallel, and `linux-coverage` merges their shard outputs. The `quickjs-ng-engine-coverage` artifact preserves its existing `coverage.cobertura.xml`, `coverage-tests.json`, and `pawl.coverage.yaml` files. The `quickjs-engines-compiled-zig-coverage` artifact contains each backend's raw report and test summary, plus their merged compiled Zig source line report. The merge counts each source path and line once, combines hits across backends, and removes AST-recognized inline `test` declaration lines. It validates each backend report and fails if a test declaration shares a source line with other syntax, because line coverage cannot separate them. Pawl and the README badge use this same two-engine report. The JSC engine tests remain in the macOS job; JSC coverage is not included.

Desktop runners have explicit OS and architecture labels. Windows disables the optional POSIX HTTP/WebSocket transport while retaining engine, timer, thread and self-driven loop tests. Its public consumers include C, Zig and .NET. Apple Swift/Objective-C consumers run on ARM64 macOS; Intel macOS extension jobs cover the engine and desktop consumers. Inspector E2E, idle wake and signal shutdown use Node.js 24 on Linux/macOS, including its global WebSocket implementation.

The Test262 manifest pins a fixed, digest-verified regression subset; it does not cover the full Test262 suite. Separate daily jobs cover broader GC/OOM and concurrency cases. Shared-runner benchmark timings are observational; use fixed hardware before making performance regressions a release gate.

The Test262 runner contract's quickjs_ng cases, including the digest-mismatch failure, run on the Linux pull-request job when code changes and reuse one host build. The JSC host capability probe and pinned Test262 subset stay on `main` pushes and `full-ci` pull requests (`macos`), while normal pull requests keep `jsc` engine tests, ReleaseFast consumers, Darwin Zig/Node/`.NET` consumers, and `-Dbackends=quickjs_ng,jsc` multi-pack checks. Likewise, `linux-engine` runs the 5 `quickjs_ng` GC-stress contracts and `quickjs` / `quickjs_ng` engine and consumer suites on core pull requests while deferring `linux-engine-extras` and classic QuickJS Test262 to `main` pushes or `full-ci` pull requests. Daily extended macOS covers `quickjs_ng` transport-off/inspector-disabled/dispatch/Test262 and `macos-intel` covers `quickjs_ng` Zig/`.NET` consumers. Daily macOS also runs diagnostic, benchmark provenance, operation metadata, Objective-C failure and host SDK benchmark contracts. The benchmark contract defaults to all supported host and ArkTS checks; `--host-only` is for hosted runners and `--arkts-only` is for the provisioned Harmony runner after it builds the matching native archive.

Pull-request [`ci.yml`](../.github/workflows/ci.yml) and daily [`extended-tests.yml`](../.github/workflows/extended-tests.yml) jobs that run .NET set `MSBUILDDISABLENODEREUSE` and `UseSharedCompilation=false`, then run `dotnet build-server shutdown` before the job ends, so a leftover compiler process does not hold the runner after the steps finish. `linux` keeps a full git history for the pull-request commit privacy check. Engine jobs use the default shallow checkout. [`setup-zig`](../.github/actions/setup-zig/action.yml) also restores Zig's global cache under each job's `cache-scope`, because the first `zig build` in a job compiles the build runner there rather than under `.zig-cache`.

### Device runner configuration

Self-hosted jobs are opt-in and never gate a PR while waiting for unavailable hardware. Register the matching label before dispatch:

- `jsbay-android-device`: connected ARM64/x86_64 Android hardware, SDK platform/build-tools 35, NDK 28.2.13676358, JDK 17, `GRADLE_BIN`, and `ADB`/`ANDROID_SERIAL` when selecting a device. The smoke script selects libraries from the device ABI and executes both plain and R8 consumers.
- `jsbay-ios-device` with macOS/ARM64: Xcode and a connected provisioned iPhone; `JSBAY_IOS_DEVICE_ID`, `JSBAY_IOS_SIGNING_IDENTITY`, `JSBAY_IOS_PROVISIONING_PROFILE`, `JSBAY_IOS_ENTITLEMENTS` and `JSBAY_IOS_BUNDLE_ID`. The job builds consumers from the checkout, signs them with runner-owned credentials, installs and runs the app, checks success markers, then removes its test app. Signing files and device identifiers must remain outside the source tree.
- `jsbay-harmony-sdk12`: official Code Linter/ETS and native SDK, `DEVECO_SDK_HOME`, `HVIGORW`, `OHPM`, and the formatter environment described in [SDK quality](../sdk/QUALITY.md). The job builds the matching OpenHarmony core, compiles ArkTS fixtures, removes fixture exports, and stages a HAR. It does not run the HAP on a device.

Manual release validation does not publish a GitHub Release. Only a version-tag push reaches the write-enabled publish job. Device and Harmony jobs require their provisioning; absent credentials or runners are unmeasured, not passing tests.

Runner choices are based on the [GitHub-hosted runner list](https://docs.github.com/en/actions/reference/runners/github-hosted-runners), the [macOS ARM64 image inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md), and the [Android Emulator action](https://github.com/ReactiveCircus/android-emulator-runner).

## Local checks

```sh
zig build test -Dbackend=quickjs_ng --summary all
zig build test-packages --summary all
zig build test-tools --summary all
zig build tool -- check-docs
zig build tool -- check-tooling
bash tests/test262/run.sh --backend quickjs_ng
bash tests/qjs-regression/run.sh --engine quickjs_ng
bash tests/process-isolation/run.sh
# Device / simulator (optional; needs hardware):
#   bash tests/android-sdk/run-process-isolation-device.sh
#   bash tests/apple-sdk/run-process-isolation-sim.sh
#   bash tests/harmony-sdk/run-process-isolation-device.sh
```

## Machine-enforced source constraints

| Rule | Command | Automated scope |
| --- | --- | --- |
| Changed line-comment prose uses one physical line per paragraph (advisory local check). | `node scripts/check-comment-prose.mjs --base <commit>` | Changed tracked and untracked first-party source files with `//`, `///`, or shell `#` comments; structured lists, code examples, tool directives, licenses, and generated sources are excluded. Vendor/upstream code and generated patch results remain manual review scope. |

Run the command with the pull request base revision locally if checking comment prose manually.

`tests/process-isolation/run.sh` builds a fault-injection archive (test-only `-Dfault-injection=true`) and proves a Zig/native abort kills only the child process. Android hardware and iOS Simulator runners do the same on-device / in-sim; Harmony may SKIP exec under SELinux without a HAP. Default product builds must leave that option off.

The root test command includes independent package suites, and `zig build test-packages --summary all` runs all eleven local packages (including `paged_slab`) plus `state_tcas`. Use a package directory (for example `libs/paged_slab`) with `zig build test` to run one package alone. The `tests/` directory lists consumer, SDK, and command-driver entry points; `tests/run-value-consumers.sh` compiles and executes the public C consumers including `tests/local_scope_consumer.c` (covering `jsbay_engine_with_local_scope`, `jsbay_local_*`, `jsbay_key_*`, `jsbay_engine_bind_local`, and inline `JSBAY_LOCAL_*` primitives).

## Native Promise and Node.js consumers

The native Promise contract tests run inside the engine suite. Run the supported backends separately, and use an Apple host for JSC:

```sh
zig build test-engine -Dbackend=quickjs_ng -Dtest-filter='async promise:' --summary all
zig build test-engine -Dbackend=quickjs -Dtest-filter='async promise:' --summary all
zig build test-engine -Dbackend=jsc -Dtest-filter='async promise:' --summary all
zig build test-engine -Dbackends=quickjs_ng,jsc -Dtest-filter='async boundary:' --summary all
```

The Promise tests exercise cross-thread completion, original rejection values, binary and JSON payloads, duplicate calls, admission failures and retry, generation cancellation, shutdown deadlines, reentrant destruction, and stale-handle rejection after destruction. The boundary tests verify invalid output pointers and `JSBAY_UNSUPPORTED` for non-primary packed instances. A single-backend build skips the packed-instance case; the dual-pack command exercises it. `tests/run-value-consumers.sh` also compiles and runs `tests/async_promise_consumer.c` against a real archive.

Run the Node.js SDK consumers with a compatible host archive:

```sh
JSBAY_LIBRARY="$PWD/zig-out/node-core/lib/libjsbay.a" NODE_INCLUDE="$NODE_INCLUDE" TSC="$TSC" bash tests/node-sdk/run_native_consumer.sh
```

The helper builds both its fault-injection addon and the production CMake addon. It runs ordinary, lifecycle, Promise, and package consumers against both; fault and conversion-fault consumers run only against the former, and the production consumer checks that test hooks are absent.

The [SDK build guide](../sdk/node/README.md) shows how to create the archive and set `NODE_INCLUDE`. Without `JSBAY_LIBRARY`, the helper builds QuickJS-NG itself. Without `TSC`, it runs the native consumers but does not check TypeScript declarations. The helper runs the basic consumer, a lifecycle and value-conversion consumer, and a fault-injection consumer. These cover actual timer callbacks, idle exit, garbage collection, Worker shutdown, late host completions, hostile thenables, failed callback registration, wrapper allocation, and guest-catchable host exceptions.

The helper compiles `JSBAY_NODE_TESTING` to expose fault controls and native resource counts. Normal CMake builds omit those controls: run the basic and independent consumers against production artifacts, and run the fault consumer against the test build. Injected failures check cleanup at selected boundaries; they do not cover every system-memory-exhaustion path. Linux engine CI checks Node.js consumers and their TypeScript declarations for both QuickJS backends. The macOS job checks Node SDK consumers for QuickJS-NG and JSC without setting `TSC`, so it does not check TypeScript declarations. Workflow configuration describes the checks; use the completed run to confirm their results.

## Test262 subset

`tests/test262/run.sh` builds an isolated C-ABI host and runs the fixed subset in [`tests/test262/manifest.json`](../tests/test262/manifest.json). It is a regression suite, not a full Test262 conformance claim.

```sh
bash tests/test262/run.sh --backend quickjs_ng --output /tmp/test262-ng.json
bash tests/test262/run.sh --backend quickjs --source-root /path/to/test262 --output /tmp/test262-qjs.json
bash tests/test262_runner_contract.sh
```

The manifest pins the upstream revision, cases, harness files, licenses, and digests. Without `--source-root`, the runner downloads only declared verified files; with it, missing or mismatched inputs fail. Missing source, digest mismatch, build failure, timeout, unsupported variants, and failed cases fail the run. Reproduce a new failure against the matching unpatched engine before classifying it.

## QuickJS upstream regressions

`tests/qjs-regression/run.sh` runs each engine's upstream suite from a temporary tree prepared with the same patches as `build.zig`. It tests patches; `zig build test` covers Zig integration.

```sh
bash tests/qjs-regression/run.sh --engine quickjs_ng
bash tests/qjs-regression/run.sh --engine quickjs
bash tests/qjs-regression/run.sh --engine quickjs_ng --inspector off
bash tests/qjs-regression/run.sh --engine quickjs --unpatched
```

The runner fails when no case runs, or when a case fails or times out. Its [manifest](../tests/qjs-regression/manifest.txt) records every exception with a reason. Use `--unpatched` to confirm a new failure before adding an exception.

## state_tcas harness diagrams

Fixed `exhaust.play` stories record `Observation`s and lock Mermaid state + sequence diagrams under `docs/state-tcas-*.md`. Index and regenerate commands: [state_tcas sequence diagrams](state-tcas-sequences.md).

```sh
zig build test-state-tcas -Dbackend=quickjs_ng --summary all
zig build test-state-tcas-engine -Dbackend=quickjs_ng --summary all

# Explore-gate check: native Zig via state_tcas (`zig build check-state-tcas-explore-gates`; also pulled into test-state-tcas / test).
# rewrite goldens (cwd = package root; build.zig setCwd for these steps):
#   touch .state_tcas-update-pictures && zig build test-state-tcas ... && rm .state_tcas-update-pictures
```

CI runs `zig build test-state-tcas` on the Linux governance job (Scheduler/Driver suite + explore gates). Engine harnesses ride `test-engine` via `all_tests.zig`.

The Scheduler exploration drives the implementation; the concurrent GC submission exploration uses a separate model. Both explore bounded actions and states, so they do not establish safety for every possible execution. The [TLA+ scheduler specification and trace replay](state-tcas-tla.md) describe the formal model.

For new concurrency coverage, choose actions and bounds that exercise relevant implementation and failure paths, and identify any separate model. A theorem prover can establish properties for all sequences of an abstract model, but that result alone does not show that the implementation follows the model. Use it when the property and a practical way to check the implementation against the model justify the added toolchain and maintenance cost.

The host tooling suite requires `zip` and `unzip` for actual ZIP/HAR packaging fixtures, in addition to the shell, archive and file tools used by the staging scripts. The fixture resolves the host ZIP encoder before applying its test-local PATH and binds that executable into the fixture; it does not emulate an archive encoder. Both TAR and ZIP staging must accept the production-shaped fixture and reject conformance-only content.

## SDK ABI source gate subset

`zig build tool -- check-c-abi [--nm TOOL] [--zig PATH] [ARCHIVE]` checks public C/C++ consumers and, when supplied, the archive's exported symbols. The default uses system C/C++ syntax probes; `--zig` selects Zig's Clang frontends with strict object compilation into the ignored cache. A missing compiler still fails the check.

`check-c-abi` uses Kotlin and C# source checkers to compare the Android SDK enum constants and C# enum constants with the translated public header. It also compares five sequential C# native structs with host C sizes, alignment, and field offsets. These checks parse source; they do not run Kotlin or .NET code or validate foreign-target marshaling. When declarations change shape, update and review the checker rather than generating SDKs.

`check-c-abi` uses narrow Kotlin and C# source checkers; neither is a general-purpose parser. Kotlin `Status` requires exactly `val code: Int`; `SubmissionStatus`, `ShutdownPhase`, and `AdmissionClass` require exactly `val native: Int`. The single constructor property must have no default and every entry must pass one explicit canonical nonnegative decimal Int literal. Omitted arguments are never interpreted as ordinals. `ValueKind` alone uses bare entries in ordinal order, matching `Value.kind()`'s `ValueKind.entries[kind]` lookup; constructor arguments and additional members are not supported for that enum.

The checker accepts only unique top-level enums in Kotlin package `io.jsbay`, with no extra modifiers, annotations, interfaces, imports, or type aliases. It rejects entry bodies, extra properties, init blocks, secondary constructors, numeric expressions, and alternate literal forms. After the entries, no members or only the supported conversion companion helper are allowed. Comments and ordinary strings do not select declarations. Raw or multiline strings, `${...}` interpolation, escaped declaration names, and unsupported Unicode syntax fail the check. Update and review the checker when declarations change; it parses only this defined subset. C# enum values may use explicit numbers or language-defined implicit numbering; sequential native structs use a host-layout check.

## Native Buffer boundary consumers

The Node and Harmony native consumers read `tests/fixtures/napi-buffer-boundaries.json` to check element widths, visible offsets, empty windows, and copy isolation in both directions. Non-empty cases mutate each side in turn and verify that the other side retains its data. Empty cases check window handling only. Harmony's Node N-API harness tests the bridge on a Node host; it does not test the Harmony SDK or device lifecycle. The Buffer case applies only to Node, and these small vectors do not test oversized-allocation overflow.
