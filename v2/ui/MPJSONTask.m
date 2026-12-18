#import "MPJSONTask.h"
#import <os/lock.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const NSUInteger kLineLimit = 8 * 1024 * 1024;
static const NSUInteger kDiagnosticLimit = 4096;
/* Longer than smart_disk_scan.py and cockpit.py need to stop their own children. */
static const int64_t kKillDelay = 2500 * NSEC_PER_MSEC;

@interface MPJSONTaskState : NSObject {
@public
    os_unfair_lock lock;
    int cancelReadFD;
    int cancelWriteFD;
    _Atomic bool cancelled;
    _Atomic bool exited;
    _Atomic bool exitLeft;
    BOOL cancelRequested;
    void (^leaveExit)(void);
    dispatch_source_t killTimer;    /* pending SIGKILL, under lock */
}
@end

@implementation MPJSONTaskState

- (instancetype)init {
    if ((self = [super init])) {
        lock = OS_UNFAIR_LOCK_INIT;
        cancelReadFD = -1;
        cancelWriteFD = -1;
        int fds[2];
        if (pipe(fds) == 0) {
            fcntl(fds[0], F_SETFD, FD_CLOEXEC);
            fcntl(fds[1], F_SETFD, FD_CLOEXEC);
            fcntl(fds[0], F_SETFL, O_NONBLOCK);
            fcntl(fds[1], F_SETFL, O_NONBLOCK);
            cancelReadFD = fds[0];
            cancelWriteFD = fds[1];
        }
    }
    return self;
}

- (void)dealloc {
    if (cancelWriteFD >= 0) close(cancelWriteFD);
    if (cancelReadFD >= 0) close(cancelReadFD);
}

@end

static os_unfair_lock g_taskMapLock = OS_UNFAIR_LOCK_INIT;

static NSMapTable<NSTask *, MPJSONTaskState *> *MPTaskStateMap(void) {
    static NSMapTable<NSTask *, MPJSONTaskState *> *map;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality | NSPointerFunctionsWeakMemory
                                    valueOptions:NSPointerFunctionsStrongMemory];
    });
    return map;
}

static BOOL MPIsExecutableRegularFile(const char *path, char *resolvedOut, size_t resolvedCap) {
    if (!path || !path[0]) return NO;
    char resolved[PATH_MAX];
    if (!realpath(path, resolved)) return NO;
    struct stat st;
    if (stat(resolved, &st) != 0) return NO;
    if (!S_ISREG(st.st_mode) || access(resolved, X_OK) != 0) return NO;
    if (resolvedOut && resolvedCap > 0) {
        if (strlcpy(resolvedOut, resolved, resolvedCap) >= resolvedCap) return NO;
    }
    return YES;
}

NSString * _Nullable MPResolvePythonPath(void) {
    static const char *const kHomebrewCandidates[] = {
        "/opt/homebrew/bin/python3",
        "/usr/local/bin/python3",
    };
    for (size_t i = 0; i < sizeof(kHomebrewCandidates) / sizeof(kHomebrewCandidates[0]); ++i) {
        char resolved[PATH_MAX];
        if (MPIsExecutableRegularFile(kHomebrewCandidates[i], resolved, sizeof(resolved))) {
            return [NSString stringWithUTF8String:resolved];
        }
    }
    /* /usr/bin/python3 is an xcrun shim that triggers an interactive CLT install
     * prompt if neither Command Line Tools nor Xcode provides a real binary. */
    static const char *const kSystemPythonBackings[] = {
        "/Library/Developer/CommandLineTools/usr/bin/python3",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
    };
    BOOL hasRealSystemPython = NO;
    for (size_t i = 0; i < sizeof(kSystemPythonBackings) / sizeof(kSystemPythonBackings[0]); ++i) {
        if (MPIsExecutableRegularFile(kSystemPythonBackings[i], NULL, 0)) {
            hasRealSystemPython = YES;
            break;
        }
    }
    if (hasRealSystemPython && MPIsExecutableRegularFile("/usr/bin/python3", NULL, 0)) {
        return @"/usr/bin/python3";
    }
    return nil;
}

static NSString *MPTaskPath(NSDictionary *env) {
    NSString *home = NSHomeDirectory();
    NSString *nvm = env[@"NVM_DIR"];
    if (!nvm.isAbsolutePath) nvm = [home stringByAppendingPathComponent:@".nvm"];
    NSString *versions = [nvm stringByAppendingPathComponent:@"versions/node"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *latest = nil;
    for (NSString *version in [fm contentsOfDirectoryAtPath:versions error:NULL]) {
        if ([version rangeOfString:@"^v[0-9]+[.][0-9]+[.][0-9]+$"
                           options:NSRegularExpressionSearch].location == NSNotFound) continue;
        if (latest && [version compare:latest options:NSNumericSearch] != NSOrderedDescending) continue;
        NSString *node = [[versions stringByAppendingPathComponent:version] stringByAppendingPathComponent:@"bin/node"];
        if ([fm isExecutableFileAtPath:node]) latest = version;
    }
    NSMutableArray *dirs = [NSMutableArray arrayWithObject:[home stringByAppendingPathComponent:@".local/bin"]];
    if (latest) [dirs addObject:[[versions stringByAppendingPathComponent:latest] stringByAppendingPathComponent:@"bin"]];
    [dirs addObjectsFromArray:@[@"/opt/homebrew/bin", @"/usr/local/bin", @"/usr/bin", @"/bin", @"/usr/sbin", @"/sbin"]];
    return [dirs componentsJoinedByString:@":"];
}

static NSString *MPDiagnostic(NSData *bytes) {
    // At most three bytes can belong to an incomplete trailing UTF-8 scalar.
    NSUInteger limit = bytes.length;
    for (NSUInteger trim = 0; trim <= MIN(limit, 3); ++trim) {
        NSString *s = [[NSString alloc] initWithBytes:bytes.bytes length:limit - trim encoding:NSUTF8StringEncoding];
        if (s) return s;
    }
    return nil;
}

static BOOL MPWriteAll(NSFileHandle *handle, NSData *data, int cancelFD, _Atomic bool *cancelled, NSError **errorOut) {
    int fd = handle.fileDescriptor;
    if (fd < 0) return NO;
    fcntl(fd, F_SETNOSIGPIPE, 1);
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger remaining = data.length;
    while (remaining > 0) {
        if (cancelled && atomic_load(cancelled)) return NO;
        struct pollfd pfds[2] = {
            { .fd = fd, .events = POLLOUT },
            { .fd = cancelFD, .events = POLLIN },
        };
        int pr = poll(pfds, cancelFD >= 0 ? 2 : 1, -1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            if (errorOut) *errorOut = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
            return NO;
        }
        if (cancelFD >= 0 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
            return NO;
        }
        if (pfds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
            if (errorOut) *errorOut = [NSError errorWithDomain:NSPOSIXErrorDomain code:EPIPE userInfo:nil];
            return NO;
        }
        if (pfds[0].revents & POLLOUT) {
            ssize_t n = write(fd, bytes, remaining);
            if (n < 0) {
                if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
                if (errorOut) *errorOut = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
                return NO;
            }
            bytes += (NSUInteger)n;
            remaining -= (NSUInteger)n;
        }
    }
    return YES;
}

/* Keep draining even after a parse error. A child may be blocked on either
 * pipe, and process termination does not imply we have read its final line.
 * Wakes immediately via cancelFD when MPCancelJSONTask closes the cancel pipe. */
static BOOL MPDrain(NSFileHandle *handle, int cancelFD, _Atomic bool *cancelled,
                    void (^consume)(const char *, NSUInteger)) {
    int fd = handle.fileDescriptor;
    if (fd < 0) return NO;
    char buffer[16384];
    for (;;) {
        if (cancelled && atomic_load(cancelled)) return NO;
        struct pollfd pfds[2] = {
            { .fd = fd, .events = POLLIN },
            { .fd = cancelFD, .events = POLLIN },
        };
        int pr = poll(pfds, cancelFD >= 0 ? 2 : 1, -1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (cancelFD >= 0 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
            return NO;
        }
        if (cancelled && atomic_load(cancelled)) return NO;
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = read(fd, buffer, sizeof buffer);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return n == 0;
            @autoreleasepool { consume(buffer, (NSUInteger)n); }
        } else if (pfds[0].revents & POLLNVAL) {
            return NO;
        }
    }
}

/* NSTask owns waitpid for its child, so nothing here may reap. The timer checks
 * under the lock that terminationHandler takes to cancel it: once the child is
 * gone, its PID is never signalled again. */
static void MPScheduleKill(NSTask *task, MPJSONTaskState *state, pid_t pid) {
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, kKillDelay),
                              DISPATCH_TIME_FOREVER, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        BOOL running = task.isRunning;
        os_unfair_lock_lock(&state->lock);
        /* Asks again whether it leads a group: a child cancelled during startup may
         * have called setpgrp() since then. */
        if (running && !atomic_load(&state->exited) && killpg(pid, SIGKILL) != 0) kill(pid, SIGKILL);
        state->killTimer = nil;
        os_unfair_lock_unlock(&state->lock);
        dispatch_source_cancel(timer);
    });
    os_unfair_lock_lock(&state->lock);
    BOOL gone = atomic_load(&state->exited);
    if (!gone) state->killTimer = timer;
    os_unfair_lock_unlock(&state->lock);
    if (gone) dispatch_source_cancel(timer);
    dispatch_activate(timer);
}

void MPCancelJSONTask(NSTask * _Nullable task) {
    if (!task) return;
    NSMapTable<NSTask *, MPJSONTaskState *> *map = MPTaskStateMap();
    os_unfair_lock_lock(&g_taskMapLock);
    MPJSONTaskState *state = [map objectForKey:task];
    os_unfair_lock_unlock(&g_taskMapLock);
    if (!state) {       /* finished, or never launched here */
        if (task.isRunning) [task terminate];
        return;
    }

    os_unfair_lock_lock(&state->lock);
    if (state->cancelRequested) {
        os_unfair_lock_unlock(&state->lock);
        return;
    }
    state->cancelRequested = YES;
    atomic_store(&state->cancelled, true);
    int wfd = state->cancelWriteFD;
    state->cancelWriteFD = -1;
    void (^leaveExit)(void) = state->leaveExit;
    state->leaveExit = nil;
    os_unfair_lock_unlock(&state->lock);
    if (wfd >= 0) close(wfd);

    if (!atomic_load(&state->exited) && task.isRunning) {
        pid_t pid = task.processIdentifier;
        if (pid > 1) {
            if (killpg(pid, SIGTERM) != 0) [task terminate];
            MPScheduleKill(task, state, pid);
        }
    }

    if (leaveExit) leaveExit();
}

void MPLaunchJSONTask(NSTask *task, NSDictionary * _Nullable snapshot,
                      void (^ _Nullable event)(NSDictionary *message),
                      void (^finish)(NSDictionary * _Nullable result, NSString * _Nullable problem)) {
    NSPipe *out = [NSPipe pipe], *err = [NSPipe pipe];
    NSPipe *input = snapshot ? [NSPipe pipe] : nil;
    task.standardInput = input ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = out;
    task.standardError = err;
    NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
    [env removeObjectForKey:@"PYTHONPATH"];
    [env removeObjectForKey:@"PYTHONHOME"];
    env[@"PATH"] = MPTaskPath(env);
    env[@"PYTHONUNBUFFERED"] = @"1";
    env[@"PYTHONDONTWRITEBYTECODE"] = @"1";
    task.environment = env;

    MPJSONTaskState *state = [MPJSONTaskState new];
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    void (^leaveExit)(void) = ^{
        if (!atomic_exchange(&state->exitLeft, true)) {
            dispatch_group_leave(group);
        }
    };
    state->leaveExit = leaveExit;
    NSMapTable<NSTask *, MPJSONTaskState *> *map = MPTaskStateMap();
    task.terminationHandler = ^(NSTask *t) {
        os_unfair_lock_lock(&state->lock);
        atomic_store(&state->exited, true);
        dispatch_source_t timer = state->killTimer;
        state->killTimer = nil;
        os_unfair_lock_unlock(&state->lock);
        if (timer) dispatch_source_cancel(timer);
        if (atomic_load(&state->cancelled)) {
            os_unfair_lock_lock(&g_taskMapLock);
            [map removeObjectForKey:t];
            os_unfair_lock_unlock(&g_taskMapLock);
        }
        leaveExit();
    };

    os_unfair_lock_lock(&g_taskMapLock);
    [map setObject:state forKey:task];
    os_unfair_lock_unlock(&g_taskMapLock);

    NSError *launch = nil;
    if (![task launchAndReturnError:&launch]) {
        task.terminationHandler = nil;
        os_unfair_lock_lock(&g_taskMapLock);
        [map removeObjectForKey:task];
        os_unfair_lock_unlock(&g_taskMapLock);
        os_unfair_lock_lock(&state->lock);
        state->leaveExit = nil;
        os_unfair_lock_unlock(&state->lock);
        leaveExit();
        dispatch_async(dispatch_get_main_queue(), ^{ finish(nil, launch.localizedDescription ?: @"无法启动"); });
        return;
    }

    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    __block NSDictionary *result = nil;
    __block NSString *protocolError = nil, *diagnostic = nil, *inputError = nil;
    int cancelReadFD = state->cancelReadFD;
    if (input) dispatch_group_async(group, queue, ^{
        @autoreleasepool {
            NSFileHandle *writer = input.fileHandleForWriting;
            NSError *error = nil;
            NSData *data = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:&error];
            if (!data || !MPWriteAll(writer, data, cancelReadFD, &state->cancelled, &error)) {
                if (!atomic_load(&state->cancelled)) {
                    inputError = error.localizedDescription ?: @"无法传递当前扫描结果";
                }
            }
            [writer closeAndReturnError:NULL];
        }
    });
    dispatch_group_async(group, queue, ^{
        @autoreleasepool {
            NSMutableData *text = [NSMutableData data];
            NSFileHandle *reader = err.fileHandleForReading;
            MPDrain(reader, cancelReadFD, &state->cancelled, ^(const char *b, NSUInteger len) {
                [text appendBytes:b length:MIN(len, kDiagnosticLimit - text.length)];
            });
            [reader closeAndReturnError:NULL];
            diagnostic = MPDiagnostic(text);
        }
    });
    dispatch_group_async(group, queue, ^{
        @autoreleasepool {
            NSMutableData *line = [NSMutableData data];
            void (^decode)(void) = ^{
                if (!line.length || protocolError || atomic_load(&state->cancelled)) return;
                NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
                [line setLength:0];
                if (![obj isKindOfClass:NSDictionary.class] || result) {
                    protocolError = @"扫描引擎返回了无效或重复的数据";
                    return;
                }
                NSString *kind = obj[@"event"];
                if (!kind || [kind isEqual:@"result"]) {
                    NSDictionary *payload = kind ? obj[@"data"] : obj;
                    if ([payload isKindOfClass:NSDictionary.class]) result = payload;
                    else protocolError = @"结果格式错误";
                } else if (event && !atomic_load(&state->cancelled)) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (!atomic_load(&state->cancelled)) event(obj);
                    });
                }
            };
            NSFileHandle *reader = out.fileHandleForReading;
            BOOL ok = MPDrain(reader, cancelReadFD, &state->cancelled, ^(const char *b, NSUInteger len) {
                while (len && !protocolError && !atomic_load(&state->cancelled)) {
                    const char *end = memchr(b, '\n', len);
                    NSUInteger part = end ? (NSUInteger)(end - b) : len;
                    if (line.length + part > kLineLimit) {
                        protocolError = @"引擎返回的单条数据过大";
                        break;
                    }
                    [line appendBytes:b length:part];
                    if (!end) break;
                    decode();
                    len -= part + 1;
                    b = end + 1;
                }
            });
            [reader closeAndReturnError:NULL];
            if (!ok && !atomic_load(&state->cancelled)) protocolError = @"读取扫描引擎输出失败";
            decode();  // tolerate final JSON without a newline
        }
    });
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        /* A cancelled child may still be running. It keeps its state, so that a
         * second cancel is a no-op, until terminationHandler runs. */
        if (atomic_load(&state->exited)) {
            os_unfair_lock_lock(&g_taskMapLock);
            [map removeObjectForKey:task];
            os_unfair_lock_unlock(&g_taskMapLock);
        }
        os_unfair_lock_lock(&state->lock);
        state->leaveExit = nil;
        os_unfair_lock_unlock(&state->lock);

        if (atomic_load(&state->cancelled)) {
            finish(nil, @"已取消");
            return;
        }
        NSString *problem = nil;
        if (task.terminationStatus != 0 || !result || inputError || protocolError) {
            // A child rejecting its input can close stdin before we finish writing.
            NSString *detail = result[@"error"];
            if (![detail isKindOfClass:NSString.class] || !detail.length) detail = diagnostic;
            if (detail.length > 240) {
                NSRange last = [detail rangeOfComposedCharacterSequenceAtIndex:240];
                detail = [detail substringToIndex:last.location];
            }
            problem = detail.length ? detail : (protocolError ?: inputError ?: @"引擎未返回完整结果");
        }
        finish(result, problem);
    });
}
