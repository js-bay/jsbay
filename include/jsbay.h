#ifndef JSBAY_H
#define JSBAY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum { JSBAY_LOG_DEBUG = 0, JSBAY_LOG_INFO = 1, JSBAY_LOG_WARN = 2, JSBAY_LOG_ERROR = 3 } jsbay_log_level_t;
typedef void (*jsbay_log_handler_t)(int instance_id, jsbay_log_level_t level, const char *message, void *user_data);

typedef uint64_t jsbay_value_t; /* 0 is invalid; undefined has a non-zero handle. */
typedef struct { const uint8_t *data; size_t len; } jsbay_utf8_t;
typedef struct { uint8_t *data; size_t len; } jsbay_bytes_t;

typedef enum {
    JSBAY_OK = 0, JSBAY_EXCEPTION, JSBAY_INVALID_ARGUMENT,
    JSBAY_WRONG_THREAD, JSBAY_INSTANCE_NOT_FOUND, JSBAY_STALE_VALUE,
    JSBAY_OUT_OF_MEMORY, JSBAY_UNSUPPORTED, JSBAY_LOOP_FAILED,
} jsbay_status_t;
typedef enum {
    JSBAY_VALUE_UNDEFINED, JSBAY_VALUE_NULL, JSBAY_VALUE_BOOL,
    JSBAY_VALUE_NUMBER, JSBAY_VALUE_STRING, JSBAY_VALUE_OBJECT,
    JSBAY_VALUE_ARRAY, JSBAY_VALUE_FUNCTION,
    /* Appended after the original eight; existing values never change. */
    JSBAY_VALUE_SYMBOL, JSBAY_VALUE_BIGINT,
} jsbay_value_kind_t;

typedef struct {
    uint32_t struct_size;
    jsbay_utf8_t cache_dir;
    jsbay_utf8_t cache_version;
    bool *out_cache_hit;
} jsbay_engine_evaluate_options_t;

/* Linked-build identity / create-time select.
 * JSBAY_BACKEND_PRIMARY (0) means the pack primary (first -Dbackends= entry, or -Dbackend=).
 * jsbay_library_backend returns that primary. Capability bits align with docs/embedding.md.
 * Pack multiple engines with -Dbackends=quickjs_ng,jsc (Apple). Create-time select picks one
 * packed engine per instance; this is not a live hot-switch of an existing instance. */
typedef enum {
    JSBAY_BACKEND_PRIMARY = 0,
    JSBAY_BACKEND_QUICKJS_NG = 1,
    JSBAY_BACKEND_QUICKJS = 2,
    JSBAY_BACKEND_JSC = 3,
    JSBAY_BACKEND_ESCARGOT = 4,
    JSBAY_BACKEND_HERMES = 5,
} jsbay_backend_t;
enum {
    JSBAY_CAP_HEAP_STACK_LIMIT = 1u << 0,           /* set_memory_limit / stack budget (QJS family) */
    JSBAY_CAP_HEAP_USAGE_SNAPSHOT = 1u << 1,        /* meaningful get_memory_usage fields */
    JSBAY_CAP_INTERRUPT_DEADLINE = 1u << 2,         /* request_interrupt + execution time limit */
    JSBAY_CAP_EXPLICIT_BYTECODE = 1u << 3,          /* compile_bytecode / run_bytecode (not UNSUPPORTED) */
    JSBAY_CAP_PERSISTENT_BYTECODE_CACHE = 1u << 4, /* evaluate/CJS cache path (not source-only fallback) */
    JSBAY_CAP_CDP_SOURCE_DEBUGGER = 1u << 5,       /* Non-JSC CDP execution debugging when enabled */
    JSBAY_CAP_SAFARI_WEB_INSPECTOR = 1u << 6,      /* JSC remote inspector */
};
typedef struct {
    uint32_t struct_size;
    jsbay_backend_t backend;
    uint32_t flags;
} jsbay_engine_capabilities_t;
jsbay_backend_t jsbay_library_backend(void);
/* out must be non-NULL; set struct_size to sizeof(*out) before the call. Returns false if out is NULL or struct_size < 4. */
bool jsbay_library_capabilities(jsbay_engine_capabilities_t *out);
/* Any thread. Returns the selected instance backend and its public capabilities. Returns false for NULL out, struct_size < 4, or a missing/tearing-down instance. */
bool jsbay_engine_capabilities(int instance_id, jsbay_engine_capabilities_t *out);
/* Writes up to cap packed engines into out[0..cap). Returns the packed count (required capacity), even when cap is smaller; clamp iteration to min(returned, cap). out may be NULL when cap is 0. */
size_t jsbay_available_backends(jsbay_backend_t *out, size_t cap);
/* Create with an explicit packed backend. options must be non-NULL; struct_size >= sizeof(*options).
 * JSBAY_BACKEND_PRIMARY selects the pack primary. Any backend returned by
 * jsbay_available_backends may be selected at create time (not a live hot-switch).
 * Returns false when options are invalid, the backend is not packed, or create fails. */
typedef struct {
    uint32_t struct_size;
    jsbay_backend_t backend;
    jsbay_log_handler_t log_handler;
    void *log_user_data;
    /* Optional create-time heap cap in bytes (Hermes MaxHeapSize). Zero keeps the backend default.
     * Older callers with a smaller struct_size leave this unset; the implementation treats missing as 0. */
    uint64_t max_heap_size;
} jsbay_engine_create_options_t;
bool jsbay_engine_create_with_options(int instance_id, const jsbay_engine_create_options_t *options);


/* All out_* arguments in this header are required and must be non-NULL unless a declaration explicitly says otherwise. The only optional output is evaluate_options.out_cache_hit. */

/* instance_id is supplied by the caller. Except generation-scoped submission/shutdown controls, request_interrupt, stop_loop, suspend, resume, is_suspended, list, snapshot, set/get_admission_class, resource_global_usage, and destroy, every API here runs on the owning thread, including release. Every output is cleared before work begins. On JSBAY_OK, out_value is non-zero and out_exception is zero; on JSBAY_EXCEPTION, out_value is zero and out_exception is a non-zero live thrown JS value (it need not be an Error); all other failures leave both outputs zero. */

/* Process-wide build identity. No instance required; thread-safe. out must be non-NULL and struct_size must be at least sizeof(*out). On success the string pointers are library-owned NUL-terminated C strings that remain valid for the lifetime of the loaded library (do not free them). commit is "" when the build did not record a git revision. backend is the compile-time -Dbackend tag: "quickjs_ng", "quickjs", "jsc", "escargot", or "hermes". Returns false when out is NULL or struct_size is too small. */
typedef struct {
    uint32_t struct_size;
    const char *version;
    const char *commit;
    const char *backend;
} jsbay_engine_version_info_t;
bool jsbay_engine_version(jsbay_engine_version_info_t *out);

typedef struct {
    uint32_t struct_size;
    size_t max_timers;
    size_t max_tsfn_handles;
    size_t max_pending_calls;
    size_t max_pending_bytes;
    size_t max_pending_tasks;
} jsbay_resource_limits_t;

typedef struct {
    uint32_t struct_size;
    size_t timers;
    size_t tsfn_handles;
    size_t pending_calls;
    size_t native_tasks;
    size_t script_tasks;
    size_t pending_bytes;
    size_t max_timers;
    size_t max_tsfn_handles;
    size_t max_pending_calls;
    size_t max_pending_bytes;
    size_t max_pending_tasks;
} jsbay_resource_usage_t;

typedef struct {
    uint32_t struct_size;
    size_t timers;
    size_t tsfn_handles;
    size_t pending_calls;
    size_t native_tasks;
    size_t script_tasks;
    size_t pending_bytes;
    size_t max_timers;
    size_t max_tsfn_handles;
    size_t max_pending_calls;
    size_t max_native_tasks;
    size_t max_script_tasks;
    size_t max_pending_bytes;
    /* Appended: FG headroom (25% of each process cap) and effective BACKGROUND caps. Older callers may pass the legacy struct_size ending at max_pending_bytes. */
    size_t fg_headroom_timers;
    size_t fg_headroom_tsfn_handles;
    size_t fg_headroom_pending_calls;
    size_t fg_headroom_native_tasks;
    size_t fg_headroom_script_tasks;
    size_t fg_headroom_pending_bytes;
    size_t bg_effective_max_timers;
    size_t bg_effective_max_tsfn_handles;
    size_t bg_effective_max_pending_calls;
    size_t bg_effective_max_native_tasks;
    size_t bg_effective_max_script_tasks;
    size_t bg_effective_max_pending_bytes;
} jsbay_resource_global_usage_t;

typedef enum {
    JSBAY_ADMISSION_FOREGROUND = 0, /* default */
    JSBAY_ADMISSION_BACKGROUND = 1,
} jsbay_admission_class_t;

typedef struct {
    uint32_t struct_size;
    int instance_id;
    uint64_t generation;
    uint64_t owner_thread_id; /* 0 if missing */
    uint8_t loop_mode; /* 0 idle, 1 running, 2 attached */
    uint8_t flags; /* bit0 suspended, bit1 attached, bit2 reserved (unused), bit3 loop_failed, bit4 sync_wait */
    jsbay_admission_class_t admission_class;
    size_t timers_reserved;
    size_t timers_registered;
    size_t script_tasks_queued;
    size_t native_tasks_queued;
    size_t pending_bytes;
    size_t max_timers;
    size_t max_pending_tasks;
    size_t max_pending_bytes;
} jsbay_instance_snapshot_t;

bool jsbay_engine_create(int instance_id, jsbay_log_handler_t log_handler, void *log_user_data);
/* limits may be NULL for the same defaults as jsbay_engine_create. Otherwise struct_size must be sizeof(*limits). */
bool jsbay_engine_create_with_limits(int instance_id, jsbay_log_handler_t log_handler, void *log_user_data, const jsbay_resource_limits_t *limits);
/* Thread-safe. Joins teardown: when called off the owner thread it waits until the instance is gone, including waking a blocking run_loop. A creator-drain request that already won admission is completed by its creator; foreign destroy callers wait for that generation. */
void jsbay_engine_destroy(int instance_id);
#define JSBAY_DESTROY_PROTOCOL_VERSION 2u
typedef enum {
    JSBAY_DESTROY_LIVE = 0, JSBAY_DESTROY_PENDING = 1, JSBAY_DESTROY_COMPLETE = 2,
    JSBAY_DESTROY_INVALID_ARGUMENT = 3, JSBAY_DESTROY_WRONG_THREAD = 4,
    JSBAY_DESTROY_STALE = 5, JSBAY_DESTROY_ALREADY_CLOSING = 6,
} jsbay_destroy_status_t;
uint32_t jsbay_engine_destroy_protocol_version(void);
/* Capture generation from snapshot before closing. request is any-thread and allocation-free; it closes admission and returns PENDING without running finalizers. */
jsbay_destroy_status_t jsbay_engine_request_destroy(int instance_id, uint64_t generation);
/* Creator only, outside callbacks and admitted work. PENDING means retry after unwinding. */
jsbay_destroy_status_t jsbay_engine_drain_destroy(int instance_id, uint64_t generation);
/* Any-thread, data-only status for a previously captured valid token. COMPLETE means teardown has ended, including after id replacement. */
jsbay_destroy_status_t jsbay_engine_destroy_status(int instance_id, uint64_t generation);
/* Destroy only when instance_id still names generation. Safe against id reuse. */
void jsbay_engine_destroy_generation(int instance_id, uint64_t generation);
typedef void (*jsbay_value_scope_callback_t)(void *user_data);
/* Owner-thread synchronous scope for batching typed Value API calls. The return status reports admission; the callback records operation results through user_data. Value handle ownership is unchanged. The callback must return without yielding or crossing threads, and C++ exceptions must not cross the callback boundary; each typed API call keeps its normal validation and error behavior. This is not a transaction and does not roll back changes. A destroy requested by the callback follows the existing deferred-destroy rules and physical teardown waits until the callback returns. Nested scopes for the same instance are supported. */
jsbay_status_t jsbay_engine_with_value_scope(int instance_id, jsbay_value_scope_callback_t callback,
                                             void *user_data);
/* Run a synchronous callback only while the requested generation is admitted and pinned. */
jsbay_status_t jsbay_engine_with_generation_scope(int instance_id, uint64_t generation,
                                                  jsbay_value_scope_callback_t callback,
                                                  void *user_data);
bool jsbay_engine_request_interrupt(int instance_id);
/* Thread-safe. Refuses stale generations and pins the instance until the request is complete. */
bool jsbay_engine_request_interrupt_for_generation(int instance_id, uint64_t generation);
bool jsbay_engine_clear_interrupt(int instance_id);
bool jsbay_engine_cancel(int instance_id, uint64_t generation);
/* Shared deadline: now + millis; 0 disables. VM entries do not refresh it. Setting a non-zero time limit establishes a new execution window and automatically clears pending user-interrupt requests. Explicit jsbay_engine_clear_interrupt is also available to clear pending user interrupts on the owner thread. QuickJS checks interrupts at bytecode safe points (every ~10,000 opcode ticks, sub-millisecond in compute loops); JavaScriptCore (JSC) relies on a watchdog timer checking thread CPU time at min(remaining, 50ms) intervals (clamped to >= 5ms). */
bool jsbay_engine_set_execution_time_limit(int instance_id, uint64_t millis);
/* Fresh outer-entry budget; 0 disables. The earliest active deadline wins. */
bool jsbay_engine_set_execution_budget(int instance_id, uint64_t millis);
bool jsbay_engine_set_memory_limit(int instance_id, uint64_t bytes);

typedef enum {
    JSBAY_SUBMISSION_COMPLETED = 0,
    JSBAY_SUBMISSION_EXCEPTION = 1,
    JSBAY_SUBMISSION_CANCELLED = 2,
} jsbay_submission_status_t;
typedef void (*jsbay_submission_callback_t)(int instance_id, uint64_t generation, jsbay_submission_status_t status, const uint8_t *error_data, size_t error_len, void *user_data);
/* Thread-safe generation-scoped submission for primary-backend instances. Packed secondary instances and other rejected submissions return false and never invoke callback. source and filename are copied before this returns. A successfully evaluated script reports COMPLETED without converting or serializing its JavaScript result; thrown exceptions and recoverable execution limits report EXCEPTION. An accepted submission invokes a non-NULL callback exactly once; executed scripts complete on the engine owner thread after their microtask checkpoint, while queued work cancelled during teardown reports CANCELLED without entering the VM and completes on the teardown thread, which may be a non-owner destroy caller. Keep callback data valid until completion and make cancellation callbacks safe on that thread. Lifecycle cancellation observed at core completion takes precedence over execution results; error_data is valid only during callback. */
bool jsbay_engine_post_script(int instance_id, uint64_t generation, jsbay_utf8_t source, jsbay_utf8_t filename, jsbay_submission_callback_t callback, void *user_data);
/* A fence has no JS body and completes after preceding work reaches the queue position; scripts that execute have completed their microtask checkpoints, while work cancelled before execution has no checkpoint. Teardown may cancel a queued fence without entering the VM; an accepted non-NULL callback then receives CANCELLED on the teardown thread, which may be a non-owner destroy caller. Packed secondary instances and other rejected submissions return false and never invoke callback. seal_shutdown seals only after the fence was admitted; its completion changes a sealed shutdown to drained, or reports cancelled when the deadline has expired. */
bool jsbay_engine_post_fence(int instance_id, uint64_t generation, bool seal_shutdown, jsbay_submission_callback_t callback, void *user_data);
/* Thread-safe generation-scoped asynchronous GC request posted to the engine event loop. Redundant requests queued before the turn runs are debounced. Returns false if the instance is missing or already closing/cancelled. */
bool jsbay_engine_post_gc(int instance_id, uint64_t generation);

typedef enum {
    JSBAY_SHUTDOWN_OPEN = 0,
    JSBAY_SHUTDOWN_CLOSING = 1,
    JSBAY_SHUTDOWN_SEALED = 2,
    JSBAY_SHUTDOWN_DRAINED = 3,
    JSBAY_SHUTDOWN_CANCELLED = 4,
} jsbay_shutdown_phase_t;
typedef struct { jsbay_shutdown_phase_t phase; uint64_t remaining_ms; } jsbay_shutdown_status_t;
/* Thread-safe generation-scoped shutdown control. begin_shutdown accepts a positive grace period once; repeated successful calls do not extend it. */
bool jsbay_engine_begin_shutdown(int instance_id, uint64_t generation, uint64_t millis);
bool jsbay_engine_shutdown_status(int instance_id, uint64_t generation, jsbay_shutdown_status_t *out);
/* Replace per-instance Limits for future admissions. limits must be non-NULL with struct_size == sizeof(*limits). Existing reservations stay until released. */
bool jsbay_engine_set_resource_limits(int instance_id, const jsbay_resource_limits_t *limits);
/* Owner-thread snapshot of this instance's reservations and Limits. out->struct_size must be sizeof(*out) on entry. */
bool jsbay_engine_get_resource_usage(int instance_id, jsbay_resource_usage_t *out);
/* Process-wide reservation counts and caps. Callable from any thread. out->struct_size must be at least the legacy size through max_pending_bytes; pass sizeof(*out) for headroom fields. native_tasks and script_tasks are separate process pools. */
bool jsbay_resource_global_usage(jsbay_resource_global_usage_t *out);
/* Any thread. Affects future Budget.reserve only. Existing reservations unchanged. Default FOREGROUND. */
bool jsbay_engine_set_admission_class(int instance_id, jsbay_admission_class_t cls);
bool jsbay_engine_get_admission_class(int instance_id, jsbay_admission_class_t *out);

/* Any thread. Writes up to `cap` live, non-teardown-pending instance_ids (arbitrary order). Returns that total (may be > cap).
   out_ids may be NULL for a count-only query (typical: cap==0 && out_ids==NULL). Dying (teardown-pending) ids are omitted so list matches snapshot. */
size_t jsbay_engine_list(int *out_ids, size_t cap);
/* Any thread. Fills out; returns false if missing, teardown-pending, or bad struct_size. Snapshot may tear across locks; lengths only.
   flags bit2 is reserved/unused (teardown is refused by the control-plane lease, not reported). */
bool jsbay_engine_snapshot(int instance_id, jsbay_instance_snapshot_t *out);
/* Any thread. Returns false for generation 0. Teardown-pending entries count as present. Returns true only after the requested generation is absent or has been replaced. A true result means its runtime and callbacks have ended; host loop cleanup may still be pending. */
bool jsbay_engine_is_destroyed(int instance_id, uint64_t generation);

/* Owner-thread snapshot of runtime allocator stats (mirrors Zig runtime_control.MemoryUsage).
 * Backends that cannot report a field leave it zero. struct_size must be set by the caller to
 * sizeof(*out_usage) before the call; the library writes min(struct_size, sizeof(library struct)).
 * Returns false when the instance is missing, the caller is not the owner thread, or out_usage is NULL. */
typedef struct {
    uint32_t struct_size;
    uint64_t malloc_count;
    uint64_t malloc_size;
    uint64_t malloc_limit;
    uint64_t memory_used_count;
    uint64_t memory_used_size;
    uint64_t atom_count;
    uint64_t atom_size;
    uint64_t obj_count;
    uint64_t obj_size;
    uint64_t shape_count;
} jsbay_memory_usage_t;
bool jsbay_engine_get_memory_usage(int instance_id, jsbay_memory_usage_t *out_usage);
/* Owner-thread forced GC pass. Returns false when missing/wrong thread. */
bool jsbay_engine_run_gc(int instance_id);

/* Best-effort telemetry events for host reporting. Not a CDP surface.
 * Handlers may run on the owner thread (evaluate / loop / console) or on a control-plane
 * thread (request_interrupt). Do not call engine/Value APIs from the handler. */
typedef enum {
    JSBAY_EVENT_LOG = 0,
    JSBAY_EVENT_EXECUTION_INTERRUPTED = 1,
    JSBAY_EVENT_MEMORY_LIMIT = 2,
    JSBAY_EVENT_LOOP_FAILED = 3,
} jsbay_engine_event_kind_t;
typedef struct {
    uint32_t struct_size;
    jsbay_engine_event_kind_t kind;
    int instance_id;
    int32_t status; /* jsbay_status_t when relevant, else 0 */
    uint64_t detail; /* e.g. limit bytes, elapsed ms — 0 if N/A */
    const char *message; /* optional UTF-8; may be NULL; valid only for the callback */
} jsbay_engine_event_t;
typedef void (*jsbay_engine_event_handler_t)(const jsbay_engine_event_t *event, void *user_data);
/* Owner-thread registration. Pass NULL handler to clear. Returns false if missing/wrong thread. */
bool jsbay_engine_set_event_handler(int instance_id, jsbay_engine_event_handler_t handler, void *user_data);

typedef enum {
    JSBAY_ERROR_ASYNC_UNCAUGHT = 0,
    JSBAY_ERROR_UNHANDLED_REJECTION = 1,
    JSBAY_ERROR_REJECTION_HANDLED = 2,
} jsbay_error_kind_t;
typedef struct {
    uint32_t struct_size;
    jsbay_error_kind_t kind;
    int instance_id;
    jsbay_value_t promise;
    jsbay_value_t value;
} jsbay_error_event_t;
typedef void (*jsbay_error_observer_t)(const jsbay_error_event_t *event, void *user_data);
/* Owner-thread registration. Pass NULL handler to clear. Event handles are borrowed until the callback returns; retain them for later use and release only owned copies. The callback must not execute JavaScript or destroy the engine. Backends without typed error observation return JSBAY_UNSUPPORTED. */
jsbay_status_t jsbay_engine_set_error_observer(int instance_id, jsbay_error_observer_t handler, void *user_data);

/* The synchronous owner-thread script execution entry point. source and filename are UTF-8 bytes. options may be NULL; otherwise struct_size must be sizeof(*options), and cache_dir/cache_version must both be empty or both non-empty. A cache failure evaluates source once. */
jsbay_status_t jsbay_engine_evaluate(int instance_id, jsbay_utf8_t source,
                                       jsbay_utf8_t filename,
                                       const jsbay_engine_evaluate_options_t *options,
                                       jsbay_value_t *out_value,
                                       jsbay_value_t *out_exception);

/* retain duplicates any live handle (including a callback-borrowed this/arg) into a new caller-owned handle. */
jsbay_status_t jsbay_value_retain(jsbay_value_t value, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_release(jsbay_value_t value);
jsbay_status_t jsbay_engine_global(int instance_id, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_undefined(int instance_id, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_null(int instance_id, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_new_bool(int instance_id, bool input, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_new_number(int instance_id, double input, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_new_string(int instance_id, jsbay_utf8_t input, jsbay_value_t *out_value);
typedef void (*jsbay_bytes_deallocator_t)(void *user_data, void *bytes, size_t len);
jsbay_status_t jsbay_value_new_array_buffer(int instance_id, const uint8_t *data, size_t len, jsbay_value_t *out_value);
/* Wrap caller-owned bytes as an ArrayBuffer without copying. If deallocator is non-NULL, it is guaranteed to be invoked exactly once: either when the ArrayBuffer is collected, or immediately during this call if instance is invalid, wrong thread, out of memory, or arguments are invalid. bytes must not be NULL when len > 0. When len == 0, deallocator (if non-NULL) fires immediately and an empty ArrayBuffer is returned. Owner thread only. */
jsbay_status_t jsbay_value_new_array_buffer_no_copy(int instance_id, void *bytes, size_t len, jsbay_bytes_deallocator_t deallocator, void *user_data, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_new_json(int instance_id, jsbay_utf8_t input, jsbay_value_t *out_value, jsbay_value_t *out_exception);
jsbay_status_t jsbay_value_new_error(int instance_id, jsbay_utf8_t message, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_new_object(int instance_id, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_new_array(int instance_id, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_type(jsbay_value_t value, jsbay_value_kind_t *out_kind);
jsbay_status_t jsbay_value_to_bool(jsbay_value_t value, bool *out_value);
jsbay_status_t jsbay_value_to_number(jsbay_value_t value, double *out_value);
jsbay_status_t jsbay_value_to_utf8(jsbay_value_t value, jsbay_bytes_t *out_bytes, jsbay_value_t *out_exception);
/* Direct zero-allocation extraction of inline SSO small strings (<= 6 bytes). Writes string bytes to out_buf if value is an SSO string; otherwise returns JSBAY_INVALID_ARGUMENT. */
jsbay_status_t jsbay_value_to_sso_utf8(jsbay_value_t value, char out_buf[6], size_t *out_len);
/* Construct an inline small string directly into a register without touching any engine instance or heap. Fails if len > 6 or invalid UTF-8. */
jsbay_status_t jsbay_value_new_sso_string(const char *utf8, size_t len, jsbay_value_t *out_value);
jsbay_status_t jsbay_value_to_json(jsbay_value_t value, jsbay_bytes_t *out_bytes, jsbay_value_t *out_exception);
jsbay_status_t jsbay_value_copy_buffer(jsbay_value_t value, jsbay_bytes_t *out_bytes, jsbay_value_t *out_exception);
/* Free library-owned bytes exactly once. A second free is undefined and typically aborts. */
void jsbay_free_bytes(jsbay_bytes_t bytes);
jsbay_status_t jsbay_value_get(jsbay_value_t object, jsbay_utf8_t key, jsbay_value_t *out_value, jsbay_value_t *out_exception);
jsbay_status_t jsbay_value_set(jsbay_value_t object, jsbay_utf8_t key, jsbay_value_t value, jsbay_value_t *out_exception);
/* args may be NULL only when argc is zero. */
jsbay_status_t jsbay_value_call(jsbay_value_t function, jsbay_value_t this_value, const jsbay_value_t *args, size_t argc, jsbay_value_t *out_value, jsbay_value_t *out_exception);
/* Direct register-pass call trampolines for 0 to 4 arguments, avoiding argument slice allocation. */
jsbay_status_t jsbay_value_call_0(jsbay_value_t function, jsbay_value_t this_value, jsbay_value_t *out_value, jsbay_value_t *out_exception);
jsbay_status_t jsbay_value_call_1(jsbay_value_t function, jsbay_value_t this_value, jsbay_value_t a0, jsbay_value_t *out_value, jsbay_value_t *out_exception);
jsbay_status_t jsbay_value_call_2(jsbay_value_t function, jsbay_value_t this_value, jsbay_value_t a0, jsbay_value_t a1, jsbay_value_t *out_value, jsbay_value_t *out_exception);
jsbay_status_t jsbay_value_call_3(jsbay_value_t function, jsbay_value_t this_value, jsbay_value_t a0, jsbay_value_t a1, jsbay_value_t a2, jsbay_value_t *out_value, jsbay_value_t *out_exception);
jsbay_status_t jsbay_value_call_4(jsbay_value_t function, jsbay_value_t this_value, jsbay_value_t a0, jsbay_value_t a1, jsbay_value_t a2, jsbay_value_t a3, jsbay_value_t *out_value, jsbay_value_t *out_exception);
/* new function(...args). args may be NULL only when argc is zero. A non-constructor or a constructor that throws returns 1 with the JS exception in out_exception. */
jsbay_status_t jsbay_value_construct(jsbay_value_t function, const jsbay_value_t *args, size_t argc, jsbay_value_t *out_value, jsbay_value_t *out_exception);
/* key in object, including the prototype chain. A non-object throws a TypeError: returns 1 with the exception in out_exception and *out_has false. */
jsbay_status_t jsbay_value_has(jsbay_value_t object, jsbay_utf8_t key, bool *out_has, jsbay_value_t *out_exception);
/* Non-strict delete object[key]. A non-configurable property yields *out_deleted == false without throwing; a missing property yields true. undefined and null throw a TypeError. */
jsbay_status_t jsbay_value_delete(jsbay_value_t object, jsbay_utf8_t key, bool *out_deleted, jsbay_value_t *out_exception);
/* Equivalent to Object.keys(object): own, enumerable, string keys; integer keys ascending first, then creation order (a Proxy reports its ownKeys order). Inherited, non-enumerable and Symbol keys are excluded. out_array is a new JS array Value that the caller must release. */
jsbay_status_t jsbay_value_keys(jsbay_value_t object, jsbay_value_t *out_array, jsbay_value_t *out_exception);
/* value instanceof constructor, honoring Symbol.hasInstance. A constructor that is neither callable nor defines Symbol.hasInstance throws a TypeError: returns 1 with the exception in out_exception and *out_result false. */
jsbay_status_t jsbay_value_instance_of(jsbay_value_t value, jsbay_value_t constructor, bool *out_result, jsbay_value_t *out_exception);

typedef jsbay_status_t (*jsbay_host_callback_t)(int instance_id, void *user_data,
    jsbay_value_t this_value, size_t argc, const jsbay_value_t *args,
    jsbay_value_t *out_value, jsbay_value_t *out_exception);
typedef void (*jsbay_host_finalize_t)(void *user_data);
/* this_value and args are borrowed during the callback. Do not release them. Call jsbay_value_retain to keep an owned copy past return. A returned non-zero value/exception is consumed by the engine. */
jsbay_status_t jsbay_engine_bind(int instance_id, jsbay_utf8_t name,
                                   jsbay_host_callback_t callback, void *user_data,
                                   jsbay_host_finalize_t finalize,
                                   jsbay_value_t *out_function,
                                   jsbay_value_t *out_exception);

/* A platform scheduler posts an opaque task to the engine owner thread after delay_ms. schedule may be called from any thread, must enqueue asynchronously, and replaces its previous pending task. cancel may also be called from any thread (including during suspend): it must only drop the pending scheduled task so it will not run, and the Host binding must remain reusable for later schedule calls. Permanent teardown (refusing further schedules / freeing user_data) happens only when the SDK releases the binding after detach or destroy — not inside cancel. Neither callback may call engine/Value APIs. The SDK owns user_data through detach or destruction. */
typedef void (*jsbay_loop_task_t)(void *task_data);
typedef bool (*jsbay_loop_schedule_t)(void *user_data, uint64_t delay_ms,
    jsbay_loop_task_t task, void *task_data);
typedef void (*jsbay_loop_cancel_t)(void *user_data);
jsbay_status_t jsbay_engine_attach_loop(int instance_id,
    jsbay_loop_schedule_t schedule, jsbay_loop_cancel_t cancel, void *user_data);
jsbay_status_t jsbay_engine_detach_loop(int instance_id);
/* Returns JSBAY_LOOP_FAILED when the platform rejected scheduling. A failed loop remains stopped until explicitly reattached. */
jsbay_status_t jsbay_engine_loop_status(int instance_id);
/* Run on the owner thread until stopped. An attached platform loop must first be detached. Calling it from a synchronous native callback, queued task, or microtask returns JSBAY_INVALID_ARGUMENT because the current JavaScript turn must finish first. stop_loop is thread-safe; it ends an active run without destroying the engine. When no run is active the request applies to the next run, which consumes it, and attach_loop discards a request made before it. While a platform loop is attached it stops that loop's driving until jsbay_engine_detach_loop and a later attach, and detach discards the request. */
jsbay_status_t jsbay_engine_run_loop(int instance_id);
bool jsbay_engine_stop_loop(int instance_id);
/* Thread-safe keep-alive pause for multi-instance Hide/Show. Cancels a pending platform schedule without detaching the Host or clearing timers, tasks, binds, or globals. Distinct from stop_loop (ends a blocking run), detach_loop (drops the Host), and destroy. */
bool jsbay_engine_suspend(int instance_id);
/* Thread-safe resume after suspend. Does not recreate the engine; re-schedules attached work so overdue timers catch up on real monotonic time. */
bool jsbay_engine_resume(int instance_id);
bool jsbay_engine_is_suspended(int instance_id);
bool jsbay_engine_inspector_start(int instance_id, uint16_t port, uint16_t *out_port);
void jsbay_engine_inspector_stop(int instance_id);

#ifdef __cplusplus
}
#endif

#endif
