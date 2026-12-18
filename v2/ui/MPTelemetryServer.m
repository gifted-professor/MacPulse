/*
 * MacPulse v4.3.1 — Embedded non-blocking HTTP/1.1 telemetry & quota hub.
 */
#import "MPTelemetryServer.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define MP_HTTP_MAX_CONNS        32
#define MP_HTTP_MAX_HEADER_BYTES 8192
#define MP_HTTP_MAX_KEEPALIVE    64
#define MP_HTTP_IDLE_SEC         15
#define MP_NS_PER_SEC            1000000000ull

static inline uint64_t mp_srv_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static inline int64_t mp_srv_now_sec(void) { return (int64_t)time(NULL); }

/* The build passes -DMP_APP_VERSION="x.y.z"; a plain test binary has neither it nor a bundle. */
#ifndef MP_APP_VERSION
#define MP_APP_VERSION "5.0.0"
#endif

static NSString *mp_srv_version(void) {
    static NSString *version;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id v = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"];
        version = [v isKindOfClass:[NSString class]] && [v length] ? [v copy] : @MP_APP_VERSION;
    });
    return version;
}

/* gethostname never leaves the machine. NSProcessInfo.hostName may wait on a reverse DNS lookup,
 * and the first snapshot is built on the main thread during launch. */
static NSString *mp_srv_hostname(void) {
    static NSString *name;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char buf[256] = { 0 };
        if (gethostname(buf, sizeof buf - 1) != 0) buf[0] = '\0';
        name = [NSString stringWithUTF8String:buf].lowercaseString ?: @"";
    });
    return name;
}

BOOL MPTelemetryIsAllowedPeerIPv4(uint32_t hostOrderIPv4) {
    /* 127.0.0.0/8 */
    if ((hostOrderIPv4 & 0xFF000000u) == 0x7F000000u) return YES;
    /* 100.64.0.0/10 (RFC 6598 Tailscale CGNAT) */
    if ((hostOrderIPv4 & 0xFFC00000u) == 0x64400000u) return YES;
    return NO;
}

static BOOL mp_ct_str_eq(const char *a, const char *b) {
    if (!a || !b) return NO;
    size_t la = strlen(a), lb = strlen(b);
    if (la != lb) return NO;
    volatile uint8_t diff = 0;
    for (size_t i = 0; i < la; i++) diff |= (uint8_t)(a[i] ^ b[i]);
    return diff == 0;
}

static const char *mp_memmem(const char *hay, size_t hayLen, const char *needle, size_t nLen) {
    if (nLen == 0) return hay;
    if (hayLen < nLen) return NULL;
    const char *end = hay + hayLen - nLen + 1;
    for (const char *p = hay; p < end; p++) {
        if (*p == *needle && memcmp(p, needle, nLen) == 0) return p;
    }
    return NULL;
}

static void mp_trim_slice(const char *s, size_t len, char *out, size_t cap) {
    if (!out || cap == 0) return;
    while (len > 0 && (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n')) { s++; len--; }
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\r' || s[len - 1] == '\n')) { len--; }
    size_t copy = len < cap - 1 ? len : cap - 1;
    if (copy > 0) memcpy(out, s, copy);
    out[copy] = '\0';
}

static BOOL mp_header_has_token(const char *v, size_t vLen, const char *token) {
    size_t tLen = strlen(token);
    const char *cur = v;
    const char *end = v + vLen;
    while (cur < end) {
        const char *comma = memchr(cur, ',', (size_t)(end - cur));
        const char *segEnd = comma ? comma : end;
        const char *s = cur;
        const char *e = segEnd;
        while (s < e && (*s == ' ' || *s == '\t')) s++;
        while (e > s && (e[-1] == ' ' || e[-1] == '\t')) e--;
        if ((size_t)(e - s) == tLen && strncasecmp(s, token, tLen) == 0) return YES;
        cur = comma ? (comma + 1) : end;
    }
    return NO;
}

static BOOL mp_header_is_zero(const char *v, size_t vLen) {
    while (vLen > 0 && (*v == ' ' || *v == '\t')) { v++; vLen--; }
    while (vLen > 0 && (v[vLen - 1] == ' ' || v[vLen - 1] == '\t')) vLen--;
    if (vLen == 0) return NO;
    for (size_t i = 0; i < vLen; i++) if (v[i] != '0') return NO;
    return YES;
}

mp_http_parse_status_t MPTelemetryParseHTTPRequest(const char *buf,
                                                   size_t len,
                                                   char *methodOut, size_t methodCap,
                                                   char *pathOut, size_t pathCap,
                                                   char *queryOut, size_t queryCap,
                                                   char *ifNoneMatchOut, size_t etagCap,
                                                   char *authOut, size_t authCap,
                                                   BOOL *keepAliveOut,
                                                   size_t *consumedOut) {
    if (methodOut && methodCap) methodOut[0] = '\0';
    if (pathOut && pathCap) pathOut[0] = '\0';
    if (queryOut && queryCap) queryOut[0] = '\0';
    if (ifNoneMatchOut && etagCap) ifNoneMatchOut[0] = '\0';
    if (authOut && authCap) authOut[0] = '\0';
    if (keepAliveOut) *keepAliveOut = YES;
    if (consumedOut) *consumedOut = 0;

    if (!buf || len == 0) return MPHTTPParseIncomplete;
    const char *hdrEnd = mp_memmem(buf, len, "\r\n\r\n", 4);
    size_t sepLen = 4;
    if (!hdrEnd) {
        hdrEnd = mp_memmem(buf, len, "\n\n", 2);
        sepLen = 2;
    }
    if (!hdrEnd) {
        return len > MP_HTTP_MAX_HEADER_BYTES ? MPHTTPParseMalformed : MPHTTPParseIncomplete;
    }
    size_t headLen = (size_t)(hdrEnd - buf);
    if (headLen > MP_HTTP_MAX_HEADER_BYTES) return MPHTTPParseMalformed;
    if (consumedOut) *consumedOut = headLen + sepLen;

    const char *lineEnd = memchr(buf, '\n', headLen);
    if (!lineEnd) lineEnd = buf + headLen;
    size_t rlLen = (size_t)(lineEnd - buf);
    if (rlLen > 0 && buf[rlLen - 1] == '\r') rlLen--;

    const char *sp1 = memchr(buf, ' ', rlLen);
    if (!sp1 || sp1 == buf) return MPHTTPParseMalformed;
    mp_trim_slice(buf, (size_t)(sp1 - buf), methodOut, methodCap);

    const char *uriStart = sp1 + 1;
    while (uriStart < buf + rlLen && *uriStart == ' ') uriStart++;
    const char *sp2 = memchr(uriStart, ' ', (size_t)(buf + rlLen - uriStart));
    if (!sp2 || sp2 == uriStart) return MPHTTPParseMalformed;

    size_t uriLen = (size_t)(sp2 - uriStart);
    const char *qMark = memchr(uriStart, '?', uriLen);
    if (qMark) {
        mp_trim_slice(uriStart, (size_t)(qMark - uriStart), pathOut, pathCap);
        mp_trim_slice(qMark + 1, (size_t)(uriStart + uriLen - (qMark + 1)), queryOut, queryCap);
    } else {
        mp_trim_slice(uriStart, uriLen, pathOut, pathCap);
    }

    const char *verStart = sp2 + 1;
    while (verStart < buf + rlLen && *verStart == ' ') verStart++;
    size_t verLen = (size_t)(buf + rlLen - verStart);
    if (verLen < 5 || strncmp(verStart, "HTTP/", 5) != 0) return MPHTTPParseMalformed;
    BOOL isHTTP10 = (verLen >= 8 && strncmp(verStart, "HTTP/1.0", 8) == 0);
    BOOL keepAlive = !isHTTP10;
    BOOL sawClose = NO;
    BOOL sawKeepAlive = NO;

    /* Other methods get their 405 and a closed connection whatever they carry. */
    BOOL readOnly = (sp1 - buf == 3 && memcmp(buf, "GET", 3) == 0) || (sp1 - buf == 4 && memcmp(buf, "HEAD", 4) == 0);

    const char *p = (lineEnd < buf + headLen) ? (lineEnd + 1) : (buf + headLen);
    while (p < buf + headLen) {
        const char *nl = memchr(p, '\n', (size_t)(buf + headLen - p));
        if (!nl) nl = buf + headLen;
        size_t lLen = (size_t)(nl - p);
        if (lLen > 0 && p[lLen - 1] == '\r') lLen--;

        /* Folded lines and "Name :" are how a length header hides from one parser and not the next. */
        if (lLen > 0 && (*p == ' ' || *p == '\t')) return MPHTTPParseMalformed;
        const char *colon = memchr(p, ':', lLen);
        if (colon) {
            size_t kLen = (size_t)(colon - p);
            const char *v = colon + 1;
            size_t vLen = lLen - kLen - 1;
            if (kLen == 0 || colon[-1] == ' ' || colon[-1] == '\t') return MPHTTPParseMalformed;
            /* This server never reads a body. Leaving one in the buffer would turn it into the next request. */
            if (readOnly && kLen == 17 && strncasecmp(p, "Transfer-Encoding", 17) == 0) return MPHTTPParseMalformed;
            if (readOnly && kLen == 14 && strncasecmp(p, "Content-Length", 14) == 0 && !mp_header_is_zero(v, vLen))
                return MPHTTPParseMalformed;
            if (kLen == 13 && strncasecmp(p, "If-None-Match", 13) == 0) {
                mp_trim_slice(v, vLen, ifNoneMatchOut, etagCap);
            } else if (kLen == 13 && strncasecmp(p, "Authorization", 13) == 0) {
                mp_trim_slice(v, vLen, authOut, authCap);
            } else if (kLen == 10 && strncasecmp(p, "Connection", 10) == 0) {
                if (mp_header_has_token(v, vLen, "close")) sawClose = YES;
                if (mp_header_has_token(v, vLen, "keep-alive")) sawKeepAlive = YES;
            }
        }
        p = (nl < buf + headLen) ? (nl + 1) : (buf + headLen);
    }
    if (sawClose) keepAlive = NO;
    else if (sawKeepAlive) keepAlive = YES;
    if (keepAliveOut) *keepAliveOut = keepAlive;
    return MPHTTPParseOK;
}

static BOOL mp_query_has_fresh(const char *q) {
    while (q && *q) {
        size_t n = strcspn(q, "&");
        if ((n == 7 && memcmp(q, "fresh=1", 7) == 0) || (n == 10 && memcmp(q, "fresh=true", 10) == 0)) return YES;
        q += n;
        if (*q == '&') q++;
    }
    return NO;
}

/* Prometheus label values escape backslash, quote and newline. */
static NSString *mp_prom_label(id value) {
    NSString *s = [value isKindOfClass:[NSString class]] ? value : @"";
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    return [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
}

static NSData *mp_error_body(const char *code) {
    return [[NSString stringWithFormat:@"{\"ok\":false,\"error\":\"%s\"}", code] dataUsingEncoding:NSUTF8StringEncoding];
}

static BOOL mp_etag_matches(const char *ifNoneMatch, const char *etag) {
    if (!ifNoneMatch || !ifNoneMatch[0] || !etag || !etag[0]) return NO;
    if (strcmp(ifNoneMatch, etag) == 0 || strcmp(ifNoneMatch, "*") == 0) return YES;
    return strstr(ifNoneMatch, etag) != NULL;
}

/* ======================================================================== */
/* Connection object (strictly confined to _ioQueue)                         */
/* ======================================================================== */
@interface MPHTTPConn : NSObject {
@public
    int fd;
    dispatch_source_t readSrc;
    dispatch_source_t writeSrc;
    BOOL writeSuspended;
    int activeSources;
    BOOL closed;
    BOOL readEOF;
    BOOL closeAfterWrite;
    uint32_t keepAliveCount;
    uint64_t lastActivityNs;
    NSMutableData *readBuf;
    NSMutableData *writeBuf;
    size_t writeOffset;
}
@end

@implementation MPHTTPConn
- (instancetype)initWithFD:(int)socketFD nowNs:(uint64_t)nowNs {
    if ((self = [super init])) {
        fd = socketFD;
        lastActivityNs = nowNs;
        readBuf = [NSMutableData dataWithCapacity:1024];
        writeBuf = [NSMutableData dataWithCapacity:4096];
    }
    return self;
}
@end

/* ======================================================================== */
/* Pre-serialized snapshot slot                                              */
/* ======================================================================== */
@interface MPSnapshotSlot : NSObject {
@public
    NSData *body;
    NSString *contentType;
    int httpStatus;
    uint64_t gen;
    char etag[32];
}
@end

@implementation MPSnapshotSlot
@end

/* ======================================================================== */
/* MPTelemetryServer                                                         */
/* ======================================================================== */
static const void *const kMPServerQueueKey = &kMPServerQueueKey;

@implementation MPTelemetryServer {
    uint16_t _port;
    BOOL _enableLocal;
    BOOL _enableTailscale;
    NSString *_bearerToken;

    dispatch_queue_t _ioQueue;
    dispatch_group_t _listenGroup;
    dispatch_source_t _localAcceptSrc;
    dispatch_source_t _tsAcceptSrc;
    dispatch_source_t _sweepTimer;
    NSString *_tailscaleBoundIP;
    /* _ioQueue only. A cancelled listener holds its port until its cancel handler runs, so binding
     * the same address again waits here for that handler. */
    NSMutableSet<NSString *> *_closingIPs;
    NSString *_pendingIP;
    NSMutableSet<MPHTTPConn *> *_conns;
    BOOL _running;

    os_unfair_lock _lock;
    uint64_t _nextGen;
    uint64_t _lastClientNs;
    uint64_t _lastEngineUpdateNs;
    uint64_t _totalRequests;
    uint64_t _total304;
    _Atomic bool _freshTelemetryInFlight;

    NSDictionary *_telemetryDict;
    NSDictionary *_aiDict;
    NSDictionary *_vpsDict;
    NSDictionary *_tsDict;
    NSString *_enginePromText;
    int _vpsHttpStatus;

    MPSnapshotSlot *_healthSlot;
    MPSnapshotSlot *_telemetrySlot;
    MPSnapshotSlot *_aiSlot;
    MPSnapshotSlot *_vpsSlot;
    MPSnapshotSlot *_tsSlot;
    MPSnapshotSlot *_allSlot;
    MPSnapshotSlot *_metricsSlot;
}

- (instancetype)initWithPort:(uint16_t)port
                 enableLocal:(BOOL)enableLocal
             enableTailscale:(BOOL)enableTailscale
                 bearerToken:(nullable NSString *)token {
    if ((self = [super init])) {
        _port = port >= 1024 ? port : MP_TELEMETRY_DEFAULT_PORT;
        _enableLocal = enableLocal;
        _enableTailscale = enableTailscale;
        _bearerToken = token.length ? [token copy] : nil;
        _lock = OS_UNFAIR_LOCK_INIT;
        _tailscaleBoundIP = @"";
        _vpsHttpStatus = 200;
        _conns = [NSMutableSet set];
        _closingIPs = [NSMutableSet set];

        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _ioQueue = dispatch_queue_create("com.giftedprofessor.macpulse.http", attr);
        dispatch_queue_set_specific(_ioQueue, kMPServerQueueKey, (__bridge void *)self, NULL);
        _listenGroup = dispatch_group_create();

        _telemetryDict = @{ @"ok": @NO, @"status": @"warming_up" };
        _aiDict = @{ @"ok": @NO, @"status": @"warming_up" };
        _vpsDict = @{ @"schema_version": @"v1.0", @"ok": @NO, @"partial_ok": @NO, @"nodes": @[], @"by_id": @{}, @"summary": @{} };
        _tsDict = @{ @"ok": @NO, @"error": @"", @"peers": @[] };
        _enginePromText = @"# MacPulse warming up\n";

        os_unfair_lock_lock(&_lock);
        [self rebuildHealthSlotLocked];
        [self rebuildSlot:&_telemetrySlot dict:_telemetryDict status:200];
        [self rebuildSlot:&_aiSlot dict:_aiDict status:200];
        [self rebuildSlot:&_vpsSlot dict:_vpsDict status:200];
        [self rebuildSlot:&_tsSlot dict:_tsDict status:200];
        [self rebuildAllAndMetricsLocked];
        os_unfair_lock_unlock(&_lock);
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (uint16_t)port { return _port; }
- (BOOL)localListening {
    os_unfair_lock_lock(&_lock);
    BOOL listening = _localAcceptSrc != nil;
    os_unfair_lock_unlock(&_lock);
    return listening;
}
- (BOOL)tailscaleListening {
    os_unfair_lock_lock(&_lock);
    BOOL listening = _tsAcceptSrc != nil;
    os_unfair_lock_unlock(&_lock);
    return listening;
}
- (NSString *)tailscaleBoundIP {
    os_unfair_lock_lock(&_lock);
    NSString *s = [_tailscaleBoundIP copy];
    os_unfair_lock_unlock(&_lock);
    return s;
}

- (BOOL)hasRecentClientsWithinSeconds:(double)seconds {
    uint64_t now = mp_srv_now_ns();
    os_unfair_lock_lock(&_lock);
    uint64_t last = _lastClientNs;
    os_unfair_lock_unlock(&_lock);
    if (last == 0 || now < last) return NO;
    return ((double)(now - last) / (double)MP_NS_PER_SEC) <= seconds;
}

- (uint64_t)totalRequestsServed {
    os_unfair_lock_lock(&_lock);
    uint64_t v = _totalRequests;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (uint64_t)total304Served {
    os_unfair_lock_lock(&_lock);
    uint64_t v = _total304;
    os_unfair_lock_unlock(&_lock);
    return v;
}

#pragma mark - Snapshot building

- (NSString *)nextETagLocked:(uint64_t *)genOut {
    uint64_t g = ++_nextGen;
    if (genOut) *genOut = g;
    return [NSString stringWithFormat:@"\"v%llu\"", (unsigned long long)g];
}

- (void)rebuildSlot:(MPSnapshotSlot *__strong *)slotPtr dict:(NSDictionary *)dict status:(int)status {
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:NULL];
    if (!json) json = [NSData dataWithBytes:"{}" length:2];
    MPSnapshotSlot *s = [[MPSnapshotSlot alloc] init];
    s->body = json;
    s->contentType = @"application/json; charset=utf-8";
    s->httpStatus = status;
    uint64_t g = 0;
    NSString *etag = [self nextETagLocked:&g];
    s->gen = g;
    strlcpy(s->etag, etag.UTF8String, sizeof s->etag);
    *slotPtr = s;
}

- (void)rebuildTextSlot:(MPSnapshotSlot *__strong *)slotPtr text:(NSString *)text contentType:(NSString *)ct {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    MPSnapshotSlot *s = [[MPSnapshotSlot alloc] init];
    s->body = data;
    s->contentType = ct;
    s->httpStatus = 200;
    uint64_t g = 0;
    NSString *etag = [self nextETagLocked:&g];
    s->gen = g;
    strlcpy(s->etag, etag.UTF8String, sizeof s->etag);
    *slotPtr = s;
}

- (void)rebuildHealthSlotLocked {
    NSDictionary *d = @{
        @"ok": @YES,
        @"service": @"macpulse",
        @"version": mp_srv_version(),
        @"port": @(_port),
        @"local_api": @(_localAcceptSrc != nil),
        @"tailscale_api": @(_tsAcceptSrc != nil),
        @"tailscale_ip": _tailscaleBoundIP ?: @"",
        @"host": mp_srv_hostname(),
    };
    [self rebuildSlot:&_healthSlot dict:d status:200];
}

- (void)rebuildAllAndMetricsLocked {
    NSDictionary *all = @{
        @"ok": @YES,
        @"service": @"macpulse",
        @"version": mp_srv_version(),
        @"generated_ts": @(mp_srv_now_sec()),
        @"host": mp_srv_hostname(),
        @"tailscale_ip": _tailscaleBoundIP ?: @"",
        @"telemetry": _telemetryDict ?: @{},
        @"ai_quota": _aiDict ?: @{},
        @"vps": _vpsDict ?: @{},
        @"tailscale": _tsDict ?: @{},
    };
    [self rebuildSlot:&_allSlot dict:all status:200];

    NSMutableString *fullProm = [_enginePromText mutableCopy] ?: [NSMutableString string];
    for (NSString *key in @[@"claude", @"codex", @"agy_gemini", @"agy_claude_gpt"]) {
        NSDictionary *pool = _aiDict[key];
        BOOL available = [pool[@"available"] boolValue];
        [fullProm appendFormat:@"macpulse_ai_available{provider=\"%@\"} %d\n", key, (int)available];
        if (!available) continue;
        [fullProm appendFormat:@"macpulse_ai_used_pct{provider=\"%@\"} %.2f\n", key, [pool[@"primary_used_pct"] doubleValue]];
        [fullProm appendFormat:@"macpulse_ai_stale{provider=\"%@\"} %d\n", key, [pool[@"stale"] intValue]];
        if ([pool[@"has_secondary"] boolValue])
            [fullProm appendFormat:@"macpulse_ai_secondary_used_pct{provider=\"%@\"} %.2f\n",
                    key, [pool[@"secondary_used_pct"] doubleValue]];
    }
    NSArray *vpsNodes = _vpsDict[@"nodes"];
    if ([vpsNodes isKindOfClass:[NSArray class]]) {
        for (NSDictionary *n in vpsNodes) {
            if (![n[@"ok"] boolValue]) continue;
            [fullProm appendFormat:@"macpulse_vps_remaining_gb{node=\"%@\"} %.3f\n", mp_prom_label(n[@"id"]), [n[@"quota"][@"remaining_gb"] doubleValue]];
        }
    }
    if ([_tsDict[@"ok"] boolValue]) {
        [fullProm appendFormat:@"macpulse_tailscale_online_peers %d\n", [_tsDict[@"online_peers"] intValue]];
    }
    [self rebuildTextSlot:&_metricsSlot text:fullProm contentType:@"text/plain; version=0.0.4; charset=utf-8"];
}

static NSString *mp_json_cstr(const char *s) {
    if (!s || !s[0]) return @"";
    return [NSString stringWithUTF8String:s] ?: @"";
}

static NSArray<NSString *> *mp_issue_names(uint32_t mask) {
    static const struct { uint32_t bit; const char *name; } names[] = {
        { MP_ISSUE_DISK, "disk" }, { MP_ISSUE_RAM, "ram" }, { MP_ISSUE_SWAP, "swap" },
        { MP_ISSUE_CPU, "cpu" }, { MP_ISSUE_TEMP, "temp" }, { MP_ISSUE_PREBOOT, "preboot" },
    };
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < sizeof names / sizeof *names; i++)
        if (mask & names[i].bit) [out addObject:@(names[i].name)];
    return out;
}

/* Only kinds this chip has: a missing cluster is not a cluster at 0 %. */
static NSDictionary *mp_clusters_json(const mp_clusters_t *c, NSMutableString *prom) {
    const struct { const char *key; uint32_t cores; float pct; } kinds[] = {
        { "e", c->e_core_count, c->e_core_pct },
        { "p", c->p_core_count, c->p_core_pct },
        { "s", c->s_core_count, c->s_core_pct },
    };
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"cluster_count"] = @(c->cluster_count);
    d[@"has_s_cluster"] = @(c->has_s_cluster);
    d[@"available"] = @(c->valid);
    for (int i = 0; i < 3; i++) {
        if (!kinds[i].cores) continue;
        NSString *key = @(kinds[i].key);
        d[[key stringByAppendingString:@"_core_count"]] = @(kinds[i].cores);
        [prom appendFormat:@"macpulse_cpu_cluster_cores{cluster=\"%@\"} %u\n", key, kinds[i].cores];
        if (!c->valid) continue;
        d[[key stringByAppendingString:@"_core_pct"]] = @(round(kinds[i].pct * 10.0) / 10.0);
        [prom appendFormat:@"macpulse_cpu_cluster_pct{cluster=\"%@\"} %.2f\n", key, kinds[i].pct];
    }
    return d;
}

- (void)updateEngineSnapshot:(const mp_engine_t *)e {
    if (!e) return;
    mp_health_t health;
    mp_compute_health(e, &health);
    const mp_volume_t *root = mp_system_volume(e);
    const mp_hardware_t *hw = &e->hardware;
    BOOL gpuReady = hw->gpu_available && isfinite(hw->gpu_util_pct) &&
                    hw->gpu_util_pct >= 0 && hw->gpu_util_pct <= 100;

    NSMutableArray *vols = [NSMutableArray arrayWithCapacity:e->volume_count];
    for (uint32_t i = 0; i < e->volume_count; i++) {
        const mp_volume_t *v = &e->volumes[i];
        [vols addObject:@{
            @"name": mp_json_cstr(v->name),
            @"path": mp_json_cstr(v->path),
            @"internal": @(v->is_internal),
            @"system_root": @(v->is_system_root),
            @"total_bytes": @(v->total_bytes),
            @"available_bytes": @(v->available_bytes),
            @"purgeable_bytes": @(v->purgeable_bytes),
            @"used_pct": @(round(v->used_pct * 10.0) / 10.0),
        }];
    }

    NSMutableString *prom = [NSMutableString stringWithCapacity:1024];
    NSDictionary *clusters = mp_clusters_json(&e->clusters, prom);

    NSDictionary *tel = @{
        @"ok": @YES,
        @"generated_ts": @(mp_srv_now_sec()),
        @"uptime_sec": @(e->uptime_sec),
        @"thermal": @(e->thermal),
        @"health": @{
            @"level": @(health.level),
            @"title": mp_json_cstr(health.title),
            @"detail": mp_json_cstr(health.detail),
            @"issue_count": @(health.issue_count),
            @"crit_mask": @(health.crit_mask),
            @"warn_mask": @(health.warn_mask),
            @"critical": mp_issue_names(health.crit_mask),
            @"warning": mp_issue_names(health.warn_mask),
        },
        @"cpu": @{
            @"chip": mp_json_cstr(e->cpu.chip_name),
            @"cores": @(e->cpu.core_count),
            @"total_pct": @(round(e->cpu.total_pct * 10.0) / 10.0),
            @"user_pct": @(round(e->cpu.user_pct * 10.0) / 10.0),
            @"system_pct": @(round(e->cpu.system_pct * 10.0) / 10.0),
            @"load_1m": @(round(e->cpu.load_1m * 100.0) / 100.0),
            @"load_5m": @(round(e->cpu.load_5m * 100.0) / 100.0),
            @"load_15m": @(round(e->cpu.load_15m * 100.0) / 100.0),
            @"clusters": clusters,
        },
        @"apfs_system": @{
            @"available": @(e->apfs.valid),
            @"partial": @(e->apfs.partial),
            @"preboot_bytes": @(e->apfs.preboot_bytes),
            @"update_bytes": @(e->apfs.update_bytes),
            @"vm_bytes": @(e->apfs.vm_bytes),
        },
        @"gpu": @{
            @"available": @(gpuReady),
            @"util_pct": @(gpuReady ? round(hw->gpu_util_pct * 10.0) / 10.0 : 0.0),
            @"alloc_bytes": @(gpuReady ? hw->gpu_alloc_bytes : 0),
        },
        @"nvme": @{
            @"available": @(hw->nvme_available),
            @"read_bps": @(hw->nvme_available ? hw->nvme_read_bps : 0),
            @"write_bps": @(hw->nvme_available ? hw->nvme_write_bps : 0),
        },
        // Publish only the largest ri_phys_footprint, never PID or executable names.
        @"footprint_available": @(hw->footprint_available),
        @"top_proc_phys_footprint": @(hw->footprint_available ? hw->top_proc_phys_footprint : 0),
        @"memory": @{
            @"total_bytes": @(e->mem.total_bytes),
            @"used_bytes": @(e->mem.used_bytes),
            @"app_bytes": @(e->mem.app_bytes),
            @"wired_bytes": @(e->mem.wired_bytes),
            @"compressed_bytes": @(e->mem.compressed_bytes),
            @"cached_bytes": @(e->mem.cached_bytes),
            @"free_bytes": @(e->mem.free_bytes),
            @"swap_used_bytes": @(e->mem.swap_used_bytes),
            @"swapin_pages_per_sec": @(round(e->mem.swapin_pages_per_sec * 10.0) / 10.0),
            @"swapout_pages_per_sec": @(round(e->mem.swapout_pages_per_sec * 10.0) / 10.0),
            @"swap_thrashing": @(e->mem.swap_thrashing),
            @"swap_stale_info": @(e->mem.swap_stale_info),
            @"used_pct": @(round(e->mem.used_pct * 10.0) / 10.0),
            @"pressure": @(e->mem.pressure),
            @"headroom_pct": @(e->mem.headroom_pct),
        },
        @"network": @{
            @"iface": mp_json_cstr(e->net.iface_label),
            @"rx_bps": @(llround(e->net.rx_bps)),
            @"tx_bps": @(llround(e->net.tx_bps)),
        },
        @"battery": @{
            @"present": @(e->battery.present),
            @"percent": @(e->battery.percent),
            @"charging": @(e->battery.charging),
            @"plugged_in": @(e->battery.plugged_in),
        },
        @"root_avail_bytes": @(root ? root->available_bytes : 0),
        @"volumes": vols,
    };

    [prom appendFormat:@"macpulse_health_level %d\n", (int)health.level];
    [prom appendFormat:@"macpulse_health_issue_count %u\n", health.issue_count];
    if (e->apfs.valid) [prom appendFormat:@"macpulse_preboot_bytes %llu\n", (unsigned long long)e->apfs.preboot_bytes];
    [prom appendFormat:@"macpulse_cpu_total_pct %.2f\n", e->cpu.total_pct];
    [prom appendFormat:@"macpulse_cpu_load_1m %.2f\n", e->cpu.load_1m];
    [prom appendFormat:@"macpulse_gpu_available %d\n", (int)gpuReady];
    if (gpuReady) {
        [prom appendFormat:@"macpulse_gpu_util_pct %.2f\n", hw->gpu_util_pct];
        [prom appendFormat:@"macpulse_gpu_alloc_bytes %llu\n", (unsigned long long)hw->gpu_alloc_bytes];
    }
    [prom appendFormat:@"macpulse_nvme_available %d\n", (int)hw->nvme_available];
    if (hw->nvme_available) {
        [prom appendFormat:@"macpulse_nvme_read_bps %llu\n", (unsigned long long)hw->nvme_read_bps];
        [prom appendFormat:@"macpulse_nvme_write_bps %llu\n", (unsigned long long)hw->nvme_write_bps];
    }
    [prom appendFormat:@"macpulse_footprint_available %d\n", (int)hw->footprint_available];
    if (hw->footprint_available)
        [prom appendFormat:@"macpulse_top_proc_phys_footprint_bytes %llu\n",
                (unsigned long long)hw->top_proc_phys_footprint];
    [prom appendFormat:@"macpulse_memory_used_bytes %llu\n", (unsigned long long)e->mem.used_bytes];
    [prom appendFormat:@"macpulse_memory_total_bytes %llu\n", (unsigned long long)e->mem.total_bytes];
    [prom appendFormat:@"macpulse_memory_pressure %d\n", (int)e->mem.pressure];
    [prom appendFormat:@"macpulse_network_rx_bps %.0f\n", e->net.rx_bps];
    [prom appendFormat:@"macpulse_network_tx_bps %.0f\n", e->net.tx_bps];
    [prom appendFormat:@"macpulse_uptime_seconds %lld\n", (long long)e->uptime_sec];
    if (root) {
        [prom appendFormat:@"macpulse_root_disk_available_bytes %lld\n", (long long)root->available_bytes];
        [prom appendFormat:@"macpulse_root_disk_used_pct %.2f\n", root->used_pct];
    }

    os_unfair_lock_lock(&_lock);
    _lastEngineUpdateNs = mp_srv_now_ns();
    _telemetryDict = tel;
    _enginePromText = prom;
    [self rebuildSlot:&_telemetrySlot dict:tel status:200];
    [self rebuildAllAndMetricsLocked];
    os_unfair_lock_unlock(&_lock);
}

static NSDictionary *mp_ai_provider_json(const mp_provider_quota_t *p) {
    return @{
        @"available": @(p->available),
        @"stale": @(p->stale),
        @"loading": @(p->loading),
        @"primary_used_pct": @(round(p->primary_used_pct * 10.0) / 10.0),
        @"primary_remaining_pct": @(round((100.0 - p->primary_used_pct) * 10.0) / 10.0),
        @"primary_window_mins": @(p->primary_window_mins),
        @"primary_resets_at": @(p->primary_resets_at),
        @"has_secondary": @(p->has_secondary),
        @"secondary_used_pct": @(round(p->secondary_used_pct * 10.0) / 10.0),
        @"secondary_window_mins": @(p->secondary_window_mins),
        @"secondary_resets_at": @(p->secondary_resets_at),
        @"reset_credits": @(p->reset_credits),
        @"updated_at": @(p->updated_at),
        @"plan_label": mp_json_cstr(p->plan_label),
        @"source": mp_json_cstr(p->source),
        @"error": mp_json_cstr(p->error_msg),
    };
}

- (void)updateAIQuotaSnapshot:(const mp_ai_quota_t *)quota {
    if (!quota) return;
    NSDictionary *d = @{
        @"ok": @(quota->claude.available || quota->codex.available ||
                 quota->agy_gemini.available || quota->agy_3p.available),
        @"refreshing": @(quota->refreshing),
        @"last_refresh_at": @(quota->last_refresh_at),
        @"claude": mp_ai_provider_json(&quota->claude),
        @"codex": mp_ai_provider_json(&quota->codex),
        @"agy_gemini": mp_ai_provider_json(&quota->agy_gemini),
        @"agy_claude_gpt": mp_ai_provider_json(&quota->agy_3p),
    };
    os_unfair_lock_lock(&_lock);
    if (![_aiDict isEqual:d]) { /* the same numbers keep their ETag, so pollers keep their 304 */
        _aiDict = d;
        [self rebuildSlot:&_aiSlot dict:d status:200];
        [self rebuildAllAndMetricsLocked];
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)updateVpsQuotaSnapshot:(const mp_vps_quota_t *)vps {
    if (!vps) return;
    NSMutableArray *nodesArr = [NSMutableArray arrayWithCapacity:vps->node_count];
    NSMutableDictionary *byId = [NSMutableDictionary dictionaryWithCapacity:vps->node_count];
    uint32_t okCount = 0;

    uint32_t count = vps->node_count > MP_VPS_MAX_NODES ? MP_VPS_MAX_NODES : vps->node_count;
    for (uint32_t i = 0; i < count; i++) {
        const mp_vps_node_t *n = &vps->nodes[i];
        if (!n->valid) continue;
        if (n->ok) okCount++;
        NSString *nid = mp_json_cstr(n->node_id);
        NSDictionary *nodeObj = @{
            @"id": nid,
            @"label": mp_json_cstr(n->label),
            @"role": mp_json_cstr(n->role),
            @"ok": @(n->ok),
            @"stale": @(n->stale),
            @"error": n->error_msg[0] ? mp_json_cstr(n->error_msg) : [NSNull null],
            @"billing": @{
                @"next_reset": mp_json_cstr(n->next_reset),
                @"days_left": @(round(n->days_left * 100.0) / 100.0),
            },
            @"quota": @{
                @"monthly_quota_gb": @(n->monthly_quota_gb),
                @"used_gb": @(n->used_gb),
                @"remaining_gb": @(n->remaining_gb),
                @"pct_used": @(round(n->pct_used * 100.0) / 100.0),
                @"pct_remaining": @(round(n->pct_remaining * 100.0) / 100.0),
            },
            @"realtime": @{
                @"today_used_gb": @(n->today_used_gb),
                @"last_24h_used_gb": @(n->last_24h_used_gb),
                @"recent_5m_mbps": n->recent_5m_mbps >= 0.0f ? @(round(n->recent_5m_mbps * 100.0) / 100.0) : [NSNull null],
                @"est_days_until_exhausted": n->est_days_until_exhausted > 0.0f ? @(round(n->est_days_until_exhausted * 10.0) / 10.0) : [NSNull null],
            },
        };
        [nodesArr addObject:nodeObj];
        if (nid.length) byId[nid] = nodeObj;
    }

    /* No data has no time. Stamping it with "now" also gave every empty push a new ETag. */
    char utcBuf[32] = { 0 };
    if (vps->updated_at > 0) {
        time_t ts = (time_t)vps->updated_at;
        struct tm tmUtc;
        gmtime_r(&ts, &tmUtc);
        strftime(utcBuf, sizeof utcBuf, "%Y-%m-%dT%H:%M:%SZ", &tmUtc);
    }

    BOOL allOK = (count > 0 && okCount == count);
    BOOL partialOK = okCount > 0;
    NSDictionary *d = @{
        @"schema_version": @"v1.0",
        @"ok": @(allOK),
        @"partial_ok": @(partialOK),
        @"generated_ts": @(vps->updated_at),
        @"generated_utc": mp_json_cstr(utcBuf),
        @"from_cache": @(vps->from_cache),
        @"refreshing": @(vps->refreshing),
        @"source": mp_json_cstr(vps->source),
        @"host_filter": [NSNull null],
        @"summary": @{
            @"nodes_total": @(count),
            @"nodes_ok": @(okCount),
            @"total_quota_gb": @(vps->total_quota_gb),
            @"total_used_gb": @(vps->total_used_gb),
            @"total_remaining_gb": @(vps->total_remaining_gb),
            @"total_pct_remaining": @(round(vps->total_pct_remaining * 100.0) / 100.0),
            @"today_used_gb": @(vps->today_used_gb),
            @"last_24h_used_gb": @(vps->last_24h_used_gb),
        },
        @"nodes": nodesArr,
        @"by_id": byId,
    };

    os_unfair_lock_lock(&_lock);
    int status = (partialOK || count == 0) ? 200 : 503;
    if (status != _vpsHttpStatus || ![_vpsDict isEqual:d]) {
        _vpsDict = d;
        _vpsHttpStatus = status;
        [self rebuildSlot:&_vpsSlot dict:d status:status];
        [self rebuildAllAndMetricsLocked];
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)updateTailscaleSnapshot:(const mp_ts_state_t *)ts {
    if (!ts) return;
    uint32_t count = ts->peer_count > MP_TS_MAX_PEERS ? MP_TS_MAX_PEERS : ts->peer_count;
    NSMutableArray *peers = [NSMutableArray arrayWithCapacity:count];
    for (uint32_t i = 0; i < count; i++) {
        const mp_ts_peer_t *p = &ts->peers[i];
        if (!p->valid) continue;
        [peers addObject:@{
            @"ip": mp_json_cstr(p->ip),
            @"host_name": mp_json_cstr(p->host_name),
            @"dns_name": mp_json_cstr(p->dns_name),
            @"os": mp_json_cstr(p->os),
            @"online": @(p->online),
            @"direct": @(p->direct),
            @"cur_addr": mp_json_cstr(p->cur_addr),
            @"relay": mp_json_cstr(p->relay),
            @"rx_bytes": @(p->rx_bytes),
            @"tx_bytes": @(p->tx_bytes),
        }];
    }
    NSDictionary *d = @{
        @"ok": @(ts->available),
        @"self_ip": mp_json_cstr(ts->self_ip),
        @"self_name": mp_json_cstr(ts->self_name),
        @"self_dns": mp_json_cstr(ts->self_dns),
        @"total_peers": @(ts->total_peers),
        @"online_peers": @(ts->online_peers),
        @"direct_peers": @(ts->direct_peers),
        @"relay_peers": @(ts->relay_peers),
        @"updated_at": @(ts->updated_at),
        @"from_cache": @(ts->from_cache),
        @"error": mp_json_cstr(ts->error_msg),
        @"peers": peers,
    };

    os_unfair_lock_lock(&_lock);
    if (![_tsDict isEqual:d]) {
        _tsDict = d;
        [self rebuildSlot:&_tsSlot dict:d status:200];
        [self rebuildAllAndMetricsLocked];
    }
    os_unfair_lock_unlock(&_lock);
}

#pragma mark - Socket lifecycle

static int mp_make_listener_socket(const char *ipStr, uint16_t port) {
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_len = sizeof addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, ipStr, &addr.sin_addr) != 1) return -1;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);

    if (bind(fd, (const struct sockaddr *)&addr, sizeof addr) != 0) {
        int err = errno;
        fprintf(stderr, "MacPulse telemetry bind(%s:%u) failed: errno=%d (%s)\n",
                ipStr ? ipStr : "", (unsigned)port, err, strerror(err));
        close(fd);
        return -1;
    }
    if (listen(fd, 64) != 0) {
        int err = errno;
        fprintf(stderr, "MacPulse telemetry listen(%s:%u) failed: errno=%d (%s)\n",
                ipStr ? ipStr : "", (unsigned)port, err, strerror(err));
        close(fd);
        return -1;
    }
    return fd;
}

- (void)stopReadingForConn:(MPHTTPConn *)c {
    if (c && c->readSrc) {
        dispatch_source_cancel(c->readSrc);
        c->readSrc = nil;
    }
}

- (void)closeConnection:(MPHTTPConn *)c {
    if (!c || c->closed) return;
    c->closed = YES;
    [_conns removeObject:c];
    [self stopReadingForConn:c];
    if (c->writeSrc) {
        if (c->writeSuspended) {
            dispatch_resume(c->writeSrc);
            c->writeSuspended = NO;
        }
        dispatch_source_cancel(c->writeSrc);
        c->writeSrc = nil;
    }
}

- (void)queueResponseForConn:(MPHTTPConn *)c
                      status:(int)status
                  statusText:(const char *)statusText
                 contentType:(NSString *)ct
                        etag:(const char *)etag
                extraHeaders:(NSString *)extraHeaders
                        body:(NSData *)body
                    headOnly:(BOOL)headOnly
                   keepAlive:(BOOL)keepAlive {
    if (c->readEOF) keepAlive = NO;
    NSMutableString *hdr = [NSMutableString stringWithCapacity:256];
    NSUInteger bodyLen = body ? body.length : 0;
    [hdr appendFormat:@"HTTP/1.1 %d %s\r\n", status, statusText];
    if (ct.length) [hdr appendFormat:@"Content-Type: %@\r\n", ct];
    if (status != 304) [hdr appendFormat:@"Content-Length: %lu\r\n", (unsigned long)bodyLen];
    [hdr appendString:@"Cache-Control: no-store\r\n"];
    if (etag && etag[0]) [hdr appendFormat:@"ETag: %s\r\n", etag];
    if (extraHeaders.length) [hdr appendString:extraHeaders];
    [hdr appendFormat:@"Connection: %s\r\n\r\n", keepAlive ? "keep-alive" : "close"];

    NSData *hdrData = [hdr dataUsingEncoding:NSUTF8StringEncoding];
    if (hdrData) [c->writeBuf appendData:hdrData];
    if (!headOnly && bodyLen > 0) [c->writeBuf appendData:body];
    if (!keepAlive) {
        c->closeAfterWrite = YES;
        [self stopReadingForConn:c];
    }

    if (c->writeBuf.length > c->writeOffset && c->writeSuspended && c->writeSrc) {
        c->writeSuspended = NO;
        dispatch_resume(c->writeSrc);
    }
}

- (void)flushWriteForConn:(MPHTTPConn *)c {
    if (c->closed) return;
    while (c->writeOffset < c->writeBuf.length) {
        const uint8_t *p = (const uint8_t *)c->writeBuf.bytes + c->writeOffset;
        size_t rem = c->writeBuf.length - c->writeOffset;
        ssize_t w = send(c->fd, p, rem, 0);
        if (w > 0) {
            c->writeOffset += (size_t)w;
            c->lastActivityNs = mp_srv_now_ns();
            continue;
        }
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        [self closeConnection:c];
        return;
    }
    [c->writeBuf setLength:0];
    c->writeOffset = 0;
    if (c->closeAfterWrite) {
        [self closeConnection:c];
        return;
    }
    if (!c->writeSuspended && c->writeSrc) {
        c->writeSuspended = YES;
        dispatch_suspend(c->writeSrc);
    }
}

- (void)handleRequestForConn:(MPHTTPConn *)c
                      method:(const char *)method
                        path:(const char *)path
                       query:(const char *)query
                 ifNoneMatch:(const char *)ifNoneMatch
                        auth:(const char *)auth
                   keepAlive:(BOOL)keepAlive {
    BOOL isGet = strcmp(method, "GET") == 0;
    BOOL isHead = strcmp(method, "HEAD") == 0;
    if (!isGet && !isHead) {
        NSData *err = mp_error_body("method_not_allowed");
        [self queueResponseForConn:c status:405 statusText:"Method Not Allowed"
                       contentType:@"application/json; charset=utf-8" etag:NULL
                      extraHeaders:@"Allow: GET, HEAD\r\n" body:err headOnly:NO keepAlive:NO];
        return;
    }

    /* Optional bearer token check for non-/health routes */
    if (_bearerToken.length && strcmp(path, "/health") != 0) {
        const char *tokenCStr = _bearerToken.UTF8String;
        const char *provided = strncasecmp(auth, "Bearer ", 7) == 0 ? auth + 7 : NULL;
        while (provided && *provided == ' ') provided++;
        if (!mp_ct_str_eq(provided, tokenCStr)) {
            NSData *err = mp_error_body("unauthorized");
            [self queueResponseForConn:c status:401 statusText:"Unauthorized"
                           contentType:@"application/json; charset=utf-8" etag:NULL
                          extraHeaders:@"WWW-Authenticate: Bearer\r\n" body:err headOnly:isHead keepAlive:keepAlive];
            return;
        }
    }

    BOOL isHealth = strcmp(path, "/health") == 0;
    BOOL needFreshTelemetry = NO;
    MPSnapshotSlot *slot = nil;

    os_unfair_lock_lock(&_lock);
    _totalRequests++;
    if (isHealth) slot = _healthSlot;
    else if (strcmp(path, "/api/v1/telemetry") == 0) slot = _telemetrySlot;
    else if (strcmp(path, "/api/v1/ai-quota") == 0) slot = _aiSlot;
    else if (strcmp(path, "/api/v1/vps") == 0 || strcmp(path, "/quota") == 0) slot = _vpsSlot;
    else if (strcmp(path, "/api/v1/tailscale") == 0) slot = _tsSlot;
    else if (strcmp(path, "/api/v1/all") == 0) slot = _allSlot;
    else if (strcmp(path, "/metrics") == 0) slot = _metricsSlot;
    /* A liveness probe has no token and reads no telemetry: it must not keep full-rate sampling alive. */
    if (slot && !isHealth) {
        uint64_t now = mp_srv_now_ns(); /* under the lock, so it cannot precede the last engine update */
        _lastClientNs = now;
        needFreshTelemetry = _lastEngineUpdateNs == 0 ||
            (now > _lastEngineUpdateNs && now - _lastEngineUpdateNs > 2 * MP_NS_PER_SEC);
    }
    os_unfair_lock_unlock(&_lock);

    if (needFreshTelemetry) {
        dispatch_block_t callback = self.onEnsureFreshTelemetry;
        if (callback) {
            bool expected = false;
            if (atomic_compare_exchange_strong(&_freshTelemetryInFlight, &expected, true)) {
                __weak __typeof__(self) weakSelf = self;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    @try {
                        callback();
                    } @finally {
                        MPTelemetryServer *s = weakSelf;
                        if (s) atomic_store(&s->_freshTelemetryInFlight, false);
                    }
                });
            }
        }
    }

    BOOL isVpsRoute = (strcmp(path, "/api/v1/vps") == 0 || strcmp(path, "/quota") == 0);
    BOOL wantFreshVps = isVpsRoute && mp_query_has_fresh(query);
    if (wantFreshVps) {
        dispatch_block_t callback = self.onRequestVpsRefresh;
        if (callback) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), callback);
    }

    if (!slot) {
        NSData *err = mp_error_body("not_found");
        [self queueResponseForConn:c status:404 statusText:"Not Found"
                       contentType:@"application/json; charset=utf-8" etag:NULL
                      extraHeaders:nil body:err headOnly:isHead keepAlive:keepAlive];
        return;
    }

    /* An error response has no validator: a 304 would hide the outage from the client. */
    BOOL cacheable = slot->httpStatus == 200;
    if (cacheable && !wantFreshVps && mp_etag_matches(ifNoneMatch, slot->etag)) {
        os_unfair_lock_lock(&_lock);
        _total304++;
        os_unfair_lock_unlock(&_lock);
        [self queueResponseForConn:c status:304 statusText:"Not Modified"
                       contentType:nil etag:slot->etag
                      extraHeaders:nil body:nil headOnly:YES keepAlive:keepAlive];
        return;
    }

    const char *stText = (slot->httpStatus == 503) ? "Service Unavailable" : "OK";
    [self queueResponseForConn:c status:slot->httpStatus statusText:stText
                   contentType:slot->contentType etag:(cacheable ? slot->etag : NULL)
                  extraHeaders:(wantFreshVps ? @"X-MacPulse-Refreshing: 1\r\n" : nil)
                          body:slot->body headOnly:isHead keepAlive:keepAlive];
}

- (void)readAvailableForConn:(MPHTTPConn *)c {
    if (c->closed || c->closeAfterWrite) return;
    uint8_t tmp[4096];
    for (;;) {
        ssize_t n = recv(c->fd, tmp, sizeof tmp, 0);
        if (n > 0) {
            c->lastActivityNs = mp_srv_now_ns();
            if (c->readBuf.length + (NSUInteger)n > MP_HTTP_MAX_HEADER_BYTES + 256) {
                NSData *err = mp_error_body("header_too_large");
                [self queueResponseForConn:c status:431 statusText:"Request Header Fields Too Large"
                               contentType:@"application/json; charset=utf-8" etag:NULL
                              extraHeaders:nil body:err headOnly:NO keepAlive:NO];
                return;
            }
            [c->readBuf appendBytes:tmp length:(NSUInteger)n];
            continue;
        }
        if (n == 0) {
            c->readEOF = YES;
            [self stopReadingForConn:c];
            break;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) break;
        [self closeConnection:c];
        return;
    }

    while (c->readBuf.length > 0 && !c->closed && !c->closeAfterWrite) {
        char method[16], path[128], query[128], etag[64], auth[512];
        BOOL keepAlive = YES;
        size_t consumed = 0;
        mp_http_parse_status_t st = MPTelemetryParseHTTPRequest((const char *)c->readBuf.bytes, c->readBuf.length,
                                                                method, sizeof method,
                                                                path, sizeof path,
                                                                query, sizeof query,
                                                                etag, sizeof etag,
                                                                auth, sizeof auth,
                                                                &keepAlive, &consumed);
        if (st == MPHTTPParseIncomplete) break;
        if (st == MPHTTPParseMalformed) {
            NSData *err = mp_error_body("bad_request");
            [self queueResponseForConn:c status:400 statusText:"Bad Request"
                           contentType:@"application/json; charset=utf-8" etag:NULL
                          extraHeaders:nil body:err headOnly:NO keepAlive:NO];
            return;
        }
        if (consumed > 0 && consumed <= c->readBuf.length) {
            [c->readBuf replaceBytesInRange:NSMakeRange(0, consumed) withBytes:NULL length:0];
        }
        c->keepAliveCount++;
        if (c->keepAliveCount >= MP_HTTP_MAX_KEEPALIVE || c->readEOF) keepAlive = NO;
        [self handleRequestForConn:c method:method path:path query:query ifNoneMatch:etag auth:auth keepAlive:keepAlive];
    }

    if (c->readEOF && !c->closed) {
        if (c->writeBuf.length > c->writeOffset) {
            c->closeAfterWrite = YES;
            [self stopReadingForConn:c];
        } else {
            [self closeConnection:c];
        }
    }
}

- (void)acceptFromListenFD:(int)listenFD {
    for (;;) {
        struct sockaddr_in peer;
        socklen_t slen = sizeof peer;
        int cfd = accept(listenFD, (struct sockaddr *)&peer, &slen);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (peer.sin_family != AF_INET || !MPTelemetryIsAllowedPeerIPv4(ntohl(peer.sin_addr.s_addr)) ||
            _conns.count >= MP_HTTP_MAX_CONNS) {
            close(cfd);
            continue;
        }
        fcntl(cfd, F_SETFD, FD_CLOEXEC);
        int flags = fcntl(cfd, F_GETFL, 0);
        if (flags >= 0) fcntl(cfd, F_SETFL, flags | O_NONBLOCK);
        int one = 1;
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);

        MPHTTPConn *c = [[MPHTTPConn alloc] initWithFD:cfd nowNs:mp_srv_now_ns()];
        [_conns addObject:c];

        __weak __typeof__(self) weakSelf = self;
        dispatch_source_t rSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)cfd, 0, _ioQueue);
        dispatch_source_t wSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)cfd, 0, _ioQueue);
        c->readSrc = rSrc;
        c->writeSrc = wSrc;
        c->writeSuspended = YES;
        c->activeSources = 2;

        dispatch_source_set_event_handler(rSrc, ^{
            MPTelemetryServer *s = weakSelf;
            if (s) [s readAvailableForConn:c];
        });
        dispatch_source_set_event_handler(wSrc, ^{
            MPTelemetryServer *s = weakSelf;
            if (s) [s flushWriteForConn:c];
        });
        dispatch_source_set_cancel_handler(rSrc, ^{
            c->activeSources--;
            if (c->activeSources == 0 && c->fd >= 0) { close(c->fd); c->fd = -1; }
        });
        dispatch_source_set_cancel_handler(wSrc, ^{
            c->activeSources--;
            if (c->activeSources == 0 && c->fd >= 0) { close(c->fd); c->fd = -1; }
        });

        dispatch_resume(rSrc);
    }
}

- (dispatch_source_t)createAcceptSourceForFD:(int)fd meshIP:(nullable NSString *)meshIP {
    __weak __typeof__(self) weakSelf = self;
    dispatch_group_t grp = _listenGroup;
    if (grp) dispatch_group_enter(grp);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, _ioQueue);
    dispatch_source_set_event_handler(src, ^{
        MPTelemetryServer *s = weakSelf;
        if (s) [s acceptFromListenFD:fd];
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
        MPTelemetryServer *s = meshIP ? weakSelf : nil;
        if (s) {
            [s->_closingIPs removeObject:meshIP];
            if (s->_running && [s->_pendingIP isEqualToString:meshIP])
                [s bindTailscaleOnQueueWithIP:meshIP enabled:s->_enableTailscale];
        }
        if (grp) dispatch_group_leave(grp);
    });
    dispatch_resume(src);
    return src;
}

- (BOOL)startOnQueue {
    _running = YES;
    if (_enableLocal && !self.localListening) {
        int fd = mp_make_listener_socket("127.0.0.1", _port);
        if (fd >= 0) {
            dispatch_source_t src = [self createAcceptSourceForFD:fd meshIP:nil];
            os_unfair_lock_lock(&_lock);
            _localAcceptSrc = src;
            os_unfair_lock_unlock(&_lock);
        }
    }
    if (_enableTailscale && !self.tailscaleListening) {
        char tsIP[48] = { 0 };
        os_unfair_lock_lock(&_lock);
        NSString *ip = _tsDict[@"self_ip"];
        os_unfair_lock_unlock(&_lock);
        if (MPDetectTailscaleIPv4(tsIP, sizeof tsIP)) ip = [NSString stringWithUTF8String:tsIP];
        [self bindTailscaleOnQueueWithIP:ip enabled:YES];
    }
    if (!_sweepTimer) {
        _sweepTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _ioQueue);
        __weak __typeof__(self) weakSelf = self;
        dispatch_source_set_event_handler(_sweepTimer, ^{
            MPTelemetryServer *s = weakSelf;
            if (!s) return;
            uint64_t now = mp_srv_now_ns();
            uint64_t cutoff = (uint64_t)MP_HTTP_IDLE_SEC * MP_NS_PER_SEC;
            NSArray<MPHTTPConn *> *snap = [s->_conns allObjects];
            for (MPHTTPConn *c in snap) {
                if (now > c->lastActivityNs && (now - c->lastActivityNs) > cutoff) {
                    [s closeConnection:c];
                }
            }
        });
        uint64_t iv = 5ull * MP_NS_PER_SEC;
        dispatch_source_set_timer(_sweepTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)iv), iv, iv / 5);
        dispatch_resume(_sweepTimer);
    }
    os_unfair_lock_lock(&_lock);
    [self rebuildHealthSlotLocked];
    BOOL listening = _localAcceptSrc != nil || _tsAcceptSrc != nil;
    os_unfair_lock_unlock(&_lock);
    return listening;
}

- (void)bindTailscaleOnQueueWithIP:(nullable NSString *)tsIP enabled:(BOOL)enabled {
    BOOL want = enabled && tsIP.length > 0;
    if (want) {
        struct in_addr addr;
        if (inet_pton(AF_INET, tsIP.UTF8String, &addr) != 1 ||
            (ntohl(addr.s_addr) & 0xFFC00000u) != 0x64400000u) {
            want = NO;
        }
    }

    _pendingIP = nil;
    if (want && [_closingIPs containsObject:tsIP]) {
        _pendingIP = [tsIP copy];
        return;
    }

    os_unfair_lock_lock(&_lock);
    BOOL same = want ? (_tsAcceptSrc && [_tailscaleBoundIP isEqualToString:tsIP]) : !_tsAcceptSrc;
    os_unfair_lock_unlock(&_lock);
    if (same) return;

    // Only _ioQueue changes the listeners. Publish the new source and IP together.
    int fd = want ? mp_make_listener_socket(tsIP.UTF8String, _port) : -1;
    dispatch_source_t next = fd >= 0 ? [self createAcceptSourceForFD:fd meshIP:[tsIP copy]] : nil;
    os_unfair_lock_lock(&_lock);
    dispatch_source_t previous = _tsAcceptSrc;
    if (previous) [_closingIPs addObject:_tailscaleBoundIP];
    _tsAcceptSrc = next;
    _tailscaleBoundIP = next ? [tsIP copy] : @"";
    [self rebuildHealthSlotLocked];
    [self rebuildAllAndMetricsLocked];
    os_unfair_lock_unlock(&_lock);
    if (previous) dispatch_source_cancel(previous);
}

- (BOOL)start {
    __block BOOL ok = NO;
    if (dispatch_get_specific(kMPServerQueueKey) == (__bridge void *)self) {
        ok = [self startOnQueue];
    } else {
        dispatch_sync(_ioQueue, ^{ ok = [self startOnQueue]; });
    }
    return ok;
}

- (void)stopOnQueue {
    _running = NO;
    _pendingIP = nil;
    if (_sweepTimer) { dispatch_source_cancel(_sweepTimer); _sweepTimer = nil; }
    os_unfair_lock_lock(&_lock);
    dispatch_source_t local = _localAcceptSrc, ts = _tsAcceptSrc;
    if (ts) [_closingIPs addObject:_tailscaleBoundIP];
    _localAcceptSrc = nil;
    _tsAcceptSrc = nil;
    _tailscaleBoundIP = @"";
    os_unfair_lock_unlock(&_lock);
    if (local) dispatch_source_cancel(local);
    if (ts) dispatch_source_cancel(ts);
    for (MPHTTPConn *c in [_conns allObjects]) [self closeConnection:c];
}

- (void)stop {
    if (!_ioQueue) return;
    if (dispatch_get_specific(kMPServerQueueKey) == (__bridge void *)self) {
        [self stopOnQueue];
    } else {
        dispatch_sync(_ioQueue, ^{ [self stopOnQueue]; });
        if (_listenGroup) {
            dispatch_group_wait(_listenGroup, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1ull * MP_NS_PER_SEC)));
        }
    }
}

- (void)refreshTailscaleListenerWithIP:(nullable NSString *)tailscaleIP enabled:(BOOL)enabled {
    NSString *ipCopy = [tailscaleIP copy];
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_ioQueue, ^{
        MPTelemetryServer *s = weakSelf;
        if (!s || !s->_running) return;
        s->_enableTailscale = enabled;
        [s bindTailscaleOnQueueWithIP:ipCopy enabled:enabled];
    });
}

- (void)rebindTailscaleListenerWithIP:(nullable NSString *)tailscaleIP {
    NSString *ipCopy = [tailscaleIP copy];
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_ioQueue, ^{
        MPTelemetryServer *s = weakSelf;
        if (!s || !s->_running || !s->_enableTailscale) return;
        [s bindTailscaleOnQueueWithIP:nil enabled:NO];
        [s bindTailscaleOnQueueWithIP:ipCopy enabled:YES];
    });
}

@end
