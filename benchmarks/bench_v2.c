/*
 * MacPulse v2 — C11 telemetry benchmark, live-value dump, correctness checks
 * and zero-allocation verifier.
 *
 * Build (from repo root):
 *   clang -O3 -std=c11 -Wall -Wextra -Werror v2/core/mp_core.c benchmarks/bench_v2.c -o benchmarks/bench_v2
 */
#include "../v2/core/mp_core.h"

#include <malloc/malloc.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

/* v1 baselines from docs/OPTIMIZATION_LOG.md (benchmarks/bench_v1.swift). */
#define V1_CPU_US        5.55
#define V1_MEM_US        3.34
#define V1_UPTIME_US     0.29
#define V1_NET_US        33.46
#define V1_STEADY_US     57.54
#define V1_FULL_US       16505.56
#define V1_VOLUMES_US    16448.02
#define V1_PROCS_US      107241.64

#define ITERS        1000
#define PROC_ITERS   20
#define WARMUP       50
#define FULL_GATE_US 20.0

static mp_engine_t g_engine;          /* static storage: zero heap for the engine */
static uint64_t g_samples[ITERS];
static mach_timebase_info_data_t g_tb;
static int g_fail = 0;
static void *volatile g_sink;

static double ticks_to_us(uint64_t t) {
    return (double)t * (double)g_tb.numer / (double)g_tb.denom / 1000.0;
}

static void sleep_ms(long ms) {
    struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
    while (nanosleep(&ts, &ts) != 0) { }
}

static void check(bool ok, const char *what) {
    printf("  [%s] %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok) g_fail++;
}

static int cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

typedef struct { double avg, p50, p99, min; } stats_t;

static stats_t bench(uint32_t flags, int iters, int warmup) {
    for (int i = 0; i < warmup; i++) mp_tick(&g_engine, flags);
    uint64_t sum = 0;
    for (int i = 0; i < iters; i++) {
        /* Exercise the actual counter reads even in a tight loop. Separately
         * use bench_core_delta.c for real 210 ms cadence and short bursts. */
        if (flags & MP_SAMPLE_CPU_MEM) g_engine.cpu_last_ns = 0;
        if (flags & MP_SAMPLE_NETWORK) g_engine.net_last_ns = 0;
        if (flags & MP_SAMPLE_PROCS) g_engine.proc_last_ns = 0;
        uint64_t t0 = mach_absolute_time();
        mp_tick(&g_engine, flags);
        uint64_t t1 = mach_absolute_time();
        g_samples[i] = t1 - t0;
        sum += t1 - t0;
    }
    qsort(g_samples, (size_t)iters, sizeof(uint64_t), cmp_u64);
    stats_t s;
    s.avg = ticks_to_us(sum) / iters;
    s.p50 = ticks_to_us(g_samples[iters / 2]);
    s.p99 = ticks_to_us(g_samples[(iters * 99) / 100 >= iters ? iters - 1 : (iters * 99) / 100]);
    s.min = ticks_to_us(g_samples[0]);
    return s;
}

static void print_bench(const char *name, int iters, stats_t s, double v1_us) {
    if (v1_us > 0) {
        printf("  %-30s %5d it  avg %9.3f us  p50 %9.3f  p99 %9.3f  min %8.3f  | v1 %10.2f us -> %9.1fx\n",
               name, iters, s.avg, s.p50, s.p99, s.min, v1_us, v1_us / s.avg);
    } else {
        printf("  %-30s %5d it  avg %9.3f us  p50 %9.3f  p99 %9.3f  min %8.3f\n",
               name, iters, s.avg, s.p50, s.p99, s.min);
    }
}

typedef struct { size_t blocks; size_t bytes; } heap_t;

static heap_t heap_now(void) {
    malloc_statistics_t st;
    memset(&st, 0, sizeof(st));
    malloc_zone_statistics(NULL, &st);
    heap_t h = { st.blocks_in_use, st.size_in_use };
    return h;
}

static long long dblocks(heap_t a, heap_t b) { return (long long)b.blocks - (long long)a.blocks; }
static long long dbytes(heap_t a, heap_t b)  { return (long long)b.bytes - (long long)a.bytes; }

static const char *pressure_str(mp_pressure_t p) {
    switch (p) {
        case MP_PRESSURE_CRITICAL: return "内存紧张 (critical)";
        case MP_PRESSURE_WARNING:  return "压力偏高 (warning)";
        default:                   return "压力正常 (normal)";
    }
}

static const char *level_str(mp_health_level_t l) {
    switch (l) {
        case MP_HEALTH_CRITICAL: return "CRITICAL";
        case MP_HEALTH_CAUTION:  return "CAUTION";
        default:                 return "GOOD";
    }
}

/* ------------------------------------------------------------------------ */

static void print_live(const mp_engine_t *e) {
    char a[64], b[64], c[64], d[64];
    printf("\n== Live telemetry ==\n");
    printf("  Chip            : %s (%u cores)\n", e->cpu.chip_name, e->cpu.core_count);
    printf("  CPU             : total %.1f%%  user %.1f%%  system %.1f%%  idle %.1f%%  (history %u pts, newest %.1f%%)\n",
           e->cpu.total_pct, e->cpu.user_pct, e->cpu.system_pct, e->cpu.idle_pct, e->cpu.hist_count,
           mp_ring_at(e->cpu.history, MP_CPU_HIST_LEN, e->cpu.hist_head, e->cpu.hist_count,
                      (uint8_t)(e->cpu.hist_count ? e->cpu.hist_count - 1 : 0)));
    printf("  Load avg        : %.2f / %.2f / %.2f\n", e->cpu.load_1m, e->cpu.load_5m, e->cpu.load_15m);
    mp_fmt_uptime(e->uptime_sec, a, sizeof(a));
    printf("  Uptime          : %s (%lld s)\n", a, (long long)e->uptime_sec);

    const mp_memory_t *m = &e->mem;
    mp_fmt_mem_total_short(m->total_bytes, a, sizeof(a));
    mp_fmt_mem_gb(m->used_bytes, false, b, sizeof(b));
    printf("  RAM             : %s total, used %s (%.1f%%), headroom %d%%, %s\n",
           a, b, m->used_pct, m->headroom_pct, pressure_str(m->pressure));
    mp_fmt_mem_gb(m->app_bytes, false, a, sizeof(a));
    mp_fmt_mem_gb(m->wired_bytes, false, b, sizeof(b));
    mp_fmt_mem_gb(m->compressed_bytes, false, c, sizeof(c));
    mp_fmt_mem_gb(m->cached_bytes, false, d, sizeof(d));
    printf("  RAM breakdown   : App %s | Wired %s | Compressed %s | Cached %s", a, b, c, d);
    mp_fmt_mem_gb(m->free_bytes, false, a, sizeof(a));
    printf(" | Free %s\n", a);
    mp_fmt_mem_gb(m->swap_used_bytes, false, a, sizeof(a));
    mp_fmt_mem_gb(m->swap_total_bytes, false, b, sizeof(b));
    printf("  Swap            : %s used / %s total\n", a, b);

    printf("  Volumes (%u)     :\n", e->volume_count);
    for (uint32_t i = 0; i < e->volume_count; i++) {
        const mp_volume_t *v = &e->volumes[i];
        mp_fmt_disk_bytes(v->available_bytes, a, sizeof(a));
        mp_fmt_disk_bytes(v->total_bytes - v->available_bytes, b, sizeof(b));
        mp_fmt_disk_bytes(v->total_bytes, c, sizeof(c));
        printf("    %-14s %-18s %s%s  avail %-9s used %s / %s (%.0f%%)  %s\n",
               v->name, v->path, v->is_system_root ? "[root]" : "      ",
               v->is_internal ? "[int]" : "[ext]", a, b, c, v->used_pct, level_str(v->status));
    }

    mp_fmt_speed(e->net.rx_bps, a, sizeof(a));
    mp_fmt_speed(e->net.tx_bps, b, sizeof(b));
    printf("  Network         : label \"%s\"  ↓ %s  ↑ %s  (NICs:", e->net.iface_label, a, b);
    for (uint32_t i = 0; i < e->nic_count; i++) printf(" %s#%u", e->nics[i].name, e->nics[i].index);
    printf(", history %u pts)\n", e->net.hist_count);

    printf("  Thermal/Battery : thermal=%d  battery present=%d\n", (int)e->thermal, (int)e->battery.present);

    mp_health_t h;
    mp_compute_health(e, &h);
    printf("  Health          : [%s] %s — %s\n", level_str(h.level), h.title, h.detail);

    printf("  Top CPU (%u of %u scanned):\n", e->top_cpu_count, e->proc_scanned);
    for (uint32_t i = 0; i < e->top_cpu_count; i++) {
        mp_fmt_mem_gb(e->top_cpu[i].mem_bytes, false, a, sizeof(a));
        printf("    %6d  %-34s %6.1f%%  %s\n", e->top_cpu[i].pid, e->top_cpu[i].name, e->top_cpu[i].cpu_pct, a);
    }
    printf("  Top Memory:\n");
    for (uint32_t i = 0; i < e->top_mem_count; i++) {
        mp_fmt_mem_gb(e->top_mem[i].mem_bytes, false, a, sizeof(a));
        printf("    %6d  %-34s %9s  %5.1f%%\n", e->top_mem[i].pid, e->top_mem[i].name, a, e->top_mem[i].cpu_pct);
    }
}

static void verify_live(const mp_engine_t *e) {
    printf("\n== Correctness checks (independent kernel sources) ==\n");
    uint64_t memsize = 0; size_t sz = sizeof(memsize);
    sysctlbyname("hw.memsize", &memsize, &sz, NULL, 0);
    int ncpu = 0; sz = sizeof(ncpu);
    sysctlbyname("hw.logicalcpu", &ncpu, &sz, NULL, 0);
    check(e->mem.total_bytes == memsize && memsize > 0, "RAM total == hw.memsize");
    check((int)e->cpu.core_count == ncpu && ncpu > 0, "core count == hw.logicalcpu");
    check(e->cpu.chip_name[0] != '\0', "chip name resolved");

    double la[3] = {0};
    check(getloadavg(la, 3) == 3 &&
          fabs(la[0] - e->cpu.load_1m) < 0.05 && fabs(la[2] - e->cpu.load_15m) < 0.05,
          "load average matches getloadavg()");
    float sum = e->cpu.user_pct + e->cpu.system_pct + e->cpu.idle_pct;
    check(e->cpu.hist_count > 0 && fabsf(sum - 100.0f) < 0.01f && e->cpu.total_pct >= 0 && e->cpu.total_pct <= 100,
          "CPU % committed and user+system+idle == 100");

    /* CLOCK_MONOTONIC is NTP-slewed like the wall clock behind kern.boottime;
     * CLOCK_MONOTONIC_RAW drifts (~15 ppm measured: 8 s after 6 days). */
    double mono_up = (double)clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9;
    check(fabs(mono_up - (double)e->uptime_sec) < 2.0, "uptime matches CLOCK_MONOTONIC (+-2 s)");

    const mp_memory_t *m = &e->mem;
    uint64_t parts = m->app_bytes + m->wired_bytes + m->compressed_bytes;
    check(m->used_bytes == (parts < m->total_bytes ? parts : m->total_bytes) && m->used_bytes > 0,
          "used == min(total, app + wired + compressed)");
    check(m->app_bytes + m->wired_bytes + m->cached_bytes + m->free_bytes <= m->total_bytes,
          "app + wired + cached + free <= total");
    check(m->headroom_pct >= 0 && m->headroom_pct <= 100, "memory headroom within 0..100");

    const mp_volume_t *root = mp_system_volume(e);
    check(root != NULL && e->volume_count > 0 && &e->volumes[0] == root, "system root '/' present and sorted first");
    bool vols_ok = e->volume_count > 0;
    for (uint32_t i = 0; i < e->volume_count; i++) {
        struct statfs sf;
        const mp_volume_t *v = &e->volumes[i];
        if (statfs(v->path, &sf) != 0) { vols_ok = false; continue; }
        int64_t tot = (int64_t)sf.f_blocks * (int64_t)sf.f_bsize;
        int64_t av = (int64_t)sf.f_bavail * (int64_t)sf.f_bsize;
        if (tot != v->total_bytes) vols_ok = false;
        if (llabs((long long)(av - v->available_bytes)) > 512ll * 1024 * 1024) vols_ok = false; /* live writes */
        if (v->name[0] == '\0' || v->total_bytes <= 1000000000ll) vols_ok = false;
        if (i > 0 && !e->volumes[i].is_system_root && e->volumes[i - 1].is_internal == e->volumes[i].is_internal &&
            e->volumes[i - 1].total_bytes < e->volumes[i].total_bytes && !e->volumes[i - 1].is_system_root) vols_ok = false;
    }
    check(vols_ok, "every volume matches statfs() and sort order holds");
    printf("  [INFO] %u local browsable volumes detected\n", e->volume_count);

    check(e->net.hist_count > 0 && e->net.rx_bps >= 0 && e->net.tx_bps >= 0 &&
          (e->nic_count || (e->net.rx_bps == 0 && e->net.tx_bps == 0)),
          "network: rate committed, zero when offline");
    check(e->proc_scanned > 0 && e->top_cpu_count == MP_TOP_PROCS && e->top_mem_count == MP_TOP_PROCS,
          "process scan produced Top-5 CPU and Top-5 memory");
    bool sorted = true;
    for (uint32_t i = 1; i < e->top_cpu_count; i++) if (e->top_cpu[i].cpu_pct > e->top_cpu[i - 1].cpu_pct) sorted = false;
    for (uint32_t i = 1; i < e->top_mem_count; i++) if (e->top_mem[i].mem_bytes > e->top_mem[i - 1].mem_bytes) sorted = false;
    for (uint32_t i = 0; i < e->top_cpu_count; i++) if (e->top_cpu[i].name[0] == '\0') sorted = false;
    check(sorted, "Top-N lists sorted descending with names resolved");
}

static void verify_units(void) {
    printf("\n== Formatter / ring-buffer unit checks (v1 parity) ==\n");
    char b[64];
#define EXPECT(call, want) do { call; check(strcmp(b, want) == 0, #call " == \"" want "\""); \
    if (strcmp(b, want) != 0) printf("         got \"%s\"\n", b); } while (0)
    EXPECT(mp_fmt_disk_bytes(48900000000ll, b, sizeof b), "48.9 GB");
    EXPECT(mp_fmt_disk_bytes(445000000000ll, b, sizeof b), "445 GB");
    EXPECT(mp_fmt_disk_bytes(1500000000000ll, b, sizeof b), "1.50 TB");
    EXPECT(mp_fmt_disk_bytes(500000000ll, b, sizeof b), "500 MB");
    EXPECT(mp_fmt_disk_bytes(-5, b, sizeof b), "0 MB");
    EXPECT(mp_fmt_mem_gb(68719476736ull, false, b, sizeof b), "64.0 GB");
    EXPECT(mp_fmt_mem_gb(68719476736ull, true, b, sizeof b), "64G");
    EXPECT(mp_fmt_mem_gb(1610612736ull, true, b, sizeof b), "1.5G");
    EXPECT(mp_fmt_mem_gb(536870912ull, false, b, sizeof b), "512 MB");
    EXPECT(mp_fmt_mem_gb(536870912ull, true, b, sizeof b), "512M");
    EXPECT(mp_fmt_mem_total_short(68719476736ull, b, sizeof b), "64 GB");
    EXPECT(mp_fmt_speed(512.0, b, sizeof b), "512 B/s");
    EXPECT(mp_fmt_speed(2048.0, b, sizeof b), "2 KB/s");
    EXPECT(mp_fmt_speed(5.0 * 1048576.0, b, sizeof b), "5.0 MB/s");
    EXPECT(mp_fmt_speed(200.0 * 1048576.0, b, sizeof b), "200 MB/s");
    EXPECT(mp_fmt_speed(NAN, b, sizeof b), "0 B/s");
    EXPECT(mp_fmt_uptime(59, b, sizeof b), "0分钟");
    EXPECT(mp_fmt_uptime(3700, b, sizeof b), "1小时1分");
    EXPECT(mp_fmt_uptime(90000, b, sizeof b), "1天1小时");
    /* UTF-8 safe truncation: "1天..." with cap 4 must not keep a split '天' (3 bytes). */
    EXPECT(mp_fmt_uptime(90000, b, 4), "1");
    EXPECT(mp_fmt_uptime(90000, b, 5), "1天");
#undef EXPECT

    float ring[4] = {0};
    /* Simulate pushes 1..6 into a len-4 ring: head = 6 % 4 = 2, count = 4. */
    for (int i = 1; i <= 6; i++) ring[(i - 1) % 4] = (float)i;
    bool ok = mp_ring_at(ring, 4, 2, 4, 0) == 3.0f && mp_ring_at(ring, 4, 2, 4, 3) == 6.0f &&
              mp_ring_at(ring, 4, 2, 4, 4) == 0.0f && mp_ring_at(ring, 4, 2, 2, 0) == 5.0f;
    check(ok, "mp_ring_at chronological order + bounds");
}

/* ------------------------------------------------------------------------ */

int main(void) {
    mach_timebase_info(&g_tb);
    setvbuf(stdout, NULL, _IOLBF, 0);

    printf("MacPulse v2 C11 core benchmark  (sizeof(mp_engine_t) = %zu bytes)\n", sizeof(mp_engine_t));

    uint64_t t0 = mach_absolute_time();
    int rc = mp_engine_init(&g_engine);
    uint64_t t1 = mach_absolute_time();
    printf("mp_engine_init: rc=%d, %.1f us (one-time: caches + primes CPU/NIC/mount baselines)\n", rc, ticks_to_us(t1 - t0));
    check(rc == 0, "mp_engine_init succeeded");

    /* Prime the process table, wait a real interval, then take one full live sample. */
    mp_tick(&g_engine, MP_SAMPLE_PROCS);
    sleep_ms(1000);
    uint32_t got = mp_tick(&g_engine, MP_SAMPLE_FULL | MP_SAMPLE_PROCS);
    check(got == (MP_SAMPLE_FULL | MP_SAMPLE_PROCS), "full live tick completed all subsystems");

    print_live(&g_engine);
    verify_live(&g_engine);
    verify_units();

    /* ---------------- Zero-allocation verification ---------------- */
    printf("\n== Heap allocation verification (malloc_zone_statistics, all zones) ==\n");
    {
        heap_t h0 = heap_now();
        void *p = malloc(64);
        g_sink = p;
        heap_t h1 = heap_now();
        free(p);
        g_sink = NULL;
        printf("  canary malloc(64)              : blocks %+lld, bytes %+lld\n", dblocks(h0, h1), dbytes(h0, h1));
        check(dblocks(h0, h1) >= 1, "verifier detects a single 64-byte malloc (not blind)");
    }
    for (int i = 0; i < 5; i++) mp_tick(&g_engine, MP_SAMPLE_FULL); /* settle */
    {
        heap_t h0 = heap_now();
        for (int i = 0; i < ITERS; i++) mp_tick(&g_engine, MP_SAMPLE_STEADY);
        heap_t h1 = heap_now();
        printf("  %d x steady tick (CPU_MEM|NET): blocks %+lld, bytes %+lld\n", ITERS, dblocks(h0, h1), dbytes(h0, h1));
        check(dblocks(h0, h1) == 0 && dbytes(h0, h1) == 0, "steady tick: zero heap delta");
    }
    {
        heap_t h0 = heap_now();
        for (int i = 0; i < ITERS; i++) mp_tick(&g_engine, MP_SAMPLE_FULL);
        heap_t h1 = heap_now();
        printf("  %d x full tick (+VOLUMES)     : blocks %+lld, bytes %+lld\n", ITERS, dblocks(h0, h1), dbytes(h0, h1));
        check(dblocks(h0, h1) == 0 && dbytes(h0, h1) == 0, "full tick: zero heap delta");
    }
    {
        /* Rate-committing ticks (>= 200 ms apart) exercise the history-push path too. */
        heap_t h0 = heap_now();
        for (int i = 0; i < 3; i++) { sleep_ms(210); mp_tick(&g_engine, MP_SAMPLE_FULL); }
        heap_t h1 = heap_now();
        printf("  3 x committing full tick        : blocks %+lld, bytes %+lld\n", dblocks(h0, h1), dbytes(h0, h1));
        check(dblocks(h0, h1) == 0 && dbytes(h0, h1) == 0, "committing full tick: zero heap delta");
    }
    {
        heap_t h0 = heap_now();
        for (int i = 0; i < 10; i++) mp_tick(&g_engine, MP_SAMPLE_MOUNTLIST | MP_SAMPLE_NICLIST | MP_SAMPLE_PROCS);
        heap_t h1 = heap_now();
        printf("  10 x MOUNTLIST|NICLIST|PROCS    : blocks %+lld, bytes %+lld\n", dblocks(h0, h1), dbytes(h0, h1));
        check(dblocks(h0, h1) == 0 && dbytes(h0, h1) == 0, "cold paths (rescans + procs): zero heap delta");
    }

    /* ---------------- Latency ---------------- */
    printf("\n== Warm latency (forced rate reads, mach_absolute_time per call, %d warm-up) ==\n", WARMUP);
    stats_t s_cpu  = bench(MP_SAMPLE_CPU_MEM, ITERS, WARMUP);
    stats_t s_net  = bench(MP_SAMPLE_NETWORK, ITERS, WARMUP);
    stats_t s_vol  = bench(MP_SAMPLE_VOLUMES, ITERS, WARMUP);
    stats_t s_std  = bench(MP_SAMPLE_STEADY, ITERS, WARMUP);
    stats_t s_full = bench(MP_SAMPLE_FULL, ITERS, WARMUP);
    stats_t s_mnt  = bench(MP_SAMPLE_MOUNTLIST, 100, 5);
    stats_t s_nic  = bench(MP_SAMPLE_NICLIST, 100, 5);
    stats_t s_proc = bench(MP_SAMPLE_PROCS, PROC_ITERS, 2);

    print_bench("CPU + Memory + Load", ITERS, s_cpu, V1_CPU_US + V1_MEM_US + V1_UPTIME_US);
    print_bench("Network", ITERS, s_net, V1_NET_US);
    print_bench("Volumes", ITERS, s_vol, V1_VOLUMES_US);
    print_bench("Steady Tick", ITERS, s_std, V1_STEADY_US);
    print_bench("Full Tick (+Volumes)", ITERS, s_full, V1_FULL_US);
    print_bench("Top Processes", PROC_ITERS, s_proc, V1_PROCS_US);
    print_bench("Mount list rescan (event)", 100, s_mnt, 0);
    print_bench("NIC list rescan (event)", 100, s_nic, 0);
    printf("  (v1 CPU+Mem+Load baseline = host_processor_info %.2f + memory %.2f + uptime %.2f us)\n",
           V1_CPU_US, V1_MEM_US, V1_UPTIME_US);

    printf("\n== Gates ==\n");
    check(s_full.avg < FULL_GATE_US, "Full tick (+Volumes) avg < 20 us");
    check(V1_FULL_US / s_full.avg >= 800.0, "Full tick speedup >= 800x vs v1");

    mp_engine_destroy(&g_engine);
    printf("\nRESULT: %s (%d failed check%s)\n", g_fail ? "FAIL" : "PASS", g_fail, g_fail == 1 ? "" : "s");
    return g_fail ? 1 : 0;
}
