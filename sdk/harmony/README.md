# JS Bay Harmony SDK

Create each `Engine` on one ArkTS Worker and call all its `Engine` and `Value` methods there. The Worker example under `examples/` is the recommended production pattern; do not run JavaScript on the UI ability thread. Use `getMemoryUsage()` for a memory snapshot and `runGc()` to request garbage collection, both on the owner Worker.

When consuming the packaged bytecode HAR, set `app.products[].runtimeOS` to `HarmonyOS` and enable `app.buildModeSet[].buildOption.strictMode.useNormalizedOHMUrl` in the consumer app's `build-profile.json5`. Hvigor requires normalized OHM URLs for projects that depend on a bytecode HAR; see [Huawei's HAR build guidance](https://developer.huawei.com/consumer/en/doc/harmonyos-guides/ide-hvigor-build-har/). The fixture at `tests/harmony-sdk/fixture/build-profile.json5` shows the required settings.

Close owned values explicitly. Callback values are borrowed and remain valid only for the callback; call `retain()` inside the callback before it returns to keep a value afterward. Create engines with `Engine.create()` (optionally passing `ResourceLimits`); the `Engine` and `Value` constructors are private. For batched local operations and zero-boxing host callbacks, use `engine.withTurn(scope => ...)`, `engine.createKey(name)`, `engine.releaseKey(key)`, and `engine.bindLocal(name, callback)` with the `TurnScope` interface.

## Install from OHPM

Choose one engine package in the consuming module directory. The packages contain different engines but expose the same API and native library name; use one per app. Set `version` to the published OHPM version.

```sh
ohpm install @jsbay/quickjs@"$version"
# or
ohpm install @jsbay/quickjs_ng@"$version"
```

The published HAR targets `arm64-v8a`.

In the app-level `build-profile.json5`, merge the following into the existing product and each build mode, including release:

```json5
{
  "app": {
    "products": [{ "name": "default", "runtimeOS": "HarmonyOS" }],
    "buildModeSet": [{
      "name": "debug",
      "buildOption": { "strictMode": { "useNormalizedOHMUrl": true } }
    }]
  }
}
```

Create `entry/src/main/ets/workers/JsBayWorker.ets`, replacing the import with the package you installed:

```ts
import { MessageEvents, ThreadWorkerGlobalScope, worker } from '@kit.ArkTS';
import { Engine, JsException } from '@jsbay/quickjs';

const port: ThreadWorkerGlobalScope = worker.workerPort;
port.onmessage = (message: MessageEvents): void => {
  if (message.data !== 'start') return;
  const engine = Engine.create();
  let response: number | string;
  try {
    const result = engine.evaluate('40 + 2', 'example.js');
    try {
      response = result.toNumber();
    } finally {
      result.close();
    }
  } catch (cause) {
    if (cause instanceof JsException) {
      response = cause.detailsAndClose().message;
    } else {
      response = cause instanceof Error ? cause.message : String(cause);
    }
  } finally {
    engine.close();
  }
  port.postMessage(response);
};
```

Start the Worker from the entry module. After closing the engine, the Worker sends a number on success or a copied error message on failure. The main thread terminates the Worker after either reply or a Worker error.

```ts
import { ErrorEvent, MessageEvents, worker } from '@kit.ArkTS';

const jsWorker = new worker.ThreadWorker('entry/ets/workers/JsBayWorker.ets');
jsWorker.onmessage = (message: MessageEvents): void => {
  if (typeof message.data === 'number') {
    console.info(`Result: ${message.data}`);
  } else {
    console.error(`Evaluation failed: ${message.data}`);
  }
  jsWorker.terminate();
};
jsWorker.onerror = (error: ErrorEvent): void => {
  console.error(error.message);
  jsWorker.terminate();
};
jsWorker.onmessageerror = (_message: MessageEvents): void => {
  console.error('Could not read the Worker response');
  jsWorker.terminate();
};
jsWorker.postMessage('start');
```

For a complete application fixture, see `tests/harmony-sdk/prepare-ohpm-consumer.mjs`.

## Owner Worker and multi-instance hosts

Pin each `Engine` to one dedicated ArkTS Worker for its whole lifetime. The native bridge records the creating thread id and raises `JsBayStatus.WrongThread` if Engine or Value APIs run elsewhere. Do not send `Engine`, `Value`, or their N-API wrappers to another Worker, and do not create many engines on the UI/main thread of a Worker that also renders.

## CDP debugging

Call `engine.inspectorStart(0)` from the Engine owner Worker to start the bundled CDP HTTP/WebSocket listener and receive its selected port. Call `engine.inspectorStop()` from that Worker before `close()`. QuickJS-family builds expose Chrome DevTools breakpoints, stepping, and paused-frame evaluation; OpenHarmony JSVM builds (`-Dbackend=jsvm`, linked against system `libjsvm.so` via `JSBAY_WITH_JSVM` or `OH_JSVM_` symbol detection) expose `Runtime` inspection and GC without source-level debugging.

The host application's `module.json5` must request `ohos.permission.INTERNET` to bind the listener. Expose the returned app-local port with `hdc fport tcp:<forwarded-port> tcp:<app-port>`, then run `node tests/inspector/e2e.cjs --host 127.0.0.1 --port <forwarded-port> --debugger-flow` on the development host. The owner Worker must continue processing debugger control work while execution is paused. Do not use a paused debugger command to run ordinary application tasks.

Prepare a device test app with `node tests/harmony-sdk/prepare-inspector-hap.cjs <new-directory> [HAR]`. It creates a HAP project with the public SDK dependency, network permission, owner Worker, and a Stop button that closes the Engine before terminating the Worker. Configure signing locally, install dependencies in its `entry` directory with `ohpm install`, then build with `hvigorw --mode module -p module=entry@default assembleHap`. Install and launch the app, read the selected port from the `JsBayCDP` log tag, and forward that port before running the protocol test. Remove the forwarding rule after testing.

For host-side protocol checks, build the N-API consumer with `tests/harmony-sdk/run_native_consumer.sh`, then run `JSBAY_HARMONY_NODE=<addon> node tests/harmony-sdk/inspector_consumer.cjs`. This exercises the same native bridge and core from a Worker; device verification also requires the Harmony SDK and its debugging transport.

The C ABI `jsbay_engine_request_interrupt(engine)` may run on an independent native thread. The ArkTS `requestInterrupt()` instance method still needs a wrapper available in the current Worker; it cannot interrupt a synchronous evaluation that is blocking that same Worker.

`Value.string()` decodes the engine's UTF-8 bytes with ArkTS `util.TextDecoder` and preserves embedded NUL and Unicode. JavaScript throws remain `JsException` with their original `value`. Use `details()` to copy message, stack text, and available source location without closing the value. `detailsAndClose()` returns the snapshot and consumes the value; `describeDetailedAndClose()` returns both message and stack, adding the message before the stack unless its first line already contains the message. It returns the message when the stack is empty and the stack when the message is empty. The snapshot is plain data and remains usable after the value is closed. Location fields use `fileName`/`sourceURL`, `lineNumber`/`line`, and `columnNumber`/`column`; locations are not guessed by parsing stack text. A JavaScript getter that throws while reading metadata leaves that field empty. `describeAndClose()` remains the short display-text operation. Owner-thread, borrowed, and stale-value failures remain visible. `JsBayStatusError.status` and `.code` identify C ABI failures; its constructor accepts `(status, code?)`, and `JsException` accepts an owned `Value`.

`bindSync` passes an opaque lossless `bigint` request ID, borrowed callback values, and a finite timeout. Forward the ID to independent native work and complete it with `jsbay_sync_complete`; do not schedule completion on the blocked owner Worker. `Engine.completeSyncString` / `completeSyncBytes` / `rejectSync` are the data-only ArkTS entries for another Worker's own N-API environment. `completeSyncBytes` takes `ArrayBuffer` / TypedArray / DataView (opaque octets; no UTF-8 check). Keep the ID as `bigint`; converting it to `number` may lose precision. Use `setAdmissionClass(1)` for background admission and `setAdmissionClass(0)` for foreground admission.

## Shutdown, execution budgets, and value diagnostics

`postScript(source, filename, callback?)` copies a script into the core owner-thread FIFO. `postFence(callback, sealShutdown?)` completes after preceding submissions and their immediate microtask checkpoints; it does not wait for future timers or another host transport. Accepted submissions report completed, exception, or cancelled exactly once while the environment remains alive. A rejected submission returns `false` without calling its callback; the host must propagate that rejection when reporting delivery or shutdown success. Synchronous `evaluate` remains available.

Start graceful shutdown with `Engine.beginShutdown(engine.id, 5000n)` for a five-second grace period. The first positive grace period establishes a monotonic deadline that repeated calls cannot extend. Stop external producers, let in-transit host messages reach the owner, then post a sealing fence through the same transport. Successful fence admission seals new submissions and fresh synchronous VM entries while accepted work finishes. `Engine.shutdownStatus(engine.id)` reports open, closing, sealed, drained, or cancelled. Drained confirms this queue's progress; the platform adapter must still terminate its Worker and confirm exit. Keep an independent host timer for a blocked Worker or a producer that never resolves.

Send `engine.id` as a `bigint` to a separate control Worker. There, call `Engine.cancel(id)` with the received handle. Keep the engine wrapper on its owner Worker. Cancellation is terminal. `clearInterrupt()` cannot resume the engine. Close the engine on its owner Worker before terminating it.

`setExecutionBudget(milliseconds)` sets a deadline for each outer VM entry. `0n` disables it. The budget covers evaluation, timer callbacks, Promise draining, executable Value operations such as `call`, getters, and `toJson`, and synchronous bridge waits through the earlier of the active budget and a manual execution limit. Nested JavaScript entries retain the outer deadline. It cannot preempt arbitrary native code that has not returned to an engine interrupt or synchronous-wait boundary.

`getValueUsage()` reports owned wrapper diagnostics. `live` is the number of owned values that still have a Harmony wrapper. When a wrapper is garbage-collected without `close()`, `abandoned` increases but its core handle remains until engine shutdown; GC does not release it into the VM. `peak` is the largest observed `live` count for this engine generation. Close owned values explicitly and use the counters to find values that escaped that discipline. Borrowed callback values are not included.

A Harmony Worker is a thread boundary inside the host process. It does not isolate native faults: an abort or memory-safety failure in the bridge or JavaScript backend can still terminate the host process.

The SDK automatically connects the JavaScript event loop to its owner Worker through N-API TSFN and one platform timer. The event loop owns its clock, deadlines, and wakeups. `runLoop()` runs a blocking loop until `stopLoop()`; ordinary Worker integration needs no manual progress calls. `close()` cancels scheduled work before releasing the native engine, and environment cleanup detaches before disposing callback data.

Run `make check CHECKS=native-format,harmony-style` through pawl, or `make format PLATFORMS=harmony` to format native and ArkTS sources. `bash scripts/quality/harmony-style.sh check` or `fix` checks or formats all hand-written ArkTS/TypeScript declarations, examples, and test consumers with Huawei Code Linter **1.0.0**. Set `CODELINTER` to its executable and `HARMONY_ETS_SDK` to the SDK API **12**, version **5.0.0.71**, `ets` directory, or set `HARMONY_SDK_HOME` to an installation containing both. The sh script uses the official ETS parser and fixers in a temporary project; it fails on reported or suppressed diagnostics. `BuildProfile.ets` is generated by Hvigor and is excluded. Native formatting uses `bash scripts/quality/native-style.sh check|fix`.

`tests/harmony-sdk/build_har.sh` compiles the conformance cases, recursive callback case, and Worker example with the selected SDK’s real ArkTS checker, then packages a HAR without those fixtures. The default fixture targets API 20 and retains API 12 compatibility. To test the actual SDK 12 toolchain, set `HARMONY_TARGET_SDK_VERSION='5.0.0(12)'`; this creates a temporary project without changing the default target. Both builds require a matching OpenHarmony `JSBAY_LIBRARY`, `DEVECO_SDK_HOME`, `HVIGORW`, and `OHPM`. Node host tests exercise the same native bridge and ArkTS facade behavior; they do not prove that a device Worker loads the HAR.

Before shipping Harmony SDK changes, run `make harmony-har-local OUT="$outputDir"` on a machine with the matching SDK 12, Hvigor, OHPM, Node modules, and Zig toolchain configured. This builds fresh `quickjs_ng` and `quickjs` OpenHarmony cores, compiles the ArkTS fixtures with target SDK `5.0.0(12)`, cleans and rebuilds each production HAR, and validates the staged package. Set `outputDir` to the output directory. It must be empty and outside the checkout; it contains per-backend logs and staged archives. The command stops on the first backend failure and rejects missing or empty HAR output.

## UTF-8 script sources

`evaluate` and `postScript` accept `string` or `BinarySource` (`ArrayBuffer`, TypedArray, or `DataView`). Only the selected view window is used. Bytes are passed directly without decoding to a host string. Empty sources are valid; malformed or truncated UTF-8 is rejected. Embedded NUL does not terminate the source. `postScript` copies source bytes before returning, so the caller may reuse the buffer immediately. String and byte sources with identical UTF-8 contents share cache entries when caching is supported.

```ts
const source = new Uint8Array([52, 48, 43, 50]);
const value = engine.evaluate(source, 'bytes.js');
value.close();
const accepted = engine.postScript(source, 'posted.js');
```
