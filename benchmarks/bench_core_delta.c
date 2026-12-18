/* Compile once against each checkout (-DMP_PREVIOUS for the old API).
 * Times in microseconds. Run the two binaries in alternating order. */
#include "mp_core.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#define SAMPLES 31
static mp_engine_t engine;
static volatile unsigned sink;
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static int cmp(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

static double p50(uint64_t *times, int n) {
    qsort(times, SAMPLES, sizeof(*times), cmp);
    return (double)times[SAMPLES / 2] / (1000.0 * n);
}

int main(void) {
    uint64_t fresh[SAMPLES], burst[SAMPLES], levels[SAMPLES], first_proc[SAMPLES], network[SAMPLES];
    int initialized = mp_engine_init(&engine);
    assert(initialized == 0);
    if (initialized) return 1;
    struct timespec delay = {0, 210000000};
    for (int k = 0; k < SAMPLES; k++) {
        nanosleep(&delay, NULL);
        uint64_t t = now();
        uint32_t flags = mp_tick(&engine, MP_SAMPLE_FULL);
        fresh[k] = now() - t;
        assert((flags & MP_SAMPLE_FULL) == MP_SAMPLE_FULL);
        if ((flags & MP_SAMPLE_FULL) != MP_SAMPLE_FULL) return 1;
        t = now();
        for (int i = 0; i < 1000; i++) mp_tick(&engine, MP_SAMPLE_FULL);
        burst[k] = now() - t;
        t = now();
        for (int i = 0; i < 1000; i++) mp_tick(&engine, MP_SAMPLE_NETWORK);
        network[k] = now() - t;
        t = now();
        for (int i = 0; i < 10000; i++) {
#ifdef MP_PREVIOUS
            mp_health_t h;
            mp_compute_health(&engine, &h);
            sink = h.level;
#else
            sink = mp_health_level(&engine);
#endif
        }
        levels[k] = now() - t;
        t = now();
        mp_engine_t *proc = calloc(1, sizeof *proc);
        assert(proc);
        if (!proc) return 1;
#ifdef MP_PREVIOUS
        mp_engine_init(proc);
#endif
        mp_tick(proc, MP_SAMPLE_PROCS);
        first_proc[k] = now() - t;
        assert(proc->proc_scanned > 0);
        if (!proc->proc_scanned) return 1;
        mp_engine_destroy(proc);
        free(proc);
    }
    printf("{\"samples\":%d,\"fresh_us\":%.4f,\"burst_us\":%.4f,\"network_burst_us\":%.4f,"
           "\"health_level_us\":%.6f,\"proc_init_and_first_sample_us\":%.3f}\n",
           SAMPLES, p50(fresh, 1), p50(burst, 1000), p50(network, 1000),
           p50(levels, 10000), p50(first_proc, 1));
    mp_engine_destroy(&engine);
    return 0;
}
