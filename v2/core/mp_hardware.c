#define _DARWIN_C_SOURCE
#include "mp_hardware.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <libproc.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static bool number(CFTypeRef dict, CFStringRef key, uint64_t *out) {
    if (!dict || CFGetTypeID(dict) != CFDictionaryGetTypeID()) return false;
    CFNumberRef n = CFDictionaryGetValue(dict, key);
    int64_t x;
    if (!n || CFGetTypeID(n) != CFNumberGetTypeID() ||
        !CFNumberGetValue(n, kCFNumberSInt64Type, &x) || x < 0) return false;
    *out = (uint64_t)x;
    return true;
}

static void read_agx(mp_hardware_t *out) {
    io_service_t agx = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
    if (!agx) return;
    CFTypeRef perf = IORegistryEntryCreateCFProperty(agx, CFSTR("PerformanceStatistics"), NULL, 0);
    IOObjectRelease(agx);
    uint64_t percent;
    if (number(perf, CFSTR("Device Utilization %"), &percent) && percent <= 100 &&
        number(perf, CFSTR("Alloc system memory"), &out->gpu_alloc_bytes)) {
        out->gpu_available = true;
        out->gpu_util_pct = (float)percent;
        out->gpu_wall_ms = clock_gettime_nsec_np(CLOCK_REALTIME) / 1000000ULL;
    }
    if (perf) CFRelease(perf);
}

/* Do not attribute disk images, USB/SCSI bridges and virtual media to NVMe. */
static bool nvme_driver(io_service_t driver) {
    io_registry_entry_t parent;
    if (IORegistryEntryGetParentEntry(driver, kIOServicePlane, &parent) != KERN_SUCCESS) return false;
    bool yes = IOObjectConformsTo(parent, "IONVMeBlockStorageDevice") ||
               IOObjectConformsTo(parent, "IOEmbeddedNVMeBlockDevice");
    IOObjectRelease(parent);
    return yes;
}

static mp_storage_counters_t sum_drivers(io_iterator_t it) {
    mp_storage_counters_t sum = {0};
    io_service_t driver;
    while ((driver = IOIteratorNext(it))) {
        if (nvme_driver(driver)) {
            CFTypeRef stats = IORegistryEntryCreateCFProperty(driver, CFSTR("Statistics"), NULL, 0);
            uint64_t id, r, w;
            if (IORegistryEntryGetRegistryEntryID(driver, &id) == KERN_SUCCESS &&
                number(stats, CFSTR("Bytes (Read)"), &r) && number(stats, CFSTR("Bytes (Write)"), &w)) {
                sum.devices++;
                /* Order independent fingerprint of the physical endpoints. */
                sum.device_ids ^= (id ^ (id >> 17)) * 0x9e3779b97f4a7c15ULL;
                sum.reads += r;
                sum.writes += w;
            }
            if (stats) CFRelease(stats);
        }
        IOObjectRelease(driver);
    }
    return sum;
}

/* Any unrelated disk image or USB device invalidates a running iterator. The
 * partial sum is useless then, but a fresh pass usually succeeds. */
static mp_storage_counters_t read_storage(void) {
    mp_storage_counters_t sum = {0};
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"),
                                     &it) != KERN_SUCCESS) return sum;
    sum = sum_drivers(it);
    bool valid = IOIteratorIsValid(it);
    for (int retry = 0; !valid && retry < 3; ++retry) {
        IOIteratorReset(it);
        sum = sum_drivers(it);
        valid = IOIteratorIsValid(it);
    }
    if (!valid) sum.devices = 0;
    IOObjectRelease(it);
    sum.timestamp_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    return sum;
}

static void storage_rates(mp_storage_counters_t last, mp_storage_counters_t now, mp_hardware_t *out) {
    if (!now.devices || last.devices != now.devices || last.device_ids != now.device_ids ||
        now.timestamp_ns <= last.timestamp_ns || now.reads < last.reads || now.writes < last.writes) return;
    uint64_t dt = now.timestamp_ns - last.timestamp_ns;
    if (dt < MP_MIN_RATE_INTERVAL_NS || dt > 30000000000ULL) return;
    __uint128_t rx = (__uint128_t)(now.reads - last.reads) * 1000000000ULL / dt;
    __uint128_t tx = (__uint128_t)(now.writes - last.writes) * 1000000000ULL / dt;
    if (rx > UINT64_MAX || tx > UINT64_MAX) return;
    out->nvme_read_bps = (uint64_t)rx;
    out->nvme_write_bps = (uint64_t)tx;
    out->nvme_available = true;
}

/* Numeric-only maximum for the Hub and MCP when the process drawer is closed.
 * No name/path requests and no long-lived PID table in the hidden state. */
static uint64_t top_footprint(void) {
    pid_t pids[MP_PID_TABLE_CAP * 3 / 4];
    int bytes = proc_listpids(PROC_UID_ONLY, getuid(), pids, sizeof pids);
    uint64_t best = 0;
    if (bytes < 0 || (size_t)bytes > sizeof pids) return 0;
    for (size_t i = 0; i < (size_t)bytes / sizeof(pid_t); ++i) {
        struct rusage_info_v6 ri;
        if (!proc_pid_rusage(pids[i], RUSAGE_INFO_V6, (rusage_info_t *)&ri) &&
            ri.ri_phys_footprint > best) best = ri.ri_phys_footprint;
    }
    return best;
}

mp_hardware_t mp_sample_hardware(mp_hardware_sampler_t *state) {
    mp_hardware_t out = {0};
    read_agx(&out);
    mp_storage_counters_t current = read_storage();
    storage_rates(state->previous, current, &out);
    /* A failed or too early reading keeps the older baseline, so that the next
     * regular sample still has an interval to measure. */
    if (current.devices && (!state->previous.devices ||
        current.timestamp_ns - state->previous.timestamp_ns >= MP_MIN_RATE_INTERVAL_NS)) state->previous = current;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!state->footprint_ns || now - state->footprint_ns >= 10000000000ULL) {
        state->footprint_bytes = top_footprint();
        state->footprint_ns = now;
        state->footprint_valid = state->footprint_bytes > 0;
    }
    out.footprint_available = state->footprint_valid;
    out.top_proc_phys_footprint = state->footprint_bytes;
    return out;
}
