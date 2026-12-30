#define _POSIX_C_SOURCE 200809L
#define JSVM_EXPERIMENTAL

#include "jsvm_bridge.h"

#include <ark_runtime/jsvm.h>
#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
    bool borrowed_weak;
    bool borrowed_stack;
    JSVM_Value stack_jv;
    struct JsvmValSlot *prev;
    struct JsvmValSlot *next;
};

static __thread JsvmContext *tl_jsvm_entered_ctx = NULL;

struct JsvmRuntime {
    JSVM_VM vm;
    JSVM_Env active_env;
    JsvmContext *active_ctx;
    uint64_t max_heap_bytes;
};

typedef struct JsvmNativeCbBox {
    JsvmContext *ctx;
    JsvmNativeFn fn;
    JsvmF64HostFn f64_fn;
    JsvmLocalHostFn local_fn;
    JsvmAbortMsgFn abort_fn;
    void *abort_ctx;
    void *user_data;
    JsvmNativeDataFree free_ud;
    JSVM_CallbackStruct cb;
} JsvmNativeCbBox;

typedef struct JsvmKeyBox {
    JsvmContext *ctx;
    JSVM_Ref ref;
    struct JsvmKeyBox *prev;
    struct JsvmKeyBox *next;
} JsvmKeyBox;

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
    pthread_mutex_t scope_mu;
    pthread_cond_t scope_cv;
    bool scope_sync_ready;
    bool scope_busy;
    pthread_t scope_owner;
    uint32_t scope_depth;
    bool suspended;
    uint32_t suspended_depth;
    bool lock_held;
    void *opaque;
    bool tearing_down;

    struct JsvmValSlot *slots_head;
    JsvmKeyBox *keys_head;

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
    JSVM_Ref ref_reference_error_ctor;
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
    JSVM_Ref ref_proxy_ctor;
    JSVM_Ref ref_dv_byte_length_get;
    JSVM_Ref ref_ta_includes;
    JSVM_Ref ref_instanceof_fn;
    JSVM_Ref ref_function_bind;

    JsvmPromiseEntry *promises;
    uint64_t next_identity;
    JsvmRejectSlot reject_slot;
};

static const JSVM_TypeTag NATIVE_HANDLE_TAG = {
    0x7a92c4e18b1d45f0ULL,
    0xa1b2c3d4e5f60718ULL,
};

static pthread_once_t g_init_once = PTHREAD_ONCE_INIT;

typedef void (*JsvmFinalizeAbFn)(JSVM_Env env, void *data, void *hint, bool copied);
typedef JSVM_Status (*CreateAbExternalFn)(JSVM_Env env, void *externalData, size_t byteLength,
                                          JsvmFinalizeAbFn finalizeCb, void *finalizeHint,
                                          bool *copied, JSVM_Value *result);
static CreateAbExternalFn g_ext_ab_fn = NULL;
static pthread_once_t g_ext_ab_once = PTHREAD_ONCE_INIT;

static void resolve_ext_ab_fn(void) {
    // OHOS places libjsvm.so in the NDK linker namespace, where RTLD_DEFAULT cannot see it.
    void *h = dlopen("libjsvm.so", RTLD_LAZY | RTLD_NOLOAD);
    if (!h) h = dlopen("libjsvm.so", RTLD_LAZY);
    if (h) g_ext_ab_fn = (CreateAbExternalFn)dlsym(h, "OH_JSVM_CreateArrayBufferFromExternalMemory");
    if (!g_ext_ab_fn) g_ext_ab_fn = (CreateAbExternalFn)dlsym(RTLD_DEFAULT, "OH_JSVM_CreateArrayBufferFromExternalMemory");
}

static bool jsvm_acquire_vm_env_locked(JsvmContext *ctx) {
    if (OH_JSVM_AcquireLock(ctx->env) != JSVM_OK) return false;
    if (OH_JSVM_OpenVMScope(ctx->vm, &ctx->vm_scope) != JSVM_OK) {
        (void)OH_JSVM_ReleaseLock(ctx->env);
        return false;
    }
    if (OH_JSVM_OpenEnvScope(ctx->env, &ctx->env_scope) != JSVM_OK) {
        (void)OH_JSVM_CloseVMScope(ctx->vm, ctx->vm_scope);
        ctx->vm_scope = NULL;
        (void)OH_JSVM_ReleaseLock(ctx->env);
        return false;
    }
    ctx->lock_held = true;
    return true;
}

static void jsvm_release_vm_env_locked(JsvmContext *ctx) {
    if (ctx->env && ctx->env_scope) {
        (void)OH_JSVM_CloseEnvScope(ctx->env, ctx->env_scope);
        ctx->env_scope = NULL;
    }
    if (ctx->vm && ctx->vm_scope) {
        (void)OH_JSVM_CloseVMScope(ctx->vm, ctx->vm_scope);
        ctx->vm_scope = NULL;
    }
    if (ctx->lock_held && ctx->env) {
        (void)OH_JSVM_ReleaseLock(ctx->env);
    }
    ctx->lock_held = false;
}

static bool jsvm_enter_scope_only(JsvmContext *ctx) {
    if (!ctx || !ctx->vm || !ctx->env) return false;
    if (!ctx->scope_sync_ready) {
        if (ctx->scope_depth == 0 && !jsvm_acquire_vm_env_locked(ctx)) return false;
        ctx->scope_depth += 1;
        return true;
    }
    if (tl_jsvm_entered_ctx == ctx && !ctx->suspended) {
        ctx->scope_depth += 1;
        return true;
    }
    pthread_mutex_lock(&ctx->scope_mu);
    pthread_t self = pthread_self();
    while (ctx->scope_busy && !pthread_equal(ctx->scope_owner, self)) {
        pthread_cond_wait(&ctx->scope_cv, &ctx->scope_mu);
    }
    if (!ctx->scope_busy) {
        if (!jsvm_acquire_vm_env_locked(ctx)) {
            pthread_mutex_unlock(&ctx->scope_mu);
            return false;
        }
        ctx->scope_busy = true;
        ctx->scope_owner = self;
        ctx->scope_depth = 1;
    } else {
        ctx->scope_depth += 1;
    }
    tl_jsvm_entered_ctx = ctx;
    pthread_mutex_unlock(&ctx->scope_mu);
    return true;
}

static void jsvm_leave_scope_only(JsvmContext *ctx) {
    if (!ctx) return;
    if (!ctx->scope_sync_ready) {
        if (ctx->scope_depth == 0) return;
        ctx->scope_depth -= 1;
        if (ctx->scope_depth == 0) jsvm_release_vm_env_locked(ctx);
        return;
    }
    if (tl_jsvm_entered_ctx == ctx && !ctx->suspended && ctx->scope_depth > 1) {
        ctx->scope_depth -= 1;
        return;
    }
    pthread_mutex_lock(&ctx->scope_mu);
    if (ctx->scope_depth > 0) {
        ctx->scope_depth -= 1;
        if (ctx->scope_depth == 0) {
            if (tl_jsvm_entered_ctx == ctx) tl_jsvm_entered_ctx = NULL;
            jsvm_release_vm_env_locked(ctx);
            ctx->scope_busy = false;
            pthread_cond_broadcast(&ctx->scope_cv);
        }
    }
    pthread_mutex_unlock(&ctx->scope_mu);
}

static bool jsvm_open_scope(JsvmContext *ctx, JSVM_HandleScope *out_hs) {
    if (!jsvm_enter_scope_only(ctx)) return false;
    if (OH_JSVM_OpenHandleScope(ctx->env, out_hs) != JSVM_OK) {
        jsvm_leave_scope_only(ctx);
        return false;
    }
    return true;
}

static void jsvm_close_scope(JsvmContext *ctx, JSVM_HandleScope hs) {
    if (ctx && ctx->env && hs) (void)OH_JSVM_CloseHandleScope(ctx->env, hs);
    jsvm_leave_scope_only(ctx);
}

bool jsvm_context_in_active_scope(JsvmContext *ctx) {
    if (!ctx || !ctx->scope_sync_ready) return false;
    pthread_mutex_lock(&ctx->scope_mu);
    const bool active = ctx->scope_busy && pthread_equal(ctx->scope_owner, pthread_self()) && ctx->scope_depth > 0;
    pthread_mutex_unlock(&ctx->scope_mu);
    return active;
}

// OpenHarmony JSVM exposes OH_JSVM_AcquireLock/OH_JSVM_ReleaseLock (v8::Locker lifecycle) without v8::Unlocker, so dropping the lock mid-script destroys V8 per-thread scope state; mid-eval yield is refused at releaseForExternalEval and idle native-task yield holds no lock.
void jsvm_context_suspend_owner(JsvmContext *ctx) {
    (void)ctx;
}

void jsvm_context_resume_owner(JsvmContext *ctx) {
    (void)ctx;
}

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
    if (v->borrowed_stack) {
        *out = v->stack_jv;
        return v->stack_jv != NULL;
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

static void clear_pending_js_exception(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return;
    bool pending = false;
    if (OH_JSVM_IsExceptionPending(ctx->env, &pending) == JSVM_OK && pending) {
        JSVM_Value ignored = NULL;
        (void)OH_JSVM_GetAndClearLastException(ctx->env, &ignored);
    }
}

static char *jsvm_val_to_utf8_raw(JsvmContext *ctx, JSVM_Value v, size_t *out_len) {
    if (!ctx || !ctx->env || !v) return NULL;
    JSVM_Value str_val = NULL;
    JSVM_ValueType vt = JSVM_UNDEFINED;
    if (OH_JSVM_Typeof(ctx->env, v, &vt) != JSVM_OK) {
        clear_pending_js_exception(ctx);
        return NULL;
    }
    if (vt == JSVM_STRING) {
        str_val = v;
    } else {
        if (OH_JSVM_CoerceToString(ctx->env, v, &str_val) != JSVM_OK) {
            clear_pending_js_exception(ctx);
            return NULL;
        }
    }
    size_t u16_len = 0;
    if (OH_JSVM_GetValueStringUtf16(ctx->env, str_val, NULL, 0, &u16_len) != JSVM_OK) {
        clear_pending_js_exception(ctx);
        return NULL;
    }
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
    if (out_val) {
        *out_val = wrap(ctx, exc);
        if (out_err) {
            if (*out_val != NULL) {
                *out_err = NULL;
                if (out_err_len) *out_err_len = 0;
            } else {
                // Wrapping the exception failed under allocation pressure; avoid invoking user coercion hooks.
                char *oom = dup_bytes_nul("Out of memory", 13);
                *out_err = oom;
                if (out_err_len) *out_err_len = oom ? 13 : 0;
            }
        }
        return;
    }
    if (out_err) {
        size_t len = 0;
        char *msg = NULL;
        JSVM_ValueType evt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, exc, &evt) == JSVM_OK && evt == JSVM_OBJECT) {
            JSVM_Value stack_val = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, exc, "stack", &stack_val) == JSVM_OK && stack_val) {
                JSVM_ValueType svt = JSVM_UNDEFINED;
                if (OH_JSVM_Typeof(ctx->env, stack_val, &svt) == JSVM_OK && svt == JSVM_STRING) {
                    msg = jsvm_val_to_utf8_raw(ctx, stack_val, &len);
                    if (msg && len == 0) {
                        free(msg);
                        msg = NULL;
                    }
                }
            }
            clear_pending_js_exception(ctx);
        }
        if (!msg) {
            msg = jsvm_val_to_utf8_raw(ctx, exc, &len);
        }
        if (!msg) {
            clear_pending_js_exception(ctx);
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

/* ---- Runtime lifecycle ---- */

JsvmRuntime *jsvm_runtime_new(uint64_t max_heap_bytes, int *out_init_failed) {
    if (out_init_failed) *out_init_failed = 0;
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
        if (out_init_failed) *out_init_failed = 1;
        free(rt);
        return NULL;
    }
    (void)OH_JSVM_SetMicrotaskPolicy(rt->vm, JSVM_MICROTASK_EXPLICIT);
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
    if (rt->active_ctx) {
        if (jsvm_open_scope(rt->active_ctx, &hs)) {
            (void)OH_JSVM_MemoryPressureNotification(rt->active_env, JSVM_MEMORY_PRESSURE_LEVEL_CRITICAL);
            (void)OH_JSVM_MemoryPressureNotification(rt->active_env, JSVM_MEMORY_PRESSURE_LEVEL_NONE);
            jsvm_close_scope(rt->active_ctx, hs);
        }
        return;
    }
    JSVM_VMScope vs = NULL;
    if (OH_JSVM_OpenVMScope(rt->vm, &vs) == JSVM_OK) {
        JSVM_EnvScope es = NULL;
        if (OH_JSVM_OpenEnvScope(rt->active_env, &es) == JSVM_OK) {
            if (OH_JSVM_OpenHandleScope(rt->active_env, &hs) == JSVM_OK) {
                (void)OH_JSVM_MemoryPressureNotification(rt->active_env, JSVM_MEMORY_PRESSURE_LEVEL_CRITICAL);
                (void)OH_JSVM_MemoryPressureNotification(rt->active_env, JSVM_MEMORY_PRESSURE_LEVEL_NONE);
                (void)OH_JSVM_CloseHandleScope(rt->active_env, hs);
            }
            (void)OH_JSVM_CloseEnvScope(rt->active_env, es);
        }
        (void)OH_JSVM_CloseVMScope(rt->vm, vs);
    }
}

void jsvm_runtime_heap_stats(JsvmRuntime *rt, uint64_t *out_used, uint64_t *out_total) {
    if (out_used) *out_used = 0;
    if (out_total) *out_total = 0;
    if (!rt || !rt->vm) return;
    JSVM_HeapStatistics stats;
    memset(&stats, 0, sizeof(stats));
    if (rt->active_ctx) {
        if (jsvm_enter_scope_only(rt->active_ctx)) {
            if (OH_JSVM_GetHeapStatistics(rt->vm, &stats) == JSVM_OK) {
                if (out_used) *out_used = (uint64_t)stats.usedHeapSize;
                if (out_total) *out_total = (uint64_t)stats.totalHeapSize;
            }
            jsvm_leave_scope_only(rt->active_ctx);
        }
        return;
    }
    JSVM_VMScope vs = NULL;
    if (OH_JSVM_OpenVMScope(rt->vm, &vs) == JSVM_OK) {
        if (OH_JSVM_GetHeapStatistics(rt->vm, &stats) == JSVM_OK) {
            if (out_used) *out_used = (uint64_t)stats.usedHeapSize;
            if (out_total) *out_total = (uint64_t)stats.totalHeapSize;
        }
        (void)OH_JSVM_CloseVMScope(rt->vm, vs);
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
        capture_ref(ctx->env, global, "Proxy", &ctx->ref_proxy_ctor);
        capture_ref(ctx->env, global, "TypeError", &ctx->ref_type_error_ctor);
        capture_ref(ctx->env, global, "RangeError", &ctx->ref_range_error_ctor);
        capture_ref(ctx->env, global, "ReferenceError", &ctx->ref_reference_error_ctor);
        capture_ref(ctx->env, global, "SyntaxError", &ctx->ref_syntax_error_ctor);
        capture_ref(ctx->env, global, "URIError", &ctx->ref_uri_error_ctor);
        capture_ref(ctx->env, global, "EvalError", &ctx->ref_eval_error_ctor);
        capture_ref(ctx->env, global, "AggregateError", &ctx->ref_aggregate_error_ctor);

        JSVM_Value function_ctor = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "Function", &function_ctor) == JSVM_OK && function_ctor != NULL) {
            JSVM_Value fp = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, function_ctor, "prototype", &fp) == JSVM_OK && fp != NULL) {
                capture_ref(ctx->env, fp, "bind", &ctx->ref_function_bind);
            }
        }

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
        JSVM_Value u8a_ctor = NULL;
        if (object_ctor && OH_JSVM_GetNamedProperty(ctx->env, global, "Uint8Array", &u8a_ctor) == JSVM_OK && u8a_ctor != NULL) {
            JSVM_Value get_proto = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, object_ctor, "getPrototypeOf", &get_proto) == JSVM_OK && get_proto != NULL) {
                JSVM_Value ta_ctor = NULL;
                if (OH_JSVM_CallFunction(ctx->env, object_ctor, get_proto, 1, &u8a_ctor, &ta_ctor) == JSVM_OK && ta_ctor != NULL) {
                    JSVM_Value ta_proto = NULL;
                    if (OH_JSVM_GetNamedProperty(ctx->env, ta_ctor, "prototype", &ta_proto) == JSVM_OK && ta_proto != NULL) {
                        capture_ref(ctx->env, ta_proto, "includes", &ctx->ref_ta_includes);
                    }
                }
            }
        }
        JSVM_Value dv_ctor = NULL;
        if (object_ctor && OH_JSVM_GetNamedProperty(ctx->env, global, "DataView", &dv_ctor) == JSVM_OK && dv_ctor != NULL) {
            JSVM_Value dv_proto = NULL;
            JSVM_Value get_opd = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, dv_ctor, "prototype", &dv_proto) == JSVM_OK && dv_proto != NULL &&
                OH_JSVM_GetNamedProperty(ctx->env, object_ctor, "getOwnPropertyDescriptor", &get_opd) == JSVM_OK && get_opd != NULL) {
                JSVM_Value prop_key = NULL;
                if (create_js_string_utf8(ctx->env, "byteLength", 10, &prop_key) == JSVM_OK && prop_key != NULL) {
                    JSVM_Value opd_args[2] = { dv_proto, prop_key };
                    JSVM_Value desc = NULL;
                    if (OH_JSVM_CallFunction(ctx->env, object_ctor, get_opd, 2, opd_args, &desc) == JSVM_OK && desc != NULL) {
                        capture_ref(ctx->env, desc, "get", &ctx->ref_dv_byte_length_get);
                    }
                }
            }
        }
        JSVM_Value promise_ctor = NULL;
        if (OH_JSVM_GetNamedProperty(ctx->env, global, "Promise", &promise_ctor) == JSVM_OK && promise_ctor != NULL) {
            JSVM_Value pp = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, promise_ctor, "prototype", &pp) == JSVM_OK && pp != NULL) {
                capture_ref(ctx->env, pp, "then", &ctx->ref_promise_then);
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
    {
        const char *iof_src = "((l, r) => l instanceof r)";
        JSVM_Value s = NULL, fn_v = NULL;
        JSVM_Script sc = NULL;
        if (OH_JSVM_CreateStringUtf8(ctx->env, iof_src, strlen(iof_src), &s) == JSVM_OK && s &&
            OH_JSVM_CompileScript(ctx->env, s, NULL, 0, true, NULL, &sc) == JSVM_OK && sc &&
            OH_JSVM_RunScript(ctx->env, sc, &fn_v) == JSVM_OK && fn_v) {
            (void)OH_JSVM_CreateReference(ctx->env, fn_v, 1, &ctx->ref_instanceof_fn);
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

JsvmContext *jsvm_context_new(JsvmRuntime *rt, int *out_oom) {
    if (out_oom) *out_oom = 0;
    if (!rt || !rt->vm) return NULL;
    JsvmContext *ctx = (JsvmContext *)calloc(1, sizeof(JsvmContext));
    if (!ctx) {
        if (out_oom) *out_oom = 1;
        return NULL;
    }
    ctx->rt = rt;
    ctx->vm = rt->vm;
    ctx->next_identity = 1;

    if (pthread_mutex_init(&ctx->scope_mu, NULL) != 0) {
        free(ctx);
        return NULL;
    }
    if (pthread_cond_init(&ctx->scope_cv, NULL) != 0) {
        pthread_mutex_destroy(&ctx->scope_mu);
        free(ctx);
        return NULL;
    }
    ctx->scope_sync_ready = true;

    JSVM_VMScope init_vm_scope = NULL;
    if (OH_JSVM_OpenVMScope(ctx->vm, &init_vm_scope) != JSVM_OK) {
        pthread_cond_destroy(&ctx->scope_cv);
        pthread_mutex_destroy(&ctx->scope_mu);
        free(ctx);
        return NULL;
    }
    if (OH_JSVM_CreateEnv(ctx->vm, 0, NULL, &ctx->env) != JSVM_OK || !ctx->env) {
        (void)OH_JSVM_CloseVMScope(ctx->vm, init_vm_scope);
        pthread_cond_destroy(&ctx->scope_cv);
        pthread_mutex_destroy(&ctx->scope_mu);
        free(ctx);
        return NULL;
    }
    JSVM_EnvScope init_env_scope = NULL;
    if (OH_JSVM_OpenEnvScope(ctx->env, &init_env_scope) != JSVM_OK) {
        (void)OH_JSVM_DestroyEnv(ctx->env);
        (void)OH_JSVM_CloseVMScope(ctx->vm, init_vm_scope);
        pthread_cond_destroy(&ctx->scope_cv);
        pthread_mutex_destroy(&ctx->scope_mu);
        free(ctx);
        return NULL;
    }
    ctx->vm_scope = init_vm_scope;
    ctx->env_scope = init_env_scope;
    ctx->scope_busy = true;
    ctx->scope_owner = pthread_self();
    ctx->scope_depth = 1;
    capture_intrinsics(ctx);
    ctx->scope_depth = 0;
    ctx->scope_busy = false;
    ctx->env_scope = NULL;
    ctx->vm_scope = NULL;
    (void)OH_JSVM_CloseEnvScope(ctx->env, init_env_scope);
    (void)OH_JSVM_CloseVMScope(ctx->vm, init_vm_scope);

    rt->active_env = ctx->env;
    rt->active_ctx = ctx;
    return ctx;
}

void jsvm_context_free(JsvmContext *ctx) {
    if (!ctx) return;
    if (ctx->rt && ctx->rt->active_env == ctx->env) ctx->rt->active_env = NULL;
    if (ctx->rt && ctx->rt->active_ctx == ctx) ctx->rt->active_ctx = NULL;

    bool in_scope = jsvm_enter_scope_only(ctx);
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

    JsvmKeyBox *kbox = ctx->keys_head;
    ctx->keys_head = NULL;
    while (kbox) {
        JsvmKeyBox *next = kbox->next;
        if (kbox->ref && ctx->env) (void)OH_JSVM_DeleteReference(ctx->env, kbox->ref);
        kbox->ctx = NULL;
        kbox->ref = NULL;
        kbox->prev = NULL;
        kbox->next = NULL;
        kbox = next;
    }

    ctx->tearing_down = true;
    if (tl_jsvm_entered_ctx == ctx) tl_jsvm_entered_ctx = NULL;
    if (ctx->env) {
        delete_ref_if_set(ctx->env, &ctx->ref_json_parse);
        delete_ref_if_set(ctx->env, &ctx->ref_json_stringify);
        delete_ref_if_set(ctx->env, &ctx->ref_reflect_construct);
        delete_ref_if_set(ctx->env, &ctx->ref_object_keys);
        delete_ref_if_set(ctx->env, &ctx->ref_symbol_for);
        delete_ref_if_set(ctx->env, &ctx->ref_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_type_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_range_error_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_reference_error_ctor);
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
        delete_ref_if_set(ctx->env, &ctx->ref_proxy_ctor);
        delete_ref_if_set(ctx->env, &ctx->ref_dv_byte_length_get);
        delete_ref_if_set(ctx->env, &ctx->ref_ta_includes);
        delete_ref_if_set(ctx->env, &ctx->ref_instanceof_fn);
        delete_ref_if_set(ctx->env, &ctx->ref_function_bind);

        if (in_scope && ctx->env_scope) {
            (void)OH_JSVM_CloseEnvScope(ctx->env, ctx->env_scope);
            ctx->env_scope = NULL;
        }
        if (in_scope && ctx->lock_held) {
            (void)OH_JSVM_ReleaseLock(ctx->env);
            ctx->lock_held = false;
        }
        (void)OH_JSVM_DestroyEnv(ctx->env);
        ctx->env = NULL;
    }
    if (in_scope) {
        if (ctx->vm && ctx->vm_scope) {
            (void)OH_JSVM_CloseVMScope(ctx->vm, ctx->vm_scope);
            ctx->vm_scope = NULL;
        }
        ctx->scope_depth = 0;
        ctx->scope_busy = false;
    }
    if (ctx->scope_sync_ready) {
        ctx->scope_sync_ready = false;
        pthread_cond_destroy(&ctx->scope_cv);
        pthread_mutex_destroy(&ctx->scope_mu);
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
    if (!jsvm_open_scope(ctx, &hs)) {
        out.err = dup_bytes_nul("Out of memory", 13);
        out.err_len = out.err ? 13 : 0;
        return out;
    }

    JSVM_Value val = NULL;
    JSVM_Status st = compile_and_run_internal(ctx, src, src_len, filename, filename_len, &val);
    if (st != JSVM_OK || val == NULL) {
        out.err = take_exception_string(ctx, &out.err_len);
        jsvm_close_scope(ctx, hs);
        return out;
    }

    if (stringify_result) {
        JSVM_ValueType vt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, val, &vt) == JSVM_OK && vt != JSVM_UNDEFINED && vt != JSVM_NULL) {
            if (vt == JSVM_OBJECT || vt == JSVM_FUNCTION || vt == JSVM_EXTERNAL) {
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
        clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

void jsvm_eval_result_free(JsvmEvalResult r) {
    free(r.result);
    free(r.err);
}

JsvmValueResult jsvm_eval_value(JsvmContext *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len) {
    JsvmValueResult out = { NULL, NULL, NULL, 0 };
    if (!ctx || !ctx->env) {
        out.err = dup_bytes_nul("no context", 10);
        out.err_len = out.err ? 10 : 0;
        return out;
    }
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) {
        out.err = dup_bytes_nul("Out of memory", 13);
        out.err_len = out.err ? 13 : 0;
        return out;
    }
    JSVM_Value val = NULL;
    JSVM_Status st = compile_and_run_internal(ctx, src, src_len, filename, filename_len, &val);
    if (st != JSVM_OK || val == NULL) {
        capture_exception_value_and_text(ctx, &out.exception, &out.err, &out.err_len);
        jsvm_close_scope(ctx, hs);
        return out;
    }
    out.value = wrap(ctx, val);
    if (!out.value) {
        out.err = dup_bytes_nul("Out of memory", 13);
        out.err_len = out.err ? 13 : 0;
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

void jsvm_value_result_free_err(JsvmValueResult r) {
    free(r.err);
}

void jsvm_process_pending_jobs(JsvmContext *ctx) {
    if (!ctx || !ctx->vm) return;
    if (jsvm_enter_scope_only(ctx)) {
        (void)OH_JSVM_PerformMicrotaskCheckpoint(ctx->vm);
        jsvm_leave_scope_only(ctx);
    }
}

/* ---- Values & Refs ---- */

JsvmValue jsvm_undefined(void) { return JSVM_SENTINEL_UNDEF; }
JsvmValue jsvm_null(void) { return JSVM_SENTINEL_NULL; }

JsvmValue jsvm_dup(JsvmContext *ctx, JsvmValue v) {
    if (is_sentinel(v)) return v;
    if (v->borrowed_stack) {
        if (!ctx || !ctx->env || ctx->tearing_down || !v->stack_jv) return NULL;
        JSVM_HandleScope hs = NULL;
        if (!jsvm_open_scope(ctx, &hs)) return NULL;
        JsvmValue res = wrap(ctx, v->stack_jv);
        jsvm_close_scope(ctx, hs);
        return res;
    }
    if (v->borrowed_weak) {
        if (!ctx || !ctx->env || ctx->tearing_down || !v->ref) return NULL;
        JSVM_HandleScope hs = NULL;
        if (!jsvm_open_scope(ctx, &hs)) return NULL;
        JSVM_Value jv = NULL;
        JsvmValue res = NULL;
        if (OH_JSVM_GetReferenceValue(ctx->env, v->ref, &jv) == JSVM_OK && jv != NULL) {
            res = wrap(ctx, jv);
        }
        jsvm_close_scope(ctx, hs);
        return res;
    }
    v->refcount += 1;
    return v;
}

void jsvm_free_value(JsvmContext *ctx, JsvmValue v) {
    if (is_sentinel(v) || v->borrowed_weak || v->borrowed_stack) return;
    if (v->refcount > 1) {
        v->refcount -= 1;
        return;
    }
    if (ctx) {
        if (v->prev) v->prev->next = v->next;
        else if (ctx->slots_head == v) ctx->slots_head = v->next;
        if (v->next) v->next->prev = v->prev;
        if (!ctx->tearing_down && ctx->env && v->ref) {
            if (jsvm_enter_scope_only(ctx)) {
                (void)OH_JSVM_DeleteReference(ctx->env, v->ref);
                jsvm_leave_scope_only(ctx);
            }
        }
    }
    free(v);
}

JsvmValue jsvm_new_bool(JsvmContext *ctx, bool v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_GetBoolean(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_int32(JsvmContext *ctx, int32_t v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateInt32(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_float64(JsvmContext *ctx, double v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateDouble(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_string(JsvmContext *ctx, const char *utf8, size_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (create_js_string_utf8(ctx->env, utf8, len, &jv) == JSVM_OK) res = wrap(ctx, jv);
    else clear_pending_js_exception(ctx);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_string_utf16(JsvmContext *ctx, const uint16_t *utf16, size_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    static const char16_t empty_u16 = 0;
    const char16_t *ptr = (utf16 && len > 0) ? (const char16_t *)utf16 : &empty_u16;
    if (OH_JSVM_CreateStringUtf16(ctx->env, ptr, len, &jv) == JSVM_OK) res = wrap(ctx, jv);
    else clear_pending_js_exception(ctx);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_object(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateObject(ctx->env, &jv) == JSVM_OK && jv) {
        res = wrap(ctx, jv);
    } else {
        clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_array(JsvmContext *ctx, uint32_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (len <= 0x7fffffffu) {
        if (OH_JSVM_CreateArrayWithLength(ctx->env, len, &jv) == JSVM_OK && jv) {
            res = wrap(ctx, jv);
        } else {
            clear_pending_js_exception(ctx);
        }
    } else if (OH_JSVM_CreateArrayWithLength(ctx->env, 0, &jv) == JSVM_OK && jv) {
        // V8's Array::New(int) clamps lengths above INT32_MAX; expand via Uint32 .length assignment.
        JSVM_Value jlen = NULL;
        if (OH_JSVM_CreateUint32(ctx->env, len, &jlen) == JSVM_OK && jlen &&
            OH_JSVM_SetNamedProperty(ctx->env, jv, "length", jlen) == JSVM_OK) {
            res = wrap(ctx, jv);
        } else {
            clear_pending_js_exception(ctx);
        }
    } else {
        clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

/* ---- Type predicates ---- */

static bool query_typeof(JsvmContext *ctx, JsvmValue v, JSVM_ValueType *out_type) {
    if (!ctx || !ctx->env) return false;
    if (!v || v == JSVM_SENTINEL_UNDEF) { *out_type = JSVM_UNDEFINED; return true; }
    if (v == JSVM_SENTINEL_NULL) { *out_type = JSVM_NULL; return true; }
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool ok = unwrap(ctx, v, &jv) && OH_JSVM_Typeof(ctx->env, jv, out_type) == JSVM_OK;
    jsvm_close_scope(ctx, hs);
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
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsArray(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_is_function(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) {
        JSVM_ValueType t = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, jv, &t) == JSVM_OK && t == JSVM_FUNCTION) res = true;
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_is_constructor(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) {
        (void)OH_JSVM_IsConstructor(ctx->env, jv, &res);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

/* ---- Conversions ---- */

bool jsvm_to_bool(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || v == NULL || v == JSVM_SENTINEL_UNDEF || v == JSVM_SENTINEL_NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_to_int32(JsvmContext *ctx, JsvmValue v, int32_t *out) {
    if (!ctx || !ctx->env || !out) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_to_float64(JsvmContext *ctx, JsvmValue v, double *out) {
    if (!ctx || !ctx->env || !out) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_to_float64_or_throw(JsvmContext *ctx, JsvmValue v, double *out) {
    if (!ctx || !ctx->env || !out) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value nv = NULL;
        if (OH_JSVM_CoerceToNumber(ctx->env, jv, &nv) == JSVM_OK && nv != NULL) {
            ok = OH_JSVM_GetValueDouble(ctx->env, nv, out) == JSVM_OK;
        } else {
            clear_pending_throw_storage(ctx);
            JSVM_Value exc = NULL;
            if (OH_JSVM_GetAndClearLastException(ctx->env, &exc) == JSVM_OK && exc) {
                ctx->pending_throw_val = wrap(ctx, exc);
                if (!ctx->pending_throw_val) {
                    ctx->pending_throw_msg = dup_bytes_nul("Cannot convert value to number", 30);
                }
                ctx->has_pending_throw = true;
            } else {
                ctx->pending_throw_msg = dup_bytes_nul("Cannot convert value to number", 30);
                ctx->has_pending_throw = true;
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return ok;
}

char *jsvm_value_to_utf8_n(JsvmContext *ctx, JsvmValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    char *res = NULL;
    if (unwrap(ctx, v, &jv)) {
        res = jsvm_val_to_utf8_raw(ctx, jv, out_len);
        if (!res) clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

uint16_t *jsvm_value_to_utf16_n(JsvmContext *ctx, JsvmValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

char *jsvm_json_stringify(JsvmContext *ctx, JsvmValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || !v || v == JSVM_SENTINEL_UNDEF) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_json_parse(JsvmContext *ctx, const char *utf8, size_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

/* ---- Properties, Arrays, Symbols, Call ---- */

JsvmValue jsvm_get_global(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value g = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_GetGlobal(ctx->env, &g) == JSVM_OK && g) res = wrap(ctx, g);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_get_property(JsvmContext *ctx, JsvmValue obj, const char *key) {
    if (!ctx || !ctx->env || !obj || !key || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_set_property(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val) {
    if (!ctx || !ctx->env || !obj || !key || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jo = NULL;
    JSVM_Value jv = NULL;
    JSVM_Value jk = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo) && unwrap(ctx, val, &jv) &&
        create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        ok = OH_JSVM_SetProperty(ctx->env, jo, jk, jv) == JSVM_OK;
        if (!ok) clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_has_property(JsvmContext *ctx, JsvmValue obj, const char *key) {
    if (!ctx || !ctx->env || !obj || !key || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jo = NULL;
    JSVM_Value jk = NULL;
    bool res = false;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        if (OH_JSVM_HasProperty(ctx->env, jo, jk, &res) != JSVM_OK) {
            clear_pending_js_exception(ctx);
            res = false;
        }
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_get_index(JsvmContext *ctx, JsvmValue obj, uint32_t index) {
    if (!ctx || !ctx->env || !obj || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_set_index(JsvmContext *ctx, JsvmValue obj, uint32_t index, JsvmValue val) {
    if (!ctx || !ctx->env || !obj || obj == JSVM_SENTINEL_UNDEF || obj == JSVM_SENTINEL_NULL) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jo = NULL;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo) && unwrap(ctx, val, &jv)) {
        ok = OH_JSVM_SetElement(ctx->env, jo, index, jv) == JSVM_OK;
        if (!ok) clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_get_length(JsvmContext *ctx, JsvmValue obj, uint32_t *out_len) {
    if (!ctx || !ctx->env || !out_len || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_set_length(JsvmContext *ctx, JsvmValue obj, uint32_t length) {
    if (!ctx || !ctx->env || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_define_data_property(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val, bool writable) {
    if (!ctx || !ctx->env || !key || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_strict_equal(JsvmContext *ctx, JsvmValue a, JsvmValue b) {
    if (!ctx || !ctx->env) return false;
    JsvmValue na = a ? a : JSVM_SENTINEL_UNDEF;
    JsvmValue nb = b ? b : JSVM_SENTINEL_UNDEF;
    if (is_sentinel(na) || is_sentinel(nb)) return na == nb;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value ja = NULL;
    JSVM_Value jb = NULL;
    bool eq = false;
    if (unwrap(ctx, a, &ja) && unwrap(ctx, b, &jb)) {
        (void)OH_JSVM_StrictEquals(ctx->env, ja, jb, &eq);
    }
    jsvm_close_scope(ctx, hs);
    return eq;
}

bool jsvm_same_value(JsvmContext *ctx, JsvmValue a, JsvmValue b) {
    if (!ctx || !ctx->env) return false;
    JsvmValue na = a ? a : JSVM_SENTINEL_UNDEF;
    JsvmValue nb = b ? b : JSVM_SENTINEL_UNDEF;
    if (is_sentinel(na) || is_sentinel(nb)) return na == nb;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value ja = NULL;
    JSVM_Value jb = NULL;
    bool eq = false;
    if (unwrap(ctx, a, &ja) && unwrap(ctx, b, &jb)) {
        bool strict = false;
        if (OH_JSVM_StrictEquals(ctx->env, ja, jb, &strict) == JSVM_OK && strict) {
            /* Object.is(+0, -0) is false while === is true. */
            JSVM_ValueType ta = JSVM_UNDEFINED, tb = JSVM_UNDEFINED;
            if (OH_JSVM_Typeof(ctx->env, ja, &ta) == JSVM_OK && ta == JSVM_NUMBER &&
                OH_JSVM_Typeof(ctx->env, jb, &tb) == JSVM_OK && tb == JSVM_NUMBER) {
                double da = 0.0, db = 0.0;
                if (OH_JSVM_GetValueDouble(ctx->env, ja, &da) == JSVM_OK &&
                    OH_JSVM_GetValueDouble(ctx->env, jb, &db) == JSVM_OK &&
                    da == 0.0 && db == 0.0) {
                    eq = (__builtin_signbit(da) != 0) == (__builtin_signbit(db) != 0);
                } else {
                    eq = true;
                }
            } else {
                eq = true;
            }
        } else {
            /* Object.is(NaN, NaN) is true while === is false. */
            JSVM_ValueType ta = JSVM_UNDEFINED, tb = JSVM_UNDEFINED;
            if (OH_JSVM_Typeof(ctx->env, ja, &ta) == JSVM_OK && ta == JSVM_NUMBER &&
                OH_JSVM_Typeof(ctx->env, jb, &tb) == JSVM_OK && tb == JSVM_NUMBER) {
                double da = 0.0, db = 0.0;
                if (OH_JSVM_GetValueDouble(ctx->env, ja, &da) == JSVM_OK &&
                    OH_JSVM_GetValueDouble(ctx->env, jb, &db) == JSVM_OK) {
                    eq = (da != da) && (db != db);
                }
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return eq;
}

JsvmValue jsvm_get_pristine_bind(JsvmContext *ctx) {
    if (!ctx || !ctx->env || !ctx->ref_function_bind) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_function_bind, &jv) == JSVM_OK && jv) {
        res = wrap(ctx, jv);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_symbol(JsvmContext *ctx, const char *desc, size_t desc_len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value js_desc = NULL;
    JsvmValue res = NULL;
    if (create_js_string_utf8(ctx->env, desc, desc_len, &js_desc) == JSVM_OK) {
        JSVM_Value sym = NULL;
        if (OH_JSVM_CreateSymbol(ctx->env, js_desc, &sym) == JSVM_OK) res = wrap(ctx, sym);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_symbol_for(JsvmContext *ctx, const char *key, size_t key_len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_call(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, const JsvmValue *args, size_t argc, char **out_err, size_t *out_err_len) {
    if (out_err) *out_err = NULL;
    if (out_err_len) *out_err_len = 0;
    if (!ctx || !ctx->env || is_sentinel(fn_val)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;

    JSVM_Value jfn = NULL;
    JSVM_Value jthis = NULL;
    JsvmValue res = NULL;
    if (!unwrap(ctx, fn_val, &jfn) || !unwrap(ctx, this_val, &jthis)) {
        jsvm_close_scope(ctx, hs);
        return NULL;
    }

    JSVM_Value stack_args[16];
    JSVM_Value *jargs = stack_args;
    if (argc > 16) {
        jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
        if (!jargs) {
            jsvm_close_scope(ctx, hs);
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
    jsvm_close_scope(ctx, hs);
    return res;
}

/* ---- Date, BigInt, Map, Set ---- */

bool jsvm_is_date(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsDate(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_date_to_ms(JsvmContext *ctx, JsvmValue v, int64_t *out) {
    if (!ctx || !ctx->env || !out || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        double ms = 0.0;
        if (OH_JSVM_GetDateValue(ctx->env, jv, &ms) == JSVM_OK && isfinite(ms) &&
            ms >= -9223372036854775808.0 && ms < 9223372036854775808.0) {
            *out = (int64_t)ms;
            ok = true;
        }
    }
    jsvm_close_scope(ctx, hs);
    return ok;
}

JsvmValue jsvm_new_date(JsvmContext *ctx, int64_t ms) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateDate(ctx->env, (double)ms, &jv) == JSVM_OK) res = wrap(ctx, jv);
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_is_bigint(JsvmContext *ctx, JsvmValue v) {
    JSVM_ValueType t = JSVM_UNDEFINED;
    return query_typeof(ctx, v, &t) && t == JSVM_BIGINT;
}

JsvmValue jsvm_new_bigint_i64(JsvmContext *ctx, int64_t v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateBigintInt64(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_bigint_u64(JsvmContext *ctx, uint64_t v) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateBigintUint64(ctx->env, v, &jv) == JSVM_OK) res = wrap(ctx, jv);
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_bigint_to_i64(JsvmContext *ctx, JsvmValue v, int64_t *out) {
    if (!ctx || !ctx->env || !out || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        bool lossless = false;
        if (OH_JSVM_GetValueBigintInt64(ctx->env, jv, out, &lossless) == JSVM_OK && lossless) ok = true;
    }
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_bigint_to_u64(JsvmContext *ctx, JsvmValue v, uint64_t *out) {
    if (!ctx || !ctx->env || !out || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool ok = false;
    if (unwrap(ctx, v, &jv)) {
        bool lossless = false;
        if (OH_JSVM_GetValueBigintUint64(ctx->env, jv, out, &lossless) == JSVM_OK && lossless) ok = true;
    }
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_is_map(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsMap(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_is_set(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsSet(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_map(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateMap(ctx->env, &jv) == JSVM_OK) res = wrap(ctx, jv);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_set(JsvmContext *ctx) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateSet(ctx->env, &jv) == JSVM_OK) res = wrap(ctx, jv);
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_map_set(JsvmContext *ctx, JsvmValue map, JsvmValue key, JsvmValue val) {
    if (!ctx || !ctx->env || is_sentinel(map)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_set_add(JsvmContext *ctx, JsvmValue set, JsvmValue val) {
    if (!ctx || !ctx->env || is_sentinel(set)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return ok;
}

static size_t collection_size(JsvmContext *ctx, JsvmValue v, bool want_map) {
    if (!ctx || !ctx->env || is_sentinel(v)) return 0;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return 0;
    JSVM_Value jv = NULL;
    size_t out = 0;
    if (unwrap(ctx, v, &jv)) {
        bool match = false;
        JSVM_Status chk = want_map ? OH_JSVM_IsMap(ctx->env, jv, &match) : OH_JSVM_IsSet(ctx->env, jv, &match);
        if (chk == JSVM_OK && match) {
            JSVM_Value sv = NULL;
            if (OH_JSVM_GetNamedProperty(ctx->env, jv, "size", &sv) == JSVM_OK && sv) {
                double d = 0.0;
                if (OH_JSVM_GetValueDouble(ctx->env, sv, &d) == JSVM_OK) {
                    if (isfinite(d) && d >= 0.0 && d <= 9007199254740991.0 && floor(d) == d) {
                        out = (size_t)d;
                    } else {
                        out = SIZE_MAX;
                    }
                } else {
                    out = SIZE_MAX;
                }
            } else {
                out = SIZE_MAX;
            }
        }
    }
    clear_pending_js_exception(ctx);
    jsvm_close_scope(ctx, hs);
    return out;
}

size_t jsvm_map_size(JsvmContext *ctx, JsvmValue map) { return collection_size(ctx, map, true); }
size_t jsvm_set_size(JsvmContext *ctx, JsvmValue set) { return collection_size(ctx, set, false); }

char *jsvm_map_to_json(JsvmContext *ctx, JsvmValue map, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || is_sentinel(map)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

char *jsvm_set_to_json(JsvmContext *ctx, JsvmValue set, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || is_sentinel(set)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_map_from_json(JsvmContext *ctx, const char *json, size_t len) {
    JsvmValue parsed = jsvm_json_parse(ctx, json, len);
    if (!parsed) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) {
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
    jsvm_close_scope(ctx, hs);
    jsvm_free_value(ctx, parsed);
    return out;
}

JsvmValue jsvm_new_set_from_json(JsvmContext *ctx, const char *json, size_t len) {
    JsvmValue parsed = jsvm_json_parse(ctx, json, len);
    if (!parsed) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) {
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
    jsvm_close_scope(ctx, hs);
    jsvm_free_value(ctx, parsed);
    return out;
}

bool jsvm_map_foreach(JsvmContext *ctx, JsvmValue map, void *cb_ctx, JsvmMapForEachFn cb) {
    if (!ctx || !ctx->env || !cb || is_sentinel(map) || !ctx->ref_map_entries) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
                            if (OH_JSVM_GetElement(ctx->env, pair, 0, &jk) != JSVM_OK || !jk ||
                                OH_JSVM_GetElement(ctx->env, pair, 1, &jv) != JSVM_OK || !jv) {
                                ok = false;
                                break;
                            }
                            JsvmValue wk = wrap(ctx, jk);
                            JsvmValue wv = wrap(ctx, jv);
                            if (!wk || !wv) {
                                if (wk) jsvm_free_value(ctx, wk);
                                if (wv) jsvm_free_value(ctx, wv);
                                ok = false;
                                break;
                            }
                            bool keep_going = cb(ctx, cb_ctx, wk, wv);
                            jsvm_free_value(ctx, wk);
                            jsvm_free_value(ctx, wv);
                            if (!keep_going) break;
                        } else {
                            ok = false;
                            break;
                        }
                    }
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_set_foreach(JsvmContext *ctx, JsvmValue set, void *cb_ctx, JsvmSetForEachFn cb) {
    if (!ctx || !ctx->env || !cb || is_sentinel(set) || !ctx->ref_set_values) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
                            if (!wv) {
                                ok = false;
                                break;
                            }
                            bool keep_going = cb(ctx, cb_ctx, wv);
                            jsvm_free_value(ctx, wv);
                            if (!keep_going) break;
                        } else {
                            ok = false;
                            break;
                        }
                    }
                }
            }
        }
    }
    clear_pending_js_exception(ctx);
    jsvm_close_scope(ctx, hs);
    return ok;
}

/* ---- Buffers: ArrayBuffer, TypedArray, DataView ---- */

bool jsvm_is_array_buffer(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsArraybuffer(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_is_typed_array(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsTypedarray(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_is_data_view(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsDataview(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_array_buffer_copy(JsvmContext *ctx, const uint8_t *bytes, size_t len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    void *data = NULL;
    JSVM_Value ab = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateArraybuffer(ctx->env, len, &data, &ab) == JSVM_OK && ab) {
        if (len > 0 && bytes && data) memcpy(data, bytes, len);
        res = wrap(ctx, ab);
    } else {
        clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

static void external_ab_finalize(JSVM_Env env, void *data, void *hint, bool copied) {
    (void)env;
    (void)data;
    (void)copied;
    JsvmBufferBox *box = (JsvmBufferBox *)hint;
    if (!box) return;
    if (box->deleter) box->deleter(box->user_data);
    free(box);
}

static void empty_ab_finalize(JSVM_Env env, void *finalizeData, void *finalizeHint) {
    (void)env;
    (void)finalizeHint;
    JsvmBufferBox *box = (JsvmBufferBox *)finalizeData;
    if (!box) return;
    if (box->deleter) box->deleter(box->user_data);
    free(box);
}

JsvmValue jsvm_new_array_buffer_no_copy(JsvmContext *ctx, uint8_t *bytes, size_t len, JsvmBufferDeleter deleter, void *user_data) {
    if (!ctx || !ctx->env) {
        if (deleter) deleter(user_data);
        return NULL;
    }
    if (len == 0) {
        JSVM_HandleScope hs = NULL;
        if (jsvm_open_scope(ctx, &hs)) {
            void *data_ignored = NULL;
            JSVM_Value ab = NULL;
            if (OH_JSVM_CreateArraybuffer(ctx->env, 0, &data_ignored, &ab) == JSVM_OK && ab) {
                JsvmBufferBox *box = NULL;
                bool fin_ok = true;
                if (deleter) {
                    box = (JsvmBufferBox *)calloc(1, sizeof(JsvmBufferBox));
                    if (!box || OH_JSVM_AddFinalizer(ctx->env, ab, box, empty_ab_finalize, NULL, NULL) != JSVM_OK) {
                        free(box);
                        box = NULL;
                        fin_ok = false;
                        clear_pending_js_exception(ctx);
                    } else {
                        box->deleter = deleter;
                        box->user_data = user_data;
                    }
                }
                if (fin_ok) {
                    JsvmValue res = wrap(ctx, ab);
                    if (res) {
                        jsvm_close_scope(ctx, hs);
                        return res;
                    }
                    if (box) box->deleter = NULL;
                    clear_pending_js_exception(ctx);
                }
            } else {
                clear_pending_js_exception(ctx);
            }
            jsvm_close_scope(ctx, hs);
        }
        if (deleter) deleter(user_data);
        return NULL;
    }
    pthread_once(&g_ext_ab_once, resolve_ext_ab_fn);
    CreateAbExternalFn ext_ab_fn = g_ext_ab_fn;

    if (ext_ab_fn && (((uintptr_t)bytes & 7u) == 0)) {
        JSVM_HandleScope hs = NULL;
        if (jsvm_open_scope(ctx, &hs)) {
            JsvmBufferBox *box = (JsvmBufferBox *)calloc(1, sizeof(JsvmBufferBox));
            if (box) {
                box->deleter = deleter;
                box->user_data = user_data;
                box->external_ptr = bytes;
                bool copied = false;
                JSVM_Value ab = NULL;
                if (ext_ab_fn(ctx->env, bytes, len, external_ab_finalize, box, &copied, &ab) == JSVM_OK && ab) {
                    if (copied) {
                        /* Reject copy fallbacks so zero-copy ownership and host/JS shared visibility hold strictly. */
                        box->deleter = NULL;
                        clear_pending_js_exception(ctx);
                        jsvm_close_scope(ctx, hs);
                        if (deleter) deleter(user_data);
                        return NULL;
                    }
                    JsvmValue res = wrap(ctx, ab);
                    if (!res) {
                        /* Disarm box deleter and fire it once now so wrap failure releases host ownership immediately without double free on later GC. */
                        box->deleter = NULL;
                        clear_pending_js_exception(ctx);
                        jsvm_close_scope(ctx, hs);
                        if (deleter) deleter(user_data);
                        return NULL;
                    }
                    jsvm_close_scope(ctx, hs);
                    return res;
                }
                clear_pending_js_exception(ctx);
                free(box);
            }
            jsvm_close_scope(ctx, hs);
        }
    }

    if (deleter) deleter(user_data);
    return NULL;
}

uint8_t *jsvm_array_buffer_data(JsvmContext *ctx, JsvmValue ab, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || is_sentinel(ab)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_typed_array(JsvmContext *ctx, JsvmValue ab, int kind, size_t byte_offset, size_t length) {
    if (!ctx || !ctx->env || is_sentinel(ab) || kind < 0 || kind > 10) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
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
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
                    bool ta_ok = true;
                    if (len == 0 && ctx->ref_ta_includes) {
                        JSVM_Value fn_inc = NULL;
                        JSVM_Value inc_res = NULL;
                        if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_ta_includes, &fn_inc) != JSVM_OK ||
                            !fn_inc ||
                            OH_JSVM_CallFunction(ctx->env, jta, fn_inc, 0, NULL, &inc_res) != JSVM_OK) {
                            clear_pending_js_exception(ctx);
                            ta_ok = false;
                        }
                    }
                    if (ta_ok) {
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
    }
    clear_pending_js_exception(ctx);
    jsvm_close_scope(ctx, hs);
    return res;
}

JsvmValue jsvm_new_data_view(JsvmContext *ctx, JsvmValue ab, size_t byte_offset, size_t byte_length) {
    if (!ctx || !ctx->env || is_sentinel(ab)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

uint8_t *jsvm_data_view_data(JsvmContext *ctx, JsvmValue dv, size_t *byte_offset, size_t *byte_length, size_t *buffer_byte_length) {
    if (byte_offset) *byte_offset = 0;
    if (byte_length) *byte_length = 0;
    if (buffer_byte_length) *buffer_byte_length = 0;
    if (!ctx || !ctx->env || is_sentinel(dv)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
                        bool bounds_ok = (off <= ab_len && blen <= ab_len - off);
                        if (bounds_ok && blen == 0 && ctx->ref_dv_byte_length_get) {
                            JSVM_Value dv_len_get = NULL;
                            JSVM_Value dv_len_res = NULL;
                            if (OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_dv_byte_length_get, &dv_len_get) != JSVM_OK ||
                                !dv_len_get ||
                                OH_JSVM_CallFunction(ctx->env, jdv, dv_len_get, 0, NULL, &dv_len_res) != JSVM_OK) {
                                clear_pending_js_exception(ctx);
                                bounds_ok = false;
                            }
                        }
                        if (bounds_ok) {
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
    jsvm_close_scope(ctx, hs);
    return res;
}

uint64_t jsvm_object_identity(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return 0;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return 0;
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
                        if (OH_JSVM_GetValueDouble(ctx->env, existing, &d) == JSVM_OK && isfinite(d) && d > 0.0 && d <= 9007199254740991.0) {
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
    jsvm_close_scope(ctx, hs);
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

static JSVM_Value jsvm_escape_and_close_scope(JSVM_Env env, JSVM_EscapableHandleScope ehs, JSVM_Value val) {
    if (!ehs) return val;
    if (!val) {
        (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }
    JSVM_Value escaped = NULL;
    if (OH_JSVM_EscapeHandle(env, ehs, val, &escaped) == JSVM_OK && escaped) {
        (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return escaped;
    }
    (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
    (void)OH_JSVM_ThrowError(env, NULL, "Failed to escape handle");
    return NULL;
}

static JSVM_Value invoke_native_trampoline(JSVM_Env env, JSVM_CallbackInfo info, JsvmContext *ctx, JsvmNativeFn fn, void *ud, size_t argc, JSVM_Value jthis) {
    JSVM_EscapableHandleScope ehs = NULL;
    (void)OH_JSVM_OpenEscapableHandleScope(env, &ehs);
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
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
    }

    size_t actual_argc = argc;
    if (argc > 0) {
        (void)OH_JSVM_GetCbInfo(env, info, &actual_argc, jargs, &jthis, NULL);
    }
    JsvmValue wthis = wrap(ctx, jthis);
    if (!wthis) {
        if (jargs != stack_jargs) free(jargs);
        if (wargs != stack_wargs) free(wargs);
        (void)OH_JSVM_ThrowError(env, NULL, "Out of memory");
        if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }
    for (size_t i = 0; i < actual_argc; i++) {
        wargs[i] = wrap(ctx, jargs[i]);
        if (!wargs[i]) {
            jsvm_free_value(ctx, wthis);
            for (size_t j = 0; j < i; j++) {
                jsvm_free_value(ctx, wargs[j]);
            }
            if (jargs != stack_jargs) free(jargs);
            if (wargs != stack_wargs) free(wargs);
            (void)OH_JSVM_ThrowError(env, NULL, "Out of memory");
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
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
                if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
                return NULL;
            }
        }
        const char *msg = ctx->pending_throw_msg ? ctx->pending_throw_msg : "JavaScript error";
        char *msg_copy = dup_bytes_nul(msg, strlen(msg));
        clear_pending_throw_storage(ctx);
        (void)OH_JSVM_ThrowError(env, NULL, msg_copy ? msg_copy : "JavaScript error");
        free(msg_copy);
        if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }

    JSVM_Value jret = NULL;
    if (wret) {
        (void)unwrap(ctx, wret, &jret);
        jsvm_free_value(ctx, wret);
    } else {
        (void)OH_JSVM_GetUndefined(env, &jret);
    }
    return jsvm_escape_and_close_scope(env, ehs, jret);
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
    if (!jsvm_open_scope(ctx, &hs)) return NULL;

    JsvmNativeCbBox *box = (JsvmNativeCbBox *)calloc(1, sizeof(JsvmNativeCbBox));
    if (!box) {
        jsvm_close_scope(ctx, hs);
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
    jsvm_close_scope(ctx, hs);
    return res;
}

static JSVM_Value native_f64_trampoline(JSVM_Env env, JSVM_CallbackInfo info) {
    JSVM_EscapableHandleScope ehs = NULL;
    (void)OH_JSVM_OpenEscapableHandleScope(env, &ehs);
    size_t argc = 0;
    JSVM_Value jthis = NULL;
    void *data = NULL;
    if (OH_JSVM_GetCbInfo(env, info, &argc, NULL, &jthis, &data) != JSVM_OK || !data) {
        (void)OH_JSVM_ThrowError(env, NULL, "native binding is gone");
        if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }
    JsvmNativeCbBox *box = (JsvmNativeCbBox *)data;
    if (!box->ctx || !box->f64_fn) {
        (void)OH_JSVM_ThrowError(env, NULL, "native binding is gone");
        if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }
    if (box->abort_fn) {
        const char *msg = box->abort_fn(box->abort_ctx);
        if (msg) {
            (void)OH_JSVM_ThrowError(env, NULL, msg);
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
    }
    JSVM_Value stack_jargs[16];
    double stack_f64[16];
    JSVM_Value *jargs = stack_jargs;
    double *fargs = stack_f64;
    if (argc > 16) {
        jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
        fargs = (double *)malloc(argc * sizeof(double));
        if (!jargs || !fargs) {
            free(jargs);
            free(fargs);
            (void)OH_JSVM_ThrowError(env, NULL, "Out of memory");
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
    }
    size_t actual_argc = argc;
    if (argc > 0) {
        (void)OH_JSVM_GetCbInfo(env, info, &actual_argc, jargs, &jthis, NULL);
    }
    bool coerced = false;
    for (size_t i = 0; i < actual_argc; i++) {
        JSVM_ValueType vt = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(env, jargs[i], &vt) == JSVM_OK && vt == JSVM_NUMBER) {
            double d = 0.0;
            if (OH_JSVM_GetValueDouble(env, jargs[i], &d) == JSVM_OK) {
                fargs[i] = d;
                continue;
            }
        }
        coerced = true;
        JSVM_Value num_val = NULL;
        if (OH_JSVM_CoerceToNumber(env, jargs[i], &num_val) != JSVM_OK || !num_val) {
            if (jargs != stack_jargs) free(jargs);
            if (fargs != stack_f64) free(fargs);
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
        double d = 0.0;
        if (OH_JSVM_GetValueDouble(env, num_val, &d) != JSVM_OK) {
            if (jargs != stack_jargs) free(jargs);
            if (fargs != stack_f64) free(fargs);
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
        fargs[i] = d;
    }
    if (jargs != stack_jargs) free(jargs);
    if (coerced && box->abort_fn) {
        const char *msg = box->abort_fn(box->abort_ctx);
        if (msg) {
            if (fargs != stack_f64) free(fargs);
            (void)OH_JSVM_ThrowError(env, NULL, msg);
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
    }
    double out_val = 0.0;
    int rc = box->f64_fn(box->user_data, actual_argc, actual_argc > 0 ? fargs : NULL, &out_val);
    if (fargs != stack_f64) free(fargs);
    if (rc == 0) {
        JSVM_Value jret = NULL;
        if (OH_JSVM_CreateDouble(env, out_val, &jret) == JSVM_OK && jret) {
            return jsvm_escape_and_close_scope(env, ehs, jret);
        }
        (void)OH_JSVM_ThrowError(env, NULL, "Out of memory");
        if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }
    (void)OH_JSVM_ThrowError(env, NULL, "native f64 callback failed");
    if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
    return NULL;
}

JsvmValue jsvm_make_f64_function_ex(JsvmContext *ctx, const char *name, JsvmF64HostFn f64_fn, JsvmAbortMsgFn abort_fn, void *abort_ctx, void *user_data, JsvmNativeDataFree free_ud) {
    if (!ctx || !ctx->env || !f64_fn) {
        if (free_ud && user_data) free_ud(ctx, user_data);
        return NULL;
    }
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) {
        if (free_ud && user_data) free_ud(ctx, user_data);
        return NULL;
    }
    JsvmNativeCbBox *box = (JsvmNativeCbBox *)calloc(1, sizeof(JsvmNativeCbBox));
    if (!box) {
        jsvm_close_scope(ctx, hs);
        if (free_ud && user_data) free_ud(ctx, user_data);
        return NULL;
    }
    box->ctx = ctx;
    box->f64_fn = f64_fn;
    box->abort_fn = abort_fn;
    box->abort_ctx = abort_ctx;
    box->user_data = user_data;
    box->free_ud = free_ud;
    box->cb.callback = native_f64_trampoline;
    box->cb.data = box;

    const char *fn_name = name ? name : "";
    JSVM_Value jfn = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateFunction(ctx->env, fn_name, strlen(fn_name), &box->cb, &jfn) == JSVM_OK && jfn) {
        if (OH_JSVM_AddFinalizer(ctx->env, jfn, box, native_cb_finalize, NULL, NULL) == JSVM_OK) {
            res = wrap(ctx, jfn);
            if (!res) {
                box->ctx = NULL;
                box->f64_fn = NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

static bool bridge_val_to_jsvm(JsvmContext *ctx, JsvmLocalValueC bv, JSVM_Value *out) {
    switch (bv.kind) {
        case 0: return unwrap(ctx, (JsvmValue)(uintptr_t)bv.payload, out);
        case 1: return OH_JSVM_GetUndefined(ctx->env, out) == JSVM_OK;
        case 2: return OH_JSVM_GetNull(ctx->env, out) == JSVM_OK;
        case 3: return OH_JSVM_GetBoolean(ctx->env, bv.payload != 0, out) == JSVM_OK;
        case 4: {
            double d = 0.0;
            memcpy(&d, &bv.payload, sizeof(d));
            return OH_JSVM_CreateDouble(ctx->env, d, out) == JSVM_OK;
        }
        case 5: return OH_JSVM_CreateInt32(ctx->env, (int32_t)(uint32_t)bv.payload, out) == JSVM_OK;
        default: return OH_JSVM_GetUndefined(ctx->env, out) == JSVM_OK;
    }
}

static JsvmLocalValueC jsvm_val_to_bridge_result(JsvmContext *ctx, JSVM_Value jv, uint8_t status) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    out.status = status;
    if (!jv) {
        out.kind = 1;
        return out;
    }
    JSVM_ValueType vt = JSVM_UNDEFINED;
    if (OH_JSVM_Typeof(ctx->env, jv, &vt) != JSVM_OK) {
        out.status = 2;
        return out;
    }
    if (vt == JSVM_UNDEFINED) {
        out.kind = 1;
        return out;
    }
    if (vt == JSVM_NULL) {
        out.kind = 2;
        return out;
    }
    if (vt == JSVM_BOOLEAN) {
        bool b = false;
        if (OH_JSVM_GetValueBool(ctx->env, jv, &b) != JSVM_OK) {
            out.status = 2;
            return out;
        }
        out.kind = 3;
        out.payload = b ? 1u : 0u;
        return out;
    }
    if (vt == JSVM_NUMBER) {
        double d = 0.0;
        if (OH_JSVM_GetValueDouble(ctx->env, jv, &d) != JSVM_OK) {
            out.status = 2;
            return out;
        }
        uint64_t bits = 0;
        memcpy(&bits, &d, sizeof(bits));
        out.kind = 4;
        out.payload = bits;
        return out;
    }
    JsvmValue wrapped = wrap(ctx, jv);
    if (!wrapped) {
        out.status = 2;
        return out;
    }
    out.kind = 0;
    out.payload = (uint64_t)(uintptr_t)wrapped;
    out.type_kind = (vt == JSVM_STRING) ? 1 : ((vt == JSVM_OBJECT || vt == JSVM_FUNCTION) ? 2 : 0);
    return out;
}

static JsvmLocalValueC take_exception_bridge_result(JsvmContext *ctx) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    out.status = 2;
    if (!ctx || !ctx->env) return out;
    bool pending = false;
    if (OH_JSVM_IsExceptionPending(ctx->env, &pending) != JSVM_OK || !pending) return out;
    JSVM_Value exc = NULL;
    if (OH_JSVM_GetAndClearLastException(ctx->env, &exc) != JSVM_OK || !exc) return out;
    return jsvm_val_to_bridge_result(ctx, exc, 1);
}

static JsvmLocalValueC init_stack_jsvm_bridge_val(JsvmContext *ctx, JSVM_Value jv, struct JsvmValSlot *slot) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    if (!jv) {
        out.kind = 1;
        return out;
    }
    JSVM_ValueType vt = JSVM_UNDEFINED;
    if (OH_JSVM_Typeof(ctx->env, jv, &vt) != JSVM_OK || vt == JSVM_UNDEFINED) {
        out.kind = 1;
        return out;
    }
    if (vt == JSVM_NULL) {
        out.kind = 2;
        return out;
    }
    if (vt == JSVM_BOOLEAN) {
        bool b = false;
        (void)OH_JSVM_GetValueBool(ctx->env, jv, &b);
        out.kind = 3;
        out.payload = b ? 1u : 0u;
        return out;
    }
    if (vt == JSVM_NUMBER) {
        double d = 0.0;
        (void)OH_JSVM_GetValueDouble(ctx->env, jv, &d);
        uint64_t bits = 0;
        memcpy(&bits, &d, sizeof(bits));
        out.kind = 4;
        out.payload = bits;
        return out;
    }
    memset(slot, 0, sizeof(*slot));
    slot->refcount = 1;
    slot->borrowed_stack = true;
    slot->stack_jv = jv;
    out.kind = 0;
    out.payload = (uint64_t)(uintptr_t)slot;
    out.type_kind = (vt == JSVM_STRING) ? 1 : ((vt == JSVM_OBJECT || vt == JSVM_FUNCTION) ? 2 : 0);
    return out;
}

static JSVM_Value native_local_trampoline(JSVM_Env env, JSVM_CallbackInfo info) {
    JSVM_EscapableHandleScope ehs = NULL;
    (void)OH_JSVM_OpenEscapableHandleScope(env, &ehs);
    size_t argc = 0;
    JSVM_Value jthis = NULL;
    void *data = NULL;
    if (OH_JSVM_GetCbInfo(env, info, &argc, NULL, &jthis, &data) != JSVM_OK || !data) {
        (void)OH_JSVM_ThrowError(env, NULL, "native binding is gone");
        if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }
    JsvmNativeCbBox *box = (JsvmNativeCbBox *)data;
    if (!box->ctx || !box->local_fn) {
        (void)OH_JSVM_ThrowError(env, NULL, "native binding is gone");
        if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }
    JsvmContext *ctx = box->ctx;
    JSVM_Value stack_jargs[8];
    JsvmLocalValueC stack_bargs[8];
    struct JsvmValSlot stack_slots[9];
    JSVM_Value *jargs = stack_jargs;
    JsvmLocalValueC *bargs = stack_bargs;
    struct JsvmValSlot *bslots = stack_slots;
    if (argc > 8) {
        jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
        bargs = (JsvmLocalValueC *)malloc(argc * sizeof(JsvmLocalValueC));
        bslots = (struct JsvmValSlot *)malloc((argc + 1) * sizeof(struct JsvmValSlot));
        if (!jargs || !bargs || !bslots) {
            free(jargs);
            free(bargs);
            free(bslots);
            (void)OH_JSVM_ThrowError(env, NULL, "Out of memory");
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
    }
    size_t actual_argc = argc;
    if (argc > 0) {
        (void)OH_JSVM_GetCbInfo(env, info, &actual_argc, jargs, &jthis, NULL);
    }
    JsvmLocalValueC this_bv = init_stack_jsvm_bridge_val(ctx, jthis, &bslots[0]);
    for (size_t i = 0; i < actual_argc; i++) {
        bargs[i] = init_stack_jsvm_bridge_val(ctx, jargs[i], &bslots[1 + i]);
    }
    if (jargs != stack_jargs) free(jargs);
    JsvmLocalValueC res = box->local_fn(ctx, &this_bv, actual_argc > 0 ? bargs : NULL, actual_argc, box->user_data);
    if (bargs != stack_bargs) free(bargs);
    if (bslots != stack_slots) free(bslots);

    if (res.status == 0) {
        JSVM_Value jret = NULL;
        if (!bridge_val_to_jsvm(ctx, res, &jret)) {
            if (res.kind == 0) jsvm_free_value(ctx, (JsvmValue)(uintptr_t)res.payload);
            (void)OH_JSVM_ThrowError(env, NULL, "Out of memory");
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
        if (res.kind == 0) jsvm_free_value(ctx, (JsvmValue)(uintptr_t)res.payload);
        return jsvm_escape_and_close_scope(env, ehs, jret);
    }
    if (res.status == 1) {
        JSVM_Value jexc = NULL;
        if (bridge_val_to_jsvm(ctx, res, &jexc) && jexc) {
            if (res.kind == 0) jsvm_free_value(ctx, (JsvmValue)(uintptr_t)res.payload);
            (void)OH_JSVM_Throw(env, jexc);
            if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
            return NULL;
        }
        if (res.kind == 0) jsvm_free_value(ctx, (JsvmValue)(uintptr_t)res.payload);
        (void)OH_JSVM_ThrowError(env, NULL, "JavaScript error");
        if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
        return NULL;
    }
    (void)OH_JSVM_ThrowError(env, NULL, res.status == 2 ? "Out of memory" : "native callback returned invalid status");
    if (ehs) (void)OH_JSVM_CloseEscapableHandleScope(env, ehs);
    return NULL;
}

JsvmValue jsvm_make_local_function_ex(JsvmContext *ctx, const char *name, JsvmLocalHostFn local_fn, void *user_data, JsvmNativeDataFree free_ud) {
    if (!ctx || !ctx->env || !local_fn) {
        if (free_ud && user_data) free_ud(ctx, user_data);
        return NULL;
    }
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) {
        if (free_ud && user_data) free_ud(ctx, user_data);
        return NULL;
    }
    JsvmNativeCbBox *box = (JsvmNativeCbBox *)calloc(1, sizeof(JsvmNativeCbBox));
    if (!box) {
        jsvm_close_scope(ctx, hs);
        if (free_ud && user_data) free_ud(ctx, user_data);
        return NULL;
    }
    box->ctx = ctx;
    box->local_fn = local_fn;
    box->user_data = user_data;
    box->free_ud = free_ud;
    box->cb.callback = native_local_trampoline;
    box->cb.data = box;

    const char *fn_name = name ? name : "";
    JSVM_Value jfn = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateFunction(ctx->env, fn_name, strlen(fn_name), &box->cb, &jfn) == JSVM_OK && jfn) {
        if (OH_JSVM_AddFinalizer(ctx->env, jfn, box, native_cb_finalize, NULL, NULL) == JSVM_OK) {
            res = wrap(ctx, jfn);
            if (!res) {
                box->ctx = NULL;
                box->local_fn = NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

int jsvm_turn_run(JsvmContext *ctx, JsvmTurnCallbackFn cb, void *user_data) {
    if (!ctx || !ctx->vm || !ctx->env || !cb) return 4;
    if (!jsvm_enter_scope_only(ctx)) return 4;
    int rc = cb(user_data);
    jsvm_leave_scope_only(ctx);
    return rc;
}

JsvmValue jsvm_new_ascii_string(JsvmContext *ctx, const char *ascii, size_t len) {
    if (!ctx || !ctx->env || (len > 0 && !ascii)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateStringLatin1(ctx->env, ascii ? ascii : "", len, &jv) == JSVM_OK && jv) {
        res = wrap(ctx, jv);
    } else {
        clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

static size_t utf16_measure_utf8(const uint16_t *u16, size_t u16_len) {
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
        if (cp < 0x80u) w += 1;
        else if (cp < 0x800u) w += 2;
        else if (cp < 0x10000u) w += 3;
        else w += 4;
    }
    return w;
}

static size_t utf16_write_utf8(const uint16_t *u16, size_t u16_len, uint8_t *out) {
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
            out[w++] = (uint8_t)cp;
        } else if (cp < 0x800u) {
            out[w++] = (uint8_t)(0xC0u | (cp >> 6));
            out[w++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else if (cp < 0x10000u) {
            out[w++] = (uint8_t)(0xE0u | (cp >> 12));
            out[w++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            out[w++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else {
            out[w++] = (uint8_t)(0xF0u | (cp >> 18));
            out[w++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
            out[w++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            out[w++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        }
    }
    return w;
}

int jsvm_string_copy_utf8_into(JsvmContext *ctx, JsvmValue v, uint8_t *dst, size_t capacity, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env || is_sentinel(v)) return -1;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return -1;
    JSVM_Value jv = NULL;
    JSVM_ValueType vt = JSVM_UNDEFINED;
    if (!unwrap(ctx, v, &jv) || OH_JSVM_Typeof(ctx->env, jv, &vt) != JSVM_OK || vt != JSVM_STRING) {
        jsvm_close_scope(ctx, hs);
        return -1;
    }
    uint16_t stack_u16[256];
    uint16_t *u16 = stack_u16;
    size_t copied = 0;
    if (OH_JSVM_GetValueStringUtf16(ctx->env, jv, (char16_t *)stack_u16, 256, &copied) != JSVM_OK) {
        clear_pending_js_exception(ctx);
        jsvm_close_scope(ctx, hs);
        return -1;
    }
    if (copied == 0) {
        jsvm_close_scope(ctx, hs);
        if (out_len) *out_len = 0;
        return dst ? 0 : 2;
    }
    if (copied >= 255) {
        size_t u16_len = 0;
        if (OH_JSVM_GetValueStringUtf16(ctx->env, jv, NULL, 0, &u16_len) != JSVM_OK) {
            clear_pending_js_exception(ctx);
            jsvm_close_scope(ctx, hs);
            return -1;
        }
        if (u16_len >= 256) {
            u16 = (uint16_t *)malloc((u16_len + 1) * sizeof(uint16_t));
            if (!u16) {
                jsvm_close_scope(ctx, hs);
                return 6;
            }
            if (OH_JSVM_GetValueStringUtf16(ctx->env, jv, (char16_t *)u16, u16_len + 1, &copied) != JSVM_OK) {
                clear_pending_js_exception(ctx);
                free(u16);
                jsvm_close_scope(ctx, hs);
                return -1;
            }
        }
    }
    size_t req_len = utf16_measure_utf8(u16, copied);
    if (out_len) *out_len = req_len;
    int rc = 2;
    if (dst && capacity >= req_len) {
        if (req_len > 0) (void)utf16_write_utf8(u16, copied, dst);
        rc = 0;
    }
    if (u16 != stack_u16) free(u16);
    jsvm_close_scope(ctx, hs);
    return rc;
}

void *jsvm_key_create(JsvmContext *ctx, const char *utf8, size_t len) {
    if (!ctx || !ctx->env || (len != 0 && !utf8)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jk = NULL;
    JsvmKeyBox *box = NULL;
    if (create_js_string_utf8(ctx->env, utf8, len, &jk) == JSVM_OK && jk) {
        box = (JsvmKeyBox *)calloc(1, sizeof(JsvmKeyBox));
        if (box) {
            if (OH_JSVM_CreateReference(ctx->env, jk, 1, &box->ref) == JSVM_OK) {
                box->ctx = ctx;
                box->prev = NULL;
                box->next = ctx->keys_head;
                if (ctx->keys_head) ctx->keys_head->prev = box;
                ctx->keys_head = box;
            } else {
                free(box);
                box = NULL;
            }
        }
    } else {
        clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return box;
}

void jsvm_key_free(JsvmContext *ctx, void *key) {
    JsvmKeyBox *box = (JsvmKeyBox *)key;
    if (!box) return;
    JsvmContext *owner = box->ctx ? box->ctx : ctx;
    if (owner) {
        if (box->prev) box->prev->next = box->next;
        else if (owner->keys_head == box) owner->keys_head = box->next;
        if (box->next) box->next->prev = box->prev;
        if (box->ref && owner->env && !owner->tearing_down) {
            if (jsvm_enter_scope_only(owner)) {
                (void)OH_JSVM_DeleteReference(owner->env, box->ref);
                jsvm_leave_scope_only(owner);
            }
        }
    }
    free(box);
}

JsvmOpResult jsvm_get_key_result(JsvmContext *ctx, JsvmValue obj, void *key) {
    JsvmOpResult out = { NULL, NULL };
    JsvmKeyBox *box = (JsvmKeyBox *)key;
    if (!ctx || !ctx->env || !box || !box->ref) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jk = NULL, jv = NULL;
    if (unwrap(ctx, obj, &jv_in)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out.exception = take_exception_wrapped(ctx);
            if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
        } else if (OH_JSVM_GetReferenceValue(ctx->env, box->ref, &jk) == JSVM_OK && jk) {
            if (OH_JSVM_GetProperty(ctx->env, jo, jk, &jv) == JSVM_OK && jv) {
                out.value = wrap(ctx, jv);
            } else {
                out.exception = take_exception_wrapped(ctx);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_set_key_result(JsvmContext *ctx, JsvmValue obj, void *key, JsvmValue val) {
    JsvmOpResult out = { NULL, NULL };
    JsvmKeyBox *box = (JsvmKeyBox *)key;
    if (!ctx || !ctx->env || !box || !box->ref) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jk = NULL, jv = NULL;
    if (unwrap(ctx, obj, &jv_in) && unwrap(ctx, val, &jv)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out.exception = take_exception_wrapped(ctx);
            if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
        } else if (OH_JSVM_GetReferenceValue(ctx->env, box->ref, &jk) == JSVM_OK && jk) {
            if (OH_JSVM_SetProperty(ctx->env, jo, jk, jv) == JSVM_OK) {
                out.value = JSVM_SENTINEL_UNDEF;
            } else {
                out.exception = take_exception_wrapped(ctx);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmBoolOpResult jsvm_has_key_result(JsvmContext *ctx, JsvmValue obj, void *key) {
    JsvmBoolOpResult out = { false, NULL };
    JsvmKeyBox *box = (JsvmKeyBox *)key;
    if (!ctx || !ctx->env || !box || !box->ref) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jo = NULL, jk = NULL;
    JSVM_ValueType vt = JSVM_UNDEFINED;
    if (unwrap(ctx, obj, &jo)) {
        if (OH_JSVM_Typeof(ctx->env, jo, &vt) != JSVM_OK || (vt != JSVM_OBJECT && vt != JSVM_FUNCTION)) {
            out.exception = jsvm_new_error(ctx, 1, "cannot use 'in' operator on non-object", 38);
        } else if (OH_JSVM_GetReferenceValue(ctx->env, box->ref, &jk) == JSVM_OK && jk) {
            bool res = false;
            if (OH_JSVM_HasProperty(ctx->env, jo, jk, &res) == JSVM_OK) {
                out.value = res;
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot use 'in' operator on non-object", 38);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmBoolOpResult jsvm_delete_key_result(JsvmContext *ctx, JsvmValue obj, void *key) {
    JsvmBoolOpResult out = { false, NULL };
    JsvmKeyBox *box = (JsvmKeyBox *)key;
    if (!ctx || !ctx->env || !box || !box->ref) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jk = NULL;
    if (unwrap(ctx, obj, &jv_in)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out.exception = take_exception_wrapped(ctx);
            if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
        } else if (OH_JSVM_GetReferenceValue(ctx->env, box->ref, &jk) == JSVM_OK && jk) {
            bool res = false;
            if (OH_JSVM_DeleteProperty(ctx->env, jo, jk, &res) == JSVM_OK) {
                out.value = res;
            } else {
                out.exception = take_exception_wrapped(ctx);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_get_index_result(JsvmContext *ctx, JsvmValue obj, uint32_t index) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jv = NULL;
    if (unwrap(ctx, obj, &jv_in)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out.exception = take_exception_wrapped(ctx);
            if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
        } else if (OH_JSVM_GetElement(ctx->env, jo, index, &jv) == JSVM_OK && jv) {
            out.value = wrap(ctx, jv);
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_set_index_result(JsvmContext *ctx, JsvmValue obj, uint32_t index, JsvmValue val) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jv = NULL;
    if (unwrap(ctx, obj, &jv_in) && unwrap(ctx, val, &jv)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out.exception = take_exception_wrapped(ctx);
            if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
        } else if (OH_JSVM_SetElement(ctx->env, jo, index, jv) == JSVM_OK) {
            out.value = JSVM_SENTINEL_UNDEF;
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmLocalValueC jsvm_get_key_local(JsvmContext *ctx, JsvmLocalValueC obj, void *key) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    out.status = 2;
    JsvmKeyBox *box = (JsvmKeyBox *)key;
    if (!ctx || !ctx->env || !box || !box->ref) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jk = NULL, jv = NULL;
    if (bridge_val_to_jsvm(ctx, obj, &jv_in)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out = take_exception_bridge_result(ctx);
            if (out.status != 1) {
                JsvmValue err = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
                if (err) {
                    out.status = 1;
                    out.kind = 0;
                    out.type_kind = 2;
                    out.payload = (uint64_t)(uintptr_t)err;
                }
            }
        } else if (OH_JSVM_GetReferenceValue(ctx->env, box->ref, &jk) == JSVM_OK && jk) {
            if (OH_JSVM_GetProperty(ctx->env, jo, jk, &jv) == JSVM_OK && jv) {
                out = jsvm_val_to_bridge_result(ctx, jv, 0);
            } else {
                out = take_exception_bridge_result(ctx);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmLocalValueC jsvm_set_key_local(JsvmContext *ctx, JsvmLocalValueC obj, void *key, JsvmLocalValueC val) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    out.status = 2;
    JsvmKeyBox *box = (JsvmKeyBox *)key;
    if (!ctx || !ctx->env || !box || !box->ref) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jk = NULL, jv = NULL;
    if (bridge_val_to_jsvm(ctx, obj, &jv_in) && bridge_val_to_jsvm(ctx, val, &jv)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out = take_exception_bridge_result(ctx);
            if (out.status != 1) {
                JsvmValue err = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
                if (err) {
                    out.status = 1;
                    out.kind = 0;
                    out.type_kind = 2;
                    out.payload = (uint64_t)(uintptr_t)err;
                }
            }
        } else if (OH_JSVM_GetReferenceValue(ctx->env, box->ref, &jk) == JSVM_OK && jk) {
            if (OH_JSVM_SetProperty(ctx->env, jo, jk, jv) == JSVM_OK) {
                out.status = 0;
                out.kind = 1;
            } else {
                out = take_exception_bridge_result(ctx);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmBoolOpResult jsvm_has_key_local(JsvmContext *ctx, JsvmLocalValueC obj, void *key) {
    JsvmBoolOpResult out = { false, NULL };
    JsvmKeyBox *box = (JsvmKeyBox *)key;
    if (!ctx || !ctx->env || !box || !box->ref) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jo = NULL, jk = NULL;
    JSVM_ValueType vt = JSVM_UNDEFINED;
    if (bridge_val_to_jsvm(ctx, obj, &jo)) {
        if (OH_JSVM_Typeof(ctx->env, jo, &vt) != JSVM_OK || (vt != JSVM_OBJECT && vt != JSVM_FUNCTION)) {
            out.exception = jsvm_new_error(ctx, 1, "cannot use 'in' operator on non-object", 38);
        } else if (OH_JSVM_GetReferenceValue(ctx->env, box->ref, &jk) == JSVM_OK && jk) {
            bool res = false;
            if (OH_JSVM_HasProperty(ctx->env, jo, jk, &res) == JSVM_OK) {
                out.value = res;
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot use 'in' operator on non-object", 38);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmLocalValueC jsvm_get_index_local(JsvmContext *ctx, JsvmLocalValueC obj, uint32_t index) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    out.status = 2;
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jv = NULL;
    if (bridge_val_to_jsvm(ctx, obj, &jv_in)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out = take_exception_bridge_result(ctx);
            if (out.status != 1) {
                JsvmValue err = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
                if (err) {
                    out.status = 1;
                    out.kind = 0;
                    out.type_kind = 2;
                    out.payload = (uint64_t)(uintptr_t)err;
                }
            }
        } else if (OH_JSVM_GetElement(ctx->env, jo, index, &jv) == JSVM_OK && jv) {
            out = jsvm_val_to_bridge_result(ctx, jv, 0);
        } else {
            out = take_exception_bridge_result(ctx);
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmLocalValueC jsvm_set_index_local(JsvmContext *ctx, JsvmLocalValueC obj, uint32_t index, JsvmLocalValueC val) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    out.status = 2;
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jv = NULL;
    if (bridge_val_to_jsvm(ctx, obj, &jv_in) && bridge_val_to_jsvm(ctx, val, &jv)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out = take_exception_bridge_result(ctx);
            if (out.status != 1) {
                JsvmValue err = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
                if (err) {
                    out.status = 1;
                    out.kind = 0;
                    out.type_kind = 2;
                    out.payload = (uint64_t)(uintptr_t)err;
                }
            }
        } else if (OH_JSVM_SetElement(ctx->env, jo, index, jv) == JSVM_OK) {
            out.status = 0;
            out.kind = 1;
        } else {
            out = take_exception_bridge_result(ctx);
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmLocalValueC jsvm_call_local(JsvmContext *ctx, JsvmValue fn_val, JsvmLocalValueC this_val, const JsvmLocalValueC *args, size_t argc) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    out.status = 2;
    if (!ctx || !ctx->env) return out;
    if (argc > 0 && !args) {
        out.status = 3;
        return out;
    }
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jfn = NULL, jthis = NULL;
    if (unwrap(ctx, fn_val, &jfn) && bridge_val_to_jsvm(ctx, this_val, &jthis)) {
        JSVM_ValueType fn_t = JSVM_UNDEFINED;
        if (OH_JSVM_Typeof(ctx->env, jfn, &fn_t) != JSVM_OK || fn_t != JSVM_FUNCTION) {
            JsvmValue err = jsvm_new_error(ctx, 1, "value is not callable", 21);
            if (err) {
                out.status = 1;
                out.kind = 0;
                out.type_kind = 2;
                out.payload = (uint64_t)(uintptr_t)err;
            }
            jsvm_close_scope(ctx, hs);
            return out;
        }
        JSVM_Value stack_args[16];
        JSVM_Value *jargs = stack_args;
        if (argc > 16) {
            jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
            if (!jargs) {
                jsvm_close_scope(ctx, hs);
                return out;
            }
        }
        bool ok = true;
        for (size_t i = 0; i < argc; i++) {
            if (!bridge_val_to_jsvm(ctx, args[i], &jargs[i])) { ok = false; break; }
        }
        if (ok) {
            JSVM_Value jres = NULL;
            if (OH_JSVM_CallFunction(ctx->env, jthis, jfn, argc, argc > 0 ? jargs : NULL, &jres) == JSVM_OK && jres) {
                out = jsvm_val_to_bridge_result(ctx, jres, 0);
            } else {
                out = take_exception_bridge_result(ctx);
            }
        }
        if (jargs != stack_args) free(jargs);
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmLocalValueC jsvm_construct_local(JsvmContext *ctx, JsvmValue ctor, const JsvmLocalValueC *args, size_t argc) {
    JsvmLocalValueC out;
    memset(&out, 0, sizeof(out));
    out.status = 2;
    if (!ctx || !ctx->env) return out;
    if (argc > 0 && !args) {
        out.status = 3;
        return out;
    }
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jctor = NULL;
    if (unwrap(ctx, ctor, &jctor)) {
        JSVM_Value stack_args[16];
        JSVM_Value *jargs = stack_args;
        if (argc > 16) {
            jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
            if (!jargs) {
                jsvm_close_scope(ctx, hs);
                return out;
            }
        }
        bool ok = true;
        for (size_t i = 0; i < argc; i++) {
            if (!bridge_val_to_jsvm(ctx, args[i], &jargs[i])) { ok = false; break; }
        }
        if (ok) {
            JSVM_Value jres = NULL;
            if (OH_JSVM_NewInstance(ctx->env, jctor, argc, argc > 0 ? jargs : NULL, &jres) == JSVM_OK && jres) {
                out = jsvm_val_to_bridge_result(ctx, jres, 0);
            } else {
                out = take_exception_bridge_result(ctx);
                if (out.status != 1) {
                    JsvmValue err = jsvm_new_error(ctx, 1, "value is not a constructor", 26);
                    if (err) {
                        out.status = 1;
                        out.kind = 0;
                        out.type_kind = 2;
                        out.payload = (uint64_t)(uintptr_t)err;
                    }
                }
            }
        }
        if (jargs != stack_args) free(jargs);
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmF64CallResult jsvm_call_f64_result(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, const double *args_f64, size_t argc, bool extract_result) {
    JsvmF64CallResult out = { 3, 0.0, NULL };
    if (!ctx || !ctx->env) return out;
    if (argc > 0 && !args_f64) {
        out.status = 2;
        return out;
    }
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jfn = NULL, jthis = NULL;
    if (!unwrap(ctx, fn_val, &jfn) || !unwrap(ctx, this_val, &jthis)) {
        jsvm_close_scope(ctx, hs);
        return out;
    }
    JSVM_ValueType fn_t = JSVM_UNDEFINED;
    if (OH_JSVM_Typeof(ctx->env, jfn, &fn_t) != JSVM_OK || fn_t != JSVM_FUNCTION) {
        out.status = 1;
        out.exception = jsvm_new_error(ctx, 1, "value is not callable", 21);
        jsvm_close_scope(ctx, hs);
        return out;
    }
    JSVM_Value stack_args[16];
    JSVM_Value *jargs = stack_args;
    if (argc > 16) {
        jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
        if (!jargs) {
            jsvm_close_scope(ctx, hs);
            return out;
        }
    }
    bool ok = true;
    for (size_t i = 0; i < argc; i++) {
        if (OH_JSVM_CreateDouble(ctx->env, args_f64[i], &jargs[i]) != JSVM_OK || !jargs[i]) {
            ok = false;
            break;
        }
    }
    if (ok) {
        JSVM_Value jres = NULL;
        if (OH_JSVM_CallFunction(ctx->env, jthis, jfn, argc, argc > 0 ? jargs : NULL, &jres) == JSVM_OK && jres) {
            if (extract_result) {
                JSVM_ValueType rt = JSVM_UNDEFINED;
                if (OH_JSVM_Typeof(ctx->env, jres, &rt) != JSVM_OK || rt != JSVM_NUMBER ||
                    OH_JSVM_GetValueDouble(ctx->env, jres, &out.value) != JSVM_OK) {
                    out.status = 2;
                } else {
                    out.status = 0;
                }
            } else {
                out.status = 0;
            }
        } else {
            out.status = 1;
            out.exception = take_exception_wrapped(ctx);
            if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "value is not callable", 21);
        }
    }
    if (jargs != stack_args) free(jargs);
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmF64CallResult jsvm_record_call_f64_result(
    JsvmContext *ctx,
    JsvmValue fn_val,
    JsvmValue this_val,
    void *const *keys,
    const double *values_f64,
    size_t field_count,
    JsvmAbortBoolFn abort_fn,
    void *abort_ctx,
    bool extract_result
) {
    JsvmF64CallResult out = { 3, 0.0, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jfn = NULL, jthis = NULL;
    if (!unwrap(ctx, fn_val, &jfn) || !unwrap(ctx, this_val, &jthis)) {
        jsvm_close_scope(ctx, hs);
        return out;
    }
    JSVM_ValueType fn_t = JSVM_UNDEFINED;
    if (OH_JSVM_Typeof(ctx->env, jfn, &fn_t) != JSVM_OK || fn_t != JSVM_FUNCTION) {
        out.status = 1;
        out.exception = jsvm_new_error(ctx, 1, "value is not callable", 21);
        jsvm_close_scope(ctx, hs);
        return out;
    }
    JSVM_Value rec = NULL;
    if (OH_JSVM_CreateObject(ctx->env, &rec) != JSVM_OK || !rec) {
        jsvm_close_scope(ctx, hs);
        return out;
    }
    for (size_t fi = 0; fi < field_count; fi++) {
        if (fi > 0 && abort_fn && abort_fn(abort_ctx)) {
            out.status = 4;
            jsvm_close_scope(ctx, hs);
            return out;
        }
        JsvmKeyBox *kbox = (JsvmKeyBox *)keys[fi];
        JSVM_Value jk = NULL, jnum = NULL;
        if (!kbox || !kbox->ref || OH_JSVM_GetReferenceValue(ctx->env, kbox->ref, &jk) != JSVM_OK || !jk ||
            OH_JSVM_CreateDouble(ctx->env, values_f64[fi], &jnum) != JSVM_OK || !jnum) {
            jsvm_close_scope(ctx, hs);
            return out;
        }
        if (OH_JSVM_SetProperty(ctx->env, rec, jk, jnum) != JSVM_OK) {
            out.status = 1;
            out.exception = take_exception_wrapped(ctx);
            jsvm_close_scope(ctx, hs);
            return out;
        }
    }
    if (field_count > 0 && abort_fn && abort_fn(abort_ctx)) {
        out.status = 4;
        jsvm_close_scope(ctx, hs);
        return out;
    }
    JSVM_Value jres = NULL;
    if (OH_JSVM_CallFunction(ctx->env, jthis, jfn, 1, &rec, &jres) == JSVM_OK && jres) {
        if (extract_result) {
            JSVM_ValueType rt = JSVM_UNDEFINED;
            if (OH_JSVM_Typeof(ctx->env, jres, &rt) != JSVM_OK || rt != JSVM_NUMBER ||
                OH_JSVM_GetValueDouble(ctx->env, jres, &out.value) != JSVM_OK) {
                out.status = 2;
            } else {
                out.status = 0;
            }
        } else {
            out.status = 0;
        }
    } else {
        out.status = 1;
        out.exception = take_exception_wrapped(ctx);
        if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "value is not callable", 21);
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

void jsvm_throw(JsvmContext *ctx, const char *message) {
    if (!ctx) return;
    clear_pending_throw_storage(ctx);
    ctx->has_pending_throw = true;
    const char *m = message ? message : "JavaScript error";
    ctx->pending_throw_msg = dup_bytes_nul(m, strlen(m));
}

bool jsvm_take_throw_value(JsvmContext *ctx, JsvmValue exception) {
    if (!ctx) return false;
    clear_pending_throw_storage(ctx);
    ctx->has_pending_throw = true;
    ctx->pending_throw_val = exception ? exception : JSVM_SENTINEL_UNDEF;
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
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jo = NULL, jk = NULL, jv = NULL;
    JsvmValue res = NULL;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, box->utf8, box->len, &jk) == JSVM_OK &&
        OH_JSVM_GetProperty(ctx->env, jo, jk, &jv) == JSVM_OK && jv) {
        res = wrap(ctx, jv);
    } else {
        clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_set_property_atom(JsvmContext *ctx, JsvmValue obj, void *atom, JsvmValue val) {
    JsvmAtomBox *box = (JsvmAtomBox *)atom;
    if (!ctx || !ctx->env || !box || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jo = NULL, jv = NULL, jk = NULL;
    bool ok = false;
    if (unwrap(ctx, obj, &jo) && unwrap(ctx, val, &jv) &&
        create_js_string_utf8(ctx->env, box->utf8, box->len, &jk) == JSVM_OK) {
        ok = OH_JSVM_SetProperty(ctx->env, jo, jk, jv) == JSVM_OK;
        if (!ok) clear_pending_js_exception(ctx);
    }
    jsvm_close_scope(ctx, hs);
    return ok;
}

bool jsvm_has_property_atom(JsvmContext *ctx, JsvmValue obj, void *atom) {
    JsvmAtomBox *box = (JsvmAtomBox *)atom;
    if (!ctx || !ctx->env || !box || is_sentinel(obj)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jo = NULL, jk = NULL;
    bool res = false;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, box->utf8, box->len, &jk) == JSVM_OK) {
        if (OH_JSVM_HasProperty(ctx->env, jo, jk, &res) != JSVM_OK) {
            clear_pending_js_exception(ctx);
            res = false;
        }
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

/* ---- OpResult / Exception-preserving Typed Operations ---- */

JsvmOpResult jsvm_call_result(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, const JsvmValue *args, size_t argc) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    if (argc > 0 && !args) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jfn = NULL, jthis = NULL;
    if (unwrap(ctx, fn_val, &jfn) && unwrap(ctx, this_val, &jthis)) {
        JSVM_Value stack_args[16];
        JSVM_Value *jargs = stack_args;
        if (argc > 16) {
            jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
            if (!jargs) {
                jsvm_close_scope(ctx, hs);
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
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_get_property_result(JsvmContext *ctx, JsvmValue obj, const char *key) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !key) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jo = NULL, jk = NULL, jv = NULL;
    if (unwrap(ctx, obj, &jo) && create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
        if (OH_JSVM_GetProperty(ctx->env, jo, jk, &jv) == JSVM_OK && jv) {
            out.value = wrap(ctx, jv);
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_json_parse_result(JsvmContext *ctx, const char *utf8, size_t len) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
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
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_json_stringify_result(JsvmContext *ctx, JsvmValue v) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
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
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_value_to_string_result(JsvmContext *ctx, JsvmValue v) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv = NULL;
    if (unwrap(ctx, v, &jv)) {
        JSVM_Value str_val = NULL;
        if (OH_JSVM_CoerceToString(ctx->env, jv, &str_val) == JSVM_OK && str_val) {
            out.value = wrap(ctx, str_val);
        } else {
            out.exception = take_exception_wrapped(ctx);
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_value_to_utf16_result(JsvmContext *ctx, JsvmValue v, uint16_t **out_units, size_t *out_len) {
    JsvmOpResult out = { NULL, NULL };
    if (out_units) *out_units = NULL;
    if (out_len) *out_len = 0;
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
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
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_set_property_result(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env || !key) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jk = NULL, jv = NULL;
    if (unwrap(ctx, obj, &jv_in) && unwrap(ctx, val, &jv)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out.exception = take_exception_wrapped(ctx);
            if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
        } else if (create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
            if (OH_JSVM_SetProperty(ctx->env, jo, jk, jv) == JSVM_OK) {
                out.value = JSVM_SENTINEL_UNDEF;
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot assign to read only property", 34);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_construct(JsvmContext *ctx, JsvmValue ctor, const JsvmValue *args, size_t argc) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    if (argc > 0 && !args) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jctor = NULL;
    if (unwrap(ctx, ctor, &jctor)) {
        JSVM_Value stack_args[16];
        JSVM_Value *jargs = stack_args;
        if (argc > 16) {
            jargs = (JSVM_Value *)malloc(argc * sizeof(JSVM_Value));
            if (!jargs) {
                jsvm_close_scope(ctx, hs);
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
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmBoolOpResult jsvm_has_in(JsvmContext *ctx, JsvmValue obj, const char *key) {
    JsvmBoolOpResult out = { false, NULL };
    if (!ctx || !ctx->env || !key) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jo = NULL, jk = NULL;
    JSVM_ValueType vt = JSVM_UNDEFINED;
    if (unwrap(ctx, obj, &jo)) {
        if (OH_JSVM_Typeof(ctx->env, jo, &vt) != JSVM_OK || (vt != JSVM_OBJECT && vt != JSVM_FUNCTION)) {
            out.exception = jsvm_new_error(ctx, 1, "cannot use 'in' operator on non-object", 38);
        } else if (create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
            bool res = false;
            if (OH_JSVM_HasProperty(ctx->env, jo, jk, &res) == JSVM_OK) {
                out.value = res;
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot use 'in' operator on non-object", 38);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmBoolOpResult jsvm_delete_property(JsvmContext *ctx, JsvmValue obj, const char *key) {
    JsvmBoolOpResult out = { false, NULL };
    if (!ctx || !ctx->env || !key) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv_in = NULL, jo = NULL, jk = NULL;
    if (unwrap(ctx, obj, &jv_in)) {
        if (OH_JSVM_CoerceToObject(ctx->env, jv_in, &jo) != JSVM_OK || !jo) {
            out.exception = take_exception_wrapped(ctx);
            if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot convert value to object", 30);
        } else if (create_js_string_utf8(ctx->env, key, strlen(key), &jk) == JSVM_OK) {
            bool res = false;
            if (OH_JSVM_DeleteProperty(ctx->env, jo, jk, &res) == JSVM_OK) {
                out.value = res;
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "cannot delete property", 22);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmOpResult jsvm_own_keys(JsvmContext *ctx, JsvmValue obj) {
    JsvmOpResult out = { NULL, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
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
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmBoolOpResult jsvm_instance_of(JsvmContext *ctx, JsvmValue value, JsvmValue ctor) {
    JsvmBoolOpResult out = { false, NULL };
    if (!ctx || !ctx->env) return out;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return out;
    JSVM_Value jv = NULL, jc = NULL;
    if (unwrap(ctx, value, &jv) && unwrap(ctx, ctor, &jc)) {
        JSVM_Value iof_fn = NULL;
        if (ctx->ref_instanceof_fn &&
            OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_instanceof_fn, &iof_fn) == JSVM_OK && iof_fn) {
            JSVM_Value undef = NULL;
            JSVM_Value args[2] = { jv, jc };
            JSVM_Value res_v = NULL;
            (void)OH_JSVM_GetUndefined(ctx->env, &undef);
            if (OH_JSVM_CallFunction(ctx->env, undef, iof_fn, 2, args, &res_v) == JSVM_OK && res_v) {
                bool res = false;
                if (OH_JSVM_GetValueBool(ctx->env, res_v, &res) == JSVM_OK) out.value = res;
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "right-hand side of 'instanceof' is not callable", 47);
            }
        } else {
            bool res = false;
            if (OH_JSVM_Instanceof(ctx->env, jv, jc, &res) == JSVM_OK) {
                out.value = res;
            } else {
                out.exception = take_exception_wrapped(ctx);
                if (!out.exception) out.exception = jsvm_new_error(ctx, 1, "right-hand side of 'instanceof' is not callable", 47);
            }
        }
    }
    jsvm_close_scope(ctx, hs);
    return out;
}

/* ---- Errors ---- */

JsvmValue jsvm_new_error(JsvmContext *ctx, int kind, const char *msg, size_t msg_len) {
    if (!ctx || !ctx->env) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;

    JSVM_Value jmsg = NULL;
    JsvmValue res = NULL;
    if (create_js_string_utf8(ctx->env, msg, msg_len, &jmsg) == JSVM_OK) {
        JSVM_Value jerr = NULL;
        JSVM_Ref picked = NULL;
        if (kind == 1) picked = ctx->ref_type_error_ctor;
        else if (kind == 2) picked = ctx->ref_range_error_ctor;
        else if (kind == 3) picked = ctx->ref_reference_error_ctor;
        else if (kind == 4) picked = ctx->ref_syntax_error_ctor;
        else if (kind == 5) picked = ctx->ref_uri_error_ctor;
        else if (kind == 6) picked = ctx->ref_eval_error_ctor;
        else if (kind == 8) picked = ctx->ref_aggregate_error_ctor;
        else if (kind == 0) picked = ctx->ref_error_ctor;

        if (kind == 8 && picked) {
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
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_is_error(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsError(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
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
    JsvmValue norm = (state != 0 && result == NULL) ? JSVM_SENTINEL_UNDEF : result;
    JsvmValue dup = norm ? jsvm_dup(ctx, norm) : NULL;
    if (norm && !dup) return;
    e->state = state;
    if (e->result) jsvm_free_value(ctx, e->result);
    e->result = dup;
}

bool jsvm_promise_create(JsvmContext *ctx, JsvmValue *out_promise, JsvmValue *out_resolve, JsvmValue *out_reject) {
    if (!ctx || !ctx->env || !out_promise || !out_resolve || !out_reject) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;

    JSVM_Deferred deferred = NULL;
    JSVM_Value jpromise = NULL;
    if (OH_JSVM_CreatePromise(ctx->env, &deferred, &jpromise) != JSVM_OK || !deferred || !jpromise) {
        jsvm_close_scope(ctx, hs);
        return false;
    }

    JsvmDeferredBox *box = (JsvmDeferredBox *)calloc(1, sizeof(JsvmDeferredBox));
    JsvmDeferredRefPair *pair = (JsvmDeferredRefPair *)calloc(1, sizeof(JsvmDeferredRefPair));
    if (!box || !pair) {
        free(box);
        free(pair);
        jsvm_close_scope(ctx, hs);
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
        jsvm_close_scope(ctx, hs);
        return false;
    }
    if (OH_JSVM_AddFinalizer(ctx->env, jres_fn, pair, deferred_pair_finalize, NULL, NULL) != JSVM_OK) {
        free(box);
        free(pair);
        clear_pending_js_exception(ctx);
        jsvm_close_scope(ctx, hs);
        return false;
    }
    pair->refs = 1;
    if (OH_JSVM_AddFinalizer(ctx->env, jrej_fn, pair, deferred_pair_finalize, NULL, NULL) != JSVM_OK) {
        clear_pending_js_exception(ctx);
        jsvm_close_scope(ctx, hs);
        return false;
    }
    pair->refs = 2;

    JsvmValue wp = wrap(ctx, jpromise);
    JsvmValue wr = wrap(ctx, jres_fn);
    JsvmValue wj = wrap(ctx, jrej_fn);
    jsvm_close_scope(ctx, hs);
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
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool res = false;
    if (unwrap(ctx, v, &jv)) (void)OH_JSVM_IsPromise(ctx->env, jv, &res);
    jsvm_close_scope(ctx, hs);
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
    JSVM_EscapableHandleScope ehs = NULL;
    (void)OH_JSVM_OpenEscapableHandleScope(env, &ehs);
    size_t argc = 1;
    JSVM_Value argv[1] = { NULL };
    void *data = NULL;
    if (OH_JSVM_GetCbInfo(env, info, &argc, argv, NULL, &data) == JSVM_OK && data) {
        JsvmPromiseObserverBox *obs = (JsvmPromiseObserverBox *)data;
        if (obs->ctx && !obs->ctx->tearing_down) {
            JSVM_Value arg0 = (argc >= 1 && argv[0]) ? argv[0] : NULL;
            if (!arg0 && OH_JSVM_GetUndefined(env, &arg0) != JSVM_OK) {
                arg0 = NULL;
            }
            if (arg0) {
                JsvmValue wrapped = wrap(obs->ctx, arg0);
                if (wrapped) {
                    promise_set_state(obs->ctx, obs->identity, target_state, wrapped, true);
                    jsvm_free_value(obs->ctx, wrapped);
                } else {
                    clear_pending_js_exception(obs->ctx);
                }
            }
        }
    }
    JSVM_Value undef = NULL;
    (void)OH_JSVM_GetUndefined(env, &undef);
    return jsvm_escape_and_close_scope(env, ehs, undef);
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
    if (!jsvm_open_scope(ctx, &hs)) {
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
    jsvm_close_scope(ctx, hs);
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
    return e ? e->state : -1;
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
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JsvmExtBox *box = (JsvmExtBox *)calloc(1, sizeof(JsvmExtBox));
    if (!box) {
        jsvm_close_scope(ctx, hs);
        return NULL;
    }
    box->ptr = ptr;
    box->fin = fin;
    JSVM_Value jext = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_CreateExternal(ctx->env, box, external_finalize, NULL, &jext) == JSVM_OK && jext) {
        res = wrap(ctx, jext);
        if (!res) {
            // Disarm finalization when handle wrapping fails so the caller retains ownership of its payload.
            box->fin = NULL;
        }
    } else {
        free(box);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

void *jsvm_get_external(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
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
    if (!jsvm_open_scope(ctx, &hs)) return false;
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
    jsvm_close_scope(ctx, hs);
    return ok;
}

JsvmValue jsvm_new_proxy(JsvmContext *ctx, JsvmValue target, JsvmValue handler) {
    if (!ctx || !ctx->env || !ctx->ref_proxy_ctor) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jtarget = NULL, jhandler = NULL, proxy_ctor = NULL, jproxy = NULL;
    JsvmValue res = NULL;
    if (unwrap(ctx, target, &jtarget) && unwrap(ctx, handler, &jhandler) &&
        OH_JSVM_GetReferenceValue(ctx->env, ctx->ref_proxy_ctor, &proxy_ctor) == JSVM_OK && proxy_ctor) {
        JSVM_Value argv[2] = { jtarget, jhandler };
        if (OH_JSVM_NewInstance(ctx->env, proxy_ctor, 2, argv, &jproxy) == JSVM_OK && jproxy) {
            res = wrap(ctx, jproxy);
        } else {
            clear_pending_js_exception(ctx);
        }
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

typedef struct JsvmWeakRefBox {
    JSVM_Ref weak_ref;
    struct JsvmValSlot borrowed_slot;
} JsvmWeakRefBox;

void *jsvm_weak_ref_create(JsvmContext *ctx, JsvmValue target, void *watcher_data, JsvmFinalizeFn on_finalize) {
    if (!ctx || !ctx->env || is_sentinel(target)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmWeakRefBox *out = NULL;
    if (unwrap(ctx, target, &jv)) {
        JsvmWeakRefBox *box = (JsvmWeakRefBox *)calloc(1, sizeof(JsvmWeakRefBox));
        if (box) {
            if (OH_JSVM_CreateReference(ctx->env, jv, 0, &box->weak_ref) == JSVM_OK && box->weak_ref) {
                box->borrowed_slot.ref = box->weak_ref;
                box->borrowed_slot.borrowed_weak = true;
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
    jsvm_close_scope(ctx, hs);
    return out;
}

JsvmValue jsvm_weak_ref_get_live(JsvmContext *ctx, void *weak_ref) {
    JsvmWeakRefBox *box = (JsvmWeakRefBox *)weak_ref;
    if (!ctx || !ctx->env || ctx->tearing_down || !box || !box->weak_ref) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JSVM_Value jv = NULL;
    JsvmValue res = NULL;
    if (OH_JSVM_GetReferenceValue(ctx->env, box->weak_ref, &jv) == JSVM_OK && jv != NULL) {
        /* Independently retained so the returned slot outlives the weak-ref box. */
        res = wrap(ctx, jv);
    }
    jsvm_close_scope(ctx, hs);
    return res;
}

void jsvm_weak_ref_release(JsvmContext *ctx, void *weak_ref) {
    JsvmWeakRefBox *box = (JsvmWeakRefBox *)weak_ref;
    if (!box) return;
    if (ctx && ctx->env && !ctx->tearing_down && box->weak_ref) {
        if (jsvm_enter_scope_only(ctx)) {
            (void)OH_JSVM_DeleteReference(ctx->env, box->weak_ref);
            jsvm_leave_scope_only(ctx);
        }
    }
    free(box);
}

struct JsvmRootIdentity {
    bool is_weak;
    JSVM_Ref weak_ref;
    JsvmValue strong;
};

JsvmRootIdentity *jsvm_root_identity_create(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env) return NULL;
    JsvmValue normalized = v ? v : JSVM_SENTINEL_UNDEF;
    JsvmRootIdentity *id = (JsvmRootIdentity *)calloc(1, sizeof(JsvmRootIdentity));
    if (!id) return NULL;
    if (!is_sentinel(normalized)) {
        JSVM_HandleScope hs = NULL;
        if (jsvm_open_scope(ctx, &hs)) {
            JSVM_Value jv = NULL;
            JSVM_ValueType vt = JSVM_UNDEFINED;
            if (unwrap(ctx, normalized, &jv) &&
                OH_JSVM_Typeof(ctx->env, jv, &vt) == JSVM_OK &&
                (vt == JSVM_OBJECT || vt == JSVM_FUNCTION) &&
                OH_JSVM_CreateReference(ctx->env, jv, 0, &id->weak_ref) == JSVM_OK &&
                id->weak_ref) {
                id->is_weak = true;
            }
            jsvm_close_scope(ctx, hs);
        }
    }
    if (!id->is_weak) {
        id->strong = jsvm_dup(ctx, normalized);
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
        if (!jsvm_open_scope(ctx, &hs)) return NULL;
        JSVM_Value jv = NULL;
        JsvmValue res = NULL;
        if (OH_JSVM_GetReferenceValue(ctx->env, id->weak_ref, &jv) == JSVM_OK && jv != NULL) {
            JSVM_ValueType vt = JSVM_UNDEFINED;
            if (OH_JSVM_Typeof(ctx->env, jv, &vt) == JSVM_OK && (vt == JSVM_OBJECT || vt == JSVM_FUNCTION)) {
                res = wrap(ctx, jv);
            }
        }
        clear_pending_js_exception(ctx);
        jsvm_close_scope(ctx, hs);
        return res;
    }
    return id->strong ? jsvm_dup(ctx, id->strong) : NULL;
}

void jsvm_root_identity_free(JsvmContext *ctx, JsvmRootIdentity *id) {
    if (!id) return;
    if (id->is_weak) {
        if (ctx && ctx->env && !ctx->tearing_down && id->weak_ref) {
            if (jsvm_enter_scope_only(ctx)) {
                (void)OH_JSVM_DeleteReference(ctx->env, id->weak_ref);
                jsvm_leave_scope_only(ctx);
            }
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
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
    JsvmNhBox *box = (JsvmNhBox *)calloc(1, sizeof(JsvmNhBox));
    if (!box) {
        jsvm_close_scope(ctx, hs);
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
    jsvm_close_scope(ctx, hs);
    return res;
}

void *jsvm_native_handle_get(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return NULL;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return NULL;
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
    jsvm_close_scope(ctx, hs);
    return res;
}

bool jsvm_native_handle_is(JsvmContext *ctx, JsvmValue v) {
    if (!ctx || !ctx->env || is_sentinel(v)) return false;
    JSVM_HandleScope hs = NULL;
    if (!jsvm_open_scope(ctx, &hs)) return false;
    JSVM_Value jv = NULL;
    bool match = false;
    if (unwrap(ctx, v, &jv)) {
        (void)OH_JSVM_CheckObjectTypeTag(ctx->env, jv, &NATIVE_HANDLE_TAG, &match);
    }
    clear_pending_js_exception(ctx);
    jsvm_close_scope(ctx, hs);
    return match;
}

