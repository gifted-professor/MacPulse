#import <AppKit/AppKit.h>
#import "MPGracefulQuit.h"
#import "MPProcInspector.h"
#include <errno.h>
#include <libproc.h>
#include <limits.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>

static uint64_t MPStartTime(pid_t pid) {
    struct rusage_info_v6 usage;
    return proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&usage) == 0 ? usage.ri_proc_start_abstime : 0;
}

/* The kernel reports resolved paths. stringByResolvingSymlinksInPath drops /private, and a
 * translocated application lives below /private/var. */
static NSString *MPRealPath(NSString *path) {
    char real[PATH_MAX];
    return path.length && realpath(path.fileSystemRepresentation, real) ? @(real) : path;
}

@implementation MPQuitHost {
    NSMutableDictionary<NSNumber *, NSNumber *> *_started;
}

- (NSArray<NSRunningApplication *> *)instancesOf:(NSString *)bundle {
    NSString *wanted = MPRealPath(bundle);
    NSMutableArray *found = [NSMutableArray array];
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications)
        if (!app.terminated && [MPRealPath(app.bundleURL.path) isEqual:wanted]) [found addObject:app];
    return found;
}

- (BOOL)canQuitBundle:(NSString *)bundle {
    if (![bundle isKindOfClass:NSString.class] || !bundle.isAbsolutePath ||
        ![bundle.pathExtension.lowercaseString isEqual:@"app"] ||
        [bundle.pathComponents containsObject:@".."] ||
        [bundle isEqual:NSBundle.mainBundle.bundlePath]) return NO;
    NSArray *apps = [self instancesOf:bundle];
    for (NSRunningApplication *app in apps) {
        mp_proc_detail_t detail;
        mp_proc_inspect(app.processIdentifier, MPStartTime(app.processIdentifier), &detail);
        if (app.activationPolicy != NSApplicationActivationPolicyRegular || !detail.actionable) return NO;
    }
    return apps.count > 0;
}

- (BOOL)requestQuit:(NSString *)bundle {
    NSArray<NSRunningApplication *> *apps = [self instancesOf:bundle];
    if (apps.count == 0) return YES;
    BOOL sent = NO;
    for (NSRunningApplication *app in apps) sent = [app terminate] || sent;
    return sent;
}

- (NSSet<NSNumber *> *)scanProcessesInBundles:(NSArray<NSString *> *)bundles {
    NSMutableSet<NSNumber *> *found = [NSMutableSet set];
    if (!bundles.count) return found;

    NSMutableArray<NSString *> *prefixes = [NSMutableArray arrayWithCapacity:bundles.count];
    for (NSString *bundle in bundles) {
        if (!bundle.length) continue;
        [prefixes addObject:[MPRealPath(bundle) stringByAppendingString:@"/"]];
    }
    if (!prefixes.count) return found;

    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return found;
    NSMutableData *pids = [NSMutableData dataWithLength:((size_t)count + 256) * sizeof(pid_t)];
    count = proc_listallpids(pids.mutableBytes, (int)pids.length);
    const pid_t *list = pids.bytes;
    if (!_started) _started = [NSMutableDictionary dictionary];

    const NSUInteger prefixCount = prefixes.count;
    const char **prefixCStrs = calloc(prefixCount, sizeof(const char *));
    size_t *prefixLens = calloc(prefixCount, sizeof(size_t));
    if (!prefixCStrs || !prefixLens) {
        free(prefixCStrs);
        free(prefixLens);
        return found;
    }
    for (NSUInteger b = 0; b < prefixCount; b++) {
        prefixCStrs[b] = prefixes[b].fileSystemRepresentation;
        prefixLens[b] = strlen(prefixCStrs[b]);
    }

    for (int i = 0; i < count; i++) {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (list[i] <= 0 || proc_pidpath(list[i], path, sizeof(path)) <= 0) continue;
        BOOL matched = NO;
        for (NSUInteger b = 0; b < prefixCount; b++) {
            if (strncmp(path, prefixCStrs[b], prefixLens[b]) == 0) {
                matched = YES;
                break;
            }
        }
        if (!matched) continue;
        NSNumber *pidNum = @(list[i]);
        [found addObject:pidNum];
        if (!_started[pidNum]) {
            uint64_t start = MPStartTime(list[i]);
            if (start > 0) _started[pidNum] = @(start);
        }
    }
    free(prefixCStrs);
    free(prefixLens);
    return found;
}

- (NSSet<NSNumber *> *)processesInBundle:(NSString *)bundle {
    return bundle.length ? [self scanProcessesInBundles:@[bundle]] : [NSSet set];
}

- (NSSet<NSNumber *> *)processesInBundles:(NSArray<NSString *> *)bundles {
    if (!bundles.count) return [NSSet set];
    if ([self methodForSelector:@selector(processesInBundle:)] !=
        [MPQuitHost instanceMethodForSelector:@selector(processesInBundle:)]) {
        NSMutableSet<NSNumber *> *all = [NSMutableSet set];
        for (NSString *bundle in bundles) [all unionSet:[self processesInBundle:bundle]];
        return all;
    }
    return [self scanProcessesInBundles:bundles];
}

- (BOOL)isAlive:(NSNumber *)pid {
    uint64_t then = _started[pid].unsignedLongLongValue, now = MPStartTime(pid.intValue);
    if (then) return now == then;
    /* Another user's helper hides its start time. Its PID alone has to do. */
    return kill(pid.intValue, 0) == 0 || errno == EPERM;
}
@end

@implementation MPGracefulQuit {
    MPQuitHost *_host;
    NSArray<NSString *> *_bundles;
    NSMutableSet<NSNumber *> *_seen;
    void (^_verify)(void (^)(BOOL));
    void (^_progress)(NSTimeInterval);
    void (^_done)(MPQuitResult);
    NSTimeInterval _deadline;
    NSUInteger _round;             /* outdated timers and replies carry an older number */
    BOOL _checking;
}

- (instancetype)init { return [self initWithHost:nil]; }
- (instancetype)initWithHost:(MPQuitHost *)host {
    if ((self = [super init])) {
        _host = host ?: [MPQuitHost new];
        _interval = 0.4;
        _limit = 10;
    }
    return self;
}
- (void)setInterval:(NSTimeInterval)interval { _interval = MIN(0.5, MAX(0.25, interval)); }
- (void)setLimit:(NSTimeInterval)limit { _limit = MIN(10, MAX(0.25, limit)); }
- (BOOL)running { return _done != nil; }

static NSTimeInterval MPNow(void) { return NSProcessInfo.processInfo.systemUptime; }

- (BOOL)canQuit:(NSArray<NSString *> *)bundles {
    if (![bundles isKindOfClass:NSArray.class] || !bundles.count || bundles.count > 4) return NO;
    for (id bundle in bundles)
        if (![bundle isKindOfClass:NSString.class] || ![_host canQuitBundle:bundle]) return NO;
    return YES;
}

- (void)quit:(NSArray<NSString *> *)bundles verify:(void (^)(void (^)(BOOL)))verify
    progress:(void (^)(NSTimeInterval))progress done:(void (^)(MPQuitResult))done {
    NSAssert(NSThread.isMainThread, @"main thread only");
    /* All of them, or none. Quitting one application would not free the item. */
    if (self.running || ![self canQuit:bundles]) {
        dispatch_async(dispatch_get_main_queue(), ^{ done(MPQuitRefused); });
        return;
    }
    _bundles = [bundles copy];
    _verify = [verify copy];
    _progress = [progress copy];
    _done = [done copy];
    _checking = NO;
    _seen = [NSMutableSet set];
    _deadline = MPNow() + _limit;
    ++_round;
    [_seen unionSet:[_host processesInBundles:bundles]];
    for (NSString *bundle in bundles) {
        if ([_host requestQuit:bundle]) continue;
        [self finish:MPQuitRefused];
        return;
    }
    [self schedule];
}

- (void)schedule {
    NSUInteger round = _round;
    NSTimeInterval wait = MAX(0.01, MIN(_interval, _deadline - MPNow()));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (round == self->_round) [self poll];
    });
}

/* The bundle is listed again each time, since helpers may start late, and processes seen
 * earlier count until they exit even if an update has already replaced their file. */
- (BOOL)stillRunning {
    [_seen unionSet:[_host processesInBundles:_bundles]];
    for (NSNumber *pid in _seen) if ([_host isAlive:pid]) return YES;
    return NO;
}

- (void)poll {
    NSTimeInterval left = _deadline - MPNow();
    if (left <= 0) { [self finish:MPQuitTimedOut]; return; }
    if (_progress) _progress(left);
    if (!self.running) return;
    if (!_checking && ![self stillRunning]) {
        NSUInteger round = _round;
        _checking = YES;
        _verify(^(BOOL idle) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (round != self->_round) return;
                self->_checking = NO;
                /* A relaunch during the check is as good as never having quit. */
                if (idle && MPNow() < self->_deadline && ![self stillRunning]) [self finish:MPQuitReady];
            });
        });
    }
    if (self.running) [self schedule];
}

- (void)finish:(MPQuitResult)result {
    void (^done)(MPQuitResult) = _done;
    ++_round;
    _done = nil;
    _verify = nil;
    _progress = nil;
    _bundles = nil;
    _seen = nil;
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(result); });
}

- (void)cancel { if (self.running) [self finish:MPQuitCancelled]; }
@end
