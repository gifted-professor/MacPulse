/*
 * MacPulse v2 — Pure C11 zero-allocation telemetry core.
 *
 * Design contract:
 *   - mp_engine_init() performs every one-time lookup (host port, timebase,
 *     page size, RAM size, chip name, numeric sysctl MIBs) and
 *     primes CPU / NIC / mount baselines.
 *   - mp_tick() never calls malloc/free. All state lives inside the fixed-size
 *     mp_engine_t (allocate it once: static storage or a single calloc).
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
#define MP_MAX_NICS        16
#define MP_TOP_PROCS       5
#define MP_PID_TABLE_CAP   4096 /* power of two, open addressing */
#define MP_MIB_MAX         12   /* == CTL_MAXNAME */

/* Minimum interval before a CPU / network delta is committed. Calls made
 * sooner reuse the committed rates. Explicit NIC discovery still runs. */
#define MP_MIN_RATE_INTERVAL_NS 200000000ull

/* ------------------------------------------------------------------------ */
/* mp_tick() sample flags                                                     */
/* ------------------------------------------------------------------------ */
#define MP_SAMPLE_CPU_MEM    (1u << 0) /* CPU %, load, uptime, memory, swap  */
#define MP_SAMPLE_NETWORK    (1u << 1) /* rx/tx on cached NIC indices        */
#define MP_SAMPLE_VOLUMES    (1u << 2) /* statfs() on cached volume paths    */
#define MP_SAMPLE_MOUNTLIST  (1u << 3) /* getfsstat + getattrlist rescan     */
#define MP_SAMPLE_NICLIST    (1u << 4) /* IFMIB rescan of active en* NICs     */
#define MP_SAMPLE_PROCS      (1u << 5) /* libproc top-5 CPU / memory          */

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
} mp_cpu_t;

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
} mp_memory_t;

typedef struct {
    char              name[128];
    char              path[256];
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
    uint64_t mem_bytes;            /* resident size */
} mp_proc_t;

typedef struct {
    mp_health_level_t level;
    char              title[64];
    char              detail[128];
} mp_health_t;

/* ------------------------------------------------------------------------ */
/* Engine (fixed size, zero heap)                                            */
/* ------------------------------------------------------------------------ */
typedef struct {
    uint32_t index;                /* kernel interface index */
    char     name[16];             /* IFNAMSIZ               */
    uint64_t last_rx;
    uint64_t last_tx;
} mp_nic_t;

typedef struct {
    pid_t    pid;
    uint32_t gen;                  /* 0 = empty slot */
    uint64_t last_cpu;             /* pti_total_user + pti_total_system */
} mp_pid_slot_t;

typedef struct mp_engine {
    /* ---- published snapshot (read-only for callers) ---- */
    mp_cpu_t     cpu;
    mp_memory_t  mem;
    mp_network_t net;
    mp_battery_t battery;
    mp_thermal_t thermal;
    int64_t      uptime_sec;

    mp_volume_t  volumes[MP_MAX_VOLUMES];
    uint32_t     volume_count;

    mp_proc_t    top_cpu[MP_TOP_PROCS];
    uint32_t     top_cpu_count;
    mp_proc_t    top_mem[MP_TOP_PROCS];
    uint32_t     top_mem_count;
    uint32_t     proc_scanned;     /* processes inspected in last scan */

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

    mp_nic_t nics[MP_MAX_NICS];
    uint32_t nic_count;
    uint64_t net_last_ns;
    uint64_t nic_scan_ns;          /* last NIC discovery (offline retry cadence) */
    bool     net_primed;

    uint64_t proc_last_ns;
    uint32_t pid_gen;
    pid_t         pid_buf[MP_PID_TABLE_CAP];
    mp_pid_slot_t pid_table[MP_PID_TABLE_CAP];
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

/* Releases the cached host port send right. */
void mp_engine_destroy(mp_engine_t *e);

/* Samples the requested subsystems. Returns the subset of flags that
 * completed successfully. Zero heap allocations. */
uint32_t mp_tick(mp_engine_t *e, uint32_t flags);

/* Drop baselines on wake or after a visibility gap. */
void mp_reset_rates(mp_engine_t *e, uint32_t flags);

/* Event-driven inputs (thermal notification, IOKit power source callback,
 * cold async APFS purgeable query). */
void mp_set_thermal_state(mp_engine_t *e, mp_thermal_t state);
void mp_set_battery_state(mp_engine_t *e, const mp_battery_t *battery);
bool mp_set_volume_purgeable(mp_engine_t *e, const char *path, int64_t bytes);

/* Returns the "/" volume or NULL. */
const mp_volume_t *mp_system_volume(const mp_engine_t *e);

/* Same priority order and Chinese copy as v1 SystemSnapshot.healthSummary. */
mp_health_level_t mp_health_level(const mp_engine_t *e); /* no formatting */
void mp_compute_health(const mp_engine_t *e, mp_health_t *out);

/* ------------------------------------------------------------------------ */
/* Zero-alloc formatters (snprintf semantics: return would-be length, output
 * always NUL-terminated and never split inside a UTF-8 sequence).           */
/* ------------------------------------------------------------------------ */
int mp_fmt_disk_bytes(int64_t bytes, char *buf, size_t cap);             /* decimal GB/TB (Finder)        */
int mp_fmt_mem_gb(uint64_t bytes, bool compact, char *buf, size_t cap);  /* binary GiB/MiB (Activity Mon) */
int mp_fmt_mem_total_short(uint64_t bytes, char *buf, size_t cap);       /* "64 GB"                        */
int mp_fmt_speed(double bps, char *buf, size_t cap);                     /* B/s, KB/s, MB/s                */
int mp_fmt_uptime(int64_t seconds, char *buf, size_t cap);               /* X天Y小时 / X小时Y分 / X分钟      */

/* Chronological ring access: index 0 = oldest, count-1 = newest.
 * Returns 0 for out-of-range indices. */
float mp_ring_at(const float *buf, uint8_t len, uint8_t head, uint8_t count, uint8_t index);

#ifdef __cplusplus
}
#endif

#endif /* MP_CORE_H */
