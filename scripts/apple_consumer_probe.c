#include "jsbay.h"

#include <string.h>

typedef struct {
    jsbay_value_t value;
    double answer;
    int ok;
} jsbay_probe_read_ctx_t;

static jsbay_status_t jsbay_probe_read_number(jsbay_scope_t scope, void *user_data) {
    jsbay_probe_read_ctx_t *ctx = (jsbay_probe_read_ctx_t *)user_data;
    jsbay_local_t local = 0;
    if (jsbay_local_import(scope, ctx->value, &local) != JSBAY_OK) return JSBAY_OK;
    if (jsbay_local_to_number(scope, local, &ctx->answer) == JSBAY_OK) ctx->ok = 1;
    return JSBAY_OK;
}

int jsbay_apple_consumer_probe(void) {
    jsbay_engine_t instance_id = JSBAY_ENGINE_INVALID;
    jsbay_value_t error = 0;
    jsbay_value_t result = 0;
    const char source[] = "40 + 2";
    const char filename[] = "apple-consumer-probe.js";
    jsbay_probe_read_ctx_t read_ctx = {0, 0.0, 0};
    int status = 0;

    if (jsbay_engine_create(NULL, &instance_id) != JSBAY_OK) return 10;
    if (jsbay_engine_evaluate(instance_id,
            (jsbay_utf8_t){(const uint8_t *)source, sizeof(source) - 1},
            (jsbay_utf8_t){(const uint8_t *)filename, sizeof(filename) - 1},
            NULL, &result, &error) != JSBAY_OK || error || !result) {
        status = 11;
    } else {
        read_ctx.value = result;
        if (jsbay_engine_with_turn(instance_id, jsbay_probe_read_number, &read_ctx) != JSBAY_OK ||
            !read_ctx.ok || read_ctx.answer != 42.0) {
            status = 11;
        }
    }
    if (result) jsbay_value_release(result);
    if (error) jsbay_value_release(error);
    jsbay_engine_destroy(instance_id);
    return status;
}

#ifndef JSBAY_APPLE_CONSUMER_NO_MAIN
int main(void) {
    return jsbay_apple_consumer_probe();
}
#endif
