/*
 * MacPulse v4 — C11 telemetry core (implementation).
 * See mp_core.h for the public contract.
 */
#include "mp_core.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <errno.h>
#include <libproc.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <math.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

_Static_assert((MP_PID_TABLE_CAP & (MP_PID_TABLE_CAP - 1)) == 0, "PID table capacity must be a power of two");
_Static_assert(MP_PID_TABLE_CAP >= 2, "PID table too small");
_Static_assert(MP_CPU_HIST_LEN <= 255 && MP_NET_HIST_LEN <= 255, "ring indices are uint8_t");
_Static_assert(MP_MIB_MAX >= CTL_MAXNAME, "MIB buffer must hold CTL_MAXNAME entries");
_Static_assert(CPU_STATE_MAX == 4, "prev_cpu_ticks sized for CPU_STATE_MAX == 4");

#define MP_PID_MASK   ((uint32_t)(MP_PID_TABLE_CAP - 1))
#define MP_PID_SHIFT  (32u - (uint32_t)__builtin_ctz(MP_PID_TABLE_CAP))

#define MP_MIN_VOLUME_BYTES    1000000000ll   /* v1: ignore <= 1 GB mounts */
#define MP_GIB                 1073741824.0
#define MP_MIB                 1048576.0

static const char kLabelNetwork[] = "网络";
static const char kLabelOffline[] = "离线";

/* ======================================================================== */
/* Small helpers                                                             */
/* ======================================================================== */

static inline uint64_t mp_now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static inline uint64_t mp_wall_ms(void) {
    return clock_gettime_nsec_np(CLOCK_REALTIME) / 1000000ULL;
}

/* Drop a trailing incomplete UTF-8 sequence left by byte-level truncation. */
static void mp_utf8_trim_tail(char *buf) {
    size_t len = strlen(buf);
    if (len == 0) return;
    size_t i = len;
    size_t cont = 0;
    while (i > 0 && cont < 4 && (((unsigned char)buf[i - 1]) & 0xC0u) == 0x80u) {
        i--;
        cont++;
    }
    if (i == 0) {               /* only continuation bytes: malformed, drop */
        buf[0] = '\0';
        return;
    }
    unsigned char lead = (unsigned char)buf[i - 1];
    size_t need;
    if (lead < 0x80u)               need = 1;
    else if ((lead & 0xE0u) == 0xC0u) need = 2;
    else if ((lead & 0xF0u) == 0xE0u) need = 3;
    else if ((lead & 0xF8u) == 0xF0u) need = 4;
    else                              need = 1;
    if (lead < 0x80u) {
        if (cont > 0) buf[i] = '\0';     /* stray continuation bytes */
        return;
    }
    if (cont + 1 < need) buf[i - 1] = '\0';
}

/* strlcpy that never leaves a split UTF-8 code point. `n` limits source bytes. */
static void mp_copy_utf8(char *dst, size_t cap, const char *src, size_t n) {
    if (cap == 0) return;
    size_t len = 0;
    while (len < n && src[len] != '\0') len++;
    bool truncated = false;
    if (len > cap - 1) {
        len = cap - 1;
        truncated = true;
    }
    memcpy(dst, src, len);
    dst[len] = '\0';
    if (truncated) mp_utf8_trim_tail(dst);
}

__attribute__((format(printf, 3, 4)))
static int mp_snprintf(char *buf, size_t cap, const char *fmt, ...) {
    if (!buf) cap = 0;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, cap, fmt, ap);
    va_end(ap);
    if (!cap) return n;
    if (n < 0) {
        buf[0] = '\0';
        return n;
    }
    if ((size_t)n >= cap) mp_utf8_trim_tail(buf);
    return n;
}

static void mp_ring_push(float *buf, uint8_t len, uint8_t *head, uint8_t *count, float v) {
    buf[*head] = v;
    *head = (uint8_t)((*head + 1u) % len);
    if (*count < len) (*count)++;
}

static inline float mp_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

/* ======================================================================== */
/* Lifecycle                                                                 */
/* ======================================================================== */

static void mp_trim_ascii_ws(char *s) {
    size_t len = strlen(s);
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\n' || s[len - 1] == '\r')) {
        s[--len] = '\0';
    }
    size_t lead = 0;
    while (s[lead] == ' ' || s[lead] == '\t') lead++;
    if (lead > 0) memmove(s, s + lead, len - lead + 1);
}

static bool mp_resolve_mib(const char *name, int *mib, size_t *len) {
    size_t n = MP_MIB_MAX;
    if (sysctlnametomib(name, mib, &n) != 0 || n == 0) {
        *len = 0;
        return false;
    }
    *len = n;
    return true;
}

static int mp_ifalldata(struct ifmibdata *buf, size_t *bytes) {
    int mib[6] = { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFALLDATA, 0, IFDATA_GENERAL };
    return sysctl(mib, 6, buf, bytes, NULL, 0);
}

static bool mp_reserve_nics(mp_engine_t *e) {
    size_t bytes = 0;
    if (mp_ifalldata(NULL, &bytes) != 0 || bytes % sizeof(struct ifmibdata)) return false;
    size_t count = MAX(bytes / sizeof(struct ifmibdata), e->nic_count);
    if (count > UINT32_MAX / 2) return false;
    size_t capacity = MAX(count * 2, MP_MAX_NICS);
    if (e->ifmib_capacity < capacity) {
        struct ifmibdata *buf = calloc(capacity, sizeof(*buf));
        mp_nic_t *nics = calloc(capacity * 2, sizeof(*nics));
        if (!buf || !nics) { free(buf); free(nics); return false; }
        if (e->nic_count) memcpy(nics, e->nics, sizeof(*nics) * e->nic_count);
        free(e->ifmib_buf);
        free(e->nics);
        e->ifmib_buf = buf;
        e->nics = nics;
        e->ifmib_capacity = capacity;
    }
    e->ifmib_needs_growth = false;
    return true;
}

static bool mp_reserve_mounts(mp_engine_t *e) {
    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    if (count < 1 || (size_t)count > INT_MAX / sizeof(struct statfs) / 2) return false;
    size_t capacity = (size_t)count * 2;
    if (e->mount_capacity < capacity) {
        struct statfs *buf = calloc(capacity, sizeof(*buf));
        if (!buf) return false;
        free(e->mount_buf);
        e->mount_buf = buf;
        e->mount_capacity = capacity;
    }
    e->mount_needs_growth = false;
    return true;
}

bool mp_engine_reserve_pending(mp_engine_t *e) {
    if (!e) return false;
    bool nics = !e->ifmib_needs_growth || mp_reserve_nics(e);
    bool mounts = !e->mount_needs_growth || mp_reserve_mounts(e);
    return nics && mounts;
}

/* ======================================================================== */
/* CPU clusters (cold path)                                                  */
/* ======================================================================== */

static mp_core_kind_t mp_core_kind_named(const char *name) {
    switch (name[0]) {
    case 'S': return MP_CORE_S;     /* Super       */
    case 'P': return MP_CORE_P;     /* Performance */
    case 'E': return MP_CORE_E;     /* Efficiency  */
    default:  return MP_CORE_UNKNOWN;
    }
}

uint32_t mp_resolve_clusters(const char raw[MP_MAX_CPUS], uint32_t ncpu, const mp_perflevel_t *levels,
                             uint32_t nlevels, uint8_t kinds[MP_MAX_CPUS], mp_clusters_t *out) {
    static const char order[] = "SPME";     /* fastest first, among the letters a chip uses */
    enum { LETTERS = sizeof(order) - 1 };
    uint32_t cores[LETTERS] = {0}, present[LETTERS], used = 0;
    mp_core_kind_t kind[LETTERS] = {0};
    if (ncpu > MP_MAX_CPUS) ncpu = MP_MAX_CPUS;
    for (uint32_t i = 0; i < ncpu; ++i) {
        const char *at = raw[i] ? strchr(order, raw[i]) : NULL;
        if (at) ++cores[at - order];
    }
    for (uint32_t l = 0; l < LETTERS; ++l) if (cores[l]) present[used++] = l;

    bool named = used > 0 && used == nlevels;
    for (uint32_t i = 0; named && i < used; ++i) {
        kind[present[i]] = mp_core_kind_named(levels[i].name);
        named = kind[present[i]] != MP_CORE_UNKNOWN && levels[i].cores == cores[present[i]];
    }
    if (!named) {
        /* 'M' is the middle tier. Next to it a 'P' is the top one. */
        bool shifted = cores[2] && cores[1] && !cores[0];
        kind[0] = MP_CORE_S;
        kind[1] = shifted ? MP_CORE_S : MP_CORE_P;
        kind[2] = MP_CORE_P;
        kind[3] = MP_CORE_E;
    }

    uint32_t count[MP_CORE_KINDS] = {0};
    memset(kinds, MP_CORE_UNKNOWN, MP_MAX_CPUS);
    for (uint32_t i = 0; i < ncpu; ++i) {
        const char *at = raw[i] ? strchr(order, raw[i]) : NULL;
        if (!at) continue;
        kinds[i] = (uint8_t)kind[at - order];
        ++count[kinds[i]];
    }
    memset(out, 0, sizeof(*out));
    out->e_core_count = count[MP_CORE_E];
    out->p_core_count = count[MP_CORE_P];
    out->s_core_count = count[MP_CORE_S];
    out->has_s_cluster = count[MP_CORE_S] > 0;
    out->cluster_count = (count[MP_CORE_E] > 0) + (count[MP_CORE_P] > 0) + (count[MP_CORE_S] > 0);
    return out->cluster_count;
}

bool mp_cluster_usage(const uint8_t kinds[MP_MAX_CPUS], uint32_t ncpu, const uint32_t (*prev)[4],
                      const uint32_t (*now)[4], mp_clusters_t *out) {
    uint64_t busy[MP_CORE_KINDS] = {0}, total[MP_CORE_KINDS] = {0}, elapsed = 0;
    if (ncpu > MP_MAX_CPUS) ncpu = MP_MAX_CPUS;
    for (uint32_t i = 0; i < ncpu; ++i) {
        if (kinds[i] == MP_CORE_UNKNOWN || kinds[i] >= MP_CORE_KINDS) continue;
        for (unsigned s = 0; s < 4; ++s) {
            uint32_t delta = now[i][s] - prev[i][s];    /* modulo 2^32 */
            total[kinds[i]] += delta;
            if (s != CPU_STATE_IDLE) busy[kinds[i]] += delta;
            elapsed += delta;
        }
    }
    if (!elapsed) return false;
    float pct[MP_CORE_KINDS];
    for (unsigned k = 0; k < MP_CORE_KINDS; ++k) {
        /* A cluster that was powered down the whole interval counts no ticks. */
        uint64_t basis = total[k] ? (busy[k] * 10000 + total[k] / 2) / total[k] : 0;
        pct[k] = (float)basis / 100.0f;
    }
    out->e_core_pct = pct[MP_CORE_E];
    out->p_core_pct = pct[MP_CORE_P];
    out->s_core_pct = pct[MP_CORE_S];
    out->valid = true;
    return true;
}

static bool mp_registry_uint(io_registry_entry_t node, CFStringRef key, uint32_t *out) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(node, key, kCFAllocatorDefault, 0);
    if (!v) return false;
    bool ok = false;
    if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        int64_t n = -1;
        ok = CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &n) && n >= 0 && n <= UINT32_MAX;
        if (ok) *out = (uint32_t)n;
    } else if (CFGetTypeID(v) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)v) >= (CFIndex)sizeof(*out)) {
        memcpy(out, CFDataGetBytePtr((CFDataRef)v), sizeof(*out));
        ok = true;
    }
    CFRelease(v);
    return ok;
}

/* The device tree stores the letter as "P\0" data. */
static char mp_registry_letter(io_registry_entry_t node, CFStringRef key) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(node, key, kCFAllocatorDefault, 0);
    if (!v) return 0;
    char letter = 0;
    if (CFGetTypeID(v) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)v) > 0) {
        letter = (char)CFDataGetBytePtr((CFDataRef)v)[0];
    } else if (CFGetTypeID(v) == CFStringGetTypeID()) {
        char text[8];
        if (CFStringGetCString((CFStringRef)v, text, sizeof(text), kCFStringEncodingUTF8)) letter = text[0];
    }
    CFRelease(v);
    return letter;
}

/* Leaves clusters zeroed when the registry does not describe the CPUs. */
static void mp_load_topology(mp_engine_t *e) {
    char raw[MP_MAX_CPUS] = {0};
    /* The same node sits in both planes, but on some systems its cpuN children
     * are attached only in the device tree. */
    static const struct { const char *path, *plane; } places[] = {
        { "IOService:/AppleARMPE/cpus", kIOServicePlane },
        { "IODeviceTree:/cpus", kIODeviceTreePlane },
    };
    uint32_t described = 0;
    for (unsigned p = 0; p < sizeof(places) / sizeof(*places) && !described; ++p) {
        io_registry_entry_t cpus = IORegistryEntryFromPath(kIOMainPortDefault, places[p].path);
        if (cpus == IO_OBJECT_NULL) continue;
        io_iterator_t it = IO_OBJECT_NULL;
        if (IORegistryEntryGetChildIterator(cpus, places[p].plane, &it) == KERN_SUCCESS) {
            for (io_registry_entry_t cpu; (cpu = IOIteratorNext(it)) != IO_OBJECT_NULL; IOObjectRelease(cpu)) {
                uint32_t id;
                if (!mp_registry_uint(cpu, CFSTR("logical-cpu-id"), &id) || id >= MP_MAX_CPUS) continue;
                raw[id] = mp_registry_letter(cpu, CFSTR("cluster-type"));
                described += raw[id] != 0;
            }
            IOObjectRelease(it);
        }
        IOObjectRelease(cpus);
    }
    if (!described) return;

    mp_perflevel_t levels[MP_CORE_KINDS];
    memset(levels, 0, sizeof(levels));
    int32_t found = 0;
    size_t sz = sizeof(found);
    if (sysctlbyname("hw.nperflevels", &found, &sz, NULL, 0) != 0 || found < 0 || found > MP_CORE_KINDS) found = 0;
    for (int32_t i = 0; i < found; ++i) {
        char key[48];
        int32_t cores = 0;
        snprintf(key, sizeof(key), "hw.perflevel%d.name", i);
        sz = sizeof(levels[i].name) - 1;
        if (sysctlbyname(key, levels[i].name, &sz, NULL, 0) != 0) levels[i].name[0] = '\0';
        snprintf(key, sizeof(key), "hw.perflevel%d.logicalcpu_max", i);
        sz = sizeof(cores);
        if (sysctlbyname(key, &cores, &sz, NULL, 0) == 0 && cores > 0) levels[i].cores = (uint32_t)cores;
    }
    mp_resolve_clusters(raw, e->cpu.core_count, levels, (uint32_t)found, e->core_cluster, &e->clusters);
}

bool mp_sample_clusters(mp_engine_t *e) {
    if (e == NULL || e->host_port == MACH_PORT_NULL || e->clusters.cluster_count == 0) return false;
    uint64_t now = mp_now_ns();
    if (e->cluster_primed && now - e->cluster_last_ns < MP_MIN_RATE_INTERVAL_NS) return true;
    if (!e->cluster_primed || now - e->cluster_last_ns > MP_CLUSTER_MAX_GAP_NS) e->cluster_primed = e->clusters.valid = false;
    natural_t ncpu = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t words = 0;
    if (host_processor_info(e->host_port, PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &words) != KERN_SUCCESS) return false;
    bool ok = info != NULL && ncpu > 0 && words >= ncpu * CPU_STATE_MAX;
    if (ok) {
        uint32_t ticks[MP_MAX_CPUS][4] = {{0}};
        uint32_t n = ncpu < MP_MAX_CPUS ? ncpu : MP_MAX_CPUS;
        memcpy(ticks, info, n * sizeof(*ticks));
        bool elapsed = e->cluster_primed && mp_cluster_usage(e->core_cluster, n, e->core_ticks, ticks, &e->clusters);
        if (elapsed || !e->cluster_primed) {
            memcpy(e->core_ticks, ticks, sizeof(ticks));
            e->cluster_last_ns = now;
            e->cluster_primed = true;
        }
    }
    if (info) vm_deallocate(mach_task_self(), (vm_address_t)info, words * sizeof(*info));
    return ok;
}

int mp_engine_init(mp_engine_t *e) {
    if (e == NULL) return -1;
    memset(e, 0, sizeof(*e));
    int rc = 0;

    e->host_port = mach_host_self();

    if (mach_timebase_info(&e->timebase) != KERN_SUCCESS || e->timebase.denom == 0 || e->timebase.numer == 0) {
        e->timebase.numer = 1;
        e->timebase.denom = 1;
        rc = -1;
    }

    vm_size_t page = 0;
    if (host_page_size(e->host_port, &page) != KERN_SUCCESS || page == 0) {
        page = (vm_size_t)vm_kernel_page_size;
        if (page == 0) page = 16384;
    }
    e->page_size = (uint64_t)page;

    {
        int mib[2] = { CTL_HW, HW_MEMSIZE };
        uint64_t mem = 0;
        size_t sz = sizeof(mem);
        if (sysctl(mib, 2, &mem, &sz, NULL, 0) != 0) {
            mem = 0;
            rc = -1;
        }
        e->total_ram_bytes = mem;
    }

    {
        int mib[2] = { CTL_HW, HW_NCPU };
        int ncpu = 0;
        size_t sz = sizeof(ncpu);
        if (sysctl(mib, 2, &ncpu, &sz, NULL, 0) != 0 || ncpu <= 0) {
            ncpu = 1;
            rc = -1;
        }
        e->cpu.core_count = (uint32_t)ncpu;
    }

    {
        char brand[256];
        size_t sz = sizeof(brand);
        memset(brand, 0, sizeof(brand));
        if (sysctlbyname("machdep.cpu.brand_string", brand, &sz, NULL, 0) == 0) {
            brand[sizeof(brand) - 1] = '\0';
            mp_trim_ascii_ws(brand);
        } else {
            brand[0] = '\0';
        }
        if (brand[0] == '\0') mp_copy_utf8(brand, sizeof(brand), "Apple Silicon", SIZE_MAX);
        mp_copy_utf8(e->cpu.chip_name, sizeof(e->cpu.chip_name), brand, sizeof(brand));
    }

    (void)mp_resolve_mib("vm.swapusage", e->mib_swap, &e->mib_swap_len);
    (void)mp_resolve_mib("kern.memorystatus_vm_pressure_level", e->mib_pressure, &e->mib_pressure_len);
    (void)mp_resolve_mib("kern.memorystatus_level", e->mib_mem_level, &e->mib_mem_level_len);

    mp_load_topology(e);
    (void)mp_sample_clusters(e);

    /* Defaults mirroring v1's initial model values. */
    e->cpu.idle_pct = 100.0f;
    e->mem.total_bytes = e->total_ram_bytes;
    e->mem.pressure = MP_PRESSURE_NORMAL;
    e->mem.headroom_pct = 100;
    e->battery.present = false;
    e->battery.time_remaining_min = -1;
    e->thermal = MP_THERMAL_NOMINAL;
    mp_copy_utf8(e->net.iface_label, sizeof(e->net.iface_label), kLabelOffline, SIZE_MAX);

    /* Prime CPU baseline + memory, NIC list + counter baseline, mounts + volumes. */
    e->mount_needs_growth = e->ifmib_needs_growth = true;
    if (!mp_engine_reserve_pending(e)) rc = -1;
    uint32_t want = MP_SAMPLE_CPU_MEM | MP_SAMPLE_NICLIST | MP_SAMPLE_NETWORK | MP_SAMPLE_MOUNTLIST | MP_SAMPLE_VOLUMES;
    uint32_t got = mp_tick(e, want);
    if ((got & (MP_SAMPLE_CPU_MEM | MP_SAMPLE_MOUNTLIST)) != (MP_SAMPLE_CPU_MEM | MP_SAMPLE_MOUNTLIST)) rc = -1;
    /* Query each medium once, then apply after enumeration. Setters may
     * reorder volumes when an external device was previously misclassified. */
    mp_volume_t media[MP_MAX_VOLUMES];
    memcpy(media, e->volumes, sizeof(*media) * e->volume_count);
    for (uint32_t i = 0; i < e->volume_count; ++i) {
        bool internal;
        if (mp_media_is_internal(media[i].bsd_name, &internal))
            mp_set_volume_internal(e, media[i].path, media[i].bsd_name, internal);
    }
    return rc;
}

void mp_engine_destroy(mp_engine_t *e) {
    if (e == NULL) return;
    free(e->mount_buf);
    free(e->ifmib_buf);
    free(e->nics);
    e->mount_buf = NULL;
    e->ifmib_buf = NULL;
    e->nics = NULL;
    e->mount_capacity = e->ifmib_capacity = e->nic_count = 0;
    e->ifmib_needs_growth = e->mount_needs_growth = e->net_primed = false;
    if (e->host_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), e->host_port);
        e->host_port = MACH_PORT_NULL;
    }
}

/* ======================================================================== */
/* CPU + load + uptime + memory                                              */
/* ======================================================================== */

static bool mp_sample_cpu(mp_engine_t *e) {
    uint64_t now = mp_now_ns();
    if (e->cpu_primed && now - e->cpu_last_ns < MP_MIN_RATE_INTERVAL_NS) return true;
    /* macOS may return unchanged counters: keep the original sample time on
     * a zero delta and invalidate on a failed read or a new baseline. */
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(e->host_port, HOST_CPU_LOAD_INFO, (host_info_t)&info, &count) != KERN_SUCCESS ||
        count != HOST_CPU_LOAD_INFO_COUNT) {
        e->cpu.cpu_wall_ms = 0;
        return false;
    }

    if (!e->cpu_primed) {
        e->cpu.cpu_wall_ms = 0;
        for (int i = 0; i < CPU_STATE_MAX; i++) e->prev_cpu_ticks[i] = (uint32_t)info.cpu_ticks[i];
        e->cpu_last_ns = now;
        e->cpu_primed = true;
        return true;
    }

    /* natural_t counters wrap; unsigned 32-bit subtraction handles it. */
    uint32_t du = (uint32_t)info.cpu_ticks[CPU_STATE_USER]   - e->prev_cpu_ticks[CPU_STATE_USER];
    uint32_t ds = (uint32_t)info.cpu_ticks[CPU_STATE_SYSTEM] - e->prev_cpu_ticks[CPU_STATE_SYSTEM];
    uint32_t di = (uint32_t)info.cpu_ticks[CPU_STATE_IDLE]   - e->prev_cpu_ticks[CPU_STATE_IDLE];
    uint32_t dn = (uint32_t)info.cpu_ticks[CPU_STATE_NICE]   - e->prev_cpu_ticks[CPU_STATE_NICE];
    uint64_t total = (uint64_t)du + ds + di + dn;

    if (total > 0) {
        double inv = 100.0 / (double)total;
        double u = (double)((uint64_t)du + dn) * inv;
        double s = (double)ds * inv;
        double t = u + s;
        if (t > 100.0) t = 100.0;
        if (t < 0.0) t = 0.0;
        e->cpu.user_pct = (float)u;
        e->cpu.system_pct = (float)s;
        e->cpu.total_pct = (float)t;
        e->cpu.idle_pct = (float)(100.0 - t);
        e->cpu.cpu_wall_ms = mp_wall_ms();
        e->cpu.history_version++;
        mp_ring_push(e->cpu.history, MP_CPU_HIST_LEN, &e->cpu.hist_head, &e->cpu.hist_count, (float)t);
    }

    for (int i = 0; i < CPU_STATE_MAX; i++) e->prev_cpu_ticks[i] = (uint32_t)info.cpu_ticks[i];
    e->cpu_last_ns = now;
    return true;
}

static void mp_sample_load_uptime(mp_engine_t *e) {
    int mib[2] = { CTL_VM, VM_LOADAVG };
    struct loadavg la;
    size_t sz = sizeof(la);
    if (sysctl(mib, 2, &la, &sz, NULL, 0) == 0 && la.fscale > 0) {
        double fs = (double)la.fscale;
        e->cpu.load_1m = (double)la.ldavg[0] / fs;
        e->cpu.load_5m = (double)la.ldavg[1] / fs;
        e->cpu.load_15m = (double)la.ldavg[2] / fs;
    }
    e->uptime_sec = (int64_t)(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000000ull);
}

/* Swap occupancy limits scale with RAM. Engines without a plausible RAM size
 * keep the absolute ones. */
uint64_t mp_swap_warn_bytes(const mp_memory_t *m) {
    return m->total_bytes >= (1ull << 30)
        ? MIN(12ull << 30, MAX(2ull << 30, (m->total_bytes * 15ull) / 100ull)) : (12ull << 30);
}

uint64_t mp_swap_crit_bytes(const mp_memory_t *m) {
    return m->total_bytes >= (1ull << 30)
        ? MIN(24ull << 30, (m->total_bytes * 35ull) / 100ull) : (24ull << 30);
}

static uint64_t mp_swap_cap_bytes(const mp_memory_t *m) {
    return m->total_bytes >= (1ull << 30) ? MIN(12ull << 30, m->total_bytes / 4) : (12ull << 30);
}

#define MP_THRASH_IN_PPS     64.0f
#define MP_THRASH_TOTAL_PPS  128.0f
#define MP_THRASH_SEVERE_PPS 256.0f

/* swapins/swapouts count pages moved between the compressor and the swap
 * files. vm.pageouts also counts ordinary file write-back, so it is not used. */
static void mp_update_paging(mp_engine_t *e, uint64_t now, uint64_t ins, uint64_t outs) {
    mp_memory_t *m = &e->mem;
    if (e->vm_stat_primed && now - e->vm_stat_last_ns < MP_MIN_RATE_INTERVAL_NS) return;
    if (e->vm_stat_primed && ins >= e->prev_swapins && outs >= e->prev_swapouts) {
        const double inv = 1e9 / (double)(now - e->vm_stat_last_ns);
        m->swapin_pages_per_sec = (float)((double)(ins - e->prev_swapins) * inv);
        m->swapout_pages_per_sec = (float)((double)(outs - e->prev_swapouts) * inv);
        bool busy = m->swapin_pages_per_sec > MP_THRASH_IN_PPS ||
                    m->swapin_pages_per_sec + m->swapout_pages_per_sec > MP_THRASH_TOTAL_PPS;
        if (!busy) e->thrash_streak = 0;
        else if (e->thrash_streak < UINT8_MAX) e->thrash_streak++;
        m->swap_thrashing = e->thrash_streak >= 2 || m->swapin_pages_per_sec > MP_THRASH_SEVERE_PPS;
    } else {
        m->swapin_pages_per_sec = m->swapout_pages_per_sec = 0;
        m->swap_thrashing = false;
        e->thrash_streak = 0;
        e->vm_stat_primed = true;
    }
    e->prev_swapins = ins;
    e->prev_swapouts = outs;
    e->vm_stat_last_ns = now;
}

static bool mp_sample_memory(mp_engine_t *e) {
    /* Keep the last pressure level for display, but never stamp a fallback as fresh. */
    e->mem.pressure_wall_ms = 0;
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(e->host_port, HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS) {
        return false;
    }
    const uint64_t ps = e->page_size;
    const uint64_t total = e->total_ram_bytes;
    uint64_t internal = (uint64_t)vm.internal_page_count;
    uint64_t purgeable = (uint64_t)vm.purgeable_count;

    mp_memory_t *m = &e->mem;
    m->total_bytes = total;
    m->app_bytes = (internal > purgeable ? internal - purgeable : 0) * ps;
    m->wired_bytes = (uint64_t)vm.wire_count * ps;
    m->compressed_bytes = (uint64_t)vm.compressor_page_count * ps;
    m->cached_bytes = ((uint64_t)vm.external_page_count + purgeable) * ps;
    /* Speculative pages sit in free_count and in external_page_count. They are
     * counted once, as cache. This matches "Pages free" of vm_stat. */
    m->free_bytes = (uint64_t)(vm.free_count > vm.speculative_count ? vm.free_count - vm.speculative_count : 0) * ps;
    uint64_t used = m->app_bytes + m->wired_bytes + m->compressed_bytes;
    m->used_bytes = used < total ? used : total;
    m->used_pct = total > 0 ? mp_clampf((float)((double)m->used_bytes * 100.0 / (double)total), 0.0f, 100.0f) : 0.0f;
    mp_update_paging(e, mp_now_ns(), vm.swapins, vm.swapouts);

    if (e->mib_swap_len > 0) {
        struct xsw_usage sw;
        size_t sz = sizeof(sw);
        if (sysctl(e->mib_swap, (u_int)e->mib_swap_len, &sw, &sz, NULL, 0) == 0) {
            m->swap_used_bytes = (uint64_t)sw.xsu_used;
            m->swap_total_bytes = (uint64_t)sw.xsu_total;
        }
    }
    if (e->mib_pressure_len > 0) {
        int32_t lvl = 0;
        size_t sz = sizeof(lvl);
        if (sysctl(e->mib_pressure, (u_int)e->mib_pressure_len, &lvl, &sz, NULL, 0) == 0 &&
            sz == sizeof(lvl) && lvl > 0) {
            m->pressure = lvl >= 4 ? MP_PRESSURE_CRITICAL : (lvl >= 2 ? MP_PRESSURE_WARNING : MP_PRESSURE_NORMAL);
            m->pressure_wall_ms = mp_wall_ms();
        }
    }
    if (e->mib_mem_level_len > 0) {
        int32_t lvl = 0;
        size_t sz = sizeof(lvl);
        if (sysctl(e->mib_mem_level, (u_int)e->mib_mem_level_len, &lvl, &sz, NULL, 0) == 0) {
            m->headroom_pct = lvl < 0 ? 0 : (lvl > 100 ? 100 : lvl);
        }
    }
    m->swap_stale_info = m->swap_used_bytes >= mp_swap_warn_bytes(m) &&
                         m->pressure == MP_PRESSURE_NORMAL && !m->swap_thrashing;
    return true;
}

/* ======================================================================== */
/* Network                                                                   */
/* ======================================================================== */

static inline bool mp_ifmib_is_up_en(const struct ifmibdata *d) {
    const unsigned int need = IFF_UP | IFF_RUNNING;
    if ((d->ifmd_flags & need) != need) return false;
    if (d->ifmd_flags & IFF_LOOPBACK) return false;
    return d->ifmd_name[0] == 'e' && d->ifmd_name[1] == 'n' &&
           d->ifmd_name[2] >= '0' && d->ifmd_name[2] <= '9';
}

static void mp_update_iface_label(mp_engine_t *e) {
    const char *label = kLabelOffline;
    for (uint32_t i = 0; i < e->nic_count; i++) {
        if (strcmp(e->nics[i].name, "en0") == 0) {
            label = kLabelNetwork;
            break;
        }
    }
    if (label == kLabelOffline && e->nic_count > 0) label = e->nics[0].name;
    mp_copy_utf8(e->net.iface_label, sizeof(e->net.iface_label), label, SIZE_MAX);
}

/* IFALLDATA rows have no stable index. Match names across snapshots so
 * hot-plug, reordered rows and counter resets cannot create spikes. */
static void mp_commit_interfaces(mp_engine_t *e, size_t rows, uint64_t now, bool due) {
    mp_nic_t *next = e->nics + e->ifmib_capacity;
    uint32_t count = 0, continued = 0;
    uint64_t rx = 0, tx = 0;
    for (size_t i = 0; i < rows; ++i) {
        const struct ifmibdata *d = &e->ifmib_buf[i];
        if (!mp_ifmib_is_up_en(d)) continue;
        mp_nic_t *nic = &next[count++];
        nic->index = (uint32_t)i + 1;
        mp_copy_utf8(nic->name, sizeof(nic->name), d->ifmd_name, sizeof(d->ifmd_name));
        nic->last_rx = d->ifmd_data.ifi_ibytes;
        nic->last_tx = d->ifmd_data.ifi_obytes;
        for (uint32_t j = 0; j < e->nic_count; ++j) {
            const mp_nic_t *prev = &e->nics[j];
            if (strcmp(nic->name, prev->name)) continue;
            if (nic->last_rx < prev->last_rx || nic->last_tx < prev->last_tx) break;
            ++continued;
            if (due) {
                rx += nic->last_rx - prev->last_rx;
                tx += nic->last_tx - prev->last_tx;
            } else {
                nic->last_rx = prev->last_rx;
                nic->last_tx = prev->last_tx;
            }
            break;
        }
    }
    e->nic_count = count;
    memcpy(e->nics, next, count * sizeof(*next));
    mp_update_iface_label(e);
    e->nic_scan_ns = now;
    /* On reconnect (including a complete set change) this is a baseline,
     * never a fabricated zero-rate sample. Offline ticks can still age the
     * graph with zeros until the first live interface returns. */
    if (!e->net_primed || (count && !continued)) {
        e->net.rx_bps = e->net.tx_bps = 0;
        e->net_primed = true;
        e->net_last_ns = now;
    } else if (due) {
        double dt = (double)(now - e->net_last_ns) / 1e9;
        e->net.rx_bps = (double)rx / dt;
        e->net.tx_bps = (double)tx / dt;
        e->net_last_ns = now;
        e->net.history_version++;
        e->net.tx_history[e->net.hist_head] = (float)e->net.tx_bps;
        mp_ring_push(e->net.rx_history, MP_NET_HIST_LEN, &e->net.hist_head,
                     &e->net.hist_count, (float)e->net.rx_bps);
    } else if (!count) {
        e->net.rx_bps = e->net.tx_bps = 0;
    }
}

static bool mp_sample_network(mp_engine_t *e, uint32_t flags) {
    uint64_t now = mp_now_ns();
    bool due = (flags & MP_SAMPLE_NETWORK) &&
               (!e->net_primed || now - e->net_last_ns >= MP_MIN_RATE_INTERVAL_NS);
    if (!due && !(flags & MP_SAMPLE_NICLIST)) return true;
    size_t bytes = e->ifmib_capacity * sizeof(struct ifmibdata);
    if (!e->ifmib_buf || mp_ifalldata(e->ifmib_buf, &bytes) != 0) {
        if (!e->ifmib_buf || errno == ENOMEM) e->ifmib_needs_growth = true;
        return false;
    }
    if (bytes % sizeof(struct ifmibdata)) return false;
    size_t rows = bytes / sizeof(struct ifmibdata);
    if (rows >= e->ifmib_capacity) e->ifmib_needs_growth = true;
    if (rows > e->ifmib_capacity) return false;
    mp_commit_interfaces(e, rows, now, due);
    return true;
}

/* ======================================================================== */
/* Volumes                                                                   */
/* ======================================================================== */

static mp_health_level_t mp_volume_status(bool is_root, int64_t avail, float used_pct) {
    double avail_gb = (double)avail / 1e9;
    if (is_root) {
        if (avail_gb < 25.0 || used_pct >= 93.0f) return MP_HEALTH_CRITICAL;
        if (avail_gb < 55.0 || used_pct >= 86.0f) return MP_HEALTH_CAUTION;
        return MP_HEALTH_GOOD;
    }
    if (avail_gb < 15.0 || used_pct >= 95.0f) return MP_HEALTH_CRITICAL;
    if (avail_gb < 40.0 || used_pct >= 88.0f) return MP_HEALTH_CAUTION;
    return MP_HEALTH_GOOD;
}

static void mp_volume_set_sizes(mp_volume_t *v, int64_t total, int64_t avail) {
    if (total < 0) total = 0;
    if (avail < 0) avail = 0;
    if (avail > total) avail = total;
    v->total_bytes = total;
    v->available_bytes = avail;
    int64_t used = total - avail;
    if (used < 0) used = 0;
    v->used_pct = total > 0 ? mp_clampf((float)((double)used * 100.0 / (double)total), 0.0f, 100.0f) : 0.0f;
    v->status = mp_volume_status(v->is_system_root, avail, v->used_pct);
}

/* System root first, then internal, then capacity desc, then name asc. */
static bool mp_volume_before(const mp_volume_t *a, const mp_volume_t *b) {
    if (a->is_system_root != b->is_system_root) return a->is_system_root;
    if (a->is_internal != b->is_internal) return a->is_internal;
    if (a->total_bytes != b->total_bytes) return a->total_bytes > b->total_bytes;
    return strcasecmp(a->name, b->name) < 0;
}

typedef struct {
    uint32_t          length;
    off_t             size;
    off_t             space_free;
    off_t             space_avail;
    attrreference_t   name_ref;
} mp_volattr_hdr_t;

/* Reads display name + sizes via getattrlist. Returns false on failure. */
static bool mp_read_volattrs(const char *path, char *name, size_t name_cap, int64_t *total, int64_t *avail) {
    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.volattr = ATTR_VOL_INFO | ATTR_VOL_SIZE | ATTR_VOL_SPACEFREE | ATTR_VOL_SPACEAVAIL | ATTR_VOL_NAME;

    /* Kernel layout follows attribute bit order:
     * length, size, free, avail, name_ref, name bytes. */
    _Alignas(8) unsigned char buf[sizeof(uint32_t) + 3 * sizeof(off_t) + sizeof(attrreference_t) + 1024];
    if (getattrlist(path, &al, buf, sizeof(buf), 0) != 0) return false;

    const unsigned char *p = buf;
    uint32_t length;
    off_t vsize, vfree, vavail;
    attrreference_t ref;
    memcpy(&length, p, sizeof(length)); p += sizeof(length);
    if (length > sizeof(buf)) length = (uint32_t)sizeof(buf);
    const unsigned char *end = buf + length;
    if (p + 3 * sizeof(off_t) + sizeof(attrreference_t) > end) return false;
    memcpy(&vsize, p, sizeof(vsize));   p += sizeof(off_t);
    memcpy(&vfree, p, sizeof(vfree));   p += sizeof(off_t);
    memcpy(&vavail, p, sizeof(vavail)); p += sizeof(off_t);
    const unsigned char *ref_base = p;
    memcpy(&ref, p, sizeof(ref));
    (void)vfree;

    name[0] = '\0';
    if (ref.attr_dataoffset >= 0 && (size_t)ref.attr_dataoffset < (size_t)(end - ref_base) && ref.attr_length > 0) {
        const unsigned char *s = ref_base + ref.attr_dataoffset;
        if (s >= ref_base && s < end) {
            size_t maxlen = (size_t)(end - s);
            if ((size_t)ref.attr_length < maxlen) maxlen = (size_t)ref.attr_length;
            mp_copy_utf8(name, name_cap, (const char *)s, maxlen);
        }
    }
    *total = (int64_t)vsize;
    *avail = (int64_t)vavail;
    return true;
}

static void mp_basename_copy(char *dst, size_t cap, const char *path) {
    const char *slash = strrchr(path, '/');
    const char *base = (slash && slash[1] != '\0') ? slash + 1 : path;
    mp_copy_utf8(dst, cap, base, SIZE_MAX);
}

static void mp_sort_volumes(mp_volume_t *volumes, uint32_t count) {
    for (uint32_t i = 1; i < count; ++i) {
        mp_volume_t key = volumes[i];
        uint32_t j = i;
        while (j && mp_volume_before(&key, &volumes[j - 1])) {
            volumes[j] = volumes[j - 1];
            --j;
        }
        volumes[j] = key;
    }
}

/* An APFS slice can be several IOMedia nodes away from the physical drive.
 * Use the protocol location, not the bus name (Thunderbolt NVMe often
 * presents itself as PCI-Express just like an internal drive). */
bool mp_media_is_internal(const char *bsd_name, bool *internal) {
    if (!bsd_name || !internal || strncmp(bsd_name, "disk", 4)) return false;
    CFMutableDictionaryRef matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsd_name);
    if (!matching) return false;
    io_service_t media = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (!media) return false;
    CFTypeRef protocol = NULL;
    if (IOObjectConformsTo(media, "IOMedia")) {
        protocol = IORegistryEntrySearchCFProperty(media, kIOServicePlane,
                    CFSTR("Protocol Characteristics"), kCFAllocatorDefault,
                    kIORegistryIterateRecursively | kIORegistryIterateParents);
    }
    IOObjectRelease(media);
    if (!protocol) return false;
    bool found = false;
    if (CFGetTypeID(protocol) == CFDictionaryGetTypeID()) {
        CFTypeRef location = CFDictionaryGetValue(protocol, CFSTR("Physical Interconnect Location"));
        if (location && (CFEqual(location, CFSTR("External")) || CFEqual(location, CFSTR("Internal")))) {
            *internal = CFEqual(location, CFSTR("Internal"));
            found = true;
        }
    }
    CFRelease(protocol);
    return found;
}

bool mp_set_volume_internal(mp_engine_t *e, const char *path, const char *bsd_name, bool internal) {
    if (!e || !path || !bsd_name || !*bsd_name) return false;
    for (uint32_t i = 0; i < e->volume_count; ++i) {
        mp_volume_t *v = &e->volumes[i];
        if (strcmp(path, v->path) || strcmp(bsd_name, v->bsd_name)) continue;
        if (v->is_internal == internal) return false;
        v->is_internal = internal;
        mp_sort_volumes(e->volumes, e->volume_count);
        ++e->volumes_version;
        return true;
    }
    return false;
}

static const char *mp_bsd_name(const struct statfs *mount) {
    const char *at = strrchr(mount->f_mntfromname, '@');
    const char *dev = at ? at + 1 : mount->f_mntfromname;
    return strncmp(dev, "/dev/disk", 9) ? "" : dev + 5;
}

bool mp_virtual_mount(const struct statfs *mount) {
    if (!mount) return false;
#ifdef MNT_EXT_FSKIT
    if (mount->f_flags_ext & MNT_EXT_FSKIT) return true;
#endif
    const char *fs = mount->f_fstypename;
    return !strncasecmp(fs, "fskit", 5) || !strcasecmp(fs, "devicefs") ||
           !strcmp(fs, "autofs") || !strcmp(fs, "devfs");
}

static bool mp_scan_mounts(mp_engine_t *e) {
    struct statfs *mounts = e->mount_buf;
    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    if (count < 1) return false;
    if (!mounts || (size_t)count >= e->mount_capacity) {
        e->mount_needs_growth = true;
        return false;
    }
    int n = getfsstat(mounts, (int)(e->mount_capacity * sizeof(*mounts)), MNT_NOWAIT);
    if (n < 1) return false;
    if ((size_t)n >= e->mount_capacity) {
        e->mount_needs_growth = true;
        return false; /* Never publish a truncated mount snapshot. */
    }

    mp_volume_t next[MP_MAX_VOLUMES];
    uint32_t nv = 0;

    for (int i = 0; i < n && nv < MP_MAX_VOLUMES; i++) {
        const struct statfs *m = &mounts[i];
        if (mp_virtual_mount(m)) continue; /* before getattrlist, including offline DeviceFS */
        const uint32_t fl = m->f_flags;
        const char *path = m->f_mntonname;
        if (!(fl & MNT_LOCAL)) continue;
        if (fl & MNT_DONTBROWSE) continue;
        bool is_root = (strcmp(path, "/") == 0);
        if ((fl & MNT_RDONLY) && !is_root) continue;

        bool dup = false;
        for (uint32_t k = 0; k < nv; k++) {
            if (strcmp(next[k].path, path) == 0) { dup = true; break; }
        }
        if (dup) continue;

        mp_volume_t v;
        memset(&v, 0, sizeof(v));
        mp_copy_utf8(v.path, sizeof(v.path), path, sizeof(m->f_mntonname));
        if (strlen(path) >= sizeof(v.path)) continue; /* path would be truncated: unusable for statfs */
        v.is_system_root = is_root;
        mp_copy_utf8(v.bsd_name, sizeof(v.bsd_name), mp_bsd_name(m), SIZE_MAX);
        /* Provisional until the cold IOMedia query resolves. */
        v.is_internal = is_root || !(fl & MNT_REMOVABLE);

        int64_t total = 0, avail = 0;
        if (!mp_read_volattrs(path, v.name, sizeof(v.name), &total, &avail)) {
            total = (int64_t)m->f_blocks * (int64_t)m->f_bsize;
            avail = (int64_t)m->f_bavail * (int64_t)m->f_bsize;
        }
        if (v.name[0] == '\0') mp_basename_copy(v.name, sizeof(v.name), path);
        if (total <= MP_MIN_VOLUME_BYTES) continue;

        /* Preserve cold probe results only for the same mounted device. */
        for (uint32_t k = 0; k < e->volume_count; k++) {
            if (strcmp(e->volumes[k].path, v.path) == 0 &&
                strcmp(e->volumes[k].bsd_name, v.bsd_name) == 0) {
                v.purgeable_bytes = e->volumes[k].purgeable_bytes;
                if (v.bsd_name[0]) v.is_internal = e->volumes[k].is_internal;
                break;
            }
        }
        mp_volume_set_sizes(&v, total, avail);
        next[nv++] = v;
    }

    mp_sort_volumes(next, nv);

    bool changed = (nv != e->volume_count) || (e->volumes_version == 0);
    if (!changed) {
        for (uint32_t i = 0; i < nv; i++) {
            const mp_volume_t *a = &next[i];
            const mp_volume_t *b = &e->volumes[i];
            if (a->total_bytes != b->total_bytes ||
                a->available_bytes != b->available_bytes ||
                a->purgeable_bytes != b->purgeable_bytes ||
                a->is_internal != b->is_internal ||
                strcmp(a->bsd_name, b->bsd_name) != 0 ||
                a->status != b->status ||
                strcmp(a->path, b->path) != 0 ||
                strcmp(a->name, b->name) != 0) {
                changed = true;
                break;
            }
        }
    }
    memcpy(e->volumes, next, sizeof(mp_volume_t) * nv);
    if (nv < MP_MAX_VOLUMES) memset(&e->volumes[nv], 0, sizeof(mp_volume_t) * (MP_MAX_VOLUMES - nv));
    e->volume_count = nv;
    if (changed) e->volumes_version++;
    return true;
}

/* Returns false if any cached path no longer resolves to its own mount. */
static bool mp_refresh_volumes(mp_engine_t *e) {
    if (e->volume_count == 0) return false;
    bool changed = false;
    for (uint32_t i = 0; i < e->volume_count; i++) {
        mp_volume_t *v = &e->volumes[i];
        struct statfs sf;
        if (statfs(v->path, &sf) != 0) return false;
        /* Unmounted volume whose mount-point directory still exists would
         * silently report the parent filesystem; detect that. */
        if (mp_virtual_mount(&sf) || strcmp(sf.f_mntonname, v->path) != 0 ||
            strcmp(mp_bsd_name(&sf), v->bsd_name) != 0) return false;
        int64_t bsize = (int64_t)sf.f_bsize;
        int64_t new_total = (int64_t)sf.f_blocks * bsize;
        int64_t new_avail = (int64_t)sf.f_bavail * bsize;
        mp_health_level_t prev_status = v->status;
        int64_t prev_total = v->total_bytes;
        int64_t prev_avail = v->available_bytes;
        mp_volume_set_sizes(v, new_total, new_avail);
        if (v->total_bytes != prev_total || v->available_bytes != prev_avail || v->status != prev_status) {
            changed = true;
        }
    }
    if (changed) e->volumes_version++;
    return true;
}

/* ======================================================================== */
/* Top processes                                                             */
/* ======================================================================== */

typedef struct {
    pid_t    pid;
    float    cpu;
    uint64_t mem;
} mp_cand_t;

static inline uint32_t mp_pid_hash(pid_t pid) {
    return ((uint32_t)pid * 2654435761u) >> MP_PID_SHIFT;
}

/* Knuth Algorithm R: delete slot i from a linear-probing table without
 * tombstones by shifting back subsequent entries of the probe chain. */
static void mp_pid_delete_at(mp_pid_slot_t *t, uint32_t i) {
    uint32_t j = i;
    for (uint32_t n = 1; n < MP_PID_TABLE_CAP; ++n) {
        j = (j + 1) & MP_PID_MASK;
        if (!t[j].gen) break;
        uint32_t home = mp_pid_hash(t[j].pid);
        if (((i - home) & MP_PID_MASK) < ((j - home) & MP_PID_MASK)) {
            t[i] = t[j];
            i = j;
        }
    }
    t[i].gen = 0;
}

/* No churn: only the occupied indices need examination. If a deletion can
 * shift a probe chain, walk backwards from a gap; all moved slots have then
 * already been inspected. This also covers clusters wrapping through zero. */
static void mp_pid_purge(mp_engine_t *e, uint32_t gen, uint32_t prev_active) {
    mp_pid_slot_t *t = e->pid_table;
    if (e->pid_active_count >= MP_PID_TABLE_CAP) {
        memset(t, 0, sizeof(e->pid_table));
        e->pid_active_count = 0;
        return;
    }
    uint32_t a = 0;
    while (a < prev_active && t[e->pid_active[a]].gen == gen) ++a;
    if (a == prev_active) return;
    uint32_t gap = 0;
    while (gap < MP_PID_TABLE_CAP && t[gap].gen) ++gap;
    for (uint32_t k = 1; k < MP_PID_TABLE_CAP; ++k) {
        uint32_t i = (gap - k) & MP_PID_MASK;
        if (t[i].gen && t[i].gen != gen) mp_pid_delete_at(t, i);
    }
    uint32_t n = 0;
    for (uint32_t i = 0; i < MP_PID_TABLE_CAP; ++i) {
        if (t[i].gen == gen) e->pid_active[n++] = (uint16_t)i;
    }
    e->pid_active_count = n;
}

static void mp_top_insert(mp_cand_t *arr, uint32_t *count, const mp_cand_t *c, bool by_mem) {
    uint32_t n = *count;
    uint32_t pos = n;
    if (by_mem) {
        while (pos > 0 && c->mem > arr[pos - 1].mem) pos--;
    } else {
        while (pos > 0 && c->cpu > arr[pos - 1].cpu) pos--;
    }
    if (pos >= MP_TOP_PROCS) return;
    uint32_t last = n < MP_TOP_PROCS ? n : MP_TOP_PROCS - 1;
    for (uint32_t k = last; k > pos; k--) arr[k] = arr[k - 1];
    arr[pos] = *c;
    if (n < MP_TOP_PROCS) *count = n + 1;
}

static void mp_proc_resolve_name(pid_t pid, char *dst, size_t cap) {
    char tmp[2 * MAXCOMLEN + 1 + 15];
    int r = proc_name(pid, tmp, (uint32_t)sizeof(tmp));
    if (r > 0) {
        tmp[sizeof(tmp) - 1] = '\0';
        mp_copy_utf8(dst, cap, tmp, sizeof(tmp));
        if (dst[0] != '\0') return;
    }
    char path[PROC_PIDPATHINFO_MAXSIZE];
    r = proc_pidpath(pid, path, (uint32_t)sizeof(path));
    if (r > 0) {
        path[sizeof(path) - 1] = '\0';
        mp_basename_copy(dst, cap, path);
        if (dst[0] != '\0') return;
    }
    mp_snprintf(dst, cap, "pid %d", (int)pid);
}

static mp_pid_slot_t *mp_pid_find_slot(mp_pid_slot_t *t, pid_t pid) {
    uint32_t h = mp_pid_hash(pid);
    for (uint32_t probe = 0; probe < MP_PID_TABLE_CAP; probe++) {
        mp_pid_slot_t *s = &t[h];
        if (s->gen == 0) return NULL;
        if (s->pid == pid) return s;
        h = (h + 1) & MP_PID_MASK;
    }
    return NULL;
}

/* Mark surviving PIDs before inserting when disjoint generations could
 * transiently fill the table, even with a per-generation 75% ceiling. */
static void mp_pid_make_room(mp_engine_t *e, uint32_t gen, int npids) {
    if (e->pid_active_count + (uint32_t)npids < MP_PID_TABLE_CAP) return;
    for (int i = 0; i < npids; ++i) {
        mp_pid_slot_t *slot = mp_pid_find_slot(e->pid_table, e->pid_buf[i]);
        if (slot) slot->gen = gen;
    }
    mp_pid_purge(e, gen, e->pid_active_count);
    for (uint32_t i = 0; i < e->pid_active_count; ++i)
        e->pid_table[e->pid_active[i]].gen = gen - 1;
}

static bool mp_sample_procs(mp_engine_t *e) {
    const uint64_t now = mp_now_ns();
    if (e->proc_last_ns && now - e->proc_last_ns < MP_MIN_RATE_INTERVAL_NS) return true;
    if (!e->timebase.denom || !e->timebase.numer) {
        if (mach_timebase_info(&e->timebase) != KERN_SUCCESS ||
            !e->timebase.denom || !e->timebase.numer) return false;
    }
    int bytes = proc_listpids(PROC_UID_ONLY, (uint32_t)getuid(), e->pid_buf, (int)sizeof(e->pid_buf));
    if (bytes <= 0) return false;
    int npids = bytes / (int)sizeof(pid_t);
    npids = MIN(npids, MP_PID_TABLE_CAP * 3 / 4);

    uint32_t gen = ++e->pid_gen;
    if (gen == 0) {                      /* 32-bit generation wrap */
        memset(e->pid_table, 0, sizeof(e->pid_table));
        e->pid_active_count = 0;
        e->pid_gen = gen = 1;
        e->proc_last_ns = 0;
    }
    const uint32_t prev = gen - 1;       /* 0 => no previous generation */
    mp_pid_make_room(e, gen, npids);
    const uint32_t prev_active = e->pid_active_count;
    const uint64_t dt_ns = (e->proc_last_ns != 0 && now > e->proc_last_ns) ? now - e->proc_last_ns : 0;
    const double tick_to_ns = (double)e->timebase.numer / (double)e->timebase.denom;

    mp_cand_t top_c[MP_TOP_PROCS], top_m[MP_TOP_PROCS];
    uint32_t nc = 0, nm = 0, scanned = 0;
    double self_cpu = 0;
    mp_pid_slot_t *t = e->pid_table;

    for (int i = 0; i < npids; i++) {
        pid_t pid = e->pid_buf[i];
        if (pid <= 0) continue;
        struct rusage_info_v6 usage;
        if (proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&usage) != 0)
            continue; /* exited, zombie, or not permitted */
        uint64_t tot = usage.ri_user_time + usage.ri_system_time;

        /* Lookup / insert (table only holds current+previous gen entries). */
        mp_pid_slot_t *slot = NULL;
        uint32_t h = mp_pid_hash(pid);
        for (uint32_t probe = 0; probe < MP_PID_TABLE_CAP; probe++) {
            mp_pid_slot_t *s = &t[h];
            if (s->gen == 0 || s->pid == pid) { slot = s; break; }
            h = (h + 1) & MP_PID_MASK;
        }

        float cpu = 0.0f;
        if (slot != NULL) {
            if (slot->gen == gen) continue;
            if (slot->gen == 0)
                e->pid_active[e->pid_active_count++] = (uint16_t)(slot - t);
            if (!slot->gen || !usage.ri_proc_start_abstime ||
                slot->start_abstime != usage.ri_proc_start_abstime) {
                slot->has_name = false;
                slot->name[0] = 0;
                /* First observation of this process is only a baseline. */
            } else if (prev != 0 && slot->gen == prev &&
                       dt_ns > 0 && tot >= slot->last_cpu) {
                double delta_ns = (double)(tot - slot->last_cpu) * tick_to_ns;
                cpu = (float)(100.0 * delta_ns / (double)dt_ns);
            }
            slot->pid = pid;
            slot->gen = gen;
            slot->last_cpu = tot;
            slot->start_abstime = usage.ri_proc_start_abstime;
            slot->footprint = usage.ri_phys_footprint;
            slot->cpu_pct = cpu;
        }

        scanned++;
        self_cpu += cpu;
        mp_cand_t c = { pid, cpu, usage.ri_phys_footprint };
        mp_top_insert(top_c, &nc, &c, false);
        mp_top_insert(top_m, &nm, &c, true);
    }

    mp_pid_purge(e, gen, prev_active);
    e->proc_last_ns = now;
    /* The first scan has no deltas. Reporting its zero sum would present the
     * whole machine load as unexplained. */
    e->self_uid_cpu_pct = (float)self_cpu;
    float total_machine_pct = e->cpu.total_pct * (float)(e->cpu.core_count ? e->cpu.core_count : 1);
    e->unaccounted_cpu_pct = dt_ns && prev && total_machine_pct > e->self_uid_cpu_pct
        ? total_machine_pct - e->self_uid_cpu_pct : 0.0f;

    /* Resolve names only for the <= 10 winners, caching resolved names in pid_table. */
    for (uint32_t i = 0; i < nc; i++) {
        mp_proc_t *p = &e->top_cpu[i];
        p->pid = top_c[i].pid;
        p->cpu_pct = top_c[i].cpu;
        p->mem_bytes = top_c[i].mem;
        mp_pid_slot_t *slot = mp_pid_find_slot(t, p->pid);
        if (slot && slot->has_name) {
            memcpy(p->name, slot->name, sizeof(p->name));
        } else {
            mp_proc_resolve_name(p->pid, p->name, sizeof(p->name));
            if (slot) {
                memcpy(slot->name, p->name, sizeof(slot->name));
                slot->has_name = true;
            }
        }
    }
    for (uint32_t i = 0; i < nm; i++) {
        mp_proc_t *p = &e->top_mem[i];
        p->pid = top_m[i].pid;
        p->cpu_pct = top_m[i].cpu;
        p->mem_bytes = top_m[i].mem;
        mp_pid_slot_t *slot = mp_pid_find_slot(t, p->pid);
        if (slot && slot->has_name) {
            memcpy(p->name, slot->name, sizeof(p->name));
        } else {
            mp_proc_resolve_name(p->pid, p->name, sizeof(p->name));
            if (slot) {
                memcpy(slot->name, p->name, sizeof(slot->name));
                slot->has_name = true;
            }
        }
    }
    e->top_cpu_count = nc;
    e->top_mem_count = nm;
    e->proc_scanned = scanned;
    e->hardware.top_proc_phys_footprint = nm ? top_m[0].mem : 0;
    e->hardware.footprint_available = nm && top_m[0].mem;
    return true;
}

void mp_visit_procs(mp_engine_t *e, mp_proc_visitor_t visit, void *context) {
    if (!e || !visit) return;
    for (uint32_t i = 0; i < e->pid_active_count; ++i) {
        mp_pid_slot_t *slot = &e->pid_table[e->pid_active[i]];
        if (!slot->gen || slot->gen != e->pid_gen) continue;
        if (!slot->has_name) {
            mp_proc_resolve_name(slot->pid, slot->name, sizeof(slot->name));
            slot->has_name = true;
        }
        visit(slot, context);
    }
}

/* ======================================================================== */
/* APFS system volumes                                                       */
/* ======================================================================== */

/* getattrlist() answers for whichever volume contains the path, so a folder
 * left behind by a missing mount would report the Data volume. */
static bool mp_apfs_used(const char *path, uint64_t *bytes) {
    struct statfs fs;
    if (statfs(path, &fs) != 0 || strcmp(fs.f_mntonname, path) != 0) return false;
    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.volattr = ATTR_VOL_INFO | ATTR_VOL_SPACEUSED;
    unsigned char buf[sizeof(uint32_t) + sizeof(off_t)];
    if (getattrlist(path, &al, buf, sizeof(buf), 0) != 0) return false;
    uint32_t length;
    off_t used;
    memcpy(&length, buf, sizeof(length));
    memcpy(&used, buf + sizeof(length), sizeof(used));
    if (length < sizeof(buf) || used < 0) return false;
    *bytes = (uint64_t)used;
    return true;
}

static bool mp_sample_apfs(mp_engine_t *e) {
    mp_apfs_sys_t s;
    memset(&s, 0, sizeof(s));
    s.valid = mp_apfs_used("/System/Volumes/Preboot", &s.preboot_bytes);
    bool update = mp_apfs_used("/System/Volumes/Update", &s.update_bytes);
    bool vm = mp_apfs_used("/System/Volumes/VM", &s.vm_bytes);
    s.partial = !s.valid || !update || !vm;
    e->apfs = s;
    return s.valid;
}

/* ======================================================================== */
/* Tick                                                                      */
/* ======================================================================== */

uint32_t mp_tick(mp_engine_t *e, uint32_t flags) {
    if (e == NULL) return 0;
    uint32_t done = 0;
    e->tick_count++;

    if (flags & MP_SAMPLE_CPU_MEM) {
        uint64_t now = mp_now_ns();
        if (e->cpu_primed && (now - e->cpu_last_ns) < MP_MIN_RATE_INTERVAL_NS) {
            done |= MP_SAMPLE_CPU_MEM;
        } else {
            bool ok = mp_sample_cpu(e);
            mp_sample_load_uptime(e);
            ok = mp_sample_memory(e) && ok;
            if (ok) done |= MP_SAMPLE_CPU_MEM;
        }
    }

    uint32_t network = flags & (MP_SAMPLE_NETWORK | MP_SAMPLE_NICLIST);
    if (network && mp_sample_network(e, flags)) done |= network;

    if (flags & MP_SAMPLE_MOUNTLIST) {
        if (mp_scan_mounts(e)) done |= MP_SAMPLE_MOUNTLIST;
    }
    if (flags & MP_SAMPLE_VOLUMES) {
        if (mp_refresh_volumes(e)) {
            done |= MP_SAMPLE_VOLUMES;
        } else if (mp_scan_mounts(e)) {
            /* Mount topology changed under us: rescan refreshed every value. */
            done |= MP_SAMPLE_VOLUMES | MP_SAMPLE_MOUNTLIST;
        }
    }

    if (flags & MP_SAMPLE_PROCS) {
        if (mp_sample_procs(e)) done |= MP_SAMPLE_PROCS;
    }
    if (flags & MP_SAMPLE_APFS_SYS) {
        if (mp_sample_apfs(e)) done |= MP_SAMPLE_APFS_SYS;
    }
    return done;
}

/* ======================================================================== */
/* Event-driven setters                                                      */
/* ======================================================================== */

void mp_reset_rates(mp_engine_t *e, uint32_t flags) {
    if (!e) return;
    if (flags & MP_SAMPLE_CPU_MEM) {
        e->cpu_primed = e->vm_stat_primed = e->cluster_primed = false;
        /* Nothing samples the clusters while hidden. Do not keep publishing
         * the last numbers from before sleep. The topology itself stays. */
        e->clusters.valid = false;
        e->clusters.e_core_pct = e->clusters.p_core_pct = e->clusters.s_core_pct = 0;
        e->cpu.cpu_wall_ms = e->mem.pressure_wall_ms = 0;
        e->thrash_streak = 0;
        e->mem.swapin_pages_per_sec = e->mem.swapout_pages_per_sec = 0;
        e->mem.swap_thrashing = false;
    }
    if (flags & MP_SAMPLE_NETWORK) {
        e->net_primed = false;
        e->net.rx_bps = e->net.tx_bps = 0;
    }
}

void mp_set_thermal_state(mp_engine_t *e, mp_thermal_t state) {
    if (e == NULL) return;
    if ((int)state < (int)MP_THERMAL_NOMINAL) state = MP_THERMAL_NOMINAL;
    if ((int)state > (int)MP_THERMAL_CRITICAL) state = MP_THERMAL_CRITICAL;
    e->thermal = state;
}

void mp_set_battery_state(mp_engine_t *e, const mp_battery_t *battery) {
    if (e == NULL) return;
    if (battery == NULL) {
        memset(&e->battery, 0, sizeof(e->battery));
        e->battery.time_remaining_min = -1;
        return;
    }
    e->battery = *battery;
    if (e->battery.percent < 0) e->battery.percent = 0;
    if (e->battery.percent > 100) e->battery.percent = 100;
    if (e->battery.time_remaining_min <= 0 || e->battery.time_remaining_min >= 1440) {
        e->battery.time_remaining_min = -1; /* v1: only 1..1439 min is valid */
    }
}

bool mp_set_volume_purgeable(mp_engine_t *e, const char *path, int64_t bytes) {
    if (e == NULL || path == NULL) return false;
    int64_t nb = bytes > 0 ? bytes : 0;
    for (uint32_t i = 0; i < e->volume_count; i++) {
        if (strcmp(e->volumes[i].path, path) == 0) {
            if (e->volumes[i].purgeable_bytes != nb) {
                e->volumes[i].purgeable_bytes = nb;
                e->volumes_version++;
            }
            return true;
        }
    }
    return false;
}

const mp_volume_t *mp_system_volume(const mp_engine_t *e) {
    if (e == NULL) return NULL;
    for (uint32_t i = 0; i < e->volume_count; i++) {
        if (e->volumes[i].is_system_root) return &e->volumes[i];
    }
    return NULL;
}

/* ======================================================================== */
/* Health                                                                    */
/* ======================================================================== */

/* Which dimensions are in trouble. Shared by the menu bar, which only needs the
 * level, and by everything that shows text. */
static mp_health_level_t mp_find_issues(const mp_engine_t *e, uint32_t *crit, uint32_t *warn, uint32_t *primary) {
    *crit = *warn = *primary = 0;
    if (!e) return MP_HEALTH_GOOD;
    const mp_volume_t *root = mp_system_volume(e);
    const mp_memory_t *m = &e->mem;
    double mem_pct = m->total_bytes ? fmin(100.0, (double)m->used_bytes * 100.0 / m->total_bytes) : 0;
    const double cpu = e->cpu.total_pct;

    if (root && root->status == MP_HEALTH_CRITICAL) *crit |= MP_ISSUE_DISK;
    else if (root && root->status == MP_HEALTH_CAUTION) *warn |= MP_ISSUE_DISK;

    if (m->pressure == MP_PRESSURE_CRITICAL) *crit |= MP_ISSUE_RAM;
    else if (m->pressure == MP_PRESSURE_WARNING || mem_pct >= 85) *warn |= MP_ISSUE_RAM;

    /* Occupied swap alone is often an old peak. It only matters while pages
     * move, under pressure, or beyond the hard cap. */
    if ((m->swap_thrashing && m->pressure >= MP_PRESSURE_WARNING) ||
        (m->swap_used_bytes >= mp_swap_crit_bytes(m) && m->headroom_pct <= 20)) *crit |= MP_ISSUE_SWAP;
    else if (m->swap_thrashing ||
             (m->swap_used_bytes >= mp_swap_warn_bytes(m) &&
              (m->pressure >= MP_PRESSURE_WARNING || m->swap_used_bytes >= mp_swap_cap_bytes(m)))) *warn |= MP_ISSUE_SWAP;

    if (cpu >= 88) *crit |= MP_ISSUE_CPU;
    else if (cpu >= 70) *warn |= MP_ISSUE_CPU;

    if (e->thermal == MP_THERMAL_CRITICAL) *crit |= MP_ISSUE_TEMP;
    else if (e->thermal == MP_THERMAL_SERIOUS) *warn |= MP_ISSUE_TEMP;

    if (e->apfs.valid &&
        (e->apfs.preboot_bytes >= MP_PREBOOT_WARN_BYTES ||
         (e->apfs.update_bytes >= MP_UPDATE_WARN_BYTES &&
          e->apfs.preboot_bytes >= MP_PREBOOT_STAGED_MIN_BYTES))) {
        *warn |= MP_ISSUE_PREBOOT;
    }

    /* Highest severity wins, then disk, RAM, swap, CPU, thermal, Preboot. One
     * exception: pages moving right now explain more than a full memory does. */
    uint32_t worst = *crit ? *crit : *warn;
    if (!worst) return MP_HEALTH_GOOD;
    if (!*crit && m->swap_thrashing && !(worst & MP_ISSUE_DISK)) *primary = MP_ISSUE_SWAP;
    else *primary = worst & (0u - worst);
    return *crit ? MP_HEALTH_CRITICAL : MP_HEALTH_CAUTION;
}

static const char *mp_issue_text(const mp_engine_t *e, uint32_t issue, bool critical, char *detail, size_t cap) {
    const mp_volume_t *root = mp_system_volume(e);
    const mp_memory_t *m = &e->mem;
    char a[48], b[48];
    switch (issue) {
    case MP_ISSUE_DISK:
        mp_fmt_disk_bytes(root ? root->available_bytes : 0, a, sizeof(a));
        mp_snprintf(detail, cap, "%s %s %s", root ? root->name : "", critical ? "仅剩" : "可用", a);
        return critical ? "主盘空间不足" : "主盘空间偏紧";
    case MP_ISSUE_RAM:
        if (critical) {
            double pct = m->total_bytes ? fmin(100.0, (double)m->used_bytes * 100.0 / m->total_bytes) : 0;
            mp_snprintf(detail, cap, "已用 %ld%%，建议关闭空闲应用", lround(pct));
            return "内存非常紧张";
        }
        mp_fmt_mem_gb(m->used_bytes, false, a, sizeof(a));
        mp_fmt_mem_gb(m->compressed_bytes, false, b, sizeof(b));
        mp_snprintf(detail, cap, "已用 %s，压缩 %s", a, b);
        return "内存占用偏高";
    case MP_ISSUE_SWAP:
        mp_fmt_mem_gb(m->swap_used_bytes, false, a, sizeof(a));
        if (m->swap_thrashing)
            mp_snprintf(detail, cap, "换入 %ld 页/秒，Swap %s", lround(m->swapin_pages_per_sec), a);
        else
            mp_snprintf(detail, cap, "当前 Swap %s", a);
        return critical ? "内存换页抖动" : "Swap 交换偏高";
    case MP_ISSUE_CPU:
        mp_snprintf(detail, cap, "占用 %ld%%，负载 %.1f", lround(e->cpu.total_pct), e->cpu.load_1m);
        return critical ? "CPU 满载运行" : "CPU 负载较高";
    case MP_ISSUE_TEMP:
        mp_copy_utf8(detail, cap, critical ? "系统可能正在降频" : "高负载散热中", SIZE_MAX);
        return critical ? "设备温度过高" : "设备温度偏高";
    case MP_ISSUE_PREBOOT:
        mp_fmt_disk_bytes((int64_t)e->apfs.preboot_bytes, a, sizeof(a));
        if (e->apfs.update_bytes >= MP_UPDATE_WARN_BYTES) {
            mp_fmt_disk_bytes((int64_t)e->apfs.update_bytes, b, sizeof(b));
            mp_snprintf(detail, cap, "Preboot 占 %s · Update 占 %s（疑似待装系统更新）", a, b);
        } else {
            mp_snprintf(detail, cap, "Preboot 占 %s（疑似待装系统更新）", a);
        }
        return "系统更新占用空间";
    default:
        mp_fmt_uptime(e->uptime_sec, a, sizeof(a));
        mp_snprintf(detail, cap, "%s · 已运行 %s", e->cpu.chip_name, a);
        return "运行流畅";
    }
}

mp_health_level_t mp_health_level(const mp_engine_t *e) {
    uint32_t crit, warn, primary;
    return mp_find_issues(e, &crit, &warn, &primary);
}

void mp_compute_health(const mp_engine_t *e, mp_health_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!e) return;
    out->level = mp_find_issues(e, &out->crit_mask, &out->warn_mask, &out->primary);
    out->issue_count = (uint32_t)__builtin_popcount(out->crit_mask | out->warn_mask);
    const char *title = mp_issue_text(e, out->primary, (out->crit_mask & out->primary) != 0,
                                      out->detail, sizeof(out->detail));
    mp_copy_utf8(out->title, sizeof(out->title), title, SIZE_MAX);
}

int mp_fmt_health_title(const mp_health_t *h, char *buf, size_t cap) {
    if (h->issue_count > 1) return mp_snprintf(buf, cap, "%s +%u 项", h->title, h->issue_count - 1);
    return mp_snprintf(buf, cap, "%s", h->title);
}

int mp_fmt_health_issues(const mp_engine_t *e, const mp_health_t *h, char *buf, size_t cap) {
    size_t used = 0;
    if (cap) buf[0] = '\0';
    if (!e) return 0;
    const uint32_t groups[] = { h->primary, h->crit_mask & ~h->primary, h->warn_mask & ~h->primary };
    for (unsigned g = 0; g < 3; ++g) {
        for (uint32_t left = groups[g]; left; left &= left - 1) {
            uint32_t issue = left & (0u - left);
            bool critical = (h->crit_mask & issue) != 0;
            char detail[128];
            const char *title = mp_issue_text(e, issue, critical, detail, sizeof(detail));
            int n = mp_snprintf(used < cap ? buf + used : NULL, used < cap ? cap - used : 0, "%s%s · %s：%s",
                                used ? "\n" : "", critical ? "严重" : "提醒", title, detail);
            if (n < 0) return (int)used;
            used += (size_t)n;
        }
    }
    return (int)used;
}

/* ======================================================================== */
/* Formatters                                                                */
/* ======================================================================== */

int mp_fmt_disk_bytes(int64_t bytes, char *buf, size_t cap) {
    double v = (double)(bytes > 0 ? bytes : 0);
    if (v >= 1e12) return mp_snprintf(buf, cap, "%.2f TB", v / 1e12);
    if (v >= 1e11) return mp_snprintf(buf, cap, "%.0f GB", v / 1e9);
    if (v >= 1e9)  return mp_snprintf(buf, cap, "%.1f GB", v / 1e9);
    return mp_snprintf(buf, cap, "%.0f MB", v / 1e6);
}

int mp_fmt_mem_gb(uint64_t bytes, bool compact, char *buf, size_t cap) {
    double gb = (double)bytes / MP_GIB;
    if (gb >= 10.0) return compact ? mp_snprintf(buf, cap, "%.0fG", gb) : mp_snprintf(buf, cap, "%.1f GB", gb);
    if (gb >= 1.0)  return compact ? mp_snprintf(buf, cap, "%.1fG", gb) : mp_snprintf(buf, cap, "%.1f GB", gb);
    double mb = (double)bytes / MP_MIB;
    return compact ? mp_snprintf(buf, cap, "%.0fM", mb) : mp_snprintf(buf, cap, "%.0f MB", mb);
}

int mp_fmt_mem_total_short(uint64_t bytes, char *buf, size_t cap) {
    double gb = (double)bytes / MP_GIB;
    return mp_snprintf(buf, cap, "%.0f GB", round(gb));
}

int mp_fmt_clusters(const mp_clusters_t *c, char *buf, size_t cap) {
    const struct { char letter; uint32_t cores; float pct; } kinds[] = {
        { 'E', c->e_core_count, c->e_core_pct },
        { 'P', c->p_core_count, c->p_core_pct },
        { 'S', c->s_core_count, c->s_core_pct },
    };
    char text[64] = "";
    size_t used = 0;
    for (unsigned i = 0; i < 3; ++i) {
        if (!kinds[i].cores) continue;
        const char *gap = used ? " · " : "";
        int n = c->valid ? snprintf(text + used, sizeof(text) - used, "%s%c-Core %ld%%", gap, kinds[i].letter, lroundf(kinds[i].pct))
                         : snprintf(text + used, sizeof(text) - used, "%s%c-Core —", gap, kinds[i].letter);
        if (n < 0 || (size_t)n >= sizeof(text) - used) break;
        used += (size_t)n;
    }
    return mp_snprintf(buf, cap, "%s", text);
}

int mp_fmt_speed(double bps, char *buf, size_t cap) {
    if (!isfinite(bps) || bps <= 0.0) bps = 0.0;
    if (bps < 1024.0) return mp_snprintf(buf, cap, "%.0f B/s", bps);
    if (bps < 1024.0 * 1024.0) return mp_snprintf(buf, cap, "%.0f KB/s", bps / 1024.0);
    if (bps < 100.0 * 1024.0 * 1024.0) return mp_snprintf(buf, cap, "%.1f MB/s", bps / (1024.0 * 1024.0));
    return mp_snprintf(buf, cap, "%.0f MB/s", bps / (1024.0 * 1024.0));
}

int mp_fmt_uptime(int64_t seconds, char *buf, size_t cap) {
    int64_t total_min = seconds > 0 ? seconds / 60 : 0;
    long long days = (long long)(total_min / (60 * 24));
    long long hours = (long long)((total_min % (60 * 24)) / 60);
    long long mins = (long long)(total_min % 60);
    if (days > 0) return mp_snprintf(buf, cap, "%lld天%lld小时", days, hours);
    if (hours > 0) return mp_snprintf(buf, cap, "%lld小时%lld分", hours, mins);
    return mp_snprintf(buf, cap, "%lld分钟", mins);
}

float mp_ring_at(const float *buf, uint8_t len, uint8_t head, uint8_t count, uint8_t index) {
    if (buf == NULL || len == 0 || count > len || head >= len || index >= count) return 0.0f;
    uint32_t start = ((uint32_t)head + len - count) % len;
    return buf[(start + index) % len];
}

/* ------------------------------------------------------------------------ */
/* Preflight gate                                                            */
/* ------------------------------------------------------------------------ */
int mp_preflight_judge(mp_preflight_t *p) {
    p->swap_ratio = p->ram_bytes ? (double)p->swap_used_bytes / (double)p->ram_bytes : 0.0;
    p->low_space = p->free_bytes < p->min_free_bytes;
    p->high_swap = p->swap_ratio > p->max_swap_ratio;
    return p->low_space || p->high_swap ? MP_PREFLIGHT_BLOCKED : MP_PREFLIGHT_OK;
}

static bool mp_limit_arg(const char *text, double max, double *out) {
    char *end;
    double value = strtod(text, &end);
    /* Also rejects "", "nan" and trailing text. */
    if (end == text || *end || !(value >= 0.0 && value <= max)) return false;
    *out = value;
    return true;
}

static int mp_preflight_error(const char *code, char *buf, size_t cap) {
    (void)mp_snprintf(buf, cap, "{\"ok\":false,\"error\":\"%s\"}", code);
    return MP_PREFLIGHT_ERROR;
}

int mp_preflight(int argc, const char *const argv[], char *buf, size_t cap) {
    double min_free_gb = 20.0;
    const char *volume = "/";
    mp_preflight_t p = { .max_swap_ratio = 0.35 };
    for (int i = 1; i < argc; ++i) {
        const char *flag = argv[i], *value = i + 1 < argc ? argv[i + 1] : "";
        if (!strcmp(flag, "--preflight") || !strcmp(flag, "--json")) continue;  /* output is always JSON */
        if (!strcmp(flag, "--min-free-gb") && mp_limit_arg(value, 1e9, &min_free_gb)) ++i;
        else if (!strcmp(flag, "--max-swap-ratio") && mp_limit_arg(value, 1e6, &p.max_swap_ratio)) ++i;
        else if (!strcmp(flag, "--volume") && value[0] == '/') { volume = value; ++i; }
        else return mp_preflight_error("invalid_argument", buf, cap);
    }
    struct statfs fs;
    if (statfs(volume, &fs) != 0) return mp_preflight_error("volume_unavailable", buf, cap);
    struct xsw_usage swap;
    size_t swap_len = sizeof(swap), ram_len = sizeof(p.ram_bytes);
    if (sysctlbyname("vm.swapusage", &swap, &swap_len, NULL, 0) != 0 || swap_len != sizeof(swap) ||
        sysctlbyname("hw.memsize", &p.ram_bytes, &ram_len, NULL, 0) != 0 || ram_len != sizeof(p.ram_bytes) || !p.ram_bytes)
        return mp_preflight_error("memory_unavailable", buf, cap);
    p.free_bytes = (uint64_t)fs.f_bavail * (uint64_t)fs.f_bsize;
    p.min_free_bytes = (uint64_t)(min_free_gb * 1e9);
    p.swap_used_bytes = swap.xsu_used;
    int code = mp_preflight_judge(&p);
    (void)mp_snprintf(buf, cap,
        "{\"ok\":%s,\"free_bytes\":%llu,\"min_free_bytes\":%llu,\"swap_used_bytes\":%llu,\"ram_bytes\":%llu,"
        "\"swap_ratio\":%.6f,\"max_swap_ratio\":%.6f,\"reasons\":[%s%s%s]}",
        code == MP_PREFLIGHT_OK ? "true" : "false", p.free_bytes, p.min_free_bytes, p.swap_used_bytes, p.ram_bytes,
        p.swap_ratio, p.max_swap_ratio, p.low_space ? "\"low_free_space\"" : "",
        p.low_space && p.high_swap ? "," : "", p.high_swap ? "\"high_swap\"" : "");
    return code;
}
