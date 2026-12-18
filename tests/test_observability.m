/* Wiring of the v4.1 observers in the real delegate: sampler modes, shares and
 * alerts. No visible surface, no system notification, no signal to anything. */
#import <QuartzCore/QuartzCore.h>
#include <libproc.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#define main MPApplicationMain
#import "../v2/ui/main.m"
#undef main
#pragma clang diagnostic pop

static void require(BOOL passed, const char *what) {
    if (!passed) { fprintf(stderr, "FAIL observability: %s\n", what); exit(1); }
}

@interface QuietPreferences : NSObject
@end
@implementation QuietPreferences
- (BOOL)widgetVisible { return NO; }
- (BOOL)showVpsTraffic { return NO; }
- (BOOL)showAIQuota { return NO; }
- (NSUInteger)aiQuotaPoolMask { return MP_AI_POOL_MASK_ALL; }
- (BOOL)enableLocalAPI { return NO; }
- (BOOL)enableTailscaleAPI { return NO; }
- (BOOL)enableSystemAlerts { return YES; }
- (MPMenuBarStyle)menuBarStyle { return MPMenuBarStyleIconOnly; }
- (double)refreshInterval { return 2; }
@end

@interface DrawerDelegate : MPAppDelegate
@property (nonatomic) BOOL drawer;
@property (nonatomic) NSUInteger boards, systemBoards;
@end
@implementation DrawerDelegate
- (BOOL)startCoreServices { require(NO, "attempted real startup"); return NO; }
- (BOOL)popoverVisible { return _drawer; }
- (BOOL)drawerOpen:(MPDashboardView *)v { return _drawer; }
- (void)deliverBoard:(const mp_proc_board_t *)b {
    ++_boards;
    if (b->system_sampled) ++_systemBoards;
    [super deliverBoard:b];
}
@end

static BOOL waitFor(double seconds, BOOL (^done)(void)) {
    uint64_t end = mp_now_ns() + (uint64_t)(seconds * 1e9);
    while (!done()) {
        if (mp_now_ns() > end) return NO;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    return YES;
}

int main(void) {
    @autoreleasepool {
        DrawerDelegate *app = [DrawerDelegate new];
        [app setValue:[QuietPreferences new] forKey:@"settings"];
        mp_engine_init(&g_engine);
        [app setValue:@YES forKey:@"engineReady"];
        [app setupAlerts];
        MPAlertManager *alerts = [app valueForKey:@"alerts"];
        require(alerts.enabled && !MPAlertManager.systemDeliveryAvailable, "alerts on, system delivery off in a test binary");
        require(!alerts.collectDigest && !alerts.digestStore, "weekly digest wired outside the installed app");
        NSMutableArray<NSString *> *sent = [NSMutableArray array];
        alerts.deliver = ^(NSString *title, NSString *body, NSString *identifier, BOOL critical) {
            [sent addObject:[title stringByAppendingFormat:@"\n%@", body]];
        };
        /* This machine's own disk and uptime must not decide the result. */
        mp_alert_limits_t limits = alerts.limits;
        limits.disk_warn_gb = limits.disk_crit_gb = 0;
        limits.uptime_warn_days = 3650;
        dispatch_source_cancel([app valueForKey:@"nasTimer"]);
        dispatch_sync([app valueForKey:@"nasQueue"], ^{});
        waitFor(0.05, ^{ return NO; });
        alerts.limits = limits;
        g_engine.mem.swap_thrashing = false;
        g_engine.volume_count = 0;

        /* Two busy ticks are noise, the third starts the slow watch. */
        uint64_t t = mp_now_ns();
        g_engine.cpu.core_count = 10;
        g_engine.cpu.total_pct = 95;
        [app watchConditions:t];
        [app watchConditions:t += 2 * MP_NS_PER_SEC];
        require([[app valueForKey:@"samplerMode"] intValue] == MPSamplerOff, "sampler started on a short burst");
        [app watchConditions:t += 2 * MP_NS_PER_SEC];
        require([[app valueForKey:@"samplerMode"] intValue] == MPSamplerWatch, "busy machine is not watched");
        require(waitFor(8, ^{ return (BOOL)(app.boards >= 1); }), "watch delivered no board");

        mp_proc_board_t b = {.cpu_family_count = 1, .unaccounted_cpu_pct = 820, .self_uid_cpu_pct = 40,
                             .system_sampled = true, .window_server_bytes = 5};
        b.cpu_family[0] = (mp_proc_item_t){.pid = 9, .name = "mds_stores", .cpu_pct = 810, .count = 1, .system = true};
        [app deliverBoard:&b];
        require(g_engine.unaccounted_cpu_pct == 820 && g_engine.self_uid_cpu_pct == 40, "gap not shown by the main engine");
        for (int i = 0; i < 40; i++) [app watchConditions:t += 2 * MP_NS_PER_SEC];
        require(sent.count == 1 && [sent[0] containsString:@"[系统] mds_stores 810%"], "CPU alert without its process");

        /* The drawer takes over the running engine, then hands it back. */
        dispatch_source_t timer = [app valueForKey:@"procTimer"];
        NSUInteger boards = app.boards, system = app.systemBoards;
        app.drawer = YES;
        [app updateProcSampler];
        require([[app valueForKey:@"samplerMode"] intValue] == MPSamplerDrawer && timer == [app valueForKey:@"procTimer"],
                "drawer restarted the sampler");
        require(waitFor(12, ^{ return (BOOL)(app.boards > boards && app.systemBoards > system); }), "open drawer shows no system processes");
        app.drawer = NO;
        [app updateProcSampler];
        require([[app valueForKey:@"samplerMode"] intValue] == MPSamplerWatch, "closing the drawer ended the watch");

        /* Ten quiet ticks release everything. */
        g_engine.cpu.total_pct = 1;
        for (int i = 0; i < 9; i++) [app watchConditions:t += 2 * MP_NS_PER_SEC];
        require([[app valueForKey:@"samplerMode"] intValue] == MPSamplerWatch, "watch ended on a short pause");
        [app watchConditions:t += 2 * MP_NS_PER_SEC];
        require([[app valueForKey:@"samplerMode"] intValue] == MPSamplerOff && ![app valueForKey:@"procTimer"], "idle sampler still on");
        dispatch_sync([app valueForKey:@"procQueue"], ^{
            require(!g_proc_engine && !g_proc_roster, "process tables retained");
        });
        require(g_engine.unaccounted_cpu_pct == 0 && g_engine.self_uid_cpu_pct == 0, "stale gap");
        boards = app.boards;
        [app deliverBoard:&b];
        require(g_engine.unaccounted_cpu_pct == 0, "late board accepted");

        /* Another user's process never reaches the confirmation dialog. */
        [app confirmAction:MP_PROC_ACTION_TERMINATE onProcess:b.cpu_family[0]];
        require(!NSApp.modalWindow, "dialog for a system process");
        if (getenv("MP_OBSERVE_SECONDS")) { /* manual memory check, hidden state */
            waitFor(atof(getenv("MP_OBSERVE_SECONDS")), ^{ return NO; });
            struct rusage_info_v4 r;
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&r);
            printf("hidden rss=%.1f MB footprint=%.1f MB\n", r.ri_resident_size / 1048576.0, r.ri_phys_footprint / 1048576.0);
        }
        /* System volumes: at most every five minutes, every minute while the disk is short. */
        g_engine.volume_count = 1;
        g_engine.volumes[0].is_system_root = true;
        g_engine.volumes[0].status = MP_HEALTH_GOOD;
        [app setValue:@0 forKey:@"lastApfsNs"];
        uint64_t t0 = 1000 * MP_NS_PER_SEC;
        BOOL first = [app coldFlags:t0] == MP_SAMPLE_APFS_SYS, soon = [app coldFlags:t0 + 299 * MP_NS_PER_SEC] == 0;
        BOOL later = [app coldFlags:t0 + 300 * MP_NS_PER_SEC] == MP_SAMPLE_APFS_SYS;
        require(first && soon && later, "five minute cadence");
        g_engine.volumes[0].status = MP_HEALTH_CAUTION;
        BOOL early = [app coldFlags:t0 + 359 * MP_NS_PER_SEC] == 0, tight = [app coldFlags:t0 + 360 * MP_NS_PER_SEC] == MP_SAMPLE_APFS_SYS;
        require(early && tight, "one minute cadence on a tight disk");

        /* Menu bar tooltip. */
        mp_engine_t *e = calloc(1, sizeof *e);
        e->mem.total_bytes = 64ull << 30;
        char tip[1200];
        mp_health_level_t level = MPStatusTip(e, tip, sizeof tip);
        require(level == MP_HEALTH_GOOD && !strcmp(tip, "MacPulse · 运行流畅"), "healthy tooltip");
        e->cpu.total_pct = 95;
        e->thermal = MP_THERMAL_SERIOUS;
        e->apfs = (mp_apfs_sys_t){.valid = true, .preboot_bytes = 18000000000ull};
        level = MPStatusTip(e, tip, sizeof tip);
        require(level == MP_HEALTH_CRITICAL && strstr(tip, "MacPulse · CPU 满载运行 +2 项\n严重 · CPU 满载运行：") == tip &&
                strstr(tip, "\n提醒 · 设备温度偏高：") && strstr(tip, "\n提醒 · 系统更新占用空间：Preboot 占 18.0 GB（疑似待装系统更新）"),
                "tooltip lists the main issue and the rest");
        free(e);
        puts("PASS Preboot cadence 300 s / 60 s, menu bar tooltip with +N and every issue");
        puts("PASS sampler off -> watch -> drawer -> watch -> off, one engine, tables freed, late results dropped");
        puts("PASS CPU alert names the [系统] process, no action on other users' processes");
    }
    return 0;
}
