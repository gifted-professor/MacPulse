/* Import the production coordinator without ever entering its process startup
   path. No bundle activation, defaults writes, HTTP listener, or live monitor. */
#import <QuartzCore/QuartzCore.h>
/* The coordinator is an implementation file. Including it as a header
   would otherwise impose public-header nullability on private globals. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#define main MPApplicationMain
#import "../v2/ui/main.m"
#undef main
#pragma clang diagnostic pop

static void require(BOOL ok, const char *message) {
    if (!ok) { fprintf(stderr, "FAIL handoff: %s\n", message); exit(1); }
}

@interface LocalPreferences : NSObject
@end
@implementation LocalPreferences
- (BOOL)widgetVisible { return NO; }
- (BOOL)showVpsTraffic { return YES; }
- (BOOL)showAIQuota { return YES; }
- (NSUInteger)aiQuotaPoolMask { return MP_AI_POOL_MASK_ALL; }
- (BOOL)enableLocalAPI { return NO; }
- (BOOL)enableSystemAlerts { return NO; }
- (BOOL)enableTailscaleAPI { return NO; }
- (BOOL)launchAtLogin { return NO; }
- (BOOL)compactMode { return NO; }
- (MPPlacementMode)placementMode { return MPPlacementModeDesktop; }
- (MPGlassTheme)glassTheme { return MPGlassThemeMidnight; }
- (MPMenuBarStyle)menuBarStyle { return MPMenuBarStyleIconOnly; }
- (double)refreshInterval { return 2; }
- (BOOL)hasSavedPosition { return NO; }
- (void)savePositionX:(CGFloat)x topY:(CGFloat)y {}
@end

@interface HubPreferences : LocalPreferences
@end
@implementation HubPreferences
- (BOOL)enableLocalAPI { return YES; }
@end

@interface FirstRunPreferences : LocalPreferences
@end
@implementation FirstRunPreferences
- (BOOL)showAIQuota { return NO; }
- (BOOL)showVpsTraffic { return NO; }
@end

@interface AccountProbe : NSObject
@property (nonatomic) NSUInteger reads;
@end
@implementation AccountProbe
- (void)loadCachedAsync { ++_reads; }
- (void)cancelActiveOperations {}
@end

/* Launch steps in the order they happened. Main thread only. */
static NSMutableString *trace;

static void fillPools(mp_ai_quota_t *q, float used) {
    q->claude.available = q->agy_gemini.available = q->agy_3p.available = true;
    q->claude.primary_used_pct = used;
    q->agy_gemini.primary_used_pct = used + 1;
    q->agy_3p.secondary_used_pct = used + 2;
}

@interface LocalQuota : NSObject {
@public mp_ai_quota_t sample;
}
/* A cache on a disk that has to spin up: the read ends when this is signalled, with 19 percent. */
@property (nonatomic) dispatch_semaphore_t disk;
@property (nonatomic) NSUInteger agy, wakes;
@property (nonatomic, copy) void (^onBackgroundUpdate)(const mp_ai_quota_t *);
@property (nonatomic, copy) void (^onUpdate)(const mp_ai_quota_t *);
@property (nonatomic) NSUInteger automatic, manual;
@end
@implementation LocalQuota
- (const mp_ai_quota_t *)quota { return &sample; }
- (void)refreshAGYIfStale { ++_agy; }
- (void)systemDidWake { ++_wakes; }
- (void)loadCachedAsync {
    require(NSThread.isMainThread && self.onBackgroundUpdate, "cache read before its callback");
    [trace appendString:@"quota "];
    dispatch_semaphore_t disk = _disk;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        dispatch_semaphore_wait(disk, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
        mp_ai_quota_t next = {0};
        fillPools(&next, 19);
        self.onBackgroundUpdate(&next);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->sample = next;
            if (self.onUpdate) self.onUpdate(&self->sample);
        });
    });
}
- (void)refreshIfStale:(BOOL)force {
    if (force) ++_manual;
    else ++_automatic;
}
@end

@interface LocalVps : NSObject {
@public mp_vps_quota_t sample;
}
@property (nonatomic, copy) void (^onBackgroundUpdate)(const mp_vps_quota_t *);
@property (nonatomic) NSUInteger automatic, manual;
@end
@implementation LocalVps
- (const mp_vps_quota_t *)quota { return &sample; }
- (void)loadCachedAsync {
    require(NSThread.isMainThread && self.onBackgroundUpdate, "VPS cache read before its callback");
    [trace appendString:@"vps "];
}
- (void)refreshIfStale:(BOOL)force {
    if (force) ++_manual;
    else ++_automatic;
}
@end

@interface LocalMesh : NSObject {
@public mp_ts_state_t sample;
}
@property (nonatomic, copy) void (^onBackgroundUpdate)(const mp_ts_state_t *);
@property (atomic) NSUInteger forced;
@end
@implementation LocalMesh
- (const mp_ts_state_t *)state { return &sample; }
- (void)refreshIfStale:(BOOL)force { if (force) self.forced = self.forced + 1; }
- (void)loadCachedAsync {
    require(NSThread.isMainThread && self.onBackgroundUpdate, "mesh cache read before its callback");
    [trace appendString:@"mesh "];
}
@end

static NSUInteger hubStops;

@interface IdleHub : NSObject {
@public
    _Atomic unsigned quotaPushes;
    _Atomic float claudePct;
}
@property (nonatomic, weak) MPAppDelegate *owner;
@property (nonatomic, copy) void (^onEnsureFreshTelemetry)(void);
@property (nonatomic) NSUInteger wires, starts, rebinds;
@property (atomic, copy) void (^onRequestVpsRefresh)(void);
@property (nonatomic) NSUInteger preUI, postUI, vpsChecks;
@property (nonatomic) BOOL simulateRecentClient;
@property (nonatomic) BOOL localListening;
@property (nonatomic) BOOL tailscaleListening;
@end
@implementation IdleHub
- (uint16_t)port { return 18791; }
- (BOOL)hasRecentClientsWithinSeconds:(double)seconds {
    if (seconds == 90) ++_vpsChecks;
    return _simulateRecentClient;
}
- (void)updateEngineSnapshot:(const mp_engine_t *)engine {
    if (engine == &g_bg_engine) {
        /* dispatch_sync can execute inline. Verify queue ownership rather
           than making assumptions about the kernel thread. */
        dispatch_queue_t queue = [_owner valueForKey:@"bgQueue"];
        require(queue != nil, "missing pre-UI queue");
        dispatch_assert_queue(queue);
        ++_preUI;
    } else {
        require(engine == &g_engine && NSThread.isMainThread, "wrong main engine");
        ++_postUI;
    }
}
- (void)setOnEnsureFreshTelemetry:(void (^)(void))callback {
    ++_wires;
    _onEnsureFreshTelemetry = [callback copy];
}
- (BOOL)start {
    require(NSThread.isMainThread && !_starts, "started twice");
    require([[_owner valueForKey:@"engineReady"] boolValue] && _preUI == 1, "listening before the engines");
    require(_onEnsureFreshTelemetry && _onRequestVpsRefresh, "listening without callbacks");
    for (NSString *monitor in @[@"quota", @"vps", @"tailscale"])
        require([[_owner valueForKey:monitor] valueForKey:@"onBackgroundUpdate"] != nil, "listening before the monitors");
    ++_starts;
    _localListening = YES;
    [trace appendString:@"http "];
    return YES;
}
- (void)rebindTailscaleListenerWithIP:(NSString *)ip { ++_rebinds; }
- (void)refreshTailscaleListenerWithIP:(NSString *)ip enabled:(BOOL)enabled {}
- (void)updateAIQuotaSnapshot:(const mp_ai_quota_t *)q {
    atomic_store(&claudePct, q->claude.primary_used_pct);
    atomic_fetch_add(&quotaPushes, 1);
}
- (void)updateVpsQuotaSnapshot:(const mp_vps_quota_t *)q {}
- (void)updateTailscaleSnapshot:(const mp_ts_state_t *)ts {}
- (void)stop { ++hubStops; }
@end

@interface OfflineDelegate : MPAppDelegate
@property (nonatomic) NSUInteger scans, sections;
@end
@implementation OfflineDelegate
- (BOOL)startCoreServices { require(NO, "attempted real startup"); return NO; }
- (void)openDiskScannerForVolume:(NSString *)p { if ([p isEqual:@"/"]) ++_scans; }
- (void)updateProcSampler { ++_sections; }
@end

/* The widget lifecycle test separately exercises the five-second timer.
   Exercise the exact creation hook twice here without showing a panel. */
@interface MPWidgetController (Offline)
- (void)createPanel;
- (void)discardHiddenPanel;
@end
@interface MPDashboardView (Offline)
- (void)setSection:(MPExpandSection)section;
@end

static uint64_t readGen(const void *map, float quota) {
    mp_shm_slot_t slot;
    int stale = 1;
    int rc = mp_shm_read_slot(map, &slot, &stale);
    require(rc == 0 && !stale && slot.mem_total_bytes > 0, "SHM unavailable or stale");
    require(slot.quotas.claude.available && slot.quotas.claude.used_pct == quota, "stale quota");
    require(slot.quotas.agy_gemini.available && slot.quotas.agy_3p.available &&
            slot.quotas.agy_gemini.used_pct == quota + 1 &&
            slot.quotas.agy_3p.secondary_used_pct == quota + 2, "AGY pools lost during handoff");
    return slot.seq_written;
}

static mp_shm_slot_t readSlot(const void *map) {
    mp_shm_slot_t slot;
    int stale = 1;
    require(!mp_shm_read_slot(map, &slot, &stale) && !stale, "SHM frame");
    return slot;
}

static BOOL runUntil(double seconds, BOOL (^done)(void)) {
    uint64_t end = mp_now_ns() + (uint64_t)(seconds * 1e9);
    while (!done()) {
        if (mp_now_ns() > end) return NO;
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return YES;
}

/* The server the signal handler was installed with, and its first replacement. */
static __weak IdleHub *installedHub;
static __weak IdleHub *secondHub;

/* The real launch sequence with a cache that takes as long as it likes to read.
 * Returns the running app after its servers were replaced. */
static OfflineDelegate *coldStart(NSString *path, BOOL diskFirst) {
    trace = [NSMutableString string];
    OfflineDelegate *app = [OfflineDelegate new];
    LocalQuota *ai = [LocalQuota new];
    ai.disk = dispatch_semaphore_create(0);
    LocalMesh *mesh = [LocalMesh new];
    IdleHub *hub = [IdleHub new];
    hub.owner = app;
    [app setValue:[HubPreferences new] forKey:@"settings"];
    [app setValue:ai forKey:@"quota"];
    [app setValue:[LocalVps new] forKey:@"vps"];
    [app setValue:mesh forKey:@"tailscale"];

    uint64_t began = mp_now_ns();
    [app startServicesWithServer:(MPTelemetryServer *)hub];
    require(mp_now_ns() - began < 10 * MP_NS_PER_SEC, "launch waited for the cache disk");
    require([trace isEqual:@"http quota vps mesh "], "launch order");
    require(hub.wires == 1 && hub.starts == 1, "server callbacks installed more than once");
    const void *map = mp_shm_open_ro(path.fileSystemRepresentation);
    require(map != NULL, "cold SHM mapping");
    require(!readSlot(map).quotas.claude.available, "first frame carries numbers nobody has read");
    unsigned pushes = atomic_load(&hub->quotaPushes);

    if (diskFirst) {
        /* The cache arrives while AppKit still starts: HTTP and SHM have it, the main thread has not. */
        dispatch_semaphore_signal(ai.disk);
        uint64_t end = mp_now_ns() + 5 * MP_NS_PER_SEC;
        while (!readSlot(map).quotas.claude.available && mp_now_ns() < end) [NSThread sleepForTimeInterval:0.01];
        uint64_t seq = readGen(map, 19);
        require(atomic_load(&hub->claudePct) == 19 && !ai->sample.claude.available, "cache before launch");
        [app stopPreUIBackgroundEngine];
        [app setupQuotaMonitor];
        [app setupTelemetryServer];
        require(readGen(map, 19) > seq, "handoff lost numbers the main thread had not seen");
    } else {
        /* The disk still hangs at the handoff. The barrier must not wait for it. */
        began = mp_now_ns();
        [app stopPreUIBackgroundEngine];
        require(mp_now_ns() - began < 5 * MP_NS_PER_SEC, "handoff waited for the cache disk");
        [app setupQuotaMonitor];
        [app setupTelemetryServer];
        uint64_t seq = readSlot(map).seq_written;
        dispatch_semaphore_signal(ai.disk);
        require(runUntil(5, ^{ return (BOOL)ai->sample.claude.available; }), "late cache never arrived");
        require(atomic_load(&hub->claudePct) == 19 && readSlot(map).seq_written == seq, "late cache wrote past the handoff");
        [app tick];
        require(readGen(map, 19) == seq + 1, "late cache missing from the next frame");
    }
    runUntil(0.2, ^{ return NO; });
    require(atomic_load(&hub->quotaPushes) == pushes + 1, "one sample reached HTTP more than once");
    [app showQuota:ai.quota];
    require(atomic_load(&hub->quotaPushes) == pushes + 1, "a view update touched the HTTP snapshot");

    /* A new server starts with the newest numbers, also with those the main thread has not seen. */
    mp_ai_quota_t newer = {0};
    fillPools(&newer, 23);
    [app publishQuota:&newer];
    IdleHub *second = [IdleHub new];
    second.owner = app;
    [app adoptServer:(MPTelemetryServer *)second];
    require(atomic_load(&second->claudePct) == 23 && app.apiServer == (id)second, "replacement server without numbers");

    if (!diskFirst) {
        /* Waking up: backoff cleared, AGY refreshed although nothing is visible, mesh listener reopened. */
        NSUInteger agy = ai.agy, full = ai.automatic;
        [app setupObservers];
        [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceDidWakeNotification object:nil];
        require(ai.wakes == 1, "wake did not clear the backoff");
        require(runUntil(6, ^{ return (BOOL)(second.rebinds > 0); }), "mesh listener not reopened after wake");
        require(ai.agy > agy && ai.automatic == full && mesh.forced >= 1, "hidden wake refresh");
    }

    /* Either switch replaces the server. Nothing keeps the old one, the signal handler included. */
    [app setValue:[LocalPreferences new] forKey:@"settings"];
    installedHub = hub;
    secondHub = second;
    NSUInteger stops = hubStops;
    [app settingsChanged:@"enableTailscaleAPI"];
    require(hubStops == stops + 1 && [app.apiServer isKindOfClass:MPTelemetryServer.class] && !app.apiServer.localListening,
            "mesh switch does not rebuild the server");
    runUntil(0.2, ^{ return NO; });
    mp_shm_close_ro(map);
    return app;
}

static void testColdStart(NSString *path, BOOL diskFirst) {
    OfflineDelegate *app;
    /* Getters autorelease the servers. Look for leftovers once that pool is gone and the app is not. */
    @autoreleasepool { app = coldStart(path, diskFirst); }
    require(!installedHub && !secondHub, "stopped server still retained");
    [app applicationWillTerminate:[NSNotification notificationWithName:NSApplicationWillTerminateNotification object:nil]];
}

static void testFirstRun(void) {
    trace = [NSMutableString string];
    OfflineDelegate *app = [OfflineDelegate new];
    IdleHub *hub = [IdleHub new];
    hub.owner = app;
    LocalQuota *ai = [LocalQuota new];
    ai.disk = dispatch_semaphore_create(0);
    AccountProbe *accounts = [AccountProbe new];
    LocalVps *vps = [LocalVps new];
    [app setValue:[FirstRunPreferences new] forKey:@"settings"];
    [app setValue:ai forKey:@"quota"];
    [app setValue:accounts forKey:@"codexAccounts"];
    [app setValue:vps forKey:@"vps"];
    [app setValue:[LocalMesh new] forKey:@"tailscale"];
    [app startServicesWithServer:(MPTelemetryServer *)hub];
    [app stopPreUIBackgroundEngine];
    require(!hub.starts && !accounts.reads && [trace isEqual:@"mesh "], "first run reads optional caches or opens HTTP");
    hub.onRequestVpsRefresh();
    runUntil(0.05, ^{ return NO; });
    require(!vps.manual && !vps.automatic, "VPS opt-out bypassed by HTTP");
    [app setValue:[LocalPreferences new] forKey:@"settings"];
    [app settingsChanged:@"showAIQuota"];
    [app settingsChanged:@"showVpsTraffic"];
    require(accounts.reads == 1 && [trace isEqual:@"mesh quota vps "], "opt-in must work without a relaunch");
    dispatch_semaphore_signal(ai.disk);
    require(runUntil(5, ^{ return (BOOL)ai->sample.claude.available; }), "opted-in quota did not arrive");
    [app applicationWillTerminate:[NSNotification notificationWithName:NSApplicationWillTerminateNotification object:nil]];
    puts("PASS first run skips HTTP, account and VPS caches until opt-in");
}

/* The user's limits hold from the first tick, not from the first background poll. */
static void testAlertLimits(const char *home) {
    NSString *policy = MPAlertPolicyPath();
    if (!getenv("CFFIXED_USER_HOME") || ![policy hasPrefix:[NSString stringWithUTF8String:home]]) {
        puts("SKIP alert limits: no private home");
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:policy.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    require([fm createFileAtPath:policy contents:[@"{\"alerts\":{\"disk_warn_gb\":7,\"uptime_warn_days\":99}}" dataUsingEncoding:NSUTF8StringEncoding]
                      attributes:@{NSFilePosixPermissions: @0600}], "alert policy fixture");
    OfflineDelegate *app = [OfflineDelegate new];
    [app setValue:[LocalPreferences new] forKey:@"settings"];
    [app setupAlerts];
    mp_alert_limits_t limits = ((MPAlertManager *)[app valueForKey:@"alerts"]).limits;
    require(limits.disk_warn_gb == 7 && limits.uptime_warn_days == 99, "alert limits not loaded with the manager");
    dispatch_source_cancel([app valueForKey:@"nasTimer"]);
    dispatch_sync([app valueForKey:@"nasQueue"], ^{});
    [fm removeItemAtPath:policy error:NULL];
    puts("PASS alert limits read before the first tick");
}

int main(void) {
    @autoreleasepool {
        const char *home = getenv("HOME");
        char scratch[PATH_MAX];
        require(home && home[0] == '/' && snprintf(scratch,sizeof(scratch),"%s/fixture-XXXXXXXX",home) < PATH_MAX &&
                mkdtemp(scratch) && !setenv("HOME",scratch,1), "private test home");
        NSString *path = [[NSString stringWithUTF8String:scratch] stringByAppendingPathComponent:@".cache/macpulse/telemetry.shm"];
        testAlertLimits(home);
        @autoreleasepool { testFirstRun(); }
        @autoreleasepool { testColdStart(path, YES); }
        @autoreleasepool { testColdStart(path, NO); }
        puts("PASS MF-06 engine+SHM -> HTTP -> caches, hung disk blocks neither launch nor handoff, one push per sample");
        OfflineDelegate *app = [OfflineDelegate new];
        LocalQuota *ai = [LocalQuota new];
        fillPools(&ai->sample, 19);
        LocalVps *vps = [LocalVps new];
        LocalMesh *mesh = [LocalMesh new];
        IdleHub *hub = [IdleHub new];
        hub.owner = app;
        [app setValue:[LocalPreferences new] forKey:@"settings"];
        [app setValue:ai forKey:@"quota"];
        [app setValue:vps forKey:@"vps"];
        [app setValue:mesh forKey:@"tailscale"];
        [app setValue:hub forKey:@"apiServer"];
        mp_engine_init(&g_engine);
        [app setValue:@YES forKey:@"engineReady"];
        [app startBackgroundSampling];
        const void *map = mp_shm_open_ro(path.fileSystemRepresentation);
        require(map != NULL, "isolated SHM mapping");
        uint64_t first = readGen(map, 19);
        require(first == 1, "missing synchronous first frame");
        uint64_t deadline = mp_now_ns() + 5 * MP_NS_PER_SEC;
        while (mp_now_ns() < deadline && readGen(map, 19) == first)
            [NSThread sleepForTimeInterval:0.01];
        dispatch_sync([app valueForKey:@"bgQueue"], ^{
            g_bg_engine.hardware.gpu_available = true;
            g_bg_engine.hardware.gpu_alloc_bytes = 100;
            g_bg_engine.hardware.nvme_available = true;
            g_bg_engine.hardware.nvme_read_bps = 200;
            g_bg_engine.hardware.footprint_available = true;
            g_bg_engine.hardware.top_proc_phys_footprint = 300;
        });
        [app stopPreUIBackgroundEngine];
        uint64_t background = readGen(map, 19);
        require(background > first && hub.preUI == 1 && !hub.postUI, "SHM gated behind idle HTTP hub");
        require(hub.vpsChecks > 0 && !vps.automatic, "pre-UI VPS demand gate");
        [NSApplication sharedApplication];
        [app setupWidget];
        MPWidgetController *widget = [app valueForKey:@"widget"];
        [widget showIfEnabled];
        require(!widget.dashboardView, "hidden launch allocated dashboard");
        [app setupQuotaMonitor];
        [app setupTelemetryServer];
        require(readGen(map,19) == background + 1 && hub.postUI == 1, "initial UI frame");
        mp_shm_slot_t initial;
        require(!mp_shm_read_slot(map, &initial, NULL) && initial.gpu_alloc_bytes == 100 &&
                initial.nvme_read_bps == 200 && initial.top_proc_phys_footprint == 300,
                "first UI snapshot lost pre-UI hardware");
        [app setValue:@2 forKey:@"lastDrawerFootprintNs"];
        mp_hardware_t older = g_engine.hardware;
        older.gpu_alloc_bytes = 101;
        older.top_proc_phys_footprint = 250;
        [app publishHardware:older footprintAt:1];
        require(g_engine.hardware.gpu_alloc_bytes == 101 && g_engine.hardware.top_proc_phys_footprint == 300,
                "old hardware cache overwrote newer drawer footprint");
        [app publishHardware:older footprintAt:3];
        require(g_engine.hardware.top_proc_phys_footprint == 250, "fresh footprint not accepted");
        puts("PASS E1 pre-UI hardware continuity, cache freshness across drawer updates");
        ai->sample.claude.primary_used_pct = 66;
        ai->sample.agy_gemini.primary_used_pct = 67;
        ai->sample.agy_3p.secondary_used_pct = 68;
        ai.onUpdate(ai.quota);
        [app tick];
        uint64_t foreground = readGen(map,66);
        require(foreground == background + 2 && hub.postUI == 1, "hidden tick must publish SHM only");
        require(ai.agy == 1 && !ai.automatic, "hidden tick leaves the AGY period to the monitor");

        for (unsigned i=1; i<=2; i++) @autoreleasepool {
            vps->sample.node_count = i + 1;
            mesh->sample.available = true;
            mesh->sample.online_peers = i;
            mesh->sample.total_peers = 7;
            [widget createPanel];
            MPDashboardView *view = widget.dashboardView;
            require(view && !view.window.visible && view.onRefreshAIQuota && view.onRefreshVpsQuota &&
                    view.onOpenDiskScanner && view.onExpandedSectionChange, "missing production hook");
            view.onRefreshAIQuota();
            view.onRefreshVpsQuota();
            view.onOpenDiskScanner(@"/");
            [view setSection:MPExpandSectionSettings];
            require(ai.manual == i && vps.manual == i && app.scans == i && app.sections == i,
                    "stale or duplicate callbacks");
            CATextLayer *api = [view valueForKey:@"apiStatusLabel"];
            CATextLayer *title = [view valueForKey:@"title"];
            require([title.string length] && [[view valueForKey:@"hasAIQuota"] boolValue] &&
                    [[view valueForKey:@"vpsRowCount"] unsignedIntValue] == i+1 &&
                    [api.string containsString:[NSString stringWithFormat:@"TS %u/7",i]] &&
                    [api.string containsString:@"已关闭"],
                    "engine, AI, VPS or mesh state missing on creation");
            hub.localListening = YES;
            [app pushTailscaleStatusToViews];
            require([api.string containsString:@"运行中"], "dashboard did not reflect apiServer.localListening");
            hub.localListening = NO;
            [widget discardHiddenPanel];
        }
        [app startHardwareSampling];
        [app resolveMountedMedia];
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:2.65]];
        require(readGen(map,66) == foreground, "pre-UI timer still writing after handoff");
        // Hidden tick with active HTTP client within 90s refreshes both VPS and AI quota.
        hub.simulateRecentClient = YES;
        NSUInteger vpsAutoBefore = vps.automatic, aiAutoBefore = ai.automatic;
        [app tick];
        hub.simulateRecentClient = NO;
        require(vps.automatic == vpsAutoBefore + 1 && ai.automatic == aiAutoBefore + 1,
                "hidden tick with recent API clients did not refresh VPS and AI quota");
        require([app applicationShouldTerminate:NSApp] == NSTerminateNow,
                "idle app should terminate immediately");
        require(g_engine.hardware.footprint_available, "background hardware delivery");
        [app tick];
        mp_shm_slot_t hw;
        int hwStale=1;
        int hwRC = mp_shm_read_slot(map, &hw, &hwStale);
        require(!hwRC && !hwStale && hw.footprint_available &&
                hw.top_proc_phys_footprint == g_engine.hardware.top_proc_phys_footprint &&
                hw.gpu_alloc_bytes == g_engine.hardware.gpu_alloc_bytes &&
                hw.nvme_write_bps == g_engine.hardware.nvme_write_bps, "async hardware -> hidden SHM");
        puts("PASS E1 hardware queue -> main -> hidden SHM, AGY primary/secondary intact");
        [app applicationWillTerminate:[NSNotification notificationWithName:NSApplicationWillTerminateNotification object:NSApp]];
        int stale = 0;
        mp_shm_slot_t final;
        int rc = mp_shm_read_slot(map, &final, &stale);
        require(rc == 0 && stale, "closed writer not stale");
        mp_shm_close_ro(map);
        printf("PASS L-03 idle HTTP, pre-UI first=%llu timer=%llu -> main hidden=%llu, no late writes, VPS auto=0\n",
               (unsigned long long)first, (unsigned long long)background, (unsigned long long)foreground);
        puts("PASS H-02 production setupWidget 4/4 callbacks twice, settings+engine+AI+VPS+Tailscale restored");
    }
    return 0;
}
