# SDK quality checks

Checks are defined in `pawl.yaml`. Run them from the repository root:

```sh
make check
make check CHECKS=native-format,android-style,android-lint
make check CHECKS=native-format,apple-style,apple-lint
make check CHECKS=native-format,harmony-style
make check CHECKS=native-format,dotnet-style,dotnet-lint
```

`make check` runs `pawl measure` directly. Each check exits 0 only when the real tool succeeds; missing tools, wrong versions, violating sources, missing reports, or checker failures make pawl exit non-zero. It verifies that the current tools pass; it does not need a regression baseline and does not create or update snapshots; it is not the baseline-diff result of `pawl check`. You can run `pawl measure --only <dimension-list>`, or set `PAWL` to a specific binary. With no `CHECKS` selection, all eight checks run, so every platform tool must be installed.

One-shot formatting uses Make and sh:

```sh
make format
make format PLATFORMS=android
make format PLATFORMS="apple dotnet"
bash scripts/quality/format.sh harmony
```

With no platform selected, every platform is formatted. Formatting first handles the SDK C, C++, and Objective-C implementations, headers, and native consumers, then calls each selected platform's existing format tool; unknown platforms are rejected before any file is changed. After formatting, pawl runs the matching checks. Extra static-analyzer fixes can be applied with `dotnet-lint.sh fix` alone.

Shared native format config is `sdk/.clang-format`; Kotlin and C# editor rules live in the root `.editorconfig`. Sources, declarations, samples, and external consumers are covered by their checks; compiler-generated directories are excluded from source formatting.

| Scope | Format tools | Static checks |
| --- | --- | --- |
| Android | ktlint 1.5.0, google-java-format 1.24.0 | Android Lint, Gradle 8.9, AGP 8.7.3, Kotlin/Java compile |
| Apple | swift-format 6.3.0 from Xcode 26.5 | Swift language mode 5, ObjC compile diagnostics, Clang analyzer, warnings as errors; macOS 11 compile target |
| Harmony | Huawei Code Linter 1.0.0, API 12 ETS 5.0.0.71 parser/fixer | Official Code Linter style and semantic rules, with per-file probes that verify actual scan coverage |
| C# | dotnet format from .NET SDK 8.0.426 | Roslyn .NET 8 recommended rules; SDK and consumers enable the test branch; warnings as errors |
| Node.js | Shared native formatter for `sdk/node/src` | See [runtime consumers](#runtime-consumers) for compilation and declaration checks. |
| C/C++/ObjC | clang-format 20.1.8 | Compiler diagnostics run via the matching platform build |

Quality scripts use Bash. Downloads and report handling use `curl`, `unzip`, `shasum`, `jq`, and similar commands; they do not depend on Python. Kotlin/Java tools download into a user cache and verify a fixed SHA-256. clang-format uses a binary archive pinned by URL and SHA-256 in a lockfile, and `unzip` extracts only the executable; the lockfile is `scripts/quality/native-tools.lock.json`. Set `JSBAY_QUALITY_CACHE` to choose the cache directory. A `CLANG_FORMAT` path override must still pass the version check. CI pins pawl to 0.10.0.

## Platform environments

Android needs JDK 17, Gradle 8.9, Android SDK 35, and NDK 28. Set `JAVA_HOME` and `ANDROID_SDK_ROOT`; set `GRADLE` when Gradle is not on `PATH`. `JSBAY_JNI_LIBS` may point at the dual-ABI native library directory from `build-android.sh` for checks that match the shipping AAR. Run `bash scripts/quality/android-style.sh check|fix` alone for Kotlin/Java format only.

Apple selects Xcode 26.5, or set `SWIFT_FORMAT` to the official 6.3.0 tool. Checks use the compiler and SDK chosen by `xcrun`; CI pins `DEVELOPER_DIR` so a default Xcode update does not silently change format rules. The eight illegal ObjC `init`/`new` entry points have compile-reject tests.

Harmony: set `CODELINTER` to the official binary and `HARMONY_ETS_SDK` to a real API 12 `ets` directory. The script validates SDK metadata; it uses a temporary project to adapt older checkers and does not change the project's Hvigor config. The tool may return 0 when diagnostics exist and may omit some diagnostics from the report; the wrapper reads the full log, the report, and per-file coverage probes together.

Before shipping Harmony SDK changes, run the real dual-backend HAR gate on a machine with the matching DevEco SDK 12, Hvigor, OHPM, and Node modules. `make harmony-har-local OUT=/tmp/jsbay-harmony-local` builds fresh `quickjs_ng` and `quickjs` OpenHarmony cores, compiles the SDK 12 ArkTS fixtures, cleans and rebuilds each production HAR, validates staged contents, and keeps logs and archives under the supplied empty directory outside the checkout. It fails on the first backend error or if a staged HAR is missing.

C#: install the SDK named in the root `global.json`, or set `DOTNET` to its binary. Do not auto-roll to another SDK. `fix` keeps the existing `DllImport` ABI; public members named after JavaScript types such as `Object` and `String` use per-member suppressions instead of turning off whole-class naming rules.

## Runtime consumers

[CI](../.github/workflows/ci.yml) runs native, Android style, and .NET source checks on Linux, Apple style and lint on macOS, and Android Lint in `linux-android`. The runtime jobs build and execute consumers separately.

Linux runs C, Zig, Node.js, and .NET consumers for both QuickJS backends and the Harmony N-API host tests for QuickJS-NG. macOS runs JSC consumers, including Swift and Objective-C. Apple changes also run QuickJS-NG C, Swift, and Objective-C consumers. Main pushes and `full-ci` pull requests add the QuickJS-NG Node.js consumer. Windows runs C, Zig, and .NET consumers with QuickJS-NG.

Android host checks run Java and Kotlin consumers with strict JNI checks before and after R8 shrinking. `tests/android-sdk/run-r8-host.sh <libjsbay.a>` exercises the shrunk JVM classes and checks JNI-dependent names. [Extended tests](../.github/workflows/extended-tests.yml) run Android ART consumers on API 24 and 35 emulators.

Node.js consumers run through `bash tests/node-sdk/run_native_consumer.sh`; they are separate from the `make check` dimensions. The helper builds an addon, exercises ordinary and asynchronous calls, runs independent lifecycle and fault-injection consumers, and checks declarations when `TSC` names a TypeScript compiler script. Shared `native-format` includes the Node.js C++ source. See the [SDK README](node/README.md) for archive and header configuration and [testing guide](../docs/testing.md#native-promise-and-nodejs-consumers) for coverage and production-build differences.

## Harmony SDK builds

Harmony `tests/harmony-sdk/build_har.sh` feeds conformance, recursive-callback, and Worker samples to a real ArkTS compiler, then cleans the test sources and rebuilds the shipping HAR. The default fixture keeps compatible API 12 and target API 20. The local dual-backend gate selects actual SDK 12 with `HARMONY_TARGET_SDK_VERSION='5.0.0(12)'` and changes only an out-of-tree temporary fixture. Tool resolution accepts `DEVECO_SDK_HOME` as a DevEco SDK root, `HOS_SDK_HOME` as a DevEco SDK root or `default/openharmony` SDK subtree, and `OHOS_BASE_SDK_HOME` as an OpenHarmony subtree; `DEVECO_HOME` can point to the IDE app bundle. Explicit `HVIGORW`, `OHPM`, and `AR` paths take precedence, then executable tools on `PATH` and known SDK or IDE bundle locations are checked. A matching OpenHarmony `JSBAY_LIBRARY` is still required. A higher SDK's compatibility mode is not proof that a lower SDK compiles cleanly.

[SDK quality](../.github/workflows/sdk-quality.yml) checks Harmony toolchain resolution and local build scripts on pull requests and `main` pushes. Manual dispatch with `harmony_hosted` requests hosted HAR builds and an OHPM preflight. The `harmony` input selects the provisioned `jsbay-harmony-sdk12` runner for official formatting, lint, and both SDK 12 HAR builds. Both inputs default to off.

## Release matrix

[Release](../.github/workflows/release.yml) takes the version from the dispatch input and checks it against `build.zig.zon` before publication. A complete release includes the following checks.

| Package | Platforms and backends | Consumer checks |
| --- | --- | --- |
| Desktop archives | Linux and macOS on x86_64 and ARM64 with both QuickJS backends, plus JSC on macOS | Link and run C consumers against extracted headers and libraries. |
| Zig | Source archive with QuickJS and QuickJS-NG | Build and run the Zig consumer from the archive. |
| Apple | QuickJS, QuickJS-NG, and JSC | Build XCFrameworks, run iOS Simulator smoke tests, and check Swift package consumers. |
| Android | QuickJS and QuickJS-NG | Build AARs and test Maven consumers, including an emulator run. |
| Harmony | QuickJS and QuickJS-NG | Install each HAR with OHPM and build a consumer HAP. |
| Node.js | Both QuickJS backends on Linux and macOS, JSC on macOS, and QuickJS-NG on Windows x64 | Test native addons and npm packages using the [platform matrix](../scripts/ci/select-npm-matrix.mjs). |

## Manual device checks

Dispatch [device tests](../.github/workflows/device-tests.yml) with a QuickJS backend and a provisioned runner. Android runs plain and R8 consumers on hardware. iOS signs, installs, and runs a test app on a connected iPhone. The Harmony option builds and stages a HAR. To run Worker lifecycle checks on a Harmony device, use the [CrashIsolation HAP](../tests/harmony-sdk/hap-crash-isolation/README.md) separately.

## Tool self-tests

```sh
bash scripts/quality/native-style.sh self-test
bash scripts/quality/apple-style.sh self-test
bash scripts/quality/dotnet-style.sh self-test
bash scripts/quality/dotnet-lint.sh self-test
bash tests/harmony-sdk/style-consumer.sh
```

These self-tests inject real violations into temporary sources, require the check to reject, then pass after fix, and require a second fix to leave files unchanged. They do not modify SDK sources.
