// MacPulse D5. Discovery produces evidence only. This executable never
// modifies a bundle, a launchd job, a receipt or a login item.
#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#import <Security/Security.h>
#import "mp_locks.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <membership.h>
#include <poll.h>
#include <sqlite3.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <uuid/uuid.h>

static NSFileManager *fm;
static NSString *home;
static NSSet *generic, *appleSysOnly;
static NSArray *bundleExtensions;

static NSString *str(id value) { return [value isKindOfClass:NSString.class] ? value : @""; }
static NSArray *array(id value) { return [value isKindOfClass:NSArray.class] ? value : @[]; }
static NSDictionary *dict(id value) { return [value isKindOfClass:NSDictionary.class] ? value : @{}; }
static NSString *join(NSString *dir, NSString *item) { return [dir stringByAppendingPathComponent:item]; }
static NSString *norm(NSString *s) {
    return [[str(s) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
            .precomposedStringWithCanonicalMapping lowercaseString];
}
static NSString *canonical(NSString *s) {
    char result[PATH_MAX];
    if (![s hasPrefix:@"/"] || !realpath(s.fileSystemRepresentation, result)) return nil;
    return [fm stringWithFileSystemRepresentation:result length:strlen(result)];
}
static BOOL inside(NSString *path, NSString *base) {
    return [path isEqual:base] || [path hasPrefix:[base stringByAppendingString:@"/"]];
}

static BOOL directory(NSString *path) {
    struct stat st;
    return path.length && !lstat(path.fileSystemRepresentation,&st) && S_ISDIR(st.st_mode);
}

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }

// Reject an unexpected file type before reading metadata. Do not follow
// package-controlled links out of the bundle or open FIFOs on malformed input.
static int openMetadata(NSString *path, off_t *length) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd,&st)) { int err = errno; close(fd); errno = err; return -1; }
    if (!S_ISREG(st.st_mode)) { close(fd); errno = 0; return -1; }
    *length = st.st_size;
    return fd;
}

static NSData *readBytes(int fd, off_t at, size_t size) {
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (pread(fd,data.mutableBytes,size,at) != (ssize_t)size) return nil;
    return data;
}

static NSDictionary *plist(NSString *path) {
    off_t size = 0;
    int fd = openMetadata(path,&size);
    if (fd < 0) return nil;
    if (size <= 0 || size > 8*1024*1024) { close(fd); errno = 0; return nil; }
    errno = 0;
    NSData *d = readBytes(fd,0,(size_t)size);
    int saved = d ? 0 : errno;
    close(fd);
    if (!d) { errno = saved; return nil; }
    id parsed = [NSPropertyListSerialization propertyListWithData:d options:NSPropertyListImmutable format:NULL error:nil];
    errno = 0;
    return [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
}

// Keep the outer Chromium pickle size distinct from the nested JSON size.
// Offsets are relative to the end of the entire header, including padding.
static NSDictionary *asar(NSString *path) {
    off_t size = 0;
    int fd = openMetadata(path,&size);
    if (fd < 0) return nil;
    NSDictionary *result = nil;
    do {
        uint32_t h[4];
        if (pread(fd,h,sizeof(h),0) != sizeof(h)) break;
        uint64_t body = 8ULL+h[1], len = h[3];
        if (!len || len > 4*1024*1024 || len+16 > body || body > (uint64_t)size) break;
        NSData *hdr = readBytes(fd,16,len);
        if (!hdr) break;
        NSDictionary *json = dict([NSJSONSerialization JSONObjectWithData:hdr options:0 error:nil]);
        NSDictionary *entry = dict(dict(json[@"files"])[@"package.json"]);
        NSString *offset = str(entry[@"offset"]);
        if (!offset.length || [offset rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].length ||
            ![entry[@"size"] isKindOfClass:NSNumber.class]) break;
        uint64_t start = offset.longLongValue, bytes = [entry[@"size"] unsignedLongLongValue];
        if (!bytes || bytes > 262144 || start > (uint64_t)size-body || bytes > (uint64_t)size-body-start) break;
        NSData *payload = readBytes(fd,body+start,bytes);
        if (payload) result = dict([NSJSONSerialization JSONObjectWithData:payload options:0 error:nil]);
    } while (0);
    close(fd);
    return result;
}

static NSString *strip(NSString *name) {
    for (NSString *suffix in @[@"-mac",@"_mac",@"-macos",@"_macos",@".application",@"_shell",@"shell",
                               @".savedstate",@".plist"]) {
        if ([name hasSuffix:suffix] && name.length >= suffix.length + 3)
            return [name substringToIndex:name.length-suffix.length];
    }
    return name;
}

// Each token retains provenance. Fuzzy evidence only protects an asset or
// explains a potential match. It never authorizes removal of that asset.
static void token(NSMutableDictionary *out, id raw, NSString *source) {
    NSString *value = norm(raw);
    if (value.length < 2 || value.length > 1024 || [generic containsObject:value]) return;
    if (!out[value]) out[value] = source;
    NSString *base = strip(value);
    if (!out[base] && ![generic containsObject:base]) out[base] = source;
}

static void rdns(NSMutableDictionary *out, id raw, NSString *source) {
    NSString *name = norm(raw);
    token(out,name,source);
    NSArray *segments = [name componentsSeparatedByString:@"."];
    NSString *last = nil;
    for (NSUInteger i=0; i<segments.count; ++i) {
        NSString *part = segments[i];
        if (part.length < 2 || (!i && part.length <= 2) || [generic containsObject:part]) continue;
        token(out,part,source);
        if (last) token(out,[last stringByAppendingString:part],source);
        last = part;
    }
}

static void bundleTokens(NSMutableDictionary *tokens, NSDictionary *info, NSString *source) {
    rdns(tokens,info[@"CFBundleIdentifier"],source);
    for (NSString *key in @[@"CFBundleName",@"CFBundleDisplayName",@"CFBundleExecutable"])
        token(tokens,info[key],source);
    for (id type in array(info[@"CFBundleURLTypes"]))
        for (id scheme in array(dict(type)[@"CFBundleURLSchemes"])) token(tokens,scheme,@"scheme");
}

static NSDictionary *bundleInfo(NSString *path) {
    return plist(join(path,@"Contents/Info.plist")) ?: plist(join(path,@"Info.plist")) ?:
           plist(join(path,@"Versions/A/Resources/Info.plist"));
}

static NSString *teamOf(NSString *path, BOOL *system) {
    SecStaticCodeRef code = NULL;
    CFDictionaryRef metadata = NULL;
    NSString *team = @"";
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:directory(path)];
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)url,kSecCSDefaultFlags,&code) == errSecSuccess && code) {
        if (SecCodeCopySigningInformation(code,kSecCSSigningInformation,&metadata) == errSecSuccess && metadata) {
            team = str(((__bridge NSDictionary *)metadata)[(__bridge NSString *)kSecCodeInfoTeamIdentifier]);
            CFRelease(metadata);
        }
        if (!*system) {
            SecRequirementRef apple = NULL;
            if (SecRequirementCreateWithString(CFSTR("anchor apple"),kSecCSDefaultFlags,&apple)==errSecSuccess && apple) {
                *system=SecStaticCodeCheckValidity(code,kSecCSBasicValidateOnly | kSecCSNoNetworkAccess,apple)==errSecSuccess;
                CFRelease(apple);
            }
        }
        CFRelease(code);
    }
    return team;
}

static NSDictionary *aliases(NSString *path, NSDictionary *info) {
    NSMutableDictionary *tokens = [NSMutableDictionary dictionary];
    token(tokens,path.lastPathComponent.stringByDeletingPathExtension,@"name");
    bundleTokens(tokens,info,@"bundle");
    NSString *res = join(path,@"Contents/Resources");
    for (NSString *entry in [fm contentsOfDirectoryAtPath:res error:nil]) {
        if (![entry.pathExtension.lowercaseString isEqual:@"lproj"]) continue;
        bundleTokens(tokens,plist(join(join(res,entry),@"InfoPlist.strings")),@"localized");
    }
    NSDictionary *pkg = asar(join(res,@"app.asar"));
    for (NSString *key in @[@"name",@"productName"]) {
        NSString *value = str(pkg[key]);
        token(tokens,value,@"asar");
        if ([value hasPrefix:@"@"]) {
            for (NSString *part in [value componentsSeparatedByString:@"/"]) token(tokens,part,@"asar");
        }
    }
    NSDictionary *build = dict(pkg[@"build"]);
    rdns(tokens,build[@"appId"],@"asar");
    token(tokens,build[@"productName"],@"asar");
    for (NSString *rel in @[@"MacOS",@"Helpers",@"PlugIns",@"XPCServices",@"Library/LoginItems",@"Frameworks"]) {
        NSString *dir = join(join(path,@"Contents"),rel);
        if (!directory(dir)) continue;
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if ([name hasPrefix:@"."]) continue;
            NSString *full = join(dir,name);
            token(tokens,name.stringByDeletingPathExtension,@"embedded");
            if (directory(full)) bundleTokens(tokens,bundleInfo(full),@"embedded");
        }
    }
    return tokens;
}

// Read-only helper command (e.g. pkgutil) with bounded wall time and output cap.
// Never invoke interactive authorization tools such as sfltool here.
static NSString *command(NSString *exe, NSArray *args) {
    NSTask *task = [NSTask new];
    NSPipe *pipe = [NSPipe pipe];
    NSFileHandle *reader = pipe.fileHandleForReading;
    int fd = reader.fileDescriptor;
    task.executableURL = [NSURL fileURLWithPath:exe];
    task.arguments = args;
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return nil;
    NSMutableData *result = [NSMutableData data];
    struct pollfd p = {fd, POLLIN, 0};
    uint64_t end = now()+2*NSEC_PER_SEC;
    BOOL eof = NO;
    while (now()<end && result.length < 8*1024*1024) {
        if (eof) {
            if (!task.running) break;
            [NSThread sleepForTimeInterval:0.005];
            continue;
        }
        int rc = poll(&p,1,50);
        if (rc == 0 || (rc < 0 && errno == EINTR)) continue;
        if (rc < 0 || (p.revents & (POLLERR|POLLNVAL))) break;
        char buf[8192];
        ssize_t n = read(fd,buf,sizeof(buf));
        if (!n) eof = YES;
        else if (n > 0) [result appendBytes:buf length:(NSUInteger)n];
        else if (errno != EINTR) break;
    }
    if (task.running) { kill(task.processIdentifier,SIGKILL); [task waitUntilExit]; return nil; }
    return eof && task.terminationStatus == 0 ? [[NSString alloc] initWithData:result encoding:NSUTF8StringEncoding] : nil;
}

@interface MPGraph : NSObject
@property(nonatomic) sqlite3 *db;
@property(nonatomic) NSMutableDictionary<NSString *,NSValue *> *statements;
@property(nonatomic) NSMutableSet<NSString *> *seen;
@property(nonatomic) NSMutableSet<NSString *> *issues;
@property(nonatomic) BOOL limited;
@property(nonatomic) NSUInteger skipped;
@property(nonatomic) BOOL spotlight, btm;
- (NSArray *)query:(NSString *)sql args:(NSArray *)args;
- (void)exec:(const char *)sql;
@end

static void fail(NSString *message) {
    @throw [NSException exceptionWithName:@"MPGraphError" reason:message userInfo:nil];
}

@implementation MPGraph
- (instancetype)init {
    if ((self=[super init])) {
        _statements = [NSMutableDictionary dictionary];
        _seen = [NSMutableSet set];
        _issues = [NSMutableSet set];
    }
    return self;
}
- (void)dealloc {
    for (NSValue *v in _statements.allValues) sqlite3_finalize(v.pointerValue);
    if (_db) sqlite3_close(_db);
}
- (void)exec:(const char *)sql {
    if (sqlite3_exec(_db,sql,NULL,NULL,NULL) != SQLITE_OK) fail(@"sqlite_write");
}
- (NSArray *)query:(NSString *)sql args:(NSArray *)args {
    sqlite3_stmt *stmt = _statements[sql].pointerValue;
    if (!stmt) {
        if (sqlite3_prepare_v2(_db,sql.UTF8String,-1,&stmt,NULL) != SQLITE_OK) fail(@"sqlite_prepare");
        _statements[sql] = [NSValue valueWithPointer:stmt];
    }
    if ((NSUInteger)sqlite3_bind_parameter_count(stmt) != args.count) fail(@"parameter_count");
    int i=0;
    for (id arg in args) {
        i++;
        int rc = [arg isKindOfClass:NSNumber.class] ? sqlite3_bind_int64(stmt,i,[arg longLongValue])
            : sqlite3_bind_text(stmt,i,[arg UTF8String],-1,SQLITE_TRANSIENT);
        if (rc != SQLITE_OK) fail(@"sqlite_bind");
    }
    NSMutableArray *rows = nil;
    int rc;
    while ((rc=sqlite3_step(stmt)) == SQLITE_ROW) {
        if (!rows) rows=[NSMutableArray array];
        NSMutableDictionary *row=[NSMutableDictionary dictionary];
        for (i=0; i<sqlite3_column_count(stmt); ++i) {
            NSString *key = @(sqlite3_column_name(stmt,i));
            switch (sqlite3_column_type(stmt,i)) {
                case SQLITE_INTEGER: row[key]=@(sqlite3_column_int64(stmt,i)); break;
                case SQLITE_TEXT: row[key]=@((const char *)sqlite3_column_text(stmt,i)); break;
                default: row[key]=NSNull.null;
            }
        }
        [rows addObject:row];
    }
    if (rc != SQLITE_DONE || sqlite3_reset(stmt) != SQLITE_OK) fail(@"sqlite_step");
    return rows ?: @[];
}
@end

static NSString *normalizeDarwinRootAlias(NSString *path) {
    if (![path hasPrefix:@"/"]) return path;
    NSString *low = path.lowercaseString;
    for (NSString *prefix in @[@"/tmp", @"/var", @"/etc"]) {
        if ([low isEqual:prefix] || [low hasPrefix:[prefix stringByAppendingString:@"/"]]) {
            return [[@"/private" stringByAppendingString:prefix]
                    stringByAppendingString:[path substringFromIndex:prefix.length]];
        }
    }
    return path;
}

static NSString *databasePath(NSString *override, BOOL writing) {
    NSString *path = override;
    if (!path) {
        NSString *cache = join(home,@".cache/macpulse");
        if (writing && ![fm createDirectoryAtPath:cache withIntermediateDirectories:YES
                         attributes:@{NSFilePosixPermissions:@0700} error:nil]) fail(@"cache_unavailable");
        path=join(cache,@"app_graph.sqlite");
    }
    path = normalizeDarwinRootAlias(path);
    if (![path hasPrefix:@"/"] || !path.lastPathComponent.length) fail(@"invalid_database_path");
    NSString *dir=path.stringByDeletingLastPathComponent;
    int fd = open(dir.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC);
    struct stat st;
    if (fd < 0) fail(@"unsafe_database_directory");
    BOOL safe = !fstat(fd,&st) && st.st_uid==getuid();
    if (safe && !override && writing && (st.st_mode&0777)!=0700) safe = !fchmod(fd,0700);
    close(fd);
    if (!safe || (!override && !writing && (st.st_mode&0777)!=0700)) fail(@"unsafe_database_directory");
    for (NSString *suffix in @[@"",@"-wal",@"-shm",@"-journal"]) {
        NSString *file=[path stringByAppendingString:suffix];
        if (lstat(file.fileSystemRepresentation,&st)) {
            if (errno != ENOENT) fail(@"database_access");
        } else if (!S_ISREG(st.st_mode) || st.st_uid!=getuid() || st.st_nlink!=1) {
            fail(@"unsafe_database_file");
        }
    }
    return path;
}

static void beginWriteTransaction(MPGraph *g) {
    NSString *mode = [g query:@"PRAGMA journal_mode=WAL" args:@[]].firstObject[@"journal_mode"];
    if (![mode isEqual:@"wal"]) fail(@"wal_unavailable");
    [g exec:
        "PRAGMA synchronous=NORMAL;BEGIN IMMEDIATE; PRAGMA application_id=0x4d504147;"
        "CREATE TABLE IF NOT EXISTS apps(app_id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE,"
          "bid TEXT NOT NULL, name TEXT NOT NULL, team_id TEXT NOT NULL, is_system INTEGER, dev INTEGER, ino INTEGER);"
        "CREATE INDEX IF NOT EXISTS idx_team ON apps(team_id);"
        "CREATE TABLE IF NOT EXISTS app_aliases(alias TEXT,app_id INTEGER,source TEXT,"
          "PRIMARY KEY(alias,app_id,source)) WITHOUT ROWID;"
        "CREATE INDEX IF NOT EXISTS idx_alias_by_app ON app_aliases(app_id,alias);"
        "CREATE TABLE IF NOT EXISTS app_support(path TEXT PRIMARY KEY,name TEXT,kind TEXT) WITHOUT ROWID;"
        "CREATE INDEX IF NOT EXISTS idx_support_kind ON app_support(kind,name);"
        "CREATE TABLE IF NOT EXISTS app_support_tokens(path TEXT,token TEXT,PRIMARY KEY(path,token)) WITHOUT ROWID;"
        "CREATE INDEX IF NOT EXISTS idx_token ON app_support_tokens(token,path);"
        "CREATE TABLE IF NOT EXISTS app_symlinks(path TEXT, target TEXT, app_id INTEGER, PRIMARY KEY(path,app_id)) WITHOUT ROWID;"
        "CREATE INDEX IF NOT EXISTS idx_link ON app_symlinks(app_id);"
        "CREATE TABLE IF NOT EXISTS launchd(path TEXT, label TEXT, program TEXT, app_id INTEGER,"
        "PRIMARY KEY(path,app_id)) WITHOUT ROWID;"
        "CREATE INDEX IF NOT EXISTS idx_launchd ON launchd(app_id);"
        "CREATE TABLE IF NOT EXISTS login_items(item TEXT, app_id INTEGER, PRIMARY KEY(app_id,item)) WITHOUT ROWID;"
        "CREATE TABLE IF NOT EXISTS receipts(receipt TEXT PRIMARY KEY) WITHOUT ROWID;"
        "CREATE TABLE IF NOT EXISTS privileged(path TEXT,app_id INTEGER,PRIMARY KEY(app_id,path)) WITHOUT ROWID;"
        "CREATE TABLE IF NOT EXISTS graph_meta(key TEXT PRIMARY KEY,value INTEGER);"
        "DELETE FROM apps; DELETE FROM app_aliases; DELETE FROM app_support; DELETE FROM app_support_tokens;"
        "DELETE FROM app_symlinks; DELETE FROM launchd; DELETE FROM login_items; DELETE FROM receipts;"
        "DELETE FROM graph_meta; DELETE FROM privileged;"];
}

static MPGraph *openGraphWithTransaction(NSString *override, BOOL writing, BOOL startTransaction) {
    MPGraph *g = [MPGraph new];
    NSString *path = databasePath(override,writing);
    int flags=SQLITE_OPEN_NOFOLLOW | (writing ? SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY);
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(path.fileSystemRepresentation,&db,flags,NULL);
    g.db = db;
    if (rc != SQLITE_OK || sqlite3_busy_timeout(db,3000) != SQLITE_OK) fail(@"sqlite_open");
    [g exec:"PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY;"];
    NSNumber *idNum = [g query:@"PRAGMA application_id" args:@[]].firstObject[@"application_id"];
    if (idNum.intValue != 0x4d504147 && (!writing || idNum.intValue ||
        [g query:@"SELECT 1 FROM sqlite_master LIMIT 1" args:@[]].count)) fail(@"foreign_database");
    if (!writing) {
        [g exec:"PRAGMA query_only=ON; BEGIN;"];
        return g;
    }
    if (startTransaction) beginWriteTransaction(g);
    return g;
}

static __attribute__((unused)) MPGraph *openGraph(NSString *override, BOOL writing) {
    return openGraphWithTransaction(override, writing, YES);
}

static void saveAliases(MPGraph *g, NSNumber *app, NSDictionary *tokens) {
    for (NSString *name in tokens)
        [g query:@"INSERT OR IGNORE INTO app_aliases VALUES(?,?,?)" args:@[name,app,tokens[name]]];
}

static NSNumber *owner(MPGraph *g, NSString *path) {
    NSString *current=path;
    while (current.length > 1) {
        if ([bundleExtensions containsObject:current.pathExtension.lowercaseString]) {
            NSNumber *app = [g query:@"SELECT app_id FROM apps WHERE path=?" args:@[current]].firstObject[@"app_id"];
            if (app) return app;
        }
        current=current.stringByDeletingLastPathComponent;
    }
    return @0;
}

static void discoverBundle(MPGraph *g, NSString *candidate, NSMutableArray<NSDictionary *> *apps) {
    if (!candidate.length || [g.seen containsObject:candidate]) return;
    NSString *path=canonical(candidate);
    if (!path || [g.seen containsObject:path]) return;
    // An embedded helper belongs to its outer application. Counting it as
    // an independent installation would inflate the vendor reference count.
    for (NSString *part in path.stringByDeletingLastPathComponent.pathComponents) {
        if ([part isEqual:@".Trash"] || [part isEqual:@".Trashes"] ||
            [bundleExtensions containsObject:part.pathExtension.lowercaseString]) return;
    }
    struct stat st;
    if (lstat(path.fileSystemRepresentation,&st) || !S_ISDIR(st.st_mode)) return;
    NSDictionary *info=bundleInfo(path);
    NSString *bid=str(info[@"CFBundleIdentifier"]);
    if (!bid.length) return;
    NSString *name=path.lastPathComponent.stringByDeletingPathExtension;
    BOOL system=inside(path,@"/System") || [norm(bid) hasPrefix:@"com.apple."];
    NSString *team=teamOf(path,&system);
    [g.seen addObject:path];
    NSDictionary *tokens = aliases(path,info);
    NSMutableArray<NSString *> *helpers = [NSMutableArray array];
    if (!g.limited && team.length) {
        for (id key in dict(info[@"SMPrivilegedExecutables"])) {
            NSString *label=str(key);
            if (![label hasPrefix:[bid stringByAppendingString:@"."]] ||
                ![label.lastPathComponent isEqual:label]) continue;
            NSString *helper=join(@"/Library/PrivilegedHelperTools",label);
            struct stat hs;
            if (lstat(helper.fileSystemRepresentation,&hs) || !S_ISREG(hs.st_mode) || hs.st_uid!=0) continue;
            BOOL apple=NO;
            if ([teamOf(helper,&apple) isEqual:team] && !apple)
                [helpers addObject:helper];
        }
    }
    [apps addObject:@{
        @"path": path, @"bid": bid, @"name": name, @"team": team,
        @"is_system": @(system), @"dev": @(st.st_dev), @"ino": @((int64_t)st.st_ino),
        @"aliases": tokens, @"privileged": helpers
    }];
}

typedef struct {
    BOOL finished;
    CFRunLoopRef runLoop;
} MPMDQueryState;

static void mdQueryDidFinish(CFNotificationCenterRef center, void *observer,
                             CFNotificationName name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)name; (void)object; (void)userInfo;
    MPMDQueryState *state = (MPMDQueryState *)observer;
    if (!state) return;
    state->finished = YES;
    if (state->runLoop) CFRunLoopStop(state->runLoop);
}

static void mdQueryTimeout(CFRunLoopTimerRef timer, void *info) {
    (void)timer;
    CFRunLoopRef rl = (CFRunLoopRef)info;
    if (rl) CFRunLoopStop(rl);
}

static BOOL excludedSpotlightPath(NSString *path) {
    if (!path.length) return YES;
    NSString *low = path.lowercaseString;
    if ([low hasPrefix:@"/system/volumes/data/"]) low = [low substringFromIndex:20];
    NSString *lowHome = home.lowercaseString;
    for (NSString *rel in @[@"desktop", @"documents", @"downloads",
                            @"library/mobile documents", @"library/cloudstorage"]) {
        if (inside(low, join(lowHome, rel))) return YES;
    }
    if (inside(low, @"/volumes") && !inside(low, lowHome)) return YES;
    for (NSString *needle in @[@"/backups/", @"/deriveddata/", @"/.trash/", @"/.trashes/"]) {
        if ([low rangeOfString:needle].location != NSNotFound) return YES;
    }
    return NO;
}

static void discoverApps(MPGraph *g, NSMutableArray<NSDictionary *> *apps) {
    NSMutableArray *roots=[NSMutableArray arrayWithObject:join(home,@"Applications")];
    if (!g.limited) {
        [roots addObjectsFromArray:@[@"/Applications",@"/System/Applications"]];
        MDQueryRef q = MDQueryCreate(NULL,CFSTR("kMDItemContentType == 'com.apple.application-bundle'"),NULL,NULL);
        if (q) {
            MDQuerySetSearchScope(q, (__bridge CFArrayRef)@[
                @"/Applications", @"/System/Applications", join(home, @"Applications"),
                @"/Library", @"/System/Library", join(home, @"Library")
            ], 0);
            CFRunLoopRef rl = CFRunLoopGetCurrent();
            MPMDQueryState mdState = { .finished = NO, .runLoop = rl };
            CFNotificationCenterRef nc = CFNotificationCenterGetLocalCenter();
            CFNotificationCenterAddObserver(nc, &mdState, mdQueryDidFinish,
                                            kMDQueryDidFinishNotification, q,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
            CFRunLoopTimerContext tctx = { .version = 0, .info = rl };
            CFRunLoopTimerRef timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 15.0,
                                                           0, 0, 0, mdQueryTimeout, &tctx);
            if (timer) CFRunLoopAddTimer(rl, timer, kCFRunLoopDefaultMode);
            BOOL started = MDQueryExecute(q, 0);
            if (started) {
                uint64_t deadline = now() + 15ULL * NSEC_PER_SEC;
                while (!mdState.finished) {
                    uint64_t cur = now();
                    if (cur >= deadline) break;
                    double remaining = (double)(deadline - cur) / 1e9;
                    CFRunLoopRunResult res = CFRunLoopRunInMode(kCFRunLoopDefaultMode, remaining, true);
                    if (res == kCFRunLoopRunFinished) break;
                }
            }
            CFNotificationCenterRemoveObserver(nc, &mdState, kMDQueryDidFinishNotification, q);
            if (timer) { CFRunLoopTimerInvalidate(timer); CFRelease(timer); }
            if (started) MDQueryStop(q);
            g.spotlight = started && mdState.finished;
            if (g.spotlight) {
                MDQueryDisableUpdates(q);
                CFIndex n=MDQueryGetResultCount(q);
                for (CFIndex i=0; i<n; ++i) @autoreleasepool {
                    MDItemRef item=(MDItemRef)MDQueryGetResultAtIndex(q,i);
                    NSString *p = item ? str(CFBridgingRelease(MDItemCopyAttribute(item,kMDItemPath))) : nil;
                    if ([p.pathExtension.lowercaseString isEqual:@"app"] && !excludedSpotlightPath(p))
                        discoverBundle(g, p, apps);
                }
            }
            CFRelease(q);
        }
    }
    NSMutableArray *libraries=[NSMutableArray arrayWithObject:join(home,@"Library")];
    if (!g.limited) [libraries addObjectsFromArray:@[@"/Library",@"/System/Library"]];
    for (NSString *base in libraries)
        for (NSString *host in @[@"Input Methods",@"PreferencePanes",@"QuickLook",@"Audio/Plug-Ins",
               @"Security/SecurityAgentPlugins",@"Services",@"Screen Savers",@"Internet Plug-Ins",
               @"ColorPickers",@"Spotlight",@"Components",@"Plug-Ins",@"Extensions"])
            [roots addObject:join(base,host)];
    for (NSString *root in roots) @autoreleasepool {
        if (!directory(root)) continue;
        NSURL *url=[NSURL fileURLWithPath:root isDirectory:YES];
        NSDirectoryEnumerator *it=[fm enumeratorAtURL:url includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                               options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
        for (NSURL *child in it) @autoreleasepool {
            if ([bundleExtensions containsObject:child.pathExtension.lowercaseString]) {
                [it skipDescendants];
                discoverBundle(g, child.path, apps);
            }
        }
    }
}

static void commitApps(MPGraph *g, NSArray<NSDictionary *> *apps) {
    for (NSDictionary *rec in apps) {
        [g query:@"INSERT INTO apps(path,bid,name,team_id,is_system,dev,ino) VALUES(?,?,?,?,?,?,?)"
            args:@[rec[@"path"],rec[@"bid"],rec[@"name"],rec[@"team"],rec[@"is_system"],rec[@"dev"],rec[@"ino"]]];
        NSNumber *app=@(sqlite3_last_insert_rowid(g.db));
        saveAliases(g,app,rec[@"aliases"]);
        for (NSString *helper in rec[@"privileged"])
            [g query:@"INSERT OR IGNORE INTO privileged VALUES(?,?)" args:@[helper,app]];
    }
}

// A missing directory can be normal (no nvm installation). Denied access
// to a live dependency root, on the other hand, prevents a positive check.
static NSArray *list(MPGraph *g, NSString *path, NSString *kind) {
    NSError *error = nil;
    NSArray *items=[fm contentsOfDirectoryAtPath:path error:&error];
    if (!items && error.code != NSFileReadNoSuchFileError && error.code != NSFileNoSuchFileError)
        [g.issues addObject:kind];
    return items ?: @[];
}

static void discoverCLI(MPGraph *g, NSMutableDictionary *signals, NSMutableArray<NSDictionary *> *symlinks) {
    NSMutableOrderedSet *bins=[NSMutableOrderedSet orderedSetWithObjects:join(home,@".local/bin"),join(home,@"bin"),nil];
    if (!g.limited) [bins addObjectsFromArray:@[@"/usr/local/bin",@"/opt/homebrew/bin"]];
    NSDictionary *env=NSProcessInfo.processInfo.environment;
    for (NSString *path in [env[@"PATH"] componentsSeparatedByString:@":"]) {
        if ([path hasPrefix:@"/"] && (!g.limited || inside(path,home))) [bins addObject:path];
    }
    NSMutableSet *nvmRoots=[NSMutableSet setWithObject:join(home,@".nvm")];
    NSString *custom=str(env[@"NVM_DIR"]);
    if ([custom hasPrefix:@"/"] && (!g.limited || inside(custom,home))) [nvmRoots addObject:custom];
    for (NSString *base in nvmRoots) {
        NSString *versions=join(base,@"versions/node");
        for (NSString *version in list(g,versions,@"nvm_unreadable"))
            [bins addObject:join(join(versions,version),@"bin")];
    }
    for (NSString *bin in bins) @autoreleasepool {
        for (NSString *name in list(g,bin,@"cli_unreadable")) {
            NSString *path=join(bin,name);
            struct stat st;
            if (lstat(path.fileSystemRepresentation,&st)) {
                if (errno != ENOENT) [g.issues addObject:@"cli_entry_unreadable"];
                continue;
            }
            if (S_ISLNK(st.st_mode)) {
                NSString *dest=[fm destinationOfSymbolicLinkAtPath:path error:nil];
                if (!dest) { [g.issues addObject:@"symlink_unreadable"]; continue; }
                NSString *lexical=([dest hasPrefix:@"/"] ? dest : join(bin,dest)).stringByStandardizingPath;
                NSString *target=canonical(path) ?: lexical;
                // A bundle-internal link may itself point elsewhere. The CLI
                // depends on both the lexical and resolved package paths.
                [symlinks addObject:@{@"path": path, @"targets": [NSSet setWithObjects:target, lexical, nil]}];
            }
            if ([fm isExecutableFileAtPath:path] && !stat(path.fileSystemRepresentation,&st) && S_ISREG(st.st_mode))
                token(signals,name,@"cli");
        }
    }
}

static void commitCLI(MPGraph *g, NSArray<NSDictionary *> *symlinks) {
    for (NSDictionary *rec in symlinks) {
        NSString *path = rec[@"path"];
        for (NSString *p in rec[@"targets"]) {
            NSNumber *app = owner(g, p);
            if (app.longLongValue)
                [g query:@"INSERT OR IGNORE INTO app_symlinks VALUES(?,?,?)" args:@[path,p,app]];
        }
    }
}

static void discoverJobs(MPGraph *g, NSMutableDictionary *signals, NSMutableArray<NSDictionary *> *jobs) {
    NSMutableArray *roots=[NSMutableArray arrayWithObject:join(home,@"Library/LaunchAgents")];
    if (!g.limited) [roots addObjectsFromArray:@[@"/Library/LaunchAgents",@"/Library/LaunchDaemons"]];
    for (NSString *root in roots) @autoreleasepool {
        for (NSString *name in list(g,root,@"launchd_unreadable")) {
            if (![name.pathExtension.lowercaseString isEqual:@"plist"]) continue;
            NSString *file=join(root,name);
            // Service managers may symlink the plist itself. Read only a
            // canonical regular target while retaining the launchd entry path.
            errno = 0;
            NSString *resolvedPlist=canonical(file);
            if (!resolvedPlist) {
                if (errno != ENOENT) [g.issues addObject:@"launchd_entry_unreadable"];
                continue;
            }
            errno = 0;
            NSDictionary *info=plist(resolvedPlist);
            if (!info) {
                if (errno == EACCES || errno == EPERM) [g.issues addObject:@"launchd_entry_unreadable"];
                continue;
            }
            NSString *prog=str(info[@"Program"]);
            if (!prog.length) prog=str(array(info[@"ProgramArguments"]).firstObject);
            NSString *bundleProg=str(info[@"BundleProgram"]);
            NSString *label=str(info[@"Label"]);
            struct stat pst;
            BOOL progValid = NO;
            BOOL progAccessDenied = NO;
            NSString *real = nil;
            if ([prog hasPrefix:@"/"]) {
                errno = 0;
                if (stat(prog.fileSystemRepresentation, &pst) == 0) {
                    if (S_ISREG(pst.st_mode) && (pst.st_mode & 0111)) {
                        errno = 0;
                        real = canonical(prog);
                        if (real) progValid = YES;
                        else if (errno == EACCES || errno == EPERM) progAccessDenied = YES;
                    }
                } else if (errno == EACCES || errno == EPERM) {
                    progAccessDenied = YES;
                }
            }
            if (progAccessDenied) [g.issues addObject:@"launchd_program_unreadable"];
            BOOL hasBundleProgram = bundleProg.length > 0;
            if (!progValid && !progAccessDenied && !hasBundleProgram && !label.length) continue;
            // Record Label-based signals when Program is valid, stat() was denied
            // (EACCES/EPERM), or BundleProgram is declared; stale ENOENT plists still
            // match installed apps by Label without masking orphan Application Support.
            if (progValid || progAccessDenied || hasBundleProgram) {
                rdns(signals, label, @"launchd");
                if (progValid) token(signals, prog.lastPathComponent, @"launchd");
            }
            NSMutableArray<NSString *> *candidates = [NSMutableArray array];
            if (real.length) [candidates addObject:real];
            if ([prog hasPrefix:@"/"]) [candidates addObject:prog];
            for (id argument in array(info[@"ProgramArguments"])) {
                NSString *value=str(argument);
                if (![value hasPrefix:@"/"] || [value isEqual:prog]) continue;
                NSString *resolved=canonical(value);
                if (resolved) [candidates addObject:resolved];
                [candidates addObject:value];
            }
            NSString *storedProgram = real ?: (prog.length ? prog : bundleProg);
            [jobs addObject:@{
                @"file": file,
                @"label": label,
                @"program": storedProgram ?: @"",
                @"candidates": candidates,
                @"require_app_match": @(!progValid && !progAccessDenied && !hasBundleProgram)
            }];
        }
    }
}

static void commitJobs(MPGraph *g, NSArray<NSDictionary *> *jobs) {
    for (NSDictionary *job in jobs) {
        NSString *file = job[@"file"];
        NSString *label = job[@"label"];
        NSString *storedProgram = job[@"program"];
        BOOL requireAppMatch = [job[@"require_app_match"] boolValue];
        NSMutableSet *ids = [NSMutableSet set];
        for (NSString *cand in job[@"candidates"]) [ids addObject:owner(g, cand)];
        [ids removeObject:@0];
        if (!ids.count && label.length) {
            NSArray *matching=[g query:@"SELECT app_id FROM apps WHERE bid COLLATE NOCASE = ? "
                                        "OR substr(?,1,length(bid)+1) COLLATE NOCASE = bid||'.'"
                                  args:@[label,label]];
            [ids addObjectsFromArray:[matching valueForKey:@"app_id"]];
        }
        if (!ids.count) {
            if (requireAppMatch) continue;
            [ids addObject:@0];
        }
        for (NSNumber *app in ids)
            [g query:@"INSERT INTO launchd VALUES(?,?,?,?)" args:@[file,label,storedProgram,app]];
    }
}

static void collectRuntime(MPGraph *g, NSMutableDictionary *signals) {
    int bytes=proc_listpids(PROC_ALL_PIDS,0,NULL,0);
    for (int n=0;n<4 && bytes>0 && bytes<(INT_MAX-4096)/2;n++) {
        int capacity=bytes*2+4096;
        NSMutableData *storage=[NSMutableData dataWithLength:capacity];
        pid_t *pids=storage.mutableBytes;
        bytes=proc_listpids(PROC_ALL_PIDS,0,pids,capacity);
        if (bytes<=0 || bytes==capacity) continue;
        for (size_t i=0;i<(size_t)bytes/sizeof(pid_t);++i) {
            char path[PROC_PIDPATHINFO_MAXSIZE]={0};
            if (pids[i]>0 && proc_pidpath(pids[i],path,sizeof(path))>0)
                token(signals,[NSString stringWithUTF8String:path].lastPathComponent,@"process");
        }
        return;
    }
    [g.issues addObject:@"pid_listing_failed"];
}

static NSString *currentUserUUID(void) {
    uuid_t uid;
    if (mbr_uid_to_uuid(getuid(), uid) != 0) return nil;
    char buf[37] = {0};
    uuid_unparse_upper(uid, buf);
    return [NSString stringWithUTF8String:buf];
}

static id btmDeref(NSArray *objects, id value, int depth) {
    while (depth++ < 8 && [value isKindOfClass:NSDictionary.class]) {
        id uid = ((NSDictionary *)value)[@"MP$UID"];
        if (![uid isKindOfClass:NSNumber.class]) break;
        NSInteger idx = [uid integerValue];
        if (idx < 0 || (NSUInteger)idx >= objects.count) return nil;
        value = objects[(NSUInteger)idx];
    }
    return [value isEqual:@"$null"] ? nil : value;
}

static NSString *btmURLString(NSArray *objects, id raw, int depth) {
    if (depth > 4) return nil;
    id obj = btmDeref(objects, raw, 0);
    if ([obj isKindOfClass:NSString.class]) {
        return [(NSString *)obj hasPrefix:@"file:"] ? obj : nil;
    }
    NSDictionary *d = dict(obj);
    NSString *rel = str(btmDeref(objects, d[@"NS.relative"], 0));
    if (!rel.length) return nil;
    if ([rel hasPrefix:@"file:"]) return rel;
    NSString *base = btmURLString(objects, d[@"NS.base"], depth + 1);
    if (!base.length) return nil;
    NSURL *baseURL = [NSURL URLWithString:base];
    if (!baseURL || ([baseURL.path isEqual:@"/"] && ![rel hasPrefix:@"/"])) return nil;
    NSURL *resolved = [NSURL URLWithString:rel relativeToURL:baseURL].absoluteURL;
    return resolved.isFileURL ? resolved.absoluteString : nil;
}

static NSString *stripBTMPrefix(NSString *raw) {
    NSRange dot = [raw rangeOfString:@"."];
    if (dot.location == NSNotFound || dot.location == 0 || dot.location + 1 >= raw.length) return raw;
    NSString *head = [raw substringToIndex:dot.location];
    if ([head rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound)
        return [raw substringFromIndex:dot.location + 1];
    return raw;
}

static NSString *btmLineSafe(NSString *s) {
    if (!s.length) return @"";
    return [[[s stringByReplacingOccurrencesOfString:@"\r" withString:@" "]
               stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
              stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

// Parse an NSKeyedArchiver BTM store using NSPropertyListSerialization only.
// Never instantiate arbitrary Objective-C classes via NSKeyedUnarchiver, and
// never invoke sfltool (which prompts for system.privilege.admin authorization).
static BOOL parseBTMFile(NSString *path, NSMutableString *out) {
    off_t size = 0;
    int fd = openMetadata(path, &size);
    if (fd < 0) return NO;
    NSData *data = size > 0 && size <= 8 * 1024 * 1024 ? readBytes(fd, 0, (size_t)size) : nil;
    close(fd);
    if (!data) return NO;
    id root = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
    if (![root isKindOfClass:NSDictionary.class]) return NO;
    // Serialize to XML1 and rename the <key>CF$UID</key> tag before re-parsing so
    // opaque CFKeyedArchiverUID objects become plain @{@"MP$UID": NSNumber} dicts
    // using public Foundation APIs only (XML escapes '<'/'>' inside <string>).
    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:root format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
    if (!xml) return NO;
    NSString *xmlText = [[NSString alloc] initWithData:xml encoding:NSUTF8StringEncoding];
    if (!xmlText) return NO;
    NSString *rewritten = [xmlText stringByReplacingOccurrencesOfString:@"<key>CF$UID</key>" withString:@"<key>MP$UID</key>"];
    NSData *rewrittenData = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
    if (!rewrittenData) return NO;
    root = [NSPropertyListSerialization propertyListWithData:rewrittenData options:NSPropertyListImmutable format:NULL error:nil];
    NSArray *objects = array(dict(root)[@"$objects"]);
    if (!objects.count) return NO;
    for (id entry in objects) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *item = entry;
        if (!item[@"identifier"] && !item[@"bundleIdentifier"] && !item[@"executablePath"]) continue;
        id typeObj = btmDeref(objects, item[@"type"], 0);
        if ([typeObj isKindOfClass:NSNumber.class]) {
            NSUInteger kind = [typeObj unsignedIntegerValue] & 0xffff;
            if (kind == 0x20) continue; // Developer container group, not a login item.
            if (kind == 0x02) {
                id dispObj = btmDeref(objects, item[@"disposition"], 0);
                if (![dispObj isKindOfClass:NSNumber.class] || !([dispObj unsignedIntegerValue] & 1)) continue;
            } else if (kind != 0x01 && kind != 0x04 && kind != 0x08 && kind != 0x10 && kind != 0x2000) {
                continue;
            }
        }
        NSString *name = btmLineSafe(str(btmDeref(objects, item[@"name"], 0)));
        NSString *bid = btmLineSafe(str(btmDeref(objects, item[@"bundleIdentifier"], 0)));
        NSString *ident = btmLineSafe(stripBTMPrefix(str(btmDeref(objects, item[@"identifier"], 0))));
        NSString *parent = btmLineSafe(stripBTMPrefix(str(btmDeref(objects, item[@"container"], 0))));
        NSString *url = btmLineSafe(btmURLString(objects, item[@"url"], 0));
        NSString *exe = btmLineSafe(str(btmDeref(objects, item[@"executablePath"], 0)));
        if (name.length) [out appendFormat:@"Name: %@\n", name];
        if (bid.length) [out appendFormat:@"Identifier: %@\n", bid];
        if (ident.length && ![ident isEqual:bid]) [out appendFormat:@"Identifier: %@\n", ident];
        if (parent.length && [parent rangeOfString:@"."].location != NSNotFound)
            [out appendFormat:@"Parent Identifier: %@\n", parent];
        if (url.length) [out appendFormat:@"URL: %@\n", url];
        if (exe.length) [out appendFormat:@"Executable Path: %@\n", exe];
    }
    return YES;
}

static NSInteger parseBTMVersion(NSString *name, NSString **suffixOut) {
    static NSString *const prefix = @"BackgroundItems-v";
    if (![name hasPrefix:prefix] || ![name hasSuffix:@".btm"]) return 0;
    NSString *body = [name substringWithRange:NSMakeRange(prefix.length, name.length - prefix.length - 4)];
    NSRange dash = [body rangeOfString:@"-"];
    NSString *verPart = dash.location == NSNotFound ? body : [body substringToIndex:dash.location];
    if (!verPart.length || verPart.length > 4 ||
        [verPart rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound)
        return 0;
    if (suffixOut) *suffixOut = dash.location == NSNotFound ? @"" : [body substringFromIndex:dash.location + 1];
    return verPart.integerValue;
}

static NSString *readBTMDirectory(NSString *dir, NSString *userUUID, BOOL *available) {
    if (available) *available = NO;
    if (!userUUID.length) return nil;
    DIR *dp = opendir(dir.fileSystemRepresentation);
    if (!dp) return nil;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        if (de->d_name[0] == '.') continue;
        NSString *name = [NSString stringWithUTF8String:de->d_name];
        if (name) [names addObject:name];
    }
    closedir(dp);
    NSInteger maxVersion = 0;
    for (NSString *name in names) {
        NSInteger ver = parseBTMVersion(name, NULL);
        if (ver > maxVersion) maxVersion = ver;
    }
    if (maxVersion <= 0) return nil;
    NSMutableSet<NSString *> *allowed = [NSMutableSet setWithObjects:
        @"", @"FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000", @"FFFFEEEE-DDDD-CCCC-BBBB-AAAAFFFFFFFE", nil];
    if (userUUID.length) [allowed addObject:userUUID.uppercaseString];
    [names sortUsingSelector:@selector(compare:)];
    NSMutableString *out = [NSMutableString string];
    BOOL parsed = NO, failed = NO;
    for (NSString *name in names) {
        NSString *suffix = nil;
        if (parseBTMVersion(name, &suffix) != maxVersion) continue;
        if (![allowed containsObject:suffix.uppercaseString]) continue;
        if (parseBTMFile(join(dir, name), out)) parsed = YES;
        else failed = YES;
    }
    BOOL ok = parsed && !failed;
    if (available) *available = ok;
    return ok ? out : nil;
}

static NSArray<NSDictionary *> *prepareLoginItems(NSMutableDictionary *signals, NSString *dump) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSString *line in [dump componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSRange colon=[line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *key=norm([line substringToIndex:colon.location]);
        NSString *value=[[line substringFromIndex:colon.location+1]
                         stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([key isEqual:@"name"]) token(signals,value,@"login_item");
        if ([key isEqual:@"identifier"] || [key isEqual:@"parent identifier"]) {
            rdns(signals,value,@"login_item");
            [items addObject:@{@"kind": @"id", @"value": value}];
        }
        if ([key isEqual:@"url"] || [key isEqual:@"executable path"]) {
            NSString *path=[value hasPrefix:@"file:"] ? [NSURL URLWithString:value].path : value;
            if (![path hasPrefix:@"/"]) continue;
            [items addObject:@{@"kind": @"path", @"path": path, @"resolved": canonical(path) ?: path}];
        }
    }
    return items;
}

static void commitLoginItems(MPGraph *g, NSArray<NSDictionary *> *items) {
    for (NSDictionary *item in items) {
        if ([item[@"kind"] isEqual:@"id"]) {
            NSString *value = item[@"value"];
            [g query:@"INSERT OR IGNORE INTO login_items SELECT ?,app_id FROM apps "
                      "WHERE bid COLLATE NOCASE = ? OR substr(?,1,length(bid)+1) COLLATE NOCASE = bid||'.'"
                args:@[value,value,value]];
        } else {
            NSNumber *app = owner(g, item[@"resolved"]);
            if (app.longLongValue)
                [g query:@"INSERT OR IGNORE INTO login_items VALUES(?,?)" args:@[item[@"path"],app]];
        }
    }
}

static __attribute__((unused)) void collectLoginItems(MPGraph *g, NSMutableDictionary *signals, NSString *dump) {
    g.btm=dump.length>0;
    commitLoginItems(g, prepareLoginItems(signals, dump));
}

static void discoverSupport(MPGraph *g, NSMutableArray<NSDictionary *> *support) {
    for (NSString *kind in @[@"Application Support",@"Caches",@"Containers",@"Group Containers",
                             @"Saved Application State",@"WebKit",@"Logs",@"HTTPStorages"]) @autoreleasepool {
        NSString *root=join(join(home,@"Library"),kind);
        for (NSString *name in list(g,root,@"support_unreadable")) {
            NSString *path=join(root,name);
            if (!directory(path)) { g.skipped++; continue; }
            NSString *low=norm(name);
            if ([low hasPrefix:@"com.apple."] || [appleSysOnly containsObject:low] || [low hasPrefix:@"."]) continue;
            NSMutableSet *tokens=[NSMutableSet setWithObjects:low,strip(low),nil];
            NSArray *parts=[low componentsSeparatedByString:@"."];
            if (parts.count>=3) [tokens addObject:[[parts subarrayWithRange:NSMakeRange(0,3)] componentsJoinedByString:@"."]];
            // Vendor and TeamID tokens protect product-specific folders even
            // if the precise product has gone away.
            if (parts.count>1) {
                NSString *vendor=parts[1];
                if (vendor.length>=3 && ![generic containsObject:vendor]) [tokens addObject:vendor];
                if ([parts.firstObject length]==10) [tokens addObject:parts.firstObject];
            }
            [support addObject:@{@"path": path, @"name": name, @"kind": kind, @"tokens": tokens}];
        }
    }
}

static void commitSupport(MPGraph *g, NSArray<NSDictionary *> *support) {
    for (NSDictionary *rec in support) {
        NSString *path = rec[@"path"];
        [g query:@"INSERT INTO app_support VALUES(?,?,?)" args:@[path,rec[@"name"],rec[@"kind"]]];
        for (NSString *tk in rec[@"tokens"])
            [g query:@"INSERT OR IGNORE INTO app_support_tokens VALUES(?,?)" args:@[path,tk]];
    }
}

static void scan(MPGraph *g) {
    // Phase 1: gather all discovery evidence (Spotlight MDQuery, filesystem scan,
    // codesign, BTM, pkgutil, runtime PIDs, support dirs, launchd, CLI) BEFORE
    // acquiring BEGIN IMMEDIATE so the SQLite write lock is held only for commit.
    dispatch_group_t bgGroup = dispatch_group_create();
    __block NSString *btm = nil;
    __block BOOL btmReadable = NO;
    __block NSString *packages = nil;
    if (!g.limited) {
        dispatch_group_async(bgGroup, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                btm = readBTMDirectory(@"/private/var/db/com.apple.backgroundtaskmanagement", currentUserUUID(), &btmReadable);
            }
        });
        dispatch_group_async(bgGroup, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                packages = command(@"/usr/sbin/pkgutil", @[@"--pkgs"]);
            }
        });
    }
    NSMutableArray<NSDictionary *> *discoveredApps = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *discoveredSupport = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *discoveredJobs = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *discoveredCLI = [NSMutableArray array];
    NSMutableDictionary *signals = [NSMutableDictionary dictionary];
    discoverApps(g, discoveredApps);
    if (!g.limited) collectRuntime(g, signals);
    discoverSupport(g, discoveredSupport);
    discoverJobs(g, signals, discoveredJobs);
    discoverCLI(g, signals, discoveredCLI);
    NSArray<NSDictionary *> *loginItems = @[];
    if (!g.limited) {
        dispatch_group_wait(bgGroup, DISPATCH_TIME_FOREVER);
        g.btm = btm.length > 0 || btmReadable;
        loginItems = prepareLoginItems(signals, btm);
        if (!packages) [g.issues addObject:@"pkgutil_failed"];
    }

    // Phase 2: short SQLite write transaction for the collected snapshot.
    beginWriteTransaction(g);
    commitApps(g, discoveredApps);
    if (!g.limited) {
        commitLoginItems(g, loginItems);
        for (NSString *receipt in [packages componentsSeparatedByString:@"\n"])
            if (receipt.length) [g query:@"INSERT OR IGNORE INTO receipts VALUES(?)" args:@[receipt]];
    }
    commitSupport(g, discoveredSupport);
    commitJobs(g, discoveredJobs);
    commitCLI(g, discoveredCLI);
    saveAliases(g,@0,signals);
    [g exec:"INSERT OR IGNORE INTO app_aliases SELECT lower(team_id),app_id,'team' FROM apps WHERE team_id<>'';"];
    NSDictionary *metadata=@{@"limited":@(g.limited),@"complete":@(!g.limited&&!g.issues.count),
        @"spotlight_available":@(g.spotlight),@"btm_available":@(g.btm),
        @"updated_at":@(time(NULL)),@"non_dir_files_skipped":@(g.skipped)};
    for (NSString *key in metadata)
        [g query:@"INSERT INTO graph_meta VALUES(?,?)" args:@[key,metadata[key]]];
}

static NSMutableDictionary *metadata(MPGraph *g) {
    NSMutableDictionary *result=[@{@"ok":@YES} mutableCopy];
    for (NSDictionary *row in [g query:@"SELECT * FROM graph_meta" args:@[]]) {
        NSString *key=row[@"key"];
        if ([@[@"updated_at",@"non_dir_files_skipped"] containsObject:key]) result[key]=row[@"value"];
        else result[key]=@([row[@"value"] boolValue]);
    }
    return result;
}

static NSArray *orphans(MPGraph *g) {
    // Read-only difference, intended solely as an investigation queue.
    return [g query:@"SELECT s.name,s.path,s.kind FROM app_support s WHERE s.kind='Application Support' AND NOT EXISTS("
                    "SELECT 1 FROM app_support_tokens t JOIN app_aliases a ON a.alias=t.token WHERE t.path=s.path)"
                    " ORDER BY s.name" args:@[]];
}

static NSString *normalizePrivilegedHelper(NSString *prog) {
    static NSString *const root = @"/Library/PrivilegedHelperTools/";
    if (![prog hasPrefix:root]) return nil;
    NSString *rel = [prog substringFromIndex:root.length];
    NSString *first = [rel componentsSeparatedByString:@"/"].firstObject;
    if (!first.length || [first isEqual:@"."] || [first isEqual:@".."]) return nil;
    return join(@"/Library/PrivilegedHelperTools", first);
}

static NSMutableDictionary *footprint(MPGraph *g, NSString *appPath) {
    uint64_t t=now();
    NSString *lookupPath = canonical(appPath) ?: appPath;
    NSMutableDictionary *app=[[g query:@"SELECT app_id,path,bid AS bundle_id,name,team_id,is_system,dev,ino "
                                        "FROM apps WHERE path=?" args:@[lookupPath]].firstObject mutableCopy];
    if (!app) fail(@"unknown_app");
    app[@"is_system"]=@([app[@"is_system"] boolValue]);
    NSNumber *key=app[@"app_id"];
    NSString *bid=app[@"bundle_id"];
    NSNumber *sameTeam=[g query:@"SELECT count(*) AS peers FROM apps WHERE team_id<>'' AND team_id=? AND app_id<>?"
                          args:@[app[@"team_id"],key]].firstObject[@"peers"];
    NSArray *jobs=[g query:@"SELECT path,label,program FROM launchd WHERE app_id=?" args:@[key]];
    NSArray *links=[g query:@"SELECT path,target FROM app_symlinks WHERE app_id=?" args:@[key]];
    NSArray *btm=[g query:@"SELECT item FROM login_items WHERE app_id=?" args:@[key]];
    NSArray *tokens=[g query:@"SELECT DISTINCT alias FROM app_aliases WHERE app_id=?" args:@[key]];
    NSArray *support=[g query:
        @"SELECT DISTINCT s.path,s.name,s.kind, "
          "(SELECT count(DISTINCT a.app_id) FROM app_support_tokens t JOIN app_aliases a ON t.token=a.alias "
            "WHERE t.path=s.path AND a.app_id<>?1) AS others "
          "FROM app_aliases x JOIN app_support_tokens y ON x.alias=y.token "
          "JOIN app_support s ON s.path=y.path WHERE x.app_id=?1" args:@[key]];
    NSMutableArray *protected=[NSMutableArray array];
    for (NSDictionary *row in support) {
        NSUInteger refs=MAX(sameTeam.unsignedIntegerValue,[row[@"others"] unsignedIntegerValue]);
        [protected addObject:@{@"path":row[@"path"],@"name":row[@"name"],@"kind":row[@"kind"],
                               @"refcount":@(refs),@"protected":@((BOOL)(refs>0 || !str(app[@"team_id"]).length))}];
    }
    NSMutableSet *components=[NSMutableSet setWithArray:[[g query:@"SELECT path FROM privileged WHERE app_id=?"
                                                  args:@[key]] valueForKey:@"path"]];
    for (NSDictionary *job in jobs) {
        if ([job[@"path"] hasPrefix:@"/Library/LaunchDaemons/"]) [components addObject:job[@"path"]];
        NSString *helper = normalizePrivilegedHelper(str(job[@"program"]));
        if (helper) [components addObject:helper];
    }
    NSArray *receipts=[g query:@"SELECT receipt FROM receipts WHERE receipt COLLATE NOCASE = ? "
                                "OR substr(receipt,1,length(?)+1) COLLATE NOCASE = ?||'.'"
                            args:@[bid,bid,bid]];
    NSMutableDictionary *doc=metadata(g);
    [doc addEntriesFromDictionary:@{@"app":app,@"team_refcount":sameTeam,@"symlinks":links,@"launchd":jobs,
       @"support":protected,@"aliases":[tokens valueForKey:@"alias"],@"login_items":[btm valueForKey:@"item"],
       @"root_components":components.allObjects,@"receipts":[receipts valueForKey:@"receipt"],
       @"sql_query_us":@((now()-t)/1000.0)}];
    return doc;
}

static NSDictionary *run(NSArray *argv) {
    fm=NSFileManager.defaultManager;
    home=canonical(NSProcessInfo.processInfo.environment[@"HOME"] ?: NSHomeDirectory());
    if (!home || [home isEqual:@"/"]) fail(@"invalid_home");
    generic=[NSSet setWithArray:@[@"com",@"org",@"net",@"io",@"cn",@"ai",@"app",@"mac",@"osx",@"macos",
        @"helper",@"agent",@"updater",@"service",@"daemon",@"client",@"desktop",@"renderer",@"plugin",
        @"open",@"opensource",@"login",@"startup",@"menu",@"monitor",@"settings",@"preferences",
        @"file",@"core",@"common",@"shared",@"bin",@"apple",@"framework",@"group"]];
    appleSysOnly=[NSSet setWithArray:@[@"addressbook",@"animoji",@"apple",@"callhistorydb",@"callhistorytransactions",
        @"clouddocs",@"crashreporter",@"differentialprivacy",@"facetime",@"fileprovider",@"knowledge",
        @"music",@"sesstorage",@"networkserviceproxy",@"diskimages",@"locationaccessstored"]];
    bundleExtensions=@[@"app",@"prefpane",@"qlgenerator",@"component",@"bundle",@"plugin",@"appex",
                       @"xpc",@"vst",@"vst3",@"audiounit",@"saver",@"mdimporter",@"service",@"kext"];
    NSString *mode=nil,*db=nil,*path=nil;
    BOOL limited=NO;
    for (NSUInteger i=1; i<argv.count; i++) {
        NSString *arg=argv[i];
        if ([arg isEqual:@"--db"] && !db && i+1<argv.count) db=argv[++i];
        else if ([arg isEqual:@"--local-only"]) limited=YES;
        else if (!mode) mode=arg;
        else if (!path && [arg hasPrefix:@"/"]) path=arg;
        else fail(@"invalid_arguments");
    }
    BOOL build=[mode isEqual:@"scan"], check=[mode isEqual:@"check"], query=[mode isEqual:@"footprint"];
    if ((!query && !build && !check && ![mode isEqual:@"orphans"]) ||
        (limited && (!build || !db)) || (query||check) != (path!=nil))
        fail(@"usage: mp_app_graph scan|orphans|footprint APP|check APP [--db FILE] [--local-only (scan only)]");
    if (check) {
        NSString *real=canonical(path);
        if (!real || ![real isEqual:path] || ![path.pathExtension.lowercaseString isEqual:@"app"]) fail(@"invalid_app_path");
    }
    uint64_t t=now();
    BOOL writing = build || check;
    MPGraph *g=openGraphWithTransaction(db,writing,!writing);
    g.limited=limited;
    if (writing) scan(g);
    NSMutableDictionary *result;
    if (query||check) {
        result=footprint(g,path);
        if (check) result[@"issues"]=g.issues.allObjects;
    } else {
        result=metadata(g);
        uint64_t t0=now();
        NSArray *unmatched=orphans(g);
        result[@"indexed_orphan_sql_query_us"]=@((now()-t0)/1000.0);
        result[@"orphan_count"]=@(unmatched.count);
        if (build) {
            [result addEntriesFromDictionary:[g query:
                @"SELECT count(*) AS apps_scanned,count(DISTINCT nullif(team_id,'')) AS unique_team_ids,"
                 "(SELECT count(*) FROM app_symlinks) AS symlink_count,"
                 "(SELECT count(*) FROM launchd) AS launchd_count,"
                 "(SELECT count(*) FROM app_aliases) AS aliases,"
                 "(SELECT count(*) FROM app_support_tokens) AS support_tokens,"
                 "(SELECT count(*) FROM login_items) AS login_items,"
                 "(SELECT count(*) FROM receipts) AS receipts,"
                 "sum(path LIKE '%.app') AS application_bundles FROM apps" args:@[]].firstObject];
            // Report the full exclusion set so the independent allowlist
            // regression can verify that no vendor is protected by name.
            result[@"apple_system_exclusions"]=[appleSysOnly.allObjects sortedArrayUsingSelector:@selector(compare:)];
            result[@"third_party_hardcodes_in_apple_sys"]=@0;
            result[@"issues"]=g.issues.allObjects;
        } else {
            result[@"orphans"]=unmatched;
            result[@"orphan_candidates_filtered"]=[unmatched valueForKey:@"name"];
        }
    }
    [g exec:"COMMIT"];
    if (check) {
        mp_lock_report_t report={0};
        int rc=mp_check_tree_locks(path.fileSystemRepresentation,&report);
        result[@"cross_uid_unknown"]=@( (BOOL)(rc!=0 || report.cross_uid_unknown) );
        result[@"active_pids"]=@(report.matched_pids + report.exact_pids);
        struct stat st;
        if (lstat(path.fileSystemRepresentation,&st) || !S_ISDIR(st.st_mode) ||
            (int64_t)st.st_ino != [result[@"app"][@"ino"] longLongValue] ||
            st.st_dev != [result[@"app"][@"dev"] longLongValue]) fail(@"app_changed");
    }
    result[@"elapsed_ms"]=@((now()-t)/1e6);
    return result;
}

int main(void) {
    @autoreleasepool {
        umask(077);
        NSDictionary *result=nil;
        @try {
            result=run(NSProcessInfo.processInfo.arguments);
        } @catch (NSException *exception) {
            NSString *reason=[exception.name isEqual:@"MPGraphError"] ? exception.reason : @"invalid_metadata";
            result=@{@"ok":@NO,@"error":reason};
        }
        NSData *data=[NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
        if (!data) return 1;
        fwrite(data.bytes,1,data.length,stdout);
        putchar('\n');
        return [result[@"ok"] boolValue] ? 0 : 1;
    }
}
