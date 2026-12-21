#define _POSIX_C_SOURCE 200809L
#define JSVM_EXPERIMENTAL

#include "jsvm_bridge.h"

#include <ark_runtime/jsvm.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define JSVM_SENTINEL_UNDEF ((JsvmValue)(uintptr_t)1)
#define JSVM_SENTINEL_NULL  ((JsvmValue)(uintptr_t)2)

static bool is_sentinel(JsvmValue v) {
    return v == NULL || v == JSVM_SENTINEL_UNDEF || v == JSVM_SENTINEL_NULL;
}

struct JsvmValSlot {
    JSVM_Ref ref;
    uint32_t refcount;
    struct JsvmValSlot *prev;
    struct JsvmValSlot *next;
};

struct JsvmRuntime {
    JSVM_VM vm;
    JSVM_Env active_env;
    uint64_t max_heap_bytes;
};

typedef struct JsvmNativeCbBox {
    JsvmContext *ctx;
    JsvmNativeFn fn;
    void *user_data;
    JsvmNativeDataFree free_ud;
    JSVM_CallbackStruct cb;
} JsvmNativeCbBox;

typedef struct JsvmBufferBox {
    JsvmBufferDeleter deleter;
    void *user_data;
    void *external_ptr;
} JsvmBufferBox;

typedef struct JsvmExtBox {
    void *ptr;
    JsvmFinalizeFn fin;
} JsvmExtBox;

typedef struct JsvmNhBox {
    JsvmContext *ctx;
    void *handle_data;
    JsvmNativeFn call_fn;
    JsvmFinalizeFn fin;
    JSVM_CallbackStruct cb;
} JsvmNhBox;

typedef struct JsvmPromiseEntry {
    uint64_t identity;
    int state; /* 0=pending, 1=fulfilled, 2=rejected */
    JsvmValue result;
    struct JsvmPromiseEntry *next;
} JsvmPromiseEntry;

typedef struct JsvmRejectSlot {
    int32_t instance_id;
    JsvmRejectionTrackerFn tracker;
    void *user_data;
} JsvmRejectSlot;

struct JsvmContext {
    JsvmRuntime *rt;
    JSVM_VM vm;
    JSVM_Env env;
    JSVM_VMScope vm_scope;
    JSVM_EnvScope env_scope;
    void *opaque;
    bool tearing_down;

    struct JsvmValSlot *slots_head;

    /* Pending exception queued by native callback trampolines before returning to V8. */
    bool has_pending_throw;
    JsvmValue pending_throw_val;
    char *pending_throw_msg;

    /* Cached pristine intrinsics captured at context creation. */
    JSVM_Ref ref_json_parse;
    JSVM_Ref ref_json_stringify;
    JSVM_Ref ref_reflect_construct;
    JSVM_Ref ref_object_keys;
    JSVM_Ref ref_symbol_for;
    JSVM_Ref ref_error_ctor;
    JSVM_Ref ref_type_error_ctor;
    JSVM_Ref ref_range_error_ctor;
    JSVM_Ref ref_syntax_error_ctor;
    JSVM_Ref ref_uri_error_ctor;
    JSVM_Ref ref_eval_error_ctor;
    JSVM_Ref ref_aggregate_error_ctor;
    JSVM_Ref ref_map_entries;
    JSVM_Ref ref_set_values;
    JSVM_Ref ref_object_ctor;
    JSVM_Ref ref_identity_wm;
    JSVM_Ref ref_wm_get;
    JSVM_Ref ref_wm_set;
    JSVM_Ref ref_promise_then;
    JSVM_Ref ref_orig_console;
    JSVM_Ref ref_orig_console_fns[5];
    JSVM_Ref ref_noop_fn;

    JsvmPromiseEntry *promises;
    uint64_t next_identity;
    JsvmRejectSlot reject_slot;
    JsvmInspector *inspector;
};

static const JSVM_TypeTag NATIVE_HANDLE_TAG = {
    0x7a92c4e18b1d45f0ULL,
    0xa1b2c3d4e5f60718ULL,
};

static pthread_once_t g_init_once = PTHREAD_ONCE_INIT;

static void do_jsvm_init(void) {
    JSVM_InitOptions opts;
    memset(&opts, 0, sizeof(opts));
    (void)OH_JSVM_Init(&opts);
}

static void ensure_jsvm_init(void) {
    pthread_once(&g_init_once, do_jsvm_init);
}

static char *dup_bytes_nul(const char *src, size_t len) {
    char *buf = (char *)malloc(len + 1);
    if (!buf) return NULL;
    if (len > 0 && src != NULL) memcpy(buf, src, len);
    buf[len] = '\0';
    return buf;
}

static void clear_pending_throw_storage(JsvmContext *ctx) {
    if (!ctx) return;
    if (ctx->pending_throw_val) {
        jsvm_free_value(ctx, ctx->pending_throw_val);
        ctx->pending_throw_val = NULL;
    }
    if (ctx->pending_throw_msg) {
        free(ctx->pending_throw_msg);
        ctx->pending_throw_msg = NULL;
    }
    ctx->has_pending_throw = false;
}

static bool unwrap(JsvmContext *ctx, JsvmValue v, JSVM_Value *out) {
    if (!ctx || !ctx->env || !out) return false;
    if (v == NULL || v == JSVM_SENTINEL_UNDEF) {
        return OH_JSVM_GetUndefined(ctx->env, out) == JSVM_OK;
    }
    if (v == JSVM_SENTINEL_NULL) {
        return OH_JSVM_GetNull(ctx->env, out) == JSVM_OK;
    }
    return OH_JSVM_GetReferenceValue(ctx->env, v->ref, out) == JSVM_OK;
}

static JsvmValue wrap(JsvmContext *ctx, JSVM_Value val) {
    if (!ctx || !ctx->env || !val) return NULL;
    JSVM_ValueType t = JSVM_UNDEFINED;
    if (OH_JSVM_Typeof(ctx->env, val, &t) != JSVM_OK) return NULL;
    if (t == JSVM_UNDEFINED) return JSVM_SENTINEL_UNDEF;
    if (t == JSVM_NULL) return JSVM_SENTINEL_NULL;
    struct JsvmValSlot *slot = (struct JsvmValSlot *)calloc(1, sizeof(struct JsvmValSlot));
    if (!slot) return NULL;
    if (OH_JSVM_CreateReference(ctx->env, val, 1, &slot->ref) != JSVM_OK) {
        free(slot);
        return NULL;
    }
    slot->refcount = 1;
    slot->prev = NULL;
    slot->next = ctx->slots_head;
    if (ctx->slots_head) ctx->slots_head->prev = slot;
    ctx->slots_head = slot;
    return slot;
}

static char *utf16_to_utf8_alloc(const uint16_t *u16, size_t u16_len, size_t *out_len) {
    size_t cap = u16_len * 3 + 1;
    char *out = (char *)malloc(cap);
    if (!out) return NULL;
    size_t w = 0;
    for (size_t i = 0; i < u16_len; i++) {
        uint32_t cp = u16[i];
        if (cp >= 0xD800 && cp <= 0xDBFF) {
            if (i + 1 < u16_len && u16[i + 1] >= 0xDC00 && u16[i + 1] <= 0xDFFF) {
                cp = 0x10000u + (((cp - 0xD800u) << 10) | ((uint32_t)u16[i + 1] - 0xDC00u));
                i++;
            } else {
                cp = 0xFFFDu;
            }
        } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
            cp = 0xFFFDu;
        }
        if (cp < 0x80u) {
            out[w++] = (char)cp;
        } else if (cp < 0x800u) {
            out[w++] = (char)(0xC0u | (cp >> 6));
            out[w++] = (char)(0x80u | (cp & 0x3Fu));
        } else if (cp < 0x10000u) {
            out[w++] = (char)(0xE0u | (cp >> 12));
            out[w++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            out[w++] = (char)(0x80u | (cp & 0x3Fu));
        } else {
            out[w++] = (char)(0xF0u | (cp >> 18));
            out[w++] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
            out[w++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            out[w++] = (char)(0x80u | (cp & 0x3Fu));
        }
    }
    out[w] = '\0';
    if (out_len) *out_len = w;
    return out;
}

static char *jsvm_val_to_utf8_raw(JsvmContext *ctx, JSVM_Value v, size_t *out_len) {
    if (!ctx || !ctx->env || !v) return NULL;
    JSVM_Value str_val = NULL;
    JSVM_ValueType vt = JSVM_UNDEFINED;
    if (OH_JSVM_Typeof(ctx->env, v, &vt) != JSVM_OK) return NULL;
    if (vt == JSVM_STRING) {
        str_val = v;
    } else {
        if (OH_JSVM_CoerceToString(ctx->env, v, &str_val) != JSVM_OK) return NULL;
    }
    size_t u16_len = 0;
    if (OH_JSVM_GetValueStringUtf16(ctx->env, str_val, NULL, 0, &u16_len) != JSVM_OK) return NULL;
    if (u16_len == 0) {
        if (out_len) *out_len = 0;
        return dup_bytes_nul("", 0);
    }
    uint16_t *u16 = (uint16_t *)malloc((u16_len + 1) * sizeof(uint16_t));
    if (!u16) return NULL;
    size_t copied = 0;
    JSVM_Status st = OH_JSVM_GetValueStringUtf16(ctx->env, str_val, (char16_t *)u16, u16_len + 1, &copied);
    if (st != JSVM_OK) {
        free(u16);
        return NULL;
    }
    char *utf8 = utf16_to_utf8_alloc(u16, copied, out_len);
    free(u16);
    return utf8;
}

static JSVM_Status create_js_string_utf8(JSVM_Env env, const char *utf8, size_t len, JSVM_Value *out) {
    if (!utf8 || len == 0) return OH_JSVM_CreateStringUtf8(env, "", 0, out);
    return OH_JSVM_CreateStringUtf8(env, utf8, len, out);
}

static void capture_exception_value_and_text(JsvmContext *ctx, JsvmValue *out_val, char **out_err, size_t *out_err_len) {
    JSVM_Value exc = NULL;
    if (OH_JSVM_GetAndClearLastException(ctx->env, &exc) != JSVM_OK || !exc) {
        if (out_val) *out_val = NULL;
        char *fallback = dup_bytes_nul("JavaScript error", 16);
        if (out_err) *out_err = fallback;
        else free(fallback);
        if (out_err_len) *out_err_len = fallback ? 16 : 0;
        return;
    }
    if (out_val) *out_val = wrap(ctx, exc);
    if (out_err) {
        size_t len = 0;
        char *msg = jsvm_val_to_utf8_raw(ctx, exc, &len);
        if (!msg) {
            bool pending = false;
            if (OH_JSVM_IsExceptionPending(ctx->env, &pending) == JSVM_OK && pending) {
                JSVM_Value ignored = NULL;
                (void)OH_JSVM_GetAndClearLastException(ctx->env, &ignored);
            }
            msg = dup_bytes_nul("JavaScript error", 16);
            len = msg ? 16 : 0;
        }
        *out_err = msg;
        if (out_err_len) *out_err_len = len;
    }
}

static char *take_exception_string(JsvmContext *ctx, size_t *out_len) {
    char *err = NULL;
    capture_exception_value_and_text(ctx, NULL, &err, out_len);
    return err;
}

static JsvmValue take_exception_wrapped(JsvmContext *ctx) {
    JSVM_Value exc = NULL;
    if (OH_JSVM_GetAndClearLastException(ctx->env, &exc) != JSVM_OK || !exc) {
        return NULL;
    }
    return wrap(ctx, exc);
}

static void clear_pending_js_exception(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return;
    bool pending = false;
    if (OH_JSVM_IsExceptionPending(ctx->env, &pending) == JSVM_OK && pending) {
        JSVM_Value ignored = NULL;
        (void)OH_JSVM_GetAndClearLastException(ctx->env, &ignored);
    }
}

/* ---- Runtime lifecycle ---- */

JsvmRuntime *jsvm_runtime_new(uint64_t max_heap_bytes) {
    ensure_jsvm_init();
    JsvmRuntime *rt = (JsvmRuntime *)calloc(1, sizeof(JsvmRuntime));
    if (!rt) return NULL;
    rt->max_heap_bytes = max_heap_bytes;

    JSVM_CreateVMOptions opts;
    memset(&opts, 0, sizeof(opts));
    if (max_heap_bytes > 0) {
        opts.maxOldGenerationSize = (size_t)max_heap_bytes;
    }
    if (OH_JSVM_CreateVM(&opts, &rt->vm) != JSVM_OK || !rt->vm) {
        free(rt);
        return NULL;
    }
    return rt;
}

void jsvm_runtime_free(JsvmRuntime *rt) {
    if (!rt) return;
    if (rt->vm) (void)OH_JSVM_DestroyVM(rt->vm);
    free(rt);
}

void jsvm_runtime_gc(JsvmRuntime *rt) {
    if (!rt || !rt->vm || !rt->active_env) return;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(rt->active_env, &hs) == JSVM_OK) {
        (void)OH_JSVM_MemoryPressureNotification(rt->active_env, JSVM_MEMORY_PRESSURE_LEVEL_CRITICAL);
        (void)OH_JSVM_MemoryPressureNotification(rt->active_env, JSVM_MEMORY_PRESSURE_LEVEL_NONE);
        (void)OH_JSVM_CloseHandleScope(rt->active_env, hs);
    }
}

void jsvm_runtime_heap_stats(JsvmRuntime *rt, uint64_t *out_used, uint64_t *out_total) {
    if (out_used) *out_used = 0;
    if (out_total) *out_total = 0;
    if (!rt || !rt->vm) return;
    JSVM_HeapStatistics stats;
    memset(&stats, 0, sizeof(stats));
    if (OH_JSVM_GetHeapStatistics(rt->vm, &stats) == JSVM_OK) {
        if (out_used) *out_used = (uint64_t)stats.usedHeapSize;
        if (out_total) *out_total = (uint64_t)stats.totalHeapSize;
    }
}

/* ---- Context lifecycle ---- */

static void capture_ref(JSVM_Env env, JSVM_Value obj, const char *prop, JSVM_Ref *out_ref) {
    JSVM_Value v = NULL;
    if (OH_JSVM_GetNamedProperty(env, obj, prop, &v) == JSVM_OK && v != NULL) {
        (void)OH_JSVM_CreateReference(env, v, 1, out_ref);
    }
}

static void capture_intrinsics(JsvmContext *ctx) {
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return;
    JSVM_Value global = NULL;
    if (OH_JSVM_GetGlobal(ctx->env, &global) == JSVM_OK && global != NULL) {
        JSVM_Value json_obj = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "JSON", &json_obj) == JSVM_OK && json_obj != NULL) {
            capture_ref(ctx->env, json_obj, "parse", &ctx->ref_json_parse);
            capture_ref(ctx->env, json_obj, "stringify", &ctx->ref_json_stringify);
        }
        JSVM_Value reflect_obj = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "Reflect", &reflect_obj) == JSVM_OK && reflect_obj != NULL) {
            capture_ref(ctx->env, reflect_obj, "construct", &ctx->ref_reflect_construct);
        }
        JSVM_Value object_ctor = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "Object", &object_ctor) == JSVM_OK && object_ctor != NULL) {
            (void)OH_JSVM_CreateReference(ctx->env, object_ctor, 1, &ctx->ref_object_ctor);
            capture_ref(ctx->env, object_ctor, "keys", &ctx->ref_object_keys);
        }
        JSVM_Value sym_ctor = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "Symbol", &sym_ctor) == JSVM_OK && sym_ctor != NULL) {
            capture_ref(ctx->env, sym_ctor, "for", &ctx->ref_symbol_for);
        }
        capture_ref(ctx->env, global, "Error", &ctx->ref_error_ctor);
        capture_ref(ctx->env, global, "TypeError", &ctx->ref_type_error_ctor);
        capture_ref(ctx->env, global, "RangeError", &ctx->ref_range_error_ctor);
        capture_ref(ctx->env, global, "SyntaxError", &ctx->ref_syntax_error_ctor);
        capture_ref(ctx->env, global, "URIError", &ctx->ref_uri_error_ctor);
        capture_ref(ctx->env, global, "EvalError", &ctx->ref_eval_error_ctor);
        capture_ref(ctx->env, global, "AggregateError", &ctx->ref_aggregate_error_ctor);

        JSVM_Value map_ctor = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "Map", &map_ctor) == JSVM_OK && map_ctor != NULL) {
            JSVM_Value mp = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, map_ctor, "prototype", &mp) == JSVM_OK && mp != NULL) {
                capture_ref(ctx->env, mp, "entries", &ctx->ref_map_entries);
            }
        }
        JSVM_Value set_ctor = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "Set", &set_ctor) == JSVM_OK && set_ctor != NULL) {
            JSVM_Value sp = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, set_ctor, "prototype", &sp) == JSVM_OK && sp != NULL) {
                capture_ref(ctx->env, sp, "values", &ctx->ref_set_values);
            }
        }
        JSVM_Value promise_ctor = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "Promise", &promise_ctor) == JSVM_OK && promise_ctor != NULL) {
            JSVM_Value pp = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, promise_ctor, "prototype", &pp) == JSVM_OK && pp != NULL) {
                capture_ref(ctx->env, pp, "then", &ctx->ref_promise_then);
            }
        }
        JSVM_Value orig_console = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "console", &orig_console) == JSVM_OK && orig_console != NULL) {
            JSVM_ValueType ct = JSVM_UNDEFINED;
            if (OH_JSVM_Typeof(ctx->env, orig_console, &ct) == JSVM_OK && ct == JSVM_OBJECT) {
                static const char *const names[5] = { "log", "debug", "info", "warn", "error" };
                (void)OH_JSVM_CreateReference(ctx->env, orig_console, 1, &ctx->ref_orig_console);
                for (size_t i = 0; i < 5; i++) {
                    capture_ref(ctx->env, orig_console, names[i], &ctx->ref_orig_console_fns[i]);
                }
            }
        }
    }
    {
        JSVM_Value wm_ctor = NULL, wm_inst = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "WeakMap", &wm_ctor) == JSVM_OK && wm_ctor &&
            OH_JSVM_NewInstance(ctx->env, wm_ctor, 0, NULL, &wm_inst) == JSVM_OK && wm_inst) {
            (void)OH_JSVM_CreateReference(ctx->env, wm_inst, 1, &ctx->ref_identity_wm);
            JSVM_Value wm_proto = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, wm_ctor, "prototype", &wm_proto) == JSVM_OK && wm_proto) {
                capture_ref(ctx->env, wm_proto, "get", &ctx->ref_wm_get);
                capture_ref(ctx->env, wm_proto, "set", &ctx->ref_wm_set);
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
}

static void delete_ref_if_set(JSVM_Env env, JSVM_Ref *r) {
    if (*r) {
        (void)OH_JSVM_DeleteReference(env, *r);
        *r = NULL;
    }
}

JsvmContext *jsvm_context_new(JsvmRuntime *rt) {
    if (!rt || !rt->vm) return NULL;
    JsvmContext *ctx = (JsvmContext *)calloc(1, sizeof(JsvmContext));
    if (!ctx) return NULL;
    ctx->rt = rt;
    ctx->vm = rt->vm;
    ctx->next_identity = 1;

    if (OH_JSVM_OpenVMScope(ctx->vm, &ctx->vm_scope) != JSVM_OK) {
        free(ctx);
        return NULL;
    }
    if (OH_JSVM_CreateEnv(ctx->vm, 0, NULL, &ctx->env) != JSVM_OK || !ctx->env) {
        (void)OH_JSVM_CloseVMScope(ctx->vm, ctx->vm_scope);
        free(ctx);
        return NULL;
    }
    if (OH_JSVM_OpenEnvScope(ctx->env, &ctx->env_scope) != JSVM_OK) {
        (void)OH_JSVM_DestroyEnv(ctx->env);
        (void)OH_JSVM_CloseVMScope(ctx->vm, ctx->vm_scope);
        free(ctx);
        return NULL;
    }
    capture_intrinsics(ctx);
    rt->active_env = ctx->env;
    return ctx;
}

void jsvm_context_free(JsvmContext *ctx) {
    if (!ctx) return;
    if (ctx->rt && ctx->rt->active_env == ctx->env) ctx->rt->active_env = NULL;
    clear_pending_throw_storage(ctx);

    /* Free tracked promise entries first while env is alive. */
    JsvmPromiseEntry *pe = ctx->promises;
    ctx->promises = NULL;
    while (pe) {
        JsvmPromiseEntry *next = pe->next;
        if (pe->result) jsvm_free_value(ctx, pe->result);
        free(pe);
        pe = next;
    }

    /* Delete all remaining wrapped slots before tearing down Env. */
    struct JsvmValSlot *slot = ctx->slots_head;
    ctx->slots_head = NULL;
    while (slot) {
        struct JsvmValSlot *next = slot->next;
        if (slot->ref && ctx->env) (void)OH_JSVM_DeleteReference(ctx->env, slot->ref);
        free(slot);
        slot = next;
    }

    ctx->tearing_down = true;
    if (ctx->env) {
        delete_ref_if_set(ctx->env, &ctx->ref_json_parse);
        delete_ref_if_set(ctx->env, &ctx->ref_json_stringify);
        delete_ref_if_set(ctx->env, &ctx->ref_reflect_construct);
        delete_ref_if_set(ctx->env, &ctx->ref_object_keys);
        delete_ref_if_set(ctx->env, &ctx->ref_symbol_for);
        delete_ref_if_set(ctx->env, &ctx->ref_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_type_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_range_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_syntax_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_uri_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_eval_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_aggregate_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_map_entries);
        delete_ref_if_set(ctx->env, &ctx->ref_set_values);
        delete_ref_if_set(ctx->env, &ctx->ref_object_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_identity_wm);
        delete_ref_if_set(ctx->env, &ctx->ref_wm_get);
        delete_ref_if_set(ctx->env, &ctx->ref_wm_set);
        delete_ref_if_set(ctx->env, &ctx->ref_promise_then);
        delete_ref_if_set(ctx->env, &ctx->ref_orig_console);
        for (size_t i = 0; i < 5; i++) {
            delete_ref_if_set(ctx->env, &ctx->ref_orig_console_fns[i]);
        }
        delete_ref_if_set(ctx->env, &ctx->ref_noop_fn);

        if (ctx->env_scope) (void)OH_JSVM_CloseEnvScope(ctx->env, ctx->env_scope);
        (void)OH_JSVM_DestroyEnv(ctx->env);
    }
    if (ctx->vm && ctx->vm_scope) {
        (void)OH_JSVM_CloseVMScope(ctx->vm, ctx->vm_scope);
    }
    free(ctx);
}

void jsvm_context_set_opaque(JsvmContext *ctx, void *opaque_ptr) {
    if (ctx) ctx->opaque = opaque_ptr;
}

void *jsvm_context_get_opaque(JsvmContext *ctx) {
    return ctx ? ctx->opaque : NULL;
}

void jsvm_free_bytes(void *ptr) {
    free(ptr);
}

/* ---- Evaluation & microtasks ---- */

static JSVM_Status compile_and_run_internal(JsvmContext *ctx, const char *src, size_t src_len,
                                            const char *filename, size_t filename_len,
                                            JSVM_Value *out_val) {
    JSVM_Value js_src = NULL;
    JSVM_Status st = create_js_string_utf8(ctx->env, src, src_len, &js_src);
    if (st != JSVM_OK) return st;

    char *fname_z = NULL;
    if (filename && filename_len > 0) {
        fname_z = dup_bytes_nul(filename, filename_len);
    } else {
        fname_z = dup_bytes_nul("<eval>", 6);
    }
    JSVM_ScriptOrigin origin;
    memset(&origin, 0, sizeof(origin));
    origin.resourceName = fname_z ? fname_z : "<eval>";

    JSVM_Script script = NULL;
    st = OH_JSVM_CompileScriptWithOrigin(ctx->env, js_src, NULL, 0, true, NULL, &origin, &script);
    free(fname_z);
    if (st != JSVM_OK) return st;

    st = OH_JSVM_RunScript(ctx->env, script, out_val);
    return st;
}

JsvmEvalResult jsvm_eval(JsvmContext *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len, bool stringify_result) {
    JsvmEvalResult out = { NULL, 0, NULL, 0 };
    if (!ctx || !ctx->env) {
        out.err = dup_bytes_nul("no context", 10);
        out.err_len = out.err ? 10 : 0;
        return out;
    }
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) {
        out.err = dup_bytes_nul("Out of memory", 13);
        out.err_len = out.err ? 13 : 0;
        return out;
    }

    JSVM_Value val = NULL;
    JSVM_Status st = compile_and_run_internal(ctx, src, src_len, filename, filename_len, &val);
    if (st != JSVM_OK || val == NULL) {
        out.err = take_exception_string(ctx, &out.err_len);
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return out;
    }

    if (stringify_result) {
        JSVM_ValueType vt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, val, &vt) == JSVM_OK && vt != JSVM_UNDEFINED && vt != JSVM_NULL) {
            if (vt == JSVM_OBJECT || vt == JSVM_FUNCTION) {
                JSVM_Value json_str = NULL;
                if (OH_JSVM_JsonStringify(ctx->env, val, &json_str) == JSVM_OK && json_str != NULL) {
                    JSVM_ValueType jt = JSVM_UNDEFINED;
                    if (OH_JSVM_Typeof(ctx->env, json_str, &jt) == JSVM_OK && jt == JSVM_STRING) {
                        out.result = jsvm_val_to_utf8_raw(ctx, json_str, &out.result_len);
                    }
                } else {
                    clear_pending_js_exception(ctx);
                }
            } else {
                out.result = jsvm_val_to_utf8_raw(ctx, val, &out.result_len);
            }
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

void jsvm_eval_result_free(JsvmEvalResult r) {
    free(r.result);
    free(r.err);
}

JsvmValueResult jsvm_eval_value(JsvmContext *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len) {
    JsvmValueResult out = { NULL, NULL, 0 };
    if (!ctx || !ctx->env) {
        out.err = dup_bytes_nul("no context", 10);
        out.err_len = out.err ? 10 : 0;
        return out;
    }
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) {
        out.err = dup_bytes_nul("Out of memory", 13);
        out.err_len = out.err ? 13 : 0;
        return out;
    }
    JSVM_Value val = NULL;
    JSVM_Status st = compile_and_run_internal(ctx, src, src_len, filename, filename_len, &val);
    if (st != JSVM_OK || val == NULL) {
        capture_exception_value_and_text(ctx, &out.value, &out.err, &out.err_len);
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return out;
    }
    out.value = wrap(ctx, val);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

void jsvm_value_result_free_err(JsvmValueResult r) {
    free(r.err);
}

void jsvm_process_pending_jobs(JsvmContext *ctx) {
    if (!ctx || !ctx->vm) return;
    (void)OH_JSVM_PerformMicrotaskCheckpoint(ctx->vm);
}

/* ---- Values & Refs ---- */

JsvmValue jsvm_undefined(void) { return JSVM_SENTINEL_UNDEF; }
JsvmValue jsvm_null(void) { return JSVM_SENTINEL_NULL; }

JsvmValue jsvm_dup(JsvmContext *ctx, JsvmValue v) {
    (void)ctx;
    if (is_sentinel(v)) return v;
    v->refcount += 1;
    return v;
}

void jsvm_free_value(JsvmContext *ctx, JsvmValue v) {
    if (is_sentinel(v)) return;
    if (v->refcount > 1) {
        v->refcount -= 1;
        return;
    }
    if (ctx) {
        if (v->prev) v->prev->next = v->next;
        else if (ctx->slots_head == v) ctx->slots_head = v->next;
        if (v->next) v->next->prev = v->prev;
        if (!ctx->tearing_down && ctx->env && v->ref) {
            (void)OH_JSVM_DeleteReference(ctx->env, v->ref);
        }
    }
    free(v);
}

JsvmValue jsvm_new_bool(JsvmContext *ctx, bool v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_GetBoolean(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_int32(JsvmContext *ctx, int32_t v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateInt32(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_float64(JsvmContext *ctx, double v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateDouble(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_string(JsvmContext *ctx, const char *utf8, size_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (create_js_string_utf8(ctx->env, utf8, len, &jv) == JSVM_OK) res = wrap(ctx, jv);
    else clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_string_utf16(JsvmContext *ctx, const uint16_t *utf16, size_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    static const char16_t empty_u16 = 0;
    const char16_t *ptr = (utf16 && len > 0) ? (const char16_t *)utf16 : &empty_u16;
    if (OH_JSVM_CreateStringUtf16(ctx->env, ptr, len, &jv) == JSVM_OK) res = wrap(ctx, jv);
    else clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_object(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateObject(ctx->env, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_array(JsvmContext *ctx, uint32_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateArrayWithLength(ctx->env, len, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

/* ---- Type predicates ---- */

static bool query_typeof(JsvmContext *ctx, JsvmValue v, JSVM_ValueType *out_type) {
    if (!ctx || !ctx->env || !v) return false;
    if (v == JSVM_SENTINEL_UNDEF) { *out_type = JSVM_UNDEFINED; return true; }
    if (v == JSVM_SENTINEL_NULL) { *out_type = JSVM_NULL; return true; }
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool ok = unwrap(ctx, v, &jv) && OH_JSVM_Typeof(ctx->env, jv, out_type) == JSVM_OK;
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_is_undefined(JsvmContext *ctx, JsvmValue v) {
    if (v == NULL || v == JSVM_SENTINEL_UNDEF) return true;
    if (v == JSVM_SENTINEL_NULL) return false;
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_UNDEFINED;
}

bool jsvm_is_null(JsvmContext *ctx, JsvmValue v) {
    if (v == JSVM_SENTINEL_NULL) return true;
    if (v == NULL || v == JSVM_SENTINEL_UNDEF) return false;
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_NULL;
}

bool jsvm_is_bool(JsvmContext *ctx, JsvmValue v) {
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_BOOLEAN;
}

bool jsvm_is_number(JsvmContext *ctx, JsvmValue v) {
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_NUMBER;
}

bool jsvm_is_string(JsvmContext *ctx, JsvmValue v) {
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_STRING;
}

bool jsvm_is_symbol(JsvmContext *ctx, JsvmValue v) {
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_SYMBOL;
}

bool jsvm_is_object(JsvmContext *ctx, JsvmValue v) {
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && (t == JSVM_OBJECT || t == JSVM_FUNCTION);
}

bool jsvm_is_array(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsArray(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_is_function(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) {
        JSVM_ValueType t = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, jv, &t) == JSVM_OK && t == JSVM_FUNCTION) res = true;
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_is_constructor(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) {
        (void)OH_JSVM_IsConstructor(ctx->env, jv, &res);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

/* ---- Conversions ---- */

bool jsvm_to_bool(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || v == NULL || v == JSVM_SENTINEL_UNDEF || v == JSVM_SENTINEL_NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value bv = NULL;
        if (OH_JSVM_CoerceToBool(ctx->env, jv, &bv) == JSVM_OK && bv != NULL) {
            (void)OH_JSVM_GetValueBool(ctx->env, bv, &res);
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_to_int32(JsvmContext *ctx, JsvmValue v, int32_t *out) {
    if (!ctx || !ctx->env || !out || v == NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value nv = NULL;
        if (OH_JSVM_CoerceToNumber(ctx->env, jv, &nv) == JSVM_OK && nv != NULL) {
            ok = OH_JSVM_GetValueInt32(ctx->env, nv, out) == JSVM_OK;
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_to_float64(JsvmContext *ctx, JsvmValue v, double *out) {
    if (!ctx || !ctx->env || !out || v == NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value nv = NULL;
        if (OH_JSVM_CoerceToNumber(ctx->env, jv, &nv) == JSVM_OK && nv != NULL) {
            ok = OH_JSVM_GetValueDouble(ctx->env, nv, out) == JSVM_OK;
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

char *jsvm_value_to_utf8_n(JsvmContext *ctx, JsvmValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || !v) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    char *res = NULL;
    if (unwrap(ctx, v, &jv)) {
        res = jsvm_val_to_utf8_raw(ctx, jv, out_len);
        if (!res) clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

uint16_t *jsvm_value_to_utf16_n(JsvmContext *ctx, JsvmValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || !v) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    uint16_t *res = NULL;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value str_val = NULL;
        JSVM_ValueType vt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, jv, &vt) == JSVM_OK) {
            if (vt == JSVM_STRING) str_val = jv;
            else (void)OH_JSVM_CoerceToString(ctx->env, jv, &str_val);
        }
        if (str_val) {
            size_t len = 0;
            if (OH_JSVM_GetValueStringUtf16(ctx->env, str_val, NULL, 0, &len) == JSVM_OK) {
                uint16_t *buf = (uint16_t *)malloc((len + 1) * sizeof(uint16_t));
                if (buf) {
                    size_t copied = 0;
                    if (OH_JSVM_GetValueStringUtf16(ctx->env, str_val, (char16_t *)buf, len + 1, &copied) == JSVM_OK) {
                        if (out_len) *out_len = copied;
                        res = buf;
                    } else {
                        free(buf);
                    }
                }
            }
        }
        if (!res) clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

char *jsvm_json_stringify(JsvmContext *ctx, JsvmValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || !v || v == JSVM_SENTINEL_UNDEF) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    char *res = NULL;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value js_str = NULL;
        JSVM_Status st = JSVM_GENERIC_FAILURE;
        if (ctx->ref_json_stringify) {
            JSVM_Value fn = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_json_stringify, &fn) == JSVM_OK && fn) {
                JSVM_Value undef = NULL;
                (void)OH_JSVM_GetUndefined(ctx->env, &undef);
                st = OH_JSVM_CallFunction(ctx->env, undef, fn, 1, &jv, &js_str);
            }
        } else {
            st = OH_JSVM_JsonStringify(ctx->env, jv, &js_str);
        }
        if (st == JSVM_OK && js_str != NULL) {
            JSVM_ValueType jt = JSVM_UNDEFINED;
            if (OH_JSVM_Typeof(ctx->env, js_str, &jt) == JSVM_OK && jt == JSVM_STRING) {
                res = jsvm_val_to_utf8_raw(ctx, js_str, out_len);
            }
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_json_parse(JsvmContext *ctx, const char *utf8, size_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value js_str = NULL;
    JsvmValue res = NULL;
    if (create_js_string_utf8(ctx->env, utf8, len, &js_str) == JSVM_OK && js_str != NULL) {
        JSVM_Value parsed = NULL;
        JSVM_Status st = JSVM_GENERIC_FAILURE;
        if (ctx->ref_json_parse) {
            JSVM_Value fn = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_json_parse, &fn) == JSVM_OK && fn) {
                JSVM_Value undef = NULL;
                (void)OH_JSVM_GetUndefined(ctx->env, &undef);
                st = OH_JSVM_CallFunction(ctx->env, undef, fn, 1, &js_str, &parsed);
            }
        } else {
            st = OH_JSVM_JsonParse(ctx->env, js_str, &parsed);
        }
        if (st == JSVM_OK && parsed != NULL) {
            res = wrap(ctx, parsed);
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

/* ---- Properties, Arrays, Symbols, Call ---- */

JsvmValue jsvm_get_global(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value g = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_GetGlobal(ctx->env, &g) == JSVM_OK && g) res = wrap(ctx, g);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_get_property(JsvmContext *ctx, JsvmValue obj, const char *key) {
    if (!ctx || !ctx->env || !obj || !key || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jo = NULL;
    JsvmValue res = NULL;
    if (unwrap(ctx, obj, &jo)) {
        JSVM_Value jk = NULL;
        JSVM_Value jv = NULL;
        if (create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK &&
            OH_JSVM_GetProperty(ctx->env, jo, jk, &jv) == JSVM_OK && jv != NULL) {
            res = wrap(ctx, jv);
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_set_property(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val) {
    if (!ctx || !ctx->env || !obj || !key || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jo = NULL;
    JSVM_Value jv = NULL;
    JSVM_Value jk = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo) && unwrap(ctx, val, &jv) &&
        create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        ok = OH_JSVM_SetProperty(ctx->env, jo, jk, jv) == JSVM_OK;
        if (!ok) clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_has_property(JsvmContext *ctx, JsvmValue obj, const char *key) {
    if (!ctx || !ctx->env || !obj || !key || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jo = NULL;
    JSVM_Value jk = NULL;
    bool res = false;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        if (OH_JSVM_HasProperty(ctx->env, jo, jk, &res) != JSVM_OK) {
            clear_pending_js_exception(ctx);
            res = false;
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_get_index(JsvmContext *ctx, JsvmValue obj, uint32_t index) {
    if (!ctx || !ctx->env || !obj || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jo = NULL;
    JsvmValue res = NULL;
    if (unwrap(ctx, obj, &jo)) {
        JSVM_Value jv = NULL;
        if (OH_JSVM_GetElement(ctx->env, jo, index, &jv) == JSVM_OK && jv != NULL) {
            res = wrap(ctx, jv);
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_set_index(JsvmContext *ctx, JsvmValue obj, uint32_t index, JsvmValue val) {
    if (!ctx || !ctx->env || !obj || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jo = NULL;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo) && unwrap(ctx, val, &jv)) {
        ok = OH_JSVM_SetElement(ctx->env, jo, index, jv) == JSVM_OK;
        if (!ok) clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_get_length(JsvmContext *ctx, JsvmValue obj, uint32_t *out_len) {
    if (!ctx || !ctx->env || !out_len || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jo = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo)) {
        JSVM_ValueType vt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, jo, &vt) == JSVM_OK &&
            (vt == JSVM_OBJECT || vt == JSVM_FUNCTION || vt == JSVM_STRING)) {
            bool is_arr = false;
            if (OH_JSVM_IsArray(ctx->env, jo, &is_arr) == JSVM_OK && is_arr) {
                ok = OH_JSVM_GetArrayLength(ctx->env, jo, out_len) == JSVM_OK;
            } else {
                JSVM_Value lk = NULL;
                JSVM_Value lv = NULL;
                if (create_js_string_utf8(ctx->env, "length", 6, &lk) == JSVM_OK &&
                    OH_JSVM_GetProperty(ctx->env, jo, lk, &lv) == JSVM_OK && lv != NULL) {
                    JSVM_ValueType lt = JSVM_UNDEFINED;
                    if (OH_JSVM_Typeof(ctx->env, lv, &lt) == JSVM_OK && lt == JSVM_NUMBER) {
                        double d = 0.0;
                        if (OH_JSVM_GetValueDouble(ctx->env, lv, &d) == JSVM_OK && isfinite(d) && d >= 0.0 && d <= 4294967295.0) {
                            *out_len = (uint32_t)d;
                            ok = true;
                        }
                    }
                }
            }
            if (!ok) clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_set_length(JsvmContext *ctx, JsvmValue obj, uint32_t length) {
    if (!ctx || !ctx->env || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jo = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo)) {
        JSVM_Value lv = NULL;
        if (OH_JSVM_CreateUint32(ctx->env, length, &lv) == JSVM_OK &&
            OH_JSVM_SetNamedProperty(ctx->env, jo, "length", lv) == JSVM_OK) {
            ok = true;
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_define_data_property(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val, bool writable) {
    if (!ctx || !ctx->env || !key || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jo = NULL;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo) && unwrap(ctx, val, &jv)) {
        JSVM_Value jk = NULL;
        if (create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
            JSVM_PropertyDescriptor desc;
            memset(&desc, 0, sizeof(desc));
            desc.name = jk;
            desc.value = jv;
            desc.attributes = (JSVM_PropertyAttributes)((writable ? JSVM_WRITABLE : 0) | JSVM_ENUMERABLE | JSVM_CONFIGURABLE);
            ok = OH_JSVM_DefineProperties(ctx->env, jo, 1, &desc) == JSVM_OK;
            if (!ok) clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_strict_equal(JsvmContext *ctx, JsvmValue a, JsvmValue b) {
    if (!ctx || !ctx->env || !a || !b) return false;
    if (is_sentinel(a) || is_sentinel(b)) return a == b;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value ja = NULL;
    JSVM_Value jb = NULL;
    bool eq = false;
    if (unwrap(ctx, a, &ja) && unwrap(ctx, b, &jb)) {
        (void)OH_JSVM_StrictEquals(ctx->env, ja, jb, &eq);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return eq;
}

JsvmValue jsvm_new_symbol(JsvmContext *ctx, const char *desc, size_t desc_len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value js_desc = NULL;
    JsvmValue res = NULL;
    if (create_js_string_utf8(ctx->env, desc, desc_len, &js_desc) == JSVM_OK) {
        JSVM_Value sym = NULL;
        if (OH_JSVM_CreateSymbol(ctx->env, js_desc, &sym) == JSVM_OK) res = wrap(ctx, sym);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_symbol_for(JsvmContext *ctx, const char *key, size_t key_len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jk = NULL;
    JsvmValue res = NULL;
    if (create_js_string_utf8(ctx->env, key, key_len, &jk) == JSVM_OK) {
        JSVM_Value sym = NULL;
        JSVM_Status st = JSVM_GENERIC_FAILURE;
        if (ctx->ref_symbol_for) {
            JSVM_Value fn = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_symbol_for, &fn) == JSVM_OK && fn) {
                JSVM_Value undef = NULL;
                (void)OH_JSVM_GetUndefined(ctx->env, &undef);
                st = OH_JSVM_CallFunction(ctx->env, undef, fn, 1, &jk, &sym);
            }
        } else {
            st = OH_JSVM_SymbolFor(ctx->env, key ? key : "", key_len, &sym);
        }
        if (st == JSVM_OK && sym) res = wrap(ctx, sym);
        else clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_call(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, const JsvmValue *args, size_t argc, char **out_err, size_t *out_err_len) {
    if (out_err) *out_err = NULL;
    if (out_err_len) *out_err_len = 0;
    if (!ctx || !ctx->env || is_sentinel(fn_val)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;

    JSVM_Value jfn = NULL;
    JSVM_Value jthis = NULL;
    JsvmValue res = NULL;
    if (!unwrap(ctx, fn_val, &jfn) || !unwrap(ctx, this_val, &jthis)) {
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return NULL;
    }

    JSVM_Value stack_args[16];
    JSVM_Value *jargs = stack_args;
    if (argc > 16) {
        jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
        if (!jargs) {
            (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
            return NULL;
        }
    }
    bool args_ok = true;
    for (size_t i = 0; i < argc; i++) {
        if (!unwrap(ctx, args[i], &jargs[i])) {
            args_ok = false;
            break;
        }
    }
    if (args_ok) {
        JSVM_Value jres = NULL;
        JSVM_Status st = OH_JSVM_CallFunction(ctx->env, jthis, jfn, argc, argc > 0 ? jargs : NULL, &jres);
        if (st == JSVM_OK && jres != NULL) {
            res = wrap(ctx, jres);
        } else {
            if (out_err) {
                *out_err = take_exception_string(ctx, out_err_len);
            } else {
                clear_pending_js_exception(ctx);
            }
        }
    }
    if (jargs != stack_args) free(jargs);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

/* ---- Date, BigInt, Map, Set ---- */

bool jsvm_is_date(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsDate(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_date_to_ms(JsvmContext *ctx, JsvmValue v, int64_t *out) {
    if (!ctx || !ctx->env || !out || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        double ms = 0.0;
        if (OH_JSVM_GetDateValue(ctx->env, jv, &ms) == JSVM_OK && isfinite(ms)) {
            *out = (int64_t)ms;
            ok = true;
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

JsvmValue jsvm_new_date(JsvmContext *ctx, int64_t ms) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateDate(ctx->env, (double)ms, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_is_bigint(JsvmContext *ctx, JsvmValue v) {
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_BIGINT;
}

JsvmValue jsvm_new_bigint_i64(JsvmContext *ctx, int64_t v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateBigintInt64(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_bigint_u64(JsvmContext *ctx, uint64_t v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateBigintUint64(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_bigint_to_i64(JsvmContext *ctx, JsvmValue v, int64_t *out) {
    if (!ctx || !ctx->env || !out || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        bool lossless = false;
        if (OH_JSVM_GetValueBigintInt64(ctx->env, jv, out, &lossless) == JSVM_OK && lossless) ok = true;
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_bigint_to_u64(JsvmContext *ctx, JsvmValue v, uint64_t *out) {
    if (!ctx || !ctx->env || !out || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        bool lossless = false;
        if (OH_JSVM_GetValueBigintUint64(ctx->env, jv, out, &lossless) == JSVM_OK && lossless) ok = true;
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_is_map(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsMap(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_is_set(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsSet(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_map(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateMap(ctx->env, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_set(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateSet(ctx->env, &jv) == JSVM_OK) res = wrap(ctx, jv);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_map_set(JsvmContext *ctx, JsvmValue map, JsvmValue key, JsvmValue val) {
    if (!ctx || !ctx->env || is_sentinel(map)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jm = NULL;
    JSVM_Value jk = NULL;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, map, &jm) && unwrap(ctx, key, &jk) && unwrap(ctx, val, &jv)) {
        bool is_m = false;
        if (OH_JSVM_IsMap(ctx->env, jm, &is_m) == JSVM_OK && is_m) {
            JSVM_Value set_fn = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, jm, "set", &set_fn) == JSVM_OK && set_fn) {
                JSVM_Value args[2] = { jk, jv };
                JSVM_Value ignored = NULL;
                ok = OH_JSVM_CallFunction(ctx->env, jm, set_fn, 2, args, &ignored) == JSVM_OK;
                if (!ok) clear_pending_js_exception(ctx);
            }
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_set_add(JsvmContext *ctx, JsvmValue set, JsvmValue val) {
    if (!ctx || !ctx->env || is_sentinel(set)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value js = NULL;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, set, &js) && unwrap(ctx, val, &jv)) {
        bool is_s = false;
        if (OH_JSVM_IsSet(ctx->env, js, &is_s) == JSVM_OK && is_s) {
            JSVM_Value add_fn = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, js, "add", &add_fn) == JSVM_OK && add_fn) {
                JSVM_Value ignored = NULL;
                ok = OH_JSVM_CallFunction(ctx->env, js, add_fn, 1, &jv, &ignored) == JSVM_OK;
                if (!ok) clear_pending_js_exception(ctx);
            }
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

static size_t collection_size(JsvmContext *ctx, JsvmValue v, bool want_map) {
    if (!ctx || !ctx->env || is_sentinel(v)) return 0;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return 0;
    JSVM_Value jv = NULL;
    size_t out = 0;
    if (unwrap(ctx, v, &jv)) {
        bool match = false;
        JSVM_Status chk = want_map ? OH_JSVM_IsMap(ctx->env, jv, &match) : OH_JSVM_IsSet(ctx->env, jv, &match);
        if (chk == JSVM_OK && match) {
            JSVM_Value sv = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, jv, "size", &sv) == JSVM_OK && sv) {
                double d = 0.0;
                if (OH_JSVM_GetValueDouble(ctx->env, sv, &d) == JSVM_OK && isfinite(d) && d >= 0.0) {
                    out = (size_t)d;
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

size_t jsvm_map_size(JsvmContext *ctx, JsvmValue map) { return collection_size(ctx, map, true); }
size_t jsvm_set_size(JsvmContext *ctx, JsvmValue set) { return collection_size(ctx, set, false); }

char *jsvm_map_to_json(JsvmContext *ctx, JsvmValue map, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || is_sentinel(map)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jm = NULL;
    char *res = NULL;
    if (unwrap(ctx, map, &jm)) {
        bool is_m = false;
        if (OH_JSVM_IsMap(ctx->env, jm, &is_m) == JSVM_OK && is_m && ctx->ref_map_entries && ctx->ref_json_stringify) {
            JSVM_Value fn_entries = NULL;
            JSVM_Value fn_str = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_map_entries, &fn_entries) == JSVM_OK &&
                OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_json_stringify, &fn_str) == JSVM_OK) {
                JSVM_Value iter = NULL;
                if (OH_JSVM_CallFunction(ctx->env, jm, fn_entries, 0, NULL, &iter) == JSVM_OK && iter) {
                    JSVM_Value arr = NULL;
                    if (OH_JSVM_CreateArray(ctx->env, &arr) == JSVM_OK && arr) {
                        JSVM_Value next_fn = NULL;
                        (void)OH_JSVM_GetNamedProperty(ctx->env, iter, "next", &next_fn);
                        uint32_t idx = 0;
                        while (next_fn) {
                            JSVM_Value step = NULL;
                            if (OH_JSVM_CallFunction(ctx->env, iter, next_fn, 0, NULL, &step) != JSVM_OK || !step) break;
                            JSVM_Value done_v = NULL;
                            bool done = true;
                            if (OH_JSVM_GetNamedProperty(ctx->env, step, "done", &done_v) == JSVM_OK && done_v) {
                                (void)OH_JSVM_GetValueBool(ctx->env, done_v, &done);
                            }
                            if (done) break;
                            JSVM_Value val_v = NULL;
                            if (OH_JSVM_GetNamedProperty(ctx->env, step, "value", &val_v) == JSVM_OK && val_v) {
                                (void)OH_JSVM_SetElement(ctx->env, arr, idx++, val_v);
                            }
                        }
                        JSVM_Value undef = NULL;
                        JSVM_Value json_v = NULL;
                        (void)OH_JSVM_GetUndefined(ctx->env, &undef);
                        if (OH_JSVM_CallFunction(ctx->env, undef, fn_str, 1, &arr, &json_v) == JSVM_OK && json_v) {
                            res = jsvm_val_to_utf8_raw(ctx, json_v, out_len);
                        }
                    }
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

char *jsvm_set_to_json(JsvmContext *ctx, JsvmValue set, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || is_sentinel(set)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value js = NULL;
    char *res = NULL;
    if (unwrap(ctx, set, &js)) {
        bool is_s = false;
        if (OH_JSVM_IsSet(ctx->env, js, &is_s) == JSVM_OK && is_s && ctx->ref_set_values && ctx->ref_json_stringify) {
            JSVM_Value fn_vals = NULL;
            JSVM_Value fn_str = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_set_values, &fn_vals) == JSVM_OK &&
                OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_json_stringify, &fn_str) == JSVM_OK) {
                JSVM_Value iter = NULL;
                if (OH_JSVM_CallFunction(ctx->env, js, fn_vals, 0, NULL, &iter) == JSVM_OK && iter) {
                    JSVM_Value arr = NULL;
                    if (OH_JSVM_CreateArray(ctx->env, &arr) == JSVM_OK && arr) {
                        JSVM_Value next_fn = NULL;
                        (void)OH_JSVM_GetNamedProperty(ctx->env, iter, "next", &next_fn);
                        uint32_t idx = 0;
                        while (next_fn) {
                            JSVM_Value step = NULL;
                            if (OH_JSVM_CallFunction(ctx->env, iter, next_fn, 0, NULL, &step) != JSVM_OK || !step) break;
                            JSVM_Value done_v = NULL;
                            bool done = true;
                            if (OH_JSVM_GetNamedProperty(ctx->env, step, "done", &done_v) == JSVM_OK && done_v) {
                                (void)OH_JSVM_GetValueBool(ctx->env, done_v, &done);
                            }
                            if (done) break;
                            JSVM_Value val_v = NULL;
                            if (OH_JSVM_GetNamedProperty(ctx->env, step, "value", &val_v) == JSVM_OK && val_v) {
                                (void)OH_JSVM_SetElement(ctx->env, arr, idx++, val_v);
                            }
                        }
                        JSVM_Value undef = NULL;
                        JSVM_Value json_v = NULL;
                        (void)OH_JSVM_GetUndefined(ctx->env, &undef);
                        if (OH_JSVM_CallFunction(ctx->env, undef, fn_str, 1, &arr, &json_v) == JSVM_OK && json_v) {
                            res = jsvm_val_to_utf8_raw(ctx, json_v, out_len);
                        }
                    }
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_map_from_json(JsvmContext *ctx, const char *json, size_t len) {
    JsvmValue parsed = jsvm_json_parse(ctx, json, len);
    if (!parsed) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) {
        jsvm_free_value(ctx, parsed);
        return NULL;
    }
    JSVM_Value jarr = NULL;
    JsvmValue out = NULL;
    if (unwrap(ctx, parsed, &jarr)) {
        bool is_arr = false;
        if (OH_JSVM_IsArray(ctx->env, jarr, &is_arr) == JSVM_OK && is_arr) {
            JSVM_Value jm = NULL;
            if (OH_JSVM_CreateMap(ctx->env, &jm) == JSVM_OK && jm) {
                JSVM_Value set_fn = NULL;
                (void)OH_JSVM_GetNamedProperty(ctx->env, jm, "set", &set_fn);
                uint32_t count = 0;
                (void)OH_JSVM_GetArrayLength(ctx->env, jarr, &count);
                for (uint32_t i = 0; i < count && set_fn; i++) {
                    JSVM_Value pair = NULL;
                    if (OH_JSVM_GetElement(ctx->env, jarr, i, &pair) != JSVM_OK || !pair) continue;
                    JSVM_Value k = NULL, v = NULL;
                    (void)OH_JSVM_GetElement(ctx->env, pair, 0, &k);
                    (void)OH_JSVM_GetElement(ctx->env, pair, 1, &v);
                    JSVM_Value args[2] = { k, v };
                    JSVM_Value ignored = NULL;
                    (void)OH_JSVM_CallFunction(ctx->env, jm, set_fn, 2, args, &ignored);
                }
                out = wrap(ctx, jm);
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    jsvm_free_value(ctx, parsed);
    return out;
}

JsvmValue jsvm_new_set_from_json(JsvmContext *ctx, const char *json, size_t len) {
    JsvmValue parsed = jsvm_json_parse(ctx, json, len);
    if (!parsed) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) {
        jsvm_free_value(ctx, parsed);
        return NULL;
    }
    JSVM_Value jarr = NULL;
    JsvmValue out = NULL;
    if (unwrap(ctx, parsed, &jarr)) {
        bool is_arr = false;
        if (OH_JSVM_IsArray(ctx->env, jarr, &is_arr) == JSVM_OK && is_arr) {
            JSVM_Value js = NULL;
            if (OH_JSVM_CreateSet(ctx->env, &js) == JSVM_OK && js) {
                JSVM_Value add_fn = NULL;
                (void)OH_JSVM_GetNamedProperty(ctx->env, js, "add", &add_fn);
                uint32_t count = 0;
                (void)OH_JSVM_GetArrayLength(ctx->env, jarr, &count);
                for (uint32_t i = 0; i < count && add_fn; i++) {
                    JSVM_Value elem = NULL;
                    if (OH_JSVM_GetElement(ctx->env, jarr, i, &elem) != JSVM_OK || !elem) continue;
                    JSVM_Value ignored = NULL;
                    (void)OH_JSVM_CallFunction(ctx->env, js, add_fn, 1, &elem, &ignored);
                }
                out = wrap(ctx, js);
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    jsvm_free_value(ctx, parsed);
    return out;
}

bool jsvm_map_foreach(JsvmContext *ctx, JsvmValue map, void *cb_ctx, JsvmMapForEachFn cb) {
    if (!ctx || !ctx->env || !cb || is_sentinel(map) || !ctx->ref_map_entries) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jm = NULL;
    bool ok = false;
    if (unwrap(ctx, map, &jm)) {
        bool is_m = false;
        if (OH_JSVM_IsMap(ctx->env, jm, &is_m) == JSVM_OK && is_m) {
            JSVM_Value fn_entries = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_map_entries, &fn_entries) == JSVM_OK && fn_entries) {
                JSVM_Value iter = NULL;
                if (OH_JSVM_CallFunction(ctx->env, jm, fn_entries, 0, NULL, &iter) == JSVM_OK && iter) {
                    JSVM_Value next_fn = NULL;
                    (void)OH_JSVM_GetNamedProperty(ctx->env, iter, "next", &next_fn);
                    ok = true;
                    while (next_fn) {
                        JSVM_Value step = NULL;
                        if (OH_JSVM_CallFunction(ctx->env, iter, next_fn, 0, NULL, &step) != JSVM_OK || !step) { ok = false; break; }
                        JSVM_Value done_v = NULL;
                        bool done = true;
                        if (OH_JSVM_GetNamedProperty(ctx->env, step, "done", &done_v) == JSVM_OK && done_v) {
                            (void)OH_JSVM_GetValueBool(ctx->env, done_v, &done);
                        }
                        if (done) break;
                        JSVM_Value pair = NULL;
                        if (OH_JSVM_GetNamedProperty(ctx->env, step, "value", &pair) == JSVM_OK && pair) {
                            JSVM_Value jk = NULL, jv = NULL;
                            (void)OH_JSVM_GetElement(ctx->env, pair, 0, &jk);
                            (void)OH_JSVM_GetElement(ctx->env, pair, 1, &jv);
                            JsvmValue wk = wrap(ctx, jk);
                            JsvmValue wv = wrap(ctx, jv);
                            bool keep_going = cb(ctx, cb_ctx, wk, wv);
                            jsvm_free_value(ctx, wk);
                            jsvm_free_value(ctx, wv);
                            if (!keep_going) break;
                        }
                    }
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_set_foreach(JsvmContext *ctx, JsvmValue set, void *cb_ctx, JsvmSetForEachFn cb) {
    if (!ctx || !ctx->env || !cb || is_sentinel(set) || !ctx->ref_set_values) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value js = NULL;
    bool ok = false;
    if (unwrap(ctx, set, &js)) {
        bool is_s = false;
        if (OH_JSVM_IsSet(ctx->env, js, &is_s) == JSVM_OK && is_s) {
            JSVM_Value fn_vals = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_set_values, &fn_vals) == JSVM_OK && fn_vals) {
                JSVM_Value iter = NULL;
                if (OH_JSVM_CallFunction(ctx->env, js, fn_vals, 0, NULL, &iter) == JSVM_OK && iter) {
                    JSVM_Value next_fn = NULL;
                    (void)OH_JSVM_GetNamedProperty(ctx->env, iter, "next", &next_fn);
                    ok = true;
                    while (next_fn) {
                        JSVM_Value step = NULL;
                        if (OH_JSVM_CallFunction(ctx->env, iter, next_fn, 0, NULL, &step) != JSVM_OK || !step) { ok = false; break; }
                        JSVM_Value done_v = NULL;
                        bool done = true;
                        if (OH_JSVM_GetNamedProperty(ctx->env, step, "done", &done_v) == JSVM_OK && done_v) {
                            (void)OH_JSVM_GetValueBool(ctx->env, done_v, &done);
                        }
                        if (done) break;
                        JSVM_Value elem = NULL;
                        if (OH_JSVM_GetNamedProperty(ctx->env, step, "value", &elem) == JSVM_OK && elem) {
                            JsvmValue wv = wrap(ctx, elem);
                            bool keep_going = cb(ctx, cb_ctx, wv);
                            jsvm_free_value(ctx, wv);
                            if (!keep_going) break;
                        }
                    }
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

/* ---- Buffers: ArrayBuffer, TypedArray, DataView ---- */

bool jsvm_is_array_buffer(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsArraybuffer(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_is_typed_array(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsTypedarray(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_is_data_view(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsDataview(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_array_buffer_copy(JsvmContext *ctx, const uint8_t *bytes, size_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    void *data = NULL;
    JSVM_Value ab = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateArraybuffer(ctx->env, len, &data, &ab) == JSVM_OK && ab) {
        if (len > 0 && bytes && data) memcpy(data, bytes, len);
        res = wrap(ctx, ab);
    } else {
        clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

typedef void (*JsvmFinalizeAbFn)(void *data, void *hint, bool copied);
typedef JSVM_Status (*CreateAbExternalFn)(JSVM_Env env, void *externalData, size_t byteLength,
                                          JsvmFinalizeAbFn finalizeCb, void *finalizeHint,
                                          bool *copied, JSVM_Value *result);

static void external_ab_finalize(void *data, void *hint, bool copied) {
    (void)data;
    (void)copied;
    JsvmBufferBox *box = (JsvmBufferBox *)hint;
    if (!box) return;
    if (box->deleter) box->deleter(box->user_data);
    free(box);
}

JsvmValue jsvm_new_array_buffer_no_copy(JsvmContext *ctx, uint8_t *bytes, size_t len, JsvmBufferDeleter deleter, void *user_data) {
    if (!ctx || !ctx->env) {
        if (deleter) deleter(user_data);
        return NULL;
    }
    static CreateAbExternalFn ext_ab_fn = NULL;
    static bool ext_ab_resolved = false;
    if (!ext_ab_resolved) {
        ext_ab_fn = (CreateAbExternalFn)dlsym(RTLD_DEFAULT, "OH_JSVM_CreateArrayBufferFromExternalMemory");
        ext_ab_resolved = true;
    }

    if (ext_ab_fn && (((uintptr_t)bytes & 7u) == 0 || len == 0)) {
        JSVM_HandleScope hs = NULL;
        if (OH_JSVM_OpenHandleScope(ctx->env, &hs) == JSVM_OK) {
            JsvmBufferBox *box = (JsvmBufferBox *)calloc(1, sizeof(JsvmBufferBox));
            if (box) {
                box->deleter = deleter;
                box->user_data = user_data;
                box->external_ptr = bytes;
                bool copied = false;
                JSVM_Value ab = NULL;
                if (ext_ab_fn(ctx->env, bytes, len, external_ab_finalize, box, &copied, &ab) == JSVM_OK && ab) {
                    JsvmValue res = wrap(ctx, ab);
                    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
                    return res;
                }
                clear_pending_js_exception(ctx);
                free(box);
            }
            (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        }
    }

    /* Fallback: copy into engine-managed ArrayBuffer and release caller memory on GC or immediately. */
    JsvmValue ab = jsvm_new_array_buffer_copy(ctx, bytes, len);
    if (deleter) deleter(user_data);
    return ab;
}

uint8_t *jsvm_array_buffer_data(JsvmContext *ctx, JsvmValue ab, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || is_sentinel(ab)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jab = NULL;
    uint8_t *res = NULL;
    if (unwrap(ctx, ab, &jab)) {
        bool is_ab = false;
        bool detached = false;
        if (OH_JSVM_IsArraybuffer(ctx->env, jab, &is_ab) == JSVM_OK && is_ab &&
            OH_JSVM_IsDetachedArraybuffer(ctx->env, jab, &detached) == JSVM_OK && !detached) {
            void *data = NULL;
            size_t len = 0;
            if (OH_JSVM_GetArraybufferInfo(ctx->env, jab, &data, &len) == JSVM_OK) {
                if (out_len) *out_len = len;
                static uint8_t empty_sentinel = 0;
                res = (len == 0 && !data) ? &empty_sentinel : (uint8_t *)data;
            }
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_typed_array(JsvmContext *ctx, JsvmValue ab, int kind, size_t byte_offset, size_t length) {
    if (!ctx || !ctx->env || is_sentinel(ab) || kind < 0 || kind > 10) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jab = NULL;
    JsvmValue res = NULL;
    if (unwrap(ctx, ab, &jab)) {
        JSVM_Value ta = NULL;
        if (OH_JSVM_CreateTypedarray(ctx->env, (JSVM_TypedarrayType)kind, length, jab, byte_offset, &ta) == JSVM_OK && ta) {
            res = wrap(ctx, ta);
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

static size_t typed_array_elem_size(JSVM_TypedarrayType t) {
    switch (t) {
        case JSVM_INT8_ARRAY:
        case JSVM_UINT8_ARRAY:
        case JSVM_UINT8_CLAMPED_ARRAY: return 1;
        case JSVM_INT16_ARRAY:
        case JSVM_UINT16_ARRAY: return 2;
        case JSVM_INT32_ARRAY:
        case JSVM_UINT32_ARRAY:
        case JSVM_FLOAT32_ARRAY: return 4;
        case JSVM_FLOAT64_ARRAY:
        case JSVM_BIGINT64_ARRAY:
        case JSVM_BIGUINT64_ARRAY: return 8;
        default: return 0;
    }
}

uint8_t *jsvm_typed_array_data(JsvmContext *ctx, JsvmValue ta, size_t *byte_offset, size_t *byte_length, int *kind) {
    if (byte_offset) *byte_offset = 0;
    if (byte_length) *byte_length = 0;
    if (kind) *kind = 0;
    if (!ctx || !ctx->env || is_sentinel(ta)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jta = NULL;
    uint8_t *res = NULL;
    if (unwrap(ctx, ta, &jta)) {
        bool is_ta = false;
        if (OH_JSVM_IsTypedarray(ctx->env, jta, &is_ta) == JSVM_OK && is_ta) {
            JSVM_TypedarrayType ttype = JSVM_UINT8_ARRAY;
            size_t len = 0;
            void *data = NULL;
            JSVM_Value ab = NULL;
            size_t off = 0;
            if (OH_JSVM_GetTypedarrayInfo(ctx->env, jta, &ttype, &len, &data, &ab, &off) == JSVM_OK) {
                bool detached = false;
                if (ab && OH_JSVM_IsDetachedArraybuffer(ctx->env, ab, &detached) == JSVM_OK && !detached) {
                    size_t es = typed_array_elem_size(ttype);
                    size_t blen = len * es;
                    if (byte_offset) *byte_offset = off;
                    if (byte_length) *byte_length = blen;
                    if (kind) *kind = (int)ttype;
                    static uint8_t empty_sentinel = 0;
                    res = (blen == 0 && !data) ? &empty_sentinel : (uint8_t *)data;
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

JsvmValue jsvm_new_data_view(JsvmContext *ctx, JsvmValue ab, size_t byte_offset, size_t byte_length) {
    if (!ctx || !ctx->env || is_sentinel(ab)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jab = NULL;
    JsvmValue res = NULL;
    if (unwrap(ctx, ab, &jab)) {
        JSVM_Value dv = NULL;
        if (OH_JSVM_CreateDataview(ctx->env, byte_length, jab, byte_offset, &dv) == JSVM_OK && dv) {
            res = wrap(ctx, dv);
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

uint8_t *jsvm_data_view_data(JsvmContext *ctx, JsvmValue dv, size_t *byte_offset, size_t *byte_length, size_t *buffer_byte_length) {
    if (byte_offset) *byte_offset = 0;
    if (byte_length) *byte_length = 0;
    if (buffer_byte_length) *buffer_byte_length = 0;
    if (!ctx || !ctx->env || is_sentinel(dv)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jdv = NULL;
    uint8_t *res = NULL;
    if (unwrap(ctx, dv, &jdv)) {
        bool is_dv = false;
        if (OH_JSVM_IsDataview(ctx->env, jdv, &is_dv) == JSVM_OK && is_dv) {
            size_t blen = 0;
            void *view_data = NULL;
            JSVM_Value ab = NULL;
            size_t off = 0;
            if (OH_JSVM_GetDataviewInfo(ctx->env, jdv, &blen, &view_data, &ab, &off) == JSVM_OK && ab) {
                bool detached = false;
                if (OH_JSVM_IsDetachedArraybuffer(ctx->env, ab, &detached) == JSVM_OK && !detached) {
                    void *ab_data = NULL;
                    size_t ab_len = 0;
                    if (OH_JSVM_GetArraybufferInfo(ctx->env, ab, &ab_data, &ab_len) == JSVM_OK) {
                        if (off <= ab_len && blen <= ab_len - off) {
                            if (byte_offset) *byte_offset = off;
                            if (byte_length) *byte_length = blen;
                            if (buffer_byte_length) *buffer_byte_length = ab_len;
                            static uint8_t empty_sentinel = 0;
                            res = (ab_len == 0 && !ab_data) ? &empty_sentinel : (uint8_t *)ab_data;
                        }
                    }
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

uint64_t jsvm_object_identity(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return 0;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return 0;
    JSVM_Value jv = NULL;
    uint64_t id = 0;
    if (unwrap(ctx, v, &jv)) {
        JSVM_ValueType vt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, jv, &vt) == JSVM_OK &&
            (vt == JSVM_OBJECT || vt == JSVM_FUNCTION) &&
            ctx->ref_identity_wm && ctx->ref_wm_get && ctx->ref_wm_set) {
            JSVM_Value wm = NULL, fn_get = NULL, fn_set = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_identity_wm, &wm) == JSVM_OK && wm &&
                OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_wm_get, &fn_get) == JSVM_OK && fn_get &&
                OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_wm_set, &fn_set) == JSVM_OK && fn_set) {
                JSVM_Value existing = NULL;
                if (OH_JSVM_CallFunction(ctx->env, wm, fn_get, 1, &jv, &existing) == JSVM_OK && existing) {
                    JSVM_ValueType et = JSVM_UNDEFINED;
                    if (OH_JSVM_Typeof(ctx->env, existing, &et) == JSVM_OK && et == JSVM_NUMBER) {
                        double d = 0.0;
                        if (OH_JSVM_GetValueDouble(ctx->env, existing, &d) == JSVM_OK && isfinite(d) && d > 0.0) {
                            id = (uint64_t)d;
                        }
                    }
                }
                if (id == 0) {
                    uint64_t fresh = ctx->next_identity++;
                    JSVM_Value num = NULL;
                    if (OH_JSVM_CreateDouble(ctx->env, (double)fresh, &num) == JSVM_OK && num) {
                        JSVM_Value args[2] = { jv, num };
                        JSVM_Value ignored = NULL;
                        if (OH_JSVM_CallFunction(ctx->env, wm, fn_set, 2, args, &ignored) == JSVM_OK) {
                            id = fresh;
                        }
                    }
                }
            }
        }
        if (id == 0) id = (uint64_t)(uintptr_t)v;
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return id;
}

/* ---- Native Functions & Exceptions ---- */

static void native_cb_finalize(JSVM_Env env, void *finalizeData, void *finalizeHint) {
    (void)env;
    (void)finalizeHint;
    JsvmNativeCbBox *box = (JsvmNativeCbBox *)finalizeData;
    if (!box) return;
    if (box->free_ud) box->free_ud(box->ctx, box->user_data);
    free(box);
}

static JSVM_Value invoke_native_trampoline(JSVM_Env env, JSVM_CallbackInfo info, JsvmContext *ctx, JsvmNativeFn fn, void *ud, size_t argc, JSVM_Value jthis) {
    clear_pending_throw_storage(ctx);

    JSVM_Value stack_jargs[16];
    JSVM_Value *jargs = stack_jargs;
    JsvmValue stack_wargs[16];
    JsvmValue *wargs = stack_wargs;
    if (argc > 16) {
        jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
        wargs = (JsvmValue *)malloc(argc * sizeof(JsvmValue));
        if (!jargs || !wargs) {
            free(jargs);
            free(wargs);
            (void)OH_JSVM_ThrowError(env, NULL, "Out of memory");
            return NULL;
        }
    }

    size_t actual_argc = argc;
    if (argc > 0) {
        (void)OH_JSVM_GetCbInfo(env, info, &actual_argc, jargs, &jthis, NULL);
    }
    JsvmValue wthis = wrap(ctx, jthis);
    for (size_t i = 0; i < actual_argc; i++) {
        wargs[i] = wrap(ctx, jargs[i]);
    }

    JsvmValue wret = fn(ctx, wthis, actual_argc > 0 ? wargs : NULL, actual_argc, ud);

    jsvm_free_value(ctx, wthis);
    for (size_t i = 0; i < actual_argc; i++) {
        jsvm_free_value(ctx, wargs[i]);
    }
    if (jargs != stack_jargs) free(jargs);
    if (wargs != stack_wargs) free(wargs);

    if (ctx->has_pending_throw) {
        if (ctx->pending_throw_val) {
            JSVM_Value jexc = NULL;
            if (unwrap(ctx, ctx->pending_throw_val, &jexc) && jexc) {
                clear_pending_throw_storage(ctx);
                (void)OH_JSVM_Throw(env, jexc);
                return NULL;
            }
        }
        const char *msg = ctx->pending_throw_msg ? ctx->pending_throw_msg : "JavaScript error";
        char *msg_copy = dup_bytes_nul(msg, strlen(msg));
        clear_pending_throw_storage(ctx);
        (void)OH_JSVM_ThrowError(env, NULL, msg_copy ? msg_copy : "JavaScript error");
        free(msg_copy);
        return NULL;
    }

    JSVM_Value jret = NULL;
    if (wret) {
        (void)unwrap(ctx, wret, &jret);
        jsvm_free_value(ctx, wret);
    } else {
        (void)OH_JSVM_GetUndefined(env, &jret);
    }
    return jret;
}

static JSVM_Value native_cb_trampoline(JSVM_Env env, JSVM_CallbackInfo info) {
    size_t argc = 0;
    JSVM_Value jthis = NULL;
    void *data = NULL;
    if (OH_JSVM_GetCbInfo(env, info, &argc, NULL, &jthis, &data) != JSVM_OK || !data) {
        (void)OH_JSVM_ThrowError(env, NULL, "native binding is gone");
        return NULL;
    }
    JsvmNativeCbBox *box = (JsvmNativeCbBox *)data;
    return invoke_native_trampoline(env, info, box->ctx, box->fn, box->user_data, argc, jthis);
}

JsvmValue jsvm_make_function_ex(JsvmContext *ctx, const char *name, JsvmNativeFn fn_ptr, void *user_data, JsvmNativeDataFree free_ud) {
    if (!ctx || !ctx->env || !fn_ptr) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;

    JsvmNativeCbBox *box = (JsvmNativeCbBox *)calloc(1, sizeof(JsvmNativeCbBox));
    if (!box) {
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return NULL;
    }
    box->ctx = ctx;
    box->fn = fn_ptr;
    box->user_data = user_data;
    box->free_ud = free_ud;

    box->cb.callback = native_cb_trampoline;
    box->cb.data = box;

    const char *fn_name = name ? name : "";
    JSVM_Value jfn = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateFunction(ctx->env, fn_name, strlen(fn_name), &box->cb, &jfn) == JSVM_OK && jfn) {
        if (OH_JSVM_AddFinalizer(ctx->env, jfn, box, native_cb_finalize, NULL, NULL) == JSVM_OK) {
            res = wrap(ctx, jfn);
            if (!res) {
                /* Disarm box finalizer so caller cleanup owns user_data / free_ud without double free; native_cb_finalize still frees box. */
                box->ctx = NULL;
                box->fn = NULL;
                box->user_data = NULL;
                box->free_ud = NULL;
                clear_pending_js_exception(ctx);
            }
        } else {
            free(box);
            clear_pending_js_exception(ctx);
        }
    } else {
        free(box);
        clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

void jsvm_throw(JsvmContext *ctx, const char *message) {
    if (!ctx) return;
    clear_pending_throw_storage(ctx);
    ctx->has_pending_throw = true;
    const char *m = message ? message : "JavaScript error";
    ctx->pending_throw_msg = dup_bytes_nul(m, strlen(m));
}

bool jsvm_take_throw_value(JsvmContext *ctx, JsvmValue exception) {
    if (!ctx || !exception) return false;
    clear_pending_throw_storage(ctx);
    ctx->has_pending_throw = true;
    ctx->pending_throw_val = exception;
    return true;
}

void jsvm_throw_static(JsvmContext *ctx, const char *message) {
    jsvm_throw(ctx, message);
}

/* ---- Atoms ---- */

typedef struct JsvmAtomBox {
    char *utf8;
    size_t len;
} JsvmAtomBox;

void *jsvm_atom_new(JsvmContext *ctx, const char *utf8, size_t len) {
    (void)ctx;
    JsvmAtomBox *box = (JsvmAtomBox *)calloc(1, sizeof(JsvmAtomBox));
    if (!box) return NULL;
    box->utf8 = dup_bytes_nul(utf8 ? utf8 : "", len);
    if (!box->utf8) {
        free(box);
        return NULL;
    }
    box->len = len;
    return box;
}

void jsvm_atom_free(void *atom) {
    JsvmAtomBox *box = (JsvmAtomBox *)atom;
    if (!box) return;
    free(box->utf8);
    free(box);
}

char *jsvm_atom_to_utf8_n(JsvmContext *ctx, void *atom, size_t *out_len) {
    (void)ctx;
    if (out_len) *out_len = 0;
    JsvmAtomBox *box = (JsvmAtomBox *)atom;
    if (!box) return NULL;
    if (out_len) *out_len = box->len;
    return dup_bytes_nul(box->utf8, box->len);
}

JsvmValue jsvm_get_property_atom(JsvmContext *ctx, JsvmValue obj, void *atom) {
    JsvmAtomBox *box = (JsvmAtomBox *)atom;
    if (!ctx || !ctx->env || !box || is_sentinel(obj)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jo = NULL, jk = NULL, jv = NULL;
    JsvmValue res = NULL;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, box->utf8, box->len, &jk) == JSVM_OK &&
        OH_JSVM_GetProperty(ctx->env, jo, jk, &jv) == JSVM_OK && jv) {
        res = wrap(ctx, jv);
    } else {
        clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_set_property_atom(JsvmContext *ctx, JsvmValue obj, void *atom, JsvmValue val) {
    JsvmAtomBox *box = (JsvmAtomBox *)atom;
    if (!ctx || !ctx->env || !box || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jo = NULL, jv = NULL, jk = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo) && unwrap(ctx, val, &jv) &&
        create_js_string_utf8(ctx->env, box->utf8, box->len, &jk) == JSVM_OK) {
        ok = OH_JSVM_SetProperty(ctx->env, jo, jk, jv) == JSVM_OK;
        if (!ok) clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

bool jsvm_has_property_atom(JsvmContext *ctx, JsvmValue obj, void *atom) {
    JsvmAtomBox *box = (JsvmAtomBox *)atom;
    if (!ctx || !ctx->env || !box || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jo = NULL, jk = NULL;
    bool res = false;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, box->utf8, box->len, &jk) == JSVM_OK) {
        if (OH_JSVM_HasProperty(ctx->env, jo, jk, &res) != JSVM_OK) {
            clear_pending_js_exception(ctx);
            res = false;
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

/* ---- OpResult / Exception-preserving Typed Operations ---- */

JsvmOpResult jsvm_call_result(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, const JsvmValue *args, size_t argc) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !fn_val) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jfn = NULL, jthis = NULL;
    if (unwrap(ctx, fn_val, &jfn) && unwrap(ctx, this_val, &jthis)) {
        JSVM_Value stack_args[16];
        JSVM_Value *jargs = stack_args;
        if (argc > 16) {
            jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
            if (!jargs) {
                (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
                return out;
            }
        }
        bool ok = true;
        for (size_t i = 0; i < argc; i++) {
            if (!unwrap(ctx, args[i], &jargs[i])) { ok = false; break; }
        }
        if (ok) {
            JSVM_Value jres = NULL;
            if (OH_JSVM_CallFunction(ctx->env, jthis, jfn, argc, argc > 0 ? jargs : NULL, &jres) == JSVM_OK && jres) {
                out.value = wrap(ctx, jres);
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "not callable", 12);
            }
        }
        if (jargs != stack_args) free(jargs);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmOpResult jsvm_get_property_result(JsvmContext *ctx, JsvmValue obj, const char *key) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !obj || !key) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jo = NULL, jk = NULL, jv = NULL;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        if (OH_JSVM_GetProperty(ctx->env, jo, jk, &jv) == JSVM_OK && jv) {
            out.value = wrap(ctx, jv);
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmOpResult jsvm_json_parse_result(JsvmContext *ctx, const char *utf8, size_t len) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value js_str = NULL;
    if (create_js_string_utf8(ctx->env, utf8, len, &js_str) == JSVM_OK) {
        JSVM_Value parsed = NULL;
        JSVM_Status st = JSVM_GENERIC_FAILURE;
        if (ctx->ref_json_parse) {
            JSVM_Value fn = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_json_parse, &fn) == JSVM_OK && fn) {
                JSVM_Value undef = NULL;
                (void)OH_JSVM_GetUndefined(ctx->env, &undef);
                st = OH_JSVM_CallFunction(ctx->env, undef, fn, 1, &js_str, &parsed);
            }
        } else {
            st = OH_JSVM_JsonParse(ctx->env, js_str, &parsed);
        }
        if (st == JSVM_OK && parsed) out.value = wrap(ctx, parsed);
        else out.exception = take_exception_wrapped(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmOpResult jsvm_json_stringify_result(JsvmContext *ctx, JsvmValue v) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !v) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jv = NULL;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value js_str = NULL;
        JSVM_Status st = JSVM_GENERIC_FAILURE;
        if (ctx->ref_json_stringify) {
            JSVM_Value fn = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_json_stringify, &fn) == JSVM_OK && fn) {
                JSVM_Value undef = NULL;
                (void)OH_JSVM_GetUndefined(ctx->env, &undef);
                st = OH_JSVM_CallFunction(ctx->env, undef, fn, 1, &jv, &js_str);
            }
        } else {
            st = OH_JSVM_JsonStringify(ctx->env, jv, &js_str);
        }
        if (st == JSVM_OK && js_str) out.value = wrap(ctx, js_str);
        else out.exception = take_exception_wrapped(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmOpResult jsvm_value_to_string_result(JsvmContext *ctx, JsvmValue v) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !v) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jv = NULL;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value str_val = NULL;
        if (OH_JSVM_CoerceToString(ctx->env, jv, &str_val) == JSVM_OK && str_val) {
            out.value = wrap(ctx, str_val);
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmOpResult jsvm_value_to_utf16_result(JsvmContext *ctx, JsvmValue v, uint16_t **out_units, size_t *out_len) {
    JsvmOpResult out = { NULL, NULL };
    if (out_units) *out_units = NULL;
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || !v) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jv = NULL;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value str_val = NULL;
        if (OH_JSVM_CoerceToString(ctx->env, jv, &str_val) == JSVM_OK && str_val) {
            size_t len = 0;
            if (OH_JSVM_GetValueStringUtf16(ctx->env, str_val, NULL, 0, &len) == JSVM_OK) {
                uint16_t *buf = (uint16_t *)malloc((len + 1) * sizeof(uint16_t));
                if (buf) {
                    size_t copied = 0;
                    if (OH_JSVM_GetValueStringUtf16(ctx->env, str_val, (char16_t *)buf, len + 1, &copied) == JSVM_OK) {
                        if (out_units) *out_units = buf;
                        else free(buf);
                        if (out_len) *out_len = copied;
                        out.value = JSVM_SENTINEL_UNDEF;
                    } else {
                        free(buf);
                        out.exception = take_exception_wrapped(ctx);
                    }
                }
            } else {
                out.exception = take_exception_wrapped(ctx);
            }
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmOpResult jsvm_set_property_result(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !obj || !key) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jo = NULL, jk = NULL, jv = NULL;
    if (unwrap(ctx, obj, &jo) && unwrap(ctx, val, &jv) &&
        create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        if (OH_JSVM_SetProperty(ctx->env, jo, jk, jv) == JSVM_OK) {
            out.value = JSVM_SENTINEL_UNDEF;
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmOpResult jsvm_construct(JsvmContext *ctx, JsvmValue ctor, const JsvmValue *args, size_t argc) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !ctor) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jctor = NULL;
    if (unwrap(ctx, ctor, &jctor)) {
        JSVM_Value stack_args[16];
        JSVM_Value *jargs = stack_args;
        if (argc > 16) {
            jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
            if (!jargs) {
                (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
                return out;
            }
        }
        bool ok = true;
        for (size_t i = 0; i < argc; i++) {
            if (!unwrap(ctx, args[i], &jargs[i])) { ok = false; break; }
        }
        if (ok) {
            JSVM_Value jres = NULL;
            if (OH_JSVM_NewInstance(ctx->env, jctor, argc, argc > 0 ? jargs : NULL, &jres) == JSVM_OK && jres) {
                out.value = wrap(ctx, jres);
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "not a constructor", 17);
            }
        }
        if (jargs != stack_args) free(jargs);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmBoolOpResult jsvm_has_in(JsvmContext *ctx, JsvmValue obj, const char *key) {
    JsvmBoolOpResult out = { false, NULL };
    if (!ctx || !ctx->env || !obj || !key) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jo = NULL, jk = NULL;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        bool res = false;
        if (OH_JSVM_HasProperty(ctx->env, jo, jk, &res) == JSVM_OK) {
            out.value = res;
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmBoolOpResult jsvm_delete_property(JsvmContext *ctx, JsvmValue obj, const char *key) {
    JsvmBoolOpResult out = { false, NULL };
    if (!ctx || !ctx->env || !obj || !key) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jo = NULL, jk = NULL;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        bool res = false;
        if (OH_JSVM_DeleteProperty(ctx->env, jo, jk, &res) == JSVM_OK) {
            out.value = res;
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmOpResult jsvm_own_keys(JsvmContext *ctx, JsvmValue obj) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !obj) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jo = NULL;
    if (unwrap(ctx, obj, &jo)) {
        JSVM_Value arr = NULL;
        JSVM_Status st = JSVM_GENERIC_FAILURE;
        if (ctx->ref_object_keys) {
            JSVM_Value fn = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_object_keys, &fn) == JSVM_OK && fn) {
                JSVM_Value undef = NULL;
                (void)OH_JSVM_GetUndefined(ctx->env, &undef);
                st = OH_JSVM_CallFunction(ctx->env, undef, fn, 1, &jo, &arr);
            }
        } else {
            st = OH_JSVM_GetAllPropertyNames(ctx->env, jo, JSVM_KEY_OWN_ONLY,
                                             (JSVM_KeyFilter)(JSVM_KEY_ENUMERABLE | JSVM_KEY_SKIP_SYMBOLS),
                                             JSVM_KEY_NUMBERS_TO_STRINGS, &arr);
        }
        if (st == JSVM_OK && arr) out.value = wrap(ctx, arr);
        else out.exception = take_exception_wrapped(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmBoolOpResult jsvm_instance_of(JsvmContext *ctx, JsvmValue value, JsvmValue ctor) {
    JsvmBoolOpResult out = { false, NULL };
    if (!ctx || !ctx->env || !value || !ctor) return out;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return out;
    JSVM_Value jv = NULL, jc = NULL;
    if (unwrap(ctx, value, &jv) && unwrap(ctx, ctor, &jc)) {
        bool res = false;
        if (OH_JSVM_Instanceof(ctx->env, jv, jc, &res) == JSVM_OK) {
            out.value = res;
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

/* ---- Errors ---- */

JsvmValue jsvm_new_error(JsvmContext *ctx, int kind, const char *msg, size_t msg_len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;

    JSVM_Value jmsg = NULL;
    JsvmValue res = NULL;
    if (create_js_string_utf8(ctx->env, msg, msg_len, &jmsg) == JSVM_OK) {
        JSVM_Value jerr = NULL;
        JSVM_Ref picked = NULL;
        if (kind == 1) picked = ctx->ref_type_error_ctor;
        else if (kind == 2) picked = ctx->ref_range_error_ctor;
        else if (kind == 4) picked = ctx->ref_syntax_error_ctor;
        else if (kind == 5) picked = ctx->ref_uri_error_ctor;
        else if (kind == 6) picked = ctx->ref_eval_error_ctor;
        else if (kind == 8) picked = ctx->ref_aggregate_error_ctor;
        else if (kind == 0) picked = ctx->ref_error_ctor;

        if (kind == 3) {
            JSVM_Value g = NULL, ref_ctor = NULL;
            if (OH_JSVM_GetGlobal(ctx->env, &g) == JSVM_OK && g &&
                OH_JSVM_GetNamedProperty(ctx->env, g, "ReferenceError", &ref_ctor) == JSVM_OK && ref_ctor) {
                (void)OH_JSVM_NewInstance(ctx->env, ref_ctor, 1, &jmsg, &jerr);
            }
        } else if (kind == 8 && picked) {
            JSVM_Value ctor = NULL, empty_arr = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, picked, &ctor) == JSVM_OK && ctor &&
                OH_JSVM_CreateArray(ctx->env, &empty_arr) == JSVM_OK && empty_arr) {
                JSVM_Value args[2] = { empty_arr, jmsg };
                (void)OH_JSVM_NewInstance(ctx->env, ctor, 2, args, &jerr);
            }
        } else if (picked) {
            JSVM_Value ctor = NULL;
            if (OH_JSVM_GetReferenceValue(ctx->env, picked, &ctor) == JSVM_OK && ctor) {
                (void)OH_JSVM_NewInstance(ctx->env, ctor, 1, &jmsg, &jerr);
            }
        }
        if (!jerr) {
            if (kind == 1) (void)OH_JSVM_CreateTypeError(ctx->env, NULL, jmsg, &jerr);
            else if (kind == 2) (void)OH_JSVM_CreateRangeError(ctx->env, NULL, jmsg, &jerr);
            else if (kind == 4) (void)OH_JSVM_CreateSyntaxError(ctx->env, NULL, jmsg, &jerr);
            else (void)OH_JSVM_CreateError(ctx->env, NULL, jmsg, &jerr);
        }
        if (jerr) res = wrap(ctx, jerr);
        else clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_is_error(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsError(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

/* ---- Promises & Rejection Tracker ---- */

typedef struct JsvmDeferredBox {
    JSVM_Deferred deferred;
    bool settled;
} JsvmDeferredBox;

static JSVM_Value deferred_resolve_cb(JSVM_Env env, JSVM_CallbackInfo info) {
    size_t argc = 1;
    JSVM_Value arg = NULL;
    void *data = NULL;
    if (OH_JSVM_GetCbInfo(env, info, &argc, &arg, NULL, &data) != JSVM_OK || !data) return NULL;
    JsvmDeferredBox *box = (JsvmDeferredBox *)data;
    if (!box->settled) {
        box->settled = true;
        if (argc == 0 || !arg) (void)OH_JSVM_GetUndefined(env, &arg);
        (void)OH_JSVM_ResolveDeferred(env, box->deferred, arg);
    }
    JSVM_Value undef = NULL;
    (void)OH_JSVM_GetUndefined(env, &undef);
    return undef;
}

static JSVM_Value deferred_reject_cb(JSVM_Env env, JSVM_CallbackInfo info) {
    size_t argc = 1;
    JSVM_Value arg = NULL;
    void *data = NULL;
    if (OH_JSVM_GetCbInfo(env, info, &argc, &arg, NULL, &data) != JSVM_OK || !data) return NULL;
    JsvmDeferredBox *box = (JsvmDeferredBox *)data;
    if (!box->settled) {
        box->settled = true;
        if (argc == 0 || !arg) (void)OH_JSVM_GetUndefined(env, &arg);
        (void)OH_JSVM_RejectDeferred(env, box->deferred, arg);
    }
    JSVM_Value undef = NULL;
    (void)OH_JSVM_GetUndefined(env, &undef);
    return undef;
}

typedef struct JsvmDeferredRefPair {
    JsvmDeferredBox *box;
    uint32_t refs;
    JSVM_CallbackStruct resolve_cb;
    JSVM_CallbackStruct reject_cb;
} JsvmDeferredRefPair;

static void deferred_pair_finalize(JSVM_Env env, void *data, void *hint) {
    (void)env;
    (void)hint;
    JsvmDeferredRefPair *pair = (JsvmDeferredRefPair *)data;
    if (!pair) return;
    if (pair->refs > 0) pair->refs -= 1;
    if (pair->refs == 0) {
        free(pair->box);
        free(pair);
    }
}

static JsvmPromiseEntry *find_promise_entry(JsvmContext *ctx, uint64_t key) {
    for (JsvmPromiseEntry *e = ctx->promises; e; e = e->next) {
        if (e->identity == key) return e;
    }
    return NULL;
}

static void promise_set_state(JsvmContext *ctx, uint64_t key, int state, JsvmValue result, bool only_if_pending) {
    if (!ctx || key == 0) return;
    JsvmPromiseEntry *e = find_promise_entry(ctx, key);
    if (!e) {
        if (only_if_pending) return;
        e = (JsvmPromiseEntry *)calloc(1, sizeof(JsvmPromiseEntry));
        if (!e) return;
        e->identity = key;
        e->next = ctx->promises;
        ctx->promises = e;
    } else if (only_if_pending && e->state != 0) {
        return;
    }
    e->state = state;
    if (e->result) jsvm_free_value(ctx, e->result);
    e->result = result ? jsvm_dup(ctx, result) : NULL;
}

bool jsvm_promise_create(JsvmContext *ctx, JsvmValue *out_promise, JsvmValue *out_resolve, JsvmValue *out_reject) {
    if (!ctx || !ctx->env || !out_promise || !out_resolve || !out_reject) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;

    JSVM_Deferred deferred = NULL;
    JSVM_Value jpromise = NULL;
    if (OH_JSVM_CreatePromise(ctx->env, &deferred, &jpromise) != JSVM_OK || !deferred || !jpromise) {
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return false;
    }

    JsvmDeferredBox *box = (JsvmDeferredBox *)calloc(1, sizeof(JsvmDeferredBox));
    JsvmDeferredRefPair *pair = (JsvmDeferredRefPair *)calloc(1, sizeof(JsvmDeferredRefPair));
    if (!box || !pair) {
        free(box);
        free(pair);
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return false;
    }
    box->deferred = deferred;
    pair->box = box;
    pair->refs = 0;
    pair->resolve_cb.callback = deferred_resolve_cb;
    pair->resolve_cb.data = box;
    pair->reject_cb.callback = deferred_reject_cb;
    pair->reject_cb.data = box;

    JSVM_Value jres_fn = NULL, jrej_fn = NULL;
    if (OH_JSVM_CreateFunction(ctx->env, "resolve", 7, &pair->resolve_cb, &jres_fn) != JSVM_OK ||
        OH_JSVM_CreateFunction(ctx->env, "reject", 6, &pair->reject_cb, &jrej_fn) != JSVM_OK) {
        free(box);
        free(pair);
        clear_pending_js_exception(ctx);
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return false;
    }
    if (OH_JSVM_AddFinalizer(ctx->env, jres_fn, pair, deferred_pair_finalize, NULL, NULL) != JSVM_OK) {
        free(box);
        free(pair);
        clear_pending_js_exception(ctx);
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return false;
    }
    pair->refs = 1;
    if (OH_JSVM_AddFinalizer(ctx->env, jrej_fn, pair, deferred_pair_finalize, NULL, NULL) != JSVM_OK) {
        clear_pending_js_exception(ctx);
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return false;
    }
    pair->refs = 2;

    JsvmValue wp = wrap(ctx, jpromise);
    JsvmValue wr = wrap(ctx, jres_fn);
    JsvmValue wj = wrap(ctx, jrej_fn);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    if (!wp || !wr || !wj) {
        jsvm_free_value(ctx, wp);
        jsvm_free_value(ctx, wr);
        jsvm_free_value(ctx, wj);
        return false;
    }
    uint64_t key = jsvm_object_identity(ctx, wp);
    if (key != 0) {
        promise_set_state(ctx, key, 0, NULL, false);
    }
    *out_promise = wp;
    *out_resolve = wr;
    *out_reject = wj;
    return true;
}

bool jsvm_is_promise(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsPromise(ctx->env, jv, &res);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

typedef struct JsvmPromiseObserverBox {
    JsvmContext *ctx;
    uint64_t identity;
    uint32_t refs;
    JSVM_CallbackStruct fulfill_cb;
    JSVM_CallbackStruct reject_cb;
} JsvmPromiseObserverBox;

static void promise_observer_finalize(JSVM_Env env, void *finalizeData, void *finalizeHint) {
    (void)env;
    (void)finalizeHint;
    JsvmPromiseObserverBox *obs = (JsvmPromiseObserverBox *)finalizeData;
    if (!obs) return;
    if (obs->refs <= 1) free(obs);
    else obs->refs -= 1;
}

static JSVM_Value promise_observer_trampoline(JSVM_Env env, JSVM_CallbackInfo info, int target_state) {
    size_t argc = 1;
    JSVM_Value argv[1] = { NULL };
    void *data = NULL;
    if (OH_JSVM_GetCbInfo(env, info, &argc, argv, NULL, &data) == JSVM_OK && data) {
        JsvmPromiseObserverBox *obs = (JsvmPromiseObserverBox *)data;
        if (obs->ctx && !obs->ctx->tearing_down) {
            JSVM_Value arg0 = (argc >= 1 && argv[0]) ? argv[0] : NULL;
            if (!arg0) (void)OH_JSVM_GetUndefined(env, &arg0);
            JsvmValue wrapped = arg0 ? wrap(obs->ctx, arg0) : NULL;
            promise_set_state(obs->ctx, obs->identity, target_state, wrapped, true);
            if (wrapped) jsvm_free_value(obs->ctx, wrapped);
        }
    }
    JSVM_Value undef = NULL;
    (void)OH_JSVM_GetUndefined(env, &undef);
    return undef;
}

static JSVM_Value promise_fulfill_cb(JSVM_Env env, JSVM_CallbackInfo info) {
    return promise_observer_trampoline(env, info, 1);
}

static JSVM_Value promise_reject_cb(JSVM_Env env, JSVM_CallbackInfo info) {
    return promise_observer_trampoline(env, info, 2);
}

void jsvm_promise_note_settled(JsvmContext *ctx, JsvmValue promise, int state, JsvmValue result) {
    if (!ctx || !ctx->env || !promise) return;
    uint64_t key = jsvm_object_identity(ctx, promise);
    if (key == 0) return;

    if (state == 2) {
        promise_set_state(ctx, key, 2, result, false);
        return;
    }
    if (state != 1) return;

    if (!find_promise_entry(ctx, key)) {
        promise_set_state(ctx, key, 0, NULL, false);
    }

    if (!result || (!jsvm_is_object(ctx, result) && !jsvm_is_function(ctx, result))) {
        promise_set_state(ctx, key, 1, result, false);
        return;
    }

    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) {
        promise_set_state(ctx, key, 1, result, false);
        return;
    }

    bool observed = false;
    JSVM_Value jpromise = NULL;
    JSVM_Value jresult = NULL;
    JSVM_Value then_fn = NULL;
    if (unwrap(ctx, promise, &jpromise) && unwrap(ctx, result, &jresult) &&
        ctx->ref_promise_then && OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_promise_then, &then_fn) == JSVM_OK && then_fn) {
        bool is_js_promise = false;
        (void)OH_JSVM_IsPromise(ctx->env, jresult, &is_js_promise);
        JSVM_Value target = is_js_promise ? jresult : jpromise;

        JsvmPromiseObserverBox *obs = (JsvmPromiseObserverBox *)calloc(1, sizeof(JsvmPromiseObserverBox));
        if (obs) {
            obs->ctx = ctx;
            obs->identity = key;
            obs->fulfill_cb.callback = promise_fulfill_cb;
            obs->fulfill_cb.data = obs;
            obs->reject_cb.callback = promise_reject_cb;
            obs->reject_cb.data = obs;

            JSVM_Value jfulfill = NULL;
            JSVM_Value jreject = NULL;
            if (OH_JSVM_CreateFunction(ctx->env, "jsbayPromiseFulfilled", 21, &obs->fulfill_cb, &jfulfill) == JSVM_OK && jfulfill &&
                OH_JSVM_CreateFunction(ctx->env, "jsbayPromiseRejected", 20, &obs->reject_cb, &jreject) == JSVM_OK && jreject &&
                OH_JSVM_AddFinalizer(ctx->env, jfulfill, obs, promise_observer_finalize, NULL, NULL) == JSVM_OK) {
                obs->refs = 1;
                if (OH_JSVM_AddFinalizer(ctx->env, jreject, obs, promise_observer_finalize, NULL, NULL) == JSVM_OK) {
                    obs->refs = 2;
                    JSVM_Value cb_args[2] = { jfulfill, jreject };
                    JSVM_Value ignored = NULL;
                    if (OH_JSVM_CallFunction(ctx->env, target, then_fn, 2, cb_args, &ignored) == JSVM_OK) {
                        observed = true;
                    } else {
                        obs->ctx = NULL;
                    }
                } else {
                    obs->ctx = NULL;
                }
            } else {
                free(obs);
            }
        }
    }
    if (!observed) {
        clear_pending_js_exception(ctx);
        promise_set_state(ctx, key, 1, result, false);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
}

void jsvm_promise_forget(JsvmContext *ctx, JsvmValue promise) {
    if (!ctx || !promise) return;
    uint64_t key = jsvm_object_identity(ctx, promise);
    JsvmPromiseEntry **pp = &ctx->promises;
    while (*pp) {
        JsvmPromiseEntry *e = *pp;
        if (e->identity == key) {
            *pp = e->next;
            if (e->result) jsvm_free_value(ctx, e->result);
            free(e);
            return;
        }
        pp = &e->next;
    }
}

int jsvm_promise_state(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !jsvm_is_promise(ctx, v)) return -1;
    uint64_t key = jsvm_object_identity(ctx, v);
    JsvmPromiseEntry *e = find_promise_entry(ctx, key);
    return e ? e->state : 0;
}

JsvmValue jsvm_promise_result(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !v) return NULL;
    uint64_t key = jsvm_object_identity(ctx, v);
    JsvmPromiseEntry *e = find_promise_entry(ctx, key);
    if (!e || (e->state != 1 && e->state != 2) || !e->result) return NULL;
    return jsvm_dup(ctx, e->result);
}

bool jsvm_set_rejection_tracker(JsvmContext *ctx, int32_t instance_id, JsvmRejectionTrackerFn tracker, void *user_data) {
    if (!ctx) return false;
    ctx->reject_slot.instance_id = instance_id;
    ctx->reject_slot.tracker = tracker;
    ctx->reject_slot.user_data = user_data;
    return false;
}

/* ---- External, Weak Finalizer, NativeHandle ---- */

static void external_finalize(JSVM_Env env, void *finalizeData, void *finalizeHint) {
    (void)env;
    (void)finalizeHint;
    JsvmExtBox *box = (JsvmExtBox *)finalizeData;
    if (!box) return;
    if (box->fin) box->fin(box->ptr);
    free(box);
}

JsvmValue jsvm_new_external(JsvmContext *ctx, void *ptr, JsvmFinalizeFn fin) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JsvmExtBox *box = (JsvmExtBox *)calloc(1, sizeof(JsvmExtBox));
    if (!box) {
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return NULL;
    }
    box->ptr = ptr;
    box->fin = fin;
    JSVM_Value jext = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateExternal(ctx->env, box, external_finalize, NULL, &jext) == JSVM_OK && jext) {
        res = wrap(ctx, jext);
    } else {
        free(box);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

void *jsvm_get_external(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    void *ptr = NULL;
    if (unwrap(ctx, v, &jv)) {
        JSVM_ValueType vt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, jv, &vt) == JSVM_OK && vt == JSVM_EXTERNAL) {
            void *raw = NULL;
            if (OH_JSVM_GetValueExternal(ctx->env, jv, &raw) == JSVM_OK && raw) {
                JsvmExtBox *box = (JsvmExtBox *)raw;
                ptr = box->ptr;
            }
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ptr;
}

bool jsvm_is_external(JsvmContext *ctx, JsvmValue v) {
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_EXTERNAL;
}

typedef struct JsvmWeakCbBox {
    JsvmFinalizeFn fin;
    void *user_data;
} JsvmWeakCbBox;

static void weak_cb_finalize(JSVM_Env env, void *finalizeData, void *finalizeHint) {
    (void)env;
    (void)finalizeHint;
    JsvmWeakCbBox *box = (JsvmWeakCbBox *)finalizeData;
    if (!box) return;
    if (box->fin) box->fin(box->user_data);
    free(box);
}

bool jsvm_weak_attach_finalizer(JsvmContext *ctx, JsvmValue target, void *user_data, JsvmFinalizeFn fin) {
    if (!ctx || !ctx->env || !fin || is_sentinel(target)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, target, &jv)) {
        JSVM_ValueType vt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, jv, &vt) == JSVM_OK && (vt == JSVM_OBJECT || vt == JSVM_FUNCTION)) {
            JsvmWeakCbBox *box = (JsvmWeakCbBox *)calloc(1, sizeof(JsvmWeakCbBox));
            if (box) {
                box->fin = fin;
                box->user_data = user_data;
                if (OH_JSVM_AddFinalizer(ctx->env, jv, box, weak_cb_finalize, NULL, NULL) == JSVM_OK) {
                    ok = true;
                } else {
                    free(box);
                    clear_pending_js_exception(ctx);
                }
            }
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return ok;
}

typedef struct JsvmWeakRefBox {
    JSVM_Ref weak_ref;
} JsvmWeakRefBox;

void *jsvm_weak_ref_create(JsvmContext *ctx, JsvmValue target, void *watcher_data, JsvmFinalizeFn on_finalize) {
    if (!ctx || !ctx->env || is_sentinel(target)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmWeakRefBox *out = NULL;
    if (unwrap(ctx, target, &jv)) {
        JsvmWeakRefBox *box = (JsvmWeakRefBox *)calloc(1, sizeof(JsvmWeakRefBox));
        if (box) {
            if (OH_JSVM_CreateReference(ctx->env, jv, 0, &box->weak_ref) == JSVM_OK && box->weak_ref) {
                if (on_finalize && !jsvm_weak_attach_finalizer(ctx, target, watcher_data, on_finalize)) {
                    (void)OH_JSVM_DeleteReference(ctx->env, box->weak_ref);
                    free(box);
                } else {
                    out = box;
                }
            } else {
                free(box);
            }
        }
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return out;
}

JsvmValue jsvm_weak_ref_get_live(JsvmContext *ctx, void *weak_ref) {
    JsvmWeakRefBox *box = (JsvmWeakRefBox *)weak_ref;
    if (!ctx || !ctx->env || !box || !box->weak_ref) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_GetReferenceValue(ctx->env, box->weak_ref, &jv) == JSVM_OK && jv != NULL) {
        res = wrap(ctx, jv);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

void jsvm_weak_ref_release(JsvmContext *ctx, void *weak_ref) {
    JsvmWeakRefBox *box = (JsvmWeakRefBox *)weak_ref;
    if (!box) return;
    if (ctx && ctx->env && !ctx->tearing_down && box->weak_ref) {
        (void)OH_JSVM_DeleteReference(ctx->env, box->weak_ref);
    }
    free(box);
}

struct JsvmRootIdentity {
    bool is_weak;
    JSVM_Ref weak_ref;
    JsvmValue strong;
};

JsvmRootIdentity *jsvm_root_identity_create(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || !v) return NULL;
    JsvmRootIdentity *id = (JsvmRootIdentity *)calloc(1, sizeof(JsvmRootIdentity));
    if (!id) return NULL;
    if (!is_sentinel(v)) {
        JSVM_HandleScope hs = NULL;
        if (OH_JSVM_OpenHandleScope(ctx->env, &hs) == JSVM_OK) {
            JSVM_Value jv = NULL;
            JSVM_ValueType vt = JSVM_UNDEFINED;
            if (unwrap(ctx, v, &jv) &&
                OH_JSVM_Typeof(ctx->env, jv, &vt) == JSVM_OK &&
                (vt == JSVM_OBJECT || vt == JSVM_FUNCTION) &&
                OH_JSVM_CreateReference(ctx->env, jv, 0, &id->weak_ref) == JSVM_OK &&
                id->weak_ref) {
                id->is_weak = true;
            }
            (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        }
    }
    if (!id->is_weak) {
        id->strong = jsvm_dup(ctx, v);
        if (!id->strong) {
            free(id);
            return NULL;
        }
    }
    return id;
}

JsvmValue jsvm_root_protect(JsvmContext *ctx, JsvmRootIdentity *id) {
    if (!ctx || !ctx->env || !id) return NULL;
    if (id->is_weak) {
        if (!id->weak_ref) return NULL;
        JSVM_HandleScope hs = NULL;
        if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
        JSVM_Value jv = NULL;
        JsvmValue res = NULL;
        if (OH_JSVM_GetReferenceValue(ctx->env, id->weak_ref, &jv) == JSVM_OK && jv != NULL) {
            JSVM_ValueType vt = JSVM_UNDEFINED;
            if (OH_JSVM_Typeof(ctx->env, jv, &vt) == JSVM_OK && (vt == JSVM_OBJECT || vt == JSVM_FUNCTION)) {
                res = wrap(ctx, jv);
            }
        }
        clear_pending_js_exception(ctx);
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return res;
    }
    return id->strong ? jsvm_dup(ctx, id->strong) : NULL;
}

void jsvm_root_identity_free(JsvmContext *ctx, JsvmRootIdentity *id) {
    if (!id) return;
    if (id->is_weak) {
        if (ctx && ctx->env && !ctx->tearing_down && id->weak_ref) {
            (void)OH_JSVM_DeleteReference(ctx->env, id->weak_ref);
        }
    } else if (id->strong) {
        jsvm_free_value(ctx, id->strong);
    }
    free(id);
}

static void nh_finalize(JSVM_Env env, void *finalizeData, void *finalizeHint) {
    (void)env;
    (void)finalizeHint;
    JsvmNhBox *box = (JsvmNhBox *)finalizeData;
    if (!box) return;
    if (box->fin) box->fin(box->handle_data);
    free(box);
}

static JSVM_Value nh_call_trampoline(JSVM_Env env, JSVM_CallbackInfo info) {
    size_t argc = 0;
    JSVM_Value jthis = NULL;
    void *data = NULL;
    if (OH_JSVM_GetCbInfo(env, info, &argc, NULL, &jthis, &data) != JSVM_OK || !data) {
        (void)OH_JSVM_ThrowError(env, NULL, "NativeHandle is invalid");
        return NULL;
    }
    JsvmNhBox *box = (JsvmNhBox *)data;
    if (!box->call_fn) {
        (void)OH_JSVM_ThrowTypeError(env, NULL, "NativeHandle is not callable");
        return NULL;
    }
    return invoke_native_trampoline(env, info, box->ctx, box->call_fn, box->handle_data, argc, jthis);
}

JsvmValue jsvm_native_handle_create(JsvmContext *ctx, void *handle_data, JsvmNativeFn call_fn, JsvmFinalizeFn fin) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JsvmNhBox *box = (JsvmNhBox *)calloc(1, sizeof(JsvmNhBox));
    if (!box) {
        (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
        return NULL;
    }
    box->ctx = ctx;
    box->handle_data = handle_data;
    box->call_fn = call_fn;
    box->fin = fin;
    box->cb.callback = nh_call_trampoline;
    box->cb.data = box;

    JSVM_Value jfn = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateFunction(ctx->env, "NativeHandle", 12, &box->cb, &jfn) == JSVM_OK && jfn) {
        if (OH_JSVM_TypeTagObject(ctx->env, jfn, &NATIVE_HANDLE_TAG) == JSVM_OK &&
            OH_JSVM_Wrap(ctx->env, jfn, box, nh_finalize, NULL, NULL) == JSVM_OK) {
            res = wrap(ctx, jfn);
            if (!res) {
                /* Wrapper allocation failed after Wrap succeeded: disarm handle_data finalizer so the caller owns cleanup and nh_finalize only frees box. */
                box->fin = NULL;
                box->handle_data = NULL;
                box->call_fn = NULL;
                clear_pending_js_exception(ctx);
            }
        } else {
            free(box);
            clear_pending_js_exception(ctx);
        }
    } else {
        free(box);
        clear_pending_js_exception(ctx);
    }
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

void *jsvm_native_handle_get(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return NULL;
    JSVM_Value jv = NULL;
    void *res = NULL;
    if (unwrap(ctx, v, &jv)) {
        bool match = false;
        if (OH_JSVM_CheckObjectTypeTag(ctx->env, jv, &NATIVE_HANDLE_TAG, &match) == JSVM_OK && match) {
            void *raw = NULL;
            if (OH_JSVM_Unwrap(ctx->env, jv, &raw) == JSVM_OK && raw) {
                JsvmNhBox *box = (JsvmNhBox *)raw;
                res = box->handle_data;
            }
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return res;
}

bool jsvm_native_handle_is(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return false;
    JSVM_Value jv = NULL;
    bool match = false;
    if (unwrap(ctx, v, &jv)) {
        (void)OH_JSVM_CheckObjectTypeTag(ctx->env, jv, &NATIVE_HANDLE_TAG, &match);
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    return match;
}

/* ---- Native Inspector WebSocket Loopback Bridge ---- */

typedef struct JsvmPumpGate {
    pthread_mutex_t mu;
    int refs;
    JsvmContext *ctx;
    bool alive;
    bool queued;
} JsvmPumpGate;

typedef struct JsvmInsSession {
    JsvmInspector *ins;
    uint64_t session_id;
    int sock_fd;
    pthread_mutex_t write_mu;
    pthread_t reader_thread;
    bool thread_started;
    bool closed;
    bool reader_done;
    struct JsvmInsSession *next;
} JsvmInsSession;

struct JsvmInspector {
    JsvmContext *ctx;
    int32_t instance_id;
    uint16_t port;
    char ws_path[128];
    JsvmInspectorEmitFn emit;
    JsvmInspectorCloseFn close_cb;
    JsvmInspectorEnqueueFn enqueue;
    void *user_data;
    size_t max_message_bytes;
    size_t max_backlog_bytes;
    pthread_mutex_t mu;
    pthread_cond_t nudge_cond;
    pthread_t nudge_thread;
    bool nudge_started;
    bool stopping;
    uint32_t mask_seed;
    uint64_t next_token;
    uint64_t tx_seq;
    JsvmPumpGate *pump_gate;
    JsvmInsSession *sessions;
    JsvmInsSession *zombies;
};

static int send_flags_nosigpipe(void) {
#ifdef MSG_NOSIGNAL
    return MSG_NOSIGNAL;
#else
    return 0;
#endif
}

static uint16_t pick_loopback_port(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    uint16_t port = 0;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        socklen_t alen = sizeof(addr);
        if (getsockname(fd, (struct sockaddr *)&addr, &alen) == 0) {
            port = ntohs(addr.sin_port);
        }
    }
    close(fd);
    return port;
}

static int connect_loopback(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static bool send_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    int flags = send_flags_nosigpipe();
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, flags);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return false;
    }
    return true;
}

static bool recv_exact_fd(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = recv(fd, buf + off, len - off, 0);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return false;
    }
    return true;
}

static bool parse_ws_path_from_json_list(const char *body, uint16_t port, char *out_path, size_t cap) {
    const char *needle = "\"webSocketDebuggerUrl\"";
    const char *key = strstr(body, needle);
    if (!key) return false;
    const char *colon = strchr(key + strlen(needle), ':');
    if (!colon) return false;
    const char *q1 = strchr(colon, '"');
    if (!q1) return false;
    const char *url = q1 + 1;
    const char *q2 = strchr(url, '"');
    if (!q2) return false;
    const char *scheme = strstr(url, "://");
    const char *path_start = NULL;
    if (scheme && scheme < q2) {
        path_start = strchr(scheme + 3, '/');
    } else if (url[0] == '/') {
        path_start = url;
    }
    (void)port;
    if (!path_start || path_start >= q2) return false;
    size_t plen = (size_t)(q2 - path_start);
    if (plen == 0 || plen >= cap) return false;
    memcpy(out_path, path_start, plen);
    out_path[plen] = '\0';
    return true;
}

static bool parse_content_length(const char *hdr, size_t hdr_len, size_t *out_clen) {
    for (size_t i = 0; i + 15 <= hdr_len; i++) {
        if ((i == 0 || hdr[i - 1] == '\n') &&
            (hdr[i] == 'C' || hdr[i] == 'c') &&
            (hdr[i + 1] == 'O' || hdr[i + 1] == 'o') &&
            (hdr[i + 2] == 'N' || hdr[i + 2] == 'n') &&
            (hdr[i + 3] == 'T' || hdr[i + 3] == 't') &&
            (hdr[i + 4] == 'E' || hdr[i + 4] == 'e') &&
            (hdr[i + 5] == 'N' || hdr[i + 5] == 'n') &&
            (hdr[i + 6] == 'T' || hdr[i + 6] == 't') &&
            hdr[i + 7] == '-' &&
            (hdr[i + 8] == 'L' || hdr[i + 8] == 'l')) {
            const char *colon = memchr(hdr + i, ':', hdr_len - i);
            if (!colon) return false;
            unsigned long v = strtoul(colon + 1, NULL, 10);
            *out_clen = (size_t)v;
            return true;
        }
    }
    return false;
}

static bool fetch_inspector_ws_path(uint16_t port, char *out_path, size_t cap) {
    char req[192];
    int rlen = snprintf(req, sizeof(req), "GET /json/list HTTP/1.1\r\nHost: 127.0.0.1:%u\r\nConnection: close\r\n\r\n", (unsigned)port);
    if (rlen <= 0 || (size_t)rlen >= sizeof(req)) return false;

    for (int attempt = 0; attempt < 25; attempt++) {
        int fd = connect_loopback(port);
        if (fd < 0) {
            struct pollfd p = { -1, 0, 0 };
            (void)poll(&p, 0, 10);
            continue;
        }
        struct timeval tv = { 0, 500000 };
        (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        bool ok = send_all_fd(fd, (const uint8_t *)req, (size_t)rlen);
        char buf[4096];
        size_t total = 0;
        if (ok) {
            while (total + 1 < sizeof(buf)) {
                ssize_t n = recv(fd, buf + total, sizeof(buf) - 1 - total, 0);
                if (n > 0) {
                    total += (size_t)n;
                    buf[total] = '\0';
                    const char *hdr_end = strstr(buf, "\r\n\r\n");
                    if (hdr_end) {
                        size_t body_off = (size_t)(hdr_end - buf) + 4u;
                        size_t clen = 0;
                        if (parse_content_length(buf, body_off, &clen) && total >= body_off + clen) {
                            break;
                        }
                        if (parse_ws_path_from_json_list(buf + body_off, port, out_path, cap)) {
                            close(fd);
                            return true;
                        }
                    }
                    continue;
                }
                if (n < 0 && errno == EINTR) continue;
                break;
            }
        }
        close(fd);
        buf[total] = '\0';
        if (ok && total > 0 && parse_ws_path_from_json_list(buf, port, out_path, cap)) {
            return true;
        }
        struct pollfd p = { -1, 0, 0 };
        (void)poll(&p, 0, 10);
    }
    return false;
}

static bool ws_client_handshake(int fd, uint16_t port, const char *ws_path) {
    char req[512];
    int rlen = snprintf(
        req, sizeof(req),
        "GET %s HTTP/1.1\r\n"
        "Host: 127.0.0.1:%u\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n",
        ws_path, (unsigned)port);
    if (rlen <= 0 || (size_t)rlen >= sizeof(req)) return false;
    if (!send_all_fd(fd, (const uint8_t *)req, (size_t)rlen)) return false;

    struct timeval tv_handshake = { 2, 0 };
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv_handshake, sizeof(tv_handshake));

    /* Read HTTP response headers one byte at a time so initial WebSocket frames remain untouched in the socket buffer. */
    char hdr[1024];
    size_t hlen = 0;
    bool upgraded = false;
    while (hlen + 1 < sizeof(hdr)) {
        uint8_t b = 0;
        if (!recv_exact_fd(fd, &b, 1)) return false;
        hdr[hlen++] = (char)b;
        if (hlen >= 4 &&
            hdr[hlen - 4] == '\r' && hdr[hlen - 3] == '\n' &&
            hdr[hlen - 2] == '\r' && hdr[hlen - 1] == '\n') {
            hdr[hlen] = '\0';
            upgraded = (strstr(hdr, " 101 ") != NULL);
            break;
        }
    }
    struct timeval tv_none = { 0, 0 };
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv_none, sizeof(tv_none));
    return upgraded;
}

static bool ws_send_masked_frame(int fd, uint8_t opcode, const uint8_t *payload, size_t len, uint32_t *seed) {
    uint8_t hdr[14];
    size_t hlen = 0;
    hdr[0] = (uint8_t)(0x80u | (opcode & 0x0Fu));
    if (len < 126) {
        hdr[1] = (uint8_t)(0x80u | len);
        hlen = 2;
    } else if (len <= 0xFFFFu) {
        hdr[1] = (uint8_t)(0x80u | 126u);
        hdr[2] = (uint8_t)((len >> 8) & 0xFFu);
        hdr[3] = (uint8_t)(len & 0xFFu);
        hlen = 4;
    } else {
        uint64_t ulen = (uint64_t)len;
        hdr[1] = (uint8_t)(0x80u | 127u);
        for (int i = 0; i < 8; i++) {
            hdr[2 + i] = (uint8_t)((ulen >> ((7 - i) * 8)) & 0xFFu);
        }
        hlen = 10;
    }
    uint32_t s = *seed;
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    if (s == 0) s = 0x9E3779B9u;
    *seed = s;
    uint8_t mask[4] = {
        (uint8_t)(s & 0xFFu),
        (uint8_t)((s >> 8) & 0xFFu),
        (uint8_t)((s >> 16) & 0xFFu),
        (uint8_t)((s >> 24) & 0xFFu)
    };
    memcpy(hdr + hlen, mask, 4);
    hlen += 4;

    if (!send_all_fd(fd, hdr, hlen)) return false;
    if (len == 0) return true;

    uint8_t *masked = (uint8_t *)malloc(len);
    if (!masked) return false;
    for (size_t i = 0; i < len; i++) {
        masked[i] = (uint8_t)(payload[i] ^ mask[i & 3u]);
    }
    bool ok = send_all_fd(fd, masked, len);
    free(masked);
    return ok;
}

static void pump_gate_release(JsvmPumpGate *gate) {
    pthread_mutex_lock(&gate->mu);
    gate->refs -= 1;
    bool destroy = (gate->refs == 0);
    pthread_mutex_unlock(&gate->mu);
    if (destroy) {
        pthread_mutex_destroy(&gate->mu);
        free(gate);
    }
}

static void ensure_noop_fn(JsvmContext *ctx) {
    if (ctx->ref_noop_fn || !ctx->env) return;
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return;
    JSVM_Value src = NULL, val = NULL;
    JSVM_Script script = NULL;
    const char *code = "(function(){})";
    if (OH_JSVM_CreateStringUtf8(ctx->env, code, 14, &src) == JSVM_OK && src &&
        OH_JSVM_CompileScript(ctx->env, src, NULL, 0, false, NULL, &script) == JSVM_OK && script &&
        OH_JSVM_RunScript(ctx->env, script, &val) == JSVM_OK && val) {
        (void)OH_JSVM_CreateReference(ctx->env, val, 1, &ctx->ref_noop_fn);
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
}

static void run_inspector_pump(JsvmContext *ctx) {
    if (!ctx || !ctx->env || !ctx->vm || ctx->tearing_down) return;
    ensure_noop_fn(ctx);
    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return;
    /* Brief JS entry lets V8 run pending isolate interrupts queued by the inspector IO thread when the runtime is otherwise idle. */
    if (ctx->ref_noop_fn) {
        JSVM_Value fn = NULL, undef = NULL, ret = NULL;
        if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_noop_fn, &fn) == JSVM_OK && fn &&
            OH_JSVM_GetUndefined(ctx->env, &undef) == JSVM_OK) {
            (void)OH_JSVM_CallFunction(ctx->env, undef, fn, 0, NULL, &ret);
            clear_pending_js_exception(ctx);
        }
    }
    bool ran = false;
    do {
        ran = false;
        (void)OH_JSVM_PumpMessageLoop(ctx->vm, &ran);
    } while (ran);
    (void)OH_JSVM_PerformMicrotaskCheckpoint(ctx->vm);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
}

static void pump_task_run(void *data) {
    JsvmPumpGate *gate = (JsvmPumpGate *)data;
    if (!gate) return;
    pthread_mutex_lock(&gate->mu);
    bool run = gate->alive && gate->ctx != NULL;
    JsvmContext *ctx = gate->ctx;
    gate->queued = false;
    pthread_mutex_unlock(&gate->mu);
    if (run) {
        run_inspector_pump(ctx);
    }
    pump_gate_release(gate);
}

static void pump_task_cancel(void *data) {
    JsvmPumpGate *gate = (JsvmPumpGate *)data;
    if (!gate) return;
    pthread_mutex_lock(&gate->mu);
    gate->queued = false;
    pthread_mutex_unlock(&gate->mu);
    pump_gate_release(gate);
}

static void schedule_inspector_pump(JsvmInspector *ins) {
    if (!ins) return;
    pthread_mutex_lock(&ins->mu);
    if (ins->stopping || !ins->enqueue || !ins->pump_gate) {
        pthread_mutex_unlock(&ins->mu);
        return;
    }
    JsvmInspectorEnqueueFn enqueue = ins->enqueue;
    void *user_data = ins->user_data;
    JsvmPumpGate *gate = ins->pump_gate;
    pthread_mutex_lock(&gate->mu);
    if (!gate->alive || gate->queued) {
        pthread_mutex_unlock(&gate->mu);
        pthread_mutex_unlock(&ins->mu);
        return;
    }
    gate->queued = true;
    /* Take one ref for the queued task and one temporary ref across enqueue(). */
    gate->refs += 2;
    pthread_mutex_unlock(&gate->mu);
    pthread_mutex_unlock(&ins->mu);

    if (!enqueue(pump_task_run, pump_task_cancel, gate, user_data)) {
        pthread_mutex_lock(&gate->mu);
        gate->queued = false;
        pthread_mutex_unlock(&gate->mu);
        pump_gate_release(gate);
    }
    pump_gate_release(gate);
}

static void bump_inspector_tx(JsvmInspector *ins) {
    if (!ins) return;
    pthread_mutex_lock(&ins->mu);
    if (!ins->stopping) {
        ins->tx_seq += 1;
        pthread_cond_signal(&ins->nudge_cond);
    }
    pthread_mutex_unlock(&ins->mu);
    schedule_inspector_pump(ins);
}

static void *nudge_thread_main(void *arg) {
    JsvmInspector *ins = (JsvmInspector *)arg;
    /* Follow outbound frames with short bounded nudges so V8 isolate interrupts cannot strand after our immediate pump beats the inspector IO thread. */
    static const long delays_ms[] = { 2, 10, 30, 80 };
    uint64_t handled_seq = 0;

    pthread_mutex_lock(&ins->mu);
    for (;;) {
        while (!ins->stopping && ins->tx_seq == handled_seq) {
            pthread_cond_wait(&ins->nudge_cond, &ins->mu);
        }
        if (ins->stopping) break;

        uint64_t target_seq = ins->tx_seq;
        size_t step = 0;
        while (!ins->stopping && step < sizeof(delays_ms) / sizeof(delays_ms[0])) {
            struct timeval tv;
            gettimeofday(&tv, NULL);
            uint64_t ns = (uint64_t)tv.tv_sec * 1000000000ULL +
                          (uint64_t)tv.tv_usec * 1000ULL +
                          (uint64_t)delays_ms[step] * 1000000ULL;
            struct timespec ts;
            ts.tv_sec = (time_t)(ns / 1000000000ULL);
            ts.tv_nsec = (long)(ns % 1000000000ULL);
            (void)pthread_cond_timedwait(&ins->nudge_cond, &ins->mu, &ts);
            if (ins->stopping) break;
            if (ins->tx_seq != target_seq) {
                target_seq = ins->tx_seq;
                step = 0;
                continue;
            }
            pthread_mutex_unlock(&ins->mu);
            schedule_inspector_pump(ins);
            pthread_mutex_lock(&ins->mu);
            if (ins->tx_seq != target_seq) {
                target_seq = ins->tx_seq;
                step = 0;
                continue;
            }
            step += 1;
        }
        if (ins->tx_seq == target_seq) {
            handled_seq = target_seq;
        }
    }
    pthread_mutex_unlock(&ins->mu);
    return NULL;
}

static void *session_reader_main(void *arg) {
    JsvmInsSession *sess = (JsvmInsSession *)arg;
    JsvmInspector *ins = sess->ins;
    int fd = sess->sock_fd;
    size_t max_msg = ins->max_message_bytes > 0 ? ins->max_message_bytes : (64u * 1024u * 1024u);

    char *accum = NULL;
    size_t accum_len = 0;
    size_t accum_cap = 0;
    bool in_message = false;

    for (;;) {
        uint8_t h2[2];
        if (!recv_exact_fd(fd, h2, 2)) break;
        bool fin = (h2[0] & 0x80u) != 0;
        uint8_t opcode = (uint8_t)(h2[0] & 0x0Fu);
        bool masked = (h2[1] & 0x80u) != 0;
        uint64_t plen = (uint64_t)(h2[1] & 0x7Fu);
        if (plen == 126u) {
            uint8_t ext[2];
            if (!recv_exact_fd(fd, ext, 2)) break;
            plen = ((uint64_t)ext[0] << 8) | (uint64_t)ext[1];
        } else if (plen == 127u) {
            uint8_t ext[8];
            if (!recv_exact_fd(fd, ext, 8)) break;
            plen = 0;
            for (int i = 0; i < 8; i++) plen = (plen << 8) | (uint64_t)ext[i];
        }
        uint8_t mkey[4] = {0};
        if (masked && !recv_exact_fd(fd, mkey, 4)) break;
        if (plen > (uint64_t)max_msg) break;
        size_t flen = (size_t)plen;
        uint8_t *fbuf = NULL;
        if (flen > 0) {
            fbuf = (uint8_t *)malloc(flen);
            if (!fbuf) break;
            if (!recv_exact_fd(fd, fbuf, flen)) {
                free(fbuf);
                break;
            }
            if (masked) {
                for (size_t i = 0; i < flen; i++) fbuf[i] ^= mkey[i & 3u];
            }
        }

        if (opcode == 0x8u) {
            free(fbuf);
            break;
        }
        if (opcode == 0x9u) {
            pthread_mutex_lock(&sess->write_mu);
            if (!sess->closed) (void)ws_send_masked_frame(fd, 0xAu, fbuf, flen, &ins->mask_seed);
            pthread_mutex_unlock(&sess->write_mu);
            free(fbuf);
            continue;
        }
        if (opcode == 0xAu) {
            free(fbuf);
            continue;
        }

        if (opcode == 0x1u || opcode == 0x2u || opcode == 0x0u) {
            if (opcode != 0x0u) {
                accum_len = 0;
                in_message = true;
            } else if (!in_message) {
                free(fbuf);
                break;
            }
            if (flen > max_msg - accum_len) {
                free(fbuf);
                break;
            }
            if (accum_len + flen > accum_cap) {
                size_t new_cap = accum_cap == 0 ? 4096u : accum_cap;
                while (new_cap < accum_len + flen) {
                    if (new_cap > max_msg / 2u) {
                        new_cap = max_msg;
                        break;
                    }
                    new_cap *= 2u;
                }
                char *nb = (char *)realloc(accum, new_cap);
                if (!nb) {
                    free(fbuf);
                    break;
                }
                accum = nb;
                accum_cap = new_cap;
            }
            if (flen > 0) {
                memcpy(accum + accum_len, fbuf, flen);
                accum_len += flen;
            }
            free(fbuf);
            if (fin) {
                in_message = false;
                pthread_mutex_lock(&ins->mu);
                bool active = !ins->stopping && !sess->closed;
                uint64_t tok = active ? ++ins->next_token : 0;
                pthread_mutex_unlock(&ins->mu);
                if (!active) break;
                if (ins->emit) {
                    const char empty_json = '\0';
                    const char *ptr = accum_len > 0 ? accum : &empty_json;
                    if (!ins->emit(sess->session_id, ptr, accum_len, tok, ins->user_data)) {
                        break;
                    }
                }
            }
        } else {
            free(fbuf);
        }
    }

    free(accum);

    pthread_mutex_lock(&ins->mu);
    bool notify_close = !ins->stopping && !sess->closed;
    sess->closed = true;
    sess->reader_done = true;
    pthread_mutex_unlock(&ins->mu);

    if (fd >= 0) (void)shutdown(fd, SHUT_RDWR);
    if (notify_close && ins->close_cb) {
        ins->close_cb(sess->session_id, ins->user_data);
    }
    return NULL;
}

static void destroy_session_joined(JsvmInsSession *sess) {
    if (!sess) return;
    if (sess->sock_fd >= 0) {
        close(sess->sock_fd);
        sess->sock_fd = -1;
    }
    pthread_mutex_destroy(&sess->write_mu);
    free(sess);
}

static void reap_zombies_not_self(JsvmInspector *ins) {
    JsvmInsSession *ready_to_free = NULL;
    pthread_t self = pthread_self();

    pthread_mutex_lock(&ins->mu);
    JsvmInsSession **pp = &ins->zombies;
    while (*pp) {
        JsvmInsSession *z = *pp;
        if (z->reader_done && (!z->thread_started || !pthread_equal(self, z->reader_thread))) {
            *pp = z->next;
            z->next = ready_to_free;
            ready_to_free = z;
        } else {
            pp = &z->next;
        }
    }
    pthread_mutex_unlock(&ins->mu);

    while (ready_to_free) {
        JsvmInsSession *next = ready_to_free->next;
        if (ready_to_free->thread_started) (void)pthread_join(ready_to_free->reader_thread, NULL);
        destroy_session_joined(ready_to_free);
        ready_to_free = next;
    }
}

JsvmInspector *jsvm_inspector_start(
    JsvmContext *ctx,
    int32_t instance_id,
    JsvmInspectorEmitFn emit,
    JsvmInspectorCloseFn close_cb,
    JsvmInspectorEnqueueFn enqueue,
    void *user_data,
    size_t max_message_bytes,
    size_t max_backlog_bytes) {
    (void)instance_id;
    (void)max_backlog_bytes;
    if (!ctx || !ctx->env) return NULL;
    JsvmInspector *ins = (JsvmInspector *)calloc(1, sizeof(JsvmInspector));
    if (!ins) return NULL;
    ins->ctx = ctx;
    ins->instance_id = instance_id;
    ins->emit = emit;
    ins->close_cb = close_cb;
    ins->enqueue = enqueue;
    ins->user_data = user_data;
    ins->max_message_bytes = max_message_bytes;
    ins->max_backlog_bytes = max_backlog_bytes;
    ins->mask_seed = (uint32_t)((uintptr_t)ins ^ (uint32_t)getpid());
    if (ins->mask_seed == 0) ins->mask_seed = 0x12345678u;
    if (pthread_mutex_init(&ins->mu, NULL) != 0) {
        free(ins);
        return NULL;
    }
    if (pthread_cond_init(&ins->nudge_cond, NULL) != 0) {
        pthread_mutex_destroy(&ins->mu);
        free(ins);
        return NULL;
    }

    JsvmPumpGate *gate = (JsvmPumpGate *)calloc(1, sizeof(JsvmPumpGate));
    if (!gate) {
        pthread_cond_destroy(&ins->nudge_cond);
        pthread_mutex_destroy(&ins->mu);
        free(ins);
        return NULL;
    }
    if (pthread_mutex_init(&gate->mu, NULL) != 0) {
        free(gate);
        pthread_cond_destroy(&ins->nudge_cond);
        pthread_mutex_destroy(&ins->mu);
        free(ins);
        return NULL;
    }
    gate->refs = 1;
    gate->ctx = ctx;
    gate->alive = true;
    ins->pump_gate = gate;

    uint16_t port = 0;
    bool opened = false;
    for (int attempt = 0; attempt < 5; attempt++) {
        port = pick_loopback_port();
        if (port == 0) continue;
        if (OH_JSVM_OpenInspector(ctx->env, "127.0.0.1", port) == JSVM_OK) {
            opened = true;
            break;
        }
    }
    if (!opened || !fetch_inspector_ws_path(port, ins->ws_path, sizeof(ins->ws_path))) {
        if (opened) (void)OH_JSVM_CloseInspector(ctx->env);
        pump_gate_release(gate);
        pthread_cond_destroy(&ins->nudge_cond);
        pthread_mutex_destroy(&ins->mu);
        free(ins);
        return NULL;
    }
    ins->port = port;
    ensure_noop_fn(ctx);
    if (pthread_create(&ins->nudge_thread, NULL, nudge_thread_main, ins) != 0) {
        (void)OH_JSVM_CloseInspector(ctx->env);
        pump_gate_release(gate);
        pthread_cond_destroy(&ins->nudge_cond);
        pthread_mutex_destroy(&ins->mu);
        free(ins);
        return NULL;
    }
    ins->nudge_started = true;
    ctx->inspector = ins;
    return ins;
}

bool jsvm_inspector_session_open(JsvmInspector *ins, uint64_t session_id) {
    if (!ins) return false;
    reap_zombies_not_self(ins);

    pthread_mutex_lock(&ins->mu);
    if (ins->stopping) {
        pthread_mutex_unlock(&ins->mu);
        return false;
    }
    uint16_t port = ins->port;
    char ws_path[128];
    memcpy(ws_path, ins->ws_path, sizeof(ws_path));
    pthread_mutex_unlock(&ins->mu);

    int fd = connect_loopback(port);
    if (fd < 0) return false;
    if (!ws_client_handshake(fd, port, ws_path)) {
        close(fd);
        return false;
    }

    JsvmInsSession *sess = (JsvmInsSession *)calloc(1, sizeof(JsvmInsSession));
    if (!sess) {
        close(fd);
        return false;
    }
    sess->ins = ins;
    sess->session_id = session_id;
    sess->sock_fd = fd;
    if (pthread_mutex_init(&sess->write_mu, NULL) != 0) {
        free(sess);
        close(fd);
        return false;
    }

    pthread_mutex_lock(&ins->mu);
    if (ins->stopping) {
        pthread_mutex_unlock(&ins->mu);
        destroy_session_joined(sess);
        return false;
    }
    sess->next = ins->sessions;
    ins->sessions = sess;
    if (pthread_create(&sess->reader_thread, NULL, session_reader_main, sess) == 0) {
        sess->thread_started = true;
    } else {
        ins->sessions = sess->next;
        pthread_mutex_unlock(&ins->mu);
        destroy_session_joined(sess);
        return false;
    }
    pthread_mutex_unlock(&ins->mu);
    bump_inspector_tx(ins);
    return true;
}

bool jsvm_inspector_message(JsvmInspector *ins, uint64_t session_id, const char *json, size_t len) {
    if (!ins || !json) return false;
    pthread_mutex_lock(&ins->mu);
    if (ins->stopping) {
        pthread_mutex_unlock(&ins->mu);
        return false;
    }
    JsvmInsSession *target = NULL;
    for (JsvmInsSession *s = ins->sessions; s; s = s->next) {
        if (s->session_id == session_id && !s->closed) {
            target = s;
            break;
        }
    }
    if (!target) {
        pthread_mutex_unlock(&ins->mu);
        return false;
    }
    pthread_mutex_lock(&target->write_mu);
    int fd = target->sock_fd;
    bool ok = !target->closed && fd >= 0 && ws_send_masked_frame(fd, 0x1u, (const uint8_t *)json, len, &ins->mask_seed);
    pthread_mutex_unlock(&target->write_mu);
    pthread_mutex_unlock(&ins->mu);
    if (ok) bump_inspector_tx(ins);
    return ok;
}

void jsvm_inspector_session_close(JsvmInspector *ins, uint64_t session_id) {
    if (!ins) return;
    pthread_mutex_lock(&ins->mu);
    JsvmInsSession **pp = &ins->sessions;
    JsvmInsSession *removed = NULL;
    while (*pp) {
        if ((*pp)->session_id == session_id) {
            removed = *pp;
            *pp = removed->next;
            removed->closed = true;
            break;
        }
        pp = &(*pp)->next;
    }
    if (removed) {
        pthread_mutex_lock(&removed->write_mu);
        if (removed->sock_fd >= 0) (void)shutdown(removed->sock_fd, SHUT_RDWR);
        pthread_mutex_unlock(&removed->write_mu);

        if (removed->thread_started && pthread_equal(pthread_self(), removed->reader_thread)) {
            /* Reader-thread self-close defers joining until stop or another thread reaps it. */
            removed->next = ins->zombies;
            ins->zombies = removed;
            removed = NULL;
        }
    }
    pthread_mutex_unlock(&ins->mu);

    if (removed) {
        if (removed->thread_started) (void)pthread_join(removed->reader_thread, NULL);
        destroy_session_joined(removed);
    }
}

void jsvm_inspector_close_sessions(JsvmInspector *ins) {
    if (!ins) return;
    pthread_mutex_lock(&ins->mu);
    for (JsvmInsSession *s = ins->sessions; s; s = s->next) {
        s->closed = true;
        pthread_mutex_lock(&s->write_mu);
        if (s->sock_fd >= 0) (void)shutdown(s->sock_fd, SHUT_RDWR);
        pthread_mutex_unlock(&s->write_mu);
    }
    pthread_mutex_unlock(&ins->mu);
}

void jsvm_inspector_stop(JsvmInspector *ins) {
    if (!ins) return;
    pthread_mutex_lock(&ins->mu);
    ins->stopping = true;
    pthread_cond_broadcast(&ins->nudge_cond);
    bool join_nudge = ins->nudge_started;
    ins->nudge_started = false;
    JsvmInsSession *live = ins->sessions;
    ins->sessions = NULL;
    JsvmInsSession *zombies = ins->zombies;
    ins->zombies = NULL;
    JsvmContext *ctx = ins->ctx;
    JsvmPumpGate *gate = ins->pump_gate;
    ins->pump_gate = NULL;
    for (JsvmInsSession *s = live; s; s = s->next) {
        s->closed = true;
        pthread_mutex_lock(&s->write_mu);
        if (s->sock_fd >= 0) (void)shutdown(s->sock_fd, SHUT_RDWR);
        pthread_mutex_unlock(&s->write_mu);
    }
    pthread_mutex_unlock(&ins->mu);

    if (gate) {
        pthread_mutex_lock(&gate->mu);
        gate->alive = false;
        gate->ctx = NULL;
        pthread_mutex_unlock(&gate->mu);
        pump_gate_release(gate);
    }

    if (ctx) {
        ctx->inspector = NULL;
        if (ctx->env) (void)OH_JSVM_CloseInspector(ctx->env);
    }

    if (join_nudge) (void)pthread_join(ins->nudge_thread, NULL);

    while (live) {
        JsvmInsSession *next = live->next;
        if (live->thread_started) (void)pthread_join(live->reader_thread, NULL);
        destroy_session_joined(live);
        live = next;
    }
    while (zombies) {
        JsvmInsSession *next = zombies->next;
        if (zombies->thread_started) (void)pthread_join(zombies->reader_thread, NULL);
        destroy_session_joined(zombies);
        zombies = next;
    }

    pthread_cond_destroy(&ins->nudge_cond);
    pthread_mutex_destroy(&ins->mu);
    free(ins);
}

void jsvm_inspector_console(JsvmContext *ctx, const JsvmValue *args, size_t argc, int level) {
    if (!ctx || !ctx->env || !ctx->inspector || !ctx->ref_orig_console) return;
    int idx = (level >= 0 && level < 5) ? level : 0;
    JSVM_Ref fn_ref = ctx->ref_orig_console_fns[idx] ? ctx->ref_orig_console_fns[idx] : ctx->ref_orig_console_fns[0];
    if (!fn_ref) return;

    JSVM_HandleScope hs = NULL;
    if (OH_JSVM_OpenHandleScope(ctx->env, &hs) != JSVM_OK) return;
    JSVM_Value this_obj = NULL, fn_val = NULL;
    if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_orig_console, &this_obj) == JSVM_OK && this_obj &&
        OH_JSVM_GetReferenceValue(ctx->env, fn_ref, &fn_val) == JSVM_OK && fn_val) {
        JSVM_Value stack_args[16];
        JSVM_Value *jargs = stack_args;
        bool alloc_ok = true;
        if (argc > 16) {
            jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
            if (!jargs) alloc_ok = false;
        }
        if (alloc_ok) {
            for (size_t i = 0; i < argc; i++) {
                JSVM_Value jv = NULL;
                if (!unwrap(ctx, args ? args[i] : NULL, &jv) || !jv) {
                    (void)OH_JSVM_GetUndefined(ctx->env, &jv);
                }
                jargs[i] = jv;
            }
            JSVM_Value ignored = NULL;
            (void)OH_JSVM_CallFunction(ctx->env, this_obj, fn_val, argc, argc > 0 ? jargs : NULL, &ignored);
            if (jargs != stack_args) free(jargs);
        }
    }
    clear_pending_js_exception(ctx);
    (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
}
