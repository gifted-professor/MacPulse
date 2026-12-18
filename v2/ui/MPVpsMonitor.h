/*
 * MacPulse v4.3.1 — live Studio VPS traffic & remaining quota monitor.
 *
 *  - Frame-0 instant load from ~/Library/Caches/studio-ip/vps-quota-cache.json
 *    or ~/.cache/macpulse/vps_quota_cache.json (non-blocking, zero subprocess).
 *  - Live refresh waterfall on a serial utility-QoS queue:
 *      1) Silent TCP loopback probe + HTTP GET (default http://127.0.0.1:18790/quota)
 *         bypassing system/Clash proxies (`connectionProxyDictionary = @{}`).
 *      2) Optional CLI fallback, see MPVpsResolveScriptPath. There is no built-in path.
 *         Runs via `posix_spawn` with 15 s timeout and full process-group reap.
 *  - Partial or total failures preserve last known node metrics with `stale = true`.
 *  - Public struct and `onUpdate` callback are touched ONLY on the main thread.
 */
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

#define MP_VPS_MAX_NODES           4
#define MP_VPS_AUTO_INTERVAL_SEC   180
#define MP_VPS_STALE_RETRY_SEC     30
#define MP_VPS_MANUAL_THROTTLE_SEC 5

typedef struct {
    bool    valid;
    bool    ok;
    bool    stale;
    bool    loading;
    char    node_id[32];
    char    label[64];
    char    role[16];
    double  monthly_quota_gb;
    double  used_gb;
    double  remaining_gb;
    float   pct_used;
    float   pct_remaining;
    double  today_used_gb;
    double  last_24h_used_gb;
    float   recent_5m_mbps;            /* < 0 when unavailable/null */
    float   days_left;
    float   est_days_until_exhausted;  /* <= 0 when unavailable/null */
    char    next_reset[16];
    int64_t updated_at;
    char    error_msg[64];
} mp_vps_node_t;

typedef struct {
    mp_vps_node_t nodes[MP_VPS_MAX_NODES];
    uint32_t      node_count;
    bool          has_summary;
    double        total_quota_gb;
    double        total_used_gb;
    double        total_remaining_gb;
    float         total_pct_remaining;
    double        today_used_gb;
    double        last_24h_used_gb;
    bool          refreshing;
    bool          from_cache;
    int64_t       updated_at;
    int64_t       last_refresh_at;
    char          source[16];          /* "http", "cli", "cache" */
    char          error_msg[64];
} mp_vps_quota_t;

/* Pure parsing, host ACL & atomic 0600 cache helpers (also used by unit tests). */
BOOL MPVpsIsAllowedHost(NSString *host);
BOOL MPVpsIsValidSSHHost(NSString *host);
BOOL MPVpsIsValidIface(NSString *iface);
/* Nodes for direct SSH. Empty without a trusted config file: no host is built in. */
NSArray<NSDictionary *> *MPVpsLoadNodeConfigsFromPath(NSString *path);
/* nodeConfig: reset_day 1..31 (a short month resets on its last day), billing_tz an IANA name, default UTC.
 * Hour buckets without a timestamp (vnStat before 2.10) are placed by the server's own clock. */
BOOL MPVpsParseVnstatNode(NSDictionary *nodeConfig,
                          NSDictionary *vnstatPayload,
                          int64_t nowSec,
                          int latencyMs,
                          mp_vps_node_t * _Nullable outNode,
                          NSDictionary * _Nullable * _Nullable nodeJsonOut);
BOOL MPVpsParsePayload(NSDictionary *root,
                       const mp_vps_quota_t * _Nullable prev,
                       int64_t nowSec,
                       const char *source,
                       mp_vps_quota_t *out);
BOOL MPVpsLoadCacheFile(NSString *path, int64_t nowSec, mp_vps_quota_t *out);
BOOL MPVpsWriteCacheFile(NSString *path, NSDictionary *payload);
/* First configured value wins: $MACPULSE_VPS_SCRIPT, defaults `vpsScriptPath` (then the older
 * `vpsQuotaScriptPath`), `vps_script` in safety_policy.json. Nil when nothing valid is configured. */
NSString * _Nullable MPVpsResolveScriptPath(NSDictionary<NSString *, NSString *> *environment,
                                            NSUserDefaults *defaults,
                                            NSString *policyPath);
/* File with the optional bearer token for `vpsQuotaURL`: $MACPULSE_VPS_TOKEN_FILE, defaults `vpsTokenFile`,
 * else ~/.config/macpulse/vps_token. The token itself is never a setting. */
NSString *MPVpsResolveTokenPath(NSDictionary<NSString *, NSString *> *environment, NSUserDefaults *defaults);
/* One printable ASCII word from a regular file we own that nobody else can read, else nil. */
NSString * _Nullable MPVpsLoadTokenFile(NSString * _Nullable path);
/* A 304 confirms `validated`, the snapshot parsed from the body its ETag came with. Data time, errors and
 * stale marks stay; only age can add a stale mark. Newer numbers in `current` are kept instead. */
void MPVpsApplyNotModified(const mp_vps_quota_t *validated, const mp_vps_quota_t * _Nullable current,
                           int64_t nowSec, mp_vps_quota_t *out);
/* Keep the last good numbers as stale. A missing or unconfigured script is not an error
 * unless an HTTP or SSH transport attempt failed. */
void MPVpsApplyFailure(const mp_vps_quota_t *prev, BOOL scriptMissing, mp_vps_quota_t *out);
void MPVpsApplyFailureWithError(const mp_vps_quota_t *prev,
                                BOOL scriptMissing,
                                const char * _Nullable transportError,
                                mp_vps_quota_t *out);

/* HTTP transport with the ETag of its last URL and a short memory for dead addresses. Use from one queue. */
@interface MPVpsHTTPSource : NSObject
@property (nonatomic, readonly) BOOL attempted;
@property (nonatomic, readonly, copy) NSString *error;
/* The payload, or nil. After a 304, notModifiedOut is YES and snapshot holds what rememberSnapshot: was given. */
- (nullable NSDictionary *)fetchURL:(NSString *)urlString
                           explicit:(BOOL)explicitURL
                              force:(BOOL)force
                              token:(nullable NSString *)token
                           snapshot:(mp_vps_quota_t *)snapshot
                        notModified:(BOOL *)notModifiedOut;
/* Store the parsed form of the payload just returned. Without it the ETag is not used. */
- (void)rememberSnapshot:(const mp_vps_quota_t *)quota;
@end

@interface MPVpsMonitor : NSObject

@property (nonatomic, readonly) const mp_vps_quota_t *quota;
@property (nonatomic, copy, nullable) void (^onUpdate)(const mp_vps_quota_t *quota);
@property (atomic, copy, nullable) void (^onBackgroundUpdate)(const mp_vps_quota_t *quota);

/* Reads the caches off the main thread and publishes the newer one unless live numbers arrived first. */
- (void)loadCachedAsync;
- (void)refreshIfStale:(BOOL)force;

@end

NS_ASSUME_NONNULL_END
