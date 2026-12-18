#define _DARWIN_C_SOURCE
#include <IOKit/IOKitLib.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>

/* The registry changes under the iterator this many times. */
static int invalid_passes, resets;
static boolean_t injected_valid(io_iterator_t it) {
    if (invalid_passes > 0) { --invalid_passes; return false; }
    return IOIteratorIsValid(it);
}
static void injected_reset(io_iterator_t it) {
    ++resets;
    IOIteratorReset(it);
}
static uint64_t uptime; /* zero uses the real clock */
static uint64_t injected_clock(clockid_t id) {
    return uptime && id == CLOCK_UPTIME_RAW ? uptime : clock_gettime_nsec_np(id);
}
#define IOIteratorIsValid injected_valid
#define IOIteratorReset injected_reset
#define clock_gettime_nsec_np injected_clock
#include "../v2/core/mp_hardware.c"
#undef clock_gettime_nsec_np
#undef IOIteratorReset
#undef IOIteratorIsValid

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "Hardware failure at %d\n", __LINE__); return 1; } } while (0)
static int test_registry_churn(void) {
    mp_storage_counters_t calm = read_storage();
    CHECK(resets == 0);
    for (int churn = 1; churn <= 3; ++churn) {
        resets = 0;
        invalid_passes = churn;
        mp_storage_counters_t now = read_storage();
        /* Every pass starts from zero. A leftover would cancel the fingerprint. */
        CHECK(resets == churn && now.devices == calm.devices && now.device_ids == calm.device_ids);
        CHECK(now.reads >= calm.reads && now.writes >= calm.writes);
        CHECK(!calm.devices || now.reads - calm.reads < calm.reads + (1ULL << 40));
    }
    resets = 0;
    invalid_passes = 4;
    CHECK(read_storage().devices == 0 && resets == 3 && !invalid_passes);
    return 0;
}

static int test_baseline(void) {
    const uint64_t second = 1000000000ULL, t0 = 1000 * second;
    mp_hardware_sampler_t state = {0};
    uptime = t0;
    mp_hardware_t s = mp_sample_hardware(&state);
    const bool nvme = state.previous.devices > 0;
    CHECK(!s.nvme_available && state.previous.timestamp_ns == (nvme ? t0 : 0));
    /* Too early, for example the wake handler right after a regular sample. */
    for (int i = 1; i <= 3; ++i) {
        uptime = t0 + (uint64_t)i * 60000000ULL;
        s = mp_sample_hardware(&state);
        CHECK(!s.nvme_available && state.previous.timestamp_ns == (nvme ? t0 : 0));
    }
    uptime = t0 + MP_MIN_RATE_INTERVAL_NS;
    s = mp_sample_hardware(&state);
    CHECK(s.nvme_available == nvme && state.previous.timestamp_ns == (nvme ? uptime : 0));
    /* A reading lost to churn costs one sample, not two. */
    const uint64_t kept = state.previous.timestamp_ns;
    uptime = t0 + 2 * second;
    invalid_passes = 4;
    s = mp_sample_hardware(&state);
    CHECK(!s.nvme_available && state.previous.timestamp_ns == kept);
    uptime = t0 + 4 * second;
    s = mp_sample_hardware(&state);
    CHECK(s.nvme_available == nvme && state.previous.timestamp_ns == (nvme ? uptime : 0));
    uptime = 0;
    return 0;
}

int main(void) {
    if (test_registry_churn() || test_baseline()) return 1;
    puts("PASS NVMe counters: 3 retries on registry churn, baseline kept through early and failed samples");
    mp_storage_counters_t a = {1,18,100,200,1}, b = {2000000001,18,150,300,1};
    mp_hardware_t s = {0};
    storage_rates(a,b,&s);
    CHECK(s.nvme_available && s.nvme_read_bps == 25 && s.nvme_write_bps == 50);
    s = (mp_hardware_t){0};
    b.device_ids++;
    storage_rates(a,b,&s);
    CHECK(!s.nvme_available);
    b.device_ids--;
    b.reads = 0;
    storage_rates(a,b,&s);
    CHECK(!s.nvme_available);
    mp_hardware_sampler_t state = {0};
    s = mp_sample_hardware(&state);
    CHECK(!s.nvme_available);
    CHECK(s.gpu_available == (s.gpu_wall_ms > 0));
    struct timespec delay = {0, 300000000};
    nanosleep(&delay, NULL);
    uint64_t before = clock_gettime_nsec_np(CLOCK_REALTIME) / 1000000ULL;
    s = mp_sample_hardware(&state);
    uint64_t after = clock_gettime_nsec_np(CLOCK_REALTIME) / 1000000ULL;
    if (s.gpu_available) CHECK(s.gpu_wall_ms >= before && s.gpu_wall_ms <= after);
    else CHECK(s.gpu_wall_ms == 0);
    CHECK(s.footprint_available && s.top_proc_phys_footprint > 0);
    CHECK(s.gpu_util_pct >= 0 && s.gpu_util_pct <= 100);
    if (state.previous.devices) CHECK(s.nvme_available);
    printf("PASS E1 IOKit GPU=%d %.1f%% alloc=%llu NVMe=%d devices=%u read=%llu write=%llu B/s max_phys_footprint=%llu reset+hotplug guarded\n",
        s.gpu_available,s.gpu_util_pct,s.gpu_alloc_bytes,s.nvme_available,state.previous.devices,
        s.nvme_read_bps,s.nvme_write_bps,s.top_proc_phys_footprint);
}
