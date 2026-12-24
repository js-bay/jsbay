#include <atomic>
#include <cstdio>
#include <node_api.h>
#include <thread>
#include <utility>

#include "jsbay_node_embed.h"

namespace {
int host_instance_marker = 0;
struct State {
    napi_env env = nullptr;
    napi_ref engine = nullptr;
    bool close_on_log = false;
    bool report_destroy = false;
};
std::atomic<unsigned> logs{0};
std::atomic<unsigned> destroys{0};
std::atomic<unsigned> task_enters{0};
std::atomic<unsigned> task_leaves{0};
std::atomic<unsigned> close_attempts{0};
std::atomic<unsigned> destroy_during_log{0};
std::atomic<bool> log_active{false};
jsbay_value_t replacement_value = 0;
jsbay_engine_t replacement_engine = JSBAY_ENGINE_INVALID;

void cleanupReplacement(bool release_value_on_owner) {
    const jsbay_value_t value = replacement_value;
    const jsbay_engine_t eng = replacement_engine;
    replacement_value = 0;
    replacement_engine = JSBAY_ENGINE_INVALID;
    if (release_value_on_owner && value)
        (void)jsbay_value_release(value);
    if (eng != JSBAY_ENGINE_INVALID)
        (void)jsbay_engine_destroy(eng);
}

struct HandleDestroyRace {
    jsbay_engine_t engine;
    std::atomic<bool> callback_entered{false};
    std::atomic<bool> destroy_started{false};
    std::atomic<int> stale_scope_status{-1};
    std::atomic<bool> replacement_created{false};
};

void noopAccessScope(void *) {}

void handleDestroyCallback(void *opaque) {
    auto *race = static_cast<HandleDestroyRace *>(opaque);
    race->callback_entered.store(true);
    while (!race->destroy_started.load())
        std::this_thread::yield();
    jsbay_status_t status = JSBAY_OK;
    while (status == JSBAY_OK) {
        status = jsbay_engine_with_access(race->engine, noopAccessScope, nullptr);
        if (status == JSBAY_OK)
            std::this_thread::yield();
    }
    race->stale_scope_status.store(status);
    (void)jsbay_engine_destroy(race->engine);
}

struct EmbedReadNum { jsbay_value_t val; double out; jsbay_status_t st; };
jsbay_status_t readEmbedNumCb(jsbay_scope_t scope, void *ud) {
    auto *c = static_cast<EmbedReadNum *>(ud);
    jsbay_local_t local = 0;
    c->st = jsbay_local_import(scope, c->val, &local);
    if (c->st == JSBAY_OK) c->st = jsbay_local_to_number(scope, local, &c->out);
    return JSBAY_OK;
}
struct EmbedReadBool { jsbay_value_t val; bool out; jsbay_status_t st; };
jsbay_status_t readEmbedBoolCb(jsbay_scope_t scope, void *ud) {
    auto *c = static_cast<EmbedReadBool *>(ud);
    jsbay_local_t local = 0;
    c->st = jsbay_local_import(scope, c->val, &local);
    if (c->st == JSBAY_OK) c->st = jsbay_local_to_bool(scope, local, &c->out);
    return JSBAY_OK;
}
jsbay_status_t createReplacementNumCb(jsbay_scope_t scope, void *ud) {
    auto *out = static_cast<jsbay_value_t *>(ud);
    return jsbay_local_retain(scope, JSBAY_LOCAL_F64(42), out);
}

void destroyAndReplaceHandle(HandleDestroyRace *race) {
    while (!race->callback_entered.load())
        std::this_thread::yield();
    race->destroy_started.store(true);
    (void)jsbay_engine_destroy(race->engine);
    jsbay_engine_t next = JSBAY_ENGINE_INVALID;
    if (jsbay_engine_create(nullptr, &next) != JSBAY_OK)
        return;
    replacement_engine = next;
    if (jsbay_engine_with_turn(next, createReplacementNumCb, &replacement_value) == JSBAY_OK &&
        replacement_value)
        race->replacement_created.store(true);
    else {
        (void)jsbay_engine_destroy(next);
        replacement_engine = JSBAY_ENGINE_INVALID;
    }
}

void log(jsbay_engine_t, jsbay_log_level_t, const char *, void *data) {
    ++logs;
    auto *state = static_cast<State *>(data);
    if (state->close_on_log && state->engine) {
        ++close_attempts;
        state->close_on_log = false;
        napi_value engine = nullptr;
        log_active.store(true);
        if (napi_get_reference_value(state->env, state->engine, &engine) == napi_ok)
            jsbay_node_close(state->env, engine);
        log_active.store(false);
    }
}
void destroyed(void *data) {
    if (log_active.load())
        ++destroy_during_log;
    ++destroys;
    auto *state = static_cast<State *>(data);
    if (state->engine)
        napi_delete_reference(state->env, state->engine);
    if (state->report_destroy)
        std::fputs("JSBAY_NODE_EMBED_ENV_DESTROY\n", stdout);
    delete state;
}
void task(void *, bool entering) {
    if (entering)
        ++task_enters;
    else
        ++task_leaves;
}
napi_value createEngine(napi_env env, napi_callback_info, bool close_on_log,
                        bool report_destroy = false) {
    auto *state = new State{env, nullptr, close_on_log, report_destroy};
    napi_value engine = jsbay_node_create(env, log, state, destroyed);
    if (!engine) {
        delete state;
        return nullptr;
    }
    if (!jsbay_node_set_task_observer(env, engine, task, state)) {
        jsbay_node_close(env, engine);
        return nullptr;
    }
    if (napi_create_reference(env, engine, 1, &state->engine) != napi_ok) {
        jsbay_node_close(env, engine);
        napi_throw_error(env, nullptr, "could not retain embedded engine");
        return nullptr;
    }
    return engine;
}
napi_value create(napi_env env, napi_callback_info info) {
    return createEngine(env, info, false, false);
}
napi_value createCoreEngineBeforeEmbedded(napi_env env, napi_callback_info) {
    jsbay_engine_t eng = JSBAY_ENGINE_INVALID;
    if (jsbay_engine_create(nullptr, &eng) != JSBAY_OK) {
        napi_throw_error(env, nullptr, "could not create the core engine before embedded setup");
        return nullptr;
    }
    (void)jsbay_engine_destroy(eng);
    napi_value result;
    napi_get_boolean(env, true, &result);
    return result;
}
napi_value createCloseOnLog(napi_env env, napi_callback_info info) {
    return createEngine(env, info, true, false);
}
napi_value createUnclosed(napi_env env, napi_callback_info info) {
    return createEngine(env, info, false, true);
}
napi_value rawCloseOnLog(napi_env env, napi_callback_info) {
    auto *state = new State{env, nullptr, true, false};
    napi_value engine = jsbay_node_create(env, log, state, destroyed);
    if (!engine) {
        delete state;
        return nullptr;
    }
    if (napi_create_reference(env, engine, 1, &state->engine) != napi_ok) {
        jsbay_node_close(env, engine);
        napi_throw_error(env, nullptr, "could not retain embedded engine");
        return nullptr;
    }
    napi_value id_val = nullptr;
    jsbay_engine_t eng = JSBAY_ENGINE_INVALID;
    bool lossless = false;
    if (napi_get_named_property(env, engine, "id", &id_val) != napi_ok ||
        napi_get_value_bigint_uint64(env, id_val, &eng, &lossless) != napi_ok || !lossless) {
        jsbay_node_close(env, engine);
        napi_throw_error(env, nullptr, "could not read engine handle");
        return nullptr;
    }
    const char source[] = "console.info('raw close'); 13";
    const char filename[] = "raw-close.js";
    jsbay_value_t value = 0, exception = 0;
    jsbay_engine_evaluate(eng, {reinterpret_cast<const uint8_t *>(source), sizeof(source) - 1},
                          {reinterpret_cast<const uint8_t *>(filename), sizeof(filename) - 1},
                          nullptr, &value, &exception);
    if (value)
        (void)jsbay_value_release(value);
    if (exception)
        (void)jsbay_value_release(exception);
    napi_value output;
    napi_get_boolean(env, true, &output);
    return output;
}
napi_value destroyAndReplace(napi_env env, napi_callback_info info) {
    size_t count = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &count, args, nullptr, nullptr);
    jsbay_engine_t eng = JSBAY_ENGINE_INVALID;
    bool lossless = false;
    if (count != 1 || napi_get_value_bigint_uint64(env, args[0], &eng, &lossless) != napi_ok ||
        !lossless) {
        napi_throw_type_error(env, nullptr, "engine handle bigint is required");
        return nullptr;
    }
    (void)jsbay_engine_destroy(eng);
    jsbay_engine_t next = JSBAY_ENGINE_INVALID;
    if (jsbay_engine_create(nullptr, &next) != JSBAY_OK) {
        napi_throw_error(env, nullptr, "could not recreate the C ABI engine");
        return nullptr;
    }
    replacement_engine = next;
    if (jsbay_engine_with_turn(next, createReplacementNumCb, &replacement_value) != JSBAY_OK ||
        !replacement_value) {
        (void)jsbay_engine_destroy(next);
        replacement_engine = JSBAY_ENGINE_INVALID;
        napi_throw_error(env, nullptr, "could not create a replacement value");
        return nullptr;
    }
    napi_value result;
    napi_get_boolean(env, true, &result);
    return result;
}
napi_value raceDestroyAndReplace(napi_env env, napi_callback_info info) {
    size_t count = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &count, args, nullptr, nullptr);
    jsbay_engine_t eng = JSBAY_ENGINE_INVALID;
    bool lossless = false;
    if (count != 1 || napi_get_value_bigint_uint64(env, args[0], &eng, &lossless) != napi_ok ||
        !lossless) {
        napi_throw_type_error(env, nullptr, "engine handle bigint is required");
        return nullptr;
    }
    cleanupReplacement(false);
    HandleDestroyRace race{eng};
    std::thread worker;
    try {
        worker = std::thread(destroyAndReplaceHandle, &race);
    } catch (...) {
        napi_throw_error(env, nullptr, "could not start replacement thread");
        return nullptr;
    }
    const jsbay_status_t scope_status =
        jsbay_engine_with_access(eng, handleDestroyCallback, &race);
    if (scope_status != JSBAY_OK && !race.callback_entered.load())
        race.callback_entered.store(true);
    worker.join();
    const int stale_scope_status = race.stale_scope_status.load();
    const bool replacement_created = race.replacement_created.load();
    if (scope_status != JSBAY_OK || stale_scope_status != JSBAY_INSTANCE_NOT_FOUND ||
        !replacement_created) {
        std::fprintf(stderr,
                     "handle replacement race: scope=%d stale_scope=%d replacement=%d\n",
                     scope_status, stale_scope_status, replacement_created ? 1 : 0);
    }
    napi_value result;
    napi_get_boolean(env,
                     scope_status == JSBAY_OK && stale_scope_status == JSBAY_INSTANCE_NOT_FOUND &&
                         replacement_created,
                     &result);
    return result;
}
napi_value replacementValueIsAlive(napi_env env, napi_callback_info) {
    EmbedReadNum num{replacement_value, 0, JSBAY_STALE_VALUE};
    const jsbay_status_t status =
        replacement_value
            ? (jsbay_engine_with_turn(replacement_engine, readEmbedNumCb, &num) == JSBAY_OK ? num.st
                                                                                           : JSBAY_STALE_VALUE)
            : JSBAY_STALE_VALUE;
    const double number = num.out;
    const char source[] = "typeof globalThis.replacementProbe === 'undefined'";
    const char filename[] = "replacement-check.js";
    jsbay_value_t probe = 0, exception = 0;
    const jsbay_status_t probe_status = jsbay_engine_evaluate(
        replacement_engine, {reinterpret_cast<const uint8_t *>(source), sizeof(source) - 1},
        {reinterpret_cast<const uint8_t *>(filename), sizeof(filename) - 1}, nullptr, &probe,
        &exception);
    bool probe_is_untouched = false;
    if (probe_status == JSBAY_OK && probe) {
        EmbedReadBool b{probe, false, JSBAY_OK};
        if (jsbay_engine_with_turn(replacement_engine, readEmbedBoolCb, &b) == JSBAY_OK &&
            b.st == JSBAY_OK)
            probe_is_untouched = b.out;
    }
    if (probe)
        (void)jsbay_value_release(probe);
    if (exception)
        (void)jsbay_value_release(exception);
    cleanupReplacement(true);
    napi_value result;
    napi_get_boolean(env, status == JSBAY_OK && number == 42 && probe_is_untouched, &result);
    return result;
}
napi_value stats(napi_env env, napi_callback_info) {
    napi_value out, value;
    napi_create_object(env, &out);
    for (const auto &[name, counter] :
         {std::pair{"logs", &logs}, std::pair{"destroys", &destroys},
          std::pair{"taskEnters", &task_enters}, std::pair{"taskLeaves", &task_leaves},
          std::pair{"closeAttempts", &close_attempts},
          std::pair{"destroyDuringLog", &destroy_during_log}}) {
        napi_create_uint32(env, counter->load(), &value);
        napi_set_named_property(env, out, name, value);
    }
    return out;
}
napi_value init(napi_env env, napi_value exports) {
    napi_value value;
    napi_set_instance_data(env, &host_instance_marker, nullptr, nullptr);
    napi_create_function(
        env, "hostInstanceDataIntact", NAPI_AUTO_LENGTH,
        [](napi_env env, napi_callback_info) -> napi_value {
            void *data = nullptr;
            const bool intact =
                napi_get_instance_data(env, &data) == napi_ok && data == &host_instance_marker;
            napi_value result;
            napi_get_boolean(env, intact, &result);
            return result;
        },
        nullptr, &value);
    napi_set_named_property(env, exports, "hostInstanceDataIntact", value);
    napi_create_function(env, "createCoreEngineBeforeEmbedded", NAPI_AUTO_LENGTH,
                         createCoreEngineBeforeEmbedded, nullptr, &value);
    napi_set_named_property(env, exports, "createCoreEngineBeforeEmbedded", value);
    napi_create_function(env, "create", NAPI_AUTO_LENGTH, create, nullptr, &value);
    napi_set_named_property(env, exports, "create", value);
    napi_create_function(env, "createCloseOnLog", NAPI_AUTO_LENGTH, createCloseOnLog, nullptr,
                         &value);
    napi_set_named_property(env, exports, "createCloseOnLog", value);
    napi_create_function(env, "createUnclosed", NAPI_AUTO_LENGTH, createUnclosed, nullptr, &value);
    napi_set_named_property(env, exports, "createUnclosed", value);
    napi_create_function(env, "rawCloseOnLog", NAPI_AUTO_LENGTH, rawCloseOnLog, nullptr, &value);
    napi_set_named_property(env, exports, "rawCloseOnLog", value);
    napi_create_function(env, "destroyAndReplace", NAPI_AUTO_LENGTH, destroyAndReplace, nullptr,
                         &value);
    napi_set_named_property(env, exports, "destroyAndReplace", value);
    napi_create_function(env, "raceDestroyAndReplace", NAPI_AUTO_LENGTH, raceDestroyAndReplace,
                         nullptr, &value);
    napi_set_named_property(env, exports, "raceDestroyAndReplace", value);
    napi_create_function(env, "replacementValueIsAlive", NAPI_AUTO_LENGTH, replacementValueIsAlive,
                         nullptr, &value);
    napi_set_named_property(env, exports, "replacementValueIsAlive", value);
    napi_create_function(
        env, "replacementGenerationIsAlive", NAPI_AUTO_LENGTH,
        [](napi_env env, napi_callback_info) -> napi_value {
            jsbay_instance_snapshot_t snapshot{};
            snapshot.struct_size = sizeof(snapshot);
            const bool alive = replacement_engine != JSBAY_ENGINE_INVALID &&
                               jsbay_engine_snapshot(replacement_engine, &snapshot) == JSBAY_OK &&
                               snapshot.engine == replacement_engine;
            cleanupReplacement(false);
            napi_value result;
            napi_get_boolean(env, alive, &result);
            return result;
        },
        nullptr, &value);
    napi_set_named_property(env, exports, "replacementGenerationIsAlive", value);
    napi_create_function(
        env, "cleanupReplacement", NAPI_AUTO_LENGTH,
        [](napi_env env, napi_callback_info) -> napi_value {
            cleanupReplacement(false);
            napi_value result;
            napi_get_undefined(env, &result);
            return result;
        },
        nullptr, &value);
    napi_set_named_property(env, exports, "cleanupReplacement", value);
    napi_create_function(env, "stats", NAPI_AUTO_LENGTH, stats, nullptr, &value);
    napi_set_named_property(env, exports, "stats", value);
    return exports;
}
} // namespace

NAPI_MODULE(NODE_GYP_MODULE_NAME, init)
