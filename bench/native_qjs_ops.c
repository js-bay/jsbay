#include "quickjs.h"
#include <stdint.h>
#include <stddef.h>
#include <string.h>

static size_t g_bench_qjs_host_hits = 0;

void bench_qjs_reset_host_hits(void) {
    g_bench_qjs_host_hits = 0;
}

size_t bench_qjs_get_host_hits(void) {
    return g_bench_qjs_host_hits;
}

static inline uint64_t bench_qjs_fold(JSValueConst v) {
#if defined(JS_NAN_BOXING) && JS_NAN_BOXING
    return (uint64_t)v;
#else
    return ((uint64_t)(uint32_t)JS_VALUE_GET_INT(v)) ^ ((uint64_t)(int64_t)JS_VALUE_GET_TAG(v));
#endif
}

JSValue bench_qjs_dup_value(JSContext *ctx, JSValue v) {
    return JS_DupValue(ctx, v);
}

void bench_qjs_free_value(JSContext *ctx, JSValue v) {
    JS_FreeValue(ctx, v);
}

JSValue bench_qjs_new_int32(JSContext *ctx, int32_t val) {
    return JS_NewInt32(ctx, val);
}

JSValue bench_qjs_new_float64(JSContext *ctx, double val) {
    return JS_NewFloat64(ctx, val);
}

JSValue bench_qjs_new_string(JSContext *ctx, const char *str) {
    return JS_NewString(ctx, str);
}

void bench_qjs_free_cstring(JSContext *ctx, const char *ptr) {
    JS_FreeCString(ctx, ptr);
}

JSValue bench_qjs_new_array_buffer_nocopy(JSContext *ctx, uint8_t *buf, size_t len) {
#if defined(JSBAY_QJS_NG) && JSBAY_QJS_NG
    return JS_NewArrayBuffer(ctx, buf, len, 0, NULL, NULL, 0);
#else
    return JS_NewArrayBuffer(ctx, buf, len, NULL, NULL, 0);
#endif
}

static JSValue bench_qjs_host_noop(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)ctx;
    (void)this_val;
    (void)argc;
    (void)argv;
    g_bench_qjs_host_hits += 1;
    return JS_UNDEFINED;
}

static JSValue bench_qjs_host_add(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    g_bench_qjs_host_hits += 1;
    if (argc < 2) return JS_NewInt32(ctx, 0);
    double a = 0.0;
    double b = 0.0;
    JS_ToFloat64(ctx, &a, argv[0]);
    JS_ToFloat64(ctx, &b, argv[1]);
    return JS_NewFloat64(ctx, a + b);
}

static JSValue bench_qjs_host_varargs(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    g_bench_qjs_host_hits += 1;
    if (argc < 8) return JS_NewInt32(ctx, -1);
    double sum = 0.0;
    const size_t num_indices[4] = { 0, 3, 4, 7 };
    for (size_t i = 0; i < 4; i++) {
        double v = 0.0;
        JS_ToFloat64(ctx, &v, argv[num_indices[i]]);
        sum += v;
    }
    const size_t str_indices[2] = { 1, 5 };
    for (size_t i = 0; i < 2; i++) {
        size_t len = 0;
        const char *cstr = JS_ToCStringLen2(ctx, &len, argv[str_indices[i]], 0);
        if (cstr != NULL) {
            sum += (double)len;
            JS_FreeCString(ctx, cstr);
        }
    }
    const size_t bool_indices[2] = { 2, 6 };
    for (size_t i = 0; i < 2; i++) {
        int b = JS_ToBool(ctx, argv[bool_indices[i]]);
        if (b > 0) sum += 1.0;
    }
    return JS_NewFloat64(ctx, sum);
}

static JSValue bench_qjs_host_json(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    g_bench_qjs_host_hits += 1;
    if (argc < 1) return JS_NewInt32(ctx, -1);
    JSValue s = JS_JSONStringify(ctx, argv[0], JS_UNDEFINED, JS_UNDEFINED);
    if (JS_IsException(s)) return s;
    size_t len = 0;
    const char *cstr = JS_ToCStringLen2(ctx, &len, s, 0);
    JS_FreeValue(ctx, s);
    if (cstr == NULL) return JS_NewInt32(ctx, -1);
    JSValue parsed = JS_ParseJSON(ctx, cstr, len, "<bridge>");
    JS_FreeCString(ctx, cstr);
    return parsed;
}

int bench_qjs_install_host_fns(JSContext *ctx) {
    JSValue g = JS_GetGlobalObject(ctx);
    int rc = 0;
    rc |= JS_SetPropertyStr(ctx, g, "hostNoop", JS_NewCFunction(ctx, bench_qjs_host_noop, "hostNoop", 0));
    rc |= JS_SetPropertyStr(ctx, g, "hostAdd", JS_NewCFunction(ctx, bench_qjs_host_add, "hostAdd", 2));
    rc |= JS_SetPropertyStr(ctx, g, "hostVarargs", JS_NewCFunction(ctx, bench_qjs_host_varargs, "hostVarargs", 8));
    rc |= JS_SetPropertyStr(ctx, g, "hostJson", JS_NewCFunction(ctx, bench_qjs_host_json, "hostJson", 1));
    JS_FreeValue(ctx, g);
    return rc < 0 ? -1 : 0;
}

int bench_qjs_value_to_utf8_sum(JSContext *ctx, JSValueConst val, uint8_t *scratch, size_t scratch_len, uint64_t *out_sum) {
    size_t out_len = 0;
    const char *cstr = JS_ToCStringLen2(ctx, &out_len, val, 0);
    if (cstr == NULL) return -1;
    size_t copy_len = out_len < scratch_len ? out_len : scratch_len;
    if (copy_len > 0) memcpy(scratch, cstr, copy_len);
    JS_FreeCString(ctx, cstr);
    *out_sum = (uint64_t)out_len + (copy_len > 0 ? scratch[0] : 0);
    return 0;
}

int bench_qjs_call_batch(JSContext *ctx, JSValueConst fn_val, size_t argc, JSValue *args, size_t count, uint64_t *out_checksum) {
    uint64_t checksum = 0;
    for (size_t i = 0; i < count; i++) {
        JSValue res = JS_Call(ctx, fn_val, JS_UNDEFINED, (int)argc, argc == 0 ? NULL : args);
        if (JS_IsException(res)) {
            JSValue exc = JS_GetException(ctx);
            JS_FreeValue(ctx, exc);
            return -1;
        }
        checksum += bench_qjs_fold(res);
        JS_FreeValue(ctx, res);
    }
    *out_checksum = checksum;
    return 0;
}

int bench_qjs_obj_create_batch(JSContext *ctx, size_t count, uint64_t *out_checksum) {
    uint64_t checksum = 0;
    for (size_t i = 0; i < count; i++) {
        JSValue obj = JS_NewObject(ctx);
        if (JS_IsException(obj)) return -1;
        checksum += bench_qjs_fold(obj);
        JS_FreeValue(ctx, obj);
    }
    *out_checksum = checksum;
    return 0;
}

int bench_qjs_prop_get_batch(JSContext *ctx, JSValueConst obj, const char *key, size_t count, uint64_t *out_checksum) {
    uint64_t checksum = 0;
    for (size_t i = 0; i < count; i++) {
        JSValue v = JS_GetPropertyStr(ctx, obj, key);
        if (JS_IsException(v)) {
            JSValue exc = JS_GetException(ctx);
            JS_FreeValue(ctx, exc);
            return -1;
        }
        checksum += bench_qjs_fold(v);
        JS_FreeValue(ctx, v);
    }
    *out_checksum = checksum;
    return 0;
}

int bench_qjs_prop_get_atom_batch(JSContext *ctx, JSValueConst obj, const char *key, size_t count, uint64_t *out_checksum) {
    JSAtom atom = JS_NewAtom(ctx, key);
    if (atom == JS_ATOM_NULL) return -1;
    uint64_t checksum = 0;
    for (size_t i = 0; i < count; i++) {
        JSValue v = JS_GetProperty(ctx, obj, atom);
        if (JS_IsException(v)) {
            JSValue exc = JS_GetException(ctx);
            JS_FreeValue(ctx, exc);
            JS_FreeAtom(ctx, atom);
            return -1;
        }
        checksum += bench_qjs_fold(v);
        JS_FreeValue(ctx, v);
    }
    JS_FreeAtom(ctx, atom);
    *out_checksum = checksum;
    return 0;
}

int bench_qjs_prop_set_batch(JSContext *ctx, JSValueConst obj, const char *key, JSValueConst write_val, size_t count, uint64_t *out_checksum) {
    uint64_t checksum = 0;
    for (size_t i = 0; i < count; i++) {
        if (JS_SetPropertyStr(ctx, obj, key, JS_DupValue(ctx, write_val)) < 0) return -1;
        checksum += 1;
    }
    *out_checksum = checksum;
    return 0;
}

int bench_qjs_prop_set_atom_batch(JSContext *ctx, JSValueConst obj, const char *key, JSValueConst write_val, size_t count, uint64_t *out_checksum) {
    JSAtom atom = JS_NewAtom(ctx, key);
    if (atom == JS_ATOM_NULL) return -1;
    uint64_t checksum = 0;
    for (size_t i = 0; i < count; i++) {
        if (JS_SetProperty(ctx, obj, atom, JS_DupValue(ctx, write_val)) < 0) {
            JS_FreeAtom(ctx, atom);
            return -1;
        }
        checksum += 1;
    }
    JS_FreeAtom(ctx, atom);
    *out_checksum = checksum;
    return 0;
}

int bench_qjs_retain_release_batch(JSContext *ctx, JSValueConst obj, size_t count, uint64_t *out_checksum) {
    uint64_t checksum = 0;
    for (size_t i = 0; i < count; i++) {
        JSValue dup = JS_DupValue(ctx, obj);
        checksum += bench_qjs_fold(dup);
        JS_FreeValue(ctx, dup);
    }
    *out_checksum = checksum;
    return 0;
}

int bench_qjs_str_roundtrip_batch(JSContext *ctx, const char *input, size_t len, uint8_t *scratch, size_t scratch_len, size_t count, uint64_t *out_checksum) {
    uint64_t checksum = 0;
    for (size_t i = 0; i < count; i++) {
        JSValue s = JS_NewStringLen(ctx, input, len);
        if (JS_IsException(s)) return -1;
        size_t out_len = 0;
        const char *cstr = JS_ToCStringLen2(ctx, &out_len, s, 0);
        if (cstr == NULL) {
            JS_FreeValue(ctx, s);
            return -1;
        }
        size_t copy_len = out_len < scratch_len ? out_len : scratch_len;
        if (copy_len > 0) memcpy(scratch, cstr, copy_len);
        JS_FreeCString(ctx, cstr);
        JS_FreeValue(ctx, s);
        checksum += (uint64_t)out_len + (copy_len > 0 ? scratch[0] : 0);
    }
    *out_checksum = checksum;
    return 0;
}

int bench_qjs_mixed_churn_batch(JSContext *ctx, JSValueConst cb_fn, const char *payload, size_t payload_len, uint8_t *scratch, size_t scratch_len, size_t count, uint64_t *out_checksum) {
    uint64_t checksum = 0;
    JSAtom atom_id = JS_NewAtom(ctx, "id");
    JSAtom atom_tag = JS_NewAtom(ctx, "tag");
    if (atom_id == JS_ATOM_NULL || atom_tag == JS_ATOM_NULL) {
        if (atom_id != JS_ATOM_NULL) JS_FreeAtom(ctx, atom_id);
        if (atom_tag != JS_ATOM_NULL) JS_FreeAtom(ctx, atom_tag);
        return -1;
    }
    JSValue one_v = JS_NewInt32(ctx, 1);
    for (size_t i = 0; i < count; i++) {
        JSValue obj = JS_NewObject(ctx);
        JSValue num_v = JS_NewInt32(ctx, (int32_t)(i % 1000000));
        JSValue str_v = JS_NewStringLen(ctx, payload, payload_len);
        if (JS_IsException(obj) || JS_IsException(str_v)) {
            JS_FreeValue(ctx, obj);
            JS_FreeValue(ctx, str_v);
            JS_FreeAtom(ctx, atom_id);
            JS_FreeAtom(ctx, atom_tag);
            return -1;
        }
        if (JS_SetProperty(ctx, obj, atom_id, num_v) < 0 ||
            JS_SetProperty(ctx, obj, atom_tag, str_v) < 0)
        {
            JS_FreeValue(ctx, obj);
            JS_FreeAtom(ctx, atom_id);
            JS_FreeAtom(ctx, atom_tag);
            return -1;
        }
        JSValue got_str = JS_GetProperty(ctx, obj, atom_tag);
        if (JS_IsException(got_str)) {
            JS_FreeValue(ctx, obj);
            JS_FreeAtom(ctx, atom_id);
            JS_FreeAtom(ctx, atom_tag);
            return -1;
        }
        size_t out_len = 0;
        const char *cstr = JS_ToCStringLen2(ctx, &out_len, got_str, 0);
        if (cstr != NULL) {
            size_t copy_len = out_len < scratch_len ? out_len : scratch_len;
            if (copy_len > 0) memcpy(scratch, cstr, copy_len);
            JS_FreeCString(ctx, cstr);
        }
        JS_FreeValue(ctx, got_str);
        JSValue call_args[2] = { num_v, one_v };
        JSValue call_ret = JS_Call(ctx, cb_fn, JS_UNDEFINED, 2, call_args);
        if (JS_IsException(call_ret)) {
            JS_FreeValue(ctx, obj);
            JS_FreeAtom(ctx, atom_id);
            JS_FreeAtom(ctx, atom_tag);
            return -1;
        }
        checksum += (uint64_t)out_len + bench_qjs_fold(call_ret);
        JS_FreeValue(ctx, call_ret);
        JS_FreeValue(ctx, obj);
    }
    JS_FreeAtom(ctx, atom_id);
    JS_FreeAtom(ctx, atom_tag);
    *out_checksum = checksum;
    return 0;
}
