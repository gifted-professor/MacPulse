/*
 * MacPulse v4.3.1 — Embedded non-blocking HTTP/1.1 telemetry, AI quota,
 * VPS quota, Tailscale mesh & Prometheus metrics hub.
 *
 * Security invariants:
 *   - Binds ONLY 127.0.0.1 and/or detected Tailscale IPv4 (100.64.0.0/10).
 *     Never binds 0.0.0.0.
 *   - Enforces source-IP ACL on every accepted socket (127.0.0.0/8 or 100.64.0.0/10).
 *   - Read-only GET / HEAD only; optional bearer token auth; zero OAuth secrets.
 *   - Pre-serialized immutable NSData snapshot slots + ETag `304 Not Modified` (200 responses only).
 *   - Requests that announce a body are refused. /health needs no token and never counts as a client.
 */
#import <Foundation/Foundation.h>
#import "MPQuotaMonitor.h"
#import "MPVpsMonitor.h"
#import "MPTailscaleMonitor.h"
#include "../core/mp_core.h"

NS_ASSUME_NONNULL_BEGIN

#define MP_TELEMETRY_DEFAULT_PORT 18791

typedef enum {
    MPHTTPParseIncomplete = 0,
    MPHTTPParseOK         = 1,
    MPHTTPParseMalformed  = -1,
} mp_http_parse_status_t;

/* Allows strictly 127.0.0.0/8 or RFC 6598 Tailscale CGNAT 100.64.0.0/10. */
BOOL MPTelemetryIsAllowedPeerIPv4(uint32_t hostOrderIPv4);

/* Pure HTTP/1.x request-head parser (unit-tested). */
mp_http_parse_status_t MPTelemetryParseHTTPRequest(const char *buf,
                                                   size_t len,
                                                   char *methodOut, size_t methodCap,
                                                   char *pathOut, size_t pathCap,
                                                   char *queryOut, size_t queryCap,
                                                   char *ifNoneMatchOut, size_t etagCap,
                                                   char *authOut, size_t authCap,
                                                   BOOL *keepAliveOut,
                                                   size_t *consumedOut);

@interface MPTelemetryServer : NSObject

@property (nonatomic, readonly) uint16_t port;
@property (nonatomic, readonly) BOOL localListening;
@property (nonatomic, readonly) BOOL tailscaleListening;
@property (nonatomic, copy, readonly) NSString *tailscaleBoundIP;

@property (atomic, copy, nullable) void (^onRequestVpsRefresh)(void);
@property (atomic, copy, nullable) void (^onEnsureFreshTelemetry)(void);

- (instancetype)initWithPort:(uint16_t)port
                 enableLocal:(BOOL)enableLocal
             enableTailscale:(BOOL)enableTailscale
                 bearerToken:(nullable NSString *)token;

- (BOOL)start;
- (void)stop;
- (void)refreshTailscaleListenerWithIP:(nullable NSString *)tailscaleIP enabled:(BOOL)enabled;
/* Close the mesh listener and open it again, even on the same address. After sleep or an interface
 * reconnect the old socket can outlive the address it was bound to. No-op while the mesh API is off. */
- (void)rebindTailscaleListenerWithIP:(nullable NSString *)tailscaleIP;

- (void)updateEngineSnapshot:(const mp_engine_t *)engine;
- (void)updateAIQuotaSnapshot:(const mp_ai_quota_t *)quota;
- (void)updateVpsQuotaSnapshot:(const mp_vps_quota_t *)vps;
- (void)updateTailscaleSnapshot:(const mp_ts_state_t *)ts;

- (BOOL)hasRecentClientsWithinSeconds:(double)seconds;
- (uint64_t)totalRequestsServed;
- (uint64_t)total304Served;

@end

NS_ASSUME_NONNULL_END
