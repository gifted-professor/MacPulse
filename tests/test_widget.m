#import "MPWidgetController.h"
#import "MPGauges.h"
#include <stdio.h>
#include <stdlib.h>

static void check(BOOL condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL widget: %s\n", message);
        exit(1);
    }
}

/* Keep preferences in memory. No persistent defaults, live monitoring or
   visible surfaces are needed to exercise the real panel and view tree. */
@interface FixtureSettings : MPSettings
@property (nonatomic) NSUInteger writes;
@property (nonatomic) NSPoint saved;
@property (nonatomic) BOOL compact;
@property (nonatomic) MPGlassTheme theme;
@property (nonatomic) BOOL login;
@property (nonatomic) BOOL aiEnabled;
@property (nonatomic) NSUInteger aiMask;
@end
@implementation FixtureSettings {
    BOOL _shown;
}
- (instancetype)init {
    if ((self = [super init])) {
        _aiEnabled = YES;
        _aiMask = MP_AI_POOL_MASK_ALL;
    }
    return self;
}
- (MPGlassTheme)glassTheme { return _theme; }
- (void)setGlassTheme:(MPGlassTheme)theme { _theme = theme; }
- (BOOL)widgetVisible { return _shown; }
- (void)setWidgetVisible:(BOOL)visible {
    _shown = visible;
    [NSNotificationCenter.defaultCenter postNotificationName:MPSettingsDidChangeNotification object:self];
}
- (BOOL)compactMode { return self.compact; }
- (BOOL)showAIQuota { return _aiEnabled; }
- (void)setShowAIQuota:(BOOL)showAIQuota { _aiEnabled = showAIQuota; }
- (NSUInteger)aiQuotaPoolMask { return _aiMask & MP_AI_POOL_MASK_ALL; }
- (void)setAiQuotaPoolMask:(NSUInteger)aiQuotaPoolMask { _aiMask = aiQuotaPoolMask & MP_AI_POOL_MASK_ALL; }
- (BOOL)showVpsTraffic { return YES; }
- (BOOL)launchAtLogin { return _login; }
- (BOOL)enableSystemAlerts { return YES; }
- (BOOL)hasSavedPosition { return _writes > 0; }
- (CGFloat)savedPosX { return _saved.x; }
- (CGFloat)savedPosTopY { return _saved.y; }
- (void)savePositionX:(CGFloat)x topY:(CGFloat)y {
    _saved = NSMakePoint(x, y);
    ++_writes;
}
@end

@interface MPWidgetController (Fixture)
- (void)handleOcclusionChanged:(NSNotification *)note;
- (void)orderPanelFront;
- (void)handleScreenParametersChanged:(NSNotification *)note;
@end

@interface OffscreenWidget : MPWidgetController
@property (nonatomic) NSUInteger occlusionChanges;
@end
@implementation OffscreenWidget
- (void)orderPanelFront {} // Keep the NSPanel occluded throughout.
- (void)handleOcclusionChanged:(NSNotification *)note {
    ++_occlusionChanges;
    [super handleOcclusionChanged:note];
}
@end

@interface MPDashboardView (Fixture)
- (void)setSection:(MPExpandSection)section;
- (void)aiSwitchChanged:(NSSwitch *)sender;
@end

@interface ShortScreen : NSObject
@end
@implementation ShortScreen
- (NSRect)visibleFrame { return NSMakeRect(0, 0, 900, 590); }
@end

static void spin(NSTimeInterval seconds) {
    @autoreleasepool {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
        [CATransaction flush];
    }
}

static void hydrate(MPDashboardView *view) {
    static mp_engine_t engine = {
        .cpu = {.total_pct = 37, .core_count = 8},
        .mem = {.total_bytes = (16ULL << 30), .used_bytes = (6ULL << 30)},
        .hardware = {.gpu_available=true, .gpu_util_pct=45, .gpu_alloc_bytes=6ULL << 30,
                     .nvme_available=true, .nvme_read_bps=128ULL << 20, .nvme_write_bps=12ULL << 10,
                     .footprint_available=true, .top_proc_phys_footprint=9ULL << 30},
        .volumes = {{.is_system_root = true, .path = "/", .total_bytes = (500ULL << 30)}},
        .volume_count = 5, .volumes_version = 1
    };
    mp_ai_quota_t ai = {
        .claude = {.available=true, .primary_used_pct=30},
        .codex = {.available=true, .primary_used_pct=7},
        .agy_gemini = {.available=true, .primary_used_pct=11, .primary_window_mins=300,
                       .secondary_window_mins=10080, .has_secondary=true, .secondary_used_pct=18.4f},
        .agy_3p = {.available=true, .primary_used_pct=0, .stale=true}
    };
    mp_vps_quota_t vps = {.node_count = MP_VPS_MAX_NODES};
    mp_ts_state_t ts = {.available = true, .online_peers = 7, .total_peers = 9};
    [view applySettingsAnimated:NO];
    [view updateWithEngine:&engine animated:NO];
    [view updateAIQuota:&ai animated:NO];
    [view updateVpsQuota:&vps animated:NO];
    [view updateTailscaleStatus:&ts apiPort:18791 localAPI:YES tailscaleAPI:NO];
}

static void verifyLabel(CALayer *parent, NSString *name) {
    for (CALayer *item in parent.sublayers) {
        if (item.hidden || ![item isKindOfClass:CATextLayer.class]) continue;
        CATextLayer *label = (CATextLayer *)item;
        if (![label.string isEqual:name]) continue;
        check([[item valueForKey:@"textWidth"] doubleValue] <= label.frame.size.width, "quota text truncated");
        return;
    }
    fprintf(stderr, "Missing text %s\n", name.UTF8String);
    exit(1);
}

static void verifyDashboard(MPDashboardView *view) {
    [view setSection:MPExpandSectionSettings];
    check([[view valueForKey:@"hasAIQuota"] boolValue], "AI quota missing");
    check([[view valueForKey:@"vpsRowCount"] intValue] == MP_VPS_MAX_NODES, "VPS quota missing");
    CATextLayer *api = [view valueForKey:@"apiStatusLabel"];
    check([[api string] containsString:@"7/9"], "Tailscale and API state not restored");
    NSView *aiCard = [view valueForKey:@"aiCard"];
    check(aiCard.frame.size.height == 253, "AI quota card geometry");
    verifyLabel(aiCard.layer, @"部分过期");
    NSUInteger row = 0;
    for (NSView *v in aiCard.subviews) {
        if (v.frame.size.height != 44) continue;
        check(row < 4 && v.frame.origin.y == 36 + row * 54 && NSMaxY(v.frame) <= NSHeight(aiCard.bounds),
              "AI row overlap or clipping");
        verifyLabel(v.layer, @[@"Claude", @"Codex", @"AGY Gemini", @"AGY Claude / GPT"][row]);
        verifyLabel(v.layer, @[@"剩 70%", @"剩 93%", @"剩 89%", @"剩 100%"][row]);
        if (row == 2) verifyLabel(v.layer, @"5h已用 11% · 周额度 18.4%");
        ++row;
    }
    check(row == 4, "missing AI rows");
    NSView *hardware = [view valueForKey:@"hardwareCard"];
    verifyLabel(hardware.layer, @"GPU 45% · 6.0 GB");
    verifyLabel(hardware.layer, @"单进程最高 9.0 GB");
    verifyLabel(hardware.layer, @"NVMe 读 128 MB/s");
    verifyLabel(hardware.layer, @"NVMe 写 12 KB/s");
    [view fitToScreen:(NSScreen *)(id)[ShortScreen new]];
    CGFloat expected = view.hostMode == MPDashboardHostModeDesktopWidget ? 578 : 542;
    check(view.idealHeight == expected, "visible frame clamp");
    [view setFrameSize:NSMakeSize(MPDashboardWidgetWidth, expected)];
    [view layoutSubtreeIfNeeded];
    NSScrollView *scroll = [view valueForKey:@"scrollView"];
    NSView *body = scroll.documentView;
    check(scroll.hasVerticalScroller && body.frame.size.height > expected, "natural document height retained");
    NSView *drawer = [view valueForKey:@"setDrawer"];
    [body scrollRectToVisible:drawer.frame];
    check(NSMaxY(scroll.documentVisibleRect) >= NSMaxY(drawer.frame), "drawer scroll reachability");
    if (view.window) {
        MPArcGaugeView *cpu = [view valueForKey:@"cpuGauge"];
        CALayer *mask = [cpu valueForKey:@"maskLayer"];
        api.contentsScale = 0.5;
        mask.contentsScale = 0.5;
        [view viewDidChangeBackingProperties];
        [cpu viewDidChangeBackingProperties];
        check(api.contentsScale == view.window.backingScaleFactor, "dashboard backing scale");
        check(mask.contentsScale == view.window.backingScaleFactor, "gauge mask backing scale");
        [view fitToScreen:view.window.screen];
    }
}

static void occlusion(NSPanel *p) {
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidChangeOcclusionStateNotification object:p];
}

static void simulateMove(OffscreenWidget *widget, NSPanel *panel) {
    [widget windowDidMove:[NSNotification notificationWithName:NSWindowDidMoveNotification object:panel]];
}

static void invoke(MPDashboardView *d) {
    check(d.onRefreshAIQuota && d.onRefreshVpsQuota && d.onOpenDiskScanner && d.onExpandedSectionChange,
          "creation hook did not rebind all four callbacks");
    d.onRefreshAIQuota();
    d.onRefreshVpsQuota();
    d.onOpenDiskScanner(@"/");
    verifyDashboard(d);
}

static NSView *findRow(NSView *parent, NSString *text) {
    if (parent.hidden) return nil;
    for (NSView *v in parent.subviews) {
        NSView *hit = findRow(v, text);
        if (hit) return hit;
    }
    for (CALayer *l in parent.layer.sublayers)
        if (!l.hidden && [l isKindOfClass:CATextLayer.class] && [((CATextLayer *)l).string isEqual:text]) return parent;
    return nil;
}

static void click(NSView *parent, NSString *text) {
    NSView *v = findRow(parent, text);
    if (!v) { fprintf(stderr, "Missing row %s\n", text.UTF8String); exit(1); }
    void (^action)(void) = [v valueForKey:@"onClick"];
    check(action != nil, "row is not clickable");
    action();
}

static mp_proc_item_t item(const char *name, pid_t pid, uint32_t count, float cpu, bool system) {
    mp_proc_item_t p = {.pid = pid, .start_abstime = system ? 0 : 1000 + (uint64_t)pid, .cpu_pct = cpu,
                        .mem_bytes = 3ULL << 30, .count = count, .system = system};
    strlcpy(p.name, name, sizeof p.name);
    return p;
}

static void verifyProcesses(MPDashboardView *view) {
    static mp_engine_t e = {.cpu = {.total_pct = 60, .core_count = 8}, .mem = {.total_bytes = 16ULL << 30}};
    mp_proc_board_t b = {.cpu_count = 3, .mem_count = 1, .cpu_family_count = 2, .mem_family_count = 1,
                         .unaccounted_cpu_pct = 310, .system_sampled = true};
    b.cpu[0] = item("mds_stores", 90, 1, 300, true);
    b.cpu[1] = item("ffmpeg", 41, 1, 90, false);
    b.cpu[2] = item("ffmpeg", 42, 1, 80, false);
    b.cpu_family[0] = b.cpu[0];
    b.cpu_family[1] = item("ffmpeg", 41, 4, 350, false);
    b.mem[0] = b.mem_family[0] = item("Chrome Helper", 50, 12, 5, false);

    __block int inspected = 0, acted = 0;
    __block mp_proc_action_t last = MP_PROC_ACTION_RESTORE;
    view.onInspectProcess = ^(mp_proc_item_t p) { inspected = p.pid; };
    view.onProcessAction = ^(mp_proc_item_t p, mp_proc_action_t a) { acted = p.pid; last = a; };
    [view setSection:MPExpandSectionCPU];
    [view updateWithEngine:&e animated:NO];
    [view updateProcessBoard:&b];
    NSView *drawer = [view valueForKey:@"cpuDrawer"];
    check(findRow(drawer, @"ffmpeg ×4") != nil, "family row");
    CGFloat closed = drawer.frame.size.height;

    click(drawer, @"[系统] mds_stores");
    check(!inspected && findRow(drawer, @"系统进程，仅供查看"), "system rows are read-only and never inspected");
    check(!findRow(drawer, @"温和停止…") && !findRow(drawer, @"后台降级"), "system row offers an action");
    check(drawer.frame.size.height > closed, "detail has no room");

    click(drawer, @"ffmpeg ×4");
    check(inspected == 41 && findRow(drawer, @"正在读取…") && !findRow(drawer, @"温和停止…"), "action before identity is known");
    mp_proc_detail_t d = {.pid = 41, .start_abstime = 7, .alive = true, .actionable = true};
    [view updateProcessDetail:&d];
    check(!findRow(drawer, @"温和停止…"), "answer for a recycled PID accepted");
    d.start_abstime = 1041;
    strlcpy(d.script, "render.py", sizeof d.script);
    [view updateProcessDetail:&d];
    check(findRow(drawer, @"ffmpeg ×4 · 占用最高 PID 41 · render.py") && findRow(drawer, @"操作只影响此 PID"), "script and family scope");
    click(drawer, @"温和停止…");
    check(acted == 41 && last == MP_PROC_ACTION_TERMINATE, "stop request");
    click(drawer, @"后台降级");
    check(last == MP_PROC_ACTION_BACKGROUND, "demote request");
    d.background = true;
    [view updateProcessDetail:&d];
    /* The longer caption needs a wider chip, clear of its neighbours. */
    NSView *restore = findRow(drawer, @"恢复优先级"), *stop = findRow(drawer, @"温和停止…");
    verifyLabel(restore.layer, @"恢复优先级");
    check(NSMaxX(restore.frame) < NSMinX(stop.frame) && NSMaxX(stop.frame) <= NSWidth(stop.superview.bounds), "action chips overlap");
    check(NSMaxX([[view valueForKey:@"detailState"] frame]) <= NSMinX(restore.frame), "state runs under the chips");
    click(drawer, @"恢复优先级");
    check(last == MP_PROC_ACTION_RESTORE, "restore request");

    /* Another member became the heaviest. The row stays selected, the actions stay on 41. */
    NSView *row = findRow(drawer, @"ffmpeg ×4");
    inspected = acted = 0;
    b.cpu_family[1] = item("ffmpeg", 42, 5, 360, false);
    [view updateProcessBoard:&b];
    check(findRow(drawer, @"ffmpeg ×5") == row && [[row valueForKey:@"selected"] boolValue], "family selection lost");
    check(findRow(drawer, @"ffmpeg ×5 · PID 41 · render.py") && inspected == 41, "selected process changed or not looked at again");
    click(drawer, @"恢复优先级");
    check(acted == 41, "action moved to another process");
    d.alive = d.actionable = false;
    [view updateProcessDetail:&d];
    check(findRow(drawer, @"进程已退出") && !findRow(drawer, @"恢复优先级"), "exited process offers an action");
    [view updateProcessBoard:&b];
    check(inspected == 42 && findRow(drawer, @"ffmpeg ×5 · 占用最高 PID 42") && findRow(drawer, @"正在读取…"), "selection did not move on");
    click(drawer, @"ffmpeg ×5");
    check(![[row valueForKey:@"selected"] boolValue] && drawer.frame.size.height == closed, "second click closes the detail");
    click(drawer, @"ffmpeg ×5");
    d = (mp_proc_detail_t){.pid = 42, .start_abstime = 1042, .alive = true, .policy_invalid = true};
    [view updateProcessDetail:&d];
    check(findRow(drawer, @"安全策略文件无效，操作已锁定") && !findRow(drawer, @"远程或网络服务，已锁定") && !findRow(drawer, @"温和停止…"),
          "invalid policy shown as a service");
    d.policy_invalid = false;
    d.daemon = true;
    [view updateProcessDetail:&d];
    check(findRow(drawer, @"远程或网络服务，已锁定") != nil, "service");
    d.daemon = false;
    [view updateProcessDetail:&d];
    check(findRow(drawer, @"受保护进程，仅供查看") && !findRow(drawer, @"温和停止…"), "protected process offers an action");
    b.cpu_family[1] = item("ffmpeg", 41, 4, 350, false);
    [view updateProcessBoard:&b];

    /* 350 % next to a ring that ends at 100 %. */
    NSView *scale = findRow(drawer, @"单核 100% · 满载 800%");
    check(scale != nil, "per-core scale");
    verifyLabel(scale.layer, @"单核 100% · 满载 800%");
    check(NSMaxX([[view valueForKey:@"cpuScale"] frame]) < NSMaxX([[view valueForKey:@"cpuDrawerLoad"] frame]) -
          [[[view valueForKey:@"cpuDrawerLoad"] valueForKey:@"textWidth"] doubleValue], "scale runs into the load");

    click(drawer, @"按应用聚合");
    check(!findRow(drawer, @"ffmpeg ×4") && findRow(drawer, @"ffmpeg") && drawer.frame.size.height == closed, "single processes");
    click(drawer, @"按应用聚合");
    check(findRow(drawer, @"ffmpeg ×4") != nil, "back to families");

    [view setSection:MPExpandSectionMemory];
    [view updateProcessBoard:&b];
    NSView *memory = [view valueForKey:@"memDrawer"];
    check(findRow(memory, @"Chrome Helper ×12") != nil, "memory family");
    e.mem.swap_stale_info = true;
    [view updateWithEngine:&e animated:NO];
    check(findRow(memory, @"Swap 历史峰值残留，当前无压力") != nil, "stale swap hint");
    e.mem.swap_stale_info = false;
    e.mem.swap_thrashing = true;
    e.mem.swapin_pages_per_sec = 4200;
    [view updateWithEngine:&e animated:NO];
    check(findRow(memory, @"换页抖动 · 换入 4200 页/秒") != nil, "thrash hint");
    e.mem.swap_thrashing = false;
    [view setSection:MPExpandSectionNone];
    view.onInspectProcess = nil;
    view.onProcessAction = nil;
}

static void verifyNetVolumes(MPDashboardView *view) {
    NSView *storage = [view valueForKey:@"storageCard"];
    CGFloat before = storage.frame.size.height, ideal = view.idealHeight;
    mp_net_volume_t v[2] = {
        {.name = "影视素材", .path = "/Volumes/a", .total_bytes = 1000000000000, .available_bytes = 60000000000,
         .used_pct = 94, .status = MP_HEALTH_CRITICAL},
        {.name = "离线", .path = "/Volumes/b"},
    };
    [view updateNetVolumes:v count:2];
    check(findRow(storage, @"网络存储 · SMB（系统缓存容量）") && findRow(storage, @"影视素材") && findRow(storage, @"容量未知"),
          "SMB rows");
    check(storage.frame.size.height > before && view.idealHeight > ideal, "SMB rows have no room");
    NSView *row = findRow(storage, @"影视素材");
    check(NSMaxY(row.frame) <= NSHeight(storage.bounds), "SMB row clipped");
    const float used[] = {84.4f, 84.6f, 99.5f, 0.4f};
    const char *shown[] = {"84%", "85%", "100%", "0%"};
    for (int i = 0; i < 4; ++i) {
        v[0].used_pct = used[i];
        [view updateNetVolumes:v count:2];
        check([[[view valueForKey:@"storageCard"] description] length] &&
              findRow(storage, [NSString stringWithFormat:@"剩 60.0 GB · %s", shown[i]]), "SMB percentage not rounded");
    }
    [view updateNetVolumes:v count:0];
    check(storage.frame.size.height == before && !findRow(storage, @"影视素材"), "unmounted share retained");
}

/* Clusters, the "+N 项" summary and the Preboot notice. */
static void verifyHealth(MPDashboardView *view) {
    static mp_engine_t e = {
        .cpu = {.total_pct = 20, .core_count = 15}, .mem = {.total_bytes = 64ULL << 30, .used_bytes = 20ULL << 30},
        .clusters = {.p_core_count = 10, .s_core_count = 5, .cluster_count = 2, .has_s_cluster = true,
                     .valid = true, .p_core_pct = 41.6f, .s_core_pct = 7},
        .volumes = {{.name = "Macintosh HD", .is_system_root = true, .path = "/", .total_bytes = 500LL << 30, .available_bytes = 8200000000}},
        .volume_count = 1, .volumes_version = 9
    };
    NSView *header = [view valueForKey:@"header"];
    [view setSection:MPExpandSectionCPU];
    [view updateWithEngine:&e animated:NO];
    NSView *drawer = [view valueForKey:@"cpuDrawer"];
    check(findRow(drawer, @"P-Core 42% · S-Core 7%") != nil, "cluster line");
    CGFloat tall = drawer.frame.size.height;
    e.clusters = (mp_clusters_t){.e_core_count = 4, .p_core_count = 6, .s_core_count = 2, .cluster_count = 3, .has_s_cluster = true, .valid = true,
                                 .e_core_pct = 1, .p_core_pct = 2, .s_core_pct = 3};
    [view updateWithEngine:&e animated:NO];
    check(findRow(drawer, @"E-Core 1% · P-Core 2% · S-Core 3%") != nil, "three clusters");
    e.clusters = (mp_clusters_t){.e_core_count = 4, .p_core_count = 6, .cluster_count = 2, .valid = true, .e_core_pct = 1, .p_core_pct = 2};
    [view updateWithEngine:&e animated:NO];
    check(findRow(drawer, @"E-Core 1% · P-Core 2%") != nil, "no empty S-Core on a two-cluster chip");
    e.clusters = (mp_clusters_t){.p_core_count = 8, .cluster_count = 1, .valid = true, .p_core_pct = 2};
    [view updateWithEngine:&e animated:NO];
    check(!findRow(drawer, @"P-Core 2%") && drawer.frame.size.height == tall - 17, "a single cluster takes no room");
    [view setSection:MPExpandSectionNone];

    check(findRow(header, @"运行流畅") && !header.toolTip, "healthy header");
    CGFloat plain = view.idealHeight;
    NSView *body = [view valueForKey:@"content"];
    CGFloat natural = body.frame.size.height;
    __block int opened = 0;
    view.onOpenSoftwareUpdate = ^{ ++opened; };
    e.apfs = (mp_apfs_sys_t){.valid = true, .preboot_bytes = 10714337280ULL, .update_bytes = 56967168ULL};
    [view updateWithEngine:&e animated:NO];
    check(findRow(header, @"运行流畅") && !findRow(body, @"软件更新 ›") && !header.toolTip, "clean Cryptexes baseline stays healthy");
    e.apfs = (mp_apfs_sys_t){.valid = true, .preboot_bytes = 18000000000ULL};
    [view updateWithEngine:&e animated:NO];
    check(findRow(header, @"Preboot 占 18.0 GB（疑似待装系统更新）") != nil, "Preboot in the header");
    check(findRow(body, @"安装更新并重启后会自动释放") && body.frame.size.height == natural + 32, "Preboot notice has room");
    click(body, @"软件更新 ›");
    check(opened == 1, "notice opens Software Update");
    e.volumes[0].status = MP_HEALTH_CRITICAL;
    e.volumes_version++;
    e.cpu.total_pct = 75;
    [view updateWithEngine:&e animated:NO];
    check(findRow(header, @"主盘空间不足 +2 项") && findRow(header, @"Macintosh HD 仅剩 8.2 GB"), "main issue and the count of the rest");
    check(findRow(body, @"Preboot 占 18.0 GB（疑似待装系统更新）") != nil, "notice carries the size behind another issue");
    NSArray *lines = [header.toolTip componentsSeparatedByString:@"\n"];
    check(lines.count == 3 && [lines[0] isEqual:@"严重 · 主盘空间不足：Macintosh HD 仅剩 8.2 GB"] &&
          [lines[1] hasPrefix:@"提醒 · CPU 负载较高"] && [lines[2] containsString:@"Preboot 占 18.0 GB"], "tooltip lists every issue");
    e.apfs.valid = false;
    e.volumes[0].status = MP_HEALTH_GOOD;
    e.volumes_version++;
    e.cpu.total_pct = 20;
    [view updateWithEngine:&e animated:NO];
    check(view.idealHeight == plain && body.frame.size.height == natural && !findRow(body, @"软件更新 ›") && !header.toolTip, "notice goes away");
    view.onOpenSoftwareUpdate = nil;
}

/* Which half of the line says what, and every state of the notification permission. */
static void verifySettings(MPDashboardView *view, FixtureSettings *prefs) {
    [view setSection:MPExpandSectionNone];
    prefs.login = NO;
    [view setSection:MPExpandSectionSettings];
    NSSwitch *login = [view valueForKey:@"loginSwitch"];
    check(login.state == NSControlStateValueOff, "login switch");
    [view setSection:MPExpandSectionNone];
    prefs.login = YES;                       /* changed by the service script meanwhile */
    [view setSection:MPExpandSectionSettings];
    check(login.state == NSControlStateValueOn, "login switch not refreshed on opening");

    CATextLayer *line = [view valueForKey:@"apiStatusLabel"];
    void (^status)(mp_ts_state_t, BOOL, BOOL, NSString *) = ^(mp_ts_state_t ts, BOOL local, BOOL mesh, NSString *expected) {
        [view updateTailscaleStatus:&ts apiPort:18791 localAPI:local tailscaleAPI:mesh];
        if (![line.string isEqual:expected]) { fprintf(stderr, "FAIL status: %s\n", [line.string UTF8String]); exit(1); }
        check([[line valueForKey:@"textWidth"] doubleValue] <= line.frame.size.width, "status line truncated");
    };
    status((mp_ts_state_t){.self_ip = "100.64.0.1"}, YES, NO, @"API :18791 运行中 · TS 已连接");
    status((mp_ts_state_t){.self_ip = "100.64.0.1"}, NO, NO, @"API :18791 已关闭 · TS 已连接");
    status((mp_ts_state_t){.self_ip = "100.64.0.1"}, YES, YES, @"API :18791 (100.64.0.1) · TS 已连接");
    status((mp_ts_state_t){.available = true, .self_ip = "100.164.200.100", .online_peers = 17, .total_peers = 19, .from_cache = true}, YES, YES,
           @"API :18791 (100.164.200.100) · TS 17/19在线（缓存）");
    status((mp_ts_state_t){.available = true, .online_peers = 7, .total_peers = 9, .error_msg = "Tailscale 状态不可用"}, YES, NO,
           @"API :18791 运行中 · TS 7/9在线（缓存）");
    status((mp_ts_state_t){.self_ip = "100.64.0.1", .error_msg = "Tailscale 状态不可用"}, YES, NO, @"API :18791 运行中 · TS 状态未知");
    status((mp_ts_state_t){.error_msg = "未安装 Tailscale"}, YES, NO, @"API :18791 运行中 · TS 未安装");
    status((mp_ts_state_t){.error_msg = "Tailscale 未连接"}, YES, YES, @"API :18791 运行中 · TS 未连接");

    mp_vps_quota_t vps = {.node_count = 1, .source = "ssh_mux"};
    [view updateVpsQuota:&vps animated:NO];
    check([[[view valueForKey:@"vpsRefreshBtn"] toolTip] containsString:@"SSH 直连"], "source shown as an internal name");

    NSDictionary *states = @{@(MPAlertAuthorizationNotDetermined): @"未授权 · 点此请求", @(MPAlertAuthorizationRequesting): @"等待系统授权…",
                             @(MPAlertAuthorizationAuthorized): @"已授权", @(MPAlertAuthorizationDenied): @"已拒绝 · 去系统设置开启",
                             @(MPAlertAuthorizationUnavailable): @"当前不可用"};
    NSView *chip = [view valueForKey:@"alertChip"], *toggle = [view valueForKey:@"alertSwitch"];
    __block int resolved = 0;
    MPSettings.resolveAlertAuthorization = ^{ ++resolved; };
    for (NSNumber *state in states) {
        MPSettings.alertAuthorization = state.integerValue;
        [view applySettingsAnimated:NO];
        verifyLabel(chip.layer, states[state]);
        check(NSMaxX(chip.frame) < NSMinX(toggle.frame), "permission runs into the switch");
        BOOL act = [state isEqual:@(MPAlertAuthorizationNotDetermined)] || [state isEqual:@(MPAlertAuthorizationDenied)];
        check([[chip valueForKey:@"interactive"] boolValue] == act, "only an open question or a refusal is clickable");
    }
    ((void (^)(void))[chip valueForKey:@"onClick"])();
    check(resolved == 1, "permission click");
    MPSettings.resolveAlertAuthorization = nil;
    MPSettings.alertAuthorization = MPAlertAuthorizationUnavailable;
    [view applySettingsAnimated:NO];

    /* Per-pool AI visibility chips in settings drawer: layout, live height resize, master switch interplay. */
    NSArray<NSView *> *poolChips = [view valueForKey:@"chipsAIPools"];
    check(poolChips.count == 4, "expected 4 AI pool chips");
    check(NSMinX(poolChips[0].frame) > 65.0, "AI pool chips clear of row title");
    for (NSUInteger i = 1; i < poolChips.count; i++) {
        check(NSMaxX(poolChips[i - 1].frame) < NSMinX(poolChips[i].frame), "AI pool chips must not overlap");
    }
    NSView *aiCard = [view valueForKey:@"aiCard"];
    check(!aiCard.hidden && aiCard.frame.size.height == 253, "4 pools height 253");
    ((void (^)(void))[poolChips[0] valueForKey:@"onClick"])(); /* hide Claude -> 3 pools */
    check(prefs.aiQuotaPoolMask == 0x0E && !aiCard.hidden && aiCard.frame.size.height == 199, "3 pools height 199");
    ((void (^)(void))[poolChips[2] valueForKey:@"onClick"])(); /* hide Gemini -> 2 pools */
    check(prefs.aiQuotaPoolMask == 0x0A && !aiCard.hidden && aiCard.frame.size.height == 145, "2 pools height 145");
    ((void (^)(void))[poolChips[3] valueForKey:@"onClick"])(); /* hide AGY 3P -> 1 pool (Codex) */
    check(prefs.aiQuotaPoolMask == 0x02 && !aiCard.hidden && aiCard.frame.size.height == 91, "1 pool height 91");
    [view setSection:MPExpandSectionCodex];
    check(view.expandedSection == MPExpandSectionCodex, "codex drawer opens while codex enabled");
    prefs.aiQuotaPoolMask = 0x00;
    [view applySettingsAnimated:NO];
    check(aiCard.hidden && view.expandedSection == MPExpandSectionNone, "hiding codex hides card and closes codex drawer");
    [view setSection:MPExpandSectionSettings];
    NSSwitch *aiSwitch = [view valueForKey:@"aiSwitch"];
    prefs.showAIQuota = NO;
    [view applySettingsAnimated:NO];
    check(aiSwitch.state == NSControlStateValueOff && poolChips[1].alphaValue < 0.6, "master off dims pool chips");
    ((void (^)(void))[poolChips[1] valueForKey:@"onClick"])(); /* click Codex chip while master off -> shows only Codex */
    check(prefs.showAIQuota && prefs.aiQuotaPoolMask == 0x02 && !aiCard.hidden && aiCard.frame.size.height == 91,
          "clicking a pool chip while master off enables only that pool");
    /* Restore all 4 pools for subsequent checks. */
    prefs.aiQuotaPoolMask = 0x00;
    prefs.showAIQuota = NO;
    [view applySettingsAnimated:NO];
    aiSwitch.state = NSControlStateValueOn;
    [view aiSwitchChanged:aiSwitch];
    check(prefs.showAIQuota && prefs.aiQuotaPoolMask == MP_AI_POOL_MASK_ALL && aiCard.frame.size.height == 253,
          "turning master on with 0 mask restores all 4 pools");
}

static double linear(double v) { return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4); }
static double luminance(CGColorRef color, double background) {
    NSColor *c = [[NSColor colorWithCGColor:color] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    CGFloat a = c.alphaComponent, inv = (1 - a) * background;
    return 0.2126 * linear(c.redComponent * a + inv) + 0.7152 * linear(c.greenComponent * a + inv) + 0.0722 * linear(c.blueComponent * a + inv);
}

/* WCAG AA (4.5:1) for every visible label, against a panel lighter than any card uses. */
static NSUInteger verifyContrast(NSView *view) {
    if (view.hidden) return 0;
    NSUInteger n = 0;
    for (CALayer *l in view.layer.sublayers) {
        if (l.hidden || ![l isKindOfClass:CATextLayer.class] || ![[(CATextLayer *)l string] length]) continue;
        double bg = 0.16, back = linear(bg), text = luminance(((CATextLayer *)l).foregroundColor, bg);
        double ratio = (MAX(text, back) + 0.05) / (MIN(text, back) + 0.05);
        if (ratio < 4.5) { fprintf(stderr, "FAIL contrast %.2f %s\n", ratio, [[(CATextLayer *)l string] UTF8String]); exit(1); }
        ++n;
    }
    for (NSView *v in view.subviews) n += verifyContrast(v);
    return n;
}

/* An offscreen layer never animates, so this records what its transaction asks for. */
@interface ProbeLayer : CALayer
@property (nonatomic) CFTimeInterval fade;
@end
@implementation ProbeLayer
- (void)setBackgroundColor:(CGColorRef)color {
    _fade = CATransaction.disableActions ? 0 : CATransaction.animationDuration;
    [super setBackgroundColor:color];
}
@end

static void verifyTheme(MPDashboardView *view, FixtureSettings *prefs) {
    __block BOOL clear = NO, still = NO;
    MPDashboardView.reduceTransparency = ^{ return clear; };
    MPDashboardView.reduceMotion = ^{ return still; };
    void (^announce)(void) = ^{
        [NSWorkspace.sharedWorkspace.notificationCenter
            postNotificationName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
    };
    NSVisualEffectView *blur = [view valueForKey:@"effect"];
    CALayer *aura = [view valueForKey:@"aura"];
    CAGradientLayer *tint = [view valueForKey:@"tint"];
    NSView *card = [view valueForKey:@"cpuCard"];
    CATextLayer *faint = [view valueForKey:@"cpuCores"];
    NSView *gear = [view valueForKey:@"btnGear"];
    prefs.theme = MPGlassThemeFrosted;
    [view setSection:MPExpandSectionSettings];
    [view applySettingsAnimated:NO];
    check(!blur.hidden && view.effectiveTheme == MPGlassThemeFrosted, "glass theme blurs");
    CGFloat alpha = CGColorGetAlpha(faint.foregroundColor), border = card.layer.borderWidth;
    check(alpha < 0.5, "glass keeps its faint labels");

    void (^solid)(const char *) = ^(const char *why) {
        check(view.effectiveTheme == MPGlassThemeHighContrast && blur.hidden && aura.hidden, why);
        for (id c in tint.colors) check(CGColorGetAlpha((__bridge CGColorRef)c) == 1, "solid background");
        check([tint.colors.firstObject isEqual:tint.colors.lastObject], "flat background");
        check(card.layer.borderWidth >= 1 && CGColorGetAlpha(card.layer.borderColor) >= 0.6, "clear card border");
        NSUInteger labels = verifyContrast([view valueForKey:@"content"]);
        check(labels > 40, "labels inspected");
        /* Whatever can be clicked shows where it begins and ends. */
        NSMutableArray<NSView *> *controls = [[view valueForKey:@"chipsTheme"] mutableCopy];
        for (NSString *title in @[@"重置位置", @"退出", @"2秒"]) [controls addObject:findRow([view valueForKey:@"setDrawer"], title)];
        for (NSView *c in controls)
            check(c.layer.borderWidth >= 1 && luminance(c.layer.borderColor, 0.16) > 0.2, "chip without a visible border");
        CALayer *circle = [gear valueForKey:@"circleLayer"];
        check(circle.borderWidth == 1 && CGColorGetAlpha(circle.borderColor) >= 0.6, "icon button without a visible border");
    };
    void (^glass)(const char *) = ^(const char *why) {
        check(view.effectiveTheme == MPGlassThemeFrosted && !blur.hidden && !aura.hidden &&
              CGColorGetAlpha(faint.foregroundColor) == alpha && card.layer.borderWidth == border, why);
        check(((CALayer *)[gear valueForKey:@"circleLayer"]).borderWidth < 1 && !findRow([view valueForKey:@"setDrawer"], @"退出").layer.borderWidth,
              "glass keeps its borderless buttons");
    };
    prefs.theme = MPGlassThemeHighContrast;
    [view applySettingsAnimated:NO];
    solid("high contrast theme is opaque");
    NSArray<NSView *> *chips = [view valueForKey:@"chipsTheme"];
    check(chips.count == 4 && [[chips[3] valueForKey:@"selected"] boolValue] && !NSIntersectsRect(chips[0].frame, NSMakeRect(11, 65, 70, 20)),
          "theme chips fit their row");
    prefs.theme = MPGlassThemeFrosted;
    [view applySettingsAnimated:NO];
    glass("back to glass");

    clear = YES;
    announce();
    solid("reduce transparency switches to solid");
    check(prefs.theme == MPGlassThemeFrosted && [[chips[2] valueForKey:@"selected"] boolValue], "saved theme untouched");
    clear = NO;
    announce();
    glass("saved theme restored");

    check(![[view valueForKey:@"reduceMotion"] boolValue], "motion on");
    still = YES;
    announce();
    check([[view valueForKey:@"reduceMotion"] boolValue], "motion off");
    MPDashboardView.reduceTransparency = nil;
    MPDashboardView.reduceMotion = nil;
    check(MPDashboardView.reduceMotion() == NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion, "system provider restored");
    prefs.theme = MPGlassThemeMidnight;
    [view setSection:MPExpandSectionNone];
    [view applySettingsAnimated:NO];
}

/* Rows of a list stay quiet until they are selected. */
static void verifyRowBorders(MPDashboardView *view, FixtureSettings *prefs) {
    mp_proc_board_t b = {.cpu_count = 2, .cpu_family_count = 2};
    b.cpu[0] = b.cpu_family[0] = item("ffmpeg", 41, 1, 90, false);
    b.cpu[1] = b.cpu_family[1] = item("node", 42, 1, 80, false);
    prefs.theme = MPGlassThemeHighContrast;
    [view applySettingsAnimated:NO];
    [view setSection:MPExpandSectionCPU];
    [view updateProcessBoard:&b];
    NSView *drawer = [view valueForKey:@"cpuDrawer"];
    click(drawer, @"ffmpeg");
    check(findRow(drawer, @"ffmpeg").layer.borderWidth >= 1 && !findRow(drawer, @"node").layer.borderWidth, "row borders");
    check(findRow(drawer, @"打开活动监视器").layer.borderWidth >= 1 && findRow(drawer, @"按应用聚合").layer.borderWidth >= 1, "drawer buttons");
    prefs.theme = MPGlassThemeMidnight;
    [view setSection:MPExpandSectionNone];
    [view applySettingsAnimated:NO];
}

static void verifyHover(MPDashboardView *view) {
    NSView *button = [view valueForKey:@"btnGear"];
    ProbeLayer *probe = [ProbeLayer layer];
    CALayer *circle = [button valueForKey:@"circleLayer"];
    [button setValue:probe forKey:@"circleLayer"];
    MPDashboardView.reduceMotion = ^{ return NO; };
    [button mouseEntered:[NSEvent new]];
    check(fabs(probe.fade - 0.12) < 1e-6, "hover fade is gone");
    MPDashboardView.reduceMotion = ^{ return YES; };
    [button mouseExited:[NSEvent new]];
    check(probe.fade == 0, "hover fades although motion is reduced");
    MPDashboardView.reduceMotion = ^{ return NO; };
    [button setValue:circle forKey:@"circleLayer"];
}

/* A tall drawer may push the window up. That is not a position the user chose. */
static void verifyAnchor(OffscreenWidget *widget, FixtureSettings *prefs) {
    NSPanel *panel = [widget valueForKey:@"panel"];
    NSRect screen = (panel.screen ?: NSScreen.screens.firstObject).visibleFrame;
    CGFloat top = NSMinY(screen) + 300;
    [widget updateHeightTo:200 animated:NO];
    [panel setFrameOrigin:NSMakePoint(NSMinX(screen) + 40, top - 200)];
    simulateMove(widget, panel);
    [widget flushPendingPosition];
    check(prefs.saved.y == top, "dragged position");
    [widget updateHeightTo:500 animated:NO];
    check(NSMaxY(panel.frame) >= NSMinY(screen) + 500 && NSMinY(panel.frame) >= NSMinY(screen), "drawer stays on screen");
    check(prefs.saved.y == top, "drawer overwrote the saved position");
    [widget handleScreenParametersChanged:nil];
    check(prefs.saved.y == top && NSMaxY(panel.frame) > top, "display change overwrote the saved position");
    [widget updateHeightTo:200 animated:NO];
    check(NSMaxY(panel.frame) == top && prefs.saved.y == top, "window did not return");
    /* Dragged while it is pushed up: that position counts. */
    [widget updateHeightTo:500 animated:NO];
    [panel setFrameOrigin:NSMakePoint(NSMinX(screen) + 40, NSMinY(screen) + 60)];
    simulateMove(widget, panel);
    [widget flushPendingPosition];
    [widget updateHeightTo:200 animated:NO];
    check(NSMaxY(panel.frame) == NSMinY(screen) + 560 && prefs.saved.y == NSMinY(screen) + 560, "later drag ignored");
    /* A position above the screen is not kept. */
    [panel setFrameOrigin:NSMakePoint(NSMinX(screen) + 40, NSMaxY(screen) - 100)];
    simulateMove(widget, panel);
    [widget handleScreenParametersChanged:nil];
    check(NSMaxY(panel.frame) <= NSMaxY(screen) && prefs.saved.y == NSMaxY(panel.frame), "off-screen anchor kept");
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        /* The result must not depend on this Mac's accessibility settings. */
        MPDashboardView.reduceTransparency = ^{ return NO; };
        MPDashboardView.reduceMotion = ^{ return NO; };
        FixtureSettings *prefs = [FixtureSettings new];
        OffscreenWidget *widget = [[OffscreenWidget alloc] initWithSettings:prefs onToggleDesktopWidget:^{} onQuit:^{}];
        __block NSUInteger created = 0, ai = 0, vps = 0, scanner = 0, sections = 0;
        widget.onDashboardCreated = ^(MPDashboardView *dashboard) {
            ++created;
            dashboard.onRefreshAIQuota = ^{ ++ai; };
            dashboard.onRefreshVpsQuota = ^{ ++vps; };
            dashboard.onOpenDiskScanner = ^(NSString *path) { if ([path isEqual:@"/"]) ++scanner; };
            dashboard.onExpandedSectionChange = ^(MPExpandSection section) {
                if (section == MPExpandSectionSettings) ++sections;
            };
            hydrate(dashboard);
        };
        [widget showIfEnabled];
        check(!widget.dashboardView && ![widget valueForKey:@"panel"] && !created, "initially hidden created a panel");

        NSPanel *first = nil;
        __weak MPDashboardView *oldView;
        __weak NSVisualEffectView *oldBlur;
        @autoreleasepool {
            prefs.widgetVisible = YES;
            first = [widget valueForKey:@"panel"];
            check(first && created == 1 && !widget.isActuallyVisible, "offscreen creation");
            oldView = widget.dashboardView;
            oldBlur = [widget.dashboardView valueForKey:@"effect"];
            check(oldBlur != nil, "expected blur in dashboard");
            invoke(widget.dashboardView);
            NSUInteger count = widget.occlusionChanges;
            occlusion(first);
            check(widget.occlusionChanges == count + 1, "initial occlusion observation");
            NSUInteger writes = prefs.writes;
            for (NSUInteger i = 0; i < 100; ++i) simulateMove(widget, first);
            spin(0.12);
            simulateMove(widget, first);
            spin(0.18);
            check(prefs.writes == writes, "drag timer fired too early");
            spin(0.15);
            check(prefs.writes == writes + 1, "drag writes not coalesced");
            simulateMove(widget, first);
            prefs.widgetVisible = NO;
            check(prefs.writes == writes + 2 && prefs.saved.y == NSMaxY(first.frame), "hide did not flush position");
            spin(0.05);
            prefs.widgetVisible = YES;
            spin(5.15);
            check(widget.dashboardView == oldView && created == 1 && !widget.isActuallyVisible,
                  "occluded widget discarded or hide not cancelled");
            simulateMove(widget, first);
            [widget flushPendingPosition];
            check(prefs.writes == writes + 3, "exit flush missing");
            prefs.widgetVisible = NO;
            spin(4.65);
            check(widget.dashboardView == oldView && oldView != nil, "discarded before 5 seconds");
            spin(0.55);
        }
        spin(0.06);
        check(!widget.dashboardView && ![widget valueForKey:@"panel"], "hidden panel retained");
        check(!oldView && !oldBlur, "dashboard or visual effect view leaked");
        NSUInteger changes = widget.occlusionChanges;
        occlusion(first);
        check(widget.occlusionChanges == changes, "old observation still attached");
        prefs.widgetVisible = YES;
        NSPanel *second = [widget valueForKey:@"panel"];
        check(second && first != second && created == 2, "missing panel recreation");
        invoke(widget.dashboardView);
        check(ai == 2 && vps == 2 && scanner == 2 && sections == 2, "callbacks stale or duplicated");
        changes = widget.occlusionChanges;
        occlusion(first);
        occlusion(second);
        check(widget.occlusionChanges == changes + 1, "old or duplicate occlusion observation");

        MPDashboardView *popover = [[MPDashboardView alloc] initWithHostMode:MPDashboardHostModeMenuBarPopover settings:prefs];
        hydrate(popover);
        verifyProcesses(popover);
        verifyNetVolumes(popover);
        verifyHealth(popover);
        hydrate(popover);
        verifyTheme(popover, prefs);
        verifyRowBorders(popover, prefs);
        MPDashboardView.reduceTransparency = ^{ return NO; };
        MPDashboardView.reduceMotion = ^{ return NO; };
        hydrate(popover);
        verifyDashboard(popover);
        verifySettings(popover, prefs);
        check(((NSSwitch *)[popover valueForKey:@"alertSwitch"]).state == NSControlStateValueOn, "alert switch");
        puts("PASS process selection follows its family, invalid policy wording, per-core scale, rounded SMB share");
        puts("PASS Tailscale and API wording, SSH source, notification permission states, login switch refresh");
        puts("PASS cluster line, +N summary with full tooltip, Preboot notice and its action");
        puts("PASS high contrast WCAG AA labels, solid background, reduce transparency / motion and restore");
        puts("PASS process families, read-only [系统] rows, identity-checked actions, SMB rows and paging hint");
        prefs.compact = YES;
        [widget.dashboardView applySettingsAnimated:NO];
        NSView *strip = [widget.dashboardView valueForKey:@"cAIStrip"];
        check(!strip.hidden && strip.frame.size.height == 50, "compact four-pool geometry");
        for (NSString *s in @[@"Claude 剩 70%", @"Codex 剩 93%", @"AGY Gemini 剩 89%", @"AGY 3P 剩 100% 旧"])
            verifyLabel(strip.layer,s);
        prefs.aiQuotaPoolMask = 0x03; /* Claude + Codex -> compact 1-row strip (30pt) */
        [widget.dashboardView applySettingsAnimated:NO];
        check(!strip.hidden && strip.frame.size.height == 30, "compact two-pool shrinks to single row");
        prefs.aiQuotaPoolMask = 0x00;
        [widget.dashboardView applySettingsAnimated:NO];
        check(strip.hidden, "compact zero-pool hides strip");
        prefs.aiQuotaPoolMask = MP_AI_POOL_MASK_ALL;
        [widget.dashboardView applySettingsAnimated:NO];
        check(!strip.hidden && strip.frame.size.height == 50, "compact four-pool restored");
        static const mp_engine_t missing = {0};
        [widget.dashboardView updateWithEngine:&missing animated:NO];
        NSView *card = [widget.dashboardView valueForKey:@"hardwareCard"];
        check(!card.hidden && NSMaxY(card.frame) < NSMinY(strip.frame), "compact hardware layout");
        for (NSString *s in @[@"GPU —", @"单进程最高 —", @"NVMe 读 —", @"NVMe 写 —"])
            verifyLabel(card.layer,s);
        puts("PASS E1/E2 full + compact + popover GPU, NVMe, footprint, 4 quota pools, stale/unknown and scroll clamp");
        puts("PASS D8 lazy panel 0 at startup, 5s hidden release incl. blur, occluded retained, observer rebound, callbacks=4/4 twice");
        puts("PASS D8 drag 101 events -> 1 write at 250ms, hide and exit flush, scrolling widget/popover, backing scale");

        // Verify VPS row quota pill clamping: very cramped row hides pill cleanly; normal row keeps pill clear of value.
        mp_vps_quota_t vpsClamp = {0};
        vpsClamp.node_count = 2;
        vpsClamp.nodes[0].valid = true; vpsClamp.nodes[0].ok = true;
        strlcpy(vpsClamp.nodes[0].label, "Super-Long-Residential-AI-Proxy-US-West-Node-01", sizeof(vpsClamp.nodes[0].label));
        vpsClamp.nodes[0].monthly_quota_gb = 2500.0;
        vpsClamp.nodes[0].remaining_gb = 1234.5;
        vpsClamp.nodes[0].pct_used = 50.6f;
        vpsClamp.nodes[1].valid = true; vpsClamp.nodes[1].ok = true;
        strlcpy(vpsClamp.nodes[1].label, "美西专线", sizeof(vpsClamp.nodes[1].label));
        vpsClamp.nodes[1].monthly_quota_gb = 500.0;
        vpsClamp.nodes[1].remaining_gb = 420.0;
        vpsClamp.nodes[1].pct_used = 16.0f;
        [popover updateVpsQuota:&vpsClamp animated:NO];
        NSView *vpsCard = [popover valueForKey:@"vpsCard"];
        NSMutableArray<NSView *> *vpsRowViews = [NSMutableArray array];
        for (NSView *sv in vpsCard.subviews) {
            if (sv.frame.size.height == 44) [vpsRowViews addObject:sv];
        }
        check(vpsRowViews.count >= 2, "expected two VPS row views");
        // Row 0 (very long name + wide value): pill must be hidden so it never overlaps value label.
        CALayer *row0Pill = nil;
        for (CALayer *l in vpsRowViews[0].layer.sublayers) {
            if ([l isKindOfClass:CATextLayer.class] && [((CATextLayer *)l).string isEqual:@"2.5TB"]) row0Pill = l;
        }
        check(row0Pill && row0Pill.hidden, "long VPS node name must hide cramped quota pill");
        // Row 1 (short name): pill should be visible and strictly left of value label.
        CALayer *row1Pill = nil, *row1Val = nil;
        for (CALayer *l in vpsRowViews[1].layer.sublayers) {
            if (![l isKindOfClass:CATextLayer.class]) continue;
            NSString *s = ((CATextLayer *)l).string;
            if ([s isEqual:@"500GB"]) row1Pill = l;
            if ([s hasPrefix:@"剩 "]) row1Val = l;
        }
        check(row1Pill && !row1Pill.hidden && row1Val && NSMaxX(row1Pill.frame) < NSMinX(row1Val.frame),
              "normal VPS pill visible and clear of value");

        verifyHover(widget.dashboardView);
        verifyAnchor(widget, prefs);
        puts("PASS drawers near the screen edge keep the saved position and return to it");

        // Verify resizeGuardDepth resets to 0 after nested resize/ensureOnScreen + reduceMotion gate.
        MPDashboardView.reduceMotion = ^{ return YES; };
        [widget updateHeightTo:420 animated:YES];
        check([[widget valueForKey:@"resizeGuardDepth"] integerValue] == 0, "resizeGuardDepth returned to 0");
        puts("PASS W4-3 VPS pill clamp/hide, resizeGuardDepth counter & reduceMotion gate");
    }
    return 0;
}
