/* External smoke for the documented typed expert bytecode interface. */
#include "jsbay.h"
#include "jsbay_bytecode.h"

#define TEXT(value) ((jsbay_utf8_t){(const uint8_t *)(value), sizeof(value) - 1})

struct read_num_ctx {
    jsbay_value_t value;
    double number;
    int ok;
};

static jsbay_status_t read_num_in_turn(jsbay_scope_t scope, void *user_data) {
    struct read_num_ctx *ctx = (struct read_num_ctx *)user_data;
    jsbay_local_t local_val = 0;
    if (jsbay_local_import(scope, ctx->value, &local_val) != JSBAY_OK) return JSBAY_OK;
    if (jsbay_local_to_number(scope, local_val, &ctx->number) == JSBAY_OK) ctx->ok = 1;
    return JSBAY_OK;
}

int main(void) {
    jsbay_engine_t instance_id = JSBAY_ENGINE_INVALID;
    jsbay_bytes_t bytecode = {NULL, 0};
    jsbay_value_t value = 0;
    jsbay_value_t exception = 0;
    struct read_num_ctx num_ctx = {0, 0, 0};
    int status = 1;

    if (jsbay_engine_create(NULL, &instance_id) != JSBAY_OK) return status;
    int compile = jsbay_engine_compile_bytecode(instance_id, TEXT("40 + 2"), TEXT("bytecode-consumer.js"),
                                                  &bytecode, &exception);
    if (compile == JSBAY_UNSUPPORTED) {
        status = bytecode.data == NULL && exception == 0 ? 0 : status;
        goto done;
    }
    if (compile != JSBAY_OK || bytecode.data == NULL || exception != 0) goto done;
    if (jsbay_engine_run_bytecode(instance_id, bytecode.data, bytecode.len, &value, &exception) != JSBAY_OK ||
        value == 0 || exception != 0) goto done;
    num_ctx.value = value;
    if (jsbay_engine_with_turn(instance_id, read_num_in_turn, &num_ctx) != JSBAY_OK ||
        !num_ctx.ok || num_ctx.number != 42) goto done;
    status = 0;
done:
    jsbay_free_bytes(bytecode);
    if (value) jsbay_value_release(value);
    if (exception) jsbay_value_release(exception);
    jsbay_engine_destroy(instance_id);
    return status;
}
