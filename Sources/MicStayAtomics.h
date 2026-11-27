#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <stdatomic.h>

_Static_assert(__atomic_always_lock_free(8, 0), "64-bit atomic operations must be lock-free");
_Static_assert(__atomic_always_lock_free(4, 0), "32-bit atomic operations must be lock-free");

typedef struct {
    _Atomic uint64_t renderCount;
    _Atomic int32_t lastStatus;
} MicStayRenderStats;

static inline void micstay_stats_init(MicStayRenderStats * _Nonnull stats) {
    atomic_init(&stats->renderCount, 0);
    atomic_init(&stats->lastStatus, 0);
}

static inline void micstay_stats_record(
    MicStayRenderStats * _Nonnull stats,
    int32_t status,
    bool deliveredNonEmptyFrames
) {
    if (status == 0 && deliveredNonEmptyFrames) {
        atomic_fetch_add_explicit(&stats->renderCount, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&stats->lastStatus, status, memory_order_release);
}

static inline uint64_t micstay_stats_count(const MicStayRenderStats * _Nonnull stats) {
    return atomic_load_explicit(&stats->renderCount, memory_order_acquire);
}

static inline int32_t micstay_stats_status(const MicStayRenderStats * _Nonnull stats) {
    return atomic_load_explicit(&stats->lastStatus, memory_order_acquire);
}
