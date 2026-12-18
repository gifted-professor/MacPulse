#ifndef MP_HARDWARE_H
#define MP_HARDWARE_H
#include "mp_core.h"

/* Owned exclusively by the hardware sampler queue. No IOKit objects are
 * shared with an engine, nor retained across hotplug or sleep. */
typedef struct {
    uint64_t timestamp_ns, device_ids, reads, writes;
    uint32_t devices;
} mp_storage_counters_t;

typedef struct {
    mp_storage_counters_t previous;
    uint64_t footprint_ns, footprint_bytes;
    bool footprint_valid;
} mp_hardware_sampler_t;

mp_hardware_t mp_sample_hardware(mp_hardware_sampler_t *state);
#endif
