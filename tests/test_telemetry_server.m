#import <Foundation/Foundation.h>
#import "MPTelemetryServer.h"
#include <arpa/inet.h>
#include <assert.h>
#include <netinet/in.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

static uint32_t ipv4Host(const char *ip) {
    struct in_addr a;
    int parsed = inet_pton(AF_INET, ip, &a);
    assert(parsed == 1);
    return ntohl(a.s_addr);
}

static int connectLoopback(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    assert(fd >= 0);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_len = sizeof addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
    struct timeval tv = { 3, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof addr);
    assert(rc == 0);
    return fd;
}

static NSString *sendHTTP(int fd, NSString *rawReq, int *statusOut, NSString *__strong *etagOut, NSData *__strong *bodyOut) {
    NSData *reqData = [rawReq dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *p = reqData.bytes;
    size_t left = reqData.length;
    while (left > 0) {
        ssize_t w = send(fd, p, left, 0);
        assert(w > 0);
        p += w;
        left -= (size_t)w;
    }

    NSMutableData *buf = [NSMutableData data];
    NSRange sepRange = NSMakeRange(NSNotFound, 0);
    NSData *sep = [NSData dataWithBytes:"\r\n\r\n" length:4];
    for (;;) {
        sepRange = [buf rangeOfData:sep options:0 range:NSMakeRange(0, buf.length)];
        if (sepRange.location != NSNotFound) break;
        uint8_t tmp[4096];
        ssize_t n = recv(fd, tmp, sizeof tmp, 0);
        assert(n > 0);
        [buf appendBytes:tmp length:(NSUInteger)n];
    }

    NSUInteger hdrEnd = sepRange.location + 4;
    NSString *hdrStr = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, sepRange.location)]
                                             encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *lines = [hdrStr componentsSeparatedByString:@"\r\n"];
    int status = 0;
    sscanf(lines[0].UTF8String, "HTTP/1.1 %d", &status);
    if (statusOut) *statusOut = status;

    NSUInteger contentLen = 0;
    NSString *etag = nil;
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *l = lines[i];
        if ([l.lowercaseString hasPrefix:@"content-length:"]) {
            contentLen = (NSUInteger)[[l substringFromIndex:15] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]].integerValue;
        } else if ([l.lowercaseString hasPrefix:@"etag:"]) {
            etag = [[l substringFromIndex:5] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        }
    }
    if (etagOut) *etagOut = etag;

    BOOL isHead = [rawReq hasPrefix:@"HEAD "];
    NSUInteger needTotal = isHead || status == 304 ? hdrEnd : (hdrEnd + contentLen);
    while (buf.length < needTotal) {
        uint8_t tmp[4096];
        ssize_t n = recv(fd, tmp, sizeof tmp, 0);
        assert(n > 0);
        [buf appendBytes:tmp length:(NSUInteger)n];
    }
    NSData *body = (needTotal > hdrEnd) ? [buf subdataWithRange:NSMakeRange(hdrEnd, needTotal - hdrEnd)] : [NSData data];
    if (bodyOut) *bodyOut = body;
    return hdrStr;
}

// A server with no engine snapshot requests a refresh on stale HTTP requests.
// Replace both heap blocks while real clients trigger both callbacks.
static void stressCallbacks(uint16_t port) {
    MPTelemetryServer *server = [[MPTelemetryServer alloc] initWithPort:port
        enableLocal:YES enableTailscale:NO bearerToken:nil];
    dispatch_semaphore_t telemetry = dispatch_semaphore_create(0);
    dispatch_semaphore_t vps = dispatch_semaphore_create(0);
    __block _Atomic int telemetryCalls = 0;
    void (^replace)(int) = ^(int iteration) {
        server.onEnsureFreshTelemetry = ^{
            if (iteration >= 0) {
                atomic_fetch_add(&telemetryCalls, 1);
                dispatch_semaphore_signal(telemetry);
            }
        };
        server.onRequestVpsRefresh = ^{ if (iteration >= 0) dispatch_semaphore_signal(vps); };
    };
    replace(0);
    BOOL started = [server start];
    assert(started);
    dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_group_t clients = dispatch_group_create();
    const int clientCount = 4, requests = 40;
    for (int i = 0; i < clientCount; ++i) {
        dispatch_group_async(clients, workers, ^{
            @autoreleasepool {
                int fd = connectLoopback(port);
                for (int j = 0; j < requests; ++j) {
                    int status = 0;
                    sendHTTP(fd, @"GET /quota?fresh=1 HTTP/1.1\r\nHost: localhost\r\n\r\n", &status, NULL, NULL);
                    assert(status == 200);
                }
                close(fd);
            }
        });
    }
    int changes = 0;
    do {
        @autoreleasepool {
            for (int i = 0; i < 100; ++i) replace(++changes);
        }
    } while (dispatch_group_wait(clients, DISPATCH_TIME_NOW) != 0);
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC);
    long firstT = dispatch_semaphore_wait(telemetry, deadline);
    assert(firstT == 0);
    for (int n = 0; n < clientCount * requests; ++n) {
        long v = dispatch_semaphore_wait(vps, deadline);
        assert(v == 0);
    }
    int tCount = atomic_load(&telemetryCalls);
    assert(tCount >= 1 && tCount <= clientCount * requests);
    dispatch_apply(4, workers, ^(size_t worker) {
        if (worker == 0) {
            for (int i = 0; i < 10; ++i) {
                [server stop];
                BOOL restarted = [server start];
                assert(restarted);
            }
        } else {
            for (int i = 0; i < 10000; ++i) {
                (void)server.localListening;
                BOOL ts = server.tailscaleListening;
                assert(!ts);
            }
        }
    });
    [server stop];
    BOOL stopped = !server.localListening && !server.tailscaleListening;
    assert(stopped);
    printf("PASS concurrent HTTP callbacks (%d vps, %d coalesced telemetry, %d replacements), listener restarts\n",
           clientCount * requests, tCount, changes);
}

static mp_http_parse_status_t parseOnly(const char *req) {
    char m[16], p[128], q[128], etag[64], auth[512];
    BOOL ka = NO;
    size_t consumed = 0;
    return MPTelemetryParseHTTPRequest(req, strlen(req), m, sizeof m, p, sizeof p, q, sizeof q,
                                       etag, sizeof etag, auth, sizeof auth, &ka, &consumed);
}

static NSDictionary *getJSON(int fd, NSString *path, NSString *extra, int *status, NSString *__strong *etag) {
    NSData *body = nil;
    sendHTTP(fd, [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\nHost: 127.0.0.1\r\n%@\r\n", path, extra ?: @""],
             status, etag, &body);
    return body.length ? [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL] : nil;
}

/* Request bodies, bearer scheme, /health isolation, validators and label escaping. */
static void testRequestGuardsAndValidators(uint16_t port) {
    assert(parseOnly("GET /health HTTP/1.1\r\nContent-Length: 0\r\n\r\n") == MPHTTPParseOK);
    assert(parseOnly("GET /health HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello") == MPHTTPParseMalformed);
    assert(parseOnly("GET /health HTTP/1.1\r\ncontent-length: 0, 5\r\n\r\n") == MPHTTPParseMalformed);
    assert(parseOnly("GET /health HTTP/1.1\r\nContent-Length:\r\n\r\n") == MPHTTPParseMalformed);
    assert(parseOnly("HEAD /health HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n") == MPHTTPParseMalformed);
    assert(parseOnly("GET /health HTTP/1.1\r\nContent-Length : 5\r\n\r\n") == MPHTTPParseMalformed);
    assert(parseOnly("GET /health HTTP/1.1\r\nX-A: b\r\n Content-Length: 5\r\n\r\n") == MPHTTPParseMalformed);
    assert(parseOnly("POST /health HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello") == MPHTTPParseOK); /* 405 later */

    MPTelemetryServer *srv = [[MPTelemetryServer alloc] initWithPort:port enableLocal:YES
                                                     enableTailscale:NO bearerToken:@"secret123"];
    __block _Atomic int freshCalls = 0, vpsCalls = 0;
    dispatch_semaphore_t fresh = dispatch_semaphore_create(0), vpsFresh = dispatch_semaphore_create(0);
    srv.onEnsureFreshTelemetry = ^{ atomic_fetch_add(&freshCalls, 1); dispatch_semaphore_signal(fresh); };
    srv.onRequestVpsRefresh = ^{ atomic_fetch_add(&vpsCalls, 1); dispatch_semaphore_signal(vpsFresh); };
    BOOL started = [srv start];
    assert(started);
    NSString *auth = @"Authorization: Bearer secret123\r\n";
    int st = 0;
    NSString *etag = nil;

    /* A request with a body gets one complete 400 and a closed socket: the body is never a second request. */
    int sfd = connectLoopback(port);
    const char *smuggle = "GET /health HTTP/1.1\r\nHost: a\r\nContent-Length: 38\r\n\r\nGET /api/v1/all HTTP/1.1\r\nHost: b\r\n\r\n";
    ssize_t sent = send(sfd, smuggle, strlen(smuggle), 0);
    assert(sent == (ssize_t)strlen(smuggle));
    NSMutableData *raw = [NSMutableData data];
    for (;;) {
        uint8_t tmp[2048];
        ssize_t n = recv(sfd, tmp, sizeof tmp, 0);
        if (n <= 0) break;
        [raw appendBytes:tmp length:(NSUInteger)n];
    }
    close(sfd);
    NSString *reply = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
    BOOL one400 = [reply hasPrefix:@"HTTP/1.1 400 "] && [reply componentsSeparatedByString:@"HTTP/1.1 "].count == 2 &&
        [reply containsString:@"Connection: close"] && [reply hasSuffix:@"{\"ok\":false,\"error\":\"bad_request\"}"];
    assert(one400);

    /* /health answers without a token, is not a client and never asks for fresh telemetry. */
    int fd = connectLoopback(port);
    for (int i = 0; i < 3; i++) {
        getJSON(fd, @"/health?fresh=1", nil, &st, NULL);
        assert(st == 200);
    }
    /* The scheme is required: the bare secret and another scheme are refused, and count as no client either. */
    for (NSString *bad in @[@"", @"Authorization: secret123\r\n", @"Authorization: Basic secret123\r\n",
                            @"Authorization: Bearersecret123\r\n", @"Authorization: Bearer\r\n",
                            @"Authorization: Bearer secret1234\r\n"]) {
        NSDictionary *body = getJSON(fd, @"/api/v1/telemetry", bad, &st, &etag);
        BOOL refused = st == 401 && !etag && [body[@"error"] isEqual:@"unauthorized"];
        assert(refused);
    }
    usleep(50000);
    BOOL idle = ![srv hasRecentClientsWithinSeconds:60] && atomic_load(&freshCalls) == 0;
    assert(idle);
    getJSON(fd, @"/api/v1/telemetry", auth, &st, NULL);
    long asked = dispatch_semaphore_wait(fresh, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    BOOL counted = st == 200 && asked == 0 && [srv hasRecentClientsWithinSeconds:60];
    assert(counted);

    /* A snapshot just published is fresh: no second callback (an unsigned underflow used to ask every time). */
    mp_engine_t *eng = calloc(1, sizeof *eng);
    int initialized = mp_engine_init(eng);
    assert(initialized == 0);
    usleep(30000);
    for (int i = 0; i < 20; i++) {
        [srv updateEngineSnapshot:eng];
        getJSON(fd, @"/api/v1/telemetry", auth, &st, NULL);
        assert(st == 200);
    }
    usleep(30000);
    assert(atomic_load(&freshCalls) == 1);

    /* Only the whole parameter fresh=1 / fresh=true refreshes. */
    for (NSString *q in @[@"fresh=10", @"refresh=1", @"fresh=truely", @"a=fresh=1", @"fresh=0&x=1", @"fresh"]) {
        getJSON(fd, [@"/quota?" stringByAppendingString:q], auth, &st, NULL);
        assert(st == 200);
    }
    usleep(50000);
    assert(atomic_load(&vpsCalls) == 0);
    for (NSString *q in @[@"fresh=1", @"x=2&fresh=true", @"fresh=1&x=2"]) {
        getJSON(fd, [@"/quota?" stringByAppendingString:q], auth, &st, NULL);
        long got = dispatch_semaphore_wait(vpsFresh, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
        assert(st == 200 && got == 0);
    }

    /* 503 carries no ETag and never turns into a 304; the next good snapshot has one again. */
    mp_vps_quota_t vps;
    memset(&vps, 0, sizeof vps);
    vps.node_count = 1;
    vps.nodes[0].valid = true;
    strlcpy(vps.nodes[0].node_id, "a\"b\\c\nd", sizeof vps.nodes[0].node_id);
    [srv updateVpsQuotaSnapshot:&vps];
    getJSON(fd, @"/api/v1/vps", auth, &st, &etag);
    assert(st == 503 && etag == nil);
    getJSON(fd, @"/api/v1/vps", [auth stringByAppendingString:@"If-None-Match: *\r\n"], &st, &etag);
    assert(st == 503 && etag == nil);
    vps.nodes[0].ok = true;
    vps.nodes[0].remaining_gb = 12.5;
    vps.updated_at = 1765868400;
    [srv updateVpsQuotaSnapshot:&vps];
    getJSON(fd, @"/api/v1/vps", auth, &st, &etag);
    assert(st == 200 && etag.length > 0);

    /* Publishing the same data again keeps every ETag. */
    mp_ai_quota_t ai;
    memset(&ai, 0, sizeof ai);
    ai.claude.available = true;
    ai.claude.primary_used_pct = 25;
    ai.claude.updated_at = 1765868400;
    mp_ts_state_t ts;
    memset(&ts, 0, sizeof ts);
    ts.available = true;
    [srv updateAIQuotaSnapshot:&ai];
    [srv updateTailscaleSnapshot:&ts];
    for (NSString *path in @[@"/api/v1/vps", @"/api/v1/ai-quota", @"/api/v1/tailscale", @"/api/v1/all", @"/metrics"]) {
        NSData *body = nil;
        sendHTTP(fd, [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\n%@\r\n", path, auth], &st, &etag, &body);
        assert(st == 200 && etag.length > 0);
        [srv updateVpsQuotaSnapshot:&vps];
        [srv updateAIQuotaSnapshot:&ai];
        [srv updateTailscaleSnapshot:&ts];
        sendHTTP(fd, [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\n%@If-None-Match: %@\r\n\r\n", path, auth, etag],
                 &st, NULL, &body);
        assert(st == 304 && body.length == 0);
    }
    ai.claude.primary_used_pct = 26;
    [srv updateAIQuotaSnapshot:&ai];
    NSString *changed = nil;
    getJSON(fd, @"/api/v1/ai-quota", auth, &st, &changed);
    BOOL moved = st == 200 && changed.length > 0 && ![changed isEqual:etag];
    assert(moved);

    /* A node id cannot break out of its Prometheus label. */
    NSData *metrics = nil;
    sendHTTP(fd, [NSString stringWithFormat:@"GET /metrics HTTP/1.1\r\n%@\r\n", auth], &st, NULL, &metrics);
    NSString *prom = [[NSString alloc] initWithData:metrics encoding:NSUTF8StringEncoding];
    BOOL escaped = [prom containsString:@"macpulse_vps_remaining_gb{node=\"a\\\"b\\\\c\\nd\"} 12.500\n"];
    assert(escaped);

    close(fd);
    [srv stop];
    mp_engine_destroy(eng);
    free(eng);
    puts("PASS request bodies refused, strict Bearer, /health isolated, exact fresh, 200-only ETag, dedupe, label escaping");
}

static NSDictionary *statusJSON(NSString *backend) {
    NSMutableDictionary *d = [@{
        @"Self": @{@"HostName": @"studio", @"DNSName": @"studio.tail.ts.net.", @"TailscaleIPs": @[@"100.100.1.2", @"fd7a::1"]},
        @"Peer": @{@"k1": @{@"HostName": @"mac", @"Online": @YES, @"CurAddr": @"1.2.3.4:41641", @"TailscaleIPs": @[@"100.100.1.3"]},
                   @"k2": @{@"HostName": @"nas", @"Online": @NO, @"TailscaleIPs": @[@"100.100.1.4"]}},
    } mutableCopy];
    if (backend) d[@"BackendState"] = backend;
    return d;
}

static void testTailscaleState(void) {
    mp_ts_state_t st;
    memset(&st, 0, sizeof st);
    for (NSString *off in @[@"Stopped", @"NeedsLogin", @"Starting", @"running", @""]) {
        BOOL parsed = MPTailscaleParseStatusJSON(statusJSON(off), 1000, &st);
        assert(!parsed);
    }
    BOOL missing = MPTailscaleParseStatusJSON(statusJSON(nil), 1000, &st);
    assert(!missing);

    MPTailscaleApplyStatus(statusJSON(@"Running"), 1000, "100.100.1.2", &st);
    BOOL up = st.available && !st.from_cache && st.online_peers == 1 && st.total_peers == 2 && st.updated_at == 1000 &&
        strcmp(st.self_ip, "100.100.1.2") == 0 && strcmp(st.self_dns, "studio.tail.ts.net") == 0 && !st.error_msg[0];
    assert(up);
    mp_ts_state_t live = st;

    /* CLI failure with the interface up: peers stay, marked as old. */
    MPTailscaleApplyStatus(nil, 2000, "100.100.1.9", &st);
    BOOL degraded = st.available && st.from_cache && st.online_peers == 1 && st.updated_at == 1000 &&
        strcmp(st.self_ip, "100.100.1.9") == 0 && st.error_msg[0];
    assert(degraded);
    MPTailscaleApplyStatus(@{@"BackendState": @"Running"}, 2000, "100.100.1.9", &st);
    assert(st.available && st.online_peers == 1 && st.error_msg[0]);

    /* Interface gone: nothing to bind to, nobody online. */
    MPTailscaleApplyStatus(nil, 2000, "", &st);
    BOOL gone = !st.available && !st.self_ip[0] && st.online_peers == 0 && st.peer_count == 0 &&
        strcmp(st.self_name, "studio") == 0 && st.error_msg[0];
    assert(gone);

    /* A stopped client clears the address even while its interface lingers, and comes back clean. */
    st = live;
    MPTailscaleApplyStatus(statusJSON(@"Stopped"), 2000, "100.100.1.2", &st);
    BOOL stopped = !st.available && !st.self_ip[0] && strcmp(st.error_msg, "Tailscale 未连接") == 0;
    assert(stopped);
    MPTailscaleApplyStatus(statusJSON(@"Running"), 3000, "100.100.1.2", &st);
    assert(st.available && st.self_ip[0] && !st.error_msg[0] && st.updated_at == 3000);
    puts("PASS Tailscale BackendState, CLI failure and disconnect states");
}

/* The cache is read off the main thread, refuses links, and publishes to the hub before the main thread. */
static void testTailscaleCache(void) {
    char home[] = "/tmp/macpulse-ts-test.XXXXXX";
    char *made = mkdtemp(home);
    assert(made);
    setenv("CFFIXED_USER_HOME", home, 1);
    setenv("HOME", home, 1);
    NSString *dir = [@(home) stringByAppendingPathComponent:@".cache/macpulse"];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *cache = [dir stringByAppendingPathComponent:@"tailscale_cache.json"];
    NSData *json = [NSJSONSerialization dataWithJSONObject:statusJSON(@"Running") options:0 error:NULL];
    NSString *real = [dir stringByAppendingPathComponent:@"real.json"];
    BOOL wrote = [json writeToFile:real atomically:NO];
    assert(wrote);
    char local[48];
    BOOL meshUp = MPDetectTailscaleIPv4(local, sizeof local);

    for (int linked = 1; linked >= 0; linked--) {
        unlink(cache.fileSystemRepresentation);
        int placed = linked ? symlink(real.fileSystemRepresentation, cache.fileSystemRepresentation)
                            : rename(real.fileSystemRepresentation, cache.fileSystemRepresentation);
        assert(placed == 0);
        MPTailscaleMonitor *m = [[MPTailscaleMonitor alloc] init];
        __block int background = 0, ui = 0;
        __block mp_ts_state_t seen;
        dispatch_semaphore_t published = dispatch_semaphore_create(0);
        m.onBackgroundUpdate = ^(const mp_ts_state_t *s) {
            assert(!NSThread.isMainThread);
            background++;
            seen = *s;
            dispatch_semaphore_signal(published);
        };
        m.onUpdate = ^(const mp_ts_state_t *s) {
            assert(NSThread.isMainThread && s == m.state);
            ui++;
        };
        [m loadCachedAsync];
        assert(!m.state->self_name[0]); /* nothing was read on this thread */
        long got = dispatch_semaphore_wait(published, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        assert(got == 0);
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:5];
        while (!ui && until.timeIntervalSinceNow > 0)
            [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        BOOL loaded = ui == 1 && background == 1 && memcmp(&seen, m.state, sizeof seen) == 0 &&
            (linked ? !seen.available && !seen.self_name[0]
                    : seen.available == meshUp && seen.from_cache && strcmp(seen.self_name, "studio") == 0) &&
            strcmp(seen.self_ip, meshUp ? local : "") == 0;
        assert(loaded);
        m.onUpdate = nil;
    }
    [fm removeItemAtPath:@(home) error:NULL];
    puts("PASS Tailscale cache loads off main, refuses links and never revives an old address");
}

/* Rebinding on the same address goes through a closed socket. Needs a live mesh interface. */
static void testTailscaleRebind(uint16_t port) {
    char ip[48];
    if (!MPDetectTailscaleIPv4(ip, sizeof ip)) {
        puts("SKIP Tailscale rebind: no 100.64.0.0/10 interface");
        return;
    }
    MPTelemetryServer *srv = [[MPTelemetryServer alloc] initWithPort:port enableLocal:NO enableTailscale:YES
                                                         bearerToken:NSUUID.UUID.UUIDString];
    BOOL started = [srv start];
    assert(started && srv.tailscaleListening);
    NSString *addr = @(ip);
    for (int i = 0; i < 20; i++) {
        [srv rebindTailscaleListenerWithIP:addr];
        if (i % 2) [srv refreshTailscaleListenerWithIP:addr enabled:YES]; /* a poll landing mid-rebind */
    }
    for (int i = 0; i < 200 && !srv.tailscaleListening; i++) usleep(10000);
    usleep(50000);
    BOOL back = srv.tailscaleListening && [srv.tailscaleBoundIP isEqual:addr];
    assert(back);
    [srv refreshTailscaleListenerWithIP:@"" enabled:YES]; /* disconnected */
    for (int i = 0; i < 200 && srv.tailscaleListening; i++) usleep(10000);
    assert(!srv.tailscaleListening && srv.tailscaleBoundIP.length == 0);
    [srv rebindTailscaleListenerWithIP:addr]; /* reconnected */
    for (int i = 0; i < 200 && !srv.tailscaleListening; i++) usleep(10000);
    assert(srv.tailscaleListening);
    [srv refreshTailscaleListenerWithIP:addr enabled:NO];
    [srv rebindTailscaleListenerWithIP:addr];
    usleep(100000);
    assert(!srv.tailscaleListening); /* switched off stays off */
    [srv stop];
    puts("PASS Tailscale listener rebinds on the same address, follows disconnect and stays off when disabled");
}

static void testHTTPFixesAndCoalescing(uint16_t port) {
    /* Parser Connection: comma-separated token matching */
    char m[16], p[128], q[128], etag[64], auth[512];
    BOOL ka = YES;
    size_t consumed = 0;
    const char *c1 = "GET /health HTTP/1.1\r\nConnection: keep-alive, Close\r\n\r\n";
    mp_http_parse_status_t st1 = MPTelemetryParseHTTPRequest(c1, strlen(c1), m, sizeof m, p, sizeof p, q, sizeof q,
                                                             etag, sizeof etag, auth, sizeof auth, &ka, &consumed);
    assert(st1 == MPHTTPParseOK && !ka);
    const char *c2 = "GET /health HTTP/1.1\r\nConnection: x-close, upgrade\r\n\r\n";
    mp_http_parse_status_t st2 = MPTelemetryParseHTTPRequest(c2, strlen(c2), m, sizeof m, p, sizeof p, q, sizeof q,
                                                             etag, sizeof etag, auth, sizeof auth, &ka, &consumed);
    assert(st2 == MPHTTPParseOK && ka);
    const char *c3 = "GET /health HTTP/1.0\r\nConnection: foo, Keep-Alive\r\n\r\n";
    mp_http_parse_status_t st3 = MPTelemetryParseHTTPRequest(c3, strlen(c3), m, sizeof m, p, sizeof p, q, sizeof q,
                                                             etag, sizeof etag, auth, sizeof auth, &ka, &consumed);
    assert(st3 == MPHTTPParseOK && ka);

    /* Long bearer token (> 256 bytes, fits in auth[512]) */
    NSMutableString *longTok = [NSMutableString stringWithCapacity:360];
    for (int i = 0; i < 36; i++) [longTok appendString:@"0123456789"];
    MPTelemetryServer *srv = [[MPTelemetryServer alloc] initWithPort:port
                                                         enableLocal:YES
                                                     enableTailscale:NO
                                                         bearerToken:longTok];
    BOOL srvStarted = [srv start];
    assert(srvStarted);

    /* /api/v1/tailscale exposes "error" */
    mp_ts_state_t ts;
    memset(&ts, 0, sizeof ts);
    ts.available = false;
    strlcpy(ts.error_msg, "Tailscale 状态不可用", sizeof ts.error_msg);
    [srv updateTailscaleSnapshot:&ts];

    int fd = connectLoopback(port);
    int st = 0;
    NSString *et = nil;
    NSData *body = nil;
    NSString *authReq = [NSString stringWithFormat:@"GET /api/v1/tailscale HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer %@\r\n\r\n", longTok];
    sendHTTP(fd, authReq, &st, &et, &body);
    assert(st == 200);
    NSDictionary *tsd = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    BOOL tsErrOK = [tsd[@"error"] isEqualToString:@"Tailscale 状态不可用"];
    assert(tsErrOK);

    /* 304 Not Modified omits Content-Length */
    sendHTTP(fd, @"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &et, &body);
    assert(st == 200 && et.length > 0);
    NSString *hdr304 = sendHTTP(fd, [NSString stringWithFormat:@"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-None-Match: %@\r\n\r\n", et],
                                &st, NULL, &body);
    assert(st == 304 && body.length == 0);
    BOOL noCL = ![hdr304.lowercaseString containsString:@"content-length:"];
    assert(noCL);
    close(fd);

    /* TCP half-close: send complete request and immediately SHUT_WR */
    int hfd = connectLoopback(port);
    const char *halfReq = "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    ssize_t hw = send(hfd, halfReq, strlen(halfReq), 0);
    assert(hw == (ssize_t)strlen(halfReq));
    int shutRc = shutdown(hfd, SHUT_WR);
    assert(shutRc == 0);
    NSMutableData *halfResp = [NSMutableData data];
    for (;;) {
        uint8_t tmp[4096];
        ssize_t n = recv(hfd, tmp, sizeof tmp, 0);
        if (n == 0) break;
        assert(n > 0);
        [halfResp appendBytes:tmp length:(NSUInteger)n];
    }
    close(hfd);
    NSString *halfStr = [[NSString alloc] initWithData:halfResp encoding:NSUTF8StringEncoding];
    BOOL halfOK = [halfStr hasPrefix:@"HTTP/1.1 200 OK\r\n"] && [halfStr containsString:@"Connection: close\r\n"];
    assert(halfOK);

    /* Oversized headers in chunks -> single 431 response, no duplicate 431 corruption */
    int ofd = connectLoopback(port);
    NSMutableData *giant = [NSMutableData dataWithBytes:"GET /health HTTP/1.1\r\nX-Big: " length:29];
    uint8_t pad[5000];
    memset(pad, 'A', sizeof pad);
    [giant appendBytes:pad length:sizeof pad];
    ssize_t gw = send(ofd, giant.bytes, giant.length, 0);
    assert(gw > 0);
    usleep(20000);
    (void)send(ofd, pad, sizeof pad, 0);
    (void)send(ofd, pad, sizeof pad, 0);
    NSMutableData *errResp = [NSMutableData data];
    for (;;) {
        uint8_t tmp[4096];
        ssize_t n = recv(ofd, tmp, sizeof tmp, 0);
        if (n <= 0) break;
        [errResp appendBytes:tmp length:(NSUInteger)n];
    }
    close(ofd);
    NSString *errStr = [[NSString alloc] initWithData:errResp encoding:NSUTF8StringEncoding];
    NSArray *parts431 = [errStr componentsSeparatedByString:@"HTTP/1.1 431 "];
    BOOL single431 = [errStr hasPrefix:@"HTTP/1.1 431 "] && parts431.count == 2;
    assert(single431);

    /* Coalescing concurrent onEnsureFreshTelemetry invocations */
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    __block _Atomic int freshCount = 0;
    srv.onEnsureFreshTelemetry = ^{
        int n = atomic_fetch_add(&freshCount, 1) + 1;
        dispatch_semaphore_signal(entered);
        if (n == 1) dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        dispatch_semaphore_signal(finished);
    };
    dispatch_queue_t qWork = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_group_t grp = dispatch_group_create();
    for (int i = 0; i < 5; i++) {
        dispatch_group_async(grp, qWork, ^{
            int cfd = connectLoopback(port);
            int code = 0;
            sendHTTP(cfd, authReq, &code, NULL, NULL);
            assert(code == 200);
            close(cfd);
        });
    }
    long w1 = dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    long w2 = dispatch_group_wait(grp, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    assert(w1 == 0 && w2 == 0 && atomic_load(&freshCount) == 1);
    dispatch_semaphore_signal(release);
    long w3 = dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    assert(w3 == 0);
    usleep(30000); /* allow @finally atomic_store(false) to complete */

    /* After first finishes, a subsequent request triggers a 2nd invocation */
    int cfd2 = connectLoopback(port);
    sendHTTP(cfd2, authReq, &st, NULL, NULL);
    assert(st == 200);
    close(cfd2);
    long w4 = dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    assert(w4 == 0 && atomic_load(&freshCount) == 2);

    [srv stop];
    puts("PASS HTTP half-close, single 431, 304 no Content-Length, Connection tokens, 512B auth, tailscale error, fresh coalescing");
}

int main(void) {
    @autoreleasepool {
        /* 1. ACL tests */
        const char *peers[] = {"127.0.0.1", "127.0.1.2", "100.64.0.1", "100.64.75.107",
                               "100.127.255.254", "100.63.255.254", "100.128.0.1", "192.168.1.50", "8.8.8.8"};
        for (size_t i = 0; i < sizeof peers / sizeof peers[0]; ++i) {
            BOOL allowed = MPTelemetryIsAllowedPeerIPv4(ipv4Host(peers[i]));
            assert(allowed == (i < 5));
        }

        /* 2. Parser tests */
        char m[16], p[128], q[128], etag[64], auth[128];
        BOOL ka = NO;
        size_t consumed = 0;
        const char *req1 = "GET /api/v1/vps?fresh=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-None-Match: \"v7\"\r\nAuthorization: Bearer sec\r\n\r\n";
        mp_http_parse_status_t parsed = MPTelemetryParseHTTPRequest(req1, strlen(req1), m, sizeof m, p, sizeof p, q, sizeof q,
                                           etag, sizeof etag, auth, sizeof auth, &ka, &consumed);
        assert(parsed == MPHTTPParseOK);
        BOOL pathOK = strcmp(m, "GET") == 0 && strcmp(p, "/api/v1/vps") == 0 && strcmp(q, "fresh=1") == 0;
        assert(pathOK);
        BOOL headersOK = strcmp(etag, "\"v7\"") == 0 && strcmp(auth, "Bearer sec") == 0 && ka && consumed == strlen(req1);
        assert(headersOK);

        /* 3. Live loopback server: Keep-Alive, ETag 304, HEAD, 405, /metrics, /api/v1/all */
        MPTelemetryServer *srv = nil;
        uint16_t port = 0;
        for (uint16_t cand = 19891; cand <= 19899; cand++) {
            MPTelemetryServer *trySrv = [[MPTelemetryServer alloc] initWithPort:cand
                                                                    enableLocal:YES
                                                                enableTailscale:NO
                                                                    bearerToken:nil];
            if ([trySrv start] && trySrv.localListening) {
                srv = trySrv;
                port = cand;
                break;
            }
            [trySrv stop];
        }
        assert(srv && port > 0);

        mp_engine_t eng;
        int initialized = mp_engine_init(&eng);
        assert(initialized == 0);
        eng.hardware = (mp_hardware_t){
            .gpu_available=true, .gpu_util_pct=67.5f, .gpu_alloc_bytes=6442450944ULL,
            .nvme_available=true, .nvme_read_bps=7012345678ULL, .nvme_write_bps=1234567,
            .footprint_available=true, .top_proc_phys_footprint=9123456789ULL,
        };
        eng.mem.swapin_pages_per_sec = 321.46f;
        eng.mem.swapout_pages_per_sec = 12;
        eng.mem.swap_thrashing = true;
        eng.mem.swap_stale_info = false;
        eng.clusters = (mp_clusters_t){ .e_core_count=3, .p_core_count=4, .s_core_count=2, .cluster_count=3, .has_s_cluster=true,
            .valid=true, .e_core_pct=12.34f, .p_core_pct=56.78f, .s_core_pct=90 };
        eng.apfs = (mp_apfs_sys_t){ .valid=true, .partial=true, .preboot_bytes=18000000000ULL, .vm_bytes=24576 };
        eng.volume_count = 1;
        eng.volumes[0].is_system_root = true;
        eng.volumes[0].status = MP_HEALTH_CRITICAL;
        eng.mem.pressure = MP_PRESSURE_NORMAL;
        eng.mem.used_bytes = eng.mem.total_bytes / 4;
        eng.cpu.total_pct = 5;
        eng.thermal = MP_THERMAL_NOMINAL;
        eng.mem.headroom_pct = 80;
        [srv updateEngineSnapshot:&eng];

        mp_ai_quota_t ai;
        memset(&ai, 0, sizeof ai);
        ai.claude.available = true;
        ai.claude.primary_used_pct = 25.0f;
        strlcpy(ai.claude.plan_label, "Ultra", sizeof ai.claude.plan_label);
        ai.codex = (mp_provider_quota_t){.available=true, .primary_used_pct=12.5f};
        ai.agy_gemini = (mp_provider_quota_t){
            .available=true, .primary_used_pct=11, .primary_window_mins=300,
            .has_secondary=true, .secondary_used_pct=18.4f, .secondary_window_mins=10080,
        };
        ai.agy_3p = (mp_provider_quota_t){.available=true, .primary_used_pct=0};
        strlcpy(ai.agy_3p.account_id, "private-id", sizeof ai.agy_3p.account_id);
        [srv updateAIQuotaSnapshot:&ai];

        mp_vps_quota_t vps;
        memset(&vps, 0, sizeof vps);
        vps.node_count = 1;
        vps.has_summary = true;
        vps.total_quota_gb = 2000.0;
        vps.total_remaining_gb = 1200.0;
        vps.total_pct_remaining = 60.0f;
        vps.nodes[0].valid = true;
        vps.nodes[0].ok = true;
        strlcpy(vps.nodes[0].node_id, "vps-us-la", sizeof vps.nodes[0].node_id);
        vps.nodes[0].monthly_quota_gb = 2000.0;
        vps.nodes[0].remaining_gb = 1200.0;
        vps.nodes[0].pct_remaining = 60.0f;
        [srv updateVpsQuotaSnapshot:&vps];

        mp_ts_state_t ts;
        memset(&ts, 0, sizeof ts);
        ts.available = true;
        ts.total_peers = 3;
        ts.online_peers = 2;
        strlcpy(ts.self_ip, "100.64.75.107", sizeof ts.self_ip);
        [srv updateTailscaleSnapshot:&ts];

        dispatch_semaphore_t refreshed = dispatch_semaphore_create(0);
        srv.onRequestVpsRefresh = ^{ dispatch_semaphore_signal(refreshed); };

        int fd = connectLoopback(port);
        int st = 0;
        NSString *etag1 = nil;
        NSData *body1 = nil;

        sendHTTP(fd, @"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        assert(st == 200 && etag1.length > 0);
        NSDictionary *hd = [NSJSONSerialization JSONObjectWithData:body1 options:0 error:NULL];
#ifndef MP_APP_VERSION
#define MP_APP_VERSION "5.0.1"
#endif
        BOOL healthOK = [hd[@"ok"] boolValue] && [hd[@"port"] integerValue] == port &&
                        [hd[@"version"] isEqual:@MP_APP_VERSION];
        assert(healthOK);

        /* Same Keep-Alive socket -> ETag 304 */
        NSString *etag2 = nil;
        NSData *body2 = nil;
        sendHTTP(fd, [NSString stringWithFormat:@"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nIf-None-Match: %@\r\n\r\n", etag1], &st, &etag2, &body2);
        assert(st == 304 && body2.length == 0);

        /* /api/v1/all */
        sendHTTP(fd, @"GET /api/v1/all HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        assert(st == 200);
        NSDictionary *allD = [NSJSONSerialization JSONObjectWithData:body1 options:0 error:NULL];
        BOOL allOK = [allD[@"telemetry"][@"ok"] boolValue] && [allD[@"ai_quota"][@"ok"] boolValue];
        assert(allOK);
        BOOL meshOK = [allD[@"vps"][@"partial_ok"] boolValue] && [allD[@"tailscale"][@"online_peers"] intValue] == 2;
        assert(meshOK);

        sendHTTP(fd, @"GET /api/v1/telemetry HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        NSDictionary *tel = [NSJSONSerialization JSONObjectWithData:body1 options:0 error:NULL];
        BOOL mirrored = st == 200 && [tel isEqual:allD[@"telemetry"]] && tel[@"cpu"] && tel[@"network"] &&
            tel[@"memory"] && tel[@"volumes"] && tel[@"battery"] && tel[@"health"] && tel[@"root_avail_bytes"] &&
            [tel[@"gpu"][@"available"] boolValue] && [tel[@"gpu"][@"util_pct"] isEqual:@67.5] &&
            [tel[@"gpu"][@"alloc_bytes"] isEqual:@6442450944ULL] && [tel[@"nvme"][@"available"] boolValue] &&
            [tel[@"nvme"][@"read_bps"] isEqual:@7012345678ULL] && [tel[@"nvme"][@"write_bps"] isEqual:@1234567] &&
            [tel[@"footprint_available"] boolValue] && [tel[@"top_proc_phys_footprint"] isEqual:@9123456789ULL];
        assert(mirrored);
        NSDictionary *mem = tel[@"memory"];
        BOOL paging = [mem[@"swapin_pages_per_sec"] isEqual:@321.5] && [mem[@"swapout_pages_per_sec"] isEqual:@12] &&
            [mem[@"swap_thrashing"] boolValue] && mem[@"swap_stale_info"] && ![mem[@"swap_stale_info"] boolValue];
        assert(paging);

        NSDictionary *cl = tel[@"cpu"][@"clusters"], *apfs = tel[@"apfs_system"], *health = tel[@"health"];
        BOOL clustersOK = [cl isEqual:@{@"cluster_count": @3, @"has_s_cluster": @YES, @"available": @YES,
            @"e_core_count": @3, @"p_core_count": @4, @"s_core_count": @2,
            @"e_core_pct": @12.3, @"p_core_pct": @56.8, @"s_core_pct": @90}];
        assert(clustersOK);
        BOOL apfsOK = [apfs isEqual:@{@"available": @YES, @"partial": @YES, @"preboot_bytes": @18000000000ULL,
                                      @"update_bytes": @0, @"vm_bytes": @24576}];
        assert(apfsOK);
        BOOL issuesOK = [health[@"level"] isEqual:@2] && [health[@"title"] isEqual:@"主盘空间不足"] &&
            [health[@"issue_count"] isEqual:@3] && [health[@"critical"] isEqual:@[@"disk"]] &&
            [health[@"warning"] isEqual:@[@"swap", @"preboot"]] &&
            [health[@"crit_mask"] isEqual:@(MP_ISSUE_DISK)] && [health[@"warn_mask"] isEqual:@(MP_ISSUE_SWAP | MP_ISSUE_PREBOOT)];
        assert(issuesOK);

        sendHTTP(fd, @"GET /api/v1/ai-quota HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        NSDictionary *quota = [NSJSONSerialization JSONObjectWithData:body1 options:0 error:NULL];
        BOOL poolsOK = st == 200 && [quota isEqual:allD[@"ai_quota"]] &&
            [quota[@"claude"][@"primary_used_pct"] isEqual:@25] && [quota[@"codex"][@"primary_used_pct"] isEqual:@12.5] &&
            [quota[@"agy_gemini"][@"primary_used_pct"] isEqual:@11] &&
            [quota[@"agy_gemini"][@"secondary_used_pct"] isEqual:@18.4] &&
            [quota[@"agy_claude_gpt"][@"primary_remaining_pct"] isEqual:@100] &&
            [quota[@"agy_claude_gpt"][@"primary_resets_at"] isEqual:@0] && !quota[@"agy_claude_gpt"][@"account_id"];
        assert(poolsOK);

        /* /metrics */
        sendHTTP(fd, @"GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        assert(st == 200);
        NSString *prom = [[NSString alloc] initWithData:body1 encoding:NSUTF8StringEncoding];
        BOOL metricsOK = [prom containsString:@"macpulse_cpu_total_pct"] && [prom containsString:@"macpulse_vps_remaining_gb"];
        assert(metricsOK);
        for (NSString *line in @[@"macpulse_gpu_util_pct 67.50", @"macpulse_gpu_alloc_bytes 6442450944",
                @"macpulse_nvme_read_bps 7012345678", @"macpulse_nvme_write_bps 1234567",
                @"macpulse_top_proc_phys_footprint_bytes 9123456789",
                @"macpulse_cpu_cluster_pct{cluster=\"e\"} 12.34", @"macpulse_cpu_cluster_pct{cluster=\"p\"} 56.78",
                @"macpulse_cpu_cluster_pct{cluster=\"s\"} 90.00", @"macpulse_cpu_cluster_cores{cluster=\"s\"} 2",
                @"macpulse_health_level 2", @"macpulse_health_issue_count 3", @"macpulse_preboot_bytes 18000000000",
                @"macpulse_ai_used_pct{provider=\"claude\"} 25.00", @"macpulse_ai_used_pct{provider=\"codex\"} 12.50",
                @"macpulse_ai_used_pct{provider=\"agy_gemini\"} 11.00",
                @"macpulse_ai_secondary_used_pct{provider=\"agy_gemini\"} 18.40",
                @"macpulse_ai_used_pct{provider=\"agy_claude_gpt\"} 0.00"]) {
            BOOL found = [prom containsString:[line stringByAppendingString:@"\n"]];
            assert(found);
        }
        for (unsigned mask = 0; mask < 16; mask++) {
            ai.claude.available = mask & 1;
            ai.codex.available = mask & 2;
            ai.agy_gemini.available = mask & 4;
            ai.agy_3p.available = mask & 8;
            [srv updateAIQuotaSnapshot:&ai];
            sendHTTP(fd, @"GET /api/v1/ai-quota HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
            quota = [NSJSONSerialization JSONObjectWithData:body1 options:0 error:NULL];
            BOOL aggregate = st == 200 && [quota[@"ok"] isEqual:@(mask != 0)];
            assert(aggregate);
        }
        eng.hardware.gpu_available = eng.hardware.nvme_available = eng.hardware.footprint_available = false;
        /* A two-cluster chip never mentions a Super cluster, an unread one claims no load. */
        eng.clusters = (mp_clusters_t){ .e_core_count=6, .p_core_count=4, .cluster_count=2 };
        eng.apfs = (mp_apfs_sys_t){ .partial=true };
        [srv updateEngineSnapshot:&eng];
        sendHTTP(fd, @"GET /api/v1/telemetry HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        tel = [NSJSONSerialization JSONObjectWithData:body1 options:0 error:NULL];
        BOOL two = [tel[@"cpu"][@"clusters"] isEqual:@{@"cluster_count": @2, @"has_s_cluster": @NO, @"available": @NO,
            @"e_core_count": @6, @"p_core_count": @4}] && [tel[@"apfs_system"][@"available"] isEqual:@NO] &&
            [tel[@"health"][@"issue_count"] isEqual:@2];
        assert(two);
        sendHTTP(fd, @"GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        prom = [[NSString alloc] initWithData:body1 encoding:NSUTF8StringEncoding];
        BOOL unavailable = [prom containsString:@"macpulse_gpu_available 0\n"] &&
            ![prom containsString:@"macpulse_gpu_util_pct"] && ![prom containsString:@"macpulse_nvme_read_bps"] &&
            ![prom containsString:@"macpulse_top_proc_phys_footprint_bytes"] &&
            ![prom containsString:@"macpulse_cpu_cluster_pct"] && ![prom containsString:@"cluster=\"s\""] &&
            [prom containsString:@"macpulse_cpu_cluster_cores{cluster=\"e\"} 6\n"] && ![prom containsString:@"macpulse_preboot_bytes"];
        assert(unavailable);
        puts("PASS E1/E2 /telemetry, /all, /metrics GPU NVMe footprint 64-bit, /ai-quota 4 pools ok masks=16/16");

        /* HEAD /api/v1/telemetry */
        sendHTTP(fd, @"HEAD /api/v1/telemetry HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        assert(st == 200 && body1.length == 0);

        /* /quota?fresh=1 triggers onRequestVpsRefresh */
        NSString *hdr = sendHTTP(fd, @"GET /quota?fresh=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        BOOL refreshing = st == 200 && [hdr containsString:@"X-MacPulse-Refreshing: 1"];
        assert(refreshing);
        long waited = dispatch_semaphore_wait(refreshed, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
        assert(waited == 0);
        long extra = dispatch_semaphore_wait(refreshed, DISPATCH_TIME_NOW);
        assert(extra != 0);

        /* POST -> 405 */
        sendHTTP(fd, @"POST /api/v1/all HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        assert(st == 405);
        close(fd);
        [srv stop];

        /* 4. Bearer token enforcement */
        MPTelemetryServer *authSrv = [[MPTelemetryServer alloc] initWithPort:port enableLocal:YES enableTailscale:NO bearerToken:@"secret123"];
        BOOL started = [authSrv start];
        assert(started);
        int afd = connectLoopback(port);
        sendHTTP(afd, @"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        assert(st == 200); /* /health stays unauthenticated for liveness probes */
        sendHTTP(afd, @"GET /api/v1/telemetry HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", &st, &etag1, &body1);
        assert(st == 401);
        sendHTTP(afd, @"GET /api/v1/telemetry HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret123\r\n\r\n", &st, &etag1, &body1);
        assert(st == 200);
        close(afd);
        [authSrv stop];
        mp_engine_destroy(&eng);
        testHTTPFixesAndCoalescing(port);
        testRequestGuardsAndValidators(port);
        testTailscaleState();
        testTailscaleRebind(port);
        testTailscaleCache();
        stressCallbacks(port);

        NSLog(@"PASS 12 telemetry server ACL, HTTP/1.1 Keep-Alive, ETag 304, Prometheus, and auth cases");
    }
    return 0;
}
