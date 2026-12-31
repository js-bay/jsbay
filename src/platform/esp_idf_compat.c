/* ESP-IDF / FreeRTOS platform hooks for jsbay freestanding targets. */

#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"
#include "esp_timer.h"

static portMUX_TYPE g_atomic64_mux = portMUX_INITIALIZER_UNLOCKED;
static portMUX_TYPE g_init_mux = portMUX_INITIALIZER_UNLOCKED;

void jsbay_platform_atomic64_lock(void) {
    portENTER_CRITICAL(&g_atomic64_mux);
}

void jsbay_platform_atomic64_unlock(void) {
    portEXIT_CRITICAL(&g_atomic64_mux);
}

void jsbay_platform_panic(const uint8_t *msg, size_t len) {
    fprintf(stderr, "JSBAY PANIC: %.*s\n", (int)len, (const char *)msg);
    fflush(stderr);
    abort();
}

uint64_t jsbay_platform_monotonic_ms(void) {
    int64_t us = esp_timer_get_time();
    return us > 0 ? (uint64_t)(us / 1000) : 0;
}

int64_t jsbay_platform_realtime_ms(void) {
    struct timeval tv;
    if (gettimeofday(&tv, NULL) == 0) {
        return (int64_t)tv.tv_sec * 1000 + (int64_t)(tv.tv_usec / 1000);
    }
    return (int64_t)jsbay_platform_monotonic_ms();
}

void jsbay_platform_sleep_ms(uint64_t ms) {
    if (ms == 0) {
        taskYIELD();
        return;
    }
    TickType_t ticks = pdMS_TO_TICKS((uint32_t)(ms > 0x7fffffffULL ? 0x7fffffffULL : ms));
    if (ticks == 0) ticks = 1;
    vTaskDelay(ticks);
}

uint64_t jsbay_platform_current_thread_id(void) {
    return (uint64_t)(uintptr_t)xTaskGetCurrentTaskHandle();
}

static SemaphoreHandle_t ensure_mutex(uintptr_t *slot) {
    SemaphoreHandle_t handle = (SemaphoreHandle_t)(*slot);
    if (handle != NULL) return handle;
    SemaphoreHandle_t created = xSemaphoreCreateMutex();
    if (created == NULL) abort();
    portENTER_CRITICAL(&g_init_mux);
    if (*slot == 0) {
        *slot = (uintptr_t)created;
        handle = created;
        created = NULL;
    } else {
        handle = (SemaphoreHandle_t)(*slot);
    }
    portEXIT_CRITICAL(&g_init_mux);
    if (created != NULL) vSemaphoreDelete(created);
    return handle;
}

void jsbay_platform_mutex_lock(uintptr_t *slot) {
    SemaphoreHandle_t h = ensure_mutex(slot);
    xSemaphoreTake(h, portMAX_DELAY);
}

void jsbay_platform_mutex_unlock(uintptr_t *slot) {
    SemaphoreHandle_t h = (SemaphoreHandle_t)(*slot);
    if (h != NULL) xSemaphoreGive(h);
}

int jsbay_platform_mutex_trylock(uintptr_t *slot) {
    SemaphoreHandle_t h = ensure_mutex(slot);
    return xSemaphoreTake(h, 0) == pdTRUE ? 1 : 0;
}

void jsbay_platform_mutex_deinit(uintptr_t *slot) {
    SemaphoreHandle_t h = (SemaphoreHandle_t)(*slot);
    if (h != NULL) {
        *slot = 0;
        vSemaphoreDelete(h);
    }
}

/* Allocation-free waiter registry: *slot stores the 32-bit generation directly, and blocked tasks
 * link stack-allocated static binary semaphores into a list protected by a statically allocated mutex.
 * Signal, broadcast, generation, and destroy never allocate and never abort under heap pressure. */
typedef struct jsbay_wait_node {
    uintptr_t *slot;
    SemaphoreHandle_t sem;
    StaticSemaphore_t sem_buf;
    struct jsbay_wait_node *next;
} jsbay_wait_node_t;

static StaticSemaphore_t g_waiter_lock_buf;
static SemaphoreHandle_t g_waiter_lock = NULL;
static jsbay_wait_node_t *g_waiter_head = NULL;

static SemaphoreHandle_t ensure_waiter_lock(void) {
    SemaphoreHandle_t lock = g_waiter_lock;
    if (lock != NULL) return lock;
    portENTER_CRITICAL(&g_init_mux);
    if (g_waiter_lock == NULL) {
        g_waiter_lock = xSemaphoreCreateMutexStatic(&g_waiter_lock_buf);
    }
    lock = g_waiter_lock;
    portEXIT_CRITICAL(&g_init_mux);
    return lock;
}

void jsbay_platform_waiter_destroy(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_waiter_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    *slot = 0;
    xSemaphoreGive(lock);
}

uint32_t jsbay_platform_waiter_generation(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_waiter_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    uint32_t gen = (uint32_t)(*slot);
    xSemaphoreGive(lock);
    return gen;
}

void jsbay_platform_waiter_signal(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_waiter_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    *slot = (uintptr_t)((uint32_t)(*slot) + 1u);
    for (jsbay_wait_node_t *n = g_waiter_head; n != NULL; n = n->next) {
        if (n->slot == slot) {
            xSemaphoreGive(n->sem);
            break;
        }
    }
    xSemaphoreGive(lock);
}

void jsbay_platform_waiter_broadcast(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_waiter_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    *slot = (uintptr_t)((uint32_t)(*slot) + 1u);
    for (jsbay_wait_node_t *n = g_waiter_head; n != NULL; n = n->next) {
        if (n->slot == slot) {
            xSemaphoreGive(n->sem);
        }
    }
    xSemaphoreGive(lock);
}

int jsbay_platform_waiter_wait(uintptr_t *slot, uint32_t expected, int64_t timeout_ms) {
    SemaphoreHandle_t lock = ensure_waiter_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    if ((uint32_t)(*slot) != expected) {
        xSemaphoreGive(lock);
        return 1;
    }
    if (timeout_ms == 0) {
        xSemaphoreGive(lock);
        return 0;
    }
    jsbay_wait_node_t node;
    node.slot = slot;
    node.sem = xSemaphoreCreateBinaryStatic(&node.sem_buf);
    node.next = g_waiter_head;
    g_waiter_head = &node;
    xSemaphoreGive(lock);

    uint64_t start = jsbay_platform_monotonic_ms();
    int changed = 0;
    for (;;) {
        TickType_t wait_ticks = portMAX_DELAY;
        if (timeout_ms > 0) {
            uint64_t elapsed = jsbay_platform_monotonic_ms() - start;
            if (elapsed >= (uint64_t)timeout_ms) break;
            uint64_t rem = (uint64_t)timeout_ms - elapsed;
            wait_ticks = pdMS_TO_TICKS((uint32_t)(rem > 0x7fffffffULL ? 0x7fffffffULL : rem));
            if (wait_ticks == 0) wait_ticks = 1;
        }
        xSemaphoreTake(node.sem, wait_ticks);
        xSemaphoreTake(lock, portMAX_DELAY);
        changed = ((uint32_t)(*slot) != expected) ? 1 : 0;
        xSemaphoreGive(lock);
        if (changed) break;
        if (timeout_ms > 0 && (jsbay_platform_monotonic_ms() - start) >= (uint64_t)timeout_ms) {
            break;
        }
    }

    xSemaphoreTake(lock, portMAX_DELAY);
    jsbay_wait_node_t **pp = &g_waiter_head;
    while (*pp != NULL) {
        if (*pp == &node) {
            *pp = node.next;
            break;
        }
        pp = &(*pp)->next;
    }
    changed = ((uint32_t)(*slot) != expected) ? 1 : 0;
    xSemaphoreGive(lock);
    return changed;
}
