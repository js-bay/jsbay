// 2nd-generation TurnScope, PropertyKey, and bindLocal fast paths for Node.js N-API.

static Engine *engineWithArgs(napi_env env, napi_callback_info info, size_t *count,
                              napi_value *args, size_t capacity);
static void finalizeBinding(void *opaque);

static constexpr int32_t TURN_SLOT_UNDEFINED = -1;
static constexpr int32_t TURN_SLOT_NULL = -2;
static constexpr int32_t TURN_SLOT_TRUE = -3;
static constexpr int32_t TURN_SLOT_FALSE = -4;

template <size_t Cap = 512> struct Utf8Stack {
    char stack[Cap];
    std::string heap;
    const char *ptr = nullptr;
    size_t len = 0;

    bool read(napi_env env, napi_value input) {
        size_t copied = 0;
        if (napi_get_value_string_utf8(env, input, stack, sizeof(stack), &copied) != napi_ok)
            return false;
        // Guard against up to 4-byte UTF-8 truncation at buffer boundary before trusting stack length.
        if (copied + 4 < sizeof(stack)) {
            ptr = stack;
            len = copied;
            return true;
        }
        size_t full = 0;
        if (napi_get_value_string_utf8(env, input, nullptr, 0, &full) != napi_ok)
            return false;
        if (full < sizeof(stack)) {
            ptr = stack;
            len = full;
            return true;
        }
        heap.resize(full);
        if (napi_get_value_string_utf8(env, input, heap.data(), full + 1, &copied) != napi_ok)
            return false;
        ptr = heap.data();
        len = full;
        return true;
    }

    jsbay_utf8_t utf8() const {
        return {reinterpret_cast<const uint8_t *>(ptr ? ptr : ""), len};
    }
};

static constexpr uint64_t TURN_GEN_LIMIT = (1ULL << 37);

static inline bool allocTurnGen(uint64_t *out_gen) {
    static std::atomic<uint64_t> next_global_gen{1};
    uint64_t cur = next_global_gen.load(std::memory_order_relaxed);
    while (cur < TURN_GEN_LIMIT) {
        if (next_global_gen.compare_exchange_weak(cur, cur + 1, std::memory_order_relaxed)) {
            *out_gen = cur;
            return true;
        }
    }
    return false;
}

struct TurnScopeGuard {
    Engine *engine;
    jsbay_scope_t prev_scope;
    uint64_t prev_gen;
    uint64_t prev_mark_gen;
    size_t prev_base;
    size_t prev_marks_base;
    size_t prev_slots_size;
    size_t prev_marks_size;
    int64_t prev_global_slot;

    TurnScopeGuard(Engine *e, jsbay_scope_t scope, uint64_t gen)
        : engine(e), prev_scope(e->active_turn_scope), prev_gen(e->active_turn_gen),
          prev_mark_gen(e->active_mark_gen), prev_base(e->active_turn_base),
          prev_marks_base(e->active_marks_base), prev_slots_size(e->turn_slots.size()),
          prev_marks_size(e->turn_marks.size()), prev_global_slot(e->active_global_slot) {
        e->active_turn_scope = scope;
        e->active_turn_gen = gen;
        e->active_mark_gen = gen;
        e->active_turn_base = prev_slots_size;
        e->active_marks_base = prev_marks_size;
        e->active_global_slot = 0;
    }

    ~TurnScopeGuard() {
        engine->turn_slots.resize(prev_slots_size);
        engine->turn_marks.resize(prev_marks_size);
        engine->active_turn_scope = prev_scope;
        engine->active_turn_gen = prev_gen;
        engine->active_mark_gen = prev_mark_gen;
        engine->active_turn_base = prev_base;
        engine->active_marks_base = prev_marks_base;
        engine->active_global_slot = prev_global_slot;
    }
};

static inline void invalidateTurnScopeHandle(Engine *engine) {
    if (engine && engine->turn_scope_handle)
        engine->turn_scope_handle->engine = nullptr;
}

static void releaseTurnScopeResources(Engine *engine) {
    invalidateTurnScopeHandle(engine);
    if (engine->turn_scope_ref && !engine->environment_cleaning_up)
        (void)napi_delete_reference(engine->env, engine->turn_scope_ref);
    engine->turn_scope_ref = nullptr;
}

static void releaseTurnKeys(Engine *engine) {
    for (auto &key : engine->turn_keys) {
        if (key) {
            (void)jsbay_key_release(key);
            key = 0;
        }
    }
    engine->turn_keys.clear();
}

static inline napi_value throwTurnStatus(napi_env env, jsbay_status_t status) {
    return throwStatus(env, status);
}

static napi_value throwTurnGuestException(Engine *engine, jsbay_scope_t scope, jsbay_local_t lex) {
    jsbay_value_t retained = 0;
    if (lex)
        (void)jsbay_local_retain(scope, lex, &retained);
    napi_value reason = guestFailure(engine, JSBAY_EXCEPTION, retained);
    if (retained)
        jsbay_value_release(retained);
    napi_throw(engine->env, reason);
    return nullptr;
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

static inline jsbay_status_t packTurnSlot(Engine *engine, jsbay_local_t local, int64_t *out_slot) {
    if (local == JSBAY_LOCAL_UNDEFINED) {
        *out_slot = TURN_SLOT_UNDEFINED;
        return JSBAY_OK;
    }
    if (local == JSBAY_LOCAL_NULL) {
        *out_slot = TURN_SLOT_NULL;
        return JSBAY_OK;
    }
    if (local == JSBAY_LOCAL_TRUE) {
        *out_slot = TURN_SLOT_TRUE;
        return JSBAY_OK;
    }
    if (local == JSBAY_LOCAL_FALSE) {
        *out_slot = TURN_SLOT_FALSE;
        return JSBAY_OK;
    }
    const size_t idx = engine->turn_slots.size();
    if (idx >= 0x10000U)
        return JSBAY_OUT_OF_MEMORY;
    const uint64_t gen = engine->active_turn_gen;
    if (gen == 0 || gen >= TURN_GEN_LIMIT)
        return JSBAY_OUT_OF_MEMORY;
    engine->turn_slots.push_back({local, gen});
    const uint64_t packed = (gen << 16) | static_cast<uint64_t>(idx);
    *out_slot = static_cast<int64_t>(packed);
    return JSBAY_OK;
}

static inline napi_value pushTurnSlotValue(Engine *engine, jsbay_local_t local) {
    int64_t slot = 0;
    const jsbay_status_t st = packTurnSlot(engine, local, &slot);
    if (st != JSBAY_OK)
        return throwTurnStatus(engine->env, st);
    napi_value out = nullptr;
    napi_create_double(engine->env, static_cast<double>(slot), &out);
    return out;
}

static inline bool resolveTurnSlotDouble(Engine *engine, double raw, jsbay_local_t *out,
                                         jsbay_status_t *out_status) {
    if (!std::isfinite(raw) || std::floor(raw) != raw) {
        *out_status = JSBAY_INVALID_ARGUMENT;
        return false;
    }
    if (raw < 0.0) {
        if (raw == static_cast<double>(TURN_SLOT_UNDEFINED)) {
            *out = JSBAY_LOCAL_UNDEFINED;
            return true;
        }
        if (raw == static_cast<double>(TURN_SLOT_NULL)) {
            *out = JSBAY_LOCAL_NULL;
            return true;
        }
        if (raw == static_cast<double>(TURN_SLOT_TRUE)) {
            *out = JSBAY_LOCAL_TRUE;
            return true;
        }
        if (raw == static_cast<double>(TURN_SLOT_FALSE)) {
            *out = JSBAY_LOCAL_FALSE;
            return true;
        }
        *out_status = JSBAY_STALE_VALUE;
        return false;
    }
    if (raw > 9007199254740991.0) {
        *out_status = JSBAY_INVALID_ARGUMENT;
        return false;
    }
    const uint64_t u = static_cast<uint64_t>(raw);
    const uint64_t gen = u >> 16;
    const size_t idx = static_cast<size_t>(u & 0xFFFFU);
    if (gen == 0 || gen >= TURN_GEN_LIMIT || idx < engine->active_turn_base ||
        idx >= engine->turn_slots.size() || engine->turn_slots[idx].gen != gen) {
        *out_status = JSBAY_STALE_VALUE;
        return false;
    }
    *out = engine->turn_slots[idx].local;
    return true;
}

static inline bool resolveTurnSlot(Engine *engine, napi_env env, napi_value input,
                                   jsbay_local_t *out) {
    double raw = 0.0;
    if (napi_get_value_double(env, input, &raw) != napi_ok) {
        throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
        return false;
    }
    jsbay_status_t st = JSBAY_OK;
    if (!resolveTurnSlotDouble(engine, raw, out, &st)) {
        throwTurnStatus(env, st);
        return false;
    }
    return true;
}

static inline bool decodeTurnKey(Engine *engine, napi_env env, napi_value input, size_t *out_idx,
                                 jsbay_status_t *out_status) {
    double raw = -1.0;
    if (napi_get_value_double(env, input, &raw) != napi_ok || !std::isfinite(raw) || raw < 0.0 ||
        raw > 9007199254740991.0 || std::floor(raw) != raw) {
        *out_status = JSBAY_INVALID_ARGUMENT;
        return false;
    }
    const uint64_t packed = static_cast<uint64_t>(raw);
    const uint32_t token = static_cast<uint32_t>(packed >> 28);
    const size_t idx = static_cast<size_t>(packed & 0x0FFFFFFFULL);
    if (token == 0 || token != engine->turn_key_token || idx >= engine->turn_keys.size()) {
        *out_status = JSBAY_INVALID_ARGUMENT;
        return false;
    }
    *out_idx = idx;
    return true;
}

static inline bool resolveTurnKey(Engine *engine, napi_env env, napi_value input,
                                  jsbay_key_t *out) {
    size_t idx = 0;
    jsbay_status_t st = JSBAY_OK;
    if (!decodeTurnKey(engine, env, input, &idx, &st)) {
        throwTurnStatus(env, st);
        return false;
    }
    const jsbay_key_t key = engine->turn_keys[idx];
    if (!key) {
        throwTurnStatus(env, JSBAY_STALE_VALUE);
        return false;
    }
    *out = key;
    return true;
}

static inline bool readFloat64Slice(napi_env env, napi_value input, std::vector<double> *heap_vals,
                                    double *stack_vals, size_t stack_cap, const double **out_ptr,
                                    size_t *out_len, bool copy_if_typed = false) {
    bool is_ta = false;
    (void)napi_is_typedarray(env, input, &is_ta);
    if (is_ta) {
        napi_typedarray_type ttype;
        void *raw = nullptr;
        size_t offset = 0;
        napi_value buf = nullptr;
        if (napi_get_typedarray_info(env, input, &ttype, out_len, &raw, &buf, &offset) != napi_ok ||
            ttype != napi_float64_array)
            return false;
        if (!copy_if_typed || *out_len == 0) {
            *out_ptr = static_cast<const double *>(raw);
            return true;
        }
        double *dst = stack_vals;
        if (*out_len > stack_cap) {
            heap_vals->resize(*out_len);
            dst = heap_vals->data();
        }
        std::memcpy(dst, raw, *out_len * sizeof(double));
        *out_ptr = dst;
        return true;
    }
    uint32_t arr_len = 0;
    if (napi_get_array_length(env, input, &arr_len) != napi_ok)
        return false;
    *out_len = arr_len;
    double *dst = stack_vals;
    if (*out_len > stack_cap) {
        heap_vals->resize(*out_len);
        dst = heap_vals->data();
    }
    for (uint32_t i = 0; i < arr_len; ++i) {
        napi_value elem = nullptr;
        if (napi_get_element(env, input, i, &elem) != napi_ok ||
            napi_get_value_double(env, elem, &dst[i]) != napi_ok)
            return false;
    }
    *out_ptr = dst;
    return true;
}

static inline bool readTurnSlotArray(Engine *engine, napi_env env, napi_value input,
                                     std::vector<jsbay_local_t> *heap_slots,
                                     jsbay_local_t *stack_slots, size_t stack_cap,
                                     const jsbay_local_t **out_ptr, size_t *out_len) {
    uint32_t arr_len = 0;
    if (napi_get_array_length(env, input, &arr_len) != napi_ok)
        return false;
    *out_len = arr_len;
    jsbay_local_t *dst = stack_slots;
    if (*out_len > stack_cap) {
        heap_slots->resize(*out_len);
        dst = heap_slots->data();
    }
    for (uint32_t i = 0; i < arr_len; ++i) {
        napi_value elem = nullptr;
        if (napi_get_element(env, input, i, &elem) != napi_ok ||
            !resolveTurnSlot(engine, env, elem, &dst[i]))
            return false;
    }
    *out_ptr = dst;
    return true;
}

static inline Engine *requireActiveTurn(napi_env env, napi_callback_info info, size_t *argc,
                                        napi_value *argv) {
    void *raw_data = nullptr;
    if (napi_get_cb_info(env, info, argc, argv, nullptr, &raw_data) != napi_ok)
        return nullptr;
    auto *handle = static_cast<TurnScopeHandle *>(raw_data);
    Engine *engine = handle ? handle->engine : nullptr;
    if (!engine || engine->closed) {
        throwTurnStatus(env, JSBAY_INSTANCE_NOT_FOUND);
        return nullptr;
    }
    if (engine->owner != std::this_thread::get_id()) {
        throwTurnStatus(env, JSBAY_WRONG_THREAD);
        return nullptr;
    }
    if (!engine->active_turn_scope) {
        throwTurnStatus(env, JSBAY_STALE_VALUE);
        return nullptr;
    }
    return engine;
}

static napi_value turnScopeGlobal(napi_env env, napi_callback_info info) {
    size_t argc = 0;
    Engine *engine = requireActiveTurn(env, info, &argc, nullptr);
    if (!engine)
        return nullptr;
    if (engine->active_global_slot != 0) {
        napi_value out = nullptr;
        napi_create_double(env, static_cast<double>(engine->active_global_slot), &out);
        return out;
    }
    jsbay_local_t local = 0;
    const jsbay_status_t st = jsbay_local_global(engine->active_turn_scope, &local);
    if (st != JSBAY_OK)
        return throwTurnStatus(env, st);
    int64_t slot = 0;
    const jsbay_status_t pack_st = packTurnSlot(engine, local, &slot);
    if (pack_st != JSBAY_OK)
        return throwTurnStatus(env, pack_st);
    engine->active_global_slot = slot;
    napi_value out = nullptr;
    napi_create_double(env, static_cast<double>(slot), &out);
    return out;
}

static napi_value turnScopeNewObject(napi_env env, napi_callback_info info) {
    size_t argc = 0;
    Engine *engine = requireActiveTurn(env, info, &argc, nullptr);
    if (!engine)
        return nullptr;
    jsbay_local_t local = 0;
    const jsbay_status_t st = jsbay_local_new_object(engine->active_turn_scope, &local);
    return st == JSBAY_OK ? pushTurnSlotValue(engine, local) : throwTurnStatus(env, st);
}

static napi_value turnScopeNewArray(napi_env env, napi_callback_info info) {
    size_t argc = 0;
    Engine *engine = requireActiveTurn(env, info, &argc, nullptr);
    if (!engine)
        return nullptr;
    jsbay_local_t local = 0;
    const jsbay_status_t st = jsbay_local_new_array(engine->active_turn_scope, &local);
    return st == JSBAY_OK ? pushTurnSlotValue(engine, local) : throwTurnStatus(env, st);
}

static napi_value turnScopeNumber(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    double value = 0;
    if (argc < 1 || napi_get_value_double(env, argv[0], &value) != napi_ok)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    return pushTurnSlotValue(engine, JSBAY_LOCAL_F64(value));
}

static napi_value turnScopeInt32(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    int32_t value = 0;
    if (argc < 1 || napi_get_value_int32(env, argv[0], &value) != napi_ok)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    return pushTurnSlotValue(engine, JSBAY_LOCAL_I32(value));
}

static napi_value turnScopeBool(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    bool value = false;
    if (argc < 1 || napi_get_value_bool(env, argv[0], &value) != napi_ok)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    napi_value out = nullptr;
    napi_create_int32(env, value ? TURN_SLOT_TRUE : TURN_SLOT_FALSE, &out);
    return out;
}

static napi_value turnScopeString(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    Utf8Stack<512> str;
    if (argc < 1 || !str.read(env, argv[0]))
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    jsbay_local_t local = 0;
    const jsbay_status_t st = jsbay_local_new_string(engine->active_turn_scope, str.utf8(), &local);
    return st == JSBAY_OK ? pushTurnSlotValue(engine, local) : throwTurnStatus(env, st);
}

static napi_value turnScopeNewJson(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    Utf8Stack<512> json;
    if (argc < 1 || !json.read(env, argv[0]))
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    jsbay_local_t local = 0, lex = 0;
    const jsbay_status_t st =
        jsbay_local_new_json(engine->active_turn_scope, json.utf8(), &local, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, local);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeCallWithDefaultThis(napi_env env, napi_callback_info info) {
    size_t argc = 0;
    if (napi_get_cb_info(env, info, &argc, nullptr, nullptr, nullptr) != napi_ok)
        return nullptr;
    napi_value stack_argv[10];
    std::vector<napi_value> heap_argv;
    napi_value *argv = stack_argv;
    if (argc > 10) {
        heap_argv.resize(argc);
        argv = heap_argv.data();
    }
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t fn = 0, out = 0, lex = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &fn))
        return nullptr;
    const size_t call_argc = argc - 1;
    jsbay_local_t stack_args[8];
    std::vector<jsbay_local_t> heap_args;
    jsbay_local_t *call_args = stack_args;
    if (call_argc > 8) {
        heap_args.resize(call_argc);
        call_args = heap_args.data();
    }
    for (size_t i = 0; i < call_argc; ++i) {
        if (!resolveTurnSlot(engine, env, argv[1 + i], &call_args[i]))
            return nullptr;
    }
    const jsbay_status_t st = jsbay_local_call_with_flags(
        engine->active_turn_scope, fn, JSBAY_LOCAL_UNDEFINED, call_argc ? call_args : nullptr,
        call_argc, JSBAY_CALL_FLAG_SLOPPY_THIS, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeRecordCallNumber(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value argv[5];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t fn = 0, this_val = 0, lex = 0;
    if (argc < 4 || !resolveTurnSlot(engine, env, argv[0], &fn) ||
        !resolveTurnSlot(engine, env, argv[1], &this_val))
        return nullptr;
    uint32_t klen = 0, vlen = 0;
    if (napi_get_array_length(env, argv[2], &klen) != napi_ok || klen > 16)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    bool is_ta = false;
    (void)napi_is_typedarray(env, argv[3], &is_ta);
    jsbay_key_t keys_buf[16];
    double vals_buf[16];
    const double *vals_ptr = vals_buf;
    if (is_ta) {
        napi_typedarray_type ttype;
        size_t ta_len = 0, offset = 0;
        void *raw = nullptr;
        napi_value buf = nullptr;
        if (napi_get_typedarray_info(env, argv[3], &ttype, &ta_len, &raw, &buf, &offset) !=
                napi_ok ||
            ttype != napi_float64_array || ta_len != klen)
            return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
        if (klen > 0)
            std::memcpy(vals_buf, raw, klen * sizeof(double));
    } else {
        if (napi_get_array_length(env, argv[3], &vlen) != napi_ok || vlen != klen)
            return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
        for (uint32_t i = 0; i < klen; ++i) {
            napi_value elem = nullptr;
            if (napi_get_element(env, argv[3], i, &elem) != napi_ok ||
                napi_get_value_double(env, elem, &vals_buf[i]) != napi_ok)
                return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
        }
    }
    for (uint32_t i = 0; i < klen; ++i) {
        napi_value elem = nullptr;
        if (napi_get_element(env, argv[2], i, &elem) != napi_ok ||
            !resolveTurnKey(engine, env, elem, &keys_buf[i]))
            return nullptr;
    }
    bool sloppy = false;
    if (argc >= 5)
        (void)napi_get_value_bool(env, argv[4], &sloppy);
    double out_num = 0.0;
    const jsbay_status_t st = jsbay_local_record_call_f64(
        engine->active_turn_scope, fn, this_val, klen ? keys_buf : nullptr,
        klen ? vals_ptr : nullptr, klen, sloppy ? JSBAY_CALL_FLAG_SLOPPY_THIS : 0u, &out_num, &lex);
    if (st == JSBAY_OK) {
        napi_value res = nullptr;
        napi_create_double(env, out_num, &res);
        return res;
    }
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeCallManyNumber(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value argv[5];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t fn = 0, this_val = 0, lex = 0;
    int32_t argc_per_call = 0;
    if (argc < 4 || !resolveTurnSlot(engine, env, argv[0], &fn) ||
        !resolveTurnSlot(engine, env, argv[1], &this_val) ||
        napi_get_value_int32(env, argv[3], &argc_per_call) != napi_ok || argc_per_call <= 0)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    bool sloppy = false;
    if (argc >= 5)
        (void)napi_get_value_bool(env, argv[4], &sloppy);
    bool is_ta = false;
    (void)napi_is_typedarray(env, argv[2], &is_ta);
    std::vector<double> heap_vals;
    double stack_vals[256];
    const double *vals_ptr = stack_vals;
    size_t total_len = 0;
    if (!readFloat64Slice(env, argv[2], &heap_vals, stack_vals, 256, &vals_ptr, &total_len, true))
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const size_t apc = static_cast<size_t>(argc_per_call);
    if ((total_len % apc) != 0)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const size_t call_count = total_len / apc;
    double out_num = 0.0;
    const jsbay_status_t st = jsbay_local_call_many_f64(
        engine->active_turn_scope, fn, this_val, total_len ? vals_ptr : nullptr, call_count, apc,
        sloppy ? JSBAY_CALL_FLAG_SLOPPY_THIS : 0u, &out_num, nullptr, &lex);
    if (st == JSBAY_OK) {
        napi_value res = nullptr;
        napi_create_double(env, out_num, &res);
        return res;
    }
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeRecordCallManyNumber(napi_env env, napi_callback_info info) {
    size_t argc = 7;
    napi_value argv[7];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t fn = 0, this_val = 0, lex = 0;
    int32_t run_count_i = 0, stride_i = 0;
    if (argc < 6 || !resolveTurnSlot(engine, env, argv[0], &fn) ||
        !resolveTurnSlot(engine, env, argv[1], &this_val) ||
        napi_get_value_int32(env, argv[4], &run_count_i) != napi_ok || run_count_i < 0 ||
        napi_get_value_int32(env, argv[5], &stride_i) != napi_ok || stride_i < 0)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    uint32_t klen = 0;
    if (napi_get_array_length(env, argv[2], &klen) != napi_ok || klen > 16)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    jsbay_key_t keys_buf[16];
    for (uint32_t i = 0; i < klen; ++i) {
        napi_value elem = nullptr;
        if (napi_get_element(env, argv[2], i, &elem) != napi_ok ||
            !resolveTurnKey(engine, env, elem, &keys_buf[i]))
            return nullptr;
    }
    std::vector<double> heap_vals;
    double stack_vals[256];
    const double *vals_ptr = stack_vals;
    size_t total_len = 0;
    if (!readFloat64Slice(env, argv[3], &heap_vals, stack_vals, 256, &vals_ptr, &total_len, true))
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const size_t run_count = static_cast<size_t>(run_count_i);
    const size_t stride = static_cast<size_t>(stride_i);
    if ((run_count > 0 && klen > 0 && stride < klen) ||
        (run_count > 0 && stride > 0 && total_len / stride < run_count))
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    bool sloppy = false;
    if (argc >= 7)
        (void)napi_get_value_bool(env, argv[6], &sloppy);
    double out_num = 0.0;
    const jsbay_status_t st = jsbay_local_record_call_many_f64(
        engine->active_turn_scope, fn, this_val, klen ? keys_buf : nullptr, klen,
        total_len ? vals_ptr : nullptr, run_count, stride, sloppy ? JSBAY_CALL_FLAG_SLOPPY_THIS : 0u,
        &out_num, nullptr, &lex);
    if (st == JSBAY_OK) {
        napi_value res = nullptr;
        napi_create_double(env, out_num, &res);
        return res;
    }
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeNewArrayBuffer(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    const uint8_t *data = nullptr;
    size_t len = 0;
    if (argc < 1 || !bytes(env, argv[0], &data, &len))
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    jsbay_local_t local = 0;
    const jsbay_status_t st =
        jsbay_local_new_array_buffer(engine->active_turn_scope, data, len, &local);
    return st == JSBAY_OK ? pushTurnSlotValue(engine, local) : throwTurnStatus(env, st);
}

static napi_value turnScopeGet(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, out = 0, lex = 0;
    Utf8Stack<256> name;
    if (argc < 2 || !resolveTurnSlot(engine, env, argv[0], &obj) || !name.read(env, argv[1]))
        return nullptr;
    const jsbay_status_t st =
        jsbay_local_get(engine->active_turn_scope, obj, name.utf8(), &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeSet(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, val = 0, lex = 0;
    Utf8Stack<256> name;
    if (argc < 3 || !resolveTurnSlot(engine, env, argv[0], &obj) || !name.read(env, argv[1]) ||
        !resolveTurnSlot(engine, env, argv[2], &val))
        return nullptr;
    const jsbay_status_t st =
        jsbay_local_set(engine->active_turn_scope, obj, name.utf8(), val, &lex);
    if (st == JSBAY_OK)
        return undefined(env);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeGetKey(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, out = 0, lex = 0;
    jsbay_key_t key = 0;
    if (argc < 2 || !resolveTurnSlot(engine, env, argv[0], &obj) ||
        !resolveTurnKey(engine, env, argv[1], &key))
        return nullptr;
    const jsbay_status_t st = jsbay_local_get_key(engine->active_turn_scope, obj, key, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeSetKey(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, val = 0, lex = 0;
    jsbay_key_t key = 0;
    if (argc < 3 || !resolveTurnSlot(engine, env, argv[0], &obj) ||
        !resolveTurnKey(engine, env, argv[1], &key) || !resolveTurnSlot(engine, env, argv[2], &val))
        return nullptr;
    const jsbay_status_t st = jsbay_local_set_key(engine->active_turn_scope, obj, key, val, &lex);
    if (st == JSBAY_OK)
        return undefined(env);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeSetKeyNumber(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, lex = 0;
    jsbay_key_t key = 0;
    double number = 0;
    if (argc < 3 || !resolveTurnSlot(engine, env, argv[0], &obj) ||
        !resolveTurnKey(engine, env, argv[1], &key))
        return nullptr;
    if (napi_get_value_double(env, argv[2], &number) != napi_ok)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const jsbay_status_t st =
        jsbay_local_set_key(engine->active_turn_scope, obj, key, JSBAY_LOCAL_F64(number), &lex);
    if (st == JSBAY_OK)
        return undefined(env);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeSetKeyBool(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, lex = 0;
    jsbay_key_t key = 0;
    bool flag = false;
    if (argc < 3 || !resolveTurnSlot(engine, env, argv[0], &obj) ||
        !resolveTurnKey(engine, env, argv[1], &key))
        return nullptr;
    if (napi_get_value_bool(env, argv[2], &flag) != napi_ok)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const jsbay_status_t st = jsbay_local_set_key(
        engine->active_turn_scope, obj, key, flag ? JSBAY_LOCAL_TRUE : JSBAY_LOCAL_FALSE, &lex);
    if (st == JSBAY_OK)
        return undefined(env);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeSetKeyString(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, str_local = 0, lex = 0;
    jsbay_key_t key = 0;
    Utf8Stack<512> str;
    if (argc < 3 || !resolveTurnSlot(engine, env, argv[0], &obj) ||
        !resolveTurnKey(engine, env, argv[1], &key))
        return nullptr;
    if (!str.read(env, argv[2]))
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    jsbay_status_t st = jsbay_local_new_string(engine->active_turn_scope, str.utf8(), &str_local);
    if (st != JSBAY_OK)
        return throwTurnStatus(env, st);
    st = jsbay_local_set_key(engine->active_turn_scope, obj, key, str_local, &lex);
    if (st == JSBAY_OK)
        return undefined(env);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeGetIndex(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, out = 0, lex = 0;
    uint32_t index = 0;
    if (argc < 2 || !resolveTurnSlot(engine, env, argv[0], &obj))
        return nullptr;
    if (napi_get_value_uint32(env, argv[1], &index) != napi_ok)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const jsbay_status_t st =
        jsbay_local_get_index(engine->active_turn_scope, obj, index, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeSetIndex(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t obj = 0, val = 0, lex = 0;
    uint32_t index = 0;
    if (argc < 3 || !resolveTurnSlot(engine, env, argv[0], &obj) ||
        !resolveTurnSlot(engine, env, argv[2], &val))
        return nullptr;
    if (napi_get_value_uint32(env, argv[1], &index) != napi_ok)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const jsbay_status_t st =
        jsbay_local_set_index(engine->active_turn_scope, obj, index, val, &lex);
    if (st == JSBAY_OK)
        return undefined(env);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeCall0(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t fn = 0, this_val = JSBAY_LOCAL_UNDEFINED, out = 0, lex = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &fn))
        return nullptr;
    if (argc >= 2 && !resolveTurnSlot(engine, env, argv[1], &this_val))
        return nullptr;
    const jsbay_status_t st =
        jsbay_local_call_0(engine->active_turn_scope, fn, this_val, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeCall1(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t fn = 0, this_val = 0, a0 = 0, out = 0, lex = 0;
    if (argc < 3 || !resolveTurnSlot(engine, env, argv[0], &fn) ||
        !resolveTurnSlot(engine, env, argv[1], &this_val) ||
        !resolveTurnSlot(engine, env, argv[2], &a0))
        return nullptr;
    const jsbay_status_t st =
        jsbay_local_call_1(engine->active_turn_scope, fn, this_val, a0, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeCall2(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t fn = 0, this_val = 0, a0 = 0, a1 = 0, out = 0, lex = 0;
    if (argc < 4 || !resolveTurnSlot(engine, env, argv[0], &fn) ||
        !resolveTurnSlot(engine, env, argv[1], &this_val) ||
        !resolveTurnSlot(engine, env, argv[2], &a0) || !resolveTurnSlot(engine, env, argv[3], &a1))
        return nullptr;
    const jsbay_status_t st =
        jsbay_local_call_2(engine->active_turn_scope, fn, this_val, a0, a1, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeCall(napi_env env, napi_callback_info info) {
    napi_value stack_argv[10];
    size_t argc = 10;
    napi_value *argv = stack_argv;
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    std::vector<napi_value> heap_argv;
    if (argc > 10) {
        heap_argv.resize(argc);
        argv = heap_argv.data();
        if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok)
            return nullptr;
    }
    jsbay_local_t fn = 0, this_val = JSBAY_LOCAL_UNDEFINED, out = 0, lex = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &fn))
        return nullptr;
    if (argc >= 2 && !resolveTurnSlot(engine, env, argv[1], &this_val))
        return nullptr;
    const size_t call_argc = argc > 2 ? argc - 2 : 0;
    jsbay_local_t stack_locals[8];
    std::vector<jsbay_local_t> heap_locals;
    jsbay_local_t *call_args = stack_locals;
    if (call_argc > 8) {
        heap_locals.resize(call_argc);
        call_args = heap_locals.data();
    }
    for (size_t i = 0; i < call_argc; ++i) {
        if (!resolveTurnSlot(engine, env, argv[2 + i], &call_args[i]))
            return nullptr;
    }
    const jsbay_status_t st =
        jsbay_local_call(engine->active_turn_scope, fn, this_val, call_argc ? call_args : nullptr,
                         call_argc, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeCallKey(napi_env env, napi_callback_info info) {
    napi_value stack_argv[10];
    size_t argc = 10;
    napi_value *argv = stack_argv;
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    std::vector<napi_value> heap_argv;
    if (argc > 10) {
        heap_argv.resize(argc);
        argv = heap_argv.data();
        if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok)
            return nullptr;
    }
    jsbay_local_t obj = 0, fn = 0, out = 0, lex = 0;
    jsbay_key_t key = 0;
    if (argc < 2 || !resolveTurnSlot(engine, env, argv[0], &obj) ||
        !resolveTurnKey(engine, env, argv[1], &key))
        return nullptr;
    const jsbay_status_t get_st =
        jsbay_local_get_key(engine->active_turn_scope, obj, key, &fn, &lex);
    if (get_st != JSBAY_OK)
        return get_st == JSBAY_EXCEPTION && lex
                   ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
                   : throwTurnStatus(env, get_st);
    const size_t call_argc = argc > 2 ? argc - 2 : 0;
    jsbay_local_t stack_locals[8];
    std::vector<jsbay_local_t> heap_locals;
    jsbay_local_t *call_args = stack_locals;
    if (call_argc > 8) {
        heap_locals.resize(call_argc);
        call_args = heap_locals.data();
    }
    for (size_t i = 0; i < call_argc; ++i) {
        if (!resolveTurnSlot(engine, env, argv[2 + i], &call_args[i]))
            return nullptr;
    }
    const jsbay_status_t st = jsbay_local_call(
        engine->active_turn_scope, fn, obj, call_argc ? call_args : nullptr, call_argc, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeEvaluate(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    Utf8Stack<512> src;
    Utf8Stack<128> file;
    jsbay_utf8_t file_utf8{reinterpret_cast<const uint8_t *>("<turn>"), 6};
    if (argc < 1 || !src.read(env, argv[0]))
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    if (argc >= 2) {
        napi_valuetype ft = napi_undefined;
        if (napi_typeof(env, argv[1], &ft) != napi_ok)
            return nullptr;
        if (ft != napi_undefined) {
            if (!file.read(env, argv[1]))
                return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
            file_utf8 = file.utf8();
        }
    }
    jsbay_local_t out = 0, lex = 0;
    const jsbay_status_t st =
        jsbay_local_evaluate(engine->active_turn_scope, src.utf8(), file_utf8, nullptr, &out, &lex);
    if (st == JSBAY_OK)
        return pushTurnSlotValue(engine, out);
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeToNumber(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t val = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &val))
        return nullptr;
    double number = 0;
    const jsbay_status_t st = jsbay_local_to_number(engine->active_turn_scope, val, &number);
    if (st != JSBAY_OK)
        return throwTurnStatus(env, st);
    napi_value out = nullptr;
    napi_create_double(env, number, &out);
    return out;
}

static napi_value turnScopeToBool(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t val = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &val))
        return nullptr;
    bool flag = false;
    const jsbay_status_t st = jsbay_local_to_bool(engine->active_turn_scope, val, &flag);
    if (st != JSBAY_OK)
        return throwTurnStatus(env, st);
    napi_value out = nullptr;
    napi_get_boolean(env, flag, &out);
    return out;
}

static napi_value turnScopeStringOut(Engine *engine, jsbay_local_t val, NodeLocalIntoFn fn) {
    uint8_t stack[4096];
    size_t needed = 0;
    jsbay_local_t lex = 0;
    jsbay_status_t st = fn(engine->active_turn_scope, val, stack, sizeof(stack), &needed, &lex);
    if (st == JSBAY_OK && !lex) {
        napi_value out = nullptr;
        napi_create_string_utf8(engine->env, reinterpret_cast<const char *>(stack), needed, &out);
        return out;
    }
    if (st == JSBAY_INVALID_ARGUMENT && !lex && needed > sizeof(stack)) {
        std::string buf(needed, '\0');
        size_t exact = 0;
        st = fn(engine->active_turn_scope, val, reinterpret_cast<uint8_t *>(buf.data()), buf.size(),
                &exact, &lex);
        if (st == JSBAY_OK && !lex) {
            napi_value out = nullptr;
            napi_create_string_utf8(engine->env, buf.data(), exact, &out);
            return out;
        }
    }
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(engine->env, st);
}

static napi_value turnScopeToString(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t val = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &val))
        return nullptr;
    return turnScopeStringOut(engine, val, jsbay_local_to_utf8_into);
}

static napi_value turnScopeToJson(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t val = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &val))
        return nullptr;
    return turnScopeStringOut(engine, val, jsbay_local_to_json_into);
}

static napi_value turnScopeCopyBuffer(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t val = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &val))
        return nullptr;
    uint8_t stack[4096];
    size_t needed = 0;
    jsbay_local_t lex = 0;
    jsbay_status_t st = jsbay_local_copy_buffer_into(engine->active_turn_scope, val, stack,
                                                     sizeof(stack), &needed, &lex);
    if (st == JSBAY_OK && !lex) {
        napi_value out = nullptr;
        void *copy = nullptr;
        if (napi_create_arraybuffer(env, needed, &copy, &out) != napi_ok)
            return throwTurnStatus(env, JSBAY_OUT_OF_MEMORY);
        if (needed > 0)
            std::memcpy(copy, stack, needed);
        return out;
    }
    if (st == JSBAY_INVALID_ARGUMENT && !lex && needed > sizeof(stack)) {
        napi_value out = nullptr;
        void *copy = nullptr;
        if (napi_create_arraybuffer(env, needed, &copy, &out) != napi_ok)
            return throwTurnStatus(env, JSBAY_OUT_OF_MEMORY);
        size_t exact = 0;
        st = jsbay_local_copy_buffer_into(engine->active_turn_scope, val,
                                          static_cast<uint8_t *>(copy), needed, &exact, &lex);
        if (st == JSBAY_OK && !lex)
            return out;
    }
    return st == JSBAY_EXCEPTION && lex
               ? throwTurnGuestException(engine, engine->active_turn_scope, lex)
               : throwTurnStatus(env, st);
}

static napi_value turnScopeMark(napi_env env, napi_callback_info info) {
    size_t argc = 0;
    Engine *engine = requireActiveTurn(env, info, &argc, nullptr);
    if (!engine)
        return nullptr;
    if (engine->turn_marks.size() > 0xFFFFU || engine->active_mark_gen == 0 ||
        engine->active_mark_gen >= TURN_GEN_LIMIT)
        return throwTurnStatus(env, JSBAY_OUT_OF_MEMORY);
    jsbay_scope_mark_t mark = 0;
    const jsbay_status_t st = jsbay_scope_mark(engine->active_turn_scope, &mark);
    if (st != JSBAY_OK)
        return throwTurnStatus(env, st);
    const size_t mark_id = engine->turn_marks.size();
    engine->turn_marks.push_back({engine->active_mark_gen, mark, engine->turn_slots.size()});
    const uint64_t packed =
        (engine->active_mark_gen << 16) | static_cast<uint64_t>(mark_id);
    napi_value out = nullptr;
    napi_create_double(env, static_cast<double>(packed), &out);
    return out;
}

static napi_value turnScopeRewind(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    double raw_mark = -1.0;
    if (argc < 1 || napi_get_value_double(env, argv[0], &raw_mark) != napi_ok ||
        !std::isfinite(raw_mark) || std::floor(raw_mark) != raw_mark || raw_mark < 0.0 ||
        raw_mark > 9007199254740991.0)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const uint64_t packed = static_cast<uint64_t>(raw_mark);
    const uint64_t scope_gen = packed >> 16;
    const size_t mark_id = static_cast<size_t>(packed & 0xFFFFU);
    if (scope_gen == 0 || scope_gen != engine->active_mark_gen ||
        mark_id < engine->active_marks_base || mark_id >= engine->turn_marks.size())
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const auto entry = engine->turn_marks[mark_id];
    if (entry.scope_gen != scope_gen)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    const jsbay_status_t st = jsbay_scope_rewind(engine->active_turn_scope, entry.native_mark);
    if (st != JSBAY_OK)
        return throwTurnStatus(env, st);
    if (entry.slots_size < engine->turn_slots.size()) {
        uint64_t next_gen = 0;
        if (!allocTurnGen(&next_gen))
            return throwTurnStatus(env, JSBAY_OUT_OF_MEMORY);
        if (engine->active_global_slot != 0) {
            const size_t global_idx =
                static_cast<size_t>(static_cast<uint64_t>(engine->active_global_slot) & 0xFFFFU);
            if (global_idx >= entry.slots_size)
                engine->active_global_slot = 0;
        }
        engine->turn_slots.resize(entry.slots_size);
        engine->active_turn_gen = next_gen;
    }
    engine->turn_marks.resize(mark_id + 1);
    return undefined(env);
}

static napi_value turnScopeRetainValue(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    jsbay_local_t val = 0;
    if (argc < 1 || !resolveTurnSlot(engine, env, argv[0], &val))
        return nullptr;
    jsbay_value_t retained = 0;
    const jsbay_status_t st = jsbay_local_retain(engine->active_turn_scope, val, &retained);
    if (st != JSBAY_OK)
        return throwTurnStatus(env, st);
    return makeNodeValue(engine, retained);
}

static napi_value turnScopeImportValue(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    Engine *engine = requireActiveTurn(env, info, &argc, argv);
    if (!engine)
        return nullptr;
    if (argc < 1)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    NodeValueState *state = requireNodeValue(env, argv[0]);
    if (!state)
        return nullptr;
    if (state->engine != engine)
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
    jsbay_local_t local = 0;
    const jsbay_status_t st = jsbay_local_import(engine->active_turn_scope, state->value, &local);
    return st == JSBAY_OK ? pushTurnSlotValue(engine, local) : throwTurnStatus(env, st);
}

static napi_value ensureTurnScopeObject(Engine *engine) {
    napi_value obj = nullptr;
    if (engine->turn_scope_ref &&
        napi_get_reference_value(engine->env, engine->turn_scope_ref, &obj) == napi_ok && obj)
        return obj;
    if (napi_create_object(engine->env, &obj) != napi_ok)
        return nullptr;
    auto *handle = new (std::nothrow) TurnScopeHandle{engine};
    if (!handle)
        return nullptr;
    if (napi_wrap(
            engine->env, obj, handle,
            [](napi_env, void *data, void *) { delete static_cast<TurnScopeHandle *>(data); },
            nullptr, nullptr) != napi_ok) {
        delete handle;
        return nullptr;
    }
    napi_value c_undef = nullptr, c_null = nullptr, c_true = nullptr, c_false = nullptr;
    napi_create_int32(engine->env, TURN_SLOT_UNDEFINED, &c_undef);
    napi_create_int32(engine->env, TURN_SLOT_NULL, &c_null);
    napi_create_int32(engine->env, TURN_SLOT_TRUE, &c_true);
    napi_create_int32(engine->env, TURN_SLOT_FALSE, &c_false);
    const napi_property_descriptor props[] = {
        {"undefined", nullptr, nullptr, nullptr, nullptr, c_undef, napi_enumerable, nullptr},
        {"null", nullptr, nullptr, nullptr, nullptr, c_null, napi_enumerable, nullptr},
        {"trueValue", nullptr, nullptr, nullptr, nullptr, c_true, napi_enumerable, nullptr},
        {"falseValue", nullptr, nullptr, nullptr, nullptr, c_false, napi_enumerable, nullptr},
        {"global", nullptr, turnScopeGlobal, nullptr, nullptr, nullptr, napi_default, handle},
        {"newObject", nullptr, turnScopeNewObject, nullptr, nullptr, nullptr, napi_default, handle},
        {"newArray", nullptr, turnScopeNewArray, nullptr, nullptr, nullptr, napi_default, handle},
        {"number", nullptr, turnScopeNumber, nullptr, nullptr, nullptr, napi_default, handle},
        {"int32", nullptr, turnScopeInt32, nullptr, nullptr, nullptr, napi_default, handle},
        {"bool", nullptr, turnScopeBool, nullptr, nullptr, nullptr, napi_default, handle},
        {"string", nullptr, turnScopeString, nullptr, nullptr, nullptr, napi_default, handle},
        {"newJson", nullptr, turnScopeNewJson, nullptr, nullptr, nullptr, napi_default, handle},
        {"newArrayBuffer", nullptr, turnScopeNewArrayBuffer, nullptr, nullptr, nullptr,
         napi_default, handle},
        {"get", nullptr, turnScopeGet, nullptr, nullptr, nullptr, napi_default, handle},
        {"set", nullptr, turnScopeSet, nullptr, nullptr, nullptr, napi_default, handle},
        {"getKey", nullptr, turnScopeGetKey, nullptr, nullptr, nullptr, napi_default, handle},
        {"setKey", nullptr, turnScopeSetKey, nullptr, nullptr, nullptr, napi_default, handle},
        {"setKeyNumber", nullptr, turnScopeSetKeyNumber, nullptr, nullptr, nullptr, napi_default,
         handle},
        {"setKeyBool", nullptr, turnScopeSetKeyBool, nullptr, nullptr, nullptr, napi_default,
         handle},
        {"setKeyString", nullptr, turnScopeSetKeyString, nullptr, nullptr, nullptr, napi_default,
         handle},
        {"getIndex", nullptr, turnScopeGetIndex, nullptr, nullptr, nullptr, napi_default, handle},
        {"setIndex", nullptr, turnScopeSetIndex, nullptr, nullptr, nullptr, napi_default, handle},
        {"call0", nullptr, turnScopeCall0, nullptr, nullptr, nullptr, napi_default, handle},
        {"call1", nullptr, turnScopeCall1, nullptr, nullptr, nullptr, napi_default, handle},
        {"call2", nullptr, turnScopeCall2, nullptr, nullptr, nullptr, napi_default, handle},
        {"call", nullptr, turnScopeCall, nullptr, nullptr, nullptr, napi_default, handle},
        {"callWithDefaultThis", nullptr, turnScopeCallWithDefaultThis, nullptr, nullptr, nullptr,
         napi_default, handle},
        {"recordCallNumber", nullptr, turnScopeRecordCallNumber, nullptr, nullptr, nullptr,
         napi_default, handle},
        {"recordCallManyNumber", nullptr, turnScopeRecordCallManyNumber, nullptr, nullptr, nullptr,
         napi_default, handle},
        {"callManyNumber", nullptr, turnScopeCallManyNumber, nullptr, nullptr, nullptr,
         napi_default, handle},
        {"callKey", nullptr, turnScopeCallKey, nullptr, nullptr, nullptr, napi_default, handle},
        {"evaluate", nullptr, turnScopeEvaluate, nullptr, nullptr, nullptr, napi_default, handle},
        {"toNumber", nullptr, turnScopeToNumber, nullptr, nullptr, nullptr, napi_default, handle},
        {"toBool", nullptr, turnScopeToBool, nullptr, nullptr, nullptr, napi_default, handle},
        {"toString", nullptr, turnScopeToString, nullptr, nullptr, nullptr, napi_default, handle},
        {"toJson", nullptr, turnScopeToJson, nullptr, nullptr, nullptr, napi_default, handle},
        {"copyBuffer", nullptr, turnScopeCopyBuffer, nullptr, nullptr, nullptr, napi_default,
         handle},
        {"mark", nullptr, turnScopeMark, nullptr, nullptr, nullptr, napi_default, handle},
        {"rewind", nullptr, turnScopeRewind, nullptr, nullptr, nullptr, napi_default, handle},
        {"retainValue", nullptr, turnScopeRetainValue, nullptr, nullptr, nullptr, napi_default,
         handle},
        {"importValue", nullptr, turnScopeImportValue, nullptr, nullptr, nullptr, napi_default,
         handle},
    };
    if (napi_define_properties(engine->env, obj, sizeof(props) / sizeof(props[0]), props) !=
        napi_ok) {
        return nullptr;
    }
    if (napi_create_reference(engine->env, obj, 1, &engine->turn_scope_ref) != napi_ok) {
        engine->turn_scope_ref = nullptr;
        return nullptr;
    }
    engine->turn_scope_handle = handle;
    return obj;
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
        return throwTurnStatus(env, JSBAY_INVALID_ARGUMENT);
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
