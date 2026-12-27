# JS Bay Android SDK

`Engine`, `PropertyKey`, and `Value` are owner-thread objects. Close each owned `Value`, `PropertyKey`, and the engine on the thread that created the engine. Callback arguments in `bind` are borrowed; call `retain()` before keeping one after the callback returns. `requestInterrupt()`, `stopLoop()`, `beginShutdown()`, `shutdownStatus()`, and `cancel()` are the cross-thread control-plane operations.

For batched operations or zero-boxing host callbacks, use `engine.withTurn { scope -> ... }`, `engine.createKey(name)`, and `engine.bindLocal(name, LocalCallback { scope, thisValue, args -> ... })`. Inside `TurnScope`, `Long` local handles encode inline primitives (`TurnScope.UNDEFINED`, `NULL`, `FALSE`, `TRUE`, `boolean(...)`, `int32(...)`, `number(...)`, `asNumber(...)`) or frame-scoped values valid until `rewind(mark)` or scope exit. Use `mark()` and `rewind(mark)` to reclaim temporary handles inside loops, `importValue(value)` to bring a persistent `Value` into the scope, `retain(local)` to promote a local handle to an owned `Value`, and pre-interned `PropertyKey` handles (`AutoCloseable`) for repeated `getKey`, `setKey`, `hasKey`, and `deleteKey` property accesses. `TurnScope` also supports `global()`, `evaluate`, `newObject`, `newArray`, `string`, `json`, `error`, `arrayBuffer`, `type`, `booleanValue`, `numberValue`, `stringValue`, `jsonString`, `copyBuffer`, `get`/`set`/`has`/`delete` (by `String` or `PropertyKey`), `getIndex`/`setIndex`, `keys`, `instanceOf`, `call`, and `construct`.

Synchronous `evaluate` blocks the owner thread. A long evaluation on the main `Looper` can freeze the UI and trigger an ANR. Use `Engine.createOnBackground { engine -> ... }` to start a `HandlerThread` named `jsbay-background`. The `ready` callback runs there. Close the engine on that thread before quitting it.

Native crashes can terminate the host process. Use a separate `android:process` for crash isolation. See [host isolation](../../docs/host-isolation.md).

Register `LogHandler` and `EventHandler` at creation or change the event handler with `setEventHandler`. Call `getMemoryUsage()` and `runGc()` on the owner thread.

Call `postScript` and `postFence` on the owner thread. A wrong-thread call throws. Both submit directly to the core FIFO. A rejected submission returns `false` without invoking its completion. A return of `true` means the queue accepted the work. The completion reports success, a script exception, or cancellation.

Call `beginShutdown(graceMillis)`, stop producers, then submit a sealing `postFence` and check that it was accepted. Use `shutdownStatus()` to monitor progress. `cancel()` applies only to this engine. `setExecutionBudget` bounds each entry. `setExecutionTimeLimit` and `setMemoryLimit` apply to the instance.

## Minimum supported versions

The Android SDK requires **API 24 (Android 7.0)** or later. [Gradle](jsbay/build.gradle.kts) sets `minSdk = 24` and [the native build](../../build-android.sh) sets `ANDROID_API_LEVEL=24` for `libjsbay.so`.

Repository `./build-android.sh` defaults `QUICKJS_BACKEND` to classic `quickjs`. Set `QUICKJS_BACKEND=quickjs_ng` for the NG variant. The script resolves the repository from its own location; pass an explicit source root only when needed, and never hardcode a developer machine path.

## CDP debugging

Call `engine.startInspector(0)` on the Engine owner thread to start the bundled CDP HTTP/WebSocket listener and receive its selected port. Connect a DevTools client to that port, then call `engine.stopInspector()` on the same owner thread before closing the Engine. Both QuickJS-family packages expose breakpoints, stepping, and paused-frame evaluation.

The host app must declare `<uses-permission android:name="android.permission.INTERNET" />` in its Android manifest before opening the listener. Prefer a debug manifest when debugging is only available in debug builds. The AAR does not add this permission automatically.

For a USB-connected device, forward the returned loopback port before opening Chrome DevTools: `adb forward tcp:<host-port> tcp:<device-port>`. The host can then run `node tests/inspector/e2e.cjs --host 127.0.0.1 --port <host-port> --debugger-flow`. The app must keep its owner Looper running while the debugger is attached; do not run ordinary application work from a paused debugger command.

`tests/android-sdk/run-inspector-device.sh <jniLibs>` runs this contract through `DedicatedEngineThread` in an ADB shell process on an attached device. This validates SDK ownership and forwarding, but does not exercise an installed app's sandbox or manifest permissions. Supply both `libjsbay.so` and `libjsbay_android.so` for the device ABI, and set `JAVA_HOME`, `ANDROID_SDK_ROOT`, and `KOTLIN_GRADLE_LIB` for the test compiler. The driver creates a temporary device payload and ADB forwarding rule, then stops the engine and removes both.

## Owner thread and multi-instance hosts

Create each `Engine` on its own **dedicated** Looper thread. Do not create engines on the process main/UI thread: automatic LoopDriver attach would schedule JavaScript there and share one thread across many instances.

By default, `new Engine()` refuses automatic attach when `Looper.myLooper() == Looper.getMainLooper()` and throws `JsBayException(INVALID_ARGUMENT)`. Opt in only when you intentionally own that risk:

```kotlin
Engine(EngineOptions(allowMainLooperAttach = true))
```

Prefer the factory that starts a dedicated owner thread:

```kotlin
DedicatedEngineThread.start().use { dedicated ->
  dedicated.runOnOwner { engine ->
    try {
      engine.evaluate("1 + 2", "boot.js").use { println(it.number()) }
    } catch (error: JsBayException) {
      val details = error.detailsAndClose()
      throw IllegalStateException(details.message)
    }
  }
}
```

`DedicatedEngineThread.post` / `runOnOwner` marshal work onto the owner thread. `close()` closes the engine on that thread and quits its Looper. Calling `close(timeoutMillis)` waits for shutdown completion and throws `DedicatedEngineThreadTimeoutException` when the deadline expires before shutdown completes; callers cannot assume the engine is destroyed or that its handle can no longer be observed until shutdown completes. Threads without a Looper still use `runLoop()` on the owner thread; never call `runLoop()` on the main/UI thread.

JavaScript throws are `JsBayException` values. The original thrown `Value` is available through `getValue()` in Java and `value` in Kotlin. Use `describeAndClose()` when only display text is needed: it reads and closes the original value, preserves embedded NUL and Unicode, and returns `"JavaScript exception"` if coercion throws another JavaScript value. Owner-thread, borrowed, and stale-value errors still throw instead of becoming fallback text.

Use `details()` to copy message, stack text, and available source location while keeping the original value open. `detailsAndClose()` returns the same snapshot and closes the value; `describeDetailedAndClose()` returns both message and stack, adding the message before the stack unless its first line already contains the message. It returns the message when the stack is empty and the stack when the message is empty. The immutable snapshot can be handed across threads. Location fields use the engine properties `fileName`/`sourceURL`, `lineNumber`/`line`, and `columnNumber`/`column`; the SDK does not parse stack text to guess locations. A JavaScript getter that throws while reading metadata leaves that field empty, while owner-thread, borrowed, and stale-value errors remain visible.

Run `make check CHECKS=native-format,android-style,android-lint` from the repository to execute the pawl checks. Use `make format PLATFORMS=android` to format JNI, Kotlin, Gradle Kotlin DSL, and Java consumers. The style script downloads ktlint 1.5.0 and google-java-format 1.24.0 into the user cache, verifies their SHA-256 checksums, and requires JDK 17. Native formatting uses `bash scripts/quality/native-style.sh check`.

`tests/android-sdk/run-r8-host.sh <libjsbay.a>` compiles external Java and Kotlin consumers, runs them with strict JNI checking, then shrinks them with Android build-tools 35.0.0 R8 and runs the resulting JVM classes again. Set `JAVA_HOME`, `ANDROID_SDK_ROOT`, and `KOTLIN_GRADLE_LIB` when using custom installations. This checks the JNI names preserved by the packaged consumer rules; Android device execution remains covered by `run-device.sh` and `run-r8-device.sh`.

Run these commands from the repository root to stage the `quickjs_ng` release in a local Maven repository. Set `version` to the release version and `repository` to the absolute path of the staging directory. Gradle selects the Maven coordinate from `-PjsbayBackend` when provided, otherwise falls back to the `backend` file next to `jniLibs` (or `quickjs`), and verifies that the marker file matches the selected backend when bundling the release AAR.

```sh
QUICKJS_BACKEND=quickjs_ng ./build-android.sh
gradle -p sdk/android -PjsbayVersion="$version" \
  -PjsbayBackend=quickjs_ng \
  -PjsbayJniLibs="$PWD/build-android/jniLibs" \
  -PjsbayMavenRepo="$repository" \
  :jsbay:publishReleasePublicationToStagingRepository
```

The `quickjs` engine produces `io.jsbay:jsbay-quickjs:<version>`; `quickjs_ng` produces `io.jsbay:jsbay-quickjs-ng:<version>`. Each package includes the AAR, POM, Gradle module metadata, and an engine marker in the AAR. The marker is checked against the backend recorded by `build-android.sh`, so a package cannot silently claim the other engine's coordinate. The POM declares Kotlin stdlib 1.9.22 for Java-only consumers. The repository generated by this command is a local staging repository.

Add the matching artifact as an implementation dependency in the app's `build.gradle.kts`. Replace `<version>` with a published release version and select one engine per application, since both packages provide the same SDK classes and native library names.

When upgrading from the legacy coordinates, replace `io.jsbay:jsbayquickjs` with `io.jsbay:jsbay-quickjs` or `io.jsbay:jsbayquickjsng` with `io.jsbay:jsbay-quickjs-ng`. Previously published versions remain under their original coordinates. Do not include both names in one dependency graph because their AARs contain the same SDK classes and native library names.

New Gradle publications declare the legacy coordinate as a shared capability, so Gradle consumers fail with a capability conflict when both names enter one dependency graph. Maven POM metadata cannot express capabilities, so Maven and POM-only consumers do not receive this conflict check and must replace the old dependency themselves.

```kotlin
dependencies {
    implementation("io.jsbay:jsbay-quickjs-ng:<version>")
}
```

For downloads from GitHub Packages, add this repository to `dependencyResolutionManagement.repositories` in `settings.gradle.kts`, alongside `google()` and `mavenCentral()`.

```kotlin
maven {
    url = uri("https://maven.pkg.github.com/js-bay/jsbay")
    content { includeGroup("io.jsbay") }
    credentials {
        username = providers.gradleProperty("githubPackagesUser").orElse(providers.environmentVariable("GITHUB_ACTOR")).get()
        password = providers.gradleProperty("githubPackagesToken").orElse(providers.environmentVariable("GITHUB_PACKAGES_TOKEN")).get()
    }
}
```

GitHub Packages requires authentication even for public Maven packages. For a local build, set `githubPackagesUser` and `githubPackagesToken` in your user Gradle properties with a GitHub username and a classic personal access token with `read:packages`. A GitHub Actions workflow with read access to the package can use its `GITHUB_TOKEN` as `GITHUB_PACKAGES_TOKEN`.

For a build without GitHub Packages credentials, download the engine's Maven ZIP from the public GitHub Release, extract it to a directory, and use `maven { url = uri("<extracted-maven-repository>") }` instead. Use the same dependency coordinate with either repository.

The release workflow deploys the checked AAR, POM, Gradle module metadata, and sources jar from the Maven ZIP with `scripts/publish-android-maven.sh` and the repository's `GITHUB_TOKEN`. A retry reuses the version when all four files are identical and stops if the version is incomplete or has different contents. `tests/android-sdk/run-maven-deploy-file-consumer.sh <maven.zip> <version> <backend> <mvn> <gradle> [--run-on-device]` deploys to a local file repository, builds an independent consumer, and optionally runs the installed app on an attached Android device.

## UTF-8 script sources

`evaluate` and `postScript` accept `String` or `ByteArray`. Java callers can use the same overloads. Bytes are passed directly without decoding to a host string. Empty sources are valid; malformed or truncated UTF-8 is rejected. Embedded NUL does not terminate the source. `postScript` copies source bytes before returning, so the caller may reuse the buffer immediately. String and byte sources with identical UTF-8 contents share cache entries when caching is supported.

```kotlin
val source = "40+2".toByteArray(Charsets.UTF_8)
engine.evaluate(source).use { println(it.number()) }
val accepted = engine.postScript(source)
```
