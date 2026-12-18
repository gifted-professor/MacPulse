/* 算力共享：机主在本机菜单里决定谁能借用这台电脑。
 *
 * 写  ~/.local/session-mesh-compute/compute-sharing.json      机主策略，只有这里会写
 * 读  ~/.local/session-mesh-compute/compute-status.json  SessionMesh 的占用快照
 *
 * 策略缺失、无效、权限过宽或路径里有符号链接时，一律按锁定处理。
 * 这里只改「能不能接新单」，不会结束任何正在运行的任务。
 * Header only and included once (main.m), so existing test targets link unchanged. */
#ifndef MP_COMPUTE_SHARING_H
#define MP_COMPUTE_SHARING_H
#import <AppKit/AppKit.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

NS_ASSUME_NONNULL_BEGIN

#define MP_SHARE_GRANT_SEC       1800
#define MP_SHARE_STALE_SEC       15
#define MP_SHARE_ROOM_SEC        6
#define MP_SHARE_MAX_JOBS        4
#define MP_SHARE_AGENT_JOBS      6
#define MP_SHARE_CPU_JOBS        3
#define MP_SHARE_GPU_JOBS        2
#define MP_SHARE_LIGHT_JOBS      2
#define MP_SHARE_NATIVE_JOBS     3
#define MP_SHARE_MAX_BYTES       1048576
#define MP_SHARE_MAX_PAIRS       256
#define MP_SHARE_MAX_ID_BYTES    512

#pragma mark - Values

/* An exact identifier: never a pattern, never padded, never with invisible characters. */
static inline BOOL MPShareValidID(id _Nullable value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *s = value;
    NSUInteger bytes = [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (!bytes || bytes > MP_SHARE_MAX_ID_BYTES) return NO;
    if ([s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"*?"]].length) return NO;
    if ([s rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].length) return NO;   /* Cc and Cf */
    if ([s rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].length) return NO;
    return [s isEqualToString:[s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
}

/* SessionMesh assigns mb_ followed by the first 12 lowercase UUID hex digits.
 * Do not treat names, aliases or project IDs as trusted principals. */
static inline BOOL MPShareMemberID(id _Nullable value) {
    if (![value isKindOfClass:NSString.class] || [value length] != 15 || ![value hasPrefix:@"mb_"]) return NO;
    for (NSUInteger i = 3; i < 15; i++) {
        unichar c = [value characterAtIndex:i];
        if (!(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f')) return NO;
    }
    return YES;
}

static inline BOOL MPShareNumber(id _Nullable value, double *out) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    *out = [value doubleValue];
    return isfinite(*out) && *out >= 0 && *out < 1e11;
}

static inline BOOL MPShareInteger(id _Nullable value, int64_t *out) {
    double d;
    if (!MPShareNumber(value, &d) || d != floor(d)) return NO;
    *out = (int64_t)d;
    return YES;
}

/* Names come from other people. One line, no control or direction marks, bounded. */
static inline NSString *MPShareLabel(id _Nullable value, NSUInteger limit) {
    if (![value isKindOfClass:NSString.class]) return @"";
    NSMutableCharacterSet *bad = [NSCharacterSet.controlCharacterSet mutableCopy];
    [bad formUnionWithCharacterSet:NSCharacterSet.newlineCharacterSet];
    NSString *s = [[value componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@" "];
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (s.length <= limit) return s;
    NSRange cut = [s rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, limit)];
    return [[s substringWithRange:cut] stringByAppendingString:@"…"];
}

/* This Mac deliberately runs on Los Angeles time; every shown time is Beijing time. */
static inline NSString *MPShareBeijing(double unixSeconds, NSString *format) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    f.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
    f.dateFormat = format;
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:unixSeconds]];
}

static inline NSString *MPShareProfileName(NSString *profile) {
    if ([profile isEqual:@"native"]) return @"本机工具";
    return [profile isEqual:@"gpu"] ? @"GPU 图片预览" : [profile isEqual:@"cpu"] ? @"CPU 图片预览" : @"轻量问答";
}

static inline int MPSharePreviewLimit(NSString *profile) {
    return [profile isEqual:@"gpu"] ? MP_SHARE_GPU_JOBS : MP_SHARE_CPU_JOBS;
}

static inline NSNumber *_Nullable MPShareRoom(id _Nullable raw) {
    int64_t n;
    return MPShareInteger(raw, &n) && n <= 80 ? @(n) : nil;
}

static inline NSString *MPSharePercent(NSNumber *_Nullable value) {
    return value ? [NSString stringWithFormat:@"%@%%", value] : @"未知";
}

#pragma mark - Files

/* Opens home/a/b one component at a time without following links. Only the last
 * directory has to be private; the ones above must not be writable by others. */
static inline int MPShareOpenDir(NSString *home, NSArray<NSString *> *parts, BOOL create, NSString *_Nullable *_Nonnull why) {
    int fd = open(home.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    for (NSUInteger i = 0; fd >= 0 && i < parts.count; ++i) {
        const char *name = parts[i].fileSystemRepresentation;
        BOOL last = i + 1 == parts.count;
        if (create && mkdirat(fd, name, 0700) != 0 && errno != EEXIST) {
            *why = [NSString stringWithFormat:@"无法创建目录 %@：%s", parts[i], strerror(errno)];
            close(fd);
            return -1;
        }
        int next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        int err = errno;
        close(fd);
        errno = err;
        fd = next;
        if (fd < 0) break;
        struct stat st;
        if (fstat(fd, &st) != 0 || st.st_uid != getuid() ||
            (!(create && last) && (st.st_mode & (last ? 077 : 022))) || (create && last && fchmod(fd, 0700) != 0)) {
            *why = [NSString stringWithFormat:@"目录 %@ 的属主或权限不安全", parts[i]];
            close(fd);
            errno = EPERM;
            return -1;
        }
    }
    if (fd < 0) *why = errno == ENOENT ? nil : [NSString stringWithFormat:@"目录不可用或包含符号链接：%s", strerror(errno)];
    return fd;
}

/* nil with *why == nil means the file is simply not there. Checks use the opened file. */
static inline NSData *_Nullable MPShareRead(int dir, NSString *name, NSString *_Nullable *_Nonnull why) {
    *why = nil;
    int fd = openat(dir, name.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        if (errno != ENOENT) *why = errno == ELOOP ? @"文件是符号链接" : [NSString stringWithFormat:@"文件打不开：%s", strerror(errno)];
        return nil;
    }
    struct stat st;
    NSMutableData *raw = nil;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid() || st.st_nlink != 1 || (st.st_mode & 077))
        *why = @"文件的属主、类型或权限不安全（应为 0600）";
    else if (st.st_size <= 0 || st.st_size > MP_SHARE_MAX_BYTES)
        *why = @"文件大小异常";
    else {
        raw = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
        size_t done = 0;
        while (done < raw.length) {
            ssize_t n = read(fd, (char *)raw.mutableBytes + done, raw.length - done);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            done += (size_t)n;
        }
        if (done != raw.length) { raw = nil; *why = @"文件没有读完整"; }
    }
    close(fd);
    return raw;
}

static inline BOOL MPShareReplace(int dir, NSString *name, NSData *data, NSString *_Nullable *_Nonnull why) {
    NSString *temp = [NSString stringWithFormat:@".%@.%@", name, NSUUID.UUID.UUIDString];
    int fd = openat(dir, temp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    BOOL ok = fd >= 0 && fchmod(fd, 0600) == 0;
    size_t done = 0;
    while (ok && done < data.length) {
        ssize_t n = write(fd, (const char *)data.bytes + done, data.length - done);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) ok = NO; else done += (size_t)n;
    }
    ok = ok && fsync(fd) == 0 && renameat(dir, temp.fileSystemRepresentation, dir, name.fileSystemRepresentation) == 0;
    if (!ok) *why = [NSString stringWithFormat:@"写入失败：%s", strerror(errno)];
    if (fd >= 0) close(fd);
    if (!ok) unlinkat(dir, temp.fileSystemRepresentation, 0);
    else fsync(dir);
    return ok;
}

#pragma mark - Policy

@interface MPSharePolicy : NSObject
@property (nonatomic, copy) NSString *mode;                                  /* as stored */
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *allow;
@property (nonatomic, copy, nullable) NSDictionary *temporary;
@property (nonatomic, copy, nullable) NSString *trustedMemberID;
@property (nonatomic, copy, nullable) NSString *problem;                     /* set: rejected, so locked */
@end

@implementation MPSharePolicy
+ (instancetype)locked:(nullable NSString *)problem {
    MPSharePolicy *p = [self new];
    p.mode = @"locked";
    p.allow = @[];
    p.problem = problem;
    return p;
}

+ (nullable NSDictionary *)pairFrom:(id)raw keys:(NSUInteger)count {
    if (![raw isKindOfClass:NSDictionary.class] || [raw count] != count) return nil;
    if (!MPShareValidID(raw[@"member_id"]) || !MPShareValidID(raw[@"project_id"])) return nil;
    return @{ @"member_id": raw[@"member_id"], @"project_id": raw[@"project_id"] };
}

/* Strict on purpose: anything this version does not understand locks the machine. */
+ (instancetype)parse:(NSData *)data {
    id doc = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![doc isKindOfClass:NSDictionary.class]) return [self locked:@"不是有效的 JSON"];
    if (![[NSSet setWithArray:[doc allKeys]] isSubsetOfSet:[NSSet setWithObjects:@"version", @"mode", @"allow", @"temporary", @"trusted_member_id", nil]])
        return [self locked:@"含有不认识的字段"];
    int64_t version, granted, expires;
    if (!MPShareInteger(doc[@"version"], &version) || version != 1) return [self locked:@"版本不支持"];
    NSString *mode = doc[@"mode"];
    if (![@[ @"locked", @"trusted", @"light", @"cpu", @"gpu" ] containsObject:mode ?: (id)NSNull.null]) return [self locked:@"模式无效"];
    if (![doc[@"allow"] isKindOfClass:NSArray.class] || [doc[@"allow"] count] > MP_SHARE_MAX_PAIRS) return [self locked:@"白名单无效"];
    id trusted = doc[@"trusted_member_id"];
    if ([mode isEqual:@"trusted"] ? !MPShareMemberID(trusted) || [doc[@"allow"] count] : trusted != nil)
        return [self locked:@"受信任成员设置无效"];
    NSMutableArray *allow = [NSMutableArray array];
    for (id raw in doc[@"allow"]) {
        NSDictionary *pair = [self pairFrom:raw keys:2];
        if (!pair || [allow containsObject:pair]) return [self locked:@"白名单条目无效或重复"];
        [allow addObject:pair];
    }
    id temp = doc[@"temporary"];
    BOOL heavy = [mode isEqual:@"cpu"] || [mode isEqual:@"gpu"];
    if (heavy != (temp != nil)) return [self locked:@"模式与临时批准不一致"];
    if (temp) {
        NSDictionary *pair = [self pairFrom:temp keys:4];
        if (!pair || ![allow containsObject:pair]) return [self locked:@"临时批准的对象不在白名单"];
        if (!MPShareInteger(temp[@"granted_at"], &granted) || !MPShareInteger(temp[@"expires_at"], &expires) ||
            expires - granted != MP_SHARE_GRANT_SEC) return [self locked:@"临时批准的时效无效"];
    }
    MPSharePolicy *p = [self locked:nil];
    p.mode = mode;
    p.trustedMemberID = trusted;
    p.allow = allow;
    p.temporary = temp;
    return p;
}

- (nullable NSData *)json {
    NSMutableDictionary *doc = [@{ @"version": @1, @"mode": _mode, @"allow": _allow } mutableCopy];
    if (_temporary) doc[@"temporary"] = _temporary;
    if (_trustedMemberID) doc[@"trusted_member_id"] = _trustedMemberID;
    return [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
}

- (BOOL)grantActiveAt:(int64_t)now {
    return _temporary && now >= [_temporary[@"granted_at"] longLongValue] && now < [_temporary[@"expires_at"] longLongValue];
}

/* What new work gets right now. An expired grant falls back to light by itself. */
- (NSString *)effectiveModeAt:(int64_t)now {
    if (_temporary && ![self grantActiveAt:now]) return @"light";
    return _mode;
}

- (void)setPlainMode:(NSString *)mode { _mode = [mode copy]; _temporary = nil; _trustedMemberID = nil; }

- (BOOL)addPair:(NSDictionary *)pair {
    if (![MPSharePolicy pairFrom:pair keys:2] || [_allow containsObject:pair] || _allow.count >= MP_SHARE_MAX_PAIRS) return NO;
    _allow = [_allow arrayByAddingObject:pair];
    return YES;
}

- (void)removePair:(NSDictionary *)pair {
    NSMutableArray *rest = [_allow mutableCopy];
    [rest removeObject:pair];
    _allow = rest;
    if (_temporary && [pair isEqual:@{ @"member_id": _temporary[@"member_id"], @"project_id": _temporary[@"project_id"] }])
        [self setPlainMode:@"light"];
}

- (BOOL)grant:(NSString *)profile to:(NSDictionary *)pair at:(int64_t)now {
    if (![@[ @"cpu", @"gpu" ] containsObject:profile] || ![_allow containsObject:pair]) return NO;
    NSMutableDictionary *temp = [pair mutableCopy];
    temp[@"granted_at"] = @(now);
    temp[@"expires_at"] = @(now + MP_SHARE_GRANT_SEC);
    [self setPlainMode:profile];
    _temporary = temp;
    return YES;
}
@end

#pragma mark - Status

/* What the scheduling fields of a snapshot amount to. Only the first two state a
 * capacity. A damaged Agent snapshot must never pass for an ordinary one. */
typedef NS_ENUM(NSInteger, MPShareScheduling) {
    MPShareSchedulingStandard,                                               /* no member, four jobs */
    MPShareSchedulingAgent,                                                  /* switched on, one valid member, six jobs */
    MPShareSchedulingConflict,                                               /* valid fields that contradict each other */
    MPShareSchedulingMalformed,                                              /* wrong type or a value outside the protocol */
    MPShareSchedulingNoCapacity,                                             /* older v1 snapshot without max_jobs */
};

@interface MPShareStatus : NSObject
@property (nonatomic, copy) NSArray<NSDictionary *> *members, *projects, *holds;
@property (nonatomic, copy) NSString *level, *reason;
@property (nonatomic) double updatedAt;                                      /* 0: never read */
@property (nonatomic) NSInteger maxJobs;                                    /* 0: legacy snapshot */
@property (nonatomic) MPShareScheduling scheduling;
@property (nonatomic, copy, nullable) NSString *schedulingMemberID;
@property (nonatomic, copy, nullable) NSNumber *reservePct, *roomCPU, *roomGPU;
@property (nonatomic, copy, nullable) NSString *problem;
- (BOOL)isLiveAt:(double)now;
- (BOOL)hasCurrentReserveAt:(double)now;
- (BOOL)agentSchedulingFor:(MPSharePolicy *)policy at:(double)now;
- (NSArray<NSDictionary *> *)eligibleMembersAt:(double)now;
@end

@implementation MPShareStatus
+ (instancetype)unavailable:(nullable NSString *)problem {
    MPShareStatus *s = [self new];
    s.members = s.projects = s.holds = @[];
    s.level = @"unknown";
    s.reason = @"";
    s.scheduling = MPShareSchedulingNoCapacity;
    s.problem = problem;
    return s;
}

/* JSON writes "nobody" as null, so null counts as absent. *jobs stays 0 when absent. */
+ (MPShareScheduling)schedulingOf:(NSDictionary *)doc jobs:(int64_t *)jobs {
    id (^field)(NSString *) = ^id(NSString *key) { return doc[key] == NSNull.null ? nil : doc[key]; };
    id flag = field(@"agent_scheduling"), member = field(@"scheduling_member_id"), capacity = field(@"max_jobs");
    BOOL on = flag == (__bridge id)kCFBooleanTrue;
    *jobs = 0;
    if ((flag && !on && flag != (__bridge id)kCFBooleanFalse) || (member && !MPShareMemberID(member)) ||
        (capacity && (!MPShareInteger(capacity, jobs) || (*jobs != MP_SHARE_MAX_JOBS && *jobs != MP_SHARE_AGENT_JOBS))))
        return MPShareSchedulingMalformed;
    if (on && member && *jobs == MP_SHARE_AGENT_JOBS) return MPShareSchedulingAgent;
    if (on || member || *jobs == MP_SHARE_AGENT_JOBS) return MPShareSchedulingConflict;
    return capacity ? MPShareSchedulingStandard : MPShareSchedulingNoCapacity;
}

+ (nullable NSArray *)named:(id)raw {
    if (![raw isKindOfClass:NSArray.class]) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (id item in raw) {
        if (![item isKindOfClass:NSDictionary.class] || !MPShareValidID(item[@"id"])) return nil;
        NSString *name = MPShareLabel(item[@"name"], 40);
        [out addObject:@{ @"id": item[@"id"], @"name": name.length ? name : MPShareLabel(item[@"id"], 40) }];
    }
    return out;
}

/* One bad hold rejects the snapshot: dropping it would show a busy Mac as free. */
+ (instancetype)parse:(NSData *)data {
    id doc = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    int64_t version;
    double updated, since;
    if (![doc isKindOfClass:NSDictionary.class] || !MPShareInteger(doc[@"version"], &version) || version != 1 ||
        !MPShareNumber(doc[@"updated_at"], &updated)) return [self unavailable:@"状态文件格式不符"];
    NSArray *members = [self named:doc[@"members"]], *projects = [self named:doc[@"projects"]];
    if (!members || !projects || ![doc[@"holds"] isKindOfClass:NSArray.class]) return [self unavailable:@"状态文件格式不符"];
    NSMutableArray *holds = [NSMutableArray array];
    for (id h in doc[@"holds"]) {
        if (![h isKindOfClass:NSDictionary.class] || !MPShareValidID(h[@"member_id"]) || !MPShareValidID(h[@"project_id"]) ||
            !MPShareNumber(h[@"since"], &since) || ![@[ @"light", @"cpu", @"gpu", @"native" ] containsObject:h[@"profile"] ?: (id)NSNull.null] ||
            ![@[ @"running", @"unknown" ] containsObject:h[@"state"] ?: (id)NSNull.null]) return [self unavailable:@"占用记录格式不符"];
        [holds addObject:h];
    }
    MPShareStatus *s = [self unavailable:nil];
    s.members = members;
    s.projects = projects;
    s.holds = holds;
    s.updatedAt = updated;
    if ([@[ @"green", @"yellow", @"red" ] containsObject:doc[@"level"] ?: (id)NSNull.null]) s.level = doc[@"level"];
    s.reason = MPShareLabel(doc[@"reason"], 60);
    /* Older v1 snapshots still describe all holds. Do not infer capacity from
     * the count, policy or color; only the scheduler knows work in flight. */
    int64_t maxJobs, reserve;
    s.scheduling = [self schedulingOf:doc jobs:&maxJobs];
    if (s.scheduling == MPShareSchedulingAgent) s.schedulingMemberID = doc[@"scheduling_member_id"];
    if (s.scheduling == MPShareSchedulingAgent || s.scheduling == MPShareSchedulingStandard) {
        s.maxJobs = maxJobs;
        if (MPShareInteger(doc[@"reserve_pct"], &reserve) && (reserve == 20 || reserve == 25 || reserve == 30)) {
            s.reservePct = @(reserve);
            s.roomCPU = MPShareRoom(doc[@"room_cpu"]);
            s.roomGPU = MPShareRoom(doc[@"room_gpu"]);
        }
    }
    return s;
}

- (BOOL)isLiveAt:(double)now { return !_problem && _updatedAt > 0 && fabs(now - _updatedAt) <= MP_SHARE_STALE_SEC; }

- (BOOL)hasCurrentReserveAt:(double)now {
    return [self isLiveAt:now] && now >= _updatedAt && now - _updatedAt <= MP_SHARE_ROOM_SEC &&
           _reservePct != nil && ![_level isEqual:@"unknown"];
}

- (BOOL)agentSchedulingFor:(MPSharePolicy *)policy at:(double)now {
    if (![policy.mode isEqual:@"trusted"] || ![_schedulingMemberID isEqual:policy.trustedMemberID] ||
        ![self hasCurrentReserveAt:now]) return NO;
    for (NSDictionary *member in [self eligibleMembersAt:now])
        if ([_schedulingMemberID isEqual:member[@"id"]]) return YES;
    return NO;
}

- (NSArray<NSDictionary *> *)eligibleMembersAt:(double)now {
    if (![self isLiveAt:now] || now < _updatedAt) return @[];
    NSMutableArray *eligible = [NSMutableArray array];
    NSMutableSet *ids = [NSMutableSet set];
    for (NSDictionary *entry in _members) {
        if (!MPShareMemberID(entry[@"id"])) continue;
        if ([ids containsObject:entry[@"id"]]) return @[];
        [ids addObject:entry[@"id"]];
        [eligible addObject:entry];
    }
    return eligible;
}

+ (nullable NSString *)nameOf:(NSString *)identifier in:(NSArray<NSDictionary *> *)list {
    NSString *name = nil;
    for (NSDictionary *item in list) if ([item[@"id"] isEqual:identifier]) name = item[@"name"];
    if (!name) return nil;
    for (NSDictionary *item in list)                                         /* same name, different id: show the id */
        if ([item[@"name"] isEqual:name] && ![item[@"id"] isEqual:identifier])
            return [NSString stringWithFormat:@"%@（%@）", name, MPShareLabel(identifier, 40)];
    return name;
}
@end

#pragma mark - Store and menus

@interface MPComputeSharing : NSObject <NSMenuDelegate>
@property (nonatomic, copy) NSString *home;                                  /* tests point this elsewhere */
@property (nonatomic, copy) double (^clock)(void);
/* Tests replace these two; the defaults show an alert. */
@property (nonatomic, copy) BOOL (^confirm)(NSString *title, NSString *detail, NSString *button);
@property (nonatomic, copy) void (^report)(NSString *title, NSString *detail);

- (MPSharePolicy *)loadPolicy;
- (MPShareStatus *)loadStatus;
- (BOOL)savePolicy:(MPSharePolicy *)policy error:(NSString *_Nullable *_Nonnull)why;
- (void)appendToMenu:(NSMenu *)menu;                                         /* status bar right-click menu */
- (NSMenu *)widgetMenu;                                                      /* desktop widget right-click menu */
@end

@implementation MPComputeSharing

- (instancetype)init {
    if ((self = [super init])) {
        _home = [NSHomeDirectory() copy];
        _clock = ^{ return NSDate.date.timeIntervalSince1970; };
        _confirm = ^BOOL(NSString *title, NSString *detail, NSString *button) {
            NSAlert *alert = [NSAlert new];
            alert.messageText = title;
            alert.informativeText = detail;
            [alert addButtonWithTitle:button];
            [alert addButtonWithTitle:@"取消"];
            [NSApp activateIgnoringOtherApps:YES];
            return [alert runModal] == NSAlertFirstButtonReturn;
        };
        _report = ^(NSString *title, NSString *detail) {
            NSAlert *alert = [NSAlert new];
            alert.alertStyle = NSAlertStyleWarning;
            alert.messageText = title;
            alert.informativeText = detail;
            [NSApp activateIgnoringOtherApps:YES];
            [alert runModal];
        };
    }
    return self;
}

- (int64_t)now { return (int64_t)floor(_clock()); }

- (MPSharePolicy *)loadPolicy {
    NSString *why = nil;
    int dir = MPShareOpenDir(_home, @[ @".local", @"session-mesh-compute" ], NO, &why);
    if (dir < 0) return [MPSharePolicy locked:why];
    NSData *raw = MPShareRead(dir, @"compute-sharing.json", &why);
    close(dir);
    return raw ? [MPSharePolicy parse:raw] : [MPSharePolicy locked:why];
}

- (MPShareStatus *)loadStatus {
    NSString *why = nil;
    int dir = MPShareOpenDir(_home, @[ @".local", @"session-mesh-compute" ], NO, &why);
    if (dir < 0) return [MPShareStatus unavailable:why];
    NSData *raw = MPShareRead(dir, @"compute-status.json", &why);
    close(dir);
    return raw ? [MPShareStatus parse:raw] : [MPShareStatus unavailable:why];
}

- (BOOL)savePolicy:(MPSharePolicy *)policy error:(NSString *_Nullable *_Nonnull)why {
    *why = nil;
    if (policy.temporary && ![policy grantActiveAt:[self now]]) [policy setPlainMode:@"light"];
    NSData *data = policy.json;
    MPSharePolicy *check = data ? [MPSharePolicy parse:data] : nil;
    if (!check || check.problem) { *why = check.problem ?: @"无法生成策略"; return NO; }
    int dir = MPShareOpenDir(_home, @[ @".local", @"session-mesh-compute" ], YES, why);
    if (dir < 0) { if (!*why) *why = @"策略目录不可用"; return NO; }
    /* Keep a rejected file beside the new one: it may hold a whitelist worth recovering. */
    NSString *old = nil;
    NSData *raw = MPShareRead(dir, @"compute-sharing.json", &old);
    if (old || (raw && [MPSharePolicy parse:raw].problem))
        renameat(dir, "compute-sharing.json", dir, "compute-sharing.json.rejected");
    BOOL ok = MPShareReplace(dir, @"compute-sharing.json", data, why);
    if (ok && ![MPShareRead(dir, @"compute-sharing.json", why) isEqual:data]) {
        ok = NO;
        if (!*why) *why = @"写入后读回的内容不一致";
    }
    close(dir);
    return ok;
}

/* Every change starts from what is on disk now, not from what the menu showed. */
- (BOOL)change:(NSString *)failure with:(BOOL (^)(MPSharePolicy *policy))edit {
    MPSharePolicy *policy = [self loadPolicy];
    NSString *why = nil;
    if (!edit(policy)) why = @"白名单刚刚有变化，请重新打开菜单再试。";
    else if ([self savePolicy:policy error:&why]) return YES;
    _report(failure, why ?: @"未知原因");
    return NO;
}

#pragma mark Menu building

- (NSMenuItem *)add:(NSString *)title to:(NSMenu *)menu action:(nullable SEL)action value:(nullable id)value {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = action ? self : nil;
    item.enabled = action != NULL;
    item.representedObject = value;
    [menu addItem:item];
    return item;
}

- (NSMenu *)submenu:(NSString *)title of:(NSMenu *)menu {
    NSMenu *sub = [[NSMenu alloc] initWithTitle:title];
    sub.autoenablesItems = NO;
    [self add:title to:menu action:NULL value:nil].enabled = YES;
    menu.itemArray.lastObject.submenu = sub;
    return sub;
}

- (NSString *)pairTitle:(NSDictionary *)pair status:(MPShareStatus *)status {
    NSString *member = [MPShareStatus nameOf:pair[@"member_id"] in:status.members] ?: MPShareLabel(pair[@"member_id"], 40);
    NSString *project = [MPShareStatus nameOf:pair[@"project_id"] in:status.projects] ?: MPShareLabel(pair[@"project_id"], 40);
    return [NSString stringWithFormat:@"%@ · %@", member, project];
}

- (NSString *)headline:(MPSharePolicy *)policy status:(MPShareStatus *)status {
    int64_t now = [self now];
    NSString *mode = [policy effectiveModeAt:now];
    if ([mode isEqual:@"locked"]) return @"算力共享：已锁定";
    if ([mode isEqual:@"trusted"]) {
        NSString *name = [MPShareStatus nameOf:policy.trustedMemberID in:[status eligibleMembersAt:_clock()]];
        return name ? [NSString stringWithFormat:@"算力共享：仅%@可调用本机工具", name] : @"算力共享：受信任成员未确认";
    }
    if ([mode isEqual:@"light"]) return policy.allow.count ? @"算力共享：仅轻任务" : @"算力共享：仅轻任务（白名单为空）";
    return [NSString stringWithFormat:@"算力共享：临时 %@，%@ 失效（北京时间）", mode.uppercaseString,
            MPShareBeijing([policy.temporary[@"expires_at"] doubleValue], @"HH:mm")];
}

- (void)appendToMenu:(NSMenu *)menu {
    MPSharePolicy *policy = [self loadPolicy];
    MPShareStatus *status = [self loadStatus];
    NSMenu *sub = [self submenu:[self headline:policy status:status] of:menu];
    [self fill:sub policy:policy status:status];
    /* A sibling, so stopping takes one click. */
    if (![[policy effectiveModeAt:[self now]] isEqual:@"locked"])
        [self add:@"停止新外借" to:menu action:@selector(stopSharing:) value:nil];
}

- (NSMenu *)widgetMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"算力共享"];
    menu.autoenablesItems = NO;
    menu.delegate = self;
    return menu;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    [self appendToMenu:menu];
}

- (void)fill:(NSMenu *)menu policy:(MPSharePolicy *)policy status:(MPShareStatus *)status {
    int64_t now = [self now];
    BOOL live = [status isLiveAt:_clock()];
    NSString *mode = [policy effectiveModeAt:now];

    if (policy.problem) [self add:[@"策略文件无效，已按锁定处理：" stringByAppendingString:policy.problem] to:menu action:NULL value:nil];
    BOOL autonomous = [status agentSchedulingFor:policy at:_clock()];
    BOOL broken = status.scheduling == MPShareSchedulingConflict || status.scheduling == MPShareSchedulingMalformed;
    BOOL pending = broken || (status.scheduling == MPShareSchedulingAgent && !autonomous);
    if (autonomous) {
        [self add:[NSString stringWithFormat:@"本机工具由 Agent 自主调度 · 总外借最多 %ld 单", (long)status.maxJobs]
               to:menu action:NULL value:nil];
        [self add:[NSString stringWithFormat:@"建议为机主预留 CPU 和 GPU 各 %@%%", status.reservePct] to:menu action:NULL value:nil];
        [self add:[NSString stringWithFormat:@"参考余量 · CPU %@ · GPU %@",
                   MPSharePercent(status.roomCPU), MPSharePercent(status.roomGPU)] to:menu action:NULL value:nil];
        [self add:@"黄灯不限制本机工具，CPU 或 GPU 繁忙时由 Agent 判断" to:menu action:NULL value:nil];
        [self add:@"严重告警或负载数据过期时暂停接单" to:menu action:NULL value:nil];
    } else if (pending && [mode isEqual:@"trusted"]) {
        if (broken) [self add:[self brokenSchedulingNote:status] to:menu action:NULL value:nil];
        [self add:@"等待匹配的调度状态，负载数据过期时暂停接单" to:menu action:NULL value:nil];
    } else if (broken) {
        [self add:[self brokenSchedulingNote:status] to:menu action:NULL value:nil];
        [self add:@"当前机主预留和理论余量未知" to:menu action:NULL value:nil];
    } else {
        [self fillStandardLimits:menu status:status mode:mode];
    }
    [self add:[NSString stringWithFormat:@"独立问答最多 %d 单，每人 1 单，使用本机 Claude 额度",
               MP_SHARE_LIGHT_JOBS] to:menu action:NULL value:nil];
    if ([policy grantActiveAt:now]) {
        [self add:[@"临时批准给：" stringByAppendingString:[self pairTitle:policy.temporary status:status]] to:menu action:NULL value:nil];
        [self add:[NSString stringWithFormat:@"%@（北京时间）失效，之后仅接轻任务",
                   MPShareBeijing([policy.temporary[@"expires_at"] doubleValue], @"M月d日 HH:mm")] to:menu action:NULL value:nil];
    }
    [menu addItem:NSMenuItem.separatorItem];
    [self fillControls:menu policy:policy status:status live:live];
    [menu addItem:NSMenuItem.separatorItem];
    [self fillUsage:menu status:status live:live showLimits:!pending];
}

- (NSString *)brokenSchedulingNote:(MPShareStatus *)status {
    return status.scheduling == MPShareSchedulingConflict ? @"调度状态互相矛盾，外借上限未确认" : @"调度状态格式不符，外借上限未确认";
}

- (void)fillStandardLimits:(NSMenu *)menu status:(MPShareStatus *)status mode:(NSString *)mode {
    if (status.scheduling == MPShareSchedulingStandard && [status hasCurrentReserveAt:_clock()]) {
        [self add:[NSString stringWithFormat:@"机主预留 · CPU 和 GPU 各 %@%%", status.reservePct] to:menu action:NULL value:nil];
        [self add:[NSString stringWithFormat:@"理论余量 · CPU %@ · GPU %@",
                   MPSharePercent(status.roomCPU), MPSharePercent(status.roomGPU)] to:menu action:NULL value:nil];
    } else {
        [self add:@"当前机主预留和理论余量未知" to:menu action:NULL value:nil];
    }
    [self add:@"持续空闲时预留 20%，平时 25%，忙时 30%" to:menu action:NULL value:nil];
    [self add:[mode isEqual:@"locked"] ? @"已锁定，即使有余量也不接新单"
              : @"扣除预留和在途任务后估算能否开工，实际占用可能更高" to:menu action:NULL value:nil];
    [self add:[NSString stringWithFormat:@"最多同时 %d 单 · CPU 预览最多 %d 单 · GPU 预览最多 %d 单",
               MP_SHARE_MAX_JOBS, MP_SHARE_CPU_JOBS, MP_SHARE_GPU_JOBS] to:menu action:NULL value:nil];
    [self add:[NSString stringWithFormat:@"本机工具最多 %d 单，计入总数", MP_SHARE_NATIVE_JOBS] to:menu action:NULL value:nil];
}

- (void)fillControls:(NSMenu *)menu policy:(MPSharePolicy *)policy status:(MPShareStatus *)status live:(BOOL)live {
    int64_t now = [self now];
    NSString *mode = [policy effectiveModeAt:now];
    [self add:@"锁定，停止新外借" to:menu action:@selector(stopSharing:) value:nil].state = [mode isEqual:@"locked"];
    BOOL trusted = [mode isEqual:@"trusted"];
    NSMenu *choices = [self submenu:@"仅允许一名受信任成员调用本机工具" of:menu];
    NSArray *eligible = [status eligibleMembersAt:_clock()];
    for (NSDictionary *member in eligible) {
        NSString *title = [NSString stringWithFormat:@"%@（%@）", member[@"name"], member[@"id"]];
        NSMenuItem *item = [self add:title to:choices action:@selector(trustMember:) value:member];
        item.state = [member[@"id"] isEqual:policy.trustedMemberID];
    }
    if (!eligible.count) [self add:@"当前没有可确认的有效成员" to:choices action:NULL value:nil];
    if (trusted) {
        NSString *name = [MPShareStatus nameOf:policy.trustedMemberID in:eligible];
        [self add:[NSString stringWithFormat:@"受信任成员 · %@ · %@", name ?: @"成员未确认", policy.trustedMemberID]
               to:menu action:NULL value:nil];
        [self add:@"仅该成员按 SessionMesh 已有权限调用，无需逐个项目授权" to:menu action:NULL value:nil];
        [self add:@"更换成员或切回仅轻任务会移除当前授权" to:menu action:NULL value:nil];
    }
    [self add:@"仅轻任务" to:menu action:@selector(allowLight:) value:nil].state = [mode isEqual:@"light"];
    NSMenu *grants = [self submenu:@"临时批准 30 分钟" of:menu];
    /* Revoking, locking and stepping down work offline. Granting more does not. */
    if (!live && policy.allow.count) [self add:@"SessionMesh 连接不可用，暂不能新批准" to:grants action:NULL value:nil];
    for (NSDictionary *pair in policy.allow) {
        BOOL gone = live && ![MPShareStatus nameOf:pair[@"member_id"] in:status.members];
        NSString *title = [self pairTitle:pair status:status];
        NSMenu *kinds = [self submenu:gone ? [title stringByAppendingString:@"（成员已失效）"] : title of:grants];
        for (NSString *profile in @[ @"cpu", @"gpu" ]) {
            NSString *label = [NSString stringWithFormat:@"%@（最多 %d 单）", MPShareProfileName(profile), MPSharePreviewLimit(profile)];
            NSMenuItem *item = [self add:label to:kinds action:@selector(grantTemporary:) value:@{ @"pair": pair, @"profile": profile }];
            item.enabled = live && !gone;
            NSDictionary *t = [policy grantActiveAt:now] ? policy.temporary : nil;
            item.state = t && [mode isEqual:profile] && [t[@"member_id"] isEqual:pair[@"member_id"]] && [t[@"project_id"] isEqual:pair[@"project_id"]];
        }
    }
    if (!policy.allow.count) [self add:trusted ? @"请先锁定或切回仅轻任务，再添加成员与项目" : @"请先添加成员与项目"
                                     to:grants action:NULL value:nil];

    NSMenu *list = [self submenu:[NSString stringWithFormat:@"白名单（%lu）", (unsigned long)policy.allow.count] of:menu];
    for (NSDictionary *pair in policy.allow) {
        NSMenu *entry = [self submenu:[self pairTitle:pair status:status] of:list];
        [self add:[@"成员 ID：" stringByAppendingString:pair[@"member_id"]] to:entry action:NULL value:nil];
        [self add:[@"项目 ID：" stringByAppendingString:pair[@"project_id"]] to:entry action:NULL value:nil];
        [self add:@"移出白名单" to:entry action:@selector(removeAllowed:) value:pair];
    }
    if (policy.allow.count) [list addItem:NSMenuItem.separatorItem];
    if (trusted) [self add:@"请先锁定或切回仅轻任务" to:list action:NULL value:nil];
    else [self add:@"添加成员与项目…" to:list action:@selector(addAllowed:) value:nil];
}

- (void)fillUsage:(NSMenu *)menu status:(MPShareStatus *)status live:(BOOL)live showLimits:(BOOL)showLimits {
    NSUInteger cpu = 0, gpu = 0, native = 0, light = 0;
    for (NSDictionary *h in status.holds) {
        if ([h[@"profile"] isEqual:@"gpu"]) ++gpu;
        if ([h[@"profile"] isEqual:@"cpu"]) ++cpu;
        if ([h[@"profile"] isEqual:@"native"]) ++native;
        if ([h[@"profile"] isEqual:@"light"]) ++light;
    }
    if (!live) {
        [self add:@"SessionMesh 服务连接不可用，当前占用未知" to:menu action:NULL value:nil];
        if (status.problem) [self add:status.problem to:menu action:NULL value:nil];
        if (status.holds.count) [self add:@"最后一次记录的占用：" to:menu action:NULL value:nil];
    } else {
        NSString *limit = showLimits && status.maxJobs ? [NSString stringWithFormat:@" / %ld", (long)status.maxJobs] : @"";
        [self add:status.holds.count ? [NSString stringWithFormat:@"正在外借 %lu%@ 单 · CPU %lu · GPU %lu · 问答 %lu · 本机工具 %lu",
                                        (unsigned long)status.holds.count, limit, (unsigned long)cpu, (unsigned long)gpu,
                                        (unsigned long)light, (unsigned long)native] : @"当前没有外借任务" to:menu action:NULL value:nil];
    }
    for (NSDictionary *h in status.holds) {
        long minutes = (long)MAX(0, (_clock() - [h[@"since"] doubleValue]) / 60);
        NSString *state = live && [h[@"state"] isEqual:@"running"] ? [NSString stringWithFormat:@"已运行 %ld 分钟", minutes] : @"状态待核实，仍算占用";
        NSMenuItem *item = [self add:[NSString stringWithFormat:@"%@ · %@ · %@", [self pairTitle:h status:status],
                                      MPShareProfileName(h[@"profile"]), state] to:menu action:NULL value:nil];
        item.indentationLevel = 1;
    }
    if (live && showLimits) {
        NSString *level = @{ @"green": @"正常", @"yellow": @"偏高", @"red": @"过高" }[status.level] ?: @"未知";
        [self add:[NSString stringWithFormat:@"本机负载：%@%@%@", level, status.reason.length ? @"，" : @"", status.reason] to:menu action:NULL value:nil];
    }
    if (status.updatedAt > 0)
        [self add:[NSString stringWithFormat:@"更新于 %@（北京时间）", MPShareBeijing(status.updatedAt, live ? @"HH:mm:ss" : @"M月d日 HH:mm:ss")]
               to:menu action:NULL value:nil];
}

#pragma mark Actions

- (void)stopSharing:(nullable id)sender {
    [self change:@"停止外借没有生效" with:^BOOL(MPSharePolicy *p) { [p setPlainMode:@"locked"]; return YES; }];
}

- (void)trustMember:(NSMenuItem *)sender {
    NSDictionary *member = sender.representedObject;
    MPShareStatus *status = [self loadStatus];
    if (![[status eligibleMembersAt:_clock()] containsObject:member]) {
        _report(@"未更改授权", @"成员资料已变化或过期，请重新打开菜单选择有效成员。");
        return;
    }
    BOOL autonomous = [status.schedulingMemberID isEqual:member[@"id"]] &&
                      [status agentSchedulingFor:[self loadPolicy] at:_clock()];
    NSString *limits = autonomous
        ? [NSString stringWithFormat:@"其 Agent 可查看实时负载并自主调度本机工具。总外借最多 %ld 单，建议为机主预留 CPU 和 GPU 各 20%%–30%%。严重告警或负载数据过期时暂停接单。", (long)status.maxJobs]
        : [NSString stringWithFormat:@"最多同时外借 %d 单，其中本机工具最多 %d 单。按估算余量开工，机主预留 CPU 和 GPU 各 20%%–30%%。", MP_SHARE_MAX_JOBS, MP_SHARE_NATIVE_JOBS];
    NSString *detail = [NSString stringWithFormat:
        @"成员姓名：%@\n成员 ID：%@\n\n仅此人可按 SessionMesh 已有权限启动本机 Codex、Claude 和 Antigravity，使用原生工具。"
         @"这些工具可执行命令、读取和修改本机账户可访问的文件，也可能消耗模型额度。\n\n"
         @"图片预览和轻量问答也仅限此人，无需逐个项目授权。确认后将移除原受信任成员、清空白名单并取消临时批准。已在跑的任务会继续。"
         @"新授权持续有效，直到你停止新外借、更换成员或切换模式。\n\n%@",
        member[@"name"], member[@"id"], limits];
    if (!_confirm(@"只允许这名成员调用本机工具？", detail, @"仅授权此人")) return;
    if (![[[self loadStatus] eligibleMembersAt:_clock()] containsObject:member]) {
        _report(@"未更改授权", @"确认期间成员资料已变化或过期，请重新打开菜单。");
        return;
    }
    [self change:@"没有更改受信任成员" with:^BOOL(MPSharePolicy *p) {
        [p setPlainMode:@"trusted"];
        p.trustedMemberID = member[@"id"];
        p.allow = @[];
        return YES;
    }];
}

- (void)allowLight:(nullable id)sender {
    [self change:@"没有切换到仅轻任务" with:^BOOL(MPSharePolicy *p) { [p setPlainMode:@"light"]; return YES; }];
}

/* Granting more needs a live member list that still names this member. */
- (BOOL)canGrant:(NSDictionary *)pair {
    MPShareStatus *status = [self loadStatus];
    return [status isLiveAt:_clock()] && [MPShareStatus nameOf:pair[@"member_id"] in:status.members];
}

- (void)grantTemporary:(NSMenuItem *)sender {
    NSDictionary *pair = sender.representedObject[@"pair"];
    NSString *profile = sender.representedObject[@"profile"];
    if (![self canGrant:pair]) {
        _report(@"临时批准没有生效", @"SessionMesh 连接不可用，或该成员已失效。连接恢复后请重新打开菜单。");
        return;
    }
    NSString *detail = [NSString stringWithFormat:
        @"%@\n成员 ID：%@\n项目 ID：%@\n\n本机为你预留 CPU 和 GPU 各 20%%–30%%，按估算余量开工。最多同时外借 %d 单，其中%@最多 %d 单。"
         @"\n批准约在 %@（北京时间）失效。白名单成员仍可使用轻量问答，到期后只接受问答。已在跑的任务会继续。",
        [self pairTitle:pair status:[self loadStatus]], pair[@"member_id"], pair[@"project_id"],
        MP_SHARE_MAX_JOBS, MPShareProfileName(profile), MPSharePreviewLimit(profile),
        MPShareBeijing(_clock() + MP_SHARE_GRANT_SEC, @"M月d日 HH:mm")];
    if (!_confirm([NSString stringWithFormat:@"临时批准%@ 30 分钟？", MPShareProfileName(profile)], detail, @"批准 30 分钟")) return;
    if (![self canGrant:pair]) {
        _report(@"临时批准没有生效", @"确认期间连接中断或该成员已失效，请重新打开菜单。");
        return;
    }
    [self change:@"临时批准没有生效" with:^BOOL(MPSharePolicy *p) { return [p grant:profile to:pair at:[self now]]; }];
}

- (void)removeAllowed:(NSMenuItem *)sender {
    NSDictionary *pair = sender.representedObject;
    [self change:@"没有移出白名单" with:^BOOL(MPSharePolicy *p) { [p removePair:pair]; return YES; }];
}

- (BOOL)allowMember:(NSString *)member project:(NSString *)project {
    if (!MPShareValidID(member) || !MPShareValidID(project)) {
        _report(@"没有添加", @"请选择成员，并选择或填写一个完整的项目 ID。不支持通配符。");
        return NO;
    }
    NSDictionary *pair = @{ @"member_id": member, @"project_id": project };
    return [self change:@"没有添加" with:^BOOL(MPSharePolicy *p) { return [p.allow containsObject:pair] || [p addPair:pair]; }];
}

- (void)addAllowed:(nullable id)sender {
    MPShareStatus *status = [self loadStatus];
    if (![status isLiveAt:_clock()] || !status.members.count) {
        _report(@"暂时无法添加", @"SessionMesh 服务连接不可用，或还没有有效成员。连接恢复后再添加。");
        return;
    }
    NSPopUpButton *members = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 106, 360, 26) pullsDown:NO];
    NSPopUpButton *projects = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 54, 360, 26) pullsDown:NO];
    NSTextField *exact = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 4, 360, 24)];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"允许谁的哪个项目借用本机？";
    alert.informativeText = @"白名单仅在轻任务或临时批准模式下生效。添加不会改变当前模式，锁定时仍不接单。";
    alert.accessoryView = [self formFor:status members:members projects:projects exact:exact];
    [alert addButtonWithTitle:@"添加"];
    [alert addButtonWithTitle:@"取消"];
    [NSApp activateIgnoringOtherApps:YES];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *typed = [exact.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    [self allowMember:members.selectedItem.representedObject ?: @"" project:typed.length ? typed : (projects.selectedItem.representedObject ?: @"")];
}

- (NSView *)formFor:(MPShareStatus *)status members:(NSPopUpButton *)members projects:(NSPopUpButton *)projects exact:(NSTextField *)exact {
    members.accessibilityLabel = @"成员";
    projects.accessibilityLabel = @"项目";
    exact.accessibilityLabel = @"精确项目 ID";
    /* NSMenu keeps equal titles apart; addItemWithTitle: on the button would merge them. */
    void (^load)(NSPopUpButton *, NSArray *) = ^(NSPopUpButton *button, NSArray *items) {
        for (NSDictionary *item in items) {
            NSString *title = [item[@"name"] isEqual:item[@"id"]] ? item[@"name"]
                : [NSString stringWithFormat:@"%@（%@）", item[@"name"], MPShareLabel(item[@"id"], 40)];
            [button.menu addItemWithTitle:title action:NULL keyEquivalent:@""].representedObject = item[@"id"];
        }
    };
    load(members, status.members);
    load(projects, status.projects);
    if (!status.projects.count) { [projects.menu addItemWithTitle:@"没有已知的本机项目" action:NULL keyEquivalent:@""]; projects.enabled = NO; }
    NSView *form = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 152)];
    NSArray *labels = @[ @"成员", @"本机项目", @"或填写精确项目 ID（填写后以此为准）" ];
    for (NSUInteger i = 0; i < labels.count; ++i) {
        NSTextField *label = [NSTextField labelWithString:labels[i]];
        label.frame = NSMakeRect(0, 133 - 52.0 * (CGFloat)i + (i == 2 ? 2 : 0), 360, 17);
        [form addSubview:label];
    }
    for (NSView *view in @[ members, projects, exact ]) [form addSubview:view];
    return form;
}
@end

NS_ASSUME_NONNULL_END
#endif
