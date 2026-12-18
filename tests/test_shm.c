#define _DARWIN_C_SOURCE
#include "mp_shm.h"

#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define REQUIRE(c) do { if (!(c)) { fprintf(stderr,"FAIL SHM at %d: %s\n",__LINE__,#c); exit(1); } } while(0)
enum { ITERATIONS=100000, READERS=3, RESTARTS=256 };
static mp_engine_t engine;
static mp_shm_quotas_t quotas;
static _Atomic bool done;
static _Atomic unsigned ready;

typedef struct {
    const mp_shm_ring_t *view;
    uint64_t valid, retries, torn;
    bool restarting;
    _Atomic uint64_t last_sample;
} reader_t;

static void write_sample(mp_shm_writer_t *writer, uint64_t seq) {
    engine.cpu.total_pct = seq%100;
    engine.cpu.cpu_wall_ms = 13*seq;
    engine.mem.total_bytes = 16ULL << 30;
    engine.mem.used_bytes = 1024 * seq;
    engine.mem.swap_used_bytes = seq * 17;
    engine.mem.pressure = MP_PRESSURE_NORMAL;
    engine.mem.pressure_wall_ms = 29*seq;
    engine.net.rx_bps = seq * 23;
    engine.net.tx_bps = seq * 11;
    engine.hardware = (mp_hardware_t){
        .gpu_available=true, .gpu_util_pct=seq%94, .gpu_alloc_bytes=(5ULL<<30)+seq,
        .gpu_wall_ms=19*seq,
        .nvme_available=true, .nvme_read_bps=seq*67, .nvme_write_bps=seq*71,
        .footprint_available=true, .top_proc_phys_footprint=(7ULL<<30)+seq*73
    };
    engine.volume_count = 1;
    engine.volumes[0].is_system_root = true;
    engine.volumes[0].total_bytes = (int64_t)(seq * 42);
    quotas.claude.available = 1;
    quotas.claude.used_pct = seq % 97;
    quotas.codex.secondary_reset_time = (int64_t)seq;
    quotas.codex.available = 1;
    quotas.agy_gemini = (mp_shm_quota_t){.available=1,.used_pct=seq%99,.has_secondary=1,
                                        .secondary_used_pct=seq%59,.reset_time=1234567890,.window_mins=300};
    quotas.agy_3p = (mp_shm_quota_t){.available=1,.used_pct=seq%83,.has_secondary=1,
                                    .secondary_reset_time=(int64_t)seq,.window_mins=300};
    const mp_health_t health = {
        .level = (mp_health_level_t)(seq % 3),
        .warn_mask = seq%3 ? MP_ISSUE_DISK | MP_ISSUE_RAM : 0,
        .crit_mask = seq%3 == 2 ? MP_ISSUE_TEMP : 0,
    };
    mp_shm_write_health_slot(writer, &engine, &health, &quotas);
}

static void *read_loop(void *arg) {
    reader_t *ctx=arg;
    bool started=false;
    do {
        mp_shm_slot_t s;
        int stale;
        int rc = mp_shm_read_slot(ctx->view,&s,&stale);
        if (rc == -2) { ctx->retries++; continue; }
        if (ctx->restarting && stale) { ctx->retries++; continue; }
        REQUIRE(rc == 0 && !stale);
        uint64_t n=s.seq_written;
        if (ctx->restarting) {
            REQUIRE(n == 1);  /* every epoch reuses the exact same slot */
            n = s.mem_used_bytes / 1024;
            REQUIRE(n >= atomic_load(&ctx->last_sample) && n <= RESTARTS+1);
            atomic_store(&ctx->last_sample,n);
        }
        ++ctx->valid;
        if (!n || s.cpu_total_pct != n%100 || s.mem_used_bytes != 1024*n ||
            s.cpu_wall_ms != 13*n || s.gpu_wall_ms != 19*n || s.pressure_wall_ms != 29*n ||
            s.health_warn_mask != (n%3 ? MP_ISSUE_DISK | MP_ISSUE_RAM : 0) ||
            s.health_crit_mask != (n%3 == 2 ? MP_ISSUE_TEMP : 0) ||
            !s.health_epoch || s.health_epoch != s.sample_epoch ||
            s.swap_used_bytes != n*17 || s.health_level != n%3 || s.net_rx_bps != n*23 ||
            s.net_tx_bps != n*11 || s.disk_total_bytes != n*42 || s.quotas.claude.used_pct != n%97 ||
            s.quotas.codex.secondary_reset_time != (int64_t)n || !s.gpu_available ||
            !s.nvme_available || !s.footprint_available || !s.quotas.agy_gemini.available ||
            !s.quotas.agy_3p.available || s.gpu_util_pct != n%94 || s.gpu_alloc_bytes != (5ULL<<30)+n ||
            s.nvme_read_bps != n*67 || s.nvme_write_bps != n*71 ||
            s.top_proc_phys_footprint != (7ULL<<30)+n*73 || s.quotas.agy_gemini.used_pct != n%99 ||
            s.quotas.agy_gemini.secondary_used_pct != n%59 || s.quotas.agy_3p.used_pct != n%83 ||
            s.quotas.agy_3p.secondary_reset_time != (int64_t)n) ++ctx->torn;
        if (!started) {
            started=true;
            atomic_fetch_add(&ready,1);
        }
    } while (!atomic_load(&done));
    return NULL;
}

int main(int argc, char **argv) {
    umask(077);
    char file[PATH_MAX];
    int length = snprintf(file,sizeof(file),"%s/.cache/macpulse/telemetry.shm",getenv("HOME"));
    REQUIRE(length > 0 && length < PATH_MAX);
    REQUIRE(access(file,F_OK)!=0); /* Must be a fresh isolated HOME. */
    mp_shm_writer_t *writer=mp_shm_open_writer();
    REQUIRE(writer);
    struct stat st;
    REQUIRE(!stat(file,&st) && st.st_size == 36864 && (st.st_mode & 0777) == 0600);
    REQUIRE(!mp_shm_open_writer());
    const mp_shm_ring_t *view = mp_shm_writer_view(writer);
    const void *ro = mp_shm_open_ro(file);
    REQUIRE(ro && atomic_load(&view->init_state)==2 && atomic_load(&view->writer_pid)==getpid());
    int stale;
    mp_shm_slot_t sample;
    REQUIRE(mp_shm_read_slot(ro,&sample,&stale)<0 && stale);
    write_sample(writer,1);
    REQUIRE(mp_shm_read_slot(ro,&sample,&stale)==0 && sample.seq_written==1 && !stale);
    REQUIRE(sample.wall_epoch_ms && sample.updated_uptime_ns);
    REQUIRE(sample.cpu_wall_ms==13 && sample.gpu_wall_ms==19 && sample.pressure_wall_ms==29);
    if (argc==2 && !strcmp(argv[1],"--serve")) {
        puts("ready");
        fflush(stdout);
        while (getchar()!=EOF) {}
        mp_shm_close_ro(ro);
        mp_shm_close_writer(writer);
        return 0;
    }

    reader_t readers[READERS]={0};
    pthread_t threads[READERS];
    for (int i=0; i<READERS; i++) {
        /* All TSan readers intentionally share the writer's virtual address. */
        readers[i].view=view;
        REQUIRE(!pthread_create(&threads[i],NULL,read_loop,readers+i));
    }
    while (atomic_load(&ready)<READERS) sched_yield();
    uint64_t start=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (uint64_t i=2;i<=ITERATIONS+1;i++) write_sample(writer,i);
    uint64_t elapsed=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
    atomic_store(&done,true);
    uint64_t reads=0,torn=0,retries=0;
    for (int i=0; i<READERS; i++) {
        REQUIRE(!pthread_join(threads[i],NULL));
        reads+=readers[i].valid;
        retries+=readers[i].retries;
        torn+=readers[i].torn;
    }
    REQUIRE(reads>READERS && !torn);
    REQUIRE(!mp_shm_read_slot(ro,&sample,&stale) && !stale && sample.seq_written==ITERATIONS+1);
    printf("PASS v4 SHM bytes=%zu slots=4 writes=%u readers=%d reads=%llu retries=%llu torn=%llu writer_ns=%.2f\n",
           sizeof(*view), ITERATIONS, READERS, reads,retries,torn,(double)elapsed/ITERATIONS);

    /* Inject a prior boot via the private fixture; keep ro mapped through
     * close/reopen to exercise a surviving MCP client. */
    mp_shm_ring_t *fixture=(mp_shm_ring_t *)view;
    uint64_t epoch = atomic_load(&view->writer_epoch);
    /* Legacy v4 replaces only bytes [0,320). Simulate the tail of a previous
     * writer surviving a downgrade on the very same inode. */
    mp_shm_raw_slot_t *last = &fixture->slots[sample.seq_written & 3u];
    /* A clock-aware v4 writer refreshed only [0,352). Retain its clocks,
     * but reject a mask pair left behind by a different writer. */
    REQUIRE(sample.health_warn_mask == (MP_ISSUE_DISK | MP_ISSUE_RAM));
    REQUIRE(sample.health_crit_mask == MP_ISSUE_TEMP);
    atomic_store(&last->words[offsetof(mp_shm_slot_t, health_epoch)/8], epoch+1);
    REQUIRE(!mp_shm_read_slot(ro,&sample,&stale) && !stale);
    REQUIRE(sample.cpu_wall_ms && sample.gpu_wall_ms && sample.pressure_wall_ms);
    REQUIRE(!sample.health_warn_mask && !sample.health_crit_mask && !sample.health_epoch);
    puts("PASS SHM clock-aware v4 downgrade invalidates both health masks");
    atomic_store(&last->words[offsetof(mp_shm_slot_t, health_epoch)/8], epoch);
    atomic_store(&last->words[offsetof(mp_shm_slot_t, sample_epoch)/8], epoch+1);
    REQUIRE(!mp_shm_read_slot(ro,&sample,&stale) && !stale);
    REQUIRE(!sample.cpu_wall_ms && !sample.gpu_wall_ms && !sample.pressure_wall_ms);
    REQUIRE(!sample.health_warn_mask && !sample.health_crit_mask && !sample.health_epoch);
    REQUIRE(sample.seq_written==ITERATIONS+1 && sample.quotas.codex.secondary_reset_time==ITERATIONS+1);
    puts("PASS SHM original v4 prefix retained, mismatched sample epoch invalidates all clocks");
    atomic_store(&fixture->boot_uuid[0],'?');
    REQUIRE(!mp_shm_read_slot(ro,&sample,&stale) && stale);
    atomic_store(&fixture->init_state,1);
    REQUIRE(mp_shm_read_slot(ro,&sample,&stale)<0 && stale);
    mp_shm_close_writer(writer);
    writer=mp_shm_open_writer();
    REQUIRE(writer);
    view=mp_shm_writer_view(writer);
    REQUIRE(atomic_load(&view->init_state)==2 && atomic_load(&view->writer_epoch)==epoch+1);
    REQUIRE(mp_shm_read_slot(ro,&sample,&stale)<0 && stale);
    write_sample(writer,1);
    REQUIRE(!mp_shm_read_slot(ro,&sample,&stale) && !stale && sample.seq_written==1);
    struct stat after;
    REQUIRE(!stat(file,&after) && after.st_ino==st.st_ino && after.st_size==st.st_size);

    /* Keep an independent read mapping alive while every writer closes,
     * remaps, and publishes gen=1 with a different cross-field signature. */
    reader_t survivor={.view=ro, .restarting=true};
    atomic_store(&done,false);
    REQUIRE(!pthread_create(&threads[0],NULL,read_loop,&survivor));
    for (uint64_t i=1; i<=RESTARTS+1; ++i) {
        if (i>1) {
            mp_shm_close_writer(writer);
            writer=mp_shm_open_writer();
            REQUIRE(writer);
            write_sample(writer,i);
        }
        /* Force regular observations even under sanitizer overhead. */
        if ((i-1)%8 == 0) {
            uint64_t deadline=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)+5000000000ULL;
            while (atomic_load(&survivor.last_sample)<i) {
                REQUIRE(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)<deadline);
                sched_yield();
            }
        }
    }
    atomic_store(&done,true);
    REQUIRE(!pthread_join(threads[0],NULL));
    REQUIRE(!survivor.torn && survivor.valid>=1+RESTARTS/8);
    REQUIRE(atomic_load(&mp_shm_writer_view(writer)->writer_epoch)==epoch+1+RESTARTS);
    printf("PASS SHM concurrent restarts=%u reused_gen=1 reads=%llu torn=%llu\n",
           RESTARTS,survivor.valid,survivor.torn);
    start=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (int i=0; i<ITERATIONS; i++) mp_shm_write_slot(writer,&engine,MP_HEALTH_GOOD,&quotas);
    elapsed=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
    printf("SHM uncontended full sample writer_ns=%.2f\n",(double)elapsed/ITERATIONS);
    mp_shm_close_writer(writer);
    REQUIRE(!mp_shm_read_slot(ro,&sample,&stale) && stale);
    mp_shm_close_ro(ro);
    puts("PASS SHM boot_uuid_mismatch_sets_stale=true init_state=1->2 dead_writer_stale=true exclusive_writer=true");
    char moved[PATH_MAX];
    length = snprintf(moved,sizeof(moved),"%s.test",file);
    REQUIRE(length > 0 && length < PATH_MAX);
    REQUIRE(!renamex_np(file,moved,RENAME_EXCL));
    int fd = open(file,O_WRONLY|O_CREAT|O_EXCL,0600);
    REQUIRE(fd>=0 && write(fd,"invalid",7)==7 && !close(fd));
    REQUIRE(!mp_shm_open_writer() && !mp_shm_open_ro(file));
    REQUIRE(!stat(file,&after) && after.st_size==7);
    puts("PASS SHM wrong-size file preserved, no short mapping");

    /* Verify cluster CPU fields (cpu_super_pct / cpu_eff_pct) and /tmp alias normalization. */
    char tmp_tmpl[] = "/tmp/mp_shm_alias.XXXXXX";
    REQUIRE(mkdtemp(tmp_tmpl) != NULL);
    const char *orig_home = getenv("HOME");
    char saved_home[PATH_MAX];
    REQUIRE(orig_home && strlcpy(saved_home, orig_home, sizeof(saved_home)) < sizeof(saved_home));
    REQUIRE(setenv("HOME", tmp_tmpl, 1) == 0);
    mp_shm_writer_t *aw = mp_shm_open_writer();
    REQUIRE(aw != NULL);
    char upper_shm[PATH_MAX], lower_shm[PATH_MAX];
    REQUIRE(snprintf(lower_shm, sizeof(lower_shm), "%s/.cache/macpulse/telemetry.shm", tmp_tmpl) < PATH_MAX);
    REQUIRE(snprintf(upper_shm, sizeof(upper_shm), "/TMP%s/.cache/macpulse/telemetry.shm", tmp_tmpl + 4) < PATH_MAX);
    const void *ro_lower = mp_shm_open_ro(lower_shm);
    const void *ro_upper = mp_shm_open_ro(upper_shm);
    REQUIRE(ro_lower != NULL && ro_upper != NULL);

    mp_engine_t ce;
    memset(&ce, 0, sizeof(ce));
    ce.cpu.total_pct = 55.0f;
    ce.cpu.cpu_wall_ms = 101;
    ce.mem.pressure_wall_ms = 202;
    ce.hardware.gpu_wall_ms = 303; /* No device: this value cannot become a valid sample. */
    /* Invalid clusters -> 0.0 */
    ce.clusters = (mp_clusters_t){ .valid = false, .has_s_cluster = true, .s_core_pct = 88.0f, .e_core_count = 4, .e_core_pct = 22.0f, .p_core_pct = 44.0f };
    mp_shm_write_slot(aw, &ce, MP_HEALTH_GOOD, NULL);
    REQUIRE(mp_shm_read_slot(ro_lower, &sample, &stale) == 0 && !stale && sample.cpu_super_pct == 0.0f && sample.cpu_eff_pct == 0.0f);
    REQUIRE(!sample.health_warn_mask && !sample.health_crit_mask);
    REQUIRE(!sample.gpu_available && !sample.gpu_wall_ms && sample.cpu_wall_ms==101 && sample.pressure_wall_ms==202);
    /* This API has no masks. The slot must not vouch for zeros next to CRITICAL. */
    mp_shm_write_slot(aw, &ce, MP_HEALTH_CRITICAL, NULL);
    const mp_shm_ring_t *av = mp_shm_writer_view(aw);
    const size_t mask_word = offsetof(mp_shm_slot_t, health_epoch)/8;
    REQUIRE(mp_shm_read_slot(ro_lower, &sample, &stale) == 0 && sample.health_level == MP_HEALTH_CRITICAL);
    REQUIRE(sample.sample_epoch && !sample.health_epoch && !sample.health_warn_mask && !sample.health_crit_mask);
    REQUIRE(atomic_load(&av->slots[sample.seq_written & 3u].words[mask_word]) == 0);
    /* Evaluated masks do count, even when they are zero. */
    const mp_health_t fine = { .level = MP_HEALTH_GOOD };
    mp_shm_write_health_slot(aw, &ce, &fine, NULL);
    REQUIRE(mp_shm_read_slot(ro_lower, &sample, &stale) == 0 && sample.health_epoch == sample.sample_epoch);
    puts("PASS SHM level-only writer leaves health_epoch zero");
    /* S + E + P clusters */
    ce.clusters = (mp_clusters_t){ .valid = true, .has_s_cluster = true, .s_core_pct = 81.5f, .e_core_count = 4, .e_core_pct = 19.5f, .p_core_pct = 44.0f };
    mp_shm_write_slot(aw, &ce, MP_HEALTH_GOOD, NULL);
    REQUIRE(mp_shm_read_slot(ro_upper, &sample, &stale) == 0 && !stale && sample.cpu_super_pct == 81.5f && sample.cpu_eff_pct == 19.5f);
    REQUIRE(sample.seq_written==4 && sample.cpu_wall_ms==101 && sample.pressure_wall_ms==202 && !sample.gpu_wall_ms);
    /* P + E clusters (no S cluster) */
    ce.clusters = (mp_clusters_t){ .valid = true, .has_s_cluster = false, .s_core_pct = 0.0f, .e_core_count = 4, .e_core_pct = 12.5f, .p_core_pct = 63.25f };
    mp_shm_write_slot(aw, &ce, MP_HEALTH_GOOD, NULL);
    REQUIRE(mp_shm_read_slot(ro_lower, &sample, &stale) == 0 && !stale && sample.cpu_super_pct == 63.25f && sample.cpu_eff_pct == 12.5f);
    /* S + P clusters (no E cores) */
    ce.clusters = (mp_clusters_t){ .valid = true, .has_s_cluster = true, .s_core_pct = 77.0f, .e_core_count = 0, .e_core_pct = 0.0f, .p_core_pct = 33.5f };
    mp_shm_write_slot(aw, &ce, MP_HEALTH_GOOD, NULL);
    REQUIRE(mp_shm_read_slot(ro_upper, &sample, &stale) == 0 && !stale && sample.cpu_super_pct == 77.0f && sample.cpu_eff_pct == 33.5f);

    mp_shm_close_ro(ro_lower);
    mp_shm_close_ro(ro_upper);
    mp_shm_close_writer(aw);
    REQUIRE(setenv("HOME", saved_home, 1) == 0);
    /* Clean up /tmp alias fixture. */
    char p1[PATH_MAX], p2[PATH_MAX], p3[PATH_MAX];
    snprintf(p1, sizeof(p1), "/private%s/.cache/macpulse/telemetry.shm", tmp_tmpl);
    snprintf(p2, sizeof(p2), "/private%s/.cache/macpulse", tmp_tmpl);
    snprintf(p3, sizeof(p3), "/private%s/.cache", tmp_tmpl);
    (void)unlink(p1);
    (void)rmdir(p2);
    (void)rmdir(p3);
    (void)rmdir(tmp_tmpl);
    puts("PASS SHM cluster cpu_super_pct/cpu_eff_pct and /tmp /TMP alias normalization");
    return 0;
}
