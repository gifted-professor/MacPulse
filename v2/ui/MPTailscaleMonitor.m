/*
 * MacPulse v4.3.1 — Native C Tailscale interface detector & mesh peer monitor.
 */
#import "MPTailscaleMonitor.h"
#import "MPChildReaper.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <limits.h>
#include <malloc/malloc.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

#define MP_TS_CLI_TIMEOUT_MS 5000
#define MP_TS_MAX_JSON_BYTES (1024 * 1024)

static inline NSDictionary *MPTsDict(id o) { return [o isKindOfClass:[NSDictionary class]] ? o : nil; }
static inline NSArray *MPTsArr(id o) { return [o isKindOfClass:[NSArray class]] ? o : nil; }
static inline NSNumber *MPTsNum(id o) { return [o isKindOfClass:[NSNumber class]] ? o : nil; }
static inline NSString *MPTsStr(id o) { return [o isKindOfClass:[NSString class]] ? o : nil; }

static inline int64_t mp_ts_now_sec(void) { return (int64_t)time(NULL); }

static void mp_ts_set_cstr(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    strlcpy(dst, src ? src : "", cap);
}

static NSString *mp_ts_cache_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".cache/macpulse/tailscale_cache.json"];
}

BOOL MPDetectTailscaleIPv4(char *outBuf, size_t cap) {
    if (!outBuf || cap == 0) return NO;
    outBuf[0] = '\0';

    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return NO;

    char fallback[INET_ADDRSTRLEN] = { 0 };
    BOOL foundUtun = NO;
    BOOL foundAny = NO;

    for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;

        const struct sockaddr_in *sin = (const struct sockaddr_in *)ifa->ifa_addr;
        uint32_t hostIP = ntohl(sin->sin_addr.s_addr);
        /* RFC 6598 Tailscale CGNAT range 100.64.0.0/10 */
        if ((hostIP & 0xFFC00000u) != 0x64400000u) continue;

        char addrStr[INET_ADDRSTRLEN];
        if (!inet_ntop(AF_INET, &sin->sin_addr, addrStr, sizeof addrStr)) continue;

        if (ifa->ifa_name && strncmp(ifa->ifa_name, "utun", 4) == 0) {
            mp_ts_set_cstr(outBuf, cap, addrStr);
            foundUtun = YES;
            break;
        }
        if (!foundAny) {
            strlcpy(fallback, addrStr, sizeof fallback);
            foundAny = YES;
        }
    }

    freeifaddrs(ifap);
    if (foundUtun) return YES;
    if (foundAny) {
        mp_ts_set_cstr(outBuf, cap, fallback);
        return YES;
    }
    return NO;
}

static void mp_ts_trim_trailing_dot(NSString *s, char *out, size_t cap) {
    if (!s.length) { out[0] = '\0'; return; }
    NSString *clean = [s hasSuffix:@"."] ? [s substringToIndex:s.length - 1] : s;
    mp_ts_set_cstr(out, cap, clean.UTF8String);
}

static BOOL mp_ts_backend_running(NSDictionary *root);

static NSString *mp_ts_first_ipv4(NSArray *ips) {
    for (id raw in ips) {
        NSString *s = MPTsStr(raw);
        if (s.length && [s rangeOfString:@":"].location == NSNotFound) return s;
    }
    return MPTsStr(ips.firstObject);
}

BOOL MPTailscaleParseStatusJSON(NSDictionary *root, int64_t nowSec, mp_ts_state_t *out) {
    if (!root || !out || !mp_ts_backend_running(root)) return NO;
    NSDictionary *selfDict = MPTsDict(root[@"Self"]);
    if (!selfDict) return NO;

    mp_ts_state_t next;
    memset(&next, 0, sizeof next);
    next.available = true;
    next.updated_at = nowSec > 0 ? nowSec : mp_ts_now_sec();

    NSString *selfIP = mp_ts_first_ipv4(MPTsArr(selfDict[@"TailscaleIPs"]));
    if (selfIP.length) mp_ts_set_cstr(next.self_ip, sizeof next.self_ip, selfIP.UTF8String);
    else MPDetectTailscaleIPv4(next.self_ip, sizeof next.self_ip);

    NSString *selfHost = MPTsStr(selfDict[@"HostName"]);
    mp_ts_set_cstr(next.self_name, sizeof next.self_name, selfHost.UTF8String);
    mp_ts_trim_trailing_dot(MPTsStr(selfDict[@"DNSName"]), next.self_dns, sizeof next.self_dns);

    NSDictionary *peerMap = MPTsDict(root[@"Peer"]);
    NSMutableArray<NSDictionary *> *peerList = [NSMutableArray arrayWithCapacity:peerMap.count];
    for (id key in peerMap) {
        NSDictionary *p = MPTsDict(peerMap[key]);
        if (p) [peerList addObject:p];
    }
    [peerList sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL oa = [MPTsNum(a[@"Online"]) boolValue];
        BOOL ob = [MPTsNum(b[@"Online"]) boolValue];
        if (oa != ob) return oa ? NSOrderedAscending : NSOrderedDescending;
        NSString *na = MPTsStr(a[@"HostName"]) ?: @"";
        NSString *nb = MPTsStr(b[@"HostName"]) ?: @"";
        return [na caseInsensitiveCompare:nb];
    }];

    uint32_t idx = 0;
    for (NSDictionary *p in peerList) {
        BOOL online = [MPTsNum(p[@"Online"]) boolValue];
        NSString *curAddr = MPTsStr(p[@"CurAddr"]) ?: @"";
        BOOL direct = online && curAddr.length > 0;
        next.total_peers++;
        if (online) {
            next.online_peers++;
            if (direct) next.direct_peers++;
            else next.relay_peers++;
        }
        if (idx >= MP_TS_MAX_PEERS) continue;

        mp_ts_peer_t *slot = &next.peers[idx++];
        slot->valid = true;
        slot->online = online;
        slot->direct = direct;
        NSString *pip = mp_ts_first_ipv4(MPTsArr(p[@"TailscaleIPs"]));
        mp_ts_set_cstr(slot->ip, sizeof slot->ip, pip.UTF8String);
        mp_ts_trim_trailing_dot(MPTsStr(p[@"DNSName"]), slot->dns_name, sizeof slot->dns_name);
        mp_ts_set_cstr(slot->host_name, sizeof slot->host_name, MPTsStr(p[@"HostName"]).UTF8String);
        mp_ts_set_cstr(slot->os, sizeof slot->os, MPTsStr(p[@"OS"]).UTF8String);
        mp_ts_set_cstr(slot->cur_addr, sizeof slot->cur_addr, curAddr.UTF8String);
        mp_ts_set_cstr(slot->relay, sizeof slot->relay, MPTsStr(p[@"Relay"]).UTF8String);
        slot->rx_bytes = MPTsNum(p[@"RxBytes"]).longLongValue;
        slot->tx_bytes = MPTsNum(p[@"TxBytes"]).longLongValue;
    }
    next.peer_count = idx;
    *out = next;
    return YES;
}

static BOOL mp_ts_atomic_write_0600(NSString *path, NSData *data) {
    if (!path.length || !data.length) return NO;
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:@{ NSFilePosixPermissions: @0700 }
                                                    error:NULL];
    /* A unique name: two writers sharing one temporary would publish each other's half-written file. */
    char tmp[PATH_MAX];
    if (snprintf(tmp, sizeof tmp, "%s/.tailscale_cache.XXXXXX", dir.fileSystemRepresentation) >= (int)sizeof tmp) return NO;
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

/* Only our own regular file counts as a cache: not a symlink, a FIFO or somebody else's file. */
static NSDictionary *mp_ts_read_cache(NSString *path, int64_t *savedAt) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return nil;
    struct stat st;
    NSMutableData *raw = nil;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
        st.st_size > 0 && st.st_size <= MP_TS_MAX_JSON_BYTES) {
        raw = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
        size_t got = 0;
        while (got < raw.length) {
            ssize_t n = read(fd, (uint8_t *)raw.mutableBytes + got, raw.length - got);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            got += (size_t)n;
        }
        if (got != raw.length) raw = nil;
        if (savedAt) *savedAt = st.st_mtimespec.tv_sec;
    }
    close(fd);
    return raw ? MPTsDict([NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL]) : nil;
}

static NSString *mp_ts_cli_binary(void) {
    NSArray<NSString *> *cands = @[
        @"/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        @"/opt/homebrew/bin/tailscale",
        @"/usr/local/bin/tailscale",
    ];
    for (NSString *c in cands) {
        if (access(c.fileSystemRepresentation, X_OK) == 0) return c;
    }
    return nil;
}

static int64_t mp_ts_ms_left(struct timespec deadline) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)(deadline.tv_sec - now.tv_sec) * 1000 + (deadline.tv_nsec - now.tv_nsec) / 1000000;
}

static NSData *mp_ts_run_status_json(void) {
    NSString *bin __attribute__((objc_precise_lifetime)) = mp_ts_cli_binary();
    if (!bin) return nil;

    int outPipe[2] = { -1, -1 };
    if (pipe(outPipe) != 0) return nil;
    fcntl(outPipe[0], F_SETFD, FD_CLOEXEC);

    size_t envCount = 0;
    BOOL hasTerm = NO;
    for (char **e = environ; e && *e; e++) {
        if (strncmp(*e, "TERM=", 5) == 0) {
            if ((*e)[5] != '\0') {
                hasTerm = YES;
                envCount++;
            }
        } else {
            envCount++;
        }
    }
    char **envp = calloc(envCount + (hasTerm ? 1 : 2), sizeof(char *));
    if (!envp) { close(outPipe[0]); close(outPipe[1]); return nil; }
    size_t envIdx = 0;
    for (char **e = environ; e && *e; e++) {
        if (strncmp(*e, "TERM=", 5) == 0 && (*e)[5] == '\0') continue;
        envp[envIdx++] = *e;
    }
    if (!hasTerm) envp[envIdx++] = (char *)"TERM=dumb";
    envp[envIdx] = NULL;

    char *argv[] = { (char *)bin.fileSystemRepresentation, "status", "--json", NULL };
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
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

    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &fa, &attr, argv, envp);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    free(envp);
    close(outPipe[1]);
    if (rc != 0) { close(outPipe[0]); return nil; }

    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += MP_TS_CLI_TIMEOUT_MS / 1000;

    NSMutableData *buf = [NSMutableData dataWithCapacity:16384];
    BOOL complete = NO;
    for (;;) {
        int64_t left = mp_ts_ms_left(deadline);
        if (left <= 0) break;
        struct pollfd pfd = { outPipe[0], POLLIN, 0 };
        int pr = poll(&pfd, 1, (int)left);
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) break;
        uint8_t chunk[8192];
        ssize_t n = read(outPipe[0], chunk, sizeof chunk);
        if (n < 0) { if (errno == EINTR || errno == EAGAIN) continue; break; }
        if (n == 0) { complete = YES; break; }
        if (buf.length + (NSUInteger)n > MP_TS_MAX_JSON_BYTES) break;
        [buf appendBytes:chunk length:(NSUInteger)n];
    }
    close(outPipe[0]);
    if (!complete) {
        mp_reap_child_async(pid, 0, nil);
        return nil;
    }
    /* Output from a CLI that then failed is not an answer. The reaper kills it after 2 s, so this wait is short. */
    __block int status = -1;
    dispatch_semaphore_t exited = dispatch_semaphore_create(0);
    mp_reap_child_async(pid, 2000, ^(int s) { status = s; dispatch_semaphore_signal(exited); });
    if (dispatch_semaphore_wait(exited, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) return nil;
    return (WIFEXITED(status) && WEXITSTATUS(status) == 0 && buf.length > 0) ? buf : nil;
}

/* BackendState says whether the mesh carries traffic; a stopped client still prints its old Self and peers. */
static BOOL mp_ts_backend_running(NSDictionary *root) {
    return [MPTsStr(root[@"BackendState"]) isEqualToString:@"Running"];
}

void MPTailscaleApplyStatus(NSDictionary *root, int64_t nowSec, const char *localIP, mp_ts_state_t *state) {
    if (!state) return;
    mp_ts_state_t next;
    if (root && MPTailscaleParseStatusJSON(root, nowSec, &next)) {
        *state = next;
        return;
    }
    /* Keep the names for display. The address goes as soon as the interface does: the HTTP hub binds to it. */
    BOOL stopped = root && !mp_ts_backend_running(root);
    if (stopped || !localIP || !localIP[0]) {
        memset(&next, 0, sizeof next);
        strlcpy(next.self_name, state->self_name, sizeof next.self_name);
        strlcpy(next.self_dns, state->self_dns, sizeof next.self_dns);
        next.updated_at = state->updated_at;
        next.from_cache = state->from_cache;
        mp_ts_set_cstr(next.error_msg, sizeof next.error_msg, stopped ? "Tailscale 未连接" : "Tailscale 状态不可用");
        *state = next;
        return;
    }
    /* The CLI failed while the interface is still up: the last peers are the best answer there is. */
    strlcpy(state->self_ip, localIP, sizeof state->self_ip);
    state->from_cache = true;
    strlcpy(state->error_msg, "Tailscale 状态不可用", sizeof state->error_msg);
}

@implementation MPTailscaleMonitor {
    mp_ts_state_t _s;         /* main-thread snapshot */
    mp_ts_state_t _workerS;   /* serial _queue snapshot */
    dispatch_queue_t _queue;
    int64_t _lastStartAt;     /* _queue only */
}

- (instancetype)init {
    if ((self = [super init])) {
        memset(&_s, 0, sizeof _s);
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _queue = dispatch_queue_create("com.giftedprofessor.macpulse.tailscale", attr);
    }
    return self;
}

- (const mp_ts_state_t *)state { return &_s; }

- (void)notify {
    if (_onUpdate) _onUpdate(&_s);
}

/* _queue only. The one way a snapshot leaves the worker, so main sees them in the order they were made. */
- (void)publishOnQueue:(mp_ts_state_t)next {
    _workerS = next;
    void (^bgCb)(const mp_ts_state_t *) = self.onBackgroundUpdate;
    if (bgCb) bgCb(&next);
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        MPTailscaleMonitor *s = weakSelf;
        if (!s) return;
        s->_s = next;
        [s notify];
    });
}

- (void)loadCachedAsync {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        mp_ts_state_t cached;
        memset(&cached, 0, sizeof cached);
        @autoreleasepool {
            int64_t now = mp_ts_now_sec(), savedAt = 0;
            char local[48];
            if (!MPDetectTailscaleIPv4(local, sizeof local)) local[0] = '\0';
            NSDictionary *root = mp_ts_read_cache(mp_ts_cache_path(), &savedAt);
            if (root && !MPTailscaleParseStatusJSON(root, savedAt < now ? savedAt : now, &cached))
                memset(&cached, 0, sizeof cached);
            cached.from_cache = cached.available;
            /* Names may be old, the address must be one this Mac has right now. */
            cached.available = cached.available && local[0];
            strlcpy(cached.self_ip, local, sizeof cached.self_ip);
        }
        MPTailscaleMonitor *owner = weakSelf;
        if (!owner) return;
        dispatch_async(owner->_queue, ^{
            MPTailscaleMonitor *s = weakSelf;
            /* A live answer that overtook a slow disk read wins. */
            if (s && s->_workerS.last_refresh_at == 0) [s publishOnQueue:cached];
        });
    });
}

- (void)refreshIfStale:(BOOL)force {
    const BOOL forced = force;
    __weak __typeof__(self) weakSelf = self;

    dispatch_async(_queue, ^{
        MPTailscaleMonitor *workerSelf = weakSelf;
        if (!workerSelf) return;

        int64_t now = mp_ts_now_sec();
        int64_t since = now - workerSelf->_lastStartAt;
        if (workerSelf->_lastStartAt > 0 && since >= 0 && since < (forced ? 5 : MP_TS_REFRESH_SEC - 2)) return;
        workerSelf->_lastStartAt = now;

        mp_ts_state_t next = workerSelf->_workerS;
        @autoreleasepool {
            NSData *raw = mp_ts_run_status_json();
            NSDictionary *dict = raw.length ? MPTsDict([NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL]) : nil;
            char local[48];
            if (!MPDetectTailscaleIPv4(local, sizeof local)) local[0] = '\0';
            MPTailscaleApplyStatus(dict, mp_ts_now_sec(), local, &next);
            if (next.available && !next.error_msg[0]) mp_ts_atomic_write_0600(mp_ts_cache_path(), raw);
            else if (!dict && !mp_ts_cli_binary())
                mp_ts_set_cstr(next.error_msg, sizeof next.error_msg, "未安装 Tailscale");
            next.refreshing = false;
            next.last_refresh_at = mp_ts_now_sec();
        }
        [workerSelf publishOnQueue:next];
        malloc_zone_pressure_relief(NULL, 0);
    });
}

@end
