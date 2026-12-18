/* Exercise the production core with deterministic kernel events that a live
 * machine cannot safely trigger (PID reuse, mount bursts, unplug/replug). */
#include "mp_core.h"
#include <libproc.h>
#include <mach/mach.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <unistd.h>

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "FAIL core M4 line %d: %s\n", __LINE__, #expr); exit(1); \
} } while (0)

static unsigned fixture, pid_count, pid_base, pid_calls, usage_calls, mount_count;
static uint64_t pid_start, cpu_ticks;

static int list_pids(uint32_t type, uint32_t owner, void *rows, int bytes) {
    if (!fixture) return proc_listpids(type, owner, rows, bytes);
    ++pid_calls;
    REQUIRE((unsigned)bytes >= pid_count * sizeof(pid_t));
    for (unsigned i = 0; i < pid_count; ++i) ((pid_t *)rows)[i] = (pid_t)(pid_base + i);
    return (int)(pid_count * sizeof(pid_t));
}

static int usage_for_pid(int pid, int flavor, rusage_info_t *buf) {
    if (!fixture) return proc_pid_rusage(pid, flavor, buf);
    ++usage_calls;
    REQUIRE(flavor == RUSAGE_INFO_V6);
    struct rusage_info_v6 *p = (struct rusage_info_v6 *)buf;
    *p = (struct rusage_info_v6){
        .ri_user_time = cpu_ticks, .ri_system_time = 10,
        .ri_phys_footprint = (uint64_t)pid * 4096, .ri_resident_size = 7,
        .ri_proc_start_abstime = pid_start
    };
    return 0;
}

static int name_for_pid(int pid, void *buf, uint32_t size) {
    if (!fixture) return proc_name(pid, buf, size);
    return snprintf(buf, size, "start-%llu", pid_start);
}

static int snapshot_mounts(struct statfs *mounts, int bytes, int flags) {
    if (!mount_count) return getfsstat(mounts, bytes, flags);
    REQUIRE(flags == MNT_NOWAIT);
    if (!mounts) return (int)mount_count;
    REQUIRE((size_t)bytes >= mount_count * sizeof(*mounts));
    const char *types[] = { "fskit", "devfs", "autofs" };
    for (unsigned i = 0; i < mount_count - 1; ++i) {
        struct statfs *m = &mounts[i];
        memset(m, 0, sizeof(*m));
        m->f_flags = MNT_LOCAL;
        m->f_bsize = 4096;
        m->f_blocks = 1ul << 20;
        strlcpy(m->f_fstypename, types[i % 3], sizeof(m->f_fstypename));
        snprintf(m->f_mntonname, sizeof(m->f_mntonname), "/Volumes/Virtual-%u", i);
    }
    int rc = statfs("/", &mounts[mount_count - 1]);
    REQUIRE(rc == 0);
    return (int)mount_count;
}

/* Live counters except the paging ones, which a test must not provoke. */
static bool vm_fixture, vm_pages;
static natural_t vm_free;
static unsigned vm_calls;
static uint64_t vm_swapins, vm_swapouts, vm_pageouts;
static kern_return_t vm_stats(host_t host, host_flavor_t flavor, host_info64_t info, mach_msg_type_number_t *count) {
    kern_return_t rc = host_statistics64(host, flavor, info, count);
    if (flavor == HOST_VM_INFO64) ++vm_calls;
    if (vm_fixture && flavor == HOST_VM_INFO64) {
        vm_statistics64_data_t *vm = (vm_statistics64_data_t *)info;
        vm->swapins = vm_swapins;
        vm->swapouts = vm_swapouts;
        vm->pageouts = vm_pageouts;
        if (vm_pages) {
            vm->free_count = vm_free;
            vm->speculative_count = 40;     /* also part of the external pages */
            vm->external_page_count = 300;
            vm->internal_page_count = 500;
            vm->purgeable_count = 50;
            vm->wire_count = 100;
            vm->compressor_page_count = 0;
        }
    }
    return rc;
}

/* A second successful kernel call can return the exact same CPU counters. */
static host_cpu_load_info_data_t *load_fixture;
static kern_return_t cpu_load(host_t host, host_flavor_t flavor, host_info_t info, mach_msg_type_number_t *count) {
    if (!load_fixture) return host_statistics(host, flavor, info, count);
    REQUIRE(flavor == HOST_CPU_LOAD_INFO && *count == HOST_CPU_LOAD_INFO_COUNT);
    memcpy(info, load_fixture, sizeof(*load_fixture));
    return KERN_SUCCESS;
}

/* CPU ticks per core, an unreadable registry and system volumes by name. */
static bool cpu_fixture, registry_gone;
static natural_t fake_cpus;
static unsigned fake_ticks[80][4];
static unsigned maps, unmaps;
static kern_return_t cpu_info(host_t host, processor_flavor_t flavor, natural_t *count,
                              processor_info_array_t *info, mach_msg_type_number_t *words) {
    if (!cpu_fixture) return host_processor_info(host, flavor, count, info, words);
    if (!fake_cpus) return KERN_FAILURE;
    vm_address_t at = 0;
    kern_return_t rc = vm_allocate(mach_task_self(), &at, sizeof(fake_ticks), VM_FLAGS_ANYWHERE);
    REQUIRE(rc == KERN_SUCCESS);
    memcpy((void *)at, fake_ticks, sizeof(fake_ticks));
    ++maps;
    *info = (processor_info_array_t)at;
    *count = fake_cpus;
    *words = fake_cpus * 4;
    return KERN_SUCCESS;
}
static kern_return_t cpu_info_free(vm_map_t task, vm_address_t at, vm_size_t size) {
    if (cpu_fixture) ++unmaps;
    return vm_deallocate(task, at, size);
}
static io_registry_entry_t registry_path(mach_port_t port, const io_string_t path) {
    return registry_gone ? IO_OBJECT_NULL : IORegistryEntryFromPath(port, path);
}

typedef struct { const char *path; bool mounted; int error; uint64_t used; } fake_volume_t;
static fake_volume_t *fake_volumes;
static const fake_volume_t *fake_volume(const char *path) {
    for (fake_volume_t *v = fake_volumes; v->path; ++v) if (!strcmp(v->path, path)) return v;
    return NULL;
}
static int volume_statfs(const char *path, struct statfs *fs) {
    if (!fake_volumes) return statfs(path, fs);
    const fake_volume_t *v = fake_volume(path);
    REQUIRE(v);
    if (v->error) { errno = v->error; return -1; }
    memset(fs, 0, sizeof(*fs));
    strlcpy(fs->f_mntonname, v->mounted ? path : "/System/Volumes/Data", sizeof(fs->f_mntonname));
    return 0;
}
static int volume_attrs(const char *path, void *list, void *buf, size_t size, unsigned int options) {
    if (!fake_volumes) return getattrlist(path, list, buf, size, options);
    const fake_volume_t *v = fake_volume(path);
    REQUIRE(v && v->mounted && size >= 12);
    uint32_t length = 12;
    memcpy(buf, &length, 4);
    memcpy((char *)buf + 4, &v->used, 8);
    return 0;
}

#define host_statistics cpu_load
#define host_statistics64 vm_stats
#define host_processor_info cpu_info
#define vm_deallocate cpu_info_free
#define IORegistryEntryFromPath registry_path
#define statfs(path, buf) volume_statfs(path, buf)
#define getattrlist volume_attrs
#define proc_listpids list_pids
#define proc_pid_rusage usage_for_pid
#define proc_name name_for_pid
#define getfsstat snapshot_mounts
#include "../v2/core/mp_core.c"
#undef host_statistics
#undef host_statistics64
#undef host_processor_info
#undef vm_deallocate
#undef IORegistryEntryFromPath
#undef statfs
#undef getattrlist
#undef proc_listpids
#undef proc_pid_rusage
#undef proc_name
#undef getfsstat

static mp_engine_t engine;

static void test_sample_clocks(mp_engine_t *e) {
    /* Initialization primes CPU counters, but the first pressure reading
     * already has its own timestamp on machines that expose the MIB. */
    REQUIRE(!e->cpu.cpu_wall_ms);
    if (e->mib_pressure_len && e->mem.pressure_wall_ms)
        REQUIRE(e->mem.pressure_wall_ms <= mp_wall_ms());
    host_cpu_load_info_data_t load = {0};
    load_fixture = &load;
    memcpy(load.cpu_ticks, e->prev_cpu_ticks, sizeof(load.cpu_ticks));
    load.cpu_ticks[CPU_STATE_IDLE] += 100;
    e->cpu_last_ns = 0;
    uint64_t start = mp_wall_ms();
    REQUIRE(mp_tick(e, MP_SAMPLE_CPU_MEM) == MP_SAMPLE_CPU_MEM);
    REQUIRE(e->cpu.cpu_wall_ms >= start && e->cpu.cpu_wall_ms <= mp_wall_ms());
    e->cpu.cpu_wall_ms = 123;
    e->cpu_last_ns = 0;
    REQUIRE(mp_sample_cpu(e) && e->cpu.cpu_wall_ms == 123);
    load_fixture = NULL;
    uint64_t cpu = e->cpu.cpu_wall_ms, pressure = e->mem.pressure_wall_ms;
    if (pressure) REQUIRE(pressure >= start && pressure <= mp_wall_ms());
    mp_tick(e, MP_SAMPLE_VOLUMES);
    REQUIRE(e->cpu.cpu_wall_ms == cpu && e->mem.pressure_wall_ms == pressure);
    size_t saved = e->mib_pressure_len;
    e->mib_pressure_len = 0;
    e->mem.pressure_wall_ms = 99;
    REQUIRE(mp_sample_memory(e) && !e->mem.pressure_wall_ms && e->cpu.cpu_wall_ms == cpu);
    e->mib_pressure_len = saved;
    mp_reset_rates(e, MP_SAMPLE_CPU_MEM);
    REQUIRE(!e->cpu.cpu_wall_ms && !e->mem.pressure_wall_ms);
    REQUIRE(mp_tick(e, MP_SAMPLE_CPU_MEM) == MP_SAMPLE_CPU_MEM && !e->cpu.cpu_wall_ms);
    puts("PASS independent CPU and pressure clocks, volume-only refresh, missing MIB and reset");
}

static void test_swap(void) {
    uint64_t gib = 1ull << 30;
    uint64_t totals[] = { 100, 16 * gib, 64 * gib };
    uint64_t limits[] = { 12 * gib, 4 * gib, 12 * gib };
    for (unsigned i = 0; i < 3; ++i) {
        engine.mem.total_bytes = totals[i];
        engine.mem.swap_used_bytes = limits[i] - 1;
        mp_health_level_t level = mp_health_level(&engine);
        REQUIRE(level == MP_HEALTH_GOOD);
        ++engine.mem.swap_used_bytes;
        mp_health_t h;
        mp_compute_health(&engine, &h);
        REQUIRE(h.level == MP_HEALTH_CAUTION && !strcmp(h.title, "Swap 交换偏高"));
    }
    puts("PASS M4 swap thresholds 16GiB=4GiB 64GiB=12GiB legacy=12GiB");
}

static mp_health_t health_of(mp_engine_t *e) {
    mp_health_t h;
    mp_compute_health(e, &h);
    REQUIRE(h.level == mp_health_level(e) && h.title[0] && h.detail[0]);
    return h;
}

static void test_swap_health(mp_engine_t *e) {
    const uint64_t gib = 1ull << 30;
    memset(e, 0, sizeof(*e));
    mp_memory_t *m = &e->mem;
    REQUIRE(mp_swap_warn_bytes(m) == 12 * gib && mp_swap_crit_bytes(m) == 24 * gib);
    m->total_bytes = 8 * gib;
    REQUIRE(mp_swap_warn_bytes(m) == 2 * gib);
    m->total_bytes = 128 * gib;
    REQUIRE(mp_swap_warn_bytes(m) == 12 * gib && mp_swap_crit_bytes(m) == 24 * gib);
    m->total_bytes = 16 * gib;
    REQUIRE(mp_swap_warn_bytes(m) == 16 * gib * 15 / 100 && mp_swap_crit_bytes(m) == 16 * gib * 35 / 100);

    /* 3 GiB on 16 GiB: an idle leftover is not a warning, pressure makes it one. */
    m->headroom_pct = 60;
    m->swap_used_bytes = 3 * gib;
    m->pressure = MP_PRESSURE_NORMAL;
    REQUIRE(health_of(e).level == MP_HEALTH_GOOD);
    m->pressure = MP_PRESSURE_WARNING;
    REQUIRE(health_of(e).level == MP_HEALTH_CAUTION);

    /* Occupancy alone needs low headroom before it is critical. */
    m->pressure = MP_PRESSURE_NORMAL;
    m->swap_used_bytes = 6 * gib;
    m->headroom_pct = 21;
    mp_health_t h = health_of(e);
    REQUIRE(h.level == MP_HEALTH_CAUTION && !strcmp(h.title, "Swap 交换偏高"));
    m->headroom_pct = 20;
    h = health_of(e);
    REQUIRE(h.level == MP_HEALTH_CRITICAL && !strcmp(h.title, "内存换页抖动"));

    /* Active paging counts even with little swap in use. */
    m->headroom_pct = 60;
    m->swap_used_bytes = gib / 2;
    m->swap_thrashing = true;
    m->swapin_pages_per_sec = 300;
    h = health_of(e);
    REQUIRE(h.level == MP_HEALTH_CAUTION && !strcmp(h.title, "Swap 交换偏高") && strstr(h.detail, "300 页/秒"));
    m->pressure = MP_PRESSURE_WARNING;
    h = health_of(e);
    REQUIRE(h.level == MP_HEALTH_CRITICAL && !strcmp(h.title, "内存换页抖动"));
    memset(e, 0, sizeof(*e));
    puts("PASS swap health: idle leftover stays green, pressure/cap/headroom/paging escalate");
}

static void page(mp_engine_t *e, uint64_t *now, uint64_t in_pps, uint64_t out_pps) {
    *now += 2000000000ull;
    mp_update_paging(e, *now, e->prev_swapins + 2 * in_pps, e->prev_swapouts + 2 * out_pps);
    REQUIRE(e->mem.swapin_pages_per_sec == in_pps && e->mem.swapout_pages_per_sec == out_pps);
}

static void test_paging(mp_engine_t *e) {
    memset(e, 0, sizeof(*e));
    mp_memory_t *m = &e->mem;
    uint64_t now = 1000000000ull;
    /* Lifetime counters since boot are a baseline, never a burst. */
    mp_update_paging(e, now, 900000000, 800000000);
    REQUIRE(!m->swap_thrashing && m->swapin_pages_per_sec == 0 && m->swapout_pages_per_sec == 0);
    mp_update_paging(e, now + MP_MIN_RATE_INTERVAL_NS - 1, 999000000, 800000000);
    REQUIRE(e->prev_swapins == 900000000 && m->swapin_pages_per_sec == 0);

    page(e, &now, 64, 64);              /* both limits are exclusive */
    REQUIRE(!m->swap_thrashing && e->thrash_streak == 0);
    page(e, &now, 65, 0);
    REQUIRE(!m->swap_thrashing);        /* one spike is not enough */
    page(e, &now, 0, 0);
    page(e, &now, 65, 0);
    REQUIRE(!m->swap_thrashing);
    page(e, &now, 10, 119);             /* in + out */
    REQUIRE(m->swap_thrashing);
    page(e, &now, 3, 0);
    REQUIRE(!m->swap_thrashing && e->thrash_streak == 0);
    page(e, &now, 256, 0);
    REQUIRE(!m->swap_thrashing);
    page(e, &now, 0, 0);
    page(e, &now, 257, 0);              /* severe: immediate */
    REQUIRE(m->swap_thrashing);
    for (int i = 0; i < 300; ++i) page(e, &now, 300, 0);
    REQUIRE(e->thrash_streak == UINT8_MAX && m->swap_thrashing);

    mp_reset_rates(e, MP_SAMPLE_NETWORK);
    REQUIRE(m->swap_thrashing && e->vm_stat_primed);
    mp_reset_rates(e, MP_SAMPLE_CPU_MEM);
    REQUIRE(!m->swap_thrashing && !e->vm_stat_primed && !e->thrash_streak && m->swapin_pages_per_sec == 0);
    mp_update_paging(e, now += 60000000000ull, e->prev_swapins + 9000000, e->prev_swapouts);
    REQUIRE(!m->swap_thrashing && m->swapin_pages_per_sec == 0);
    mp_update_paging(e, now += 1000000000ull, 5, 5); /* counter went backwards */
    REQUIRE(!m->swap_thrashing && m->swapin_pages_per_sec == 0 && e->prev_swapins == 5);

    /* Through the sampler: one VM call, swap counters and not pageouts. */
    memset(e, 0, sizeof(*e));
    int rc = mp_engine_init(e);
    REQUIRE(rc == 0);
    vm_fixture = true;
    vm_swapins = 1000;
    mp_reset_rates(e, MP_SAMPLE_CPU_MEM);
    unsigned calls = vm_calls;
    uint32_t flags = mp_tick(e, MP_SAMPLE_CPU_MEM);
    REQUIRE(flags == MP_SAMPLE_CPU_MEM && vm_calls == calls + 1 && e->prev_swapins == 1000);
    vm_pageouts += 10000000;
    e->vm_stat_last_ns = e->cpu_last_ns = mp_now_ns() - 1000000000ull;
    mp_tick(e, MP_SAMPLE_CPU_MEM);
    REQUIRE(vm_calls == calls + 2 && !m->swap_thrashing && m->swapin_pages_per_sec == 0);
    vm_swapins += 5000;
    vm_swapouts += 700;
    e->vm_stat_last_ns = e->cpu_last_ns = mp_now_ns() - 1000000000ull;
    mp_tick(e, MP_SAMPLE_CPU_MEM);
    REQUIRE(m->swap_thrashing && m->swapin_pages_per_sec > 4000 && m->swapin_pages_per_sec <= 5000);
    REQUIRE(m->swapout_pages_per_sec > 500 && !m->swap_stale_info);

    /* Freshly booted, empty compressor: nothing may be counted twice. */
    vm_pages = true;
    vm_free = 140;
    e->cpu_last_ns = mp_now_ns() - 1000000000ull;
    mp_tick(e, MP_SAMPLE_CPU_MEM);
    REQUIRE(m->free_bytes == 100 * e->page_size && m->cached_bytes == 350 * e->page_size);
    REQUIRE(m->app_bytes + m->wired_bytes + m->cached_bytes + m->free_bytes == 1000 * e->page_size);
    vm_free = 39;   /* counters are not one atomic snapshot */
    e->cpu_last_ns = mp_now_ns() - 1000000000ull;
    mp_tick(e, MP_SAMPLE_CPU_MEM);
    REQUIRE(m->free_bytes == 0);
    vm_pages = vm_fixture = false;
    mp_engine_destroy(e);
    memset(e, 0, sizeof(*e));
    puts("PASS paging rates: baseline, 200ms debounce, streak, severe, wake reset, pageouts ignored");
}

static void sample(mp_engine_t *e) {
    e->proc_last_ns = mp_now_ns() - 1000000000ull;
    uint32_t flags = mp_tick(e, MP_SAMPLE_PROCS);
    REQUIRE(flags == MP_SAMPLE_PROCS);
}

static void test_pids(mp_engine_t *e) {
    memset(e, 0, sizeof(*e));
    sample(e);
    REQUIRE(e->top_mem_count && e->top_mem[0].mem_bytes && !e->mount_buf && !e->ifmib_buf);
    printf("PASS M4 live rusage v6 scanned=%u top_phys_footprint=%llu\n",
           e->proc_scanned, e->top_mem[0].mem_bytes);
    mp_engine_destroy(e);
    mp_engine_destroy(e);
    memset(e, 0, sizeof(*e));
    fixture = 1;
    pid_base = 20;
    pid_count = 1;
    pid_start = 101;
    cpu_ticks = 10000;
    sample(e);
    cpu_ticks *= 2;
    e->cpu.total_pct = 50;
    e->cpu.core_count = 4;
    sample(e);
    REQUIRE(e->top_cpu[0].cpu_pct > 0 && !strcmp(e->top_mem[0].name, "start-101"));
    REQUIRE(e->self_uid_cpu_pct == e->top_cpu[0].cpu_pct);
    REQUIRE(e->unaccounted_cpu_pct == 200.0f - e->self_uid_cpu_pct);
    e->cpu.total_pct = 0;               /* never negative */
    cpu_ticks *= 2;
    sample(e);
    REQUIRE(e->self_uid_cpu_pct > 0 && e->unaccounted_cpu_pct == 0);
    mp_engine_t *cold = calloc(1, sizeof(*cold));
    REQUIRE(cold);
    cold->cpu.total_pct = 90;
    cold->cpu.core_count = 10;
    (void)mp_tick(cold, MP_SAMPLE_PROCS);
    REQUIRE(cold->self_uid_cpu_pct == 0 && cold->unaccounted_cpu_pct == 0); /* no baseline, no gap */
    mp_engine_destroy(cold);
    free(cold);
    REQUIRE(e->hardware.footprint_available && e->hardware.top_proc_phys_footprint == 20 * 4096);
    mp_proc_t cpu = e->top_cpu[0], mem = e->top_mem[0];
    unsigned calls = pid_calls;
    e->proc_last_ns = mp_now_ns();
    uint32_t flags = mp_tick(e, MP_SAMPLE_PROCS);
    REQUIRE(flags == MP_SAMPLE_PROCS && pid_calls == calls);
    REQUIRE(!memcmp(&cpu, &e->top_cpu[0], sizeof(cpu)) && !memcmp(&mem, &e->top_mem[0], sizeof(mem)));

    /* Reused PID is no longer a winner, so its invalidated name must remain empty. */
    pid_start = 202;
    cpu_ticks *= 3;
    pid_count = 11;
    pid_base = 15;
    sample(e);
    mp_pid_slot_t *slot = mp_pid_find_slot(e->pid_table, 20);
    REQUIRE(slot && !slot->has_name && !slot->name[0] && slot->start_abstime == 202);
    REQUIRE(slot->last_cpu == cpu_ticks + 10 && e->top_cpu[0].cpu_pct == 0);
    pid_count = 1;
    pid_base = 20;
    pid_start = 303;
    cpu_ticks *= 2;
    sample(e);
    REQUIRE(!strcmp(e->top_mem[0].name, "start-303") && e->top_cpu[0].cpu_pct == 0);

    pid_count = MP_PID_TABLE_CAP;
    for (int k = 0; k < 12; ++k) {
        pid_base += k % 2 ? 73 : 4096;
        usage_calls = 0;
        sample(e);
        REQUIRE(usage_calls == 3072 && e->proc_scanned == 3072 && e->pid_active_count == 3072);
        for (int i = 0; i < 3072; ++i) {
            slot = mp_pid_find_slot(e->pid_table, (pid_t)pid_base + i);
            REQUIRE(slot && slot->gen == e->pid_gen);
        }
    }
    /* Exercise the small-generation purge with overlapping and wrapped clusters. */
    pid_count = 1000;
    for (int i = 0; i < 8; ++i) {
        pid_base += 37;
        sample(e);
        REQUIRE(e->pid_active_count == pid_count);
    }
    e->pid_gen = UINT32_MAX;
    sample(e);
    REQUIRE(e->pid_gen == 1 && e->pid_active_count == pid_count);
    fixture = 0;
    mp_engine_destroy(e);
    puts("PASS M4 PID reuse drops name + CPU, burst preserves both lists, 4096 -> 3072, high churn + generation wrap");
}

static void test_network(mp_engine_t *e) {
    /* Kernel ENOMEM on a short buffer must never trigger a hot allocation. */
    struct ifmibdata *buf = e->ifmib_buf;
    REQUIRE(buf && e->ifmib_capacity > 1);
    e->ifmib_capacity = 1;
    uint32_t flags = mp_tick(e, MP_SAMPLE_NICLIST | MP_SAMPLE_NETWORK);
    REQUIRE(flags == 0 && e->ifmib_needs_growth && buf == e->ifmib_buf);
    bool ok = mp_engine_reserve_pending(e);
    REQUIRE(ok && !e->ifmib_needs_growth && e->ifmib_capacity > 1);
    flags = mp_tick(e, MP_SAMPLE_NICLIST | MP_SAMPLE_NETWORK);
    REQUIRE(flags == (MP_SAMPLE_NICLIST | MP_SAMPLE_NETWORK));
    buf = e->ifmib_buf;
    uint64_t now = 10000000000ull, sec = 1000000000ull;
    mp_reset_rates(e, MP_SAMPLE_NETWORK);
    mp_commit_interfaces(e, 0, now, true);
    mp_commit_interfaces(e, 0, now += sec, true);
    uint64_t offline_version = e->net.history_version;
    buf[0] = (struct ifmibdata){.ifmd_name = "en1", .ifmd_flags = IFF_UP | IFF_RUNNING};
    buf[0].ifmd_data.ifi_ibytes = 2000000;
    buf[1] = (struct ifmibdata){.ifmd_name = "en8", .ifmd_flags = IFF_UP};
    buf[2] = (struct ifmibdata){.ifmd_name = "utun8", .ifmd_flags = IFF_UP | IFF_RUNNING};
    mp_commit_interfaces(e, 3, now += sec, true);
    REQUIRE(e->nic_count == 1 && e->net.history_version == offline_version);
    buf[2] = buf[0];
    buf[2].ifmd_data.ifi_ibytes += 32768;
    buf[2].ifmd_data.ifi_obytes += 512;
    buf[0] = buf[1];
    mp_commit_interfaces(e, 3, now += sec, true);
    REQUIRE(e->net.history_version == offline_version + 1);
    REQUIRE(e->net.rx_bps == 32768 && e->net.tx_bps == 512);
    printf("PASS M4 IFALLDATA capacity=%zu deferred growth, reordered NICs, first reconnect baseline only\n",
           e->ifmib_capacity);
}

static void test_volumes(mp_engine_t *e) {
    uint32_t external = 0, classified = 0;
    for (uint32_t i = 0; i < e->volume_count; ++i) {
        const mp_volume_t *v = &e->volumes[i];
        bool current;
        if (mp_media_is_internal(v->bsd_name, &current)) {
            REQUIRE(current == v->is_internal);
            ++classified;
            if (!current) ++external;
        }
    }
    printf("PASS M4 IOMedia classified=%u external=%u live_mount_capacity=%zu\n",
           classified, external, e->mount_capacity);
    bool changed = mp_set_volume_internal(e, "/", "disk9999s88", false);
    REQUIRE(!changed);
    struct statfs *mounts = e->mount_buf;
    mount_count = (unsigned)e->mount_capacity + 100;
    uint32_t flags = mp_tick(e, MP_SAMPLE_MOUNTLIST);
    REQUIRE(flags == 0 && e->mount_needs_growth && e->mount_buf == mounts);
    bool ok = mp_engine_reserve_pending(e);
    REQUIRE(ok && !e->mount_needs_growth && e->mount_capacity >= mount_count);
    e->volume_count = 0;
    flags = mp_tick(e, MP_SAMPLE_VOLUMES);
    REQUIRE(flags == (MP_SAMPLE_MOUNTLIST | MP_SAMPLE_VOLUMES));
    REQUIRE(e->volume_count == 1 && e->volumes[0].is_system_root);
    printf("PASS M4 mounts=%u deferred growth, fskit/devfs/autofs excluded, empty list rescanned\n", mount_count);
    mount_count = 0;
}

static uint32_t resolve(const char *letters, const mp_perflevel_t *levels, uint32_t n, uint8_t *kinds, mp_clusters_t *c) {
    char raw[MP_MAX_CPUS] = {0};
    uint32_t ncpu = (uint32_t)strlen(letters);
    for (uint32_t i = 0; i < ncpu; ++i) raw[i] = letters[i] == '?' ? 0 : letters[i];
    return mp_resolve_clusters(raw, ncpu, levels, n, kinds, c);
}

static void test_topology(void) {
    uint8_t k[MP_MAX_CPUS];
    mp_clusters_t c;
    /* M5 Pro as shipped: the registry's "P" are the Super cores. */
    const mp_perflevel_t m5pro[] = { { "Super", 5 }, { "Performance", 10 } };
    uint32_t n = resolve("MMMMMMMMMMPPPPP", m5pro, 2, k, &c);
    REQUIRE(n == 2 && c.p_core_count == 10 && c.s_core_count == 5 && !c.e_core_count && c.has_s_cluster);
    REQUIRE(k[0] == MP_CORE_P && k[14] == MP_CORE_S && k[15] == MP_CORE_UNKNOWN);
    /* Same letters without the sysctls reach the same answer. */
    n = resolve("MMMMMMMMMMPPPPP", NULL, 0, k, &c);
    REQUIRE(n == 2 && c.p_core_count == 10 && c.s_core_count == 5);
    /* Classic two-cluster chips stay two clusters. */
    const mp_perflevel_t m4[] = { { "Performance", 4 }, { "Efficiency", 6 } };
    n = resolve("EEEEEEPPPP", m4, 2, k, &c);
    REQUIRE(n == 2 && c.e_core_count == 6 && c.p_core_count == 4 && !c.s_core_count && !c.has_s_cluster);
    /* Three clusters, spelled literally or with M in the middle. */
    const mp_perflevel_t m6[] = { { "Super", 2 }, { "Performance", 4 }, { "Efficiency", 3 } };
    n = resolve("EEEPPPPSS", m6, 3, k, &c);
    REQUIRE(n == 3 && c.e_core_count == 3 && c.p_core_count == 4 && c.s_core_count == 2 && c.has_s_cluster);
    n = resolve("EEEMMMMPP", m6, 3, k, &c);
    REQUIRE(n == 3 && c.e_core_count == 3 && c.p_core_count == 4 && c.s_core_count == 2);
    REQUIRE(k[3] == MP_CORE_P && k[7] == MP_CORE_S);
    n = resolve("EEEPPPPSS", NULL, 0, k, &c);
    REQUIRE(n == 3 && c.p_core_count == 4 && c.s_core_count == 2);
    /* Counts that disagree, or a name nobody knows, must not relabel cores. */
    const mp_perflevel_t off[] = { { "Super", 5 }, { "Performance", 4 } };
    n = resolve("EEEEEEPPP", off, 2, k, &c);
    REQUIRE(n == 2 && c.e_core_count == 6 && c.p_core_count == 3 && !c.has_s_cluster);
    const mp_perflevel_t odd[] = { { "Turbo", 3 }, { "Efficiency", 6 } };
    n = resolve("EEEEEEPPP", odd, 2, k, &c);
    REQUIRE(n == 2 && c.e_core_count == 6 && c.p_core_count == 3);
    /* One kind, unreadable entries, nothing at all. */
    n = resolve("PPPP", NULL, 0, k, &c);
    REQUIRE(n == 1 && c.p_core_count == 4);
    n = resolve("E?ZP", NULL, 0, k, &c);
    REQUIRE(n == 2 && c.e_core_count == 1 && c.p_core_count == 1 && k[1] == MP_CORE_UNKNOWN && k[2] == MP_CORE_UNKNOWN);
    n = resolve("", NULL, 0, k, &c);
    REQUIRE(n == 0 && !c.cluster_count && !c.valid);
    /* More CPUs than the table holds. */
    char big[MP_MAX_CPUS];
    memset(big, 'P', sizeof big);
    n = mp_resolve_clusters(big, 200, NULL, 0, k, &c);
    REQUIRE(n == 1 && c.p_core_count == MP_MAX_CPUS);
    puts("PASS topology M5 Pro names, three clusters, literal and shifted letters, degraded input");
}

static void test_cluster_math(void) {
    uint8_t k[MP_MAX_CPUS] = { MP_CORE_E, MP_CORE_E, MP_CORE_P, MP_CORE_S, MP_CORE_UNKNOWN, 9 };
    uint32_t a[6][4] = {{0}}, b[6][4] = {{0}};
    mp_clusters_t c = { .e_core_pct = 7, .cluster_count = 3 };
    bool ok = mp_cluster_usage(k, 6, a, b, &c);
    REQUIRE(!ok && !c.valid && c.e_core_pct == 7);      /* no time passed */
    /* user, system, idle, nice */
    a[0][0] = UINT32_MAX - 9;                           /* wraps during the interval */
    b[0][0] = 10; b[0][2] = 80;                         /* 20 busy of 100 */
    b[1][1] = 20; b[1][3] = 20; b[1][2] = 60;           /* 40 busy of 100 */
    b[2][0] = 100;                                      /* flat out */
    b[4][0] = b[5][0] = 1000;                           /* unknown kinds never count */
    ok = mp_cluster_usage(k, 6, a, b, &c);
    REQUIRE(ok && c.valid && c.e_core_pct == 30 && c.p_core_pct == 100);
    REQUIRE(c.s_core_pct == 0);                         /* powered down for the whole interval */
    b[3][0] = 1; b[3][2] = 2;
    ok = mp_cluster_usage(k, 4, a, b, &c);
    REQUIRE(ok && c.s_core_pct > 33.32f && c.s_core_pct < 33.34f && c.cluster_count == 3);
    puts("PASS cluster deltas E/P/S, counter wrap, parked cluster, unknown cores");
}

static void test_cluster_sampling(mp_engine_t *e) {
    cpu_fixture = true;
    memset(&e->clusters, 0, sizeof e->clusters);
    memset(e->core_cluster, 0, sizeof e->core_cluster);
    bool ok = mp_sample_clusters(e);
    REQUIRE(!ok && !maps);                              /* unknown topology never asks the kernel */
    const char raw[MP_MAX_CPUS] = "EEPS";
    uint32_t n = mp_resolve_clusters(raw, 4, NULL, 0, e->core_cluster, &e->clusters);
    REQUIRE(n == 3);
    e->cluster_primed = false;
    fake_cpus = 0;
    ok = mp_sample_clusters(e);
    REQUIRE(!ok && !e->clusters.valid);
    fake_cpus = 80;                                     /* beyond the table: clamped, not overrun */
    ok = mp_sample_clusters(e);
    REQUIRE(ok && e->cluster_primed && !e->clusters.valid);
    for (int i = 0; i < 80; ++i) { fake_ticks[i][0] = 25; fake_ticks[i][2] = 75; }
    fake_ticks[3][0] = 90; fake_ticks[3][2] = 10;
    ok = mp_sample_clusters(e);
    REQUIRE(ok && !e->clusters.valid && maps == 1);     /* too soon, no second probe */
    e->cluster_last_ns -= MP_MIN_RATE_INTERVAL_NS;
    ok = mp_sample_clusters(e);
    REQUIRE(ok && e->clusters.valid && e->clusters.e_core_pct == 25 && e->clusters.p_core_pct == 25 && e->clusters.s_core_pct == 90);
    /* An unchanged table keeps both the numbers and the older baseline. */
    uint64_t baseline = e->cluster_last_ns -= MP_MIN_RATE_INTERVAL_NS;
    ok = mp_sample_clusters(e);
    REQUIRE(ok && e->cluster_last_ns == baseline && e->clusters.s_core_pct == 90);
    mp_reset_rates(e, MP_SAMPLE_CPU_MEM);
    REQUIRE(!e->cluster_primed);
    REQUIRE(maps == 3 && unmaps == maps);               /* every kernel mapping handed back */
    unsigned before = maps;
    mp_tick(e, MP_SAMPLE_FULL | MP_SAMPLE_PROCS | MP_SAMPLE_APFS_SYS);
    REQUIRE(maps == before);                            /* the tick never takes this path */
    cpu_fixture = false;

    registry_gone = true;
    static mp_engine_t dark;
    int rc = mp_engine_init(&dark);
    REQUIRE(rc == 0 && !dark.clusters.cluster_count && !dark.clusters.valid);
    ok = mp_sample_clusters(&dark);
    REQUIRE(!ok);
    mp_engine_destroy(&dark);
    registry_gone = false;
    puts("PASS cluster sampling cold only, clamp, baseline, balanced mappings, missing registry");
}

static void test_apfs(mp_engine_t *e) {
    enum { PREBOOT, UPDATE, VM };
    fake_volume_t v[] = {
        { "/System/Volumes/Preboot", true, 0, MP_PREBOOT_WARN_BYTES },
        { "/System/Volumes/Update", true, 0, 56967168 },
        { "/System/Volumes/VM", true, 0, 24576 },
        { NULL, false, 0, 0 }
    };
    fake_volumes = v;
    uint32_t got = mp_tick(e, MP_SAMPLE_APFS_SYS);
    REQUIRE(got == MP_SAMPLE_APFS_SYS && e->apfs.valid && !e->apfs.partial);
    REQUIRE(e->apfs.preboot_bytes == MP_PREBOOT_WARN_BYTES && e->apfs.update_bytes == 56967168 && e->apfs.vm_bytes == 24576);
    mp_health_t h = health_of(e);
    REQUIRE(h.warn_mask & MP_ISSUE_PREBOOT);
    /* Normal Cryptexes baseline (10.7 GB Preboot + 57 MB Update) does not warn. */
    v[PREBOOT].used = 10714341376ull;
    v[UPDATE].used = 56967168ull;
    got = mp_tick(e, MP_SAMPLE_APFS_SYS);
    REQUIRE(got == MP_SAMPLE_APFS_SYS && e->apfs.valid && !e->apfs.partial);
    h = health_of(e);
    REQUIRE(!((h.warn_mask | h.crit_mask) & MP_ISSUE_PREBOOT));
    /* Staged OTA payload in Update (>= 512 MiB) triggers Preboot warning. */
    v[UPDATE].used = MP_UPDATE_WARN_BYTES;
    got = mp_tick(e, MP_SAMPLE_APFS_SYS);
    REQUIRE(got == MP_SAMPLE_APFS_SYS);
    h = health_of(e);
    REQUIRE(h.warn_mask & MP_ISSUE_PREBOOT);
    v[PREBOOT].used = MP_PREBOOT_WARN_BYTES;
    v[UPDATE].used = 56967168;
    /* A folder without its own mount would report the Data volume. */
    v[UPDATE].mounted = false;
    v[VM].error = EPERM;
    got = mp_tick(e, MP_SAMPLE_APFS_SYS);
    REQUIRE(got == MP_SAMPLE_APFS_SYS && e->apfs.valid && e->apfs.partial && !e->apfs.update_bytes && !e->apfs.vm_bytes);
    /* Losing Preboot clears the number and with it the warning. */
    v[PREBOOT].error = ENOENT;
    got = mp_tick(e, MP_SAMPLE_APFS_SYS);
    REQUIRE(!got && !e->apfs.valid && e->apfs.partial && !e->apfs.preboot_bytes);
    h = health_of(e);
    REQUIRE(!((h.warn_mask | h.crit_mask) & MP_ISSUE_PREBOOT));
    /* The steady masks leave these fields alone. */
    fake_volumes = NULL;
    e->apfs.vm_bytes = 99;
    mp_tick(e, MP_SAMPLE_FULL | MP_SAMPLE_PROCS);
    REQUIRE(e->apfs.vm_bytes == 99);
    puts("PASS APFS system volumes complete, partial, unmounted folder, missing Preboot");
}

int main(void) {
    test_topology();
    test_cluster_math();
    mp_engine_destroy(&engine);
    mp_engine_destroy(&engine);
    test_swap();
    test_swap_health(&engine);
    test_paging(&engine);
    test_pids(&engine);
    int rc = mp_engine_init(&engine);
    REQUIRE(rc == 0);
    test_sample_clocks(&engine);
    test_volumes(&engine);
    test_network(&engine);
    test_cluster_sampling(&engine);
    test_apfs(&engine);
    mp_engine_destroy(&engine);
    mp_engine_destroy(&engine);
    REQUIRE(!engine.ifmib_buf && !engine.nics && !engine.mount_buf && !engine.host_port);
    puts("PASS M4 idempotent destruction of zeroed, process-only and fully initialized engines");
    return 0;
}
