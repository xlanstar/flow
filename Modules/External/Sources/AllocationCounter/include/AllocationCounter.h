#ifndef FLOW_ALLOCATION_COUNTER_H
#define FLOW_ALLOCATION_COUNTER_H

#include <stdint.h>

/// Starts counting the calling thread's heap allocations; 0, or -1 if another malloc logger is installed.
int flow_test_allocations_start(void);

/// Stops counting; the allocations since flow_test_allocations_start.
uint64_t flow_test_allocations_stop(void);

#endif
