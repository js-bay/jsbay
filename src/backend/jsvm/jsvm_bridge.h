#ifndef JSBAY_JSVM_BRIDGE_H
#define JSBAY_JSVM_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct JsvmRuntime JsvmRuntime;
typedef struct JsvmContext JsvmContext;
typedef struct JsvmValSlot *JsvmValue;
typedef struct JsvmRootIdentity JsvmRootIdentity;

typedef struct {
    char *result;
    size_t result_len;
    char *err;
    size_t err_len;
} JsvmEvalResult;

typedef struct {
    JsvmValue value;
    JsvmValue exception;
    char *err;
    size_t err_len;
} JsvmValueResult;

typedef struct {
    JsvmValue value;
    JsvmValue exception;
} JsvmOpResult;

typedef struct {
    bool value;
    JsvmValue exception;
} JsvmBoolOpResult;

typedef JsvmValue (*JsvmNativeFn)(JsvmContext *ctx, JsvmValue this_val, const JsvmValue *args, size_t argc, void *user_data);
typedef void (*JsvmNativeDataFree)(JsvmContext *ctx, void *user_data);
typedef void (*JsvmBufferDeleter)(void *user_data);
typedef void (*JsvmFinalizeFn)(void *user_data);
typedef bool (*JsvmMapForEachFn)(JsvmContext *ctx, void *cb_ctx, JsvmValue key, JsvmValue val);
typedef bool (*JsvmSetForEachFn)(JsvmContext *ctx, void *cb_ctx, JsvmValue val);
typedef void (*JsvmRejectionTrackerFn)(int32_t instance_id, bool handled, const uint8_t *reason, size_t len, void *user_data);

JsvmRuntime *jsvm_runtime_new(uint64_t max_heap_bytes, int *out_init_failed);
void jsvm_runtime_free(JsvmRuntime *rt);
void jsvm_runtime_gc(JsvmRuntime *rt);
void jsvm_runtime_heap_stats(JsvmRuntime *rt, uint64_t *out_used, uint64_t *out_total);

JsvmContext *jsvm_context_new(JsvmRuntime *rt, int *out_oom);
void jsvm_context_free(JsvmContext *ctx);
void jsvm_context_set_opaque(JsvmContext *ctx, void *opaque_ptr);
void *jsvm_context_get_opaque(JsvmContext *ctx);
void jsvm_context_suspend_owner(JsvmContext *ctx);
void jsvm_context_resume_owner(JsvmContext *ctx);
bool jsvm_context_in_active_scope(JsvmContext *ctx);

void jsvm_free_bytes(void *ptr);

JsvmEvalResult jsvm_eval(JsvmContext *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len, bool stringify_result);
void jsvm_eval_result_free(JsvmEvalResult r);
JsvmValueResult jsvm_eval_value(JsvmContext *ctx, const char *src, size_t src_len, const char *filename, size_t filename_len);
void jsvm_value_result_free_err(JsvmValueResult r);

void jsvm_process_pending_jobs(JsvmContext *ctx);

JsvmValue jsvm_undefined(void);
JsvmValue jsvm_null(void);
JsvmValue jsvm_new_bool(JsvmContext *ctx, bool v);
JsvmValue jsvm_new_int32(JsvmContext *ctx, int32_t v);
JsvmValue jsvm_new_float64(JsvmContext *ctx, double v);
JsvmValue jsvm_new_string(JsvmContext *ctx, const char *utf8, size_t len);
JsvmValue jsvm_new_string_utf16(JsvmContext *ctx, const uint16_t *utf16, size_t len);
JsvmValue jsvm_new_object(JsvmContext *ctx);
JsvmValue jsvm_new_array(JsvmContext *ctx, uint32_t len);
JsvmValue jsvm_dup(JsvmContext *ctx, JsvmValue v);
void jsvm_free_value(JsvmContext *ctx, JsvmValue v);

bool jsvm_is_undefined(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_null(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_bool(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_number(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_string(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_symbol(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_object(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_array(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_function(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_constructor(JsvmContext *ctx, JsvmValue v);

bool jsvm_to_bool(JsvmContext *ctx, JsvmValue v);
bool jsvm_to_int32(JsvmContext *ctx, JsvmValue v, int32_t *out);
bool jsvm_to_float64(JsvmContext *ctx, JsvmValue v, double *out);
bool jsvm_to_float64_or_throw(JsvmContext *ctx, JsvmValue v, double *out);
char *jsvm_value_to_utf8_n(JsvmContext *ctx, JsvmValue v, size_t *out_len);
uint16_t *jsvm_value_to_utf16_n(JsvmContext *ctx, JsvmValue v, size_t *out_len);
char *jsvm_json_stringify(JsvmContext *ctx, JsvmValue v, size_t *out_len);
JsvmValue jsvm_json_parse(JsvmContext *ctx, const char *utf8, size_t len);

JsvmValue jsvm_get_global(JsvmContext *ctx);
JsvmValue jsvm_get_property(JsvmContext *ctx, JsvmValue obj, const char *key);
bool jsvm_set_property(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val);
bool jsvm_has_property(JsvmContext *ctx, JsvmValue obj, const char *key);

JsvmValue jsvm_get_index(JsvmContext *ctx, JsvmValue obj, uint32_t index);
bool jsvm_set_index(JsvmContext *ctx, JsvmValue obj, uint32_t index, JsvmValue val);
bool jsvm_get_length(JsvmContext *ctx, JsvmValue obj, uint32_t *out_len);
bool jsvm_set_length(JsvmContext *ctx, JsvmValue obj, uint32_t length);
bool jsvm_define_data_property(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val, bool writable);
bool jsvm_strict_equal(JsvmContext *ctx, JsvmValue a, JsvmValue b);
bool jsvm_same_value(JsvmContext *ctx, JsvmValue a, JsvmValue b);
JsvmValue jsvm_new_symbol(JsvmContext *ctx, const char *desc, size_t desc_len);
JsvmValue jsvm_symbol_for(JsvmContext *ctx, const char *key, size_t key_len);

JsvmValue jsvm_call(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, const JsvmValue *args, size_t argc, char **out_err, size_t *out_err_len);

bool jsvm_is_date(JsvmContext *ctx, JsvmValue v);
bool jsvm_date_to_ms(JsvmContext *ctx, JsvmValue v, int64_t *out);
JsvmValue jsvm_new_date(JsvmContext *ctx, int64_t ms);

bool jsvm_is_bigint(JsvmContext *ctx, JsvmValue v);
JsvmValue jsvm_new_bigint_i64(JsvmContext *ctx, int64_t v);
JsvmValue jsvm_new_bigint_u64(JsvmContext *ctx, uint64_t v);
bool jsvm_bigint_to_i64(JsvmContext *ctx, JsvmValue v, int64_t *out);
bool jsvm_bigint_to_u64(JsvmContext *ctx, JsvmValue v, uint64_t *out);

bool jsvm_is_map(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_set(JsvmContext *ctx, JsvmValue v);
JsvmValue jsvm_new_map(JsvmContext *ctx);
JsvmValue jsvm_new_set(JsvmContext *ctx);
bool jsvm_map_set(JsvmContext *ctx, JsvmValue map, JsvmValue key, JsvmValue val);
bool jsvm_set_add(JsvmContext *ctx, JsvmValue set, JsvmValue val);
size_t jsvm_map_size(JsvmContext *ctx, JsvmValue map);
size_t jsvm_set_size(JsvmContext *ctx, JsvmValue set);
char *jsvm_map_to_json(JsvmContext *ctx, JsvmValue map, size_t *out_len);
char *jsvm_set_to_json(JsvmContext *ctx, JsvmValue set, size_t *out_len);
JsvmValue jsvm_new_map_from_json(JsvmContext *ctx, const char *json, size_t len);
JsvmValue jsvm_new_set_from_json(JsvmContext *ctx, const char *json, size_t len);
bool jsvm_map_foreach(JsvmContext *ctx, JsvmValue map, void *cb_ctx, JsvmMapForEachFn cb);
bool jsvm_set_foreach(JsvmContext *ctx, JsvmValue set, void *cb_ctx, JsvmSetForEachFn cb);

bool jsvm_is_array_buffer(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_typed_array(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_data_view(JsvmContext *ctx, JsvmValue v);
JsvmValue jsvm_new_array_buffer_copy(JsvmContext *ctx, const uint8_t *bytes, size_t len);
JsvmValue jsvm_new_array_buffer_no_copy(JsvmContext *ctx, uint8_t *bytes, size_t len, JsvmBufferDeleter deleter, void *user_data);
uint8_t *jsvm_array_buffer_data(JsvmContext *ctx, JsvmValue ab, size_t *out_len);
JsvmValue jsvm_new_typed_array(JsvmContext *ctx, JsvmValue ab, int kind, size_t byte_offset, size_t length);
uint8_t *jsvm_typed_array_data(JsvmContext *ctx, JsvmValue ta, size_t *byte_offset, size_t *byte_length, int *kind);
JsvmValue jsvm_new_data_view(JsvmContext *ctx, JsvmValue ab, size_t byte_offset, size_t byte_length);
uint8_t *jsvm_data_view_data(JsvmContext *ctx, JsvmValue dv, size_t *byte_offset, size_t *byte_length, size_t *buffer_byte_length);
uint64_t jsvm_object_identity(JsvmContext *ctx, JsvmValue v);

typedef int (*JsvmF64HostFn)(void *user_data, size_t argc, const double *args, double *out_value);
typedef const char *(*JsvmAbortMsgFn)(void *abort_ctx);
typedef bool (*JsvmAbortBoolFn)(void *abort_ctx);
typedef int (*JsvmTurnCallbackFn)(void *user_data);

typedef struct {
    int status;
    double value;
    JsvmValue exception;
} JsvmF64CallResult;

typedef struct {
    uint64_t payload;
    uint8_t status;
    uint8_t kind;
    uint8_t type_kind;
    uint8_t reserved;
    uint32_t reserved2;
} JsvmLocalValueC;

typedef JsvmLocalValueC (*JsvmLocalHostFn)(JsvmContext *ctx, const JsvmLocalValueC *this_val, const JsvmLocalValueC *args, size_t argc, void *user_data);

JsvmValue jsvm_make_function_ex(JsvmContext *ctx, const char *name, JsvmNativeFn fn_ptr, void *user_data, JsvmNativeDataFree free_ud);
JsvmValue jsvm_make_f64_function_ex(JsvmContext *ctx, const char *name, JsvmF64HostFn f64_fn, JsvmAbortMsgFn abort_fn, void *abort_ctx, void *user_data, JsvmNativeDataFree free_ud);
JsvmValue jsvm_make_local_function_ex(JsvmContext *ctx, const char *name, JsvmLocalHostFn local_fn, void *user_data, JsvmNativeDataFree free_ud);
void jsvm_throw(JsvmContext *ctx, const char *message);
bool jsvm_take_throw_value(JsvmContext *ctx, JsvmValue exception);
void jsvm_throw_static(JsvmContext *ctx, const char *message);

int jsvm_turn_run(JsvmContext *ctx, JsvmTurnCallbackFn cb, void *user_data);
JsvmValue jsvm_new_ascii_string(JsvmContext *ctx, const char *ascii, size_t len);
int jsvm_string_copy_utf8_into(JsvmContext *ctx, JsvmValue v, uint8_t *dst, size_t capacity, size_t *out_len);

void *jsvm_key_create(JsvmContext *ctx, const char *utf8, size_t len);
void jsvm_key_free(JsvmContext *ctx, void *key);
JsvmOpResult jsvm_get_key_result(JsvmContext *ctx, JsvmValue obj, void *key);
JsvmOpResult jsvm_set_key_result(JsvmContext *ctx, JsvmValue obj, void *key, JsvmValue val);
JsvmBoolOpResult jsvm_has_key_result(JsvmContext *ctx, JsvmValue obj, void *key);
JsvmBoolOpResult jsvm_delete_key_result(JsvmContext *ctx, JsvmValue obj, void *key);
JsvmOpResult jsvm_get_index_result(JsvmContext *ctx, JsvmValue obj, uint32_t index);
JsvmOpResult jsvm_set_index_result(JsvmContext *ctx, JsvmValue obj, uint32_t index, JsvmValue val);
JsvmLocalValueC jsvm_get_key_local(JsvmContext *ctx, JsvmLocalValueC obj, void *key);
JsvmLocalValueC jsvm_set_key_local(JsvmContext *ctx, JsvmLocalValueC obj, void *key, JsvmLocalValueC val);
JsvmBoolOpResult jsvm_has_key_local(JsvmContext *ctx, JsvmLocalValueC obj, void *key);
JsvmLocalValueC jsvm_get_index_local(JsvmContext *ctx, JsvmLocalValueC obj, uint32_t index);
JsvmLocalValueC jsvm_set_index_local(JsvmContext *ctx, JsvmLocalValueC obj, uint32_t index, JsvmLocalValueC val);
JsvmLocalValueC jsvm_call_local(JsvmContext *ctx, JsvmValue fn_val, JsvmLocalValueC this_val, const JsvmLocalValueC *args, size_t argc);
JsvmLocalValueC jsvm_construct_local(JsvmContext *ctx, JsvmValue ctor, const JsvmLocalValueC *args, size_t argc);
JsvmF64CallResult jsvm_call_f64_result(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, const double *args_f64, size_t argc, bool extract_result);
JsvmF64CallResult jsvm_record_call_f64_result(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, void *const *keys, const double *values_f64, size_t field_count, JsvmAbortBoolFn abort_fn, void *abort_ctx, bool extract_result);

void *jsvm_atom_new(JsvmContext *ctx, const char *utf8, size_t len);
void jsvm_atom_free(void *atom);
char *jsvm_atom_to_utf8_n(JsvmContext *ctx, void *atom, size_t *out_len);
JsvmValue jsvm_get_property_atom(JsvmContext *ctx, JsvmValue obj, void *atom);
bool jsvm_set_property_atom(JsvmContext *ctx, JsvmValue obj, void *atom, JsvmValue val);
bool jsvm_has_property_atom(JsvmContext *ctx, JsvmValue obj, void *atom);

JsvmOpResult jsvm_call_result(JsvmContext *ctx, JsvmValue fn_val, JsvmValue this_val, const JsvmValue *args, size_t argc);
JsvmOpResult jsvm_get_property_result(JsvmContext *ctx, JsvmValue obj, const char *key);
JsvmOpResult jsvm_json_parse_result(JsvmContext *ctx, const char *utf8, size_t len);
JsvmOpResult jsvm_json_stringify_result(JsvmContext *ctx, JsvmValue v);
JsvmOpResult jsvm_value_to_string_result(JsvmContext *ctx, JsvmValue v);
JsvmOpResult jsvm_value_to_utf16_result(JsvmContext *ctx, JsvmValue v, uint16_t **out_units, size_t *out_len);
JsvmOpResult jsvm_set_property_result(JsvmContext *ctx, JsvmValue obj, const char *key, JsvmValue val);
JsvmOpResult jsvm_construct(JsvmContext *ctx, JsvmValue ctor, const JsvmValue *args, size_t argc);
JsvmBoolOpResult jsvm_has_in(JsvmContext *ctx, JsvmValue obj, const char *key);
JsvmBoolOpResult jsvm_delete_property(JsvmContext *ctx, JsvmValue obj, const char *key);
JsvmOpResult jsvm_own_keys(JsvmContext *ctx, JsvmValue obj);
JsvmBoolOpResult jsvm_instance_of(JsvmContext *ctx, JsvmValue value, JsvmValue ctor);

JsvmValue jsvm_new_error(JsvmContext *ctx, int kind, const char *msg, size_t msg_len);
bool jsvm_is_error(JsvmContext *ctx, JsvmValue v);

bool jsvm_promise_create(JsvmContext *ctx, JsvmValue *out_promise, JsvmValue *out_resolve, JsvmValue *out_reject);
bool jsvm_is_promise(JsvmContext *ctx, JsvmValue v);
int jsvm_promise_state(JsvmContext *ctx, JsvmValue v);
JsvmValue jsvm_promise_result(JsvmContext *ctx, JsvmValue v);
void jsvm_promise_note_settled(JsvmContext *ctx, JsvmValue promise, int state, JsvmValue result);
void jsvm_promise_forget(JsvmContext *ctx, JsvmValue promise);
bool jsvm_set_rejection_tracker(JsvmContext *ctx, int32_t instance_id, JsvmRejectionTrackerFn tracker, void *user_data);

JsvmValue jsvm_new_external(JsvmContext *ctx, void *ptr, JsvmFinalizeFn fin);
void *jsvm_get_external(JsvmContext *ctx, JsvmValue v);
bool jsvm_is_external(JsvmContext *ctx, JsvmValue v);

bool jsvm_weak_attach_finalizer(JsvmContext *ctx, JsvmValue target, void *user_data, JsvmFinalizeFn fin);
JsvmValue jsvm_new_proxy(JsvmContext *ctx, JsvmValue target, JsvmValue handler);
void *jsvm_weak_ref_create(JsvmContext *ctx, JsvmValue target, void *watcher_data, JsvmFinalizeFn on_finalize);
JsvmValue jsvm_weak_ref_get_live(JsvmContext *ctx, void *weak_ref);
void jsvm_weak_ref_release(JsvmContext *ctx, void *weak_ref);
JsvmValue jsvm_get_pristine_bind(JsvmContext *ctx);

JsvmRootIdentity *jsvm_root_identity_create(JsvmContext *ctx, JsvmValue v);
JsvmValue jsvm_root_protect(JsvmContext *ctx, JsvmRootIdentity *id);
void jsvm_root_identity_free(JsvmContext *ctx, JsvmRootIdentity *id);

JsvmValue jsvm_native_handle_create(JsvmContext *ctx, void *handle_data, JsvmNativeFn call_fn, JsvmFinalizeFn fin);
void *jsvm_native_handle_get(JsvmContext *ctx, JsvmValue v);
bool jsvm_native_handle_is(JsvmContext *ctx, JsvmValue v);

#ifdef __cplusplus
}
#endif

#endif
