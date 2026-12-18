/* MacPulse v4 shared numeric telemetry. No pointers, paths, process names
 * or account identifiers cross this ABI. Darwin arm64/x86_64 native order. */
#ifndef MP_SHM_H
#define MP_SHM_H

#include "mp_core.h"
#include <stdatomic.h>

#define MP_SHM_MAGIC 0x4D505634u /* MPV4 */
#define MP_SHM_VER 4u
#define MP_SHM_RING_SLOTS 4u
#define MP_SHM_SLOT_BYTES 8192u
#define MP_SHM_PAYLOAD_BYTES 368u
#define MP_SHM_STALE_NS 90000000000ULL /* includes the maximum 60 s cadence + leeway */

typedef struct {
    uint32_t available, stale;
    float used_pct, secondary_used_pct;
    int64_t reset_time, secondary_reset_time; /* epoch seconds, zero if unknown */
    uint32_t has_secondary, window_mins;
} mp_shm_quota_t;

typedef struct {
    mp_shm_quota_t claude, codex, agy_gemini, agy_3p;
} mp_shm_quotas_t;

/* Stable snapshot for FFI. The first 320 bytes are unchanged from the original v4.
 * Each sample time is Unix ms, zero if unavailable. Check its age independently:
 * re-publishing a disk or network update need not refresh CPU, GPU or pressure. */
typedef struct {
    uint64_t seq_written, updated_uptime_ns, wall_epoch_ms;
    float cpu_total_pct, cpu_super_pct, cpu_eff_pct, gpu_util_pct;
    uint64_t mem_used_bytes, mem_total_bytes, swap_used_bytes;
    double net_rx_bps, net_tx_bps;
    uint64_t nvme_read_bps, nvme_write_bps;
    uint32_t health_level, volume_count;
    uint64_t gpu_alloc_bytes, top_proc_phys_footprint;
    uint64_t disk_total_bytes, disk_available_bytes, swap_total_bytes;
    uint32_t memory_pressure, gpu_available, nvme_available, footprint_available;
    mp_shm_quotas_t quotas;
    uint64_t cpu_wall_ms, gpu_wall_ms, pressure_wall_ms;
    uint64_t sample_epoch; /* internal: an older writer never updates this tail */
    uint32_t health_warn_mask, health_crit_mask; /* MP_ISSUE_* from the same health evaluation */
    uint64_t health_epoch; /* identify a writer which filled bytes 352..367 */
    uint8_t reserved[MP_SHM_SLOT_BYTES - MP_SHM_PAYLOAD_BYTES];
} mp_shm_slot_t;

/* The mapped representation uses atomic words, even when the writer
 * laps a stalled reader. No memcpy to/from live shared payload bytes. */
typedef struct {
    _Atomic uint64_t words[MP_SHM_SLOT_BYTES / sizeof(uint64_t)];
} mp_shm_raw_slot_t;

typedef struct {
    _Atomic uint32_t magic;
    _Atomic uint16_t version, header_size;
    _Atomic uint64_t published_gen;
    _Atomic int32_t writer_pid;
    _Atomic uint32_t init_state; /* 0 blank, 1 being initialized, 2 ready */
    _Atomic uint64_t writer_epoch;
    _Atomic char boot_uuid[64];
    uint8_t reserved[4096 - 96];
    mp_shm_raw_slot_t slots[MP_SHM_RING_SLOTS];
} mp_shm_ring_t;

_Static_assert(sizeof(mp_shm_quota_t) == 40, "M4 quota ABI changed");
_Static_assert(offsetof(mp_shm_slot_t, quotas) == 160, "M4 pool offset changed");
_Static_assert(offsetof(mp_shm_slot_t, cpu_wall_ms) == 320, "v4 prefix changed");
_Static_assert(offsetof(mp_shm_slot_t, gpu_wall_ms) == 328 &&
               offsetof(mp_shm_slot_t, pressure_wall_ms) == 336 &&
               offsetof(mp_shm_slot_t, sample_epoch) == 344, "v4 sample clocks changed");
_Static_assert(offsetof(mp_shm_slot_t, health_warn_mask) == 352 &&
               offsetof(mp_shm_slot_t, health_crit_mask) == 356 &&
               offsetof(mp_shm_slot_t, health_epoch) == 360, "v4 health offsets changed");
_Static_assert(offsetof(mp_shm_slot_t, reserved) == MP_SHM_PAYLOAD_BYTES, "v4 payload size changed");
_Static_assert(sizeof(mp_shm_slot_t) == 8192, "v4 snapshot size changed");
_Static_assert(offsetof(mp_shm_ring_t, slots) == 4096, "v4 header size changed");
_Static_assert(sizeof(mp_shm_ring_t) == 36 * 1024, "v4 mapping size changed");

typedef struct mp_shm_writer mp_shm_writer_t;

/* Hold the returned writer for the lifetime of the single publishing
 * pipeline. Serialize handoff, writes and close externally. NULL is inert. */
mp_shm_writer_t *mp_shm_open_writer(void);
void mp_shm_close_writer(mp_shm_writer_t *writer);
void mp_shm_write_slot(mp_shm_writer_t *writer, const mp_engine_t *engine,
                       mp_health_level_t health, const mp_shm_quotas_t *quotas);

void mp_shm_write_health_slot(mp_shm_writer_t *writer, const mp_engine_t *engine,
                              const mp_health_t *health, const mp_shm_quotas_t *quotas);

/* Borrowed read view for in-process readers. Its lifetime ends at close. */
const mp_shm_ring_t *mp_shm_writer_view(const mp_shm_writer_t *writer);
const void *mp_shm_open_ro(const char *path);
void mp_shm_close_ro(const void *base);
/* 0 coherent, -1 unavailable, -2 lapped. On success only the first
 * MP_SHM_PAYLOAD_BYTES of out are meaningful. */
int mp_shm_read_slot(const void *base, mp_shm_slot_t *out, int *stale);

#endif
