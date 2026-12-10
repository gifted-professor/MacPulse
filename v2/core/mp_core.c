/*
 * MacPulse v2 — Pure C11 zero-allocation telemetry core (implementation).
 * See mp_core.h for the public contract.
 */
#include "mp_core.h"

#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <math.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/proc_info.h>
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

#define MP_MAX_MOUNTS          32
#define MP_MIN_VOLUME_BYTES    1000000000ll   /* v1: ignore <= 1 GB mounts */
#define MP_OFFLINE_RESCAN_NS   5000000000ull  /* NIC rescan cadence while offline */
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
    if (buf == NULL || cap == 0) return 0;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, cap, fmt, ap);
    va_end(ap);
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

    {
        int mib[2] = { CTL_KERN, KERN_BOOTTIME };
        struct timeval tv;
        size_t sz = sizeof(tv);
        memset(&tv, 0, sizeof(tv));
        if (sysctl(mib, 2, &tv, &sz, NULL, 0) == 0 && tv.tv_sec > 0) {
            e->boot_time_sec = (int64_t)tv.tv_sec;
        } else {
            /* Fallback: derive boot time from the monotonic (sleep-inclusive) clock. */
            e->boot_time_sec = (int64_t)time(NULL) - (int64_t)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000000ull);
            rc = -1;
        }
    }

    (void)mp_resolve_mib("vm.swapusage", e->mib_swap, &e->mib_swap_len);
    (void)mp_resolve_mib("kern.memorystatus_vm_pressure_level", e->mib_pressure, &e->mib_pressure_len);
    (void)mp_resolve_mib("kern.memorystatus_level", e->mib_mem_level, &e->mib_mem_level_len);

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
    uint32_t want = MP_SAMPLE_CPU_MEM | MP_SAMPLE_NICLIST | MP_SAMPLE_NETWORK | MP_SAMPLE_MOUNTLIST | MP_SAMPLE_VOLUMES;
    uint32_t got = mp_tick(e, want);
    if ((got & (MP_SAMPLE_CPU_MEM | MP_SAMPLE_MOUNTLIST)) != (MP_SAMPLE_CPU_MEM | MP_SAMPLE_MOUNTLIST)) rc = -1;
    return rc;
}

void mp_engine_destroy(mp_engine_t *e) {
    if (e == NULL) return;
    if (e->host_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), e->host_port);
        e->host_port = MACH_PORT_NULL;
    }
}

/* ======================================================================== */
/* CPU + load + uptime + memory                                              */
/* ======================================================================== */

static bool mp_sample_cpu(mp_engine_t *e) {
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(e->host_port, HOST_CPU_LOAD_INFO, (host_info_t)&info, &count) != KERN_SUCCESS) {
        return false;
    }
    uint64_t now = mp_now_ns();

    if (!e->cpu_primed) {
        for (int i = 0; i < CPU_STATE_MAX; i++) e->prev_cpu_ticks[i] = (uint32_t)info.cpu_ticks[i];
        e->cpu_last_ns = now;
        e->cpu_primed = true;
        return true;
    }
    if (now - e->cpu_last_ns < MP_MIN_RATE_INTERVAL_NS) {
        return true; /* too soon for a meaningful delta: keep baseline */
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
    int64_t up = (int64_t)time(NULL) - e->boot_time_sec;
    e->uptime_sec = up > 0 ? up : 0;
}

static bool mp_sample_memory(mp_engine_t *e) {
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
    m->free_bytes = ((uint64_t)vm.free_count + (uint64_t)vm.speculative_count) * ps;
    uint64_t used = m->app_bytes + m->wired_bytes + m->compressed_bytes;
    m->used_bytes = used < total ? used : total;
    m->used_pct = total > 0 ? mp_clampf((float)((double)m->used_bytes * 100.0 / (double)total), 0.0f, 100.0f) : 0.0f;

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
        if (sysctl(e->mib_pressure, (u_int)e->mib_pressure_len, &lvl, &sz, NULL, 0) == 0) {
            m->pressure = lvl >= 4 ? MP_PRESSURE_CRITICAL : (lvl >= 2 ? MP_PRESSURE_WARNING : MP_PRESSURE_NORMAL);
        }
    }
    if (e->mib_mem_level_len > 0) {
        int32_t lvl = 0;
        size_t sz = sizeof(lvl);
        if (sysctl(e->mib_mem_level, (u_int)e->mib_mem_level_len, &lvl, &sz, NULL, 0) == 0) {
            m->headroom_pct = lvl < 0 ? 0 : (lvl > 100 ? 100 : lvl);
        }
    }
    return true;
}

/* ======================================================================== */
/* Network                                                                   */
/* ======================================================================== */

static bool mp_read_ifmib(uint32_t index, struct ifmibdata *out) {
    int mib[6] = { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, (int)index, IFDATA_GENERAL };
    size_t sz = sizeof(*out);
    return sysctl(mib, 6, out, &sz, NULL, 0) == 0;
}

static inline bool mp_ifmib_is_up_en(const struct ifmibdata *d) {
    const unsigned int need = IFF_UP | IFF_RUNNING;
    if ((d->ifmd_flags & need) != need) return false;
    if (d->ifmd_flags & IFF_LOOPBACK) return false;
    return d->ifmd_name[0] == 'e' && d->ifmd_name[1] == 'n';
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

static bool mp_scan_nics(mp_engine_t *e) {
    int ifcount = 0;
    size_t sz = sizeof(ifcount);
    int mib[5] = { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT };
    if (sysctl(mib, 5, &ifcount, &sz, NULL, 0) != 0 || ifcount < 0) return false;

    mp_nic_t busy[MP_MAX_NICS];   /* up + running + traffic > 0 */
    mp_nic_t up[MP_MAX_NICS];     /* fallback: up + running     */
    uint32_t nbusy = 0, nup = 0;

    /* IFMIB_IFCOUNT reports the highest interface index; indices are 1-based. */
    for (int idx = 1; idx <= ifcount; idx++) {
        struct ifmibdata d;
        if (!mp_read_ifmib((uint32_t)idx, &d)) continue; /* gaps (detached ifs) */
        if (!mp_ifmib_is_up_en(&d)) continue;
        mp_nic_t n;
        memset(&n, 0, sizeof(n));
        n.index = (uint32_t)idx;
        mp_copy_utf8(n.name, sizeof(n.name), d.ifmd_name, sizeof(d.ifmd_name));
        n.last_rx = d.ifmd_data.ifi_ibytes;
        n.last_tx = d.ifmd_data.ifi_obytes;
        if (nup < MP_MAX_NICS) up[nup++] = n;
        if ((n.last_rx > 0 || n.last_tx > 0) && nbusy < MP_MAX_NICS) busy[nbusy++] = n;
    }

    const mp_nic_t *pick = nbusy > 0 ? busy : up;
    uint32_t npick = nbusy > 0 ? nbusy : nup;

    mp_nic_t next[MP_MAX_NICS];
    for (uint32_t i = 0; i < npick; i++) {
        next[i] = pick[i];
        /* Keep the running baseline for NICs we were already tracking so the
         * pending delta since the last committed sample is not lost. */
        for (uint32_t j = 0; j < e->nic_count; j++) {
            if (e->nics[j].index == pick[i].index && strcmp(e->nics[j].name, pick[i].name) == 0) {
                next[i].last_rx = e->nics[j].last_rx;
                next[i].last_tx = e->nics[j].last_tx;
                break;
            }
        }
    }
    memcpy(e->nics, next, sizeof(mp_nic_t) * npick);
    e->nic_count = npick;
    mp_update_iface_label(e);
    return true;
}

static bool mp_sample_network(mp_engine_t *e, uint64_t *last_scan_ns) {
    uint64_t now = mp_now_ns();

    if (e->nic_count == 0) {
        /* Offline: retry discovery on a slow cadence instead of every tick. */
        if (now - *last_scan_ns >= MP_OFFLINE_RESCAN_NS) {
            *last_scan_ns = now;
            mp_scan_nics(e);
        }
        if (e->nic_count == 0) {
            e->net.rx_bps = 0;
            e->net.tx_bps = 0;
            e->net_last_ns = now;
            e->net_primed = true;
            return true;
        }
    }

    uint64_t cur_rx[MP_MAX_NICS];
    uint64_t cur_tx[MP_MAX_NICS];
    bool ok[MP_MAX_NICS];
    bool lost_nic = false;
    for (uint32_t i = 0; i < e->nic_count; i++) {
        struct ifmibdata d;
        ok[i] = mp_read_ifmib(e->nics[i].index, &d) &&
                mp_ifmib_is_up_en(&d) &&
                strncmp(d.ifmd_name, e->nics[i].name, sizeof(d.ifmd_name)) == 0;
        if (ok[i]) {
            cur_rx[i] = d.ifmd_data.ifi_ibytes;
            cur_tx[i] = d.ifmd_data.ifi_obytes;
        } else {
            cur_rx[i] = cur_tx[i] = 0;
            lost_nic = true;
        }
    }

    if (!e->net_primed) {
        for (uint32_t i = 0; i < e->nic_count; i++) {
            if (!ok[i]) continue;
            e->nics[i].last_rx = cur_rx[i];
            e->nics[i].last_tx = cur_tx[i];
        }
        e->net_last_ns = now;
        e->net_primed = true;
    } else if (now - e->net_last_ns >= MP_MIN_RATE_INTERVAL_NS) {
        uint64_t rx = 0, tx = 0;
        for (uint32_t i = 0; i < e->nic_count; i++) {
            if (!ok[i]) continue;
            /* 64-bit counters: a decrease means the interface was reset. */
            if (cur_rx[i] >= e->nics[i].last_rx) rx += cur_rx[i] - e->nics[i].last_rx;
            if (cur_tx[i] >= e->nics[i].last_tx) tx += cur_tx[i] - e->nics[i].last_tx;
            e->nics[i].last_rx = cur_rx[i];
            e->nics[i].last_tx = cur_tx[i];
        }
        double dt = (double)(now - e->net_last_ns) / 1e9;
        e->net.rx_bps = (double)rx / dt;
        e->net.tx_bps = (double)tx / dt;
        e->net_last_ns = now;
        mp_ring_push(e->net.rx_history, MP_NET_HIST_LEN, &e->net.hist_head, &e->net.hist_count, (float)e->net.rx_bps);
        /* tx shares head/count with rx: write at the slot rx just used. */
        uint8_t slot = (uint8_t)((e->net.hist_head + MP_NET_HIST_LEN - 1u) % MP_NET_HIST_LEN);
        e->net.tx_history[slot] = (float)e->net.tx_bps;
    }

    if (lost_nic) {
        /* A cached NIC went down / disappeared: rebuild the list now (rare). */
        *last_scan_ns = now;
        mp_scan_nics(e);
    }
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
    if (ref.attr_dataoffset >= 0 && ref.attr_length > 0) {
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

static bool mp_scan_mounts(mp_engine_t *e) {
    struct statfs mounts[MP_MAX_MOUNTS];
    int n = getfsstat(mounts, (int)sizeof(mounts), MNT_NOWAIT);
    if (n < 0) return false;
    if (n > MP_MAX_MOUNTS) n = MP_MAX_MOUNTS;

    mp_volume_t next[MP_MAX_VOLUMES];
    uint32_t nv = 0;

    for (int i = 0; i < n && nv < MP_MAX_VOLUMES; i++) {
        const struct statfs *m = &mounts[i];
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
        /* MNT_REMOVABLE is set by the kernel for external / ejectable media,
         * matching URLResourceKey.volumeIsInternalKey without any IPC. */
        v.is_internal = is_root || !(fl & MNT_REMOVABLE);

        int64_t total = 0, avail = 0;
        if (!mp_read_volattrs(path, v.name, sizeof(v.name), &total, &avail)) {
            total = (int64_t)m->f_blocks * (int64_t)m->f_bsize;
            avail = (int64_t)m->f_bavail * (int64_t)m->f_bsize;
        }
        if (v.name[0] == '\0') mp_basename_copy(v.name, sizeof(v.name), path);
        if (total <= MP_MIN_VOLUME_BYTES) continue;

        /* Preserve purgeable figure supplied by the cold async path. */
        for (uint32_t k = 0; k < e->volume_count; k++) {
            if (strcmp(e->volumes[k].path, v.path) == 0) {
                v.purgeable_bytes = e->volumes[k].purgeable_bytes;
                break;
            }
        }
        mp_volume_set_sizes(&v, total, avail);
        next[nv++] = v;
    }

    /* Insertion sort (n <= 16, no allocation). */
    for (uint32_t i = 1; i < nv; i++) {
        mp_volume_t key = next[i];
        uint32_t j = i;
        while (j > 0 && mp_volume_before(&key, &next[j - 1])) {
            next[j] = next[j - 1];
            j--;
        }
        next[j] = key;
    }

    memcpy(e->volumes, next, sizeof(mp_volume_t) * nv);
    if (nv < MP_MAX_VOLUMES) memset(&e->volumes[nv], 0, sizeof(mp_volume_t) * (MP_MAX_VOLUMES - nv));
    e->volume_count = nv;
    return true;
}

/* Returns false if any cached path no longer resolves to its own mount. */
static bool mp_refresh_volumes(mp_engine_t *e) {
    for (uint32_t i = 0; i < e->volume_count; i++) {
        mp_volume_t *v = &e->volumes[i];
        struct statfs sf;
        if (statfs(v->path, &sf) != 0) return false;
        /* Unmounted volume whose mount-point directory still exists would
         * silently report the parent filesystem; detect that. */
        if (strcmp(sf.f_mntonname, v->path) != 0) return false;
        int64_t bsize = (int64_t)sf.f_bsize;
        mp_volume_set_sizes(v, (int64_t)sf.f_blocks * bsize, (int64_t)sf.f_bavail * bsize);
    }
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
    for (;;) {
        t[i].gen = 0;
        uint32_t k;
        for (;;) {
            j = (j + 1) & MP_PID_MASK;
            if (t[j].gen == 0) return;
            k = mp_pid_hash(t[j].pid);
            bool stay = (i <= j) ? (i < k && k <= j) : (i < k || k <= j);
            if (!stay) break;
        }
        t[i] = t[j];
        i = j;
    }
}

/* Remove every entry not seen in generation `gen` so probe chains stay short
 * and lookups can stop at the first empty slot. */
static void mp_pid_purge(mp_engine_t *e, uint32_t gen) {
    mp_pid_slot_t *t = e->pid_table;
    uint32_t start = UINT32_MAX;
    for (uint32_t i = 0; i < MP_PID_TABLE_CAP; i++) {
        if (t[i].gen == 0) { start = i; break; }
    }
    if (start == UINT32_MAX) {
        /* Completely full (>= CAP live pids): cannot sweep safely; reset.
         * Costs one sample of CPU deltas, never correctness. */
        memset(t, 0, sizeof(e->pid_table));
        return;
    }
    for (uint32_t k = 1; k <= MP_PID_TABLE_CAP; k++) {
        uint32_t i = (start + k) & MP_PID_MASK;
        while (t[i].gen != 0 && t[i].gen != gen) mp_pid_delete_at(t, i);
    }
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

static bool mp_sample_procs(mp_engine_t *e) {
    int bytes = proc_listpids(PROC_UID_ONLY, (uint32_t)getuid(), e->pid_buf, (int)sizeof(e->pid_buf));
    if (bytes <= 0) return false;
    int npids = bytes / (int)sizeof(pid_t);
    if (npids > MP_PID_TABLE_CAP) npids = MP_PID_TABLE_CAP;

    uint32_t gen = ++e->pid_gen;
    if (gen == 0) {                      /* 32-bit generation wrap */
        memset(e->pid_table, 0, sizeof(e->pid_table));
        e->pid_gen = gen = 1;
        e->proc_last_ns = 0;
    }
    const uint32_t prev = gen - 1;       /* 0 => no previous generation */
    const uint64_t now = mp_now_ns();
    const uint64_t dt_ns = (e->proc_last_ns != 0 && now > e->proc_last_ns) ? now - e->proc_last_ns : 0;
    const double tick_to_ns = (double)e->timebase.numer / (double)e->timebase.denom;

    mp_cand_t top_c[MP_TOP_PROCS], top_m[MP_TOP_PROCS];
    uint32_t nc = 0, nm = 0, scanned = 0;
    mp_pid_slot_t *t = e->pid_table;

    for (int i = 0; i < npids; i++) {
        pid_t pid = e->pid_buf[i];
        if (pid <= 0) continue;
        struct proc_taskinfo pti;
        if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &pti, (int)sizeof(pti)) != (int)sizeof(pti)) {
            continue; /* exited, zombie, or not permitted */
        }
        scanned++;
        uint64_t tot = pti.pti_total_user + pti.pti_total_system;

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
            if (slot->gen != 0 && slot->pid == pid && prev != 0 && slot->gen == prev &&
                dt_ns > 0 && tot >= slot->last_cpu) {
                double delta_ns = (double)(tot - slot->last_cpu) * tick_to_ns;
                cpu = (float)(100.0 * delta_ns / (double)dt_ns);
            }
            /* gen == current means a duplicate pid in the list: keep first. */
            if (slot->gen != gen) {
                slot->pid = pid;
                slot->gen = gen;
                slot->last_cpu = tot;
            }
        }

        mp_cand_t c = { pid, cpu, pti.pti_resident_size };
        mp_top_insert(top_c, &nc, &c, false);
        mp_top_insert(top_m, &nm, &c, true);
    }

    mp_pid_purge(e, gen);
    e->proc_last_ns = now;

    /* Resolve names only for the <= 10 winners. */
    for (uint32_t i = 0; i < nc; i++) {
        mp_proc_t *p = &e->top_cpu[i];
        p->pid = top_c[i].pid;
        p->cpu_pct = top_c[i].cpu;
        p->mem_bytes = top_c[i].mem;
        mp_proc_resolve_name(p->pid, p->name, sizeof(p->name));
    }
    for (uint32_t i = 0; i < nm; i++) {
        mp_proc_t *p = &e->top_mem[i];
        p->pid = top_m[i].pid;
        p->cpu_pct = top_m[i].cpu;
        p->mem_bytes = top_m[i].mem;
        bool reused = false;
        for (uint32_t k = 0; k < nc; k++) {
            if (e->top_cpu[k].pid == p->pid) {
                memcpy(p->name, e->top_cpu[k].name, sizeof(p->name));
                reused = true;
                break;
            }
        }
        if (!reused) mp_proc_resolve_name(p->pid, p->name, sizeof(p->name));
    }
    e->top_cpu_count = nc;
    e->top_mem_count = nm;
    e->proc_scanned = scanned;
    return true;
}

/* ======================================================================== */
/* Tick                                                                      */
/* ======================================================================== */

uint32_t mp_tick(mp_engine_t *e, uint32_t flags) {
    if (e == NULL) return 0;
    uint32_t done = 0;
    e->tick_count++;

    if (flags & MP_SAMPLE_CPU_MEM) {
        bool ok = mp_sample_cpu(e);
        mp_sample_load_uptime(e);
        ok = mp_sample_memory(e) && ok;
        if (ok) done |= MP_SAMPLE_CPU_MEM;
    }

    if (flags & MP_SAMPLE_NICLIST) {
        if (mp_scan_nics(e)) done |= MP_SAMPLE_NICLIST;
        e->nic_scan_ns = mp_now_ns();
    }
    if (flags & MP_SAMPLE_NETWORK) {
        if (mp_sample_network(e, &e->nic_scan_ns)) done |= MP_SAMPLE_NETWORK;
    }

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
    return done;
}

/* ======================================================================== */
/* Event-driven setters                                                      */
/* ======================================================================== */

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
    for (uint32_t i = 0; i < e->volume_count; i++) {
        if (strcmp(e->volumes[i].path, path) == 0) {
            e->volumes[i].purgeable_bytes = bytes > 0 ? bytes : 0;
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

void mp_compute_health(const mp_engine_t *e, mp_health_t *out) {
    if (out == NULL) return;
    memset(out, 0, sizeof(*out));
    if (e == NULL) {
        out->level = MP_HEALTH_GOOD;
        return;
    }
    /* v1 collects issues in order and picks the first one with the highest
     * level; equivalently, only a strictly higher level may replace a winner. */
    int best = -1;
    char a[48], b[48];

    const mp_volume_t *root = mp_system_volume(e);
    if (root != NULL && root->status != MP_HEALTH_GOOD) {
        mp_fmt_disk_bytes(root->available_bytes, a, sizeof(a));
        best = (int)root->status;
        out->level = root->status;
        if (root->status == MP_HEALTH_CRITICAL) {
            mp_snprintf(out->title, sizeof(out->title), "%s", "主盘空间不足");
            mp_snprintf(out->detail, sizeof(out->detail), "%s 仅剩 %s", root->name, a);
        } else {
            mp_snprintf(out->title, sizeof(out->title), "%s", "主盘空间偏紧");
            mp_snprintf(out->detail, sizeof(out->detail), "%s 可用 %s", root->name, a);
        }
    }

    const mp_memory_t *m = &e->mem;
    double mem_pct = m->total_bytes > 0 ? (double)m->used_bytes * 100.0 / (double)m->total_bytes : 0.0;
    if (mem_pct > 100.0) mem_pct = 100.0;
    if (m->pressure == MP_PRESSURE_CRITICAL) {
        if (best < (int)MP_HEALTH_CRITICAL) {
            best = (int)MP_HEALTH_CRITICAL;
            out->level = MP_HEALTH_CRITICAL;
            mp_snprintf(out->title, sizeof(out->title), "%s", "内存非常紧张");
            mp_snprintf(out->detail, sizeof(out->detail), "已用 %ld%%，建议关闭空闲应用", lround(mem_pct));
        }
    } else if (m->pressure == MP_PRESSURE_WARNING || mem_pct >= 85.0) {
        if (best < (int)MP_HEALTH_CAUTION) {
            best = (int)MP_HEALTH_CAUTION;
            out->level = MP_HEALTH_CAUTION;
            mp_fmt_mem_gb(m->used_bytes, false, a, sizeof(a));
            mp_fmt_mem_gb(m->compressed_bytes, false, b, sizeof(b));
            mp_snprintf(out->title, sizeof(out->title), "%s", "内存占用偏高");
            mp_snprintf(out->detail, sizeof(out->detail), "已用 %s，压缩 %s", a, b);
        }
    } else if (m->swap_used_bytes >= 12ull * 1024ull * 1024ull * 1024ull) {
        if (best < (int)MP_HEALTH_CAUTION) {
            best = (int)MP_HEALTH_CAUTION;
            out->level = MP_HEALTH_CAUTION;
            mp_fmt_mem_gb(m->swap_used_bytes, false, a, sizeof(a));
            mp_snprintf(out->title, sizeof(out->title), "%s", "Swap 交换偏高");
            mp_snprintf(out->detail, sizeof(out->detail), "当前 Swap %s", a);
        }
    }

    double cpu = (double)e->cpu.total_pct;
    if (cpu >= 88.0) {
        if (best < (int)MP_HEALTH_CRITICAL) {
            best = (int)MP_HEALTH_CRITICAL;
            out->level = MP_HEALTH_CRITICAL;
            mp_snprintf(out->title, sizeof(out->title), "%s", "CPU 满载运行");
            mp_snprintf(out->detail, sizeof(out->detail), "占用 %ld%%，负载 %.1f", lround(cpu), e->cpu.load_1m);
        }
    } else if (cpu >= 70.0) {
        if (best < (int)MP_HEALTH_CAUTION) {
            best = (int)MP_HEALTH_CAUTION;
            out->level = MP_HEALTH_CAUTION;
            mp_snprintf(out->title, sizeof(out->title), "%s", "CPU 负载较高");
            mp_snprintf(out->detail, sizeof(out->detail), "占用 %ld%%，负载 %.1f", lround(cpu), e->cpu.load_1m);
        }
    }

    if (e->thermal == MP_THERMAL_CRITICAL) {
        if (best < (int)MP_HEALTH_CRITICAL) {
            best = (int)MP_HEALTH_CRITICAL;
            out->level = MP_HEALTH_CRITICAL;
            mp_snprintf(out->title, sizeof(out->title), "%s", "设备温度过高");
            mp_snprintf(out->detail, sizeof(out->detail), "%s", "系统可能正在降频");
        }
    } else if (e->thermal == MP_THERMAL_SERIOUS) {
        if (best < (int)MP_HEALTH_CAUTION) {
            best = (int)MP_HEALTH_CAUTION;
            out->level = MP_HEALTH_CAUTION;
            mp_snprintf(out->title, sizeof(out->title), "%s", "设备温度偏高");
            mp_snprintf(out->detail, sizeof(out->detail), "%s", "高负载散热中");
        }
    }

    if (best < 0) {
        out->level = MP_HEALTH_GOOD;
        mp_fmt_uptime(e->uptime_sec, a, sizeof(a));
        mp_snprintf(out->title, sizeof(out->title), "%s", "运行流畅");
        mp_snprintf(out->detail, sizeof(out->detail), "%s · 已运行 %s", e->cpu.chip_name, a);
    }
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

int mp_fmt_speed(double bps, char *buf, size_t cap) {
    if (!(bps >= 0.0)) bps = 0.0; /* negative or NaN */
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
