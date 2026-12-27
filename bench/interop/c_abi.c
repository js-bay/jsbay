#include "jsbay.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define WARMUP 100u
#define ITERATIONS 1000u
#define PAYLOAD_BYTES 4096u
#define TEXT(value) ((jsbay_utf8_t){(const uint8_t *)(value), sizeof(value) - 1u})

static uint64_t now_ns(void) {
    struct timespec value;
    if (clock_gettime(CLOCK_MONOTONIC, &value) != 0)
        return 0;
    return (uint64_t)value.tv_sec * UINT64_C(1000000000) + (uint64_t)value.tv_nsec;
}

static int release_value(jsbay_value_t value) {
    return value != 0 && jsbay_value_release(value) != JSBAY_OK;
}

static jsbay_status_t add_one(jsbay_scope_t scope, void *user_data, jsbay_local_t self, size_t argc,
                              const jsbay_local_t *args, jsbay_local_t *out_value,
                              jsbay_local_t *out_exception) {
    (void)scope;
    (void)user_data;
    (void)self;
    (void)argc;
    (void)args;
    *out_exception = JSBAY_LOCAL_EMPTY;
    *out_value = JSBAY_LOCAL_I32(42);
    return JSBAY_OK;
}

struct eval_number_ctx {
    const char *source;
    int failed;
};

static jsbay_status_t eval_number_turn(jsbay_scope_t scope, void *user_data) {
    struct eval_number_ctx *ctx = user_data;
    jsbay_local_t value = JSBAY_LOCAL_EMPTY, exception = JSBAY_LOCAL_EMPTY;
    double number = 0;
    const jsbay_status_t status =
        jsbay_local_evaluate(scope, (jsbay_utf8_t){(const uint8_t *)ctx->source, strlen(ctx->source)},
                             TEXT("interop.js"), NULL, &value, &exception);
    ctx->failed = status != JSBAY_OK || jsbay_local_to_number(scope, value, &number) != JSBAY_OK || number != 42;
    return JSBAY_OK;
}

static int eval_number(jsbay_engine_t id, const char *source) {
    struct eval_number_ctx ctx = {source, 1};
    if (jsbay_engine_with_turn(id, eval_number_turn, &ctx) != JSBAY_OK)
        return 1;
    return ctx.failed;
}

static jsbay_status_t text_json_turn(jsbay_scope_t scope, void *user_data) {
    int *failed = user_data;
    jsbay_local_t value = JSBAY_LOCAL_EMPTY, exception = JSBAY_LOCAL_EMPTY;
    uint8_t buf[128];
    size_t len = 0;
    const char expected[] = "{\"text\":\"public interop\",\"count\":42}";
    *failed =
        jsbay_local_evaluate(scope, TEXT("({text:'public interop', count:42})"),
                             TEXT("text-json.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_to_json_into(scope, value, buf, sizeof(buf), &len, &exception) != JSBAY_OK ||
        len != sizeof(expected) - 1u ||
        memcmp(buf, expected, sizeof(expected) - 1u) != 0;
    return JSBAY_OK;
}

static int text_json(jsbay_engine_t id) {
    int failed = 1;
    if (jsbay_engine_with_turn(id, text_json_turn, &failed) != JSBAY_OK)
        return 1;
    return failed;
}

struct buffer_copy_ctx {
    const uint8_t *input;
    int failed;
};

static jsbay_status_t buffer_copy_turn(jsbay_scope_t scope, void *user_data) {
    struct buffer_copy_ctx *ctx = user_data;
    jsbay_local_t value = JSBAY_LOCAL_EMPTY, exception = JSBAY_LOCAL_EMPTY;
    uint8_t out[PAYLOAD_BYTES];
    size_t out_len = 0;
    ctx->failed =
        jsbay_local_new_array_buffer(scope, ctx->input, PAYLOAD_BYTES, &value) != JSBAY_OK ||
        jsbay_local_copy_buffer_into(scope, value, out, sizeof(out), &out_len, &exception) != JSBAY_OK ||
        out_len != PAYLOAD_BYTES || memcmp(out, ctx->input, PAYLOAD_BYTES) != 0;
    return JSBAY_OK;
}

static int buffer_copy(jsbay_engine_t id, const uint8_t *input) {
    struct buffer_copy_ctx ctx = {input, 1};
    if (jsbay_engine_with_turn(id, buffer_copy_turn, &ctx) != JSBAY_OK)
        return 1;
    return ctx.failed;
}

static uint64_t measure_eval(jsbay_engine_t id) {
    for (unsigned i = 0; i < WARMUP; ++i)
        if (eval_number(id, "var n=0; for(var i=0;i<64;i++)n+=i; 42") != 0)
            return 0;
    uint64_t start = now_ns();
    for (unsigned i = 0; i < ITERATIONS; ++i)
        if (eval_number(id, "var n=0; for(var i=0;i<64;i++)n+=i; 42") != 0)
            return 0;
    return now_ns() - start;
}

static uint64_t measure_callback(jsbay_engine_t id) {
    for (unsigned i = 0; i < WARMUP; ++i)
        if (eval_number(id, "benchCallback()") != 0)
            return 0;
    uint64_t start = now_ns();
    for (unsigned i = 0; i < ITERATIONS; ++i)
        if (eval_number(id, "benchCallback()") != 0)
            return 0;
    return now_ns() - start;
}

static uint64_t measure_text_json(jsbay_engine_t id) {
    for (unsigned i = 0; i < WARMUP; ++i)
        if (text_json(id) != 0)
            return 0;
    uint64_t start = now_ns();
    for (unsigned i = 0; i < ITERATIONS; ++i)
        if (text_json(id) != 0)
            return 0;
    return now_ns() - start;
}

static uint64_t measure_buffer(jsbay_engine_t id) {
    uint8_t input[PAYLOAD_BYTES];
    memset(input, 7, sizeof(input));
    for (unsigned i = 0; i < WARMUP; ++i)
        if (buffer_copy(id, input) != 0)
            return 0;
    uint64_t start = now_ns();
    for (unsigned i = 0; i < ITERATIONS; ++i)
        if (buffer_copy(id, input) != 0)
            return 0;
    return now_ns() - start;
}

static uint64_t measure_lifecycle(void) {
    for (unsigned i = 0; i < WARMUP; ++i) {
        jsbay_engine_t id = JSBAY_ENGINE_INVALID;
        if (jsbay_engine_create(NULL, &id) != JSBAY_OK || eval_number(id, "42") != 0)
            return 0;
        jsbay_engine_destroy(id);
    }
    uint64_t start = now_ns();
    for (unsigned i = 0; i < 100; ++i) {
        jsbay_engine_t id = JSBAY_ENGINE_INVALID;
        if (jsbay_engine_create(NULL, &id) != JSBAY_OK || eval_number(id, "42") != 0)
            return 0;
        jsbay_engine_destroy(id);
    }
    return now_ns() - start;
}

int main(void) {
    jsbay_engine_t id = JSBAY_ENGINE_INVALID;
    jsbay_value_t function = 0, exception = 0;
    if (jsbay_engine_create(NULL, &id) != JSBAY_OK ||
        jsbay_engine_bind_local(id, TEXT("benchCallback"), add_one, NULL, NULL, &function, &exception) !=
            JSBAY_OK ||
        release_value(function))
        return 2;
    const uint64_t eval = measure_eval(id);
    const uint64_t callback = measure_callback(id);
    const uint64_t text_json = measure_text_json(id);
    const uint64_t buffer = measure_buffer(id);
    jsbay_engine_destroy(id);
    const uint64_t lifecycle = measure_lifecycle();
    if (!eval || !callback || !text_json || !buffer || !lifecycle) {
        fprintf(stderr,
                "benchmark operation failed: eval=%llu callback=%llu text_json=%llu buffer=%llu "
                "lifecycle=%llu\\n",
                (unsigned long long)eval, (unsigned long long)callback,
                (unsigned long long)text_json, (unsigned long long)buffer,
                (unsigned long long)lifecycle);
        return 2;
    }
    printf("%llu %llu %llu %llu %llu\n", (unsigned long long)eval, (unsigned long long)callback,
           (unsigned long long)text_json, (unsigned long long)buffer,
           (unsigned long long)lifecycle);
    return 0;
}
