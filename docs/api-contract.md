# Public API contract

This document defines the shared behavior of the public C headers and the Android, Apple, .NET, Harmony, and Node.js bindings. Function declarations are authoritative for names and fields; this document defines ownership, thread affinity, errors, and backend-independent meaning.

## Instances and threads

The host supplies an `int32_t` instance ID, including zero or negative IDs. It must be unique while an engine is alive. Creation returns `false` for any failure and does not classify that failure. The creating thread is the owner. Every engine and value operation, including loop attachment, release, and inspector, runs synchronously on that thread unless this document explicitly says otherwise.

`jsbay_engine_request_interrupt` and `jsbay_engine_stop_loop` are cross-thread and do not wait. `clear_interrupt` remains owner-thread-only. `jsbay_engine_destroy` is a legacy owner-thread convenience; it may defer physical cleanup until a live callback unwinds. Unversioned foreign destroy is unsupported because it cannot guarantee owner-affine finalizers. Cross-thread hosts use destruction protocol version 2: capture the generation, request destruction from any thread, then explicitly drain on the creator after admitted work unwinds. A request closes public admission immediately but never transfers VM ownership to the requester. Reusing an ID never revives a prior value. See [owner destruction](owner-destruction.md) for completion, unavailable-owner behavior, and binding migration boundaries.

Language bindings must provide explicit close or dispose operations (prefer the owner thread). Garbage-collector finalizers must not call engine destroy or value release.

Android exposes protocol-v2 `Engine.requestClose()` and `closeStatus()` on any thread, with creator-only `drainClose()`. `Engine.close()` remains creator-only and is a request plus one drain attempt, not a completion guarantee inside callbacks. Pending invalidates Value admission using the binding's existing stale-value result. The existing opt-in `DedicatedEngineThread.close()` now requests asynchronously and only quits after creator completion; hosts must migrate synchronous-close assumptions under a new major SDK version. An unpumped or exited creator leaves pending, never a foreign-thread fallback. See the executable manual/Looper migration paths in [owner destruction](owner-destruction.md#android-lifecycle-migration).

## Build identity

`jsbay_engine_version` is process-wide and thread-safe; it does not require an instance or the owner thread. Callers set `struct_size` to at least `sizeof(jsbay_engine_version_info_t)`. On success the `version`, `commit`, and `backend` pointers are library-owned NUL-terminated strings that outlive any instance and must not be freed. `commit` may be empty when the build did not record a revision. `backend` is one of `quickjs_ng`, `quickjs`, or `jsc` (pack primary when built with `-Dbackends=`).

Library identity (no instance): `jsbay_library_backend` and `jsbay_library_capabilities` report the pack primary (`-Dbackends=` first entry, or `-Dbackend=`). Use `jsbay_engine_capabilities` to query the backend and capabilities of a live instance. The call is safe from any thread, holds a control-plane lease while reading, and returns false once teardown admission closes. The caller sets `struct_size` to at least 4 bytes. The function writes only the supplied number of bytes up to the known structure size, zero-fills caller-provided extension bytes, and preserves the input size. Capability bits describe public C entry points available for that instance. Packed secondary instances omit the primary-only explicit bytecode, persistent bytecode cache, CDP source debugger, and Safari inspector bits. `jsbay_available_backends` lists every packed engine in the artifact. Create-time select is `jsbay_engine_create_with_options` (not a live hot-switch of an existing instance).

For a pauseable Debugger embed template, host shutdown order, and version pinning when linking `libjsbay.a`, see [embedding.md](embedding.md).

## Status, exceptions, and outputs

Every status-returning operation with `out_value` and `out_exception` follows this matrix.

| Status | `out_value` | `out_exception` |
| --- | --- | --- |
| `JSBAY_OK` | A caller-owned nonzero value | Zero |
| `JSBAY_EXCEPTION` | Zero | A caller-owned nonzero thrown value |
| Any other status | Zero | Zero |

An exception is the original JavaScript value and may not be an `Error`. All outputs are initialized before the call. Bindings must preserve distinct non-OK statuses, especially wrong-thread, stale-value, and unsupported-feature results.

`jsbay_utf8_t` is length-delimited UTF-8 and may contain NUL in content values. `{ NULL, 0 }` is an empty string; a null data pointer with a nonzero length is invalid. Inputs that become names or paths reject embedded NUL. A returned `jsbay_bytes_t` is library-owned and must be freed by `jsbay_free_bytes` **exactly once**; bindings should copy it before exposing it to their language runtime. Calling `jsbay_free_bytes` twice on the same bytes (or freeing bytes the library did not return) is undefined and typically aborts the process (glibc double-free / AddressSanitizer). The API does not scrub the caller's `jsbay_bytes_t` after free.

## Value ownership

`jsbay_value_t` is an opaque, nonzero handle. A successful value-producing operation transfers one caller-owned reference. Each such reference must be released once. `retain` creates another owned reference. Values are scoped to one engine; foreign, released, destroyed, and pre-reuse handles are stale.

Callback `this` and argument values are borrowed for the duration of the callback only. They must not be released, and must not be used after the callback returns, unless first upgraded with `jsbay_value_retain` (or an SDK retain/reference helper): retain duplicates the backend value into a new caller-owned handle that outlives the callback. Releasing a borrowed handle fails without freeing the VM's stack value. A callback returns either one owned result, one owned exception, or neither; the engine consumes the transferred reference.

For C callbacks, `JSBAY_OK` requires an owned result and no exception; `JSBAY_EXCEPTION` requires an owned exception and no result; other statuses require both outputs to be zero. Return JavaScript `undefined` through an explicit value handle, not zero. Invalid output combinations do not transfer ownership: the engine must not guess which handles it can release.

Handle-based SDK callbacks add a scope around this C contract. Borrowed argument wrappers expire at callback exit. Newly created owned values are also closed at scope exit unless explicitly retained for use outside the callback. The SDK retains a separate reference when transferring a return value or exception to the engine, so returning an argument is supported. Keeping a wrapper in an application variable does not extend its lifetime; retain it explicitly to escape the scope.

`jsbay_engine_with_value_scope` groups typed Value calls under one owner-thread native entry and stack anchor. Each call retains its normal handle validation, execution budget, and checkpoint behavior. The scope returns its admission status; the callback records individual operation results through `user_data`. Handle ownership stays unchanged, including references kept after the callback returns. Earlier mutations remain visible when a later operation fails.

The scope callback returns synchronously on the same thread and catches all C++ exceptions before they reach the C boundary. Nested scopes for the same instance share the outer entry. Physical destruction requested during the callback waits until that entry returns. Schedule asynchronous work after returning from the scope.

The Node.js SDK copies supported values between Node.js and the engine. Its JavaScript callers do not own C handles and do not call retain or release. Copies preserve supported property values and binary bytes, but not object identity across runtimes. Its [SDK guide](../sdk/node/README.md) defines supported types, accessor handling, Promise behavior, and closure of pending evaluations.

A successful native binding transfers its `user_data` to the engine until actual instance teardown, after active JavaScript and native callbacks have unwound. Rebinding the same name or collecting the JavaScript function does not run its finalizer early. The finalizer runs once on the owner thread; a failed bind does not transfer ownership or call it. Finalizers may release host resources but must not call engine or value APIs except the data-only destruction protocol request/status/drain controls; reentrant drain returns pending without entering teardown again. Destroy the engine while the language runtime owning those resources is still alive.

## Queued submissions and shutdown

The C ABI `jsbay_engine_post_script` and `jsbay_engine_post_fence` accept a captured instance generation for primary-backend instances and may be called from a producer thread. Packed secondary instances are rejected with `false` and never invoke the completion callback. The language SDK `Engine` submission methods remain owner-thread operations, matching their object and platform-environment contracts. Each binding forwards work to the same core FIFO. Platform loop drivers provide wakeups rather than a second script queue.

The core reserves queue budget before making its retained source and filename copies, which finish before submission returns. A successful admission transfers completion ownership to the core; when the callback is non-NULL, the core invokes it exactly once with completed, exception, or cancelled status. An executed script completes on the engine owner thread after its microtask checkpoint; a successfully evaluated script reports completed without converting or serializing its JavaScript result, while a thrown exception reports exception. If shutdown prevents execution, the script completes as cancelled without entering the VM. Teardown may cancel queued work before execution and invoke its completion on the teardown thread, which can be a non-owner thread calling destroy, so callback code must be safe there and its user data must remain valid until completion. Rejection returns false without invoking completion. A fence completes after preceding work reaches its queue position; scripts that execute have completed their immediate checkpoints, while work cancelled before execution has no checkpoint. Fences do not cover future timers or messages still in another host transport. SDKs must copy borrowed error bytes during completion and contain host callback exceptions. An environment that is already being destroyed cannot receive new language callbacks.

`jsbay_engine_begin_shutdown`, `jsbay_engine_shutdown_status`, and `jsbay_engine_cancel` are generation-scoped, data-only, cross-thread controls. The SDK equivalents are also available to an independent control thread so a busy owner can be interrupted. An old token cannot control a replacement engine that reused its ID. The first positive shutdown grace period installs a monotonic deadline; repeated successful calls cannot extend it.

Beginning shutdown changes open to closing and leaves in-transit submissions admissible. The host stops external producers, finishes terminal-message production, and sends a sealing fence through the same transport as those messages. A successfully admitted sealing fence changes closing to sealed. Fresh submissions and fresh synchronous VM entries are then rejected, while accepted queue turns and their nested calls may finish. Fence completion changes sealed to drained before the deadline, or reports cancellation. Drained describes queue progress; the host must still destroy the engine and confirm its platform Worker or thread has exited.

Executable Value operations on a sealed or drained engine return `JSBAY_INSTANCE_NOT_FOUND`. Retain and release keep their owner-thread lifetime protection and remain available until teardown begins; they do not enter JavaScript or run a checkpoint.

Lifecycle cancellation observed at the core completion point takes precedence over a task's execution result, including an in-flight script interrupted by a shutdown deadline. Ordinary JavaScript throws and recoverable per-entry execution limits remain exceptions. Cancellation is terminal for that generation; clearing a manual interrupt cannot resume it.

`jsbay_engine_set_execution_budget` and its SDK equivalents bound each outer VM entry, including nested callbacks and its checkpoint. Zero disables that budget. The absolute execution-time limit and heap limit retain their existing meanings. A deadline is cooperative and cannot preempt arbitrary native code; hosts retain an independent wakeup timer and platform-exit confirmation.

## Evaluation, values, and modules

Evaluation is synchronous and produces either a live value or an owned thrown value. It is a microtask checkpoint: pending jobs run after the main operation, but a job failure does not replace the main result. If destruction starts during that checkpoint, no saved value is published.

Value property operations follow JavaScript semantics and report JavaScript throws through `out_exception`. `type` is an inspection operation and does not execute user JavaScript. `to_json` produces JSON text, not a generic string conversion: top-level undefined, functions, and symbols are invalid inputs.

`construct`, `has`, `delete`, `keys` and `instance_of` mirror `new`, `in`, sloppy-mode `delete`, `Object.keys` and `instanceof`, and they can run user JavaScript (getters, Proxy traps, `Symbol.hasInstance`). A thrown value comes back through `out_exception`. `has` throws a TypeError for a non-object. `delete` and `keys` convert a primitive with `ToObject` and throw a TypeError for `undefined` and `null`. `delete` reports `false` for a non-configurable property instead of throwing. `keys` returns a new array of own enumerable string keys (Proxy: `ownKeys` order, otherwise integer keys ascending, then creation order), and never runs `Array.prototype` setters. `instance_of` throws a TypeError when the constructor is neither callable nor has `Symbol.hasInstance`. Keys follow the same UTF-8 and no-embedded-NUL rule as `get` and `set`. On QuickJS an internal allocation failure inside these calls may surface as an exception instead of `JSBAY_OUT_OF_MEMORY`.

`EngineConfig.module_loader` belongs to the engine lifetime. The host owns source storage returned by `load` and must keep it valid after the callback returns; loader-owned storage that lasts for the engine lifetime is the safe default. QuickJS uses resolve and load callbacks. On supported Apple platforms, JSC uses a private Objective-C bridge; verify module behavior on the deployment target.

## Timers, cache, and limits

The JavaScript event loop owns its monotonic clock, timers, waiting, and wakeups. Call `jsbay_engine_run_loop` on a dedicated owner thread, or let the SDK connect it to the platform owner thread. Calling it from a synchronous native callback, queued task, or microtask returns `JSBAY_INVALID_ARGUMENT`, so the current JavaScript turn can finish. `jsbay_engine_stop_loop` is thread-safe. When no run is active it applies to the next `jsbay_engine_run_loop`, which consumes it, and attaching a platform loop discards a request made before it. While a platform loop is attached it stops that loop's driving until detach and a later attach. Each queued JavaScript task finishes with a microtask checkpoint; callers do not supply timestamps or compute deadlines.

`jsbay_engine_suspend` / `jsbay_engine_resume` / `jsbay_engine_is_suspended` are thread-safe keep-alive controls. Suspend is orthogonal to attach: it keeps the VM and Host binding, cancels only a pending platform schedule, and blocks new turns until resume. It is not `stop_loop` (exit a blocking run), not `detach_loop` (drop the Host), and not `destroy`. Resume must not drop registered timers or queued tasks; overdue work catches up on real monotonic time after Show.

`jsbay_engine_list` and `jsbay_engine_snapshot` are thread-safe observability pulls. Snapshot `struct_size` must be `sizeof(jsbay_instance_snapshot_t)`. Missing or teardown-pending instances return false from snapshot; list omits teardown-pending ids. Snapshot `flags` bit2 is reserved/unused (teardown is not reported as a flag).

Persistent bytecode cache is optional and only active when both cache directory and version are supplied. Cache read, write, and compile failures fall back to one source execution; a cache failure must not run source twice. A cache hit means executable cached bytes were used, even if that code throws.

Execution and memory limits are controls, not a process sandbox. Per-instance native admission budgets are set with `jsbay_engine_create_with_limits` / `jsbay_engine_set_resource_limits` and inspected with `jsbay_engine_get_resource_usage` and `jsbay_resource_global_usage`; process-wide caps remain shared and nonblocking within an admission class, with a 25% foreground headroom. See [runtime-limits.md](runtime-limits.md), [host-isolation.md](host-isolation.md), and [backend selection](embedding.md#backend-selection).

Owner-thread observability: `jsbay_engine_get_memory_usage`, `jsbay_engine_run_gc`, and `jsbay_engine_set_event_handler` (telemetry kinds for log / interrupt / memory limit / loop failed). The create-time `jsbay_log_handler_t` remains the console sink. Event handlers must not call engine or value APIs.

## Native Promise extension

`include/jsbay_async.h` exposes native Promise creation and settlement. Call `jsbay_promise_create` on the owner thread to obtain an owned Promise value and an opaque request ID. All three output pointers are required. Releasing the public Promise handle does not cancel the request; the engine retains the resolving functions until settlement or destruction. A request reserves one pending-call slot. Primary backend instances use their native Promise implementation; non-primary instances in a packed library return `JSBAY_UNSUPPORTED`.

| Function | Calling thread | Result ownership |
| --- | --- | --- |
| `jsbay_promise_create` | Engine owner | Caller owns the Promise handle; request ID is a data-only token |
| `jsbay_promise_settle` | Engine owner | Settlement value is borrowed and remains caller-owned |
| `jsbay_async_complete` | Any thread | Copies result bytes; success admits one owner-thread task |
| `jsbay_async_cancel` | Any thread | Admits one owner-thread rejection task |

`jsbay_promise_settle` runs on the owner thread and borrows a value from the same instance. It resolves for `JSBAY_OK` and rejects for `JSBAY_EXCEPTION`, retaining the original JavaScript value and normal Promise adoption behavior. The caller still owns its value handle. A value from another instance is invalid and does not consume the request.

`jsbay_async_complete` and `jsbay_async_cancel` may run on any thread. Completion reserves a native-task slot and payload bytes before copying data, then queues settlement to the captured engine generation. A successful return means the task was accepted, not that JavaScript has observed its result. Hosts must attach a platform loop or run the engine's owner loop to deliver it. Failed admission leaves the request available for retry. Once a completion or cancellation is accepted, later attempts return `JSBAY_STALE_VALUE`. Destruction and terminal generation cancellation may discard accepted tasks without entering JavaScript; old request IDs cannot deliver results to a replacement instance.

While another completion is still acquiring admission, competing calls return retryable `JSBAY_OUT_OF_MEMORY`, as with other unavailable admission resources. They return `JSBAY_STALE_VALUE` only after acceptance or terminal cancellation. A value from another instance is rejected before claiming the request. Result construction can fail after queue acceptance; each request retains an Error at creation so that failure can reject without allocating a replacement reason. Owned exceptions from failed result or cancellation construction are released on the owner thread.

String completion requires UTF-8 and resolves to a string. Byte completion resolves to an ArrayBuffer and accepts arbitrary bytes. For rejection, either kind requires UTF-8 and creates an Error with that message. JSON explicitly parses a UTF-8 payload for either outcome, preserving arbitrary rejection values; malformed JSON rejects with the parse error. Undefined requires an empty payload and is valid only for successful completion. Cancellation queues rejection with an Error and follows the same admission and duplicate rules. It does not stop external host work; the host remains responsible for its own operation's cancellation and resources.

Terminal generation cancellation prevents JavaScript delivery but does not run JavaScript-value cleanup on the cancelling thread. Requests with no queued delivery retain their bounded pending-call reservations until engine destruction. The host must destroy a cancelled engine to finish releasing its retained requests and other engine resources.

For a runnable C example and payload selection, see [native asynchronous calls](native-async.md). These C functions are available to embedders; the existing Android, Apple, .NET, and Harmony wrappers do not gain new language-level methods merely by including the header. The Node.js SDK exposes asynchronous host calls through `bindAsync`.

## Synchronous native extension

`jsbay_engine_bind_sync` and `jsbay_sync_complete` are optional. Only completion is cross-thread; it requires a payload kind and copied bytes (`UTF8_STRING` / `BYTES` primary, `JSON` explicit opt-in) rather than a live JavaScript value. Its timeout, cancellation, and queue requirements are specified in [native-sync.md](native-sync.md).
