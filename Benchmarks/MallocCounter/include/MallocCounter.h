#ifndef MALLOC_COUNTER_H
#define MALLOC_COUNTER_H

#include <stdint.h>

/// Most threads counted at once.
#define MALLOC_COUNTER_CAPACITY 32

/// Starts counting heap allocations (including `realloc`) made on `threads`, given as `pthread_threadid_np` ids.
/// Replaces the previous set and zeroes the counts. Returns 0, or -1 if `count` exceeds the capacity or another
/// `malloc_logger` is installed (MallocStackLogging).
int malloc_counter_start(const uint64_t *threads, int count);

/// Stops counting; counts stay readable.
void malloc_counter_stop(void);

/// Allocations on `threads[index]` of the last `malloc_counter_start`.
uint64_t malloc_counter_count(int index);

#endif
