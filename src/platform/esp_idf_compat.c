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

typedef struct {
    volatile uint32_t gen;
    SemaphoreHandle_t sem;
} jsbay_esp_waiter_t;

static jsbay_esp_waiter_t *ensure_waiter(uintptr_t *slot) {
    jsbay_esp_waiter_t *w = (jsbay_esp_waiter_t *)(*slot);
    if (w != NULL) return w;
    jsbay_esp_waiter_t *created = (jsbay_esp_waiter_t *)calloc(1, sizeof(jsbay_esp_waiter_t));
    if (created == NULL) abort();
    created->sem = xSemaphoreCreateBinary();
    if (created->sem == NULL) abort();
    portENTER_CRITICAL(&g_init_mux);
    if (*slot == 0) {
        *slot = (uintptr_t)created;
        w = created;
        created = NULL;
    } else {
        w = (jsbay_esp_waiter_t *)(*slot);
    }
    portEXIT_CRITICAL(&g_init_mux);
    if (created != NULL) {
        vSemaphoreDelete(created->sem);
        free(created);
    }
    return w;
}

void jsbay_platform_waiter_destroy(uintptr_t *slot) {
    jsbay_esp_waiter_t *w = (jsbay_esp_waiter_t *)(*slot);
    if (w != NULL) {
        *slot = 0;
        if (w->sem != NULL) vSemaphoreDelete(w->sem);
        free(w);
    }
}

uint32_t jsbay_platform_waiter_generation(uintptr_t *slot) {
    jsbay_esp_waiter_t *w = ensure_waiter(slot);
    return w->gen;
}

void jsbay_platform_waiter_signal(uintptr_t *slot) {
    jsbay_esp_waiter_t *w = ensure_waiter(slot);
    portENTER_CRITICAL(&g_atomic64_mux);
    w->gen += 1;
    portEXIT_CRITICAL(&g_atomic64_mux);
    xSemaphoreGive(w->sem);
}

void jsbay_platform_waiter_broadcast(uintptr_t *slot) {
    jsbay_platform_waiter_signal(slot);
}

int jsbay_platform_waiter_wait(uintptr_t *slot, uint32_t expected, int64_t timeout_ms) {
    jsbay_esp_waiter_t *w = ensure_waiter(slot);
    if (w->gen != expected) return 1;
    if (timeout_ms == 0) return w->gen != expected ? 1 : 0;
    uint64_t start = jsbay_platform_monotonic_ms();
    for (;;) {
        if (w->gen != expected) return 1;
        TickType_t wait_ticks = portMAX_DELAY;
        if (timeout_ms > 0) {
            uint64_t elapsed = jsbay_platform_monotonic_ms() - start;
            if (elapsed >= (uint64_t)timeout_ms) return w->gen != expected ? 1 : 0;
            uint64_t rem = (uint64_t)timeout_ms - elapsed;
            wait_ticks = pdMS_TO_TICKS((uint32_t)(rem > 0x7fffffffULL ? 0x7fffffffULL : rem));
            if (wait_ticks == 0) wait_ticks = 1;
        }
        xSemaphoreTake(w->sem, wait_ticks);
        if (w->gen != expected) return 1;
        if (timeout_ms > 0 && (jsbay_platform_monotonic_ms() - start) >= (uint64_t)timeout_ms) {
            return w->gen != expected ? 1 : 0;
        }
    }
}
