# Native asynchronous calls

Include `jsbay_async.h` when a native operation should return a Promise without blocking JavaScript. The engine owner creates the Promise and hands the host a request ID. A completion thread submits copied bytes with that ID; the engine queues settlement on its owner thread. No JavaScript request table or Promise factory needs to be injected.

Use `jsbay_promise_settle` when the result is already an owned JavaScript value on the engine thread. It borrows that value, so the caller must still release its handle. Use `jsbay_async_complete` from a host completion thread; it accepts data rather than value handles. Callback arguments and `this` remain borrowed and must not cross threads.

## Result representation

Pass `JSBAY_OK` to resolve or `JSBAY_EXCEPTION` to reject:

| Payload kind | Resolve | Reject |
| --- | --- | --- |
| `JSBAY_ASYNC_PAYLOAD_UTF8_STRING` | UTF-8 string | Error with the UTF-8 message |
| `JSBAY_ASYNC_PAYLOAD_BYTES` | Copied ArrayBuffer; bytes need not be UTF-8 | Error message; bytes must be UTF-8 |
| `JSBAY_ASYNC_PAYLOAD_JSON` | Parsed JSON value | Parsed JSON value, including primitive reasons |
| `JSBAY_ASYNC_PAYLOAD_UNDEFINED` | Undefined; payload must be empty | Invalid argument |

Malformed JSON rejects with its parse error on the owner thread. JSON is an explicit representation choice, not a requirement for ordinary host values. Owner-thread settlement preserves the original value and normal Promise adoption behavior.

## C example

Save this program as `native-async-example.c`. It queues a completed host result before starting the owner loop. A real host operation can invoke `complete_read` on its completion thread instead; the completion thread needs the request ID and result data.

```c
#include "jsbay_async.h"
#include <stdio.h>
#include <string.h>

#define TEXT(value) ((jsbay_utf8_t){(const uint8_t *)(value), sizeof(value) - 1})
static bool received = false;

static jsbay_status_t finished(jsbay_scope_t scope, void *data, jsbay_local_t receiver,
                               size_t argc, const jsbay_local_t *args,
                               jsbay_local_t *out, jsbay_local_t *exception) {
    jsbay_engine_t engine = *(jsbay_engine_t *)data;
    (void)receiver;
    jsbay_engine_stop_loop(engine);
    if (argc != 1) return JSBAY_INVALID_ARGUMENT;
    uint8_t buf[16] = {0};
    size_t len = 0;
    jsbay_status_t status = jsbay_local_to_utf8_into(scope, args[0], buf, sizeof(buf), &len, exception);
    if (status != JSBAY_OK) return status;
    received = len == 5 && memcmp(buf, "ready", 5) == 0;
    *out = JSBAY_LOCAL_UNDEFINED;
    return JSBAY_OK;
}

struct setup_ctx {
    jsbay_value_t promise;
    int ok;
};

static jsbay_status_t publish_promise(jsbay_scope_t scope, void *user_data) {
    struct setup_ctx *ctx = (struct setup_ctx *)user_data;
    jsbay_local_t global = 0, promise = 0, exc = 0;
    if (jsbay_local_global(scope, &global) != JSBAY_OK ||
        jsbay_local_import(scope, ctx->promise, &promise) != JSBAY_OK ||
        jsbay_local_set(scope, global, TEXT("nativeResult"), promise, &exc) != JSBAY_OK) {
        return JSBAY_OK;
    }
    ctx->ok = 1;
    return JSBAY_OK;
}

static jsbay_status_t complete_read(uint64_t request) {
    return jsbay_async_complete(request, JSBAY_OK,
                                JSBAY_ASYNC_PAYLOAD_UTF8_STRING, TEXT("ready"));
}

int main(void) {
    jsbay_engine_t engine = JSBAY_ENGINE_INVALID;
    uint64_t request = 0;
    jsbay_value_t promise = 0, function = 0, value = 0, exception = 0;
    struct setup_ctx setup = {0, 0};
    int result = 1;
    if (jsbay_engine_create(NULL, &engine) != JSBAY_OK) return result;
    if (jsbay_engine_bind_local(engine, TEXT("finished"), finished, &engine, NULL,
                                &function, &exception) != JSBAY_OK) goto done;
    if (jsbay_promise_create(engine, &request, &promise, &exception) != JSBAY_OK) goto done;
    setup.promise = promise;
    if (jsbay_engine_with_turn(engine, publish_promise, &setup) != JSBAY_OK || !setup.ok) goto done;
    if (jsbay_engine_evaluate(engine, TEXT("nativeResult.then(finished); void 0"),
                              TEXT("app.js"), NULL, &value, &exception) != JSBAY_OK) goto done;
    if (complete_read(request) != JSBAY_OK) goto done;
    if (jsbay_engine_run_loop(engine) != JSBAY_OK || !received) goto done;
    puts("ready");
    result = 0;
done:
    if (value) jsbay_value_release(value);
    if (exception) jsbay_value_release(exception);
    if (function) jsbay_value_release(function);
    if (promise) jsbay_value_release(promise);
    jsbay_engine_destroy(engine);
    return result;
}
```

Build a QuickJS-NG archive from the repository root with `zig build -Dlibrary-only=true -Dbackend=quickjs_ng -Doptimize=ReleaseFast`. On Linux, compile the example with:

```sh
cc -std=c11 -Iinclude native-async-example.c zig-out/lib/libjsbay.a -lm -pthread -o native-async-example
./native-async-example
```

On macOS, add `-framework Foundation -framework JavaScriptCore -lobjc -fsanitize=undefined` to the compiler command. Expected output is `ready`.

## Completion and shutdown

Successful completion means one task was accepted, not that its Promise has already settled. Keep the owner loop running, or attach a platform loop through `jsbay_engine_attach_loop`. The Node.js SDK attaches its loop automatically.

The first accepted completion, owner-thread settlement, or cancellation wins. Creation reserves a pending-call slot. Completion reserves a native-task slot and payload bytes before copying. Each non-script task has a separate 1 MiB payload cap. A larger completion returns `JSBAY_OUT_OF_MEMORY` even with an empty queue and an 8 MiB instance limit. Send a smaller payload or cancel the request. Retrying the same oversized payload will fail again. For transient failures such as a full queue, allocation failure, or another completion reserving capacity, retry while the request and engine remain live. Correct invalid input before retrying. Once a completion or cancellation is accepted, later attempts return `JSBAY_STALE_VALUE`.

If the owner cannot allocate a result or cancellation reason after admission, it rejects with an Error retained when the request was created. This fallback does not require allocating a new reason while handling the failure. Terminal cancellation and destruction can still discard delivery as described below.

`jsbay_async_cancel` queues rejection of one request with an Error. The host still owns its I/O and must stop it or ignore late results. `jsbay_engine_cancel(engine)` cancels the entire engine permanently. Cancellation or destruction can discard accepted tasks before JavaScript runs. After engine cancellation, the host must still call `jsbay_engine_destroy(engine)` to release retained requests and other resources.

QuickJS, QuickJS-NG, and JSC instances use native Promise support. See the [API contract](api-contract.md#native-promise-extension) for ownership and status rules, [testing](testing.md#native-promise-and-nodejs-consumers) for regression commands, and the [Node.js SDK](../sdk/node/README.md) for language-level asynchronous bindings.
