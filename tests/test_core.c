#include "mp_core.h"
#include <assert.h>
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <time.h>

static mp_engine_t engine;
static void wait_for_sample_interval(void);

/* Every subset of issues, including Preboot, against an independent oracle. */
static void test_issue_masks(mp_engine_t *e) {
    memset(e, 0, sizeof *e);
    e->volume_count = 1;
    e->volumes[0].is_system_root = true;
    strcpy(e->volumes[0].name, "Macintosh HD");
    e->volumes[0].available_bytes = 8200000000;
    e->mem.total_bytes = 64ull << 30;
    const uint32_t dims[] = { MP_ISSUE_DISK, MP_ISSUE_RAM, MP_ISSUE_SWAP, MP_ISSUE_CPU, MP_ISSUE_TEMP, MP_ISSUE_PREBOOT };
    uint32_t seen = 0;
    for (int d = 0; d < 6; d++) {
        assert(dims[d] && !(dims[d] & (dims[d] - 1)) && !(seen & dims[d]));
        seen |= dims[d];
    }
    assert(seen == MP_ISSUE_ALL);

    int cases = 0;
    /* base 3 digits: 0 fine, 1 warning, 2 critical. Preboot has no critical. */
    for (int code = 0; code < 3 * 3 * 3 * 3 * 3 * 2; code++) {
        int lv[6], c = code;
        for (int d = 0; d < 6; d++) { lv[d] = c % 3; c /= 3; }
        e->volumes[0].status = (mp_health_level_t)lv[0];
        e->mem.pressure = lv[1] == 2 ? MP_PRESSURE_CRITICAL : MP_PRESSURE_NORMAL;
        e->mem.used_bytes = (lv[1] == 1 ? 60ull : 20ull) << 30;
        e->mem.headroom_pct = lv[2] == 2 ? 10 : 60;
        e->mem.swap_used_bytes = lv[2] ? mp_swap_crit_bytes(&e->mem) + (64ull << 30) : 0;
        e->cpu.total_pct = lv[3] == 2 ? 95 : lv[3] ? 75 : 10;
        e->thermal = lv[4] == 2 ? MP_THERMAL_CRITICAL : lv[4] ? MP_THERMAL_SERIOUS : MP_THERMAL_FAIR;
        e->apfs.valid = true;
        e->apfs.update_bytes = 0;
        e->apfs.preboot_bytes = MP_PREBOOT_WARN_BYTES - (lv[5] ? 0 : 1);

        uint32_t crit = 0, warn = 0, first_crit = 0, first_warn = 0, n = 0;
        for (int d = 0; d < 6; d++) {
            if (lv[d] == 2) { crit |= dims[d]; if (!first_crit) first_crit = dims[d]; n++; }
            if (lv[d] == 1) { warn |= dims[d]; if (!first_warn) first_warn = dims[d]; n++; }
        }
        mp_health_t h;
        mp_compute_health(e, &h);
        assert(h.crit_mask == crit && h.warn_mask == warn && !(h.crit_mask & h.warn_mask));
        assert(h.issue_count == n && h.primary == (first_crit ? first_crit : first_warn));
        assert(h.level == (crit ? MP_HEALTH_CRITICAL : warn ? MP_HEALTH_CAUTION : MP_HEALTH_GOOD));

        char title[96], plus[24], list[1024];
        mp_fmt_health_title(&h, title, sizeof title);
        snprintf(plus, sizeof plus, " +%u 项", n - 1);
        assert(strncmp(title, h.title, strlen(h.title)) == 0);
        assert(strcmp(title + strlen(h.title), n > 1 ? plus : "") == 0);
        int length = mp_fmt_health_issues(e, &h, list, sizeof list);
        assert(length == (int)strlen(list) && (n == 0) == (length == 0));
        uint32_t lines = length > 0;
        for (const char *q = list; *q; q++) lines += *q == '\n';
        assert(lines == n);
        if (n) assert(strstr(list, h.title) && strstr(list, h.title) < list + 16);
        cases++;
    }

    /* Pages moving now outrank a full memory among warnings, never a full disk. */
    e->volumes[0].status = MP_HEALTH_GOOD;
    e->mem.pressure = MP_PRESSURE_NORMAL;
    e->mem.used_bytes = 60ull << 30;
    e->mem.swap_used_bytes = 0;
    e->mem.swap_thrashing = true;
    e->cpu.total_pct = 0;
    e->thermal = MP_THERMAL_NOMINAL;
    mp_health_t h;
    mp_compute_health(e, &h);
    assert(h.primary == MP_ISSUE_SWAP && h.warn_mask == (MP_ISSUE_RAM | MP_ISSUE_SWAP | MP_ISSUE_PREBOOT) && h.issue_count == 3);
    e->volumes[0].status = MP_HEALTH_CAUTION;
    mp_compute_health(e, &h);
    assert(h.primary == MP_ISSUE_DISK && h.issue_count == 4);

    /* An unread volume says nothing, whatever the stale number is. */
    memset(&e->mem, 0, sizeof e->mem);
    e->volumes[0].status = MP_HEALTH_GOOD;
    e->apfs.preboot_bytes = 18000000000;
    e->apfs.update_bytes = 0;
    mp_compute_health(e, &h);
    assert(h.level == MP_HEALTH_CAUTION && h.warn_mask == MP_ISSUE_PREBOOT && h.issue_count == 1);
    assert(strstr(h.detail, "Preboot 占 18.0 GB（疑似待装系统更新）"));
    /* Clean Cryptexes baseline (10.7 GB Preboot + 57 MB Update) stays healthy. */
    e->apfs.preboot_bytes = 10714341376ull;
    e->apfs.update_bytes = 56967168ull;
    mp_compute_health(e, &h);
    assert(h.level == MP_HEALTH_GOOD && !h.issue_count && !h.primary);
    /* Staged Update >= 512 MiB paired with Preboot >= 5 GiB surfaces both volumes. */
    e->apfs.update_bytes = 1300000000ull;
    mp_compute_health(e, &h);
    assert(h.level == MP_HEALTH_CAUTION && h.warn_mask == MP_ISSUE_PREBOOT && h.issue_count == 1);
    assert(strstr(h.detail, "Preboot 占 10.7 GB · Update 占 1.3 GB（疑似待装系统更新）"));
    e->apfs.update_bytes = 0;
    e->apfs.valid = false;
    mp_compute_health(e, &h);
    assert(h.level == MP_HEALTH_GOOD && !h.issue_count && !h.primary);

    /* Truncation keeps whole characters and reports the needed length. */
    e->apfs.valid = true;
    e->volumes[0].status = MP_HEALTH_CRITICAL;
    mp_compute_health(e, &h);
    char full[512], tiny[20];
    int need = mp_fmt_health_issues(e, &h, full, sizeof full);
    assert(mp_fmt_health_issues(e, &h, tiny, sizeof tiny) == need && strlen(tiny) < sizeof tiny);
    assert(strncmp(full, tiny, strlen(tiny)) == 0);
    assert(mp_fmt_health_issues(e, &h, NULL, 0) == need);
    mp_compute_health(NULL, &h);
    assert(!h.title[0] && !h.issue_count && mp_fmt_health_issues(NULL, &h, full, sizeof full) == 0 && !full[0]);
    printf("PASS %d issue mask combinations, priority, title suffix, issue list\n", cases);
}

/* The real machine: bounded values, and nothing invented where the registry is silent. */
static void test_live_cold_paths(mp_engine_t *e) {
    int rc = mp_engine_init(e);
    assert(rc == 0);
    mp_clusters_t *c = &e->clusters;
    assert(c->e_core_count + c->p_core_count + c->s_core_count <= e->cpu.core_count);
    assert(c->has_s_cluster == (c->s_core_count > 0) && c->cluster_count <= 3);
    bool ready = false;
    for (int i = 0; i < 10 && c->cluster_count && !ready; i++) {
        wait_for_sample_interval();
        bool sampled = mp_sample_clusters(e);
        assert(sampled);
        ready = c->valid;
    }
    assert(ready == (c->cluster_count > 0));
    assert(c->e_core_pct >= 0 && c->e_core_pct <= 100 && c->p_core_pct >= 0 && c->p_core_pct <= 100);
    assert(c->s_core_pct >= 0 && c->s_core_pct <= 100);
    uint32_t got = mp_tick(e, MP_SAMPLE_APFS_SYS);
    assert((got == MP_SAMPLE_APFS_SYS) == e->apfs.valid);
    assert(e->apfs.valid == (e->apfs.preboot_bytes > 0));
    printf("PASS live clusters E%u P%u S%u, Preboot %llu bytes\n",
           c->e_core_count, c->p_core_count, c->s_core_count, e->apfs.preboot_bytes);
    mp_engine_destroy(e);
    bool sampled = mp_sample_clusters(e);
    assert(!sampled);
}

static void wait_for_sample_interval(void) {
    struct timespec remaining = {0, MP_MIN_RATE_INTERVAL_NS + 15000000};
    int rc;
    do {
        rc = nanosleep(&remaining, &remaining);
    } while (rc != 0 && errno == EINTR);
    assert(rc == 0);
}

static void test_virtual_mounts(void) {
    struct statfs m;
    memset(&m, 0, sizeof(m));
    assert(!mp_virtual_mount(NULL));
    const char *virtual_types[] = {"fskit", "FSKit_exfat", "fskit_ntfs", "devicefs", "DeviceFS", "autofs", "devfs"};
    for (size_t i = 0; i < sizeof(virtual_types) / sizeof(*virtual_types); ++i) {
        memset(&m, 0, sizeof(m));
        strlcpy(m.f_fstypename, virtual_types[i], sizeof(m.f_fstypename));
        assert(mp_virtual_mount(&m));
    }
    const char *real_types[] = {"apfs", "hfs", "exfat", "msdos"};
    for (size_t i = 0; i < sizeof(real_types) / sizeof(*real_types); ++i) {
        memset(&m, 0, sizeof(m));
        strlcpy(m.f_fstypename, real_types[i], sizeof(m.f_fstypename));
        assert(!mp_virtual_mount(&m));
    }
#ifdef MNT_EXT_FSKIT
    memset(&m, 0, sizeof(m));
    strlcpy(m.f_fstypename, "customfs", sizeof(m.f_fstypename));
    m.f_flags_ext = MNT_EXT_FSKIT;
    assert(mp_virtual_mount(&m));
#endif
    puts("PASS mp_virtual_mount MNT_EXT_FSKIT, fskit*, DeviceFS, autofs, devfs");
}

int main(void) {
    mp_engine_t *e = &engine;
    uint32_t sampled = mp_tick(e, MP_SAMPLE_PROCS);
    assert(sampled == MP_SAMPLE_PROCS);
    assert(e->host_port == MACH_PORT_NULL && e->timebase.denom);
    assert(e->top_mem_count && e->volume_count == 0 && e->nic_count == 0);
    mp_engine_destroy(e);
    int initialized = mp_engine_init(e);
    assert(initialized == 0);
    uint64_t cpu = e->cpu.history_version, net = e->net.history_version;
    for (int i = 0; i < 30; i++) mp_tick(e, MP_SAMPLE_STEADY);
    assert(cpu == e->cpu.history_version && net == e->net.history_version);
    /* macOS can return the same HOST_CPU_LOAD_INFO for consecutive eligible
     * samples. With zero delta the engine must not append a synthetic point.
     * Keep the network assertion tied to the first eligible tick. */
    uint32_t baseline[CPU_STATE_MAX];
    memcpy(baseline, e->prev_cpu_ticks, sizeof baseline);
    wait_for_sample_interval();
    sampled = mp_tick(e, MP_SAMPLE_FULL);
    assert((sampled & MP_SAMPLE_FULL) == MP_SAMPLE_FULL);
    assert(net + 1 == e->net.history_version);
    int unchanged = memcmp(baseline, e->prev_cpu_ticks, sizeof baseline) == 0;
    for (int attempt = 0; unchanged && attempt < 10; ++attempt) {
        assert(cpu == e->cpu.history_version);
        wait_for_sample_interval();
        sampled = mp_tick(e, MP_SAMPLE_CPU_MEM);
        assert(sampled == MP_SAMPLE_CPU_MEM);
        unchanged = memcmp(baseline, e->prev_cpu_ticks, sizeof baseline) == 0;
    }
    assert(!unchanged);
    assert(cpu + 1 == e->cpu.history_version && net + 1 == e->net.history_version);
    mp_reset_rates(e, MP_SAMPLE_NETWORK);
    assert(!e->net_primed && e->cpu_primed && e->net.rx_bps == 0);
    mp_tick(e, MP_SAMPLE_NETWORK);
    assert(e->net_primed && e->net.history_version == net + 1);
    assert(e->vm_stat_primed && isfinite(e->mem.swapin_pages_per_sec) && e->mem.swapin_pages_per_sec >= 0);
    assert(isfinite(e->mem.swapout_pages_per_sec) && e->mem.swapout_pages_per_sec >= 0);
    mp_reset_rates(e, MP_SAMPLE_CPU_MEM);
    assert(!e->vm_stat_primed && !e->cpu_primed && !e->mem.swap_thrashing);
    mp_engine_destroy(e);
    mp_engine_destroy(e);

    memset(e, 0, sizeof *e);
    e->volume_count = 1;
    e->volumes[0].is_system_root = true;
    e->mem.total_bytes = 100;
    int combinations = 0;
    const int pressure[] = {1, 2, 4};
    const float loads[] = {0, 69.9f, 70, 87.9f, 88, 100};
    for (int disk = 0; disk < 3; disk++)
    for (int temp = 0; temp <= 3; temp++)
    for (int p = 0; p < 3; p++)
    for (int used = 84; used <= 85; used++)
    for (int swap = 11; swap <= 12; swap++)
    for (int i = 0; i < 6; i++) {
        e->volumes[0].status = (mp_health_level_t)disk;
        e->thermal = (mp_thermal_t)temp;
        e->mem.pressure = (mp_pressure_t)pressure[p];
        e->mem.used_bytes = used;
        e->mem.swap_used_bytes = (uint64_t)swap << 30;
        e->cpu.total_pct = loads[i];
        mp_health_t h;
        mp_compute_health(e, &h);
        const char *title = disk == 2 ? "主盘空间不足" :
            p == 2 ? "内存非常紧张" : loads[i] >= 88 ? "CPU 满载运行" : temp == 3 ? "设备温度过高" :
            disk == 1 ? "主盘空间偏紧" : (p == 1 || used == 85) ? "内存占用偏高" :
            swap == 12 ? "Swap 交换偏高" : loads[i] >= 70 ? "CPU 负载较高" : temp == 2 ? "设备温度偏高" : "运行流畅";
        int titleDifference = strcmp(h.title, title);
        assert(titleDifference == 0 && h.detail[0]);
        mp_health_level_t level = mp_health_level(e);
        assert(level == h.level);
        combinations++;
    }
    char buf[64];
    int len = mp_fmt_uptime(90000, buf, sizeof buf);
    int needed = mp_fmt_uptime(90000, NULL, 0);
    assert(len == needed);
    int truncated = mp_fmt_uptime(90000, buf, 4);
    int difference = strcmp(buf, "1");
    assert(len == truncated && !difference);
    mp_fmt_speed(INFINITY, buf, sizeof buf);
    difference = strcmp(buf, "0 B/s");
    assert(!difference);
    mp_fmt_speed(-0.0, buf, sizeof buf);
    difference = strcmp(buf, "0 B/s");
    assert(!difference);

    /* v3.3: verify volumes_version, burst CPU_MEM coalescing, and repeated MP_SAMPLE_PROCS */
    initialized = mp_engine_init(e);
    assert(initialized == 0);
    uint64_t vv = e->volumes_version;
    assert(vv >= 1);
    mp_tick(e, MP_SAMPLE_STEADY); /* < 200ms burst: CPU_MEM & NET coalesced */
    assert(e->volumes_version == vv);
    if (e->volume_count > 0) {
        int64_t oldp = e->volumes[0].purgeable_bytes;
        bool changed = mp_set_volume_purgeable(e, e->volumes[0].path, oldp + 4096);
        assert(changed);
        assert(e->volumes_version == vv + 1);
    }
    mp_engine_destroy(e);

    mp_engine_t proc;
    memset(&proc, 0, sizeof proc);
    sampled = mp_tick(&proc, MP_SAMPLE_PROCS);
    assert(sampled == MP_SAMPLE_PROCS);
    assert(proc.pid_active_count > 0 && proc.top_mem_count > 0);
    sampled = mp_tick(&proc, MP_SAMPLE_PROCS);
    assert(sampled == MP_SAMPLE_PROCS);
    assert(proc.top_mem[0].name[0] != '\0');
    mp_engine_destroy(&proc);

    test_issue_masks(e);
    test_virtual_mounts();
    test_live_cold_paths(e);

    printf("PASS %d health combinations, formatter, process-only engine, sampling cadence, reset\n", combinations);
}
