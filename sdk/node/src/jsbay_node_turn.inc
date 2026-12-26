// Node.js N-API TurnScope adapter and entrypoints.
#include "../../common/jsbay_turn_common.h"

static Engine *engineWithArgs(napi_env env, napi_callback_info info, size_t *count,
                              napi_value *args, size_t capacity);
static void finalizeBinding(void *opaque);

static inline napi_value napiTurnThrowStatus(napi_env env, jsbay_status_t status) {
    return throwStatus(env, status);
}

static napi_value napiTurnThrowGuestException(napi_env env, Engine *engine, jsbay_scope_t scope,
                                              jsbay_local_t lex) {
    jsbay_value_t retained = 0;
    const jsbay_status_t st = jsbay_local_retain(scope, lex, &retained);
    if (st != JSBAY_OK)
        return throwStatus(env, st);
    napi_value reason = guestFailure(engine, JSBAY_EXCEPTION, retained);
    if (retained)
        jsbay_value_release(retained);
    napi_throw(env, reason);
    return nullptr;
}

static inline bool napiTurnReadBytes(napi_env env, napi_value value, const uint8_t **data,
                                     size_t *len) {
    return bytes(env, value, data, len);
}

static constexpr uint32_t TURN_KEY_TOKEN_LIMIT = (1U << 25);

static inline uint32_t allocTurnKeyToken() {
    static std::atomic<uint32_t> next_token{1};
    uint32_t cur = next_token.load(std::memory_order_relaxed);
    while (cur < TURN_KEY_TOKEN_LIMIT) {
        if (next_token.compare_exchange_weak(cur, cur + 1, std::memory_order_relaxed))
            return cur;
    }
    return 0;
}

static inline napi_value napiTurnWrapRetained(napi_env env, Engine *engine,
                                              jsbay_value_t retained) {
    (void)env;
    return makeNodeValue(engine, retained);
}

static inline bool napiTurnUnwrapRetained(napi_env env, Engine *engine, napi_value value,
                                          jsbay_value_t *out_handle) {
    NodeValueState *state = requireNodeValue(env, value);
    if (!state)
        return false;
    if (state->engine != engine) {
        throwStatus(env, JSBAY_INVALID_ARGUMENT);
        return false;
    }
    *out_handle = state->value;
    return true;
}

#include "../../common/jsbay_napi_turn.inc"

static inline void releaseTurnScopeResources(Engine *engine) {
    releaseTurnScopeResources(engine, !engine->environment_cleaning_up);
}

static napi_value withTurn(napi_env env, napi_callback_info info) {
    size_t count = 1;
    napi_value args[1];
    Engine *engine = engineWithArgs(env, info, &count, args, 1);
    if (!engine)
        return nullptr;
    napi_valuetype type = napi_undefined;
    if (count < 1 || napi_typeof(env, args[0], &type) != napi_ok || type != napi_function)
        return throwText(env, "withTurn requires callback function");
    Operation operation(engine);
    napi_value scope_obj = ensureTurnScopeObject(engine);
    if (!scope_obj)
        return throwStatus(env, JSBAY_OUT_OF_MEMORY);
    uint64_t next_gen = 0;
    if (!allocTurnGen(&next_gen))
        return throwStatus(env, JSBAY_OUT_OF_MEMORY);
    napi_value fn_out = nullptr;
    napi_value cb_fn = args[0];
    napi_value pending_err = nullptr;
    const jsbay_status_t status = runInTurn(engine->id, [&](jsbay_scope_t scope) -> jsbay_status_t {
        TurnScopeGuard guard(engine, scope, next_gen);
        if (napi_call_function(env, scope_obj, cb_fn, 1, &scope_obj, &fn_out) != napi_ok) {
            bool has_exc = false;
            if (napi_is_exception_pending(env, &has_exc) == napi_ok && has_exc)
                (void)napi_get_and_clear_last_exception(env, &pending_err);
        }
        return JSBAY_OK;
    });
    if (pending_err) {
        napi_throw(env, pending_err);
        return nullptr;
    }
    if (status != JSBAY_OK)
        return throwStatus(env, status);
    return fn_out ? fn_out : undefined(env);
}

static napi_value createKey(napi_env env, napi_callback_info info) {
    size_t count = 1;
    napi_value args[1];
    Engine *engine = engineWithArgs(env, info, &count, args, 1);
    if (!engine)
        return nullptr;
    Utf8Stack<256> name;
    if (count < 1 || !name.read(env, args[0]))
        return napiTurnThrowStatus(env, JSBAY_INVALID_ARGUMENT);
    Operation operation(engine);
    jsbay_key_t key = 0;
    const jsbay_status_t st = jsbay_key_create(engine->id, name.utf8(), &key);
    if (st != JSBAY_OK)
        return throwStatus(env, st);
    const size_t idx = engine->turn_keys.size();
    if (idx > 0x0FFFFFFFULL) {
        (void)jsbay_key_release(key);
        return throwStatus(env, JSBAY_OUT_OF_MEMORY);
    }
    if (engine->turn_key_token == 0) {
        const uint32_t token = allocTurnKeyToken();
        if (token == 0) {
            (void)jsbay_key_release(key);
            return throwStatus(env, JSBAY_OUT_OF_MEMORY);
        }
        engine->turn_key_token = token;
    }
    engine->turn_keys.push_back(key);
    const uint64_t packed =
        (static_cast<uint64_t>(engine->turn_key_token) << 28) | static_cast<uint64_t>(idx);
    napi_value out = nullptr;
    napi_create_double(env, static_cast<double>(packed), &out);
    return out;
}

static napi_value releaseKey(napi_env env, napi_callback_info info) {
    size_t count = 1;
    napi_value args[1];
    Engine *engine = engineWithArgs(env, info, &count, args, 1);
    if (!engine)
        return nullptr;
    size_t idx = 0;
    jsbay_status_t decode_st = JSBAY_OK;
    if (count < 1 || !decodeTurnKey(engine, env, args[0], &idx, &decode_st))
        return throwStatus(env, count < 1 ? JSBAY_INVALID_ARGUMENT : decode_st);
    if (engine->turn_keys[idx]) {
        const jsbay_status_t st = jsbay_key_release(engine->turn_keys[idx]);
        engine->turn_keys[idx] = 0;
        if (st != JSBAY_OK)
            return throwStatus(env, st);
    }
    return undefined(env);
}

static inline bool readOptU32Prop(napi_env env, napi_value obj, const char *name, uint32_t def,
                                  uint32_t *out) {
    bool has = false;
    if (napi_has_named_property(env, obj, name, &has) != napi_ok)
        return false;
    if (!has) {
        *out = def;
        return true;
    }
    napi_value val = nullptr;
    napi_valuetype t = napi_undefined;
    if (napi_get_named_property(env, obj, name, &val) != napi_ok ||
        napi_typeof(env, val, &t) != napi_ok)
        return false;
    if (t == napi_undefined) {
        *out = def;
        return true;
    }
    return napi_get_value_uint32(env, val, out) == napi_ok;
}

static jsbay_status_t localHostCallImpl(jsbay_scope_t scope, void *opaque, jsbay_local_t this_val,
                                        size_t argc, const jsbay_local_t *argv,
                                        jsbay_local_t *out_value, jsbay_local_t *out_exception) {
    auto *binding = static_cast<Binding *>(opaque);
    Engine *engine = binding ? binding->engine : nullptr;
    if (!engine || engine->closed)
        return JSBAY_INSTANCE_NOT_FOUND;
    napi_env env = engine->env;
    napi_handle_scope hscope = nullptr;
    if (napi_open_handle_scope(env, &hscope) != napi_ok)
        return JSBAY_OUT_OF_MEMORY;
    Operation operation(engine);
    uint64_t next_gen = 0;
    if (!allocTurnGen(&next_gen)) {
        napi_close_handle_scope(env, hscope);
        return JSBAY_OUT_OF_MEMORY;
    }
    TurnScopeGuard guard(engine, scope, next_gen);
    napi_value cb = nullptr, scope_obj = ensureTurnScopeObject(engine);
    if (!scope_obj || napi_get_reference_value(env, binding->callback, &cb) != napi_ok || !cb) {
        napi_close_handle_scope(env, hscope);
        return JSBAY_INSTANCE_NOT_FOUND;
    }
    int64_t this_slot = 0;
    if (packTurnSlot(engine, this_val, &this_slot) != JSBAY_OK) {
        napi_close_handle_scope(env, hscope);
        return JSBAY_OUT_OF_MEMORY;
    }
    napi_value stack_args[10];
    std::vector<napi_value> heap_args;
    napi_value *cb_args = stack_args;
    if (argc + 2 > 10) {
        heap_args.resize(argc + 2);
        cb_args = heap_args.data();
    }
    cb_args[0] = scope_obj;
    napi_create_double(env, static_cast<double>(this_slot), &cb_args[1]);
    for (size_t i = 0; i < argc; ++i) {
        int64_t arg_slot = 0;
        if (packTurnSlot(engine, argv[i], &arg_slot) != JSBAY_OK) {
            napi_close_handle_scope(env, hscope);
            return JSBAY_OUT_OF_MEMORY;
        }
        napi_create_double(env, static_cast<double>(arg_slot), &cb_args[2 + i]);
    }
    napi_value result = nullptr;
    const napi_status called = napi_call_function(env, scope_obj, cb, argc + 2, cb_args, &result);
    if (called != napi_ok) {
        napi_value exc = nullptr;
        bool pending = false;
        if (napi_is_exception_pending(env, &pending) == napi_ok && pending &&
            napi_get_and_clear_last_exception(env, &exc) == napi_ok && exc) {
            napi_value str_val = nullptr;
            Utf8Stack<256> msg;
            if (napi_coerce_to_string(env, exc, &str_val) == napi_ok && msg.read(env, str_val)) {
                (void)jsbay_local_new_error(scope, msg.utf8(), out_exception);
            } else {
                (void)jsbay_local_new_error(scope, text("host callback threw"), out_exception);
            }
            napi_close_handle_scope(env, hscope);
            return *out_exception ? JSBAY_EXCEPTION : JSBAY_INVALID_ARGUMENT;
        }
        napi_close_handle_scope(env, hscope);
        return JSBAY_INVALID_ARGUMENT;
    }
    napi_valuetype rtype = napi_undefined;
    if (napi_typeof(env, result, &rtype) != napi_ok) {
        napi_close_handle_scope(env, hscope);
        return JSBAY_INVALID_ARGUMENT;
    }
    if (rtype == napi_undefined) {
        *out_value = JSBAY_LOCAL_UNDEFINED;
        napi_close_handle_scope(env, hscope);
        return JSBAY_OK;
    }
    if (rtype == napi_boolean) {
        bool flag = false;
        napi_get_value_bool(env, result, &flag);
        *out_value = flag ? JSBAY_LOCAL_TRUE : JSBAY_LOCAL_FALSE;
        napi_close_handle_scope(env, hscope);
        return JSBAY_OK;
    }
    if (rtype == napi_number) {
        double raw_num = 0.0;
        if (napi_get_value_double(env, result, &raw_num) == napi_ok) {
            jsbay_local_t local = 0;
            jsbay_status_t slot_st = JSBAY_OK;
            if (resolveTurnSlotDouble(engine, raw_num, &local, &slot_st)) {
                *out_value = local;
                napi_close_handle_scope(env, hscope);
                return JSBAY_OK;
            }
        }
    }
    (void)jsbay_local_new_error(
        scope, text("bindLocal callback must return a live TurnSlot, boolean, or undefined"),
        out_exception);
    napi_close_handle_scope(env, hscope);
    return *out_exception ? JSBAY_EXCEPTION : JSBAY_INVALID_ARGUMENT;
}

static napi_value bindLocalMethod(napi_env env, napi_callback_info info) {
    size_t count = 2;
    napi_value args[2];
    Engine *engine = engineWithArgs(env, info, &count, args, 2);
    if (!engine)
        return nullptr;
    Utf8Stack<256> name;
    napi_valuetype type = napi_undefined;
    if (count < 2 || !name.read(env, args[0]) || napi_typeof(env, args[1], &type) != napi_ok ||
        type != napi_function)
        return throwText(env, "bindLocal requires name and callback");
    Operation operation(engine);
    auto *binding = new Binding{engine, nullptr, false};
    if (napi_create_reference(env, args[1], 1, &binding->callback) != napi_ok) {
        delete binding;
        return throwText(env, "could not retain callback");
    }
    jsbay_value_t function = 0, exception = 0;
    const jsbay_status_t status =
        jsbay_engine_bind_local(engine->id, name.utf8(), localHostCallImpl, binding,
                                finalizeBinding, &function, &exception);
    if (function)
        jsbay_value_release(function);
    if (status != JSBAY_OK) {
        finalizeBinding(binding);
        if (exception)
            jsbay_value_release(exception);
        return throwStatus(env, status);
    }
    return undefined(env);
}

