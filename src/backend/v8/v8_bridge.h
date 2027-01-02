#ifndef JSBAY_V8_BRIDGE_H
#define JSBAY_V8_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct JsbayV8Runtime JsbayV8Runtime;
typedef struct JsbayV8Context JsbayV8Context;
typedef struct JsbayV8Inspector JsbayV8Inspector;
typedef void *V8Value;

typedef struct V8EvalResult {
    char *result;
    size_t result_len;
    char *err;
    size_t err_len;
} V8EvalResult;

typedef struct V8ValueResult {
    V8Value value;
    char *err;
} V8ValueResult;

typedef struct V8OpResult {
    V8Value value;
    V8Value exception;
} V8OpResult;

typedef struct V8BoolOpResult {
    bool value;
    V8Value exception;
} V8BoolOpResult;

/* ---- Runtime / Context lifecycle ---- */
JsbayV8Runtime *v8_runtime_new(uint64_t max_heap_bytes);
int v8_runtime_init_config_failed(void);
void v8_runtime_free(JsbayV8Runtime *rt);
void v8_runtime_gc(JsbayV8Runtime *rt);
void v8_runtime_terminate(JsbayV8Runtime *rt);
void v8_runtime_cancel_terminate(JsbayV8Runtime *rt);
typedef void (*V8SampleCb)(int32_t instance_id);
bool v8_runtime_watch_deadline(JsbayV8Runtime *rt, uint64_t timeout_ms);
void v8_runtime_set_sample_watch(JsbayV8Runtime *rt, bool active, int32_t instance_id, V8SampleCb cb);
uint64_t v8_runtime_allocated_bytes(JsbayV8Runtime *rt);
uint64_t v8_runtime_heap_size(JsbayV8Runtime *rt);
void v8_runtime_memory_usage(JsbayV8Runtime *rt, uint64_t *out_allocated_bytes, uint64_t *out_heap_size, uint64_t *out_malloc_bytes);
uint32_t v8_cached_data_version_tag(void);

JsbayV8Context *v8_context_new(JsbayV8Runtime *rt);
void v8_context_free(JsbayV8Context *ctx);
void v8_context_suspend_owner(JsbayV8Context *ctx);
void v8_context_resume_owner(JsbayV8Context *ctx);
void v8_context_set_opaque(JsbayV8Context *ctx, void *opaque);
void *v8_context_get_opaque(JsbayV8Context *ctx);

/* ---- Native CDP inspector ---- */
typedef bool (*V8InspectorEmitFn)(uint64_t session_id, const char *json, size_t len, uint64_t delivery_token, void *user_data);
typedef void (*V8InspectorCloseFn)(uint64_t session_id, void *user_data);
typedef void (*V8InspectorTaskFn)(void *data);
typedef bool (*V8InspectorEnqueueFn)(V8InspectorTaskFn run, V8InspectorTaskFn cancel, void *task_data, void *user_data);

typedef struct V8InspectorMessageInfo {
    int64_t id;
    uint32_t flags;
    const char *method;
    size_t method_len;
    const char *script_id;
    size_t script_id_len;
    const char *expression;
    size_t expression_len;
} V8InspectorMessageInfo;

typedef void (*V8InspectorInfoSink)(void *target, const V8InspectorMessageInfo *info);
typedef bool (*V8InspectorParseFn)(const char *json, size_t len, V8InspectorInfoSink sink, void *target);

JsbayV8Inspector *v8_inspector_start(
    JsbayV8Context *ctx,
    int32_t instance_id,
    V8InspectorEmitFn emit,
    V8InspectorCloseFn close,
    V8InspectorEnqueueFn enqueue,
    void *user_data,
    V8InspectorParseFn parse,
    size_t max_message_bytes,
    size_t max_backlog_bytes);
bool v8_inspector_session_open(JsbayV8Inspector *inspector, uint64_t session_id);
bool v8_inspector_message(JsbayV8Inspector *inspector, uint64_t session_id, const char *json, size_t len);
void v8_inspector_session_close(JsbayV8Inspector *inspector, uint64_t session_id);
void v8_inspector_delivery_complete(JsbayV8Inspector *inspector, uint64_t session_id, uint64_t delivery_token);
void v8_inspector_set_delivery_observer(JsbayV8Inspector *inspector, bool observed);
void v8_inspector_close_sessions(JsbayV8Inspector *inspector);
void v8_inspector_stop(JsbayV8Inspector *inspector);
void v8_inspector_console(JsbayV8Context *ctx, const V8Value *args, size_t argc, int level);

/* ---- Evaluation ---- */
V8EvalResult v8_eval(JsbayV8Context *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len);
V8EvalResult v8_eval_discarding_result(JsbayV8Context *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len);
void v8_eval_result_free(V8EvalResult r);
V8ValueResult v8_eval_value(JsbayV8Context *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len);
void v8_value_result_free_err(V8ValueResult r);

/* ---- Value lifecycle & primitives ---- */
V8Value v8_undefined(void);
V8Value v8_null(void);
V8Value v8_new_bool(JsbayV8Context *ctx, bool v);
V8Value v8_new_int32(JsbayV8Context *ctx, int32_t v);
V8Value v8_new_float64(JsbayV8Context *ctx, double v);
V8Value v8_new_string(JsbayV8Context *ctx, const char *utf8, size_t len);
V8Value v8_new_string_utf16(JsbayV8Context *ctx, const uint16_t *utf16, size_t len);
V8Value v8_new_object(JsbayV8Context *ctx);
V8Value v8_new_array(JsbayV8Context *ctx, uint32_t len);
V8Value v8_dup(JsbayV8Context *ctx, V8Value v);
void v8_free_value(JsbayV8Context *ctx, V8Value v);

bool v8_is_undefined(V8Value v);
bool v8_is_null(V8Value v);
bool v8_is_bool(V8Value v);
bool v8_is_number(V8Value v);
bool v8_is_string(V8Value v);
bool v8_is_symbol(V8Value v);
bool v8_is_object(V8Value v);
bool v8_is_array(JsbayV8Context *ctx, V8Value v);
bool v8_is_function(JsbayV8Context *ctx, V8Value v);
bool v8_is_constructor(JsbayV8Context *ctx, V8Value v);

bool v8_to_bool(JsbayV8Context *ctx, V8Value v);
bool v8_to_int32(JsbayV8Context *ctx, V8Value v, int32_t *out);
bool v8_to_float64(JsbayV8Context *ctx, V8Value v, double *out);
char *v8_value_to_utf8(JsbayV8Context *ctx, V8Value v);
char *v8_value_to_utf8_n(JsbayV8Context *ctx, V8Value v, size_t *out_len);
uint16_t *v8_value_to_utf16_n(JsbayV8Context *ctx, V8Value v, size_t *out_len);
char *v8_json_stringify(JsbayV8Context *ctx, V8Value v);
V8Value v8_json_parse(JsbayV8Context *ctx, const char *utf8, size_t len);

/* ---- Object & property access ---- */
V8Value v8_get_global(JsbayV8Context *ctx);
V8Value v8_get_property(JsbayV8Context *ctx, V8Value obj, const char *key);
bool v8_set_property(JsbayV8Context *ctx, V8Value obj, const char *key, V8Value val);
bool v8_has_property(JsbayV8Context *ctx, V8Value obj, const char *key);
V8Value v8_call(JsbayV8Context *ctx, V8Value fn, V8Value this_val, const V8Value *args, size_t argc, char **out_err);
void v8_process_pending_jobs(JsbayV8Context *ctx);

V8Value v8_get_index(JsbayV8Context *ctx, V8Value obj, uint32_t index);
bool v8_get_length(JsbayV8Context *ctx, V8Value obj, uint32_t *out_len);
bool v8_set_index(JsbayV8Context *ctx, V8Value obj, uint32_t index, V8Value val);
bool v8_set_length(JsbayV8Context *ctx, V8Value obj, uint32_t length);
bool v8_define_data_property(JsbayV8Context *ctx, V8Value obj, const char *key, V8Value val, bool writable);
bool v8_strict_equal(JsbayV8Context *ctx, V8Value a, V8Value b);
bool v8_same_value(JsbayV8Context *ctx, V8Value a, V8Value b);
V8Value v8_new_symbol(JsbayV8Context *ctx, const char *desc, size_t desc_len);
V8Value v8_symbol_for(JsbayV8Context *ctx, const char *key, size_t key_len);

/* ---- Date / BigInt / Map / Set ---- */
bool v8_is_date(JsbayV8Context *ctx, V8Value v);
bool v8_date_to_ms(JsbayV8Context *ctx, V8Value v, int64_t *out);
V8Value v8_new_date(JsbayV8Context *ctx, int64_t ms);

bool v8_is_bigint(V8Value v);
V8Value v8_new_bigint_i64(JsbayV8Context *ctx, int64_t v);
V8Value v8_new_bigint_u64(JsbayV8Context *ctx, uint64_t v);
bool v8_bigint_to_i64_ctx(JsbayV8Context *ctx, V8Value v, int64_t *out);
bool v8_bigint_to_u64_ctx(JsbayV8Context *ctx, V8Value v, uint64_t *out);

bool v8_is_map(JsbayV8Context *ctx, V8Value v);
bool v8_is_set(JsbayV8Context *ctx, V8Value v);
V8Value v8_new_map(JsbayV8Context *ctx);
V8Value v8_new_set(JsbayV8Context *ctx);
bool v8_map_set(JsbayV8Context *ctx, V8Value map, V8Value key, V8Value val);
bool v8_set_add(JsbayV8Context *ctx, V8Value set, V8Value val);
size_t v8_map_size(JsbayV8Context *ctx, V8Value map);
size_t v8_set_size(JsbayV8Context *ctx, V8Value set);
char *v8_map_to_json(JsbayV8Context *ctx, V8Value map);
char *v8_set_to_json(JsbayV8Context *ctx, V8Value set);
V8Value v8_new_map_from_json(JsbayV8Context *ctx, const char *json, size_t len);
V8Value v8_new_set_from_json(JsbayV8Context *ctx, const char *json, size_t len);

typedef bool (*V8MapForEachFn)(JsbayV8Context *ctx, void *cb_ctx, V8Value key, V8Value val);
typedef bool (*V8SetForEachFn)(JsbayV8Context *ctx, void *cb_ctx, V8Value val);
bool v8_map_foreach(JsbayV8Context *ctx, V8Value map, void *cb_ctx, V8MapForEachFn cb);
bool v8_set_foreach(JsbayV8Context *ctx, V8Value set, void *cb_ctx, V8SetForEachFn cb);

/* ---- ArrayBuffer / TypedArray / DataView ---- */
bool v8_is_array_buffer(JsbayV8Context *ctx, V8Value v);
bool v8_is_typed_array(JsbayV8Context *ctx, V8Value v);
bool v8_is_data_view(JsbayV8Context *ctx, V8Value v);
V8Value v8_new_array_buffer_copy(JsbayV8Context *ctx, const uint8_t *bytes, size_t len);
typedef void (*V8BufferDeleter)(void *user_data);
V8Value v8_new_array_buffer_no_copy(JsbayV8Context *ctx, uint8_t *bytes, size_t len, V8BufferDeleter deleter, void *user_data);
uint8_t *v8_array_buffer_data(JsbayV8Context *ctx, V8Value ab, size_t *out_len);
V8Value v8_new_typed_array(JsbayV8Context *ctx, V8Value ab, int kind, size_t byte_offset, size_t length);
uint8_t *v8_typed_array_data(JsbayV8Context *ctx, V8Value ta, size_t *byte_offset, size_t *byte_length, int *kind);
V8Value v8_new_data_view(JsbayV8Context *ctx, V8Value ab, size_t byte_offset, size_t byte_length);
uint8_t *v8_data_view_data(JsbayV8Context *ctx, V8Value dv, size_t *byte_offset, size_t *byte_length, size_t *buffer_byte_length);

/* ---- Native function & throw ---- */
typedef V8Value (*V8NativeFn)(JsbayV8Context *ctx, V8Value this_val, const V8Value *args, size_t argc, void *user_data);
typedef int (*V8F64HostFn)(void *user_data, size_t argc, const double *args, double *out_value);
typedef const char *(*V8AbortMsgFn)(void *abort_ctx);
typedef bool (*V8AbortBoolFn)(void *abort_ctx);
typedef int (*V8TurnCallbackFn)(void *user_data);
typedef void (*V8NativeDataFree)(JsbayV8Context *ctx, void *user_data);

typedef struct {
    uint64_t payload;
    uint8_t status;
    uint8_t kind;
    uint8_t type_kind;
    uint8_t reserved;
    uint32_t reserved2;
} V8LocalValueC;

typedef V8LocalValueC (*V8LocalHostFn)(JsbayV8Context *ctx, const V8LocalValueC *this_val, const V8LocalValueC *args, size_t argc, void *user_data);

V8Value v8_make_function(JsbayV8Context *ctx, const char *name, V8NativeFn fn, void *user_data);
V8Value v8_make_function_ex(JsbayV8Context *ctx, const char *name, V8NativeFn fn, void *user_data, V8NativeDataFree free_ud);
V8Value v8_make_f64_function_ex(JsbayV8Context *ctx, const char *name, V8F64HostFn f64_fn, V8AbortMsgFn abort_fn, void *abort_ctx, void *user_data, V8NativeDataFree free_ud);
V8Value v8_make_local_function_ex(JsbayV8Context *ctx, const char *name, V8LocalHostFn local_fn, void *user_data, V8NativeDataFree free_ud);
void v8_throw(JsbayV8Context *ctx, const char *message);
bool v8_take_throw_value(JsbayV8Context *ctx, V8Value exception);
void v8_throw_static(JsbayV8Context *ctx, const char *message);

/* ---- Turn, LocalScope keys, and fast UTF-8 / f64 ops ---- */
int v8_turn_run(JsbayV8Context *ctx, V8TurnCallbackFn cb, void *user_data);
V8Value v8_new_ascii_string(JsbayV8Context *ctx, const char *ascii, size_t len);
int v8_string_copy_utf8_into(JsbayV8Context *ctx, V8Value v, uint8_t *dst, size_t capacity, size_t *out_len);

void *v8_key_create(JsbayV8Context *ctx, const char *utf8, size_t len);
void v8_key_free(JsbayV8Context *ctx, void *key);
V8OpResult v8_get_key_result(JsbayV8Context *ctx, V8Value obj, void *key);
V8OpResult v8_set_key_result(JsbayV8Context *ctx, V8Value obj, void *key, V8Value val);
V8BoolOpResult v8_has_key_result(JsbayV8Context *ctx, V8Value obj, void *key);
V8BoolOpResult v8_delete_key_result(JsbayV8Context *ctx, V8Value obj, void *key);
V8OpResult v8_get_index_result(JsbayV8Context *ctx, V8Value obj, uint32_t index);
V8OpResult v8_set_index_result(JsbayV8Context *ctx, V8Value obj, uint32_t index, V8Value val);

V8LocalValueC v8_get_key_local(JsbayV8Context *ctx, V8LocalValueC obj, void *key);
V8LocalValueC v8_set_key_local(JsbayV8Context *ctx, V8LocalValueC obj, void *key, V8LocalValueC val);
V8BoolOpResult v8_has_key_local(JsbayV8Context *ctx, V8LocalValueC obj, void *key);
V8LocalValueC v8_get_index_local(JsbayV8Context *ctx, V8LocalValueC obj, uint32_t index);
V8LocalValueC v8_set_index_local(JsbayV8Context *ctx, V8LocalValueC obj, uint32_t index, V8LocalValueC val);
V8LocalValueC v8_call_local(JsbayV8Context *ctx, V8Value fn, V8LocalValueC this_val, const V8LocalValueC *args, size_t argc);
V8LocalValueC v8_construct_local(JsbayV8Context *ctx, V8Value ctor, const V8LocalValueC *args, size_t argc);

typedef struct {
    int status;
    double value;
    V8Value exception;
} V8F64CallResult;

V8F64CallResult v8_call_f64_result(JsbayV8Context *ctx, V8Value fn, V8Value this_val, const double *args_f64, size_t argc, bool extract_result);
V8F64CallResult v8_record_call_f64_result(JsbayV8Context *ctx, V8Value fn, V8Value this_val, void *const *keys, const double *values_f64, size_t field_count, V8AbortBoolFn abort_fn, void *abort_ctx, bool extract_result);

/* ---- Atoms ---- */
typedef void *V8Atom;
V8Atom v8_atom_new(JsbayV8Context *ctx, const char *utf8, size_t len);
void v8_atom_free(V8Atom atom);
char *v8_atom_to_utf8_n(JsbayV8Context *ctx, V8Atom atom, size_t *out_len);
V8Value v8_get_property_atom(JsbayV8Context *ctx, V8Value obj, V8Atom atom);
bool v8_set_property_atom(JsbayV8Context *ctx, V8Value obj, V8Atom atom, V8Value val);
bool v8_has_property_atom(JsbayV8Context *ctx, V8Value obj, V8Atom atom);

/* ---- Errors & result ops ---- */
bool v8_is_error(JsbayV8Context *ctx, V8Value v);
V8Value v8_new_error(JsbayV8Context *ctx, int kind, const char *message, size_t message_len);

V8OpResult v8_get_property_result(JsbayV8Context *ctx, V8Value obj, const char *key);
V8OpResult v8_json_parse_result(JsbayV8Context *ctx, const char *utf8, size_t len);
V8OpResult v8_json_stringify_result(JsbayV8Context *ctx, V8Value v);
V8OpResult v8_value_to_string_result(JsbayV8Context *ctx, V8Value v);
V8OpResult v8_set_property_result(JsbayV8Context *ctx, V8Value obj, const char *key, V8Value val);
V8OpResult v8_call_result(JsbayV8Context *ctx, V8Value fn, V8Value this_val, const V8Value *args, size_t argc);
V8OpResult v8_construct(JsbayV8Context *ctx, V8Value ctor, const V8Value *args, size_t argc);
V8BoolOpResult v8_has_in(JsbayV8Context *ctx, V8Value obj, const char *key);
V8BoolOpResult v8_delete_property(JsbayV8Context *ctx, V8Value obj, const char *key);
V8OpResult v8_own_keys(JsbayV8Context *ctx, V8Value obj);
V8BoolOpResult v8_instance_of(JsbayV8Context *ctx, V8Value value, V8Value ctor);

/* ---- Promise & identity ---- */
bool v8_promise_create(JsbayV8Context *ctx, V8Value *out_promise, V8Value *out_resolve, V8Value *out_reject);
bool v8_is_promise(JsbayV8Context *ctx, V8Value v);
int v8_promise_state(JsbayV8Context *ctx, V8Value v);
V8Value v8_promise_result(JsbayV8Context *ctx, V8Value v);
uint64_t v8_object_identity(JsbayV8Context *ctx, V8Value v);

typedef void (*V8RejectionTrackerFn)(int32_t instance_id, bool handled, const char *reason, size_t reason_len, void *ud);
bool v8_set_rejection_tracker(JsbayV8Context *ctx, int32_t instance_id, V8RejectionTrackerFn fn, void *ud);

/* ---- External, weak, host object, native handle ---- */
typedef void (*V8ExternalFinalizer)(void *ptr);
V8Value v8_new_external(JsbayV8Context *ctx, void *ptr, V8ExternalFinalizer fin);
void *v8_get_external(JsbayV8Context *ctx, V8Value v);
bool v8_is_external(JsbayV8Context *ctx, V8Value v);

typedef void (*V8WeakFinalizer)(void *user_data);
bool v8_weak_attach_finalizer(JsbayV8Context *ctx, V8Value target, void *user_data, V8WeakFinalizer cb);
void *v8_weak_ref_create(JsbayV8Context *ctx, V8Value target);
V8Value v8_weak_ref_get_live(JsbayV8Context *ctx, void *weak_ref);
void v8_weak_ref_release(JsbayV8Context *ctx, void *weak_ref);
V8Value v8_get_pristine_bind(JsbayV8Context *ctx);

typedef struct V8RootIdentity V8RootIdentity;
V8RootIdentity *v8_root_identity_create(JsbayV8Context *ctx, V8Value v);
V8Value v8_root_protect(JsbayV8Context *ctx, V8RootIdentity *id);
void v8_root_identity_free(JsbayV8Context *ctx, V8RootIdentity *id);

typedef struct V8HostValue {
    uint32_t tag;
    uint32_t reserved;
    double number;
    const char *ptr;
    size_t len;
} V8HostValue;

typedef const char *(*V8HostGetFn)(int32_t instance_id, void *user_data, const char *name, size_t name_len, V8HostValue *out);
typedef const char *(*V8HostSetFn)(int32_t instance_id, void *user_data, const char *name, size_t name_len, const V8HostValue *value);
typedef void (*V8HostNamesFn)(int32_t instance_id, void *user_data, const char ***out_names, const size_t **out_lens, size_t *out_count);
typedef void (*V8HostFinalizeFn)(void *user_data);

V8Value v8_host_object_create(JsbayV8Context *ctx, int32_t instance_id, void *user_data, V8HostGetFn get_fn, V8HostSetFn set_fn, V8HostNamesFn names_fn, V8HostFinalizeFn finalize_fn);

typedef void (*V8NhFinalize)(void *handle_data);
V8Value v8_native_handle_create(JsbayV8Context *ctx, void *handle_data, V8NativeFn call_fn, V8NhFinalize finalize);
void *v8_native_handle_get(JsbayV8Context *ctx, V8Value v);
bool v8_native_handle_is(JsbayV8Context *ctx, V8Value v);

/* ---- Code cache ---- */
typedef struct {
    uint8_t *bytes;
    size_t len;
    char *err;
} V8CompileResult;

V8CompileResult v8_compile_bytecode(JsbayV8Context *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len);
V8EvalResult v8_run_bytecode_ex(JsbayV8Context *ctx, const uint8_t *bytes, size_t len, int *out_decode_failed);
V8ValueResult v8_run_bytecode_value(JsbayV8Context *ctx, const uint8_t *bytes, size_t len, int *out_decode_failed);

/* ---- ES module loader ---- */
typedef char *(*V8ModResolveFn)(void *ud, const char *referrer, const char *specifier);
typedef bool (*V8ModLoadFn)(void *ud, const char *canonical_id, const char **out_src, size_t *out_len);
typedef void (*V8ModFreeResolvedFn)(void *ud, char *resolved);

void v8_install_module_loader(JsbayV8Context *ctx, void *user_data, V8ModResolveFn resolve, V8ModLoadFn load, V8ModFreeResolvedFn free_resolved);
void v8_uninstall_module_loader(JsbayV8Context *ctx);
V8EvalResult v8_eval_module(JsbayV8Context *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len);
V8EvalResult v8_import_module(JsbayV8Context *ctx, const char *specifier);

#ifdef __cplusplus
}

#include <v8.h>

v8::Isolate *v8_context_isolate(JsbayV8Context *c);
JsbayV8Runtime *v8_context_runtime(JsbayV8Context *c);
bool v8_runtime_is_terminate_requested(JsbayV8Runtime *rt);
v8::Local<v8::Context> v8_context_local(JsbayV8Context *c);
void v8_context_set_inspector(JsbayV8Context *c, JsbayV8Inspector *inspector);
JsbayV8Inspector *v8_context_get_inspector(JsbayV8Context *c);
void v8_inspector_wake_pause(JsbayV8Inspector *inspector);
void v8_context_set_console_forward(JsbayV8Context *c, void (*fn)(JsbayV8Inspector *, JsbayV8Context *, const V8Value *, size_t, int));
void v8_inspector_pump_platform(JsbayV8Context *c);
v8::Local<v8::Value> v8_value_to_local(JsbayV8Context *c, V8Value v);
v8::Local<v8::Object> v8_context_pristine_console(JsbayV8Context *c);
#endif

#endif
