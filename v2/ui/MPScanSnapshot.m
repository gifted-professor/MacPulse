#import "MPScanSnapshot.h"
#include <sys/stat.h>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>

/* Older snapshots omit some fields. Explicit nulls or wrong types must
 * never be interpreted as "false", "no dependencies" or "no links". */
static BOOL MPScanValidFields(NSDictionary *item) {
    if (![item isKindOfClass:NSDictionary.class] ||
        ![item[@"path"] isKindOfClass:NSString.class] || ![item[@"path"] isAbsolutePath]) return NO;
    for (NSString *key in @[@"tier", @"recommended_action"]) {
        if (item[key] && ![item[key] isKindOfClass:NSString.class]) return NO;
    }
    for (NSString *key in @[@"partial", @"can_trash", @"can_offload", @"is_dir",
                            @"is_package", @"shared_links", @"file_count", @"newest_age_days"]) {
        if (item[key] && ![item[key] isKindOfClass:NSNumber.class]) return NO;
    }
    NSDictionary *identity = item[@"identity"];
    if (identity) {
        if (![identity isKindOfClass:NSDictionary.class]) return NO;
        for (NSString *key in @[@"device", @"inode", @"mode", @"mtime_ns", @"ctime_ns"]) {
            if (![identity[key] isKindOfClass:NSNumber.class]) return NO;
        }
    }
    NSDictionary *safety = item[@"safety"];
    if (safety) {
        if (![safety isKindOfClass:NSDictionary.class] ||
            ![safety[@"hard_protected"] isKindOfClass:NSNumber.class]) return NO;
        for (NSString *key in @[@"active_procs", @"launchd_refs", @"symlink_refs"]) {
            if (safety[key] && ![safety[key] isKindOfClass:NSArray.class]) return NO;
        }
    }
    return YES;
}

BOOL MPScanMatchesVolume(NSDictionary *result, NSString *volume) {
    if (![volume isKindOfClass:NSString.class] || !volume.isAbsolutePath ||
        ![result isKindOfClass:NSDictionary.class] ||
        ![result[@"schema_version"] isKindOfClass:NSNumber.class] ||
        ![result[@"schema_version"] isEqual:@4] ||
        ![result[@"volume"] isKindOfClass:NSDictionary.class] ||
        ![result[@"volume"][@"path"] isKindOfClass:NSString.class] ||
        ![result[@"volume"][@"path"] isEqual:volume] ||
        ![result[@"stats"] isKindOfClass:NSDictionary.class] ||
        ![result[@"items"] isKindOfClass:NSArray.class]) return NO;
    for (NSDictionary *row in result[@"items"]) {
        if (!MPScanValidFields(row) ||
            ![row[@"sub_items"] isKindOfClass:NSArray.class]) return NO;
        for (NSDictionary *child in row[@"sub_items"]) {
            if (!MPScanValidFields(child) ||
                (([row[@"tier"] isEqual:@"protected"] || [row[@"partial"] boolValue] ||
                  [row[@"safety"][@"hard_protected"] boolValue]) &&
                 ([child[@"can_trash"] boolValue] || [child[@"can_offload"] boolValue])) ||
                ![[child[@"path"] stringByDeletingLastPathComponent] isEqual:row[@"path"]]) return NO;
        }
    }
    return YES;
}

BOOL MPScanPackagePath(NSString *path) {
    static NSSet<NSString *> *extensions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        extensions = [NSSet setWithArray:@[@"app", @"photoslibrary", @"musiclibrary", @"tvlibrary",
            @"fcpbundle", @"logicx", @"xcodeproj", @"xcworkspace", @"sparsebundle", @"framework",
            @"appex", @"prefpane", @"qlgenerator", @"bundle", @"xpc", @"plugin", @"component", @"kext"]];
    });
    for (NSString *part in path.pathComponents)
        if ([extensions containsObject:part.pathExtension.lowercaseString]) return YES;
    return NO;
}

BOOL MPScanItemUnchanged(NSDictionary *item) {
    if (!MPScanValidFields(item)) return NO;
    NSString *path = item[@"path"];
    NSDictionary *ident = item[@"identity"];
    if (!ident || [item[@"partial"] boolValue] ||
        [item[@"tier"] isEqual:@"protected"] || [item[@"safety"][@"hard_protected"] boolValue] ||
        [item[@"safety"][@"active_procs"] count]) return NO;
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) || [item[@"is_package"] boolValue] ||
        MPScanPackagePath(path)) return NO;
    if ([item[@"is_dir"] boolValue]) {
        if (!S_ISDIR(st.st_mode) || ![item[@"is_package"] isEqual:@NO]) return NO;
    } else if (!S_ISREG(st.st_mode) || st.st_nlink != 1) return NO;
    return [ident[@"device"] isEqual:@(st.st_dev)] && [ident[@"inode"] isEqual:@(st.st_ino)] &&
           [ident[@"mode"] isEqual:@(st.st_mode)] &&
           [ident[@"mtime_ns"] isEqual:@(st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec)] &&
           [ident[@"ctime_ns"] isEqual:@(st.st_ctimespec.tv_sec * 1000000000LL + st.st_ctimespec.tv_nsec)];
}

BOOL MPScanAllowsAction(NSDictionary *item, NSString *action) {
    if (!MPScanValidFields(item) || ![action isKindOfClass:NSString.class]) return NO;
    NSDictionary *safety = item[@"safety"];
    if (![safety isKindOfClass:NSDictionary.class] || ![safety[@"hard_protected"] isEqual:@NO] ||
        ![safety[@"active_procs"] isEqual:@[]] || ![safety[@"launchd_refs"] isEqual:@[]] ||
        ![safety[@"symlink_refs"] isEqual:@[]] || !item[@"is_dir"] ||
        ![item[@"partial"] isEqual:@NO] || (item[@"shared_links"] && ![item[@"shared_links"] isEqual:@0]) ||
        ![item[@"identity"] isKindOfClass:NSDictionary.class] ||
        ![item[@"recommended_action"] isEqual:action]) return NO;
    BOOL directory = [item[@"is_dir"] isEqual:@YES];
    mode_t mode = [item[@"identity"][@"mode"] unsignedShortValue];
    if ([item[@"is_package"] boolValue] || MPScanPackagePath(item[@"path"]) ||
        (directory ? (!S_ISDIR(mode) || ![item[@"is_package"] isEqual:@NO]) :
                     (!S_ISREG(mode) || ![item[@"is_dir"] isEqual:@NO]))) return NO;
    if ([action isEqual:@"trash"])
        return !directory && [item[@"tier"] isEqual:@"safe"] && [item[@"can_trash"] isEqual:@YES] &&
               [item[@"can_offload"] isEqual:@NO];
    return [action isEqual:@"move_external"] && [item[@"tier"] isEqual:@"review"] &&
           [item[@"can_offload"] isEqual:@YES] && [item[@"can_trash"] isEqual:@NO];
}

BOOL MPAppendTrashEvent(NSString *logPath, NSDictionary *event) {
    NSString *dir = logPath.stringByDeletingLastPathComponent;
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                  attributes:@{NSFilePosixPermissions:@0700} error:NULL]) return NO;
    NSISO8601DateFormatter *fmt = [NSISO8601DateFormatter new];
    fmt.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
    NSMutableDictionary *entry = [event mutableCopy];
    entry[@"timestamp"] = [fmt stringFromDate:NSDate.date];
    NSData *json = [NSJSONSerialization dataWithJSONObject:entry options:0 error:NULL];
    if (!json.length) return NO;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    int fd = open(logPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_NOFOLLOW | O_APPEND | O_CLOEXEC | O_NONBLOCK, 0600);
    if (fd < 0) return NO;
    struct stat st;
    BOOL ok = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_nlink == 1 &&
              st.st_uid == getuid() && (st.st_mode & 077) == 0 && flock(fd, LOCK_EX | LOCK_NB) == 0 &&
              write(fd, line.bytes, line.length) == (ssize_t)line.length && fsync(fd) == 0;
    close(fd);
    return ok;
}
