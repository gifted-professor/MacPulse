/*
 * System notifications for conditions that need a person.
 *
 * The evaluator is a plain C state machine with an injected clock. Every
 * condition has separate enter and leave thresholds and a 30 minute cooldown.
 * Delivery goes through UNUserNotificationCenter, which raises an exception in
 * a process without an application bundle, so each use is guarded.
 *
 * An alert that could not be shown does not use up its cooldown. The first one
 * that is really due asks for permission and is delivered once that is given.
 */
#import <Foundation/Foundation.h>
#import "MPSettings.h"
#include "../core/mp_core.h"
#include "MPNetVolumes.h"

NS_ASSUME_NONNULL_BEGIN

#define MP_ALERT_COOLDOWN_NS     (1800ull * 1000000000ull)
#define MP_ALERT_PAGING_NS       (30ull * 1000000000ull)
#define MP_ALERT_CPU_NS          (60ull * 1000000000ull)
#define MP_ALERT_PRESSURE_NS     (300ull * 1000000000ull)
#define MP_ALERT_WINDOWSERVER    (3ull << 29)      /* 1.5 GiB */
#define MP_ALERT_NET_SLOTS       8
#define MP_ALERT_RETRY_NS        (60ull * 1000000000ull)     /* after a delivery that failed */

#define MP_DIGEST_PERIOD_SEC     (7.0 * 86400)
#define MP_DIGEST_RETRY_SEC      (6.0 * 3600)
#define MP_DIGEST_IDLE_SEC       300.0
#define MP_DIGEST_CPU_PCT        30.0f

typedef enum {
    MP_ALERT_DISK, MP_ALERT_NAS, MP_ALERT_PAGING, MP_ALERT_CPU, MP_ALERT_UPTIME
} mp_alert_kind_t;

typedef struct {
    double disk_warn_gb, disk_crit_gb;     /* decimal GB free on the system volume */
    double nas_warn_pct, nas_crit_pct;     /* used */
    double uptime_warn_days;
} mp_alert_limits_t;

typedef struct {
    int64_t  disk_available_bytes;         /* negative: unknown */
    mp_net_volume_t net[MP_NET_MAX_VOLUMES];
    uint32_t net_count;
    bool     swap_thrashing;
    float    swapin_pages_per_sec;
    float    cpu_total_pct;
    int64_t  uptime_sec;
    uint64_t swap_used_bytes, swap_crit_bytes;
    mp_pressure_t pressure;
    uint64_t window_server_bytes;          /* zero: not sampled */
    char     top_process[112];             /* display text, may be empty */
} mp_alert_input_t;

typedef struct { uint8_t level, notified; uint64_t sent_ns[3]; } mp_alert_gate_t;

typedef struct {
    mp_alert_kind_t   kind;
    mp_health_level_t level;
    uint32_t          net_index;           /* into input.net for MP_ALERT_NAS */
    uint64_t          at_ns;
    mp_alert_gate_t   before;              /* its gate until then, for mp_alert_retract */
} mp_alert_event_t;

typedef struct { uint64_t since_ns, last_ns; } mp_alert_span_t;
typedef struct {
    mp_alert_gate_t disk, paging, cpu, uptime;
    mp_alert_span_t paging_span, cpu_span, pressure_span, uptime_span;
    struct { char path[256]; uint64_t seen_ns; mp_alert_gate_t gate; } net[MP_ALERT_NET_SLOTS];
    uint64_t last_ns;
} mp_alert_state_t;

FOUNDATION_EXPORT const mp_alert_limits_t MPAlertDefaultLimits;

/* Returns the number of notifications due now. now_ns must be non-zero and
 * monotonic. A pause of more than 90 s restarts the "sustained" clocks. */
uint32_t mp_alert_evaluate(mp_alert_state_t *state, const mp_alert_limits_t *limits,
                           const mp_alert_input_t *input, uint64_t now_ns,
                           mp_alert_event_t *events, uint32_t capacity);

/* Takes back a notification nobody received. The condition is reported again while
 * it lasts, without waiting for the cooldown. net_path names the share. */
void mp_alert_retract(mp_alert_state_t *state, const mp_alert_event_t *event, const char *_Nullable net_path);

/* `alerts` of ~/.config/macpulse/safety_policy.json, with the same key and
 * range checks as scan_safety.py. Anything invalid yields the defaults. */
mp_alert_limits_t MPAlertLimitsFromPolicy(id _Nullable alerts);
mp_alert_limits_t MPAlertLoadLimits(NSString *policyPath);
NSString *MPAlertPolicyPath(void);

/* Wall-clock seconds. Zero means never. A clock set back by more than a day
 * counts as due, so one bad date cannot silence the digest for years. */
bool mp_digest_due(double now, double last_sent, double last_try);
/* Title and body of `cockpit.py weekly`, or nil when the reply is unusable. */
NSDictionary<NSString *, NSString *> *_Nullable MPDigestContent(id _Nullable reply);

@interface MPAlertManager : NSObject
/* Main queue only. Turning alerts off forgets every pending condition. */
@property (nonatomic) BOOL enabled;
@property (nonatomic) mp_alert_limits_t limits;
/* Replaces system delivery, for tests. Counts as authorized unless the next two say otherwise. */
@property (nonatomic, copy, nullable) void (^deliver)(NSString *title, NSString *body, NSString *identifier, BOOL critical);
/* Replace the two permission calls, for tests. Replies may arrive on any queue. */
@property (nonatomic, copy, nullable) void (^readPermission)(void (^reply)(MPAlertAuthorization state));
@property (nonatomic, copy, nullable) void (^askPermission)(void (^reply)(BOOL granted));

/* As of the last look. The block runs on the main queue after each change. */
@property (nonatomic, readonly) MPAlertAuthorization authorization;
@property (nonatomic, copy, nullable) void (^onAuthorizationChange)(MPAlertAuthorization state);
/* Asks the system again, for example after a visit to System Settings. */
- (void)refreshAuthorization:(void (^_Nullable)(MPAlertAuthorization state))done;
/* For an explicit choice of the user. Prompts only while the system has no answer yet. */
- (void)requestAuthorization;

/* Weekly read-only digest: at most one notification every seven days, and only
 * while nobody is using the Mac. Both hooks stay nil outside the installed app.
 * Nothing is collected without permission, and the digest never asks for it.
 * The collector replies on the main queue and must not change any file. */
@property (nonatomic, copy, nullable) void (^collectDigest)(void (^reply)(id _Nullable result));
@property (nonatomic, copy, nullable) double (^idleSeconds)(void);
@property (nonatomic, strong, nullable) NSUserDefaults *digestStore;
- (void)considerDigestAt:(NSTimeInterval)now cpu:(float)cpuPct;

/* False in bare test binaries and helpers. */
+ (BOOL)systemDeliveryAvailable;
- (void)evaluateInput:(const mp_alert_input_t *)input atTime:(uint64_t)nowNs;
@end

/* Fields that come from the main engine. Callers add shares and processes. */
mp_alert_input_t MPAlertInputFromEngine(const mp_engine_t *engine);

NS_ASSUME_NONNULL_END
