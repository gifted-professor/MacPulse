/*
 * MacPulse v2 — app coordinator.
 *
 *  - Primary mp_engine_t lives in static storage and is touched ONLY on the
 *    main thread (mp_core is intentionally unsynchronised).
 *  - One GCD timer (20% leeway). When neither the desktop widget nor the
 *    popover is visible, a tick is just mp_tick(MP_SAMPLE_CPU_MEM) plus a
 *    strcmp-guarded menu bar title update: zero dashboard work.
 *  - Top-5 process scanning runs on a lazily created secondary engine on a
 *    serial utility queue, only while a CPU/Memory drawer is open on a
 *    visible surface; it is destroyed and freed as soon as the drawer closes.
 *  - Thermal / mount / power-source changes are event driven.
 *  - v2.1 AI quota: Frame-0 cache load, one non-blocking refresh ~600 ms after
 *    launch, then every 300 s only while the card is enabled AND the widget
 *    or popover is visible (timer is torn down otherwise).
 */
#import <AppKit/AppKit.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>
#include <math.h>
#include <malloc/malloc.h>

#import "MPSettings.h"
#import "MPDashboardView.h"
#import "MPWidgetController.h"
#import "MPQuotaMonitor.h"
#import "MPDiskScanWindowController.h"
#include "../core/mp_core.h"

static NSString *const kMPBundleID = @"com.giftedprofessor.macpulse";

#define MP_NS_PER_SEC         1000000000ull
#define MP_VOLUME_PERIOD_NS   (10ull * MP_NS_PER_SEC)
#define MP_NICLIST_PERIOD_NS  (30ull * MP_NS_PER_SEC)
#define MP_PURGE_PERIOD_NS    (60ull * MP_NS_PER_SEC)
#define MP_PROC_PERIOD_NS     3500000000ull

/* Primary engine: static storage, main thread only. */
static mp_engine_t g_engine;
/* Secondary process engine: touched ONLY on the proc serial queue. */
static mp_engine_t *g_proc_engine;

typedef struct {
    mp_proc_t cpu[MP_TOP_PROCS];
    uint32_t  cpu_count;
    mp_proc_t mem[MP_TOP_PROCS];
    uint32_t  mem_count;
} mp_proc_snapshot_t;

static inline uint64_t mp_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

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
@interface MPAppDelegate : NSObject <NSApplicationDelegate, NSPopoverDelegate>
@end

@implementation MPAppDelegate {
    BOOL _engineReady;
    MPSettings *_settings;
    MPWidgetController *_widget;

    NSStatusItem *_statusItem;
    NSImage *_statusImages[3];
    int _prevStatusLevel;
    char _prevTitle[64];

    NSPopover *_popover;
    MPDashboardView *_popoverView;

    dispatch_source_t _timer;
    uint64_t _lastVolumeNs;
    uint64_t _lastNicNs;
    uint64_t _lastPurgeNs;
    BOOL _purgeInFlight;
    BOOL _widgetWasVisible;
    uint64_t _lastVisibleNs;

    dispatch_queue_t _procQueue;
    dispatch_source_t _procTimer;
    uint64_t _procGeneration;

    CFRunLoopSourceRef _powerSource;

    MPQuotaMonitor *_quota;
    dispatch_source_t _quotaTimer;

    MPDiskScanWindowController *_diskScanner;
}

#pragma mark - Launch

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    /* Single-instance guard. */
    pid_t me = [NSProcessInfo processInfo].processIdentifier;
    for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:kMPBundleID]) {
        if (app.processIdentifier != me) {
            [app activateWithOptions:0];
            [NSApp terminate:nil];
            return;
        }
    }

    _prevStatusLevel = -1;
    _prevTitle[0] = '\x01';
    _settings = [MPSettings shared];

    /* v2.1: AI quota snapshot from disk before the first frame (no network). */
    _quota = [[MPQuotaMonitor alloc] init];
    [_quota loadCachedSync];

    /* Engine: one-time init on the main thread. */
    mp_engine_init(&g_engine);
    _engineReady = YES;
    mp_set_thermal_state(&g_engine, (mp_thermal_t)[NSProcessInfo processInfo].thermalState);
    mp_battery_t batt;
    if (mp_read_battery(&batt)) {
        mp_set_battery_state(&g_engine, &batt);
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

    [_widget showIfEnabled];
    [_widget.dashboardView updateWithEngine:&g_engine animated:NO];
    _widgetWasVisible = _widget.isActuallyVisible;

    __weak __typeof__(self) weakSelf = self;
    /* 280 ms warm-up: CPU / network deltas now span a real window. Force the
     * widget dashboard once even when occluded so the first visible frame
     * already carries CPU %, sparkline, network rate and health summary. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        MPAppDelegate *s = weakSelf; if (!s || !s->_engineReady) return;
        mp_tick(&g_engine, MP_SAMPLE_FULL);
        uint64_t t = mp_now_ns();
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
        [s updateQuotaTimer];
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

- (void)applicationWillTerminate:(NSNotification *)notification {
    [_diskScanner cancelActiveTasks];
    _diskScanner = nil;
    if (_timer) dispatch_source_cancel(_timer);
    if (_quotaTimer) { dispatch_source_cancel(_quotaTimer); _quotaTimer = nil; }
    [self stopProcSampler];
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
        MPAppDelegate *s = weakSelf; if (!s) return;
        mp_tick(&g_engine, MP_SAMPLE_MOUNTLIST | MP_SAMPLE_VOLUMES);
        s->_lastVolumeNs = mp_now_ns();
        [s updateStatusItem];
        [s pushToVisibleViewsAnimated:NO];
    };
    [wsc addObserverForName:NSWorkspaceDidMountNotification object:nil queue:main usingBlock:mountBlock];
    [wsc addObserverForName:NSWorkspaceDidUnmountNotification object:nil queue:main usingBlock:mountBlock];
    [wsc addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:main usingBlock:^(NSNotification *note) {
        /* Allow network interfaces to settle before taking a fresh sample. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MPAppDelegate *s = weakSelf; if (!s || !s->_engineReady) return;
            mp_reset_rates(&g_engine, MP_SAMPLE_STEADY);
            mp_tick(&g_engine, MP_SAMPLE_FULL | MP_SAMPLE_NICLIST | MP_SAMPLE_MOUNTLIST);
            s->_lastVolumeNs = s->_lastNicNs = mp_now_ns();
            [s updateStatusItem];
            [s pushToVisibleViewsAnimated:NO];
        });
    }];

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
    if ([key isEqualToString:@"showAIQuota"]) {
        if (_settings.showAIQuota && (_widget.isActuallyVisible || [self popoverVisible])) [_quota refreshIfStale:NO];
        [self updateQuotaTimer];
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
    __weak MPWidgetController *weakWidget = _widget;
    MPDashboardView *dv = _widget.dashboardView;
    if (!dv.onHeightChange) {
        dv.onHeightChange = ^(CGFloat h) { [weakWidget updateHeightTo:h animated:YES]; };
    }
    if (!dv.onResetPosition) {
        dv.onResetPosition = ^{ [weakWidget resetToDefaultPositionAnimated:YES]; };
    }
    if (!dv.onToggleDesktopWidget) {
        dv.onToggleDesktopWidget = ^{ [weakSelf toggleDesktopWidget]; };
    }
    if (!dv.onQuit) {
        dv.onQuit = ^{ [NSApp terminate:nil]; };
    }
    dv.onRefreshAIQuota = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_quota refreshIfStale:YES];
    };
    dv.onOpenDiskScanner = ^(NSString *volPath) {
        [weakSelf openDiskScannerForVolume:volPath];
    };
    void (^prevSection)(MPExpandSection) = dv.onExpandedSectionChange;
    dv.onExpandedSectionChange = ^(MPExpandSection s) {
        if (prevSection) prevSection(s);
        [weakSelf updateProcSampler];
    };
    void (^prevVis)(BOOL) = _widget.onVisibilityChange;
    _widget.onVisibilityChange = ^(BOOL visible) {
        if (prevVis) prevVis(visible);
        [weakSelf widgetVisibilityChanged:visible];
    };
}

- (void)widgetVisibilityChanged:(BOOL)visible {
    BOOL was = _widgetWasVisible;
    _widgetWasVisible = visible;
    if (visible) [self refreshNowAnimated:NO];
    if (visible && _settings.showAIQuota) [_quota refreshIfStale:NO]; /* only if > 300 s old */
    [self updateProcSampler];
    [self updateQuotaTimer];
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

- (BOOL)popoverVisible { return _popover != nil && _popover.isShown && _popoverView != nil; }

- (void)tick {
    BOOL widgetVisible = _widget.isActuallyVisible;
    BOOL popoverVisible = [self popoverVisible];

    if (!widgetVisible && !popoverVisible) {
        /* The menu icon still reflects system volume health while hidden. */
        uint64_t now = mp_now_ns();
        uint32_t flags = MP_SAMPLE_CPU_MEM;
        if (now - _lastVolumeNs >= 60 * MP_NS_PER_SEC) {
            flags |= MP_SAMPLE_VOLUMES;
            _lastVolumeNs = now;
        }
        mp_tick(&g_engine, flags);
        [self updateStatusItem];
        return;
    }

    uint64_t now = mp_now_ns();
    _lastVisibleNs = now;
    uint32_t flags = MP_SAMPLE_STEADY;
    if (now - _lastVolumeNs >= MP_VOLUME_PERIOD_NS) { flags |= MP_SAMPLE_VOLUMES; _lastVolumeNs = now; }
    if (now - _lastNicNs >= MP_NICLIST_PERIOD_NS) { flags |= MP_SAMPLE_NICLIST; _lastNicNs = now; }
    mp_tick(&g_engine, flags);
    [self updateStatusItem];

    if (widgetVisible) [_widget.dashboardView updateWithEngine:&g_engine animated:YES];
    if (popoverVisible) [_popoverView updateWithEngine:&g_engine animated:YES];
    [self maybeRefreshPurgeable:now];
}

- (void)sampleOnReveal:(uint64_t)now {
    uint32_t flags = MP_SAMPLE_FULL;
    if (now - _lastVisibleNs >= MP_NICLIST_PERIOD_NS) {
        mp_reset_rates(&g_engine, MP_SAMPLE_NETWORK);
        flags |= MP_SAMPLE_NICLIST;
        _lastNicNs = now;
    }
    _lastVisibleNs = _lastVolumeNs = now;
    mp_tick(&g_engine, flags);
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
    _quota.onUpdate = ^(const mp_ai_quota_t *q) {
        MPAppDelegate *s = weakSelf; if (!s) return;
        /* Widget always receives the snapshot (cheap strcmp path) so it is
         * already current when it becomes visible again. */
        [s->_widget.dashboardView updateAIQuota:q animated:s->_widget.isActuallyVisible];
        if ([s popoverVisible]) [s->_popoverView updateAIQuota:q animated:YES];
    };
    /* Frame 0: the widget dashboard renders cached numbers immediately. */
    [_widget.dashboardView updateAIQuota:_quota.quota animated:NO];
}

/* 300 s refresh timer exists only while the AI card is enabled and a
 * dashboard surface is on screen. */
- (void)updateQuotaTimer {
    BOOL need = _settings.showAIQuota && (_widget.isActuallyVisible || [self popoverVisible]);
    if (need && !_quotaTimer) {
        uint64_t iv = (uint64_t)MP_QUOTA_AUTO_INTERVAL_SEC * NSEC_PER_SEC;
        _quotaTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        __weak __typeof__(self) weakSelf = self;
        dispatch_source_set_event_handler(_quotaTimer, ^{
            MPAppDelegate *s = weakSelf; if (!s) return;
            if (s->_settings.showAIQuota && (s->_widget.isActuallyVisible || [s popoverVisible])) [s->_quota refreshIfStale:NO];
        });
        dispatch_source_set_timer(_quotaTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)iv), iv, iv / 10);
        dispatch_resume(_quotaTimer);
    } else if (!need && _quotaTimer) {
        dispatch_source_cancel(_quotaTimer);
        _quotaTimer = nil;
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

- (void)updateProcSampler {
    BOOL need = (_widget.isActuallyVisible && [self drawerOpen:_widget.dashboardView]) ||
                ([self popoverVisible] && [self drawerOpen:_popoverView]);
    if (need && !_procTimer) [self startProcSampler];
    else if (!need && _procTimer) [self stopProcSampler];
}

- (void)startProcSampler {
    if (!_procQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _procQueue = dispatch_queue_create("com.giftedprofessor.macpulse.procs", attr);
    }
    dispatch_async(_procQueue, ^{
        if (g_proc_engine) return;
        g_proc_engine = calloc(1, sizeof(mp_engine_t));
        if (!g_proc_engine) return;
        mp_tick(g_proc_engine, MP_SAMPLE_PROCS); /* prime per-pid CPU baselines */
    });

    __weak __typeof__(self) weakSelf = self;
    uint64_t generation = ++_procGeneration;
    _procTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _procQueue);
    dispatch_source_set_event_handler(_procTimer, ^{
        mp_engine_t *e = g_proc_engine;
        if (!e) return;
        if (!(mp_tick(e, MP_SAMPLE_PROCS) & MP_SAMPLE_PROCS)) return;
        mp_proc_snapshot_t snap;
        memset(&snap, 0, sizeof snap);
        snap.cpu_count = e->top_cpu_count > MP_TOP_PROCS ? MP_TOP_PROCS : e->top_cpu_count;
        snap.mem_count = e->top_mem_count > MP_TOP_PROCS ? MP_TOP_PROCS : e->top_mem_count;
        memcpy(snap.cpu, e->top_cpu, sizeof(mp_proc_t) * snap.cpu_count);
        memcpy(snap.mem, e->top_mem, sizeof(mp_proc_t) * snap.mem_count);
        dispatch_async(dispatch_get_main_queue(), ^{
            MPAppDelegate *s = weakSelf;
            if (s && generation == s->_procGeneration) [s deliverProcs:&snap];
        });
    });
    /* First sample ~0.8 s after priming so per-process CPU deltas are real. */
    dispatch_source_set_timer(_procTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(800 * NSEC_PER_MSEC)),
                              MP_PROC_PERIOD_NS, MP_PROC_PERIOD_NS / 5);
    dispatch_resume(_procTimer);
}

- (void)stopProcSampler {
    if (!_procTimer) return;
    dispatch_source_cancel(_procTimer);
    _procTimer = nil;
    dispatch_async(_procQueue, ^{
        if (!g_proc_engine) return;
        mp_engine_destroy(g_proc_engine);
        free(g_proc_engine);
        g_proc_engine = NULL;
        malloc_zone_pressure_relief(NULL, 0); /* proc tables just freed */
    });
}

- (void)deliverProcs:(const mp_proc_snapshot_t *)s {
    if (!_procTimer) return; /* sampler stopped while in flight */
    MPDashboardView *wv = _widget.dashboardView;
    if (_widget.isActuallyVisible && [self drawerOpen:wv]) {
        [wv updateProcessesTopCPU:s->cpu cpuCount:s->cpu_count topMem:s->mem memCount:s->mem_count];
    }
    if ([self popoverVisible] && [self drawerOpen:_popoverView]) {
        [_popoverView updateProcessesTopCPU:s->cpu cpuCount:s->cpu_count topMem:s->mem memCount:s->mem_count];
    }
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

- (void)updateStatusItem {
    NSStatusBarButton *button = _statusItem.button;
    if (!button) return;

    int lvl = (int)mp_health_level(&g_engine);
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
    pop.animates = YES;
    pop.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    pop.delegate = self;

    MPDashboardView *dv = [[MPDashboardView alloc] initWithHostMode:MPDashboardHostModeMenuBarPopover settings:_settings];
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
    dv.onExpandedSectionChange = ^(MPExpandSection s) { [weakSelf updateProcSampler]; };
    dv.onRefreshAIQuota = ^{
        MPAppDelegate *s = weakSelf; if (!s) return;
        [s->_quota refreshIfStale:YES];
    };
    dv.onOpenDiskScanner = ^(NSString *volPath) {
        MPAppDelegate *s = weakSelf; if (!s) return;
        if (s->_popover.isShown) [s->_popover performClose:nil];
        [s openDiskScannerForVolume:volPath];
    };

    NSViewController *vc = [[NSViewController alloc] init];
    vc.view = dv;
    pop.contentViewController = vc;
    _popover = pop;
    _popoverView = dv;

    [self sampleOnReveal:mp_now_ns()];
    [dv updateAIQuota:_quota.quota animated:NO];
    [dv updateWithEngine:&g_engine animated:NO];
    pop.contentSize = NSMakeSize(MPDashboardWidgetWidth, ceil(dv.idealHeight));
    [pop showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMinY];
    [vc.view.window makeKeyWindow];
    [self updateStatusItem];
    [self maybeRefreshPurgeable:mp_now_ns()];
    [self updateProcSampler];
    if (_settings.showAIQuota) [_quota refreshIfStale:NO]; /* only if > 300 s old */
    [self updateQuotaTimer];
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
    /* Popover view tree is gone: reclaim once AppKit's close teardown drains. */
    mp_pressure_relief_async(300);
}

#pragma mark - Context menu

- (NSMenuItem *)menuItem:(NSString *)title action:(SEL)action key:(NSString *)key {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    item.target = self;
    return item;
}

- (void)showContextMenu {
    NSMenu *menu = [[NSMenu alloc] init];
    [menu addItem:[self menuItem:_settings.widgetVisible ? @"隐藏桌面小组件" : @"显示桌面小组件"
                          action:@selector(menuToggleWidget) key:@""]];
    [menu addItem:[self menuItem:_settings.placementMode == MPPlacementModeFloating ? @"切换为「贴在桌面」" : @"切换为「悬浮置顶」"
                          action:@selector(menuTogglePlacement) key:@""]];
    [menu addItem:[self menuItem:_settings.compactMode ? @"展开完整小组件" : @"切换为精简模式"
                          action:@selector(menuToggleCompact) key:@""]];
    [menu addItem:[self menuItem:@"重置小组件位置" action:@selector(menuResetPosition) key:@""]];
    [menu addItem:[self menuItem:@"✦ AI 智能扫盘…" action:@selector(menuOpenDiskScanner) key:@""]];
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

- (void)menuOpenDiskScanner { [self openDiskScannerForVolume:@"/"]; }

- (void)menuOpenActivityMonitor {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:@"/System/Applications/Utilities/Activity Monitor.app"]];
}

- (void)menuQuit { [NSApp terminate:nil]; }

@end

/* ------------------------------------------------------------------------ */
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        static MPAppDelegate *delegate;
        NSApplication *app = [NSApplication sharedApplication];
        delegate = [[MPAppDelegate alloc] init];
        app.delegate = delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app run];
    }
    return 0;
}
