# JsBaySDK

Apple SwiftPM products are released from the main repository. Add that repository once in Xcode under **File → Add Package Dependencies**, then select the product for one engine.

| Engine | Swift product and import | Objective-C product and import |
| --- | --- | --- |
| `quickjs` | `JsBayQuickJSSDK` / `import JsBayQuickJSSDK` | `JsBayQuickJSObjC` / `@import JsBayQuickJSObjC;` |
| `quickjs_ng` | `JsBayQuickJSNGSDK` / `import JsBayQuickJSNGSDK` | `JsBayQuickJSNGObjC` / `@import JsBayQuickJSNGObjC;` |
| `jsc` | `JsBayJavaScriptCoreSDK` / `import JsBayJavaScriptCoreSDK` | `JsBayJavaScriptCoreObjC` / `@import JsBayJavaScriptCoreObjC;` |

Each product uses the same public API and includes its own engine binary. Choose one engine product per app because the C and Objective-C APIs export the same symbol names. SwiftPM resolves all three binary targets, so selecting one product still downloads all three XCFramework archives; product selection controls linking, not downloads.

From this repository, `./build-apple.sh` (or `JSBAY_APPLE_BACKEND`) selects the engine. The intended product default is `jsc`. Override with `./build-apple.sh quickjs` or `./build-apple.sh quickjs_ng` when you need those variants. Packaging scripts should resolve the checkout from their own path (or an explicit `JSBAY_SOURCE_ROOT`); do not bake in a machine-specific directory.

When declaring the dependency in another `Package.swift`, use the package identity SwiftPM resolves from the main repository URL in each `.product(..., package: ...)` entry. The product name selects the engine and language interface.

For direct static-library or XCFramework integration, link `JavaScriptCore`, `Foundation`, and `libm` (`-lm`). The Swift package declares these dependencies for every SDK product. `JavaScriptCore` is also required by the JSC backend; QuickJS-family products still use the same public package link settings.

## JavaScriptCore polling on macOS arm64

The C ABI sets `JSC_usePollingTraps=true` in the native process environment when it is unset, immediately before JS Bay creates its first JavaScriptCore context group. The setting affects every JavaScriptCore VM in the process and is inherited by child processes that use the default environment. Embedded hosts must configure it before making any JavaScriptCore API call because the C ABI cannot inspect options already frozen by an earlier JavaScriptCore initialization. With polling disabled, interrupt requests and non-zero execution deadlines are unavailable; zero-valued deadlines can still be cleared. `cancel` and `beginShutdown` can still cancel queued work and native waits but cannot stop an unbounded script already running, so closing that Engine may wait indefinitely.

Before the first JS Bay context group is created, C ABI capability queries are previews of the current native environment and may change if it changes before creation.

Each engine's Swift product exposes the same façade for the public `jsbay.h` Value API. Create an `Engine` on the thread that will execute JavaScript, and keep all `Value` operations on that same thread. The SDK attaches its automatic driver to that thread's `CFRunLoop`; JavaScript timers run when the host runs that loop and applications never call `tick` or compute deadlines. `runLoop()` temporarily uses the core blocking loop and restores the automatic driver when it returns. `stopLoop()`, `requestInterrupt()`, `beginShutdown`, `shutdownStatus`, and `cancel` are safe from another thread.

`DedicatedEngineThread()` (or `DedicatedEngineThread.start()`) creates an Engine on a private thread and provides `runOnOwner`, asynchronous `run`, and `post` for serialized work. Work closures run on the owner thread and must close every `Value` they create before returning an `EngineThreadResult`; use `performOnOwner`, asynchronous `perform`, or `postVoid` when no result is needed. Built-in conformances cover common scalar and Foundation data types, snapshots, and collections of safe results. A custom data-only result type can conform explicitly; that conformance promises it contains no live `Engine` or `Value` handles. Custom errors returned across the thread boundary must also contain only data; do not wrap a live `JsException`, `Engine`, or `Value` in another error. JavaScript exceptions crossing from an owner-thread job to a caller thread become `DedicatedEngineThreadError.javascript` with copied `JsExceptionDetails`; nested calls that run inline on the owner thread preserve the original `JsException`. The live thrown Value is consumed on its owner thread when converted. Call `close()` when finished; dropping the owner off its thread closes the Engine and waits for the thread to stop, while dropping it from an owner-thread task schedules shutdown and returns to avoid waiting on itself. When calling `close(timeout:)` from another thread, a timeout throws `DedicatedEngineThreadError.timeout`, indicating shutdown did not complete within the timeout duration; callers cannot assume the engine is destroyed or that its handle can no longer be observed until shutdown completes.

### Owner thread and multi-instance hosts

Create each `Engine` on its own **dedicated** thread with its own run loop. Do not attach many engines to the process main run loop: that schedules JavaScript on the UI/main thread.

By default, `Engine()` and `[[JSBayEngine alloc] initWithError:]` refuse to attach when `CFRunLoopGetCurrent()` is the process main run loop (`JSBAY_INVALID_ARGUMENT` / `JsBayStatus.invalidArgument`). Opt in only when you intentionally own that risk via `allowMainRunLoopAttach: true` / `allowMainRunLoopAttach:YES`. `runLoop()` likewise refuses the process main thread without that opt-in.

Preferred shape: start a dedicated thread, ensure it runs a `CFRunLoop`, construct the engine there, and keep all `Value` work on that owner thread.

## CDP debugging

Call `try engine.startInspector(port: 0)` on the Engine owner thread to start the bundled CDP HTTP/WebSocket listener. Call `try engine.stopInspector()` on that thread before closing the Engine. Both QuickJS-family packages expose Chrome DevTools breakpoints, stepping, and paused-frame evaluation. For JSC source debugging, use Safari Web Inspector on supported builds. See [JSC debugging limits](../../docs/inspector.md#backend-domain-matrix) for CDP support. On the iOS 26.5 Simulator, detaching an Inspector frontend can lead to a crash during JavaScriptCore teardown. See the [system JavaScriptCore limitation](../../docs/inspector.md#ios-265-system-javascriptcore-teardown-limitation).

The listener is local to the app. An iOS Simulator listener is reachable at `127.0.0.1:<port>` on the development host; a physical device needs forwarding to its app-local port. Run `node tests/inspector/e2e.cjs --host <forwarded-host> --port <forwarded-port> --debugger-flow` against that endpoint. Keep the Engine owner run loop active while paused; debugger commands are control work and application work must wait for resume.

For a reproducible Simulator C ABI check, set `JSBAY_IOS_SIM_UDID` to a booted simulator and run `bash tests/apple-sdk/run-inspector-sim.sh <ios-simulator-libjsbay.a>` with an archive for the host's simulator architecture. This compiles the public owner-thread example, runs the shared CDP flow, and requires `CLEAN_EXIT`; it leaves the caller's simulator running. Physical-device forwarding and Safari GUI attachment are not covered by this fixture.

```swift
// Run on a dedicated owner thread.
func readAnswer() throws -> Double {
    let engine = try Engine()
    defer { try? engine.close() }
    do {
        let answer = try engine.evaluate("({ answer: 42 })", filename: "boot.js")
        defer { try? answer.close() }
        let field = try answer.get("answer")
        defer { try? field.close() }
        return try field.number()
    } catch let error as JsException {
        let details = try error.detailsAndClose()
        throw DedicatedEngineThreadError.javascript(details)
    }
}
```

`Value` owns a persistent native handle. Call `close()` on the owning thread when it is no longer needed. `deinit` deliberately never calls into the engine, because ARC may run it on an arbitrary thread. Values passed to a `bind` callback are borrowed for that callback only; call `retain()` before retaining one beyond the callback. A callback may return any owned `Value`; the SDK gives the core a separate retained reference, so the returned Swift wrapper remains usable.

For high-frequency multi-operation batches or zero-boxing callbacks, use `engine.withTurn { scope in ... }`, `engine.createKey(_:)`, and `engine.bindLocal(_:_:)` (Objective-C: `-[JSBayEngine withTurn:error:]`, `-[JSBayEngine createKey:error:]`, `-[JSBayEngine bindLocal:callback:error:]`, `JSBayTurnScope`, and `JSBayPropertyKey`). Inside a `TurnScope`, `UInt64` local values represent inline primitives (`TurnScope.undefined`, `null`, `bool(_:)`, `int32(_:)`, `number(_:)`, `asNumber(_:)`) or frame-scoped GC handles that expire automatically at scope exit or `rewind(_:)`. Use `mark()` and `rewind(_:)` inside loops, `escape(_:)` to promote a local to an enclosing scope, `importValue(_:)` to bring a persistent `Value` into the scope, and `retain(_:)` to promote a local handle into an owned `Value`. Pre-interned `PropertyKey` handles speed up repeated `get`, `set`, `has`, and `delete` calls; close them explicitly on the owner thread when no longer needed. `TurnScope.copyBuffer(_:)` copies bytes while keeping JavaScriptCore `ArrayBuffer` transferability intact, whereas `TurnScope.withBufferBytes(_:_:)` borrows backing bytes without copying (forbidding engine re-entry, JS allocation, GC, `rewind`, or `close` inside the closure, and permanently pinning JavaScriptCore `ArrayBuffer` instances so later `ArrayBuffer.prototype.transfer` calls copy instead of detaching).

JavaScript exceptions are thrown as `JsException` and retain the live thrown `Value`; JavaScript can throw values other than `Error`. Other Swift errors from a native callback become a JavaScript `Error` with the error description. Every `JsBayError` exposes `statusCode`, with public `JsBayStatus` constants that match the C ABI. This includes SDK preconditions: a closed Engine reports `instanceNotFound`, a wrong thread reports `wrongThread`, and closed, foreign, or expired Values report `staleValue`.

Use `try error.details()` to copy message, stack text, and available source location without closing the thrown value. The snapshot is `Sendable` and remains usable after the value is closed. `try error.detailsAndClose()` returns the same snapshot and closes the value; `try error.describeDetailedAndClose()` returns both message and stack, adding the message before the stack unless its first line already contains the message. It returns the message when the stack is empty and the stack when the message is empty. The SDK reads `fileName`/`sourceURL`, `lineNumber`/`line`, and `columnNumber`/`column`; it does not infer locations by parsing stack text. A JavaScript getter that throws while reading metadata leaves that detail empty, while owner-thread and stale-value failures remain errors.

When an exception only needs display text, `try error.describeAndClose()` reads and consumes its original value. It preserves embedded NUL and Unicode. If a custom `toString` throws, it closes both values and returns `"JavaScript exception"`. It still throws for wrong-thread, borrowed, and stale values so a caller never mistakes a lifecycle failure for exception text. Objective-C has the equivalent `JSBayDescribeAndCloseException(error, &error)` helper; it keeps the original `NSError` and `JSBayExceptionValueKey` entry point available.

`Engine.CacheOptions` is optional. It records whether a call used a warm cache in `didHit`; a cache read/write failure still evaluates the source once.

Objective-C hosts select the engine's `JsBay...ObjC` product and import its matching module shown above. The public umbrella header is `JSBayObjC.h` (not `jsbay.h`; the ObjC umbrella uses a distinct filename so case-insensitive disks do not collide with the C ABI header). Its `JSBayEngine`, `JSBayValue`, `JSBayTurnScope`, and `JSBayPropertyKey` expose the same synchronous owner-thread model and explicit `close:` ownership. A native block returns a `JSBayValue` (or `uint64_t` local for `JSBayLocalCallback`) or sets an `NSError`; to throw a live JavaScript value, put it in the error's `JSBayExceptionValueKey`. Errors produced by JavaScript use that same key, so callers can inspect the original thrown value rather than a stringified copy. `NSError.code` uses the same status table. Engine, `JSBayPropertyKey`, and owned `JSBayValue` `close` are idempotent; closing a borrowed callback Value is rejected as `INVALID_ARGUMENT`, and the wrapper is `STALE_VALUE` after its callback returns.

Every SDK text input must be well-formed Unicode. Swift `String` already has that invariant. Objective-C validates each `NSString` before it crosses the C ABI and returns `JSBayErrorInvalidArgument` for an unpaired UTF-16 surrogate; it never converts that input to an empty string or replaces it. This applies to source, filenames, cache options, property keys, binding names, strings, error messages, and JSON. JavaScript text returned from the engine is always well-formed UTF-8; an unpaired JavaScript surrogate is represented as U+FFFD.

The package's macOS slice supports arm64 only; x86_64 macOS consumers are not supported. The XCFramework device slice supports iOS 13. The arm64 Simulator slice starts at iOS 14 because that is the minimum runtime emitted by the Apple toolchain; the x86_64 Simulator slice remains iOS 13. The packaging gate reads every Mach-O member's actual deployment version before publishing the framework.

Objective-C callers create `JSBayEngine` with `initWithError:` and `JSBayCacheOptions` with `initWithDirectory:version:`. Values come from an engine; sync completions come from a sync starter block. These types disable inherited `init` and `new` because those methods cannot supply the required state.

`SyncCompletion` is a thread-safe, data-only token. A sync starter can hand it to a background queue to `resolveString` / `resolveBytes` / `reject` later (typed UTF-8 string or opaque bytes; not JSON-only). The starter's borrowed `Value` arguments still expire when the block returns.

Swift and Objective-C allow `postScript`, `postFence`, and `postGc` from a background thread. Evaluation and value access stay on the owner thread. Script and fence submissions use the core FIFO. A rejected submission has no completion. Accepted work reports completion, exception, or cancellation. `beginShutdown` followed by an accepted sealing fence drains queued work. Use `shutdownStatus` to check progress. `cancel` applies only to the current engine. `setExecutionBudget` bounds individual entries. Execution-time and memory limits apply to the instance.

From the repository root, run these checks before changing the Apple SDK:

```sh
bash scripts/quality/apple-style.sh check
bash scripts/quality/native-style.sh check
bash scripts/quality/apple-lint.sh
```

`make check CHECKS=native-format,apple-style,apple-lint` runs these checks through pawl. `make format PLATFORMS=apple` formats native and Swift sources. `apple-style.sh fix` formats every Swift SDK, manifest, and consumer file with official `swift-format` 6.3.0. Select the matching Xcode toolchain or set `SWIFT_FORMAT` to an executable with that exact version. `apple-style.sh self-test` verifies that lint rejects a malformed file and that formatting is idempotent. `native-style.sh fix` formats Objective-C and headers with the shared pinned ClangFormat configuration. `apple-lint.sh` compiles Swift in language mode 5, checks Objective-C with warnings treated as errors, and runs Clang's analyzer with findings treated as errors. It also verifies that all eight unsupported Objective-C `init`/`new` construction paths fail to compile.

## Building from this repository

From the repository root, `./build-apple.sh` produces the XCFramework. The default device and packaging backend is **jsc**. Override with a positional argument (`quickjs`, `quickjs_ng`, or `jsc`) or set `JSBAY_APPLE_BACKEND` (the env var wins when both are set). Example: `JSBAY_APPLE_BACKEND=quickjs ./build-apple.sh` or `./build-apple.sh quickjs_ng`.

`JSBAY_APPLE_SMOKE=simulator` builds and runs only the simulator slice for the machine's architecture. It skips the macOS slice, the device slice, the other simulator architecture, XCFramework assembly, and Swift package packaging. Release and the daily macOS job keep the full script. Set `JSBAY_IOS_SIM_UDID` to boot an existing simulator instead of creating one.

`JSBAY_SOURCE_ROOT`, when used by host or packaging scripts, must point at this repository root. Leave it unset when you run the in-tree scripts from that root; do not hard-code a machine-local path.

### arm64e-only iPhoneOS SDKs (Zig vs clang consumers)

On newer iPhoneOS SDKs whose `libobjc.A.tbd` lists only `arm64e-ios`, Zig 0.17 cannot link an `aarch64-ios` consumer against that TBD. `build-apple.sh` therefore **skips the Zig iOS consumer by default** and prints a `WARN`. That skip is expected success, not a build failure.

- **Clang consumers still count:** `link_consumer_probes` (clang) still run and must pass. Local and CI Apple builds are green when clang probes pass, even if the Zig iOS consumer was skipped.
- **Zig consumer optional on arm64e-only SDKs:** force it with `JSBAY_FORCE_IOS_ZIG_CONSUMER=1` (expect link failure until Zig supports the TBD), or skip explicitly with `JSBAY_SKIP_IOS_ZIG_CONSUMER=1`. Legacy `JS_BAY_*` names are accepted.
- **When Zig is required:** on SDKs that are not arm64e-only (or after FORCE succeeds), the Zig iOS consumer must pass like the clang probes.

Integrators should treat a Zig SKIP/`WARN` on arm64e-only SDKs as documented behavior, not as a broken checkout.

## Isolation and observability

Prefer `DedicatedEngineThread()` / `DedicatedEngineThread.start()` (or your own dedicated thread + run loop) so JavaScript never owns the main/UI thread. `getMemoryUsage()`, `runGc()`, and `setEventHandler` are owner-thread reporting hooks. Same-process native faults still terminate the process; see `docs/host-isolation.md`.

## UTF-8 script sources

Swift `evaluate` and `postScript` accept `String` or `Data`. Objective-C callers use `evaluateUTF8Data:filename:cache:error:` and `postScriptUTF8Data:filename:completion:error:` with `NSData`. Bytes are passed directly without decoding to a host string. Empty sources are valid; malformed or truncated UTF-8 is rejected. Embedded NUL does not terminate the source. `postScript` copies source bytes before returning, so the caller may reuse the buffer immediately. String and byte sources with identical UTF-8 contents share cache entries when caching is supported.

```swift
let source = Data("40+2".utf8)
let value = try engine.evaluate(source)
try value.close()
let accepted = try engine.postScript(source)
```

```objc
NSData *source = [@"40+2" dataUsingEncoding:NSUTF8StringEncoding];
JSBayValue *value = [engine evaluateUTF8Data:source filename:@"bytes.js" cache:nil error:&error];
[value close:NULL];
BOOL accepted = [engine postScriptUTF8Data:source filename:@"posted.js" completion:nil error:&error];
```
