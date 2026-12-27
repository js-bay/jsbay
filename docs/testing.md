# Testing

## CI

[CI](../.github/workflows/ci.yml) uses the `scope` job to select checks by changed paths. The `full-ci` label enables all CI jobs available to pull requests. The [setup-zig action](../.github/actions/setup-zig/action.yml) restores Zig caches by job. Check the completed run for results.

| Trigger | Workflow | Coverage |
| --- | --- | --- |
| Pull request | [CI](../.github/workflows/ci.yml) | Linux checks privacy, documentation, and tooling policy. When `docs_only` is false, Linux also runs formatting, ABI and allocator checks, tools, packages, both `state_tcas` targets, and portable SDK checks. Changes under `.github/`, `scripts/ci/`, or `scripts/quality/` trigger `actionlint`. Core changes run both QuickJS backends on Linux and JSC on macOS. Android, Apple, Windows, and npm jobs follow their path filters. |
| Push to `main` | [CI](../.github/workflows/ci.yml) | Runs the full CI job set, including `linux-engine-extras`, macOS QuickJS-NG, Test262 subsets, and the full npm matrix. Linux collects and merges QuickJS and QuickJS-NG coverage only on pushes. |
| Daily or manual | [Extended tests](../.github/workflows/extended-tests.yml) | Linux, macOS, and Windows each have two architecture jobs. The jobs vary by backend and optimization mode. Linux and macOS include concurrency, GC, OOM, and ThreadSanitizer checks. Linux runs Android ART and AAR checks. macOS builds the QuickJS-NG XCFramework and runs diagnostic and benchmark contracts. |
| Manual | [Mobile tests](../.github/workflows/mobile-tests.yml) and [SDK quality](../.github/workflows/sdk-quality.yml) | Select Android Emulator or iOS Simulator tests, or request Harmony SDK checks. |
| Release | [Release](../.github/workflows/release.yml) | Manual `workflow_dispatch` builds and checks desktop archives, SDK packages, and consumers. Set `publish=true` to request publication. The default is `false`. |
| Device | [Device tests](../.github/workflows/device-tests.yml) | Manual dispatch selects a self-hosted Android or iOS device runner, or a Harmony SDK runner that builds and stages a HAR. |

The extended `linux` job (Ubuntu 24.04 x86_64) and `macos` job (macOS 26 ARM64) run the same three ThreadSanitizer targets. Both run `zig build test stress -Dtsan=true` in `libs/zev`, then `zig build test-packages -Dtsan=true` and `zig build test-engine -Dbackend=quickjs -Dstress-tests=true -Dtsan=true` from the root.

The npm workflow limits pull requests to Windows even with `full-ci`. The full matrix runs on `main` pushes. The `scope` job sets `docs_only` for changes limited to Markdown, `LICENSE`, `.editorconfig`, `.gitignore`, and `.gitattributes` unless `full-ci` is active.

The reusable [`mobile-tests.yml`](../.github/workflows/mobile-tests.yml) defines Android Emulator and iOS Simulator jobs for manual `workflow_dispatch`, including a full `build-apple.sh` XCFramework build. Extended `linux` runs Android ART and R8 consumers on API 24 and API 35 and builds the Linux NDK core and release AAR. Pull-request `linux-android` builds the native core, compiles and runs Java/Kotlin host JNI consumers with strict JNI checks, runs R8 consumers, builds the AAR, and runs Android Lint on Ubuntu. The `macos` job runs the Darwin HotSpot UBSan signal probe.

Pull-request `macos-ios` boots an available iPhone simulator while compiling the JSC CDP bridge demo, then runs `JSBAY_APPLE_SMOKE=simulator`. That smoke builds only the host-architecture simulator slice. Daily extended `macos` builds the full QuickJS-NG XCFramework and runs simulator smoke. Android Emulator tests do not cover ARM64 hardware. Simulator tests do not run on a physical iPhone. Harmony host N-API tests do not run a device Worker against the HAR.

[`sdk-quality.yml`](../.github/workflows/sdk-quality.yml) runs `Harmony local gate checks` on pull requests and main pushes. Its manually dispatched `harmony_hosted` job attempts a HAR build on a GitHub-hosted runner, and its `harmony` job runs the official formatter, linter, and HAR build on a provisioned self-hosted runner. The Harmony job in [`device-tests.yml`](../.github/workflows/device-tests.yml) builds the matching native core, compiles ArkTS fixtures, and stages a HAR. It does not run a HAP on a device. Portable and Apple SDK quality checks run in their platform CI jobs.

When `docs_only` is false, the Linux CI job runs `test-tools` and loops directly over six packages in `libs/` (`zev`, `js_event_loop`, `inspector`, `inspector_transport`, `bytecode_cache`, and `commonjs`). Extended `linux-arm` repeats the six-package loop. The macOS CI job runs `test-tools -Dtool-tests=darwin` and tests `zev`, `js_event_loop`, and `inspector_transport` directly.

The root `zig build test-packages` target runs all nine local suites, adding `simd_utf`, `debug_gate`, and `paged_slab`. The default root `zig build test` also runs these suites. Use `test-state-tcas` for the standalone harnesses and `test-engine` for the engine suite. The Harmony host facade tests invoke the native host consumer.

Local path-routed fast verification uses `make fast` (`scripts/quality/fast-check.sh`), which runs `test-fmt`, `privacy`, `check-docs`/`check-tooling` when applicable, plus `check-c-abi`, `check-c-allocator`, `quickjs_ng` engine and GC-stress probes (and Darwin `jsc` probes) when core sources change. Use `scripts/check-comment-prose.mjs` for a local prose check.

The Linux coverage shards build and run the QuickJS and QuickJS-NG engine test binaries with LLVM debug information and kcov 43 or 44 in parallel, and `linux-coverage` merges their shard outputs. The `quickjs-ng-engine-coverage` artifact preserves its existing `coverage.cobertura.xml`, `coverage-tests.json`, and `pawl.coverage.yaml` files. The `quickjs-engines-compiled-zig-coverage` artifact contains each backend's raw report and test summary, plus their merged compiled Zig source line report. The merge counts each source path and line once, combines hits across backends, and removes AST-recognized inline `test` declaration lines. It validates each backend report and fails if a test declaration shares a source line with other syntax, because line coverage cannot separate them. Pawl and the README badge use this same two-engine report. The JSC engine tests remain in the macOS job; JSC coverage is not included.

Desktop runners have explicit OS and architecture labels. Windows disables the optional POSIX HTTP/WebSocket transport while retaining engine, timer, thread and self-driven loop tests. Its public consumers include C, Zig and .NET. Apple Swift/Objective-C consumers run on ARM64 macOS; Intel macOS extension jobs cover the engine and desktop consumers. Inspector E2E, idle wake and signal shutdown use Node.js 24 on Linux/macOS, including its global WebSocket implementation.

The Test262 manifest pins a fixed, digest-verified regression subset; it does not cover the full Test262 suite. Separate daily jobs cover broader GC/OOM and concurrency cases. Maintainers compare benchmark timings manually on fixed hardware. See [performance checks](performance.md#regression-prevention-layers).

The Linux job runs the QuickJS-NG Test262 runner contract when `docs_only` is false. Its cases share one host build and include a digest mismatch. The macOS job runs JSC engine tests and consumers. Apple changes also run QuickJS-NG C, Swift, and Objective-C consumers. The JSC host capability probe and pinned Test262 subset run on `main` pushes and `full-ci` pull requests. Likewise, `linux-engine` runs the 5 `quickjs_ng` GC-stress contracts and `quickjs` / `quickjs_ng` engine and consumer suites on core pull requests while deferring `linux-engine-extras` and classic QuickJS Test262 to `main` pushes or `full-ci` pull requests. Daily extended macOS covers `quickjs_ng` transport-off/inspector-disabled/dispatch/Test262 and `macos-intel` covers `quickjs_ng` Zig/`.NET` consumers. Daily macOS also runs diagnostic, benchmark provenance, operation metadata, Objective-C failure and host SDK benchmark contracts. The benchmark contract defaults to all supported host and ArkTS checks; `--host-only` is for hosted runners and `--arkts-only` is for the provisioned Harmony runner after it builds the matching native archive.

Pull-request [`ci.yml`](../.github/workflows/ci.yml) and daily [`extended-tests.yml`](../.github/workflows/extended-tests.yml) jobs that run .NET set `MSBUILDDISABLENODEREUSE` and `UseSharedCompilation=false`, then run `dotnet build-server shutdown` before the job ends, so a leftover compiler process does not hold the runner after the steps finish. `linux` keeps a full git history for the pull-request commit privacy check. Engine jobs use the default shallow checkout. [`setup-zig`](../.github/actions/setup-zig/action.yml) also restores Zig's global cache under each job's `cache-scope`, because the first `zig build` in a job compiles the build runner there rather than under `.zig-cache`.

### Device runner configuration

Self-hosted jobs are opt-in and never gate a PR while waiting for unavailable hardware. Register the matching label before dispatch:

- `jsbay-android-device`: connected ARM64/x86_64 Android hardware, SDK platform/build-tools 35, NDK 28.2.13676358, JDK 17, `GRADLE_BIN`, and `ADB`/`ANDROID_SERIAL` when selecting a device. The smoke script selects libraries from the device ABI and executes both plain and R8 consumers.
- `jsbay-ios-device` with macOS/ARM64: Xcode and a connected provisioned iPhone; `JSBAY_IOS_DEVICE_ID`, `JSBAY_IOS_SIGNING_IDENTITY`, `JSBAY_IOS_PROVISIONING_PROFILE`, `JSBAY_IOS_ENTITLEMENTS` and `JSBAY_IOS_BUNDLE_ID`. The job builds consumers from the checkout, signs them with runner-owned credentials, installs and runs the app, checks success markers, then removes its test app. Signing files and device identifiers must remain outside the source tree.
- `jsbay-harmony-sdk12`: official Code Linter/ETS and native SDK, `DEVECO_SDK_HOME`, `HVIGORW`, `OHPM`, and the formatter environment described in [SDK quality](../sdk/QUALITY.md). The job builds the matching OpenHarmony core, compiles ArkTS fixtures, removes fixture exports, and stages a HAR. It does not run the HAP on a device.

Start the Release workflow through `workflow_dispatch`. Pushing a tag does not start it. For a new release, supply a version matching `build.zig.zon`, set `publish=true`, and enable both Apple and Android builds. The workflow checks that the tag is unused before publishing. With `publish=false`, a normal build produces artifacts for inspection. The `verify_only` option checks an existing release.

Runner choices are based on the [GitHub-hosted runner list](https://docs.github.com/en/actions/reference/runners/github-hosted-runners), the [macOS ARM64 image inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md), and the [Android Emulator action](https://github.com/ReactiveCircus/android-emulator-runner).

## Local checks

```sh
zig build test -Dbackend=quickjs_ng --summary all
zig build test-packages --summary all
zig build test-state-tcas -Dbackend=quickjs_ng --summary all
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

### Optional standalone builds

For JSVM, select `-Dbackend=jsvm` with an OpenHarmony target such as `-Dtarget=aarch64-linux-ohos` and pass the native sysroot with `-Dohos-sysroot`. For V8, select `-Dbackend=v8` and supply the installation prefix through `-Dv8-install` or `JSBAY_V8_INSTALL`. These builds are outside the ordinary CI matrix.

## Machine-enforced source constraints

| Rule | Command | Automated scope |
| --- | --- | --- |
| Changed line-comment prose uses one physical line per paragraph (advisory local check). | `node scripts/check-comment-prose.mjs --base <commit>` | Changed tracked and untracked first-party source files with `//`, `///`, or shell `#` comments; structured lists, code examples, tool directives, licenses, and generated sources are excluded. Vendor/upstream code and generated patch results remain manual review scope. |

Run the command with the pull request base revision locally if checking comment prose manually.

`tests/process-isolation/run.sh` builds a fault-injection archive (test-only `-Dfault-injection=true`) and proves a Zig/native abort kills only the child process. Android hardware and iOS Simulator runners do the same on-device / in-sim; Harmony may SKIP exec under SELinux without a HAP. Default product builds must leave that option off.

Run `zig build test` in a package directory such as `libs/paged_slab` to test one package. See the [test entry points](../tests/README.md) for consumer, SDK, and command-line tests. `tests/run-value-consumers.sh` compiles and executes public C consumers including `tests/local_scope_consumer.c` (covering `jsbay_engine_with_local_scope`, `jsbay_local_*`, `jsbay_key_*`, `jsbay_engine_bind_local`, and inline `JSBAY_LOCAL_*` primitives).

## Native Promise and Node.js consumers

The native Promise contract tests run inside the engine suite. Run the supported backends separately, and use an Apple host for JSC:

```sh
zig build test-engine -Dbackend=quickjs_ng -Dtest-filter='async promise:' --summary all
zig build test-engine -Dbackend=quickjs -Dtest-filter='async promise:' --summary all
zig build test-engine -Dbackend=jsc -Dtest-filter='async promise:' --summary all
```

The Promise tests exercise cross-thread completion, original rejection values, binary and JSON payloads, duplicate calls, admission failures and retry, generation cancellation, shutdown deadlines, reentrant destruction, and stale-handle rejection after destruction. The boundary tests check invalid output pointers. `tests/run-value-consumers.sh` also compiles and runs `tests/async_promise_consumer.c` against a real archive.

Run the Node.js SDK consumers with a compatible host archive:

```sh
JSBAY_LIBRARY="$PWD/zig-out/node-core/lib/libjsbay.a" NODE_INCLUDE="$NODE_INCLUDE" TSC="$TSC" bash tests/node-sdk/run_native_consumer.sh
```

The helper builds both its fault-injection addon and the production CMake addon. It runs ordinary, lifecycle, Promise, and package consumers against both; fault and conversion-fault consumers run only against the former, and the production consumer checks that test hooks are absent.

The [SDK build guide](../sdk/node/README.md) shows how to create the archive and set `NODE_INCLUDE`. Without `JSBAY_LIBRARY`, the helper builds QuickJS-NG itself. Without `TSC`, it runs the native consumers but does not check TypeScript declarations. The helper runs the basic consumer, a lifecycle and value-conversion consumer, and a fault-injection consumer. These cover actual timer callbacks, idle exit, garbage collection, Worker shutdown, late host completions, hostile thenables, failed callback registration, wrapper allocation, and guest-catchable host exceptions.

The helper compiles `JSBAY_NODE_TESTING` to expose fault controls and native resource counts. Normal CMake builds omit those controls: run the basic and independent consumers against production artifacts, and run the fault consumer against the test build. Injected failures check cleanup at selected boundaries; they do not cover every system-memory-exhaustion path. Linux engine CI checks Node.js consumers and their TypeScript declarations for both QuickJS backends. The macOS CI job runs the JSC Node.js consumers and adds QuickJS-NG on `main` pushes and `full-ci` pull requests. It leaves `TSC` unset. Workflow configuration describes the checks; use the completed run to confirm their results.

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

The [sequence diagram guide](state-tcas-sequences.md) lists the three locked diagrams and explains how to verify or regenerate them.

```sh
zig build test-state-tcas -Dbackend=quickjs_ng --summary all
zig build test-state-tcas-engine -Dbackend=quickjs_ng --summary all
```

Linux CI runs both targets when `docs_only` is false. macOS runs both on `main` pushes and `full-ci` pull requests. Windows runs `test-state-tcas` with Inspector transport disabled. The standalone target includes Scheduler and Driver stories and `check-state-tcas-explore-gates`. The engine target selects ActiveEngine tests from `src/tests/all_tests.zig`, which also registers them for `test-engine`.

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
