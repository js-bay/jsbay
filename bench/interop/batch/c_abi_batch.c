#define _POSIX_C_SOURCE 200809L
#include "jsbay.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#define TEXT(value) ((jsbay_utf8_t){(const uint8_t *)(value), sizeof(value) - 1u})

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}

typedef struct {
    jsbay_scope_t scope;
    jsbay_local_t global;
    jsbay_local_t fn_add2;
    jsbay_local_t fn_rec2;
    jsbay_key_t kx;
    jsbay_key_t ky;
    const double *rows;
    size_t n;
    double checksum;
} bench_ctx_t;

static double run_turn_loop_step(bench_ctx_t *ctx) {
    jsbay_local_t le = 0;
    double acc = 0.0;
    for (size_t i = 0; i < ctx->n; ++i) {
        jsbay_scope_mark_t mark = 0;
        if (jsbay_scope_mark(ctx->scope, &mark) != JSBAY_OK)
            abort();
        jsbay_local_t obj = 0;
        if (jsbay_local_new_object(ctx->scope, &obj) != JSBAY_OK)
            abort();
        const double x = ctx->rows[i * 2];
        const double y = ctx->rows[i * 2 + 1];
        if (jsbay_local_set_key(ctx->scope, obj, ctx->kx, JSBAY_LOCAL_F64(x), &le) != JSBAY_OK)
            abort();
        if (jsbay_local_set_key(ctx->scope, obj, ctx->ky, JSBAY_LOCAL_F64(y), &le) != JSBAY_OK)
            abort();
        jsbay_local_t res = 0;
        if (jsbay_local_call(ctx->scope, ctx->fn_rec2, ctx->global, &obj, 1, &res, &le) != JSBAY_OK)
            abort();
        double val = 0.0;
        if (JSBAY_LOCAL_IS_NUMBER(res)) {
            val = JSBAY_LOCAL_AS_F64(res);
        } else if (jsbay_local_to_number(ctx->scope, res, &val) != JSBAY_OK) {
            abort();
        }
        acc += val;
        if (jsbay_scope_rewind(ctx->scope, mark) != JSBAY_OK)
            abort();
    }
    return acc;
}

static double run_record_call_loop_step(bench_ctx_t *ctx) {
    jsbay_local_t le = 0;
    const jsbay_key_t keys[2] = {ctx->kx, ctx->ky};
    double acc = 0.0;
    for (size_t i = 0; i < ctx->n; ++i) {
        double val = 0.0;
        if (jsbay_local_record_call_f64(ctx->scope, ctx->fn_rec2, ctx->global, keys,
                                        &ctx->rows[i * 2], 2, JSBAY_CALL_FLAG_SLOPPY_THIS, &val,
                                        &le) != JSBAY_OK)
            abort();
        acc += val;
    }
    return acc;
}

static double run_record_call_many_step(bench_ctx_t *ctx) {
    jsbay_local_t le = 0;
    const jsbay_key_t keys[2] = {ctx->kx, ctx->ky};
    double last = 0.0;
    if (jsbay_local_record_call_many_f64(ctx->scope, ctx->fn_rec2, ctx->global, keys, 2, ctx->rows,
                                         ctx->n, 2, JSBAY_CALL_FLAG_SLOPPY_THIS, &last, NULL,
                                         &le) != JSBAY_OK)
        abort();
    return last;
}

static double run_call_many_step(bench_ctx_t *ctx) {
    jsbay_local_t le = 0;
    double last = 0.0;
    if (jsbay_local_call_many_f64(ctx->scope, ctx->fn_add2, ctx->global, ctx->rows, ctx->n, 2,
                                  JSBAY_CALL_FLAG_SLOPPY_THIS, &last, NULL, &le) != JSBAY_OK)
        abort();
    return last;
}

static void measure_mode(const char *backend, const char *mode, bench_ctx_t *ctx,
                         double (*fn)(bench_ctx_t *), size_t warmup, size_t iters) {
    volatile double sink = 0.0;
    for (size_t i = 0; i < warmup; ++i)
        sink += fn(ctx);
    uint64_t best_ns = UINT64_MAX;
    for (size_t sample = 0; sample < 5; ++sample) {
        const uint64_t t0 = now_ns();
        for (size_t i = 0; i < iters; ++i)
            sink += fn(ctx);
        const uint64_t elapsed = now_ns() - t0;
        if (elapsed < best_ns)
            best_ns = elapsed;
    }
    ctx->checksum += sink;
    const double ns_per_row = (double)best_ns / ((double)iters * (double)ctx->n);
    printf("{\"runner\":\"c_abi\",\"backend\":\"%s\",\"mode\":\"%s\",\"n\":%zu,\"iters\":%zu,"
           "\"ns_per_row\":%.3f}\n",
           backend, mode, ctx->n, iters, ns_per_row);
}

typedef struct {
    const char *backend;
    jsbay_engine_t engine;
} run_args_t;

static jsbay_status_t run_in_turn(jsbay_scope_t scope, void *ud) {
    const run_args_t *args = (const run_args_t *)ud;
    jsbay_local_t le = 0, eval_out = 0, global = 0, f2 = 0, r2 = 0;
    static const char src[] =
        "globalThis.f2 = function(a, b) { return a + b; };"
        "globalThis.r2 = function(o) { return o.x + o.y; };"
        "true;";
    if (jsbay_local_evaluate(scope, TEXT(src), TEXT("batch.js"), NULL, &eval_out, &le) != JSBAY_OK)
        abort();
    if (jsbay_local_global(scope, &global) != JSBAY_OK)
        abort();
    if (jsbay_local_get(scope, global, TEXT("f2"), &f2, &le) != JSBAY_OK)
        abort();
    if (jsbay_local_get(scope, global, TEXT("r2"), &r2, &le) != JSBAY_OK)
        abort();
    jsbay_key_t kx = 0, ky = 0;
    if (jsbay_key_create(args->engine, TEXT("x"), &kx) != JSBAY_OK)
        abort();
    if (jsbay_key_create(args->engine, TEXT("y"), &ky) != JSBAY_OK)
        abort();

    static const size_t sizes[] = {1, 16, 64, 65, 256, 1024};
    double *rows = malloc(1024 * 2 * sizeof(double));
    if (!rows)
        abort();
    for (size_t i = 0; i < 1024 * 2; ++i)
        rows[i] = (double)((i % 97) + 1) * 0.25;

    bench_ctx_t ctx = {.scope = scope,
                       .global = global,
                       .fn_add2 = f2,
                       .fn_rec2 = r2,
                       .kx = kx,
                       .ky = ky,
                       .rows = rows,
                       .n = 0,
                       .checksum = 0.0};
    for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); ++si) {
        const size_t n = sizes[si];
        const size_t iters = n <= 16 ? 4000 : (n <= 65 ? 1500 : (n <= 256 ? 600 : 250));
        const size_t warmup = iters / 5;
        ctx.n = n;
        measure_mode(args->backend, "turn_loop", &ctx, run_turn_loop_step, warmup, iters);
        measure_mode(args->backend, "record_call_loop", &ctx, run_record_call_loop_step, warmup,
                     iters);
        measure_mode(args->backend, "record_call_many", &ctx, run_record_call_many_step, warmup,
                     iters);
        measure_mode(args->backend, "call_many", &ctx, run_call_many_step, warmup, iters);
    }
    fprintf(stderr, "c_abi checksum=%.3f\n", ctx.checksum);
    free(rows);
    jsbay_key_release(kx);
    jsbay_key_release(ky);
    return JSBAY_OK;
}

int main(int argc, char **argv) {
    const char *backend = argc > 1 ? argv[1] : "quickjs_ng";
    jsbay_engine_t engine = JSBAY_ENGINE_INVALID;
    if (jsbay_engine_create(NULL, &engine) != JSBAY_OK)
        return 2;
    run_args_t args = {.backend = backend, .engine = engine};
    if (jsbay_engine_with_turn(engine, run_in_turn, &args) != JSBAY_OK)
        return 3;
    jsbay_engine_destroy(engine);
    return 0;
}
