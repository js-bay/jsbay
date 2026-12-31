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
        /* Delay 1 tick instead of taskYIELD() so lower-priority ready tasks (e.g. concurrent
         * submitters in a spin-wait handoff) are guaranteed CPU time under FreeRTOS scheduling. */
        vTaskDelay(1);
        return;
    }
    TickType_t ticks = pdMS_TO_TICKS((uint32_t)(ms > 0x7fffffffULL ? 0x7fffffffULL : ms));
    if (ticks == 0) ticks = 1;
    vTaskDelay(ticks);
}

uint64_t jsbay_platform_current_thread_id(void) {
    return (uint64_t)(uintptr_t)xTaskGetCurrentTaskHandle();
}

static void jsbay_teardown_task_trampoline(void *arg) {
    void (*entry)(void *) = (void (*)(void *))arg;
    if (entry != NULL) entry(NULL);
    vTaskDelete(NULL);
}

int jsbay_platform_spawn_teardown_worker(void (*entry)(void *)) {
    if (entry == NULL) return 0;
    BaseType_t ok = xTaskCreate(
        jsbay_teardown_task_trampoline,
        "jsbay_td",
        4096,
        (void *)entry,
        tskIDLE_PRIORITY + 1,
        NULL
    );
    return ok == pdPASS ? 1 : 0;
}

/* Allocation-free mutex: *slot holds the owning TaskHandle_t (0 = unlocked).
 * Contended waiters link stack-allocated static binary semaphores into a list protected
 * by a statically allocated guard mutex, so lock/trylock/unlock/deinit never allocate or abort. */
typedef struct jsbay_mutex_waiter {
    uintptr_t *slot;
    SemaphoreHandle_t sem;
    StaticSemaphore_t sem_buf;
    struct jsbay_mutex_waiter *next;
} jsbay_mutex_waiter_t;

static StaticSemaphore_t g_mutex_lock_buf;
static SemaphoreHandle_t g_mutex_lock = NULL;
static jsbay_mutex_waiter_t *g_mutex_waiter_head = NULL;

static SemaphoreHandle_t ensure_mutex_lock(void) {
    SemaphoreHandle_t lock = g_mutex_lock;
    if (lock != NULL) return lock;
    portENTER_CRITICAL(&g_init_mux);
    if (g_mutex_lock == NULL) {
        g_mutex_lock = xSemaphoreCreateMutexStatic(&g_mutex_lock_buf);
    }
    lock = g_mutex_lock;
    portEXIT_CRITICAL(&g_init_mux);
    return lock;
}

void jsbay_platform_mutex_lock(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_mutex_lock();
    uintptr_t self = (uintptr_t)xTaskGetCurrentTaskHandle();
    if (self == 0) self = 1;
    xSemaphoreTake(lock, portMAX_DELAY);
    if (*slot == 0) {
        *slot = self;
        xSemaphoreGive(lock);
        return;
    }
    jsbay_mutex_waiter_t node;
    node.slot = slot;
    node.sem = xSemaphoreCreateBinaryStatic(&node.sem_buf);
    node.next = g_mutex_waiter_head;
    g_mutex_waiter_head = &node;
    for (;;) {
        xSemaphoreGive(lock);
        xSemaphoreTake(node.sem, portMAX_DELAY);
        xSemaphoreTake(lock, portMAX_DELAY);
        if (*slot == 0) {
            *slot = self;
            break;
        }
    }
    jsbay_mutex_waiter_t **pp = &g_mutex_waiter_head;
    while (*pp != NULL) {
        if (*pp == &node) {
            *pp = node.next;
            break;
        }
        pp = &(*pp)->next;
    }
    xSemaphoreGive(lock);
}

void jsbay_platform_mutex_unlock(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_mutex_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    *slot = 0;
    for (jsbay_mutex_waiter_t *n = g_mutex_waiter_head; n != NULL; n = n->next) {
        if (n->slot == slot) {
            xSemaphoreGive(n->sem);
            break;
        }
    }
    xSemaphoreGive(lock);
}

int jsbay_platform_mutex_trylock(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_mutex_lock();
    uintptr_t self = (uintptr_t)xTaskGetCurrentTaskHandle();
    if (self == 0) self = 1;
    xSemaphoreTake(lock, portMAX_DELAY);
    int acquired = 0;
    if (*slot == 0) {
        *slot = self;
        acquired = 1;
    }
    xSemaphoreGive(lock);
    return acquired;
}

void jsbay_platform_mutex_deinit(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_mutex_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    *slot = 0;
    xSemaphoreGive(lock);
}

/* Allocation-free waiter registry: *slot stores the 32-bit generation directly, and blocked tasks
 * link stack-allocated static binary semaphores into a list protected by a statically allocated mutex.
 * Signal, broadcast, generation, and destroy never allocate and never abort under heap pressure. */
typedef struct jsbay_wait_node {
    uintptr_t *slot;
    SemaphoreHandle_t sem;
    StaticSemaphore_t sem_buf;
    struct jsbay_wait_node *next;
    int notified;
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

static void unlink_wait_node_locked(jsbay_wait_node_t *target) {
    jsbay_wait_node_t **pp = &g_waiter_head;
    while (*pp != NULL) {
        if (*pp == target) {
            *pp = target->next;
            target->next = NULL;
            return;
        }
        pp = &(*pp)->next;
    }
}

void jsbay_platform_waiter_destroy(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_waiter_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    *slot = 0;
    jsbay_wait_node_t **pp = &g_waiter_head;
    while (*pp != NULL) {
        if ((*pp)->slot == slot) {
            jsbay_wait_node_t *n = *pp;
            *pp = n->next;
            n->next = NULL;
            n->notified = 1;
            xSemaphoreGive(n->sem);
        } else {
            pp = &(*pp)->next;
        }
    }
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
    jsbay_wait_node_t **pp = &g_waiter_head;
    while (*pp != NULL) {
        if ((*pp)->slot == slot && !(*pp)->notified) {
            jsbay_wait_node_t *n = *pp;
            *pp = n->next;
            n->next = NULL;
            n->notified = 1;
            xSemaphoreGive(n->sem);
            break;
        }
        pp = &(*pp)->next;
    }
    xSemaphoreGive(lock);
}

void jsbay_platform_waiter_broadcast(uintptr_t *slot) {
    SemaphoreHandle_t lock = ensure_waiter_lock();
    xSemaphoreTake(lock, portMAX_DELAY);
    *slot = (uintptr_t)((uint32_t)(*slot) + 1u);
    jsbay_wait_node_t **pp = &g_waiter_head;
    while (*pp != NULL) {
        if ((*pp)->slot == slot) {
            jsbay_wait_node_t *n = *pp;
            *pp = n->next;
            n->next = NULL;
            n->notified = 1;
            xSemaphoreGive(n->sem);
        } else {
            pp = &(*pp)->next;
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
    node.notified = 0;
    g_waiter_head = &node;
    xSemaphoreGive(lock);

    uint64_t start = jsbay_platform_monotonic_ms();
    for (;;) {
        TickType_t wait_ticks = portMAX_DELAY;
        if (timeout_ms > 0) {
            uint64_t elapsed = jsbay_platform_monotonic_ms() - start;
            if (elapsed >= (uint64_t)timeout_ms) {
                xSemaphoreTake(lock, portMAX_DELAY);
                int changed = (node.notified || (uint32_t)(*slot) != expected) ? 1 : 0;
                unlink_wait_node_locked(&node);
                xSemaphoreGive(lock);
                return changed;
            }
            uint64_t rem = (uint64_t)timeout_ms - elapsed;
            wait_ticks = pdMS_TO_TICKS((uint32_t)(rem > 0x7fffffffULL ? 0x7fffffffULL : rem));
            if (wait_ticks == 0) wait_ticks = 1;
        }
        xSemaphoreTake(node.sem, wait_ticks);
        xSemaphoreTake(lock, portMAX_DELAY);
        if (node.notified || (uint32_t)(*slot) != expected) {
            unlink_wait_node_locked(&node);
            xSemaphoreGive(lock);
            return 1;
        }
        if (timeout_ms > 0 && (jsbay_platform_monotonic_ms() - start) >= (uint64_t)timeout_ms) {
            unlink_wait_node_locked(&node);
            xSemaphoreGive(lock);
            return 0;
        }
        xSemaphoreGive(lock);
    }
}
