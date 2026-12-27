/* Native Promise settlement through the installed public C interface. */
#include "jsbay_async.h"

#define TEXT(value) ((jsbay_utf8_t){(const uint8_t *)(value), sizeof(value) - 1})

struct promise_turn_ctx {
    jsbay_value_t promise;
    jsbay_value_t number;
    double observed;
    int stage;
    int ok;
};

static jsbay_status_t promise_turn(jsbay_scope_t scope, void *user_data) {
    struct promise_turn_ctx *ctx = (struct promise_turn_ctx *)user_data;
    jsbay_local_t global = 0, local_promise = 0, exc = 0, out = 0;
    if (ctx->stage == 0) {
        if (jsbay_local_global(scope, &global) != JSBAY_OK ||
            jsbay_local_import(scope, ctx->promise, &local_promise) != JSBAY_OK ||
            jsbay_local_set(scope, global, TEXT("nativePromise"), local_promise, &exc) != JSBAY_OK ||
            jsbay_local_retain(scope, JSBAY_LOCAL_I32(42), &ctx->number) != JSBAY_OK)
            return JSBAY_OK;
        ctx->ok = 1;
        return JSBAY_OK;
    }
    if (jsbay_local_evaluate(scope, TEXT("observed"), TEXT("promise.js"), NULL, &out, &exc) == JSBAY_OK &&
        jsbay_local_to_number(scope, out, &ctx->observed) == JSBAY_OK)
        ctx->ok = 1;
    return JSBAY_OK;
}

int main(void) {
    jsbay_engine_t instance_id = JSBAY_ENGINE_INVALID;
    uint64_t request = 0;
    jsbay_value_t promise = 0, exception = 0, result = 0, number = 0;
    struct promise_turn_ctx ctx = {0, 0, 0, 0, 0};
    int status = 1;
    if (jsbay_engine_create(NULL, &instance_id) != JSBAY_OK)
        return status;
    if (jsbay_promise_create(instance_id, &request, &promise, &exception) != JSBAY_OK ||
        request == 0 || promise == 0 || exception != 0)
        goto done;
    ctx.promise = promise;
    ctx.stage = 0;
    if (jsbay_engine_with_turn(instance_id, promise_turn, &ctx) != JSBAY_OK || !ctx.ok)
        goto done;
    number = ctx.number;
    if (jsbay_engine_evaluate(instance_id,
                              TEXT("globalThis.observed = 0; nativePromise.then(value => { "
                                   "observed = value; }); void 0"),
                              TEXT("promise.js"), NULL, &result, &exception) != JSBAY_OK)
        goto done;
    jsbay_value_release(result);
    result = 0;
    if (jsbay_promise_settle(request, JSBAY_OK, number) != JSBAY_OK)
        goto done;
    if (jsbay_promise_settle(request, JSBAY_OK, number) != JSBAY_STALE_VALUE)
        goto done;
    ctx.stage = 1;
    ctx.ok = 0;
    if (jsbay_engine_with_turn(instance_id, promise_turn, &ctx) != JSBAY_OK ||
        !ctx.ok || ctx.observed != 42)
        goto done;
    status = 0;
done:
    if (number)
        jsbay_value_release(number);
    if (result)
        jsbay_value_release(result);
    if (exception)
        jsbay_value_release(exception);
    if (promise)
        jsbay_value_release(promise);
    jsbay_engine_destroy(instance_id);
    return status;
}
