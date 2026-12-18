/* Alert state machine with an injected clock, policy parsing and the guard that
 * keeps bundle-less processes away from UNUserNotificationCenter. Posts nothing. */
#import <Foundation/Foundation.h>
#import "MPAlertManager.h"
#import "MPNetVolumes.m"   /* the colour thresholds come from the same limits */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "FAIL alerts line %d: %s\n", __LINE__, #expr); exit(1); } } while (0)
#define SEC 1000000000ull
#define GB 1000000000ll
#define GIB (1ull << 30)

static mp_alert_state_t state;
static mp_alert_limits_t limits;
static mp_alert_input_t in;
static uint64_t now;
static mp_alert_event_t ev[8];

static void fresh(void) {
    memset(&state, 0, sizeof(state));
    limits = MPAlertDefaultLimits;
    in = (mp_alert_input_t){ .disk_available_bytes = 100 * GB, .cpu_total_pct = 5, .uptime_sec = 3600,
                             .swap_crit_bytes = 8 * GIB, .pressure = MP_PRESSURE_NORMAL };
    now = 1;
}
static uint32_t step(uint64_t seconds) {
    now += seconds * SEC;
    return mp_alert_evaluate(&state, &limits, &in, now, ev, 8);
}
/* Ticks every two seconds like the app does and counts notifications. */
static uint32_t hold(uint64_t seconds) {
    uint32_t n = 0;
    for (uint64_t t = 0; t < seconds; t += 2) n += step(2);
    return n;
}
static uint32_t disk(double gb, uint64_t seconds) {
    in.disk_available_bytes = (int64_t)(gb * GB);
    return step(seconds);
}

static void test_disk(void) {
    fresh();
    REQUIRE(disk(15, 2) == 0);                          /* exclusive */
    REQUIRE(disk(14.9, 2) == 1 && ev[0].kind == MP_ALERT_DISK && ev[0].level == MP_HEALTH_CAUTION);
    REQUIRE(hold(7200) == 0);                           /* one episode, one notice */
    REQUIRE(disk(17.9, 2) == 0 && disk(14, 2) == 0);    /* not reset below 18 */
    REQUIRE(disk(9.9, 2) == 1 && ev[0].level == MP_HEALTH_CRITICAL);
    REQUIRE(disk(12.9, 2) == 0 && disk(9, 2000) == 0);  /* still critical below 13 */
    REQUIRE(disk(13, 2) == 0 && state.disk.level == 1);
    REQUIRE(disk(9, 2) == 1 && ev[0].level == MP_HEALTH_CRITICAL);   /* reset at 13, cooldown over */
    REQUIRE(disk(18, 2) == 0 && state.disk.level == 0);
    REQUIRE(disk(14, 2) == 0);                          /* new episode inside 30 min */
    REQUIRE(disk(18, 2) == 0 && disk(14, 2) == 0);
    REQUIRE(disk(14, 1800) == 1);                       /* still low afterwards: told late, not lost */
    REQUIRE(disk(20, 2) == 0 && disk(5, 1) == 1 && ev[0].level == MP_HEALTH_CRITICAL);  /* its own cooldown */
    REQUIRE(disk(20, 2) == 0 && disk(14, 2) == 0);      /* critical also silences the milder notice */
    fresh();
    in.disk_available_bytes = -1;
    REQUIRE(step(2) == 0 && state.disk.level == 0);
    fresh();
    limits.disk_warn_gb = 0;                            /* 0 switches the rule off */
    REQUIRE(disk(0, 2) == 0);
    puts("PASS disk <15 warn / >=18 reset, <10 critical / >=13 reset, 30 min cooldown");
}

static void share(uint32_t i, const char *path, float pct) {
    mp_net_volume_t *v = &in.net[i];
    memset(v, 0, sizeof(*v));
    strlcpy(v->path, path, sizeof(v->path));
    strlcpy(v->name, strrchr(path, '/') + 1, sizeof(v->name));
    v->total_bytes = 100 * GB;
    v->available_bytes = (int64_t)((100 - pct) * (float)GB);
    v->used_pct = pct;
    if (in.net_count <= i) in.net_count = i + 1;
}

static void test_nas(void) {
    fresh();
    share(0, "/Volumes/a", 84.9f);
    REQUIRE(step(20) == 0);
    share(0, "/Volumes/a", 85);
    REQUIRE(step(20) == 1 && ev[0].kind == MP_ALERT_NAS && ev[0].level == MP_HEALTH_CAUTION && ev[0].net_index == 0);
    share(1, "/Volumes/b", 92);
    REQUIRE(step(20) == 1 && ev[0].level == MP_HEALTH_CRITICAL && ev[0].net_index == 1);
    share(0, "/Volumes/a", 80.5f);
    REQUIRE(step(2000) == 0);
    share(0, "/Volumes/a", 86);
    REQUIRE(step(20) == 0);                             /* never reached 80 */
    share(0, "/Volumes/a", 80);
    REQUIRE(step(20) == 0);
    share(0, "/Volumes/a", 86);
    REQUIRE(step(20) == 1);
    share(0, "/Volumes/b", 93);                         /* order of mounts is not identity */
    share(1, "/Volumes/a", 86);
    REQUIRE(step(20) == 0);
    in.net_count = 0;
    REQUIRE(step(20) == 0);
    share(0, "/Volumes/a", 86);                         /* remounted */
    REQUIRE(step(20) == 0);
    in.net[0].total_bytes = 0;
    in.net[0].used_pct = 99;
    REQUIRE(step(5000) == 0);                           /* no capacity record, no verdict */
    for (int i = 0; i < 40; ++i) {
        char path[32];
        snprintf(path, sizeof(path), "/Volumes/s%d", i);
        share(0, path, 90);
        REQUIRE(step(1) == 1);
    }
    puts("PASS NAS >=85 warn / <=80 reset, >=92 critical, per share, survives remount and reorder");
}

static void test_sustained(void) {
    fresh();
    in.swap_thrashing = true;
    REQUIRE(hold(32) == 0);
    REQUIRE(step(2) == 1 && ev[0].kind == MP_ALERT_PAGING && ev[0].level == MP_HEALTH_CAUTION);
    in.pressure = MP_PRESSURE_WARNING;
    REQUIRE(step(2) == 1 && ev[0].level == MP_HEALTH_CRITICAL);
    REQUIRE(hold(3600) == 0);
    fresh();
    in.swap_thrashing = true;
    REQUIRE(hold(20) == 0);
    in.swap_thrashing = false;
    REQUIRE(hold(12) == 0 && !state.paging_span.since_ns);
    in.swap_thrashing = true;
    REQUIRE(hold(30) == 0);                             /* bursts do not add up */
    fresh();
    in.swap_thrashing = true;
    REQUIRE(hold(20) == 0);
    in.swap_thrashing = false;
    REQUIRE(hold(4) == 0);
    in.swap_thrashing = true;
    REQUIRE(hold(10) == 1);                             /* a short lull does not restart it */

    fresh();
    in.cpu_total_pct = 90;
    REQUIRE(hold(62) == 0);
    REQUIRE(step(2) == 1 && ev[0].kind == MP_ALERT_CPU);
    in.cpu_total_pct = 85;
    REQUIRE(hold(60) == 0 && state.cpu.level == 1);
    in.cpu_total_pct = 100;
    REQUIRE(hold(4000) == 0);                           /* same episode */
    in.cpu_total_pct = 79;
    REQUIRE(step(2) == 0 && state.cpu.level == 0);
    fresh();
    in.cpu_total_pct = 95;
    REQUIRE(hold(40) == 0 && step(3600) == 0 && hold(60) == 0);   /* unsampled time is not evidence */
    REQUIRE(hold(6) == 1);
    puts("PASS sustained paging >30 s, CPU >=90% >60 s with an 80% leave threshold, sampling gaps");
}

static void test_uptime(void) {
    fresh();
    in.uptime_sec = 14 * 86400 - 1;
    in.swap_used_bytes = 9 * GIB;
    REQUIRE(step(2) == 0);
    in.uptime_sec = 14 * 86400;
    in.swap_used_bytes = 8 * GIB - 1;
    REQUIRE(step(2) == 0);                              /* age alone is fine */
    in.swap_used_bytes = 8 * GIB;
    REQUIRE(step(2) == 1 && ev[0].kind == MP_ALERT_UPTIME);
    in.swap_used_bytes = 0;
    REQUIRE(hold(1700) == 0);
    in.swap_used_bytes = 9 * GIB;
    REQUIRE(hold(7200) == 0);                           /* flapping is one episode */
    fresh();
    in.uptime_sec = 20 * 86400;
    in.window_server_bytes = 3 * GIB / 2 - 1;
    REQUIRE(step(2) == 0);
    in.window_server_bytes++;
    REQUIRE(step(2) == 1);
    fresh();
    in.uptime_sec = 20 * 86400;
    in.pressure = MP_PRESSURE_WARNING;
    REQUIRE(hold(300) == 0);
    REQUIRE(hold(6) == 1 && ev[0].kind == MP_ALERT_UPTIME);
    puts("PASS uptime >=14 days only together with swap, lasting pressure or WindowServer >=1.5 GiB");
}

static BOOL is_default(mp_alert_limits_t l) {
    return l.disk_warn_gb == 15 && l.disk_crit_gb == 10 && l.nas_warn_pct == 85 && l.nas_crit_pct == 92 && l.uptime_warn_days == 14;
}

static void test_policy(void) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    REQUIRE(is_default(MPAlertLoadLimits(path)));
    mp_alert_limits_t (^load)(NSString *) = ^(NSString *json) {
        REQUIRE([json writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        return MPAlertLoadLimits(path);
    };
    mp_alert_limits_t l = load(@"{\"alerts\":{\"disk_warn_gb\":40,\"disk_crit_gb\":20.5,\"nas_crit_pct\":95,\"uptime_warn_days\":7}}");
    REQUIRE(l.disk_warn_gb == 40 && l.disk_crit_gb == 20.5 && l.nas_warn_pct == 85 && l.nas_crit_pct == 95 && l.uptime_warn_days == 7);
    REQUIRE(load(@"{\"alerts\":{\"nas_min_free_pct\":10}}").nas_warn_pct == 90);
    REQUIRE(load(@"{\"alerts\":{\"nas_min_free_pct\":10,\"nas_warn_pct\":70}}").nas_warn_pct == 70);
    /* nas_min_free_pct() of scan_safety.py: 0 < v < 1 is a fraction, then clamped to 10...100. */
    const double free_pct[][2] = { {0.15, 15}, {15, 15}, {5, 10}, {0, 10}, {0.05, 10}, {0.5, 50}, {1, 10}, {10, 10}, {10.5, 10.5}, {100, 100} };
    for (size_t i = 0; i < sizeof(free_pct) / sizeof(*free_pct); ++i) {
        l = load([NSString stringWithFormat:@"{\"alerts\":{\"nas_min_free_pct\":%g}}", free_pct[i][0]]);
        REQUIRE(fabs(l.nas_warn_pct - (100 - free_pct[i][1])) < 1e-9 && l.nas_crit_pct == 92);
    }
    l = load(@"{\"alerts\":{\"nas_min_free_pct\":0.15}}");
    mp_net_volume_t shares[3] = { {.total_bytes = 100, .used_pct = 84.9f}, {.total_bytes = 100, .used_pct = 85.5f}, {.total_bytes = 100, .used_pct = 93} };
    mp_net_apply_thresholds(shares, 3, (float)l.nas_warn_pct, (float)l.nas_crit_pct);
    REQUIRE(shares[0].status == MP_HEALTH_GOOD && shares[1].status == MP_HEALTH_CAUTION && shares[2].status == MP_HEALTH_CRITICAL);
    fresh();
    limits = l;
    share(0, "/Volumes/a", 86);
    REQUIRE(step(2) == 1 && ev[0].kind == MP_ALERT_NAS && ev[0].level == MP_HEALTH_CAUTION);
    for (NSString *bad in @[@"", @"[]", @"{", @"{}", @"{\"alerts\":[]}", @"{\"alerts\":{\"disk_warn_gb\":true}}",
                            @"{\"alerts\":{\"disk_warn_gb\":\"40\"}}", @"{\"alerts\":{\"disk_warn_gb\":-1}}",
                            @"{\"alerts\":{\"disk_warn_gb\":40,\"nas_warn_pct\":101}}", @"{\"alerts\":{\"disk_warn_gb\":40,\"typo\":1}}",
                            @"{\"alerts\":{\"uptime_warn_days\":0}}", @"{\"alerts\":{\"disk_warn_gb\":null}}"])
        REQUIRE(is_default(load(bad)));
    REQUIRE(load(@"{\"alerts\":{\"disk_warn_gb\":40}}").disk_warn_gb == 40 && chmod(path.fileSystemRepresentation, 0622) == 0);
    REQUIRE(is_default(MPAlertLoadLimits(path)));       /* others could have written it */
    REQUIRE([NSFileManager.defaultManager removeItemAtPath:path error:NULL]);
    /* Swapped limits keep the order of severity. */
    fresh();
    limits.disk_warn_gb = 10;
    limits.disk_crit_gb = 50;
    REQUIRE(disk(30, 2) == 0 && disk(9, 2) == 1 && ev[0].level == MP_HEALTH_CRITICAL);
    puts("PASS nas_min_free_pct fractions and the 10 % floor match scan_safety.py, for alerts and colours");
    puts("PASS alert limits from safety_policy.json, invalid values fall back as a whole");
}

static void test_manager(void) {
    REQUIRE(![MPAlertManager systemDeliveryAvailable]);
    MPAlertManager *m = [MPAlertManager new];
    REQUIRE(is_default(m.limits) && !m.enabled);
    fresh();
    in.disk_available_bytes = 4 * GB;
    in.cpu_total_pct = 97;
    in.uptime_sec = 15 * 86400 + 7200;
    in.window_server_bytes = 2 * GIB;
    strlcpy(in.top_process, "[系统] mds_stores 310%", sizeof(in.top_process));
    share(0, "/Volumes/素材 %@%n", 96);
    /* No bundle: the production route must be a no-op, never an exception. */
    m.enabled = YES;
    [m evaluateInput:&in atTime:SEC];
    [m requestAuthorization];
    REQUIRE(m.authorization == MPAlertAuthorizationUnavailable);

    NSMutableArray<NSArray *> *posts = [NSMutableArray array];
    MPAlertManager *t = [MPAlertManager new];
    t.deliver = ^(NSString *title, NSString *body, NSString *ident, BOOL critical) { [posts addObject:@[title, body, ident, @(critical)]]; };
    [t evaluateInput:&in atTime:SEC];
    REQUIRE(posts.count == 0);                          /* disabled */
    t.enabled = YES;
    for (uint64_t s = 1; s < 70; s += 2) [t evaluateInput:&in atTime:s * SEC];
    REQUIRE(posts.count == 4);
    REQUIRE([posts[0][0] isEqual:@"主盘空间即将用尽"] && [posts[0][1] containsString:@"4.0 GB"] && [posts[0][1] containsString:@"10 GB"] && [posts[0][3] boolValue]);
    REQUIRE([posts[1][1] containsString:@"「素材 %@%n」已用 96%"] && [posts[1][3] boolValue]);
    REQUIRE([posts[2][0] isEqual:@"建议择时重启"] && [posts[2][1] containsString:@"15天2小时"] && [posts[2][1] containsString:@"WindowServer 占用 2.0 GB"]);
    REQUIRE([posts[3][0] isEqual:@"CPU 持续高负载"] && [posts[3][1] containsString:@"[系统] mds_stores 310%"]);
    REQUIRE([[NSSet setWithArray:[posts valueForKey:@"description"]] count] == 4);
    t.enabled = NO;
    t.enabled = YES;                                    /* switching on again starts clean */
    [t evaluateInput:&in atTime:80 * SEC];
    REQUIRE(posts.count == 7);
    in.swap_thrashing = true;
    in.swapin_pages_per_sec = 512;
    for (uint64_t s = 82; s < 120; s += 2) [t evaluateInput:&in atTime:s * SEC];
    REQUIRE([posts.lastObject[0] isEqual:@"内存持续换页"] && [posts.lastObject[1] containsString:@"512 页/秒"]);

    mp_engine_t *e = calloc(1, sizeof(*e));
    REQUIRE(e);
    REQUIRE(MPAlertInputFromEngine(e).disk_available_bytes == -1);
    e->volume_count = 1;
    e->volumes[0] = (mp_volume_t){ .is_system_root = true, .total_bytes = 500 * GB, .available_bytes = 12 * GB };
    e->mem = (mp_memory_t){ .total_bytes = 16 * GIB, .swap_used_bytes = GIB, .swap_thrashing = true, .pressure = MP_PRESSURE_WARNING };
    mp_alert_input_t i = MPAlertInputFromEngine(e);
    REQUIRE(i.disk_available_bytes == 12 * GB && i.swap_crit_bytes == 16 * GIB * 35 / 100 && i.swap_thrashing && i.pressure == MP_PRESSURE_WARNING);
    free(e);
    puts("PASS no-bundle guard, disabled state, message text incl. [系统] process");
}

/* In-memory stand-in for NSUserDefaults so cfprefsd never writes ~/Library/Preferences plists. */
@interface MPMemoryDigestStore : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *values;
- (double)doubleForKey:(NSString *)key;
- (void)setDouble:(double)value forKey:(NSString *)key;
@end
@implementation MPMemoryDigestStore
- (instancetype)init {
    if ((self = [super init])) _values = [NSMutableDictionary dictionary];
    return self;
}
- (double)doubleForKey:(NSString *)key { return _values[key].doubleValue; }
- (void)setDouble:(double)value forKey:(NSString *)key { _values[key] = @(value); }
@end

static void test_digest(void) {
    const double D = 86400, T = 1.8e9;
    REQUIRE(mp_digest_due(T, 0, 0) && mp_digest_due(T, T - 7 * D, 0) && !mp_digest_due(T, T - 7 * D + 1, 0));
    REQUIRE(!mp_digest_due(T, 0, T - 6 * 3600 + 1) && mp_digest_due(T, 0, T - 6 * 3600));
    REQUIRE(!mp_digest_due(T, T + 3600, 0) && mp_digest_due(T, T + 400 * D, T + 400 * D));   /* clock set back */

    NSDictionary *good = @{ @"ok": @YES, @"digest": @{ @"title": @"每周磁盘体检", @"body": @"渲染中间层 2 项。仅供查看" } };
    REQUIRE([MPDigestContent(good)[@"title"] isEqual:@"每周磁盘体检"]);
    for (id bad in @[@[], @"x", @{}, @{ @"ok": @NO, @"digest": good[@"digest"] }, @{ @"ok": @YES, @"digest": @[] },
                     @{ @"ok": @YES, @"digest": @{ @"title": @7, @"body": @"b" } }, @{ @"ok": @YES, @"digest": @{ @"title": @"t", @"body": @"" } }])
        REQUIRE(!MPDigestContent(bad));
    NSString *longBody = [@"" stringByPaddingToLength:2000 withString:@"长文🎬" startingAtIndex:0];
    REQUIRE(MPDigestContent(@{ @"ok": @YES, @"digest": @{ @"title": @"t", @"body": longBody } })[@"body"].length <= 601);

    /* Pure in-memory store. Never touches cfprefsd or ~/Library/Preferences. */
    MPMemoryDigestStore *memStore = [MPMemoryDigestStore new];
    NSUserDefaults *store = (NSUserDefaults *)memStore;
    MPAlertManager *m = [MPAlertManager new];
    NSMutableArray *posts = [NSMutableArray array];
    m.deliver = ^(NSString *title, NSString *body, NSString *ident, BOOL critical) { [posts addObject:@[title, body, ident, @(critical)]]; };
    __block int asked = 0;
    __block double idle = 900;
    __block id answer = good;
    __block void (^pending)(id) = nil;
    __block BOOL hold = NO;
    m.enabled = YES;
    [m considerDigestAt:T cpu:1];                       /* no hooks, as in every test binary */
    m.collectDigest = ^(void (^reply)(id)) { ++asked; if (hold) pending = reply; else reply(answer); };
    m.idleSeconds = ^double { return idle; };
    [m considerDigestAt:T cpu:1];
    REQUIRE(asked == 0);
    m.digestStore = store;
    m.enabled = NO;
    [m considerDigestAt:T cpu:1];
    m.enabled = YES;
    idle = 299;
    [m considerDigestAt:T cpu:1];
    idle = 300;
    [m considerDigestAt:T cpu:30];
    [m considerDigestAt:T cpu:NAN];
    REQUIRE(asked == 0);                                /* disabled, in use, busy, unknown load */

    answer = nil;
    [m considerDigestAt:T cpu:1];
    REQUIRE(asked == 1 && posts.count == 0);
    [m considerDigestAt:T + 3600 cpu:1];
    REQUIRE(asked == 1);                                /* a failure waits six hours */
    answer = good;
    hold = YES;
    [m considerDigestAt:T + 7 * 3600 cpu:1];
    [m considerDigestAt:T + 20 * 3600 cpu:1];
    REQUIRE(asked == 2 && pending);                     /* never two at once */
    pending(answer);
    pending(answer);
    hold = NO;
    REQUIRE(posts.count == 1 && [posts[0][2] isEqual:@"weekly"] && ![posts[0][3] boolValue]);
    for (int day = 1; day < 7; ++day) [m considerDigestAt:T + 7 * 3600 + day * D cpu:1];
    REQUIRE(asked == 2 && posts.count == 1);

    MPAlertManager *restarted = [MPAlertManager new];   /* The week survives a relaunch. */
    restarted.enabled = YES;
    restarted.deliver = m.deliver;
    restarted.collectDigest = m.collectDigest;
    restarted.idleSeconds = m.idleSeconds;
    restarted.digestStore = store;
    [restarted considerDigestAt:T + 7 * D cpu:1];
    REQUIRE(posts.count == 1);
    [restarted considerDigestAt:T + 7 * D + 7 * 3600 cpu:1];
    REQUIRE(posts.count == 2);

    /* Where nothing can be shown (here: no app bundle) nothing is collected either. */
    MPMemoryDigestStore *undeliveredStore = [MPMemoryDigestStore new];
    MPAlertManager *noDeliver = [MPAlertManager new];
    noDeliver.enabled = YES;
    noDeliver.deliver = nil; /* production path; systemDeliveryAvailable is NO in test binary */
    noDeliver.digestStore = (NSUserDefaults *)undeliveredStore;
    noDeliver.idleSeconds = ^double { return 900; };
    __block int undelivAsked = 0;
    noDeliver.collectDigest = ^(void (^reply)(id)) { ++undelivAsked; reply(good); };
    [noDeliver considerDigestAt:T cpu:1];
    REQUIRE(undelivAsked == 0 && [undeliveredStore doubleForKey:@"MPWeeklyDigestSentAt"] == 0);

    /* Every state but Authorized skips the collector and never prompts. A skip is not a try. */
    MPMemoryDigestStore *gatedStore = [MPMemoryDigestStore new];
    MPAlertManager *gated = [MPAlertManager new];
    __block MPAlertAuthorization permission = MPAlertAuthorizationNotDetermined;
    __block int prompts = 0, runs = 0, shown = 0;
    __block void (^finish)(id) = nil;
    gated.enabled = YES;
    gated.digestStore = (NSUserDefaults *)gatedStore;
    gated.idleSeconds = ^double { return 900; };
    gated.deliver = ^(NSString *title, NSString *body, NSString *ident, BOOL critical) {
        (void)title; (void)body; (void)ident; (void)critical;
        ++shown;
    };
    gated.readPermission = ^(void (^reply)(MPAlertAuthorization)) { reply(permission); };
    gated.askPermission = ^(void (^reply)(BOOL)) { ++prompts; reply(NO); };
    gated.collectDigest = ^(void (^reply)(id)) { ++runs; finish = reply; };
    for (NSNumber *s in @[@(MPAlertAuthorizationNotDetermined), @(MPAlertAuthorizationDenied), @(MPAlertAuthorizationUnavailable)]) {
        permission = s.integerValue;
        [gated considerDigestAt:T cpu:1];
        REQUIRE(runs == 0 && prompts == 0 && gated.authorization == permission);
    }
    permission = MPAlertAuthorizationAuthorized;
    [gated considerDigestAt:T + 60 cpu:1];
    REQUIRE(runs == 1 && finish);                       /* a minute later, not six hours */
    permission = MPAlertAuthorizationDenied;            /* withdrawn while the digest was being collected */
    finish(good);
    REQUIRE(shown == 0 && [gatedStore doubleForKey:@"MPWeeklyDigestSentAt"] == 0);
    permission = MPAlertAuthorizationAuthorized;
    [gated considerDigestAt:T + 7 * 3600 cpu:1];
    finish(good);
    REQUIRE(runs == 2 && shown == 1 && [gatedStore doubleForKey:@"MPWeeklyDigestSentAt"] == T + 7 * 3600);
    puts("PASS weekly digest skipped without permission: no collector, no prompt, no six hour wait afterwards");
    puts("PASS weekly digest once per 7 days, idle >=5 min and CPU <30%, 6 h retry, survives relaunch, no stamp on failed delivery");
}

static void test_retract(void) {
    fresh();
    REQUIRE(disk(14, 2) == 1);
    mp_alert_retract(&state, &ev[0], NULL);
    REQUIRE(disk(14, 2) == 1 && ev[0].level == MP_HEALTH_CAUTION);      /* due again at once, no cooldown */
    REQUIRE(disk(9, 2) == 1 && ev[0].level == MP_HEALTH_CRITICAL);
    mp_alert_event_t critical = ev[0];
    mp_alert_retract(&state, &critical, NULL);
    REQUIRE(state.disk.notified == 1 && state.disk.sent_ns[1] && !state.disk.sent_ns[2]);   /* the warning was received */
    REQUIRE(disk(20, 2) == 0 && disk(14, 2) == 0);      /* and keeps its cooldown */
    REQUIRE(disk(9, 2) == 1);
    mp_alert_retract(&state, &critical, NULL);
    REQUIRE(disk(9, 2) == 0);                           /* a late answer does not undo the newer notice */
    fresh();
    share(0, "/Volumes/a", 90);
    share(1, "/Volumes/b", 90);
    REQUIRE(step(2) == 2);
    mp_alert_event_t b = ev[1];
    mp_alert_retract(&state, &b, "/Volumes/gone");
    REQUIRE(step(2) == 0);
    mp_alert_retract(&state, &b, "/Volumes/b");
    REQUIRE(step(2) == 1 && ev[0].net_index == 1);
    memset(&state, 0, sizeof(state));
    mp_alert_retract(&state, &b, "/Volumes/b");
    REQUIRE(step(2) == 2);
    puts("PASS undelivered alerts give their cooldown back, per share, without touching newer ones");
}

/* A stand-in for the permission calls of UNUserNotificationCenter. */
static MPAlertAuthorization granted;
static int looks, prompted;
static void (^answer)(BOOL);
static NSMutableArray<NSArray *> *shown;
static MPAlertManager *prompting(MPAlertAuthorization start) {
    fresh();
    granted = start;
    looks = prompted = 0;
    answer = nil;
    shown = [NSMutableArray array];
    MPAlertManager *m = [MPAlertManager new];
    m.enabled = YES;
    m.deliver = ^(NSString *title, NSString *body, NSString *ident, BOOL critical) {
        (void)title;
        [shown addObject:@[ident, body, @(critical)]];
    };
    m.readPermission = ^(void (^reply)(MPAlertAuthorization)) { ++looks; reply(granted); };
    m.askPermission = ^(void (^reply)(BOOL)) { ++prompted; answer = reply; };
    return m;
}
static void run(MPAlertManager *m, uint64_t seconds) {
    for (uint64_t t = 0; t < seconds; t += 2) [m evaluateInput:&in atTime:now += 2 * SEC];
}
static void reply(MPAlertAuthorization result) {
    granted = result;
    answer(result == MPAlertAuthorizationAuthorized);
}

static void test_permission(void) {
    /* A quiet machine never prompts. The first alert that is due does, once for everything. */
    MPAlertManager *m = prompting(MPAlertAuthorizationNotDetermined);
    NSMutableArray *states = [NSMutableArray array];
    m.onAuthorizationChange = ^(MPAlertAuthorization s) { [states addObject:@(s)]; };
    run(m, 600);
    REQUIRE(looks == 0 && prompted == 0);
    in.disk_available_bytes = 14 * GB;
    share(0, "/Volumes/a", 90);
    run(m, 2);
    REQUIRE(prompted == 1 && m.authorization == MPAlertAuthorizationRequesting && shown.count == 0);
    in.disk_available_bytes = 9 * GB;                   /* gets worse while the prompt is open */
    run(m, 100);
    [m refreshAuthorization:nil];                       /* the system still says "not determined" */
    [m requestAuthorization];
    REQUIRE(prompted == 1 && m.authorization == MPAlertAuthorizationRequesting);
    reply(MPAlertAuthorizationAuthorized);
    REQUIRE(m.authorization == MPAlertAuthorizationAuthorized && shown.count == 2);
    REQUIRE([shown[0][0] isEqual:@"nas./Volumes/a"] && [shown[1][0] isEqual:@"disk"] && [shown[1][2] boolValue] && [shown[1][1] containsString:@"9.0 GB"]);
    run(m, 3600);
    REQUIRE(shown.count == 2 && prompted == 1);         /* delivered alerts do use their cooldown */
    REQUIRE([[states componentsJoinedByString:@","] isEqual:@"0,1,2"]);

    /* Denied: nothing is used up, the system is asked for its state once a minute, the user never again. */
    m = prompting(MPAlertAuthorizationNotDetermined);
    in.disk_available_bytes = 14 * GB;
    run(m, 2);
    reply(MPAlertAuthorizationDenied);
    REQUIRE(m.authorization == MPAlertAuthorizationDenied && shown.count == 0);
    int before = looks;
    run(m, 600);
    REQUIRE(prompted == 1 && shown.count == 0 && looks - before >= 9 && looks - before <= 11);
    granted = MPAlertAuthorizationAuthorized;           /* switched on in System Settings */
    run(m, 62);
    REQUIRE(shown.count == 1 && [shown[0][0] isEqual:@"disk"] && m.authorization == MPAlertAuthorizationAuthorized);
    run(m, 600);
    REQUIRE(shown.count == 1);
    /* Looking at the state, as the settings drawer does, ends the wait at once. */
    m = prompting(MPAlertAuthorizationDenied);
    in.disk_available_bytes = 14 * GB;
    run(m, 4);
    granted = MPAlertAuthorizationAuthorized;
    [m refreshAuthorization:nil];
    run(m, 2);
    REQUIRE(prompted == 0 && shown.count == 1);

    /* Closed without an answer: asked again after half an hour, not before. */
    m = prompting(MPAlertAuthorizationNotDetermined);
    in.disk_available_bytes = 14 * GB;
    run(m, 2);
    reply(MPAlertAuthorizationNotDetermined);
    run(m, 1780);
    REQUIRE(prompted == 1 && shown.count == 0 && m.authorization == MPAlertAuthorizationNotDetermined);
    run(m, 120);
    REQUIRE(prompted == 2);
    /* Answered much later: old numbers are dropped, the next tick reports the current ones. */
    run(m, 1900);
    in.disk_available_bytes = 12 * GB;
    reply(MPAlertAuthorizationAuthorized);
    REQUIRE(shown.count == 0);
    run(m, 2);
    REQUIRE(shown.count == 1 && [shown[0][1] containsString:@"12.0 GB"]);

    /* Switched off while the prompt is open. */
    m = prompting(MPAlertAuthorizationNotDetermined);
    in.disk_available_bytes = 14 * GB;
    run(m, 2);
    m.enabled = NO;
    reply(MPAlertAuthorizationAuthorized);
    run(m, 10);
    REQUIRE(shown.count == 0 && m.authorization == MPAlertAuthorizationAuthorized);

    /* An explicit request prompts only while there is no answer yet. */
    for (NSNumber *s in @[@(MPAlertAuthorizationNotDetermined), @(MPAlertAuthorizationAuthorized), @(MPAlertAuthorizationDenied), @(MPAlertAuthorizationUnavailable)]) {
        m = prompting(s.integerValue);
        [m requestAuthorization];
        [m requestAuthorization];
        REQUIRE(prompted == (s.integerValue == MPAlertAuthorizationNotDetermined));
        REQUIRE(m.authorization == (prompted ? MPAlertAuthorizationRequesting : s.integerValue));
    }

    /* The real calls answer on a private queue. State and delivery stay on main. */
    m = prompting(MPAlertAuthorizationNotDetermined);
    __block BOOL onMain = YES;
    void (^deliver)(NSString *, NSString *, NSString *, BOOL) = m.deliver;
    m.deliver = ^(NSString *title, NSString *body, NSString *ident, BOOL critical) {
        onMain = onMain && NSThread.isMainThread;
        deliver(title, body, ident, critical);
    };
    m.onAuthorizationChange = ^(MPAlertAuthorization s) { (void)s; onMain = onMain && NSThread.isMainThread; };
    dispatch_queue_t away = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    m.readPermission = ^(void (^done)(MPAlertAuthorization)) { dispatch_async(away, ^{ done(granted); }); };
    m.askPermission = ^(void (^done)(BOOL)) { ++prompted; dispatch_async(away, ^{ granted = MPAlertAuthorizationAuthorized; done(YES); }); };
    in.disk_available_bytes = 14 * GB;
    for (int i = 0; i < 200 && !shown.count; ++i) {
        run(m, 2);
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    REQUIRE(prompted == 1 && shown.count == 1 && onMain);

    /* An unanswered prompt does not keep the manager alive. */
    __weak MPAlertManager *gone = nil;
    @autoreleasepool {
        m = prompting(MPAlertAuthorizationNotDetermined);
        in.disk_available_bytes = 14 * GB;
        run(m, 2);
        gone = m;
        m = nil;
    }
    REQUIRE(prompted == 1 && !gone);
    reply(MPAlertAuthorizationAuthorized);
    answer = nil;
    puts("PASS permission: first due alert asks once, granted delivers it, denied keeps its cooldown, dismissed, late, switched off, off-main replies");
}

int main(void) {
    @autoreleasepool {
        test_digest();
        test_disk();
        test_nas();
        test_sustained();
        test_uptime();
        test_policy();
        test_manager();
        test_retract();
        test_permission();
    }
    return 0;
}
