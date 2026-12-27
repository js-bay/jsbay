/* Independent C11 consumer of scoped locals, keys, and local callbacks via public jsbay.h only. */
#include "jsbay.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expr); return 1; } } while (0)
#define TEXT(text) ((jsbay_utf8_t){(const uint8_t *)(text), sizeof(text) - 1})

struct ConsumerState {
    jsbay_engine_t id;
    jsbay_key_t key_sum;
    jsbay_key_t key_label;
    int finalized;
};

static void on_finalize(void *user_data) {
    struct ConsumerState *state = user_data;
    ++state->finalized;
}

static jsbay_status_t local_add_obj(jsbay_scope_t scope, void *user_data,
                                    jsbay_local_t this_val, size_t argc, const jsbay_local_t *args,
                                    jsbay_local_t *out_val, jsbay_local_t *out_exc) {
    (void)this_val;
    struct ConsumerState *state = user_data;
    if (argc < 2) {
        *out_val = JSBAY_LOCAL_I32(0);
        return JSBAY_OK;
    }
    double a = 0.0, b = 0.0;
    CHECK(jsbay_local_to_number(scope, args[0], &a) == JSBAY_OK);
    CHECK(jsbay_local_to_number(scope, args[1], &b) == JSBAY_OK);

    jsbay_local_t obj = JSBAY_LOCAL_EMPTY;
    CHECK(jsbay_local_new_object(scope, &obj) == JSBAY_OK);
    jsbay_local_t label = JSBAY_LOCAL_EMPTY;
    CHECK(jsbay_local_new_string(scope, TEXT("sum-ok"), &label) == JSBAY_OK);
    CHECK(JSBAY_LOCAL_IS_SSO(label));
    CHECK(jsbay_local_set_key(scope, obj, state->key_sum, JSBAY_LOCAL_F64(a + b), out_exc) == JSBAY_OK);
    CHECK(jsbay_local_set_key(scope, obj, state->key_label, label, out_exc) == JSBAY_OK);
    *out_val = obj;
    return JSBAY_OK;
}

static jsbay_status_t in_scope_driver(jsbay_scope_t scope, void *user_data) {
    struct ConsumerState *state = user_data;
    jsbay_local_t global = JSBAY_LOCAL_EMPTY;
    jsbay_local_t fn = JSBAY_LOCAL_EMPTY;
    jsbay_local_t res = JSBAY_LOCAL_EMPTY;
    jsbay_local_t got = JSBAY_LOCAL_EMPTY;
    jsbay_local_t exc = JSBAY_LOCAL_EMPTY;
    jsbay_key_t key_fn = 0;

    CHECK(jsbay_key_create(state->id, TEXT("localAddObj"), &key_fn) == JSBAY_OK);
    CHECK(jsbay_local_global(scope, &global) == JSBAY_OK);
    CHECK(jsbay_local_get_key(scope, global, key_fn, &fn, &exc) == JSBAY_OK);

    jsbay_local_t a = JSBAY_LOCAL_I32(19);
    jsbay_local_t b = JSBAY_LOCAL_F64(23.5);
    CHECK(JSBAY_LOCAL_IS_I32(a) && JSBAY_LOCAL_AS_I32(a) == 19);
    CHECK(JSBAY_LOCAL_IS_DOUBLE(b) && JSBAY_LOCAL_AS_F64(b) == 23.5);
    CHECK(JSBAY_LOCAL_IS_BOOL(JSBAY_LOCAL_BOOL(true)) && JSBAY_LOCAL_AS_BOOL(JSBAY_LOCAL_BOOL(true)));
    CHECK(JSBAY_LOCAL_IS_UNDEFINED(JSBAY_LOCAL_UNDEFINED) && JSBAY_LOCAL_IS_NULL(JSBAY_LOCAL_NULL));
    CHECK(JSBAY_LOCAL_IS_NUMBER(JSBAY_LOCAL_F64(-0.0)) && signbit(JSBAY_LOCAL_AS_F64(JSBAY_LOCAL_F64(-0.0))));

    CHECK(jsbay_local_call_2(scope, fn, JSBAY_LOCAL_UNDEFINED, a, b, &res, &exc) == JSBAY_OK);

    bool has_sum = false;
    CHECK(jsbay_local_has_key(scope, res, state->key_sum, &has_sum, &exc) == JSBAY_OK && has_sum);
    CHECK(jsbay_local_get_key(scope, res, state->key_sum, &got, &exc) == JSBAY_OK);
    double num = 0.0;
    CHECK(jsbay_local_to_number(scope, got, &num) == JSBAY_OK && num == 42.5);

    jsbay_local_t str_loc = JSBAY_LOCAL_EMPTY;
    CHECK(jsbay_local_get_key(scope, res, state->key_label, &str_loc, &exc) == JSBAY_OK);
    jsbay_value_kind_t str_kind = JSBAY_VALUE_UNDEFINED;
    CHECK(jsbay_local_type(scope, str_loc, &str_kind) == JSBAY_OK && str_kind == JSBAY_VALUE_STRING);
    uint8_t buf[16];
    memset(buf, 0x55, sizeof(buf));
    size_t len = 0;
    CHECK(jsbay_local_to_utf8_into(scope, str_loc, NULL, 0, &len, &exc) == JSBAY_INVALID_ARGUMENT && len == 6);
    CHECK(jsbay_local_to_utf8_into(scope, str_loc, buf, 5, &len, &exc) == JSBAY_INVALID_ARGUMENT && buf[0] == 0x55);
    CHECK(jsbay_local_to_utf8_into(scope, str_loc, buf, sizeof(buf), &len, &exc) == JSBAY_OK && len == 6);
    CHECK(memcmp(buf, "sum-ok", 6) == 0);

    CHECK(jsbay_key_release(key_fn) == JSBAY_OK);
    return JSBAY_OK;
}

int main(void) {
    struct ConsumerState state = {88101, 0, 0, 0};
    jsbay_value_t fn = 0, exc = 0;
    CHECK(jsbay_engine_create(NULL, &state.id) == JSBAY_OK);
    CHECK(jsbay_key_create(state.id, TEXT("sum"), &state.key_sum) == JSBAY_OK);
    CHECK(jsbay_key_create(state.id, TEXT("label"), &state.key_label) == JSBAY_OK);
    CHECK(jsbay_engine_bind_local(state.id, TEXT("localAddObj"), local_add_obj, &state, on_finalize, &fn, &exc) == JSBAY_OK);
    CHECK(jsbay_value_release(fn) == JSBAY_OK);

    CHECK(jsbay_engine_with_local_scope(state.id, in_scope_driver, &state) == JSBAY_OK);

    CHECK(jsbay_key_release(state.key_sum) == JSBAY_OK);
    CHECK(jsbay_key_release(state.key_label) == JSBAY_OK);
    jsbay_engine_destroy(state.id);
    CHECK(state.finalized == 1);
    puts("JSBAY_LOCAL_SCOPE_CONSUMER_PASS");
    return 0;
}
