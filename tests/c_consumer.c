/* Thin external consumer of the normal typed public C API. */
#include "jsbay.h"

#include <string.h>

#define TEXT(value) ((jsbay_utf8_t){(const uint8_t *)(value), sizeof(value) - 1})

static int expect_short_options_rejected(jsbay_engine_t instance_id) {
    union {
        jsbay_engine_evaluate_options_t aligned;
        unsigned char bytes[sizeof(jsbay_engine_evaluate_options_t)];
    } short_options;
    unsigned char before[sizeof(short_options.bytes)];
    jsbay_value_t value = 99;
    jsbay_value_t exception = 98;

    memset(short_options.bytes, 0xa5, sizeof(short_options.bytes));
    ((uint32_t *)short_options.bytes)[0] = 0;
    memcpy(before, short_options.bytes, sizeof(before));
    if (jsbay_engine_evaluate(instance_id, TEXT("1"), TEXT("short-options.js"),
                               &short_options.aligned, &value, &exception) != JSBAY_INVALID_ARGUMENT ||
        value != 0 || exception != 0 ||
        memcmp(before, short_options.bytes, sizeof(before)) != 0) return 1;
    return 0;
}

struct oom_ctx {
    jsbay_engine_t instance_id;
    int failed;
};

static jsbay_status_t check_oom_in_turn(jsbay_scope_t scope, void *user_data) {
    struct oom_ctx *ctx = (struct oom_ctx *)user_data;
    jsbay_scope_mark_t mark = 0;
    jsbay_local_t value = 99;
    jsbay_local_t exception = 98;
    size_t held_count = 0;
    int saw_oom = 0;
    jsbay_status_t status;
    char source[] = "6 * 7";

    if (jsbay_scope_mark(scope, &mark) != JSBAY_OK) goto fail;

    held_count = 0;
    saw_oom = 0;
    while (held_count < 128) {
        value = 99;
        status = jsbay_local_new_string(scope, TEXT("allocation-must-fail"), &value);
        if (status == JSBAY_OK && value != 0) {
            ++held_count;
            continue;
        }
        if (status != JSBAY_OUT_OF_MEMORY || value != 0) goto fail;
        saw_oom = 1;
        break;
    }
    if (jsbay_scope_rewind(scope, mark) != JSBAY_OK || !saw_oom) goto fail;

    held_count = 0;
    saw_oom = 0;
    while (held_count < 128) {
        value = 99;
        status = jsbay_local_new_object(scope, &value);
        if (status == JSBAY_OK && value != 0) {
            ++held_count;
            continue;
        }
        if (status != JSBAY_OUT_OF_MEMORY || value != 0) goto fail;
        saw_oom = 1;
        break;
    }
    if (jsbay_scope_rewind(scope, mark) != JSBAY_OK || !saw_oom) goto fail;

    held_count = 0;
    saw_oom = 0;
    while (held_count < 128) {
        value = 99;
        status = jsbay_local_new_array(scope, &value);
        if (status == JSBAY_OK && value != 0) {
            ++held_count;
            continue;
        }
        if (status != JSBAY_OUT_OF_MEMORY || value != 0) goto fail;
        saw_oom = 1;
        break;
    }
    if (jsbay_scope_rewind(scope, mark) != JSBAY_OK || !saw_oom) goto fail;
    if (jsbay_engine_set_memory_limit(ctx->instance_id, 0) != JSBAY_OK) goto fail;
    if (jsbay_local_evaluate(scope, (jsbay_utf8_t){(const uint8_t *)source, sizeof(source) - 1},
                             TEXT("after-constructor-oom.js"), NULL, &value, &exception) != JSBAY_OK ||
        value == 0 || exception != 0) goto fail;
    ctx->failed = 0;
    return JSBAY_OK;
fail:
    ctx->failed = 1;
    return JSBAY_OK;
}

static int expect_constructor_oom_clears_outputs(jsbay_engine_t instance_id) {
    struct oom_ctx ctx = { instance_id, 1 };
    if (jsbay_engine_set_memory_limit(instance_id, 1) != JSBAY_OK) return 0; /* JSC has no public heap cap. */
    if (jsbay_engine_with_turn(instance_id, check_oom_in_turn, &ctx) != JSBAY_OK) return 1;
    return ctx.failed;
}

struct eval_num_ctx {
    double number;
    int ok;
};

static jsbay_status_t eval_answer_in_turn(jsbay_scope_t scope, void *user_data) {
    struct eval_num_ctx *ctx = (struct eval_num_ctx *)user_data;
    jsbay_local_t value = 0, exception = 0;
    if (jsbay_local_evaluate(scope, TEXT("40 + 2"), TEXT("consumer.js"), NULL, &value, &exception) != JSBAY_OK) return JSBAY_OK;
    if (jsbay_local_to_number(scope, value, &ctx->number) == JSBAY_OK) ctx->ok = 1;
    return JSBAY_OK;
}

int main(void) {
    jsbay_engine_t instance_id = JSBAY_ENGINE_INVALID;
    struct eval_num_ctx eval_ctx = { 0, 0 };
    int result = 1;

    if (jsbay_engine_create(NULL, &instance_id) != JSBAY_OK) return result;
    if (expect_short_options_rejected(instance_id) != 0) goto done;
    if (expect_constructor_oom_clears_outputs(instance_id) != 0) goto done;
    if (jsbay_engine_with_turn(instance_id, eval_answer_in_turn, &eval_ctx) != JSBAY_OK ||
        !eval_ctx.ok || eval_ctx.number != 42) goto done;
    result = 0;
done:
    jsbay_engine_destroy(instance_id);
    return result;
}
