# Synchronous native calls

Include `jsbay_sync.h` and register the operation with `jsbay_engine_bind_sync(engine, ...)`. The JavaScript owner waits for completion without pumping either event loop.

The `jsbay_native_sync_start_t` callback receives the opaque `jsbay_engine_t engine`, a `uint64_t` request ID, and borrowed `jsbay_value_t` handles for `this_value` and `args`. Inspect the values only during the callback. Copy the input data, schedule independent work, and return immediately.

Pass the request ID and copied input to the completion thread. Its only engine API is `jsbay_sync_complete(request_id, outcome, kind, data)`. It must finish without waiting for the blocked owner queue. The library copies the result bytes once before returning. The owner creates the JavaScript result. QuickJS backends can adopt a successful byte payload directly into an ArrayBuffer.

The library copies completion bytes once into the request. Value creation remains on the owner thread. For `BYTES` + `OK`, QuickJS backends adopt that buffer into an ArrayBuffer (no second copy). `UTF8_STRING` builds a JS string without `JSON.parse`. `JSON` is an explicit opt-in that still parses on the owner.

| Kind | `JSBAY_OK` | `JSBAY_EXCEPTION` |
| --- | --- | --- |
| `JSBAY_SYNC_PAYLOAD_UTF8_STRING` (primary) | string (no parse) | UTF-8 message Error value |
| `JSBAY_SYNC_PAYLOAD_BYTES` (primary) | ArrayBuffer (opaque octets; may adopt) | Octets treated as UTF-8 error message via `new_error` |
| `JSBAY_SYNC_PAYLOAD_JSON` (explicit opt-in) | Parse JSON → return value | Parse JSON → throw value (invalid JSON → exception) |

There is no JSON-only completion entry point. Completers must pass a kind. Prefer calling `jsbay_sync_complete` from native/NDK workers; do not route hot-path payloads through JNI JSON helpers.

A registered timeout must be nonzero and finite. The execution deadline can shorten an active request. Interrupt, timeout, destruction, duplicate completion, and unknown completion end the request; a later completion returns `JSBAY_STALE_VALUE`. An invalid outcome, kind, or invalid UTF-8 (when required) returns `JSBAY_INVALID_ARGUMENT`. `BYTES` + `OK` does not require UTF-8. An out-of-memory completion can be retried while the request remains active.

Waiting does not pump JavaScript or a nested host event loop, and cancelling a wait does not cancel the host operation. The host owns cancellation of that operation and must safely ignore its late completion. This extension is unsuitable for APIs whose completion is scheduled on the same blocked owner queue.
