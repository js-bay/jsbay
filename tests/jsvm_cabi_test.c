
#include <jsbay.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_passed = 0;
static int g_failed = 0;

#define PASS(name) do { g_passed++; printf("  [PASS] %s\n", name); } while (0)
#define FAIL(name, fmt, ...) do { g_failed++; fprintf(stderr, "  [FAIL] %s: " fmt "\n", name, ##__VA_ARGS__); } while (0)
#define S(lit) ((jsbay_utf8_t){ (const uint8_t *)(lit), sizeof(lit) - 1 })

typedef struct {
    int ok;
    double sum;
    size_t buf_len;
    int dealloc_called;
} ScopeCtx;

static void test_dealloc(void *ud, void *bytes, size_t len) {
    (void)bytes;
    (void)len;
    int *flag = (int *)ud;
    if (flag) (*flag)++; free(bytes);
}

static jsbay_status_t borrow_cb(const uint8_t *bytes, size_t len, void *ud) {
    ScopeCtx *ctx = (ScopeCtx *)ud;
    ctx->buf_len = len;
    if (len >= 16) {
        const float *f = (const float *)bytes;
        ctx->sum = f[0] + f[1] + f[2] + f[3];
    }
    return JSBAY_OK;
}

static jsbay_status_t scope_tests(jsbay_scope_t scope, void *ud) {
    ScopeCtx *ctx = (ScopeCtx *)ud;
    jsbay_local_t val = JSBAY_LOCAL_EMPTY;
    jsbay_local_t exc = JSBAY_LOCAL_EMPTY;
    jsbay_status_t st;

    /* 1. Arithmetic eval */
    st = jsbay_local_evaluate(scope, S("21 + 21"), S("eval.js"), NULL, &val, &exc);
    double num = 0;
    if (st == JSBAY_OK && jsbay_local_to_number(scope, val, &num) == JSBAY_OK && num == 42.0) {
        PASS("evaluate arithmetic (21 + 21 == 42)");
    } else {
        FAIL("evaluate arithmetic", "st=%d num=%f", (int)st, num);
    }

    /* 2. UTF-8 string + JSON round-trip */
    st = jsbay_local_evaluate(scope, S("JSON.stringify({engine:'jsvm', ok:true, cn:'café—☕'})"), S("json.js"), NULL, &val, &exc);
    uint8_t buf[256];
    size_t out_len = 0;
    if (st == JSBAY_OK && jsbay_local_to_utf8_into(scope, val, buf, sizeof(buf) - 1, &out_len, &exc) == JSBAY_OK) {
        buf[out_len] = 0;
        if (strstr((const char *)buf, "\"engine\":\"jsvm\"") && strstr((const char *)buf, "café—☕")) {
            PASS("UTF-8 + JSON round-trip");
        } else {
            FAIL("UTF-8 + JSON round-trip", "got=%s", (const char *)buf);
        }
    } else {
        FAIL("UTF-8 + JSON round-trip", "st=%d", (int)st);
    }

    /* 3. Exception capture */
    st = jsbay_local_evaluate(scope, S("throw new TypeError('boom-jsvm')"), S("throw.js"), NULL, &val, &exc);
    if (st == JSBAY_EXCEPTION && exc != JSBAY_LOCAL_EMPTY && val == JSBAY_LOCAL_EMPTY) {
        PASS("JS exception capture (TypeError)");
    } else {
        FAIL("JS exception capture", "st=%d val=%llu exc=%llu", (int)st, (unsigned long long)val, (unsigned long long)exc);
    }

    /* 4. Promise + microtask drain */
    st = jsbay_local_evaluate(scope, S("globalThis.__p = 0; Promise.resolve(10).then(x => x * 4 + 2).then(v => { globalThis.__p = v; }); 1"), S("promise.js"), NULL, &val, &exc);
    if (st == JSBAY_OK) {
        st = jsbay_local_evaluate(scope, S("globalThis.__p"), S("promise_check.js"), NULL, &val, &exc);
        double pv = 0;
        if (st == JSBAY_OK && jsbay_local_to_number(scope, val, &pv) == JSBAY_OK && pv == 42.0) {
            PASS("Promise microtask execution (globalThis.__p == 42)");
        } else {
            FAIL("Promise microtask execution", "st=%d pv=%f", (int)st, pv);
        }
    } else {
        FAIL("Promise microtask execution", "setup st=%d", (int)st);
    }

    /* 5. Batch call_many_f64 (10,000 calls) */
    st = jsbay_local_evaluate(scope, S("(function(a, b) { return a * 2.0 + b; })"), S("fn.js"), NULL, &val, &exc);
    if (st == JSBAY_OK) {
        const size_t N = 10000;
        double *args = (double *)malloc(N * 2 * sizeof(double));
        for (size_t i = 0; i < N; i++) {
            args[i * 2] = (double)i;
            args[i * 2 + 1] = 1.5;
        }
        double last = 0;
        size_t completed = 0;
        st = jsbay_local_call_many_f64(scope, val, JSBAY_LOCAL_UNDEFINED, args, N, 2, 0, &last, &completed, &exc);
        free(args);
        double expected = (double)(N - 1) * 2.0 + 1.5;
        if (st == JSBAY_OK && completed == N && fabs(last - expected) < 1e-9) {
            PASS("jsbay_local_call_many_f64 (10,000 calls)");
        } else {
            FAIL("jsbay_local_call_many_f64", "st=%d completed=%zu last=%f expected=%f", (int)st, completed, last, expected);
        }
    } else {
        FAIL("jsbay_local_call_many_f64", "fn eval st=%d", (int)st);
    }

    /* 6. Zero-copy ArrayBuffer + Float32Array mutation + borrow */
    float *floats = (float *)malloc(4 * sizeof(float));
    floats[0] = 1.0f; floats[1] = 2.0f; floats[2] = 3.0f; floats[3] = 4.0f;
    jsbay_local_t ab = JSBAY_LOCAL_EMPTY;
    st = jsbay_local_new_array_buffer_no_copy(scope, floats, 4 * sizeof(float), test_dealloc, &ctx->dealloc_called, &ab);
    if (st == JSBAY_OK) {
        jsbay_local_t fn = JSBAY_LOCAL_EMPTY;
        st = jsbay_local_evaluate(scope, S("(function(ab) { const v = new Float32Array(ab); for (let i=0;i<v.length;i++) v[i] *= 10; return v[3]; })"), S("ab.js"), NULL, &fn, &exc);
        jsbay_local_t res = JSBAY_LOCAL_EMPTY;
        if (st == JSBAY_OK && jsbay_local_call(scope, fn, JSBAY_LOCAL_UNDEFINED, &ab, 1, &res, &exc) == JSBAY_OK) {
            double r = 0;
            jsbay_local_to_number(scope, res, &r);
            st = jsbay_local_with_buffer_bytes(scope, ab, borrow_cb, ctx, &exc);
            if (st == JSBAY_OK && fabs(r - 40.0) < 1e-6 && ctx->buf_len == 16 && fabs(ctx->sum - 100.0) < 1e-6) {
                PASS("zero-copy ArrayBuffer + Float32Array + with_buffer_bytes");
            } else {
                FAIL("zero-copy ArrayBuffer", "st=%d r=%f len=%zu sum=%f", (int)st, r, ctx->buf_len, ctx->sum);
            }
        } else {
            FAIL("zero-copy ArrayBuffer", "call st=%d", (int)st);
        }
    } else {
        free(floats);
        FAIL("zero-copy ArrayBuffer", "create st=%d", (int)st);
    }

    /* 7. Scope mark & rewind */
    jsbay_scope_mark_t mark = 0;
    if (jsbay_scope_mark(scope, &mark) == JSBAY_OK) {
        jsbay_local_t tmp = JSBAY_LOCAL_EMPTY;
        jsbay_local_new_string(scope, S("ephemeral-string"), &tmp);
        if (jsbay_scope_rewind(scope, mark) == JSBAY_OK) {
            PASS("jsbay_scope_mark + rewind");
        } else {
            FAIL("jsbay_scope_mark + rewind", "rewind failed");
        }
    } else {
        FAIL("jsbay_scope_mark + rewind", "mark failed");
    }

    /* 8. V8 JIT / heavy loop computation (fib / primes) */
    st = jsbay_local_evaluate(scope, S("(function(){ let c=0; for(let n=2;n<5000;n++){ let p=true; for(let d=2;d*d<=n;d++){ if(n%d===0){p=false;break;} } if(p) c++; } return c; })()"), S("primes.js"), NULL, &val, &exc);
    double primes = 0;
    if (st == JSBAY_OK && jsbay_local_to_number(scope, val, &primes) == JSBAY_OK && primes == 669.0) {
        PASS("compute loop (primes < 5000 == 669)");
    } else {
        FAIL("compute loop", "st=%d primes=%f", (int)st, primes);
    }

    ctx->ok = 1;
    return JSBAY_OK;
}

int main(void) {
    printf("=== jsbay -Dbackend=jsvm C ABI Test Suite (x86_64-linux-ohos) ===\n");

    /* 0a. Version & backend identity */
    jsbay_engine_version_info_t ver = {0};
    ver.struct_size = sizeof(ver);
    jsbay_status_t st = jsbay_engine_version(&ver);
    if (st == JSBAY_OK && ver.backend && strcmp(ver.backend, "jsvm") == 0) {
        printf("  backend=%s version=%s commit=%s\n", ver.backend, ver.version ? ver.version : "", ver.commit ? ver.commit : "");
        PASS("jsbay_engine_version reports backend=jsvm");
    } else {
        FAIL("jsbay_engine_version", "st=%d backend=%s", (int)st, ver.backend ? ver.backend : "(null)");
    }

    /* 0b. Capabilities */
    jsbay_engine_capabilities_t cap = {0};
    cap.struct_size = sizeof(cap);
    if (jsbay_library_capabilities(&cap) == JSBAY_OK) {
        printf("  capabilities flags=0x%x\n", cap.flags);
        PASS("jsbay_library_capabilities");
    } else {
        FAIL("jsbay_library_capabilities", "failed");
    }

    /* Create engine */
    jsbay_engine_t eng = JSBAY_ENGINE_INVALID;
    st = jsbay_engine_create(NULL, &eng);
    if (st != JSBAY_OK || eng == JSBAY_ENGINE_INVALID) {
        FAIL("jsbay_engine_create", "st=%d", (int)st);
        return 1;
    }
    PASS("jsbay_engine_create");

    ScopeCtx ctx = {0};
    st = jsbay_engine_with_local_scope(eng, scope_tests, &ctx);
    if (st != JSBAY_OK) {
        FAIL("jsbay_engine_with_local_scope", "st=%d", (int)st);
    }

    /* GC + memory usage */
    jsbay_engine_run_gc(eng);
    jsbay_memory_usage_t mem = {0};
    mem.struct_size = sizeof(mem);
    st = jsbay_engine_get_memory_usage(eng, &mem);
    if (st == JSBAY_OK) {
        printf("  heap_used=%llu heap_total=%llu\n", (unsigned long long)mem.malloc_size, (unsigned long long)mem.memory_used_size);
        PASS("jsbay_engine_run_gc + get_memory_usage");
    } else {
        FAIL("jsbay_engine_get_memory_usage", "st=%d", (int)st);
    }

    /* Destroy engine */
    st = jsbay_engine_destroy(eng);
    if (st == JSBAY_OK) {
        PASS("jsbay_engine_destroy");
    } else {
        FAIL("jsbay_engine_destroy", "st=%d", (int)st);
    }

    printf("=== RESULT: %d passed, %d failed ===\n", g_passed, g_failed);
    return g_failed == 0 ? 0 : 1;
}
