/*
 * MacPulse v2.1 — live Claude & Codex quota monitor (see MPQuotaMonitor.h).
 *
 * SECURITY: the Claude OAuth access token only ever lives in local variables
 * on the worker queue for the duration of one HTTP request. It is never
 * logged, printed, written to disk, or stored in an ivar / global.
 */
#import "MPQuotaMonitor.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <malloc/malloc.h>

extern char **environ;

#define MP_CODEX_FAST_AGE_SEC   240
#define MP_CODEX_TIMEOUT_MS     10000
#define MP_HTTP_TIMEOUT_SEC     10.0
#define MP_PROXY_HOST           @"127.0.0.1"
#define MP_PROXY_PORT           7897

/* ------------------------------------------------------------------------ */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------ */
static inline NSDictionary *MPDict(id o) { return [o isKindOfClass:[NSDictionary class]] ? o : nil; }
static inline NSNumber *MPNum(id o) { return [o isKindOfClass:[NSNumber class]] ? o : nil; }
static inline NSString *MPStr(id o) { return [o isKindOfClass:[NSString class]] ? o : nil; }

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
    return [mp_claude_dir() stringByAppendingPathComponent:@"macpulse_quota_cache.json"];
}
static NSString *mp_abtop_path(void) {
    return [mp_claude_dir() stringByAppendingPathComponent:@"abtop-rate-limits.json"];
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
    NSString *s = MPStr(v);
    return s ? mp_parse_iso8601(s.UTF8String) : 0;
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

/* Atomic 0600 write: fixed sibling temp name (O_TRUNC reuse, so a failed
 * write never accumulates litter), then rename(2) over the destination. */
static BOOL mp_atomic_write_0600(NSString *path, NSData *data) {
    if (!path.length || !data) return NO;
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES
                                               attributes:@{ NSFilePosixPermissions: @0700 }
                                                    error:NULL];
    NSString *tmp = [[path stringByDeletingLastPathComponent]
                     stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.macpulse.tmp", path.lastPathComponent]];
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    fchmod(fd, 0600);
    const uint8_t *p = data.bytes;
    size_t left = data.length;
    BOOL ok = YES;
    while (left > 0) {
        ssize_t w = write(fd, p, left);
        if (w < 0) { if (errno == EINTR) continue; ok = NO; break; }
        p += w;
        left -= (size_t)w;
    }
    if (close(fd) != 0) ok = NO;
    if (!ok) return NO;
    return rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0;
}

static NSDictionary *mp_read_json_file(NSString *path, int64_t *mtimeOut) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    if (st.st_size <= 0 || st.st_size > 4 * 1024 * 1024) return nil;
    if (mtimeOut) *mtimeOut = (int64_t)st.st_mtimespec.tv_sec;
    NSData *d = [NSData dataWithContentsOfFile:path options:0 error:NULL];
    if (!d) return nil;
    return MPDict([NSJSONSerialization JSONObjectWithData:d options:0 error:NULL]);
}

/* ------------------------------------------------------------------------ */
/* Claude                                                                    */
/* ------------------------------------------------------------------------ */
static void mp_claude_plan_label(NSString *sub, NSString *tier, char *out, size_t len) {
    NSString *t = tier.lowercaseString ?: @"";
    NSString *s = sub.lowercaseString ?: @"";
    if ([t containsString:@"20x"])      { mp_set_cstr(out, len, "Max 20x"); return; }
    if ([t containsString:@"5x"])       { mp_set_cstr(out, len, "Max 5x"); return; }
    if ([s isEqualToString:@"max"])     { mp_set_cstr(out, len, "Max"); return; }
    if ([s isEqualToString:@"pro"])     { mp_set_cstr(out, len, "Pro"); return; }
    if ([s isEqualToString:@"team"])    { mp_set_cstr(out, len, "Team"); return; }
    if ([s isEqualToString:@"enterprise"]) { mp_set_cstr(out, len, "Enterprise"); return; }
    if (s.length) { mp_set_cstr(out, len, s.capitalizedString.UTF8String); return; }
    out[0] = '\0';
}

/* Runs /usr/bin/security silently. Returns the access token (caller must drop
 * it ASAP) and fills the plan label. The raw keychain payload is wiped. */
static NSString *mp_claude_read_token(char *plan, size_t planLen) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/security"];
    task.arguments = @[ @"find-generic-password", @"-s", @"Claude Code-credentials", @"-w" ];
    NSPipe *outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:NULL]) return nil;

    /* Watchdog: never let a stuck keychain call block the worker queue. */
    __weak NSTask *weakTask = task;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSTask *t = weakTask;
        if (t.isRunning) [t terminate];
    });

    NSData *raw = [outPipe.fileHandleForReading readDataToEndOfFileAndReturnError:NULL];
    [task waitUntilExit];
    if (task.terminationStatus != 0 || raw.length == 0) return nil;

    NSMutableData *buf = [raw mutableCopy];
    raw = nil;
    NSDictionary *root = MPDict([NSJSONSerialization JSONObjectWithData:buf options:0 error:NULL]);
    memset(buf.mutableBytes, 0, buf.length);
    buf = nil;
    NSDictionary *oauth = MPDict(root[@"claudeAiOauth"]);
    if (!oauth) return nil;
    mp_claude_plan_label(MPStr(oauth[@"subscriptionType"]), MPStr(oauth[@"rateLimitTier"]), plan, planLen);
    NSString *token = MPStr(oauth[@"accessToken"]);
    return token.length ? token : nil;
}

static BOOL mp_parse_claude_window(NSDictionary *w, float *pct, int64_t *resets) {
    if (!w) return NO;
    NSNumber *p = MPNum(w[@"utilization_precise"]) ?: MPNum(w[@"utilization"]);
    if (!p) return NO;
    *pct = mp_clamp_pct(p.doubleValue);
    *resets = mp_epoch_from(w[@"resets_at"]);
    return YES;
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

typedef struct {
    NSData *data;
    NSInteger status;
    BOOL transportError;
} mp_http_result_t;

static mp_http_result_t mp_http_get(NSURLRequest *req, BOOL viaLocalProxy) {
    mp_http_result_t r = { nil, 0, YES };
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = MP_HTTP_TIMEOUT_SEC;
    cfg.timeoutIntervalForResource = MP_HTTP_TIMEOUT_SEC + 5.0;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.URLCache = nil;
    cfg.HTTPCookieStorage = nil;
    cfg.HTTPShouldSetCookies = NO;
    cfg.URLCredentialStorage = nil;
    if (viaLocalProxy) {
        cfg.connectionProxyDictionary = @{
            @"HTTPEnable": @1,  @"HTTPProxy": MP_PROXY_HOST,  @"HTTPPort": @(MP_PROXY_PORT),
            @"HTTPSEnable": @1, @"HTTPSProxy": MP_PROXY_HOST, @"HTTPSPort": @(MP_PROXY_PORT),
        };
    }
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *outData = nil;
    __block NSInteger outStatus = 0;
    __block BOOL outTransport = YES;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (!err && [resp isKindOfClass:[NSHTTPURLResponse class]]) {
            outStatus = ((NSHTTPURLResponse *)resp).statusCode;
            outData = data;
            outTransport = NO;
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    [session finishTasksAndInvalidate]; /* session released once the task ends */
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((MP_HTTP_TIMEOUT_SEC + 8.0) * NSEC_PER_SEC))) != 0) {
        [task cancel];
        return r;
    }
    r.data = outData;
    r.status = outStatus;
    r.transportError = outTransport;
    return r;
}

/* Worker-queue only. `q` holds the previous snapshot on entry. */
static void mp_refresh_claude(mp_provider_quota_t *q) {
    mp_provider_quota_t prev = *q;
    char plan[32] = { 0 };
    const char *err = NULL;
    BOOL ok = NO;

    @autoreleasepool {
        NSString *token = mp_claude_read_token(plan, sizeof plan);
        if (!token) {
            err = "未登录 Claude Code";
        } else {
            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
                                        [NSURL URLWithString:@"https://api.anthropic.com/api/oauth/usage"]];
            req.HTTPMethod = @"GET";
            req.timeoutInterval = MP_HTTP_TIMEOUT_SEC;
            [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
            token = nil;
            [req setValue:@"oauth-2025-04-20" forHTTPHeaderField:@"anthropic-beta"];
            [req setValue:@"claude-code/2.1" forHTTPHeaderField:@"User-Agent"];
            [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

            mp_http_result_t r = mp_http_get(req, NO);
            if (r.transportError) r = mp_http_get(req, YES); /* Clash mixed-port fallback */
            req = nil;

            if (r.transportError) {
                err = "网络不可用";
            } else if (r.status == 401 || r.status == 403) {
                err = "登录已过期";
            } else if (r.status == 429) {
                err = "请求过于频繁";
            } else if (r.status != 200) {
                err = "接口异常";
            } else {
                NSDictionary *root = r.data ? MPDict([NSJSONSerialization JSONObjectWithData:r.data options:0 error:NULL]) : nil;
                if (mp_parse_claude_usage(root, q)) {
                    ok = YES;
                } else {
                    err = "数据格式异常";
                }
            }
        }

        if (!ok) {
            /* Fallback 1: abtop's shared cache. Fallback 2: last known values. */
            int64_t mt = 0;
            NSDictionary *ab = mp_read_json_file(mp_abtop_path(), &mt);
            BOOL abOK = NO;
            if (ab) {
                mp_provider_quota_t tmp = prev;
                abOK = mp_parse_claude_usage(ab, &tmp) ||
                       mp_parse_claude_usage(MPDict(ab[@"data"]), &tmp) ||
                       mp_parse_claude_usage(MPDict(ab[@"claude"]), &tmp);
                if (abOK) {
                    *q = tmp;
                    q->updated_at = mt;
                    q->stale = true;
                }
            }
            if (!abOK) {
                *q = prev;
                q->stale = prev.available;
            }
        }
    }

    if (ok) {
        q->updated_at = mp_now_sec();
        q->stale = false;
        q->error_msg[0] = '\0';
    } else {
        mp_set_cstr(q->error_msg, sizeof q->error_msg, err);
    }
    if (plan[0]) mp_set_cstr(q->plan_label, sizeof q->plan_label, plan);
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
    q->available = true;
    return YES;
}

/* Reads ~/.claude/codex_rate_limits.json into q. ageOut = now - updated_at. */
static BOOL mp_codex_read_cache(mp_provider_quota_t *q, int64_t *ageOut) {
    int64_t mt = 0;
    NSDictionary *root = mp_read_json_file(mp_codex_cache_path(), &mt);
    if (!root) return NO;
    mp_provider_quota_t tmp = *q;
    if (!mp_parse_codex_result(MPDict(root[@"data"]), &tmp)) return NO;
    int64_t up = mp_epoch_from(root[@"updated_at"]);
    if (up <= 0) up = mt;
    tmp.updated_at = up;
    *q = tmp;
    if (ageOut) *ageOut = mp_now_sec() - (mt > 0 ? mt : up);
    return YES;
}

static int64_t mp_ms_left(struct timespec deadline) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)(deadline.tv_sec - now.tv_sec) * 1000 + (deadline.tv_nsec - now.tv_nsec) / 1000000;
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
    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *cands = @[
        [home stringByAppendingPathComponent:@".local/bin/codex"],
        @"/Users/giftedprofessor/.local/bin/codex",
        @"/opt/homebrew/bin/codex",
        @"/usr/local/bin/codex",
    ];
    for (NSString *c in cands) {
        if (access(c.fileSystemRepresentation, X_OK) == 0) return c;
    }
    return nil;
}

static void mp_reap_child(pid_t pid, int stdinFd) {
    if (stdinFd >= 0) close(stdinFd); /* EOF -> app-server exits cleanly */
    int status;
    for (int i = 0; i < 30; i++) {              /* up to ~1.5 s graceful */
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid || (w < 0 && errno == ECHILD)) return;
        usleep(50000);
    }
    kill(-pid, SIGTERM);                         /* whole process group */
    for (int i = 0; i < 20; i++) {
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid || (w < 0 && errno == ECHILD)) return;
        usleep(50000);
    }
    kill(-pid, SIGKILL);
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
}

/* Spawns `codex app-server --stdio`, performs initialize + account/rateLimits/read
 * and returns the `result` dict (nil on any failure / 10 s timeout). */
static NSDictionary *mp_codex_live_rate_limits(void) {
    NSString *bin = mp_codex_binary();
    if (!bin) return nil;

    int inPipe[2] = { -1, -1 }, outPipe[2] = { -1, -1 };
    if (pipe(inPipe) != 0) return nil;
    if (pipe(outPipe) != 0) { close(inPipe[0]); close(inPipe[1]); return nil; }
    fcntl(inPipe[1], F_SETFD, FD_CLOEXEC);
    fcntl(outPipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(inPipe[1], F_SETNOSIGPIPE, 1); /* never SIGPIPE the host app */

    /* Environment: inherit (proxy vars, HOME, ...) with a deterministic PATH. */
    NSString *home = NSHomeDirectory();
    NSString *path = [NSString stringWithFormat:@"PATH=%@/.local/bin:/Users/giftedprofessor/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", home];
    NSMutableArray<NSString *> *envStrs = [NSMutableArray arrayWithObject:path];
    for (char **e = environ; e && *e; e++) {
        if (strncmp(*e, "PATH=", 5) == 0) continue;
        NSString *s = [NSString stringWithUTF8String:*e];
        if (s) [envStrs addObject:s];
    }
    size_t envc = envStrs.count;
    char **envp = calloc(envc + 1, sizeof(char *));
    if (!envp) { close(inPipe[0]); close(inPipe[1]); close(outPipe[0]); close(outPipe[1]); return nil; }
    for (size_t i = 0; i < envc; i++) envp[i] = (char *)envStrs[i].UTF8String;

    char *argv[] = { (char *)bin.fileSystemRepresentation, "app-server", "--stdio", NULL };

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, inPipe[0], STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&fa, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    sigset_t defSigs;
    sigemptyset(&defSigs);
    sigaddset(&defSigs, SIGPIPE);
    sigset_t noMask;
    sigemptyset(&noMask);
    posix_spawnattr_setsigdefault(&attr, &defSigs);
    posix_spawnattr_setsigmask(&attr, &noMask);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT |
                                    POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &fa, &attr, argv, envp);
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
    mp_reap_child(pid, inPipe[1]);
    close(outPipe[0]);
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
static void mp_refresh_codex(mp_provider_quota_t *q, BOOL force) {
    mp_provider_quota_t prev = *q;
    @autoreleasepool {
        int64_t age = INT64_MAX;
        mp_provider_quota_t cached = prev;
        BOOL haveCache = mp_codex_read_cache(&cached, &age);
        if (!force && haveCache && age >= 0 && age < MP_CODEX_FAST_AGE_SEC) {
            *q = cached;
            q->stale = false;
            q->error_msg[0] = '\0';
        } else {
            NSDictionary *live = mp_codex_live_rate_limits();
            mp_provider_quota_t fresh = prev;
            if (live && mp_parse_codex_result(live, &fresh)) {
                int64_t now = mp_now_sec();
                mp_codex_write_cache(live, now);
                *q = fresh;
                q->updated_at = now;
                q->stale = false;
                q->error_msg[0] = '\0';
            } else if (haveCache) {
                *q = cached;
                q->stale = (mp_now_sec() - cached.updated_at) > MP_QUOTA_AUTO_INTERVAL_SEC;
                mp_set_cstr(q->error_msg, sizeof q->error_msg, "实时刷新失败");
            } else {
                *q = prev;
                q->stale = prev.available;
                mp_set_cstr(q->error_msg, sizeof q->error_msg,
                            mp_codex_binary() ? "Codex 读取失败" : "未安装 Codex");
            }
        }
    }
    q->loading = false;
}

/* ------------------------------------------------------------------------ */
/* Non-secret summary cache                                                  */
/* ------------------------------------------------------------------------ */
static NSDictionary *mp_provider_to_dict(const mp_provider_quota_t *p) {
    return @{
        @"available": @(p->available),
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
    };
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
    p->stale = (mp_now_sec() - p->updated_at) > MP_QUOTA_AUTO_INTERVAL_SEC;
    return YES;
}

static void mp_write_summary_cache(const mp_ai_quota_t *q) {
    NSDictionary *root = @{
        @"version": @1,
        @"updated_at": @(q->last_refresh_at),
        @"claude": mp_provider_to_dict(&q->claude),
        @"codex": mp_provider_to_dict(&q->codex),
    };
    NSData *d = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingSortedKeys error:NULL];
    if (d) mp_atomic_write_0600(mp_quota_cache_path(), d);
}

/* ------------------------------------------------------------------------ */
/* MPQuotaMonitor                                                            */
/* ------------------------------------------------------------------------ */
@implementation MPQuotaMonitor {
    mp_ai_quota_t _q;
    dispatch_queue_t _queue;
    BOOL _inFlight;
    int64_t _lastStartAt;
}

- (instancetype)init {
    if ((self = [super init])) {
        memset(&_q, 0, sizeof _q);
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _queue = dispatch_queue_create("com.giftedprofessor.macpulse.quota", attr);
    }
    return self;
}

- (const mp_ai_quota_t *)quota { return &_q; }

- (void)notify {
    if (_onUpdate) _onUpdate(&_q);
}

- (void)loadCachedSync {
    @autoreleasepool {
        NSDictionary *root = mp_read_json_file(mp_quota_cache_path(), NULL);
        if (root) {
            mp_provider_quota_t p;
            if (mp_provider_from_dict(MPDict(root[@"claude"]), &p)) _q.claude = p;
            if (mp_provider_from_dict(MPDict(root[@"codex"]), &p)) _q.codex = p;
        }
        /* The shared Codex cache may be newer than our summary (aiusage etc.). */
        mp_provider_quota_t cx = _q.codex;
        int64_t age = 0;
        if (mp_codex_read_cache(&cx, &age) && (!_q.codex.available || cx.updated_at >= _q.codex.updated_at)) {
            cx.stale = age > MP_QUOTA_AUTO_INTERVAL_SEC;
            cx.error_msg[0] = '\0';
            _q.codex = cx;
        }
    }
    /* last_refresh_at stays 0: the launch refresh always runs once. */
    [self notify];
}

- (void)refreshIfStale:(BOOL)force {
    if (_inFlight) return;
    int64_t now = mp_now_sec();
    if (force) {
        if (_lastStartAt > 0 && now - _lastStartAt < MP_QUOTA_MANUAL_THROTTLE_SEC) return;
    } else if (_q.last_refresh_at > 0 && now - _q.last_refresh_at < MP_QUOTA_AUTO_INTERVAL_SEC) {
        return;
    }
    _inFlight = YES;
    _lastStartAt = now;
    _q.refreshing = true;
    _q.claude.loading = true;
    _q.codex.loading = true;
    [self notify];

    const mp_ai_quota_t snapshot = _q;
    const BOOL forced = force;
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        mp_ai_quota_t next = snapshot;
        mp_refresh_claude(&next.claude);
        mp_refresh_codex(&next.codex, forced);
        next.refreshing = false;
        next.last_refresh_at = mp_now_sec();
        @autoreleasepool { mp_write_summary_cache(&next); }
        dispatch_async(dispatch_get_main_queue(), ^{
            MPQuotaMonitor *s = weakSelf;
            if (!s) return;
            s->_q = next;
            s->_inFlight = NO;
            [s notify];
        });
        /* Return URLSession / JSON / NSTask transient pages to the OS. */
        malloc_zone_pressure_relief(NULL, 0);
    });
}

@end
