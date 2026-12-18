/*
 * MacPulse v4.3.1 — four-pool quota monitor (see MPQuotaMonitor.h).
 *
 * SECURITY: the Claude OAuth access token only ever lives in local variables
 * on the worker queue for the duration of one HTTP request. It is never
 * logged, printed, written to disk, or stored in an ivar / global.
 */
#define __STDC_WANT_LIB_EXT1__ 1
#import <Security/Security.h>
#import <CFNetwork/CFNetwork.h>
#include <math.h>
#import "MPQuotaMonitor.h"
#import "MPChildReaper.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <os/lock.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <malloc/malloc.h>

extern char **environ;

#define MP_CODEX_FAST_AGE_SEC       240
#define MP_CODEX_TIMEOUT_MS         10000
#define MP_CLAUDE_CLI_TIMEOUT_MS    15000
#define MP_HTTP_TIMEOUT_SEC         10.0
#define MP_CLAUDE_DESKTOP_FRESH_SEC 1200
#define MP_CLAUDE_429_BACKOFF_SEC   300
#define MP_CLAUDE_CLI_BACKOFF_SEC   300
#define MP_CODEX_429_BACKOFF_SEC    300
#define MP_AGY_TIMEOUT_SEC          20
/* A cold proxy handshake takes 0.5-1 s. A shorter head start races the direct route on every launch. */
#define MP_ROUTE_STAGGER_MS         1500
#define MP_ROUTE_CACHED_STAGGER_MS  2500
#define MP_ROUTE_WINNER_TTL_SEC     21600
#define MP_KEYCHAIN_BACKOFF_SEC     300
#define MP_KEYCHAIN_BACKOFF_MAX_SEC 3600

/* States that another try in 30 s cannot change: the user has to act, or a longer backoff already runs. */
#define MP_ERR_CLAUDE_LOGIN    "未登录Claude"
#define MP_ERR_CLAUDE_CUSTOM   "自定义接口"
#define MP_ERR_TOKEN_EXPIRED   "Token过期"
#define MP_ERR_KEYCHAIN_DENIED "钥匙串未授权"
#define MP_ERR_KEYCHAIN_SLOW   "钥匙串超时"
#define MP_ERR_RATE_LIMITED    "请求受限"
#define MP_ERR_BAD_PROXY       "代理配置无效"
#define MP_ERR_CODEX_API_KEY   "API Key模式"
#define MP_ERR_CODEX_LOGIN     "未登录Codex"
#define MP_ERR_CODEX_MISSING   "未安装Codex"
#define MP_ERR_AGY_MISSING     "未安装agy"

static void mp_secure_zero(void *ptr, size_t len) {
    if (ptr && len) (void)memset_s(ptr, len, 0, len);
}

static int64_t mp_ms_left(struct timespec deadline) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)(deadline.tv_sec - now.tv_sec) * 1000 + (deadline.tv_nsec - now.tv_nsec) / 1000000;
}

/* launchd supplies a short PATH. Keep explicit absolute paths, then select
 * the highest installed release of Node numerically (v20.10 > v20.9).
 * Do not execute files from a relative directory or an empty PATH segment. */
static NSArray<NSString *> *mp_cli_dirs(NSString *home, NSDictionary *env, NSString *binary) {
    NSMutableOrderedSet<NSString *> *dirs = [NSMutableOrderedSet orderedSet];
    if (binary) {
        [dirs addObject:binary.stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent];
        [dirs addObject:binary.stringByDeletingLastPathComponent];
    }
    for (NSString *dir in [env[@"PATH"] componentsSeparatedByString:@":"]) {
        if (dir.isAbsolutePath) [dirs addObject:dir];
    }
    [dirs addObject:[home stringByAppendingPathComponent:@".local/bin"]];
    NSString *nvm = env[@"NVM_DIR"];
    if (!nvm.isAbsolutePath) nvm = [home stringByAppendingPathComponent:@".nvm"];
    NSString *versions = [nvm stringByAppendingPathComponent:@"versions/node"];
    NSArray *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:versions error:NULL];
    for (NSString *release in [entries sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [b compare:a options:NSNumericSearch];
    }]) {
        if ([release rangeOfString:@"^v[0-9]+[.][0-9]+[.][0-9]+$" options:NSRegularExpressionSearch].location == NSNotFound)
            continue;
        NSString *dir = [[versions stringByAppendingPathComponent:release] stringByAppendingPathComponent:@"bin"];
        BOOL directory = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:dir isDirectory:&directory] && directory)
            [dirs addObject:dir];
    }
    for (NSString *suffix in @[@".bun/bin", @".volta/bin", @"Library/pnpm/bin", @"Library/pnpm", @".local/share/pnpm"])
        [dirs addObject:[home stringByAppendingPathComponent:suffix]];
    [dirs addObjectsFromArray:@[@"/opt/homebrew/bin", @"/usr/local/bin", @"/usr/bin", @"/bin", @"/usr/sbin", @"/sbin"]];
    return dirs.array;
}

static NSString *mp_find_cli(NSString *name, NSArray<NSString *> *dirs) {
    for (NSString *dir in dirs) {
        NSString *file = [dir stringByAppendingPathComponent:name];
        struct stat st;
        if (!stat(file.fileSystemRepresentation, &st) && S_ISREG(st.st_mode) &&
            access(file.fileSystemRepresentation, X_OK) == 0) return file;
    }
    return nil;
}

/* envp borrows NSString storage. Keep the owner alive through posix_spawn. */
static NSArray<NSString *> *mp_build_gui_env(NSString *binary, NSArray<NSString *> *overrides, char ***envpOut) {
    NSDictionary *environment = NSProcessInfo.processInfo.environment;
    NSArray *dirs = mp_cli_dirs(NSHomeDirectory(), environment, binary);
    NSMutableSet<NSString *> *overrideKeys = [NSMutableSet setWithObjects:@"PATH", @"PYTHONDONTWRITEBYTECODE", nil];
    NSMutableArray<NSString *> *envStrs = [NSMutableArray arrayWithObjects:
        [@"PATH=" stringByAppendingString:[dirs componentsJoinedByString:@":"]], @"PYTHONDONTWRITEBYTECODE=1", nil];
    for (NSString *kv in overrides) {
        NSRange eq = [kv rangeOfString:@"="];
        if (eq.location != NSNotFound) [overrideKeys addObject:[kv substringToIndex:eq.location]];
        [envStrs addObject:kv];
    }
    for (NSString *key in environment) {
        if (![overrideKeys containsObject:key])
            [envStrs addObject:[NSString stringWithFormat:@"%@=%@", key, environment[key]]];
    }
    size_t envc = envStrs.count;
    char **envp = calloc(envc + 1, sizeof(char *));
    if (!envp) { *envpOut = NULL; return nil; }
    for (size_t i = 0; i < envc; i++) envp[i] = (char *)envStrs[i].UTF8String;
    *envpOut = envp;
    return envStrs;
}

static inline NSDictionary *MPDict(id o) { return [o isKindOfClass:[NSDictionary class]] ? o : nil; }
static inline NSNumber *MPNum(id o) { return [o isKindOfClass:[NSNumber class]] ? o : nil; }
static inline NSString *MPStr(id o) { return [o isKindOfClass:[NSString class]] ? o : nil; }

/* Base64URL-decodes the JWT payload segment (2nd dot-delimited part). */
static NSDictionary *mp_decode_jwt_payload(NSString *jwt) {
    if (!jwt.length) return nil;
    NSArray<NSString *> *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count < 2 || parts[1].length == 0) return nil;
    NSMutableString *b64 = [parts[1] mutableCopy];
    [b64 replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, b64.length)];
    [b64 replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, b64.length)];
    while (b64.length % 4 != 0) [b64 appendString:@"="];
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (!raw.length) return nil;
    return MPDict([NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL]);
}

/* ------------------------------------------------------------------------ */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------ */

static inline int64_t mp_now_sec(void) { return (int64_t)time(NULL); }

static float mp_clamp_pct(double v) {
    if (!(v >= 0.0)) return 0.0f; /* also NaN */
    if (v > 100.0) return 100.0f;
    return (float)v;
}

static NSString *mp_claude_dir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".claude"];
}
static NSString *mp_codex_cache_path(void) {
    return [mp_claude_dir() stringByAppendingPathComponent:@"codex_rate_limits.json"];
}
static NSString *mp_quota_cache_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".cache/macpulse/macpulse_quota_cache.json"];
}
/* Before 4.3.1. ~/.claude may be a link to an external disk, so only the fallback read goes there. */
static NSString *mp_legacy_quota_cache_path(void) {
    return [mp_claude_dir() stringByAppendingPathComponent:@"macpulse_quota_cache.json"];
}
static NSString *mp_abtop_path(void) {
    return [mp_claude_dir() stringByAppendingPathComponent:@"abtop-rate-limits.json"];
}
static NSString *mp_claude_json_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".claude.json"];
}
static NSString *mp_claude_desktop_usage_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Claude/plan-usage-history.json"];
}
static NSString *mp_codex_auth_path(void) {
    const char *envHome = getenv("CODEX_HOME");
    NSString *base = nil;
    if (envHome && envHome[0]) {
        NSString *s = [[NSString stringWithUTF8String:envHome] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length) base = [s stringByExpandingTildeInPath];
    }
    if (!base.length) base = [NSHomeDirectory() stringByAppendingPathComponent:@".codex"];
    return [base stringByAppendingPathComponent:@"auth.json"];
}

/* Parses "2026-12-12T20:59:59.785469+00:00" / "...Z" / "...-06:00" into epoch
 * seconds. Returns 0 on failure. Pure C, locale independent. */
static int64_t mp_parse_iso8601(const char *s) {
    if (!s) return 0;
    int Y, M, D, h, m, sec;
    int n = 0;
    if (sscanf(s, "%4d-%2d-%2dT%2d:%2d:%2d%n", &Y, &M, &D, &h, &m, &sec, &n) != 6 || n <= 0) return 0;
    const char *p = s + n;
    if (*p == '.') { p++; while (*p >= '0' && *p <= '9') p++; }
    long off = 0;
    if (*p == '+' || *p == '-') {
        int sign = (*p == '-') ? -1 : 1;
        int oh = 0, om = 0;
        p++;
        if (sscanf(p, "%2d:%2d", &oh, &om) < 1 && sscanf(p, "%2d%2d", &oh, &om) < 1) return 0;
        off = sign * (oh * 3600L + om * 60L);
    }
    struct tm t;
    memset(&t, 0, sizeof t);
    t.tm_year = Y - 1900;
    t.tm_mon = M - 1;
    t.tm_mday = D;
    t.tm_hour = h;
    t.tm_min = m;
    t.tm_sec = sec;
    time_t e = timegm(&t);
    if (e == (time_t)-1) return 0;
    return (int64_t)e - off;
}

static int64_t mp_epoch_from(id v) {
    NSNumber *n = MPNum(v);
    if (n) {
        double d = n.doubleValue;
        if (d > 1e12) d /= 1000.0; /* tolerate milliseconds */
        return d > 0 ? (int64_t)d : 0;
    }
    NSString *s = [MPStr(v) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length) return 0;
    if ([s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location == NSNotFound)
        return s.length <= 16 ? mp_epoch_from(@(s.longLongValue)) : 0;
    return mp_parse_iso8601(s.UTF8String);
}

/* Local-time ISO8601 with colon offset, e.g. 2026-12-10T03:40:43-08:00. */
static void mp_format_iso8601_local(int64_t epoch, char *out, size_t len) {
    time_t t = (time_t)epoch;
    struct tm lt;
    localtime_r(&t, &lt);
    char base[32], tz[8];
    strftime(base, sizeof base, "%Y-%m-%dT%H:%M:%S", &lt);
    strftime(tz, sizeof tz, "%z", &lt); /* +hhmm */
    if (strlen(tz) == 5) snprintf(out, len, "%s%.3s:%.2s", base, tz, tz + 3);
    else snprintf(out, len, "%sZ", base);
}

static void mp_set_cstr(char *dst, size_t len, const char *src) {
    strlcpy(dst, src ? src : "", len);
}

/* Atomic 0600 write through a unique sibling, so two processes never share one temporary. */
static BOOL mp_atomic_write_0600(NSString *path, NSData *data) {
    if (!path.length || !data) return NO;
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:@{ NSFilePosixPermissions: @0700 }
                                                    error:NULL];
    char tmp[PATH_MAX];
    if (snprintf(tmp, sizeof tmp, "%s/.macpulse_quota.XXXXXX", dir.fileSystemRepresentation) >= (int)sizeof tmp) return NO;
    int fd = mkostemp(tmp, O_CLOEXEC);
    if (fd < 0) return NO;
    BOOL ok = fchmod(fd, 0600) == 0;
    const uint8_t *p = data.bytes;
    size_t left = data.length;
    while (ok && left > 0) {
        ssize_t w = write(fd, p, left);
        if (w < 0) { if (errno == EINTR) continue; ok = NO; break; }
        p += w;
        left -= (size_t)w;
    }
    if (close(fd) != 0) ok = NO;
    if (ok && rename(tmp, path.fileSystemRepresentation) == 0) return YES;
    unlink(tmp);
    return NO;
}

static NSDictionary *mp_read_json_file_max(NSString *path, size_t maxBytes, int64_t *mtimeOut) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    if (st.st_size <= 0 || (size_t)st.st_size > maxBytes) return nil;
    if (mtimeOut) *mtimeOut = (int64_t)st.st_mtimespec.tv_sec;
    NSData *d = [NSData dataWithContentsOfFile:path options:0 error:NULL];
    if (!d) return nil;
    return MPDict([NSJSONSerialization JSONObjectWithData:d options:0 error:NULL]);
}

static NSDictionary *mp_read_json_file(NSString *path, int64_t *mtimeOut) {
    return mp_read_json_file_max(path, 4 * 1024 * 1024, mtimeOut);
}

/* ------------------------------------------------------------------------ */
/* Claude                                                                    */
/* ------------------------------------------------------------------------ */
static void mp_claude_plan_label(NSString *sub, NSString *tier, char *out, size_t len) {
    NSString *t = tier.lowercaseString ?: @"";
    NSString *s = sub.lowercaseString ?: @"";
    if ([t containsString:@"20x"])         { mp_set_cstr(out, len, "Max 20x"); return; }
    if ([t containsString:@"5x"])          { mp_set_cstr(out, len, "Max 5x"); return; }
    if ([s isEqualToString:@"max"] || [s isEqualToString:@"claude_max"]) { mp_set_cstr(out, len, "Max"); return; }
    if ([s isEqualToString:@"pro"] || [s isEqualToString:@"claude_pro"]) { mp_set_cstr(out, len, "Pro"); return; }
    if ([s isEqualToString:@"team"])       { mp_set_cstr(out, len, "Team"); return; }
    if ([s isEqualToString:@"enterprise"]) { mp_set_cstr(out, len, "Enterprise"); return; }
    if (s.length) { mp_set_cstr(out, len, s.capitalizedString.UTF8String); return; }
    out[0] = '\0';
}

/* Reads non-secret planDisplayName ("Ultra", etc.) & organizationUuid from ~/.claude.json,
 * cached by stat() fingerprint (dev, ino, mtime_ns, size) to avoid re-parsing ~220 KB JSON. */
static void mp_claude_read_profile(char *planOut, size_t planLen, char *orgOut, size_t orgLen) {
    typedef struct {
        BOOL valid;
        dev_t dev;
        ino_t ino;
        int64_t mtime_sec;
        long mtime_nsec;
        off_t size;
        char plan[32];
        char org[64];
    } mp_profile_cache_t;
    static os_unfair_lock sLock = OS_UNFAIR_LOCK_INIT;
    static mp_profile_cache_t sCache;

    NSString *path = mp_claude_json_path();
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 8 * 1024 * 1024) {
        return;
    }

    os_unfair_lock_lock(&sLock);
    BOOL hit = sCache.valid &&
               sCache.dev == st.st_dev &&
               sCache.ino == st.st_ino &&
               sCache.mtime_sec == st.st_mtimespec.tv_sec &&
               sCache.mtime_nsec == st.st_mtimespec.tv_nsec &&
               sCache.size == st.st_size;
    if (hit) {
        if (sCache.plan[0] && planOut && planLen > 0) mp_set_cstr(planOut, planLen, sCache.plan);
        if (sCache.org[0] && orgOut && orgLen > 0) mp_set_cstr(orgOut, orgLen, sCache.org);
        os_unfair_lock_unlock(&sLock);
        return;
    }
    os_unfair_lock_unlock(&sLock);

    NSData *d = [NSData dataWithContentsOfFile:path options:0 error:NULL];
    NSDictionary *root = d.length ? MPDict([NSJSONSerialization JSONObjectWithData:d options:0 error:NULL]) : nil;
    NSDictionary *oa = MPDict(root[@"oauthAccount"]);
    if (!oa) return;

    char planBuf[32] = { 0 }, orgBuf[64] = { 0 };
    NSString *display = MPStr(oa[@"planDisplayName"]);
    if (display.length) {
        mp_set_cstr(planBuf, sizeof planBuf, display.UTF8String);
    } else {
        mp_claude_plan_label(MPStr(oa[@"organizationType"]), MPStr(oa[@"organizationRateLimitTier"]), planBuf, sizeof planBuf);
    }
    NSString *org = MPStr(oa[@"organizationUuid"]);
    if (org.length) mp_set_cstr(orgBuf, sizeof orgBuf, org.UTF8String);

    os_unfair_lock_lock(&sLock);
    sCache.valid = YES;
    sCache.dev = st.st_dev;
    sCache.ino = st.st_ino;
    sCache.mtime_sec = st.st_mtimespec.tv_sec;
    sCache.mtime_nsec = st.st_mtimespec.tv_nsec;
    sCache.size = st.st_size;
    mp_set_cstr(sCache.plan, sizeof sCache.plan, planBuf);
    mp_set_cstr(sCache.org, sizeof sCache.org, orgBuf);
    os_unfair_lock_unlock(&sLock);

    if (planBuf[0] && planOut && planLen > 0) mp_set_cstr(planOut, planLen, planBuf);
    if (orgBuf[0] && orgOut && orgLen > 0) mp_set_cstr(orgOut, orgLen, orgBuf);
}

/* Each one-shot CLI runs silently in a separate process group. */
static int mp_quota_spawn(char *const argv[], char *const envp[], pid_t *child) {
    int outPipe[2];
    if (pipe(outPipe) != 0) return -1;
    fcntl(outPipe[0], F_SETFD, FD_CLOEXEC);
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
#if defined(__MAC_OS_X_VERSION_MIN_REQUIRED) && __MAC_OS_X_VERSION_MIN_REQUIRED >= 260000
    posix_spawn_file_actions_addchdir(&fa, "/tmp");
#else
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    posix_spawn_file_actions_addchdir_np(&fa, "/tmp");
#pragma clang diagnostic pop
#endif
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    sigset_t defSigs, noMask;
    sigemptyset(&defSigs);
    sigaddset(&defSigs, SIGPIPE);
    sigaddset(&defSigs, SIGTERM);
    sigemptyset(&noMask);
    posix_spawnattr_setsigdefault(&attr, &defSigs);
    posix_spawnattr_setsigmask(&attr, &noMask);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT |
                                    POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);

    int rc = posix_spawn(child, argv[0], &fa, &attr, argv, envp);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    close(outPipe[1]);
    if (rc != 0) { close(outPipe[0]); return -1; }
    return outPipe[0];
}

typedef enum {
    MPClaudeCredOK      = 0,
    MPClaudeCredLocked  = 1,
    MPClaudeCredMissing = 2,
    MPClaudeCredTimeout = 3,
    MPClaudeCredDenied  = 4, /* unlocked, but /usr/bin/security would open the password dialog */
} mp_claude_cred_status_t;

static BOOL mp_keychain_unlocked_kc(SecKeychainRef kc) {
    SecKeychainStatus status = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus rc = SecKeychainGetStatus(kc, &status);
#pragma clang diagnostic pop
    return rc == errSecSuccess && (status & kSecUnlockStateStatus) != 0;
}

static BOOL mp_keychain_unlocked(void) {
    SecKeychainRef defaultKC = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus rc = SecKeychainCopyDefault(&defaultKC);
#pragma clang diagnostic pop
    if (rc != errSecSuccess || !defaultKC) return NO;
    BOOL unlocked = mp_keychain_unlocked_kc(defaultKC);
    CFRelease(defaultKC);
    return unlocked;
}

/* The credential bytes go straight into a fixed allocation. Neither growing
 * the buffer nor an intermediate immutable copy may leave the payload behind. */
static NSDictionary *mp_quota_read_json_ex(int fd, pid_t pid, unsigned timeoutSeconds, BOOL *timedOutOut) {
    if (timedOutOut) *timedOutOut = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_time_t until = dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeoutSeconds * NSEC_PER_SEC);
    __block BOOL success = NO;
    mp_reap_child_async(pid, timeoutSeconds * 1000, ^(int status) {
        success = status >= 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0;
        dispatch_semaphore_signal(done);
    });

    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += timeoutSeconds;
    const size_t cap = 256 * 1024;
    NSMutableData *raw = [NSMutableData dataWithLength:cap];
    uint8_t *bytes = raw.mutableBytes;
    size_t used = 0;
    BOOL complete = NO;
    BOOL timedOut = NO;
    while (used < cap) {
        int64_t left = mp_ms_left(deadline);
        if (left <= 0) { timedOut = YES; break; }
        struct pollfd pfd = { fd, POLLIN, 0 };
        int ready = poll(&pfd, 1, (int)left);
        if (ready < 0 && errno == EINTR) continue;
        if (ready == 0) { timedOut = YES; break; }
        if (ready < 0) break;
        ssize_t n = read(fd, bytes + used, cap - used);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n <= 0) { complete = n == 0; break; }
        used += (size_t)n;
    }
    close(fd);
    NSDictionary *root = nil;
    @try {
        /* Require a successful command before trusting any JSON from stdout. */
        if (complete && used) {
            if (dispatch_semaphore_wait(done, until) == 0) {
                if (success) {
                    NSData *view = [NSData dataWithBytesNoCopy:bytes length:used freeWhenDone:NO];
                    root = MPDict([NSJSONSerialization JSONObjectWithData:view options:0 error:NULL]);
                }
            } else {
                timedOut = YES;
            }
        }
    } @finally {
        (void)memset_s(raw.mutableBytes, cap, 0, cap);
    }
    if (timedOutOut) *timedOutOut = timedOut;
    return root;
}

static NSDictionary *mp_quota_read_json(int fd, pid_t pid, unsigned timeoutSeconds) {
    return mp_quota_read_json_ex(fd, pid, timeoutSeconds, NULL);
}

#if MP_MONITOR_PATH_TEST
NSDictionary *MPTestReadCredentials(char *const argv[], unsigned timeoutSeconds) {
    pid_t pid = 0;
    int fd = mp_quota_spawn(argv, environ, &pid);
    return fd < 0 ? nil : mp_quota_read_json(fd, pid, timeoutSeconds);
}
#endif

/* A NULL list lets every program read the item. Any other list, also an empty one, asks for the
 * password unless the reader is on it. */
static BOOL mp_acl_allows(CFArrayRef apps, const char *program) {
    if (!apps) return YES;
    BOOL found = NO;
    for (CFIndex i = 0; i < CFArrayGetCount(apps) && !found; i++) {
        CFDataRef data = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        OSStatus rc = SecTrustedApplicationCopyData((SecTrustedApplicationRef)CFArrayGetValueAtIndex(apps, i), &data);
#pragma clang diagnostic pop
        if (rc == errSecSuccess && data) {
            const char *path = (const char *)CFDataGetBytePtr(data);
            size_t len = strnlen(path, (size_t)CFDataGetLength(data));
            found = len == strlen(program) && memcmp(path, program, len) == 0;
        }
        if (data) CFRelease(data);
    }
    return found;
}

static mp_claude_cred_status_t mp_claude_precheck_keychain(SecKeychainRef *kcOut, char *pathBuf, size_t pathCap) {
    if (kcOut) *kcOut = NULL;
    if (pathBuf && pathCap) pathBuf[0] = '\0';

    SecKeychainRef defaultKC = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus rc = SecKeychainCopyDefault(&defaultKC);
    if (rc != errSecSuccess || !defaultKC) return MPClaudeCredLocked;

    UInt32 pathLen = (UInt32)(pathCap > 0 ? pathCap - 1 : 0);
    rc = SecKeychainGetPath(defaultKC, &pathLen, pathBuf);
    if (rc != errSecSuccess || pathLen == 0 || pathLen >= pathCap) {
        CFRelease(defaultKC);
        return MPClaudeCredLocked;
    }
    pathBuf[pathLen] = '\0';
    if (pathBuf[0] != '/') {
        CFRelease(defaultKC);
        return MPClaudeCredLocked;
    }

    if (!mp_keychain_unlocked_kc(defaultKC)) {
        CFRelease(defaultKC);
        return MPClaudeCredLocked;
    }

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"Claude Code-credentials",
        (__bridge id)kSecMatchSearchList: @[ (__bridge id)defaultKC ],
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
        (__bridge id)kSecReturnAttributes: @YES,
        (__bridge id)kSecReturnRef: @YES,
        (__bridge id)kSecUseAuthenticationUI: (__bridge id)kSecUseAuthenticationUIFail,
    };
    CFTypeRef matchResult = NULL;
    rc = SecItemCopyMatching((__bridge CFDictionaryRef)query, &matchResult);
    if (rc == errSecItemNotFound) {
        if (matchResult) CFRelease(matchResult);
        CFRelease(defaultKC);
        return MPClaudeCredMissing;
    }
    if (rc == errSecInteractionNotAllowed || rc == errSecAuthFailed || rc != errSecSuccess || !matchResult) {
        if (matchResult) CFRelease(matchResult);
        CFRelease(defaultKC);
        return MPClaudeCredLocked;
    }

    SecKeychainItemRef itemRef = NULL;
    if (CFGetTypeID(matchResult) == CFDictionaryGetTypeID()) {
        CFTypeRef val = CFDictionaryGetValue((CFDictionaryRef)matchResult, kSecValueRef);
        if (val && CFGetTypeID(val) == SecKeychainItemGetTypeID()) {
            itemRef = (SecKeychainItemRef)val;
        }
    } else if (CFGetTypeID(matchResult) == SecKeychainItemGetTypeID()) {
        itemRef = (SecKeychainItemRef)matchResult;
    }
    if (!itemRef) {
        CFRelease(matchResult);
        CFRelease(defaultKC);
        return MPClaudeCredLocked;
    }

    SecAccessRef access = NULL;
    rc = SecKeychainItemCopyAccess(itemRef, &access);
    if (rc != errSecSuccess || !access) {
        CFRelease(matchResult);
        CFRelease(defaultKC);
        return MPClaudeCredLocked;
    }

    CFArrayRef aclList = NULL;
    rc = SecAccessCopyACLList(access, &aclList);
    BOOL requiresPrompt = (rc != errSecSuccess);
    if (!requiresPrompt && aclList) {
        CFIndex aclCount = CFArrayGetCount(aclList);
        for (CFIndex i = 0; i < aclCount && !requiresPrompt; i++) {
            SecACLRef acl = (SecACLRef)CFArrayGetValueAtIndex(aclList, i);
            CFArrayRef auths = SecACLCopyAuthorizations(acl);
            BOOL isDecrypt = NO;
            if (auths) {
                CFIndex authCount = CFArrayGetCount(auths);
                for (CFIndex j = 0; j < authCount; j++) {
                    if (CFEqual(CFArrayGetValueAtIndex(auths, j), kSecACLAuthorizationDecrypt)) {
                        isDecrypt = YES;
                        break;
                    }
                }
                CFRelease(auths);
            }
            if (!isDecrypt) continue;

            CFArrayRef appList = NULL;
            CFStringRef desc = NULL;
            SecKeychainPromptSelector promptSelector = 0;
            OSStatus cRc = SecACLCopyContents(acl, &appList, &desc, &promptSelector);
            if (cRc != errSecSuccess || (promptSelector & kSecKeychainPromptRequirePassphase) != 0 ||
                !mp_acl_allows(appList, "/usr/bin/security")) {
                requiresPrompt = YES;
            }
            if (appList) CFRelease(appList);
            if (desc) CFRelease(desc);
        }
    }
    if (aclList) CFRelease(aclList);
    CFRelease(access);
    CFRelease(matchResult);
#pragma clang diagnostic pop

    if (requiresPrompt) {
        CFRelease(defaultKC);
        return MPClaudeCredDenied;
    }
    if (kcOut) *kcOut = defaultKC;
    else CFRelease(defaultKC);
    return MPClaudeCredOK;
}

static NSString *mp_claude_read_token(char *plan, size_t planLen, char *orgOut, size_t orgLen,
                                      int64_t *expiresAtOut, mp_claude_cred_status_t *statusOut) {
    if (expiresAtOut) *expiresAtOut = 0;
    if (statusOut) *statusOut = MPClaudeCredMissing;

    SecKeychainRef defaultKC = NULL;
    char kcPath[PATH_MAX];
    mp_claude_cred_status_t pre = mp_claude_precheck_keychain(&defaultKC, kcPath, sizeof kcPath);
    if (pre != MPClaudeCredOK || !defaultKC) {
        if (defaultKC) CFRelease(defaultKC);
        if (statusOut) *statusOut = pre;
        return nil;
    }

    /* Re-verify unlocked immediately before invoking /usr/bin/security. */
    BOOL stillUnlocked = mp_keychain_unlocked_kc(defaultKC);
    CFRelease(defaultKC);
    if (!stillUnlocked) {
        if (statusOut) *statusOut = MPClaudeCredLocked;
        return nil;
    }

    char *argv[] = { "/usr/bin/security", "find-generic-password", "-s", "Claude Code-credentials", "-w", kcPath, NULL };
    pid_t pid = 0;
    int fd = mp_quota_spawn(argv, environ, &pid);
    if (fd < 0) {
        if (statusOut) *statusOut = MPClaudeCredLocked;
        return nil;
    }
    BOOL timedOut = NO;
    NSDictionary *root = mp_quota_read_json_ex(fd, pid, 5, &timedOut);
    if (timedOut) {
        if (statusOut) *statusOut = MPClaudeCredTimeout;
        return nil;
    }
    NSDictionary *oauth = MPDict(root[@"claudeAiOauth"]);
    if (!oauth) {
        if (statusOut) *statusOut = MPClaudeCredMissing;
        return nil;
    }
    if (plan && planLen > 0 && !plan[0]) {
        mp_claude_plan_label(MPStr(oauth[@"subscriptionType"]), MPStr(oauth[@"rateLimitTier"]), plan, planLen);
    }
    if (orgOut && orgLen > 0 && !orgOut[0]) {
        NSString *org = MPStr(oauth[@"organizationUuid"]);
        if (org.length) mp_set_cstr(orgOut, orgLen, org.UTF8String);
    }
    if (expiresAtOut) *expiresAtOut = mp_epoch_from(oauth[@"expiresAt"]);
    NSString *token = MPStr(oauth[@"accessToken"]);
    if (!token.length) {
        if (statusOut) *statusOut = MPClaudeCredMissing;
        return nil;
    }
    if (statusOut) *statusOut = MPClaudeCredOK;
    return token;
}

static BOOL mp_parse_claude_window(NSDictionary *w, float *pct, int64_t *resets) {
    if (!w) return NO;
    NSNumber *p = MPNum(w[@"utilization_precise"]) ?: MPNum(w[@"utilization"]) ?: MPNum(w[@"used_percentage"]);
    if (!p) return NO;
    *pct = mp_clamp_pct(p.doubleValue);
    *resets = mp_epoch_from(w[@"resets_at"]);
    return YES;
}

static int64_t mp_roll_resets_at(int64_t prevResets, int32_t windowMins, int64_t now) {
    if (prevResets <= 0) return 0;
    if (prevResets > now) return prevResets;
    if (windowMins == 10080 && (now - prevResets) < 28LL * 86400LL) {
        int64_t r = prevResets;
        while (r <= now) r += 7LL * 86400LL;
        return r;
    }
    return 0;
}

/* Fills usage fields (not plan label) from an /api/oauth/usage-shaped dict. */
static BOOL mp_parse_claude_usage(NSDictionary *root, mp_provider_quota_t *q) {
    if (!root) return NO;
    float p7 = 0, p5 = 0;
    int64_t r7 = 0, r5 = 0;
    BOOL has7 = mp_parse_claude_window(MPDict(root[@"seven_day"]), &p7, &r7);
    BOOL has5 = mp_parse_claude_window(MPDict(root[@"five_hour"]), &p5, &r5);
    if (!has7 && !has5) return NO;
    q->has_secondary = false;
    q->secondary_used_pct = 0;
    q->secondary_window_mins = 0;
    q->secondary_resets_at = 0;
    if (has7) {
        q->primary_used_pct = p7;
        q->primary_window_mins = 10080;
        q->primary_resets_at = r7;
        if (has5) {
            q->has_secondary = true;
            q->secondary_used_pct = p5;
            q->secondary_window_mins = 300;
            q->secondary_resets_at = r5;
        }
    } else {
        q->primary_used_pct = p5;
        q->primary_window_mins = 300;
        q->primary_resets_at = r5;
    }
    q->reset_credits = 0;
    q->available = true;
    return YES;
}

/* Reads Claude Desktop's live ~/Library/Application Support/Claude/plan-usage-history.json
 * (polled every 5-15 min by Claude.app), cached by stat() fingerprint + wantOrg. */
static BOOL mp_claude_read_desktop_history(const char *wantOrg, const mp_provider_quota_t *prev,
                                           mp_provider_quota_t *out) {
    typedef struct {
        BOOL valid;
        BOOL found;
        dev_t dev;
        ino_t ino;
        int64_t mtime_sec;
        long mtime_nsec;
        off_t size;
        char want_org[64];
        BOOL has_sd;
        BOOL has_fh;
        double sd;
        double fh;
        int64_t sample_sec;
    } mp_desktop_cache_t;
    static os_unfair_lock sLock = OS_UNFAIR_LOCK_INIT;
    static mp_desktop_cache_t sCache;

    NSString *path = mp_claude_desktop_usage_path();
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 16 * 1024 * 1024) {
        return NO;
    }

    const char *orgKey = (wantOrg && wantOrg[0]) ? wantOrg : "";
    BOOL hit = NO, hasSd = NO, hasFh = NO, found = NO;
    double sdVal = 0.0, fhVal = 0.0;
    int64_t sampleSec = 0;

    os_unfair_lock_lock(&sLock);
    hit = sCache.valid &&
          sCache.dev == st.st_dev &&
          sCache.ino == st.st_ino &&
          sCache.mtime_sec == st.st_mtimespec.tv_sec &&
          sCache.mtime_nsec == st.st_mtimespec.tv_nsec &&
          sCache.size == st.st_size &&
          strcmp(sCache.want_org, orgKey) == 0;
    if (hit) {
        found = sCache.found;
        hasSd = sCache.has_sd;
        hasFh = sCache.has_fh;
        sdVal = sCache.sd;
        fhVal = sCache.fh;
        sampleSec = sCache.sample_sec;
    }
    os_unfair_lock_unlock(&sLock);

    if (!hit) {
        NSData *d = [NSData dataWithContentsOfFile:path options:0 error:NULL];
        NSDictionary *root = d.length ? MPDict([NSJSONSerialization JSONObjectWithData:d options:0 error:NULL]) : nil;
        NSArray *samples = root ? (MPDict(root) ? ([root[@"samples"] isKindOfClass:[NSArray class]] ? root[@"samples"] : nil) : nil) : nil;
        NSString *wantOrgStr = orgKey[0] ? [NSString stringWithUTF8String:orgKey] : nil;

        for (NSInteger idx = (NSInteger)samples.count - 1; idx >= 0; idx--) {
            NSDictionary *s = MPDict(samples[(NSUInteger)idx]);
            if (!s) continue;
            if (wantOrgStr.length) {
                NSString *sorg = MPStr(s[@"org"]);
                if (sorg.length && ![sorg isEqualToString:wantOrgStr]) continue;
            }
            NSDictionary *u = MPDict(s[@"u"]);
            if (!u) continue;
            NSNumber *sd = MPNum(u[@"sd"]);
            NSNumber *fh = MPNum(u[@"fh"]);
            if (!sd && !fh) continue;

            found = YES;
            hasSd = (sd != nil);
            hasFh = (fh != nil);
            sdVal = sd ? sd.doubleValue : 0.0;
            fhVal = fh ? fh.doubleValue : 0.0;
            sampleSec = mp_epoch_from(s[@"t"]);
            if (sampleSec <= 0) sampleSec = (int64_t)st.st_mtimespec.tv_sec;
            break;
        }

        os_unfair_lock_lock(&sLock);
        sCache.valid = YES;
        sCache.found = found;
        sCache.dev = st.st_dev;
        sCache.ino = st.st_ino;
        sCache.mtime_sec = st.st_mtimespec.tv_sec;
        sCache.mtime_nsec = st.st_mtimespec.tv_nsec;
        sCache.size = st.st_size;
        mp_set_cstr(sCache.want_org, sizeof sCache.want_org, orgKey);
        sCache.has_sd = hasSd;
        sCache.has_fh = hasFh;
        sCache.sd = sdVal;
        sCache.fh = fhVal;
        sCache.sample_sec = sampleSec;
        os_unfair_lock_unlock(&sLock);
    }

    if (!found) return NO;

    int64_t now = mp_now_sec();
    mp_provider_quota_t tmp;
    if (prev) tmp = *prev;
    else memset(&tmp, 0, sizeof tmp);

    tmp.has_secondary = false;
    tmp.secondary_used_pct = 0;
    tmp.secondary_window_mins = 0;
    tmp.secondary_resets_at = 0;
    if (hasSd) {
        tmp.primary_used_pct = mp_clamp_pct(sdVal);
        tmp.primary_window_mins = 10080;
        tmp.primary_resets_at = (prev && prev->available && prev->primary_window_mins == 10080)
                                ? mp_roll_resets_at(prev->primary_resets_at, 10080, now) : 0;
        if (hasFh) {
            tmp.has_secondary = true;
            tmp.secondary_used_pct = mp_clamp_pct(fhVal);
            tmp.secondary_window_mins = 300;
            tmp.secondary_resets_at = (prev && prev->has_secondary && prev->secondary_window_mins == 300 &&
                                       prev->secondary_resets_at > now) ? prev->secondary_resets_at : 0;
        }
    } else {
        tmp.primary_used_pct = mp_clamp_pct(fhVal);
        tmp.primary_window_mins = 300;
        tmp.primary_resets_at = (prev && prev->available && prev->primary_window_mins == 300 &&
                                 prev->primary_resets_at > now) ? prev->primary_resets_at : 0;
    }
    tmp.reset_credits = 0;
    tmp.available = true;
    tmp.updated_at = sampleSec;
    mp_set_cstr(tmp.source, sizeof tmp.source, "desktop");
    *out = tmp;
    return YES;
}

/* The file may name its organization. One that does not is only trusted if it was written after the
 * last switch (orgSince, 0 = none seen): an older one describes the previous organization. */
static BOOL mp_claude_read_abtop(const char *wantOrg, int64_t orgSince, const mp_provider_quota_t *prev,
                                 mp_provider_quota_t *out) {
    int64_t mt = 0;
    NSDictionary *ab = mp_read_json_file(mp_abtop_path(), &mt);
    if (!ab) return NO;
    int64_t up = mp_epoch_from(ab[@"updated_at"]);
    if (up <= 0) up = mt;
    NSString *org = nil;
    for (NSDictionary *level in @[ab, MPDict(ab[@"data"]) ?: @{}, MPDict(ab[@"claude"]) ?: @{}])
        for (NSString *key in @[@"organizationUuid", @"organization_uuid", @"org_uuid", @"org", @"account_id"])
            if (!org.length) org = MPStr(level[key]);
    if (wantOrg[0] && (org.length ? strcmp(org.UTF8String, wantOrg) != 0 : up < orgSince)) return NO;
    mp_provider_quota_t tmp;
    if (prev) tmp = *prev;
    else memset(&tmp, 0, sizeof tmp);
    BOOL ok = mp_parse_claude_usage(ab, &tmp) ||
              mp_parse_claude_usage(MPDict(ab[@"data"]), &tmp) ||
              mp_parse_claude_usage(MPDict(ab[@"claude"]), &tmp);
    if (!ok) return NO;
    tmp.updated_at = up;
    mp_set_cstr(tmp.source, sizeof tmp.source, "abtop");
    *out = tmp;
    return YES;
}

typedef struct {
    NSData *data;
    NSInteger status;
    BOOL transportError;
} mp_http_result_t;

/* Quota requests are GETs. Stagger distinct configured paths by MP_ROUTE_STAGGER_MS,
 * advancing immediately on a transport failure. Stop at the first definitive
 * response (including 401 and 429) and cancel the outstanding requests. */
static NSDictionary *mp_proxy_settings(NSString *host, NSInteger port, BOOL socks) {
    if (!host.length || port < 1 || port > 65535) return nil;
    if (socks) return @{@"SOCKSEnable":@1, @"SOCKSProxy":host, @"SOCKSPort":@(port)};
    return @{@"HTTPEnable":@1, @"HTTPProxy":host, @"HTTPPort":@(port),
             @"HTTPSEnable":@1, @"HTTPSProxy":host, @"HTTPSPort":@(port)};
}

static NSDictionary *mp_proxy_url(NSString *url) {
    if (!url.length) return nil;
    if (![url containsString:@"://"]) url = [@"http://" stringByAppendingString:url];
    NSURLComponents *c = [NSURLComponents componentsWithString:url];
    if (!c.host.length || c.user || c.password || c.query || c.fragment ||
        (c.path.length && ![c.path isEqual:@"/"])) return nil;
    NSString *scheme = c.scheme.lowercaseString;
    BOOL socks = [@[@"socks", @"socks5", @"socks5h"] containsObject:scheme];
    if (!socks && ![scheme isEqual:@"http"] && ![scheme isEqual:@"https"]) return nil;
    NSInteger port = c.port ? c.port.integerValue : (socks ? 1080 : ([scheme isEqual:@"https"] ? 443 : 80));
    return mp_proxy_settings(c.host, port, socks);
}

static BOOL mp_routes_has_http_endpoint(NSOrderedSet<NSDictionary *> *routes, NSString *host, NSInteger port) {
    if (!host.length || port <= 0) return NO;
    NSString *lowHost = host.lowercaseString;
    for (NSDictionary *r in routes) {
        if (MPNum(r[@"HTTPSEnable"]).boolValue || MPNum(r[@"HTTPEnable"]).boolValue) {
            NSString *rh = (MPStr(r[@"HTTPSProxy"]) ?: MPStr(r[@"HTTPProxy"])).lowercaseString;
            NSInteger rp = (MPNum(r[@"HTTPSPort"]) ?: MPNum(r[@"HTTPPort"])).integerValue;
            if ([rh isEqualToString:lowHost] && rp == port) return YES;
        }
    }
    return NO;
}

static NSString *mp_trimmed(id value) {
    return [MPStr(value) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
}

/* An explicit proxy is the only route: adding others to the race would show the provider another exit IP.
 * One that cannot be parsed gives no route at all, for the same reason. */
static NSArray<NSDictionary *> *mp_proxy_routes(NSString *custom, NSDictionary *env, NSDictionary *system) {
    custom = mp_trimmed(custom);
    if (!custom.length) custom = mp_trimmed(env[@"MACPULSE_QUOTA_PROXY"]);
    if ([custom.lowercaseString isEqual:@"direct"]) return @[@{}];
    if (custom.length) {
        NSDictionary *only = mp_proxy_url(custom);
        return only ? @[only] : @[];
    }

    NSMutableOrderedSet<NSDictionary *> *raw = [NSMutableOrderedSet orderedSet];
    for (NSString *key in @[@"HTTPS_PROXY", @"ALL_PROXY"]) {
        NSString *value = mp_trimmed(env[key]);
        if (!value.length) value = mp_trimmed(env[key.lowercaseString]); /* HTTPS_PROXY="" hides nothing */
        NSDictionary *proxy = mp_proxy_url(value);
        if (proxy) [raw addObject:proxy];
    }
    /* macOS asks automatic configuration before the manual proxies. CFNetwork runs the script itself. */
    NSString *pac = mp_trimmed(system[@"ProxyAutoConfigURLString"]);
    if (MPNum(system[@"ProxyAutoConfigEnable"]).boolValue && pac.length)
        [raw addObject:@{@"ProxyAutoConfigEnable":@1, @"ProxyAutoConfigURLString":pac}];
    for (NSString *kind in @[@"HTTPS", @"HTTP", @"SOCKS"]) {
        if (!MPNum(system[[kind stringByAppendingString:@"Enable"]]).boolValue) continue;
        NSString *host = MPStr(system[[kind stringByAppendingString:@"Proxy"]]);
        NSInteger port = MPNum(system[[kind stringByAppendingString:@"Port"]]).integerValue;
        NSDictionary *route = mp_proxy_settings(host, port, [kind isEqual:@"SOCKS"]);
        if (route) [raw addObject:route];
    }
    NSMutableOrderedSet<NSDictionary *> *routes = [NSMutableOrderedSet orderedSetWithCapacity:raw.count + 1];
    for (NSDictionary *r in raw) {
        if (MPNum(r[@"SOCKSEnable"]).boolValue &&
            mp_routes_has_http_endpoint(raw, MPStr(r[@"SOCKSProxy"]), MPNum(r[@"SOCKSPort"]).integerValue)) {
            continue;
        }
        [routes addObject:r];
    }
    [routes addObject:@{}]; // explicit direct route
    return routes.array;
}

static NSArray<NSDictionary *> *mp_current_routes(void) {
    NSDictionary *system = CFBridgingRelease(CFNetworkCopySystemProxySettings());
    return mp_proxy_routes([NSUserDefaults.standardUserDefaults stringForKey:@"quotaProxyURL"],
                           NSProcessInfo.processInfo.environment, system);
}

static const char *mp_transport_error(void) {
    return mp_current_routes().count ? "网络不可用" : MP_ERR_BAD_PROXY;
}

typedef void (^mp_route_reply_t)(NSInteger status, NSData *data);
typedef dispatch_block_t (^mp_start_route_t)(NSDictionary *route, mp_route_reply_t reply);

static dispatch_block_t mp_start_http_task(NSURLRequest *req, NSDictionary *route, mp_route_reply_t reply) {
    static NSMutableDictionary<NSDictionary *, NSURLSession *> *sessions;
    NSURLSessionDataTask *task;
    @synchronized (MPQuotaMonitor.class) {
        if (!sessions) sessions = [NSMutableDictionary dictionary];
        NSURLSession *session = sessions[route];
        if (!session) {
            if (sessions.count >= 8) {
                NSDictionary *old = sessions.allKeys.firstObject;
                [sessions[old] finishTasksAndInvalidate];
                [sessions removeObjectForKey:old];
            }
            NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
            cfg.timeoutIntervalForRequest = MP_HTTP_TIMEOUT_SEC;
            cfg.timeoutIntervalForResource = MP_HTTP_TIMEOUT_SEC + 5.0;
            cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
            cfg.URLCache = nil;
            cfg.HTTPCookieStorage = nil;
            cfg.HTTPShouldSetCookies = NO;
            cfg.URLCredentialStorage = nil;
            cfg.HTTPMaximumConnectionsPerHost = 2;
            cfg.connectionProxyDictionary = route.count ? route : @{
                @"HTTPEnable":@0, @"HTTPSEnable":@0, @"SOCKSEnable":@0, @"ProxyAutoConfigEnable":@0,
            };
            session = [NSURLSession sessionWithConfiguration:cfg];
            sessions[route] = session;
        }
        task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSInteger code = (!err && [resp isKindOfClass:NSHTTPURLResponse.class]) ?
                             ((NSHTTPURLResponse *)resp).statusCode : 0;
            reply(code, data);
        }];
        [task resume];
    }
    return ^{ [task cancel]; };
}

static mp_http_result_t mp_race_routes(NSString *host, NSArray<NSDictionary *> *routes, mp_start_route_t start) {
    /* Only the two provider names are used as keys. Config changes immediately
     * invalidate the preference. Never store request headers or proxy URLs. */
    static NSMutableDictionary *preferred;
    NSMutableArray *order = [routes mutableCopy];
    BOOL hasCachedWinner = NO;
    @synchronized (MPQuotaMonitor.class) {
        if (!preferred) preferred = [NSMutableDictionary dictionary];
        NSDictionary *saved = preferred[host];
        if ([saved[@"routes"] isEqual:routes] && [saved[@"until"] longLongValue] > mp_now_sec()) {
            [order removeObject:saved[@"winner"]];
            [order insertObject:saved[@"winner"] atIndex:0];
            hasCachedWinner = YES;
        }
    }

    NSObject *guard = [NSObject new];
    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    dispatch_time_t end = dispatch_time(DISPATCH_TIME_NOW, (int64_t)((MP_HTTP_TIMEOUT_SEC + 8.0) * NSEC_PER_SEC));
    __block mp_http_result_t result = {nil, 0, YES};
    __block NSDictionary *winner = nil;
    __block BOOL closed = NO;
    NSMutableArray<dispatch_block_t> *cancels = [NSMutableArray array];
    NSUInteger pending = 0;
    for (NSUInteger idx = 0; idx < order.count; idx++) {
        NSDictionary *route = order[idx];
        @synchronized (guard) { if (winner) break; }
        dispatch_block_t cancel = start(route, ^(NSInteger code, NSData *data) {
            BOOL proxyFailure = route.count && (code == 407 || code == 502 || code == 503 || code == 504);
            @synchronized (guard) {
                if (!closed && !winner && code > 0 && !proxyFailure) {
                    winner = route;
                    result.status = code;
                    result.data = data;
                    result.transportError = NO;
                }
            }
            dispatch_semaphore_signal(completed);
        });
        [cancels addObject:cancel];
        ++pending;
        int64_t staggerMs = (idx == 0 && hasCachedWinner) ? MP_ROUTE_CACHED_STAGGER_MS : MP_ROUTE_STAGGER_MS;
        dispatch_time_t stagger = dispatch_time(DISPATCH_TIME_NOW, staggerMs * NSEC_PER_MSEC);
        if (dispatch_semaphore_wait(completed, stagger) == 0) --pending;
    }
    while (pending) {
        @synchronized (guard) { if (winner) break; }
        if (dispatch_semaphore_wait(completed, end)) break;
        --pending;
    }
    @synchronized (guard) { closed = YES; }
    for (dispatch_block_t cancel in cancels) cancel();
    @synchronized (MPQuotaMonitor.class) {
        if (winner) preferred[host] = @{@"routes":routes, @"winner":winner, @"until":@(mp_now_sec() + MP_ROUTE_WINNER_TTL_SEC)};
        else [preferred removeObjectForKey:host];
    }
    return result;
}

static mp_http_result_t mp_http_get(NSURLRequest *req) {
    return mp_race_routes(req.URL.host, mp_current_routes(), ^dispatch_block_t(NSDictionary *route, mp_route_reply_t reply) {
        return mp_start_http_task(req, route, reply);
    });
}

static NSString *mp_claude_binary(void) {
    NSString *home = NSHomeDirectory();
    NSString *found = mp_find_cli(@"claude", mp_cli_dirs(home, NSProcessInfo.processInfo.environment, nil));
    if (found) return found;
    return mp_find_cli(@"claude", @[ [home stringByAppendingPathComponent:@".claude/local"] ]);
}

/* Zero-token official CLI `/usage` invocation (inspired by Juejin Usage):
 * runs in /tmp with --tools "" --strict-mcp-config --setting-sources ""
 * --no-session-persistence. Spends 0 tokens / 0 turns and lets Claude Code
 * safely refresh its own expired Keychain OAuth token under its own locks. */
static NSData *mp_claude_cli_usage_heal(void) {
    NSString *bin __attribute__((objc_precise_lifetime)) = mp_claude_binary();
    /* The CLI also tries to access Keychain during login recovery. */
    if (!bin || !mp_keychain_unlocked()) return nil;

    char **envp = NULL;
    NSArray<NSString *> *envOwner __attribute__((objc_precise_lifetime)) = mp_build_gui_env(bin, @[
        @"DISABLE_TELEMETRY=1",
        @"DISABLE_ERROR_REPORTING=1",
        @"DISABLE_AUTOUPDATER=1",
    ], &envp);
    if (!envp) return nil;

    char *argv[] = {
        (char *)bin.fileSystemRepresentation,
        "-p", "/usage",
        "--output-format", "json",
        "--tools", "",
        "--strict-mcp-config",
        "--setting-sources", "",
        "--no-session-persistence",
        NULL
    };

    pid_t pid = 0;
    int fd = mp_quota_spawn(argv, envp, &pid);
    (void)envOwner;
    free(envp);
    if (fd < 0) return nil;

    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += MP_CLAUDE_CLI_TIMEOUT_MS / 1000;

    NSMutableData *buf = [NSMutableData dataWithCapacity:8192];
    BOOL complete = NO;
    for (;;) {
        int64_t left = mp_ms_left(deadline);
        if (left <= 0) break;
        struct pollfd pfd = { fd, POLLIN, 0 };
        int pr = poll(&pfd, 1, (int)left);
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) break;
        uint8_t chunk[8192];
        ssize_t n = read(fd, chunk, sizeof chunk);
        if (n < 0) { if (errno == EINTR || errno == EAGAIN) continue; break; }
        if (n == 0) { complete = YES; break; }
        if (buf.length + (NSUInteger)n > 256 * 1024) break;
        [buf appendBytes:chunk length:(NSUInteger)n];
    }
    close(fd);
    mp_reap_child_async(pid, complete ? 1500 : 0, nil);
    return (complete && buf.length > 0) ? buf : nil;
}

/* Detects custom Claude API routing (Bedrock/Vertex/custom base URL/API key)
 * only for surfacing a clearer hint when no official Claude.ai login exists. */
static BOOL mp_claude_has_custom_config(void) {
    static const char *const kKeys[] = {
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL",
        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"
    };
    for (size_t i = 0; i < sizeof(kKeys) / sizeof(kKeys[0]); i++) {
        const char *v = getenv(kKeys[i]);
        if (v && v[0] && strcasecmp(v, "0") != 0 && strcasecmp(v, "false") != 0) return YES;
    }
    NSArray<NSString *> *files = @[ @"settings.json", @"settings.local.json" ];
    for (NSString *fn in files) {
        NSDictionary *doc = mp_read_json_file([mp_claude_dir() stringByAppendingPathComponent:fn], NULL);
        if (!doc) continue;
        NSString *helper = MPStr(doc[@"apiKeyHelper"]);
        if (helper.length) return YES;
        NSDictionary *env = MPDict(doc[@"env"]);
        if (!env) continue;
        for (size_t i = 0; i < sizeof(kKeys) / sizeof(kKeys[0]); i++) {
            id raw = env[[NSString stringWithUTF8String:kKeys[i]]];
            if ([raw isKindOfClass:[NSNumber class]] && [raw boolValue]) return YES;
            NSString *sv = MPStr(raw);
            if (sv.length && ![sv.lowercaseString isEqualToString:@"0"] && ![sv.lowercaseString isEqualToString:@"false"]) {
                return YES;
            }
        }
    }
    return NO;
}

/* Strips ANSI CSI escape sequences (\x1b[...letter) from CLI output. */
static NSString *mp_strip_ansi(NSString *input) {
    if (!input.length || [input rangeOfString:@"\x1b"].location == NSNotFound) return input;
    NSMutableString *out = [NSMutableString stringWithCapacity:input.length];
    NSUInteger i = 0, n = input.length;
    while (i < n) {
        unichar c = [input characterAtIndex:i];
        if (c == 0x1b && i + 1 < n && [input characterAtIndex:i + 1] == '[') {
            i += 2;
            while (i < n) {
                unichar ch = [input characterAtIndex:i++];
                if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')) break;
            }
            continue;
        }
        [out appendFormat:@"%C", c];
        i++;
    }
    return out;
}

/* Parses Claude CLI reset strings like:
 *   "Dec 12 at 3pm (America/Chicago)"
 *   "Dec 12, 2026 at 3:30pm (UTC)"
 *   "5:30pm (America/Chicago)"
 *   "3pm"
 * Returns epoch seconds or 0 on failure. */
static int64_t mp_parse_claude_cli_reset(NSString *raw, int64_t nowSec, int spanHours) {
    if (!raw.length) return 0;
    NSString *text = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSTimeZone *tz = [NSTimeZone localTimeZone];
    NSRange openParen = [text rangeOfString:@"(" options:NSBackwardsSearch];
    if (openParen.location != NSNotFound && [text hasSuffix:@")"]) {
        NSString *tzName = [[text substringWithRange:NSMakeRange(openParen.location + 1, text.length - openParen.location - 2)]
                            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (tzName.length) {
            /* A zone nobody knows makes the clock meaningless. "()" is just no zone. */
            tz = [NSTimeZone timeZoneWithName:tzName] ?: [NSTimeZone timeZoneWithAbbreviation:tzName.uppercaseString];
            if (!tz) return 0;
        }
        text = [[text substringToIndex:openParen.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (!text.length) return 0;

    /* Extract trailing clock "3pm" / "3:30pm" / "11:05 am". */
    NSRegularExpression *clockRe = [NSRegularExpression regularExpressionWithPattern:@"(\\d{1,2})(?::(\\d{2}))?\\s*(am|pm)$"
                                                                           options:NSRegularExpressionCaseInsensitive
                                                                             error:NULL];
    NSTextCheckingResult *cm = [clockRe firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!cm) return 0;
    NSInteger hour = [[text substringWithRange:[cm rangeAtIndex:1]] integerValue];
    NSInteger minute = ([cm rangeAtIndex:2].location != NSNotFound) ? [[text substringWithRange:[cm rangeAtIndex:2]] integerValue] : 0;
    NSString *ampm = [[text substringWithRange:[cm rangeAtIndex:3]] lowercaseString];
    if (hour < 1 || hour > 12 || minute < 0 || minute > 59) return 0;
    NSInteger hour24 = (hour % 12) + ([ampm isEqualToString:@"pm"] ? 12 : 0);

    NSString *datePart = [[text substringToIndex:cm.range.location]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([datePart.lowercaseString hasSuffix:@" at"]) {
        datePart = [[datePart substringToIndex:datePart.length - 3]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    } else if ([datePart.lowercaseString isEqualToString:@"at"]) {
        datePart = @"";
    } else if ([datePart hasSuffix:@","]) {
        datePart = [[datePart substringToIndex:datePart.length - 1]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }

    NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = tz;
    NSDate *nowDate = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)nowSec];
    NSDateComponents *nowComps = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay) fromDate:nowDate];

    NSMutableArray<NSNumber *> *cands = [NSMutableArray arrayWithCapacity:5];
    BOOL explicitYear = NO;
    if (datePart.length) {
        static NSArray<NSString *> *months;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            months = @[ @"jan", @"feb", @"mar", @"apr", @"may", @"jun", @"jul", @"aug", @"sep", @"oct", @"nov", @"dec" ];
        });
        NSRegularExpression *dateRe = [NSRegularExpression regularExpressionWithPattern:@"^([A-Za-z]{3})\\s+(\\d{1,2})(?:,\\s*(\\d{4}))?$"
                                                                              options:0
                                                                                error:NULL];
        NSTextCheckingResult *dm = [dateRe firstMatchInString:datePart options:0 range:NSMakeRange(0, datePart.length)];
        if (!dm) return 0;
        NSUInteger monthIdx = [months indexOfObject:[[datePart substringWithRange:[dm rangeAtIndex:1]] lowercaseString]];
        NSInteger day = [[datePart substringWithRange:[dm rangeAtIndex:2]] integerValue];
        if (monthIdx == NSNotFound || day < 1 || day > 31) return 0;
        NSInteger baseYear = nowComps.year;
        NSArray<NSNumber *> *years;
        if ([dm rangeAtIndex:3].location != NSNotFound) {
            explicitYear = YES;
            years = @[ @([[datePart substringWithRange:[dm rangeAtIndex:3]] integerValue]) ];
        } else {
            years = @[ @(baseYear - 1), @(baseYear), @(baseYear + 1) ];
        }
        for (NSNumber *y in years) {
            NSDateComponents *dc = [[NSDateComponents alloc] init];
            dc.year = y.integerValue;
            dc.month = (NSInteger)monthIdx + 1;
            dc.day = day;
            dc.hour = hour24;
            dc.minute = minute;
            dc.second = 0;
            NSDate *d = [cal dateFromComponents:dc];
            if (!d) continue;
            NSDateComponents *chk = [cal components:(NSCalendarUnitMonth | NSCalendarUnitDay) fromDate:d];
            if (chk.month == (NSInteger)monthIdx + 1 && chk.day == day) {
                [cands addObject:@((int64_t)llround(d.timeIntervalSince1970))];
            }
        }
    } else {
        for (NSInteger off = -1; off <= 2; off++) {
            NSDateComponents *dc = [[NSDateComponents alloc] init];
            dc.year = nowComps.year;
            dc.month = nowComps.month;
            dc.day = nowComps.day + off;
            dc.hour = hour24;
            dc.minute = minute;
            dc.second = 0;
            NSDate *d = [cal dateFromComponents:dc];
            if (d) [cands addObject:@((int64_t)llround(d.timeIntervalSince1970))];
        }
    }
    if (!cands.count) return 0;
    [cands sortUsingSelector:@selector(compare:)];
    if (explicitYear) return cands[0].longLongValue;

    int64_t horizon = nowSec + (int64_t)(spanHours + 2) * 3600LL;
    for (NSNumber *c in cands) {
        int64_t v = c.longLongValue;
        if (v >= nowSec && v <= horizon) return v;
    }
    if (datePart.length) {
        for (NSNumber *c in cands) {
            int64_t v = c.longLongValue;
            if (v >= nowSec - 86400LL && v <= horizon) return v;
        }
    }
    /* Outside the window the text belongs to, so it says nothing about this reset. A clock without a
     * date still means its next occurrence. */
    if (datePart.length) return 0;
    for (NSNumber *c in cands) if (c.longLongValue >= nowSec) return c.longLongValue;
    return 0;
}

static BOOL mp_claude_cli_text_refused(NSString *text) {
    if (!text.length) return NO;
    NSString *low = text.lowercaseString;
    static NSArray<NSString *> *markers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        markers = @[ @"unauthorized", @"forbidden", @"signed out", @"not signed in", @"not logged in",
                     @"sign-in expired", @"sign-in has expired", @"authentication failed",
                     @"authentication required", @"invalid token", @"invalid access token" ];
    });
    for (NSString *m in markers) {
        if ([low containsString:m]) return YES;
    }
    return NO;
}

/* Parses percentage from a line fragment like "93% used" or "92.6% used". */
static BOOL mp_parse_pct_used_prefix(const char *s, float *pctOut) {
    if (!s) return NO;
    while (*s == ' ' || *s == '\t') s++;
    char *end = NULL;
    double v = strtod(s, &end);
    if (!end || end == s) return NO;
    if (*end != '%') return NO;
    end++;
    while (*end == ' ' || *end == '\t') end++;
    if (strncasecmp(end, "used", 4) != 0) return NO;
    *pctOut = mp_clamp_pct(v);
    return YES;
}

/* Fallback parser for `claude -p /usage --output-format json` stdout when the
 * immediate post-heal OAuth HTTP fetch fails (e.g., 429). */
static BOOL mp_parse_claude_cli_usage(NSData *data, const mp_provider_quota_t *prev,
                                      mp_provider_quota_t *out, BOOL *deniedOut) {
    if (deniedOut) *deniedOut = NO;
    if (!data.length) return NO;
    id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    NSDictionary *env = nil;
    if ([decoded isKindOfClass:[NSDictionary class]]) {
        env = (NSDictionary *)decoded;
    } else if ([decoded isKindOfClass:[NSArray class]]) {
        for (id item in [(NSArray *)decoded reverseObjectEnumerator]) {
            NSDictionary *d = MPDict(item);
            if ([MPStr(d[@"type"]) isEqualToString:@"result"]) { env = d; break; }
        }
    }
    if (!env) return NO;
    NSString *rawResult = MPStr(env[@"result"]);
    if (!rawResult.length) return NO;
    NSString *resultText = mp_strip_ansi(rawResult);
    if (mp_claude_cli_text_refused(resultText)) {
        if (deniedOut) *deniedOut = YES;
        return NO;
    }
    if ([MPNum(env[@"is_error"]) boolValue]) return NO;

    int64_t now = mp_now_sec();
    BOOL has7 = NO, has5 = NO;
    float p7 = 0, p5 = 0;
    int64_t r7 = 0, r5 = 0;
    NSArray<NSString *> *lines = [resultText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *label = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *rest = [line substringFromIndex:colon.location + 1];
        BOOL is7 = !has7 && ([label isEqualToString:@"Current week (all models)"] || [label isEqualToString:@"Current week"]);
        BOOL is5 = !has5 && [label isEqualToString:@"Current session"];
        if (!is7 && !is5) continue;

        NSArray<NSString *> *frags = [rest componentsSeparatedByString:@"·"];
        if (!frags.count) continue;
        float pct = 0;
        if (!mp_parse_pct_used_prefix(frags[0].UTF8String, &pct)) continue;

        int64_t parsedReset = 0;
        for (NSUInteger fi = 1; fi < frags.count; fi++) {
            NSString *f = [frags[fi] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if ([f.lowercaseString hasPrefix:@"resets "]) {
                parsedReset = mp_parse_claude_cli_reset([f substringFromIndex:7], now, is5 ? 5 : 168);
                break;
            }
        }
        if (is7) { has7 = YES; p7 = pct; r7 = parsedReset; }
        else     { has5 = YES; p5 = pct; r5 = parsedReset; }
    }
    if (!has7 && !has5) return NO;

    mp_provider_quota_t tmp;
    if (prev) tmp = *prev;
    else memset(&tmp, 0, sizeof tmp);
    tmp.has_secondary = false;
    tmp.secondary_used_pct = 0;
    tmp.secondary_window_mins = 0;
    tmp.secondary_resets_at = 0;
    if (has7) {
        tmp.primary_used_pct = p7;
        tmp.primary_window_mins = 10080;
        tmp.primary_resets_at = r7 > 0 ? r7
                              : ((prev && prev->available && prev->primary_window_mins == 10080)
                                 ? mp_roll_resets_at(prev->primary_resets_at, 10080, now) : 0);
        if (has5) {
            tmp.has_secondary = true;
            tmp.secondary_used_pct = p5;
            tmp.secondary_window_mins = 300;
            tmp.secondary_resets_at = r5 > 0 ? r5
                                    : ((prev && prev->has_secondary && prev->secondary_window_mins == 300 &&
                                        prev->secondary_resets_at > now) ? prev->secondary_resets_at : 0);
        }
    } else {
        tmp.primary_used_pct = p5;
        tmp.primary_window_mins = 300;
        tmp.primary_resets_at = r5 > 0 ? r5
                              : ((prev && prev->available && prev->primary_window_mins == 300 &&
                                  prev->primary_resets_at > now) ? prev->primary_resets_at : 0);
    }
    tmp.reset_credits = 0;
    tmp.available = true;
    tmp.updated_at = now;
    tmp.stale = false;
    tmp.error_msg[0] = '\0';
    mp_set_cstr(tmp.source, sizeof tmp.source, "claude_cli");
    *out = tmp;
    return YES;
}

static BOOL mp_claude_fetch_oauth(NSString *token, mp_provider_quota_t *q,
                                  int64_t *httpBackoffUntil, const char **errOut, BOOL *authFailedOut) {
    if (authFailedOut) *authFailedOut = NO;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
                                [NSURL URLWithString:@"https://api.anthropic.com/api/oauth/usage"]];
    req.HTTPMethod = @"GET";
    req.timeoutInterval = MP_HTTP_TIMEOUT_SEC;
    [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    token = nil;
    [req setValue:@"oauth-2025-04-20" forHTTPHeaderField:@"anthropic-beta"];
    [req setValue:@"claude-code/2.1" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    mp_http_result_t r = mp_http_get(req);
    req = nil;

    if (r.transportError) {
        if (errOut) *errOut = mp_transport_error();
        return NO;
    }
    if (r.status == 401 || r.status == 403) {
        if (errOut) *errOut = MP_ERR_TOKEN_EXPIRED;
        if (authFailedOut) *authFailedOut = YES;
        return NO;
    }
    if (r.status == 429) {
        if (errOut) *errOut = MP_ERR_RATE_LIMITED;
        if (httpBackoffUntil) *httpBackoffUntil = mp_now_sec() + MP_CLAUDE_429_BACKOFF_SEC;
        return NO;
    }
    if (r.status != 200) {
        if (errOut) *errOut = "接口异常";
        return NO;
    }
    NSDictionary *root = r.data ? MPDict([NSJSONSerialization JSONObjectWithData:r.data options:0 error:NULL]) : nil;
    if (mp_parse_claude_usage(root, q)) {
        q->updated_at = mp_now_sec();
        q->stale = false;
        q->error_msg[0] = '\0';
        mp_set_cstr(q->source, sizeof q->source, "oauth");
        return YES;
    }
    if (errOut) *errOut = "格式异常";
    return NO;
}

/* One refresh at a time uses the plain fields. The main thread clears the Keychain backoff and the cache
 * reader reports an organization switch, so those are atomic. */
typedef struct {
    int64_t httpBackoffUntil;
    int64_t cliBackoffUntil;
    _Atomic int64_t orgSince;
    _Atomic int64_t keychainUntil;
    _Atomic int keychainTimeouts;
} mp_claude_state_t;

static int64_t mp_keychain_backoff(int timeouts) {
    int64_t wait = MP_KEYCHAIN_BACKOFF_SEC;
    while (--timeouts > 0 && wait < MP_KEYCHAIN_BACKOFF_MAX_SEC) wait *= 2;
    return wait < MP_KEYCHAIN_BACKOFF_MAX_SEC ? wait : MP_KEYCHAIN_BACKOFF_MAX_SEC;
}

static void mp_keychain_result(mp_claude_state_t *st, mp_claude_cred_status_t status) {
    if (status == MPClaudeCredTimeout) {
        int n = atomic_fetch_add(&st->keychainTimeouts, 1) + 1;
        atomic_store(&st->keychainUntil, mp_now_sec() + mp_keychain_backoff(n));
    } else {
        atomic_store(&st->keychainTimeouts, 0);
        atomic_store(&st->keychainUntil, 0);
    }
}

static void mp_keychain_reset(mp_claude_state_t *st) {
    atomic_store(&st->keychainTimeouts, 0);
    atomic_store(&st->keychainUntil, 0);
}

static BOOL mp_keychain_waits(mp_claude_state_t *st, int64_t now) {
    int64_t until = atomic_load(&st->keychainUntil);
    return until > now && until - now <= MP_KEYCHAIN_BACKOFF_MAX_SEC; /* else the clock was set back */
}

/* Worker-queue only. `q` holds the previous snapshot on entry. */
static void mp_refresh_claude(mp_provider_quota_t *q, mp_claude_state_t *st) {
    int64_t *httpBackoffUntil = &st->httpBackoffUntil, *cliBackoffUntil = &st->cliBackoffUntil;
    mp_provider_quota_t prev = *q;
    char plan[32] = { 0 };
    char orgUuid[64] = { 0 };
    const char *err = NULL;
    BOOL ok = NO;
    int64_t now = mp_now_sec();

    @autoreleasepool {
        mp_claude_read_profile(plan, sizeof plan, orgUuid, sizeof orgUuid);

        int64_t expiresAt = 0;
        mp_claude_cred_status_t credStatus = MPClaudeCredMissing;
        NSString *token = nil;
        if (mp_keychain_waits(st, now)) {
            credStatus = MPClaudeCredTimeout;
        } else {
            token = mp_claude_read_token(plan, sizeof plan, orgUuid, sizeof orgUuid, &expiresAt, &credStatus);
            mp_keychain_result(st, credStatus);
        }

        /* Account-switch invalidation: never carry another org's quota, nor its plan name. */
        if (orgUuid[0] && prev.account_id[0] && strcmp(orgUuid, prev.account_id) != 0) {
            memset(&prev, 0, sizeof prev);
            *q = prev;
            atomic_store(&st->orgSince, now);
        }

        BOOL needCliHeal = NO;
        if (credStatus == MPClaudeCredLocked) {
            token = nil;
            err = "钥匙串已锁定";
            needCliHeal = NO;
        } else if (credStatus == MPClaudeCredDenied) {
            token = nil;
            err = MP_ERR_KEYCHAIN_DENIED;
        } else if (credStatus == MPClaudeCredTimeout) {
            token = nil;
            err = MP_ERR_KEYCHAIN_SLOW;
            needCliHeal = NO;
        } else if (credStatus == MPClaudeCredMissing || !token) {
            token = nil;
            err = mp_claude_has_custom_config() ? MP_ERR_CLAUDE_CUSTOM : MP_ERR_CLAUDE_LOGIN;
            needCliHeal = NO;
        } else if (expiresAt > 0 && now >= expiresAt - 5) {
            token = nil;
            err = MP_ERR_TOKEN_EXPIRED;
            needCliHeal = YES;
        } else if (*httpBackoffUntil > now) {
            token = nil;
            err = MP_ERR_RATE_LIMITED;
        } else {
            BOOL authFailed = NO;
            ok = mp_claude_fetch_oauth(token, q, httpBackoffUntil, &err, &authFailed);
            token = nil;
            if (!ok && authFailed) needCliHeal = YES;
        }

        /* Layer 2: zero-token `claude -p /usage` auto-heals expired Keychain OAuth
         * under Claude Code's own locks, then re-queries OAuth for precise data. */
        if (!ok && needCliHeal && *cliBackoffUntil <= now) {
            NSData *cliOut = mp_claude_cli_usage_heal();
            if (cliOut) {
                int64_t freshExp = 0;
                mp_claude_cred_status_t freshCred = MPClaudeCredMissing;
                NSString *freshTok = mp_claude_read_token(plan, sizeof plan, orgUuid, sizeof orgUuid, &freshExp, &freshCred);
                mp_keychain_result(st, freshCred);
                now = mp_now_sec();
                if (freshCred == MPClaudeCredOK && freshTok && !(freshExp > 0 && now >= freshExp - 5) &&
                    *httpBackoffUntil <= now) {
                    BOOL dummyAuth = NO;
                    ok = mp_claude_fetch_oauth(freshTok, q, httpBackoffUntil, &err, &dummyAuth);
                }
                freshTok = nil;
                if (!ok) {
                    BOOL denied = NO;
                    if (mp_parse_claude_cli_usage(cliOut, &prev, q, &denied)) {
                        ok = YES;
                    } else if (denied) {
                        err = MP_ERR_TOKEN_EXPIRED;
                    } else if (freshCred == MPClaudeCredLocked) {
                        err = "钥匙串已锁定";
                    } else if (freshCred == MPClaudeCredDenied) {
                        err = MP_ERR_KEYCHAIN_DENIED;
                    } else if (freshCred == MPClaudeCredTimeout) {
                        err = MP_ERR_KEYCHAIN_SLOW;
                    }
                }
            }
            if (!ok) {
                *cliBackoffUntil = mp_now_sec() + MP_CLAUDE_CLI_BACKOFF_SEC;
            }
        }

        if (!ok) {
            /* Layer 3: live Claude Desktop plan-usage-history.json + abtop cache.
             * Always choose the freshest reading among Desktop, abtop, and prev. */
            now = mp_now_sec();
            mp_provider_quota_t deskQ, abQ, best;
            BOOL haveBest = NO;
            if (prev.available) {
                best = prev;
                haveBest = YES;
            }
            BOOL upgradedFromLocal = NO;
            if (mp_claude_read_desktop_history(orgUuid, &prev, &deskQ)) {
                if (!haveBest || deskQ.updated_at >= best.updated_at) {
                    best = deskQ;
                    haveBest = YES;
                    upgradedFromLocal = YES;
                }
            }
            if (mp_claude_read_abtop(orgUuid, atomic_load(&st->orgSince), &prev, &abQ)) {
                if (!haveBest || abQ.updated_at >= best.updated_at) {
                    best = abQ;
                    haveBest = YES;
                    upgradedFromLocal = YES;
                }
            }

            if (haveBest) {
                *q = best;
                int64_t age = now - q->updated_at;
                int64_t freshLimit = (strcmp(q->source, "desktop") == 0)
                                     ? MP_CLAUDE_DESKTOP_FRESH_SEC : MP_QUOTA_AUTO_INTERVAL_SEC;
                if (upgradedFromLocal && age >= -60 && age <= freshLimit) {
                    q->stale = false;
                    q->error_msg[0] = '\0';
                    ok = YES;
                } else {
                    q->stale = true;
                    mp_set_cstr(q->error_msg, sizeof q->error_msg, err);
                }
            } else {
                *q = prev;
                q->available = false;
                q->stale = false;
                mp_set_cstr(q->error_msg, sizeof q->error_msg, err);
            }
        }
    }

    if (plan[0]) mp_set_cstr(q->plan_label, sizeof q->plan_label, plan);
    if (orgUuid[0]) mp_set_cstr(q->account_id, sizeof q->account_id, orgUuid);
    q->loading = false;
}

/* ------------------------------------------------------------------------ */
/* Codex                                                                     */
/* ------------------------------------------------------------------------ */
static void mp_codex_plan_label(NSString *plan, char *out, size_t len) {
    NSString *p = plan.lowercaseString ?: @"";
    const char *l = NULL;
    if ([p isEqualToString:@"prolite"] || [p isEqualToString:@"pro_lite"]) l = "Pro Lite";
    else if ([p isEqualToString:@"pro"]) l = "Pro";
    else if ([p isEqualToString:@"plus"]) l = "Plus";
    else if ([p isEqualToString:@"team"]) l = "Team";
    else if ([p isEqualToString:@"enterprise"]) l = "Enterprise";
    else if ([p isEqualToString:@"business"]) l = "Business";
    else if ([p isEqualToString:@"free"]) l = "Free";
    if (l) mp_set_cstr(out, len, l);
    else if (p.length) mp_set_cstr(out, len, p.capitalizedString.UTF8String);
    else out[0] = '\0';
}

static BOOL mp_parse_codex_window(NSDictionary *w, float *pct, int32_t *mins, int64_t *resets) {
    if (!w) return NO;
    NSNumber *p = MPNum(w[@"usedPercent"]);
    if (!p) return NO;
    *pct = mp_clamp_pct(p.doubleValue);
    *mins = (int32_t)MPNum(w[@"windowDurationMins"]).intValue;
    *resets = mp_epoch_from(w[@"resetsAt"]);
    return YES;
}

/* `result` is the account/rateLimits/read result (cache file's "data"). */
static BOOL mp_parse_codex_result(NSDictionary *result, mp_provider_quota_t *q) {
    if (!result) return NO;
    NSDictionary *rl = MPDict(result[@"rateLimits"]);
    if (!rl) rl = MPDict(MPDict(result[@"rateLimitsByLimitId"])[@"codex"]);
    if (!rl) return NO;
    float p = 0;
    int32_t m = 0;
    int64_t r = 0;
    if (!mp_parse_codex_window(MPDict(rl[@"primary"]), &p, &m, &r)) return NO;
    q->primary_used_pct = p;
    q->primary_window_mins = m;
    q->primary_resets_at = r;
    q->has_secondary = mp_parse_codex_window(MPDict(rl[@"secondary"]), &p, &m, &r);
    q->secondary_used_pct = q->has_secondary ? p : 0;
    q->secondary_window_mins = q->has_secondary ? m : 0;
    q->secondary_resets_at = q->has_secondary ? r : 0;
    mp_codex_plan_label(MPStr(rl[@"planType"]), q->plan_label, sizeof q->plan_label);
    NSNumber *credits = MPNum(MPDict(result[@"rateLimitResetCredits"])[@"availableCount"]);
    q->reset_credits = credits ? (int32_t)credits.intValue : 0;
    NSString *aid = MPStr(result[@"accountId"]);
    if (aid.length) mp_set_cstr(q->account_id, sizeof q->account_id, aid.UTF8String);
    q->available = true;
    mp_set_cstr(q->source, sizeof q->source, "codex");
    return YES;
}

/* Translates chatgpt.com/backend-api/wham/usage (snake_case) into the exact
 * aiusage-compatible camelCase `data` dictionary used by codex_rate_limits.json. */
static NSDictionary *mp_codex_wham_window_to_camel(NSDictionary *w) {
    if (!w) return nil;
    NSNumber *pct = MPNum(w[@"used_percent"]);
    if (!pct) return nil;
    NSNumber *secs = MPNum(w[@"limit_window_seconds"]);
    int64_t resets = mp_epoch_from(w[@"reset_at"]); /* number, ISO 8601, "" or null */
    double after = MPNum(w[@"reset_after_seconds"]).doubleValue;
    if (resets <= 0 && after > 0 && after < 366.0 * 86400.0) resets = mp_now_sec() + (int64_t)after;
    int mins = secs ? (int)llround(secs.doubleValue / 60.0) : 0;
    return @{
        @"usedPercent": pct,
        @"windowDurationMins": @(mins),
        @"resetsAt": @(resets),
    };
}

typedef enum {
    MPCodexHttpSkipOrRetry   = 0,
    MPCodexHttpOK            = 1,
    MPCodexHttpRateLimited   = 2,
    MPCodexHttpUnauth        = 3,
    MPCodexHttpTransportFail = 4,
} mp_codex_http_outcome_t;

/* Only used by a full Codex refresh. Determine the active account before
 * trusting the shared cache, even when HTTP is backed off or the JWT expired. */
static NSDictionary *mp_read_codex_auth(void) {
    NSString *path = mp_codex_auth_path();
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    if (st.st_size <= 0 || st.st_size > 2 * 1024 * 1024) return nil;
    NSMutableData *raw = [NSMutableData dataWithContentsOfFile:path options:0 error:NULL];
    if (!raw.length) return nil;
    NSDictionary *auth = MPDict([NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL]);
    mp_secure_zero(raw.mutableBytes, raw.length);
    return auth;
}

static NSString *mp_codex_identity(NSDictionary *auth) {
    NSDictionary *tokens = MPDict(auth[@"tokens"]);
    NSString *accountId = MPStr(tokens[@"account_id"]);
    if (accountId.length) return accountId;
    NSDictionary *idClaims = mp_decode_jwt_payload(MPStr(tokens[@"id_token"]));
    return MPStr(MPDict(idClaims[@"https://api.openai.com/auth"])[@"chatgpt_account_id"]);
}

static BOOL mp_codex_uses_api_key(NSDictionary *auth) {
    return [MPStr(auth[@"auth_mode"]) isEqual:@"apikey"] ||
        (!MPStr(MPDict(auth[@"tokens"])[@"access_token"]).length && MPStr(auth[@"OPENAI_API_KEY"]).length);
}

static BOOL mp_codex_matches(const mp_provider_quota_t *q, const char *account) {
    return !account || !account[0] || strcmp(account, q->account_id) == 0;
}

static NSDictionary *mp_codex_http_rate_limits(NSDictionary *auth, NSString *accountId,
                                               int64_t *httpBackoffUntil,
                                               mp_codex_http_outcome_t *outcomeOut) {
    if (outcomeOut) *outcomeOut = MPCodexHttpSkipOrRetry;
    int64_t now = mp_now_sec();
    if (httpBackoffUntil && *httpBackoffUntil > now) {
        if (outcomeOut) *outcomeOut = MPCodexHttpRateLimited;
        return nil;
    }
    NSString *accessToken = MPStr(MPDict(auth[@"tokens"])[@"access_token"]);
    if (!auth || !accessToken.length || !accountId.length) {
        if (outcomeOut) *outcomeOut = MPCodexHttpUnauth;
        return nil;
    }

    /* Check JWT exp so expired tokens fall straight through to codex app-server. */
    NSDictionary *atClaims = mp_decode_jwt_payload(accessToken);
    int64_t exp = mp_epoch_from(atClaims[@"exp"]);
    if (exp > 0 && now >= exp - 5) return nil;

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
                                [NSURL URLWithString:@"https://chatgpt.com/backend-api/wham/usage"]];
    req.HTTPMethod = @"GET";
    req.timeoutInterval = MP_HTTP_TIMEOUT_SEC;
    [req setValue:[@"Bearer " stringByAppendingString:accessToken] forHTTPHeaderField:@"Authorization"];
    accessToken = nil;
    [req setValue:accountId forHTTPHeaderField:@"ChatGPT-Account-Id"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"codex-cli/1.0" forHTTPHeaderField:@"User-Agent"];

    mp_http_result_t r = mp_http_get(req);
    req = nil;
    if (r.status == 429) {
        if (httpBackoffUntil) *httpBackoffUntil = mp_now_sec() + MP_CODEX_429_BACKOFF_SEC;
        if (outcomeOut) *outcomeOut = MPCodexHttpRateLimited;
        return nil;
    }
    if (r.transportError) {
        if (outcomeOut) *outcomeOut = MPCodexHttpTransportFail;
        return nil;
    }
    if (r.status == 401 || r.status == 403) {
        if (outcomeOut) *outcomeOut = MPCodexHttpSkipOrRetry;
        return nil;
    }
    if (r.status != 200 || !r.data.length) {
        if (outcomeOut) *outcomeOut = MPCodexHttpTransportFail;
        return nil;
    }

    NSDictionary *wham = MPDict([NSJSONSerialization JSONObjectWithData:r.data options:0 error:NULL]);
    NSDictionary *rl = MPDict(wham[@"rate_limit"]);
    NSDictionary *prim = mp_codex_wham_window_to_camel(MPDict(rl[@"primary_window"]));
    if (!prim) return nil;
    NSDictionary *sec = mp_codex_wham_window_to_camel(MPDict(rl[@"secondary_window"]));

    NSMutableDictionary *limitObj = [NSMutableDictionary dictionaryWithDictionary:@{
        @"limitId": @"codex",
        @"primary": prim,
        @"secondary": sec ?: [NSNull null],
        @"planType": MPStr(wham[@"plan_type"]) ?: @"",
    }];
    NSDictionary *rawCredits = MPDict(wham[@"credits"]);
    if (rawCredits) {
        NSMutableDictionary *c = [NSMutableDictionary dictionary];
        if (rawCredits[@"has_credits"]) c[@"hasCredits"] = rawCredits[@"has_credits"];
        if (rawCredits[@"unlimited"]) c[@"unlimited"] = rawCredits[@"unlimited"];
        if (rawCredits[@"balance"]) c[@"balance"] = rawCredits[@"balance"];
        limitObj[@"credits"] = c;
    }
    NSDictionary *rawReset = MPDict(wham[@"rate_limit_reset_credits"]);
    NSNumber *availCount = MPNum(rawReset[@"available_count"]) ?: @0;
    if (outcomeOut) *outcomeOut = MPCodexHttpOK;

    return @{
        @"rateLimits": limitObj,
        @"rateLimitsByLimitId": @{ @"codex": limitObj },
        @"rateLimitResetCredits": @{ @"availableCount": availCount },
        @"accountId": MPStr(wham[@"account_id"]) ?: accountId,
    };
}

/* Reads ~/.claude/codex_rate_limits.json into q. ageOut = now - updated_at. */
static BOOL mp_codex_read_cache(mp_provider_quota_t *q, int64_t *ageOut) {
    int64_t mt = 0;
    NSDictionary *root = mp_read_json_file(mp_codex_cache_path(), &mt);
    if (!root) return NO;
    mp_provider_quota_t tmp = {0};
    if (!mp_parse_codex_result(MPDict(root[@"data"]), &tmp)) return NO;
    int64_t up = mp_epoch_from(root[@"updated_at"]);
    if (!root[@"updated_at"]) up = mt; // legacy caches only
    if (up <= 0 || up > mp_now_sec() + 60) return NO;
    tmp.updated_at = up;
    *q = tmp;
    if (ageOut) *ageOut = mp_now_sec() - up;
    return YES;
}

static BOOL mp_write_all(int fd, const char *s) {
    size_t left = strlen(s);
    while (left > 0) {
        ssize_t w = write(fd, s, left);
        if (w < 0) { if (errno == EINTR) continue; return NO; }
        s += w;
        left -= (size_t)w;
    }
    return YES;
}

/* Reads newline-delimited JSON until a message with "id" == wantID arrives. */
static NSDictionary *mp_read_jsonrpc(int fd, NSMutableData *buf, long wantID, struct timespec deadline) {
    for (;;) {
        /* Drain complete lines already buffered. */
        for (;;) {
            const char *bytes = buf.bytes;
            const char *nl = buf.length ? memchr(bytes, '\n', buf.length) : NULL;
            if (!nl) break;
            NSUInteger lineLen = (NSUInteger)(nl - bytes);
            NSDictionary *msg = nil;
            if (lineLen > 0) {
                NSData *line = [NSData dataWithBytesNoCopy:(void *)bytes length:lineLen freeWhenDone:NO];
                msg = MPDict([NSJSONSerialization JSONObjectWithData:line options:0 error:NULL]);
            }
            [buf replaceBytesInRange:NSMakeRange(0, lineLen + 1) withBytes:NULL length:0];
            NSNumber *mid = MPNum(msg[@"id"]);
            if (mid && mid.longValue == wantID) return msg;
        }
        int64_t left = mp_ms_left(deadline);
        if (left <= 0) return nil;
        struct pollfd pfd = { fd, POLLIN, 0 };
        int pr = poll(&pfd, 1, (int)left);
        if (pr < 0) { if (errno == EINTR) continue; return nil; }
        if (pr == 0) return nil;
        uint8_t chunk[16384];
        ssize_t n = read(fd, chunk, sizeof chunk);
        if (n < 0) { if (errno == EINTR || errno == EAGAIN) continue; return nil; }
        if (n == 0) return nil; /* EOF */
        if (buf.length + (NSUInteger)n > 8 * 1024 * 1024) return nil;
        [buf appendBytes:chunk length:(NSUInteger)n];
    }
}

static NSString *mp_codex_binary(void) {
    return mp_find_cli(@"codex", mp_cli_dirs(NSHomeDirectory(), NSProcessInfo.processInfo.environment, nil));
}

/* Spawns `codex app-server --stdio`, performs initialize + account/rateLimits/read
 * and returns the `result` dict (nil on any failure / 10 s timeout). */
static NSDictionary *mp_codex_live_rate_limits(void) {
    NSString *bin __attribute__((objc_precise_lifetime)) = mp_codex_binary();
    if (!bin) return nil;

    int inPipe[2] = { -1, -1 }, outPipe[2] = { -1, -1 };
    if (pipe(inPipe) != 0) return nil;
    if (pipe(outPipe) != 0) { close(inPipe[0]); close(inPipe[1]); return nil; }
    fcntl(inPipe[1], F_SETFD, FD_CLOEXEC);
    fcntl(outPipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(inPipe[1], F_SETNOSIGPIPE, 1); /* never SIGPIPE the host app */

    char **envp = NULL;
    NSArray<NSString *> *envOwner __attribute__((objc_precise_lifetime)) = mp_build_gui_env(bin, nil, &envp);
    if (!envp) { close(inPipe[0]); close(inPipe[1]); close(outPipe[0]); close(outPipe[1]); return nil; }

    char *argv[] = { (char *)bin.fileSystemRepresentation, "app-server", "--stdio", NULL };

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
#if defined(__MAC_OS_X_VERSION_MIN_REQUIRED) && __MAC_OS_X_VERSION_MIN_REQUIRED >= 260000
    posix_spawn_file_actions_addchdir(&fa, "/tmp");
#else
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    posix_spawn_file_actions_addchdir_np(&fa, "/tmp");
#pragma clang diagnostic pop
#endif
    posix_spawn_file_actions_adddup2(&fa, inPipe[0], STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&fa, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    sigset_t defSigs;
    sigemptyset(&defSigs);
    sigaddset(&defSigs, SIGPIPE);
    sigaddset(&defSigs, SIGTERM);
    sigset_t noMask;
    sigemptyset(&noMask);
    posix_spawnattr_setsigdefault(&attr, &defSigs);
    posix_spawnattr_setsigmask(&attr, &noMask);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT |
                                    POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &fa, &attr, argv, envp);
    (void)envOwner;
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    free(envp);
    close(inPipe[0]);
    close(outPipe[1]);
    if (rc != 0) { close(inPipe[1]); close(outPipe[0]); return nil; }

    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += MP_CODEX_TIMEOUT_MS / 1000;

    NSDictionary *result = nil;
    NSMutableData *buf = [NSMutableData dataWithCapacity:16384];
    const char *init = "{\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"macpulse\",\"version\":\"2.1\"},"
                       "\"capabilities\":{\"experimentalApi\":true}}}\n";
    if (mp_write_all(inPipe[1], init)) {
        NSDictionary *r1 = mp_read_jsonrpc(outPipe[0], buf, 1, deadline);
        if (r1 && !r1[@"error"]) {
            const char *req = "{\"method\":\"initialized\"}\n"
                              "{\"id\":2,\"method\":\"account/rateLimits/read\",\"params\":{}}\n";
            if (mp_write_all(inPipe[1], req)) {
                NSDictionary *r2 = mp_read_jsonrpc(outPipe[0], buf, 2, deadline);
                result = MPDict(r2[@"result"]);
            }
        }
    }
    close(inPipe[1]);
    close(outPipe[0]);
    mp_reap_child_async(pid, mp_ms_left(deadline) > 0 ? 1500 : 0, nil);
    return result;
}

/* Writes {"updated_at": "<ISO8601>", "data": result} exactly like aiusage. */
static void mp_codex_write_cache(NSDictionary *result, int64_t now) {
    NSData *body = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
    if (!body) return;
    char iso[48];
    mp_format_iso8601_local(now, iso, sizeof iso);
    NSMutableData *out = [NSMutableData dataWithCapacity:body.length + 64];
    char head[96];
    int hn = snprintf(head, sizeof head, "{\"updated_at\": \"%s\", \"data\": ", iso);
    [out appendBytes:head length:(NSUInteger)hn];
    [out appendData:body];
    [out appendBytes:"}" length:1];
    mp_atomic_write_0600(mp_codex_cache_path(), out);
}

/* Worker-queue only. */
static void mp_refresh_codex(mp_provider_quota_t *q, BOOL force, int64_t *httpBackoffUntil, NSDictionary *auth) {
    mp_provider_quota_t prev = *q;
    @autoreleasepool {
        if (mp_codex_uses_api_key(auth)) {
            memset(q, 0, sizeof *q);
            mp_set_cstr(q->error_msg, sizeof q->error_msg, MP_ERR_CODEX_API_KEY);
            return;
        }
        NSString *account = mp_codex_identity(auth);
        if (!mp_codex_matches(&prev, account.UTF8String)) memset(&prev, 0, sizeof prev);
        int64_t age = INT64_MAX;
        mp_provider_quota_t cached = {0};
        BOOL haveCache = mp_codex_read_cache(&cached, &age) &&
                         mp_codex_matches(&cached, account.length ? account.UTF8String : prev.account_id);
        if (!force && haveCache && age >= 0 && age < MP_CODEX_FAST_AGE_SEC) {
            *q = cached;
            q->stale = false;
            q->error_msg[0] = '\0';
        } else {
            /* Layer 1: direct HTTP wham/usage (~200 ms, zero subprocess).
             * Layer 2: `codex app-server --stdio` fallback (auto-heals expired token). */
            mp_codex_http_outcome_t outcome = MPCodexHttpSkipOrRetry;
            BOOL fromHttp = NO;
            NSDictionary *live = mp_codex_http_rate_limits(auth, account,
                                                           httpBackoffUntil, &outcome);
            if (live) {
                fromHttp = YES;
            } else if (outcome == MPCodexHttpSkipOrRetry) {
                live = mp_codex_live_rate_limits();
            }
            if (live && account.length) {
                NSString *reported = MPStr(live[@"accountId"]);
                if (reported.length && ![account isEqual:reported]) live = nil;
                else if (!reported.length) {
                    NSMutableDictionary *bound = [live mutableCopy];
                    bound[@"accountId"] = account;
                    live = bound;
                }
            }
            mp_provider_quota_t fresh = {0};
            if (live && mp_parse_codex_result(live, &fresh)) {
                int64_t now = mp_now_sec();
                mp_codex_write_cache(live, now);
                *q = fresh;
                q->updated_at = now;
                q->stale = false;
                q->error_msg[0] = '\0';
                if (fromHttp) mp_set_cstr(q->source, sizeof q->source, "codex_http");
            } else {
                /* We asked and got no answer: whatever its age, this is not the current number. */
                BOOL useCache = haveCache && (!prev.available || cached.updated_at >= prev.updated_at);
                *q = useCache ? cached : prev;
                q->stale = q->available;
                const char *errText = outcome == MPCodexHttpRateLimited ? MP_ERR_RATE_LIMITED
                                    : (outcome == MPCodexHttpUnauth ? MP_ERR_CODEX_LOGIN
                                    : (outcome == MPCodexHttpTransportFail ? mp_transport_error()
                                    : (haveCache ? "刷新失败"
                                    : (mp_codex_binary() ? "Codex读取失败" : MP_ERR_CODEX_MISSING))));
                mp_set_cstr(q->error_msg, sizeof q->error_msg, errText);
            }
        }
    }
    q->loading = false;
}

/* Antigravity reports fractions remaining. Use stable bucket IDs rather than
 * localized descriptions or the order in which the CLI returns windows. */
static BOOL mp_agy_window(NSDictionary *bucket, NSString *window, float *used, int64_t *reset) {
    /* null and "" mean the CLI left the field out. */
    id name = bucket[@"window"];
    if (name && name != NSNull.null && ![name isEqual:@""] && ![name isEqual:window]) return NO;
    NSNumber *value = MPNum(bucket[@"remaining_fraction"]);
    if (!value || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    double fraction = value.doubleValue;
    if (!isfinite(fraction) || fraction < 0.0 || fraction > 1.0) return NO;
    id timeValue = bucket[@"reset_time"];
    if (!timeValue || timeValue == NSNull.null || [timeValue isEqual:@""]) {
        if (fraction != 1.0) return NO;
        *reset = 0;
    } else {
        *reset = mp_parse_iso8601(MPStr(timeValue).UTF8String);
        if (*reset <= 0) return NO;
    }
    *used = mp_clamp_pct((1.0 - fraction) * 100.0);
    return YES;
}

static BOOL mp_parse_agy_pool(NSDictionary *root, NSString *prefix, mp_provider_quota_t *out) {
    if (root[@"status"] && ![root[@"status"] isEqual:@"SUCCESS"]) return NO;
    NSDictionary *command = MPDict(root[@"command"]);
    if (command[@"name"] && ![command[@"name"] isEqual:@"usage"]) return NO;
    NSArray *groups = MPDict(command[@"data"])[@"groups"];
    if (![groups isKindOfClass:NSArray.class]) return NO;
    NSString *primaryID = [prefix stringByAppendingString:@"-5h"];
    NSString *secondaryID = [prefix stringByAppendingString:@"-weekly"];
    NSDictionary *primary = nil, *weekly = nil;
    for (id entry in groups) {
        NSArray *buckets = MPDict(entry)[@"buckets"];
        if (![buckets isKindOfClass:NSArray.class]) continue;
        for (id b in buckets) {
            NSDictionary *bucket = MPDict(b);
            if ([bucket[@"id"] isEqual:primaryID]) {
                if (primary) return NO;
                primary = bucket;
            } else if ([bucket[@"id"] isEqual:secondaryID]) {
                if (weekly) return NO;
                weekly = bucket;
            }
        }
    }
    mp_provider_quota_t q = {0};
    if (!mp_agy_window(primary, @"5h", &q.primary_used_pct, &q.primary_resets_at)) return NO;
    q.primary_window_mins = 300;
    if (weekly) {
        if (!mp_agy_window(weekly, @"weekly", &q.secondary_used_pct, &q.secondary_resets_at)) return NO;
        q.has_secondary = true;
        q.secondary_window_mins = 10080;
    }
    q.available = true;
    q.updated_at = mp_now_sec();
    mp_set_cstr(q.source, sizeof q.source, "agy");
    mp_set_cstr(q.plan_label, sizeof q.plan_label, [prefix isEqual:@"gemini"] ? "Gemini" : "Claude/GPT");
    *out = q;
    return YES;
}

static NSDictionary *mp_agy_usage(NSString *binary, unsigned timeoutSeconds) {
    NSString *bin __attribute__((objc_precise_lifetime)) = binary;
    if (!bin.length) return nil;
    char **envp = NULL;
    NSArray *envOwner __attribute__((objc_precise_lifetime)) = mp_build_gui_env(bin, nil, &envp);
    if (!envp) return nil;
    char *argv[] = {(char *)bin.fileSystemRepresentation, "usage", "--json", NULL};
    pid_t pid = 0;
    int fd = mp_quota_spawn(argv, envp, &pid);
    (void)envOwner;
    free(envp);
    return fd < 0 ? nil : mp_quota_read_json(fd, pid, timeoutSeconds);
}

static void mp_refresh_agy(NSString *binary, mp_provider_quota_t *gemini, mp_provider_quota_t *third) {
    NSDictionary *root = mp_agy_usage(binary, MP_AGY_TIMEOUT_SEC);
    mp_provider_quota_t *pools[] = {gemini, third};
    for (int i = 0; i < 2; i++) {
        mp_provider_quota_t *p = pools[i];
        if (!mp_parse_agy_pool(root, i ? @"3p" : @"gemini", p)) {
            p->stale = p->available;
            mp_set_cstr(p->error_msg, sizeof p->error_msg,
                        !binary ? MP_ERR_AGY_MISSING : (!root ? "agy读取失败" : "额度格式异常"));
        }
        p->loading = false;
    }
}

/* ------------------------------------------------------------------------ */
/* Non-secret summary cache                                                  */
/* ------------------------------------------------------------------------ */
static NSDictionary *mp_provider_to_dict(const mp_provider_quota_t *p) {
    return @{
        @"available": @(p->available),
        @"stale": @(p->stale),
        @"primary_used_pct": @(p->primary_used_pct),
        @"primary_window_mins": @(p->primary_window_mins),
        @"primary_resets_at": @(p->primary_resets_at),
        @"has_secondary": @(p->has_secondary),
        @"secondary_used_pct": @(p->secondary_used_pct),
        @"secondary_window_mins": @(p->secondary_window_mins),
        @"secondary_resets_at": @(p->secondary_resets_at),
        @"reset_credits": @(p->reset_credits),
        @"updated_at": @(p->updated_at),
        @"plan_label": [NSString stringWithUTF8String:p->plan_label] ?: @"",
        @"source": [NSString stringWithUTF8String:p->source] ?: @"",
        @"account_id": [NSString stringWithUTF8String:p->account_id] ?: @"",
    };
}

static void mp_age_provider(mp_provider_quota_t *p, int64_t now) {
    if (!p->available || p->stale) return;
    int64_t limit = !strcmp(p->source, "desktop") ? MP_CLAUDE_DESKTOP_FRESH_SEC : MP_QUOTA_AUTO_INTERVAL_SEC;
    p->stale = p->updated_at <= 0 || p->updated_at > now + 60 || now - p->updated_at >= limit;
}

static BOOL mp_provider_from_dict(NSDictionary *d, mp_provider_quota_t *p) {
    if (!d || ![MPNum(d[@"available"]) boolValue]) return NO;
    memset(p, 0, sizeof *p);
    p->available = true;
    p->primary_used_pct = mp_clamp_pct(MPNum(d[@"primary_used_pct"]).doubleValue);
    p->primary_window_mins = (int32_t)MPNum(d[@"primary_window_mins"]).intValue;
    p->primary_resets_at = MPNum(d[@"primary_resets_at"]).longLongValue;
    p->has_secondary = MPNum(d[@"has_secondary"]).boolValue;
    p->secondary_used_pct = mp_clamp_pct(MPNum(d[@"secondary_used_pct"]).doubleValue);
    p->secondary_window_mins = (int32_t)MPNum(d[@"secondary_window_mins"]).intValue;
    p->secondary_resets_at = MPNum(d[@"secondary_resets_at"]).longLongValue;
    p->reset_credits = (int32_t)MPNum(d[@"reset_credits"]).intValue;
    p->updated_at = MPNum(d[@"updated_at"]).longLongValue;
    NSString *plan = MPStr(d[@"plan_label"]);
    mp_set_cstr(p->plan_label, sizeof p->plan_label, plan.UTF8String);
    NSString *src = MPStr(d[@"source"]);
    mp_set_cstr(p->source, sizeof p->source, src.UTF8String);
    NSString *aid = MPStr(d[@"account_id"]);
    mp_set_cstr(p->account_id, sizeof p->account_id, aid.UTF8String);
    p->stale = MPNum(d[@"stale"]).boolValue;
    mp_age_provider(p, mp_now_sec());
    return YES;
}

static void mp_write_summary_cache(const mp_ai_quota_t *q) {
    NSDictionary *root = @{
        @"version": @2,
        @"updated_at": @(q->last_refresh_at),
        @"claude": mp_provider_to_dict(&q->claude),
        @"codex": mp_provider_to_dict(&q->codex),
        @"agy_gemini": mp_provider_to_dict(&q->agy_gemini),
        @"agy_3p": mp_provider_to_dict(&q->agy_3p),
    };
    NSData *d = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingSortedKeys error:NULL];
    if (d) mp_atomic_write_0600(mp_quota_cache_path(), d);
}

/* ------------------------------------------------------------------------ */
/* Cached candidate: read once off the main thread, then only merged         */
/* ------------------------------------------------------------------------ */
static BOOL mp_load_summary(NSString *path, mp_ai_quota_t *c) {
    NSDictionary *root = mp_read_json_file(path, NULL);
    if (!root) return NO;
    mp_provider_quota_t p;
    if (mp_provider_from_dict(MPDict(root[@"claude"]), &p)) c->claude = p;
    if (mp_provider_from_dict(MPDict(root[@"codex"]), &p)) c->codex = p;
    if (mp_provider_from_dict(MPDict(root[@"agy_gemini"]), &p)) c->agy_gemini = p;
    if (mp_provider_from_dict(MPDict(root[@"agy_3p"]), &p)) c->agy_3p = p;
    return YES;
}

/* Drops numbers of accounts that are no longer signed in, then takes a newer Desktop sample.
 * YES when the Claude organization changed since the summary was written. */
static BOOL mp_check_accounts(mp_ai_quota_t *c, NSString **codexAccount) {
    char plan[32] = { 0 }, org[64] = { 0 };
    mp_claude_read_profile(plan, sizeof plan, org, sizeof org);
    BOOL switched = org[0] && c->claude.account_id[0] && strcmp(org, c->claude.account_id) != 0;
    if (switched) memset(&c->claude, 0, sizeof c->claude);
    struct stat st;
    if (stat(mp_claude_desktop_usage_path().fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode) &&
        (!c->claude.available || (int64_t)st.st_mtimespec.tv_sec > c->claude.updated_at)) {
        mp_provider_quota_t cl;
        if (mp_claude_read_desktop_history(org, &c->claude, &cl) &&
            (!c->claude.available || cl.updated_at >= c->claude.updated_at)) {
            cl.stale = (mp_now_sec() - cl.updated_at) > MP_CLAUDE_DESKTOP_FRESH_SEC;
            cl.error_msg[0] = '\0';
            c->claude = cl;
        }
    }
    if (plan[0]) mp_set_cstr(c->claude.plan_label, sizeof c->claude.plan_label, plan);
    if (org[0]) mp_set_cstr(c->claude.account_id, sizeof c->claude.account_id, org);

    NSDictionary *auth = mp_read_codex_auth();
    NSString *account = mp_codex_identity(auth);
    if (mp_codex_uses_api_key(auth) || (c->codex.account_id[0] && !mp_codex_matches(&c->codex, account.UTF8String)))
        memset(&c->codex, 0, sizeof c->codex);
    *codexAccount = mp_codex_uses_api_key(auth) ? nil : (account ?: @"");
    return switched;
}

/* The shared Codex cache may be newer than our summary (aiusage etc.). nil account: API key, no plan quota. */
static void mp_take_shared_codex(mp_ai_quota_t *c, NSString *account) {
    if (!account) return;
    const char *want = account.length ? account.UTF8String : c->codex.account_id;
    mp_provider_quota_t cx;
    int64_t age = 0;
    if (mp_codex_read_cache(&cx, &age) && mp_codex_matches(&cx, want) &&
        (!c->codex.available || cx.updated_at > c->codex.updated_at)) {
        cx.stale = age > MP_QUOTA_AUTO_INTERVAL_SEC;
        cx.error_msg[0] = '\0';
        c->codex = cx;
    }
}

/* Put a cached provider under a live one. The live one wins when it is newer or belongs to another
 * account. A live failure keeps its message, over older numbers that are then stale. */
static BOOL mp_adopt_cached(mp_provider_quota_t *live, const mp_provider_quota_t *cached) {
    if (live->account_id[0] && cached->account_id[0] && strcmp(live->account_id, cached->account_id) != 0) return NO;
    if (!cached->available) {
        if (live->available || live->error_msg[0] || live->plan_label[0] || !cached->plan_label[0]) return NO;
        mp_set_cstr(live->plan_label, sizeof live->plan_label, cached->plan_label);
        mp_set_cstr(live->account_id, sizeof live->account_id, cached->account_id);
        return YES;
    }
    if (live->available && live->updated_at >= cached->updated_at) return NO;
    if (!strcmp(live->error_msg, MP_ERR_CODEX_API_KEY)) return NO; /* this account has no plan quota */
    mp_provider_quota_t next = *cached;
    next.loading = live->loading;
    if (live->error_msg[0]) {
        next.stale = true;
        mp_set_cstr(next.error_msg, sizeof next.error_msg, live->error_msg);
    }
    *live = next;
    return YES;
}

static BOOL mp_adopt_cached_quota(mp_ai_quota_t *live, const mp_ai_quota_t *cached) {
    BOOL any = mp_adopt_cached(&live->claude, &cached->claude);
    any |= mp_adopt_cached(&live->codex, &cached->codex);
    any |= mp_adopt_cached(&live->agy_gemini, &cached->agy_gemini);
    any |= mp_adopt_cached(&live->agy_3p, &cached->agy_3p);
    return any;
}

/* Is another try in 30 s worth three subprocesses? `required`: an unavailable pool counts as broken. */
static BOOL mp_retry_soon(const mp_provider_quota_t *p, BOOL required) {
    if (p->available ? !p->stale : !required) return NO;
    static const char *const waits[] = {
        MP_ERR_CLAUDE_LOGIN, MP_ERR_CLAUDE_CUSTOM, MP_ERR_TOKEN_EXPIRED, MP_ERR_KEYCHAIN_DENIED, MP_ERR_KEYCHAIN_SLOW,
        MP_ERR_RATE_LIMITED, MP_ERR_BAD_PROXY, MP_ERR_CODEX_API_KEY, MP_ERR_CODEX_LOGIN, MP_ERR_CODEX_MISSING,
        MP_ERR_AGY_MISSING,
    };
    for (size_t i = 0; i < sizeof waits / sizeof *waits; i++)
        if (!strcmp(p->error_msg, waits[i])) return NO;
    return YES;
}

typedef struct { int64_t sec; long nsec; off_t size; } mp_file_stamp_t;

/* ------------------------------------------------------------------------ */
/* MPQuotaMonitor                                                            */
/* ------------------------------------------------------------------------ */
@implementation MPQuotaMonitor {
    /* Main thread */
    mp_ai_quota_t _q;
    BOOL _inFlight, _agyOnly, _pendingFull, _pendingForced;
    int64_t _lastAgyStartAt;
    int64_t _lastStartAt;
    uint64_t _cacheSeen;             /* _cacheGen that _q contains */
    BOOL _probingDesktop;
    int64_t _lastProbeAt;
    mp_file_stamp_t _desktopStamp;   /* last Desktop usage file that was acted on */

    dispatch_queue_t _queue;         /* serial; owns the two fields below */
    mp_ai_quota_t _workerQ;
    uint64_t _cacheGen;

    dispatch_queue_t _ioQueue;       /* file reads that may hang on a sleeping or lost disk */
    mp_claude_state_t _claude;
    _Atomic int64_t _codexHttpBackoffUntil;
}

- (instancetype)init {
    if ((self = [super init])) {
        memset(&_q, 0, sizeof _q);
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _queue = dispatch_queue_create("com.giftedprofessor.macpulse.quota", attr);
        _ioQueue = dispatch_queue_create("com.giftedprofessor.macpulse.quota.io", attr);
    }
    return self;
}

- (const mp_ai_quota_t *)quota { return &_q; }

- (void)notify {
    if (_onUpdate) _onUpdate(&_q);
}

/* _queue only. The worker hook and the main thread get the same snapshots in the same order. */
- (void)publishOnQueue:(BOOL)refreshDone {
    const mp_ai_quota_t next = _workerQ;
    const uint64_t gen = _cacheGen;
    void (^background)(const mp_ai_quota_t *) = self.onBackgroundUpdate;
    if (background) background(&next);
    dispatch_async(dispatch_get_main_queue(), ^{
        mp_ai_quota_t shown = next;
        self->_cacheSeen = gen;
        if (!refreshDone) {
            if (self->_inFlight) { /* the cache arrived during a refresh, which is still running */
                shown.refreshing = true;
                shown.claude.loading = self->_q.claude.loading;
                shown.codex.loading = self->_q.codex.loading;
                shown.agy_gemini.loading = self->_q.agy_gemini.loading;
                shown.agy_3p.loading = self->_q.agy_3p.loading;
            }
            self->_q = shown;
            [self notify];
            return;
        }
        self->_q = shown;
        self->_inFlight = self->_agyOnly = NO;
        BOOL pending = self->_pendingFull;
        BOOL manual = self->_pendingForced;
        self->_pendingFull = self->_pendingForced = NO;
        [self notify];
        if (pending) [self refreshIfStale:manual];
    });
}

/* last_refresh_at stays 0: the launch refresh always runs once. */
- (BOOL)mergeCachedOnQueue:(const mp_ai_quota_t *)cached {
    if (!mp_adopt_cached_quota(&_workerQ, cached)) return NO;
    _cacheGen++;
    return YES;
}

/* The local summary first. ~/.claude can be on another disk, so what lives there comes second and
 * holds up nothing but itself. Returns whether the old summary location was used. */
- (void)readCaches:(void (^)(const mp_ai_quota_t *cached, BOOL migrated))found {
    @autoreleasepool {
        mp_ai_quota_t c;
        memset(&c, 0, sizeof c);
        NSString *codexAccount = nil;
        BOOL current = mp_load_summary(mp_quota_cache_path(), &c);
        if (mp_check_accounts(&c, &codexAccount)) atomic_store(&_claude.orgSince, mp_now_sec());
        found(&c, NO);

        BOOL migrated = NO;
        if (!current) {
            memset(&c, 0, sizeof c);
            migrated = mp_load_summary(mp_legacy_quota_cache_path(), &c);
            if (migrated && mp_check_accounts(&c, &codexAccount)) atomic_store(&_claude.orgSince, mp_now_sec());
        }
        mp_take_shared_codex(&c, codexAccount);
        found(&c, migrated);
    }
}

- (void)migrateOnQueue {
    /* A refresh may have written the new file already. It is newer than anything merged here. */
    if (access(mp_quota_cache_path().fileSystemRepresentation, F_OK) != 0) mp_write_summary_cache(&_workerQ);
}

- (void)loadCachedAsync {
    dispatch_async(_ioQueue, ^{
        [self readCaches:^(const mp_ai_quota_t *cached, BOOL migrated) {
            const mp_ai_quota_t candidate = *cached;
            dispatch_async(self->_queue, ^{
                @autoreleasepool {
                    if ([self mergeCachedOnQueue:&candidate]) [self publishOnQueue:NO];
                    if (migrated) [self migrateOnQueue];
                }
            });
        }];
    });
}

- (void)loadCachedSync {
    [self readCaches:^(const mp_ai_quota_t *cached, BOOL migrated) {
        dispatch_sync(self->_queue, ^{
            [self mergeCachedOnQueue:cached];
            if (migrated) [self migrateOnQueue];
        });
    }];
    dispatch_sync(_queue, ^{
        self->_q = self->_workerQ;
        self->_cacheSeen = self->_cacheGen;
    });
    [self notify];
}

/* Each provider owns separate state until the group publishes one snapshot. */
- (void)sampleClaude:(mp_provider_quota_t *)q {
    mp_refresh_claude(q, &_claude);
}

- (void)sampleCodex:(mp_provider_quota_t *)q force:(BOOL)force {
    int64_t backoff = atomic_load(&_codexHttpBackoffUntil);
    mp_refresh_codex(q, force, &backoff, mp_read_codex_auth());
    atomic_store(&_codexHttpBackoffUntil, backoff);
}

- (void)sampleGemini:(mp_provider_quota_t *)gemini thirdParty:(mp_provider_quota_t *)third {
    NSString *binary = mp_find_cli(@"agy", mp_cli_dirs(NSHomeDirectory(), NSProcessInfo.processInfo.environment, nil));
    mp_refresh_agy(binary, gemini, third);
}

/* Wall-clock throttle. A clock set back must not stop refreshes until it catches up. */
static BOOL mp_too_soon(int64_t last, int64_t now, int64_t gap) {
    return last > 0 && now >= last && now - last < gap;
}

- (void)systemDidWake {
    mp_keychain_reset(&_claude);
    _lastAgyStartAt = 0;
}

- (void)refreshCodexAfterSwitch {
    atomic_store(&_codexHttpBackoffUntil, 0);
    _lastStartAt = 0;
    if (_inFlight) {
        _pendingFull = YES;
        _pendingForced = YES;
        return;
    }
    _inFlight = YES;
    _agyOnly = YES; /* coalesce any incoming full refresh behind this fast Codex-only refresh */
    _q.refreshing = true;
    _q.codex.loading = true;
    [self notify];

    const mp_ai_quota_t snapshot = _q;
    const uint64_t cacheSeen = _cacheSeen;
    __block mp_provider_quota_t codex = snapshot.codex;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { [self sampleCodex:&codex force:YES]; }
        dispatch_async(self->_queue, ^{
            mp_ai_quota_t next = snapshot;
            next.codex = codex;
            next.refreshing = false;
            if (self->_cacheGen != cacheSeen) mp_adopt_cached_quota(&next, &self->_workerQ);
            next.codex.loading = false;
            int64_t now = mp_now_sec();
            mp_age_provider(&next.claude, now);
            mp_age_provider(&next.agy_gemini, now);
            mp_age_provider(&next.agy_3p, now);
            self->_workerQ = next;
            @autoreleasepool { mp_write_summary_cache(&next); }
            [self publishOnQueue:YES];
            malloc_zone_pressure_relief(NULL, 0);
        });
    });
}

- (void)refreshAGYIfStale {
    if (_inFlight || mp_too_soon(_lastAgyStartAt, mp_now_sec(), MP_QUOTA_AUTO_INTERVAL_SEC)) return;
    [self beginRefresh:NO agyOnly:YES];
}

- (void)refreshIfStale:(BOOL)force {
    if (_inFlight) {
        if (_agyOnly) {
            _pendingFull = YES;
            _pendingForced |= force;
        }
        return;
    }
    int64_t now = mp_now_sec();
    BOOL soon = mp_retry_soon(&_q.claude, YES) || mp_retry_soon(&_q.codex, YES) ||
                mp_retry_soon(&_q.agy_gemini, NO) || mp_retry_soon(&_q.agy_3p, NO);
    int64_t gap = force ? MP_QUOTA_MANUAL_THROTTLE_SEC : (soon ? MP_QUOTA_STALE_RETRY_SEC : MP_QUOTA_AUTO_INTERVAL_SEC);
    if (mp_too_soon(_lastStartAt, now, gap)) {
        if (!force && !mp_too_soon(_lastStartAt, now, MP_QUOTA_MANUAL_THROTTLE_SEC)) [self probeDesktopUsage];
        return;
    }
    [self beginRefresh:force agyOnly:NO];
}

/* Claude Desktop rewrites its usage file every 5-15 min. Look at it away from the main thread. */
- (void)probeDesktopUsage {
    int64_t now = mp_now_sec();
    if (_probingDesktop || mp_too_soon(_lastProbeAt, now, MP_QUOTA_MANUAL_THROTTLE_SEC)) return;
    _probingDesktop = YES;
    _lastProbeAt = now;
    dispatch_async(_ioQueue, ^{
        struct stat st;
        BOOL found = NO;
        @autoreleasepool {
            found = stat(mp_claude_desktop_usage_path().fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode);
        }
        mp_file_stamp_t stamp = { 0 };
        if (found) stamp = (mp_file_stamp_t){ st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_size };
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_probingDesktop = NO;
            if (found) [self desktopUsageAt:stamp];
        });
    });
}

/* Each version of the file starts at most one refresh, whether or not that refresh could use it. */
- (void)desktopUsageAt:(mp_file_stamp_t)stamp {
    if (_inFlight || (stamp.sec == _desktopStamp.sec && stamp.nsec == _desktopStamp.nsec && stamp.size == _desktopStamp.size))
        return;
    _desktopStamp = stamp;
    if (stamp.sec > _q.claude.updated_at + 10) [self beginRefresh:NO agyOnly:NO];
}

- (void)beginRefresh:(BOOL)force agyOnly:(BOOL)only {
    _inFlight = YES;
    _agyOnly = only;
    _lastAgyStartAt = mp_now_sec();
    if (!only) {
        _lastStartAt = _lastAgyStartAt;
        if (force) mp_keychain_reset(&_claude);
    } else {
        mp_age_provider(&_q.claude, _lastAgyStartAt);
        mp_age_provider(&_q.codex, _lastAgyStartAt);
    }
    _q.refreshing = true;
    _q.claude.loading = _q.codex.loading = !only;
    _q.agy_gemini.loading = _q.agy_3p.loading = true;
    [self notify];

    const mp_ai_quota_t snapshot = _q;
    const uint64_t cacheSeen = _cacheSeen;
    __block mp_provider_quota_t claude = snapshot.claude;
    __block mp_provider_quota_t codex = snapshot.codex;
    __block mp_provider_quota_t gemini = snapshot.agy_gemini;
    __block mp_provider_quota_t third = snapshot.agy_3p;
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    if (!only) {
        dispatch_group_async(group, workers, ^{
            @autoreleasepool { [self sampleClaude:&claude]; }
        });
        dispatch_group_async(group, workers, ^{
            @autoreleasepool { [self sampleCodex:&codex force:force]; }
        });
    }
    dispatch_group_async(group, workers, ^{
        @autoreleasepool { [self sampleGemini:&gemini thirdParty:&third]; }
    });
    dispatch_group_notify(group, _queue, ^{
        mp_ai_quota_t next = snapshot;
        next.claude = claude;
        next.codex = codex;
        next.agy_gemini = gemini;
        next.agy_3p = third;
        next.refreshing = false;
        /* Cached numbers merged after this refresh took its snapshot would be lost with it. */
        if (self->_cacheGen != cacheSeen) mp_adopt_cached_quota(&next, &self->_workerQ);
        next.claude.loading = next.codex.loading = next.agy_gemini.loading = next.agy_3p.loading = false;
        int64_t now = mp_now_sec();
        if (!only) next.last_refresh_at = now;
        else {
            mp_age_provider(&next.claude, now);
            mp_age_provider(&next.codex, now);
        }
        self->_workerQ = next;
        @autoreleasepool { mp_write_summary_cache(&next); }
        [self publishOnQueue:YES];
        malloc_zone_pressure_relief(NULL, 0);
    });
}

@end
