#ifndef JSBAY_SDK_COMMON_TURN_COMMON_H
#define JSBAY_SDK_COMMON_TURN_COMMON_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "jsbay.h"

#define JSBAY_TURN_SLOT_UNDEFINED (-1)
#define JSBAY_TURN_SLOT_NULL (-2)
#define JSBAY_TURN_SLOT_TRUE (-3)
#define JSBAY_TURN_SLOT_FALSE (-4)

#define JSBAY_TURN_GEN_LIMIT (1ULL << 37)

static inline bool jsbay_engine_handle_is_valid(jsbay_engine_t handle) {
    return handle != 0;
}

static inline bool jsbay_validate_batch_call_args(size_t argc, size_t max_args) {
    return argc <= max_args;
}

#ifdef __cplusplus
#include <atomic>

static inline bool jsbay_alloc_turn_gen(uint64_t *out_gen) {
    static std::atomic<uint64_t> next_global_gen{1};
    uint64_t cur = next_global_gen.load(std::memory_order_relaxed);
    while (cur < JSBAY_TURN_GEN_LIMIT) {
        if (next_global_gen.compare_exchange_weak(cur, cur + 1, std::memory_order_relaxed)) {
            *out_gen = cur;
            return true;
        }
    }
    return false;
}
#endif

#endif
