/*
 * MacPulse v2.1 — live Claude & Codex subscription quota monitor.
 *
 *  - Claude: OAuth token read silently via /usr/bin/security (never logged,
 *    never persisted), GET api.anthropic.com/api/oauth/usage on an ephemeral
 *    NSURLSession with a single 127.0.0.1:7897 proxy fallback.
 *  - Codex: fast path reads ~/.claude/codex_rate_limits.json (< 240 s old);
 *    otherwise a short-lived `codex app-server --stdio` JSON-RPC call refreshes
 *    that shared cache atomically (0600, aiusage-compatible schema).
 *  - Non-secret summary persisted to ~/.claude/macpulse_quota_cache.json (0600)
 *    so Frame 0 already shows the last known numbers.
 *
 * All network / subprocess work runs on one serial utility-QoS queue; the
 * public struct and onUpdate callback are touched only on the main thread.
 */
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    bool    available;
    bool    stale;
    bool    loading;
    float   primary_used_pct;      /* 0..100 */
    int32_t primary_window_mins;   /* 300 = 5h, 10080 = 7d */
    int64_t primary_resets_at;     /* epoch seconds, 0 = unknown */
    bool    has_secondary;
    float   secondary_used_pct;
    int32_t secondary_window_mins;
    int64_t secondary_resets_at;
    int32_t reset_credits;         /* >0 for Codex free reset credit */
    int64_t updated_at;            /* epoch seconds */
    char    plan_label[32];        /* "Max 20x", "Pro Lite", etc. */
    char    error_msg[64];         /* short Chinese status on error */
} mp_provider_quota_t;

typedef struct {
    mp_provider_quota_t claude;
    mp_provider_quota_t codex;
    bool                refreshing;
    int64_t             last_refresh_at;
} mp_ai_quota_t;

/* Auto refresh period and manual refresh throttle (seconds). */
#define MP_QUOTA_AUTO_INTERVAL_SEC   300
#define MP_QUOTA_MANUAL_THROTTLE_SEC 15

@interface MPQuotaMonitor : NSObject

/* Main-thread snapshot; pointer stays valid for the monitor's lifetime. */
@property (nonatomic, readonly) const mp_ai_quota_t *quota;

/* Invoked on the main thread whenever the snapshot changes. */
@property (nonatomic, copy, nullable) void (^onUpdate)(const mp_ai_quota_t *quota);

/* Instant Frame-0 load from ~/.claude/macpulse_quota_cache.json and
 * ~/.claude/codex_rate_limits.json. Main thread, no network, no subprocess. */
- (void)loadCachedSync;

/* force=NO: refresh only if >= 300 s since the last refresh.
 * force=YES: user-initiated; throttled to >= 15 s between refreshes and
 * bypasses the Codex 240 s cache fast path. Main thread only. */
- (void)refreshIfStale:(BOOL)force;

@end

NS_ASSUME_NONNULL_END
