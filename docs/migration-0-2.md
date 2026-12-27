# Migrating the C ABI from 0.1.5 to 0.2.0

**Recompile and relink every C consumer and binding.** Functions that kept their names changed parameter counts, widths, or return types. For example, `jsbay_engine_create` now takes two arguments and returns `jsbay_status_t`. Replacing the library alone leaves callers using the old ABI.

The upcoming 0.2.0 release uses the [C header in this tree](../include/jsbay.h). Rebuild foreign function declarations, callback types, and structure layouts from it. The version in `build.zig.zon` remains 0.1.5 until the release commit bumps it to 0.2.0 before publication.

| 0.1.5 | 0.2.0 |
| --- | --- |
| Caller-assigned `int instance_id` | Store the library-allocated `jsbay_engine_t` as an opaque 64-bit handle. Zero (`JSBAY_ENGINE_INVALID`) is invalid. |
| `jsbay_engine_create`, `jsbay_engine_create_with_limits`, `jsbay_engine_create_with_options` | Call `jsbay_engine_create(options, &engine)`. Pass `NULL` for defaults or initialize `jsbay_engine_options_t` with `struct_size = sizeof(*options)`, logging, limits, and other options as needed. |
| Manual `(id, generation)` pairs and generation-specific controls | Pass `engine` alone to submission, shutdown, interrupt, and destroy calls. Submission callbacks also receive a single handle. |
| `bool` success or `void` destroy | Check `status == JSBAY_OK` for calls that now return `jsbay_status_t`. Success is zero. Preserve distinct failure statuses. |
| `jsbay_available_backends` and create-time backend selection | Link one backend selected at build time with `-Dbackend=`. Query it with `jsbay_library_backend()`. The capabilities structure now contains `struct_size` and `flags`. |
| `jsbay_engine_list` returned a count. `jsbay_engine_is_destroyed` and `jsbay_engine_is_suspended` returned booleans. | Check status before reading outputs. On success, `jsbay_engine_list(handles, cap, &count)` writes the total live engine count to `count`, which may exceed `cap`. Read only the first `min(count, cap)` handles. Use `jsbay_engine_list(NULL, 0, &count)` to query the total alone. Use `jsbay_engine_is_destroyed(engine, &destroyed)` and `jsbay_engine_is_suspended(engine, &suspended)` for the boolean results. Initialize `struct_size` for version, capability, and snapshot queries. |
| `jsbay_engine_with_value_scope` and `jsbay_engine_with_generation_scope` | Use `jsbay_engine_with_access` for pinned owner-thread access. Use `jsbay_engine_with_turn` for a batch of local operations or `jsbay_engine_with_local_scope` for a local frame without an outer VM entry. Both local callbacks receive `jsbay_scope_t` and return a status. |
| `jsbay_value_new_*`, `jsbay_value_get`, `jsbay_value_call` | Use scoped `jsbay_local_*` operations such as `jsbay_local_new_object`, `jsbay_local_get`, and `jsbay_local_call`. Pass `scope` first. Use `JSBAY_LOCAL_BOOL`, `JSBAY_LOCAL_I32`, and `JSBAY_LOCAL_F64` for inline primitives. |
| `jsbay_engine_bind` | Register `jsbay_engine_bind_local`. The callback receives local arguments and writes a local result or exception. For JavaScript `undefined`, write `JSBAY_LOCAL_UNDEFINED` to `*out_value` and return `JSBAY_OK`. |
| Persistent intermediates | Use `jsbay_local_import` to bring a persistent value into scope. Keep a local past scope exit with `jsbay_local_retain`. Release each owned `jsbay_value_t` once with `jsbay_value_release` on the owner thread. |

## Extension headers

| Header | Change |
| --- | --- |
| [jsbay_async.h](../include/jsbay_async.h) | Pass `engine` to `jsbay_promise_create`. Settlement, completion, and cancellation still use the opaque request ID. |
| [jsbay_sync.h](../include/jsbay_sync.h) | `jsbay_engine_bind_sync` and its `jsbay_native_sync_start_t` callback take `jsbay_engine_t`. Pass the request ID and copied input to the completion thread. |
| [jsbay_bytecode.h](../include/jsbay_bytecode.h) | Pass `engine` to `jsbay_engine_compile_bytecode` and `jsbay_engine_run_bytecode`. Use trusted bytecode and free compiled bytes with `jsbay_free_bytes`. |

## Scoped property access

This owner-thread example creates an object, writes a property, and reads it back. Only the number leaves the turn. Local handles, including a thrown value, expire with the scope. To keep a thrown value, retain it before returning from the callback.

```c
#include "jsbay.h"

static jsbay_status_t read_answer(jsbay_scope_t scope, void *data) {
    const jsbay_utf8_t key = {(const uint8_t *)"answer", 6};
    jsbay_local_t object = 0, value = 0, exception = 0;
    jsbay_status_t status = jsbay_local_new_object(scope, &object);
    if (status != JSBAY_OK) return status;
    status = jsbay_local_set(scope, object, key, JSBAY_LOCAL_I32(42), &exception);
    if (status != JSBAY_OK) return status;
    status = jsbay_local_get(scope, object, key, &value, &exception);
    if (status != JSBAY_OK) return status;
    return jsbay_local_to_number(scope, value, (double *)data);
}

int main(void) {
    jsbay_engine_t engine = JSBAY_ENGINE_INVALID;
    if (jsbay_engine_create(NULL, &engine) != JSBAY_OK) return 1;
    double answer = 0;
    jsbay_status_t status = jsbay_engine_with_turn(engine, read_answer, &answer);
    if (jsbay_engine_destroy(engine) != JSBAY_OK) return 1;
    return status == JSBAY_OK && answer == 42 ? 0 : 1;
}
```

See the [API contract](api-contract.md) for ownership, thread rules, and shutdown.
