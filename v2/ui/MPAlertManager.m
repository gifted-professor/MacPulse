#import "MPAlertManager.h"
#import "MPPolicyFile.h"
#import <UserNotifications/UserNotifications.h>
#include <math.h>
#include <string.h>
#include <sys/stat.h>

#define MP_GB 1e9
#define MP_DISK_RESET_GB 3.0
#define MP_NAS_RESET_PCT 5.0
#define MP_SEC 1000000000ull

const mp_alert_limits_t MPAlertDefaultLimits = {
    .disk_warn_gb = 15, .disk_crit_gb = 10, .nas_warn_pct = 85, .nas_crit_pct = 92, .uptime_warn_days = 14,
};

/* ------------------------------------------------------------------------ */
/* Evaluator                                                                 */
/* ------------------------------------------------------------------------ */

/* Returns the level to announce, or zero. Rising within an episode (warning to
 * critical) is announced, falling back is not. A condition that outlives the
 * cooldown of an earlier episode is announced late rather than lost.
 * `level` includes hysteresis: it keeps an episode open after the value came back
 * over its threshold. `present` is what the value says right now, and only that
 * may be announced. "Below 15 GB" is wrong at 17 GB, however long the cooldown was. */
static uint8_t mp_gate(mp_alert_gate_t *g, uint8_t level, uint8_t present, uint64_t now) {
    g->level = level;
    if (g->notified > level) g->notified = level;
    const uint8_t due = MIN(level, present);
    if (due <= g->notified) return 0;
    if (g->sent_ns[due] && now - g->sent_ns[due] < MP_ALERT_COOLDOWN_NS) return 0;
    g->notified = due;
    for (uint8_t i = 1; i <= due; ++i) g->sent_ns[i] = now;
    return due;
}

/* Tracks how long a condition has held. Between its two thresholds (neither
 * on nor off) an episode continues. It ends after `grace` without `on`. */
static bool mp_span(mp_alert_span_t *s, bool on, bool off, uint64_t grace, uint64_t now) {
    if (on) {
        if (!s->since_ns) s->since_ns = now;
        s->last_ns = now;
    } else if (off && s->since_ns && now - s->last_ns >= grace) {
        s->since_ns = 0;
    }
    return s->since_ns != 0;
}

static uint8_t mp_level_low(uint8_t prev, double value, double warn, double crit, double gap) {
    if (value < crit || (prev == 2 && value < crit + gap)) return 2;
    return value < warn || (prev && value < warn + gap) ? 1 : 0;
}

static uint8_t mp_level_high(uint8_t prev, double value, double warn, double crit, double gap) {
    if (value >= crit || (prev == 2 && value > crit - gap)) return 2;
    return value >= warn || (prev && value > warn - gap) ? 1 : 0;
}

static uint8_t mp_level_held(const mp_alert_span_t *s, const mp_alert_gate_t *g, bool on, uint64_t need,
                             uint8_t level, uint64_t now) {
    if (!s->since_ns) return 0;
    return on && now - s->since_ns > need ? level : g->level;
}

static bool mp_pressure_lasts(const mp_alert_state_t *s, const mp_alert_input_t *in, uint64_t now) {
    return in->pressure >= MP_PRESSURE_WARNING && s->pressure_span.since_ns &&
           now - s->pressure_span.since_ns > MP_ALERT_PRESSURE_NS;
}

uint32_t mp_alert_evaluate(mp_alert_state_t *s, const mp_alert_limits_t *l, const mp_alert_input_t *in,
                           uint64_t now, mp_alert_event_t *out, uint32_t cap) {
    uint32_t n = 0;
#define RAISE(g, k, lvl, present, i) do { \
        const mp_alert_gate_t was = (g); \
        const uint8_t due = mp_gate(&(g), (lvl), (present), now); \
        if (due && n < cap) out[n++] = (mp_alert_event_t){ (k), (mp_health_level_t)due, (i), now, was }; \
    } while (0)
    if (s->last_ns && now - s->last_ns > 90 * MP_SEC)
        s->paging_span.since_ns = s->cpu_span.since_ns = s->pressure_span.since_ns = 0;
    s->last_ns = now;

    if (in->disk_available_bytes >= 0) {
        const double gb = (double)in->disk_available_bytes / MP_GB, crit = MIN(l->disk_crit_gb, l->disk_warn_gb);
        RAISE(s->disk, MP_ALERT_DISK, mp_level_low(s->disk.level, gb, l->disk_warn_gb, crit, MP_DISK_RESET_GB),
              mp_level_low(0, gb, l->disk_warn_gb, crit, 0), 0);
    }

    for (uint32_t i = 0; i < in->net_count && i < MP_NET_MAX_VOLUMES; ++i) {
        const mp_net_volume_t *v = &in->net[i];
        if (v->total_bytes <= 0) continue;
        /* The gate survives an unmount, so a flapping share cannot repeat
         * itself. A new share takes the slot that was unused the longest. */
        uint32_t slot = 0;
        for (uint32_t k = 0; k < MP_ALERT_NET_SLOTS; ++k) {
            if (!strcmp(s->net[k].path, v->path)) { slot = k; break; }
            if (s->net[k].seen_ns < s->net[slot].seen_ns) slot = k;
        }
        if (strcmp(s->net[slot].path, v->path)) {
            memset(&s->net[slot], 0, sizeof(s->net[slot]));
            strlcpy(s->net[slot].path, v->path, sizeof(s->net[slot].path));
        }
        s->net[slot].seen_ns = now;
        mp_alert_gate_t *g = &s->net[slot].gate;
        const double crit = MAX(l->nas_crit_pct, l->nas_warn_pct);
        RAISE(*g, MP_ALERT_NAS, mp_level_high(g->level, v->used_pct, l->nas_warn_pct, crit, MP_NAS_RESET_PCT),
              mp_level_high(0, v->used_pct, l->nas_warn_pct, crit, 0), i);
    }

    mp_span(&s->paging_span, in->swap_thrashing, !in->swap_thrashing, 10 * MP_SEC, now);
    uint8_t level = mp_level_held(&s->paging_span, &s->paging, in->swap_thrashing, MP_ALERT_PAGING_NS,
                                  in->pressure >= MP_PRESSURE_WARNING ? 2 : 1, now);
    RAISE(s->paging, MP_ALERT_PAGING, level, in->swap_thrashing ? level : 0, 0);

    /* The 80 % leave threshold belongs to an episode that has begun. Until then the
     * minute must be spent at 90 % without a break. */
    bool busy = in->cpu_total_pct >= 90;
    mp_span(&s->cpu_span, busy, s->cpu.level ? in->cpu_total_pct < 80 : !busy, 0, now);
    level = mp_level_held(&s->cpu_span, &s->cpu, busy, MP_ALERT_CPU_NS, 1, now);
    RAISE(s->cpu, MP_ALERT_CPU, level, busy ? level : 0, 0);

    bool pressed = in->pressure >= MP_PRESSURE_WARNING;
    mp_span(&s->pressure_span, pressed, !pressed, 60 * MP_SEC, now);
    bool strained = in->swap_used_bytes >= in->swap_crit_bytes || in->window_server_bytes >= MP_ALERT_WINDOWSERVER ||
                    mp_pressure_lasts(s, in, now);
    bool worn = (double)in->uptime_sec >= l->uptime_warn_days * 86400.0 && strained;
    /* Only a restart cures this one. Half an hour of calm ends the episode. */
    level = mp_span(&s->uptime_span, worn, !worn, MP_ALERT_COOLDOWN_NS, now) ? 1 : 0;
    RAISE(s->uptime, MP_ALERT_UPTIME, level, worn ? level : 0, 0);
#undef RAISE
    return n;
}

static mp_alert_gate_t *mp_gate_for(mp_alert_state_t *s, mp_alert_kind_t kind, const char *path) {
    switch (kind) {
    case MP_ALERT_DISK:   return &s->disk;
    case MP_ALERT_PAGING: return &s->paging;
    case MP_ALERT_CPU:    return &s->cpu;
    case MP_ALERT_UPTIME: return &s->uptime;
    case MP_ALERT_NAS:
        for (uint32_t k = 0; path && k < MP_ALERT_NET_SLOTS; ++k)
            if (!strcmp(s->net[k].path, path)) return &s->net[k].gate;
    }
    return NULL;
}

void mp_alert_retract(mp_alert_state_t *s, const mp_alert_event_t *e, const char *path) {
    mp_alert_gate_t *g = mp_gate_for(s, e->kind, path);
    if (!g || g->sent_ns[e->level] != e->at_ns) return;   /* superseded, or forgotten with the rest */
    for (uint32_t i = 1; i <= e->level; ++i) g->sent_ns[i] = e->before.sent_ns[i];
    g->notified = MIN(g->notified, e->before.notified);
}

/* ------------------------------------------------------------------------ */
/* Policy                                                                    */
/* ------------------------------------------------------------------------ */
/* Same reading as nas_min_free_pct() in scan_safety.py: below 1 is a fraction, and
 * a policy may lower the share that stays free to 10 percent, not further. */
static double mp_nas_min_free_pct(double value) {
    if (value > 0 && value < 1) value *= 100;
    return MIN(100.0, MAX(10.0, value));
}

mp_alert_limits_t MPAlertLimitsFromPolicy(id alerts) {
    static const struct { const char *key; double low, high; } ranges[] = {
        { "disk_warn_gb", 0, 100000 }, { "disk_crit_gb", 0, 100000 }, { "nas_warn_pct", 0, 100 },
        { "nas_crit_pct", 0, 100 }, { "nas_min_free_pct", 0, 100 }, { "uptime_warn_days", 1, 3650 },
    };
    enum { COUNT = sizeof(ranges) / sizeof(*ranges) };
    if (![alerts isKindOfClass:NSDictionary.class]) return MPAlertDefaultLimits;
    double values[COUNT];
    NSUInteger known = 0;
    for (size_t i = 0; i < COUNT; ++i) {
        id raw = alerts[@(ranges[i].key)];
        values[i] = NAN;
        if (!raw) continue;
        ++known;
        if (![raw isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)raw) == CFBooleanGetTypeID())
            return MPAlertDefaultLimits;
        values[i] = [raw doubleValue];
        if (!(values[i] >= ranges[i].low && values[i] <= ranges[i].high)) return MPAlertDefaultLimits;
    }
    if (known != [alerts count]) return MPAlertDefaultLimits;
    mp_alert_limits_t l = MPAlertDefaultLimits;
    if (!isnan(values[0])) l.disk_warn_gb = values[0];
    if (!isnan(values[1])) l.disk_crit_gb = values[1];
    if (!isnan(values[4])) l.nas_warn_pct = 100 - mp_nas_min_free_pct(values[4]);
    if (!isnan(values[2])) l.nas_warn_pct = values[2];
    if (!isnan(values[3])) l.nas_crit_pct = values[3];
    if (!isnan(values[5])) l.uptime_warn_days = values[5];
    return l;
}

mp_alert_limits_t MPAlertLoadLimits(NSString *path) {
    @autoreleasepool {
        return MPAlertLimitsFromPolicy(MPSafetyPolicyDocument(path, NULL)[@"alerts"]);
    }
}

NSString *MPAlertPolicyPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".config/macpulse/safety_policy.json"];
}

bool mp_digest_due(double now, double last_sent, double last_try) {
    double sent = now - last_sent, tried = now - last_try;
    return (last_sent <= 0 || sent >= MP_DIGEST_PERIOD_SEC || sent < -86400) &&
           (last_try <= 0 || tried >= MP_DIGEST_RETRY_SEC || tried < -86400);
}

NSDictionary<NSString *, NSString *> *MPDigestContent(id reply) {
    id digest = [reply isKindOfClass:NSDictionary.class] && [reply[@"ok"] isEqual:@YES] ? reply[@"digest"] : nil;
    if (![digest isKindOfClass:NSDictionary.class]) return nil;
    NSString *title = digest[@"title"], *body = digest[@"body"];
    if (![title isKindOfClass:NSString.class] || ![body isKindOfClass:NSString.class] || !title.length || !body.length)
        return nil;
    if (body.length > 600)
        body = [[body substringToIndex:[body rangeOfComposedCharacterSequenceAtIndex:600].location] stringByAppendingString:@"…"];
    return @{ @"title": title, @"body": body };
}

mp_alert_input_t MPAlertInputFromEngine(const mp_engine_t *e) {
    const mp_volume_t *root = mp_system_volume(e);
    return (mp_alert_input_t){
        .disk_available_bytes = root && root->total_bytes > 0 ? root->available_bytes : -1,
        .swap_thrashing = e->mem.swap_thrashing,
        .swapin_pages_per_sec = e->mem.swapin_pages_per_sec,
        .cpu_total_pct = e->cpu.total_pct,
        .uptime_sec = e->uptime_sec,
        .swap_used_bytes = e->mem.swap_used_bytes,
        .swap_crit_bytes = mp_swap_crit_bytes(&e->mem),
        .pressure = e->mem.pressure,
    };
}

/* ------------------------------------------------------------------------ */
/* Delivery                                                                  */
/* ------------------------------------------------------------------------ */
static NSString *MPText(const char *s) { return [NSString stringWithUTF8String:s] ?: @""; }

static void MPOnMain(void (^block)(void)) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

/* One alert on its way to the user, with what it takes to withdraw it. */
@interface MPAlertNote : NSObject {
@public
    mp_alert_event_t event;
    char path[256];
}
@property (nonatomic, copy) NSString *title, *body, *identifier;
@property (nonatomic) BOOL critical;
@end
@implementation MPAlertNote
@end

@interface MPAlertManager () <UNUserNotificationCenterDelegate>
@property (nonatomic, readwrite) MPAlertAuthorization authorization;
@end

static NSString *const kDigestSent = @"MPWeeklyDigestSentAt";

@implementation MPAlertManager {
    mp_alert_state_t _state;
    NSTimeInterval _digestTried;
    BOOL _digestRunning;
    NSMutableArray<MPAlertNote *> *_pending;   /* at most one per condition */
    BOOL _looking, _asking;
    uint64_t _nowNs, _retryNs, _askedNs;       /* on the clock of evaluateInput:atTime: */
}

- (instancetype)init {
    if ((self = [super init])) {
        _limits = MPAlertDefaultLimits;
        _authorization = MPAlertAuthorizationUnavailable;
        _pending = [NSMutableArray array];
    }
    return self;
}

- (void)setEnabled:(BOOL)enabled {
    if (_enabled == enabled) return;
    _enabled = enabled;
    memset(&_state, 0, sizeof(_state));
    [_pending removeAllObjects];
    _retryNs = 0;
}

+ (BOOL)systemDeliveryAvailable {
    NSBundle *bundle = [NSBundle mainBundle];
    return [bundle bundleIdentifier].length > 0 && [[[bundle bundleURL] pathExtension] isEqualToString:@"app"];
}

- (void)evaluateInput:(const mp_alert_input_t *)input atTime:(uint64_t)now {
    if (!_enabled || !now) return;
    _nowNs = now;
    mp_alert_event_t events[4 + MP_NET_MAX_VOLUMES];
    uint32_t n = mp_alert_evaluate(&_state, &_limits, input, now, events, sizeof(events) / sizeof(*events));
    for (uint32_t i = 0; i < n; ++i) {
        const char *path = events[i].kind == MP_ALERT_NAS ? input->net[events[i].net_index].path : NULL;
        if (now < _retryNs) mp_alert_retract(&_state, &events[i], path);
        else [self announce:&events[i] input:input];
    }
    [self deliverPending];
}

- (void)considerDigestAt:(NSTimeInterval)now cpu:(float)cpu {
    if (!_enabled || _digestRunning || !_collectDigest || !_digestStore || !_idleSeconds ||
        !mp_digest_due(now, [_digestStore doubleForKey:kDigestSent], _digestTried) ||
        !(cpu < MP_DIGEST_CPU_PCT) || _idleSeconds() < MP_DIGEST_IDLE_SEC) return;
    _digestRunning = YES;
    __weak __typeof__(self) weakSelf = self;
    [self refreshAuthorization:^(MPAlertAuthorization state) {
        MPAlertManager *s = weakSelf;
        if (!s) return;
        if (state != MPAlertAuthorizationAuthorized || !s->_enabled || !s->_collectDigest) {
            s->_digestRunning = NO;             /* Skipped, not tried: due as soon as it can be shown. */
            return;
        }
        s->_digestTried = now;
        s->_collectDigest(^(id result) { [weakSelf finishDigest:result at:now]; });
    }];
}

- (void)finishDigest:(id)result at:(NSTimeInterval)now {
    if (!_digestRunning) return;
    _digestRunning = NO;
    NSDictionary<NSString *, NSString *> *content = MPDigestContent(result);
    if (!content || !_enabled) return;          /* Tried again in a few hours. */
    __weak __typeof__(self) weakSelf = self;
    /* Collecting takes a while. Permission may be gone by now. */
    [self refreshAuthorization:^(MPAlertAuthorization state) {
        if (state != MPAlertAuthorizationAuthorized) return;
        [weakSelf postTitle:content[@"title"] body:content[@"body"] identifier:@"weekly" critical:NO completion:^(BOOL delivered) {
            MPAlertManager *s = weakSelf;
            if (s && delivered) [s->_digestStore setDouble:now forKey:kDigestSent];
        }];
    }];
}

- (void)announce:(const mp_alert_event_t *)event input:(const mp_alert_input_t *)in {
    BOOL critical = event->level == MP_HEALTH_CRITICAL;
    NSString *title, *body, *identifier;
    char a[48];
    switch (event->kind) {
    case MP_ALERT_DISK: {
        mp_fmt_disk_bytes(in->disk_available_bytes, a, sizeof(a));
        title = critical ? @"主盘空间即将用尽" : @"主盘空间偏紧";
        body = [NSString stringWithFormat:@"主盘可用 %@，低于 %g GB 告警线。可打开 MacPulse 扫盘核对占用。", MPText(a),
                critical ? MIN(_limits.disk_crit_gb, _limits.disk_warn_gb) : _limits.disk_warn_gb];
        identifier = @"disk";
        break;
    }
    case MP_ALERT_NAS: {
        const mp_net_volume_t *v = &in->net[event->net_index];
        mp_fmt_disk_bytes(v->available_bytes, a, sizeof(a));
        title = critical ? @"NAS 空间即将用尽" : @"NAS 空间偏紧";
        body = [NSString stringWithFormat:@"「%@」已用 %.0f%%，剩余 %@。", MPText(v->name), v->used_pct, MPText(a)];
        identifier = [@"nas." stringByAppendingString:MPText(v->path)];
        break;
    }
    case MP_ALERT_PAGING:
        mp_fmt_mem_gb(in->swap_used_bytes, false, a, sizeof(a));
        title = @"内存持续换页";
        body = [NSString stringWithFormat:@"已持续超过 30 秒，换入 %.0f 页/秒，Swap %@。建议关闭占用较高的应用。",
                in->swapin_pages_per_sec, MPText(a)];
        identifier = @"paging";
        break;
    case MP_ALERT_CPU:
        title = @"CPU 持续高负载";
        body = [NSString stringWithFormat:@"已连续 60 秒以上达到 90%%，当前 %.0f%%。%@", in->cpu_total_pct,
                in->top_process[0] ? [@"占用最高：" stringByAppendingString:MPText(in->top_process)]
                                   : @"暂未取得占用最高的进程。"];
        identifier = @"cpu";
        break;
    case MP_ALERT_UPTIME: {
        NSMutableArray<NSString *> *why = [NSMutableArray array];
        if (in->swap_used_bytes >= in->swap_crit_bytes) {
            mp_fmt_mem_gb(in->swap_used_bytes, false, a, sizeof(a));
            [why addObject:[NSString stringWithFormat:@"Swap 已用 %@", MPText(a)]];
        }
        if (mp_pressure_lasts(&_state, in, event->at_ns)) [why addObject:@"内存持续有压力"];
        if (in->window_server_bytes >= MP_ALERT_WINDOWSERVER) {
            mp_fmt_mem_gb(in->window_server_bytes, false, a, sizeof(a));
            [why addObject:[NSString stringWithFormat:@"WindowServer 占用 %@", MPText(a)]];
        }
        mp_fmt_uptime(in->uptime_sec, a, sizeof(a));
        title = @"建议择时重启";
        body = [NSString stringWithFormat:@"已运行 %@，%@。可在保存工作后重启以释放资源。", MPText(a),
                [why componentsJoinedByString:@"、"]];
        identifier = @"uptime";
        break;
    }
    }
    MPAlertNote *note = [MPAlertNote new];
    note.title = title;
    note.body = body;
    note.identifier = identifier;
    note.critical = critical;
    note->event = *event;
    if (event->kind == MP_ALERT_NAS) strlcpy(note->path, in->net[event->net_index].path, sizeof(note->path));
    /* A warning that became critical while it waited is told once. */
    for (NSUInteger i = 0; i < _pending.count; ++i) {
        if (![_pending[i].identifier isEqual:identifier]) continue;
        note->event.before = _pending[i]->event.before;
        [_pending removeObjectAtIndex:i];
        break;
    }
    [_pending addObject:note];
}

/* Everything that is due shares one look at the permission and one system prompt. */
- (void)deliverPending {
    if (!_pending.count || _looking || _asking) return;
    _looking = YES;
    __weak __typeof__(self) weakSelf = self;
    [self refreshAuthorization:^(MPAlertAuthorization state) {
        MPAlertManager *s = weakSelf;
        if (!s) return;
        s->_looking = NO;
        /* A prompt that was dismissed without an answer is not repeated right away. */
        BOOL mayAsk = s->_pending.count && (!s->_askedNs || s->_nowNs - s->_askedNs >= MP_ALERT_COOLDOWN_NS);
        if (state == MPAlertAuthorizationNotDetermined && mayAsk) [s ask];
        else if (state != MPAlertAuthorizationRequesting) [s settlePending:state];
    }];
}

- (void)settlePending:(MPAlertAuthorization)state {
    NSArray<MPAlertNote *> *notes = [_pending copy];
    [_pending removeAllObjects];
    __weak __typeof__(self) weakSelf = self;
    for (MPAlertNote *note in notes) {
        if (state != MPAlertAuthorizationAuthorized) {
            [self withdraw:note];
        } else if (_nowNs - note->event.at_ns > MP_ALERT_COOLDOWN_NS) {
            /* Its numbers are old. The next tick reports what still holds. */
            mp_alert_retract(&_state, &note->event, note->path);
        } else {
            [self postTitle:note.title body:note.body identifier:note.identifier critical:note.critical completion:^(BOOL delivered) {
                if (!delivered) [weakSelf withdraw:note];
            }];
        }
    }
}

- (void)withdraw:(MPAlertNote *)note {
    if (!_enabled) return;
    mp_alert_retract(&_state, &note->event, note->path);
    _retryNs = _nowNs + MP_ALERT_RETRY_NS;
}

#pragma mark Permission

- (void)setAuthorization:(MPAlertAuthorization)state {
    if (_authorization == state) return;
    _authorization = state;
    if (state == MPAlertAuthorizationAuthorized) _retryNs = 0;
    if (_onAuthorizationChange) _onAuthorizationChange(state);
}

- (void)refreshAuthorization:(void (^)(MPAlertAuthorization state))done {
    __weak __typeof__(self) weakSelf = self;
    [self readSystem:^(MPAlertAuthorization state) {
        MPAlertManager *s = weakSelf;
        if (!s) return;
        s.authorization = s->_asking ? MPAlertAuthorizationRequesting : state;
        if (done) done(s->_authorization);
    }];
}

- (void)requestAuthorization {
    __weak __typeof__(self) weakSelf = self;
    [self refreshAuthorization:^(MPAlertAuthorization state) {
        if (state == MPAlertAuthorizationNotDetermined) [weakSelf ask];
    }];
}

- (void)ask {
    if (_asking) return;
    _asking = YES;
    _askedNs = _nowNs;
    self.authorization = MPAlertAuthorizationRequesting;
    __weak __typeof__(self) weakSelf = self;
    [self askSystem:^(BOOL granted) {
        MPAlertManager *s = weakSelf;
        if (!s || !s->_asking) return;
        s->_asking = NO;
        if (granted) {
            s.authorization = MPAlertAuthorizationAuthorized;
            [s settlePending:MPAlertAuthorizationAuthorized];
        } else {                                /* Denied, or closed without an answer. */
            [s refreshAuthorization:^(MPAlertAuthorization state) { [weakSelf settlePending:state]; }];
        }
    }];
}

- (void)readSystem:(void (^)(MPAlertAuthorization state))done {
    void (^reply)(MPAlertAuthorization) = ^(MPAlertAuthorization state) { MPOnMain(^{ done(state); }); };
    if (_readPermission) { _readPermission(reply); return; }
    if (_deliver) { reply(MPAlertAuthorizationAuthorized); return; }
    if (![MPAlertManager systemDeliveryAvailable]) { reply(MPAlertAuthorizationUnavailable); return; }
    @try {
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        center.delegate = self;
        [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
            UNAuthorizationStatus st = settings.authorizationStatus;
            reply(st == UNAuthorizationStatusAuthorized || st == UNAuthorizationStatusProvisional ? MPAlertAuthorizationAuthorized :
                  st == UNAuthorizationStatusNotDetermined ? MPAlertAuthorizationNotDetermined : MPAlertAuthorizationDenied);
        }];
    } @catch (NSException *exception) {
        (void)exception;   /* An alert must never take the monitor down. */
        reply(MPAlertAuthorizationUnavailable);
    }
}

- (void)askSystem:(void (^)(BOOL granted))done {
    void (^reply)(BOOL) = ^(BOOL granted) { MPOnMain(^{ done(granted); }); };
    if (_askPermission) { _askPermission(reply); return; }
    if (_deliver || ![MPAlertManager systemDeliveryAvailable]) { reply(NO); return; }
    @try {
        [[UNUserNotificationCenter currentNotificationCenter]
            requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                          completionHandler:^(BOOL granted, NSError *error) {
            (void)error;
            reply(granted);
        }];
    } @catch (NSException *exception) {
        (void)exception;
        reply(NO);
    }
}

/* Callers have looked at the permission. completion runs on the main queue. */
- (void)postTitle:(NSString *)title
             body:(NSString *)body
       identifier:(NSString *)identifier
         critical:(BOOL)critical
       completion:(void (^)(BOOL delivered))completion {
    if (_deliver) {
        _deliver(title, body, identifier, critical);
        completion(YES);
        return;
    }
    if (![MPAlertManager systemDeliveryAvailable]) {
        completion(NO);
        return;
    }
    @try {
        UNMutableNotificationContent *content = [UNMutableNotificationContent new];
        content.title = title;
        content.body = body;
        if (critical) content.sound = [UNNotificationSound defaultSound];
        /* A stable identifier replaces the previous banner of the same kind. */
        UNNotificationRequest *request = [UNNotificationRequest
            requestWithIdentifier:[@"macpulse." stringByAppendingString:identifier] content:content trigger:nil];
        [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request withCompletionHandler:^(NSError *error) {
            MPOnMain(^{ completion(error == nil); });
        }];
    } @catch (NSException *exception) {
        (void)exception;
        completion(NO);
    }
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))handler {
    (void)center;
    handler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList |
            (notification.request.content.sound ? UNNotificationPresentationOptionSound : 0));
}
@end
