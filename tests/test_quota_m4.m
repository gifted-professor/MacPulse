#define __STDC_WANT_LIB_EXT1__ 1
/* E2. Production dispatch, POSIX spawn and JSON code, with local fixtures in
 * place of live providers. Override Cocoa's fixtureHome lookup only in this test TU. */
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <CFNetwork/CFNetwork.h>
#import <objc/runtime.h>
static NSString *fixtureHome;
#define NSHomeDirectory() fixtureHome
#import "MPQuotaMonitor.m"
#undef NSHomeDirectory

static void check(BOOL ok, const char *reason) {
    if (!ok) { fprintf(stderr, "FAIL quota: %s\n", reason); exit(1); }
}

static NSString *fixture(NSString *path, NSString *contents) {
    NSString *file = [fixtureHome stringByAppendingPathComponent:path];
    BOOL created = [NSFileManager.defaultManager createDirectoryAtPath:file.stringByDeletingLastPathComponent
                                          withIntermediateDirectories:YES
                                                           attributes:@{NSFilePosixPermissions:@0700} error:NULL];
    check(created && [contents writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:NULL] &&
          chmod(file.fileSystemRepresentation,0700)==0, "write private fixture");
    return file;
}

/* The real usage command returns two groups, each with weekly first and
 * five-hour second. A full five-hour pool may omit reset_time. */
static NSDictionary *usage(id fraction) {
    NSString *reset = @"2026-12-16T12:28:02Z";
    return @{@"status":@"SUCCESS", @"command":@{@"name":@"usage", @"data":@{@"groups":@[
        @{@"name":@"Gemini Models", @"buckets":@[
            @{@"id":@"gemini-weekly", @"window":@"weekly", @"remaining_fraction":@0.796, @"reset_time":reset},
            @{@"id":@"gemini-5h", @"window":@"5h", @"remaining_fraction":fraction, @"reset_time":reset}]},
        @{@"name":@"Claude and GPT models", @"buckets":@[
            @{@"id":@"3p-weekly", @"window":@"weekly", @"remaining_fraction":@0.0, @"reset_time":reset},
            @{@"id":@"3p-5h", @"window":@"5h", @"remaining_fraction":@1}]}
    ]}}};
}

static NSString *agyFixture;

static void testCLI(void) {
    NSString *node = fixture(@".nvm/versions/node/v20.10.0/bin/node", @"#!/bin/sh\nexit 0\n");
    NSString *bin = node.stringByDeletingLastPathComponent;
    fixture(@".nvm/versions/node/v20.9.0/bin/codex", @"#!/bin/sh\nexit 9\n");
    fixture(@".nvm/versions/node/v30.0.0-beta/bin/codex", @"#!/bin/sh\nexit 9\n");
    NSString *target = fixture(@"npm packages/cli/codex", @"#!/bin/sh\nexit 0\n");
    NSString *codex = [bin stringByAppendingPathComponent:@"codex"];
    int rc = symlink(target.fileSystemRepresentation, codex.fileSystemRepresentation);
    check(!rc, "fixture codex symlink");
    NSArray *dirs = mp_cli_dirs(fixtureHome, @{@"PATH":@":./danger:relative"}, nil);
    check([mp_find_cli(@"codex", dirs) isEqual:codex], "nvm semver");
    check(![dirs containsObject:@"./danger"] && ![dirs containsObject:@"relative"], "absolute dirs only");
    char **envp = NULL;
    NSArray *owner __attribute__((objc_precise_lifetime)) = mp_build_gui_env(codex,nil,&envp);
    check(envp && owner.count, "spawn environment");
    NSString *path = [NSString stringWithUTF8String:envp[0]];
    NSString *prefix = [NSString stringWithFormat:@"PATH=%@:%@:",target.stringByDeletingLastPathComponent,bin];
    check([path hasPrefix:prefix], "resolved binary and node PATH");
    free(envp);

    NSData *json = [NSJSONSerialization dataWithJSONObject:usage(@0.94825) options:0 error:NULL];
    NSString *script = [NSString stringWithFormat:
        @"#!/bin/sh\n[ \"$#\" = 2 ] && [ \"$1\" = usage ] && [ \"$2\" = --json ] && [ \"$PYTHONDONTWRITEBYTECODE\" = 1 ] || exit 3\n"
         "printf '%%s' '%@'\n",[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]];
    agyFixture = fixture(@".local/bin/agy",script);
    check([mp_find_cli(@"agy",dirs) isEqual:agyFixture],"local agy");
    NSString *tool = fixture(@"alt/agy", @"#!/bin/sh\necho '{}'\nexit 7\n");
    dirs = mp_cli_dirs(fixtureHome,@{@"PATH":tool.stringByDeletingLastPathComponent},nil);
    check(mp_find_cli(@"agy",dirs) && [mp_find_cli(@"agy",dirs) isEqual:tool], "inherited PATH");
    NSString *claudeBin = fixture(@".nvm/versions/node/v20.10.0/bin/claude", @"#!/bin/sh\nexit 0\n");
    NSArray *cleanDirs = mp_cli_dirs(fixtureHome, @{@"PATH":@"/usr/bin:/bin"}, nil);
    check([mp_find_cli(@"claude", cleanDirs) isEqual:claudeBin], "claude found via mp_cli_dirs");
    check(mp_claude_binary().length > 0, "mp_claude_binary resolves executable");
    check(mp_agy_usage(tool,2)==nil, "nonzero output refused");
    check(mp_agy_usage(fixture(@"exit/agy",@"#!/bin/sh\nkill -TERM $$\necho '{}'\n"),2)==nil,"SIGTERM restored");
    check(mp_agy_usage(fixture(@"timeout/agy",@"#!/bin/sh\nexec /bin/sleep 8\n"),1)==nil,"process timeout");
    puts("PASS B04 nvm v20.10.0 > v20.9.0, codex realpath + node bin PATH, agy CLI and H-01");
}

static void testSchema(void) {
    mp_provider_quota_t g={0}, t={0};
    mp_refresh_agy(agyFixture,&g,&t);
    check(g.available && t.available && !g.stale && !t.stale, "two AGY pools");
    check(g.primary_window_mins==300 && g.has_secondary && g.secondary_window_mins==10080, "window lengths");
    check(fabs(g.primary_used_pct-5.175)<0.0001 && fabs(g.secondary_used_pct-20.4)<0.0001,
          "fraction to percent");
    check(g.primary_resets_at>0 && t.primary_resets_at==0 && t.primary_used_pct==0 &&
          t.has_secondary && t.secondary_used_pct==100 && t.secondary_resets_at>0,"full or empty window");
    for (id bad in @[@-1,@1.01,@YES,@(NAN),@0xFF,@"0.1",NSNull.null]) {
        check(!mp_parse_agy_pool(usage(bad),@"gemini",&g), "invalid fraction");
        check(mp_parse_agy_pool(usage(bad),@"3p",&t), "bad sibling isolation");
    }
    NSDictionary *bad = @{@"command":@{@"data":@{@"groups":@[
        @{@"buckets":@[@{@"id":@"gemini-5h",@"remaining_pct":@0.4}]}, NSNull.null]}}};
    check(!mp_parse_agy_pool(bad,@"gemini",&g), "remaining_pct is not a fraction field");
    mp_refresh_agy(nil,&g,&t);
    check(g.stale && t.stale && g.available && t.available && t.secondary_used_pct==100,"preserve stale snapshot");
    puts("PASS H-04 AGY usage --json four buckets, 0.94825 -> 5.175%, 1 -> 0% reset=0, malformed rejected");
}

static void testRoutes(void) {
    NSDictionary *sys = @{@"HTTPSEnable":@1, @"HTTPSProxy":@"https.test", @"HTTPSPort":@8111,
                          @"HTTPEnable":@1, @"HTTPProxy":@"http.test", @"HTTPPort":@8112,
                          @"SOCKSEnable":@1, @"SOCKSProxy":@"socks.test", @"SOCKSPort":@8113};
    NSDictionary *env = @{@"HTTPS_PROXY":@"http://local.test:8001", @"ALL_PROXY":@"socks5://other.test:8002"};
    NSArray *routes = mp_proxy_routes(nil,env,sys);
    check(routes.count==6 && [routes[0][@"HTTPSPort"] intValue]==8001 && [routes[1][@"SOCKSPort"] intValue]==8002 &&
          [routes[2][@"HTTPSPort"] intValue]==8111 && [routes[3][@"HTTPPort"] intValue]==8112 &&
          [routes[4][@"SOCKSPort"] intValue]==8113 && [routes.lastObject count]==0, "route precedence");
    check(!mp_proxy_url(@"http://a:99999") && !mp_proxy_url(@""),"proxy validation");

    /* An explicit proxy is used alone, and a broken one gives no route instead of a direct one. */
    NSDictionary *envCustom=@{@"MACPULSE_QUOTA_PROXY":@"\tsocks5://env.test:7001 ", @"HTTPS_PROXY":@"http://local.test:8001"};
    NSArray *only=mp_proxy_routes(@" http://custom.test:7000\n",envCustom,sys);
    check(only.count==1 && [only[0][@"HTTPSPort"] intValue]==7000 && [only[0][@"HTTPSProxy"] isEqual:@"custom.test"],
          "explicit proxy is exclusive and trimmed");
    only=mp_proxy_routes(@"  ",envCustom,sys);
    check(only.count==1 && [only[0][@"SOCKSPort"] intValue]==7001,"blank setting falls back to the environment");
    check(mp_proxy_routes(@"ftp://custom.test:7000",env,sys).count==0 &&
          mp_proxy_routes(@"http://user:pw@custom.test:7000",env,sys).count==0,"invalid explicit proxy fails closed");
    for (NSString *direct in @[@"direct",@" DIRECT "]) {
        only=mp_proxy_routes(direct,env,sys);
        check(only.count==1 && [only[0] count]==0,"direct");
    }
    __block int neverStarted=0;
    mp_http_result_t closed=mp_race_routes(@"closed.invalid",@[],^dispatch_block_t(NSDictionary *route,mp_route_reply_t reply) {
        ++neverStarted; (void)route; (void)reply;
        return ^{};
    });
    check(closed.transportError && !neverStarted,"no route, no request");

    /* HTTPS_PROXY="" must not hide https_proxy. */
    routes=mp_proxy_routes(nil,@{@"HTTPS_PROXY":@"",@"https_proxy":@" http://lower.test:8003 ",@"ALL_PROXY":@"  "},@{});
    check(routes.count==2 && [routes[0][@"HTTPSPort"] intValue]==8003 && [routes[1] count]==0,"empty upper-case variable");
    routes=mp_proxy_routes(nil,@{@"HTTPS_PROXY":@"http://upper.test:8004",@"https_proxy":@"http://lower.test:8003"},@{});
    check(routes.count==2 && [routes[0][@"HTTPSPort"] intValue]==8004,"upper case first");

    /* System automatic configuration. */
    NSMutableDictionary *pac=[sys mutableCopy];
    pac[@"ProxyAutoConfigEnable"]=@1;
    pac[@"ProxyAutoConfigURLString"]=@"http://pac.test/proxy.pac";
    routes=mp_proxy_routes(nil,@{},pac);
    check(routes.count==5 && [routes[0] isEqual:@{@"ProxyAutoConfigEnable":@1,@"ProxyAutoConfigURLString":@"http://pac.test/proxy.pac"}],
          "PAC comes before manual system proxies");
    pac[@"ProxyAutoConfigEnable"]=@0;
    check(mp_proxy_routes(nil,@{},pac).count==4,"PAC switched off");
    check(mp_proxy_routes(nil,@{},@{@"ProxyAutoConfigEnable":@1,@"ProxyAutoConfigURLString":@""}).count==1,"PAC without address");
    /* Mixed-port (Clash/Mihomo): HTTP/HTTPS and SOCKS share 127.0.0.1:7897 -> skip redundant SOCKS route */
    NSDictionary *mixedSys = @{@"HTTPSEnable":@1, @"HTTPSProxy":@"127.0.0.1", @"HTTPSPort":@7897,
                               @"HTTPEnable":@1, @"HTTPProxy":@"127.0.0.1", @"HTTPPort":@7897,
                               @"SOCKSEnable":@1, @"SOCKSProxy":@"127.0.0.1", @"SOCKSPort":@7897};
    NSArray *mixedRoutes = mp_proxy_routes(nil, @{@"ALL_PROXY":@"socks5://127.0.0.1:7897"}, mixedSys);
    check(mixedRoutes.count == 2 && [mixedRoutes[0][@"HTTPSPort"] intValue] == 7897 && [mixedRoutes[1] count] == 0,
          "mixed-port skips redundant SOCKS");
    routes=mp_proxy_routes(nil,@{@"HTTPS_PROXY":@"http://proxy.test:7000"},@{});
    __block int started=0,cancelled=0;
    NSString *host=@"offline.invalid";
    mp_start_route_t start=^dispatch_block_t(NSDictionary *route,mp_route_reply_t reply) {
        ++started;
        if (!route.count) reply(200,[NSData data]);
        return ^{ ++cancelled; };
    };
    uint64_t begin=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    mp_http_result_t r=mp_race_routes(host,routes,start);
    double elapsed=(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-begin)/1000000.0;
    check(!r.transportError && r.status==200 && started==2 && cancelled==2 && elapsed>=MP_ROUTE_STAGGER_MS-15 && elapsed<MP_ROUTE_STAGGER_MS+2000,
          "cold stagger");
    /* A proxy that needs 700 ms for its first handshake wins alone: the direct address stays hidden. */
    __block int coldStarted=0;
    mp_http_result_t cold=mp_race_routes(@"cold.invalid",routes,^dispatch_block_t(NSDictionary *route,mp_route_reply_t reply) {
        ++coldStarted;
        check(route.count>0,"direct route raced a healthy proxy");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,700*NSEC_PER_MSEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
            reply(200,[NSData data]);
        });
        return ^{};
    });
    check(cold.status==200 && coldStarted==1,"cold healthy proxy is not raced");
    check(MP_ROUTE_WINNER_TTL_SEC>=3600,"winner outlives several refresh periods");
    r=mp_race_routes(host,routes,start);
    check(r.status==200 && started==3, "winner remembered by host and proxy set");
    /* Cached healthy winner gets 2500 ms stagger: a 450 ms healthy response does NOT launch a 2nd route */
    __block int cachedSlowStarted = 0;
    r = mp_race_routes(host, routes, ^dispatch_block_t(NSDictionary *route, mp_route_reply_t reply) {
        ++cachedSlowStarted;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            if (!route.count) reply(200, [NSData data]);
        });
        return ^{};
    });
    check(r.status == 200 && cachedSlowStarted == 1, "cached winner 2500ms stagger avoids duplicate race");
    /* Immediate transport error on cached winner advances immediately without waiting 2500ms */
    __block int failFastStarted = 0;
    uint64_t ffBegin = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    r = mp_race_routes(host, routes, ^dispatch_block_t(NSDictionary *route, mp_route_reply_t reply) {
        ++failFastStarted;
        if (!route.count) reply(0, nil);
        else reply(200, [NSData data]);
        return ^{};
    });
    double ffElapsed = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - ffBegin) / 1000000.0;
    check(r.status == 200 && failFastStarted == 2 && ffElapsed < 500, "cached winner transport error advances immediately");
    r=mp_race_routes(host,mp_proxy_routes(@"http://new.test:7000",@{},@{}),
                     ^dispatch_block_t(NSDictionary *route,mp_route_reply_t reply) {
        check(route.count>0, "changed proxy invalidates cached route");
        reply(429,nil);
        return ^{};
    });
    check(r.status==429, "rate limit authoritative");
    printf("PASS B04 custom / environment / system HTTP+HTTPS+SOCKS, fallback %.1fms, route memory, 429 no retry\n",elapsed);
}

@interface FixtureMonitor : MPQuotaMonitor {
    dispatch_group_t _online;
}
@end

@implementation FixtureMonitor
- (instancetype)init {
    self = [super init];
    if (self) {
        _online=dispatch_group_create();
        for (int i=0;i<3;i++) dispatch_group_enter(_online);
    }
    return self;
}
- (void)join {
    check(!NSThread.isMainThread, "provider on worker");
    dispatch_group_leave(_online);
    long result=dispatch_group_wait(_online,dispatch_time(DISPATCH_TIME_NOW, 4*NSEC_PER_SEC));
    check(result==0, "all three workers overlap");
}
- (void)sampleClaude:(mp_provider_quota_t *)q {
    [self join];
    q->available=true;
    q->primary_used_pct=11;
    q->updated_at=mp_now_sec();
    q->loading=false;
}
- (void)sampleCodex:(mp_provider_quota_t *)q force:(BOOL)force {
    [self join];
    check(force,"manual refresh preserved");
    q->available=true;
    q->primary_used_pct=22;
    q->updated_at=mp_now_sec();
    q->loading=false;
}
- (void)sampleGemini:(mp_provider_quota_t *)gemini thirdParty:(mp_provider_quota_t *)third {
    if (gemini->available) [self join]; // First invocation is hidden AGY only.
    mp_refresh_agy(agyFixture,gemini,third);
}
@end

static void testGroup(void) {
    FixtureMonitor *monitor = [FixtureMonitor new];
    __block int background=0, visible=0;
    monitor.onBackgroundUpdate=^(const mp_ai_quota_t *q) {
        check(!NSThread.isMainThread && !q->refreshing && q->agy_gemini.available && q->agy_3p.available,
              "coherent background snapshot");
        ++background;
    };
    monitor.onUpdate=^(const mp_ai_quota_t *q) {
        check(NSThread.isMainThread,"publish on main");
        if (q->refreshing) return;
        check(q->agy_gemini.available && q->agy_3p.available && !q->agy_gemini.loading &&
              !q->agy_3p.loading, "both buckets published");
        if (!visible) check(!q->claude.available && !q->codex.available && !q->last_refresh_at, "hidden only AGY");
        else check(q->claude.primary_used_pct==11 && q->codex.primary_used_pct==22 && q->last_refresh_at>0,
                   "one atomic group publication");
        ++visible;
    };
    [monitor refreshAGYIfStale];
    [monitor refreshIfStale:YES]; // visible request coalesced behind hidden
    [monitor refreshIfStale:NO];
    NSDate *end=[NSDate dateWithTimeIntervalSinceNow:12];
    while (visible<2 && end.timeIntervalSinceNow>0) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    check(visible==2 && background==2, "group did not finish");
    [monitor refreshAGYIfStale];
    [monitor refreshIfStale:YES];
    [monitor refreshIfStale:NO];
    check(!monitor.quota->refreshing, "throttled");
    struct stat st;
    check(!stat(mp_quota_cache_path().fileSystemRepresentation,&st) && (st.st_mode&0777)==0600,"private cache");
    MPQuotaMonitor *loaded=[MPQuotaMonitor new];
    [loaded loadCachedSync];
    const mp_ai_quota_t *q=loaded.quota;
    check(q->claude.primary_used_pct==11 && q->codex.primary_used_pct==22 &&
          q->agy_gemini.available && q->agy_3p.available && q->agy_3p.secondary_used_pct==100 &&
          !q->agy_3p.primary_resets_at,"4 pools restored");
    check(![mp_quota_cache_path() containsString:@"/.claude/"] &&
          [NSFileManager.defaultManager contentsOfDirectoryAtPath:mp_quota_cache_path().stringByDeletingLastPathComponent
                                                            error:NULL].count==1,"one cache file outside ~/.claude");
    puts("PASS E2 hidden AGY only -> 3 overlapping jobs / 4 pools, main + background updates, 0600 cache");
}

/* ---- Throttles ---- */
@interface CountMonitor : MPQuotaMonitor
@property(nonatomic) int full, agy;
@end
@implementation CountMonitor
- (void)beginRefresh:(BOOL)force agyOnly:(BOOL)only {
    (void)force;
    if (only) self.agy++; else self.full++;
    [self setValue:@(mp_now_sec()) forKey:only ? @"lastAgyStartAt" : @"lastStartAt"];
}
@end

static void spin(double seconds) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static void desktopFile(NSString *text, int64_t mtime) {
    NSString *file=fixture(@"Library/Application Support/Claude/plan-usage-history.json",text);
    struct timespec t[2]={{mtime,0},{mtime,0}};
    check(!utimensat(AT_FDCWD,file.fileSystemRepresentation,t,0),"fixture mtime");
}

/* Lets the monitor look at the file again and reports how many refreshes that started. */
static int probes(CountMonitor *m, int64_t startedAgo) {
    int before=m.full;
    for (int i=0;i<3;i++) {
        [m setValue:@(mp_now_sec()-startedAgo) forKey:@"lastStartAt"];
        [m setValue:@0 forKey:@"lastProbeAt"];
        [m refreshIfStale:NO];
        spin(0.15);
    }
    return m.full-before;
}

static void testStorms(void) {
    int64_t now=mp_now_sec();
    CountMonitor *m=[CountMonitor new];
    mp_ai_quota_t *q=(mp_ai_quota_t *)m.quota;
    q->claude.available=q->codex.available=true;
    q->claude.updated_at=now-1000;

    /* A Desktop file newer than our numbers starts one refresh, not one every 5 s for as long as it is newer. */
    desktopFile(@"{}",now-100);
    check(probes(m,6)==1,"one refresh per Desktop file version");
    desktopFile(@"{ }",now-100);
    check(probes(m,6)==1,"same mtime, other size");
    desktopFile(@"{ }",now-90);
    check(probes(m,6)==1,"new mtime");
    desktopFile(@"{  }",now-995);
    check(probes(m,6)==0,"file older than our numbers");
    desktopFile(@"{}",now-80);
    check(probes(m,2)==0,"5 s between refreshes");

    /* States nobody can fix by trying again wait the full period. Real failures retry after 30 s. */
    unlink(mp_claude_desktop_usage_path().fileSystemRepresentation);
    struct { const char *error; BOOL soon; } cases[]={
        {"未登录Claude",NO},{"自定义接口",NO},{"Token过期",NO},{"钥匙串未授权",NO},{"钥匙串超时",NO},{"请求受限",NO},
        {"代理配置无效",NO},{"API Key模式",NO},{"未登录Codex",NO},{"未安装Codex",NO},{"网络不可用",YES},{"刷新失败",YES},{"",YES},
    };
    for (size_t i=0;i<sizeof cases/sizeof *cases;i++) {
        for (int available=0;available<2;available++) {
            memset(&q->codex,0,sizeof q->codex);
            q->codex.available=q->codex.stale=available;
            mp_set_cstr(q->codex.error_msg,sizeof q->codex.error_msg,cases[i].error);
            int before=m.full;
            [m setValue:@(now-40) forKey:@"lastStartAt"];
            [m refreshIfStale:NO];
            check((m.full-before==1)==cases[i].soon,cases[i].error);
            [m setValue:@(now-301) forKey:@"lastStartAt"];
            before=m.full;
            [m refreshIfStale:NO];
            check(m.full-before==1,"still refreshed after 300 s");
        }
    }
    /* A clock set back does not stop refreshes. */
    int before=m.full;
    [m setValue:@(now+9999) forKey:@"lastStartAt"];
    [m refreshIfStale:NO];
    check(m.full-before==1,"clock set back");

    /* Hidden AGY: one throttle, and waking up ends it. */
    [m refreshAGYIfStale];
    [m refreshAGYIfStale];
    check(m.agy==1,"300 s between hidden refreshes");
    mp_claude_state_t *st=(mp_claude_state_t *)((char *)(__bridge void *)m+ivar_getOffset(class_getInstanceVariable(MPQuotaMonitor.class,"_claude")));
    mp_keychain_result(st,MPClaudeCredTimeout);
    check(mp_keychain_waits(st,now),"timeout backs off");
    [m systemDidWake];
    [m refreshAGYIfStale];
    check(m.agy==2 && !mp_keychain_waits(st,now),"wake clears both");
    puts("PASS one refresh per Desktop file version, no 30 s retries for permanent states, wake resets backoff");
}

static void testKeychain(void) {
    check(mp_keychain_backoff(1)==300 && mp_keychain_backoff(2)==600 && mp_keychain_backoff(4)==2400 &&
          mp_keychain_backoff(5)==3600 && mp_keychain_backoff(1000)==3600,"bounded exponential backoff");
    mp_claude_state_t st={0};
    int64_t now=mp_now_sec();
    check(!mp_keychain_waits(&st,now),"no backoff at first");
    mp_keychain_result(&st,MPClaudeCredTimeout);
    mp_keychain_result(&st,MPClaudeCredTimeout);
    check(mp_keychain_waits(&st,now+500) && !mp_keychain_waits(&st,now+700),"second timeout waits 600 s");
    check(!mp_keychain_waits(&st,now-86400),"clock set back");
    mp_keychain_result(&st,MPClaudeCredOK);
    check(!mp_keychain_waits(&st,now) && !atomic_load(&st.keychainTimeouts),"success ends the backoff");

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SecTrustedApplicationRef reader=NULL, other=NULL;
    OSStatus a=SecTrustedApplicationCreateFromPath("/usr/bin/security",&reader);
    OSStatus b=SecTrustedApplicationCreateFromPath("/usr/bin/true",&other);
#pragma clang diagnostic pop
    check(a==errSecSuccess && b==errSecSuccess,"trusted application fixtures");
    check(mp_acl_allows(NULL,"/usr/bin/security"),"NULL list: any program");
    check(!mp_acl_allows((__bridge CFArrayRef)@[],"/usr/bin/security"),"empty list: always ask");
    check(!mp_acl_allows((__bridge CFArrayRef)@[(__bridge id)other],"/usr/bin/security"),"somebody else's item");
    check(mp_acl_allows((__bridge CFArrayRef)@[(__bridge id)other,(__bridge id)reader],"/usr/bin/security"),"reader listed");
    CFRelease(reader);
    CFRelease(other);
    puts("PASS Keychain ACL application list and 300 s..3600 s timeout backoff");
}

/* Refreshes Claude with the Keychain backed off, so only local files answer. */
static mp_provider_quota_t localClaude(const mp_provider_quota_t *prev, mp_claude_state_t *st) {
    mp_provider_quota_t q=*prev;
    atomic_store(&st->keychainUntil,mp_now_sec()+300);
    mp_refresh_claude(&q,st);
    return q;
}

static void testClaudeOrganization(void) {
    int64_t now=mp_now_sec();
    NSString *profile=@"{\"oauthAccount\":{\"organizationUuid\":\"%@\",\"planDisplayName\":\"%@\"}}";
    NSString *usage=@"{\"updated_at\":%lld,%@\"seven_day\":{\"utilization\":61}}";
    void (^abtop)(int64_t,NSString *)=^(int64_t at,NSString *org) {
        fixture(@".claude/abtop-rate-limits.json",[NSString stringWithFormat:usage,at,org]);
    };
    mp_claude_state_t st={0};
    mp_provider_quota_t old={.available=true,.primary_used_pct=80,.primary_window_mins=10080,.updated_at=now-400};
    mp_set_cstr(old.account_id,sizeof old.account_id,"org-a");
    mp_set_cstr(old.plan_label,sizeof old.plan_label,"Max 20x");

    fixture(@".claude.json",[NSString stringWithFormat:profile,@"org-a",@"Ultra"]);
    abtop(now-20,@"\"organization_uuid\":\"org-b\",");
    mp_provider_quota_t q=localClaude(&old,&st);
    check(q.primary_used_pct==80 && q.stale && !strcmp(q.error_msg,"钥匙串超时"),"abtop file of another organization");
    abtop(now-20,@"");
    q=localClaude(&old,&st);
    check(q.primary_used_pct==61 && !q.stale && !strcmp(q.source,"abtop"),"unattributed file, no switch seen");

    /* Switch: numbers and plan name of the old organization go, and its abtop file stays out. */
    fixture(@".claude.json",@"{\"oauthAccount\":{\"organizationUuid\":\"org-b\"}}");
    q=localClaude(&old,&st);
    check(!q.available && !q.plan_label[0] && !strcmp(q.account_id,"org-b") && atomic_load(&st.orgSince)>=now,"switch clears the old plan");
    q=localClaude(&q,&st);
    check(!q.available,"file written before the switch stays out on the next refresh too");
    abtop(now+30,@"");
    q=localClaude(&q,&st);
    check(q.available && q.primary_used_pct==61,"file written after the switch");
    abtop(now-20,@"\"data\":{\"org\":\"org-b\"},");
    mp_provider_quota_t none={0};
    q=localClaude(&none,&st);
    check(q.available,"older file that names the right organization");
    unlink(mp_abtop_path().fileSystemRepresentation);
    unlink(mp_claude_json_path().fileSystemRepresentation);
    puts("PASS Claude organization switch drops the old plan and foreign or older abtop readings");
}

static void testParsers(void) {
    /* 2026-12-14T18:00:00Z is 12:00 in Chicago. */
    const int64_t now=1797271200;
    check(mp_parse_claude_cli_reset(@"3pm (America/Chicago)",now,5)==now+3*3600,"clock");
    check(mp_parse_claude_cli_reset(@"at 3pm (America/Chicago)",now,5)==now+3*3600,"clock with at");
    check(mp_parse_claude_cli_reset(@"Dec 16 at 12pm (America/Chicago)",now,168)==now+2*86400,"date");
    check(mp_parse_claude_cli_reset(@"Dec 16, 2026 at 12:30pm (UTC)",now,168)==now+2*86400-5*3600-1800,"date with year");
    check(mp_parse_claude_cli_reset(@"11am (America/Chicago)",now,5)==now+23*3600,"clock already past means tomorrow");
    for (NSString *bad in @[@"",@"  ",@"()",@"(UTC)",@"at (UTC)",@"3pm (Mars/Olympus)",@"Dec 12 at (UTC)",@"13pm",@"0am",
                            @"Feb 30 at 3pm (UTC)",@"Mar 3 at 3pm (UTC)"])
        check(mp_parse_claude_cli_reset(bad,now,168)==0,bad.UTF8String);
    int64_t local=mp_parse_claude_cli_reset(@"3pm",now,24);
    check(local>=now && local==mp_parse_claude_cli_reset(@"3pm ()",now,24) && local==mp_parse_claude_cli_reset(@"3pm ( )",now,24),
          "empty zone means local");

    NSDictionary *(^camel)(id)=^(id reset) {
        NSMutableDictionary *w=[@{@"used_percent":@12,@"limit_window_seconds":@18000} mutableCopy];
        if (reset) w[@"reset_at"]=reset;
        return mp_codex_wham_window_to_camel(w);
    };
    check([camel(@(now))[@"resetsAt"] longLongValue]==now && [camel(@"2026-12-14T18:00:00Z")[@"resetsAt"] longLongValue]==now &&
          [camel(@"1797271200")[@"resetsAt"] longLongValue]==now && [camel(@(now))[@"windowDurationMins"] intValue]==300,"reset_at forms");
    for (id empty in @[@"",@" ",NSNull.null,@"soon",@0,@-5]) check([camel(empty)[@"resetsAt"] isEqual:@0],"reset_at unknown");
    check([camel(nil)[@"resetsAt"] isEqual:@0],"reset_at missing");
    NSDictionary *after=mp_codex_wham_window_to_camel(@{@"used_percent":@12,@"reset_at":@"",@"reset_after_seconds":@600});
    check(llabs([after[@"resetsAt"] longLongValue]-mp_now_sec()-600)<=2,"reset_after_seconds");
    check(!mp_codex_wham_window_to_camel(@{@"used_percent":@""}),"no percentage, no window");

    float used=0; int64_t reset=-1;
    for (id empty in @[@"",NSNull.null]) {
        check(mp_agy_window(@{@"window":empty,@"remaining_fraction":@1,@"reset_time":empty},@"5h",&used,&reset) &&
              used==0 && reset==0,"empty fields of a full window");
        check(!mp_agy_window(@{@"window":@"5h",@"remaining_fraction":@0.5,@"reset_time":empty},@"5h",&used,&reset),
              "a used window needs its reset time");
    }
    check(!mp_agy_window(@{@"window":@"weekly",@"remaining_fraction":@1},@"5h",&used,&reset) &&
          !mp_agy_window(@{@"window":@5,@"remaining_fraction":@1},@"5h",&used,&reset) &&
          !mp_agy_window(@{@"remaining_fraction":@1,@"reset_time":@"later"},@"5h",&used,&reset),"wrong window");
    puts("PASS empty and malformed reset fields: Claude CLI, Codex wham, agy");
}

/* ---- Cached numbers ---- */
static mp_provider_quota_t provider(float used, int64_t at, const char *account, const char *error) {
    mp_provider_quota_t p={.available=used>=0,.primary_used_pct=used>=0?used:0,.updated_at=at};
    mp_set_cstr(p.account_id,sizeof p.account_id,account);
    mp_set_cstr(p.error_msg,sizeof p.error_msg,error);
    return p;
}

static void testAdoption(void) {
    const mp_provider_quota_t cached=provider(40,1000,"a","");
    mp_provider_quota_t live=provider(-1,0,"","");
    check(mp_adopt_cached(&live,&cached) && live.primary_used_pct==40 && !live.stale,"nothing live yet");
    check(!mp_adopt_cached(&live,&cached),"same numbers change nothing");
    live=provider(50,2000,"a","");
    check(!mp_adopt_cached(&live,&cached) && live.primary_used_pct==50,"newer network answer wins");
    live=provider(50,900,"a","");
    check(mp_adopt_cached(&live,&cached) && live.primary_used_pct==40,"newer cache wins");
    live=provider(-1,0,"b","网络不可用");
    check(!mp_adopt_cached(&live,&cached) && !live.available,"numbers of the previous account stay gone");
    live=provider(-1,0,"a","网络不可用");
    live.loading=true;
    check(mp_adopt_cached(&live,&cached) && live.stale && live.loading && live.updated_at==1000 &&
          !strcmp(live.error_msg,"网络不可用"),"failed refresh keeps its reason over old numbers");
    live=provider(-1,0,"","API Key模式");
    check(!mp_adopt_cached(&live,&cached) && !live.available,"API key mode has no plan numbers");
    mp_provider_quota_t label=provider(-1,0,"a","");
    mp_set_cstr(label.plan_label,sizeof label.plan_label,"Ultra");
    live=provider(-1,0,"","");
    check(mp_adopt_cached(&live,&label) && !strcmp(live.plan_label,"Ultra") && !live.available && !mp_adopt_cached(&live,&label),
          "plan name without numbers");
    puts("PASS cached numbers merge by account, time and failure state");
}

/* A refresh in flight while the cache arrives. */
@interface SlowMonitor : MPQuotaMonitor
@property(nonatomic) dispatch_semaphore_t gate;
@end
@implementation SlowMonitor
- (void)sampleClaude:(mp_provider_quota_t *)q {
    dispatch_semaphore_wait(self.gate,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC));
    mp_set_cstr(q->error_msg,sizeof q->error_msg,"网络不可用");
    q->loading=false;
}
- (void)sampleCodex:(mp_provider_quota_t *)q force:(BOOL)f {
    (void)f;
    *q=provider(77,mp_now_sec()+1,"current","");
}
- (void)sampleGemini:(mp_provider_quota_t *)g thirdParty:(mp_provider_quota_t *)t { g->loading=t->loading=false; }
@end

static void testAsyncCache(void) {
    NSFileManager *fm=NSFileManager.defaultManager;
    int64_t now=mp_now_sec();
    NSString *fresh=mp_quota_cache_path(), *legacy=mp_legacy_quota_cache_path();
    unlink(fresh.fileSystemRepresentation);
    unlink(mp_codex_cache_path().fileSystemRepresentation);
    mp_ai_quota_t old={0};
    old.claude=provider(33,now-20,"org-a","");
    old.codex=provider(44,now-20,"current","");
    old.agy_gemini=provider(55,now-20,"","");
    /* Written by 4.2 at the old place. */
    mp_write_summary_cache(&old);
    [fm createDirectoryAtPath:legacy.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    unlink(legacy.fileSystemRepresentation);
    check(!rename(fresh.fileSystemRepresentation,legacy.fileSystemRepresentation),"legacy fixture");

    __block int background=0, ui=0;
    void (^watch)(MPQuotaMonitor *)=^(MPQuotaMonitor *m) {
        background=ui=0;
        m.onBackgroundUpdate=^(const mp_ai_quota_t *q) { check(!NSThread.isMainThread,"worker hook"); (void)q; ++background; };
        m.onUpdate=^(const mp_ai_quota_t *q) { check(NSThread.isMainThread,"main hook"); (void)q; ++ui; };
    };
    MPQuotaMonitor *m=[MPQuotaMonitor new];
    watch(m);
    [m loadCachedAsync];
    check(!m.quota->claude.available && !ui,"nothing read on the calling thread");
    for (int i=0;i<200 && (ui<1 || ![fm fileExistsAtPath:fresh]);i++) spin(0.02);
    const mp_ai_quota_t *q=m.quota;
    check(ui==1 && background==1 && q->claude.primary_used_pct==33 && q->codex.primary_used_pct==44 &&
          q->agy_gemini.primary_used_pct==55 && !q->last_refresh_at && !q->refreshing,"old location still read, published once");
    mp_ai_quota_t moved={0};
    struct stat st;
    check(mp_load_summary(fresh,&moved) && moved.codex.primary_used_pct==44 &&
          !stat(fresh.fileSystemRepresentation,&st) && (st.st_mode&0777)==0600,"migrated to ~/.cache");

    /* From now on the old file is not looked at, so a lost disk behind ~/.claude costs nothing. */
    old.claude.primary_used_pct=99;
    old.claude.updated_at=now;
    mp_atomic_write_0600(legacy,[NSJSONSerialization dataWithJSONObject:@{@"claude":mp_provider_to_dict(&old.claude)} options:0 error:NULL]);
    m=[MPQuotaMonitor new];
    watch(m);
    [m loadCachedAsync];
    for (int i=0;i<200 && ui<1;i++) spin(0.02);
    spin(0.1);
    check(ui==1 && m.quota->claude.primary_used_pct==33,"new location only");

    /* Another organization or Codex account is signed in now. */
    fixture(@".claude.json",@"{\"oauthAccount\":{\"organizationUuid\":\"org-z\",\"planDisplayName\":\"Ultra\"}}");
    fixture(@".codex/auth.json",@"{\"tokens\":{\"account_id\":\"someone-else\",\"access_token\":\"x\"}}");
    m=[MPQuotaMonitor new];
    watch(m);
    [m loadCachedAsync];
    for (int i=0;i<200 && ui<1;i++) spin(0.02);
    check(!m.quota->claude.available && !strcmp(m.quota->claude.plan_label,"Ultra") && !m.quota->codex.available &&
          m.quota->agy_gemini.available,"accounts switched while the app was closed");
    unlink([fixtureHome stringByAppendingPathComponent:@".claude.json"].fileSystemRepresentation);
    unlink([fixtureHome stringByAppendingPathComponent:@".codex/auth.json"].fileSystemRepresentation);

    /* The cache lands in the middle of a refresh: shown at once, still refreshing. Then the failed pool keeps
     * the cached numbers as stale and the answered pool keeps its newer ones. */
    SlowMonitor *slow=[SlowMonitor new];
    slow.gate=dispatch_semaphore_create(0);
    watch(slow);
    [slow refreshIfStale:YES];
    check(slow.quota->refreshing && ui==1,"refresh started first");
    [slow loadCachedAsync];
    for (int i=0;i<200 && ui<2;i++) spin(0.02);
    check(slow.quota->refreshing && slow.quota->claude.loading && slow.quota->claude.primary_used_pct==33,"cache shown during refresh");
    dispatch_semaphore_signal(slow.gate);
    for (int i=0;i<200 && slow.quota->refreshing;i++) spin(0.02);
    q=slow.quota;
    check(!q->refreshing && q->claude.available && q->claude.stale && q->claude.primary_used_pct==33 && !q->claude.loading &&
          !strcmp(q->claude.error_msg,"网络不可用") && q->codex.primary_used_pct==77 && q->agy_gemini.primary_used_pct==55 &&
          q->last_refresh_at>0,"late refresh does not erase the cache, nor the cache the refresh");
    /* And a cache read that finishes last changes nothing. */
    int shown=ui;
    [slow loadCachedAsync];
    spin(0.3);
    check(slow.quota->codex.primary_used_pct==77 && ui==shown,"late cache does not go back in time");
    unlink(legacy.fileSystemRepresentation);
    unlink(fresh.fileSystemRepresentation);
    puts("PASS cache loads off main, migrates once, follows account switches and merges with a running refresh");
}

@interface AgeMonitor : MPQuotaMonitor
@end
@implementation AgeMonitor
- (void)sampleClaude:(mp_provider_quota_t *)q { check(NO,"unexpected Claude"); (void)q; }
- (void)sampleCodex:(mp_provider_quota_t *)q force:(BOOL)f { check(NO,"unexpected Codex"); (void)q; (void)f; }
- (void)sampleGemini:(mp_provider_quota_t *)gemini thirdParty:(mp_provider_quota_t *)third {
    mp_refresh_agy(agyFixture,gemini,third);
}
@end

@interface TriggerMonitor : MPQuotaMonitor
@property(nonatomic) BOOL launched;
@end
@implementation TriggerMonitor
- (void)beginRefresh:(BOOL)force agyOnly:(BOOL)only {
    check(!force && !only,"full auto refresh");
    self.launched=YES;
}
@end

static void testAging(void) {
    int64_t now=mp_now_sec();
    AgeMonitor *m=[AgeMonitor new];
    [m loadCachedSync];
    mp_ai_quota_t *q=(mp_ai_quota_t *)m.quota;
    q->claude.updated_at=now-301;
    q->codex.stale=true;
    q->codex.updated_at=now;
    [m refreshAGYIfStale];
    NSDate *end=[NSDate dateWithTimeIntervalSinceNow:5];
    while (m.quota->refreshing && end.timeIntervalSinceNow>0) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    check(!m.quota->refreshing && q->claude.stale && q->codex.stale,"hidden refresh ages prior providers");
    TriggerMonitor *trigger=[TriggerMonitor new];
    mp_ai_quota_t *fresh=(mp_ai_quota_t *)trigger.quota;
    fresh->claude.available=fresh->codex.available=true;
    fresh->last_refresh_at=now-292;
    [trigger setValue:@(now-300) forKey:@"lastStartAt"];
    [trigger refreshIfStale:NO];
    check(trigger.launched,"300 seconds start-to-start");
    puts("PASS hidden AGY-only re-ages cached providers, sticky stale and 300s start-to-start throttle");
}

static void testCodexIdentity(void) {
    int64_t now=mp_now_sec(), backoff=now+600, age=0;
    NSDictionary *data=@{@"accountId":@"current",@"rateLimits":@{@"primary":@{@"usedPercent":@31}}};
    mp_provider_quota_t q={0};
    mp_codex_write_cache(data,now-900); // new file with old embedded timestamp
    check(mp_codex_read_cache(&q,&age) && age>=900,"touch cannot freshen shared cache");
    NSDictionary *auth=@{@"tokens":@{@"account_id":@"current"}};
    mp_refresh_codex(&q,NO,&backoff,auth);
    check(q.stale && q.available,"stale fallback");
    mp_codex_write_cache(data,now);
    mp_set_cstr(q.account_id,sizeof q.account_id,"previous");
    mp_refresh_codex(&q,NO,&backoff,auth);
    check(q.available && !q.stale && !strcmp(q.account_id,"current"),"independent matching cache retained");
    NSDictionary *changed=@{@"tokens":@{@"account_id":@"changed"}};
    mp_refresh_codex(&q,NO,&backoff,changed);
    check(!q.available,"account switch invalidates both previous and fresh shared cache");
    mp_set_cstr(q.account_id,sizeof q.account_id,"changed");
    q.available=true;
    q.primary_used_pct=17;
    mp_refresh_codex(&q,NO,&backoff,changed);
    check(q.stale && q.primary_used_pct==17 && !strcmp(q.account_id,"changed"),"foreign cache blocked with valid previous account");

    /* A manual refresh that gets no answer is stale, even over a cache written a second ago. */
    mp_codex_write_cache(data,now);
    memset(&q,0,sizeof q);
    backoff=now+600;
    mp_refresh_codex(&q,YES,&backoff,auth);
    check(q.available && q.stale && q.primary_used_pct==31 && !strcmp(q.error_msg,"请求受限"),"failed force refresh is stale");
    /* The newer of our own snapshot and the shared file survives a failure. */
    q.updated_at=now+5;
    q.primary_used_pct=44;
    mp_refresh_codex(&q,YES,&backoff,auth);
    check(q.stale && q.primary_used_pct==44,"newer snapshot kept on failure");
    mp_codex_write_cache(@{@"accountId":@"other",@"rateLimits":@{@"primary":@{@"usedPercent":@31}}},now);

    /* Missing ~/.codex/auth.json (auth == nil) returns MPCodexHttpUnauth and never spawns codex */
    NSString *sentinelMarker = [fixtureHome stringByAppendingPathComponent:@"codex_spawned.flag"];
    fixture(@".local/bin/codex", [NSString stringWithFormat:@"#!/bin/sh\ntouch '%@'\nexit 0\n", sentinelMarker]);
    mp_codex_http_outcome_t outc = MPCodexHttpOK;
    int64_t noBackoff = 0;
    check(mp_codex_http_rate_limits(nil, nil, &noBackoff, &outc) == nil && outc == MPCodexHttpUnauth,
          "missing auth.json -> MPCodexHttpUnauth");
    mp_provider_quota_t qUnauth = {0};
    mp_refresh_codex(&qUnauth, YES, &noBackoff, nil);
    check(qUnauth.available && strcmp(qUnauth.error_msg, "未登录Codex") == 0, "missing auth with cache reports error");
    check(![NSFileManager.defaultManager fileExistsAtPath:sentinelMarker], "codex app-server not spawned (cached)");
    unlink(mp_codex_cache_path().fileSystemRepresentation);
    memset(&qUnauth, 0, sizeof qUnauth);
    mp_refresh_codex(&qUnauth, YES, &noBackoff, nil);
    check(!qUnauth.available && strcmp(qUnauth.error_msg, "未登录Codex") == 0, "missing auth without cache error_msg");
    check(![NSFileManager.defaultManager fileExistsAtPath:sentinelMarker], "codex app-server not spawned when unauthenticated");

    /* Timeout detection in mp_quota_read_json_ex */
    char *sleepArgv[] = { "/bin/sleep", "5", NULL };
    pid_t spid = 0;
    int sfd = mp_quota_spawn(sleepArgv, environ, &spid);
    check(sfd >= 0, "spawn sleep");
    BOOL timedOut = NO;
    check(mp_quota_read_json_ex(sfd, spid, 1, &timedOut) == nil && timedOut, "timeout flagged");

    puts("PASS Codex embedded age, independent previous/cache identity checks, account switch under backoff, unauth no-spawn");
}

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        check(argc==2,"private test directory argument");
        fixtureHome=[@(argv[1]) stringByStandardizingPath];
        if (!fixtureHome.isAbsolutePath) fixtureHome=[NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:fixtureHome];
        fixtureHome=fixtureHome.stringByResolvingSymlinksInPath;
        BOOL made=[NSFileManager.defaultManager createDirectoryAtPath:fixtureHome withIntermediateDirectories:YES
                                                          attributes:@{NSFilePosixPermissions:@0700} error:NULL];
        check(made && ![NSFileManager.defaultManager contentsOfDirectoryAtPath:fixtureHome error:NULL].count,"empty fixture fixtureHome");
        signal(SIGTERM,SIG_IGN);
        testCLI();
        testSchema();
        testRoutes();
        testGroup();
        testAging();
        testKeychain();
        testParsers();
        testAdoption();
        testClaudeOrganization();
        testStorms();
        testAsyncCache();
        testCodexIdentity();
    }
}
