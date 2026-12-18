#define _DARWIN_C_SOURCE
#include "mp_core.h"
#include <stdint.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

/* Exported by Darwin libsystem_malloc. Test executable only. The callback
 * must not allocate, log, take locks or call into Foundation. */
typedef void malloc_logger_t(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
extern malloc_logger_t *malloc_logger;
static _Thread_local volatile int measuring;
static _Thread_local volatile unsigned events;
static malloc_logger_t *prior_logger;
static pthread_t owner;
static mp_engine_t engine;
static volatile void *volatile escape;

static void count_heap(uint32_t type, uintptr_t a, uintptr_t b, uintptr_t c,
                       uintptr_t result, uint32_t skip) {
    /* dyld can allocate on a thread's first access to a TLS variable. */
    if (pthread_self() == owner && measuring) ++events;
    if (prior_logger) prior_logger(type,a,b,c,result,skip);
}

static unsigned control(void) {
    events = 0;
    measuring = 1;
    void *p = malloc(101);
    escape = p;
    p = realloc(p, 4097);
    escape = p;
    free(p);
    p = calloc(7, 201);
    escape = p;
    free(p);
    measuring = 0;
    return events;
}

static int run(uint32_t flags, const char *label) {
    enum { ROUNDS = 8, BURST = 1024 };
    uint32_t ok = UINT32_MAX;
    events = 0;
    for (int r = 0; r < ROUNDS; ++r) {
        /* Include real committing frames as well as debounced samples. */
        struct timespec delay = {0, 210000000};
        nanosleep(&delay, NULL);
        measuring = 1;
        for (int i = 0; i < BURST; i++) ok &= mp_tick(&engine, flags);
        measuring = 0;
    }
    unsigned transient_allocs = events;
    printf("malloc_logger %s ticks=%d committing=%d transient_allocs=%u mask=0x%x\n",
           label, ROUNDS * BURST, ROUNDS, transient_allocs, ok);
    return transient_allocs != 0 || (ok & flags) != flags;
}

int main(void) {
    if (mp_engine_init(&engine) != 0) return 1;
    mp_tick(&engine, MP_SAMPLE_FULL);
    owner = pthread_self();
    measuring = 0;
    events = 0;
    prior_logger = malloc_logger;
    malloc_logger = count_heap;
    unsigned probe = control();
    printf("malloc_logger TLS positive control events=%u\n", probe);
    int failed = probe < 5;
    failed |= run(MP_SAMPLE_STEADY, "STEADY");
    failed |= run(MP_SAMPLE_FULL, "FULL");
    failed |= run(MP_SAMPLE_PROCS, "PROCS");
    /* Also clean, although it only runs every few minutes. A Mac without a
     * Preboot volume cannot set the bit, so probe first. */
    if (mp_tick(&engine, MP_SAMPLE_APFS_SYS)) failed |= run(MP_SAMPLE_APFS_SYS, "APFS_SYS");
    /* Per-cluster load maps kernel pages. It must stay outside every mask. */
    uint64_t stamp = engine.cluster_last_ns;
    uint32_t every = UINT32_MAX & ~(uint32_t)(MP_SAMPLE_MOUNTLIST | MP_SAMPLE_NICLIST);
    mp_tick(&engine, every);
    if (engine.cluster_last_ns != stamp) failed = 1;
    malloc_logger = prior_logger;
    mp_engine_destroy(&engine);
    if (!failed) puts("PASS malloc_logger TLS transient_allocs == 0");
    return failed;
}
