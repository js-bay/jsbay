#include "jsbay.h"
#include "jsbay_sync.h"
#include <jni.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* This adapter is deliberately separate from libjsbay: RegisterNatives binds the library-owned io.jsbay.Native class and the core exports no Java symbol. */
static JavaVM *g_jvm;
static _Thread_local JNIEnv *g_tls_env;
static jclass g_string_cls;
static jmethodID g_string_get_bytes_mid;
static jmethodID g_string_ctor_mid;
static jstring g_utf8_str;
static jclass g_engine_cls;
static jmethodID g_engine_current_mid;
static jmethodID g_engine_raise_mid;
static jmethodID g_engine_dispatch_local_mid;
static jclass g_turn_scope_cls;
static jmethodID g_turn_scope_init_mid;
static jmethodID g_turn_scope_inv_mid;
static jfieldID g_turn_scope_active_fid;
static jclass g_turn_callback_cls;
static jmethodID g_turn_callback_run_mid;
static jclass g_exc_cls;
static jmethodID g_exc_get_value_mid;
static jlongArray g_empty_long_array;

static jclass cache_global_class(JNIEnv *e, const char *name) {
    jclass local = (*e)->FindClass(e, name);
    if (!local) {
        if ((*e)->ExceptionCheck(e))
            (*e)->ExceptionClear(e);
        return NULL;
    }
    jclass global = (jclass)(*e)->NewGlobalRef(e, local);
    (*e)->DeleteLocalRef(e, local);
    return global;
}
static jlongArray result(JNIEnv *e, int status, uint64_t value, uint64_t exception) {
    jlong a[4] = {status, (jlong)value, (jlong)exception, 0};
    jlongArray out = (*e)->NewLongArray(e, 4);
    if (out)
        (*e)->SetLongArrayRegion(e, out, 0, 4, a);
    return out;
}
static jsbay_utf8_t utf(JNIEnv *e, jstring s, jbyteArray *hold) {
    *hold = NULL;
    if (!s)
        return (jsbay_utf8_t){NULL, 0};
    jclass c = g_string_cls ? g_string_cls : (*e)->FindClass(e, "java/lang/String");
    jmethodID m = g_string_get_bytes_mid
                      ? g_string_get_bytes_mid
                      : (*e)->GetMethodID(e, c, "getBytes", "(Ljava/lang/String;)[B");
    jstring n = g_utf8_str ? g_utf8_str : (*e)->NewStringUTF(e, "UTF-8");
    if (!g_string_cls)
        (*e)->DeleteLocalRef(e, c);
    if (!n || (*e)->ExceptionCheck(e)) {
        if ((*e)->ExceptionCheck(e))
            (*e)->ExceptionClear(e);
        if (!g_utf8_str && n)
            (*e)->DeleteLocalRef(e, n);
        return (jsbay_utf8_t){NULL, 1};
    }
    *hold = (jbyteArray)(*e)->CallObjectMethod(e, s, m, n);
    if ((*e)->ExceptionCheck(e)) {
        (*e)->ExceptionClear(e);
        *hold = NULL;
    }
    if (!g_utf8_str)
        (*e)->DeleteLocalRef(e, n);
    if (!*hold)
        return (jsbay_utf8_t){NULL, 1};
    jsize z = (*e)->GetArrayLength(e, *hold);
    jbyte *p = z ? (*e)->GetByteArrayElements(e, *hold, NULL) : NULL;
    return (jsbay_utf8_t){(const uint8_t *)p, (size_t)z};
}
static jsbay_utf8_t utf_fast_checked(JNIEnv *e, jstring s, jbyteArray *hold, uint8_t *stack_buf,
                                     size_t stack_cap, bool *bad_utf16) {
    *hold = NULL;
    *bad_utf16 = false;
    if (!s)
        return (jsbay_utf8_t){NULL, 0};
    jsize u16_len = (*e)->GetStringLength(e, s);
    if (u16_len == 0)
        return (jsbay_utf8_t){stack_buf, 0};
    if (u16_len > 0) {
        bool ascii = ((size_t)u16_len <= stack_cap);
        bool pending_high = false;
        jsize pos = 0;
        while (pos < u16_len) {
            jchar u16[512];
            jsize chunk = u16_len - pos;
            if (chunk > (jsize)(sizeof(u16) / sizeof(u16[0])))
                chunk = (jsize)(sizeof(u16) / sizeof(u16[0]));
            (*e)->GetStringRegion(e, s, pos, chunk, u16);
            if ((*e)->ExceptionCheck(e)) {
                (*e)->ExceptionClear(e);
                return utf(e, s, hold);
            }
            for (jsize i = 0; i < chunk; ++i) {
                jchar ch = u16[i];
                if (ch < 0x80) {
                    if (pending_high) {
                        *bad_utf16 = true;
                        return (jsbay_utf8_t){NULL, 0};
                    }
                    if (ascii)
                        stack_buf[pos + i] = (uint8_t)ch;
                } else {
                    ascii = false;
                    if (ch >= 0xD800 && ch <= 0xDBFF) {
                        if (pending_high) {
                            *bad_utf16 = true;
                            return (jsbay_utf8_t){NULL, 0};
                        }
                        pending_high = true;
                    } else if (ch >= 0xDC00 && ch <= 0xDFFF) {
                        if (!pending_high) {
                            *bad_utf16 = true;
                            return (jsbay_utf8_t){NULL, 0};
                        }
                        pending_high = false;
                    } else if (pending_high) {
                        *bad_utf16 = true;
                        return (jsbay_utf8_t){NULL, 0};
                    }
                }
            }
            pos += chunk;
        }
        if (pending_high) {
            *bad_utf16 = true;
            return (jsbay_utf8_t){NULL, 0};
        }
        if (ascii)
            return (jsbay_utf8_t){stack_buf, (size_t)u16_len};
    }
    return utf(e, s, hold);
}
static jsbay_utf8_t utf_fast(JNIEnv *e, jstring s, jbyteArray *hold, uint8_t *stack_buf,
                             size_t stack_cap) {
    bool ignored = false;
    return utf_fast_checked(e, s, hold, stack_buf, stack_cap, &ignored);
}
static void done(JNIEnv *e, jbyteArray h, jsbay_utf8_t v) {
    if (h && v.data)
        (*e)->ReleaseByteArrayElements(e, h, (jbyte *)v.data, JNI_ABORT);
    if (h)
        (*e)->DeleteLocalRef(e, h);
}
typedef struct {
    JavaVM *vm;
    jobject log;   /* global ref or NULL */
    jobject event; /* global ref or NULL */
    jmethodID log_mid;
    jmethodID event_mid;
} host_hooks;

#define HOST_HOOKS_CAP 64
static host_hooks g_hooks[HOST_HOOKS_CAP];
static int g_hook_ids[HOST_HOOKS_CAP];
static uint8_t g_hook_used[HOST_HOOKS_CAP];
static pthread_mutex_t g_hooks_lock = PTHREAD_MUTEX_INITIALIZER;

static host_hooks *hooks_find(int id) {
    for (int i = 0; i < HOST_HOOKS_CAP; i++) {
        if (g_hook_used[i] && g_hook_ids[i] == id)
            return &g_hooks[i];
    }
    return NULL;
}
static host_hooks *hooks_alloc(int id) {
    host_hooks *existing = hooks_find(id);
    if (existing)
        return existing;
    for (int i = 0; i < HOST_HOOKS_CAP; i++) {
        if (!g_hook_used[i]) {
            g_hook_used[i] = 1;
            g_hook_ids[i] = id;
            memset(&g_hooks[i], 0, sizeof(g_hooks[i]));
            return &g_hooks[i];
        }
    }
    return NULL;
}
static void hooks_clear(JNIEnv *e, int id) {
    pthread_mutex_lock(&g_hooks_lock);
    for (int i = 0; i < HOST_HOOKS_CAP; i++) {
        if (!g_hook_used[i] || g_hook_ids[i] != id)
            continue;
        if (g_hooks[i].log)
            (*e)->DeleteGlobalRef(e, g_hooks[i].log);
        if (g_hooks[i].event)
            (*e)->DeleteGlobalRef(e, g_hooks[i].event);
        memset(&g_hooks[i], 0, sizeof(g_hooks[i]));
        g_hook_ids[i] = 0;
        g_hook_used[i] = 0;
        break;
    }
    pthread_mutex_unlock(&g_hooks_lock);
}

static JNIEnv *hooks_env(host_hooks *h, bool *attached) {
    JNIEnv *env = NULL;
    *attached = false;
    if ((*h->vm)->GetEnv(h->vm, (void **)&env, JNI_VERSION_1_6) == JNI_EDETACHED) {
#if defined(__ANDROID__)
        if ((*h->vm)->AttachCurrentThread(h->vm, &env, NULL) != JNI_OK)
#else
        if ((*h->vm)->AttachCurrentThread(h->vm, (void **)&env, NULL) != JNI_OK)
#endif
            return NULL;
        *attached = true;
    }
    return env;
}

static void jni_log_handler(int instance_id, jsbay_log_level_t level, const char *message,
                            void *user_data) {
    host_hooks *h = user_data;
    if (!h || !h->log || !h->log_mid)
        return;
    bool attached = false;
    JNIEnv *e = hooks_env(h, &attached);
    if (!e)
        return;
    jstring msg = (*e)->NewStringUTF(e, message ? message : "");
    (*e)->CallVoidMethod(e, h->log, h->log_mid, (jint)instance_id, (jint)level, msg);
    if ((*e)->ExceptionCheck(e))
        (*e)->ExceptionClear(e);
    if (msg)
        (*e)->DeleteLocalRef(e, msg);
    if (attached)
        (*h->vm)->DetachCurrentThread(h->vm);
}

static void jni_event_handler(const jsbay_engine_event_t *event, void *user_data) {
    host_hooks *h = user_data;
    if (!h || !h->event || !h->event_mid || !event)
        return;
    bool attached = false;
    JNIEnv *e = hooks_env(h, &attached);
    if (!e)
        return;
    jstring msg = event->message ? (*e)->NewStringUTF(e, event->message) : NULL;
    (*e)->CallVoidMethod(e, h->event, h->event_mid, (jint)event->kind, (jint)event->instance_id,
                         (jint)event->status, (jlong)event->detail, msg);
    if ((*e)->ExceptionCheck(e))
        (*e)->ExceptionClear(e);
    if (msg)
        (*e)->DeleteLocalRef(e, msg);
    if (attached)
        (*h->vm)->DetachCurrentThread(h->vm);
}

static jboolean install_event_handler(JNIEnv *e, host_hooks *h, jint id, jobject eventHandler) {
    if (h->event) {
        (*e)->DeleteGlobalRef(e, h->event);
        h->event = NULL;
        h->event_mid = NULL;
    }
    if (!eventHandler) {
        return jsbay_engine_set_event_handler(id, NULL, NULL);
    }
    jclass cls = (*e)->GetObjectClass(e, eventHandler);
    h->event_mid = cls ? (*e)->GetMethodID(e, cls, "onEvent", "(IIIJLjava/lang/String;)V") : NULL;
    if (cls)
        (*e)->DeleteLocalRef(e, cls);
    if (!h->event_mid)
        return JNI_FALSE;
    h->event = (*e)->NewGlobalRef(e, eventHandler);
    if (!h->event)
        return JNI_FALSE;
    return jsbay_engine_set_event_handler(id, jni_event_handler, h);
}

static jboolean create(JNIEnv *e, jclass c, jint id) {
    (void)e;
    (void)c;
    return jsbay_engine_create(id, NULL, NULL);
}
static bool fill_limits(jsbay_resource_limits_t *out, jlong max_timers, jlong max_tsfn_handles,
                        jlong max_pending_calls, jlong max_pending_bytes, jlong max_pending_tasks) {
    if (max_timers < 0 || max_tsfn_handles < 0 || max_pending_calls < 0 || max_pending_bytes < 0 ||
        max_pending_tasks < 0)
        return false;
    *out = (jsbay_resource_limits_t){
        .struct_size = sizeof(*out),
        .max_timers = (size_t)max_timers,
        .max_tsfn_handles = (size_t)max_tsfn_handles,
        .max_pending_calls = (size_t)max_pending_calls,
        .max_pending_bytes = (size_t)max_pending_bytes,
        .max_pending_tasks = (size_t)max_pending_tasks,
    };
    return true;
}
static jlong create_ex(JNIEnv *e, jclass c, jint id, jlong max_timers, jlong max_tsfn_handles,
                       jlong max_pending_calls, jlong max_pending_bytes, jlong max_pending_tasks,
                       jboolean has_limits, jboolean synchronous) {
    (void)e;
    (void)c;
    jsbay_resource_limits_t limits;
    if (has_limits && !fill_limits(&limits, max_timers, max_tsfn_handles, max_pending_calls,
                                   max_pending_bytes, max_pending_tasks))
        return 0;
    jsbay_engine_create_result_t res = {.struct_size = sizeof(res)};
    uint32_t flags = synchronous ? JSBAY_CREATE_FLAG_SYNCHRONOUS : 0u;
    jsbay_status_t st = jsbay_engine_create_ex(id, NULL, has_limits ? &limits : NULL, flags, &res);
    return st == JSBAY_OK ? (jlong)res.generation : 0;
}
static jboolean create_with_limits(JNIEnv *e, jclass c, jint id, jlong max_timers,
                                   jlong max_tsfn_handles, jlong max_pending_calls,
                                   jlong max_pending_bytes, jlong max_pending_tasks) {
    (void)e;
    (void)c;
    jsbay_resource_limits_t limits;
    if (!fill_limits(&limits, max_timers, max_tsfn_handles, max_pending_calls, max_pending_bytes,
                     max_pending_tasks))
        return JNI_FALSE;
    return jsbay_engine_create_with_limits(id, NULL, NULL, &limits);
}
static jboolean set_resource_limits(JNIEnv *e, jclass c, jint id, jlong max_timers,
                                    jlong max_tsfn_handles, jlong max_pending_calls,
                                    jlong max_pending_bytes, jlong max_pending_tasks) {
    (void)e;
    (void)c;
    jsbay_resource_limits_t limits;
    if (!fill_limits(&limits, max_timers, max_tsfn_handles, max_pending_calls, max_pending_bytes,
                     max_pending_tasks))
        return JNI_FALSE;
    return jsbay_engine_set_resource_limits(id, &limits);
}
static jlongArray pack_longs(JNIEnv *e, const jlong *values, jsize n) {
    jlongArray out = (*e)->NewLongArray(e, n);
    if (!out)
        return NULL;
    (*e)->SetLongArrayRegion(e, out, 0, n, values);
    return out;
}
static jlongArray resource_usage(JNIEnv *e, jclass c, jint id) {
    (void)c;
    jsbay_resource_usage_t usage = {.struct_size = sizeof(usage)};
    if (!jsbay_engine_get_resource_usage(id, &usage))
        return NULL;
    jlong values[] = {(jlong)usage.timers,
                      (jlong)usage.tsfn_handles,
                      (jlong)usage.pending_calls,
                      (jlong)usage.native_tasks,
                      (jlong)usage.script_tasks,
                      (jlong)usage.pending_bytes,
                      (jlong)usage.max_timers,
                      (jlong)usage.max_tsfn_handles,
                      (jlong)usage.max_pending_calls,
                      (jlong)usage.max_pending_bytes,
                      (jlong)usage.max_pending_tasks};
    return pack_longs(e, values, (jsize)(sizeof(values) / sizeof(values[0])));
}
static jlongArray global_resource_usage(JNIEnv *e, jclass c) {
    (void)c;
    jsbay_resource_global_usage_t usage = {.struct_size = sizeof(usage)};
    if (!jsbay_resource_global_usage(&usage))
        return NULL;
    jlong values[] = {(jlong)usage.timers,
                      (jlong)usage.tsfn_handles,
                      (jlong)usage.pending_calls,
                      (jlong)usage.native_tasks,
                      (jlong)usage.script_tasks,
                      (jlong)usage.pending_bytes,
                      (jlong)usage.max_timers,
                      (jlong)usage.max_tsfn_handles,
                      (jlong)usage.max_pending_calls,
                      (jlong)usage.max_native_tasks,
                      (jlong)usage.max_script_tasks,
                      (jlong)usage.max_pending_bytes,
                      (jlong)usage.fg_headroom_timers,
                      (jlong)usage.fg_headroom_tsfn_handles,
                      (jlong)usage.fg_headroom_pending_calls,
                      (jlong)usage.fg_headroom_native_tasks,
                      (jlong)usage.fg_headroom_script_tasks,
                      (jlong)usage.fg_headroom_pending_bytes,
                      (jlong)usage.bg_effective_max_timers,
                      (jlong)usage.bg_effective_max_tsfn_handles,
                      (jlong)usage.bg_effective_max_pending_calls,
                      (jlong)usage.bg_effective_max_native_tasks,
                      (jlong)usage.bg_effective_max_script_tasks,
                      (jlong)usage.bg_effective_max_pending_bytes};
    return pack_longs(e, values, (jsize)(sizeof(values) / sizeof(values[0])));
}
static jboolean create_with_handlers(JNIEnv *e, jclass c, jint id, jobject logHandler,
                                     jobject eventHandler) {
    (void)c;
    JavaVM *vm = NULL;
    if ((*e)->GetJavaVM(e, &vm) != JNI_OK)
        return JNI_FALSE;
    pthread_mutex_lock(&g_hooks_lock);
    host_hooks *h = hooks_alloc(id);
    if (!h) {
        pthread_mutex_unlock(&g_hooks_lock);
        return JNI_FALSE;
    }
    h->vm = vm;
    jsbay_log_handler_t log_cb = NULL;
    void *log_ud = NULL;
    if (logHandler) {
        jclass cls = (*e)->GetObjectClass(e, logHandler);
        h->log_mid = cls ? (*e)->GetMethodID(e, cls, "onLog", "(IILjava/lang/String;)V") : NULL;
        if (cls)
            (*e)->DeleteLocalRef(e, cls);
        if (!h->log_mid) {
            pthread_mutex_unlock(&g_hooks_lock);
            hooks_clear(e, id);
            return JNI_FALSE;
        }
        h->log = (*e)->NewGlobalRef(e, logHandler);
        if (!h->log) {
            pthread_mutex_unlock(&g_hooks_lock);
            hooks_clear(e, id);
            return JNI_FALSE;
        }
        log_cb = jni_log_handler;
        log_ud = h;
    }
    pthread_mutex_unlock(&g_hooks_lock);
    if (!jsbay_engine_create(id, log_cb, log_ud)) {
        hooks_clear(e, id);
        return JNI_FALSE;
    }
    if (eventHandler) {
        pthread_mutex_lock(&g_hooks_lock);
        h = hooks_find(id);
        jboolean ok = h ? install_event_handler(e, h, id, eventHandler) : JNI_FALSE;
        pthread_mutex_unlock(&g_hooks_lock);
        if (!ok) {
            jsbay_engine_destroy(id);
            hooks_clear(e, id);
            return JNI_FALSE;
        }
    }
    return JNI_TRUE;
}
static void destroy(JNIEnv *e, jclass c, jint id) {
    (void)c;
    jsbay_engine_destroy(id);
    hooks_clear(e, id);
}
static jboolean set_event_handler(JNIEnv *e, jclass c, jint id, jobject eventHandler) {
    (void)c;
    JavaVM *vm = NULL;
    if ((*e)->GetJavaVM(e, &vm) != JNI_OK)
        return JNI_FALSE;
    pthread_mutex_lock(&g_hooks_lock);
    host_hooks *h = hooks_find(id);
    if (!h) {
        h = hooks_alloc(id);
        if (!h) {
            pthread_mutex_unlock(&g_hooks_lock);
            return JNI_FALSE;
        }
        h->vm = vm;
    }
    jboolean ok = install_event_handler(e, h, id, eventHandler);
    pthread_mutex_unlock(&g_hooks_lock);
    return ok;
}
static jlongArray get_memory_usage(JNIEnv *e, jclass c, jint id) {
    (void)c;
    jsbay_memory_usage_t u;
    memset(&u, 0, sizeof(u));
    u.struct_size = (uint32_t)sizeof(u);
    if (!jsbay_engine_get_memory_usage(id, &u))
        return NULL;
    jlong vals[10] = {(jlong)u.malloc_count,      (jlong)u.malloc_size,      (jlong)u.malloc_limit,
                      (jlong)u.memory_used_count, (jlong)u.memory_used_size, (jlong)u.atom_count,
                      (jlong)u.atom_size,         (jlong)u.obj_count,        (jlong)u.obj_size,
                      (jlong)u.shape_count};
    jlongArray out = (*e)->NewLongArray(e, 10);
    if (out)
        (*e)->SetLongArrayRegion(e, out, 0, 10, vals);
    return out;
}
static jboolean run_gc(JNIEnv *e, jclass c, jint id) {
    (void)e;
    (void)c;
    return jsbay_engine_run_gc(id);
}
static jboolean ri(JNIEnv *e, jclass c, jint id) {
    (void)e;
    (void)c;
    return jsbay_engine_request_interrupt(id);
}
static jboolean ci(JNIEnv *e, jclass c, jint id) {
    (void)e;
    (void)c;
    return jsbay_engine_clear_interrupt(id);
}
static jboolean limit(JNIEnv *e, jclass c, jint id, jlong n) {
    (void)e;
    (void)c;
    return n >= 0 && jsbay_engine_set_execution_time_limit(id, (uint64_t)n);
}
static jboolean mem(JNIEnv *e, jclass c, jint id, jlong n) {
    (void)e;
    (void)c;
    return n >= 0 && jsbay_engine_set_memory_limit(id, (uint64_t)n);
}
static jboolean execution_budget(JNIEnv *e, jclass c, jint id, jlong n) {
    (void)e;
    (void)c;
    return n >= 0 && jsbay_engine_set_execution_budget(id, (uint64_t)n);
}

typedef struct {
    JavaVM *vm;
    jobject callback;
    jmethodID complete;
    atomic_bool completed;
} submission_binding;

static void submission_complete(int instance_id, uint64_t generation,
                                jsbay_submission_status_t status, const uint8_t *error_data,
                                size_t error_len, void *user_data) {
    (void)instance_id;
    (void)generation;
    submission_binding *binding = user_data;
    if (!binding || atomic_exchange_explicit(&binding->completed, true, memory_order_acq_rel))
        return;
    JNIEnv *env = NULL;
    bool attached = false;
    if ((*binding->vm)->GetEnv(binding->vm, (void **)&env, JNI_VERSION_1_6) == JNI_EDETACHED) {
#if defined(__ANDROID__)
        if ((*binding->vm)->AttachCurrentThread(binding->vm, &env, NULL) != JNI_OK)
#else
        if ((*binding->vm)->AttachCurrentThread(binding->vm, (void **)&env, NULL) != JNI_OK)
#endif
            env = NULL;
        else
            attached = true;
    }
    if (env) {
        jbyteArray error = (*env)->NewByteArray(env, (jsize)error_len);
        if ((*env)->ExceptionCheck(env))
            (*env)->ExceptionClear(env);
        if (error && error_len) {
            (*env)->SetByteArrayRegion(env, error, 0, (jsize)error_len, (const jbyte *)error_data);
            if ((*env)->ExceptionCheck(env)) {
                (*env)->ExceptionClear(env);
                (*env)->DeleteLocalRef(env, error);
                error = NULL;
            }
        }
        (*env)->CallVoidMethod(env, binding->callback, binding->complete, (jint)status, error);
        if ((*env)->ExceptionCheck(env))
            (*env)->ExceptionClear(env);
        if (error)
            (*env)->DeleteLocalRef(env, error);
        (*env)->DeleteGlobalRef(env, binding->callback);
    }
    if (attached)
        (*binding->vm)->DetachCurrentThread(binding->vm);
    free(binding);
}

static submission_binding *submission_binding_create(JNIEnv *env, jobject callback) {
    if (!callback)
        return NULL;
    submission_binding *binding = calloc(1, sizeof(*binding));
    if (!binding)
        return NULL;
    if ((*env)->GetJavaVM(env, &binding->vm) != JNI_OK) {
        free(binding);
        return NULL;
    }
    jclass cls = (*env)->GetObjectClass(env, callback);
    binding->complete = cls ? (*env)->GetMethodID(env, cls, "onComplete", "(I[B)V") : NULL;
    if (cls)
        (*env)->DeleteLocalRef(env, cls);
    binding->callback = binding->complete ? (*env)->NewGlobalRef(env, callback) : NULL;
    if (!binding->callback) {
        free(binding);
        return NULL;
    }
    return binding;
}

static void submission_binding_destroy(JNIEnv *env, submission_binding *binding) {
    if (!binding)
        return;
    if (binding->callback)
        (*env)->DeleteGlobalRef(env, binding->callback);
    free(binding);
}

static jboolean post_script(JNIEnv *env, jclass c, jint id, jlong generation, jbyteArray source,
                            jstring filename, jobject callback) {
    (void)c;
    jsize source_len = source ? (*env)->GetArrayLength(env, source) : 0;
    jbyte *source_data = source_len ? (*env)->GetByteArrayElements(env, source, NULL) : NULL;
    jbyteArray filename_hold;
    jsbay_utf8_t filename_text = utf(env, filename, &filename_hold);
    if ((source_len && !source_data) || (!filename_text.data && filename_text.len != 0)) {
        if (source_data)
            (*env)->ReleaseByteArrayElements(env, source, source_data, JNI_ABORT);
        done(env, filename_hold, filename_text);
        return JNI_FALSE;
    }
    submission_binding *binding = submission_binding_create(env, callback);
    if (callback && !binding) {
        if (source_data)
            (*env)->ReleaseByteArrayElements(env, source, source_data, JNI_ABORT);
        done(env, filename_hold, filename_text);
        return JNI_FALSE;
    }
    bool accepted = jsbay_engine_post_script(
        id, (uint64_t)generation, (jsbay_utf8_t){(const uint8_t *)source_data, (size_t)source_len},
        filename_text, binding ? submission_complete : NULL, binding);
    if (source_data)
        (*env)->ReleaseByteArrayElements(env, source, source_data, JNI_ABORT);
    done(env, filename_hold, filename_text);
    if (!accepted)
        submission_binding_destroy(env, binding);
    return accepted;
}

static jboolean post_fence(JNIEnv *env, jclass c, jint id, jlong generation, jboolean seal,
                           jobject callback) {
    (void)c;
    submission_binding *binding = submission_binding_create(env, callback);
    if (callback && !binding)
        return JNI_FALSE;
    bool accepted = jsbay_engine_post_fence(id, (uint64_t)generation, seal == JNI_TRUE,
                                            binding ? submission_complete : NULL, binding);
    if (!accepted)
        submission_binding_destroy(env, binding);
    return accepted;
}

static jboolean begin_shutdown(JNIEnv *env, jclass c, jint id, jlong generation, jlong millis) {
    (void)env;
    (void)c;
    return millis > 0 && jsbay_engine_begin_shutdown(id, (uint64_t)generation, (uint64_t)millis);
}

static jlongArray shutdown_status(JNIEnv *env, jclass c, jint id, jlong generation) {
    (void)c;
    jsbay_shutdown_status_t status;
    if (!jsbay_engine_shutdown_status(id, (uint64_t)generation, &status))
        return NULL;
    jlong values[2] = {(jlong)status.phase, (jlong)status.remaining_ms};
    return pack_longs(env, values, 2);
}

static jboolean cancel_generation(JNIEnv *env, jclass c, jint id, jlong generation) {
    (void)env;
    (void)c;
    return jsbay_engine_cancel(id, (uint64_t)generation);
}
typedef struct {
    JavaVM *vm;
    jobject driver;
    jmethodID schedule, cancel, shutdown;
    pthread_mutex_t lock;
    bool active;
    uint64_t generation;
    jsbay_loop_task_t task;
    void *task_data;
} loop_binding;
static loop_binding *loop_binding_freelist;
static atomic_flag loop_binding_freelist_lock = ATOMIC_FLAG_INIT;
static void loop_binding_freelist_acquire(void) {
    while (atomic_flag_test_and_set_explicit(&loop_binding_freelist_lock, memory_order_acquire)) {
    }
}
static void loop_binding_freelist_release_lock(void) {
    atomic_flag_clear_explicit(&loop_binding_freelist_lock, memory_order_release);
}
static loop_binding *loop_binding_alloc(void) {
    return calloc(1, sizeof(loop_binding));
}
static loop_binding *loop_binding_take(void) {
    loop_binding_freelist_acquire();
    loop_binding *binding = loop_binding_freelist;
    if (binding)
        loop_binding_freelist = *(loop_binding **)binding;
    loop_binding_freelist_release_lock();
    if (binding) {
        memset(binding, 0, sizeof(*binding));
        return binding;
    }
    return loop_binding_alloc();
}
static void loop_binding_release(loop_binding *binding) {
    if (!binding)
        return;
    loop_binding_freelist_acquire();
    *(loop_binding **)binding = loop_binding_freelist;
    loop_binding_freelist = binding;
    loop_binding_freelist_release_lock();
}
static JNIEnv *loop_env(loop_binding *binding, bool *attached) {
    JNIEnv *env = NULL;
    *attached = false;
    if ((*binding->vm)->GetEnv(binding->vm, (void **)&env, JNI_VERSION_1_6) == JNI_EDETACHED) {
#if defined(__ANDROID__)
        if ((*binding->vm)->AttachCurrentThread(binding->vm, &env, NULL) != JNI_OK)
#else
        if ((*binding->vm)->AttachCurrentThread(binding->vm, (void **)&env, NULL) != JNI_OK)
#endif
            return NULL;
        *attached = true;
    }
    return env;
}
static bool loop_schedule(void *data, uint64_t delay, jsbay_loop_task_t task, void *task_data) {
    loop_binding *binding = data;
    if (!binding || delay > INT64_MAX)
        return false;
    pthread_mutex_lock(&binding->lock);
    if (!binding->active) {
        pthread_mutex_unlock(&binding->lock);
        return false;
    }
    binding->task = task;
    binding->task_data = task_data;
    uint64_t generation = ++binding->generation;
    pthread_mutex_unlock(&binding->lock);
    bool attached;
    JNIEnv *env = loop_env(binding, &attached);
    if (!env)
        return false;
    jboolean scheduled = (*env)->CallBooleanMethod(env, binding->driver, binding->schedule,
                                                   (jlong)delay, (jlong)generation);
    bool ok = !(*env)->ExceptionCheck(env) && scheduled;
    if ((*env)->ExceptionCheck(env))
        (*env)->ExceptionClear(env);
    if (attached)
        (*binding->vm)->DetachCurrentThread(binding->vm);
    return ok;
}
/* Soft cancel: drop the pending callback and bump generation. Binding stays active so suspend/resume can schedule again. Hard teardown is loop_shutdown, used only from detach_loop. */
static void loop_cancel(void *data) {
    loop_binding *binding = data;
    if (!binding)
        return;
    pthread_mutex_lock(&binding->lock);
    if (!binding->active) {
        pthread_mutex_unlock(&binding->lock);
        return;
    }
    ++binding->generation;
    binding->task = NULL;
    binding->task_data = NULL;
    pthread_mutex_unlock(&binding->lock);
    bool attached;
    JNIEnv *env = loop_env(binding, &attached);
    if (!env)
        return;
    (*env)->CallVoidMethod(env, binding->driver, binding->cancel);
    if ((*env)->ExceptionCheck(env))
        (*env)->ExceptionClear(env);
    if (attached)
        (*binding->vm)->DetachCurrentThread(binding->vm);
}
static void loop_shutdown(JNIEnv *env, loop_binding *binding) {
    if (!binding)
        return;
    pthread_mutex_lock(&binding->lock);
    binding->active = false;
    ++binding->generation;
    binding->task = NULL;
    binding->task_data = NULL;
    pthread_mutex_unlock(&binding->lock);
    if (!env || !binding->driver || !binding->shutdown)
        return;
    (*env)->CallVoidMethod(env, binding->driver, binding->shutdown);
    if ((*env)->ExceptionCheck(env))
        (*env)->ExceptionClear(env);
}
static jlong attach_loop(JNIEnv *env, jclass c, jint id) {
    (void)c;
    JavaVM *vm = NULL;
    loop_binding *binding = loop_binding_take();
    if (!binding || (*env)->GetJavaVM(env, &vm) != JNI_OK) {
        loop_binding_release(binding);
        return 0;
    }
    binding->vm = vm;
    binding->active = true;
    pthread_mutex_init(&binding->lock, NULL);
    jclass cls = (*env)->FindClass(env, "io/jsbay/LoopDriver");
    jmethodID init = cls ? (*env)->GetMethodID(env, cls, "<init>", "(JI)V") : NULL;
    binding->schedule = cls ? (*env)->GetMethodID(env, cls, "schedule", "(JJ)Z") : NULL;
    binding->cancel = cls ? (*env)->GetMethodID(env, cls, "cancel", "()V") : NULL;
    binding->shutdown = cls ? (*env)->GetMethodID(env, cls, "shutdown", "()V") : NULL;
    jobject local = init ? (*env)->NewObject(env, cls, init, (jlong)(intptr_t)binding, id) : NULL;
    if (cls)
        (*env)->DeleteLocalRef(env, cls);
    if (!local || !binding->schedule || !binding->cancel || !binding->shutdown ||
        (*env)->ExceptionCheck(env)) {
        if ((*env)->ExceptionCheck(env))
            (*env)->ExceptionClear(env);
        pthread_mutex_destroy(&binding->lock);
        loop_binding_release(binding);
        return 0;
    }
    binding->driver = (*env)->NewGlobalRef(env, local);
    (*env)->DeleteLocalRef(env, local);
    if (!binding->driver ||
        jsbay_engine_attach_loop(id, loop_schedule, loop_cancel, binding) != JSBAY_OK) {
        if (binding->driver) {
            loop_shutdown(env, binding);
            (*env)->DeleteGlobalRef(env, binding->driver);
        }
        pthread_mutex_destroy(&binding->lock);
        loop_binding_release(binding);
        return 0;
    }
    return (jlong)(intptr_t)binding;
}
static jint detach_loop(JNIEnv *env, jclass c, jint id, jlong raw) {
    (void)c;
    loop_binding *binding = (loop_binding *)(intptr_t)raw;
    jsbay_status_t status = jsbay_engine_detach_loop(id);
    if (status != JSBAY_OK)
        return status;
    if (binding) {
        loop_shutdown(env, binding);
        (*env)->DeleteGlobalRef(env, binding->driver);
        pthread_mutex_destroy(&binding->lock);
        loop_binding_release(binding);
    }
    return status;
}
static jint loop_status(JNIEnv *env, jclass c, jint id) {
    (void)env;
    (void)c;
    return jsbay_engine_loop_status(id);
}
static jint run_loop(JNIEnv *env, jclass c, jint id) {
    (void)env;
    (void)c;
    return jsbay_engine_run_loop(id);
}
static jboolean stop_loop(JNIEnv *env, jclass c, jint id) {
    (void)env;
    (void)c;
    return jsbay_engine_stop_loop(id);
}
static jboolean suspend_loop(JNIEnv *env, jclass c, jint id) {
    (void)env;
    (void)c;
    return jsbay_engine_suspend(id);
}
static jboolean resume_loop(JNIEnv *env, jclass c, jint id) {
    (void)env;
    (void)c;
    return jsbay_engine_resume(id);
}
static jboolean is_suspended(JNIEnv *env, jclass c, jint id) {
    (void)env;
    (void)c;
    return jsbay_engine_is_suspended(id);
}
static jboolean set_admission_class(JNIEnv *env, jclass c, jint id, jint cls) {
    (void)env;
    (void)c;
    return jsbay_engine_set_admission_class(id, (jsbay_admission_class_t)cls);
}
static jint get_admission_class(JNIEnv *env, jclass c, jint id) {
    (void)env;
    (void)c;
    jsbay_admission_class_t cls = JSBAY_ADMISSION_FOREGROUND;
    if (!jsbay_engine_get_admission_class(id, &cls))
        return -1;
    return (jint)cls;
}
static void run_loop_task(JNIEnv *env, jclass c, jlong raw, jlong expected) {
    (void)env;
    (void)c;
    loop_binding *binding = (loop_binding *)(intptr_t)raw;
    if (!binding)
        return;
    pthread_mutex_lock(&binding->lock);
    if (!binding->active || binding->generation != (uint64_t)expected || !binding->task) {
        pthread_mutex_unlock(&binding->lock);
        return;
    }
    jsbay_loop_task_t task = binding->task;
    void *task_data = binding->task_data;
    binding->task = NULL;
    binding->task_data = NULL;
    pthread_mutex_unlock(&binding->lock);
    JNIEnv *prev_env = g_tls_env;
    g_tls_env = env;
    task(task_data);
    g_tls_env = prev_env;
}
static jlongArray eval(JNIEnv *e, jclass c, jint id, jbyteArray src, jstring name, jstring dir,
                       jstring ver) {
    (void)c;
    jsbay_value_t v = 0, x = 0;
    jbyte *p = src ? (*e)->GetByteArrayElements(e, src, NULL) : NULL;
    jsize z = src ? (*e)->GetArrayLength(e, src) : 0;
    jbyteArray h, dh, vh;
    jsbay_utf8_t f = utf(e, name, &h), d = utf(e, dir, &dh), q = utf(e, ver, &vh);
    bool hit = false;
    jsbay_engine_evaluate_options_t o = {sizeof(o), d, q, &hit};
    const jsbay_engine_evaluate_options_t *op = (dir || ver) ? &o : NULL;
    jsbay_status_t s =
        jsbay_engine_evaluate(id, (jsbay_utf8_t){(const uint8_t *)p, (size_t)z}, f, op, &v, &x);
    if (p)
        (*e)->ReleaseByteArrayElements(e, src, p, JNI_ABORT);
    done(e, h, f);
    done(e, dh, d);
    done(e, vh, q);
    jlongArray r = result(e, s, v, x);
    if (r) {
        jlong k = hit;
        (*e)->SetLongArrayRegion(e, r, 3, 1, &k);
    }
    return r;
}
static void raise_jsbay(JNIEnv *e, jobject engine, jsbay_status_t status, uint64_t exception) {
    jclass c = g_engine_cls ? g_engine_cls : (*e)->FindClass(e, "io/jsbay/Engine");
    jmethodID m =
        g_engine_raise_mid
            ? g_engine_raise_mid
            : (c ? (*e)->GetStaticMethodID(e, c, "raiseForNative", "(Lio/jsbay/Engine;IJ)V")
                 : NULL);
    if (m)
        (*e)->CallStaticVoidMethod(e, c, m, engine, (jint)status, (jlong)exception);
    if (!g_engine_cls && c)
        (*e)->DeleteLocalRef(e, c);
}
static jstring make_jstring_bytes(JNIEnv *e, const uint8_t *data, size_t len) {
    if (len <= 512) {
        jchar u16[512];
        bool ascii = true;
        for (size_t i = 0; i < len; ++i) {
            if (data[i] >= 0x80) {
                ascii = false;
                break;
            }
            u16[i] = (jchar)data[i];
        }
        if (ascii)
            return (*e)->NewString(e, u16, (jsize)len);
    }
    jbyteArray a = (*e)->NewByteArray(e, (jsize)len);
    if (a && len)
        (*e)->SetByteArrayRegion(e, a, 0, (jsize)len, (const jbyte *)data);
    jclass c = g_string_cls ? g_string_cls : (*e)->FindClass(e, "java/lang/String");
    jmethodID m = g_string_ctor_mid ? g_string_ctor_mid
                                    : (*e)->GetMethodID(e, c, "<init>", "([BLjava/lang/String;)V");
    jstring n = g_utf8_str ? g_utf8_str : (*e)->NewStringUTF(e, "UTF-8");
    jstring r = a ? (jstring)(*e)->NewObject(e, c, m, a, n) : NULL;
    if (a)
        (*e)->DeleteLocalRef(e, a);
    if (!g_utf8_str)
        (*e)->DeleteLocalRef(e, n);
    if (!g_string_cls)
        (*e)->DeleteLocalRef(e, c);
    return r;
}
static void raise_local_error(JNIEnv *e, jobject engine, jsbay_scope_t scope, jsbay_status_t status,
                              jsbay_local_t local_exc) {
    jsbay_value_t retained_exc = 0;
    if (local_exc != 0)
        (void)jsbay_local_retain(scope, local_exc, &retained_exc);
    raise_jsbay(e, engine, status, retained_exc);
}
static jsbay_status_t retain_or_keep_local_exc(jsbay_scope_t scope, jsbay_status_t status,
                                               jsbay_local_t local_exc, jsbay_value_t *out_exc) {
    *out_exc = 0;
    if (status == JSBAY_OK || local_exc == 0)
        return status;
    (void)jsbay_local_retain(scope, local_exc, out_exc);
    return status;
}
static jstring local_text_extract(JNIEnv *e, jobject engine, jsbay_scope_t scope,
                                  jsbay_local_t local_val, int json) {
    uint8_t stack[4096];
    size_t req_len = 0;
    jsbay_local_t l_exc = 0;
    jsbay_status_t s =
        json ? jsbay_local_to_json_into(scope, local_val, stack, sizeof(stack), &req_len, &l_exc)
             : jsbay_local_to_utf8_into(scope, local_val, stack, sizeof(stack), &req_len, &l_exc);
    if (s == JSBAY_OK)
        return make_jstring_bytes(e, stack, req_len);
    if (s == JSBAY_INVALID_ARGUMENT && req_len > sizeof(stack)) {
        uint8_t *heap = malloc(req_len);
        if (!heap) {
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return NULL;
        }
        size_t full_len = 0;
        l_exc = 0;
        s = json ? jsbay_local_to_json_into(scope, local_val, heap, req_len, &full_len, &l_exc)
                 : jsbay_local_to_utf8_into(scope, local_val, heap, req_len, &full_len, &l_exc);
        jstring out = (s == JSBAY_OK) ? make_jstring_bytes(e, heap, full_len) : NULL;
        free(heap);
        if (s != JSBAY_OK)
            raise_local_error(e, engine, scope, s, l_exc);
        return out;
    }
    raise_local_error(e, engine, scope, s, l_exc);
    return NULL;
}
static jbyteArray local_buffer_extract(JNIEnv *e, jobject engine, jsbay_scope_t scope,
                                       jsbay_local_t local_val) {
    uint8_t stack[4096];
    size_t req_len = 0;
    jsbay_local_t l_exc = 0;
    jsbay_status_t s =
        jsbay_local_copy_buffer_into(scope, local_val, stack, sizeof(stack), &req_len, &l_exc);
    if (s == JSBAY_OK) {
        jbyteArray out = (*e)->NewByteArray(e, (jsize)req_len);
        if (out && req_len)
            (*e)->SetByteArrayRegion(e, out, 0, (jsize)req_len, (const jbyte *)stack);
        return out;
    }
    if (s == JSBAY_INVALID_ARGUMENT && req_len > sizeof(stack)) {
        uint8_t *heap = malloc(req_len);
        if (!heap) {
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return NULL;
        }
        size_t full_len = 0;
        l_exc = 0;
        s = jsbay_local_copy_buffer_into(scope, local_val, heap, req_len, &full_len, &l_exc);
        jbyteArray out = NULL;
        if (s == JSBAY_OK) {
            out = (*e)->NewByteArray(e, (jsize)full_len);
            if (out && full_len)
                (*e)->SetByteArrayRegion(e, out, 0, (jsize)full_len, (const jbyte *)heap);
        } else {
            raise_local_error(e, engine, scope, s, l_exc);
        }
        free(heap);
        return out;
    }
    raise_local_error(e, engine, scope, s, l_exc);
    return NULL;
}

typedef struct {
    int op;
    jsbay_value_t in_a;
    jsbay_value_t in_b;
    jsbay_utf8_t key;
    const jsbay_value_t *args;
    size_t argc;
    const uint8_t *bytes;
    size_t bytes_len;
    double number_in;
    bool bool_in;
    jsbay_status_t status;
    jsbay_value_t out_val;
    jsbay_value_t out_exc;
    jsbay_value_kind_t kind_out;
    double number_out;
    bool bool_out;
    JNIEnv *env;
    jobject engine_obj;
    jstring str_out;
    jbyteArray buf_out;
} value_turn_ctx_t;

enum {
    VOP_TYPE = 1,
    VOP_NUMBER,
    VOP_BOOL,
    VOP_UTF8,
    VOP_JSON,
    VOP_GET,
    VOP_SET,
    VOP_CALL,
    VOP_CONSTRUCT,
    VOP_HAS,
    VOP_DELETE,
    VOP_KEYS,
    VOP_INSTANCE_OF,
    VOP_UNDEFINED,
    VOP_GLOBAL,
    VOP_NULL,
    VOP_NEW_BOOL,
    VOP_NEW_NUMBER,
    VOP_NEW_STRING,
    VOP_NEW_JSON,
    VOP_NEW_ERROR,
    VOP_NEW_OBJECT,
    VOP_NEW_ARRAY,
    VOP_NEW_ARRAY_BUFFER,
    VOP_COPY_BUFFER,
};

static jsbay_status_t value_turn_cb(jsbay_scope_t scope, void *raw) {
    value_turn_ctx_t *c = (value_turn_ctx_t *)raw;
    jsbay_local_t la = 0, lb = 0, lv = 0, le = 0;
    jsbay_status_t s = JSBAY_OK;
    switch (c->op) {
    case VOP_TYPE:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK)
            s = jsbay_local_type(scope, la, &c->kind_out);
        c->status = s;
        return JSBAY_OK;
    case VOP_NUMBER:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK)
            s = jsbay_local_to_number(scope, la, &c->number_out);
        c->status = s;
        return JSBAY_OK;
    case VOP_BOOL:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK)
            s = jsbay_local_to_bool(scope, la, &c->bool_out);
        c->status = s;
        return JSBAY_OK;
    case VOP_UTF8:
    case VOP_JSON:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s != JSBAY_OK) {
            raise_jsbay(c->env, c->engine_obj, s, 0);
            c->status = s;
            return JSBAY_OK;
        }
        c->str_out = local_text_extract(c->env, c->engine_obj, scope, la, c->op == VOP_JSON);
        c->status = JSBAY_OK;
        return JSBAY_OK;
    case VOP_COPY_BUFFER:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s != JSBAY_OK) {
            raise_jsbay(c->env, c->engine_obj, s, 0);
            c->status = s;
            return JSBAY_OK;
        }
        c->buf_out = local_buffer_extract(c->env, c->engine_obj, scope, la);
        c->status = JSBAY_OK;
        return JSBAY_OK;
    case VOP_GET:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK)
            s = jsbay_local_get(scope, la, c->key, &lv, &le);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = retain_or_keep_local_exc(scope, s, le, &c->out_exc);
        return JSBAY_OK;
    case VOP_SET:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK)
            s = jsbay_local_import(scope, c->in_b, &lb);
        if (s == JSBAY_OK)
            s = jsbay_local_set(scope, la, c->key, lb, &le);
        c->status = retain_or_keep_local_exc(scope, s, le, &c->out_exc);
        return JSBAY_OK;
    case VOP_CALL:
    case VOP_CONSTRUCT: {
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK && c->op == VOP_CALL)
            s = jsbay_local_import(scope, c->in_b, &lb);
        jsbay_local_t stack_args[16];
        jsbay_local_t *heap_args = NULL;
        jsbay_local_t *largs = stack_args;
        if (s == JSBAY_OK && c->argc > 16) {
            heap_args = malloc(c->argc * sizeof(jsbay_local_t));
            if (!heap_args)
                s = JSBAY_OUT_OF_MEMORY;
            else
                largs = heap_args;
        }
        if (s == JSBAY_OK) {
            for (size_t i = 0; i < c->argc; i++) {
                s = jsbay_local_import(scope, c->args[i], &largs[i]);
                if (s != JSBAY_OK)
                    break;
            }
        }
        if (s == JSBAY_OK) {
            s = (c->op == VOP_CALL)
                    ? jsbay_local_call(scope, la, lb, c->argc ? largs : NULL, c->argc, &lv, &le)
                    : jsbay_local_construct(scope, la, c->argc ? largs : NULL, c->argc, &lv, &le);
        }
        free(heap_args);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = retain_or_keep_local_exc(scope, s, le, &c->out_exc);
        return JSBAY_OK;
    }
    case VOP_HAS:
    case VOP_DELETE:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK) {
            s = (c->op == VOP_HAS) ? jsbay_local_has(scope, la, c->key, &c->bool_out, &le)
                                   : jsbay_local_delete(scope, la, c->key, &c->bool_out, &le);
        }
        c->status = retain_or_keep_local_exc(scope, s, le, &c->out_exc);
        return JSBAY_OK;
    case VOP_KEYS:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK)
            s = jsbay_local_keys(scope, la, &lv, &le);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = retain_or_keep_local_exc(scope, s, le, &c->out_exc);
        return JSBAY_OK;
    case VOP_INSTANCE_OF:
        s = jsbay_local_import(scope, c->in_a, &la);
        if (s == JSBAY_OK)
            s = jsbay_local_import(scope, c->in_b, &lb);
        if (s == JSBAY_OK)
            s = jsbay_local_instance_of(scope, la, lb, &c->bool_out, &le);
        c->status = retain_or_keep_local_exc(scope, s, le, &c->out_exc);
        return JSBAY_OK;
    case VOP_UNDEFINED:
        c->status = jsbay_local_retain(scope, JSBAY_LOCAL_UNDEFINED, &c->out_val);
        return JSBAY_OK;
    case VOP_NULL:
        c->status = jsbay_local_retain(scope, JSBAY_LOCAL_NULL, &c->out_val);
        return JSBAY_OK;
    case VOP_NEW_BOOL:
        c->status = jsbay_local_retain(scope, JSBAY_LOCAL_BOOL(c->bool_in), &c->out_val);
        return JSBAY_OK;
    case VOP_NEW_NUMBER:
        c->status = jsbay_local_retain(scope, JSBAY_LOCAL_F64(c->number_in), &c->out_val);
        return JSBAY_OK;
    case VOP_GLOBAL:
        s = jsbay_local_global(scope, &lv);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = s;
        return JSBAY_OK;
    case VOP_NEW_STRING:
        s = jsbay_local_new_string(scope, c->key, &lv);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = s;
        return JSBAY_OK;
    case VOP_NEW_JSON:
        s = jsbay_local_new_json(scope, c->key, &lv, &le);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = retain_or_keep_local_exc(scope, s, le, &c->out_exc);
        return JSBAY_OK;
    case VOP_NEW_ERROR:
        s = jsbay_local_new_error(scope, c->key, &lv);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = s;
        return JSBAY_OK;
    case VOP_NEW_OBJECT:
        s = jsbay_local_new_object(scope, &lv);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = s;
        return JSBAY_OK;
    case VOP_NEW_ARRAY:
        s = jsbay_local_new_array(scope, &lv);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = s;
        return JSBAY_OK;
    case VOP_NEW_ARRAY_BUFFER:
        s = jsbay_local_new_array_buffer(scope, c->bytes, c->bytes_len, &lv);
        if (s == JSBAY_OK)
            s = jsbay_local_retain(scope, lv, &c->out_val);
        c->status = s;
        return JSBAY_OK;
    default:
        c->status = JSBAY_INVALID_ARGUMENT;
        return JSBAY_OK;
    }
}
static jsbay_status_t run_value_turn(jint id, value_turn_ctx_t *ctx) {
    jsbay_status_t turn_s = jsbay_engine_with_turn(id, value_turn_cb, ctx);
    if (turn_s != JSBAY_OK) {
        ctx->status = turn_s;
        return turn_s;
    }
    return ctx->status;
}

static jlongArray retain(JNIEnv *e, jclass c, jlong v) {
    (void)c;
    uint64_t o = 0;
    jsbay_status_t status = jsbay_value_retain(v, &o);
    return result(e, status, o, 0);
}
static void release(JNIEnv *e, jclass c, jobject engine, jlong v) {
    (void)c;
    jsbay_status_t s = jsbay_value_release(v);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
}
static jint type(JNIEnv *e, jclass c, jobject engine, jint id, jlong v) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_TYPE, .in_a = (uint64_t)v};
    jsbay_status_t s = run_value_turn(id, &ctx);
    if (s != JSBAY_OK) {
        raise_jsbay(e, engine, s, 0);
        return -1;
    }
    return (jint)ctx.kind_out;
}
static jdouble number(JNIEnv *e, jclass c, jobject engine, jint id, jlong v) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_NUMBER, .in_a = (uint64_t)v};
    jsbay_status_t s = run_value_turn(id, &ctx);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return ctx.number_out;
}
static jboolean boolean(JNIEnv *e, jclass c, jobject engine, jint id, jlong v) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_BOOL, .in_a = (uint64_t)v};
    jsbay_status_t s = run_value_turn(id, &ctx);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return ctx.bool_out;
}
static jstring text(JNIEnv *e, jobject engine, jint id, jlong v, int json) {
    value_turn_ctx_t ctx = {
        .op = json ? VOP_JSON : VOP_UTF8, .in_a = (uint64_t)v, .env = e, .engine_obj = engine};
    jsbay_status_t turn_s = jsbay_engine_with_turn(id, value_turn_cb, &ctx);
    if (turn_s != JSBAY_OK) {
        raise_jsbay(e, engine, turn_s, 0);
        return NULL;
    }
    return ctx.str_out;
}
static jstring to_utf8(JNIEnv *e, jclass c, jobject engine, jint id, jlong v) {
    (void)c;
    return text(e, engine, id, v, 0);
}
static jstring to_json(JNIEnv *e, jclass c, jobject engine, jint id, jlong v) {
    (void)c;
    return text(e, engine, id, v, 1);
}
static jlongArray get(JNIEnv *e, jclass c, jint id, jlong v, jstring key) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t k = utf(e, key, &h);
    value_turn_ctx_t ctx = {.op = VOP_GET, .in_a = (uint64_t)v, .key = k};
    jsbay_status_t s = run_value_turn(id, &ctx);
    done(e, h, k);
    return result(e, s, ctx.out_val, ctx.out_exc);
}
static void set(JNIEnv *e, jclass c, jobject engine, jint id, jlong o, jstring key, jlong v) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t k = utf(e, key, &h);
    value_turn_ctx_t ctx = {.op = VOP_SET, .in_a = (uint64_t)o, .in_b = (uint64_t)v, .key = k};
    jsbay_status_t s = run_value_turn(id, &ctx);
    done(e, h, k);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, ctx.out_exc);
}
static jlongArray call(JNIEnv *e, jclass c, jint id, jlong f, jlong t, jlongArray args) {
    (void)c;
    jsize n = args ? (*e)->GetArrayLength(e, args) : 0;
    jlong *p = n ? (*e)->GetLongArrayElements(e, args, NULL) : NULL;
    value_turn_ctx_t ctx = {.op = VOP_CALL,
                            .in_a = (uint64_t)f,
                            .in_b = (uint64_t)t,
                            .args = (const uint64_t *)p,
                            .argc = (size_t)n};
    jsbay_status_t s = run_value_turn(id, &ctx);
    if (p)
        (*e)->ReleaseLongArrayElements(e, args, p, JNI_ABORT);
    return result(e, s, ctx.out_val, ctx.out_exc);
}
static jlongArray construct(JNIEnv *e, jclass c, jint id, jlong f, jlongArray args) {
    (void)c;
    jsize n = args ? (*e)->GetArrayLength(e, args) : 0;
    jlong *p = n ? (*e)->GetLongArrayElements(e, args, NULL) : NULL;
    value_turn_ctx_t ctx = {
        .op = VOP_CONSTRUCT, .in_a = (uint64_t)f, .args = (const uint64_t *)p, .argc = (size_t)n};
    jsbay_status_t s = run_value_turn(id, &ctx);
    if (p)
        (*e)->ReleaseLongArrayElements(e, args, p, JNI_ABORT);
    return result(e, s, ctx.out_val, ctx.out_exc);
}
static jlongArray has(JNIEnv *e, jclass c, jint id, jlong v, jstring key) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t k = utf(e, key, &h);
    value_turn_ctx_t ctx = {.op = VOP_HAS, .in_a = (uint64_t)v, .key = k};
    jsbay_status_t s = run_value_turn(id, &ctx);
    done(e, h, k);
    return result(e, s, ctx.bool_out, ctx.out_exc);
}
static jlongArray delete_property(JNIEnv *e, jclass c, jint id, jlong v, jstring key) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t k = utf(e, key, &h);
    value_turn_ctx_t ctx = {.op = VOP_DELETE, .in_a = (uint64_t)v, .key = k};
    jsbay_status_t s = run_value_turn(id, &ctx);
    done(e, h, k);
    return result(e, s, ctx.bool_out, ctx.out_exc);
}
static jlongArray keys(JNIEnv *e, jclass c, jint id, jlong v) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_KEYS, .in_a = (uint64_t)v};
    jsbay_status_t s = run_value_turn(id, &ctx);
    return result(e, s, ctx.out_val, ctx.out_exc);
}
static jlongArray instance_of(JNIEnv *e, jclass c, jint id, jlong v, jlong constructor) {
    (void)c;
    value_turn_ctx_t ctx = {
        .op = VOP_INSTANCE_OF, .in_a = (uint64_t)v, .in_b = (uint64_t)constructor};
    jsbay_status_t s = run_value_turn(id, &ctx);
    return result(e, s, ctx.bool_out, ctx.out_exc);
}
static jlongArray undefined(JNIEnv *e, jclass c, jint id) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_UNDEFINED};
    jsbay_status_t s = run_value_turn(id, &ctx);
    return result(e, s, ctx.out_val, 0);
}
static jlongArray global(JNIEnv *e, jclass c, jint id) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_GLOBAL};
    jsbay_status_t s = run_value_turn(id, &ctx);
    return result(e, s, ctx.out_val, 0);
}
static jlongArray null_value(JNIEnv *e, jclass c, jint id) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_NULL};
    jsbay_status_t s = run_value_turn(id, &ctx);
    return result(e, s, ctx.out_val, 0);
}
static jlongArray new_bool(JNIEnv *e, jclass c, jint id, jboolean value) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_NEW_BOOL, .bool_in = value};
    jsbay_status_t s = run_value_turn(id, &ctx);
    return result(e, s, ctx.out_val, 0);
}
static jlongArray new_number(JNIEnv *e, jclass c, jint id, jdouble value) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_NEW_NUMBER, .number_in = value};
    jsbay_status_t s = run_value_turn(id, &ctx);
    return result(e, s, ctx.out_val, 0);
}
static jlongArray string_constructor(JNIEnv *e, jint id, jstring text_s, int which) {
    jbyteArray h;
    jsbay_utf8_t s_utf = utf(e, text_s, &h);
    value_turn_ctx_t ctx = {.op = which == 0   ? VOP_NEW_STRING
                                  : which == 1 ? VOP_NEW_JSON
                                               : VOP_NEW_ERROR,
                            .key = s_utf};
    jsbay_status_t status = run_value_turn(id, &ctx);
    done(e, h, s_utf);
    return result(e, status, ctx.out_val, ctx.out_exc);
}
static jlongArray new_string(JNIEnv *e, jclass c, jint id, jstring text_s) {
    (void)c;
    return string_constructor(e, id, text_s, 0);
}
static jlongArray new_json(JNIEnv *e, jclass c, jint id, jstring text_s) {
    (void)c;
    return string_constructor(e, id, text_s, 1);
}
static jlongArray new_error(JNIEnv *e, jclass c, jint id, jstring text_s) {
    (void)c;
    return string_constructor(e, id, text_s, 2);
}
static jlongArray new_object(JNIEnv *e, jclass c, jint id) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_NEW_OBJECT};
    jsbay_status_t status = run_value_turn(id, &ctx);
    return result(e, status, ctx.out_val, 0);
}
static jlongArray new_array(JNIEnv *e, jclass c, jint id) {
    (void)c;
    value_turn_ctx_t ctx = {.op = VOP_NEW_ARRAY};
    jsbay_status_t status = run_value_turn(id, &ctx);
    return result(e, status, ctx.out_val, 0);
}
static jlongArray new_array_buffer(JNIEnv *e, jclass c, jint id, jbyteArray data) {
    (void)c;
    jsize n = data ? (*e)->GetArrayLength(e, data) : 0;
    jbyte *p = n ? (*e)->GetByteArrayElements(e, data, NULL) : NULL;
    value_turn_ctx_t ctx = {
        .op = VOP_NEW_ARRAY_BUFFER, .bytes = (const uint8_t *)p, .bytes_len = (size_t)n};
    jsbay_status_t s = run_value_turn(id, &ctx);
    if (p)
        (*e)->ReleaseByteArrayElements(e, data, p, JNI_ABORT);
    return result(e, s, ctx.out_val, 0);
}
static jbyteArray copy_buffer(JNIEnv *e, jclass c, jobject engine, jint id, jlong value) {
    (void)c;
    value_turn_ctx_t ctx = {
        .op = VOP_COPY_BUFFER, .in_a = (uint64_t)value, .env = e, .engine_obj = engine};
    jsbay_status_t turn_s = jsbay_engine_with_turn(id, value_turn_cb, &ctx);
    if (turn_s != JSBAY_OK) {
        raise_jsbay(e, engine, turn_s, 0);
        return NULL;
    }
    return ctx.buf_out;
}
typedef struct {
    JavaVM *vm;
    jobject callback;
    jobject engine;
    jmethodID invoke_mid;
    jlongArray args1_ref;
    bool args1_in_use;
} binding_t;
static binding_t *binding_freelist;
static atomic_flag binding_freelist_lock = ATOMIC_FLAG_INIT;
static void binding_freelist_acquire(void) {
    while (atomic_flag_test_and_set_explicit(&binding_freelist_lock, memory_order_acquire)) {
    }
}
static void binding_freelist_release_lock(void) {
    atomic_flag_clear_explicit(&binding_freelist_lock, memory_order_release);
}
static binding_t *binding_alloc(void) {
    return calloc(1, sizeof(binding_t));
}
static binding_t *binding_take(void) {
    binding_freelist_acquire();
    binding_t *binding = binding_freelist;
    if (binding)
        binding_freelist = *(binding_t **)binding;
    binding_freelist_release_lock();
    if (binding) {
        memset(binding, 0, sizeof(*binding));
        return binding;
    }
    return binding_alloc();
}
static void binding_release(binding_t *binding) {
    if (!binding)
        return;
    binding_freelist_acquire();
    *(binding_t **)binding = binding_freelist;
    binding_freelist = binding;
    binding_freelist_release_lock();
}
static jsbay_status_t callback_error(jsbay_scope_t scope, const char *message,
                                     jsbay_local_t *out_exception) {
    *out_exception = 0;
    jsbay_status_t status = jsbay_local_new_error(
        scope, (jsbay_utf8_t){(const uint8_t *)message, strlen(message)}, out_exception);
    return status == JSBAY_OK ? JSBAY_EXCEPTION : status;
}
static void callback_discard_outputs(jsbay_local_t *out_value, jsbay_local_t *out_exception) {
    *out_value = 0;
    *out_exception = 0;
}
static int jni_failed(JNIEnv *e) {
    if (!(*e)->ExceptionCheck(e))
        return 0;
    (*e)->ExceptionClear(e);
    return 1;
}
static jsbay_status_t callback_throwable_error(JNIEnv *e, jsbay_scope_t scope, jobject throwable,
                                               jsbay_local_t *out_exception) {
    if (!throwable)
        return callback_error(scope, "Java callback threw", out_exception);
    jclass c = (*e)->GetObjectClass(e, throwable);
    if (jni_failed(e) || !c) {
        if (c)
            (*e)->DeleteLocalRef(e, c);
        return callback_error(scope, "Java callback threw", out_exception);
    }
    jmethodID text_mid = (*e)->GetMethodID(e, c, "toString", "()Ljava/lang/String;");
    if (jni_failed(e) || !text_mid) {
        (*e)->DeleteLocalRef(e, c);
        return callback_error(scope, "Java callback threw", out_exception);
    }
    jstring message = (jstring)(*e)->CallObjectMethod(e, throwable, text_mid);
    if (jni_failed(e) || !message) {
        if (message)
            (*e)->DeleteLocalRef(e, message);
        (*e)->DeleteLocalRef(e, c);
        return callback_error(scope, "Java callback threw", out_exception);
    }
    jbyteArray hold = NULL;
    jsbay_utf8_t bytes = utf(e, message, &hold);
    if ((!bytes.data && bytes.len != 0) || jni_failed(e)) {
        done(e, hold, bytes);
        (*e)->DeleteLocalRef(e, message);
        (*e)->DeleteLocalRef(e, c);
        return callback_error(scope, "Java callback threw", out_exception);
    }
    jsbay_status_t status = jsbay_local_new_error(scope, bytes, out_exception);
    done(e, hold, bytes);
    (*e)->DeleteLocalRef(e, message);
    (*e)->DeleteLocalRef(e, c);
    return status == JSBAY_OK ? JSBAY_EXCEPTION : status;
}
static int same_engine(JNIEnv *e, jobject value, jobject engine) {
    if (!value || !engine)
        return 0;
    jclass c = (*e)->GetObjectClass(e, value);
    if (jni_failed(e) || !c) {
        if (c)
            (*e)->DeleteLocalRef(e, c);
        return 0;
    }
    jmethodID m = (*e)->GetMethodID(e, c, "callbackEngineForNative", "()Lio/jsbay/Engine;");
    if (jni_failed(e) || !m) {
        (*e)->DeleteLocalRef(e, c);
        return 0;
    }
    jobject actual = (*e)->CallObjectMethod(e, value, m);
    if (jni_failed(e)) {
        if (actual)
            (*e)->DeleteLocalRef(e, actual);
        (*e)->DeleteLocalRef(e, c);
        return 0;
    }
    int same = actual && (*e)->IsSameObject(e, actual, engine);
    if (actual)
        (*e)->DeleteLocalRef(e, actual);
    (*e)->DeleteLocalRef(e, c);
    return same;
}
#if defined(JSBAY_ANDROID_TEST_FAIL_STAGE)
static int jsbay_android_test_fault_remaining = 1;
#endif
static int test_fault(int stage) {
#if defined(JSBAY_ANDROID_TEST_FAIL_STAGE)
    if (JSBAY_ANDROID_TEST_FAIL_STAGE == stage && jsbay_android_test_fault_remaining) {
        jsbay_android_test_fault_remaining = 0;
        return 1;
    }
#else
    (void)stage;
#endif
    return 0;
}
static jsbay_status_t bridge(jsbay_scope_t local_scope, void *raw, jsbay_local_t self, size_t argc,
                             const jsbay_local_t *args, jsbay_local_t *out_value,
                             jsbay_local_t *out_exception) {
    binding_t *binding = raw;
    JNIEnv *e = NULL;
    *out_value = 0;
    *out_exception = 0;
    if ((*binding->vm)->GetEnv(binding->vm, (void **)&e, JNI_VERSION_1_6) != JNI_OK)
        return JSBAY_WRONG_THREAD;
    jclass ec = NULL, listc = NULL, cc = NULL, xc = NULL, vc = NULL;
    jobject scope = NULL, returned = NULL, list = NULL, this_value = NULL, thrown = NULL,
            exception = NULL;
    jsbay_status_t status = JSBAY_EXCEPTION;
    jmethodID begin = NULL, end = NULL, borrowed = NULL;
    jsbay_value_t r_self = 0;
    jsbay_value_t r_stack[16];
    jsbay_value_t *r_args = r_stack;
    jsbay_value_t *r_heap = NULL;
    size_t retained_arg_count = 0;

    ec = (*e)->GetObjectClass(e, binding->engine);
    if (jni_failed(e) || !ec) {
        if (ec)
            (*e)->DeleteLocalRef(e, ec);
        return callback_error(local_scope, "Android callback bridge is unavailable", out_exception);
    }
    begin = (*e)->GetMethodID(e, ec, "beginCallbackScopeForNative", "()Lio/jsbay/CallbackScope;");
    if (jni_failed(e) || !begin)
        goto unavailable;
    end = (*e)->GetMethodID(e, ec, "endCallbackScopeForNative", "(Lio/jsbay/CallbackScope;)V");
    if (jni_failed(e) || !end)
        goto unavailable;
    borrowed = (*e)->GetMethodID(e, ec, "borrowedForNative", "(J)Lio/jsbay/Value;");
    if (jni_failed(e) || !borrowed)
        goto unavailable;
    scope = (*e)->CallObjectMethod(e, binding->engine, begin);
    if (jni_failed(e) || !scope) {
        if (scope)
            (*e)->DeleteLocalRef(e, scope);
        goto unavailable;
    }
    if (test_fault(1))
        goto construction_failed;
    listc = (*e)->FindClass(e, "java/util/ArrayList");
    if (jni_failed(e) || !listc)
        goto construction_failed;
    jmethodID init = (*e)->GetMethodID(e, listc, "<init>", "(I)V");
    if (jni_failed(e) || !init)
        goto construction_failed;
    jmethodID add = (*e)->GetMethodID(e, listc, "add", "(Ljava/lang/Object;)Z");
    if (jni_failed(e) || !add)
        goto construction_failed;
    if (test_fault(3))
        goto construction_failed;
    list = (*e)->NewObject(e, listc, init, (jint)argc);
    if (jni_failed(e) || !list)
        goto construction_failed;
    if (jsbay_local_retain(local_scope, self, &r_self) != JSBAY_OK)
        goto construction_failed;
    this_value = (*e)->CallObjectMethod(e, binding->engine, borrowed, (jlong)r_self);
    if (jni_failed(e) || !this_value)
        goto construction_failed;
    if (argc > 16) {
        r_heap = malloc(argc * sizeof(jsbay_value_t));
        if (!r_heap)
            goto construction_failed;
        r_args = r_heap;
    }
    for (size_t i = 0; i < argc; i++) {
        if (jsbay_local_retain(local_scope, args[i], &r_args[i]) != JSBAY_OK)
            goto construction_failed;
        retained_arg_count = i + 1;
        jobject value = (*e)->CallObjectMethod(e, binding->engine, borrowed, (jlong)r_args[i]);
        if (jni_failed(e) || !value) {
            if (value)
                (*e)->DeleteLocalRef(e, value);
            goto construction_failed;
        }
        (*e)->CallBooleanMethod(e, list, add, value);
        if (jni_failed(e)) {
            (*e)->DeleteLocalRef(e, value);
            goto construction_failed;
        }
        (*e)->DeleteLocalRef(e, value);
    }
    if (test_fault(2))
        goto construction_failed;
    cc = (*e)->GetObjectClass(e, binding->callback);
    if (jni_failed(e) || !cc)
        goto construction_failed;
    jmethodID invoke =
        (*e)->GetMethodID(e, cc, "invoke", "(Lio/jsbay/Value;Ljava/util/List;)Lio/jsbay/Value;");
    if (jni_failed(e) || !invoke)
        goto construction_failed;
    returned = (*e)->CallObjectMethod(e, binding->callback, invoke, this_value, list);
    if ((*e)->ExceptionCheck(e)) {
        thrown = (*e)->ExceptionOccurred(e);
        (*e)->ExceptionClear(e);
        if (!thrown)
            status = callback_error(local_scope, "Java callback threw", out_exception);
        else {
            xc = (*e)->FindClass(e, "io/jsbay/JsBayException");
            if (jni_failed(e) || !xc) {
                if (xc) {
                    (*e)->DeleteLocalRef(e, xc);
                    xc = NULL;
                }
                status = callback_throwable_error(e, local_scope, thrown, out_exception);
            } else {
                jboolean is_jsbay = (*e)->IsInstanceOf(e, thrown, xc);
                if (jni_failed(e))
                    status = callback_throwable_error(e, local_scope, thrown, out_exception);
                else if (!is_jsbay)
                    status = callback_throwable_error(e, local_scope, thrown, out_exception);
                else {
                    jmethodID value = (*e)->GetMethodID(e, xc, "getValue", "()Lio/jsbay/Value;");
                    if (jni_failed(e) || !value)
                        status = callback_error(local_scope, "invalid callback exception",
                                                out_exception);
                    else {
                        exception = (*e)->CallObjectMethod(e, thrown, value);
                        if (jni_failed(e) || !exception) {
                            if (exception) {
                                (*e)->DeleteLocalRef(e, exception);
                                exception = NULL;
                            }
                            status = callback_error(local_scope, "invalid callback exception",
                                                    out_exception);
                        } else if (!same_engine(e, exception, binding->engine))
                            status = callback_error(local_scope,
                                                    "callback threw a foreign or closed Value",
                                                    out_exception);
                        else {
                            vc = (*e)->GetObjectClass(e, exception);
                            if (jni_failed(e) || !vc) {
                                if (vc) {
                                    (*e)->DeleteLocalRef(e, vc);
                                    vc = NULL;
                                }
                                status = callback_error(local_scope, "invalid callback exception",
                                                        out_exception);
                            } else {
                                jmethodID handle = (*e)->GetMethodID(
                                    e, vc,
                                    test_fault(4) ? "missingCallbackHandleForNative"
                                                  : "callbackHandleForNative",
                                    "()J");
                                int handle_failed = jni_failed(e);
                                jlong h = !handle_failed && handle
                                              ? (*e)->CallLongMethod(e, exception, handle)
                                              : 0;
                                int call_failed = jni_failed(e);
                                if (handle_failed || call_failed || !handle || !h ||
                                    jsbay_local_import(local_scope, (uint64_t)h, out_exception) !=
                                        JSBAY_OK)
                                    status = callback_error(
                                        local_scope, "invalid callback exception", out_exception);
                                else
                                    status = JSBAY_EXCEPTION;
                            }
                        }
                    }
                }
            }
        }
    } else if (returned && same_engine(e, returned, binding->engine)) {
        vc = (*e)->GetObjectClass(e, returned);
        if (jni_failed(e) || !vc) {
            if (vc)
                (*e)->DeleteLocalRef(e, vc);
            status = callback_error(local_scope, "invalid callback result", out_exception);
        } else {
            jmethodID handle = (*e)->GetMethodID(
                e, vc, test_fault(4) ? "missingCallbackHandleForNative" : "callbackHandleForNative",
                "()J");
            int handle_failed = jni_failed(e);
            jlong h = !handle_failed && handle ? (*e)->CallLongMethod(e, returned, handle) : 0;
            int call_failed = jni_failed(e);
            if (!handle_failed && !call_failed && handle && h &&
                jsbay_local_import(local_scope, (uint64_t)h, out_value) == JSBAY_OK)
                status = JSBAY_OK;
            else
                status = callback_error(local_scope, "invalid callback result", out_exception);
            (*e)->DeleteLocalRef(e, vc);
            vc = NULL;
        }
    } else
        status = callback_error(local_scope, "callback returned a foreign, closed, or null Value",
                                out_exception);
    goto cleanup;
construction_failed:
    status =
        callback_error(local_scope, "Android callback bridge construction failed", out_exception);
    goto cleanup;
unavailable:
    status = callback_error(local_scope, "Android callback bridge is unavailable", out_exception);
cleanup:;
    int cleanup_failed = jni_failed(e);
    if (vc)
        (*e)->DeleteLocalRef(e, vc);
    if (exception)
        (*e)->DeleteLocalRef(e, exception);
    if (thrown)
        (*e)->DeleteLocalRef(e, thrown);
    if (xc)
        (*e)->DeleteLocalRef(e, xc);
    if (cc)
        (*e)->DeleteLocalRef(e, cc);
    if (returned)
        (*e)->DeleteLocalRef(e, returned);
    if (this_value)
        (*e)->DeleteLocalRef(e, this_value);
    if (list)
        (*e)->DeleteLocalRef(e, list);
    if (listc)
        (*e)->DeleteLocalRef(e, listc);
    if (scope) {
        (*e)->CallVoidMethod(e, binding->engine, end, scope);
        if (jni_failed(e))
            cleanup_failed = 1;
        (*e)->DeleteLocalRef(e, scope);
    }
    if (r_self)
        (void)jsbay_value_release(r_self);
    for (size_t i = 0; i < retained_arg_count; i++) {
        if (r_args[i])
            (void)jsbay_value_release(r_args[i]);
    }
    free(r_heap);
    if (ec)
        (*e)->DeleteLocalRef(e, ec);
    if (cleanup_failed) {
        callback_discard_outputs(out_value, out_exception);
        return callback_error(local_scope, "Android callback bridge cleanup failed", out_exception);
    }
    return status;
}
static jsbay_status_t local_bridge(jsbay_scope_t local_scope, void *raw, jsbay_local_t self,
                                   size_t argc, const jsbay_local_t *args, jsbay_local_t *out_value,
                                   jsbay_local_t *out_exception) {
    binding_t *binding = raw;
    JNIEnv *e = (g_tls_env && g_jvm == binding->vm) ? g_tls_env : NULL;
    *out_value = 0;
    *out_exception = 0;
    if (!e && (*binding->vm)->GetEnv(binding->vm, (void **)&e, JNI_VERSION_1_6) != JNI_OK)
        return JSBAY_WRONG_THREAD;
    jclass tc = NULL, cc = NULL, xc = NULL, vc = NULL;
    jobject scope_obj = NULL, thrown = NULL, exception = NULL;
    jlongArray jargs = NULL;
    jsbay_status_t status = JSBAY_EXCEPTION;
    jmethodID tinv = NULL;
    bool borrowed_args1 = false;
    if (argc == 0 && g_empty_long_array) {
        jargs = g_empty_long_array;
    } else if (argc == 1 && !binding->args1_in_use) {
        if (!binding->args1_ref) {
            jlongArray local1 = (*e)->NewLongArray(e, 1);
            if (!jni_failed(e) && local1) {
                binding->args1_ref = (jlongArray)(*e)->NewGlobalRef(e, local1);
                (*e)->DeleteLocalRef(e, local1);
            }
        }
        if (binding->args1_ref) {
            binding->args1_in_use = true;
            borrowed_args1 = true;
            jargs = binding->args1_ref;
            (*e)->SetLongArrayRegion(e, jargs, 0, 1, (const jlong *)args);
        } else {
            goto err_args;
        }
    } else {
        jargs = (*e)->NewLongArray(e, (jsize)argc);
        if (jni_failed(e) || !jargs)
            goto err_args;
        if (argc > 0)
            (*e)->SetLongArrayRegion(e, jargs, 0, (jsize)argc, (const jlong *)args);
    }
    jlong ret = 0;
    if (g_engine_cls && g_engine_dispatch_local_mid) {
        jvalue call_args[5];
        call_args[0].l = binding->engine;
        call_args[1].l = binding->callback;
        call_args[2].j = (jlong)local_scope;
        call_args[3].j = (jlong)self;
        call_args[4].l = jargs;
        ret = (*e)->CallStaticLongMethodA(e, g_engine_cls, g_engine_dispatch_local_mid, call_args);
    } else {
        tc = g_turn_scope_cls ? g_turn_scope_cls : (*e)->FindClass(e, "io/jsbay/TurnScope");
        if (jni_failed(e) || !tc)
            return callback_error(local_scope, "Android TurnScope class missing", out_exception);
        jmethodID tinit = g_turn_scope_init_mid
                              ? g_turn_scope_init_mid
                              : (*e)->GetMethodID(e, tc, "<init>", "(Lio/jsbay/Engine;J)V");
        tinv = g_turn_scope_inv_mid ? g_turn_scope_inv_mid
                                    : (*e)->GetMethodID(e, tc, "invalidateForNative", "()V");
        if (jni_failed(e) || !tinit || !tinv)
            goto err_tc;
        scope_obj = (*e)->NewObject(e, tc, tinit, binding->engine, (jlong)local_scope);
        if (jni_failed(e) || !scope_obj)
            goto err_tc;
        jmethodID invoke = binding->invoke_mid;
        if (!invoke) {
            cc = (*e)->GetObjectClass(e, binding->callback);
            if (jni_failed(e) || !cc)
                goto err_scope;
            invoke = (*e)->GetMethodID(e, cc, "invoke", "(Lio/jsbay/TurnScope;J[J)J");
            if (jni_failed(e) || !invoke)
                goto err_scope;
            binding->invoke_mid = invoke;
        }
        ret = (*e)->CallLongMethod(e, binding->callback, invoke, scope_obj, (jlong)self, jargs);
    }
    if ((*e)->ExceptionCheck(e)) {
        thrown = (*e)->ExceptionOccurred(e);
        (*e)->ExceptionClear(e);
        xc = g_exc_cls ? g_exc_cls : (*e)->FindClass(e, "io/jsbay/JsBayException");
        if (!jni_failed(e) && xc && (*e)->IsInstanceOf(e, thrown, xc)) {
            jmethodID gv = g_exc_get_value_mid
                               ? g_exc_get_value_mid
                               : (*e)->GetMethodID(e, xc, "getValue", "()Lio/jsbay/Value;");
            exception = (!jni_failed(e) && gv) ? (*e)->CallObjectMethod(e, thrown, gv) : NULL;
            if (!jni_failed(e) && exception && same_engine(e, exception, binding->engine)) {
                vc = (*e)->GetObjectClass(e, exception);
                jmethodID handle =
                    vc ? (*e)->GetMethodID(e, vc, "callbackHandleForNative", "()J") : NULL;
                jlong h =
                    (!jni_failed(e) && handle) ? (*e)->CallLongMethod(e, exception, handle) : 0;
                if (!jni_failed(e) && h &&
                    jsbay_local_import(local_scope, (uint64_t)h, out_exception) == JSBAY_OK)
                    status = JSBAY_EXCEPTION;
                else
                    status = callback_throwable_error(e, local_scope, thrown, out_exception);
            } else {
                status = callback_throwable_error(e, local_scope, thrown, out_exception);
            }
        } else {
            (void)jni_failed(e);
            status = callback_throwable_error(e, local_scope, thrown, out_exception);
        }
    } else {
        *out_value = (uint64_t)ret;
        status = JSBAY_OK;
    }
    if (vc)
        (*e)->DeleteLocalRef(e, vc);
    if (exception)
        (*e)->DeleteLocalRef(e, exception);
    if (thrown)
        (*e)->DeleteLocalRef(e, thrown);
    if (!g_exc_cls && xc)
        (*e)->DeleteLocalRef(e, xc);
    if (cc)
        (*e)->DeleteLocalRef(e, cc);
err_scope:
    if (scope_obj) {
        if (g_turn_scope_active_fid)
            (*e)->SetBooleanField(e, scope_obj, g_turn_scope_active_fid, JNI_FALSE);
        else {
            (*e)->CallVoidMethod(e, scope_obj, tinv);
            (void)jni_failed(e);
        }
        (*e)->DeleteLocalRef(e, scope_obj);
    }
err_tc:
    if (!g_turn_scope_cls && tc)
        (*e)->DeleteLocalRef(e, tc);
err_args:
    if (borrowed_args1)
        binding->args1_in_use = false;
    else if (jargs && jargs != g_empty_long_array)
        (*e)->DeleteLocalRef(e, jargs);
    return status;
}
static void finalize_binding(void *raw) {
    binding_t *binding = raw;
    JNIEnv *e = NULL;
    if ((*binding->vm)->GetEnv(binding->vm, (void **)&e, JNI_VERSION_1_6) == JNI_OK) {
        (*e)->DeleteGlobalRef(e, binding->callback);
        (*e)->DeleteGlobalRef(e, binding->engine);
        if (binding->args1_ref)
            (*e)->DeleteGlobalRef(e, binding->args1_ref);
    }
    binding_release(binding);
}
static jlongArray bind_with_trampoline(JNIEnv *e, jint id, jstring name, jobject callback,
                                       jsbay_local_callback_t cb) {
    jbyteArray h;
    jsbay_utf8_t n = utf(e, name, &h);
    binding_t *binding = binding_take();
    uint64_t fn = 0, x = 0;
    if (!binding) {
        done(e, h, n);
        return result(e, JSBAY_OUT_OF_MEMORY, 0, 0);
    }
    (*e)->GetJavaVM(e, &binding->vm);
    binding->callback = (*e)->NewGlobalRef(e, callback);
    jclass enginec = g_engine_cls ? g_engine_cls : (*e)->FindClass(e, "io/jsbay/Engine");
    jmethodID current = g_engine_current_mid
                            ? g_engine_current_mid
                            : (enginec ? (*e)->GetStaticMethodID(e, enginec, "currentForNative",
                                                                 "()Lio/jsbay/Engine;")
                                       : NULL);
    if ((*e)->ExceptionCheck(e)) {
        (*e)->ExceptionClear(e);
        current = NULL;
    }
    binding->engine = current ? (*e)->CallStaticObjectMethod(e, enginec, current) : NULL;
    if ((*e)->ExceptionCheck(e)) {
        (*e)->ExceptionClear(e);
        binding->engine = NULL;
    }
    if (!g_engine_cls && enginec)
        (*e)->DeleteLocalRef(e, enginec);
    if (binding->engine) {
        jobject local = binding->engine;
        binding->engine = (*e)->NewGlobalRef(e, local);
        (*e)->DeleteLocalRef(e, local);
    }
    if (!binding->callback || !binding->engine) {
        if (binding->callback)
            (*e)->DeleteGlobalRef(e, binding->callback);
        if (binding->engine)
            (*e)->DeleteGlobalRef(e, binding->engine);
        binding_release(binding);
        done(e, h, n);
        return result(e, JSBAY_INVALID_ARGUMENT, 0, 0);
    }
    if (cb == local_bridge) {
        jclass cc = (*e)->GetObjectClass(e, callback);
        if (cc) {
            binding->invoke_mid = (*e)->GetMethodID(e, cc, "invoke", "(Lio/jsbay/TurnScope;J[J)J");
            if ((*e)->ExceptionCheck(e)) {
                (*e)->ExceptionClear(e);
                binding->invoke_mid = NULL;
            }
            (*e)->DeleteLocalRef(e, cc);
        }
    }
    jsbay_status_t s = jsbay_engine_bind_local(id, n, cb, binding, finalize_binding, &fn, &x);
    done(e, h, n);
    if (s != JSBAY_OK)
        finalize_binding(binding);
    return result(e, s, fn, x);
}
static jlongArray bind(JNIEnv *e, jclass c, jint id, jstring name, jobject callback) {
    (void)c;
    return bind_with_trampoline(e, id, name, callback, bridge);
}
static jlongArray bind_local(JNIEnv *e, jclass c, jint id, jstring name, jobject callback) {
    (void)c;
    return bind_with_trampoline(e, id, name, callback, local_bridge);
}

typedef struct {
    JNIEnv *env;
    jobject engine;
    jobject callback;
    jobject result;
    jthrowable thrown;
} with_turn_ctx_t;

static jsbay_status_t with_turn_cb(jsbay_scope_t scope, void *raw) {
    with_turn_ctx_t *ctx = (with_turn_ctx_t *)raw;
    JNIEnv *e = ctx->env;
    jclass tc = g_turn_scope_cls ? g_turn_scope_cls : (*e)->FindClass(e, "io/jsbay/TurnScope");
    if (jni_failed(e) || !tc)
        return JSBAY_OUT_OF_MEMORY;
    jmethodID init = g_turn_scope_init_mid
                         ? g_turn_scope_init_mid
                         : (*e)->GetMethodID(e, tc, "<init>", "(Lio/jsbay/Engine;J)V");
    jmethodID inv = g_turn_scope_inv_mid ? g_turn_scope_inv_mid
                                         : (*e)->GetMethodID(e, tc, "invalidateForNative", "()V");
    if (jni_failed(e) || !init || !inv) {
        if (!g_turn_scope_cls)
            (*e)->DeleteLocalRef(e, tc);
        return JSBAY_INVALID_ARGUMENT;
    }
    jobject scope_obj = (*e)->NewObject(e, tc, init, ctx->engine, (jlong)scope);
    if (jni_failed(e) || !scope_obj) {
        if (!g_turn_scope_cls)
            (*e)->DeleteLocalRef(e, tc);
        return JSBAY_OUT_OF_MEMORY;
    }
    jclass cc = NULL;
    jmethodID run = g_turn_callback_run_mid;
    if (!run) {
        cc = (*e)->GetObjectClass(e, ctx->callback);
        run =
            cc ? (*e)->GetMethodID(e, cc, "run", "(Lio/jsbay/TurnScope;)Ljava/lang/Object;") : NULL;
        if (jni_failed(e) || !run) {
            if (cc)
                (*e)->DeleteLocalRef(e, cc);
            if (g_turn_scope_active_fid)
                (*e)->SetBooleanField(e, scope_obj, g_turn_scope_active_fid, JNI_FALSE);
            else {
                (*e)->CallVoidMethod(e, scope_obj, inv);
                (void)jni_failed(e);
            }
            (*e)->DeleteLocalRef(e, scope_obj);
            if (!g_turn_scope_cls)
                (*e)->DeleteLocalRef(e, tc);
            return JSBAY_INVALID_ARGUMENT;
        }
    }
    jobject out = (*e)->CallObjectMethod(e, ctx->callback, run, scope_obj);
    if ((*e)->ExceptionCheck(e)) {
        ctx->thrown = (*e)->ExceptionOccurred(e);
        (*e)->ExceptionClear(e);
        if (out)
            (*e)->DeleteLocalRef(e, out);
    } else {
        ctx->result = out;
    }
    if (g_turn_scope_active_fid)
        (*e)->SetBooleanField(e, scope_obj, g_turn_scope_active_fid, JNI_FALSE);
    else {
        (*e)->CallVoidMethod(e, scope_obj, inv);
        (void)jni_failed(e);
    }
    if (cc)
        (*e)->DeleteLocalRef(e, cc);
    (*e)->DeleteLocalRef(e, scope_obj);
    if (!g_turn_scope_cls)
        (*e)->DeleteLocalRef(e, tc);
    return JSBAY_OK;
}
static jobject with_turn(JNIEnv *e, jclass c, jint id, jobject engine, jobject callback) {
    (void)c;
    if (!callback) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return NULL;
    }
    with_turn_ctx_t ctx = {.env = e, .engine = engine, .callback = callback};
    JNIEnv *prev_env = g_tls_env;
    g_tls_env = e;
    jsbay_status_t s = jsbay_engine_with_turn(id, with_turn_cb, &ctx);
    g_tls_env = prev_env;
    if (ctx.thrown) {
        (*e)->Throw(e, ctx.thrown);
        (*e)->DeleteLocalRef(e, ctx.thrown);
        if (ctx.result)
            (*e)->DeleteLocalRef(e, ctx.result);
        return NULL;
    }
    if (s != JSBAY_OK) {
        if (ctx.result)
            (*e)->DeleteLocalRef(e, ctx.result);
        raise_jsbay(e, engine, s, 0);
        return NULL;
    }
    return ctx.result;
}
static jlong key_create(JNIEnv *e, jclass c, jobject engine, jint id, jstring name) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t k = utf(e, name, &h);
    jsbay_key_t key = 0;
    jsbay_status_t s = jsbay_key_create(id, k, &key);
    done(e, h, k);
    if (s != JSBAY_OK) {
        raise_jsbay(e, engine, s, 0);
        return 0;
    }
    return (jlong)key;
}
static void key_release(JNIEnv *e, jclass c, jlong key) {
    (void)e;
    (void)c;
    (void)jsbay_key_release((jsbay_key_t)key);
}
static jlong scope_mark(JNIEnv *e, jclass c, jobject engine, jlong scope) {
    (void)c;
    jsbay_scope_mark_t mark = 0;
    jsbay_status_t s = jsbay_scope_mark((jsbay_scope_t)scope, &mark);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return (jlong)mark;
}
static void scope_rewind(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong mark) {
    (void)c;
    jsbay_status_t s = jsbay_scope_rewind((jsbay_scope_t)scope, (jsbay_scope_mark_t)mark);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
}
static jlong local_import(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong value) {
    (void)c;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_import((jsbay_scope_t)scope, (jsbay_value_t)value, &out);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return (jlong)out;
}
static jlongArray local_retain(JNIEnv *e, jclass c, jlong scope, jlong local) {
    (void)c;
    jsbay_value_t out = 0;
    jsbay_status_t s = jsbay_local_retain((jsbay_scope_t)scope, (jsbay_local_t)local, &out);
    return result(e, s, out, 0);
}
static jlong local_global(JNIEnv *e, jclass c, jobject engine, jlong scope) {
    (void)c;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_global((jsbay_scope_t)scope, &out);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return (jlong)out;
}
static jlong local_evaluate_str(JNIEnv *e, jclass c, jobject engine, jlong scope, jstring src,
                                jstring name) {
    (void)c;
    jbyteArray sh = NULL, fh = NULL;
    uint8_t src_stack[4096], name_stack[256];
    bool bad_src = false, bad_name = false;
    jsbay_utf8_t src_u = utf_fast_checked(e, src, &sh, src_stack, sizeof(src_stack), &bad_src);
    jsbay_utf8_t file_u =
        bad_src ? (jsbay_utf8_t){NULL, 0}
                : utf_fast_checked(e, name, &fh, name_stack, sizeof(name_stack), &bad_name);
    if (bad_src || bad_name) {
        done(e, sh, src_u);
        done(e, fh, file_u);
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0;
    }
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_evaluate((jsbay_scope_t)scope, src_u, file_u, NULL, &out, &le);
    done(e, sh, src_u);
    done(e, fh, file_u);
    if (s != JSBAY_OK) {
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
        return 0;
    }
    return (jlong)out;
}
static jlong local_evaluate(JNIEnv *e, jclass c, jobject engine, jlong scope, jbyteArray src,
                            jstring name) {
    (void)c;
    jsize z = src ? (*e)->GetArrayLength(e, src) : 0;
    uint8_t src_stack[4096];
    jbyte *p = NULL;
    const uint8_t *src_ptr = NULL;
    if (z > 0) {
        if ((size_t)z <= sizeof(src_stack)) {
            (*e)->GetByteArrayRegion(e, src, 0, z, (jbyte *)src_stack);
            src_ptr = src_stack;
        } else {
            p = (*e)->GetByteArrayElements(e, src, NULL);
            src_ptr = (const uint8_t *)p;
        }
    }
    jbyteArray fh;
    uint8_t name_stack[256];
    jsbay_utf8_t f = utf_fast(e, name, &fh, name_stack, sizeof(name_stack));
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_evaluate((jsbay_scope_t)scope,
                                            (jsbay_utf8_t){src_ptr, (size_t)z}, f, NULL, &out, &le);
    if (p)
        (*e)->ReleaseByteArrayElements(e, src, p, JNI_ABORT);
    done(e, fh, f);
    if (s != JSBAY_OK) {
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
        return 0;
    }
    return (jlong)out;
}
static jlong local_new_object(JNIEnv *e, jclass c, jobject engine, jlong scope) {
    (void)c;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_object((jsbay_scope_t)scope, &out);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return (jlong)out;
}
static jlong local_new_array(JNIEnv *e, jclass c, jobject engine, jlong scope) {
    (void)c;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_array((jsbay_scope_t)scope, &out);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return (jlong)out;
}
static jlong local_new_string(JNIEnv *e, jclass c, jobject engine, jlong scope, jstring str) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t u = utf(e, str, &h);
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_string((jsbay_scope_t)scope, u, &out);
    done(e, h, u);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return (jlong)out;
}
static jlong local_new_json(JNIEnv *e, jclass c, jobject engine, jlong scope, jstring str) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t u = utf(e, str, &h);
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_new_json((jsbay_scope_t)scope, u, &out, &le);
    done(e, h, u);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static jlong local_new_error(JNIEnv *e, jclass c, jobject engine, jlong scope, jstring str) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t u = utf(e, str, &h);
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_error((jsbay_scope_t)scope, u, &out);
    done(e, h, u);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return (jlong)out;
}
static jlong local_new_array_buffer(JNIEnv *e, jclass c, jobject engine, jlong scope,
                                    jbyteArray data) {
    (void)c;
    jsize n = data ? (*e)->GetArrayLength(e, data) : 0;
    uint8_t stack[4096];
    jbyte *p = NULL;
    const uint8_t *ptr = NULL;
    if (n > 0) {
        if ((size_t)n <= sizeof(stack)) {
            (*e)->GetByteArrayRegion(e, data, 0, n, (jbyte *)stack);
            ptr = stack;
        } else {
            p = (*e)->GetByteArrayElements(e, data, NULL);
            ptr = (const uint8_t *)p;
        }
    }
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_array_buffer((jsbay_scope_t)scope, ptr, (size_t)n, &out);
    if (p)
        (*e)->ReleaseByteArrayElements(e, data, p, JNI_ABORT);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return (jlong)out;
}
static jint local_type(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong local) {
    (void)c;
    jsbay_value_kind_t k = 0;
    jsbay_status_t s = jsbay_local_type((jsbay_scope_t)scope, (jsbay_local_t)local, &k);
    if (s != JSBAY_OK) {
        raise_jsbay(e, engine, s, 0);
        return -1;
    }
    return (jint)k;
}
static jboolean local_to_bool(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong local) {
    (void)c;
    bool out = false;
    jsbay_status_t s = jsbay_local_to_bool((jsbay_scope_t)scope, (jsbay_local_t)local, &out);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return out;
}
static jdouble local_to_number(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong local) {
    (void)c;
    double out = 0;
    jsbay_status_t s = jsbay_local_to_number((jsbay_scope_t)scope, (jsbay_local_t)local, &out);
    if (s != JSBAY_OK)
        raise_jsbay(e, engine, s, 0);
    return out;
}
static jstring local_to_utf8(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong local) {
    (void)c;
    return local_text_extract(e, engine, (jsbay_scope_t)scope, (jsbay_local_t)local, 0);
}
static jstring local_to_json(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong local) {
    (void)c;
    return local_text_extract(e, engine, (jsbay_scope_t)scope, (jsbay_local_t)local, 1);
}
static jbyteArray local_copy_buffer(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong local) {
    (void)c;
    return local_buffer_extract(e, engine, (jsbay_scope_t)scope, (jsbay_local_t)local);
}
static jlong local_get(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj, jstring key) {
    (void)c;
    jbyteArray h;
    uint8_t stack[256];
    jsbay_utf8_t k = utf_fast(e, key, &h, stack, sizeof(stack));
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_get((jsbay_scope_t)scope, (jsbay_local_t)obj, k, &out, &le);
    done(e, h, k);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static void local_set(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj, jstring key,
                      jlong val) {
    (void)c;
    jbyteArray h;
    uint8_t stack[256];
    jsbay_utf8_t k = utf_fast(e, key, &h, stack, sizeof(stack));
    jsbay_local_t le = 0;
    jsbay_status_t s =
        jsbay_local_set((jsbay_scope_t)scope, (jsbay_local_t)obj, k, (jsbay_local_t)val, &le);
    done(e, h, k);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
}
static jlong local_get_key(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj, jlong key) {
    (void)c;
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s =
        jsbay_local_get_key((jsbay_scope_t)scope, (jsbay_local_t)obj, (jsbay_key_t)key, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static void local_set_key(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj, jlong key,
                          jlong val) {
    (void)c;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_set_key((jsbay_scope_t)scope, (jsbay_local_t)obj,
                                           (jsbay_key_t)key, (jsbay_local_t)val, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
}
static jboolean local_has_key(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj,
                              jlong key) {
    (void)c;
    bool out = false;
    jsbay_local_t le = 0;
    jsbay_status_t s =
        jsbay_local_has_key((jsbay_scope_t)scope, (jsbay_local_t)obj, (jsbay_key_t)key, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return out;
}
static jboolean local_delete_key(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj,
                                 jlong key) {
    (void)c;
    bool out = false;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_delete_key((jsbay_scope_t)scope, (jsbay_local_t)obj,
                                              (jsbay_key_t)key, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return out;
}
static jboolean local_has(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj,
                          jstring key) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t k = utf(e, key, &h);
    bool out = false;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_has((jsbay_scope_t)scope, (jsbay_local_t)obj, k, &out, &le);
    done(e, h, k);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return out;
}
static jboolean local_delete(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj,
                             jstring key) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t k = utf(e, key, &h);
    bool out = false;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_delete((jsbay_scope_t)scope, (jsbay_local_t)obj, k, &out, &le);
    done(e, h, k);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return out;
}
static jlong local_keys(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj) {
    (void)c;
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_keys((jsbay_scope_t)scope, (jsbay_local_t)obj, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static jboolean local_instance_of(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong val,
                                  jlong ctor) {
    (void)c;
    bool out = false;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_instance_of((jsbay_scope_t)scope, (jsbay_local_t)val,
                                               (jsbay_local_t)ctor, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return out;
}
static jlong local_get_index(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj,
                             jint index) {
    (void)c;
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s =
        jsbay_local_get_index((jsbay_scope_t)scope, (jsbay_local_t)obj, (uint32_t)index, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static void local_set_index(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong obj, jint index,
                            jlong val) {
    (void)c;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_set_index((jsbay_scope_t)scope, (jsbay_local_t)obj,
                                             (uint32_t)index, (jsbay_local_t)val, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
}
static jlong local_call_0(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong fn,
                          jlong this_val) {
    (void)c;
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_call_0((jsbay_scope_t)scope, (jsbay_local_t)fn,
                                          (jsbay_local_t)this_val, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static jlong local_call_1(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong fn,
                          jlong this_val, jlong a0) {
    (void)c;
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_call_1((jsbay_scope_t)scope, (jsbay_local_t)fn,
                                          (jsbay_local_t)this_val, (jsbay_local_t)a0, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static jlong local_call_2(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong fn,
                          jlong this_val, jlong a0, jlong a1) {
    (void)c;
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s =
        jsbay_local_call_2((jsbay_scope_t)scope, (jsbay_local_t)fn, (jsbay_local_t)this_val,
                           (jsbay_local_t)a0, (jsbay_local_t)a1, &out, &le);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static jlong local_call(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong fn, jlong this_val,
                        jlongArray args) {
    (void)c;
    jsize n = args ? (*e)->GetArrayLength(e, args) : 0;
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s;
    if (n == 0) {
        s = jsbay_local_call_0((jsbay_scope_t)scope, (jsbay_local_t)fn, (jsbay_local_t)this_val,
                               &out, &le);
    } else if (n == 1) {
        jlong a0 = 0;
        (*e)->GetLongArrayRegion(e, args, 0, 1, &a0);
        s = jsbay_local_call_1((jsbay_scope_t)scope, (jsbay_local_t)fn, (jsbay_local_t)this_val,
                               (jsbay_local_t)a0, &out, &le);
    } else if (n == 2) {
        jlong a[2];
        (*e)->GetLongArrayRegion(e, args, 0, 2, a);
        s = jsbay_local_call_2((jsbay_scope_t)scope, (jsbay_local_t)fn, (jsbay_local_t)this_val,
                               (jsbay_local_t)a[0], (jsbay_local_t)a[1], &out, &le);
    } else if (n <= 16) {
        jlong a[16];
        (*e)->GetLongArrayRegion(e, args, 0, n, a);
        s = jsbay_local_call((jsbay_scope_t)scope, (jsbay_local_t)fn, (jsbay_local_t)this_val,
                             (const uint64_t *)a, (size_t)n, &out, &le);
    } else {
        jlong *p = (*e)->GetLongArrayElements(e, args, NULL);
        s = jsbay_local_call((jsbay_scope_t)scope, (jsbay_local_t)fn, (jsbay_local_t)this_val,
                             (const uint64_t *)p, (size_t)n, &out, &le);
        if (p)
            (*e)->ReleaseLongArrayElements(e, args, p, JNI_ABORT);
    }
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static jint local_exec_batch(JNIEnv *e, jclass c, jobject engine, jlong scope, jlongArray ops_arr,
                             jint op_count, jlongArray out_arr, jint out_cap) {
    (void)c;
    if (op_count <= 0)
        return 0;
    if (!ops_arr || op_count < 0 || out_cap < 0 ||
        (*e)->GetArrayLength(e, ops_arr) < op_count * 9 ||
        (out_cap > 0 && (!out_arr || (*e)->GetArrayLength(e, out_arr) < out_cap))) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0;
    }
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    _Static_assert(sizeof(jsbay_batch_op_t) == 72, "unexpected jsbay_batch_op_t size");
    _Static_assert(
        offsetof(jsbay_batch_op_t, opcode) == 0 && offsetof(jsbay_batch_op_t, aux) == 4 &&
            offsetof(jsbay_batch_op_t, dst_reg) == 8 && offsetof(jsbay_batch_op_t, _pad) == 12 &&
            offsetof(jsbay_batch_op_t, key) == 16 && offsetof(jsbay_batch_op_t, args) == 40,
        "unexpected jsbay_batch_op_t layout");
    jsbay_batch_op_t stack_ops[32];
    jsbay_local_t stack_out[32];
    jsbay_batch_op_t *ops_ptr = stack_ops;
    jsbay_local_t *out_ptr = stack_out;
    if (op_count > 32) {
        ops_ptr = malloc((size_t)op_count * sizeof(jsbay_batch_op_t));
        if (!ops_ptr) {
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return 0;
        }
    }
    if (out_cap > 32) {
        out_ptr = malloc((size_t)out_cap * sizeof(jsbay_local_t));
        if (!out_ptr) {
            if (op_count > 32)
                free(ops_ptr);
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return 0;
        }
    }
    (*e)->GetLongArrayRegion(e, ops_arr, 0, op_count * 9, (jlong *)ops_ptr);
    for (jint i = 0; i < op_count; ++i)
        ops_ptr[i]._pad = 0;
#else
    jlong stack_raw[32 * 9];
    jsbay_batch_op_t stack_ops[32];
    jsbay_local_t stack_out[32];
    jlong *raw_ptr = stack_raw;
    jsbay_batch_op_t *ops_ptr = stack_ops;
    jsbay_local_t *out_ptr = stack_out;
    if (op_count > 32) {
        raw_ptr = malloc((size_t)op_count * 9 * sizeof(jlong));
        ops_ptr = malloc((size_t)op_count * sizeof(jsbay_batch_op_t));
        if (!raw_ptr || !ops_ptr) {
            free(raw_ptr);
            free(ops_ptr);
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return 0;
        }
    }
    if (out_cap > 32) {
        out_ptr = malloc((size_t)out_cap * sizeof(jsbay_local_t));
        if (!out_ptr) {
            if (op_count > 32) {
                free(raw_ptr);
                free(ops_ptr);
            }
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return 0;
        }
    }
    (*e)->GetLongArrayRegion(e, ops_arr, 0, op_count * 9, raw_ptr);
    for (jint i = 0; i < op_count; ++i) {
        const jlong *row = &raw_ptr[i * 9];
        uint64_t w0 = (uint64_t)row[0];
        uint64_t w1 = (uint64_t)row[1];
        ops_ptr[i] = (jsbay_batch_op_t){
            .opcode = (uint8_t)(w0 & 0xFFu),
            .argc = (uint8_t)((w0 >> 8) & 0xFFu),
            .reg_mask = (uint8_t)((w0 >> 16) & 0xFFu),
            .flags = (uint8_t)((w0 >> 24) & 0xFFu),
            .aux = (uint32_t)((w0 >> 32) & 0xFFFFFFFFu),
            .dst_reg = (uint16_t)(w1 & 0xFFFFu),
            .out_slot = (uint16_t)((w1 >> 16) & 0xFFFFu),
            ._pad = 0,
            .key = (uint64_t)row[2],
            .target = (uint64_t)row[3],
            .this_or_val = (uint64_t)row[4],
            .args = {(uint64_t)row[5], (uint64_t)row[6], (uint64_t)row[7], (uint64_t)row[8]},
        };
    }
#endif
    size_t completed = 0;
    jsbay_local_t le = 0;
    jsbay_status_t s =
        jsbay_local_exec_batch((jsbay_scope_t)scope, ops_ptr, (size_t)op_count,
                               out_cap ? out_ptr : NULL, (size_t)out_cap, &completed, &le);
    if (s == JSBAY_OK && out_cap > 0)
        (*e)->SetLongArrayRegion(e, out_arr, 0, out_cap, (const jlong *)out_ptr);
    if (op_count > 32) {
#if !(defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__)
        free(raw_ptr);
#endif
        free(ops_ptr);
    }
    if (out_cap > 32)
        free(out_ptr);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jint)completed;
}
static jlong local_call_with_default_this(JNIEnv *e, jclass c, jobject engine, jlong scope,
                                          jlong fn, jlongArray args) {
    (void)c;
    jsize n = args ? (*e)->GetArrayLength(e, args) : 0;
    jlong stack_args[8];
    jlong *p = stack_args;
    if (n > 8) {
        p = malloc((size_t)n * sizeof(jlong));
        if (!p) {
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return 0;
        }
    }
    if (n > 0)
        (*e)->GetLongArrayRegion(e, args, 0, n, p);
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_call_with_flags(
        (jsbay_scope_t)scope, (jsbay_local_t)fn, 0xFFFA000000000000ULL,
        n ? (const uint64_t *)p : NULL, (size_t)n, JSBAY_CALL_FLAG_SLOPPY_THIS, &out, &le);
    if (n > 8)
        free(p);
    if (s != JSBAY_OK) {
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
        return 0;
    }
    return (jlong)out;
}
static jdouble local_record_call_number(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong fn,
                                        jlong this_val, jlongArray keys_arr, jdoubleArray vals_arr,
                                        jboolean sloppy_this) {
    (void)c;
    jsize n = keys_arr ? (*e)->GetArrayLength(e, keys_arr) : 0;
    jsize vn = vals_arr ? (*e)->GetArrayLength(e, vals_arr) : 0;
    if (n != vn || n > 16) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0.0;
    }
    jlong keys_buf[16];
    jdouble vals_buf[16];
    if (n > 0) {
        (*e)->GetLongArrayRegion(e, keys_arr, 0, n, keys_buf);
        (*e)->GetDoubleArrayRegion(e, vals_arr, 0, n, vals_buf);
    }
    double out = 0.0;
    jsbay_local_t le = 0;
    uint32_t flags = sloppy_this ? JSBAY_CALL_FLAG_SLOPPY_THIS : 0u;
    jsbay_status_t s = jsbay_local_record_call_f64(
        (jsbay_scope_t)scope, (jsbay_local_t)fn, (jsbay_local_t)this_val,
        n ? (const jsbay_key_t *)keys_buf : NULL, n ? (const double *)vals_buf : NULL, (size_t)n,
        flags, &out, &le);
    if (s != JSBAY_OK) {
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
        return 0.0;
    }
    return (jdouble)out;
}
static jdouble local_call_many_number(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong fn,
                                      jlong this_val, jdoubleArray args_arr, jint argc_per_call,
                                      jboolean sloppy_this) {
    (void)c;
    if (!args_arr || argc_per_call < 0) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0.0;
    }
    jsize len = (*e)->GetArrayLength(e, args_arr);
    jdouble stack_args[256];
    jdouble *buf = stack_args;
    if (len > 256) {
        buf = malloc((size_t)len * sizeof(jdouble));
        if (!buf) {
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return 0.0;
        }
    }
    if (len > 0)
        (*e)->GetDoubleArrayRegion(e, args_arr, 0, len, buf);
    size_t call_count = argc_per_call == 0 ? 0 : (size_t)len / (size_t)argc_per_call;
    double out = 0.0;
    jsbay_local_t le = 0;
    uint32_t flags = sloppy_this ? JSBAY_CALL_FLAG_SLOPPY_THIS : 0u;
    jsbay_status_t s =
        jsbay_local_call_many_f64((jsbay_scope_t)scope, (jsbay_local_t)fn, (jsbay_local_t)this_val,
                                  len ? (const double *)buf : NULL, call_count,
                                  (size_t)argc_per_call, flags, &out, NULL, &le);
    if (len > 256)
        free(buf);
    if (s != JSBAY_OK) {
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
        return 0.0;
    }
    return (jdouble)out;
}
static jsbay_batch_op_t *jni_read_batch_ops(JNIEnv *e, jobject engine, jlongArray ops_arr,
                                            jint op_count, jsbay_batch_op_t *stack_ops,
                                            jsize stack_cap) {
    if (!ops_arr || op_count <= 0 || (*e)->GetArrayLength(e, ops_arr) < op_count * 9) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return NULL;
    }
    jsbay_batch_op_t *ops_ptr = stack_ops;
    if (op_count > stack_cap) {
        ops_ptr = malloc((size_t)op_count * sizeof(jsbay_batch_op_t));
        if (!ops_ptr) {
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return NULL;
        }
    }
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    (*e)->GetLongArrayRegion(e, ops_arr, 0, op_count * 9, (jlong *)ops_ptr);
    for (jint i = 0; i < op_count; ++i)
        ops_ptr[i]._pad = 0;
#else
    jlong stack_raw[32 * 9];
    jlong *raw_ptr = stack_raw;
    if (op_count > stack_cap) {
        raw_ptr = malloc((size_t)op_count * 9 * sizeof(jlong));
        if (!raw_ptr) {
            free(ops_ptr);
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return NULL;
        }
    }
    (*e)->GetLongArrayRegion(e, ops_arr, 0, op_count * 9, raw_ptr);
    for (jint i = 0; i < op_count; ++i) {
        const jlong *row = &raw_ptr[i * 9];
        uint64_t w0 = (uint64_t)row[0];
        uint64_t w1 = (uint64_t)row[1];
        ops_ptr[i] = (jsbay_batch_op_t){
            .opcode = (uint8_t)(w0 & 0xFFu),
            .argc = (uint8_t)((w0 >> 8) & 0xFFu),
            .reg_mask = (uint8_t)((w0 >> 16) & 0xFFu),
            .flags = (uint8_t)((w0 >> 24) & 0xFFu),
            .aux = (uint32_t)((w0 >> 32) & 0xFFFFFFFFu),
            .dst_reg = (uint16_t)(w1 & 0xFFFFu),
            .out_slot = (uint16_t)((w1 >> 16) & 0xFFFFu),
            ._pad = 0,
            .key = (uint64_t)row[2],
            .target = (uint64_t)row[3],
            .this_or_val = (uint64_t)row[4],
            .args = {(uint64_t)row[5], (uint64_t)row[6], (uint64_t)row[7], (uint64_t)row[8]},
        };
    }
    if (op_count > stack_cap)
        free(raw_ptr);
#endif
    return ops_ptr;
}
static jlong plan_prepare(JNIEnv *e, jclass c, jobject engine, jint engine_id, jlongArray ops_arr,
                          jint op_count, jint flags) {
    (void)c;
    if (flags < 0) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0;
    }
    jsbay_batch_op_t stack_ops[32];
    jsbay_batch_op_t *ops_ptr = jni_read_batch_ops(e, engine, ops_arr, op_count, stack_ops, 32);
    if (!ops_ptr)
        return 0;
    jsbay_plan_t plan = NULL;
    jsbay_status_t s =
        jsbay_plan_prepare((int)engine_id, ops_ptr, (size_t)op_count, (uint32_t)flags, &plan);
    if (ops_ptr != stack_ops)
        free(ops_ptr);
    if (s != JSBAY_OK) {
        raise_jsbay(e, engine, s, 0);
        return 0;
    }
    return (jlong)(intptr_t)plan;
}
static void plan_destroy(JNIEnv *e, jclass c, jlong plan) {
    (void)e;
    (void)c;
    jsbay_plan_destroy((jsbay_plan_t)(intptr_t)plan);
}
static jdouble local_exec_plan_number(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong plan,
                                      jlongArray local_params, jdoubleArray f64_params) {
    (void)c;
    jsize lcount = local_params ? (*e)->GetArrayLength(e, local_params) : 0;
    jsize fcount = f64_params ? (*e)->GetArrayLength(e, f64_params) : 0;
    if (lcount > 64 || fcount > 64) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0.0;
    }
    jlong lbuf[64];
    jdouble fbuf[64];
    if (lcount > 0)
        (*e)->GetLongArrayRegion(e, local_params, 0, lcount, lbuf);
    if (fcount > 0)
        (*e)->GetDoubleArrayRegion(e, f64_params, 0, fcount, fbuf);
    double out = 0.0;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_exec_plan_f64(
        (jsbay_scope_t)scope, (jsbay_plan_t)(intptr_t)plan, lcount ? (const uint64_t *)lbuf : NULL,
        (size_t)lcount, fcount ? (const double *)fbuf : NULL, (size_t)fcount, &out, NULL, &le);
    if (s != JSBAY_OK) {
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
        return 0.0;
    }
    return (jdouble)out;
}
static jdouble local_exec_plan_many_number(JNIEnv *e, jclass c, jobject engine, jlong scope,
                                           jlong plan, jlongArray local_params,
                                           jdoubleArray f64_params, jint run_count,
                                           jint f64_stride) {
    (void)c;
    jsize lcount = local_params ? (*e)->GetArrayLength(e, local_params) : 0;
    jsize fcount = f64_params ? (*e)->GetArrayLength(e, f64_params) : 0;
    if (lcount > 64 || run_count < 0 || f64_stride < 0 ||
        (run_count > 0 && f64_stride > 0 &&
         (size_t)fcount / (size_t)f64_stride < (size_t)run_count)) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0.0;
    }
    jlong lbuf[64];
    jdouble stack_f64[256];
    jdouble *fbuf = stack_f64;
    if (lcount > 0)
        (*e)->GetLongArrayRegion(e, local_params, 0, lcount, lbuf);
    if (fcount > 256) {
        fbuf = malloc((size_t)fcount * sizeof(jdouble));
        if (!fbuf) {
            raise_jsbay(e, engine, JSBAY_OUT_OF_MEMORY, 0);
            return 0.0;
        }
    }
    if (fcount > 0)
        (*e)->GetDoubleArrayRegion(e, f64_params, 0, fcount, fbuf);
    double out = 0.0;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_exec_plan_many_f64(
        (jsbay_scope_t)scope, (jsbay_plan_t)(intptr_t)plan, lcount ? (const uint64_t *)lbuf : NULL,
        (size_t)lcount, fcount ? (const double *)fbuf : NULL, (size_t)run_count, (size_t)f64_stride,
        &out, NULL, &le);
    if (fbuf != stack_f64)
        free(fbuf);
    if (s != JSBAY_OK) {
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
        return 0.0;
    }
    return (jdouble)out;
}
static jdouble local_exec_plan_many_buffer(JNIEnv *e, jclass c, jobject engine, jlong scope,
                                           jlong plan, jlongArray local_params, jobject f64_buffer,
                                           jint byte_offset, jint run_count, jint f64_stride) {
    (void)c;
    jsize lcount = local_params ? (*e)->GetArrayLength(e, local_params) : 0;
    if (lcount > 64 || !f64_buffer || byte_offset < 0 || (byte_offset & 7) != 0 || run_count < 0 ||
        f64_stride < 0) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0.0;
    }
    void *raw_addr = (*e)->GetDirectBufferAddress(e, f64_buffer);
    jlong cap = (*e)->GetDirectBufferCapacity(e, f64_buffer);
    if (!raw_addr || cap < (jlong)byte_offset) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0.0;
    }
    size_t avail_f64 = ((size_t)(cap - (jlong)byte_offset)) / sizeof(double);
    if (run_count > 0 && f64_stride > 0 && avail_f64 / (size_t)f64_stride < (size_t)run_count) {
        raise_jsbay(e, engine, JSBAY_INVALID_ARGUMENT, 0);
        return 0.0;
    }
    jlong lbuf[64];
    if (lcount > 0)
        (*e)->GetLongArrayRegion(e, local_params, 0, lcount, lbuf);
    const double *f64_ptr = (const double *)((const uint8_t *)raw_addr + (size_t)byte_offset);
    double out = 0.0;
    jsbay_local_t le = 0;
    jsbay_status_t s = jsbay_local_exec_plan_many_f64(
        (jsbay_scope_t)scope, (jsbay_plan_t)(intptr_t)plan, lcount ? (const uint64_t *)lbuf : NULL,
        (size_t)lcount, avail_f64 ? f64_ptr : NULL, (size_t)run_count, (size_t)f64_stride, &out,
        NULL, &le);
    if (s != JSBAY_OK) {
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
        return 0.0;
    }
    return (jdouble)out;
}
static jlong local_construct(JNIEnv *e, jclass c, jobject engine, jlong scope, jlong fn,
                             jlongArray args) {
    (void)c;
    jsize n = args ? (*e)->GetArrayLength(e, args) : 0;
    jlong *p = n ? (*e)->GetLongArrayElements(e, args, NULL) : NULL;
    jsbay_local_t out = 0, le = 0;
    jsbay_status_t s = jsbay_local_construct((jsbay_scope_t)scope, (jsbay_local_t)fn,
                                             n ? (const uint64_t *)p : NULL, (size_t)n, &out, &le);
    if (p)
        (*e)->ReleaseLongArrayElements(e, args, p, JNI_ABORT);
    if (s != JSBAY_OK)
        raise_local_error(e, engine, (jsbay_scope_t)scope, s, le);
    return (jlong)out;
}
static jint inspector_start(JNIEnv *e, jclass c, jint id, jshort port) {
    (void)e;
    (void)c;
    uint16_t actual = 0;
    return jsbay_engine_inspector_start(id, (uint16_t)port, &actual) ? (jint)actual : 0;
}
static void inspector_stop(JNIEnv *e, jclass c, jint id) {
    (void)e;
    (void)c;
    jsbay_engine_inspector_stop(id);
}
static void sync_complete_error(uint64_t request) {
    static const char message[] = "Android sync starter threw";
    (void)jsbay_sync_complete(request, JSBAY_EXCEPTION, JSBAY_SYNC_PAYLOAD_UTF8_STRING,
                              (jsbay_utf8_t){(const uint8_t *)message, sizeof(message) - 1});
}
static void sync_start(int id, void *raw, uint64_t request, jsbay_value_t self, size_t argc,
                       const jsbay_value_t *args) {
    (void)id;
    binding_t *binding = raw;
    JNIEnv *e = NULL;
    if ((*binding->vm)->GetEnv(binding->vm, (void **)&e, JNI_VERSION_1_6) != JNI_OK) {
        sync_complete_error(request);
        return;
    }
    jclass ec = NULL, listc = NULL, sc = NULL, callc = NULL, cc = NULL;
    jobject scope = NULL, list = NULL, this_value = NULL, completion = NULL, call_object = NULL;
    jmethodID end = NULL;
    int failed = 1;
    ec = (*e)->GetObjectClass(e, binding->engine);
    if (jni_failed(e) || !ec)
        goto cleanup;
    jmethodID begin =
        (*e)->GetMethodID(e, ec, "beginCallbackScopeForNative", "()Lio/jsbay/CallbackScope;");
    if (jni_failed(e) || !begin)
        goto cleanup;
    end = (*e)->GetMethodID(e, ec, "endCallbackScopeForNative", "(Lio/jsbay/CallbackScope;)V");
    if (jni_failed(e) || !end)
        goto cleanup;
    jmethodID borrowed = (*e)->GetMethodID(e, ec, "borrowedForNative", "(J)Lio/jsbay/Value;");
    if (jni_failed(e) || !borrowed)
        goto cleanup;
    scope = (*e)->CallObjectMethod(e, binding->engine, begin);
    if (jni_failed(e) || !scope)
        goto cleanup;
    listc = (*e)->FindClass(e, "java/util/ArrayList");
    if (jni_failed(e) || !listc)
        goto cleanup;
    jmethodID init = (*e)->GetMethodID(e, listc, "<init>", "(I)V"),
              add = (*e)->GetMethodID(e, listc, "add", "(Ljava/lang/Object;)Z");
    if (jni_failed(e) || !init || !add)
        goto cleanup;
    list = (*e)->NewObject(e, listc, init, (jint)argc);
    if (jni_failed(e) || !list)
        goto cleanup;
    this_value = (*e)->CallObjectMethod(e, binding->engine, borrowed, (jlong)self);
    if (jni_failed(e) || !this_value)
        goto cleanup;
    for (size_t i = 0; i < argc; i++) {
        jobject value = (*e)->CallObjectMethod(e, binding->engine, borrowed, (jlong)args[i]);
        if (jni_failed(e) || !value) {
            if (value)
                (*e)->DeleteLocalRef(e, value);
            goto cleanup;
        }
        (*e)->CallBooleanMethod(e, list, add, value);
        (*e)->DeleteLocalRef(e, value);
        if (jni_failed(e))
            goto cleanup;
    }
    sc = (*e)->FindClass(e, "io/jsbay/SyncCompletion");
    if (jni_failed(e) || !sc)
        goto cleanup;
    jmethodID completion_init = (*e)->GetMethodID(e, sc, "<init>", "(J)V");
    if (jni_failed(e) || !completion_init)
        goto cleanup;
    completion = (*e)->NewObject(e, sc, completion_init, (jlong)request);
    if (jni_failed(e) || !completion)
        goto cleanup;
    callc = (*e)->FindClass(e, "io/jsbay/SyncCall");
    if (jni_failed(e) || !callc)
        goto cleanup;
    jmethodID call_init = (*e)->GetMethodID(
        e, callc, "<init>", "(Lio/jsbay/Value;Ljava/util/List;Lio/jsbay/SyncCompletion;)V");
    if (jni_failed(e) || !call_init)
        goto cleanup;
    call_object = (*e)->NewObject(e, callc, call_init, this_value, list, completion);
    if (jni_failed(e) || !call_object)
        goto cleanup;
    cc = (*e)->GetObjectClass(e, binding->callback);
    if (jni_failed(e) || !cc)
        goto cleanup;
    jmethodID invoke = (*e)->GetMethodID(e, cc, "start", "(Lio/jsbay/SyncCall;)V");
    if (jni_failed(e) || !invoke)
        goto cleanup;
    (*e)->CallVoidMethod(e, binding->callback, invoke, call_object);
    if (jni_failed(e))
        goto cleanup;
    failed = 0;
cleanup:
    if (scope && end) {
        (*e)->CallVoidMethod(e, binding->engine, end, scope);
        if (jni_failed(e))
            failed = 1;
    }
    if (cc)
        (*e)->DeleteLocalRef(e, cc);
    if (call_object)
        (*e)->DeleteLocalRef(e, call_object);
    if (completion)
        (*e)->DeleteLocalRef(e, completion);
    if (callc)
        (*e)->DeleteLocalRef(e, callc);
    if (sc)
        (*e)->DeleteLocalRef(e, sc);
    if (this_value)
        (*e)->DeleteLocalRef(e, this_value);
    if (list)
        (*e)->DeleteLocalRef(e, list);
    if (listc)
        (*e)->DeleteLocalRef(e, listc);
    if (scope)
        (*e)->DeleteLocalRef(e, scope);
    if (ec)
        (*e)->DeleteLocalRef(e, ec);
    if (failed)
        sync_complete_error(request);
}
static jlongArray bind_sync(JNIEnv *e, jclass c, jint id, jstring name, jobject starter,
                            jlong timeout) {
    (void)c;
    jbyteArray h;
    jsbay_utf8_t n = utf(e, name, &h);
    binding_t *binding = binding_take();
    uint64_t fn = 0, x = 0;
    if (!binding || timeout <= 0) {
        binding_release(binding);
        done(e, h, n);
        return result(e, JSBAY_INVALID_ARGUMENT, 0, 0);
    }
    (*e)->GetJavaVM(e, &binding->vm);
    binding->callback = (*e)->NewGlobalRef(e, starter);
    jclass enginec = g_engine_cls ? g_engine_cls : (*e)->FindClass(e, "io/jsbay/Engine");
    jmethodID current = g_engine_current_mid
                            ? g_engine_current_mid
                            : (enginec ? (*e)->GetStaticMethodID(e, enginec, "currentForNative",
                                                                 "()Lio/jsbay/Engine;")
                                       : NULL);
    if ((*e)->ExceptionCheck(e)) {
        (*e)->ExceptionClear(e);
        current = NULL;
    }
    binding->engine = current ? (*e)->CallStaticObjectMethod(e, enginec, current) : NULL;
    if ((*e)->ExceptionCheck(e)) {
        (*e)->ExceptionClear(e);
        binding->engine = NULL;
    }
    if (!g_engine_cls && enginec)
        (*e)->DeleteLocalRef(e, enginec);
    if (binding->engine) {
        jobject local = binding->engine;
        binding->engine = (*e)->NewGlobalRef(e, local);
        (*e)->DeleteLocalRef(e, local);
    }
    if (!binding->callback || !binding->engine) {
        if (binding->callback)
            (*e)->DeleteGlobalRef(e, binding->callback);
        if (binding->engine)
            (*e)->DeleteGlobalRef(e, binding->engine);
        binding_release(binding);
        done(e, h, n);
        return result(e, JSBAY_INVALID_ARGUMENT, 0, 0);
    }
    jsbay_status_t s = jsbay_engine_bind_sync(id, n, sync_start, binding, finalize_binding,
                                              (uint64_t)timeout, &fn, &x);
    done(e, h, n);
    if (s != JSBAY_OK)
        finalize_binding(binding);
    return result(e, s, fn, x);
}
static jint sync_complete(JNIEnv *e, jclass c, jlong request, jint outcome, jint kind,
                          jbyteArray data) {
    (void)c;
    jsize n = data ? (*e)->GetArrayLength(e, data) : 0;
    jbyte *p = n ? (*e)->GetByteArrayElements(e, data, NULL) : NULL;
    if (n && !p)
        return JSBAY_OUT_OF_MEMORY;
    jsbay_status_t s = jsbay_sync_complete((uint64_t)request, (jsbay_status_t)outcome,
                                           (jsbay_sync_payload_kind_t)kind,
                                           (jsbay_utf8_t){(const uint8_t *)p, (size_t)n});
    if (p)
        (*e)->ReleaseByteArrayElements(e, data, p, JNI_ABORT);
    return (jint)s;
}

static jintArray engine_list(JNIEnv *e, jclass c) {
    (void)c;
    for (;;) {
        size_t need = jsbay_engine_list(NULL, 0);
        int *buf = need ? (int *)malloc(need * sizeof(int)) : NULL;
        if (need && !buf)
            return NULL;
        size_t n = jsbay_engine_list(buf, need);
        if (n > need) {
            free(buf);
            continue;
        }
        jintArray out = (*e)->NewIntArray(e, (jsize)n);
        if (!out) {
            free(buf);
            return NULL;
        }
        if (n)
            (*e)->SetIntArrayRegion(e, out, 0, (jsize)n, (const jint *)buf);
        free(buf);
        return out;
    }
}
static jlongArray engine_snapshot(JNIEnv *e, jclass c, jint id) {
    (void)c;
    jsbay_instance_snapshot_t snap = {.struct_size = sizeof(snap)};
    if (!jsbay_engine_snapshot(id, &snap))
        return NULL;
    jlong values[] = {(jlong)snap.instance_id,
                      (jlong)snap.generation,
                      (jlong)snap.owner_thread_id,
                      (jlong)snap.loop_mode,
                      (jlong)snap.flags,
                      (jlong)snap.admission_class,
                      (jlong)snap.timers_reserved,
                      (jlong)snap.timers_registered,
                      (jlong)snap.script_tasks_queued,
                      (jlong)snap.native_tasks_queued,
                      (jlong)snap.pending_bytes,
                      (jlong)snap.max_timers,
                      (jlong)snap.max_pending_tasks,
                      (jlong)snap.max_pending_bytes};
    return pack_longs(e, values, (jsize)(sizeof(values) / sizeof(values[0])));
}
static JNINativeMethod methods[] = {
    {"create", "(I)Z", create},
    {"createEx", "(IJJJJJZZ)J", create_ex},
    {"createWithLimits", "(IJJJJJ)Z", create_with_limits},
    {"setResourceLimits", "(IJJJJJ)Z", set_resource_limits},
    {"resourceUsage", "(I)[J", resource_usage},
    {"globalResourceUsage", "()[J", global_resource_usage},
    {"createWithHandlers", "(ILio/jsbay/LogHandler;Lio/jsbay/EventHandler;)Z",
     create_with_handlers},
    {"destroy", "(I)V", destroy},
    {"setEventHandler", "(ILio/jsbay/EventHandler;)Z", set_event_handler},
    {"getMemoryUsage", "(I)[J", get_memory_usage},
    {"runGc", "(I)Z", run_gc},
    {"requestInterrupt", "(I)Z", ri},
    {"clearInterrupt", "(I)Z", ci},
    {"timeLimit", "(IJ)Z", limit},
    {"executionBudget", "(IJ)Z", execution_budget},
    {"memoryLimit", "(IJ)Z", mem},
    {"attachLoop", "(I)J", attach_loop},
    {"detachLoop", "(IJ)I", detach_loop},
    {"loopStatus", "(I)I", loop_status},
    {"runLoop", "(I)I", run_loop},
    {"stopLoop", "(I)Z", stop_loop},
    {"suspendLoop", "(I)Z", suspend_loop},
    {"resumeLoop", "(I)Z", resume_loop},
    {"isSuspended", "(I)Z", is_suspended},
    {"setAdmissionClass", "(II)Z", set_admission_class},
    {"getAdmissionClass", "(I)I", get_admission_class},
    {"listEngines", "()[I", engine_list},
    {"snapshotEngine", "(I)[J", engine_snapshot},
    {"cancel", "(IJ)Z", cancel_generation},
    {"postScript", "(IJ[BLjava/lang/String;Lio/jsbay/SubmissionCallback;)Z", post_script},
    {"postFence", "(IJZLio/jsbay/SubmissionCallback;)Z", post_fence},
    {"beginShutdown", "(IJJ)Z", begin_shutdown},
    {"shutdownStatus", "(IJ)[J", shutdown_status},
    {"runLoopTask", "(JJ)V", run_loop_task},
    {"evaluate", "(I[BLjava/lang/String;Ljava/lang/String;Ljava/lang/String;)[J", eval},
    {"retain", "(J)[J", retain},
    {"release", "(Lio/jsbay/Engine;J)V", release},
    {"type", "(Lio/jsbay/Engine;IJ)I", type},
    {"number", "(Lio/jsbay/Engine;IJ)D", number},
    {"bool", "(Lio/jsbay/Engine;IJ)Z", boolean},
    {"toUtf8", "(Lio/jsbay/Engine;IJ)Ljava/lang/String;", to_utf8},
    {"toJson", "(Lio/jsbay/Engine;IJ)Ljava/lang/String;", to_json},
    {"get", "(IJLjava/lang/String;)[J", get},
    {"set", "(Lio/jsbay/Engine;IJLjava/lang/String;J)V", set},
    {"call", "(IJJ[J)[J", call},
    {"construct", "(IJ[J)[J", construct},
    {"has", "(IJLjava/lang/String;)[J", has},
    {"delete", "(IJLjava/lang/String;)[J", delete_property},
    {"keys", "(IJ)[J", keys},
    {"instanceOf", "(IJJ)[J", instance_of},
    {"undefined", "(I)[J", undefined},
    {"global", "(I)[J", global},
    {"nullValue", "(I)[J", null_value},
    {"bind", "(ILjava/lang/String;Lio/jsbay/Callback;)[J", bind},
    {"bindLocal", "(ILjava/lang/String;Lio/jsbay/LocalCallback;)[J", bind_local},
    {"newBool", "(IZ)[J", new_bool},
    {"newNumber", "(ID)[J", new_number},
    {"newString", "(ILjava/lang/String;)[J", new_string},
    {"newJson", "(ILjava/lang/String;)[J", new_json},
    {"newError", "(ILjava/lang/String;)[J", new_error},
    {"newObject", "(I)[J", new_object},
    {"newArray", "(I)[J", new_array},
    {"newArrayBuffer", "(I[B)[J", new_array_buffer},
    {"copyBuffer", "(Lio/jsbay/Engine;IJ)[B", copy_buffer},
    {"withTurn", "(ILio/jsbay/Engine;Lio/jsbay/TurnCallback;)Ljava/lang/Object;", with_turn},
    {"keyCreate", "(Lio/jsbay/Engine;ILjava/lang/String;)J", key_create},
    {"keyRelease", "(J)V", key_release},
    {"scopeMark", "(Lio/jsbay/Engine;J)J", scope_mark},
    {"scopeRewind", "(Lio/jsbay/Engine;JJ)V", scope_rewind},
    {"localImport", "(Lio/jsbay/Engine;JJ)J", local_import},
    {"localRetain", "(JJ)[J", local_retain},
    {"localGlobal", "(Lio/jsbay/Engine;J)J", local_global},
    {"localEvaluate", "(Lio/jsbay/Engine;J[BLjava/lang/String;)J", local_evaluate},
    {"localEvaluateStr", "(Lio/jsbay/Engine;JLjava/lang/String;Ljava/lang/String;)J",
     local_evaluate_str},
    {"localNewObject", "(Lio/jsbay/Engine;J)J", local_new_object},
    {"localNewArray", "(Lio/jsbay/Engine;J)J", local_new_array},
    {"localNewString", "(Lio/jsbay/Engine;JLjava/lang/String;)J", local_new_string},
    {"localNewJson", "(Lio/jsbay/Engine;JLjava/lang/String;)J", local_new_json},
    {"localNewError", "(Lio/jsbay/Engine;JLjava/lang/String;)J", local_new_error},
    {"localNewArrayBuffer", "(Lio/jsbay/Engine;J[B)J", local_new_array_buffer},
    {"localType", "(Lio/jsbay/Engine;JJ)I", local_type},
    {"localToBool", "(Lio/jsbay/Engine;JJ)Z", local_to_bool},
    {"localToNumber", "(Lio/jsbay/Engine;JJ)D", local_to_number},
    {"localToUtf8", "(Lio/jsbay/Engine;JJ)Ljava/lang/String;", local_to_utf8},
    {"localToJson", "(Lio/jsbay/Engine;JJ)Ljava/lang/String;", local_to_json},
    {"localCopyBuffer", "(Lio/jsbay/Engine;JJ)[B", local_copy_buffer},
    {"localGet", "(Lio/jsbay/Engine;JJLjava/lang/String;)J", local_get},
    {"localSet", "(Lio/jsbay/Engine;JJLjava/lang/String;J)V", local_set},
    {"localGetKey", "(Lio/jsbay/Engine;JJJ)J", local_get_key},
    {"localSetKey", "(Lio/jsbay/Engine;JJJJ)V", local_set_key},
    {"localHasKey", "(Lio/jsbay/Engine;JJJ)Z", local_has_key},
    {"localDeleteKey", "(Lio/jsbay/Engine;JJJ)Z", local_delete_key},
    {"localHas", "(Lio/jsbay/Engine;JJLjava/lang/String;)Z", local_has},
    {"localDelete", "(Lio/jsbay/Engine;JJLjava/lang/String;)Z", local_delete},
    {"localKeys", "(Lio/jsbay/Engine;JJ)J", local_keys},
    {"localInstanceOf", "(Lio/jsbay/Engine;JJJ)Z", local_instance_of},
    {"localGetIndex", "(Lio/jsbay/Engine;JJI)J", local_get_index},
    {"localSetIndex", "(Lio/jsbay/Engine;JJIJ)V", local_set_index},
    {"localCall0", "(Lio/jsbay/Engine;JJJ)J", local_call_0},
    {"localCall1", "(Lio/jsbay/Engine;JJJJ)J", local_call_1},
    {"localCall2", "(Lio/jsbay/Engine;JJJJJ)J", local_call_2},
    {"localCall", "(Lio/jsbay/Engine;JJJ[J)J", local_call},
    {"localExecBatch", "(Lio/jsbay/Engine;J[JI[JI)I", local_exec_batch},
    {"localCallWithDefaultThis", "(Lio/jsbay/Engine;JJ[J)J", local_call_with_default_this},
    {"localRecordCallNumber", "(Lio/jsbay/Engine;JJJ[J[DZ)D", local_record_call_number},
    {"localCallManyNumber", "(Lio/jsbay/Engine;JJJ[DIZ)D", local_call_many_number},
    {"planPrepare", "(Lio/jsbay/Engine;I[JII)J", plan_prepare},
    {"planDestroy", "(J)V", plan_destroy},
    {"localExecPlanNumber", "(Lio/jsbay/Engine;JJ[J[D)D", local_exec_plan_number},
    {"localExecPlanManyNumber", "(Lio/jsbay/Engine;JJ[J[DII)D", local_exec_plan_many_number},
    {"localExecPlanManyBuffer", "(Lio/jsbay/Engine;JJ[JLjava/nio/ByteBuffer;III)D",
     local_exec_plan_many_buffer},
    {"localConstruct", "(Lio/jsbay/Engine;JJ[J)J", local_construct},
    {"startInspector", "(IS)I", inspector_start},
    {"stopInspector", "(I)V", inspector_stop},
    {"bindSync", "(ILjava/lang/String;Lio/jsbay/SyncStarter;J)[J", bind_sync},
    {"syncComplete", "(JII[B)I", sync_complete},
};
JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *x) {
    (void)x;
    JNIEnv *e = NULL;
    if ((*vm)->GetEnv(vm, (void **)&e, JNI_VERSION_1_6) != JNI_OK)
        return JNI_ERR;
    jclass c = (*e)->FindClass(e, "io/jsbay/Native");
    if (!c)
        return JNI_ERR;
    jint r = (*e)->RegisterNatives(e, c, methods, sizeof(methods) / sizeof(*methods));
    (*e)->DeleteLocalRef(e, c);
    if (r != 0)
        return JNI_ERR;
    g_jvm = vm;
    g_string_cls = cache_global_class(e, "java/lang/String");
    if (g_string_cls) {
        g_string_get_bytes_mid =
            (*e)->GetMethodID(e, g_string_cls, "getBytes", "(Ljava/lang/String;)[B");
        g_string_ctor_mid = (*e)->GetMethodID(e, g_string_cls, "<init>", "([BLjava/lang/String;)V");
    }
    jstring utf8_local = (*e)->NewStringUTF(e, "UTF-8");
    if (utf8_local) {
        g_utf8_str = (jstring)(*e)->NewGlobalRef(e, utf8_local);
        (*e)->DeleteLocalRef(e, utf8_local);
    }
    g_engine_cls = cache_global_class(e, "io/jsbay/Engine");
    if (g_engine_cls) {
        g_engine_current_mid =
            (*e)->GetStaticMethodID(e, g_engine_cls, "currentForNative", "()Lio/jsbay/Engine;");
        g_engine_raise_mid =
            (*e)->GetStaticMethodID(e, g_engine_cls, "raiseForNative", "(Lio/jsbay/Engine;IJ)V");
        g_engine_dispatch_local_mid =
            (*e)->GetStaticMethodID(e, g_engine_cls, "dispatchLocalForNative",
                                    "(Lio/jsbay/Engine;Lio/jsbay/LocalCallback;JJ[J)J");
        if ((*e)->ExceptionCheck(e)) {
            (*e)->ExceptionClear(e);
            g_engine_dispatch_local_mid = NULL;
        }
    }
    g_turn_scope_cls = cache_global_class(e, "io/jsbay/TurnScope");
    if (g_turn_scope_cls) {
        g_turn_scope_init_mid =
            (*e)->GetMethodID(e, g_turn_scope_cls, "<init>", "(Lio/jsbay/Engine;J)V");
        g_turn_scope_inv_mid = (*e)->GetMethodID(e, g_turn_scope_cls, "invalidateForNative", "()V");
        g_turn_scope_active_fid = (*e)->GetFieldID(e, g_turn_scope_cls, "active", "Z");
        if ((*e)->ExceptionCheck(e)) {
            (*e)->ExceptionClear(e);
            g_turn_scope_active_fid = NULL;
        }
    }
    g_turn_callback_cls = cache_global_class(e, "io/jsbay/TurnCallback");
    if (g_turn_callback_cls) {
        g_turn_callback_run_mid = (*e)->GetMethodID(e, g_turn_callback_cls, "run",
                                                    "(Lio/jsbay/TurnScope;)Ljava/lang/Object;");
        if ((*e)->ExceptionCheck(e)) {
            (*e)->ExceptionClear(e);
            g_turn_callback_run_mid = NULL;
        }
    }
    g_exc_cls = cache_global_class(e, "io/jsbay/JsBayException");
    if (g_exc_cls)
        g_exc_get_value_mid = (*e)->GetMethodID(e, g_exc_cls, "getValue", "()Lio/jsbay/Value;");
    jlongArray empty_local = (*e)->NewLongArray(e, 0);
    if (empty_local) {
        g_empty_long_array = (jlongArray)(*e)->NewGlobalRef(e, empty_local);
        (*e)->DeleteLocalRef(e, empty_local);
    }
    if ((*e)->ExceptionCheck(e))
        (*e)->ExceptionClear(e);
    return JNI_VERSION_1_6;
}
JNIEXPORT void JNICALL JNI_OnUnload(JavaVM *vm, void *x) {
    (void)x;
    JNIEnv *e = NULL;
    if ((*vm)->GetEnv(vm, (void **)&e, JNI_VERSION_1_6) != JNI_OK)
        return;
    if (g_string_cls)
        (*e)->DeleteGlobalRef(e, g_string_cls);
    if (g_utf8_str)
        (*e)->DeleteGlobalRef(e, g_utf8_str);
    if (g_engine_cls)
        (*e)->DeleteGlobalRef(e, g_engine_cls);
    if (g_turn_scope_cls)
        (*e)->DeleteGlobalRef(e, g_turn_scope_cls);
    if (g_turn_callback_cls)
        (*e)->DeleteGlobalRef(e, g_turn_callback_cls);
    if (g_exc_cls)
        (*e)->DeleteGlobalRef(e, g_exc_cls);
    if (g_empty_long_array)
        (*e)->DeleteGlobalRef(e, g_empty_long_array);
    g_jvm = NULL;
    g_string_cls = NULL;
    g_utf8_str = NULL;
    g_engine_cls = NULL;
    g_engine_dispatch_local_mid = NULL;
    g_turn_scope_cls = NULL;
    g_turn_scope_active_fid = NULL;
    g_turn_callback_cls = NULL;
    g_turn_callback_run_mid = NULL;
    g_exc_cls = NULL;
    g_empty_long_array = NULL;
}
