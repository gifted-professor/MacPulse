/*
 * Unit & integration tests for MPCodexAccountManager (zero-proxy GPT OAuth switcher).
 * Uses isolated temporary HOME directories and mock CLI binaries — never touches
 * the real user ~/.codex or ~/.config/magpie.
 */
#import "MPCodexAccountManager.h"
#import "MPDashboardView.h"
#import "MPSettings.h"
#import <QuartzCore/QuartzCore.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static void require(BOOL ok, const char *what) {
    if (!ok) {
        fprintf(stderr, "FAIL codex_accounts: %s\n", what);
        exit(1);
    }
}

static BOOL waitFor(double seconds, BOOL (^done)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!done()) {
        if (end.timeIntervalSinceNow <= 0) return NO;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    return YES;
}

static NSString *b64url(NSDictionary *dict) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:dict options:0 error:NULL];
    NSMutableString *s = [[d base64EncodedStringWithOptions:0] mutableCopy];
    [s replaceOccurrencesOfString:@"+" withString:@"-" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"/" withString:@"_" options:0 range:NSMakeRange(0, s.length)];
    while ([s hasSuffix:@"="]) [s deleteCharactersInRange:NSMakeRange(s.length - 1, 1)];
    return s;
}

static NSString *fakeJWT(NSString *email, NSString *acctId, NSString *plan) {
    NSString *h = b64url(@{ @"alg": @"RS256" });
    NSString *p = b64url(@{
        @"email": email,
        @"exp": @1, /* The native refresh must stop before any network request. */
        @"https://api.openai.com/auth": @{
            @"chatgpt_account_id": acctId,
            @"chatgpt_plan_type": plan,
        }
    });
    return [NSString stringWithFormat:@"%@.%@.sig", h, p];
}

static NSDictionary *fakeAuth(NSString *email, NSString *acctId, NSString *plan, NSString *rt) {
    return @{
        @"auth_mode": @"chatgpt",
        @"OPENAI_API_KEY": NSNull.null,
        @"tokens": @{
            @"id_token": fakeJWT(email, acctId, plan),
            @"access_token": fakeJWT(email, acctId, plan),
            @"refresh_token": rt,
            @"account_id": acctId,
        },
        @"last_refresh": @"2026-12-16T00:00:00Z",
    };
}

static void writeJSON(NSString *path, id obj) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES
                   attributes:@{ NSFilePosixPermissions: @0700 }
                        error:NULL];
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingPrettyPrinted error:NULL];
    require(d && [d writeToFile:path atomically:YES] && chmod(path.fileSystemRepresentation, 0600) == 0, "write fixture json");
}

static NSString *writeScript(NSString *path, NSString *body) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES
                   attributes:@{ NSFilePosixPermissions: @0700 }
                        error:NULL];
    require([body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL] &&
            chmod(path.fileSystemRepresentation, 0700) == 0, "write script");
    return path;
}

static void testMagpieBackend(NSString *root) {
    NSString *home = [root stringByAppendingPathComponent:@"magpie-home"];
    NSDictionary *authA = fakeAuth(@"alpha@test.invalid", @"acct-alpha", @"prolite", @"rt_alpha");
    NSDictionary *authB = fakeAuth(@"beta@test.invalid", @"acct-beta", @"pro", @"rt_beta");
    writeJSON([home stringByAppendingPathComponent:@".codex/auth.json"], authA);
    NSString *configPath = [home stringByAppendingPathComponent:@".codex/config.toml"];
    require([@"model = \"gpt-6.3-astra\"\n" writeToFile:configPath atomically:YES encoding:NSUTF8StringEncoding error:NULL], "write config.toml");

    writeJSON([home stringByAppendingPathComponent:@".config/magpie/logins.json"], @[
        @{ @"id": @"a1", @"order": @1, @"agent": @"codex", @"user": @"alpha@test.invalid", @"plan": @"prolite", @"on": @YES, @"auth": authA },
        @{ @"id": @"b2", @"order": @2, @"agent": @"codex", @"user": @"beta@test.invalid", @"plan": @"pro", @"on": @NO, @"auth": authB },
    ]);
    writeJSON([home stringByAppendingPathComponent:@".config/magpie/quotas.json"], @{
        @"codex/alpha@test.invalid": @{
            @"at": @"2026-12-17T20:00:00Z",
            @"quota": @{ @"windows": @[ @{ @"name": @"7 days", @"used": @100, @"resetsAt": @"2026-12-21T12:00:00Z" } ] }
        },
        @"codex/beta@test.invalid": @{
            @"at": @"2026-12-17T20:00:00Z",
            @"quota": @{ @"windows": @[ @{ @"name": @"7 days", @"used": @42, @"resetsAt": @"2026-12-21T18:00:00Z" } ] }
        },
    });

    /* Mock magpie CLI that enforces MAGPIE_NO_KEYCHAIN=1 and swaps ~/.codex/auth.json cleanly. */
    NSString *mockMagpie = writeScript([root stringByAppendingPathComponent:@"bin/magpie"],
        @"#!/usr/bin/python3\n"
         "import json, os, sys, pathlib\n"
         "assert os.environ.get('MAGPIE_NO_KEYCHAIN') == '1'\n"
         "home = pathlib.Path(os.environ['HOME'])\n"
         "logins = json.loads((home / '.config/magpie/logins.json').read_text())\n"
         "active_id = json.loads((home / '.codex/auth.json').read_text())['tokens']['account_id']\n"
         "args = sys.argv[1:]\n"
         "if args == ['accounts', 'codex', '--json']:\n"
         "    out = []\n"
         "    for item in logins:\n"
         "        aid = item['auth']['tokens']['account_id']\n"
         "        used = 100 if item['user'].startswith('alpha') else 42\n"
         "        out.append({'agent':'codex','user':item['user'],'plan':item['plan'],'active':aid==active_id,\n"
         "                    'windows':[{'name':'7 days','used':used,'resetsAt':'2026-12-21T18:00:00Z'}]})\n"
         "    print(json.dumps(out))\n"
         "elif len(args) == 4 and args[:3] == ['accounts', 'switch', 'codex']:\n"
         "    target = args[3]\n"
         "    for item in logins:\n"
         "        if item['user'] == target:\n"
         "            (home / '.codex/auth.json').write_text(json.dumps(item['auth']))\n"
         "            os.chmod(home / '.codex/auth.json', 0o600)\n"
         "            print('switched to', target)\n"
         "            sys.exit(0)\n"
         "    sys.exit(2)\n"
         "elif args == ['accounts', 'add', 'codex']:\n"
         "    import time; time.sleep(10)\n"
         "else:\n"
         "    sys.exit(3)\n");

    MPCodexAccountManager *mgr = [MPCodexAccountManager new];
    mgr.overrideHome = home;
    mgr.overrideMagpieBinary = mockMagpie;
    __block int updates = 0, switched = 0;
    mgr.onUpdate = ^(const mp_codex_accounts_t *st) { (void)st; ++updates; };
    mgr.onDidSwitchAccount = ^{ ++switched; };

    [mgr loadCachedAsync];
    require(waitFor(4.0, ^{ return (BOOL)(mgr.state->count == 2); }), "magpie cached load");
    require(updates >= 1, "onUpdate fired on cached load");
    require(mgr.state->backend == MPCodexBackendMagpie, "magpie backend");
    require(strcmp(mgr.state->active_email, "alpha@test.invalid") == 0, "alpha active initially");
    require(mgr.state->accounts[0].active && mgr.state->accounts[0].used_pct == 100, "alpha quota");
    require(!mgr.state->accounts[1].active && mgr.state->accounts[1].used_pct == 42, "beta quota");
    require(strcmp(mgr.state->accounts[0].plan_label, "Pro Lite") == 0 && strcmp(mgr.state->accounts[1].plan_label, "Pro") == 0, "plan labels");

    /* Reject malformed email / CLI injection. */
    [mgr switchToEmail:@"--evil@test.invalid"];
    require(!mgr.state->switching, "flag injection rejected");

    /* Switch to next picks beta (42% < 100%). */
    [mgr switchToNextAccount];
    require(waitFor(5.0, ^{ return (BOOL)(switched == 1 && !mgr.state->switching); }), "magpie switch completed");
    require(strcmp(mgr.state->active_email, "beta@test.invalid") == 0, "beta active after switch");
    require(mgr.state->accounts[1].active && !mgr.state->accounts[0].active, "active bit updated");

    /* config.toml untouched (zero reverse proxy). */
    NSString *cfg = [NSString stringWithContentsOfFile:configPath encoding:NSUTF8StringEncoding error:NULL];
    require([cfg isEqualToString:@"model = \"gpt-6.3-astra\"\n"], "config.toml untouched");

    /* Start and cancel add-account OAuth flow cleanly. */
    [mgr startAddAccount];
    require(mgr.state->adding, "adding state entered");
    [mgr cancelAddAccount];
    require(waitFor(4.0, ^{ return (BOOL)(!mgr.state->adding); }), "add flow cancelled cleanly");
    require(strstr(mgr.state->status_msg, "已取消") != NULL, "cancel message shown");
    require(![NSFileManager.defaultManager fileExistsAtPath:[home stringByAppendingPathComponent:@".config/macpulse/codex_accounts.json"]],
            "magpie operation does not create native vault");
    puts("PASS magpie backend: cached load, zero-proxy switch, flag guard, cancel OAuth");
}

/* Exercise the successful network branch without opening a socket. */
@interface MPFixtureAccountManager : MPCodexAccountManager
@end
@implementation MPFixtureAccountManager
- (BOOL)fetchNativeQuotaWithAuth:(NSDictionary *)auth account:(mp_codex_account_t *)account {
    require([auth[@"tokens"][@"account_id"] isEqualToString:[NSString stringWithUTF8String:account->account_id]],
            "quota fetched with the correct credential");
    account->has_quota = true;
    account->used_pct = account->active ? 42 : 13;
    account->window_mins = 10080;
    return YES;
}
@end

static void testUnsavedIdentity(NSString *root) {
    NSString *home = [root stringByAppendingPathComponent:@"unsaved-home"];
    NSString *authPath = [home stringByAppendingPathComponent:@".codex/auth.json"];
    NSString *vaultPath = [home stringByAppendingPathComponent:@".config/macpulse/codex_accounts.json"];
    NSDictionary *active = fakeAuth(@"current@test.invalid", @"acct-current", @"plus", @"rt_current");
    writeJSON(authPath, active);
    NSData *originalAuth = [NSData dataWithContentsOfFile:authPath];
    MPCodexAccountManager *mgr = [MPCodexAccountManager new];
    mgr.overrideHome = home;
    mgr.forceNativeBackend = YES;
    [mgr loadCachedAsync];
    require(waitFor(4, ^{ return (BOOL)(mgr.state->count == 1); }), "unsaved identity visible on launch");
    require(mgr.state->accounts[0].active && !strcmp(mgr.state->active_email, "current@test.invalid"),
            "unsaved active identity marked correctly");
    require(![NSFileManager.defaultManager fileExistsAtPath:vaultPath], "launch never creates credential copy");
    [mgr refreshAccounts:NO];
    require(waitFor(4, ^{ return (BOOL)(!mgr.state->loading && mgr.state->updated_at > 0); }), "automatic refresh completed");
    require(mgr.state->count == 1 && mgr.state->accounts[0].active &&
            !strcmp(mgr.state->accounts[0].error_msg, "Token过期"), "refreshed active row in memory only");
    require(![NSFileManager.defaultManager fileExistsAtPath:vaultPath], "automatic refresh never creates vault");
    require([originalAuth isEqualToData:[NSData dataWithContentsOfFile:authPath]], "passive operations preserve auth.json");

    NSDictionary *saved = fakeAuth(@"saved@test.invalid", @"acct-saved", @"pro", @"rt_saved");
    writeJSON(vaultPath, @{@"version": @1, @"accounts": @[
        @{@"email": @"saved@test.invalid", @"account_id": @"acct-saved", @"auth": saved}
    ]});
    MPCodexAccountManager *second = [MPFixtureAccountManager new];
    second.overrideHome = home;
    second.forceNativeBackend = YES;
    [second loadCachedAsync];
    require(waitFor(4, ^{ return (BOOL)(second.state->count == 2); }), "saved and unsaved rows shown together");
    [second refreshAccounts:YES];
    require(waitFor(4, ^{ return (BOOL)(!second.state->loading && second.state->updated_at > 0); }), "manual refresh completed");
    require(second.state->count == 2 && second.state->accounts[1].active && second.state->accounts[1].used_pct == 42,
            "manual refresh preserves active row and its live quota");
    NSData *originalVault = [NSData dataWithContentsOfFile:vaultPath];
    NSDictionary *refreshedVault = [NSJSONSerialization JSONObjectWithData:originalVault options:0 error:NULL];
    require([refreshedVault[@"accounts"] count] == 1 && [refreshedVault[@"accounts"][0][@"auth"] isEqual:saved] &&
            [refreshedVault[@"accounts"][0][@"quota"][@"used_pct"] intValue] == 13,
            "manual refresh stores quota only for the previously saved account");
    [second switchToEmail:@"missing@test.invalid"];
    require(waitFor(4, ^{ return (BOOL)(!second.state->switching && second.state->status_is_error); }), "missing target rejected");
    require([originalVault isEqualToData:[NSData dataWithContentsOfFile:vaultPath]], "unknown target never imports active account");
    [second switchToNextAccount];
    require(waitFor(4, ^{ return (BOOL)(!second.state->switching && !second.state->loading &&
                                       !strcmp(second.state->active_email, "saved@test.invalid")); }), "explicit switch works");
    NSDictionary *vault = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:vaultPath] options:0 error:NULL];
    require([vault[@"accounts"] count] == 2 && [vault[@"accounts"][1][@"auth"] isEqual:active],
            "only an explicit switch saves the outgoing account");
    puts("PASS unsaved Codex identity remains transient on launch and refresh, preserved on explicit switch");
}

static void testNativeBackend(NSString *root) {
    NSString *home = [root stringByAppendingPathComponent:@"native-home"];
    NSDictionary *auth1 = fakeAuth(@"one@test.invalid", @"acct-111", @"prolite", @"rt_one_v1");
    NSDictionary *auth2 = fakeAuth(@"two@test.invalid", @"acct-222", @"pro", @"rt_two_v1");
    NSString *authPath = [home stringByAppendingPathComponent:@".codex/auth.json"];
    NSString *cfgPath = [home stringByAppendingPathComponent:@".codex/config.toml"];
    writeJSON(authPath, auth1);
    require([@"model = \"gpt-6.3-astra\"\n" writeToFile:cfgPath atomically:YES encoding:NSUTF8StringEncoding error:NULL], "write native config");
    writeJSON([home stringByAppendingPathComponent:@".config/macpulse/codex_accounts.json"], @{
        @"version": @1,
        @"accounts": @[
            @{ @"email": @"one@test.invalid", @"account_id": @"acct-111", @"plan": @"prolite", @"auth": auth1 },
            @{ @"email": @"two@test.invalid", @"account_id": @"acct-222", @"plan": @"pro", @"auth": auth2 },
        ],
    });

    /* Simulate Codex rotating refresh_token in ~/.codex/auth.json before we switch away. */
    NSDictionary *auth1Rotated = fakeAuth(@"one@test.invalid", @"acct-111", @"prolite", @"rt_one_v2_rotated");
    writeJSON(authPath, auth1Rotated);

    /* Mock codex CLI for isolated CODEX_HOME OAuth login. */
    NSString *mockCodex = writeScript([root stringByAppendingPathComponent:@"bin/codex"],
        @"#!/usr/bin/python3\n"
         "import base64, json, os, sys, pathlib\n"
         "assert sys.argv[1:] == ['login']\n"
         "cdir = pathlib.Path(os.environ['CODEX_HOME'])\n"
         "assert cdir.name.startswith('codex-oauth.')\n"
         "def b64(d): return base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip('=')\n"
         "jwt = f\"{b64({'alg':'RS256'})}.{b64({'email':'three@test.invalid','exp':1,'https://api.openai.com/auth':{'chatgpt_account_id':'acct-333','chatgpt_plan_type':'plus'}})}.sig\"\n"
         "(cdir / 'auth.json').write_text(json.dumps({'auth_mode':'chatgpt','OPENAI_API_KEY':None,'tokens':{'id_token':jwt,'access_token':jwt,'refresh_token':'rt_three','account_id':'acct-333'}}))\n"
         "os.chmod(cdir / 'auth.json', 0o600)\n");

    MPCodexAccountManager *mgr = [MPCodexAccountManager new];
    mgr.overrideHome = home;
    mgr.forceNativeBackend = YES;
    mgr.overrideCodexBinary = mockCodex;
    __block int switched = 0;
    mgr.onDidSwitchAccount = ^{ ++switched; };

    NSString *vaultPath = [home stringByAppendingPathComponent:@".config/macpulse/codex_accounts.json"];
    NSData *originalVault = [NSData dataWithContentsOfFile:vaultPath];
    [mgr loadCachedAsync];
    require(waitFor(4.0, ^{ return (BOOL)(mgr.state->count == 2); }), "native cached load");
    require(mgr.state->backend == MPCodexBackendNative, "native backend");
    require(strcmp(mgr.state->active_email, "one@test.invalid") == 0, "one active");
    require([originalVault isEqualToData:[NSData dataWithContentsOfFile:vaultPath]], "launch does not copy rotated credentials");

    /* Switch to two@test.invalid; rotated rt_one_v2_rotated must be saved back to vault! */
    [mgr switchToEmail:@"two@test.invalid"];
    require(waitFor(5.0, ^{ return (BOOL)(switched == 1 && !mgr.state->switching); }), "native switch to two");
    require(strcmp(mgr.state->active_email, "two@test.invalid") == 0, "two active");

    /* Verify auth.json is 0600 and holds acct-222. */
    struct stat st;
    require(lstat(authPath.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode) && (st.st_mode & 0777) == 0600, "auth.json 0600");
    NSDictionary *activeDoc = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:authPath] options:0 error:NULL];
    require([activeDoc[@"tokens"][@"account_id"] isEqualToString:@"acct-222"], "auth.json switched to acct-222");

    /* Verify vault is 0600 and preserved rt_one_v2_rotated. */
    require(lstat(vaultPath.fileSystemRepresentation, &st) == 0 && (st.st_mode & 0777) == 0600, "vault 0600");
    NSDictionary *vaultDoc = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:vaultPath] options:0 error:NULL];
    BOOL foundRotated = NO;
    for (NSDictionary *e in vaultDoc[@"accounts"]) {
        if ([e[@"email"] isEqualToString:@"one@test.invalid"] &&
            [e[@"auth"][@"tokens"][@"refresh_token"] isEqualToString:@"rt_one_v2_rotated"]) {
            foundRotated = YES;
        }
    }
    require(foundRotated, "rotated refresh_token saved back before switch");

    /* A login made outside the switcher stays transient even when the user
     * adds a different account via an isolated CODEX_HOME. */
    writeJSON(authPath, fakeAuth(@"external@test.invalid", @"acct-external", @"pro", @"rt_external"));
    [mgr startAddAccount];
    require(waitFor(6.0, ^{ return (BOOL)(!mgr.state->adding && !mgr.state->loading && mgr.state->count == 4); }), "native OAuth add account");
    activeDoc = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:authPath] options:0 error:NULL];
    require([activeDoc[@"tokens"][@"account_id"] isEqualToString:@"acct-external"], "add account did not clobber active auth");
    vaultDoc = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:vaultPath] options:0 error:NULL];
    require([vaultDoc[@"accounts"] count] == 3 && [vaultDoc[@"accounts"][2][@"account_id"] isEqual:@"acct-333"],
            "add saves only the requested login");

    for (NSDictionary *unsupported in @[@{@"auth_mode": @"apikey"}, @{@"invalid": @YES}]) {
        writeJSON(authPath, unsupported);
        NSData *original = [NSData dataWithContentsOfFile:authPath];
        [mgr switchToEmail:@"one@test.invalid"];
        require(waitFor(4, ^{ return (BOOL)(!mgr.state->switching && mgr.state->status_is_error); }),
                "unsupported login blocks switch");
        require([original isEqualToData:[NSData dataWithContentsOfFile:authPath]], "unsupported login file preserved");
    }

    /* Symlink attack guard on ~/.codex/auth.json: refuse to overwrite symlink target. */
    NSString *victim = [root stringByAppendingPathComponent:@"victim.txt"];
    require([@"SAFE" writeToFile:victim atomically:YES encoding:NSUTF8StringEncoding error:NULL], "write victim");
    unlink(authPath.fileSystemRepresentation);
    require(symlink(victim.fileSystemRepresentation, authPath.fileSystemRepresentation) == 0, "plant symlink");
    [mgr switchToEmail:@"one@test.invalid"];
    require(waitFor(4.0, ^{ return (BOOL)(!mgr.state->switching); }), "symlink switch resolved");
    require(mgr.state->status_is_error, "symlink switch rejected with error");
    NSString *victimAfter = [NSString stringWithContentsOfFile:victim encoding:NSUTF8StringEncoding error:NULL];
    require([victimAfter isEqualToString:@"SAFE"], "symlink target untouched");
    require(unlink(authPath.fileSystemRepresentation) == 0, "remove fixture link");
    [mgr switchToEmail:@"one@test.invalid"];
    require(waitFor(4, ^{ return (BOOL)(switched == 2 && !mgr.state->switching && !mgr.state->loading); }),
            "switch with no previous login");
    activeDoc = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:authPath] options:0 error:NULL];
    require([activeDoc[@"tokens"][@"refresh_token"] isEqualToString:@"rt_one_v2_rotated"], "restored previously rotated login");
    puts("PASS native backend: rotated token save-back, 0600 atomic swap, isolated codex login, symlink guard");
}

@interface MPCodexTestSettings : MPSettings
@property (nonatomic) BOOL mockShowAI;
@property (nonatomic) NSUInteger mockPoolMask;
@end
@implementation MPCodexTestSettings
- (instancetype)init {
    if ((self = [super init])) {
        _mockShowAI = YES;
        _mockPoolMask = MP_AI_POOL_MASK_ALL;
    }
    return self;
}
- (BOOL)showAIQuota { return _mockShowAI; }
- (void)setShowAIQuota:(BOOL)v { _mockShowAI = v; }
- (NSUInteger)aiQuotaPoolMask { return _mockPoolMask & MP_AI_POOL_MASK_ALL; }
- (void)setAiQuotaPoolMask:(NSUInteger)m { _mockPoolMask = m & MP_AI_POOL_MASK_ALL; }
- (BOOL)showVpsTraffic { return YES; }
@end

static void testDashboardDrawer(void) {
    [NSApplication sharedApplication];
    MPCodexTestSettings *settings = [MPCodexTestSettings new];
    MPDashboardView *dv = [[MPDashboardView alloc] initWithHostMode:MPDashboardHostModeDesktopWidget settings:settings];
    mp_ai_quota_t ai = {
        .claude = { .available = true, .primary_used_pct = 25, .primary_window_mins = 10080 },
        .codex = { .available = true, .primary_used_pct = 100, .primary_window_mins = 10080, .plan_label = "Pro Lite" },
        .agy_gemini = { .available = true, .primary_used_pct = 10, .primary_window_mins = 300 },
        .agy_3p = { .available = true, .primary_used_pct = 20, .primary_window_mins = 300 },
    };
    mp_codex_accounts_t accts = { .backend = MPCodexBackendMagpie, .count = 2 };
    strlcpy(accts.active_email, "alpha@test.invalid", sizeof accts.active_email);
    strlcpy(accts.accounts[0].email, "alpha@test.invalid", sizeof accts.accounts[0].email);
    strlcpy(accts.accounts[0].plan_label, "Pro Lite", sizeof accts.accounts[0].plan_label);
    accts.accounts[0].active = true;
    accts.accounts[0].has_quota = true;
    accts.accounts[0].used_pct = 100;
    accts.accounts[0].window_mins = 10080;
    strlcpy(accts.accounts[1].email, "beta@test.invalid", sizeof accts.accounts[1].email);
    strlcpy(accts.accounts[1].plan_label, "Pro", sizeof accts.accounts[1].plan_label);
    accts.accounts[1].active = false;
    accts.accounts[1].has_quota = true;
    accts.accounts[1].used_pct = 42;
    accts.accounts[1].window_mins = 10080;

    [dv updateAIQuota:&ai animated:NO];
    [dv updateCodexAccounts:&accts];
    CGFloat closedH = dv.idealHeight;
    NSView *codexRow = [dv valueForKey:@"codexRowCard"];
    require(codexRow != nil, "codex row card exists");
    void (^toggle)(void) = [codexRow valueForKey:@"onClick"];
    require(toggle != nil, "codex row clickable");
    toggle();
    require(dv.expandedSection == MPExpandSectionCodex, "codex drawer expanded");
    require(dv.idealHeight > closedH, "idealHeight grew for codex drawer");

    __block NSString *picked = nil;
    __block int nextClicks = 0, addClicks = 0;
    dv.onSwitchCodexAccount = ^(NSString *e) { picked = e; };
    dv.onSwitchNextCodexAccount = ^{ ++nextClicks; };
    dv.onAddCodexAccount = ^{ ++addClicks; };

    NSView *drawer = [dv valueForKey:@"codexDrawer"];
    require(drawer && !drawer.hidden, "codex drawer visible");
    /* Click inactive beta row inside drawer. */
    NSView *betaCard = nil;
    for (NSView *sub in drawer.subviews) {
        for (CALayer *l in sub.layer.sublayers) {
            if ([l isKindOfClass:CATextLayer.class] && [((CATextLayer *)l).string isEqual:@"beta@test.invalid"]) {
                betaCard = sub;
                break;
            }
        }
    }
    require(betaCard != nil, "beta account row rendered");
    void (^clickBeta)(void) = [betaCard valueForKey:@"onClick"];
    require(clickBeta != nil, "beta row clickable");
    clickBeta();
    require([picked isEqualToString:@"beta@test.invalid"], "clicking beta triggered switch callback");

    NSView *nextChip = [dv valueForKey:@"codexNextChip"];
    NSView *addChip = [dv valueForKey:@"codexAddChip"];
    ((void (^)(void))[nextChip valueForKey:@"onClick"])();
    ((void (^)(void))[addChip valueForKey:@"onClick"])();
    require(nextClicks == 1 && addClicks == 1, "next and add chips wired");

    toggle();
    require(dv.expandedSection == MPExpandSectionNone, "second click closes codex drawer");

    /* Unconfigured auto-hide: missing providers and empty VPS stay hidden instead of showing empty placeholders. */
    mp_ai_quota_t uncfgAI = {0};
    strlcpy(uncfgAI.claude.error_msg, "未登录Claude", sizeof uncfgAI.claude.error_msg);
    strlcpy(uncfgAI.codex.error_msg, "未安装Codex", sizeof uncfgAI.codex.error_msg);
    strlcpy(uncfgAI.agy_gemini.error_msg, "未安装agy", sizeof uncfgAI.agy_gemini.error_msg);
    strlcpy(uncfgAI.agy_3p.error_msg, "未安装agy", sizeof uncfgAI.agy_3p.error_msg);
    mp_codex_accounts_t noAccts = {0};
    mp_vps_quota_t noVps = {0};
    [dv updateCodexAccounts:&noAccts];
    [dv updateAIQuota:&uncfgAI animated:NO];
    [dv updateVpsQuota:&noVps animated:NO];
    NSView *aiCard = [dv valueForKey:@"aiCard"];
    NSView *vpsCard = [dv valueForKey:@"vpsCard"];
    require(!aiCard || aiCard.hidden, "unconfigured AI card hidden");
    require(!vpsCard || vpsCard.hidden, "unconfigured VPS card hidden");

    /* Partial configuration: only configured pools appear, and the AI card shrinks to fit cleanly. */
    mp_ai_quota_t onlyCodexAI = uncfgAI;
    onlyCodexAI.codex.available = true;
    onlyCodexAI.codex.primary_used_pct = 15;
    onlyCodexAI.codex.primary_window_mins = 10080;
    onlyCodexAI.codex.error_msg[0] = '\0';
    [dv updateAIQuota:&onlyCodexAI animated:NO];
    aiCard = [dv valueForKey:@"aiCard"];
    require(aiCard && !aiCard.hidden && aiCard.frame.size.height == 91, "single configured AI pool height");
    puts("PASS dashboard codex drawer + unconfigured card/row auto-hide");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        require(argc == 2, "temp directory required");
        NSString *root = [NSString stringWithUTF8String:argv[1]];
        testMagpieBackend(root);
        testUnsavedIdentity(root);
        testNativeBackend(root);
        testDashboardDrawer();
    }
    return 0;
}
