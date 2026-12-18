/*
 * MacPulse v4.3.1 — Claude, Codex and two Antigravity subscription pools.
 *
 *  - Claude (3-layer zero-downtime waterfall):
 *      1) Fast path: OAuth token read silently via /usr/bin/security (never
 *         logged, never persisted, secure-zeroed immediately), GET
 *         api.anthropic.com/api/oauth/usage (exact
 *         utilization_precise & resets_at).
 *      2) Auto-heal: when Keychain token is expired (8h TTL) or 401/403,
 *         runs zero-token `claude -p /usage --output-format json --tools ""
 *         --strict-mcp-config --setting-sources "" --no-session-persistence`
 *         in /tmp so Claude Code safely refreshes its own Keychain token under
 *         its own locks, then re-queries OAuth (or parses /usage output).
 *      3) Live Desktop / abtop fallback: ~/Library/Application Support/Claude/
 *         plan-usage-history.json (matched by organizationUuid) and
 *         ~/.claude/abtop-rate-limits.json.
 *      4) Plan label prefers ~/.claude.json oauthAccount.planDisplayName
 *         ("Ultra", etc.) before falling back to Keychain tier labels.
 *  - Codex (2-layer fast path):
 *      0) Shared cache ~/.claude/codex_rate_limits.json (< 240 s old).
 *      1) Direct HTTP GET chatgpt.com/backend-api/wham/usage using read-only
 *         ~/.codex/auth.json (~200 ms, zero subprocess), updating the shared
 *         cache atomically in aiusage-compatible schema.
 *      2) Auto-heal fallback: short-lived `codex app-server --stdio` JSON-RPC
 *         when ~/.codex/auth.json token is expired or 401/403.
 *  - One read-only agy usage command supplies Gemini and Claude/GPT buckets.
 *  - Account identity guard invalidates stale snapshots across account switches.
 *  - An explicit proxy (defaults `quotaProxyURL`, $MACPULSE_QUOTA_PROXY) is the only route used.
 *    "direct" means none. Without one, environment, system (PAC included) and direct routes race.
 *  - Non-secret summary persisted to ~/.cache/macpulse/macpulse_quota_cache.json (0600)
 *    so the last known numbers show right after launch. ~/.claude/macpulse_quota_cache.json is
 *    still read once when the new file does not exist yet.
 *
 * A utility queue joins three concurrent jobs. Only the main thread publishes
 * the public struct and calls onUpdate.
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
    char    plan_label[32];        /* "Ultra", "Max 20x", "Pro Lite", etc. */
    char    error_msg[64];         /* short Chinese status on error */
    char    source[20];            /* "oauth", "claude_cli", "desktop", "abtop", "codex_http", "codex" */
    char    account_id[64];        /* orgUuid / chatgpt_account_id for switch invalidation */
} mp_provider_quota_t;

typedef struct {
    mp_provider_quota_t claude;
    mp_provider_quota_t codex;
    mp_provider_quota_t agy_gemini;
    mp_provider_quota_t agy_3p;
    bool                refreshing;
    int64_t             last_refresh_at;
} mp_ai_quota_t;

/* Auto refresh period, stale retry interval, and manual refresh throttle (sec). */
#define MP_QUOTA_AUTO_INTERVAL_SEC   300
#define MP_QUOTA_STALE_RETRY_SEC     30
#define MP_QUOTA_MANUAL_THROTTLE_SEC 5

@interface MPQuotaMonitor : NSObject

/* Main-thread snapshot; pointer stays valid for the monitor's lifetime. */
@property (nonatomic, readonly) const mp_ai_quota_t *quota;

/* Invoked on the main thread whenever the snapshot changes. */
@property (nonatomic, copy, nullable) void (^onUpdate)(const mp_ai_quota_t *quota);
/* Optional thread-safe hook invoked on the worker queue before dispatching to main. */
@property (atomic, copy, nullable) void (^onBackgroundUpdate)(const mp_ai_quota_t *quota);

/* Reads the summary and ~/.claude/codex_rate_limits.json on a queue of its own, merges them under any
 * live numbers by account and time, and publishes through onBackgroundUpdate and onUpdate. */
- (void)loadCachedAsync;
/* The same merge before it returns. The files may be on a disk that has to spin up, so the app never
 * calls this: it is for tests. Reports through onUpdate only. */
- (void)loadCachedSync;

/* force=NO: refresh only if >= 300 s since the last refresh.
 * force=YES: user-initiated; throttled to >= 5 s between refreshes and
 * bypasses the Codex 240 s cache fast path. Main thread only. */
- (void)refreshIfStale:(BOOL)force;

/* Hidden launch. No Keychain access, Codex process or NSURLSession creation.
 * Does not consume the next full visible refresh. Main thread only.
 * Keeps its own 300 s throttle: call it as often as convenient. */
- (void)refreshAGYIfStale;

/* Ends the Keychain timeout backoff and lets the next refreshAGYIfStale run. Main thread only. */
- (void)systemDidWake;

/* Immediately refreshes Codex quota after an OAuth account switch, bypassing
 * manual throttle and clearing the prior account's 429 backoff. Main thread only. */
- (void)refreshCodexAfterSwitch;

@end

NS_ASSUME_NONNULL_END
