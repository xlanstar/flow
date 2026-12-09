#ifndef FLOW_MODULE_SDK_ALLOCATION_COUNTER_H
#define FLOW_MODULE_SDK_ALLOCATION_COUNTER_H

#include <stdint.h>

/// Starts counting the calling thread's heap allocations; 0, or -1 if another malloc logger is installed.
int flow_sdk_allocations_start(void);

/// Stops counting; the allocations since flow_sdk_allocations_start.
uint64_t flow_sdk_allocations_stop(void);

#endif
