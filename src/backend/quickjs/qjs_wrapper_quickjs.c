/* QuickJS compatibility wrappers for the shared Zig ABI. */
#include "quickjs.h"
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>

typedef void *JSReallocArrayBufferDataFunc(JSRuntime *rt, void *opaque, void *ptr, size_t size);
typedef void *JSReallocArrayBufferDataFunc2(JSRuntime *rt, void *opaque, void *ptr, size_t size);
struct QjsBufferFreeData {
    JSReallocArrayBufferDataFunc2 *func;
    void *opaque;
};
static void qjs_buffer_free(JSRuntime *rt, void *opaque, void *ptr) {
    struct QjsBufferFreeData *data = opaque;
    (void)data->func(rt, data->opaque, ptr, 0);
    js_free_rt(rt, data);
}
JSValue jsbay_qjs_JS_NewArrayBuffer(JSContext *ctx, uint8_t *buf, size_t len,
                               size_t max_len, JSReallocArrayBufferDataFunc2 *func,
                               void *opaque, int is_shared) {
    (void)max_len;
    if (!func) return JS_NewArrayBuffer(ctx, buf, len, NULL, NULL, is_shared);
    struct QjsBufferFreeData *data = js_malloc(ctx, sizeof(*data));
    if (!data) return JS_EXCEPTION;
    data->func = func;
    data->opaque = opaque;
    JSValue val = JS_NewArrayBuffer(ctx, buf, len, qjs_buffer_free, data, is_shared);
    if (JS_IsException(val)) js_free(ctx, data);
    return val;
}
int jsbay_qjs_JS_IsArrayObject(JSContext *ctx, JSValueConst val) {
    (void)ctx;
    return JS_GetClassID(val) == jsbay_qjs_class_id(JSBAY_QJS_CLASS_ARRAY);
}
int jsbay_qjs_JS_IsDataView(JSContext *ctx, JSValueConst val) {
    (void)ctx;
    return JS_GetClassID(val) == jsbay_qjs_class_id(JSBAY_QJS_CLASS_DATAVIEW);
}
int jsbay_qjs_JS_IsArrayBuffer(JSContext *ctx, JSValueConst val) {
    (void)ctx;
    return JS_GetClassID(val) == jsbay_qjs_class_id(JSBAY_QJS_CLASS_ARRAY_BUFFER);
}
int jsbay_qjs_JS_GetTypedArrayType(JSContext *ctx, JSValueConst val) {
    (void)ctx;
    JSClassID id = JS_GetClassID(val);
    JSClassID base = jsbay_qjs_class_id(JSBAY_QJS_CLASS_TYPED_ARRAY_BASE);
    if (base != 0 && id >= base && id < base + JSBAY_QJS_TYPED_ARRAY_COUNT) return (int)(id - base);
    return -1;
}
int jsbay_qjs_JS_IsDate(JSContext *ctx, JSValueConst val) {
    (void)ctx;
    return JS_GetClassID(val) == jsbay_qjs_class_id(JSBAY_QJS_CLASS_DATE);
}
int jsbay_qjs_JS_IsProxy(JSContext *ctx, JSValueConst val) {
    (void)ctx;
    return JS_GetClassID(val) == jsbay_qjs_class_id(JSBAY_QJS_CLASS_PROXY);
}
int jsbay_qjs_JS_ToBigUint64(JSContext *ctx, uint64_t *out, JSValueConst val) {
    int64_t signed_value = 0;
    int result = JS_ToBigInt64(ctx, &signed_value, val);
    if (result == 0) *out = (uint64_t)signed_value;
    return result;
}

JSClassID jsbay_qjs_JS_NewClassID(JSRuntime *rt, JSClassID *pclass_id) {
    (void)rt;
    return JS_NewClassID(pclass_id);
}
int jsbay_qjs_JS_IsPromise(JSContext *ctx, JSValueConst val) {
    return JS_PromiseState(ctx, val) != -1;
}
JSValue jsbay_qjs_JS_GetPropertyValue(JSContext *ctx, JSValueConst obj, JSValue key) {
    JSAtom atom = JS_ValueToAtom(ctx, key);
    JS_FreeValue(ctx, key);
    if (atom == JS_ATOM_NULL) return JS_EXCEPTION;
    JSValue result = JS_GetProperty(ctx, obj, atom);
    JS_FreeAtom(ctx, atom);
    return result;
}
int jsbay_qjs_JS_SetPropertyValue(JSContext *ctx, JSValueConst obj, JSValue key, JSValue val, int flags) {
    JSAtom atom = JS_ValueToAtom(ctx, key);
    JS_FreeValue(ctx, key);
    if (atom == JS_ATOM_NULL) { JS_FreeValue(ctx, val); return -1; }
    int result = JS_SetProperty(ctx, obj, atom, val);
    JS_FreeAtom(ctx, atom);
    if (result < 0 && (flags & JS_PROP_THROW)) return -1;
    return result;
}

static JSValue qjs_queue_microtask_job(JSContext *ctx, int argc, JSValueConst *argv) {
    (void)argc;
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue result = JS_Call(ctx, argv[0], global, 0, NULL);
    JS_FreeValue(ctx, global);
    return result;
}

static JSValue qjs_queue_microtask(JSContext *ctx, JSValueConst this_val,
                                   int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1 || !JS_IsFunction(ctx, argv[0]))
        return JS_ThrowTypeError(ctx, "queueMicrotask requires a function");
#if JSBAY_INSPECTOR
    JS_SetNextJobKind(ctx, "queueMicrotask");
#endif
    if (JS_EnqueueJob(ctx, qjs_queue_microtask_job, 1, argv) < 0)
        return JS_EXCEPTION;
    return JS_UNDEFINED;
}

int jsbay_qjs_JS_InstallQueueMicrotask(JSContext *ctx) {
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue function = JS_NewCFunction(ctx, qjs_queue_microtask, "queueMicrotask", 1);
    int result = JS_SetPropertyStr(ctx, global, "queueMicrotask", function);
    JS_FreeValue(ctx, global);
    return result;
}

typedef void JSRuntimeFinalizer(JSRuntime *, void *);
typedef struct QjsRuntimeFinalizerNode {
    JSRuntime *rt;
    JSRuntimeFinalizer *func;
    void *opaque;
    struct QjsRuntimeFinalizerNode *next;
} QjsRuntimeFinalizerNode;
static QjsRuntimeFinalizerNode *qjs_runtime_finalizers;
static QjsRuntimeFinalizerNode *qjs_runtime_finalizer_freelist;
static atomic_flag qjs_runtime_finalizers_lock = ATOMIC_FLAG_INIT;
static void qjs_finalizer_lock(void) {
    while (atomic_flag_test_and_set_explicit(&qjs_runtime_finalizers_lock, memory_order_acquire)) { }
}
static void qjs_finalizer_unlock(void) {
    atomic_flag_clear_explicit(&qjs_runtime_finalizers_lock, memory_order_release);
}
/* Thin overflow allocator: freelist covers reuse; cold path stays a return-wrapper. */
static QjsRuntimeFinalizerNode *qjs_alloc_finalizer_node(void) {
    return malloc(sizeof(QjsRuntimeFinalizerNode));
}
static QjsRuntimeFinalizerNode *qjs_take_finalizer_node(void) {
    qjs_finalizer_lock();
    QjsRuntimeFinalizerNode *node = qjs_runtime_finalizer_freelist;
    if (node) qjs_runtime_finalizer_freelist = node->next;
    qjs_finalizer_unlock();
    if (node) {
        node->next = NULL;
        return node;
    }
    return qjs_alloc_finalizer_node();
}
static void qjs_release_finalizer_node(QjsRuntimeFinalizerNode *node) {
    qjs_finalizer_lock();
    node->next = qjs_runtime_finalizer_freelist;
    qjs_runtime_finalizer_freelist = node;
    qjs_finalizer_unlock();
}
int JS_AddRuntimeFinalizer(JSRuntime *rt, JSRuntimeFinalizer *func, void *opaque) {
    QjsRuntimeFinalizerNode *node = qjs_take_finalizer_node();
    if (!node) return -1;
    node->rt = rt;
    node->func = func;
    node->opaque = opaque;
    qjs_finalizer_lock();
    node->next = qjs_runtime_finalizers;
    qjs_runtime_finalizers = node;
    qjs_finalizer_unlock();
    return 0;
}
void jsbay_qjs_JS_RunRuntimeFinalizers(JSRuntime *rt) {
    for (int pass = 0; pass < 1024; pass++) {
        QjsRuntimeFinalizerNode *owned = NULL;
        qjs_finalizer_lock();
        QjsRuntimeFinalizerNode **cursor = &qjs_runtime_finalizers;
        while (*cursor) {
            QjsRuntimeFinalizerNode *node = *cursor;
            if (node->rt == rt) {
                *cursor = node->next;
                node->next = owned;
                owned = node;
            } else {
                cursor = &node->next;
            }
        }
        qjs_finalizer_unlock();
        if (!owned) return;
        while (owned) {
            QjsRuntimeFinalizerNode *node = owned;
            owned = node->next;
            node->func(rt, node->opaque);
            qjs_release_finalizer_node(node);
        }
    }
    abort();
}

bool JS_IsSameValue(JSContext *ctx, JSValueConst a, JSValueConst b) { return JS_SameValue(ctx, a, b); }

/* Current callers request an empty native error, then replace its message. */
JSValue JS_NewTypeError(JSContext *ctx, const char *fmt, ...) { (void)fmt; return jsbay_qjs_new_native_error(ctx, JSBAY_QJS_ERROR_TYPE); }
JSValue JS_NewRangeError(JSContext *ctx, const char *fmt, ...) { (void)fmt; return jsbay_qjs_new_native_error(ctx, JSBAY_QJS_ERROR_RANGE); }
JSValue JS_NewReferenceError(JSContext *ctx, const char *fmt, ...) { (void)fmt; return jsbay_qjs_new_native_error(ctx, JSBAY_QJS_ERROR_REFERENCE); }
JSValue JS_NewSyntaxError(JSContext *ctx, const char *fmt, ...) { (void)fmt; return jsbay_qjs_new_native_error(ctx, JSBAY_QJS_ERROR_SYNTAX); }
JSValue JS_NewInternalError(JSContext *ctx, const char *fmt, ...) {
    (void)fmt;
    JSValue error = JS_NewError(ctx);
    if (JS_IsException(error)) return error;

    JSValue name = JS_NewString(ctx, "InternalError");
    if (JS_IsException(name)) {
        JS_FreeValue(ctx, error);
        return name;
    }
    if (JS_DefinePropertyValueStr(ctx, error, "name", name,
                                  JS_PROP_WRITABLE | JS_PROP_CONFIGURABLE) < 0) {
        JS_FreeValue(ctx, error);
        return JS_EXCEPTION;
    }
    return error;
}
