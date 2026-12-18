/*
 * MacPulse v4 — C11 telemetry with allocation-free sampling.
 *
 * Design contract:
 *   - mp_engine_init() performs every one-time lookup (host port, timebase,
 *     page size, RAM size, chip name, numeric sysctl MIBs) and
 *     primes CPU / NIC / mount baselines.
 *   - mp_tick() never calls malloc/free. Kernel tables are reserved outside
 *     the hot path. An initialized engine owns its buffers, do not copy it.
 *   - The engine is NOT internally synchronised. Callers must serialise every
 *     mp_tick()/setter call and every read of the published snapshot fields
 *     (e.g. run all mp_tick() calls on one serial queue, or use a separate
 *     engine instance for background MP_SAMPLE_PROCS sampling).
 */
#ifndef MP_CORE_H
#define MP_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <mach/mach_time.h>
#include <mach/mach_types.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------------------------ */
/* Capacities                                                                */
/* ------------------------------------------------------------------------ */
#define MP_CPU_HIST_LEN    32
#define MP_NET_HIST_LEN    28
#define MP_MAX_VOLUMES     16
#define MP_MAX_NICS        16   /* initial minimum, may grow on demand */
#define MP_TOP_PROCS       5
#define MP_PID_TABLE_CAP   4096 /* power of two, open addressing */
#define MP_MIB_MAX         12   /* == CTL_MAXNAME */
#define MP_MAX_CPUS        64   /* logical CPUs with a known cluster */

/* Minimum interval before a CPU / network delta is committed. Calls made
 * sooner reuse the committed rates. Explicit NIC discovery still runs. */
#define MP_MIN_RATE_INTERVAL_NS 200000000ull

/* ------------------------------------------------------------------------ */
/* mp_tick() sample flags                                                     */
/* ------------------------------------------------------------------------ */
#define MP_SAMPLE_CPU_MEM    (1u << 0) /* CPU %, load, uptime, memory, swap  */
#define MP_SAMPLE_NETWORK    (1u << 1) /* one IFMIB_IFALLDATA snapshot        */
#define MP_SAMPLE_VOLUMES    (1u << 2) /* statfs() on cached volume paths    */
#define MP_SAMPLE_MOUNTLIST  (1u << 3) /* getfsstat + getattrlist rescan     */
#define MP_SAMPLE_NICLIST    (1u << 4) /* IFMIB rescan of active en* NICs     */
#define MP_SAMPLE_PROCS      (1u << 5) /* libproc top-5 CPU / memory          */
#define MP_SAMPLE_APFS_SYS   (1u << 6) /* Preboot / Update / VM usage, minutes apart */

#define MP_SAMPLE_STEADY     (MP_SAMPLE_CPU_MEM | MP_SAMPLE_NETWORK)
#define MP_SAMPLE_FULL       (MP_SAMPLE_STEADY | MP_SAMPLE_VOLUMES)

/* ------------------------------------------------------------------------ */
/* Enums                                                                     */
/* ------------------------------------------------------------------------ */
typedef enum {
    MP_HEALTH_GOOD     = 0,
    MP_HEALTH_CAUTION  = 1,
    MP_HEALTH_CRITICAL = 2
} mp_health_level_t;

typedef enum {
    MP_PRESSURE_NORMAL   = 1,
    MP_PRESSURE_WARNING  = 2,
    MP_PRESSURE_CRITICAL = 4
} mp_pressure_t;

/* Values match NSProcessInfoThermalState. */
typedef enum {
    MP_THERMAL_NOMINAL  = 0,
    MP_THERMAL_FAIR     = 1,
    MP_THERMAL_SERIOUS  = 2,
    MP_THERMAL_CRITICAL = 3
} mp_thermal_t;

/* ------------------------------------------------------------------------ */
/* Published telemetry                                                       */
/* ------------------------------------------------------------------------ */
typedef struct {
    float    total_pct;
    float    user_pct;   /* user + nice, like v1 */
    float    system_pct;
    float    idle_pct;
    double   load_1m;
    double   load_5m;
    double   load_15m;
    uint32_t core_count;
    char     chip_name[64];
    float    history[MP_CPU_HIST_LEN]; /* ring buffer of total_pct */
    uint8_t  hist_head;                /* next write slot          */
    uint8_t  hist_count;
    uint64_t history_version;
    uint64_t cpu_wall_ms; /* Last actual interval, Unix ms. Zero until primed or on failure. */
} mp_cpu_t;

/* Core kinds, fastest last. The kernel's own letters differ between chips, see
 * mp_resolve_clusters(). */
typedef enum { MP_CORE_UNKNOWN = 0, MP_CORE_E = 1, MP_CORE_P = 2, MP_CORE_S = 3 } mp_core_kind_t;
#define MP_CORE_KINDS 4

typedef struct {
    float    e_core_pct, p_core_pct, s_core_pct;      /* 0..100 across that kind */
    uint32_t e_core_count, p_core_count, s_core_count;
    uint32_t cluster_count;        /* kinds with cores, 0 when the topology is unreadable */
    bool     has_s_cluster;
    bool     valid;                /* percentages cover at least one interval */
} mp_clusters_t;

/* One hw.perflevelN, fastest first. */
typedef struct { char name[16]; uint32_t cores; } mp_perflevel_t;

/* Space used by APFS volumes that no Finder window accounts for. */
typedef struct {
    uint64_t preboot_bytes, update_bytes, vm_bytes;   /* 0 when missing or unreadable */
    bool     valid;                /* preboot_bytes was read */
    bool     partial;              /* at least one of the three was not */
} mp_apfs_sys_t;

typedef struct {
    uint64_t      total_bytes;
    uint64_t      used_bytes;     /* min(total, app + wired + compressed) */
    uint64_t      app_bytes;
    uint64_t      wired_bytes;
    uint64_t      compressed_bytes;
    uint64_t      cached_bytes;
    uint64_t      free_bytes;
    uint64_t      swap_used_bytes;
    uint64_t      swap_total_bytes;
    mp_pressure_t pressure;
    int32_t       headroom_pct;   /* kern.memorystatus_level, 0..100 */
    float         used_pct;
    float         swapin_pages_per_sec;  /* zero until a second sample     */
    float         swapout_pages_per_sec;
    bool          swap_thrashing;        /* paging now, not merely occupied */
    bool          swap_stale_info;       /* old peak still held in swap     */
    uint64_t      pressure_wall_ms;      /* Successful kernel pressure read, Unix ms or zero. */
} mp_memory_t;

typedef struct {
    char              name[128];
    char              path[256];
    char              bsd_name[64]; /* IOMedia name, e.g. disk9s1 */
    bool              is_internal;
    bool              is_system_root;
    int64_t           total_bytes;
    int64_t           available_bytes;
    int64_t           purgeable_bytes; /* filled by caller (cold path) */
    float             used_pct;
    mp_health_level_t status;
} mp_volume_t;

typedef struct {
    double  rx_bps;
    double  tx_bps;
    char    iface_label[32];       /* "网络" (en0 active) / first NIC / "离线" */
    float   rx_history[MP_NET_HIST_LEN];
    float   tx_history[MP_NET_HIST_LEN];
    uint8_t hist_head;
    uint8_t hist_count;
    uint64_t history_version;
} mp_network_t;

typedef struct {
    bool    present;
    int32_t percent;
    bool    charging;
    bool    plugged_in;
    int32_t time_remaining_min;    /* -1 when unknown */
} mp_battery_t;

typedef struct {
    pid_t    pid;
    char     name[64];
    float    cpu_pct;              /* per-core %, may exceed 100 like ps */
    uint64_t mem_bytes;            /* ri_phys_footprint */
} mp_proc_t;

typedef struct {
    float gpu_util_pct;
    uint64_t gpu_alloc_bytes, nvme_read_bps, nvme_write_bps, top_proc_phys_footprint;
    bool gpu_available, nvme_available, footprint_available;
    uint64_t gpu_wall_ms; /* AGX sample time, Unix ms. Zero when unavailable. */
} mp_hardware_t;

/* One bit per dimension, in display order. A dimension is never in both masks. */
enum {
    MP_ISSUE_DISK    = 1u << 0,
    MP_ISSUE_RAM     = 1u << 1,
    MP_ISSUE_SWAP    = 1u << 2,
    MP_ISSUE_CPU     = 1u << 3,
    MP_ISSUE_TEMP    = 1u << 4,
    MP_ISSUE_PREBOOT = 1u << 5,
    MP_ISSUE_ALL     = (1u << 6) - 1
};
#define MP_PREBOOT_WARN_BYTES       (15ull << 30)  /* above normal 8-12 GB Cryptexes baseline */
#define MP_UPDATE_WARN_BYTES        (512ull << 20) /* staged macOS OTA payload in /System/Volumes/Update */
#define MP_PREBOOT_STAGED_MIN_BYTES (5ull << 30)   /* paired with Update >= 512 MiB */

typedef struct {
    mp_health_level_t level;
    char              title[64];   /* the one issue that matters most */
    char              detail[128];
    uint32_t          crit_mask, warn_mask;
    uint32_t          issue_count; /* bits set in both masks together */
    uint32_t          primary;     /* MP_ISSUE_* behind title, 0 when healthy */
} mp_health_t;

/* ------------------------------------------------------------------------ */
/* Engine                                                                    */
/* ------------------------------------------------------------------------ */
typedef struct {
    uint32_t index;                /* 1-based IFALLDATA ordinal, not identity */
    char     name[16];             /* IFNAMSIZ               */
    uint64_t last_rx;
    uint64_t last_tx;
} mp_nic_t;

typedef struct {
    pid_t    pid;
    uint32_t gen;                  /* 0 = empty slot */
    uint64_t last_cpu;             /* ri_user_time + ri_system_time */
    uint64_t start_abstime;        /* PID identity across generations */
    uint64_t footprint;            /* last observation */
    float    cpu_pct;
    bool     has_name;
    char     name[64];
} mp_pid_slot_t;

typedef struct mp_engine {
    /* ---- published snapshot (read-only for callers) ---- */
    mp_cpu_t     cpu;
    mp_memory_t  mem;
    mp_network_t net;
    mp_hardware_t hardware;
    mp_battery_t battery;
    mp_thermal_t thermal;
    mp_clusters_t clusters;        /* mp_sample_clusters() */
    mp_apfs_sys_t apfs;            /* MP_SAMPLE_APFS_SYS */
    int64_t      uptime_sec;

    mp_volume_t  volumes[MP_MAX_VOLUMES];
    uint32_t     volume_count;
    uint64_t     volumes_version;

    mp_proc_t    top_cpu[MP_TOP_PROCS];
    uint32_t     top_cpu_count;
    mp_proc_t    top_mem[MP_TOP_PROCS];
    uint32_t     top_mem_count;
    uint32_t     proc_scanned;     /* processes inspected in last scan */
    /* Per-core %, filled by MP_SAMPLE_PROCS against this engine's cpu totals.
     * The second value is what other users' processes and the kernel consume. */
    float        self_uid_cpu_pct;
    float        unaccounted_cpu_pct;

    uint64_t     tick_count;

    /* ---- private cache (do not touch) ---- */
    mach_port_t               host_port;
    mach_timebase_info_data_t timebase;
    uint64_t                  page_size;
    uint64_t                  total_ram_bytes;

    int    mib_swap[MP_MIB_MAX];
    size_t mib_swap_len;
    int    mib_pressure[MP_MIB_MAX];
    size_t mib_pressure_len;
    int    mib_mem_level[MP_MIB_MAX];
    size_t mib_mem_level_len;

    uint32_t prev_cpu_ticks[4];    /* CPU_STATE_MAX */
    uint64_t cpu_last_ns;
    bool     cpu_primed;

    uint8_t  core_cluster[MP_MAX_CPUS];      /* mp_core_kind_t by logical CPU, fixed at init */
    uint32_t core_ticks[MP_MAX_CPUS][4];     /* CPU_STATE_MAX */
    uint64_t cluster_last_ns;
    bool     cluster_primed;

    uint64_t prev_swapins;
    uint64_t prev_swapouts;
    uint64_t vm_stat_last_ns;
    uint8_t  thrash_streak;
    bool     vm_stat_primed;

    struct statfs *mount_buf;
    size_t mount_capacity;         /* records */
    bool mount_needs_growth;

    struct ifmibdata *ifmib_buf;
    size_t ifmib_capacity;         /* records */
    bool ifmib_needs_growth;
    mp_nic_t *nics;
    uint32_t nic_count;
    uint64_t net_last_ns;
    uint64_t nic_scan_ns;
    bool     net_primed;

    uint64_t proc_last_ns;
    uint32_t pid_gen;
    pid_t         pid_buf[MP_PID_TABLE_CAP];
    mp_pid_slot_t pid_table[MP_PID_TABLE_CAP];
    uint16_t      pid_active[MP_PID_TABLE_CAP];
    uint32_t      pid_active_count;
} mp_engine_t;

/* ------------------------------------------------------------------------ */
/* Lifecycle & sampling                                                      */
/* ------------------------------------------------------------------------ */

/* Returns 0 on success, -1 if a mandatory kernel probe failed (engine is
 * still usable; affected metrics stay zero). */
int  mp_engine_init(mp_engine_t *e);

/* A zero-initialised engine may also be used with MP_SAMPLE_PROCS alone.
 * It obtains the clock conversion lazily, without acquiring a host port or
 * probing disks, network interfaces, CPU and memory. */

/* Releases the cached host port send right and dynamic buffers. Idempotent. */
void mp_engine_destroy(mp_engine_t *e);

/* Cold path, serialized with this engine. A failed reservation preserves
 * the old buffers and leaves the growth flag set for a later retry. */
bool mp_engine_reserve_pending(mp_engine_t *e);

/* Resolve IOMedia off the sampling path. Apply results on the owner queue
 * only if the mount path and BSD device still match. */
bool mp_media_is_internal(const char *bsd_name, bool *internal);
bool mp_set_volume_internal(mp_engine_t *e, const char *path, const char *bsd_name, bool internal);
bool mp_virtual_mount(const struct statfs *mount);

/* Samples the requested subsystems. Returns the subset of flags that
 * completed successfully. Zero heap allocations. */
uint32_t mp_tick(mp_engine_t *e, uint32_t flags);

/* Per-cluster CPU %. Cold path and not an mp_tick() flag on purpose: the kernel
 * returns host_processor_info() in freshly mapped pages. Returns false when the
 * topology is unknown or the probe failed. */
bool mp_sample_clusters(mp_engine_t *e);

/* Pure halves of the above, for tests.
 * raw[] holds the IORegistry cluster-type letter per logical CPU. Letters are
 * relative to the chip: an M5 Pro calls its Super cores 'P' and its Performance
 * cores 'M', so hw.perflevelN decides whenever the core counts agree. Fills the
 * kind per CPU and the counts in out, returns the number of kinds. */
uint32_t mp_resolve_clusters(const char raw[MP_MAX_CPUS], uint32_t ncpu, const mp_perflevel_t *levels,
                             uint32_t nlevels, uint8_t kinds[MP_MAX_CPUS], mp_clusters_t *out);
/* Integer tick deltas, safe across counter wrap. False when nothing elapsed,
 * out keeps its last percentages then. */
bool mp_cluster_usage(const uint8_t kinds[MP_MAX_CPUS], uint32_t ncpu, const uint32_t (*prev)[4],
                      const uint32_t (*now)[4], mp_clusters_t *out);

/* A baseline older than this says nothing about the load right now. */
#define MP_CLUSTER_MAX_GAP_NS 120000000000ull

/* Drop baselines on wake or after a visibility gap. */
void mp_reset_rates(mp_engine_t *e, uint32_t flags);

/* Visits every process of the last MP_SAMPLE_PROCS scan, in table order, with
 * its name resolved and cached. Same queue as mp_tick, zero heap allocations. */
typedef void (*mp_proc_visitor_t)(const mp_pid_slot_t *proc, void *context);
void mp_visit_procs(mp_engine_t *e, mp_proc_visitor_t visit, void *context);

/* Event-driven inputs (thermal notification, IOKit power source callback,
 * cold async APFS purgeable query). */
void mp_set_thermal_state(mp_engine_t *e, mp_thermal_t state);
void mp_set_battery_state(mp_engine_t *e, const mp_battery_t *battery);
bool mp_set_volume_purgeable(mp_engine_t *e, const char *path, int64_t bytes);

/* Returns the "/" volume or NULL. */
const mp_volume_t *mp_system_volume(const mp_engine_t *e);

/* Swap occupancy that is worth a warning or critical for this amount of RAM. */
uint64_t mp_swap_warn_bytes(const mp_memory_t *m);
uint64_t mp_swap_crit_bytes(const mp_memory_t *m);

/* ------------------------------------------------------------------------ */
/* MacPulse --preflight: a gate for render scripts. No engine, no Cocoa.      */
/* ------------------------------------------------------------------------ */
enum { MP_PREFLIGHT_OK = 0, MP_PREFLIGHT_ERROR = 1, MP_PREFLIGHT_BLOCKED = 2 };  /* process exit codes */
typedef struct {
    uint64_t free_bytes, min_free_bytes;   /* blocks this user can allocate now, purgeable space excluded */
    uint64_t swap_used_bytes, ram_bytes;
    double   swap_ratio, max_swap_ratio;
    bool     low_space, high_swap;
} mp_preflight_t;
/* Sets the ratio and both verdicts from the six inputs above. */
int mp_preflight_judge(mp_preflight_t *p);
/* --preflight [--min-free-gb N] [--max-swap-ratio N] [--volume PATH] [--json]
 * GB is decimal, as everywhere else for disks. Writes one JSON line into buf
 * and returns the exit code. */
int mp_preflight(int argc, const char *const argv[], char *buf, size_t cap);

/* Same priority order and Chinese copy as v1 SystemSnapshot.healthSummary. */
mp_health_level_t mp_health_level(const mp_engine_t *e); /* no formatting */
void mp_compute_health(const mp_engine_t *e, mp_health_t *out);
/* "主盘空间不足 +2 项", or the plain title for a single issue. */
int mp_fmt_health_title(const mp_health_t *h, char *buf, size_t cap);
/* Every issue on its own line, most important first. Empty when healthy. */
int mp_fmt_health_issues(const mp_engine_t *e, const mp_health_t *h, char *buf, size_t cap);

/* ------------------------------------------------------------------------ */
/* Zero-alloc formatters (snprintf semantics: return would-be length, output
 * always NUL-terminated and never split inside a UTF-8 sequence).           */
/* ------------------------------------------------------------------------ */
int mp_fmt_disk_bytes(int64_t bytes, char *buf, size_t cap);             /* decimal GB/TB (Finder)        */
int mp_fmt_mem_gb(uint64_t bytes, bool compact, char *buf, size_t cap);  /* binary GiB/MiB (Activity Mon) */
int mp_fmt_mem_total_short(uint64_t bytes, char *buf, size_t cap);       /* "64 GB"                        */
int mp_fmt_clusters(const mp_clusters_t *c, char *buf, size_t cap);      /* "E-Core 12% · P-Core 45%", only kinds that exist */
int mp_fmt_speed(double bps, char *buf, size_t cap);                     /* B/s, KB/s, MB/s                */
int mp_fmt_uptime(int64_t seconds, char *buf, size_t cap);               /* X天Y小时 / X小时Y分 / X分钟      */

/* Chronological ring access: index 0 = oldest, count-1 = newest.
 * Returns 0 for out-of-range indices. */
float mp_ring_at(const float *buf, uint8_t len, uint8_t head, uint8_t count, uint8_t index);

#ifdef __cplusplus
}
#endif

#endif /* MP_CORE_H */
