# Host isolation and observability

## Owner and control threads

Create the engine on a dedicated owner thread. Android provides `Engine.createOnBackground`, Harmony uses a Worker, Apple uses a dedicated thread with a `CFRunLoop`, and .NET can use a thread with a `SynchronizationContext`. Synchronous evaluation and value operations block that thread. Long evaluations on the UI thread can freeze the app or trigger an Android ANR.

Keep evaluation, value access and release, memory snapshots, and synchronous GC on the owner thread. Use a separate control thread for interrupts, loop stops, and shutdown controls where supported. C `jsbay_engine_destroy` waits for teardown when called from another thread. Follow each SDK's rules for `close` or `Dispose`.

| Interface | Script and fence submissions |
| --- | --- |
| C | Any thread. `jsbay_engine_post_gc` also accepts cross-thread requests. |
| Apple Swift and Objective-C | Any thread. `postGc` also accepts background requests. |
| Android, .NET, Harmony, Node.js | Owner thread. |

See the [API contract](api-contract.md#queued-submissions-and-shutdown) for admission, completion, and cancellation.

## Limits do not isolate native crashes

Execution and memory limits can report errors while the host stays alive. The engine shares the host's address space. A native abort, segmentation fault, or process-wide out-of-memory kill can terminate the app. A host callback that never returns can block the owner indefinitely.

To contain native crashes, run the engine in a separate process and communicate through IPC. The host supplies the process boundary and handles outstanding requests when the child exits.

On Android, run a dedicated Service with `android:process` and use Binder for IPC. When the Service dies, fail outstanding requests and create a fresh engine session before accepting more work.

macOS hosts can use XPC. iOS apps cannot spawn a general child process, and the iOS SDK provides no equivalent process boundary.

Harmony child-process APIs require a device that supports them. Hosts must feature-detect the start result and retain same-process failure semantics when the platform returns `801` (not supported) or `16010004` (multi-process disabled).

The Android device harness `tests/android-sdk/run-crash-isolation-device.sh` checks recovery from execution limits and wrong-thread calls in the same process.

## Process isolation checks

The Linux harness `tests/process-isolation/run.sh` checks a POSIX parent and child. The Android, Apple, and Harmony experiments use `tests/android-sdk/run-process-isolation-device.sh`, `tests/apple-sdk/run-process-isolation-sim.sh`, and `tests/harmony-sdk/run-process-isolation-device.sh`. Verify the process boundary in the deployed app before relying on it.

1. Check with `nm` that the default `-Dlibrary-only` ReleaseFast build omits `jsbay_test_trigger_native_fault`.
2. Build a test library with `-Dfault-injection=true` to expose the abort, SIGSEGV, and panic probes. Keep this flag out of release builds.
3. Run the probe in a child process. Confirm that the child exits with the expected signal and the parent can start a fresh child that evaluates JavaScript.

## Observability APIs for reporting

| Surface | Purpose |
| --- | --- |
| `jsbay_log_handler_t` on create | Console / engine log lines |
| `jsbay_engine_set_event_handler` | Telemetry: log, interrupt, memory limit, loop failed |
| `jsbay_engine_get_memory_usage` | Allocator snapshot (owner thread) |
| `jsbay_engine_run_gc` | Forced GC (owner thread) |
| `jsbay_engine_post_gc` | Queued GC request (any thread) |

Event handlers must not call engine or Value APIs. They may run on the owner thread or, for `request_interrupt`, on the control thread.

See also [runtime-limits.md](runtime-limits.md) and [api-contract.md](api-contract.md).

## Harmony Worker close ordering

The Worker that calls `Engine.create` owns teardown.

1. Stop accepting new work and stop the loop or let pending timers finish.
2. Close all owned `Value` wrappers, including bindings and retained values.
3. Call `engine.close()` on the owner Worker. It synchronously destroys the engine and detaches the N-API cleanup hook.
4. Notify the main thread after close returns. Only then call `ThreadWorker.terminate()`.

Terminating the Worker as soon as a close message is sent can interrupt cleanup. An abrupt exit relies on the N-API cleanup hook to destroy the engine before invalidating callback data. Late wakeups from an old generation must leave freed loop data untouched.

Harnesses:

- Node (same C++ bridge): `tests/harmony-sdk/crash_isolation_consumer.cjs` via `run-crash-isolation-harmony.sh --node-only`
- Device ArkTS: `CrashIsolation.ets` + `CrashIsolationWorker.ets` (via `HDC` / `HDC_SERIAL`)

## Harmony child-process capability

Harmony exposes ArkTS and native child-process APIs from API level 12. Availability depends on the device and system capabilities. Hosts must handle unsupported startup results and establish the child-process boundary before relying on native-fault isolation.

On a device where the API is supported, a host must:

1. Start a child through the platform child-process API and use its documented IPC mechanism.
2. Give each request a generation and deadline; fail outstanding requests when the child dies or IPC disconnects; construct a new engine generation before retrying.
3. Link `-Dfault-injection=true` only into a test rebuild of the child native library. Publish product cores must keep `nm` free of `jsbay_test_trigger_native_fault`.

Harness coverage:

- `tests/harmony-sdk/hap-crash-isolation/` exercises same-process execution limits and close ordering. Its success marker does not establish a child-process boundary.
- Executing a standalone native binary through a shell does not establish the application's child-process and IPC capabilities; platform security policy may reject it.
- Real child fault, parent survival, IPC failure, and fresh-generation recovery require a supported device and a fault-injection child test build.
