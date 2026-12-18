/*
 * MacPulse v3.3 — Native C Tailscale interface detector & mesh peer monitor.
 *
 *  - MPDetectTailscaleIPv4() scans local interfaces via getifaddrs() in ~15-25 us
 *    with zero subprocess overhead (matching 100.64.0.0/10, preferring utun*).
 *  - MPTailscaleMonitor loads Frame-0 cache from ~/.cache/macpulse/tailscale_cache.json
 *    and polls `Tailscale status --json` on a serial utility queue via posix_spawn.
 */
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

#define MP_TS_MAX_PEERS   32
#define MP_TS_REFRESH_SEC 60

typedef struct {
    bool    valid;
    bool    online;
    bool    direct;
    char    ip[48];
    char    dns_name[64];
    char    host_name[64];
    char    os[16];
    char    cur_addr[48];
    char    relay[16];
    int64_t rx_bytes;
    int64_t tx_bytes;
} mp_ts_peer_t;

typedef struct {
    bool         available;
    bool         refreshing;
    bool         from_cache;
    char         self_ip[48];
    char         self_name[64];
    char         self_dns[64];
    uint32_t     total_peers;
    uint32_t     online_peers;
    uint32_t     direct_peers;
    uint32_t     relay_peers;
    uint32_t     peer_count;
    mp_ts_peer_t peers[MP_TS_MAX_PEERS];
    int64_t      updated_at;
    int64_t      last_refresh_at;
    char         error_msg[64];
} mp_ts_state_t;

/* Pure C getifaddrs() lookup for local RFC 6598 Tailscale IPv4 (100.64.0.0/10). */
BOOL MPDetectTailscaleIPv4(char *outBuf, size_t cap);

/* Pure parser for `tailscale status --json`. NO unless BackendState is "Running". */
BOOL MPTailscaleParseStatusJSON(NSDictionary *root, int64_t nowSec, mp_ts_state_t *out);

/* Fold one CLI result into the last state. root == nil means the CLI gave no valid answer.
 * Not running, or no answer and no local address: available and self_ip are cleared.
 * No answer with the interface up (localIP): the last peers stay, marked from_cache with an error. */
void MPTailscaleApplyStatus(NSDictionary *_Nullable root, int64_t nowSec, const char *_Nullable localIP,
                            mp_ts_state_t *state);

@interface MPTailscaleMonitor : NSObject

@property (nonatomic, readonly) const mp_ts_state_t *state;
@property (nonatomic, copy, nullable) void (^onUpdate)(const mp_ts_state_t *state);
@property (atomic, copy, nullable) void (^onBackgroundUpdate)(const mp_ts_state_t *state);

/* Reads the cache off the main thread and publishes it unless a live answer arrived first. */
- (void)loadCachedAsync;
- (void)refreshIfStale:(BOOL)force;

@end

NS_ASSUME_NONNULL_END
