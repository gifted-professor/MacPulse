/*
 * MacPulse v2 — app coordinator.
 *
 *  - Primary mp_engine_t lives in static storage and is touched ONLY on the
 *    main thread (mp_core is intentionally unsynchronised).
 *  - One GCD timer (20% leeway). When neither the desktop widget nor the
 *    popover is visible, steady ticks keep the SHM reader fresh, with a
 *    strcmp-guarded menu bar title update: zero dashboard work.
 *  - Process scanning runs on a lazily created secondary engine on a serial
 *    utility queue: every 3.5 s while a CPU/Memory drawer is open on a visible
 *    surface, every 15 s while the machine is busy, and otherwise not at all.
 *    Other users' processes come from /bin/ps, only with a drawer open or when
 *    the scan leaves 60% of a core unexplained.
 *  - SMB capacity is read from cached mount records on its own background
 *    queue. Neither it nor the notifications ever touch a network path.
 *  - Thermal / mount / power-source changes are event driven.
 *  - v2.1 AI quota: cached numbers as soon as a reader queue has them, one
 *    non-blocking refresh ~600 ms after launch, then every 300 s only while the
 *    card is enabled AND the widget or popover is visible (timer is torn down
 *    otherwise).
 *  - v4.3.1 launch order: monitors and queues, engines and the first SHM frame,
 *    HTTP, AppKit. Cache files are read on queues nobody waits for, because
 *    ~/.claude may live on an external disk. Monitor numbers have one way out:
 *    worker -> HTTP and (before launch, on _bgQueue) SHM, main -> views and SHM.
 */
#import <AppKit/AppKit.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#include <notify.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <signal.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>
#include <math.h>
#include <malloc/malloc.h>

#import "MPSettings.h"
#import "MPDashboardView.h"
#import "MPWidgetController.h"
#import "MPQuotaMonitor.h"
#import "MPCodexAccountManager.h"
#import "MPVpsMonitor.h"
#import "MPTailscaleMonitor.h"
#import "MPTelemetryServer.h"
#import "MPAlertManager.h"
#import "MPJSONTask.h"
#import "MPNetVolumes.h"
#import "MPProcInspector.h"
#import "MPDiskScanWindowController.h"
#import "MPComputeSharing.h"
#include "../core/mp_core.h"
#include "../core/mp_hardware.h"
#include "../core/mp_shm.h"

static NSString *const kMPBundleID = @"com.giftedprofessor.macpulse";

#define MP_NS_PER_SEC         1000000000ull
#define MP_VOLUME_PERIOD_NS   (10ull * MP_NS_PER_SEC)
#define MP_NICLIST_PERIOD_NS  (30ull * MP_NS_PER_SEC)
#define MP_PURGE_PERIOD_NS    (60ull * MP_NS_PER_SEC)
#define MP_PROC_PERIOD_NS     3500000000ull
#define MP_WATCH_PERIOD_NS    (15ull * MP_NS_PER_SEC)
#define MP_PS_MIN_INTERVAL_NS (3ull * MP_NS_PER_SEC)
#define MP_NET_PERIOD_NS      (20ull * MP_NS_PER_SEC)
#define MP_APFS_PERIOD_NS     (300ull * MP_NS_PER_SEC)
#define MP_APFS_TIGHT_NS      (60ull * MP_NS_PER_SEC)   /* while the root volume is short of space */
#define MP_WS_PROBE_PERIOD_NS (600ull * MP_NS_PER_SEC)

/* Publish the level and its issue masks from the same engine snapshot. */
static void MPPublishTelemetry(mp_shm_writer_t *writer, const mp_engine_t *engine,
                               const mp_shm_quotas_t *quotas) {
    if (!writer) return;
    mp_health_t health;
    mp_compute_health(engine, &health);
    mp_shm_write_health_slot(writer, engine, &health, quotas);
}

/* Primary engine: static storage, main thread only. */
static mp_engine_t g_engine;
/* Pre-UI background engine: touched ONLY on _bgQueue before applicationDidFinishLaunching. */
static mp_engine_t g_bg_engine;
/* Secondary process engine: touched ONLY on the proc serial queue. */
static mp_engine_t *g_proc_engine;
static mp_roster_t *g_proc_roster;
static uint64_t g_proc_last_ps_ns;

typedef NS_ENUM(int, MPSamplerMode) { MPSamplerOff, MPSamplerWatch, MPSamplerDrawer };

static inline uint64_t mp_now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }
/* Matches mp_hardware.c's CLOCK_UPTIME_RAW stamp domain for footprint_ns. */
static inline uint64_t mp_uptime_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void mp_sigterm_noop(int sig) { (void)sig; }

/* Launch stages in ms since main(), logged once so a slow start names its cause. Main thread only. */
static uint64_t g_launch_ns;
static char g_launch_log[160];
static void mp_launch_mark(const char *stage) {
    size_t n = strlen(g_launch_log);
    snprintf(g_launch_log + n, sizeof g_launch_log - n, " %s=%llu", stage, (mp_now_ns() - g_launch_ns) / 1000000ull);
}

/* Return free magazine pages to the OS (startup / transient fragmentation).
 * Runs off the main thread on a background-QoS queue. */
static void mp_pressure_relief_async(uint64_t delay_ms) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay_ms * NSEC_PER_MSEC)),
                   dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        malloc_zone_pressure_relief(NULL, 0);
    });
}

/* ------------------------------------------------------------------------ */
/* IOKit power source                                                        */
/* ------------------------------------------------------------------------ */
static bool mp_read_battery(mp_battery_t *out) {
    memset(out, 0, sizeof *out);
    out->time_remaining_min = -1;
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return false;
    CFArrayRef list = IOPSCopyPowerSourcesList(info);
    if (!list) { CFRelease(info); return false; }

    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef d = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
        if (!d) continue;
        CFStringRef type = CFDictionaryGetValue(d, CFSTR(kIOPSTypeKey));
        if (!type || CFStringCompare(type, CFSTR(kIOPSInternalBatteryType), 0) != kCFCompareEqualTo) continue;

        int cur = 0, max = 0, tte = -1;
        CFNumberRef num = CFDictionaryGetValue(d, CFSTR(kIOPSCurrentCapacityKey));
        if (num) CFNumberGetValue(num, kCFNumberIntType, &cur);
        num = CFDictionaryGetValue(d, CFSTR(kIOPSMaxCapacityKey));
        if (num) CFNumberGetValue(num, kCFNumberIntType, &max);
        num = CFDictionaryGetValue(d, CFSTR(kIOPSTimeToEmptyKey));
        if (num) CFNumberGetValue(num, kCFNumberIntType, &tte);
        CFBooleanRef charging = CFDictionaryGetValue(d, CFSTR(kIOPSIsChargingKey));
        CFStringRef state = CFDictionaryGetValue(d, CFSTR(kIOPSPowerSourceStateKey));

        out->present = true;
        out->percent = max > 0 ? (int32_t)lround((double)cur * 100.0 / (double)max) : cur;
        out->charging = charging ? CFBooleanGetValue(charging) : false;
        out->plugged_in = state && CFStringCompare(state, CFSTR(kIOPSACPowerValue), 0) == kCFCompareEqualTo;
        out->time_remaining_min = tte;
        break;
    }
    CFRelease(list);
    CFRelease(info);
    return out->present;
}

static void mp_power_source_changed(void *context) {
    /* Delivered on the main run loop. */
    mp_battery_t b;
    mp_read_battery(&b);
    mp_set_battery_state(&g_engine, &b);
}

/* ------------------------------------------------------------------------ */
/* App delegate                                                              */
/* ------------------------------------------------------------------------ */
@interface MPAppDelegate : NSObject <NSApplicationDelegate, NSPopoverDelegate, NSMenuDelegate>
@property (atomic, strong) MPTelemetryServer *apiServer;
@end

static mp_shm_quota_t MPSharedQuota(mp_provider_quota_t q) {
    return (mp_shm_quota_t) {
        .available = q.available, .stale = q.stale, .used_pct = q.primary_used_pct,
        .secondary_used_pct = q.secondary_used_pct, .reset_time = q.primary_resets_at,
        .secondary_reset_time = q.secondary_resets_at, .has_secondary = q.has_secondary,
        .window_mins = q.primary_window_mins > 0 ? (uint32_t)q.primary_window_mins : 0
    };
}

static mp_shm_quotas_t MPSharedPools(const mp_ai_quota_t *q) {
    return (mp_shm_quotas_t){MPSharedQuota(q->claude), MPSharedQuota(q->codex),
                             MPSharedQuota(q->agy_gemini), MPSharedQuota(q->agy_3p)};
}

@implementation MPAppDelegate {
    mp_shm_writer_t *_shm;
    mp_shm_quotas_t _sharedQuota; // _bgQueue's until the engine barrier, then main's

    /* Newest monitor numbers. The lock keeps a worker's push and a server swap in order,
     * so a replaced server never misses one. */
    os_unfair_lock _hubLock;
    mp_ai_quota_t _hubQuota;
    mp_vps_quota_t _hubVps;
    mp_ts_state_t _hubMesh;
    _Atomic bool _quotaLogged;
    int _networkToken;

    BOOL _engineReady;
    MPSettings *_settings;
    MPWidgetController *_widget;

    NSStatusItem *_statusItem;
    NSImage *_statusImages[3];
    int _prevStatusLevel;
    char _prevTitle[64];
    char _prevTip[1200];

    NSPopover *_popover;
    MPDashboardView *_popoverView;

    dispatch_source_t _timer;
    dispatch_queue_t _hardwareQueue;
    dispatch_source_t _hardwareTimer;
    mp_hardware_sampler_t _hardwareState;   // hardwareQueue only
    uint64_t _lastVolumeNs;
    uint64_t _lastNicNs;
    uint64_t _lastPurgeNs;
    uint64_t _lastApfsNs;
    BOOL _purgeInFlight;
    BOOL _widgetWasVisible;
    uint64_t _lastVisibleNs;

    dispatch_queue_t _procQueue;
    dispatch_source_t _procTimer;
    uint64_t _procGeneration;
    uint64_t _lastDrawerFootprintNs;       // main queue, CLOCK_UPTIME_RAW
    MPSamplerMode _samplerMode;
    _Atomic bool _samplerDrawer;
    BOOL _loadWatch;
    unsigned _loadTicks;

    dispatch_queue_t _nasQueue;
    dispatch_source_t _nasTimer;
    mp_net_volume_t _netVolumes[MP_NET_MAX_VOLUMES];
    uint32_t _netCount;
    MPAlertManager *_alerts;
    NSTask *_digestTask;
    uint64_t _lastDigestNs;
    uint64_t _windowServerBytes, _lastWindowServerNs;
    char _topProcess[112];

    CFRunLoopSourceRef _powerSource;

    MPQuotaMonitor *_quota;
    dispatch_source_t _quotaTimer;

    MPCodexAccountManager *_codexAccounts;
    NSMenu *_widgetContextMenu;

    MPVpsMonitor *_vps;
    dispatch_source_t _vpsTimer;

    MPTailscaleMonitor *_tailscale;
    dispatch_source_t _tsTimer;

    dispatch_queue_t _sigQueue;
    dispatch_source_t _termSource;
    dispatch_queue_t _bgQueue;
    dispatch_source_t _bgApiTimer;
    BOOL _bgEngineReady;
    _Atomic bool _uiLaunched;
    _Atomic bool _terminatingBySignal;
    int64_t _bgLastTsAt;
    int64_t _bgLastVpsAt;

    MPDiskScanWindowController *_diskScanner;
    MPComputeSharing *_computeSharing;     // menu items hold their target weakly
}

#pragma mark - Launch

- (instancetype)init {
    if ((self = [super init])) {
        _hubLock = OS_UNFAIR_LOCK_INIT;
        _networkToken = NOTIFY_TOKEN_INVALID;
        /* Exists before any server, monitor or timer that could look for it. */
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _bgQueue = dispatch_queue_create("com.giftedprofessor.macpulse.bgapi", attr);
    }
    return self;
}

/* The handler asks for the current server: a captured one would be kept, and stopped, after a replacement. */
- (void)installTerminationHandlerForServer:(MPTelemetryServer *)server {
    if (!self.apiServer) self.apiServer = server;
    _sigQueue = dispatch_queue_create("com.giftedprofessor.macpulse.signal", DISPATCH_QUEUE_SERIAL);
    _termSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, _sigQueue);
    if (!_termSource) {
        signal(SIGTERM, SIG_DFL);
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_termSource, ^{
        MPAppDelegate *s = weakSelf;
        if (!s || !atomic_load(&s->_uiLaunched)) {
            [s.apiServer stop];
            _Exit(0);  // Never wait for AppKit or run atexit during pre-UI startup.
        }
        atomic_store(&s->_terminatingBySignal, true);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), s->_sigQueue, ^{
            _Exit(0);
        });
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
    });
    dispatch_resume(_termSource);
}

- (void)wireAPIServerCallbacks:(MPTelemetryServer *)server {
    if (!server) return;
    __weak __typeof__(self) weakSelf = self;
    server.onRequestVpsRefresh = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            MPAppDelegate *s = weakSelf;
            if (s && s->_settings.showVpsTraffic) [s->_vps refreshIfStale:YES];
        });
    };
    server.onEnsureFreshTelemetry = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        if (atomic_load(&s->_uiLaunched)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!s->_engineReady) return;
                mp_tick(&g_engine, MP_SAMPLE_STEADY);
                mp_sample_clusters(&g_engine);
                MPPublishTelemetry(s->_shm, &g_engine, &s->_sharedQuota);
                [s.apiServer updateEngineSnapshot:&g_engine];
            });
        } else if (s->_bgQueue) {
            dispatch_async(s->_bgQueue, ^{
                if (!s->_bgEngineReady) return;
                mp_tick(&g_bg_engine, MP_SAMPLE_STEADY);
                mp_sample_clusters(&g_bg_engine);
                MPPublishTelemetry(s->_shm, &g_bg_engine, &s->_sharedQuota);
                [s.apiServer updateEngineSnapshot:&g_bg_engine];
            });
        }
    };
}

#pragma mark - One way out for monitor numbers

/* Any thread. Called once per finished sample, never for a "refreshing" state. */
- (void)publishQuota:(const mp_ai_quota_t *)q {
    os_unfair_lock_lock(&_hubLock);
    _hubQuota = *q;
    [self.apiServer updateAIQuotaSnapshot:q];
    os_unfair_lock_unlock(&_hubLock);
    /* Blocks queued before the engine barrier still run. Later ones find no engine, and by then the
     * same numbers are on their way to showQuota: on the main queue. */
    const mp_shm_quotas_t pools = MPSharedPools(q);
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_bgQueue, ^{
        MPAppDelegate *s = weakSelf;
        if (!s || !s->_bgEngineReady) return;
        s->_sharedQuota = pools;
        MPPublishTelemetry(s->_shm, &g_bg_engine, &s->_sharedQuota);
    });
    if (g_launch_ns && !atomic_exchange(&_quotaLogged, true))
        NSLog(@"MacPulse 启动：额度首次到达 %llu ms", (mp_now_ns() - g_launch_ns) / 1000000ull);
}

- (void)publishVps:(const mp_vps_quota_t *)q {
    os_unfair_lock_lock(&_hubLock);
    _hubVps = *q;
    [self.apiServer updateVpsQuotaSnapshot:q];
    os_unfair_lock_unlock(&_hubLock);
}

- (void)publishMesh:(const mp_ts_state_t *)ts {
    os_unfair_lock_lock(&_hubLock);
    _hubMesh = *ts;
    [self.apiServer updateTailscaleSnapshot:ts];
    os_unfair_lock_unlock(&_hubLock);
}

/* Makes a server current and gives it what the previous one had. */
- (void)adoptServer:(MPTelemetryServer *)next {
    os_unfair_lock_lock(&_hubLock);
    [next updateAIQuotaSnapshot:&_hubQuota];
    [next updateVpsQuotaSnapshot:&_hubVps];
    [next updateTailscaleSnapshot:&_hubMesh];
    self.apiServer = next;
    os_unfair_lock_unlock(&_hubLock);
}

/* Main thread. The next tick, at most one refresh interval away, carries it to SHM. */
- (void)showQuota:(const mp_ai_quota_t *)q {
    if (!_engineReady) return;
    _sharedQuota = MPSharedPools(q);
    /* Widget always receives the snapshot (cheap strcmp path) so it is
     * already current when it becomes visible again. */
    [_widget.dashboardView updateAIQuota:q animated:_widget.isActuallyVisible];
    if ([self popoverVisible]) [_popoverView updateAIQuota:q animated:YES];
}

- (void)startAPIServerWithRetry:(MPTelemetryServer *)server
                      wantLocal:(BOOL)wantLocal
               remainingRetries:(int)retries {
    if (!server) return;
    [server start];
    if (self.apiServer != server) { /* replaced while this retry was on its way */
        [server stop];
        return;
    }
    BOOL localReady = !wantLocal || ([server respondsToSelector:@selector(localListening)] && server.localListening);
    if (localReady) return;
    if (retries <= 0) {
        NSLog(@"MacPulse HTTP API 启动失败：127.0.0.1:%u 无法监听（端口可能被占用）", (unsigned)server.port);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.apiServer == server) [self pushTailscaleStatusToViews];
        });
        return;
    }
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        MPAppDelegate *s = weakSelf;
        if (!s || s.apiServer != server) return;
        [s startAPIServerWithRetry:server wantLocal:wantLocal remainingRetries:retries - 1];
        if ([server respondsToSelector:@selector(localListening)] && server.localListening) {
            dispatch_async(dispatch_get_main_queue(), ^{
                MPAppDelegate *m = weakSelf;
                if (m && m.apiServer == server) [m pushTailscaleStatusToViews];
            });
        }
    });
}

- (void)reconfigureAPIServer {
    MPTelemetryServer *old = self.apiServer;
    uint16_t port = old ? old.port : MP_TELEMETRY_DEFAULT_PORT;
    NSString *apiToken = [[NSUserDefaults standardUserDefaults] stringForKey:@"apiToken"];
    MPTelemetryServer *next = [[MPTelemetryServer alloc] initWithPort:port
                                                          enableLocal:_settings.enableLocalAPI
                                                      enableTailscale:_settings.enableTailscaleAPI
                                                          bearerToken:apiToken];
    [self wireAPIServerCallbacks:next];
    if (_engineReady) [next updateEngineSnapshot:&g_engine];
    [self adoptServer:next];
    [old stop];  /* releases the port, a late retry of the old server sees the new one and gives up */
    if (_settings.enableLocalAPI || _settings.enableTailscaleAPI) {
        [self startAPIServerWithRetry:next wantLocal:_settings.enableLocalAPI remainingRetries:3];
    }
    [self pushTailscaleStatusToViews];
    [self scheduleTailscaleStatusPush];
}

- (BOOL)apiServerLocalListening {
    MPTelemetryServer *srv = self.apiServer;
    return [srv respondsToSelector:@selector(localListening)] && srv.localListening;
}

- (BOOL)apiServerTailscaleListening {
    MPTelemetryServer *srv = self.apiServer;
    return [srv respondsToSelector:@selector(tailscaleListening)] && srv.tailscaleListening;
}

- (void)scheduleTailscaleStatusPush {
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [weakSelf pushTailscaleStatusToViews];
    });
}

- (BOOL)startCoreServices {
    /* Single-instance guard before [app run] and HIToolbox init. */
    pid_t me = [NSProcessInfo processInfo].processIdentifier;
    for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:kMPBundleID]) {
        if (app.terminated) continue;
        if (app.processIdentifier != me) {
            [app activateWithOptions:0];
            return NO;
        }
    }

    _prevStatusLevel = -1;
    _prevTitle[0] = '\x01';
    _settings = [MPSettings shared];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSInteger cfgPort = [ud integerForKey:@"apiPort"];
    uint16_t port = (cfgPort >= 1024 && cfgPort <= 65535) ? (uint16_t)cfgPort : MP_TELEMETRY_DEFAULT_PORT;
    NSString *apiToken = [ud stringForKey:@"apiToken"];
    MPTelemetryServer *server = [[MPTelemetryServer alloc] initWithPort:port
                                                            enableLocal:_settings.enableLocalAPI
                                                        enableTailscale:_settings.enableTailscaleAPI
                                                            bearerToken:apiToken];
    _quota = [[MPQuotaMonitor alloc] init];
    _codexAccounts = [[MPCodexAccountManager alloc] init];
    _vps = [[MPVpsMonitor alloc] init];
    _tailscale = [[MPTailscaleMonitor alloc] init];
    [self startServicesWithServer:server];
    return YES;
}

/* Settings and monitors exist. From here on every object is in place before another thread can ask
 * for it: the server accepts its first request after the engines, the SHM frame and all callbacks.
 * Nothing on this path reads a cache file. */
- (void)startServicesWithServer:(MPTelemetryServer *)server {
    [self adoptServer:server];
    [self installTerminationHandlerForServer:server];

    mp_engine_init(&g_engine);
    _engineReady = YES;
    mp_set_thermal_state(&g_engine, (mp_thermal_t)[NSProcessInfo processInfo].thermalState);
    mp_battery_t batt;
    if (mp_read_battery(&batt)) mp_set_battery_state(&g_engine, &batt);
    mp_launch_mark("engine");

    [self startBackgroundSampling];
    mp_launch_mark("shm");

    [self wireAPIServerCallbacks:server];
    if (_settings.enableLocalAPI || _settings.enableTailscaleAPI) {
        [self startAPIServerWithRetry:server wantLocal:_settings.enableLocalAPI remainingRetries:3];
    }
    mp_launch_mark("http");

    /* Each on a queue of its own. Whatever they find goes the way of every other sample. */
    if (_settings.showAIQuota) {
        [_quota loadCachedAsync];
        [_codexAccounts loadCachedAsync];
    }
    if (_settings.showVpsTraffic) [_vps loadCachedAsync];
    [_tailscale loadCachedAsync];
    [self startHardwareSampling];
}

- (void)publishHardware:(mp_hardware_t)sample footprintAt:(uint64_t)stamp {
    if (!_engineReady) return;
    // The numeric sampler caches its maximum for ten seconds. A newer
    // process drawer result must survive intervening 2 s GPU updates.
    if (_lastDrawerFootprintNs > stamp) {
        sample.footprint_available = g_engine.hardware.footprint_available;
        sample.top_proc_phys_footprint = g_engine.hardware.top_proc_phys_footprint;
    }
    BOOL readinessChanged = sample.gpu_available != g_engine.hardware.gpu_available ||
        sample.nvme_available != g_engine.hardware.nvme_available ||
        sample.footprint_available != g_engine.hardware.footprint_available;
    g_engine.hardware = sample;
    if (readinessChanged) [self.apiServer updateEngineSnapshot:&g_engine];
}

- (void)startHardwareSampling {
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    _hardwareQueue = dispatch_queue_create("com.giftedprofessor.macpulse.hardware", attr);
    _hardwareTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _hardwareQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_hardwareTimer, ^{
        @autoreleasepool {
            typeof(self) s = weakSelf;
            if (!s) return;
            mp_hardware_t sample = mp_sample_hardware(&s->_hardwareState);
            // Neither engine is read or mutated on the IOKit queue.
            if (!atomic_load(&s->_uiLaunched)) {
                dispatch_async(s->_bgQueue, ^{
                    if (s->_bgEngineReady) g_bg_engine.hardware = sample;
                });
                return;
            }
            uint64_t footprintAt = s->_hardwareState.footprint_ns;
            dispatch_async(dispatch_get_main_queue(), ^{
                [s publishHardware:sample footprintAt:footprintAt];
            });
        }
    });
    dispatch_source_set_timer(_hardwareTimer, DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    dispatch_resume(_hardwareTimer);
}

- (void)resolveMountedMedia {
    // Copy the identifiers while still on main. A device can disappear or
    // get a different mount path while the registry lookup is running.
    __weak typeof(self) weakSelf = self;
    for (uint32_t i=0; i<g_engine.volume_count; ++i) {
        mp_volume_t v = g_engine.volumes[i];
        if (!v.bsd_name[0]) continue;
        dispatch_async(_hardwareQueue, ^{
            bool internal = false;
            if (!mp_media_is_internal(v.bsd_name, &internal)) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) s = weakSelf;
                if (!s || !s->_engineReady || !mp_set_volume_internal(&g_engine, v.path, v.bsd_name, internal)) return;
                [s.apiServer updateEngineSnapshot:&g_engine];
                [s pushToVisibleViewsAnimated:NO];
            });
        });
    }
}

- (void)startBackgroundSampling {
    _sharedQuota = MPSharedPools(_quota.quota);
    // Before applicationDidFinishLaunching no popover can exist. Capture
    // preferences here so the timer never reads AppKit state off main.
    BOOL wantsWidget = _settings.widgetVisible;
    BOOL wantsVps = _settings.showVpsTraffic;
    __weak __typeof__(self) weakSelf = self;
    _quota.onBackgroundUpdate = ^(const mp_ai_quota_t *q) { [weakSelf publishQuota:q]; };
    _vps.onBackgroundUpdate = ^(const mp_vps_quota_t *q) { [weakSelf publishVps:q]; };
    BOOL initialTsEnabled = _settings.enableTailscaleAPI;
    _tailscale.onBackgroundUpdate = ^(const mp_ts_state_t *ts) {
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s publishMesh:ts];
        NSString *ip = ts->self_ip[0] ? [NSString stringWithUTF8String:ts->self_ip] : @"";
        // Serialize with the handoff. After launch only the main queue reads settings.
        dispatch_async(s->_bgQueue, ^{
            if (s->_bgEngineReady)
                [s.apiServer refreshTailscaleListenerWithIP:ip enabled:initialTsEnabled];
        });
    };

    dispatch_sync(_bgQueue, ^{
        self->_shm = mp_shm_open_writer();
        mp_engine_init(&g_bg_engine);
        self->_bgEngineReady = YES;
        mp_set_thermal_state(&g_bg_engine, (mp_thermal_t)[NSProcessInfo processInfo].thermalState);
        mp_battery_t bgBatt;
        if (mp_read_battery(&bgBatt)) mp_set_battery_state(&g_bg_engine, &bgBatt);
        MPPublishTelemetry(self->_shm, &g_bg_engine, &self->_sharedQuota);
        [self.apiServer updateEngineSnapshot:&g_bg_engine];
    });

    /* Pre-UI background timer keeps the API hub & Tailscale mesh alive even if
     * HIToolbox blocks main-thread launch on an external-drive permission prompt. */
    _bgApiTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _bgQueue);
    dispatch_source_set_event_handler(_bgApiTimer, ^{
        MPAppDelegate *s = weakSelf;
        if (!s || atomic_load(&s->_uiLaunched)) return;
        MPTelemetryServer *srv = s.apiServer;
        int64_t nowSec = (int64_t)time(NULL);
        if (s->_bgLastTsAt == 0 || nowSec - s->_bgLastTsAt >= MP_TS_REFRESH_SEC) {
            s->_bgLastTsAt = nowSec;
            [s->_tailscale refreshIfStale:NO];
        }
        if (wantsVps && (wantsWidget || [srv hasRecentClientsWithinSeconds:90]) &&
            (s->_bgLastVpsAt == 0 || nowSec - s->_bgLastVpsAt >= MP_VPS_AUTO_INTERVAL_SEC)) {
            s->_bgLastVpsAt = nowSec;
            [s->_vps refreshIfStale:NO];
        }
        if (s->_bgEngineReady) {
            mp_engine_reserve_pending(&g_bg_engine);
            uint32_t fl = MP_SAMPLE_STEADY;
            static uint64_t bgTicks = 0;
            if ((++bgTicks % 5) == 0) fl |= MP_SAMPLE_VOLUMES;
            if ((bgTicks % (MP_APFS_PERIOD_NS / (2 * MP_NS_PER_SEC))) == 1) fl |= MP_SAMPLE_APFS_SYS;
            BOOL watched = [srv hasRecentClientsWithinSeconds:15.0];
            mp_tick(&g_bg_engine, fl);
            if (watched) mp_sample_clusters(&g_bg_engine);
            MPPublishTelemetry(s->_shm, &g_bg_engine, &s->_sharedQuota);
            if (watched) [srv updateEngineSnapshot:&g_bg_engine];
        }
    });
    uint64_t bgIv = 2ull * MP_NS_PER_SEC;
    dispatch_source_set_timer(_bgApiTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)), bgIv, bgIv / 5);
    dispatch_resume(_bgApiTimer);
}

- (void)stopPreUIBackgroundEngine {
    atomic_store(&_uiLaunched, true);
    if (_bgApiTimer) {
        dispatch_source_cancel(_bgApiTimer);
        _bgApiTimer = nil;
    }
    if (_bgQueue) {
        __block mp_hardware_t lastHardware = g_engine.hardware;
        dispatch_sync(_bgQueue, ^{
            if (self->_bgEngineReady) {
                lastHardware = g_bg_engine.hardware;
                self->_bgEngineReady = NO;
                mp_engine_destroy(&g_bg_engine);
            }
        });
        g_engine.hardware = lastHardware;
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    if (!_engineReady && ![self startCoreServices]) {
        [NSApp terminate:nil];
        return;
    }
    mp_launch_mark("appkit");
    [self stopPreUIBackgroundEngine];
    mp_launch_mark("handoff");

    if (g_engine.battery.present && !_powerSource) {
        _powerSource = IOPSNotificationCreateRunLoopSource(mp_power_source_changed, NULL);
        if (_powerSource) CFRunLoopAddSource(CFRunLoopGetMain(), _powerSource, kCFRunLoopDefaultMode);
    }
    /* mp_engine_init already captured the initial full snapshot. */
    uint64_t now = mp_now_ns();
    _lastVolumeNs = now;
    _lastNicNs = _lastVisibleNs = now;

    [self setupObservers];
    [self setupWidget];
    [self setupStatusItem];
    [self startTimer];
    [self setupQuotaMonitor];
    [self setupCodexAccountManager];
    [self setupVpsMonitor];
    [self setupTailscaleMonitor];
    [self setupTelemetryServer];
    [self setupAlerts];

    [_widget showIfEnabled];
    [_widget.dashboardView updateWithEngine:&g_engine animated:NO];
    _widgetWasVisible = _widget.isActuallyVisible;
    mp_launch_mark("ui");
    NSLog(@"MacPulse 启动（ms）：%s", g_launch_log);

    __weak __typeof__(self) weakSelf = self;
    /* 280 ms warm-up: CPU / network deltas now span a real window. Force the
     * widget dashboard once even when occluded so the first visible frame
     * already carries CPU %, sparkline, network rate and health summary. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        MPAppDelegate *s = weakSelf; if (!s || !s->_engineReady) return;
        uint64_t t = mp_now_ns();
        mp_tick(&g_engine, MP_SAMPLE_FULL | [s coldFlags:t]);
        mp_sample_clusters(&g_engine);
        MPPublishTelemetry(s->_shm, &g_engine, &s->_sharedQuota);
        s->_lastVolumeNs = t;
        s->_lastNicNs = t;
        [s updateStatusItem];
        [s->_widget.dashboardView updateWithEngine:&g_engine animated:NO];
        if ([s popoverVisible]) [s->_popoverView updateWithEngine:&g_engine animated:NO];
    });
    /* 400 ms: cold APFS purgeable probe for "/" on a low-priority queue. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        MPAppDelegate *s = weakSelf; if (!s || !s->_engineReady) return;
        [s refreshPurgeable:mp_now_ns() initial:YES];
    });
    /* 600 ms: first live AI quota refresh, fully off the main thread. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        if (s->_settings.showAIQuota && (s->_widget.isActuallyVisible || [s popoverVisible])) [s->_quota refreshIfStale:NO];
        else if (s->_settings.showAIQuota) [s->_quota refreshAGYIfStale];
        [s updateQuotaTimer];
    });
    /* 800 ms: first live VPS traffic refresh, fully off the main thread. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(800 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        if (s->_settings.showVpsTraffic && (s->_widget.isActuallyVisible || [s popoverVisible])) [s->_vps refreshIfStale:NO];
        [s updateVpsTimer];
    });
    /* 900 ms: first Tailscale status refresh + periodic 60s timer. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(900 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_tailscale refreshIfStale:NO];
        [s startTailscaleTimer];
    });
    /* 1.5 s: AppKit / CoreServices init + warm-up done -> reclaim fragmentation. */
    mp_pressure_relief_async(1500);

    /* Optional CLI argument for opening the AI Disk Scanner window directly. */
    if ([[NSProcessInfo processInfo].arguments containsObject:@"--open-disk-scanner"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(450 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            [weakSelf openDiskScannerForVolume:@"/"];
        });
    }
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    if (atomic_load(&_terminatingBySignal)) return NSTerminateNow;
    if (!_diskScanner.isExecutingOperation) return NSTerminateNow;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"文件操作正在进行中，确定退出 MacPulse？";
    alert.informativeText = @"当前有正在执行的搬移、卸载或废纸篓操作。立即退出可能中断校验或清理流程，建议等待操作完成后再退出。";
    [alert addButtonWithTitle:@"继续等待"];
    [alert addButtonWithTitle:@"仍要退出"];
    [NSApp activateIgnoringOtherApps:YES];
    NSModalResponse resp = [alert runModal];
    return resp == NSAlertSecondButtonReturn ? NSTerminateNow : NSTerminateCancel;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [_widget flushPendingPosition];
    [_codexAccounts cancelActiveOperations];
    [_diskScanner cancelActiveTasks];
    _diskScanner = nil;
    MPCancelJSONTask(_digestTask);
    _digestTask = nil;
    if (_timer) dispatch_source_cancel(_timer);
    if (_hardwareTimer) { dispatch_source_cancel(_hardwareTimer); _hardwareTimer = nil; }
    if (_quotaTimer) { dispatch_source_cancel(_quotaTimer); _quotaTimer = nil; }
    if (_vpsTimer) { dispatch_source_cancel(_vpsTimer); _vpsTimer = nil; }
    if (_tsTimer) { dispatch_source_cancel(_tsTimer); _tsTimer = nil; }
    if (_networkToken != NOTIFY_TOKEN_INVALID) { notify_cancel(_networkToken); _networkToken = NOTIFY_TOKEN_INVALID; }
    [self stopPreUIBackgroundEngine];
    mp_shm_close_writer(_shm);
    _shm = NULL;
    [self.apiServer stop];
    // The delegate owns the stopped server until exit. In-flight monitor blocks still read it.
    if (_nasTimer) { dispatch_source_cancel(_nasTimer); _nasTimer = nil; }
    [self stopProcSampler];
    if (_procQueue) dispatch_sync(_procQueue, ^{});
    if (_powerSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _powerSource, kCFRunLoopDefaultMode);
        CFRelease(_powerSource);
        _powerSource = NULL;
    }
    if (_engineReady) {
        _engineReady = NO;
        mp_engine_destroy(&g_engine);
    }
}

#pragma mark - Observers

- (void)setupObservers {
    __weak __typeof__(self) weakSelf = self;
    NSOperationQueue *main = [NSOperationQueue mainQueue];

    [[NSNotificationCenter defaultCenter] addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                                                      object:nil
                                                       queue:main
                                                  usingBlock:^(NSNotification *note) {
        mp_set_thermal_state(&g_engine, (mp_thermal_t)[NSProcessInfo processInfo].thermalState);
        [weakSelf updateStatusItem];
        [weakSelf pushToVisibleViewsAnimated:NO];
    }];

    NSNotificationCenter *wsc = [NSWorkspace sharedWorkspace].notificationCenter;
    void (^mountBlock)(NSNotification *) = ^(NSNotification *note) {
        MPAppDelegate *s = weakSelf; if (!s || !s->_engineReady) return;
        mp_tick(&g_engine, MP_SAMPLE_MOUNTLIST | MP_SAMPLE_VOLUMES);
        MPPublishTelemetry(s->_shm, &g_engine, &s->_sharedQuota);
        if (g_engine.mount_needs_growth && mp_engine_reserve_pending(&g_engine)) {
            mp_tick(&g_engine, MP_SAMPLE_MOUNTLIST | MP_SAMPLE_VOLUMES);
            MPPublishTelemetry(s->_shm, &g_engine, &s->_sharedQuota);
        }
        if ([note.name isEqual:NSWorkspaceDidMountNotification]) [s resolveMountedMedia];
        s->_lastVolumeNs = mp_now_ns();
        [s refreshNetVolumes];
        [s updateStatusItem];
        [s pushToVisibleViewsAnimated:NO];
    };
    [wsc addObserverForName:NSWorkspaceDidMountNotification object:nil queue:main usingBlock:mountBlock];
    [wsc addObserverForName:NSWorkspaceDidUnmountNotification object:nil queue:main usingBlock:mountBlock];
    [wsc addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:main usingBlock:^(NSNotification *note) {
        MPAppDelegate *s = weakSelf;
        if (!s) return;
        if (s->_hardwareTimer) {
            dispatch_source_set_timer(s->_hardwareTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        }
        if (s->_hardwareQueue) dispatch_async(s->_hardwareQueue, ^{ s->_hardwareState = (mp_hardware_sampler_t){0}; });
        if (s->_timer) {
            dispatch_source_cancel(s->_timer);
            s->_timer = nil;
        }
    }];
    [wsc addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:main usingBlock:^(NSNotification *note) {
        MPAppDelegate *owner = weakSelf;
        if (!owner || !owner->_engineReady) return;
        mp_reset_rates(&g_engine, MP_SAMPLE_STEADY);
        [owner->_quota systemDidWake];
        [owner startTimer];
        if (owner->_hardwareTimer) {
            dispatch_source_set_timer(owner->_hardwareTimer, DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
        }
        /* Delay only the full probe until Wi-Fi / Clash can re-establish. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MPAppDelegate *s = weakSelf; if (!s || !s->_engineReady) return;
            mp_tick(&g_engine, MP_SAMPLE_FULL | MP_SAMPLE_NICLIST | MP_SAMPLE_MOUNTLIST);
            MPPublishTelemetry(s->_shm, &g_engine, &s->_sharedQuota);
            s->_lastVolumeNs = s->_lastNicNs = mp_now_ns();
            [s updateStatusItem];
            [s pushToVisibleViewsAnimated:NO];
            if (s->_settings.showAIQuota) {
                if (s->_widget.isActuallyVisible || [s popoverVisible]) [s->_quota refreshIfStale:NO];
                [s->_quota refreshAGYIfStale]; /* nothing to do when the line above started a full one */
            }
            if (s->_settings.showVpsTraffic && (s->_widget.isActuallyVisible || [s popoverVisible])) {
                [s->_vps refreshIfStale:NO];
            }
            [s reconnectMesh];
        });
    }];

    /* Interfaces come and go without any sleep: VPN restart, Wi-Fi change. The notice comes in bursts. */
    __block uint64_t burst = 0;
    uint32_t status = notify_register_dispatch("com.apple.system.config.network_change", &_networkToken,
                                               dispatch_get_main_queue(), ^(int token) {
        (void)token;
        uint64_t mine = ++burst;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (mine == burst) [weakSelf reconnectMesh];
        });
    });
    if (status != NOTIFY_STATUS_OK) _networkToken = NOTIFY_TOKEN_INVALID;

    [[NSNotificationCenter defaultCenter] addObserverForName:MPSettingsDidChangeNotification
                                                      object:nil
                                                       queue:main
                                                  usingBlock:^(NSNotification *note) {
        [weakSelf settingsChanged:note.userInfo[@"key"]];
    }];
}

- (void)settingsChanged:(NSString *)key {
    /* Placement / visibility are applied by MPWidgetController's own observer;
     * its onVisibilityChange callback re-evaluates the proc sampler. */
    if ([key isEqualToString:@"refreshInterval"]) [self startTimer];
    if ([key isEqualToString:@"showAIQuota"] || [key isEqualToString:@"aiQuotaPoolMask"]) {
        if (_settings.showAIQuota && [key isEqualToString:@"showAIQuota"]) {
            [_quota loadCachedAsync];
            [_codexAccounts loadCachedAsync];
        }
        BOOL aiEnabled = _settings.showAIQuota && ((_settings.aiQuotaPoolMask & MP_AI_POOL_MASK_ALL) != 0);
        if (aiEnabled && (_widget.isActuallyVisible || [self popoverVisible])) [_quota refreshIfStale:NO];
        [self updateQuotaTimer];
    }
    if ([key isEqualToString:@"showVpsTraffic"]) {
        if (_settings.showVpsTraffic) [_vps loadCachedAsync];
        if (_settings.showVpsTraffic && (_widget.isActuallyVisible || [self popoverVisible])) [_vps refreshIfStale:NO];
        [self updateVpsTimer];
    }
    /* One path for both switches: a server that was never started cannot just open another listener. */
    if ([key isEqualToString:@"enableLocalAPI"] || [key isEqualToString:@"enableTailscaleAPI"]) {
        [self reconfigureAPIServer];
    }
    if ([key isEqualToString:@"enableSystemAlerts"]) {
        _alerts.enabled = _settings.enableSystemAlerts;
        if (_alerts.enabled) [_alerts requestAuthorization];
    }
    _prevTitle[0] = '\x01'; /* force menu bar title re-evaluation */
    [_widget.dashboardView applySettingsAnimated:YES];
    [_popoverView applySettingsAnimated:YES];
    [self updateStatusItem];
}

#pragma mark - Widget

- (void)setupWidget {
    __weak __typeof__(self) weakSelf = self;
    _widget = [[MPWidgetController alloc] initWithSettings:_settings
                                     onToggleDesktopWidget:^{ [weakSelf toggleDesktopWidget]; }
                                                    onQuit:^{ [NSApp terminate:nil]; }];
    _widget.onDashboardCreated = ^(MPDashboardView *dv) {
        [weakSelf bindDashboard:dv];
    };
    void (^prevVis)(BOOL) = _widget.onVisibilityChange;
    _widget.onVisibilityChange = ^(BOOL visible) {
        if (prevVis) prevVis(visible);
        [weakSelf widgetVisibilityChanged:visible];
    };
}

- (void)bindCodexCallbacks:(MPDashboardView *)dv {
    __weak __typeof__(self) weakSelf = self;
    dv.onSwitchCodexAccount = ^(NSString *email) {
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_codexAccounts switchToEmail:email];
    };
    dv.onSwitchNextCodexAccount = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_codexAccounts switchToNextAccount];
    };
    dv.onAddCodexAccount = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_codexAccounts startAddAccount];
    };
    dv.onCancelAddCodexAccount = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_codexAccounts cancelAddAccount];
    };
    dv.onRefreshCodexAccounts = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_codexAccounts refreshAccounts:YES];
    };
}

- (void)bindDashboard:(MPDashboardView *)dv {
    __weak __typeof__(self) weakSelf = self;
    dv.onRefreshAIQuota = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_quota refreshIfStale:YES];
        [s->_codexAccounts refreshAccounts:YES];
    };
    [self bindCodexCallbacks:dv];
    dv.onRefreshVpsQuota = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_vps refreshIfStale:YES];
    };
    dv.onOpenDiskScanner = ^(NSString *volPath) {
        [weakSelf openDiskScannerForVolume:volPath];
    };
    dv.onOpenSoftwareUpdate = ^{ [weakSelf openSoftwareUpdate]; };
    void (^prevSection)(MPExpandSection) = dv.onExpandedSectionChange;
    dv.onExpandedSectionChange = ^(MPExpandSection s) {
        if (prevSection) prevSection(s);
        [weakSelf expandedSectionChanged:s];
    };
    [self bindProcessActions:dv];
    dv.menu = [self widgetContextMenu];   /* right-click; rebuilt each time it opens */
    [dv applySettingsAnimated:NO];
    [dv updateAIQuota:_quota.quota animated:NO];
    if (_codexAccounts) [dv updateCodexAccounts:_codexAccounts.state];
    [dv updateVpsQuota:_vps.quota animated:NO];
    [dv updateTailscaleStatus:_tailscale.state apiPort:self.apiServer.port
                     localAPI:[self apiServerLocalListening] tailscaleAPI:[self apiServerTailscaleListening]];
    [dv updateWithEngine:&g_engine animated:NO];
}

- (void)expandedSectionChanged:(MPExpandSection)section {
    [self updateProcSampler];
    /* The answer may have changed in System Settings since the last look. */
    if (section == MPExpandSectionSettings) [_alerts refreshAuthorization:nil];
    if (section == MPExpandSectionCodex) [_codexAccounts refreshAccounts:NO];
}

- (void)widgetVisibilityChanged:(BOOL)visible {
    BOOL was = _widgetWasVisible;
    _widgetWasVisible = visible;
    if (visible) [self refreshNowAnimated:NO];
    if (visible && _settings.showAIQuota) [_quota refreshIfStale:NO]; /* only if > 300 s old */
    if (visible && _settings.showVpsTraffic) [_vps refreshIfStale:NO]; /* only if > 180 s old */
    [self updateProcSampler];
    [self updateQuotaTimer];
    [self updateVpsTimer];
    if (was && !visible) mp_pressure_relief_async(0); /* transitioned to occluded/hidden */
}

- (void)toggleDesktopWidget {
    BOOL v = !_settings.widgetVisible;
    _settings.widgetVisible = v; /* MPWidgetController observes and shows/hides */
    if (v) [_widget bringToAttention];
}

#pragma mark - Timer

- (void)startTimer {
    double iv = _settings.refreshInterval;
    if (!(iv >= 1.0)) iv = 2.0;
    uint64_t intervalNs = (uint64_t)(iv * (double)NSEC_PER_SEC);
    if (!_timer) {
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        __weak __typeof__(self) weakSelf = self;
        dispatch_source_set_event_handler(_timer, ^{ [weakSelf tick]; });
        dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)intervalNs), intervalNs, intervalNs / 5);
        dispatch_resume(_timer);
    } else {
        dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)intervalNs), intervalNs, intervalNs / 5);
    }
}

/* Preboot, Update and VM change over minutes. Look sooner only when the root
 * volume is short and the answer matters. */
- (uint32_t)coldFlags:(uint64_t)now {
    const mp_volume_t *root = mp_system_volume(&g_engine);
    uint64_t period = root && root->status != MP_HEALTH_GOOD ? MP_APFS_TIGHT_NS : MP_APFS_PERIOD_NS;
    if (_lastApfsNs && now - _lastApfsNs < period) return 0;
    _lastApfsNs = now;
    return MP_SAMPLE_APFS_SYS;
}

- (BOOL)popoverVisible { return _popover != nil && _popover.isShown && _popoverView != nil; }

- (void)tick {
    if (!_engineReady) return;
    mp_engine_reserve_pending(&g_engine);
    BOOL widgetVisible = _widget.isActuallyVisible;
    BOOL popoverVisible = [self popoverVisible];

    if (!widgetVisible && !popoverVisible) {
        /* The menu icon still reflects system volume health while hidden. */
        uint64_t now = mp_now_ns();
        MPTelemetryServer *srv = self.apiServer;
        if ([srv hasRecentClientsWithinSeconds:90.0]) {
            if (_settings.showVpsTraffic) [_vps refreshIfStale:NO];
            if (_settings.showAIQuota) [_quota refreshIfStale:NO];
        }
        if (_settings.showAIQuota) [_quota refreshAGYIfStale]; /* throttles itself to 300 s */
        BOOL apiActive = [srv hasRecentClientsWithinSeconds:15.0];
        uint32_t flags = MP_SAMPLE_STEADY | [self coldFlags:now];
        uint64_t volPeriod = apiActive ? MP_VOLUME_PERIOD_NS : (60 * MP_NS_PER_SEC);
        if (now - _lastVolumeNs >= volPeriod) {
            flags |= MP_SAMPLE_VOLUMES;
            _lastVolumeNs = now;
        }
        mp_tick(&g_engine, flags);
        if (apiActive) mp_sample_clusters(&g_engine);   /* nobody else looks at it now */
        MPPublishTelemetry(_shm, &g_engine, &_sharedQuota);
        [self updateStatusItem];
        [self watchConditions:now];
        if (apiActive) [srv updateEngineSnapshot:&g_engine];
        return;
    }

    uint64_t now = mp_now_ns();
    _lastVisibleNs = now;
    uint32_t flags = MP_SAMPLE_STEADY | [self coldFlags:now];
    if (now - _lastVolumeNs >= MP_VOLUME_PERIOD_NS) { flags |= MP_SAMPLE_VOLUMES; _lastVolumeNs = now; }
    if (now - _lastNicNs >= MP_NICLIST_PERIOD_NS) { flags |= MP_SAMPLE_NICLIST; _lastNicNs = now; }
    mp_tick(&g_engine, flags);
    mp_sample_clusters(&g_engine);
    MPPublishTelemetry(_shm, &g_engine, &_sharedQuota);
    [self updateStatusItem];
    [self watchConditions:now];

    if (widgetVisible) [_widget.dashboardView updateWithEngine:&g_engine animated:YES];
    if (popoverVisible) [_popoverView updateWithEngine:&g_engine animated:YES];
    if ([self.apiServer hasRecentClientsWithinSeconds:15.0]) [self.apiServer updateEngineSnapshot:&g_engine];
    [self maybeRefreshPurgeable:now];
}

- (void)sampleOnReveal:(uint64_t)now {
    uint32_t flags = MP_SAMPLE_FULL | [self coldFlags:now];
    if (now - _lastVisibleNs >= MP_NICLIST_PERIOD_NS) {
        mp_reset_rates(&g_engine, MP_SAMPLE_NETWORK);
        flags |= MP_SAMPLE_NICLIST;
        _lastNicNs = now;
    }
    _lastVisibleNs = _lastVolumeNs = now;
    mp_tick(&g_engine, flags);
    mp_sample_clusters(&g_engine);
    MPPublishTelemetry(_shm, &g_engine, &_sharedQuota);
}

- (void)refreshNowAnimated:(BOOL)animated {
    uint64_t now = mp_now_ns();
    [self sampleOnReveal:now];
    [self updateStatusItem];
    [self pushToVisibleViewsAnimated:animated];
    [self maybeRefreshPurgeable:now];
}

- (void)pushToVisibleViewsAnimated:(BOOL)animated {
    if (_widget.isActuallyVisible) [_widget.dashboardView updateWithEngine:&g_engine animated:animated];
    if ([self popoverVisible]) [_popoverView updateWithEngine:&g_engine animated:animated];
}

#pragma mark - AI quota (v2.1)

- (void)setupQuotaMonitor {
    __weak __typeof__(self) weakSelf = self;
    _quota.onUpdate = ^(const mp_ai_quota_t *q) { [weakSelf showQuota:q]; };
    /* Cached numbers, if the reader was faster than AppKit. */
    [_widget.dashboardView updateAIQuota:_quota.quota animated:NO];
}

- (void)setupCodexAccountManager {
    if (!_codexAccounts) _codexAccounts = [[MPCodexAccountManager alloc] init];
    __weak __typeof__(self) weakSelf = self;
    _codexAccounts.onUpdate = ^(const mp_codex_accounts_t *st) {
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_widget.dashboardView updateCodexAccounts:st];
        if ([s popoverVisible]) [s->_popoverView updateCodexAccounts:st];
    };
    _codexAccounts.onDidSwitchAccount = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_quota refreshCodexAfterSwitch];
    };
    [_widget.dashboardView updateCodexAccounts:_codexAccounts.state];
}

/* 300 s refresh timer exists only while the AI card is enabled and a
 * dashboard surface is on screen. */
- (void)updateQuotaTimer {
    BOOL need = _settings.showAIQuota && ((_settings.aiQuotaPoolMask & MP_AI_POOL_MASK_ALL) != 0) &&
                (_widget.isActuallyVisible || [self popoverVisible]);
    if (need && !_quotaTimer) {
        uint64_t iv = (uint64_t)MP_QUOTA_AUTO_INTERVAL_SEC * NSEC_PER_SEC;
        _quotaTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        __weak __typeof__(self) weakSelf = self;
        dispatch_source_set_event_handler(_quotaTimer, ^{
            MPAppDelegate *s = weakSelf; if (!s) return;
            if (s->_settings.showAIQuota && ((s->_settings.aiQuotaPoolMask & MP_AI_POOL_MASK_ALL) != 0) &&
                (s->_widget.isActuallyVisible || [s popoverVisible])) [s->_quota refreshIfStale:NO];
        });
        dispatch_source_set_timer(_quotaTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)iv), iv, iv / 10);
        dispatch_resume(_quotaTimer);
    } else if (!need && _quotaTimer) {
        dispatch_source_cancel(_quotaTimer);
        _quotaTimer = nil;
    }
}

#pragma mark - VPS traffic (v3.2)

- (void)setupVpsMonitor {
    __weak __typeof__(self) weakSelf = self;
    _vps.onUpdate = ^(const mp_vps_quota_t *q) {
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_widget.dashboardView updateVpsQuota:q animated:s->_widget.isActuallyVisible];
        if ([s popoverVisible]) [s->_popoverView updateVpsQuota:q animated:YES];
    };
    [_widget.dashboardView updateVpsQuota:_vps.quota animated:NO];
}

#pragma mark - Tailscale & Embedded HTTP Hub (v3.3)

- (void)pushTailscaleStatusToViews {
    const mp_ts_state_t *ts = _tailscale.state;
    uint16_t port = self.apiServer.port;
    BOOL localListening = [self apiServerLocalListening];
    BOOL tsListening = [self apiServerTailscaleListening];
    [_widget.dashboardView updateTailscaleStatus:ts
                                         apiPort:port
                                        localAPI:localListening
                                    tailscaleAPI:tsListening];
    if ([self popoverVisible]) {
        [_popoverView updateTailscaleStatus:ts
                                    apiPort:port
                                   localAPI:localListening
                               tailscaleAPI:tsListening];
    }
}

- (void)setupTailscaleMonitor {
    __weak __typeof__(self) weakSelf = self;
    _tailscale.onUpdate = ^(const mp_ts_state_t *ts) {
        MPAppDelegate *s = weakSelf; if (!s) return;
        NSString *ip = ts->self_ip[0] ? [NSString stringWithUTF8String:ts->self_ip] : @"";
        [s.apiServer refreshTailscaleListenerWithIP:ip enabled:s->_settings.enableTailscaleAPI];
        [s pushTailscaleStatusToViews];
        [s scheduleTailscaleStatusPush];
    };
    [self pushTailscaleStatusToViews];
}

/* After sleep or an interface change the mesh listener can be bound to an address that is gone,
 * or gone and back. Opens it again on what the interfaces say now, then asks the CLI. */
- (void)reconnectMesh {
    if (!_engineReady) return;
    char ip[48];
    NSString *local = MPDetectTailscaleIPv4(ip, sizeof ip) ? [NSString stringWithUTF8String:ip] : nil;
    [self.apiServer rebindTailscaleListenerWithIP:local];
    [_tailscale refreshIfStale:YES];
    [self scheduleTailscaleStatusPush];
}

- (void)startTailscaleTimer {
    if (_tsTimer) return;
    uint64_t iv = (uint64_t)MP_TS_REFRESH_SEC * NSEC_PER_SEC;
    _tsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    __weak __typeof__(self) weakSelf = self;
    dispatch_source_set_event_handler(_tsTimer, ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_tailscale refreshIfStale:NO];
    });
    dispatch_source_set_timer(_tsTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)iv), iv, iv / 5);
    dispatch_resume(_tsTimer);
}

- (void)setupTelemetryServer {
    // stopPreUIBackgroundEngine has drained the previous writer. The monitors' numbers are with the
    // server already, and the main thread's copy can be one sample older.
    mp_tick(&g_engine, MP_SAMPLE_STEADY);
    MPPublishTelemetry(_shm, &g_engine, &_sharedQuota);
    [self.apiServer updateEngineSnapshot:&g_engine];
}

- (void)updateVpsTimer {
    BOOL need = _settings.showVpsTraffic && (_widget.isActuallyVisible || [self popoverVisible]);
    if (need && !_vpsTimer) {
        uint64_t iv = (uint64_t)MP_VPS_AUTO_INTERVAL_SEC * NSEC_PER_SEC;
        _vpsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        __weak __typeof__(self) weakSelf = self;
        dispatch_source_set_event_handler(_vpsTimer, ^{
            MPAppDelegate *s = weakSelf; if (!s) return;
            if (s->_settings.showVpsTraffic && (s->_widget.isActuallyVisible || [s popoverVisible])) [s->_vps refreshIfStale:NO];
        });
        dispatch_source_set_timer(_vpsTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)iv), iv, iv / 10);
        dispatch_resume(_vpsTimer);
    } else if (!need && _vpsTimer) {
        dispatch_source_cancel(_vpsTimer);
        _vpsTimer = nil;
    }
}

#pragma mark - Cold APFS purgeable probe

- (void)maybeRefreshPurgeable:(uint64_t)now {
    [self refreshPurgeable:now initial:NO];
}

/* initial=YES: launch prime on DISPATCH_QUEUE_PRIORITY_LOW; the result is
 * applied to the widget dashboard immediately (even if occluded). */
- (void)refreshPurgeable:(uint64_t)now initial:(BOOL)initial {
    if (_purgeInFlight) return;
    if (_lastPurgeNs != 0 && now - _lastPurgeNs < MP_PURGE_PERIOD_NS) return;
    _purgeInFlight = YES;
    _lastPurgeNs = now;
    __weak __typeof__(self) weakSelf = self;
    dispatch_queue_t q = initial ? dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0)
                                 : dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_async(q, ^{
        int64_t purgeable = -1;
        @autoreleasepool {
            NSURL *url = [NSURL fileURLWithPath:@"/" isDirectory:YES];
            NSDictionary *vals = [url resourceValuesForKeys:@[ NSURLVolumeAvailableCapacityForImportantUsageKey,
                                                               NSURLVolumeAvailableCapacityKey ]
                                                      error:NULL];
            long long important = [vals[NSURLVolumeAvailableCapacityForImportantUsageKey] longLongValue];
            long long avail = [vals[NSURLVolumeAvailableCapacityKey] longLongValue];
            if ([vals[NSURLVolumeAvailableCapacityForImportantUsageKey] isKindOfClass:NSNumber.class] &&
                [vals[NSURLVolumeAvailableCapacityKey] isKindOfClass:NSNumber.class] && avail >= 0)
                purgeable = important > avail ? (int64_t)(important - avail) : 0;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            MPAppDelegate *s = weakSelf; if (!s) return;
            s->_purgeInFlight = NO;
            if (!s->_engineReady || purgeable < 0) return;
            const mp_volume_t *root = mp_system_volume(&g_engine);
            if (root && root->purgeable_bytes != purgeable) {
                mp_set_volume_purgeable(&g_engine, "/", purgeable);
                [s pushToVisibleViewsAnimated:NO];
            }
        });
    });
}

#pragma mark - Process sampler (secondary engine)

- (BOOL)drawerOpen:(MPDashboardView *)v {
    return v.expandedSection == MPExpandSectionCPU || v.expandedSection == MPExpandSectionMemory;
}

- (dispatch_queue_t)processQueue {
    if (!_procQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _procQueue = dispatch_queue_create("com.giftedprofessor.macpulse.procs", attr);
    }
    return _procQueue;
}

- (void)updateProcSampler {
    MPSamplerMode mode = MPSamplerOff;
    if ((_widget.isActuallyVisible && [self drawerOpen:_widget.dashboardView]) ||
        ([self popoverVisible] && [self drawerOpen:_popoverView])) mode = MPSamplerDrawer;
    else if (_loadWatch) mode = MPSamplerWatch;
    if (mode == _samplerMode) return;
    if (mode == MPSamplerOff) {
        [self stopProcSampler];
        return;
    }
    atomic_store(&_samplerDrawer, mode == MPSamplerDrawer);
    BOOL running = _procTimer != nil;
    _samplerMode = mode;
    if (!running) [self startProcSampler];
    /* First sample ~0.8 s after priming so per-process CPU deltas are real.
     * A running engine already has its baselines. */
    uint64_t period = mode == MPSamplerDrawer ? MP_PROC_PERIOD_NS : MP_WATCH_PERIOD_NS;
    int64_t first = !running ? (int64_t)(800 * NSEC_PER_MSEC) : mode == MPSamplerDrawer ? 0 : (int64_t)period;
    dispatch_source_set_timer(_procTimer, dispatch_time(DISPATCH_TIME_NOW, first), period, period / 10);
    if (!running) dispatch_resume(_procTimer);
}

- (void)startProcSampler {
    dispatch_async([self processQueue], ^{
        if (g_proc_engine) return;
        g_proc_engine = calloc(1, sizeof(mp_engine_t));
        g_proc_roster = mp_roster_create();
        if (!g_proc_engine || !g_proc_roster) return;
        /* A full engine, so that its CPU total and its process deltas cover
         * the same interval. Their difference is the unexplained load. */
        mp_engine_init(g_proc_engine);
        mp_tick(g_proc_engine, MP_SAMPLE_PROCS); /* prime per-pid CPU baselines */
    });

    __weak __typeof__(self) weakSelf = self;
    uint64_t generation = ++_procGeneration;
    _procTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _procQueue);
    dispatch_source_set_event_handler(_procTimer, ^{
        @autoreleasepool {
            MPAppDelegate *owner = weakSelf;
            mp_engine_t *e = g_proc_engine;
            if (!owner || !e || !g_proc_roster) return;
            if (!(mp_tick(e, MP_SAMPLE_CPU_MEM | MP_SAMPLE_PROCS) & MP_SAMPLE_PROCS)) return;
            uint64_t now = mp_now_ns();
            BOOL system = (atomic_load(&owner->_samplerDrawer) || e->unaccounted_cpu_pct >= MP_UNACCOUNTED_TRIGGER_PCT) &&
                          (!g_proc_last_ps_ns || now - g_proc_last_ps_ns >= MP_PS_MIN_INTERVAL_NS);
            if (system) g_proc_last_ps_ns = now;
            mp_proc_board_t board;
            mp_proc_collect(e, g_proc_roster, system, &board);
            dispatch_async(dispatch_get_main_queue(), ^{
                MPAppDelegate *s = weakSelf;
                if (s && generation == s->_procGeneration) [s deliverBoard:&board];
            });
        }
    });
}

- (void)stopProcSampler {
    _samplerMode = MPSamplerOff;
    if (!_procTimer) return;
    dispatch_source_cancel(_procTimer);
    _procTimer = nil;
    _topProcess[0] = '\0';
    g_engine.self_uid_cpu_pct = g_engine.unaccounted_cpu_pct = 0;
    dispatch_async(_procQueue, ^{
        mp_engine_destroy(g_proc_engine);
        free(g_proc_engine);
        g_proc_engine = NULL;
        mp_roster_free(g_proc_roster);
        g_proc_roster = NULL;
        malloc_zone_pressure_relief(NULL, 0); /* proc tables just freed */
    });
}

- (void)deliverBoard:(const mp_proc_board_t *)b {
    if (!_procTimer) return; /* sampler stopped while in flight */
    uint64_t now = mp_now_ns();
    if (b->mem_count) {
        _lastDrawerFootprintNs = mp_uptime_ns();
        g_engine.hardware.footprint_available = true;
        g_engine.hardware.top_proc_phys_footprint = b->mem[0].mem_bytes;
    }
    g_engine.self_uid_cpu_pct = b->self_uid_cpu_pct;
    g_engine.unaccounted_cpu_pct = b->unaccounted_cpu_pct;
    if (b->system_sampled) {
        _windowServerBytes = b->window_server_bytes;
        _lastWindowServerNs = now;
    }
    const mp_proc_item_t *top = &b->cpu_family[0];
    if (b->cpu_family_count && top->count > 1)
        snprintf(_topProcess, sizeof _topProcess, "%s%s ×%u %.0f%%", top->system ? "[系统] " : "", top->name, top->count, top->cpu_pct);
    else if (b->cpu_family_count)
        snprintf(_topProcess, sizeof _topProcess, "%s%s %.0f%%", top->system ? "[系统] " : "", top->name, top->cpu_pct);
    MPDashboardView *wv = _widget.dashboardView;
    if (_widget.isActuallyVisible && [self drawerOpen:wv]) [wv updateProcessBoard:b];
    if ([self popoverVisible] && [self drawerOpen:_popoverView]) [_popoverView updateProcessBoard:b];
}

#pragma mark - Selected process (v4.1)

- (void)bindProcessActions:(MPDashboardView *)dv {
    __weak __typeof__(self) weakSelf = self;
    dv.onInspectProcess = ^(mp_proc_item_t item) { [weakSelf inspectProcess:item]; };
    dv.onProcessAction = ^(mp_proc_item_t item, mp_proc_action_t action) { [weakSelf confirmAction:action onProcess:item]; };
    [dv updateNetVolumes:_netVolumes count:_netCount];
}

- (void)inspectProcess:(mp_proc_item_t)item {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async([self processQueue], ^{
        mp_proc_detail_t detail;
        mp_proc_inspect(item.pid, item.start_abstime, &detail);
        dispatch_async(dispatch_get_main_queue(), ^{
            MPAppDelegate *s = weakSelf; if (!s) return;
            [s->_widget.dashboardView updateProcessDetail:&detail];
            [s->_popoverView updateProcessDetail:&detail];
        });
    });
}

- (void)confirmAction:(mp_proc_action_t)action onProcess:(mp_proc_item_t)item {
    if (item.system) return;
    NSString *name = [NSString stringWithUTF8String:item.name] ?: @"进程";
    BOOL stop = action == MP_PROC_ACTION_TERMINATE, demote = action == MP_PROC_ACTION_BACKGROUND;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = stop ? NSAlertStyleWarning : NSAlertStyleInformational;
    alert.messageText = [NSString stringWithFormat:stop ? @"停止「%@」（PID %d）？" : demote ? @"将「%@」（PID %d）降为后台优先级？"
                                                                                  : @"恢复「%@」（PID %d）的优先级？", name, (int)item.pid];
    alert.informativeText = stop ? @"将请求进程自行退出（SIGTERM），不会强制结束。未保存的内容可能丢失，由它提供的服务会中断。"
                          : demote ? @"CPU、磁盘和网络优先级会降低，任务继续运行但变慢。可随时恢复。"
                                   : @"进程将按正常优先级继续运行。";
    NSButton *go = [alert addButtonWithTitle:stop ? @"停止" : demote ? @"降级" : @"恢复"];
    NSButton *cancel = [alert addButtonWithTitle:@"取消"];
    if (stop) {
        go.keyEquivalent = @"";       /* Return must not stop a process */
        cancel.keyEquivalent = @"\r";
    }
    [NSApp activateIgnoringOtherApps:YES];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    __weak __typeof__(self) weakSelf = self;
    dispatch_async([self processQueue], ^{
        /* The dialog may have been open for minutes: identity is checked again. */
        mp_proc_result_t result = mp_proc_perform(item.pid, item.start_abstime, action);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            MPAppDelegate *s = weakSelf; if (!s) return;
            [s inspectProcess:item];
            if (result == MP_PROC_DONE || result == MP_PROC_GONE) return;
            NSAlert *failed = [[NSAlert alloc] init];
            failed.messageText = [NSString stringWithFormat:@"未对「%@」执行操作", name];
            failed.informativeText = result == MP_PROC_PROTECTED ? @"该进程受保护，或不属于当前用户。" : @"系统拒绝了请求。";
            [NSApp activateIgnoringOtherApps:YES];
            [failed runModal];
        });
    });
}

#pragma mark - SMB capacity and alerts (v4.1)

- (void)setupAlerts {
    _alerts = [[MPAlertManager alloc] init];
    /* One small local file. The first tick must not judge by built-in limits the user has changed. */
    _alerts.limits = MPAlertLoadLimits(MPAlertPolicyPath());
    _alerts.enabled = _settings.enableSystemAlerts;
    [self setupAlertPermission];
    [self setupWeeklyDigest];
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0);
    _nasQueue = dispatch_queue_create("com.giftedprofessor.macpulse.nas", attr);
    _nasTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _nasQueue);
    __weak __typeof__(self) weakSelf = self;
    dispatch_source_set_event_handler(_nasTimer, ^{ [weakSelf pollNetVolumes]; });
    dispatch_source_set_timer(_nasTimer, DISPATCH_TIME_NOW, MP_NET_PERIOD_NS, MP_NET_PERIOD_NS / 4);
    dispatch_resume(_nasTimer);
}

/* Shows the live permission in the settings drawer. Never prompts by itself. */
- (void)setupAlertPermission {
    if (![MPAlertManager systemDeliveryAvailable]) return;
    __weak __typeof__(self) weakSelf = self;
    _alerts.onAuthorizationChange = ^(MPAlertAuthorization state) { MPSettings.alertAuthorization = state; };
    MPSettings.resolveAlertAuthorization = ^{ [weakSelf resolveAlertPermission]; };
    [_alerts refreshAuthorization:nil];
}

/* The user clicked the state. macOS prompts only once, a refusal is undone in System Settings. */
- (void)resolveAlertPermission {
    __weak __typeof__(self) weakSelf = self;
    [_alerts refreshAuthorization:^(MPAlertAuthorization state) {
        MPAppDelegate *s = weakSelf;
        if (!s) return;
        if (state == MPAlertAuthorizationNotDetermined) [s->_alerts requestAuthorization];
        if (state != MPAlertAuthorizationDenied) return;
        if (s->_popover.isShown) [s->_popover performClose:nil];
        NSURL *pane = [NSURL URLWithString:[@"x-apple.systempreferences:com.apple.Notifications-Settings.extension?id="
            stringByAppendingString:NSBundle.mainBundle.bundleIdentifier ?: @""]];
        if (pane) [NSWorkspace.sharedWorkspace openURL:pane];
    }];
}

/* Only the installed app can deliver it, so nothing else ever collects it. */
- (void)setupWeeklyDigest {
    if (![MPAlertManager systemDeliveryAvailable]) return;
    _alerts.digestStore = [NSUserDefaults standardUserDefaults];
    _alerts.idleSeconds = ^double { return CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType); };
    __weak __typeof__(self) weakSelf = self;
    _alerts.collectDigest = ^(void (^reply)(id)) {
        MPAppDelegate *s = weakSelf;
        if (s) [s collectDigest:reply];
        else reply(nil);
    };
}

- (void)collectDigest:(void (^)(id))reply {
    NSString *script = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"scanner/cockpit.py"];
    NSString *python = MPResolvePythonPath();
    if (_digestTask || !python || ![NSFileManager.defaultManager fileExistsAtPath:script]) { reply(nil); return; }
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:python];
    task.arguments = @[script, @"weekly"];
    task.qualityOfService = NSQualityOfServiceBackground;
    _digestTask = task;
    __block BOOL replied = NO;
    void (^finishReply)(id) = ^(id value) {
        if (replied) return;
        replied = YES;
        reply(value);
    };
    __weak __typeof__(self) weakSelf = self;
    MPLaunchJSONTask(task, nil, nil, ^(NSDictionary *result, NSString *problem) {
        MPAppDelegate *s = weakSelf;
        if (s && s->_digestTask == task) s->_digestTask = nil;
        finishReply(problem ? nil : result);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 240 * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        MPAppDelegate *s = weakSelf;
        if (s && s->_digestTask == task) {
            s->_digestTask = nil;
            MPCancelJSONTask(task);
            finishReply(nil);
        }
    });
}

- (void)refreshNetVolumes {
    if (!_nasTimer) return;
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_nasQueue, ^{ [weakSelf pollNetVolumes]; });
}

/* nasQueue only. */
- (void)pollNetVolumes {
    typedef struct { mp_net_volume_t rows[MP_NET_MAX_VOLUMES]; } mp_net_rows_t;
    mp_net_rows_t next = {0};
    uint32_t count = 0;
    BOOL ok = mp_net_collect(next.rows, MP_NET_MAX_VOLUMES, &count);
    mp_alert_limits_t limits = MPAlertLoadLimits(MPAlertPolicyPath());
    if (ok && count > 0) {
        mp_net_apply_thresholds(next.rows, count, (float)limits.nas_warn_pct, (float)limits.nas_crit_pct);
    }
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        MPAppDelegate *s = weakSelf; if (!s || !s->_engineReady) return;
        s->_alerts.limits = limits;
        if (!ok) return;
        memcpy(s->_netVolumes, next.rows, sizeof next.rows);
        s->_netCount = count;
        [s->_widget.dashboardView updateNetVolumes:s->_netVolumes count:count];
        [s->_popoverView updateNetVolumes:s->_netVolumes count:count];
    });
}

/* After every steady tick, hidden or not. */
- (void)watchConditions:(uint64_t)now {
    /* Entering takes three busy ticks, leaving ten quiet ones. */
    float load = g_engine.cpu.total_pct * (float)(g_engine.cpu.core_count ? g_engine.cpu.core_count : 1);
    BOOL toward = _loadWatch ? load < MP_UNACCOUNTED_TRIGGER_PCT * 2 / 3 : load >= MP_UNACCOUNTED_TRIGGER_PCT;
    _loadTicks = toward ? _loadTicks + 1 : 0;
    if (_loadTicks >= (_loadWatch ? 10u : 3u)) {
        _loadWatch = !_loadWatch;
        _loadTicks = 0;
        [self updateProcSampler];
    }
    if (!_alerts.enabled) return;
    if (!_lastDigestNs || now - _lastDigestNs >= 60 * NSEC_PER_SEC) {
        _lastDigestNs = now;
        [_alerts considerDigestAt:[NSDate date].timeIntervalSince1970 cpu:g_engine.cpu.total_pct];
    }
    if ((double)g_engine.uptime_sec >= _alerts.limits.uptime_warn_days * 86400.0 &&
        (!_lastWindowServerNs || now - _lastWindowServerNs >= MP_WS_PROBE_PERIOD_NS)) {
        _lastWindowServerNs = now;
        [self probeWindowServer];
    }
    mp_alert_input_t input = MPAlertInputFromEngine(&g_engine);
    memcpy(input.net, _netVolumes, sizeof input.net);
    input.net_count = _netCount;
    input.window_server_bytes = _windowServerBytes;
    strlcpy(input.top_process, _topProcess, sizeof input.top_process);
    [_alerts evaluateInput:&input atTime:now];
}

static void MPFindWindowServer(const mp_ps_row_t *row, void *context) {
    char name[32];
    mp_ps_display_name(row->command, name, sizeof name);
    if (row->uid != getuid() && !strcmp(name, "WindowServer")) *(uint64_t *)context = row->rss_bytes;
}

- (void)probeWindowServer {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async([self processQueue], ^{
        uint64_t bytes = 0;
        if (!mp_ps_snapshot(MPFindWindowServer, &bytes)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            MPAppDelegate *s = weakSelf;
            if (s) s->_windowServerBytes = bytes;
        });
    });
}

#pragma mark - Status item

- (void)setupStatusItem {
    NSImageSymbolConfiguration *size = [NSImageSymbolConfiguration configurationWithPointSize:12.5 weight:NSFontWeightSemibold];
    NSString *names[3] = { @"waveform.path.ecg", @"exclamationmark.triangle.fill", @"exclamationmark.octagon.fill" };
    for (int i = 0; i < 3; i++) {
        NSImage *img = [NSImage imageWithSystemSymbolName:names[i] accessibilityDescription:@"MacPulse"];
        if (!img) continue;
        NSImageSymbolConfiguration *cfg = size;
        if (i == 1) cfg = [size configurationByApplyingConfiguration:
                              [NSImageSymbolConfiguration configurationWithPaletteColors:@[ [NSColor systemOrangeColor] ]]];
        if (i == 2) cfg = [size configurationByApplyingConfiguration:
                              [NSImageSymbolConfiguration configurationWithPaletteColors:@[ [NSColor systemRedColor] ]]];
        NSImage *styled = [img imageWithSymbolConfiguration:cfg] ?: img;
        [styled setTemplate:(i == 0)];
        _statusImages[i] = styled;
    }

    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *button = _statusItem.button;
    button.imagePosition = NSImageLeading;
    button.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
    button.target = self;
    button.action = @selector(statusItemClicked:);
    [button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    [self updateStatusItem];
}

/* The whole list hangs off the icon, so "+N 项" never needs a click. */
static mp_health_level_t MPStatusTip(const mp_engine_t *e, char *tip, size_t cap) {
    mp_health_t health;
    mp_compute_health(e, &health);
    strlcpy(tip, "MacPulse · ", cap);
    size_t head = strlen(tip);
    mp_fmt_health_title(&health, tip + head, cap - head);
    if (health.issue_count) {
        strlcat(tip, "\n", cap);
        head = strlen(tip);
        mp_fmt_health_issues(e, &health, tip + head, cap - head);
    }
    return health.level;
}

- (void)updateStatusItem {
    NSStatusBarButton *button = _statusItem.button;
    if (!button) return;

    char tip[sizeof _prevTip];
    mp_health_level_t level = MPStatusTip(&g_engine, tip, sizeof tip);
    if (strcmp(tip, _prevTip) != 0) {
        strlcpy(_prevTip, tip, sizeof _prevTip);
        button.toolTip = [NSString stringWithUTF8String:tip];
    }
    int lvl = (int)level;
    if (lvl < 0 || lvl > 2) lvl = 0;
    if (lvl != _prevStatusLevel) {
        _prevStatusLevel = lvl;
        button.image = _statusImages[lvl];
    }

    char buf[64], mem[32];
    switch (_settings.menuBarStyle) {
        case MPMenuBarStyleCPUOnly:
            snprintf(buf, sizeof buf, " %d%%", (int)lroundf(g_engine.cpu.total_pct));
            break;
        case MPMenuBarStyleIconOnly:
            buf[0] = '\0';
            break;
        case MPMenuBarStyleCPUAndRAM:
        default:
            mp_fmt_mem_gb(g_engine.mem.used_bytes, true, mem, sizeof mem);
            snprintf(buf, sizeof buf, " %d%% · %s", (int)lroundf(g_engine.cpu.total_pct), mem);
            break;
    }
    if (strcmp(buf, _prevTitle) != 0) {
        strlcpy(_prevTitle, buf, sizeof _prevTitle);
        button.title = [NSString stringWithUTF8String:buf] ?: @"";
    }
}

- (void)statusItemClicked:(NSStatusBarButton *)sender {
    NSEvent *ev = NSApp.currentEvent;
    BOOL right = ev && (ev.type == NSEventTypeRightMouseUp ||
                        (ev.type == NSEventTypeLeftMouseUp && (ev.modifierFlags & NSEventModifierFlagControl)));
    if (right) [self showContextMenu];
    else [self togglePopover:sender];
}

#pragma mark - Popover (lazy, destroyed on close)

- (void)togglePopover:(NSStatusBarButton *)sender {
    if (_popover.isShown) {
        [_popover performClose:sender];
        return;
    }
    __weak __typeof__(self) weakSelf = self;
    NSPopover *pop = [[NSPopover alloc] init];
    pop.behavior = NSPopoverBehaviorTransient;
    pop.animates = !MPDashboardView.reduceMotion();
    pop.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    pop.delegate = self;

    MPDashboardView *dv = [[MPDashboardView alloc] initWithHostMode:MPDashboardHostModeMenuBarPopover settings:_settings];
    [dv fitToScreen:sender.window.screen];
    __weak NSPopover *weakPop = pop;
    dv.onHeightChange = ^(CGFloat h) {
        weakPop.contentSize = NSMakeSize(MPDashboardWidgetWidth, ceil(h));
    };
    __weak MPWidgetController *weakWidget = _widget;
    dv.onResetPosition = ^{
        [weakWidget resetToDefaultPositionAnimated:YES];
        [weakWidget bringToAttention];
    };
    dv.onToggleDesktopWidget = ^{ [weakSelf toggleDesktopWidget]; };
    dv.onQuit = ^{ [NSApp terminate:nil]; };
    dv.onExpandedSectionChange = ^(MPExpandSection s) { [weakSelf expandedSectionChanged:s]; };
    [self bindProcessActions:dv];
    dv.onRefreshAIQuota = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_quota refreshIfStale:YES];
        [s->_codexAccounts refreshAccounts:YES];
    };
    [self bindCodexCallbacks:dv];
    dv.onRefreshVpsQuota = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_vps refreshIfStale:YES];
    };
    dv.onOpenDiskScanner = ^(NSString *volPath) {
        MPAppDelegate *s = weakSelf; if (!s) return;
        if (s->_popover.isShown) [s->_popover performClose:nil];
        [s openDiskScannerForVolume:volPath];
    };
    dv.onOpenSoftwareUpdate = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        if (s->_popover.isShown) [s->_popover performClose:nil];
        [s openSoftwareUpdate];
    };

    NSViewController *vc = [[NSViewController alloc] init];
    vc.view = dv;
    pop.contentViewController = vc;
    _popover = pop;
    _popoverView = dv;

    [self sampleOnReveal:mp_now_ns()];
    [dv updateAIQuota:_quota.quota animated:NO];
    if (_codexAccounts) [dv updateCodexAccounts:_codexAccounts.state];
    [dv updateVpsQuota:_vps.quota animated:NO];
    [dv updateTailscaleStatus:_tailscale.state
                      apiPort:self.apiServer.port
                     localAPI:[self apiServerLocalListening]
                 tailscaleAPI:[self apiServerTailscaleListening]];
    [dv updateWithEngine:&g_engine animated:NO];
    pop.contentSize = NSMakeSize(MPDashboardWidgetWidth, ceil(dv.idealHeight));
    [pop showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMinY];
    [vc.view.window makeKeyWindow];
    [self updateStatusItem];
    [self maybeRefreshPurgeable:mp_now_ns()];
    [self updateProcSampler];
    if (_settings.showAIQuota) [_quota refreshIfStale:NO]; /* only if > 300 s old */
    if (_settings.showVpsTraffic) [_vps refreshIfStale:NO]; /* only if > 180 s old */
    [self updateQuotaTimer];
    [self updateVpsTimer];
}

- (void)popoverDidClose:(NSNotification *)notification {
    NSPopover *pop = notification.object;
    if (pop != _popover) return;
    pop.contentViewController = nil;
    _popoverView = nil;
    /* Release the popover itself after AppKit finishes its close callout. */
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_popover == pop) self->_popover = nil;
    });
    [self updateProcSampler];
    [self updateQuotaTimer];
    [self updateVpsTimer];
    /* Popover view tree is gone: reclaim once AppKit's close teardown drains. */
    mp_pressure_relief_async(300);
}

#pragma mark - Context menu

- (NSMenuItem *)menuItem:(NSString *)title action:(SEL)action key:(NSString *)key {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    item.target = self;
    return item;
}

- (MPComputeSharing *)computeSharing {
    if (!_computeSharing) _computeSharing = [MPComputeSharing new];
    return _computeSharing;
}

- (NSMenu *)widgetContextMenu {
    if (!_widgetContextMenu) {
        _widgetContextMenu = [[NSMenu alloc] initWithTitle:@"MacPulse"];
        _widgetContextMenu.autoenablesItems = NO;
        _widgetContextMenu.delegate = self;
    }
    return _widgetContextMenu;
}

- (BOOL)hasComputeSharingConfigured {
    NSString *base = [NSHomeDirectory() stringByAppendingPathComponent:@".local/session-mesh-compute"];
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm fileExistsAtPath:[base stringByAppendingPathComponent:@"compute-sharing.json"]] ||
           [fm fileExistsAtPath:[base stringByAppendingPathComponent:@"compute-status.json"]];
}

- (BOOL)canShowCodexSwitchMenu {
    const mp_codex_accounts_t *st = _codexAccounts.state;
    return st && (st->adding || st->switching || (_settings.showAIQuota && (st->count || st->has_cli)));
}

- (BOOL)appendCodexSwitchMenuTo:(NSMenu *)menu {
    if (![self canShowCodexSwitchMenu]) return NO;
    const mp_codex_accounts_t *st = _codexAccounts.state;
    NSString *headline;
    if (st->switching) {
        headline = @"GPT OAuth 切号：切换中…";
    } else if (st->active_email[0]) {
        const char *at = strchr(st->active_email, '@');
        NSString *handle = at ? [[NSString alloc] initWithBytes:st->active_email
                                                         length:(NSUInteger)(at - st->active_email)
                                                       encoding:NSUTF8StringEncoding]
                              : [NSString stringWithUTF8String:st->active_email];
        headline = [NSString stringWithFormat:@"GPT OAuth 切号：%@", handle ?: @""];
    } else {
        headline = @"GPT OAuth 切号";
    }

    NSMenuItem *root = [[NSMenuItem alloc] initWithTitle:headline action:NULL keyEquivalent:@""];
    root.enabled = YES;
    NSMenu *sub = [[NSMenu alloc] initWithTitle:headline];
    sub.autoenablesItems = NO;

    NSString *modeLine = st->backend == MPCodexBackendMagpie
        ? @"OAuth 直连（与 Magpie 同步，不走反代）"
        : @"OAuth 直连（原生账号池，不走反代）";
    NSMenuItem *info = [[NSMenuItem alloc] initWithTitle:modeLine action:NULL keyEquivalent:@""];
    info.enabled = NO;
    [sub addItem:info];
    [sub addItem:[NSMenuItem separatorItem]];

    if (st->count == 0) {
        NSMenuItem *empty = [[NSMenuItem alloc] initWithTitle:st->loading ? @"正在读取 GPT 账号…" : @"暂无已保存的 GPT OAuth 账号"
                                                       action:NULL
                                                keyEquivalent:@""];
        empty.enabled = NO;
        [sub addItem:empty];
    } else {
        for (uint32_t i = 0; i < st->count && i < MP_CODEX_MAX_ACCOUNTS; i++) {
            const mp_codex_account_t *a = &st->accounts[i];
            NSString *email = [NSString stringWithUTF8String:a->email];
            if (!email.length) continue;
            NSMutableString *label = [NSMutableString stringWithString:email];
            if (a->plan_label[0]) [label appendFormat:@" · %s", a->plan_label];
            if (a->has_quota) [label appendFormat:@" · 剩 %d%%", (int)lroundf(100.0f - a->used_pct)];
            else if (a->error_msg[0]) [label appendFormat:@" · %s", a->error_msg];
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:label
                                                          action:@selector(menuSwitchCodexAccount:)
                                                   keyEquivalent:@""];
            item.target = self;
            item.representedObject = email;
            item.state = a->active ? NSControlStateValueOn : NSControlStateValueOff;
            item.enabled = !a->active && !st->switching;
            [sub addItem:item];
        }
    }

    [sub addItem:[NSMenuItem separatorItem]];
    if (st->count >= 2) {
        NSMenuItem *nextItem = [self menuItem:@"切到下一可用账号" action:@selector(menuSwitchNextCodexAccount) key:@""];
        nextItem.enabled = !st->switching;
        [sub addItem:nextItem];
    }
    NSMenuItem *addItem = [self menuItem:st->adding ? @"取消 OAuth 登录" : @"通过 OAuth 登录新号…"
                                  action:st->adding ? @selector(menuCancelAddCodexAccount) : @selector(menuAddCodexAccount)
                                     key:@""];
    addItem.enabled = YES;
    [sub addItem:addItem];
    NSMenuItem *refItem = [self menuItem:@"刷新 GPT 账号列表" action:@selector(menuRefreshCodexAccounts) key:@""];
    refItem.enabled = !st->loading;
    [sub addItem:refItem];

    root.submenu = sub;
    [menu addItem:root];
    return YES;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (menu != _widgetContextMenu) return;
    [menu removeAllItems];
    BOOL addedCodex = [self appendCodexSwitchMenuTo:menu];
    BOOL addedShare = [self hasComputeSharingConfigured];
    if (addedShare) {
        if (addedCodex) [menu addItem:[NSMenuItem separatorItem]];
        [[self computeSharing] appendToMenu:menu];
    }
    if (!addedCodex && !addedShare) {
        [menu addItem:[self menuItem:_settings.placementMode == MPPlacementModeFloating ? @"切换为「贴在桌面」" : @"切换为「悬浮置顶」"
                              action:@selector(menuTogglePlacement) key:@""]];
        [menu addItem:[self menuItem:_settings.compactMode ? @"展开完整小组件" : @"切换为精简模式"
                              action:@selector(menuToggleCompact) key:@""]];
        [menu addItem:[self menuItem:@"✦ AI 智能扫盘…" action:@selector(menuOpenDiskScanner) key:@""]];
    }
}

- (void)menuSwitchCodexAccount:(NSMenuItem *)sender {
    NSString *email = [sender.representedObject isKindOfClass:NSString.class] ? sender.representedObject : nil;
    if (email.length) [_codexAccounts switchToEmail:email];
}

- (void)menuSwitchNextCodexAccount { [_codexAccounts switchToNextAccount]; }
- (void)menuAddCodexAccount { [_codexAccounts startAddAccount]; }
- (void)menuCancelAddCodexAccount { [_codexAccounts cancelAddAccount]; }
- (void)menuRefreshCodexAccounts { [_codexAccounts refreshAccounts:YES]; }

- (void)showContextMenu {
    NSMenu *menu = [[NSMenu alloc] init];
    menu.autoenablesItems = NO;
    [menu addItem:[self menuItem:_settings.widgetVisible ? @"隐藏桌面小组件" : @"显示桌面小组件"
                          action:@selector(menuToggleWidget) key:@""]];
    [menu addItem:[self menuItem:_settings.placementMode == MPPlacementModeFloating ? @"切换为「贴在桌面」" : @"切换为「悬浮置顶」"
                          action:@selector(menuTogglePlacement) key:@""]];
    [menu addItem:[self menuItem:_settings.compactMode ? @"展开完整小组件" : @"切换为精简模式"
                          action:@selector(menuToggleCompact) key:@""]];
    [menu addItem:[self menuItem:@"重置小组件位置" action:@selector(menuResetPosition) key:@""]];
    [menu addItem:[self menuItem:@"✦ AI 智能扫盘…" action:@selector(menuOpenDiskScanner) key:@""]];
    if ([self canShowCodexSwitchMenu]) {
        [menu addItem:[NSMenuItem separatorItem]];
        [self appendCodexSwitchMenuTo:menu];
    }
    if ([self hasComputeSharingConfigured]) {
        [menu addItem:[NSMenuItem separatorItem]];
        [[self computeSharing] appendToMenu:menu];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *login = [self menuItem:@"开机自动启动" action:@selector(menuToggleLaunchAtLogin) key:@""];
    login.state = _settings.launchAtLogin ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:login];
    [menu addItem:[self menuItem:@"打开活动监视器" action:@selector(menuOpenActivityMonitor) key:@""]];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:[self menuItem:@"退出 MacPulse" action:@selector(menuQuit) key:@"q"]];

    _statusItem.menu = menu;
    [_statusItem.button performClick:nil];
    _statusItem.menu = nil;
}

- (void)menuToggleWidget { [self toggleDesktopWidget]; }

- (void)menuTogglePlacement {
    _settings.placementMode = (_settings.placementMode == MPPlacementModeFloating) ? MPPlacementModeDesktop
                                                                                    : MPPlacementModeFloating;
    [_widget bringToAttention];
}

- (void)menuToggleCompact { _settings.compactMode = !_settings.compactMode; }

- (void)menuResetPosition {
    [_widget resetToDefaultPositionAnimated:YES];
    [_widget bringToAttention];
}

- (void)menuToggleLaunchAtLogin { _settings.launchAtLogin = !_settings.launchAtLogin; }

- (void)openDiskScannerForVolume:(nullable NSString *)volumePath {
    if (!_diskScanner) {
        _diskScanner = [[MPDiskScanWindowController alloc] initWithInitialVolume:volumePath];
        __weak __typeof__(self) weakSelf = self;
        _diskScanner.onWindowClosed = ^{
            MPAppDelegate *s = weakSelf; if (!s) return;
            s->_diskScanner = nil;
            mp_pressure_relief_async(300);
        };
    }
    [_diskScanner showAndFocusWithVolume:volumePath];
}

- (void)openSoftwareUpdate {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.Software-Update-Settings.extension"]];
}

- (void)menuOpenDiskScanner { [self openDiskScannerForVolume:@"/"]; }

- (void)menuOpenActivityMonitor {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:@"/System/Applications/Utilities/Activity Monitor.app"]];
}

- (void)menuQuit { [NSApp terminate:nil]; }

@end

/* ------------------------------------------------------------------------ */
int main(int argc, const char *argv[]) {
    /* A gate for render scripts. Answer before any Cocoa object exists. */
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--preflight")) continue;
        char json[512];
        int code = mp_preflight(argc, argv, json, sizeof(json));
        puts(json);
        return code;
    }
    g_launch_ns = mp_now_ns();
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = mp_sigterm_noop;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGTERM, &sa, NULL);
    @autoreleasepool {
        static MPAppDelegate *delegate;
        delegate = [[MPAppDelegate alloc] init];
        if (![delegate startCoreServices]) {
            return 0;
        }
        NSApplication *app = [NSApplication sharedApplication];
        app.delegate = delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app run];
    }
    return 0;
}
