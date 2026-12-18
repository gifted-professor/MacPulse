#import <Foundation/Foundation.h>
#import "MPVpsMonitor.h"
#include <arpa/inet.h>
#include <assert.h>
#include <math.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

static NSDictionary *makeFullPayload(int64_t ts) {
    return @{
        @"schema_version": @"v1.0",
        @"ok": @YES,
        @"partial_ok": @YES,
        @"generated_ts": @(ts),
        @"host_filter": [NSNull null],
        @"summary": @{
            @"total_quota_gb": @6000.0,
            @"total_used_gb": @1059.14,
            @"total_remaining_gb": @4940.86,
            @"total_pct_remaining": @82.35,
            @"today_used_gb": @59.925,
            @"last_24h_used_gb": @129.608,
        },
        @"nodes": @[
            @{
                @"id": @"vps-us-la",
                @"label": @"美西 AI 专线 (2TB)",
                @"role": @"ai",
                @"ok": @YES,
                @"error": [NSNull null],
                @"billing": @{ @"next_reset": @"2027-01-10", @"days_left": @26.86 },
                @"quota": @{
                    @"monthly_quota_gb": @2000.0,
                    @"used_gb": @807.88,
                    @"remaining_gb": @1192.12,
                    @"pct_used": @40.39,
                    @"pct_remaining": @59.61,
                },
                @"realtime": @{
                    @"today_used_gb": @19.7,
                    @"last_24h_used_gb": @60.2,
                    @"recent_5m_mbps": @28.5,
                    @"est_days_until_exhausted": @19.8,
                },
            },
            @{
                @"id": @"vps-us-bulk",
                @"label": @"美西大流量机 (4TB)",
                @"role": @"bulk",
                @"ok": @YES,
                @"error": [NSNull null],
                @"billing": @{ @"next_reset": @"2027-01-12", @"days_left": @28.86 },
                @"quota": @{
                    @"monthly_quota_gb": @4000.0,
                    @"used_gb": @251.26,
                    @"remaining_gb": @3748.74,
                    @"pct_used": @6.28,
                    @"pct_remaining": @93.72,
                },
                @"realtime": @{
                    @"today_used_gb": @40.225,
                    @"last_24h_used_gb": @69.408,
                    @"recent_5m_mbps": @0.2,
                    @"est_days_until_exhausted": @54.0,
                },
            },
        ],
    };
}

static void writePolicy(NSString *path, NSDictionary *policy) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:policy options:0 error:NULL];
    BOOL wrote = [data writeToFile:path atomically:YES];
    assert(wrote);
}

static void testScriptPath(NSString *policy) {
    /* The argument domain is in memory only, so no preference file is written. */
    NSUserDefaults *ud = [[NSUserDefaults alloc] init];
    void (^set)(NSDictionary *) = ^(NSDictionary *values) {
        [ud setVolatileDomain:values forName:NSArgumentDomain];
    };
    NSDictionary *blank = @{ @"vpsScriptPath": @"", @"vpsQuotaScriptPath": @"" };
    NSString *missing = [policy stringByAppendingString:@".missing"];
    set(blank);
    NSString *got = MPVpsResolveScriptPath(@{}, ud, missing);
    assert(got == nil);

    writePolicy(policy, @{ @"vps_script": @"~/bin/policy.sh" });
    got = MPVpsResolveScriptPath(@{}, ud, policy);
    BOOL ok = [got isEqualToString:[NSHomeDirectory() stringByAppendingPathComponent:@"bin/policy.sh"]];
    assert(ok);
    set(@{ @"vpsScriptPath": @"", @"vpsQuotaScriptPath": @"/opt/older.sh" });
    ok = [MPVpsResolveScriptPath(@{}, ud, policy) isEqualToString:@"/opt/older.sh"];
    assert(ok);
    set(@{ @"vpsScriptPath": @" /opt/defaults.sh\n", @"vpsQuotaScriptPath": @"/opt/older.sh" });
    ok = [MPVpsResolveScriptPath(@{}, ud, policy) isEqualToString:@"/opt/defaults.sh"];
    assert(ok);
    ok = [MPVpsResolveScriptPath(@{ @"MACPULSE_VPS_SCRIPT": @"/opt/env.sh" }, ud, policy) isEqualToString:@"/opt/env.sh"];
    assert(ok);
    ok = [MPVpsResolveScriptPath(@{ @"MACPULSE_VPS_SCRIPT": @"bin/relative.sh" }, ud, policy) isEqualToString:@"/opt/defaults.sh"];
    assert(ok);

    set(blank);
    for (id bad in @[@"relative.sh", @42, @"", [NSNull null], @[@"/opt/x.sh"], [NSString stringWithFormat:@"/opt/a%Cb", (unichar)0]]) {
        writePolicy(policy, @{ @"vps_script": bad });
        got = MPVpsResolveScriptPath(@{}, ud, policy);
        assert(got == nil);
    }
    writePolicy(policy, @{ @"vps_script": @"/opt/policy.sh" });
    ok = [MPVpsResolveScriptPath(@{}, ud, policy) isEqualToString:@"/opt/policy.sh"];
    assert(ok);
    for (int mode = 0620; mode >= 0602; mode -= 016) {     /* others could have chosen the program */
        int changed = chmod(policy.fileSystemRepresentation, (mode_t)mode);
        assert(changed == 0);
        got = MPVpsResolveScriptPath(@{}, ud, policy);
        assert(got == nil);
    }
    unlink(policy.fileSystemRepresentation);      /* an atomic write keeps the old mode */
    BOOL wrote = [@"not json" writeToFile:policy atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    assert(wrote);
    got = MPVpsResolveScriptPath(@{}, ud, policy);
    assert(got == nil);
    [ud setVolatileDomain:@{} forName:NSArgumentDomain];
    NSLog(@"PASS VPS script lookup: env, defaults, policy order, invalid values, no built-in path");
}

static void testFailure(const mp_vps_quota_t *cached) {
    mp_vps_quota_t empty, out;
    memset(&empty, 0, sizeof empty);
    MPVpsApplyFailure(&empty, YES, &out);
    BOOL silent = out.node_count == 0 && !out.from_cache && !out.error_msg[0];
    assert(silent);
    MPVpsApplyFailure(cached, YES, &out);
    silent = out.from_cache && !out.error_msg[0] && !out.nodes[0].error_msg[0];
    assert(silent);
    BOOL kept = out.nodes[0].ok && out.nodes[0].stale && out.nodes[0].remaining_gb == cached->nodes[0].remaining_gb &&
                out.updated_at == cached->updated_at;
    assert(kept);
    MPVpsApplyFailure(cached, NO, &out);
    BOOL reported = out.nodes[0].stale && strcmp(out.error_msg, "查询失败") == 0;
    assert(reported);
    /* When HTTP/SSH transport failed and optional vps_script is absent, preserve transport error */
    MPVpsApplyFailureWithError(cached, YES, "SSH 超时", &out);
    BOOL preserved = out.from_cache && out.nodes[0].stale &&
                     strcmp(out.error_msg, "SSH 超时") == 0 &&
                     strcmp(out.nodes[0].error_msg, "SSH 超时") == 0;
    assert(preserved);
    MPVpsApplyFailureWithError(&empty, YES, "连接失败", &out);
    BOOL preservedEmpty = !out.from_cache && strcmp(out.error_msg, "连接失败") == 0;
    assert(preservedEmpty);
    NSLog(@"PASS VPS script missing stays silent unless transport failed, cached numbers kept as stale");
}

static void testSSHValidationAndConfigPolicy(NSString *cfgPath) {
    for (NSString *okHost in @[@"vps-us-la", @"user@100.64.0.1", @"host_1.example.com:2222", @"2001:db8::1"]) {
        BOOL valid = MPVpsIsValidSSHHost(okHost);
        assert(valid);
    }
    for (NSString *badHost in @[@"", @"-oProxyCommand=id", @"-vps", @"host;id", @"host name", @"host/path", @"host`id`"]) {
        BOOL valid = MPVpsIsValidSSHHost(badHost);
        assert(!valid);
    }
    for (NSString *okIface in @[@"eth0", @"ens17", @"enp0s3.100", @"wg-0:1", @"eth_1"]) {
        BOOL valid = MPVpsIsValidIface(okIface);
        assert(valid);
    }
    for (NSString *badIface in @[@"", @"eth0;id", @"eth 0", @"eth0$(id)", @"eth0/1"]) {
        BOOL valid = MPVpsIsValidIface(badIface);
        assert(!valid);
    }

    /* Config loading uses MPPolicyDocument: 0600 overrides accepted, group/world-writable rejected */
    NSDictionary *customCfg = @{ @"nodes": @[ @{ @"id": @"custom-1", @"ssh_host": @"vps-test", @"iface": @"eth9" } ] };
    writePolicy(cfgPath, customCfg);
    int chOk = chmod(cfgPath.fileSystemRepresentation, 0600);
    assert(chOk == 0);
    NSArray<NSDictionary *> *loaded = MPVpsLoadNodeConfigsFromPath(cfgPath);
    BOOL loadedCustom = loaded.count == 1 && [loaded[0][@"id"] isEqualToString:@"custom-1"];
    assert(loadedCustom);

    int chBad = chmod(cfgPath.fileSystemRepresentation, 0622);
    assert(chBad == 0);
    NSArray<NSDictionary *> *rejected = MPVpsLoadNodeConfigsFromPath(cfgPath);
    assert(rejected.count == 0);
    unlink(cfgPath.fileSystemRepresentation);
    /* No configuration, no hosts: nothing is built in. */
    BOOL none = MPVpsLoadNodeConfigsFromPath(cfgPath).count == 0 && MPVpsLoadNodeConfigsFromPath(@"").count == 0;
    assert(none);
    /* vps_quota.py's own calibration entries name no host and no interface, so they start no SSH. */
    writePolicy(cfgPath, @{ @"nodes": @[ @{ @"id": @"vps-us-la", @"baseline_offset_gb": @3 }, @{ @"iface": @"eth0" }, @5 ] });
    assert(MPVpsLoadNodeConfigsFromPath(cfgPath).count == 0);
    writePolicy(cfgPath, @{ @"b": @{ @"ssh_host": @"host-b" }, @"a": @{ @"ssh_host": @"host-a", @"iface": @"ens1" },
                            @"c": @{ @"reset_day": @3 }, @"note": @"x" });
    loaded = MPVpsLoadNodeConfigsFromPath(cfgPath);
    BOOL keyed = loaded.count == 2 && [loaded[0][@"id"] isEqual:@"a"] && [loaded[1][@"id"] isEqual:@"b"] &&
        [loaded[1][@"ssh_host"] isEqual:@"host-b"];
    assert(keyed);
    unlink(cfgPath.fileSystemRepresentation);
    NSLog(@"PASS VPS ssh_host/iface validation and MPPolicyDocument config trust check");
}

/* ---- vnStat billing window ---- */
static int64_t utc(int y, int m, int d, int hh, int mm) {
    struct tm t = { .tm_year = y - 1900, .tm_mon = m - 1, .tm_mday = d, .tm_hour = hh, .tm_min = mm };
    return (int64_t)timegm(&t);
}

static NSDictionary *dateParts(int y, int m, int d) { return @{ @"year": @(y), @"month": @(m), @"day": @(d) }; }

static NSDictionary *vnstatJSON(NSArray *days, NSArray *hours, NSDictionary *updated) {
    NSMutableDictionary *iface = [@{ @"name": @"eth0", @"traffic": @{ @"day": days, @"hour": hours } } mutableCopy];
    if (updated) iface[@"updated"] = updated;
    return @{ @"interfaces": @[ iface ] };
}

static void expectCycle(int resetDay, NSString *tz, int64_t now, NSString *start, NSString *reset, int days) {
    NSMutableDictionary *cfg = [@{ @"id": @"n", @"monthly_quota_gb": @100, @"reset_day": @(resetDay) } mutableCopy];
    if (tz) cfg[@"billing_tz"] = tz;
    mp_vps_node_t node;
    NSDictionary *json = nil;
    BOOL parsed = MPVpsParseVnstatNode(cfg, vnstatJSON(@[], @[], nil), now, 0, &node, &json);
    NSDictionary *b = json[@"billing"];
    BOOL same = parsed && [b[@"cycle_start"] isEqual:start] && [b[@"next_reset"] isEqual:reset] &&
        [b[@"cycle_days"] intValue] == days && strcmp(node.next_reset, reset.UTF8String) == 0 &&
        node.days_left >= 0 && node.days_left <= days + 0.05f;
    if (!same) NSLog(@"reset_day=%d tz=%@ now=%lld got %@", resetDay, tz, now, b);
    assert(same);
}

static void testBillingWindow(void) {
    /* Days 29-31 exist. A short month resets on its last day. */
    expectCycle(31, nil, utc(2026, 1, 30, 12, 0), @"2025-12-31", @"2026-01-31", 31);
    expectCycle(31, nil, utc(2026, 1, 31, 0, 0), @"2026-01-31", @"2026-02-28", 28);
    expectCycle(31, nil, utc(2026, 2, 27, 23, 59), @"2026-01-31", @"2026-02-28", 28);
    expectCycle(31, nil, utc(2026, 2, 28, 0, 0), @"2026-02-28", @"2026-03-31", 31);
    expectCycle(31, nil, utc(2026, 3, 1, 0, 0), @"2026-02-28", @"2026-03-31", 31);
    expectCycle(30, nil, utc(2028, 2, 29, 5, 0), @"2028-02-29", @"2028-03-30", 30);
    expectCycle(29, nil, utc(2026, 12, 29, 5, 0), @"2026-12-29", @"2027-01-29", 31);
    expectCycle(0, nil, utc(2026, 12, 29, 5, 0), @"2026-12-01", @"2027-01-01", 31);
    expectCycle(99, nil, utc(2026, 4, 30, 5, 0), @"2026-04-30", @"2026-05-31", 31);

    /* The same instant falls in different cycles in different billing zones. An unknown zone means UTC. */
    int64_t edge = utc(2026, 12, 10, 3, 0);
    expectCycle(10, @"UTC", edge, @"2026-12-10", @"2027-01-10", 31);
    expectCycle(10, @"America/Los_Angeles", edge, @"2026-11-10", @"2026-12-10", 30);
    expectCycle(11, @"Asia/Shanghai", utc(2026, 12, 10, 16, 30), @"2026-12-11", @"2027-01-11", 31);
    expectCycle(10, @"Mars/Olympus", edge, @"2026-12-10", @"2027-01-10", 31);
    /* A cycle over a clock change still counts whole days. */
    expectCycle(1, @"America/Los_Angeles", utc(2026, 3, 20, 12, 0), @"2026-03-01", @"2026-04-01", 31);

    /* vnStat 2.0-2.9: no timestamps, only the server's wall clock, here UTC+8. */
    int64_t now = utc(2026, 12, 14, 18, 2);
    NSDictionary *updated = @{ @"date": dateParts(2026, 12, 15), @"time": @{ @"hour": @2, @"minute": @0 } };
    NSArray *hours = @[
        @{ @"date": dateParts(2026, 12, 14), @"time": @{ @"hour": @1, @"minute": @0 }, @"rx": @7000000000, @"tx": @0 },
        @{ @"date": dateParts(2026, 12, 14), @"time": @{ @"hour": @3, @"minute": @0 }, @"rx": @2000000000, @"tx": @1000000000 },
        @{ @"date": dateParts(2026, 12, 15), @"time": @{ @"hour": @1, @"minute": @0 }, @"rx": @4000000000, @"tx": @0 },
    ];
    NSArray *days = @[ @{ @"date": dateParts(2026, 12, 14), @"rx": @9000000000, @"tx": @0 },
                       @{ @"date": dateParts(2026, 12, 15), @"rx": @5000000000, @"tx": @0 } ];
    NSDictionary *cfg = @{ @"id": @"n", @"monthly_quota_gb": @100, @"reset_day": @1 };
    mp_vps_node_t node;
    BOOL parsed = MPVpsParseVnstatNode(cfg, vnstatJSON(days, hours, updated), now, 0, &node, NULL);
    BOOL old = parsed && fabs(node.last_24h_used_gb - 7.0) < 0.001 && fabs(node.today_used_gb - 5.0) < 0.001 &&
        fabs(node.used_gb - 14.0) < 0.001;
    assert(old);
    /* vnstatd stopped days ago: its last day is not today and its last hours are not recent. */
    updated = @{ @"date": dateParts(2026, 12, 10), @"time": @{ @"hour": @2, @"minute": @0 } };
    hours = @[ @{ @"date": dateParts(2026, 12, 10), @"time": @{ @"hour": @1 }, @"rx": @7000000000, @"tx": @0 } ];
    days = @[ @{ @"date": dateParts(2026, 12, 10), @"rx": @9000000000, @"tx": @0 } ];
    parsed = MPVpsParseVnstatNode(cfg, vnstatJSON(days, hours, updated), now, 0, &node, NULL);
    BOOL dead = parsed && node.last_24h_used_gb == 0 && node.today_used_gb == 0 && fabs(node.used_gb - 9.0) < 0.001;
    assert(dead);
    NSLog(@"PASS VPS reset_day 1..31, billing_tz, DST cycles and vnStat before 2.10 hour buckets");
}

/* ---- HTTP source ---- */
typedef struct { int listenFD; int port; } stub_t;

static stub_t stubOpen(void) {
    stub_t s = { socket(AF_INET, SOCK_STREAM, 0), 0 };
    struct sockaddr_in a = { .sin_len = sizeof a, .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t len = sizeof a;
    int rc = bind(s.listenFD, (struct sockaddr *)&a, sizeof a) | listen(s.listenFD, 16) |
             getsockname(s.listenFD, (struct sockaddr *)&a, &len);
    assert(s.listenFD >= 0 && rc == 0);
    s.port = ntohs(a.sin_port);
    return s;
}

/* Answers one request. Connections that send nothing are the TCP probe. */
static NSString *stubAnswer(stub_t s, NSString *status, NSString *headers, NSData *body) {
    for (;;) {
        int fd = accept(s.listenFD, NULL, NULL);
        assert(fd >= 0);
        NSMutableData *in = [NSMutableData data];
        char buf[2048];
        ssize_t n;
        while ((n = read(fd, buf, sizeof buf)) > 0) {
            [in appendBytes:buf length:(NSUInteger)n];
            if (in.length >= 4 && memcmp((const char *)in.bytes + in.length - 4, "\r\n\r\n", 4) == 0) break;
        }
        if (in.length) {
            NSMutableData *out = [[[NSString stringWithFormat:@"HTTP/1.1 %@\r\n%@Content-Length: %lu\r\nConnection: close\r\n\r\n",
                                    status, headers, (unsigned long)body.length] dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
            if (body) [out appendData:body];
            (void)write(fd, out.bytes, out.length);
        }
        close(fd);
        if (in.length) return [[NSString alloc] initWithData:in encoding:NSUTF8StringEncoding];
    }
}

static NSString *headerLine(NSString *request, NSString *name) {
    for (NSString *line in [request componentsSeparatedByString:@"\r\n"])
        if ([line.lowercaseString hasPrefix:[name.lowercaseString stringByAppendingString:@": "]])
            return [line substringFromIndex:name.length + 2];
    return nil;
}

typedef struct { NSDictionary *payload; BOOL notModified; mp_vps_quota_t snapshot; NSString *request; } exchange_t;

static exchange_t exchange(MPVpsHTTPSource *src, stub_t stub, NSString *path, BOOL force, NSString *token,
                           NSString *status, NSString *headers, NSDictionary *body) {
    exchange_t e = { 0 };
    __block NSString *seen = nil;
    dispatch_group_t g = dispatch_group_create();
    NSData *json = body ? [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL] : nil;
    dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        seen = stubAnswer(stub, status, headers, json);
    });
    NSString *url = [NSString stringWithFormat:@"http://localhost:%d%@", stub.port, path];
    e.payload = [src fetchURL:url explicit:YES force:force token:token snapshot:&e.snapshot notModified:&e.notModified];
    dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
    e.request = seen;
    return e;
}

static void testHTTPSource(void) {
    stub_t stub = stubOpen();
    const int64_t now = (int64_t)time(NULL);
    NSDictionary *body = makeFullPayload(now - 100);
    MPVpsHTTPSource *src = [[MPVpsHTTPSource alloc] init];

    /* A lower-case header is still an ETag. Without a remembered snapshot it is not used. */
    exchange_t e = exchange(src, stub, @"/quota", NO, nil, @"200 OK", @"etag: \"a1\"\r\n", body);
    BOOL first = e.payload && !e.notModified && !headerLine(e.request, @"If-None-Match") && !headerLine(e.request, @"Authorization");
    assert(first);
    e = exchange(src, stub, @"/quota", NO, nil, @"200 OK", @"etag: \"a2\"\r\n", body);
    assert(e.payload && !headerLine(e.request, @"If-None-Match"));
    mp_vps_quota_t parsed;
    BOOL ok = MPVpsParsePayload(e.payload, NULL, now, "http", &parsed);
    assert(ok);
    [src rememberSnapshot:&parsed];
    e = exchange(src, stub, @"/quota", NO, nil, @"304 Not Modified", @"", nil);
    BOOL same = !e.payload && e.notModified && [headerLine(e.request, @"If-None-Match") isEqual:@"\"a2\""] &&
        e.snapshot.updated_at == now - 100;
    assert(same);

    /* Another URL gets no foreign ETag, and a 304 nobody asked for is a failure. */
    e = exchange(src, stub, @"/other", NO, nil, @"304 Not Modified", @"", nil);
    BOOL foreign = !e.payload && !e.notModified && !headerLine(e.request, @"If-None-Match") && src.error.length && src.attempted;
    assert(foreign);
    /* A forced refresh asks for the body. */
    e = exchange(src, stub, @"/quota", YES, nil, @"200 OK", @"ETag: \"a3\"\r\n", body);
    BOOL forced = e.payload && !headerLine(e.request, @"If-None-Match") && [e.request hasPrefix:@"GET /quota?fresh=1 "];
    assert(forced);
    [src rememberSnapshot:&parsed];
    /* A 503 body is data without a validator. */
    e = exchange(src, stub, @"/quota", NO, nil, @"503 Service Unavailable", @"ETag: \"bad\"\r\n", body);
    assert(e.payload && [headerLine(e.request, @"If-None-Match") isEqual:@"\"a3\""]);
    [src rememberSnapshot:&parsed];
    e = exchange(src, stub, @"/quota", NO, @"tok-123", @"401 Unauthorized", @"", @{ @"ok": @NO });
    BOOL refused = !e.payload && !headerLine(e.request, @"If-None-Match") && [src.error isEqual:@"鉴权失败"] &&
        [headerLine(e.request, @"Authorization") isEqual:@"Bearer tok-123"];
    assert(refused);

    /* A redirect is not followed: the target was never checked, and would receive the token. */
    stub_t other = stubOpen();
    e = exchange(src, stub, @"/quota", NO, @"tok-123", @"302 Found",
                 [NSString stringWithFormat:@"Location: http://127.0.0.1:%d/steal\r\n", other.port], nil);
    assert(!e.payload && src.error.length);
    fd_set set;
    FD_ZERO(&set);
    FD_SET(other.listenFD, &set);
    struct timeval tv = { 0, 200000 };
    int followed = select(other.listenFD + 1, &set, NULL, NULL, &tv);
    assert(followed == 0);
    close(other.listenFD);
    close(stub.listenFD);

    /* Names get a bounded lookup, forbidden hosts none at all. */
    mp_vps_quota_t ignored;
    BOOL nm = NO;
    NSDate *t = [NSDate date];
    NSDictionary *none = [src fetchURL:@"http://macpulse-no-such-host.invalid-tailnet.ts.net:9/quota" explicit:YES force:NO
                                 token:nil snapshot:&ignored notModified:&nm];
    /* A fake-ip proxy may answer for the name, so only the time limit and the failure are certain. */
    BOOL bounded = !none && !nm && src.error.length && -t.timeIntervalSinceNow < 20;
    assert(bounded);
    none = [src fetchURL:@"http://8.8.8.8/quota" explicit:YES force:NO token:@"t" snapshot:&ignored notModified:&nm];
    assert(!none && [src.error isEqual:@"地址受限"]);
    NSLog(@"PASS VPS HTTP ETag per URL, unsolicited 304, bearer, refused redirect, bounded lookup");
}

static void testNotModified(void) {
    const int64_t t0 = 1797219749;
    NSDictionary *full = makeFullPayload(t0);
    /* A hub that serves numbers it kept after a failure: stale and error arrive with ok = true. */
    NSMutableDictionary *kept = [full[@"nodes"][1] mutableCopy];
    kept[@"stale"] = @YES;
    kept[@"error"] = @"ssh timeout after 8s";
    NSMutableDictionary *hub = [full mutableCopy];
    hub[@"nodes"] = @[ full[@"nodes"][0], kept ];
    mp_vps_quota_t validated, out;
    BOOL ok = MPVpsParsePayload(hub, NULL, t0 + 10, "http", &validated);
    assert(ok);
    BOOL honest = !validated.nodes[0].stale && validated.nodes[1].ok && validated.nodes[1].stale &&
        strcmp(validated.nodes[1].error_msg, "SSH 超时") == 0 && validated.updated_at == t0;
    assert(honest);

    MPVpsApplyNotModified(&validated, NULL, t0 + 300, &out);
    BOOL kept304 = memcmp(&out, &validated, sizeof out) == 0; /* not "just now", error and stale intact */
    assert(kept304);
    MPVpsApplyNotModified(&validated, NULL, t0 + 601, &out);
    BOOL aged = out.nodes[0].stale && out.updated_at == t0 && out.nodes[0].updated_at == t0;
    assert(aged);

    /* A failed poll in between marked the numbers stale. The 304 confirms them again. */
    mp_vps_quota_t failed;
    MPVpsApplyFailureWithError(&validated, YES, "连接失败", &failed);
    MPVpsApplyNotModified(&validated, &failed, t0 + 300, &out);
    BOOL recovered = !out.nodes[0].stale && !out.nodes[0].error_msg[0] && !out.error_msg[0] && out.nodes[1].stale;
    assert(recovered);
    /* Numbers that SSH fetched later are newer than the confirmed body. */
    mp_vps_quota_t newer = validated;
    newer.updated_at = newer.nodes[0].updated_at = newer.nodes[1].updated_at = t0 + 200;
    newer.nodes[0].remaining_gb = 7;
    MPVpsApplyNotModified(&validated, &newer, t0 + 300, &out);
    assert(out.updated_at == t0 + 200 && out.nodes[0].remaining_gb == 7);

    /* An old payload is old, whoever serves it, and the future is not a time. */
    ok = MPVpsParsePayload(full, NULL, t0 + 601, "http", &out);
    assert(ok && out.nodes[0].ok && out.nodes[0].stale && out.updated_at == t0);
    ok = MPVpsParsePayload(full, NULL, t0 - 500, "http", &out);
    assert(ok && out.updated_at == t0 - 500 && !out.nodes[0].stale);
    NSLog(@"PASS VPS 304 keeps data time, errors and stale marks");
}

static void testTokenFile(NSString *path) {
    NSString *(^load)(NSString *, int) = ^(NSString *text, int mode) {
        unlink(path.fileSystemRepresentation);
        BOOL wrote = [text writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:NULL];
        int changed = chmod(path.fileSystemRepresentation, (mode_t)mode);
        assert(wrote && changed == 0);
        return MPVpsLoadTokenFile(path);
    };
    BOOL good = [load(@"  tok_en-123.~\n", 0600) isEqual:@"tok_en-123.~"] && [load(@"x", 0400) isEqual:@"x"];
    assert(good);
    BOOL bad = !load(@"tok", 0640) && !load(@"tok", 0604) && !load(@"", 0600) && !load(@" \n", 0600) &&
        !load(@"a\r\nX-Evil: 1", 0600) && !load(@"a b", 0600) && !load(@"令牌", 0600) &&
        !load([@"" stringByPaddingToLength:1025 withString:@"a" startingAtIndex:0], 0600);
    assert(bad);
    load(@"tok", 0600);
    NSString *link = [path stringByAppendingString:@".link"];
    unlink(link.fileSystemRepresentation);
    int linked = symlink(path.fileSystemRepresentation, link.fileSystemRepresentation);
    BOOL refused = linked == 0 && !MPVpsLoadTokenFile(link) && !MPVpsLoadTokenFile(nil) && !MPVpsLoadTokenFile(@"relative");
    assert(refused);
    unlink(link.fileSystemRepresentation);
    unlink(path.fileSystemRepresentation);

    NSUserDefaults *ud = [[NSUserDefaults alloc] init];
    [ud setVolatileDomain:@{ @"vpsTokenFile": @"~/t" } forName:NSArgumentDomain];
    BOOL order = [MPVpsResolveTokenPath(@{ @"MACPULSE_VPS_TOKEN_FILE": @"/env/t" }, ud) isEqual:@"/env/t"] &&
        [MPVpsResolveTokenPath(@{}, ud) isEqual:[NSHomeDirectory() stringByAppendingPathComponent:@"t"]];
    assert(order);
    [ud setVolatileDomain:@{ @"vpsTokenFile": @"" } forName:NSArgumentDomain];
    order = [MPVpsResolveTokenPath(@{}, ud) isEqual:[NSHomeDirectory() stringByAppendingPathComponent:@".config/macpulse/vps_token"]];
    assert(order);
    [ud setVolatileDomain:@{} forName:NSArgumentDomain];
    NSLog(@"PASS VPS bearer token comes only from a private 0600 file");
}

/* The caches are read off the main thread and the newer one wins. */
static void testCachedLoad(void) {
    char home[] = "/tmp/macpulse-vps-test.XXXXXX";
    char *made = mkdtemp(home);
    assert(made);
    setenv("HOME", home, 1);
    setenv("CFFIXED_USER_HOME", home, 1);
    const int64_t now = (int64_t)time(NULL);
    BOOL wrote = MPVpsWriteCacheFile([@(home) stringByAppendingPathComponent:@".cache/macpulse/vps_quota_cache.json"], makeFullPayload(now - 5000)) &&
        MPVpsWriteCacheFile([@(home) stringByAppendingPathComponent:@"Library/Caches/studio-ip/vps-quota-cache.json"], makeFullPayload(now - 50));
    assert(wrote);
    MPVpsMonitor *m = [[MPVpsMonitor alloc] init];
    __block int background = 0, ui = 0;
    m.onBackgroundUpdate = ^(const mp_vps_quota_t *q) {
        assert(!NSThread.isMainThread && q->updated_at == now - 50);
        background++;
    };
    m.onUpdate = ^(const mp_vps_quota_t *q) {
        assert(NSThread.isMainThread && q == m.quota);
        ui++;
    };
    [m loadCachedAsync];
    assert(m.quota->node_count == 0); /* nothing was read on this thread */
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!ui && until.timeIntervalSinceNow > 0)
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    BOOL loaded = ui == 1 && background == 1 && m.quota->node_count == 2 && m.quota->from_cache &&
        m.quota->updated_at == now - 50 && !m.quota->nodes[0].stale;
    assert(loaded);
    m.onUpdate = nil;
    [NSFileManager.defaultManager removeItemAtPath:@(home) error:NULL];
    NSLog(@"PASS VPS cache loads off the main thread, newer file wins");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *cachePath = [NSString stringWithUTF8String:argv[1]];
        const int64_t t0 = 1797219749;

        /* 1. Full payload parse */
        NSDictionary *full = makeFullPayload(t0);
        mp_vps_quota_t q1;
        memset(&q1, 0, sizeof q1);
        BOOL parsedFull = MPVpsParsePayload(full, NULL, t0, "cli", &q1);
        assert(parsedFull);
        assert(q1.node_count == 2);
        assert(q1.has_summary);
        BOOL totalOK = fabs(q1.total_quota_gb - 6000.0) < 0.01;
        assert(totalOK);
        BOOL remainingOK = fabs(q1.total_remaining_gb - 4940.86) < 0.01;
        assert(remainingOK);
        BOOL percentageOK = fabsf(q1.total_pct_remaining - 82.35f) < 0.05f;
        assert(percentageOK);
        BOOL sourceOK = strcmp(q1.source, "cli") == 0;
        assert(sourceOK);

        assert(q1.nodes[0].ok && !q1.nodes[0].stale);
        BOOL primaryID = strcmp(q1.nodes[0].node_id, "vps-us-la") == 0;
        assert(primaryID);
        BOOL primaryRemaining = fabs(q1.nodes[0].remaining_gb - 1192.12) < 0.01;
        assert(primaryRemaining);
        BOOL recentRate = fabsf(q1.nodes[0].recent_5m_mbps - 28.5f) < 0.01f;
        assert(recentRate);
        BOOL estimatedDays = fabsf(q1.nodes[0].est_days_until_exhausted - 19.8f) < 0.01f;
        assert(estimatedDays);
        BOOL resetDays = fabsf(q1.nodes[0].days_left - 26.86f) < 0.01f;
        assert(resetDays);
        BOOL resetDate = strcmp(q1.nodes[0].next_reset, "2027-01-10") == 0;
        assert(resetDate);

        assert(q1.nodes[1].ok && !q1.nodes[1].stale);
        BOOL secondaryID = strcmp(q1.nodes[1].node_id, "vps-us-bulk") == 0;
        assert(secondaryID);
        BOOL secondaryRemaining = fabs(q1.nodes[1].remaining_gb - 3748.74) < 0.01;
        assert(secondaryRemaining);

        testScriptPath([cachePath stringByAppendingString:@".policy.json"]);
        testFailure(&q1);
        testSSHValidationAndConfigPolicy([cachePath stringByAppendingString:@".vps_cfg.json"]);
        testBillingWindow();
        testNotModified();
        testTokenFile([cachePath stringByAppendingString:@".token"]);
        testHTTPSource();

        /* 2. Partial failure preserves failed node's prior cached values with stale=true */
        NSDictionary *partial = @{
            @"ok": @NO,
            @"partial_ok": @YES,
            @"generated_ts": @(t0 + 60),
            @"nodes": @[
                full[@"nodes"][0],
                @{
                    @"id": @"vps-us-bulk",
                    @"label": @"美西大流量机 (4TB)",
                    @"role": @"bulk",
                    @"ok": @NO,
                    @"error": @"ssh timeout after 8s",
                },
            ],
        };
        mp_vps_quota_t q2;
        memset(&q2, 0, sizeof q2);
        BOOL parsedPartial = MPVpsParsePayload(partial, &q1, t0 + 60, "cli", &q2);
        assert(parsedPartial);
        assert(q2.node_count == 2);
        assert(q2.nodes[0].ok && !q2.nodes[0].stale);
        assert(q2.nodes[1].ok && q2.nodes[1].stale);
        BOOL fallbackRemaining = fabs(q2.nodes[1].remaining_gb - 3748.74) < 0.01;
        assert(fallbackRemaining);
        BOOL fallbackError = strcmp(q2.nodes[1].error_msg, "SSH 超时") == 0;
        assert(fallbackError);
        BOOL partialSummary = q2.has_summary && fabs(q2.total_remaining_gb - 4940.86) < 0.01;
        assert(partialSummary);

        /* 3. Total failure preserves both nodes as stale=true and retains prior updated_at */
        NSDictionary *failed = @{
            @"ok": @NO,
            @"partial_ok": @NO,
            @"generated_ts": @(t0 + 120),
            @"nodes": @[
                @{ @"id": @"vps-us-la", @"ok": @NO, @"error": @"ssh error: connection refused" },
                @{ @"id": @"vps-us-bulk", @"ok": @NO, @"error": @"ssh timeout after 8s" },
            ],
        };
        mp_vps_quota_t q3;
        memset(&q3, 0, sizeof q3);
        BOOL parsedFailure = MPVpsParsePayload(failed, &q1, t0 + 120, "cli", &q3);
        assert(parsedFailure);
        assert(q3.nodes[0].ok && q3.nodes[0].stale);
        assert(q3.nodes[1].ok && q3.nodes[1].stale);
        assert(q3.updated_at == t0);
        BOOL failedSummary = q3.has_summary && fabs(q3.total_remaining_gb - 4940.86) < 0.01;
        assert(failedSummary);

        /* 4. Reject single-host filtered payload from overwriting fleet snapshot */
        NSMutableDictionary *filtered = [full mutableCopy];
        filtered[@"host_filter"] = @"vps-us-la";
        mp_vps_quota_t qFilt;
        BOOL rejectedFilter = !MPVpsParsePayload(filtered, NULL, t0, "http", &qFilt);
        assert(rejectedFilter);

        /* 5. Atomic 0600 cache write & reload round-trip */
        BOOL wroteCache = MPVpsWriteCacheFile(cachePath, full);
        assert(wroteCache);
        struct stat st;
        BOOL privateCache = stat(cachePath.fileSystemRepresentation, &st) == 0 && (st.st_mode & 0777) == 0600;
        assert(privateCache);

        mp_vps_quota_t loadedFresh;
        BOOL loadedRecent = MPVpsLoadCacheFile(cachePath, t0 + 120, &loadedFresh);
        assert(loadedRecent);
        assert(loadedFresh.from_cache);
        assert(loadedFresh.nodes[0].ok && !loadedFresh.nodes[0].stale);
        BOOL recentBytes = fabs(loadedFresh.total_remaining_gb - 4940.86) < 0.01;
        assert(recentBytes);

        mp_vps_quota_t loadedStale;
        BOOL loadedExpired = MPVpsLoadCacheFile(cachePath, t0 + 900, &loadedStale);
        assert(loadedExpired);
        assert(loadedStale.from_cache);
        assert(loadedStale.nodes[0].ok && loadedStale.nodes[0].stale);
        assert(loadedStale.nodes[1].ok && loadedStale.nodes[1].stale);

        /* 6. Host ACL checks (loopback + 100.64.0.0/10 + .ts.net allowed; public/LAN rejected) */
        for (NSString *host in @[@"127.0.0.1", @"localhost", @"[::1]", @"100.64.75.107",
                                 @"100.64.0.1", @"mac-mini.tail1234.ts.net"]) {
            BOOL allowed = MPVpsIsAllowedHost(host);
            assert(allowed);
        }
        for (NSString *host in @[@"192.168.1.50", @"8.8.8.8", @"100.128.0.1", @"evil.example.com"]) {
            BOOL allowed = MPVpsIsAllowedHost(host);
            assert(!allowed);
        }

        /* 7. Direct vnstat JSON parsing + UTC cycle window math */
        NSDictionary *nodeCfg = @{
            @"id": @"vps-us-la",
            @"label": @"美西 AI 专线 (2TB)",
            @"role": @"ai",
            @"iface": @"eth0",
            @"monthly_quota_gb": @2000.0,
            @"reset_day": @10,
            @"baseline_offset_gb": @0.0,
        };
        /* 2026-12-14T03:40:00Z -> epoch 1797219600 */
        const int64_t vNow = 1797219600;
        NSDictionary *vnstat = @{
            @"interfaces": @[
                @{
                    @"name": @"eth0",
                    @"traffic": @{
                        @"day": @[
                            @{ @"date": @{ @"year": @2026, @"month": @12, @"day": @9 }, @"rx": @100000000000, @"tx": @100000000000 },
                            @{ @"date": @{ @"year": @2026, @"month": @12, @"day": @10 }, @"rx": @200000000000, @"tx": @200000000000 },
                            @{ @"date": @{ @"year": @2026, @"month": @12, @"day": @14 }, @"rx": @15000000000, @"tx": @10000000000 },
                        ],
                        @"hour": @[
                            @{ @"timestamp": @(vNow - 90000), @"rx": @5000000000, @"tx": @5000000000 },
                            @{ @"timestamp": @(vNow - 3600), @"rx": @30000000000, @"tx": @30000000000 },
                        ],
                        @"fiveminute": @[
                            @{ @"rx": @450000000, @"tx": @300000000 },
                        ],
                    },
                },
            ],
        };
        mp_vps_node_t parsedNode;
        NSDictionary *nodeJson = nil;
        BOOL parsedVnstat = MPVpsParseVnstatNode(nodeCfg, vnstat, vNow, 420, &parsedNode, &nodeJson);
        assert(parsedVnstat);
        /* Day 9 excluded; day 10 (400GB) + day 14 (25GB) = 425GB used, 1575GB remaining */
        BOOL usedOK = fabs(parsedNode.used_gb - 425.0) < 0.01;
        assert(usedOK);
        BOOL freeOK = fabs(parsedNode.remaining_gb - 1575.0) < 0.01;
        assert(freeOK);
        BOOL todayOK = fabs(parsedNode.today_used_gb - 25.0) < 0.01;
        assert(todayOK);
        BOOL lastDayOK = fabs(parsedNode.last_24h_used_gb - 60.0) < 0.01;
        assert(lastDayOK);
        BOOL mbpsOK = fabsf(parsedNode.recent_5m_mbps - 20.0f) < 0.1f;
        assert(mbpsOK);
        BOOL resetOK = strcmp(parsedNode.next_reset, "2027-01-10") == 0;
        assert(resetOK);
        BOOL cycleOK = [nodeJson[@"billing"][@"cycle_start"] isEqualToString:@"2026-12-10"];
        assert(cycleOK);

        testCachedLoad();
        NSLog(@"PASS 7 VPS monitor parsing, host ACL, vnstat math, fallback, and 0600 cache cases");
    }
    return 0;
}
