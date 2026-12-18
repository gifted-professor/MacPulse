#define _DARWIN_C_SOURCE
#include "mp_shm.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2 &&
               ATOMIC_SHORT_LOCK_FREE == 2 && ATOMIC_CHAR_LOCK_FREE == 2,
               "SHM requires lock-free process-shared atomics");

struct mp_shm_writer {
    mp_shm_ring_t *ring;
    int fd;
};

static char local_boot[64];
static pthread_once_t once = PTHREAD_ONCE_INIT;

static void load_boot(void) {
    size_t size = sizeof(local_boot);
    if (sysctlbyname("kern.bootsessionuuid", local_boot, &size, NULL, 0) != 0 ||
        size < 2 || size > sizeof(local_boot) || local_boot[size - 1] != 0)
        memset(local_boot, 0, sizeof(local_boot));
}

static bool valid_file(int fd, struct stat *st) {
    return fd >= 0 && !fstat(fd, st) && S_ISREG(st->st_mode) && st->st_uid == getuid() &&
           st->st_nlink == 1 && (st->st_mode & 07777) == 0600;
}

static bool normalize_darwin_alias(const char *path, char out[PATH_MAX]) {
    if (!path || *path != '/') return false;
    size_t len = strlen(path);
    const char *canon = NULL;
    if (len >= 4 && (len == 4 || path[4] == '/')) {
        if (!strncasecmp(path, "/tmp", 4)) canon = "/private/tmp";
        else if (!strncasecmp(path, "/var", 4)) canon = "/private/var";
        else if (!strncasecmp(path, "/etc", 4)) canon = "/private/etc";
    }
    if (canon) return snprintf(out, PATH_MAX, "%s%s", canon, path + 4) < PATH_MAX;
    return strlcpy(out, path, PATH_MAX) < PATH_MAX;
}

static int cache_dir(void) {
    const char *home = getenv("HOME");
    if (!home || home[0] != '/' || !home[1]) return -1;
    char base[PATH_MAX];
    if (!normalize_darwin_alias(home, base)) return -1;
    int flags = O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY;
    int dir = open(base, flags);
    struct stat st;
    const char *parts[] = {".cache", "macpulse"};
    for (int i=0; i<2 && dir>=0; ++i) {
        int child = -1;
        if (!fstat(dir, &st) && st.st_uid == getuid() &&
            (!mkdirat(dir, parts[i], 0700) || errno == EEXIST))
            child = openat(dir, parts[i], flags);
        close(dir);
        dir = child;
    }
    if (dir >= 0 && (fstat(dir,&st) || st.st_uid != getuid() ||
                    ((st.st_mode & 07777) != 0700 && fchmod(dir, 0700)))) {
        close(dir);
        return -1;
    }
    return dir;
}

mp_shm_writer_t *mp_shm_open_writer(void) {
    pthread_once(&once, load_boot);
    if (!local_boot[0]) return NULL;
    int dir = cache_dir();
    if (dir < 0) return NULL;
    /* Lifetime lock. Only initialize a new empty file. Never shrink an
     * inode that a running reader could have mapped. */
    int fd = openat(dir, "telemetry.shm", O_RDWR | O_CREAT | O_CLOEXEC |
                    O_NOFOLLOW_ANY | O_NONBLOCK | O_EXLOCK, 0600);
    close(dir);
    if (fd < 0) return NULL;
    struct stat st;
    const size_t bytes = sizeof(mp_shm_ring_t);
    if (!valid_file(fd, &st) || (st.st_size != 0 && st.st_size != (off_t)bytes) ||
        (!st.st_size && ftruncate(fd, (off_t)bytes))) {
        close(fd);
        return NULL;
    }
    mp_shm_writer_t *writer = malloc(sizeof(*writer));
    if (!writer) { close(fd); return NULL; }
    mp_shm_ring_t *ring = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (ring == MAP_FAILED) { close(fd); free(writer); return NULL; }
    writer->ring = ring;
    writer->fd = fd;

    /* Every restart, including a boot UUID change, invalidates the old
     * generation. The epoch closes the ABA window across a quick restart. */
    atomic_store_explicit(&ring->init_state, 1, memory_order_seq_cst);
    atomic_fetch_add_explicit(&ring->writer_epoch, 1, memory_order_seq_cst);
    atomic_thread_fence(memory_order_seq_cst);
    atomic_store_explicit(&ring->magic, MP_SHM_MAGIC, memory_order_relaxed);
    atomic_store_explicit(&ring->version, MP_SHM_VER, memory_order_relaxed);
    atomic_store_explicit(&ring->header_size, 4096, memory_order_relaxed);
    atomic_store_explicit(&ring->published_gen, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->writer_pid, getpid(), memory_order_relaxed);
    for (size_t i=0; i<sizeof(local_boot); ++i)
        atomic_store_explicit(&ring->boot_uuid[i], local_boot[i], memory_order_relaxed);
    atomic_store_explicit(&ring->init_state, 2, memory_order_release);
    return writer;
}

const mp_shm_ring_t *mp_shm_writer_view(const mp_shm_writer_t *writer) {
    return writer ? writer->ring : NULL;
}

void mp_shm_close_writer(mp_shm_writer_t *writer) {
    if (!writer) return;
    atomic_store_explicit(&writer->ring->writer_pid, 0, memory_order_release);
    munmap(writer->ring, sizeof(*writer->ring));
    close(writer->fd);
    free(writer);
}

static void write_slot(mp_shm_writer_t *writer, const mp_engine_t *e, const mp_health_t *health,
                       const mp_shm_quotas_t *quotas, bool has_masks) {
    if (!writer || !e || !health) return;
    mp_shm_ring_t *ring = writer->ring;
    uint64_t next_gen = atomic_load_explicit(&ring->published_gen, memory_order_relaxed) + 1;
    if (!next_gen) next_gen = 1;
    mp_shm_slot_t slot;
    memset(&slot, 0, MP_SHM_PAYLOAD_BYTES);
    slot.seq_written = next_gen;
    slot.updated_uptime_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    slot.wall_epoch_ms = clock_gettime_nsec_np(CLOCK_REALTIME) / 1000000ULL;
    slot.cpu_total_pct = e->cpu.total_pct;
    if (e->clusters.valid) {
        slot.cpu_super_pct = e->clusters.has_s_cluster ? e->clusters.s_core_pct : e->clusters.p_core_pct;
        slot.cpu_eff_pct = e->clusters.e_core_count ? e->clusters.e_core_pct : e->clusters.p_core_pct;
    }
    slot.mem_used_bytes = e->mem.used_bytes;
    slot.mem_total_bytes = e->mem.total_bytes;
    slot.memory_pressure = e->mem.pressure;
    slot.swap_used_bytes = e->mem.swap_used_bytes;
    slot.swap_total_bytes = e->mem.swap_total_bytes;
    slot.net_rx_bps = e->net.rx_bps;
    slot.net_tx_bps = e->net.tx_bps;
    slot.health_level = health->level;
    slot.health_warn_mask = health->warn_mask;
    slot.health_crit_mask = health->crit_mask;
    slot.gpu_available = e->hardware.gpu_available;
    slot.gpu_util_pct = e->hardware.gpu_util_pct;
    slot.gpu_alloc_bytes = e->hardware.gpu_alloc_bytes;
    slot.nvme_available = e->hardware.nvme_available;
    slot.nvme_read_bps = e->hardware.nvme_read_bps;
    slot.nvme_write_bps = e->hardware.nvme_write_bps;
    slot.footprint_available = e->hardware.footprint_available;
    slot.top_proc_phys_footprint = e->hardware.top_proc_phys_footprint;
    slot.volume_count = e->volume_count;
    for (unsigned i=0; i<e->volume_count && i<MP_MAX_VOLUMES; ++i) {
        const mp_volume_t *v = &e->volumes[i];
        if (!v->is_system_root) continue;
        if (v->total_bytes > 0) slot.disk_total_bytes = (uint64_t)v->total_bytes;
        if (v->available_bytes > 0) slot.disk_available_bytes = (uint64_t)v->available_bytes;
        break;
    }
    if (quotas) slot.quotas = *quotas;
    slot.cpu_wall_ms = e->cpu.cpu_wall_ms;
    slot.gpu_wall_ms = slot.gpu_available ? e->hardware.gpu_wall_ms : 0;
    slot.pressure_wall_ms = e->mem.pressure_wall_ms;
    slot.sample_epoch = atomic_load_explicit(&ring->writer_epoch, memory_order_relaxed);

    /* Readers take a matching epoch as proof that the masks were evaluated. */
    slot.health_epoch = has_masks ? slot.sample_epoch : 0;
    mp_shm_raw_slot_t *target = &ring->slots[next_gen & 3u];
    uint64_t payload[MP_SHM_PAYLOAD_BYTES / sizeof(uint64_t)];
    memcpy(payload, &slot, sizeof(payload));
    atomic_thread_fence(memory_order_seq_cst);
    for (size_t i=0; i<sizeof(payload)/sizeof(*payload); ++i)
        atomic_store_explicit(&target->words[i], payload[i], memory_order_relaxed);
    atomic_store_explicit(&ring->published_gen, next_gen, memory_order_seq_cst);
}

void mp_shm_write_slot(mp_shm_writer_t *writer, const mp_engine_t *e,
                       mp_health_level_t health, const mp_shm_quotas_t *quotas) {
    /* Original v4 producer API, with no per-issue detail. */
    const mp_health_t summary = { .level = health };
    write_slot(writer, e, &summary, quotas, false);
}

void mp_shm_write_health_slot(mp_shm_writer_t *writer, const mp_engine_t *e,
                              const mp_health_t *health, const mp_shm_quotas_t *quotas) {
    write_slot(writer, e, health, quotas, true);
}

const void *mp_shm_open_ro(const char *path) {
    char normalized[PATH_MAX];
    if (!normalize_darwin_alias(path, normalized)) return NULL;
    int fd = open(normalized, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK);
    if (fd < 0) return NULL;
    struct stat st;
    void *region = MAP_FAILED;
    if (valid_file(fd,&st) && st.st_size == (off_t)sizeof(mp_shm_ring_t))
        region = mmap(NULL, sizeof(mp_shm_ring_t), PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    return region == MAP_FAILED ? NULL : region;
}

void mp_shm_close_ro(const void *base) {
    if (base) munmap((void *)base, sizeof(mp_shm_ring_t));
}

int mp_shm_read_slot(const void *base, mp_shm_slot_t *out, int *stale) {
    const mp_shm_ring_t *ring = base;
    if (stale) *stale = 1;
    if (!ring || !out) return -1;
    pthread_once(&once, load_boot);
    for (unsigned attempt=0; attempt<4; ++attempt) {
        /* Snapshot the epoch before the ready check. Seeing the increment
         * also orders the preceding state=1; otherwise a restart could
         * pair an old ready/gen=1 with a new epoch and reuse slot 1. */
        uint64_t epoch = atomic_load_explicit(&ring->writer_epoch, memory_order_acquire);
        if (atomic_load_explicit(&ring->init_state, memory_order_acquire) != 2 ||
            atomic_load_explicit(&ring->magic, memory_order_relaxed) != MP_SHM_MAGIC ||
            atomic_load_explicit(&ring->version, memory_order_relaxed) != MP_SHM_VER ||
            atomic_load_explicit(&ring->header_size, memory_order_relaxed) != 4096) return -1;
        uint64_t gen = atomic_load_explicit(&ring->published_gen, memory_order_acquire);
        if (!gen) return -1;
        const mp_shm_raw_slot_t *src = &ring->slots[gen & 3u];
        uint64_t words[MP_SHM_PAYLOAD_BYTES / sizeof(uint64_t)];
        for (size_t i=0; i<sizeof(words)/sizeof(*words); ++i)
            words[i] = atomic_load_explicit(&src->words[i], memory_order_relaxed);
        int32_t pid = atomic_load_explicit(&ring->writer_pid, memory_order_acquire);
        bool mismatch = !local_boot[0];
        for (size_t i=0; i<sizeof(local_boot); ++i)
            mismatch |= atomic_load_explicit(&ring->boot_uuid[i], memory_order_relaxed) != local_boot[i];
        atomic_thread_fence(memory_order_seq_cst);
        uint64_t gen2 = atomic_load_explicit(&ring->published_gen, memory_order_seq_cst);
        if (gen2 - gen > 2 || words[0] != gen ||
            atomic_load_explicit(&ring->writer_epoch, memory_order_seq_cst) != epoch ||
            atomic_load_explicit(&ring->init_state, memory_order_seq_cst) != 2) continue;
        memcpy(out, words, sizeof(words));
        /* On downgrade, a v4 writer increments writer_epoch but overwrites only
         * the original 320 bytes. Never pair its values with a previous run's clocks. */
        if (!epoch || out->sample_epoch != epoch) {
            out->cpu_wall_ms = out->gpu_wall_ms = out->pressure_wall_ms = 0;
            out->sample_epoch = 0;
        }
        /* The clock-aware v4 writer stops at byte 352. It can leave a
         * previous process's masks in the same slot after a downgrade. */
        if (!out->sample_epoch || out->health_epoch != epoch) {
            out->health_warn_mask = out->health_crit_mask = 0;
            out->health_epoch = 0;
        }
        if (stale) {
            uint64_t age = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - out->updated_uptime_ns;
            *stale = mismatch || age > MP_SHM_STALE_NS || pid <= 0 || (pid != getpid() && kill(pid, 0) != 0);
        }
        return 0;
    }
    return -2;
}
