/* A fresh public-C-ABI engine per Test262 variant. The parent owns the wall clock deadline, including synchronous scripts on watchdog-limited hosts. */
#include "jsbay.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define TEXT(s) ((jsbay_utf8_t){(const uint8_t *)(s), strlen(s)})
static unsigned done_count;
static int done_failed;
static jsbay_value_t type_check;
static jsbay_value_t undefined_this;
extern bool jsbay_test262_watch(jsbay_engine_t engine);
static jsbay_engine_t g_engine_id = JSBAY_ENGINE_INVALID;
extern size_t jsbay_test262_unhandled(void);

static void diagnostic_local(jsbay_scope_t scope, jsbay_local_t value) {
    uint8_t stack[4096];
    size_t len = 0;
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_to_utf8_into(scope, value, stack, sizeof(stack), &len, &ex);
    if (s == JSBAY_OK && !ex) {
        fwrite(stack, 1, len, stderr);
        fputc('\n', stderr);
        return;
    }
    if (s == JSBAY_INVALID_ARGUMENT && !ex && len > sizeof(stack)) {
        uint8_t *heap = malloc(len);
        if (heap) {
            size_t exact = 0;
            if (jsbay_local_to_utf8_into(scope, value, heap, len, &exact, &ex) == JSBAY_OK && !ex) {
                fwrite(heap, 1, exact, stderr);
                fputc('\n', stderr);
            }
            free(heap);
        }
    }
}

static jsbay_status_t done(jsbay_scope_t scope, void *data, jsbay_local_t self, size_t argc,
                           const jsbay_local_t *args, jsbay_local_t *out,
                           jsbay_local_t *error) {
    (void)data;
    (void)self;
    (void)error;
    done_count++;
    (void)jsbay_engine_stop_loop(g_engine_id);
    if (argc) {
        jsbay_value_kind_t kind;
        if (jsbay_local_type(scope, args[0], &kind) != JSBAY_OK || kind != JSBAY_VALUE_UNDEFINED) {
            done_failed = 1;
            diagnostic_local(scope, args[0]);
        }
    }
    *out = JSBAY_LOCAL_UNDEFINED;
    return JSBAY_OK;
}

/* Reused across Test262 files so the runner avoids per-file malloc. */
static uint8_t *source_buf;
static size_t source_cap;

static uint8_t *alloc_source_buf(size_t cap) {
    return malloc(cap);
}
static uint8_t *ensure_source_buf(size_t need) {
    if (need <= source_cap)
        return source_buf;
    if (!source_buf) {
        size_t cap = 4096u;
        while (cap < need)
            cap *= 2u;
        source_buf = alloc_source_buf(cap);
        if (!source_buf)
            return NULL;
        source_cap = cap;
        return source_buf;
    }
    while (source_cap < need) {
        uint8_t *grown = realloc(source_buf, source_cap * 2);
        if (!grown)
            return NULL;
        source_buf = grown;
        source_cap *= 2;
    }
    return source_buf;
}

struct run_file_ctx {
    const uint8_t *source;
    size_t size;
    const char *path;
    const char *expected;
    int result;
};

static jsbay_status_t run_file_turn(jsbay_scope_t scope, void *user_data) {
    struct run_file_ctx *ctx = (struct run_file_ctx *)user_data;
    jsbay_local_t value = 0, exception = 0;
    jsbay_status_t status = jsbay_local_evaluate(
        scope, (jsbay_utf8_t){ctx->source, ctx->size}, TEXT(ctx->path), NULL, &value, &exception);
    int result = 1;
    if (ctx->expected[0]) {
        if (status == JSBAY_EXCEPTION && exception) {
            jsbay_local_t checker = 0, type_name = 0, nested = 0, checked = 0;
            if (jsbay_local_import(scope, type_check, &checker) == JSBAY_OK &&
                jsbay_local_new_string(scope, TEXT(ctx->expected), &type_name) == JSBAY_OK) {
                bool matches = false;
                if (jsbay_local_call_2(scope, checker, JSBAY_LOCAL_UNDEFINED, exception, type_name,
                                       &checked, &nested) == JSBAY_OK &&
                    jsbay_local_to_bool(scope, checked, &matches) == JSBAY_OK && matches)
                    result = 0;
            }
        }
    } else if (status == JSBAY_OK)
        result = 0;
    if (result && exception)
        diagnostic_local(scope, exception);
    ctx->result = result;
    return JSBAY_OK;
}

static int run_file(jsbay_engine_t id, const char *path, const char *expected) {
    FILE *file = fopen(path, "rb");
    if (!file)
        return 2;
    if (fseek(file, 0, SEEK_END)) {
        fclose(file);
        return 2;
    }
    long size = ftell(file);
    if (size < 0 || size > 32 * 1024 * 1024 || fseek(file, 0, SEEK_SET)) {
        fclose(file);
        return 2;
    }
    uint8_t *source = ensure_source_buf((size_t)size + 1);
    if (!source) {
        fclose(file);
        return 2;
    }
    int read_ok = fread(source, 1, (size_t)size, file) == (size_t)size;
    fclose(file);
    if (!read_ok)
        return 2;
    struct run_file_ctx ctx = {source, (size_t)size, path, expected, 1};
    if (jsbay_engine_with_turn(id, run_file_turn, &ctx) != JSBAY_OK)
        return 2;
    return ctx.result;
}

struct phase_check_ctx {
    const char *expected_phase;
    int result;
};

static jsbay_status_t phase_check_turn(jsbay_scope_t scope, void *user_data) {
    struct phase_check_ctx *ctx = (struct phase_check_ctx *)user_data;
    jsbay_local_t marker = 0, nested = 0;
    bool entered = true;
    if (jsbay_local_evaluate(scope, TEXT("typeof globalThis.__jsbayTest262Entered !== 'undefined'"),
                             TEXT("phase-check.js"), NULL, &marker, &nested) == JSBAY_OK &&
        jsbay_local_to_bool(scope, marker, &entered) == JSBAY_OK &&
        entered == (strcmp(ctx->expected_phase, "runtime") == 0))
        ctx->result = 0;
    return JSBAY_OK;
}

int main(int argc, char **argv) {
    int capabilities = argc == 2 && !strcmp(argv[1], "--capabilities");
    if (argc != 6 && !capabilities)
        return 2;
    jsbay_engine_t id = JSBAY_ENGINE_INVALID;
    if (jsbay_engine_create(NULL, &id) != JSBAY_OK)
        return 2;
    g_engine_id = id;
    bool rejection_tracking = jsbay_test262_watch(id);
    if (capabilities) {
        printf("{\"unhandledPromiseRejection\":%s}\n", rejection_tracking ? "true" : "false");
        jsbay_engine_destroy(id);
        return 0;
    }
    jsbay_value_t function = 0, exception = 0;
    int result = 2;
    /* Capture constructors and the intrinsic before harness or test code can replace globals. A writable .name is insufficient evidence of type. */
    const char *checker_source =
        "(function(){const "
        "types={Error,EvalError,RangeError,ReferenceError,SyntaxError,TypeError,URIError};"
        "const apply=Reflect.apply,hasInstance=Function.prototype[Symbol.hasInstance];"
        "return function(value,name){const C=types[name];return typeof "
        "C==='function'&&apply(hasInstance,C,[value]);};})()";
    if (jsbay_engine_evaluate(id, TEXT(checker_source), TEXT("error-type-check.js"), NULL,
                              &type_check, &exception) != JSBAY_OK)
        goto cleanup;
    if (jsbay_engine_bind_local(id, TEXT("$DONE"), done, NULL, NULL, &function, &exception) != JSBAY_OK)
        goto cleanup;
    jsbay_value_release(function);
    result = run_file(id, argv[1], "");
    if (result)
        goto cleanup;
    result = run_file(id, argv[2], argv[4]);
    if (result)
        goto cleanup;
    if (argv[5][0]) {
        struct phase_check_ctx pctx = {argv[5], 1};
        if (jsbay_engine_with_turn(id, phase_check_turn, &pctx) != JSBAY_OK || pctx.result)
            result = 1;
        if (result)
            goto cleanup;
    }
    if (!strcmp(argv[3], "async")) {
        /* The event loop executes callbacks on its owner; the parent bounds a test that never completes. */
        if (!done_count && jsbay_engine_run_loop(id) != JSBAY_OK) {
            result = 2;
            goto cleanup;
        }
        result = done_failed || done_count != 1 ? 1 : 0;
    }
    if (jsbay_test262_unhandled())
        result = 1;
cleanup:
    if (type_check)
        jsbay_value_release(type_check);
    if (undefined_this)
        jsbay_value_release(undefined_this);
    if (exception)
        jsbay_value_release(exception);
    jsbay_engine_destroy(id);
    return result;
}
