/*
 * MacPulse — GPT / Codex OAuth account switcher implementation.
 * Pure Objective-C + C11 (zero Swift / SwiftUI / Combine / Metal).
 */
#define __STDC_WANT_LIB_EXT1__ 1
#import "MPCodexAccountManager.h"
#import "MPChildReaper.h"
#import <CFNetwork/CFNetwork.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <os/lock.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define MP_CODEX_MGR_AUTO_THROTTLE_SEC   60
#define MP_CODEX_MGR_MANUAL_THROTTLE_SEC 3
#define MP_CODEX_MGR_CLI_TIMEOUT_SEC     25
#define MP_CODEX_MGR_ADD_TIMEOUT_SEC     300
#define MP_CODEX_MGR_HTTP_TIMEOUT_SEC    10.0

static inline int64_t mp_cm_now(void) { return (int64_t)time(NULL); }

static inline NSDictionary *MPCDict(id o) { return [o isKindOfClass:[NSDictionary class]] ? o : nil; }
static inline NSArray *MPCArr(id o) { return [o isKindOfClass:[NSArray class]] ? o : nil; }
static inline NSNumber *MPCNum(id o) { return [o isKindOfClass:[NSNumber class]] ? o : nil; }
static inline NSString *MPCStr(id o) { return [o isKindOfClass:[NSString class]] ? o : nil; }

static void mp_cm_zero(void *ptr, size_t len) {
    if (ptr && len) (void)memset_s(ptr, len, 0, len);
}

static void mp_cm_set_cstr(char *dst, size_t len, const char *src) {
    strlcpy(dst, src ? src : "", len);
}

static float mp_cm_clamp_pct(double v) {
    if (!(v >= 0.0)) return 0.0f;
    if (v > 100.0) return 100.0f;
    return (float)v;
}

static int64_t mp_cm_ms_left(struct timespec deadline) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)(deadline.tv_sec - now.tv_sec) * 1000 + (deadline.tv_nsec - now.tv_nsec) / 1000000;
}

/* Pure C ISO-8601 timestamp parser (matches MPQuotaMonitor.m). */
static int64_t mp_cm_parse_iso8601(const char *s) {
    if (!s || !s[0]) return 0;
    int Y, M, D, h, m, sec, n = 0;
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

static int64_t mp_cm_epoch_from(id v) {
    NSNumber *n = MPCNum(v);
    if (n) {
        double d = n.doubleValue;
        if (d > 1e12) d /= 1000.0;
        return d > 0 ? (int64_t)d : 0;
    }
    NSString *s = [MPCStr(v) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length) return 0;
    if ([s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location == NSNotFound) {
        return s.length <= 16 ? mp_cm_epoch_from(@(s.longLongValue)) : 0;
    }
    return mp_cm_parse_iso8601(s.UTF8String);
}

static void mp_cm_plan_label(NSString *plan, char *out, size_t len) {
    NSString *p = plan.lowercaseString ?: @"";
    const char *l = NULL;
    if ([p isEqualToString:@"prolite"] || [p isEqualToString:@"pro_lite"]) l = "Pro Lite";
    else if ([p isEqualToString:@"pro"]) l = "Pro";
    else if ([p isEqualToString:@"plus"]) l = "Plus";
    else if ([p isEqualToString:@"team"]) l = "Team";
    else if ([p isEqualToString:@"enterprise"]) l = "Enterprise";
    else if ([p isEqualToString:@"business"]) l = "Business";
    else if ([p isEqualToString:@"free"]) l = "Free";
    if (l) mp_cm_set_cstr(out, len, l);
    else if (p.length) mp_cm_set_cstr(out, len, p.capitalizedString.UTF8String);
    else out[0] = '\0';
}

/* Strict email validation: prevents CLI flag injection or path tricks. */
static BOOL mp_cm_valid_email(NSString *email) {
    if (!email.length) return NO;
    NSUInteger bytes = [email lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (bytes < 3 || bytes >= 96) return NO;
    if ([email hasPrefix:@"-"]) return NO;
    if ([email rangeOfString:@"@"].location == NSNotFound) return NO;
    if ([email rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) return NO;
    if ([email rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return NO;
    if ([email rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:'\"`$;|&<>"]].location != NSNotFound) return NO;
    return YES;
}

static NSDictionary *mp_cm_decode_jwt(NSString *jwt) {
    if (!jwt.length) return nil;
    NSArray<NSString *> *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count < 2 || !parts[1].length) return nil;
    NSMutableString *b64 = [parts[1] mutableCopy];
    [b64 replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, b64.length)];
    [b64 replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, b64.length)];
    while (b64.length % 4 != 0) [b64 appendString:@"="];
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (!raw.length) return nil;
    return MPCDict([NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL]);
}

static void mp_cm_extract_auth_meta(NSDictionary *auth, NSString *__strong *emailOut,
                                    NSString *__strong *acctIdOut, NSString *__strong *planOut) {
    if (emailOut) *emailOut = nil;
    if (acctIdOut) *acctIdOut = nil;
    if (planOut) *planOut = nil;
    if (!auth) return;
    NSDictionary *tokens = MPCDict(auth[@"tokens"]);
    if (!tokens) return;
    NSString *acctId = MPCStr(tokens[@"account_id"]);
    NSDictionary *idClaims = mp_cm_decode_jwt(MPCStr(tokens[@"id_token"]));
    NSDictionary *atClaims = mp_cm_decode_jwt(MPCStr(tokens[@"access_token"]));
    NSDictionary *idAuth = MPCDict(idClaims[@"https://api.openai.com/auth"]);
    NSDictionary *atAuth = MPCDict(atClaims[@"https://api.openai.com/auth"]);
    if (!acctId.length) acctId = MPCStr(idAuth[@"chatgpt_account_id"]) ?: MPCStr(atAuth[@"chatgpt_account_id"]);
    NSString *email = MPCStr(idClaims[@"email"])
        ?: MPCStr(MPCDict(atClaims[@"https://api.openai.com/profile"])[@"email"])
        ?: MPCStr(atClaims[@"email"]);
    NSString *plan = MPCStr(idAuth[@"chatgpt_plan_type"]) ?: MPCStr(atAuth[@"chatgpt_plan_type"]);
    if (emailOut && email.length) *emailOut = email;
    if (acctIdOut && acctId.length) *acctIdOut = acctId;
    if (planOut && plan.length) *planOut = plan;
}

static NSArray<NSString *> *mp_cm_cli_dirs(NSString *home, NSDictionary *env, NSString *binary) {
    NSMutableOrderedSet<NSString *> *dirs = [NSMutableOrderedSet orderedSet];
    if (binary.length) {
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
        BOOL isDir = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:dir isDirectory:&isDir] && isDir)
            [dirs addObject:dir];
    }
    for (NSString *suffix in @[@".bun/bin", @".volta/bin", @"Library/pnpm/bin", @"Library/pnpm", @".local/share/pnpm"]) {
        [dirs addObject:[home stringByAppendingPathComponent:suffix]];
    }
    [dirs addObjectsFromArray:@[@"/opt/homebrew/bin", @"/usr/local/bin", @"/usr/bin", @"/bin", @"/usr/sbin", @"/sbin"]];
    return dirs.array;
}

static NSString *mp_cm_find_cli(NSString *name, NSArray<NSString *> *dirs) {
    for (NSString *dir in dirs) {
        NSString *file = [dir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat(file.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode) &&
            access(file.fileSystemRepresentation, X_OK) == 0) {
            return file;
        }
    }
    return nil;
}

static NSArray<NSString *> *mp_cm_build_env(NSString *home, NSString *binary,
                                            NSArray<NSString *> *overrides, char ***envpOut) {
    NSDictionary *environment = NSProcessInfo.processInfo.environment;
    NSArray<NSString *> *dirs = mp_cm_cli_dirs(home, environment, binary);
    NSMutableSet<NSString *> *overrideKeys = [NSMutableSet setWithObjects:@"PATH", @"HOME", @"PYTHONDONTWRITEBYTECODE", nil];
    NSMutableArray<NSString *> *envStrs = [NSMutableArray arrayWithObjects:
        [@"PATH=" stringByAppendingString:[dirs componentsJoinedByString:@":"]],
        [@"HOME=" stringByAppendingString:home],
        @"PYTHONDONTWRITEBYTECODE=1", nil];
    for (NSString *kv in overrides) {
        NSRange eq = [kv rangeOfString:@"="];
        if (eq.location != NSNotFound) [overrideKeys addObject:[kv substringToIndex:eq.location]];
        [envStrs addObject:kv];
    }
    for (NSString *key in environment) {
        if (![overrideKeys containsObject:key]) {
            [envStrs addObject:[NSString stringWithFormat:@"%@=%@", key, environment[key]]];
        }
    }
    size_t envc = envStrs.count;
    char **envp = calloc(envc + 1, sizeof(char *));
    if (!envp) { *envpOut = NULL; return nil; }
    for (size_t i = 0; i < envc; i++) envp[i] = (char *)envStrs[i].UTF8String;
    *envpOut = envp;
    return envStrs;
}

/* Symlink-refusing directory open (uid-owned, not group/world-writable;
 * tightenPrivate=YES additionally enforces 0700 on the final directory). */
static int mp_cm_open_private_dir(NSString *home, NSArray<NSString *> *parts, BOOL create, BOOL tightenPrivate) {
    int fd = open(home.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    for (NSUInteger i = 0; fd >= 0 && i < parts.count; i++) {
        const char *name = parts[i].fileSystemRepresentation;
        BOOL last = (i + 1 == parts.count);
        if (create && mkdirat(fd, name, (last && tightenPrivate) ? 0700 : 0755) != 0 && errno != EEXIST) {
            close(fd);
            return -1;
        }
        int next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(fd);
        fd = next;
        if (fd < 0) return -1;
        struct stat st;
        if (fstat(fd, &st) != 0 || st.st_uid != getuid()) {
            close(fd);
            return -1;
        }
        if (last && tightenPrivate) {
            if (create && (st.st_mode & 077) && fchmod(fd, 0700) != 0) {
                close(fd);
                return -1;
            }
            if (!create && (st.st_mode & 022)) {
                close(fd);
                return -1;
            }
        } else if (st.st_mode & 022) {
            close(fd);
            return -1;
        }
    }
    return fd;
}

/* Reads a regular uid-owned file into a mutable buffer (caller wipes secrets). */
static NSMutableData *mp_cm_read_file_owned(NSString *path, size_t maxBytes, BOOL allowSymlink) {
    int flags = O_RDONLY | O_CLOEXEC | (allowSymlink ? 0 : O_NOFOLLOW);
    int fd = open(path.fileSystemRepresentation, flags);
    if (fd < 0) return nil;
    struct stat st;
    NSMutableData *buf = nil;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == getuid() &&
        st.st_size > 0 && (size_t)st.st_size <= maxBytes) {
        buf = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
        uint8_t *p = buf.mutableBytes;
        size_t done = 0;
        while (done < buf.length) {
            ssize_t n = read(fd, p + done, buf.length - done);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            done += (size_t)n;
        }
        if (done != buf.length) {
            mp_cm_zero(buf.mutableBytes, buf.length);
            buf = nil;
        }
    }
    close(fd);
    return buf;
}

/* Atomic 0600 replacement inside an opened directory fd, refusing symlinks at target. */
static BOOL mp_cm_atomic_replace_0600(int dirFd, NSString *name, NSData *data) {
    if (dirFd < 0 || !name.length || !data.length) return NO;
    /* Refuse if target already exists as a symlink. */
    struct stat dstSt;
    if (fstatat(dirFd, name.fileSystemRepresentation, &dstSt, AT_SYMLINK_NOFOLLOW) == 0) {
        if (S_ISLNK(dstSt.st_mode) || !S_ISREG(dstSt.st_mode) || dstSt.st_uid != getuid()) return NO;
    } else if (errno != ENOENT) {
        return NO;
    }
    NSString *tmpName = [NSString stringWithFormat:@".%@.mp.%@", name, NSUUID.UUID.UUIDString];
    int fd = openat(dirFd, tmpName.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    BOOL ok = (fchmod(fd, 0600) == 0);
    const uint8_t *p = data.bytes;
    size_t left = data.length;
    while (ok && left > 0) {
        ssize_t w = write(fd, p, left);
        if (w < 0) { if (errno == EINTR) continue; ok = NO; break; }
        if (w == 0) { ok = NO; break; }
        p += w;
        left -= (size_t)w;
    }
    ok = ok && (fsync(fd) == 0);
    if (close(fd) != 0) ok = NO;
    if (ok && renameat(dirFd, tmpName.fileSystemRepresentation, dirFd, name.fileSystemRepresentation) == 0) {
        fsync(dirFd);
        return YES;
    }
    unlinkat(dirFd, tmpName.fileSystemRepresentation, 0);
    return NO;
}

static NSDictionary *mp_cm_read_json_owned(NSString *path, size_t maxBytes, BOOL allowSymlink) {
    NSMutableData *raw = mp_cm_read_file_owned(path, maxBytes, allowSymlink);
    if (!raw.length) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL];
    mp_cm_zero(raw.mutableBytes, raw.length);
    return MPCDict(parsed);
}

static NSArray *mp_cm_read_json_array_owned(NSString *path, size_t maxBytes, BOOL allowSymlink) {
    NSMutableData *raw = mp_cm_read_file_owned(path, maxBytes, allowSymlink);
    if (!raw.length) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL];
    mp_cm_zero(raw.mutableBytes, raw.length);
    return MPCArr(parsed);
}

static NSDictionary *mp_cm_read_json_nofollow(NSString *path, size_t maxBytes) {
    return mp_cm_read_json_owned(path, maxBytes, NO);
}

static int mp_cm_spawn(char *const argv[], char *const envp[], pid_t *childOut) {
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
    posix_spawn_file_actions_adddup2(&fa, outPipe[1], STDERR_FILENO);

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

    int rc = posix_spawn(childOut, argv[0], &fa, &attr, argv, envp);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    close(outPipe[1]);
    if (rc != 0) { close(outPipe[0]); return -1; }
    return outPipe[0];
}

typedef struct {
    BOOL ok;
    BOOL timedOut;
    int exitCode;
    NSData *output;
} mp_cm_cmd_result_t;

static mp_cm_cmd_result_t mp_cm_run_cmd(NSString *home, NSString *binary, NSArray<NSString *> *args,
                                        NSArray<NSString *> *envOverrides, unsigned timeoutSec,
                                        void (^_Nullable onSpawn)(pid_t pid)) {
    mp_cm_cmd_result_t res = { NO, NO, -1, nil };
    if (!binary.length) return res;
    char **envp = NULL;
    NSArray<NSString *> *envOwner __attribute__((objc_precise_lifetime)) = mp_cm_build_env(home, binary, envOverrides, &envp);
    if (!envp) return res;

    NSUInteger argc = 1 + args.count;
    char **argv = calloc(argc + 1, sizeof(char *));
    if (!argv) { free(envp); return res; }
    argv[0] = (char *)binary.fileSystemRepresentation;
    for (NSUInteger i = 0; i < args.count; i++) argv[i + 1] = (char *)args[i].UTF8String;

    pid_t pid = 0;
    int fd = mp_cm_spawn(argv, envp, &pid);
    (void)envOwner;
    free(argv);
    free(envp);
    if (fd < 0) return res;
    if (onSpawn) onSpawn(pid);

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int exitStatus = -1;
    mp_reap_child_async(pid, timeoutSec * 1000, ^(int status) {
        exitStatus = status;
        dispatch_semaphore_signal(done);
    });

    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += timeoutSec;

    NSMutableData *buf = [NSMutableData dataWithCapacity:8192];
    const size_t maxCap = 512 * 1024;
    BOOL eof = NO;
    for (;;) {
        int64_t left = mp_cm_ms_left(deadline);
        if (left <= 0) { res.timedOut = YES; break; }
        struct pollfd pfd = { fd, POLLIN, 0 };
        int pr = poll(&pfd, 1, (int)MIN(left, 500));
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) continue;
        uint8_t chunk[8192];
        ssize_t n = read(fd, chunk, sizeof chunk);
        if (n < 0) { if (errno == EINTR || errno == EAGAIN) continue; break; }
        if (n == 0) { eof = YES; break; }
        if (buf.length < maxCap) {
            size_t take = MIN((size_t)n, maxCap - buf.length);
            [buf appendBytes:chunk length:take];
        }
    }
    close(fd);

    int64_t waitMs = res.timedOut ? 1500 : MAX(1500LL, mp_cm_ms_left(deadline));
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, waitMs * NSEC_PER_MSEC)) == 0) {
        if (exitStatus >= 0 && WIFEXITED(exitStatus)) {
            res.exitCode = WEXITSTATUS(exitStatus);
            res.ok = (res.exitCode == 0 && eof);
        }
    } else {
        res.timedOut = YES;
    }
    res.output = buf;
    return res;
}

static void mp_cm_short_error(NSString *raw, char *out, size_t len) {
    NSString *low = raw.lowercaseString ?: @"";
    if ([low containsString:@"401"] || [low containsString:@"403"] || [low containsString:@"unauthorized"] || [low containsString:@"expired"]) {
        mp_cm_set_cstr(out, len, "需重新登录");
    } else if ([low containsString:@"429"] || [low containsString:@"rate limit"]) {
        mp_cm_set_cstr(out, len, "请求受限");
    } else if ([low containsString:@"timeout"] || [low containsString:@"timed out"]) {
        mp_cm_set_cstr(out, len, "读取超时");
    } else if (low.length) {
        mp_cm_set_cstr(out, len, "额度读取失败");
    } else {
        out[0] = '\0';
    }
}

static int32_t mp_cm_window_mins_from_name(NSString *name) {
    NSString *low = name.lowercaseString ?: @"";
    if ([low containsString:@"7 day"] || [low containsString:@"week"] || [low isEqualToString:@"7d"]) return 10080;
    if ([low containsString:@"5 hour"] || [low isEqualToString:@"5h"]) return 300;
    return 0;
}

static void mp_cm_parse_magpie_windows(NSArray *windows, mp_codex_account_t *acct) {
    NSDictionary *win7 = nil, *win5 = nil, *first = nil;
    for (id item in windows) {
        NSDictionary *w = MPCDict(item);
        if (!w || !MPCNum(w[@"used"])) continue;
        if (!first) first = w;
        int32_t mins = mp_cm_window_mins_from_name(MPCStr(w[@"name"]));
        if (mins == 10080 && !win7) win7 = w;
        else if (mins == 300 && !win5) win5 = w;
    }
    NSDictionary *prim = win7 ?: (win5 ?: first);
    if (!prim) return;
    acct->has_quota = true;
    acct->used_pct = mp_cm_clamp_pct(MPCNum(prim[@"used"]).doubleValue);
    int32_t pm = mp_cm_window_mins_from_name(MPCStr(prim[@"name"]));
    acct->window_mins = pm > 0 ? pm : 10080;
    acct->resets_at = mp_cm_epoch_from(prim[@"resetsAt"]);
    if (prim == win7 && win5) {
        acct->has_secondary = true;
        acct->secondary_used_pct = mp_cm_clamp_pct(MPCNum(win5[@"used"]).doubleValue);
        acct->secondary_window_mins = 300;
        acct->secondary_resets_at = mp_cm_epoch_from(win5[@"resetsAt"]);
    }
}

/* Extracts the first JSON array [...] from stdout, ignoring any leading log lines. */
static NSArray *mp_cm_extract_json_array(NSData *data) {
    if (!data.length) return nil;
    const uint8_t *bytes = data.bytes;
    NSUInteger len = data.length;
    for (NSUInteger i = 0; i < len; i++) {
        if (bytes[i] == '[') {
            NSData *slice = [NSData dataWithBytesNoCopy:(void *)(bytes + i) length:len - i freeWhenDone:NO];
            NSArray *arr = MPCArr([NSJSONSerialization JSONObjectWithData:slice options:0 error:NULL]);
            if (arr) return arr;
        }
    }
    return nil;
}

/* Native wham/usage query for one account (ephemeral, zero cookies/cache). */
static BOOL mp_cm_native_fetch_wham(NSDictionary *auth, mp_codex_account_t *acct) {
    NSDictionary *tokens = MPCDict(auth[@"tokens"]);
    NSString *accessToken = MPCStr(tokens[@"access_token"]);
    NSString *acctId = MPCStr(tokens[@"account_id"]);
    if (!acctId.length && acct->account_id[0]) acctId = [NSString stringWithUTF8String:acct->account_id];
    if (!accessToken.length || !acctId.length) {
        mp_cm_set_cstr(acct->error_msg, sizeof acct->error_msg, "缺少凭据");
        return NO;
    }

    NSDictionary *atClaims = mp_cm_decode_jwt(accessToken);
    int64_t exp = mp_cm_epoch_from(atClaims[@"exp"]);
    if (exp > 0 && mp_cm_now() >= exp - 5) {
        mp_cm_set_cstr(acct->error_msg, sizeof acct->error_msg, "Token过期");
        return NO;
    }

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = MP_CODEX_MGR_HTTP_TIMEOUT_SEC;
    cfg.timeoutIntervalForResource = MP_CODEX_MGR_HTTP_TIMEOUT_SEC + 4.0;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.URLCache = nil;
    cfg.HTTPCookieStorage = nil;
    cfg.HTTPShouldSetCookies = NO;
    cfg.URLCredentialStorage = nil;
    NSDictionary *sysProxy = CFBridgingRelease(CFNetworkCopySystemProxySettings());
    if (sysProxy.count) cfg.connectionProxyDictionary = sysProxy;

    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
                                [NSURL URLWithString:@"https://chatgpt.com/backend-api/wham/usage"]];
    req.HTTPMethod = @"GET";
    req.timeoutInterval = MP_CODEX_MGR_HTTP_TIMEOUT_SEC;
    [req setValue:[@"Bearer " stringByAppendingString:accessToken] forHTTPHeaderField:@"Authorization"];
    accessToken = nil;
    [req setValue:acctId forHTTPHeaderField:@"ChatGPT-Account-Id"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"codex-cli/1.0" forHTTPHeaderField:@"User-Agent"];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSInteger status = 0;
    __block NSData *respData = nil;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (!e && [r isKindOfClass:NSHTTPURLResponse.class]) {
            status = ((NSHTTPURLResponse *)r).statusCode;
            respData = d;
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((MP_CODEX_MGR_HTTP_TIMEOUT_SEC + 3.0) * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    req = nil;

    if (status == 401 || status == 403) {
        mp_cm_set_cstr(acct->error_msg, sizeof acct->error_msg, "需重新登录");
        return NO;
    }
    if (status == 429) {
        mp_cm_set_cstr(acct->error_msg, sizeof acct->error_msg, "请求受限");
        return NO;
    }
    if (status != 200 || !respData.length) {
        mp_cm_set_cstr(acct->error_msg, sizeof acct->error_msg, status == 0 ? "网络不可用" : "额度读取失败");
        return NO;
    }

    NSDictionary *wham = MPCDict([NSJSONSerialization JSONObjectWithData:respData options:0 error:NULL]);
    NSDictionary *rl = MPCDict(wham[@"rate_limit"]);
    NSDictionary *pw = MPCDict(rl[@"primary_window"]);
    NSNumber *pct = MPCNum(pw[@"used_percent"]);
    if (!pct) {
        mp_cm_set_cstr(acct->error_msg, sizeof acct->error_msg, "格式异常");
        return NO;
    }
    acct->has_quota = true;
    acct->used_pct = mp_cm_clamp_pct(pct.doubleValue);
    NSNumber *secs = MPCNum(pw[@"limit_window_seconds"]);
    acct->window_mins = secs ? (int32_t)llround(secs.doubleValue / 60.0) : 10080;
    int64_t resets = mp_cm_epoch_from(pw[@"reset_at"]);
    double after = MPCNum(pw[@"reset_after_seconds"]).doubleValue;
    if (resets <= 0 && after > 0 && after < 366.0 * 86400.0) resets = mp_cm_now() + (int64_t)after;
    acct->resets_at = resets;

    NSDictionary *sw = MPCDict(rl[@"secondary_window"]);
    NSNumber *spct = MPCNum(sw[@"used_percent"]);
    if (spct) {
        acct->has_secondary = true;
        acct->secondary_used_pct = mp_cm_clamp_pct(spct.doubleValue);
        NSNumber *ssecs = MPCNum(sw[@"limit_window_seconds"]);
        acct->secondary_window_mins = ssecs ? (int32_t)llround(ssecs.doubleValue / 60.0) : 300;
        int64_t sresets = mp_cm_epoch_from(sw[@"reset_at"]);
        double safter = MPCNum(sw[@"reset_after_seconds"]).doubleValue;
        if (sresets <= 0 && safter > 0 && safter < 366.0 * 86400.0) sresets = mp_cm_now() + (int64_t)safter;
        acct->secondary_resets_at = sresets;
    }
    NSString *plan = MPCStr(wham[@"plan_type"]);
    if (plan.length) mp_cm_plan_label(plan, acct->plan_label, sizeof acct->plan_label);
    acct->error_msg[0] = '\0';
    return YES;
}

@implementation MPCodexAccountManager {
    /* Main-thread snapshot */
    mp_codex_accounts_t _state;
    BOOL _refreshInFlight;
    BOOL _switchInFlight;
    BOOL _addInFlight;
    int64_t _lastRefreshAt;

    dispatch_queue_t _queue;     /* serial for list / switch / vault I/O */
    dispatch_queue_t _addQueue;  /* dedicated queue for long-lived OAuth browser login */

    os_unfair_lock _addLock;
    pid_t _addChildPid;
    BOOL _addCancelled;
}

- (instancetype)init {
    if ((self = [super init])) {
        memset(&_state, 0, sizeof _state);
        _addLock = OS_UNFAIR_LOCK_INIT;
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _queue = dispatch_queue_create("com.giftedprofessor.macpulse.codex.accounts", attr);
        _addQueue = dispatch_queue_create("com.giftedprofessor.macpulse.codex.oauth", attr);
    }
    return self;
}

- (const mp_codex_accounts_t *)state { return &_state; }

- (NSString *)resolvedHome {
    NSString *ov = self.overrideHome;
    return ov.length ? ov : NSHomeDirectory();
}

- (NSString *)codexDirForHome:(NSString *)home {
    if (!self.overrideHome.length) {
        const char *envHome = getenv("CODEX_HOME");
        if (envHome && envHome[0]) {
            NSString *s = [[NSString stringWithUTF8String:envHome]
                           stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (s.length) return [s stringByExpandingTildeInPath];
        }
    }
    return [home stringByAppendingPathComponent:@".codex"];
}

- (nullable NSString *)resolveMagpieBinaryForHome:(NSString *)home {
    if (self.forceNativeBackend) return nil;
    NSString *ov = self.overrideMagpieBinary;
    if (ov.length) {
        struct stat st;
        if (stat(ov.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode) &&
            access(ov.fileSystemRepresentation, X_OK) == 0) {
            return ov;
        }
        return nil;
    }
    NSMutableArray<NSString *> *dirs = [mp_cm_cli_dirs(home, NSProcessInfo.processInfo.environment, nil) mutableCopy];
    [dirs addObject:@"/Applications/magpie.app/Contents/MacOS"];
    return mp_cm_find_cli(@"magpie", dirs);
}

- (nullable NSString *)resolveCodexBinaryForHome:(NSString *)home {
    NSString *ov = self.overrideCodexBinary;
    if (ov.length) {
        struct stat st;
        if (stat(ov.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode) &&
            access(ov.fileSystemRepresentation, X_OK) == 0) {
            return ov;
        }
        return nil;
    }
    return mp_cm_find_cli(@"codex", mp_cm_cli_dirs(home, NSProcessInfo.processInfo.environment, nil));
}

- (void)publishOnMain:(void (^)(mp_codex_accounts_t *st))mutate {
    dispatch_async(dispatch_get_main_queue(), ^{
        mutate(&self->_state);
        if (self.onUpdate) self.onUpdate(&self->_state);
    });
}

/* A live quota query can borrow the current credential on the worker queue.
 * Only the extracted display fields may enter the UI snapshot. */
- (NSDictionary *)readActiveCodexIdentityInHome:(NSString *)home
                                       emailOut:(NSString *__strong *)emailOut
                                      acctIdOut:(NSString *__strong *)acctIdOut
                                        planOut:(NSString *__strong *)planOut {
    NSString *authPath = [[self codexDirForHome:home] stringByAppendingPathComponent:@"auth.json"];
    NSDictionary *auth = mp_cm_read_json_nofollow(authPath, 2 * 1024 * 1024);
    if (!auth || [MPCStr(auth[@"auth_mode"]) isEqualToString:@"apikey"]) {
        if (emailOut) *emailOut = nil;
        if (acctIdOut) *acctIdOut = nil;
        if (planOut) *planOut = nil;
        return nil;
    }
    mp_cm_extract_auth_meta(auth, emailOut, acctIdOut, planOut);
    return auth;
}

/* Reconciles active flag against ~/.codex/auth.json ground truth. */
static void mp_cm_apply_active_identity(mp_codex_accounts_t *st, NSString *activeEmail, NSString *activeAcctId) {
    if (!activeEmail.length && !activeAcctId.length) {
        for (uint32_t i = 0; i < st->count; i++) {
            if (st->accounts[i].active && st->accounts[i].email[0]) {
                mp_cm_set_cstr(st->active_email, sizeof st->active_email, st->accounts[i].email);
                return;
            }
        }
        return;
    }
    BOOL matched = NO;
    for (uint32_t i = 0; i < st->count; i++) {
        mp_codex_account_t *a = &st->accounts[i];
        BOOL hit = (activeAcctId.length && a->account_id[0] && strcmp(a->account_id, activeAcctId.UTF8String) == 0) ||
                   (activeEmail.length && a->email[0] && strcasecmp(a->email, activeEmail.UTF8String) == 0);
        a->active = hit;
        if (hit) {
            matched = YES;
            mp_cm_set_cstr(st->active_email, sizeof st->active_email, a->email);
        }
    }
    if (!matched && activeEmail.length) {
        mp_cm_set_cstr(st->active_email, sizeof st->active_email, activeEmail.UTF8String);
    }
}

/* ------------------------------------------------------------------------ */
/* Native Vault (~/.config/macpulse/codex_accounts.json, 0600)               */
/* ------------------------------------------------------------------------ */

- (NSString *)nativeVaultPathForHome:(NSString *)home {
    return [home stringByAppendingPathComponent:@".config/macpulse/codex_accounts.json"];
}

- (NSMutableArray<NSMutableDictionary *> *)loadNativeVaultEntriesInHome:(NSString *)home {
    NSMutableArray<NSMutableDictionary *> *out = [NSMutableArray array];
    NSDictionary *doc = mp_cm_read_json_nofollow([self nativeVaultPathForHome:home], 4 * 1024 * 1024);
    NSArray *arr = MPCArr(doc[@"accounts"]);
    for (id item in arr) {
        NSDictionary *d = MPCDict(item);
        if (!d) continue;
        NSString *email = MPCStr(d[@"email"]);
        NSDictionary *auth = MPCDict(d[@"auth"]);
        if (mp_cm_valid_email(email) && auth) {
            [out addObject:[d mutableCopy]];
        }
    }
    return out;
}

- (BOOL)saveNativeVaultEntries:(NSArray<NSDictionary *> *)entries inHome:(NSString *)home {
    NSDictionary *doc = @{ @"version": @1, @"accounts": entries ?: @[] };
    NSData *json = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingSortedKeys error:NULL];
    if (!json.length) return NO;
    int dirFd = mp_cm_open_private_dir(home, @[ @".config", @"macpulse" ], YES, YES);
    if (dirFd < 0) return NO;
    BOOL ok = mp_cm_atomic_replace_0600(dirFd, @"codex_accounts.json", json);
    close(dirFd);
    return ok;
}

/* Called only for an explicit switch. Preserve rotated credentials before
 * replacing auth.json, including an account that was previously display-only. */
- (BOOL)preserveOutgoingAccountInEntries:(NSMutableArray<NSMutableDictionary *> *)entries
                                  inHome:(NSString *)home {
    /* An absent login needs no save-back. Never replace an unreadable file,
     * a different sign-in mode, or a login we cannot safely keep. */
    NSString *path = [[self codexDirForHome:home] stringByAppendingPathComponent:@"auth.json"];
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return errno == ENOENT;
    if (!S_ISREG(st.st_mode)) return NO;
    NSString *email = nil, *acctId = nil, *plan = nil;
    NSDictionary *auth = [self readActiveCodexIdentityInHome:home emailOut:&email acctIdOut:&acctId planOut:&plan];
    if (!auth || !mp_cm_valid_email(email) || !acctId.length ||
        !MPCStr(MPCDict(auth[@"tokens"])[@"access_token"]).length) return NO;

    for (NSMutableDictionary *entry in entries) {
        NSString *eId = MPCStr(entry[@"account_id"]);
        NSString *eEmail = MPCStr(entry[@"email"]);
        if ([eEmail caseInsensitiveCompare:email] != NSOrderedSame) continue;
        if (eId.length && ![eId isEqualToString:acctId]) return NO;
        if ([entry[@"auth"] isEqual:auth]) return YES;
        entry[@"auth"] = auth;
        entry[@"email"] = email;
        entry[@"account_id"] = acctId;
        if (plan.length) entry[@"plan"] = plan;
        entry[@"updated_at"] = @(mp_cm_now());
        return [self saveNativeVaultEntries:entries inHome:home];
    }
    if (entries.count >= MP_CODEX_MAX_ACCOUNTS) return NO;
    NSMutableDictionary *fresh = [@{
        @"email": email,
        @"account_id": acctId,
        @"plan": plan ?: @"",
        @"auth": auth,
        @"updated_at": @(mp_cm_now()),
    } mutableCopy];
    [entries addObject:fresh];
    return [self saveNativeVaultEntries:entries inHome:home];
}

- (void)fillSnapshot:(mp_codex_accounts_t *)st fromNativeEntries:(NSArray<NSDictionary *> *)entries
         activeEmail:(NSString *)activeEmail activeAcctId:(NSString *)activeAcctId activePlan:(NSString *)activePlan {
    st->backend = MPCodexBackendNative;
    st->count = 0;
    BOOL foundActive = NO;
    for (NSDictionary *entry in entries) {
        if (st->count >= MP_CODEX_MAX_ACCOUNTS) break;
        mp_codex_account_t a;
        memset(&a, 0, sizeof a);
        mp_cm_set_cstr(a.email, sizeof a.email, MPCStr(entry[@"email"]).UTF8String);
        mp_cm_set_cstr(a.account_id, sizeof a.account_id, MPCStr(entry[@"account_id"]).UTF8String);
        mp_cm_plan_label(MPCStr(entry[@"plan"]), a.plan_label, sizeof a.plan_label);
        a.active = activeEmail.length
            ? [MPCStr(entry[@"email"]) caseInsensitiveCompare:activeEmail] == NSOrderedSame &&
              (!activeAcctId.length || !a.account_id[0] || [MPCStr(entry[@"account_id"]) isEqualToString:activeAcctId])
            : activeAcctId.length && [MPCStr(entry[@"account_id"]) isEqualToString:activeAcctId];
        if (a.active) {
            foundActive = YES;
            mp_cm_set_cstr(st->active_email, sizeof st->active_email, a.email);
        }
        NSDictionary *q = MPCDict(entry[@"quota"]);
        if (q && MPCNum(q[@"used_pct"])) {
            a.has_quota = true;
            a.used_pct = mp_cm_clamp_pct(MPCNum(q[@"used_pct"]).doubleValue);
            a.window_mins = MPCNum(q[@"window_mins"]).intValue ?: 10080;
            a.resets_at = MPCNum(q[@"resets_at"]).longLongValue;
            if (MPCNum(q[@"secondary_used_pct"])) {
                a.has_secondary = true;
                a.secondary_used_pct = mp_cm_clamp_pct(MPCNum(q[@"secondary_used_pct"]).doubleValue);
                a.secondary_window_mins = MPCNum(q[@"secondary_window_mins"]).intValue ?: 300;
                a.secondary_resets_at = MPCNum(q[@"secondary_resets_at"]).longLongValue;
            }
        }
        st->accounts[st->count++] = a;
    }
    /* An unsaved identity lives only in the snapshot, after the saved rows.
     * Never append it to the collection that may be written to disk. */
    if (!foundActive && mp_cm_valid_email(activeEmail)) {
        mp_cm_set_cstr(st->active_email, sizeof st->active_email, activeEmail.UTF8String);
        if (st->count < MP_CODEX_MAX_ACCOUNTS) {
            mp_codex_account_t *a = &st->accounts[st->count++];
            a->active = true;
            mp_cm_set_cstr(a->email, sizeof a->email, activeEmail.UTF8String);
            mp_cm_set_cstr(a->account_id, sizeof a->account_id, activeAcctId.UTF8String);
            mp_cm_plan_label(activePlan, a->plan_label, sizeof a->plan_label);
        }
    }
}

/* ------------------------------------------------------------------------ */
/* Fast cached load (~1 ms, zero subprocess)                                 */
/* ------------------------------------------------------------------------ */

- (void)readMagpieCachedInto:(mp_codex_accounts_t *)st home:(NSString *)home
                 activeEmail:(NSString *)activeEmail activeAcctId:(NSString *)activeAcctId {
    st->backend = MPCodexBackendMagpie;
    st->count = 0;
    NSString *loginsPath = [home stringByAppendingPathComponent:@".config/magpie/logins.json"];
    NSString *quotasPath = [home stringByAppendingPathComponent:@".config/magpie/quotas.json"];
    NSArray *logins = mp_cm_read_json_array_owned(loginsPath, 4 * 1024 * 1024, YES);
    NSDictionary *quotas = mp_cm_read_json_owned(quotasPath, 4 * 1024 * 1024, YES);

    for (id item in logins) {
        if (st->count >= MP_CODEX_MAX_ACCOUNTS) break;
        NSDictionary *d = MPCDict(item);
        if (!d || ![MPCStr(d[@"agent"]) isEqualToString:@"codex"]) continue;
        NSString *email = MPCStr(d[@"user"]);
        if (!mp_cm_valid_email(email)) continue;

        mp_codex_account_t a;
        memset(&a, 0, sizeof a);
        mp_cm_set_cstr(a.email, sizeof a.email, email.UTF8String);
        NSString *authEmail = nil, *authAcctId = nil, *authPlan = nil;
        mp_cm_extract_auth_meta(MPCDict(d[@"auth"]), &authEmail, &authAcctId, &authPlan);
        if (authAcctId.length) mp_cm_set_cstr(a.account_id, sizeof a.account_id, authAcctId.UTF8String);
        mp_cm_plan_label(MPCStr(d[@"plan"]) ?: authPlan, a.plan_label, sizeof a.plan_label);

        NSDictionary *qEntry = MPCDict(quotas[[@"codex/" stringByAppendingString:email]]);
        NSDictionary *qObj = MPCDict(qEntry[@"quota"]);
        NSArray *wins = MPCArr(qObj[@"windows"]);
        if (wins.count) mp_cm_parse_magpie_windows(wins, &a);
        int64_t readAt = mp_cm_epoch_from(qObj[@"readAt"] ?: qEntry[@"at"]);
        if (readAt > st->updated_at) st->updated_at = readAt;
        st->accounts[st->count++] = a;
    }
    mp_cm_apply_active_identity(st, activeEmail, activeAcctId);
}

- (void)loadCachedAsync {
    NSString *home = [self resolvedHome];
    dispatch_async(_queue, ^{
        @autoreleasepool {
            mp_codex_accounts_t snap;
            memset(&snap, 0, sizeof snap);
            NSString *activeEmail = nil, *activeAcctId = nil, *activePlan = nil;
            [self readActiveCodexIdentityInHome:home emailOut:&activeEmail acctIdOut:&activeAcctId planOut:&activePlan];
            NSString *magpie = [self resolveMagpieBinaryForHome:home];
            NSString *codexBin = [self resolveCodexBinaryForHome:home];
            snap.has_cli = (magpie.length > 0 || codexBin.length > 0);
            if (magpie.length) {
                [self readMagpieCachedInto:&snap home:home activeEmail:activeEmail activeAcctId:activeAcctId];
            } else {
                NSArray *entries = [self loadNativeVaultEntriesInHome:home];
                [self fillSnapshot:&snap fromNativeEntries:entries activeEmail:activeEmail activeAcctId:activeAcctId activePlan:activePlan];
            }
            [self publishOnMain:^(mp_codex_accounts_t *st) {
                /* Preserve any active status / switching / adding flags. */
                BOOL loading = st->loading, switching = st->switching, adding = st->adding;
                char swEmail[96], msg[96];
                BOOL isErr = st->status_is_error;
                strlcpy(swEmail, st->switching_email, sizeof swEmail);
                strlcpy(msg, st->status_msg, sizeof msg);
                *st = snap;
                st->loading = loading;
                st->switching = switching;
                st->adding = adding;
                strlcpy(st->switching_email, swEmail, sizeof st->switching_email);
                strlcpy(st->status_msg, msg, sizeof st->status_msg);
                st->status_is_error = isErr;
            }];
        }
    });
}

/* ------------------------------------------------------------------------ */
/* Live account & quota refresh                                              */
/* ------------------------------------------------------------------------ */

- (BOOL)fetchNativeQuotaWithAuth:(NSDictionary *)auth account:(mp_codex_account_t *)account {
    return mp_cm_native_fetch_wham(auth, account);
}

- (void)refreshAccounts:(BOOL)force {
    if (_refreshInFlight) return;
    int64_t now = mp_cm_now();
    int64_t gap = force ? MP_CODEX_MGR_MANUAL_THROTTLE_SEC : MP_CODEX_MGR_AUTO_THROTTLE_SEC;
    if (_lastRefreshAt > 0 && now >= _lastRefreshAt && now - _lastRefreshAt < gap) return;

    _refreshInFlight = YES;
    _lastRefreshAt = now;
    _state.loading = true;
    if (_onUpdate) _onUpdate(&_state);

    NSString *home = [self resolvedHome];
    dispatch_async(_queue, ^{
        @autoreleasepool {
            mp_codex_accounts_t snap;
            memset(&snap, 0, sizeof snap);
            NSString *activeEmail = nil, *activeAcctId = nil, *activePlan = nil;
            NSDictionary *activeAuth = [self readActiveCodexIdentityInHome:home emailOut:&activeEmail acctIdOut:&activeAcctId planOut:&activePlan];

            NSString *magpie = [self resolveMagpieBinaryForHome:home];
            NSString *codexBin = [self resolveCodexBinaryForHome:home];
            snap.has_cli = (magpie.length > 0 || codexBin.length > 0);
            if (magpie.length) {
                snap.backend = MPCodexBackendMagpie;
                mp_cm_cmd_result_t r = mp_cm_run_cmd(home, magpie, @[ @"accounts", @"codex", @"--json" ],
                                                     @[ @"MAGPIE_NO_KEYCHAIN=1" ], MP_CODEX_MGR_CLI_TIMEOUT_SEC, nil);
                NSArray *items = r.ok ? mp_cm_extract_json_array(r.output) : nil;
                if (items) {
                    /* Read cached logins.json only to match account_id cleanly when available. */
                    NSMutableDictionary<NSString *, NSString *> *idByEmail = [NSMutableDictionary dictionary];
                    NSArray *logins = mp_cm_read_json_array_owned([home stringByAppendingPathComponent:@".config/magpie/logins.json"], 4 * 1024 * 1024, YES);
                    for (id li in logins) {
                        NSDictionary *ld = MPCDict(li);
                        if (![MPCStr(ld[@"agent"]) isEqualToString:@"codex"]) continue;
                        NSString *u = MPCStr(ld[@"user"]);
                        NSString *aid = nil;
                        mp_cm_extract_auth_meta(MPCDict(ld[@"auth"]), nil, &aid, nil);
                        if (u.length && aid.length) idByEmail[u.lowercaseString] = aid;
                    }
                    for (id item in items) {
                        if (snap.count >= MP_CODEX_MAX_ACCOUNTS) break;
                        NSDictionary *d = MPCDict(item);
                        if (!d) continue;
                        NSString *email = MPCStr(d[@"user"]);
                        if (!mp_cm_valid_email(email)) continue;
                        mp_codex_account_t a;
                        memset(&a, 0, sizeof a);
                        mp_cm_set_cstr(a.email, sizeof a.email, email.UTF8String);
                        NSString *aid = idByEmail[email.lowercaseString];
                        if (aid.length) mp_cm_set_cstr(a.account_id, sizeof a.account_id, aid.UTF8String);
                        mp_cm_plan_label(MPCStr(d[@"plan"]), a.plan_label, sizeof a.plan_label);
                        a.active = [MPCNum(d[@"active"]) boolValue];
                        NSArray *wins = MPCArr(d[@"windows"]);
                        if (wins.count) mp_cm_parse_magpie_windows(wins, &a);
                        NSString *err = MPCStr(d[@"error"]);
                        if (err.length && !a.has_quota) mp_cm_short_error(err, a.error_msg, sizeof a.error_msg);
                        snap.accounts[snap.count++] = a;
                    }
                    mp_cm_apply_active_identity(&snap, activeEmail, activeAcctId);
                    snap.updated_at = mp_cm_now();
                } else {
                    /* Fallback to cached Magpie metadata if CLI errored/timed out. */
                    [self readMagpieCachedInto:&snap home:home activeEmail:activeEmail activeAcctId:activeAcctId];
                    mp_cm_set_cstr(snap.status_msg, sizeof snap.status_msg, r.timedOut ? "刷新超时，显示缓存" : "刷新失败，显示缓存");
                    snap.status_is_error = true;
                }
            } else {
                NSMutableArray<NSMutableDictionary *> *entries = [self loadNativeVaultEntriesInHome:home];
                BOOL dirty = NO;
                [self fillSnapshot:&snap fromNativeEntries:entries activeEmail:activeEmail activeAcctId:activeAcctId activePlan:activePlan];
                for (uint32_t i = 0; i < snap.count; i++) {
                    NSMutableDictionary *saved = i < entries.count ? entries[i] : nil;
                    NSDictionary *auth = snap.accounts[i].active ? activeAuth : MPCDict(saved[@"auth"]);
                    BOOL refreshed = [self fetchNativeQuotaWithAuth:auth account:&snap.accounts[i]];
                    if (refreshed && saved) {
                        NSMutableDictionary *q = [@{
                            @"used_pct": @(snap.accounts[i].used_pct),
                            @"window_mins": @(snap.accounts[i].window_mins),
                            @"resets_at": @(snap.accounts[i].resets_at),
                        } mutableCopy];
                        if (snap.accounts[i].has_secondary) {
                            q[@"secondary_used_pct"] = @(snap.accounts[i].secondary_used_pct);
                            q[@"secondary_window_mins"] = @(snap.accounts[i].secondary_window_mins);
                            q[@"secondary_resets_at"] = @(snap.accounts[i].secondary_resets_at);
                        }
                        saved[@"quota"] = q;
                        if (snap.accounts[i].plan_label[0]) {
                            saved[@"plan"] = [NSString stringWithUTF8String:snap.accounts[i].plan_label];
                        }
                        dirty = YES;
                    }
                }
                if (dirty) [self saveNativeVaultEntries:entries inHome:home];
                snap.updated_at = mp_cm_now();
            }

            [self publishOnMain:^(mp_codex_accounts_t *st) {
                self->_refreshInFlight = NO;
                BOOL switching = st->switching, adding = st->adding;
                char swEmail[96], prevMsg[96];
                BOOL prevErr = st->status_is_error;
                strlcpy(swEmail, st->switching_email, sizeof swEmail);
                strlcpy(prevMsg, st->status_msg, sizeof prevMsg);
                *st = snap;
                st->loading = false;
                st->switching = switching;
                st->adding = adding;
                strlcpy(st->switching_email, swEmail, sizeof st->switching_email);
                if (!snap.status_msg[0] && (switching || adding || prevMsg[0])) {
                    strlcpy(st->status_msg, prevMsg, sizeof st->status_msg);
                    st->status_is_error = prevErr;
                }
            }];
        }
    });
}

/* ------------------------------------------------------------------------ */
/* Switch account (zero reverse proxy, atomic ~/.codex/auth.json swap)       */
/* ------------------------------------------------------------------------ */

- (BOOL)nativeSwitchToEmail:(NSString *)targetEmail inHome:(NSString *)home errorOut:(NSString *__strong *)errOut {
    NSString *codexDirPath = [self codexDirForHome:home];
    /* Ensure codex directory exists and is private. */
    NSArray<NSString *> *relParts = [codexDirPath hasPrefix:[home stringByAppendingString:@"/"]]
        ? [[codexDirPath substringFromIndex:home.length + 1] pathComponents]
        : nil;
    int codexDirFd = -1;
    if (relParts.count) {
        codexDirFd = mp_cm_open_private_dir(home, relParts, YES, NO);
    } else {
        codexDirFd = open(codexDirPath.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    }
    if (codexDirFd < 0) {
        if (errOut) *errOut = @"无法打开 ~/.codex 目录";
        return NO;
    }

    int lockFd = openat(codexDirFd, "auth.json.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lockFd < 0 || flock(lockFd, LOCK_EX) != 0) {
        if (lockFd >= 0) close(lockFd);
        close(codexDirFd);
        if (errOut) *errOut = @"无法锁定 Codex 登录文件，已取消切换";
        return NO;
    }

    BOOL ok = NO;
    @try {
        NSMutableArray<NSMutableDictionary *> *entries = [self loadNativeVaultEntriesInHome:home];
        NSDictionary *target = nil;
        for (NSDictionary *entry in entries) {
            if ([MPCStr(entry[@"email"]) caseInsensitiveCompare:targetEmail] == NSOrderedSame) {
                target = entry;
                break;
            }
        }
        NSDictionary *targetTokens = MPCDict(MPCDict(target[@"auth"])[@"tokens"]);
        if (!MPCStr(targetTokens[@"access_token"]).length) {
            if (errOut) *errOut = @"账号库中未找到有效 OAuth 凭据";
            return NO;
        }
        if (![self preserveOutgoingAccountInEntries:entries inHome:home]) {
            if (errOut) *errOut = @"未能保存当前账号，已取消切换";
            return NO;
        }
        NSDictionary *targetAuth = MPCDict(target[@"auth"]);
        NSData *authData = [NSJSONSerialization dataWithJSONObject:targetAuth options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
        if (!authData.length) {
            if (errOut) *errOut = @"凭据编码失败";
            return NO;
        }
        ok = mp_cm_atomic_replace_0600(codexDirFd, @"auth.json", authData);
        if (!ok && errOut) *errOut = @"写入 ~/.codex/auth.json 失败";
    } @finally {
        if (lockFd >= 0) { (void)flock(lockFd, LOCK_UN); close(lockFd); }
        close(codexDirFd);
    }
    return ok;
}

- (void)switchToEmail:(NSString *)email {
    if (!mp_cm_valid_email(email) || _switchInFlight) return;
    _switchInFlight = YES;
    _state.switching = true;
    mp_cm_set_cstr(_state.switching_email, sizeof _state.switching_email, email.UTF8String);
    snprintf(_state.status_msg, sizeof _state.status_msg, "正在切至 %s…", email.UTF8String);
    _state.status_is_error = false;
    if (_onUpdate) _onUpdate(&_state);

    NSString *home = [self resolvedHome];
    NSString *target = [email copy];
    dispatch_async(_queue, ^{
        @autoreleasepool {
            BOOL ok = NO;
            NSString *errMsg = nil;
            NSString *magpie = [self resolveMagpieBinaryForHome:home];
            if (magpie.length) {
                mp_cm_cmd_result_t r = mp_cm_run_cmd(home, magpie, @[ @"accounts", @"switch", @"codex", target ],
                                                     @[ @"MAGPIE_NO_KEYCHAIN=1" ], MP_CODEX_MGR_CLI_TIMEOUT_SEC, nil);
                ok = r.ok;
                if (!ok) {
                    errMsg = r.timedOut ? @"切号超时，请稍后重试" : @"切号失败（请确认该账号有效）";
                }
            } else {
                ok = [self nativeSwitchToEmail:target inHome:home errorOut:&errMsg];
            }

            /* Reload fresh state immediately from disk so UI updates without waiting. */
            mp_codex_accounts_t snap;
            memset(&snap, 0, sizeof snap);
            NSString *activeEmail = nil, *activeAcctId = nil, *activePlan = nil;
            [self readActiveCodexIdentityInHome:home emailOut:&activeEmail acctIdOut:&activeAcctId planOut:&activePlan];
            NSString *codexBin = [self resolveCodexBinaryForHome:home];
            snap.has_cli = (magpie.length > 0 || codexBin.length > 0);
            if (magpie.length) {
                [self readMagpieCachedInto:&snap home:home activeEmail:activeEmail activeAcctId:activeAcctId];
            } else {
                NSMutableArray *entries = [self loadNativeVaultEntriesInHome:home];
                [self fillSnapshot:&snap fromNativeEntries:entries activeEmail:activeEmail activeAcctId:activeAcctId activePlan:activePlan];
            }

            [self publishOnMain:^(mp_codex_accounts_t *st) {
                self->_switchInFlight = NO;
                BOOL adding = st->adding;
                if (snap.count > 0) {
                    *st = snap;
                }
                st->switching = false;
                st->adding = adding;
                st->switching_email[0] = '\0';
                if (ok) {
                    const char *shown = st->active_email[0] ? st->active_email : target.UTF8String;
                    snprintf(st->status_msg, sizeof st->status_msg, "已切至 %s（新会话立即生效）", shown);
                    st->status_is_error = false;
                } else {
                    mp_cm_set_cstr(st->status_msg, sizeof st->status_msg, errMsg.UTF8String ?: "切号失败");
                    st->status_is_error = true;
                }
                if (ok && self.onDidSwitchAccount) self.onDidSwitchAccount();
            }];
            if (ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    self->_lastRefreshAt = 0;
                    [self refreshAccounts:YES];
                });
            }
        }
    });
}

- (void)switchToNextAccount {
    if (_switchInFlight || _state.count < 2) return;
    /* Pick the inactive account with the lowest used percentage (most headroom). */
    int bestIdx = -1;
    float bestUsed = 101.0f;
    for (uint32_t i = 0; i < _state.count; i++) {
        const mp_codex_account_t *a = &_state.accounts[i];
        if (a->active || !a->email[0]) continue;
        float used = a->has_quota ? a->used_pct : 50.0f;
        if (bestIdx < 0 || used < bestUsed) {
            bestIdx = (int)i;
            bestUsed = used;
        }
    }
    if (bestIdx < 0) return;
    NSString *email = [NSString stringWithUTF8String:_state.accounts[bestIdx].email];
    if (email.length) [self switchToEmail:email];
}

/* ------------------------------------------------------------------------ */
/* Add new GPT OAuth account via browser login                               */
/* ------------------------------------------------------------------------ */

- (void)setAddPid:(pid_t)pid {
    os_unfair_lock_lock(&_addLock);
    _addChildPid = pid;
    BOOL cancelled = _addCancelled;
    os_unfair_lock_unlock(&_addLock);
    if (cancelled && pid > 0) kill(-pid, SIGTERM);
}

- (void)cancelAddAccount {
    os_unfair_lock_lock(&_addLock);
    _addCancelled = YES;
    pid_t pid = _addChildPid;
    os_unfair_lock_unlock(&_addLock);
    if (pid > 0) kill(-pid, SIGTERM);
}

- (void)cancelActiveOperations {
    [self cancelAddAccount];
}

- (void)startAddAccount {
    if (_addInFlight) return;
    _addInFlight = YES;
    os_unfair_lock_lock(&_addLock);
    _addChildPid = 0;
    _addCancelled = NO;
    os_unfair_lock_unlock(&_addLock);

    _state.adding = true;
    mp_cm_set_cstr(_state.status_msg, sizeof _state.status_msg, "请在浏览器完成 ChatGPT OAuth 登录…");
    _state.status_is_error = false;
    if (_onUpdate) _onUpdate(&_state);

    NSString *home = [self resolvedHome];
    dispatch_async(_addQueue, ^{
        @autoreleasepool {
            __block BOOL ok = NO;
            __block NSString *errMsg = nil;
            __block NSString *addedEmail = nil;
            NSString *magpie = [self resolveMagpieBinaryForHome:home];

            if (magpie.length) {
                mp_cm_cmd_result_t r = mp_cm_run_cmd(home, magpie, @[ @"accounts", @"add", @"codex" ],
                                                     @[ @"MAGPIE_NO_KEYCHAIN=1" ], MP_CODEX_MGR_ADD_TIMEOUT_SEC,
                                                     ^(pid_t pid) { [self setAddPid:pid]; });
                [self setAddPid:0];
                os_unfair_lock_lock(&self->_addLock);
                BOOL wasCancelled = self->_addCancelled;
                os_unfair_lock_unlock(&self->_addLock);
                if (wasCancelled) {
                    errMsg = @"已取消 OAuth 登录";
                } else if (r.ok) {
                    ok = YES;
                } else if (r.timedOut) {
                    errMsg = @"OAuth 登录超时，请重试";
                } else {
                    errMsg = @"OAuth 登录未完成";
                }
            } else {
                NSString *codexBin = [self resolveCodexBinaryForHome:home];
                if (!codexBin.length) {
                    errMsg = @"未找到 codex 或 magpie 命令";
                } else {
                    int cacheFd = mp_cm_open_private_dir(home, @[ @".cache", @"macpulse" ], YES, YES);
                    NSString *tmpDir = nil;
                    if (cacheFd >= 0) {
                        close(cacheFd);
                        char tmpl[PATH_MAX];
                        snprintf(tmpl, sizeof tmpl, "%s/.cache/macpulse/codex-oauth.XXXXXX", home.fileSystemRepresentation);
                        if (mkdtemp(tmpl)) {
                            chmod(tmpl, 0700);
                            tmpDir = [NSString stringWithUTF8String:tmpl];
                        }
                    }
                    if (!tmpDir.length) {
                        errMsg = @"无法创建临时登录目录";
                    } else {
                        mp_cm_cmd_result_t r = mp_cm_run_cmd(home, codexBin, @[ @"login" ],
                                                             @[ [@"CODEX_HOME=" stringByAppendingString:tmpDir] ],
                                                             MP_CODEX_MGR_ADD_TIMEOUT_SEC,
                                                             ^(pid_t pid) { [self setAddPid:pid]; });
                        [self setAddPid:0];
                        os_unfair_lock_lock(&self->_addLock);
                        BOOL wasCancelled = self->_addCancelled;
                        os_unfair_lock_unlock(&self->_addLock);

                        NSString *tmpAuthPath = [tmpDir stringByAppendingPathComponent:@"auth.json"];
                        if (wasCancelled) {
                            errMsg = @"已取消 OAuth 登录";
                        } else if (r.ok) {
                            NSDictionary *newAuth = mp_cm_read_json_nofollow(tmpAuthPath, 2 * 1024 * 1024);
                            NSString *email = nil, *acctId = nil, *plan = nil;
                            mp_cm_extract_auth_meta(newAuth, &email, &acctId, &plan);
                            if (newAuth && mp_cm_valid_email(email) && acctId.length) {
                                dispatch_sync(self->_queue, ^{
                                    NSMutableArray *entries = [self loadNativeVaultEntriesInHome:home];
                                    BOOL replaced = NO;
                                    for (NSMutableDictionary *e in entries) {
                                        if ([MPCStr(e[@"email"]) caseInsensitiveCompare:email] == NSOrderedSame) {
                                            e[@"email"] = email;
                                            e[@"account_id"] = acctId;
                                            e[@"plan"] = plan ?: @"";
                                            e[@"auth"] = newAuth;
                                            e[@"updated_at"] = @(mp_cm_now());
                                            replaced = YES;
                                            break;
                                        }
                                    }
                                    if (!replaced && entries.count >= MP_CODEX_MAX_ACCOUNTS) {
                                        errMsg = @"账号库已满，无法添加新账号";
                                        return;
                                    }
                                    if (!replaced) {
                                        [entries addObject:[@{
                                            @"email": email,
                                            @"account_id": acctId,
                                            @"plan": plan ?: @"",
                                            @"auth": newAuth,
                                            @"updated_at": @(mp_cm_now()),
                                        } mutableCopy]];
                                    }
                                    if ([self saveNativeVaultEntries:entries inHome:home]) {
                                        ok = YES;
                                        addedEmail = email;
                                    } else {
                                        errMsg = @"保存新账号凭据失败";
                                    }
                                });
                            } else {
                                errMsg = @"未获取到有效的 ChatGPT OAuth 凭据";
                            }
                        } else {
                            errMsg = r.timedOut ? @"OAuth 登录超时，请重试" : @"Codex OAuth 登录未完成";
                        }
                        /* Clean up temporary login directory securely. */
                        unlink(tmpAuthPath.fileSystemRepresentation);
                        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:NULL];
                    }
                }
            }

            [self publishOnMain:^(mp_codex_accounts_t *st) {
                self->_addInFlight = NO;
                st->adding = false;
                if (ok) {
                    if (addedEmail.length) {
                        snprintf(st->status_msg, sizeof st->status_msg, "已添加 %s", addedEmail.UTF8String);
                    } else {
                        mp_cm_set_cstr(st->status_msg, sizeof st->status_msg, "已通过 OAuth 添加新账号");
                    }
                    st->status_is_error = false;
                } else {
                    mp_cm_set_cstr(st->status_msg, sizeof st->status_msg, errMsg.UTF8String ?: "OAuth 登录失败");
                    st->status_is_error = true;
                }
            }];
            if (ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    self->_lastRefreshAt = 0;
                    [self refreshAccounts:YES];
                });
            }
        }
    });
}

@end
