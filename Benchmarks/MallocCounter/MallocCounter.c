#include "MallocCounter.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>

// libmalloc calls this after every allocation and free in every zone without changing the allocation, unlike
// malloc-interposer's size header. Not public API; benchmarks only.
typedef void(malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result,
                              uint32_t num_hot_frames_to_skip);
extern malloc_logger_t *malloc_logger;

// libmalloc's MALLOC_LOG_TYPE_ALLOCATE; realloc logs ALLOCATE | DEALLOCATE.
#define LOG_TYPE_ALLOCATE 2u

static _Atomic uint64_t thread_ids[MALLOC_COUNTER_CAPACITY];
static _Atomic uint64_t counts[MALLOC_COUNTER_CAPACITY];
static _Atomic int thread_count;

// Runs inside malloc on every thread: must not allocate, lock, or call back into malloc.
static void hook(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result,
                 uint32_t num_hot_frames_to_skip) {
    (void)arg1, (void)arg2, (void)arg3, (void)result, (void)num_hot_frames_to_skip;
    if (!(type & LOG_TYPE_ALLOCATE)) return;
    uint64_t self = 0;
    pthread_threadid_np(NULL, &self);
    int count = atomic_load_explicit(&thread_count, memory_order_acquire);
    for (int index = 0; index < count; index++) {
        if (atomic_load_explicit(&thread_ids[index], memory_order_relaxed) == self) {
            atomic_fetch_add_explicit(&counts[index], 1, memory_order_relaxed);
            return;
        }
    }
}

int malloc_counter_start(const uint64_t *threads, int count) {
    if (count < 0 || count > MALLOC_COUNTER_CAPACITY) return -1;
    if (malloc_logger != NULL && malloc_logger != hook) return -1;
    atomic_store_explicit(&thread_count, 0, memory_order_release);
    for (int index = 0; index < count; index++) {
        atomic_store_explicit(&thread_ids[index], threads[index], memory_order_relaxed);
        atomic_store_explicit(&counts[index], 0, memory_order_relaxed);
    }
    atomic_store_explicit(&thread_count, count, memory_order_release);
    malloc_logger = hook;
    return 0;
}

void malloc_counter_stop(void) {
    // A thread already inside `hook` finishes against the same set; later calls see no logger.
    if (malloc_logger == hook) malloc_logger = NULL;
    atomic_thread_fence(memory_order_seq_cst);
}

uint64_t malloc_counter_count(int index) {
    if (index < 0 || index >= MALLOC_COUNTER_CAPACITY) return 0;
    return atomic_load_explicit(&counts[index], memory_order_relaxed);
}
