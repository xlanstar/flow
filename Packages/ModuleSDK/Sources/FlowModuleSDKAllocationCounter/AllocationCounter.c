// Counts heap allocations on one thread for TestDisplayNode.encodeAllocations, as Flow checks its own nodes; tests only.
#include "FlowModuleSDKAllocationCounter.h"

#include <pthread.h>
#include <stdatomic.h>

// libmalloc calls this after every allocation and free in every zone; not public API, as Instruments uses it.
typedef void(malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result,
                              uint32_t num_hot_frames_to_skip);
extern malloc_logger_t *malloc_logger;

// libmalloc's MALLOC_LOG_TYPE_ALLOCATE; realloc logs ALLOCATE | DEALLOCATE.
#define LOG_TYPE_ALLOCATE 2u

static _Atomic uint64_t counted_thread;
static _Atomic uint64_t allocations;

// Runs inside malloc on every thread: must not allocate, lock, or call back into malloc.
static void hook(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result,
                 uint32_t num_hot_frames_to_skip) {
    (void)arg1, (void)arg2, (void)arg3, (void)result, (void)num_hot_frames_to_skip;
    if (!(type & LOG_TYPE_ALLOCATE)) return;
    uint64_t self = 0;
    pthread_threadid_np(NULL, &self);
    if (self == atomic_load_explicit(&counted_thread, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&allocations, 1, memory_order_relaxed);
    }
}

int flow_sdk_allocations_start(void) {
    if (malloc_logger != NULL) return -1;
    uint64_t self = 0;
    pthread_threadid_np(NULL, &self);
    atomic_store(&counted_thread, self);
    atomic_store(&allocations, 0);
    malloc_logger = hook;
    return 0;
}

uint64_t flow_sdk_allocations_stop(void) {
    if (malloc_logger == hook) malloc_logger = NULL;
    atomic_thread_fence(memory_order_seq_cst);
    return atomic_load(&allocations);
}
