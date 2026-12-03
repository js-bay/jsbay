# Testing

## CI

CI has four layers. The workflow files define the commands; a configured job is not evidence that a device test has run.

PR CI keeps **aggressive aggregation** (few coherent jobs, not a micro-matrix). Modest splits exist only where they cut wall-clock: Linux governance, coverage shards (`quickjs` and `quickjs_ng` merged by `linux-coverage`), engine backends (`quickjs_ng`, `quickjs`, and `linux-engine-extras (quickjs_ng)`), and iOS Simulator peeled from macOS desktop run in parallel. Zig `.zig-cache` is restored via [`setup-zig`](../.github/actions/setup-zig/action.yml) with per-job `cache-scope` isolation.

| Layer | Entry | Coverage |
| --- | --- | --- |
| Pull requests and main | [`ci.yml`](../.github/workflows/ci.yml) | `linux` governance (privacy, actionlint, tools/packages, portable SDK quality). `linux-coverage-shard` collects QuickJS and QuickJS-NG kcov shards in parallel and `linux-coverage` merges them, preserving the legacy QuickJS-NG artifact and uploading both raw reports, test summaries, and their merged Zig line report while `linux-engine-extras (quickjs_ng)` runs the coverage script and AST unit tests in parallel with the shards. `linux-engine` matrix (`quickjs_ng`, `quickjs`) runs engine tests, public/Node/Harmony/.NET consumers, Inspector end-to-end, and classic QuickJS Test262, while `linux-engine-extras (quickjs_ng)` runs QuickJS-NG inspector-disabled, dispatch, debug-eval, debugger benchmark, pinned Test262, no-inspector-transport Node.js SDK hook checks, and GC stress in parallel. `linux-android` native core, host JNI/R8 consumers, AAR (with ephemeral Gradle daemon reuse stopped before cache save), and Android Lint. `macos` desktop (Darwin tool tests via `-Dtool-tests=darwin`, host C/C++ header checks, Darwin-sensitive package suites `zev`/`js_event_loop`/`inspector_transport`, Apple SDK quality, Darwin HotSpot UBSan signal probe, quickjs_ng and JSC engine tests and Darwin consumers including JSC ARM64 Node polling entry contracts, Inspector end-to-end, dual-pack `-Dbackends=quickjs_ng,jsc` packed/create_with_options/adversarial filters plus quickjs+quickjs_ng configure reject). `macos-ios` host-architecture iOS Simulator smoke (`JSBAY_APPLE_SMOKE=simulator`) with background simulator boot overlapped against JSC bridge and quickjs_ng simulator compilation. `windows` quickjs_ng. `node-npm-packages` builds and tests the Windows MSVC/Electron npm package on pull requests and runs the full 11-platform npm matrix on `main` pushes. CI jobs selectively initialize only `vendor/quickjs` and `vendor/quickjs-ng` submodules. Upstream QuickJS regression runs on **main pushes** (and daily extended), not every PR. Android ART API 24 and 35, and the Linux NDK build of the release AAR, run on daily extended `linux`, not on pull requests. The quickjs_ng three-slice XCFramework runs on daily extended `macos`; `quickjs` and `jsc` packaging stay on release. |
| Daily and manual extension | [`extended-tests.yml`](../.github/workflows/extended-tests.yml) | One job per runner image (`linux`, `linux-arm`, `macos`, `macos-intel`, `windows`, `windows-arm`): native backends/optimize variants, stress/GC/OOM, zev contention/TSan, Android ART API 24+35 and the Linux NDK release AAR (linux), classic QuickJS ReleaseSafe public consumer and inspector-disabled rebuild (linux), Darwin quickjs_ng transport-off / inspector-disabled / dispatch / Test262, the quickjs_ng three-slice XCFramework, plus diagnostic/benchmark contracts (macos) |
| Release acceptance | [`release.yml`](../.github/workflows/release.yml) | L1 desktop libs one job per runner image; L2 Apple backends sequential on macos; L2 Android kept as its own skippable job; assemble + tag publish stay separate. Consumers, licenses, ABI, version, commit, backend and checksums checked |
| Provisioned devices | [`device-tests.yml`](../.github/workflows/device-tests.yml) | Explicitly dispatched Android / iOS / Harmony on distinct self-hosted runners (already one job per platform choice; not further merged) |

The reusable [`mobile-tests.yml`](../.github/workflows/mobile-tests.yml) still owns Android Emulator / iOS Simulator definitions for manual `workflow_dispatch`, including a full `build-apple.sh` XCFramework. Extended `linux` runs Android ART and R8 consumers on API 24 and API 35 and builds the Linux NDK core and release AAR. PR `linux-android` is the pull-request compile, host JNI/R8, AAR, and Android Lint gate on Ubuntu, while `macos` keeps the Darwin HotSpot UBSan signal probe. PR `macos-ios` starts booting an available iPhone simulator asynchronously before compiling the JSC CDP bridge demo and running `JSBAY_APPLE_SMOKE=simulator`, which builds only the host-architecture simulator slice and does not assemble the three-slice XCFramework. Daily extended `macos` runs the full quickjs_ng XCFramework and simulator smoke. An Emulator result does not replace ARM64 Android hardware, and a Simulator result does not replace an iPhone result. Harmony host N-API tests do not establish that a device Worker can load the HAR.

[`sdk-quality.yml`](../.github/workflows/sdk-quality.yml) runs `Harmony local gate checks` on pull requests and main pushes, while official Harmony toolchain/HAR jobs require manual dispatch on a provisioned runner; portable and Apple SDK quality checks run inside CI's platform jobs.

Repository-tool and all six independent package suites run on PR `linux`, rather than once per backend; full `test-tools` also runs on daily extended `linux`, and the six-package loop also runs on daily extended `linux-arm`. PR `macos` runs `-Dtool-tests=darwin` plus `zev`, `js_event_loop`, and `inspector_transport`, while pure-portable packages (`inspector`, `bytecode_cache`, `commonjs`) and cross-platform tool contract negatives stay covered on PR `linux` (leaving `check-c-abi` host header checks on PR `macos`). Backend steps use `test-engine`, which excludes those package suites. Harmony host facade tests already execute the native host consumer, so CI invokes the facade entry once.

The Linux governance job compares Zig file lengths against the PR base or the previous main commit. `pawl.ratchet.yaml` and `pawl.length.yaml` measure all tracked first-party Zig source areas; long files may shrink or be renamed, but new long files and growth of an existing long file fail. The baseline snapshot is generated in a temporary directory and is not committed. Changes to the measurement configuration or adapter require an explicit migration of this check.

The Linux coverage shards build and run the QuickJS and QuickJS-NG engine test binaries with LLVM debug information and kcov 43 in parallel, and `linux-coverage` merges their shard outputs. The `quickjs-ng-engine-coverage` artifact preserves its existing `coverage.cobertura.xml`, `coverage-tests.json`, and `pawl.coverage.yaml` files. The `quickjs-engines-compiled-zig-coverage` artifact contains each backend's raw report and test summary, plus their merged compiled Zig source line report. The merge counts each source path and line once, combines hits across backends, and removes AST-recognized inline `test` declaration lines. It validates each backend report and fails if a test declaration shares a source line with other syntax, because line coverage cannot separate them. Pawl and the README badge use this same two-engine report. The JSC engine tests remain in the macOS job; JSC coverage is not included.

Desktop runners have explicit OS and architecture labels. Windows disables the optional POSIX HTTP/WebSocket transport while retaining engine, timer, thread and self-driven loop tests. Its public consumers include C, Zig and .NET. Apple Swift/Objective-C consumers run on ARM64 macOS; Intel macOS extension jobs cover the engine and desktop consumers. Inspector E2E, idle wake and signal shutdown use Node.js 24 on Linux/macOS, including its global WebSocket implementation.

The fixed, digest-verified Test262 manifest remains the declared conformance scope. Broader GC/OOM and concurrency tests are separate daily jobs; they do not turn that subset into a full Test262 claim. Shared-runner benchmark timing is observational. Use fixed hardware before making performance regressions a release gate.

The Test262 runner contract's quickjs_ng cases, including the digest-mismatch failure, run on the Linux pull-request job and reuse one host build. The JSC host capability probe stays on PR `macos`, running after the ReleaseFast JSC build so `test262-host` reuses warm JSC archive objects. quickjs_ng transport-off runs on `linux-engine`, while inspector-disabled, location dispatch, debugger expression cache, debugger benchmark, no-inspector-transport Node.js SDK debugger hook checks, and the pinned quickjs_ng Test262 subset run in parallel on `linux-engine-extras (quickjs_ng)` for every pull request; Darwin transport-off/inspector-disabled/dispatch/Test262 quickjs_ng engine checks run on daily extended macOS, and quickjs_ng Zig/.NET consumers on macOS run on daily `macos-intel` while PR `macos` covers Darwin Zig and `.NET` dynamic loading via `jsc`. Classic QuickJS inspector-disabled and the ReleaseSafe public consumer run on daily Linux; pull-request `linux-engine` still runs the classic QuickJS debug engine suite, ReleaseFast C consumers, and the pinned Test262 subset. Daily macOS also runs diagnostic, benchmark provenance, operation metadata, Objective-C failure and host SDK benchmark contracts. The benchmark contract defaults to all supported host and ArkTS checks; `--host-only` is for hosted runners and `--arkts-only` is for the provisioned Harmony runner after it builds the matching native archive.

Pull-request [`ci.yml`](../.github/workflows/ci.yml) and daily [`extended-tests.yml`](../.github/workflows/extended-tests.yml) jobs that run .NET set `MSBUILDDISABLENODEREUSE` and `UseSharedCompilation=false`, then run `dotnet build-server shutdown` before the job ends, so a leftover compiler process does not hold the runner after the steps finish. `linux` keeps a full git history for the pull-request commit privacy check. Engine jobs use the default shallow checkout. [`setup-zig`](../.github/actions/setup-zig/action.yml) also restores Zig's global cache under each job's `cache-scope`, because the first `zig build` in a job compiles the build runner there rather than under `.zig-cache`.

### Device runner configuration

Self-hosted jobs are opt-in and never gate a PR while waiting for unavailable hardware. Register the matching label before dispatch:

- `jsbay-android-device`: connected ARM64/x86_64 Android hardware, SDK platform/build-tools 35, NDK 28.2.13676358, JDK 17, `GRADLE_BIN`, and `ADB`/`ANDROID_SERIAL` when selecting a device. The smoke script selects libraries from the device ABI and executes both plain and R8 consumers.
- `jsbay-ios-device` with macOS/ARM64: Xcode and a connected provisioned iPhone; `JSBAY_IOS_DEVICE_ID`, `JSBAY_IOS_SIGNING_IDENTITY`, `JSBAY_IOS_PROVISIONING_PROFILE`, `JSBAY_IOS_ENTITLEMENTS` and `JSBAY_IOS_BUNDLE_ID`. The job builds consumers from the checkout, signs them with runner-owned credentials, installs and runs the app, checks success markers, then removes its test app. Signing files and device identifiers must remain outside the source tree.
- `jsbay-harmony-sdk12`: official Code Linter/ETS and native SDK, `DEVECO_SDK_HOME`, `HVIGORW`, `OHPM`, and the formatter environment described in [SDK quality](../sdk/QUALITY.md). The job builds the matching OpenHarmony core, compiles real ArkTS fixtures, removes fixture exports, and stages a HAR. It does not claim device/HAP execution.

Manual release validation does not publish a GitHub Release. Only a version-tag push reaches the write-enabled publish job. Device and Harmony jobs require their provisioning; absent credentials or runners are unmeasured, not passing tests.

Runner choices are based on the [GitHub-hosted runner list](https://docs.github.com/en/actions/reference/runners/github-hosted-runners), the [macOS ARM64 image inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md), and the [Android Emulator action](https://github.com/ReactiveCircus/android-emulator-runner).

## Local checks

```sh
zig build test -Dbackend=quickjs_ng --summary all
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
| Changed line-comment prose uses one physical line per paragraph. | `node scripts/check-comment-prose.mjs --base <commit>` | Changed tracked and untracked first-party source files with `//`, `///`, or shell `#` comments; structured lists, code examples, tool directives, licenses, and generated sources are excluded. Vendor/upstream code and generated patch results remain manual review scope. |

Run the command with the pull request base revision locally. CI uses `origin/${{ github.base_ref }}` for pull requests and `HEAD^` for main pushes.

`tests/process-isolation/run.sh` builds a fault-injection archive (test-only `-Dfault-injection=true`) and proves a Zig/native abort kills only the child process. Android hardware and iOS Simulator runners do the same on-device / in-sim; Harmony may SKIP exec under SELinux without a HAP. Default product builds must leave that option off.

The root test command includes independent package suites. Use the package directory to run one package alone. The `tests/` directory lists consumer, SDK, and command-driver entry points.

## Native Promise and Node.js consumers

The native Promise contract tests run inside the engine suite. Run the supported backends separately, and use an Apple host for JSC:

```sh
zig build test-engine -Dbackend=quickjs_ng -Dtest-filter='async promise:' --summary all
zig build test-engine -Dbackend=quickjs -Dtest-filter='async promise:' --summary all
zig build test-engine -Dbackend=jsc -Dtest-filter='async promise:' --summary all
zig build test-engine -Dbackends=quickjs_ng,jsc -Dtest-filter='async boundary:' --summary all
```

The Promise tests exercise cross-thread completion, original rejection values, binary and JSON payloads, duplicate calls, admission failures and retry, generation cancellation, shutdown deadlines, reentrant destruction, and instance-ID reuse. The boundary tests verify invalid output pointers and `JSBAY_UNSUPPORTED` for non-primary packed instances. A single-backend build skips the packed-instance case; the dual-pack command exercises it. `tests/run-value-consumers.sh` also compiles and runs `tests/async_promise_consumer.c` against a real archive.

Run the Node.js SDK consumers with a compatible host archive:

```sh
JSBAY_LIBRARY="$PWD/zig-out/node-core/lib/libjsbay.a" NODE_INCLUDE="$NODE_INCLUDE" TSC="$TSC" bash tests/node-sdk/run_native_consumer.sh
```

The helper builds both its fault-injection addon and the production CMake addon. It runs ordinary, lifecycle, Promise, and package consumers against both; fault and conversion-fault consumers run only against the former, and the production consumer checks that test hooks are absent.

The [SDK build guide](../sdk/node/README.md) shows how to create the archive and set `NODE_INCLUDE`. Without `JSBAY_LIBRARY`, the helper builds QuickJS-NG itself. Without `TSC`, it runs the native consumers but does not check TypeScript declarations. The helper runs the basic consumer, a lifecycle and value-conversion consumer, and a fault-injection consumer. These cover actual timer callbacks, idle exit, garbage collection, Worker shutdown, late host completions, hostile thenables, failed callback registration, wrapper allocation, and guest-catchable host exceptions.

The helper compiles `JSBAY_NODE_TESTING` to expose fault controls and native resource counts. Normal CMake builds omit those controls, so run the basic and independent consumers against production artifacts; the fault consumer requires the test build. An injected failure tests cleanup at a chosen boundary and is not evidence that every system-memory-exhaustion path was exercised. The Linux engine CI jobs configure Node.js and TypeScript consumer checks for both QuickJS backends. The macOS job runs Node SDK consumers for QuickJS-NG and JSC without the TypeScript check. Workflow configuration alone does not prove that a run passed.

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

The Scheduler exploration drives the Scheduler implementation, while the concurrent GC submission exploration uses a separate model. Both explore bounded actions and states; neither establishes that every possible execution is safe. The TLA+ scheduler specification, its projected state, and trace replay are described in [TLA+ specification lock and ITF trace replay](state-tcas-tla.md).

For new concurrency coverage, choose actions and bounds that exercise the relevant implementation and failure paths, and state where a harness uses a separate model. A theorem prover can establish properties for all sequences of an abstract model, but that result alone does not show the implementation follows the model. Use it when the property and a practical way to check the implementation against the model justify the added toolchain and maintenance cost.

The host tooling suite requires `zip` and `unzip` for actual ZIP/HAR packaging fixtures, in addition to the shell, archive and file tools used by the staging scripts. The fixture resolves the host ZIP encoder before applying its test-local PATH and binds that executable into the fixture; it does not emulate an archive encoder. Both TAR and ZIP staging must accept the production-shaped fixture and reject conformance-only content.

## SDK ABI source gate subset

`zig build tool -- check-c-abi` compares SDK declarations with `include/jsbay.h`; it is a closed source-shape check, not Kotlin/.NET execution or a general parser. Kotlin `Status` requires exactly `val code: Int`; `SubmissionStatus`, `ShutdownPhase`, and `AdmissionClass` require exactly `val native: Int`. The single constructor property must have no default and every entry must pass one explicit canonical nonnegative decimal Int literal. Omitted arguments are never interpreted as ordinals. `ValueKind` alone uses bare entries in ordinal order, matching `Value.kind()`'s `ValueKind.entries[kind]` lookup; constructor arguments and additional members are not supported for that enum.

The Kotlin declarations must be unique top-level enums in `io.jsbay`, without extra modifiers, annotations, interfaces, imports or type aliases. Entry bodies, extra properties, init blocks, secondary constructors, numeric expressions and alternate literal forms are rejected. After the entries, only the current exact conversion companion helper (or no members) is supported. Comments and ordinary string decoys do not select declarations. Raw/multiline strings, Kotlin `${...}` expression interpolation, escaped declaration names, and unsupported Unicode declaration syntax fail closed. Changes outside this subset require an intentional gate update and review; passing it does not prove arbitrary surrounding Kotlin code safe. C# enums use a separate policy with language-defined implicit numbering; sequential native structs have a separate host-layout gate.
