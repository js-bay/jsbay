# Public C ABI reference

This file is generated directly from `include/jsbay.h`, `include/jsbay_sync.h`, `include/jsbay_async.h`, and `include/jsbay_bytecode.h` by `zig build tool -- generate-docs` and verified by `zig build tool -- check-docs`. Do not edit it by hand.

## Opaque handle types (6)

| Type | Underlying | Header |
| --- | --- | --- |
| `jsbay_engine_t` | `uint64_t` | `include/jsbay.h` |
| `jsbay_value_t` | `uint64_t` | `include/jsbay.h` |
| `jsbay_local_t` | `uint64_t` | `include/jsbay.h` |
| `jsbay_key_t` | `uint64_t` | `include/jsbay.h` |
| `jsbay_scope_t` | `uint64_t` | `include/jsbay.h` |
| `jsbay_scope_mark_t` | `uint64_t` | `include/jsbay.h` |

## Public enumerations (12)

### `jsbay_log_level_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_LOG_DEBUG` | `0` |
| `JSBAY_LOG_INFO` | `1` |
| `JSBAY_LOG_WARN` | `2` |
| `JSBAY_LOG_ERROR` | `3` |

### `jsbay_status_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_OK` | `0` |
| `JSBAY_EXCEPTION` | `1` |
| `JSBAY_INVALID_ARGUMENT` | `2` |
| `JSBAY_WRONG_THREAD` | `3` |
| `JSBAY_INSTANCE_NOT_FOUND` | `4` |
| `JSBAY_STALE_VALUE` | `5` |
| `JSBAY_OUT_OF_MEMORY` | `6` |
| `JSBAY_UNSUPPORTED` | `7` |
| `JSBAY_LOOP_FAILED` | `8` |

### `jsbay_value_kind_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_VALUE_UNDEFINED` | `0` |
| `JSBAY_VALUE_NULL` | `1` |
| `JSBAY_VALUE_BOOL` | `2` |
| `JSBAY_VALUE_NUMBER` | `3` |
| `JSBAY_VALUE_STRING` | `4` |
| `JSBAY_VALUE_OBJECT` | `5` |
| `JSBAY_VALUE_ARRAY` | `6` |
| `JSBAY_VALUE_FUNCTION` | `7` |
| `JSBAY_VALUE_SYMBOL` | `8` |
| `JSBAY_VALUE_BIGINT` | `9` |

### `jsbay_backend_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_BACKEND_QUICKJS_NG` | `1` |
| `JSBAY_BACKEND_QUICKJS` | `2` |
| `JSBAY_BACKEND_JSC` | `3` |
| `JSBAY_BACKEND_ESCARGOT` | `4` |
| `JSBAY_BACKEND_HERMES` | `5` |
| `JSBAY_BACKEND_JSVM` | `6` |
| `JSBAY_BACKEND_V8` | `7` |

### `jsbay_execution_policy_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_EXECUTION_INTERRUPTIBLE` | `0` |
| `JSBAY_EXECUTION_COOPERATIVE` | `1` |

### `jsbay_admission_class_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_ADMISSION_FOREGROUND` | `0` |
| `JSBAY_ADMISSION_BACKGROUND` | `1` |

### `jsbay_submission_status_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_SUBMISSION_COMPLETED` | `0` |
| `JSBAY_SUBMISSION_EXCEPTION` | `1` |
| `JSBAY_SUBMISSION_CANCELLED` | `2` |

### `jsbay_shutdown_phase_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_SHUTDOWN_OPEN` | `0` |
| `JSBAY_SHUTDOWN_CLOSING` | `1` |
| `JSBAY_SHUTDOWN_SEALED` | `2` |
| `JSBAY_SHUTDOWN_DRAINED` | `3` |
| `JSBAY_SHUTDOWN_CANCELLED` | `4` |

### `jsbay_engine_event_kind_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_EVENT_LOG` | `0` |
| `JSBAY_EVENT_EXECUTION_INTERRUPTED` | `1` |
| `JSBAY_EVENT_MEMORY_LIMIT` | `2` |
| `JSBAY_EVENT_LOOP_FAILED` | `3` |

### `jsbay_error_kind_t` (`include/jsbay.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_ERROR_ASYNC_UNCAUGHT` | `0` |
| `JSBAY_ERROR_UNHANDLED_REJECTION` | `1` |
| `JSBAY_ERROR_REJECTION_HANDLED` | `2` |

### `jsbay_sync_payload_kind_t` (`include/jsbay_sync.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_SYNC_PAYLOAD_UTF8_STRING` | `0` |
| `JSBAY_SYNC_PAYLOAD_BYTES` | `1` |
| `JSBAY_SYNC_PAYLOAD_JSON` | `2` |

### `jsbay_async_payload_kind_t` (`include/jsbay_async.h`)

| Symbol | Value |
| --- | ---: |
| `JSBAY_ASYNC_PAYLOAD_UTF8_STRING` | `0` |
| `JSBAY_ASYNC_PAYLOAD_BYTES` | `1` |
| `JSBAY_ASYNC_PAYLOAD_JSON` | `2` |
| `JSBAY_ASYNC_PAYLOAD_UNDEFINED` | `3` |

## Capability flags

| Flag | Bit expression | Header description |
| --- | --- | --- |
| `JSBAY_CAP_HEAP_STACK_LIMIT` | `1u << 0` | set_memory_limit / stack budget (QJS family) |
| `JSBAY_CAP_HEAP_USAGE_SNAPSHOT` | `1u << 1` | meaningful get_memory_usage fields |
| `JSBAY_CAP_INTERRUPT_DEADLINE` | `1u << 2` | request_interrupt + execution time limit |
| `JSBAY_CAP_EXPLICIT_BYTECODE` | `1u << 3` | compile_bytecode / run_bytecode (not UNSUPPORTED) |
| `JSBAY_CAP_PERSISTENT_BYTECODE_CACHE` | `1u << 4` | evaluate/CJS cache path (not source-only fallback) |
| `JSBAY_CAP_CDP_SOURCE_DEBUGGER` | `1u << 5` | Non-JSC CDP execution debugging when enabled |
| `JSBAY_CAP_SAFARI_WEB_INSPECTOR` | `1u << 6` | JSC remote inspector |

## Call flags

| Flag | Bit expression |
| --- | --- |
| `JSBAY_CALL_FLAG_SLOPPY_THIS` | `1u << 0` |

## Public structs (16)

| Type | Header | Fields |
| --- | --- | --- |
| `jsbay_utf8_t` | `include/jsbay.h` | `const uint8_t *data; size_t len;` |
| `jsbay_bytes_t` | `include/jsbay.h` | `uint8_t *data; size_t len;` |
| `jsbay_utf16_t` | `include/jsbay.h` | `const uint16_t *data; size_t len;` |
| `jsbay_utf16_buffer_t` | `include/jsbay.h` | `uint16_t *data; size_t len;` |
| `jsbay_engine_evaluate_options_t` | `include/jsbay.h` | `uint32_t struct_size; jsbay_utf8_t cache_dir; jsbay_utf8_t cache_version; bool *out_cache_hit;` |
| `jsbay_engine_capabilities_t` | `include/jsbay.h` | `uint32_t struct_size; uint32_t flags;` |
| `jsbay_engine_version_info_t` | `include/jsbay.h` | `uint32_t struct_size; const char *version; const char *commit; const char *backend;` |
| `jsbay_resource_limits_t` | `include/jsbay.h` | `uint32_t struct_size; size_t max_timers; size_t max_tsfn_handles; size_t max_pending_calls; size_t max_pending_bytes; size_t max_pending_tasks;` |
| `jsbay_resource_usage_t` | `include/jsbay.h` | `uint32_t struct_size; size_t timers; size_t tsfn_handles; size_t pending_calls; size_t native_tasks; size_t script_tasks; size_t pending_bytes; size_t max_timers; size_t max_tsfn_handles; size_t max_pending_calls; size_t max_pending_bytes; size_t max_pending_tasks;` |
| `jsbay_resource_global_usage_t` | `include/jsbay.h` | `uint32_t struct_size; size_t timers; size_t tsfn_handles; size_t pending_calls; size_t native_tasks; size_t script_tasks; size_t pending_bytes; size_t max_timers; size_t max_tsfn_handles; size_t max_pending_calls; size_t max_native_tasks; size_t max_script_tasks; size_t max_pending_bytes; size_t fg_headroom_timers; size_t fg_headroom_tsfn_handles; size_t fg_headroom_pending_calls; size_t fg_headroom_native_tasks; size_t fg_headroom_script_tasks; size_t fg_headroom_pending_bytes; size_t bg_effective_max_timers; size_t bg_effective_max_tsfn_handles; size_t bg_effective_max_pending_calls; size_t bg_effective_max_native_tasks; size_t bg_effective_max_script_tasks; size_t bg_effective_max_pending_bytes;` |
| `jsbay_instance_snapshot_t` | `include/jsbay.h` | `uint32_t struct_size; jsbay_engine_t engine; uint64_t owner_thread_id; uint8_t loop_mode; uint8_t flags; jsbay_admission_class_t admission_class; size_t timers_reserved; size_t timers_registered; size_t script_tasks_queued; size_t native_tasks_queued; size_t pending_bytes; size_t max_timers; size_t max_pending_tasks; size_t max_pending_bytes;` |
| `jsbay_engine_options_t` | `include/jsbay.h` | `uint32_t struct_size; jsbay_log_handler_t log_handler; void *log_user_data; const jsbay_resource_limits_t *limits; uint64_t max_heap_size; jsbay_execution_policy_t execution_policy;` |
| `jsbay_shutdown_status_t` | `include/jsbay.h` | `jsbay_shutdown_phase_t phase; uint64_t remaining_ms;` |
| `jsbay_memory_usage_t` | `include/jsbay.h` | `uint32_t struct_size; uint64_t malloc_count; uint64_t malloc_size; uint64_t malloc_limit; uint64_t memory_used_count; uint64_t memory_used_size; uint64_t atom_count; uint64_t atom_size; uint64_t obj_count; uint64_t obj_size; uint64_t shape_count;` |
| `jsbay_engine_event_t` | `include/jsbay.h` | `uint32_t struct_size; jsbay_engine_event_kind_t kind; jsbay_engine_t engine; int32_t status; uint64_t detail; const char *message;` |
| `jsbay_error_event_t` | `include/jsbay.h` | `uint32_t struct_size; jsbay_error_kind_t kind; jsbay_engine_t engine; jsbay_value_t promise; jsbay_value_t value;` |

## Callback types (15)

| Type | Header | Signature |
| --- | --- | --- |
| `jsbay_log_handler_t` | `include/jsbay.h` | `typedef void (*jsbay_log_handler_t)(jsbay_engine_t engine, jsbay_log_level_t level, const char *message, void *user_data)` |
| `jsbay_value_scope_callback_t` | `include/jsbay.h` | `typedef void (*jsbay_value_scope_callback_t)(void *user_data)` |
| `jsbay_submission_callback_t` | `include/jsbay.h` | `typedef void (*jsbay_submission_callback_t)(jsbay_engine_t engine, jsbay_submission_status_t status, const uint8_t *error_data, size_t error_len, void *user_data)` |
| `jsbay_engine_event_handler_t` | `include/jsbay.h` | `typedef void (*jsbay_engine_event_handler_t)(const jsbay_engine_event_t *event, void *user_data)` |
| `jsbay_error_observer_t` | `include/jsbay.h` | `typedef void (*jsbay_error_observer_t)(const jsbay_error_event_t *event, void *user_data)` |
| `jsbay_bytes_deallocator_t` | `include/jsbay.h` | `typedef void (*jsbay_bytes_deallocator_t)(void *user_data, void *bytes, size_t len)` |
| `jsbay_host_finalize_t` | `include/jsbay.h` | `typedef void (*jsbay_host_finalize_t)(void *user_data)` |
| `jsbay_local_scope_callback_t` | `include/jsbay.h` | `typedef jsbay_status_t (*jsbay_local_scope_callback_t)(jsbay_scope_t scope, void *user_data)` |
| `jsbay_local_callback_t` | `include/jsbay.h` | `typedef jsbay_status_t (*jsbay_local_callback_t)(jsbay_scope_t scope, void *user_data, jsbay_local_t this_value, size_t argc, const jsbay_local_t *args, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_buffer_borrow_t` | `include/jsbay.h` | `typedef jsbay_status_t (*jsbay_local_buffer_borrow_t)(const uint8_t *bytes, size_t len, void *user_data)` |
| `jsbay_local_f64_callback_t` | `include/jsbay.h` | `typedef jsbay_status_t (*jsbay_local_f64_callback_t)(void *user_data, size_t argc, const double *args, double *out_value)` |
| `jsbay_loop_task_t` | `include/jsbay.h` | `typedef void (*jsbay_loop_task_t)(void *task_data)` |
| `jsbay_loop_schedule_t` | `include/jsbay.h` | `typedef bool (*jsbay_loop_schedule_t)(void *user_data, uint64_t delay_ms, jsbay_loop_task_t task, void *task_data)` |
| `jsbay_loop_cancel_t` | `include/jsbay.h` | `typedef void (*jsbay_loop_cancel_t)(void *user_data)` |
| `jsbay_native_sync_start_t` | `include/jsbay_sync.h` | `typedef void (*jsbay_native_sync_start_t)(jsbay_engine_t engine, void *user_data, uint64_t request_id, jsbay_value_t this_value, size_t argc, const jsbay_value_t *args)` |

## Constants and sentinel macros (6)

| Macro | Header | Value |
| --- | --- | --- |
| `JSBAY_ENGINE_INVALID` | `include/jsbay.h` | `((jsbay_engine_t)0)` |
| `JSBAY_LOCAL_EMPTY` | `include/jsbay.h` | `((jsbay_local_t)0ULL)` |
| `JSBAY_LOCAL_UNDEFINED` | `include/jsbay.h` | `((jsbay_local_t)0xFFFA000000000000ULL)` |
| `JSBAY_LOCAL_NULL` | `include/jsbay.h` | `((jsbay_local_t)0xFFFA000000000001ULL)` |
| `JSBAY_LOCAL_FALSE` | `include/jsbay.h` | `((jsbay_local_t)0xFFF9000000000000ULL)` |
| `JSBAY_LOCAL_TRUE` | `include/jsbay.h` | `((jsbay_local_t)0xFFF9000000000001ULL)` |

## Inline local-value helpers (14)

| Helper | Header | Signature |
| --- | --- | --- |
| `JSBAY_LOCAL_BOOL` | `include/jsbay.h` | `static inline jsbay_local_t JSBAY_LOCAL_BOOL(bool b)` |
| `JSBAY_LOCAL_I32` | `include/jsbay.h` | `static inline jsbay_local_t JSBAY_LOCAL_I32(int32_t v)` |
| `JSBAY_LOCAL_F64` | `include/jsbay.h` | `static inline jsbay_local_t JSBAY_LOCAL_F64(double v)` |
| `JSBAY_LOCAL_IS_UNDEFINED` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_IS_UNDEFINED(jsbay_local_t v)` |
| `JSBAY_LOCAL_IS_NULL` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_IS_NULL(jsbay_local_t v)` |
| `JSBAY_LOCAL_IS_BOOL` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_IS_BOOL(jsbay_local_t v)` |
| `JSBAY_LOCAL_AS_BOOL` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_AS_BOOL(jsbay_local_t v)` |
| `JSBAY_LOCAL_IS_I32` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_IS_I32(jsbay_local_t v)` |
| `JSBAY_LOCAL_AS_I32` | `include/jsbay.h` | `static inline int32_t JSBAY_LOCAL_AS_I32(jsbay_local_t v)` |
| `JSBAY_LOCAL_IS_DOUBLE` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_IS_DOUBLE(jsbay_local_t v)` |
| `JSBAY_LOCAL_IS_NUMBER` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_IS_NUMBER(jsbay_local_t v)` |
| `JSBAY_LOCAL_AS_F64` | `include/jsbay.h` | `static inline double JSBAY_LOCAL_AS_F64(jsbay_local_t v)` |
| `JSBAY_LOCAL_UTF8_VALID_` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_UTF8_VALID_(const uint8_t *s, size_t n)` |
| `JSBAY_LOCAL_IS_SSO` | `include/jsbay.h` | `static inline bool JSBAY_LOCAL_IS_SSO(jsbay_local_t v)` |

## Exported functions (108 total)

### `include/jsbay.h` (100)

| Function | Signature |
| --- | --- |
| `jsbay_library_backend` | `jsbay_backend_t jsbay_library_backend(void)` |
| `jsbay_library_capabilities` | `jsbay_status_t jsbay_library_capabilities(jsbay_engine_capabilities_t *out)` |
| `jsbay_engine_capabilities` | `jsbay_status_t jsbay_engine_capabilities(jsbay_engine_t engine, jsbay_engine_capabilities_t *out)` |
| `jsbay_engine_version` | `jsbay_status_t jsbay_engine_version(jsbay_engine_version_info_t *out)` |
| `jsbay_engine_create` | `jsbay_status_t jsbay_engine_create(const jsbay_engine_options_t *options, jsbay_engine_t *out_engine)` |
| `jsbay_engine_destroy` | `jsbay_status_t jsbay_engine_destroy(jsbay_engine_t engine)` |
| `jsbay_engine_reset_context` | `jsbay_status_t jsbay_engine_reset_context(jsbay_engine_t engine)` |
| `jsbay_engine_snapshot_globals` | `jsbay_status_t jsbay_engine_snapshot_globals(jsbay_engine_t engine)` |
| `jsbay_engine_reset_globals` | `jsbay_status_t jsbay_engine_reset_globals(jsbay_engine_t engine)` |
| `jsbay_engine_with_access` | `jsbay_status_t jsbay_engine_with_access(jsbay_engine_t engine, jsbay_value_scope_callback_t callback, void *user_data)` |
| `jsbay_engine_request_interrupt` | `jsbay_status_t jsbay_engine_request_interrupt(jsbay_engine_t engine)` |
| `jsbay_engine_clear_interrupt` | `jsbay_status_t jsbay_engine_clear_interrupt(jsbay_engine_t engine)` |
| `jsbay_engine_cancel` | `jsbay_status_t jsbay_engine_cancel(jsbay_engine_t engine)` |
| `jsbay_engine_set_execution_time_limit` | `jsbay_status_t jsbay_engine_set_execution_time_limit(jsbay_engine_t engine, uint64_t millis)` |
| `jsbay_engine_set_execution_budget` | `jsbay_status_t jsbay_engine_set_execution_budget(jsbay_engine_t engine, uint64_t millis)` |
| `jsbay_engine_set_memory_limit` | `jsbay_status_t jsbay_engine_set_memory_limit(jsbay_engine_t engine, uint64_t bytes)` |
| `jsbay_engine_post_script` | `jsbay_status_t jsbay_engine_post_script(jsbay_engine_t engine, jsbay_utf8_t source, jsbay_utf8_t filename, jsbay_submission_callback_t callback, void *user_data)` |
| `jsbay_engine_post_fence` | `jsbay_status_t jsbay_engine_post_fence(jsbay_engine_t engine, bool seal_shutdown, jsbay_submission_callback_t callback, void *user_data)` |
| `jsbay_engine_post_gc` | `jsbay_status_t jsbay_engine_post_gc(jsbay_engine_t engine)` |
| `jsbay_engine_begin_shutdown` | `jsbay_status_t jsbay_engine_begin_shutdown(jsbay_engine_t engine, uint64_t millis)` |
| `jsbay_engine_shutdown_status` | `jsbay_status_t jsbay_engine_shutdown_status(jsbay_engine_t engine, jsbay_shutdown_status_t *out)` |
| `jsbay_engine_set_resource_limits` | `jsbay_status_t jsbay_engine_set_resource_limits(jsbay_engine_t engine, const jsbay_resource_limits_t *limits)` |
| `jsbay_engine_get_resource_usage` | `jsbay_status_t jsbay_engine_get_resource_usage(jsbay_engine_t engine, jsbay_resource_usage_t *out)` |
| `jsbay_resource_global_usage` | `jsbay_status_t jsbay_resource_global_usage(jsbay_resource_global_usage_t *out)` |
| `jsbay_engine_set_admission_class` | `jsbay_status_t jsbay_engine_set_admission_class(jsbay_engine_t engine, jsbay_admission_class_t cls)` |
| `jsbay_engine_get_admission_class` | `jsbay_status_t jsbay_engine_get_admission_class(jsbay_engine_t engine, jsbay_admission_class_t *out)` |
| `jsbay_engine_list` | `jsbay_status_t jsbay_engine_list(jsbay_engine_t *out_engines, size_t cap, size_t *out_count)` |
| `jsbay_engine_snapshot` | `jsbay_status_t jsbay_engine_snapshot(jsbay_engine_t engine, jsbay_instance_snapshot_t *out)` |
| `jsbay_engine_is_destroyed` | `jsbay_status_t jsbay_engine_is_destroyed(jsbay_engine_t engine, bool *out_destroyed)` |
| `jsbay_engine_get_memory_usage` | `jsbay_status_t jsbay_engine_get_memory_usage(jsbay_engine_t engine, jsbay_memory_usage_t *out_usage)` |
| `jsbay_engine_run_gc` | `jsbay_status_t jsbay_engine_run_gc(jsbay_engine_t engine)` |
| `jsbay_engine_set_event_handler` | `jsbay_status_t jsbay_engine_set_event_handler(jsbay_engine_t engine, jsbay_engine_event_handler_t handler, void *user_data)` |
| `jsbay_engine_set_error_observer` | `jsbay_status_t jsbay_engine_set_error_observer(jsbay_engine_t engine, jsbay_error_observer_t handler, void *user_data)` |
| `jsbay_engine_evaluate` | `jsbay_status_t jsbay_engine_evaluate(jsbay_engine_t engine, jsbay_utf8_t source, jsbay_utf8_t filename, const jsbay_engine_evaluate_options_t *options, jsbay_value_t *out_value, jsbay_value_t *out_exception)` |
| `jsbay_value_retain` | `jsbay_status_t jsbay_value_retain(jsbay_value_t value, jsbay_value_t *out_value)` |
| `jsbay_value_release` | `jsbay_status_t jsbay_value_release(jsbay_value_t value)` |
| `jsbay_free_utf16` | `void jsbay_free_utf16(jsbay_utf16_buffer_t text)` |
| `jsbay_free_bytes` | `void jsbay_free_bytes(jsbay_bytes_t bytes)` |
| `jsbay_engine_with_local_scope` | `jsbay_status_t jsbay_engine_with_local_scope(jsbay_engine_t engine, jsbay_local_scope_callback_t callback, void *user_data)` |
| `jsbay_engine_with_turn` | `jsbay_status_t jsbay_engine_with_turn(jsbay_engine_t engine, jsbay_local_scope_callback_t callback, void *user_data)` |
| `jsbay_scope_mark` | `jsbay_status_t jsbay_scope_mark(jsbay_scope_t scope, jsbay_scope_mark_t *out_mark)` |
| `jsbay_scope_rewind` | `jsbay_status_t jsbay_scope_rewind(jsbay_scope_t scope, jsbay_scope_mark_t mark)` |
| `jsbay_scope_escape` | `jsbay_status_t jsbay_scope_escape(jsbay_scope_t scope, jsbay_local_t value, jsbay_local_t *out_escaped)` |
| `jsbay_local_import` | `jsbay_status_t jsbay_local_import(jsbay_scope_t scope, jsbay_value_t value, jsbay_local_t *out_local)` |
| `jsbay_local_retain` | `jsbay_status_t jsbay_local_retain(jsbay_scope_t scope, jsbay_local_t value, jsbay_value_t *out_value)` |
| `jsbay_local_global` | `jsbay_status_t jsbay_local_global(jsbay_scope_t scope, jsbay_local_t *out_global)` |
| `jsbay_local_evaluate` | `jsbay_status_t jsbay_local_evaluate(jsbay_scope_t scope, jsbay_utf8_t source, jsbay_utf8_t filename, const jsbay_engine_evaluate_options_t *options, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_new_object` | `jsbay_status_t jsbay_local_new_object(jsbay_scope_t scope, jsbay_local_t *out_object)` |
| `jsbay_local_new_array` | `jsbay_status_t jsbay_local_new_array(jsbay_scope_t scope, jsbay_local_t *out_array)` |
| `jsbay_local_new_string` | `jsbay_status_t jsbay_local_new_string(jsbay_scope_t scope, jsbay_utf8_t input, jsbay_local_t *out_local)` |
| `jsbay_local_new_string_utf16` | `jsbay_status_t jsbay_local_new_string_utf16(jsbay_scope_t scope, jsbay_utf16_t input, jsbay_local_t *out_local)` |
| `jsbay_local_new_error` | `jsbay_status_t jsbay_local_new_error(jsbay_scope_t scope, jsbay_utf8_t message, jsbay_local_t *out_local)` |
| `jsbay_local_type` | `jsbay_status_t jsbay_local_type(jsbay_scope_t scope, jsbay_local_t value, jsbay_value_kind_t *out_kind)` |
| `jsbay_local_to_bool` | `jsbay_status_t jsbay_local_to_bool(jsbay_scope_t scope, jsbay_local_t value, bool *out_value)` |
| `jsbay_local_to_number` | `jsbay_status_t jsbay_local_to_number(jsbay_scope_t scope, jsbay_local_t value, double *out_value)` |
| `jsbay_local_to_utf8_into` | `jsbay_status_t jsbay_local_to_utf8_into(jsbay_scope_t scope, jsbay_local_t value, uint8_t *dst, size_t capacity, size_t *out_len, jsbay_local_t *out_exception)` |
| `jsbay_local_to_utf16` | `jsbay_status_t jsbay_local_to_utf16(jsbay_scope_t scope, jsbay_local_t value, jsbay_utf16_buffer_t *out_text, jsbay_local_t *out_exception)` |
| `jsbay_key_create` | `jsbay_status_t jsbay_key_create(jsbay_engine_t engine, jsbay_utf8_t name, jsbay_key_t *out_key)` |
| `jsbay_key_release` | `jsbay_status_t jsbay_key_release(jsbay_key_t key)` |
| `jsbay_local_get_key` | `jsbay_status_t jsbay_local_get_key(jsbay_scope_t scope, jsbay_local_t object, jsbay_key_t key, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_set_key` | `jsbay_status_t jsbay_local_set_key(jsbay_scope_t scope, jsbay_local_t object, jsbay_key_t key, jsbay_local_t value, jsbay_local_t *out_exception)` |
| `jsbay_local_has_key` | `jsbay_status_t jsbay_local_has_key(jsbay_scope_t scope, jsbay_local_t object, jsbay_key_t key, bool *out_has, jsbay_local_t *out_exception)` |
| `jsbay_local_delete_key` | `jsbay_status_t jsbay_local_delete_key(jsbay_scope_t scope, jsbay_local_t object, jsbay_key_t key, bool *out_deleted, jsbay_local_t *out_exception)` |
| `jsbay_local_get` | `jsbay_status_t jsbay_local_get(jsbay_scope_t scope, jsbay_local_t object, jsbay_utf8_t key, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_set` | `jsbay_status_t jsbay_local_set(jsbay_scope_t scope, jsbay_local_t object, jsbay_utf8_t key, jsbay_local_t value, jsbay_local_t *out_exception)` |
| `jsbay_local_has` | `jsbay_status_t jsbay_local_has(jsbay_scope_t scope, jsbay_local_t object, jsbay_utf8_t key, bool *out_has, jsbay_local_t *out_exception)` |
| `jsbay_local_delete` | `jsbay_status_t jsbay_local_delete(jsbay_scope_t scope, jsbay_local_t object, jsbay_utf8_t key, bool *out_deleted, jsbay_local_t *out_exception)` |
| `jsbay_local_keys` | `jsbay_status_t jsbay_local_keys(jsbay_scope_t scope, jsbay_local_t object, jsbay_local_t *out_array, jsbay_local_t *out_exception)` |
| `jsbay_local_instance_of` | `jsbay_status_t jsbay_local_instance_of(jsbay_scope_t scope, jsbay_local_t value, jsbay_local_t constructor, bool *out_result, jsbay_local_t *out_exception)` |
| `jsbay_local_get_index` | `jsbay_status_t jsbay_local_get_index(jsbay_scope_t scope, jsbay_local_t object, uint32_t index, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_set_index` | `jsbay_status_t jsbay_local_set_index(jsbay_scope_t scope, jsbay_local_t object, uint32_t index, jsbay_local_t value, jsbay_local_t *out_exception)` |
| `jsbay_local_call` | `jsbay_status_t jsbay_local_call(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, const jsbay_local_t *args, size_t argc, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_call_with_flags` | `jsbay_status_t jsbay_local_call_with_flags(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, const jsbay_local_t *args, size_t argc, uint32_t call_flags, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_call_0` | `jsbay_status_t jsbay_local_call_0(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_call_1` | `jsbay_status_t jsbay_local_call_1(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, jsbay_local_t a0, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_call_2` | `jsbay_status_t jsbay_local_call_2(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, jsbay_local_t a0, jsbay_local_t a1, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_call_3` | `jsbay_status_t jsbay_local_call_3(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, jsbay_local_t a0, jsbay_local_t a1, jsbay_local_t a2, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_call_4` | `jsbay_status_t jsbay_local_call_4(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, jsbay_local_t a0, jsbay_local_t a1, jsbay_local_t a2, jsbay_local_t a3, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_construct` | `jsbay_status_t jsbay_local_construct(jsbay_scope_t scope, jsbay_local_t function, const jsbay_local_t *args, size_t argc, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_new_json` | `jsbay_status_t jsbay_local_new_json(jsbay_scope_t scope, jsbay_utf8_t input, jsbay_local_t *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_to_json_into` | `jsbay_status_t jsbay_local_to_json_into(jsbay_scope_t scope, jsbay_local_t value, uint8_t *dst, size_t capacity, size_t *out_len, jsbay_local_t *out_exception)` |
| `jsbay_local_new_array_buffer` | `jsbay_status_t jsbay_local_new_array_buffer(jsbay_scope_t scope, const uint8_t *data, size_t len, jsbay_local_t *out_value)` |
| `jsbay_local_new_array_buffer_no_copy` | `jsbay_status_t jsbay_local_new_array_buffer_no_copy(jsbay_scope_t scope, void *bytes, size_t len, jsbay_bytes_deallocator_t deallocator, void *user_data, jsbay_local_t *out_value)` |
| `jsbay_local_copy_buffer_into` | `jsbay_status_t jsbay_local_copy_buffer_into(jsbay_scope_t scope, jsbay_local_t value, uint8_t *dst, size_t capacity, size_t *out_len, jsbay_local_t *out_exception)` |
| `jsbay_local_with_buffer_bytes` | `jsbay_status_t jsbay_local_with_buffer_bytes(jsbay_scope_t scope, jsbay_local_t value, jsbay_local_buffer_borrow_t callback, void *user_data, jsbay_local_t *out_exception)` |
| `jsbay_local_record_call_f64` | `jsbay_status_t jsbay_local_record_call_f64(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, const jsbay_key_t *keys, const double *values, size_t field_count, uint32_t call_flags, double *out_value, jsbay_local_t *out_exception)` |
| `jsbay_local_record_call_many_f64` | `jsbay_status_t jsbay_local_record_call_many_f64(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, const jsbay_key_t *keys, size_t field_count, const double *values, size_t run_count, size_t f64_stride, uint32_t call_flags, double *out_last, size_t *out_completed, jsbay_local_t *out_exception)` |
| `jsbay_local_call_many_f64` | `jsbay_status_t jsbay_local_call_many_f64(jsbay_scope_t scope, jsbay_local_t function, jsbay_local_t this_value, const double *args, size_t call_count, size_t argc_per_call, uint32_t call_flags, double *out_last, size_t *out_completed, jsbay_local_t *out_exception)` |
| `jsbay_engine_bind_local` | `jsbay_status_t jsbay_engine_bind_local(jsbay_engine_t engine, jsbay_utf8_t name, jsbay_local_callback_t callback, void *user_data, jsbay_host_finalize_t finalize, jsbay_value_t *out_function, jsbay_value_t *out_exception)` |
| `jsbay_engine_bind_local_f64` | `jsbay_status_t jsbay_engine_bind_local_f64(jsbay_engine_t engine, jsbay_utf8_t name, jsbay_local_f64_callback_t callback, void *user_data, jsbay_host_finalize_t finalize, jsbay_value_t *out_function, jsbay_value_t *out_exception)` |
| `jsbay_engine_attach_loop` | `jsbay_status_t jsbay_engine_attach_loop(jsbay_engine_t engine, jsbay_loop_schedule_t schedule, jsbay_loop_cancel_t cancel, void *user_data)` |
| `jsbay_engine_detach_loop` | `jsbay_status_t jsbay_engine_detach_loop(jsbay_engine_t engine)` |
| `jsbay_engine_loop_status` | `jsbay_status_t jsbay_engine_loop_status(jsbay_engine_t engine)` |
| `jsbay_engine_run_loop` | `jsbay_status_t jsbay_engine_run_loop(jsbay_engine_t engine)` |
| `jsbay_engine_stop_loop` | `jsbay_status_t jsbay_engine_stop_loop(jsbay_engine_t engine)` |
| `jsbay_engine_suspend` | `jsbay_status_t jsbay_engine_suspend(jsbay_engine_t engine)` |
| `jsbay_engine_resume` | `jsbay_status_t jsbay_engine_resume(jsbay_engine_t engine)` |
| `jsbay_engine_is_suspended` | `jsbay_status_t jsbay_engine_is_suspended(jsbay_engine_t engine, bool *out_suspended)` |
| `jsbay_engine_inspector_start` | `jsbay_status_t jsbay_engine_inspector_start(jsbay_engine_t engine, uint16_t port, uint16_t *out_port)` |
| `jsbay_engine_inspector_stop` | `jsbay_status_t jsbay_engine_inspector_stop(jsbay_engine_t engine)` |

### `include/jsbay_sync.h` (2)

| Function | Signature |
| --- | --- |
| `jsbay_sync_complete` | `jsbay_status_t jsbay_sync_complete(uint64_t request_id, jsbay_status_t outcome, jsbay_sync_payload_kind_t kind, jsbay_utf8_t data)` |
| `jsbay_engine_bind_sync` | `jsbay_status_t jsbay_engine_bind_sync(jsbay_engine_t engine, jsbay_utf8_t name, jsbay_native_sync_start_t start, void *user_data, jsbay_host_finalize_t finalize, uint64_t timeout_ms, jsbay_value_t *out_function, jsbay_value_t *out_exception)` |

### `include/jsbay_async.h` (4)

| Function | Signature |
| --- | --- |
| `jsbay_promise_create` | `jsbay_status_t jsbay_promise_create(jsbay_engine_t engine, uint64_t *out_request_id, jsbay_value_t *out_promise, jsbay_value_t *out_exception)` |
| `jsbay_promise_settle` | `jsbay_status_t jsbay_promise_settle(uint64_t request_id, jsbay_status_t outcome, jsbay_value_t value)` |
| `jsbay_async_complete` | `jsbay_status_t jsbay_async_complete(uint64_t request_id, jsbay_status_t outcome, jsbay_async_payload_kind_t kind, jsbay_utf8_t data)` |
| `jsbay_async_cancel` | `jsbay_status_t jsbay_async_cancel(uint64_t request_id)` |

### `include/jsbay_bytecode.h` (2)

| Function | Signature |
| --- | --- |
| `jsbay_engine_compile_bytecode` | `jsbay_status_t jsbay_engine_compile_bytecode(jsbay_engine_t engine, jsbay_utf8_t source, jsbay_utf8_t filename, jsbay_bytes_t *out_bytecode, jsbay_value_t *out_exception)` |
| `jsbay_engine_run_bytecode` | `jsbay_status_t jsbay_engine_run_bytecode(jsbay_engine_t engine, const uint8_t *bytecode, size_t bytecode_len, jsbay_value_t *out_value, jsbay_value_t *out_exception)` |
