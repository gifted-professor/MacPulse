#import "MPScanSnapshot.h"
#include <sys/stat.h>

BOOL MPScanMatchesVolume(NSDictionary *result, NSString *volume) {
    if (![result isKindOfClass:NSDictionary.class] ||
        ![result[@"volume"] isKindOfClass:NSDictionary.class] ||
        ![result[@"volume"][@"path"] isEqual:volume] ||
        ![result[@"stats"] isKindOfClass:NSDictionary.class] ||
        ![result[@"items"] isKindOfClass:NSArray.class]) return NO;
    for (NSDictionary *row in result[@"items"]) {
        if (![row isKindOfClass:NSDictionary.class] || ![row[@"path"] isKindOfClass:NSString.class] ||
            ![row[@"sub_items"] isKindOfClass:NSArray.class]) return NO;
        for (NSDictionary *child in row[@"sub_items"]) {
            if (![child isKindOfClass:NSDictionary.class] ||
                ![child[@"path"] isKindOfClass:NSString.class] ||
                ![[child[@"path"] stringByDeletingLastPathComponent] isEqual:row[@"path"]]) return NO;
        }
    }
    return YES;
}

BOOL MPScanItemUnchanged(NSDictionary *item) {
    NSString *path = item[@"path"];
    NSDictionary *ident = item[@"identity"];
    if (![path isKindOfClass:NSString.class] || !path.isAbsolutePath ||
        ![ident isKindOfClass:NSDictionary.class] || [item[@"partial"] boolValue] ||
        [item[@"tier"] isEqual:@"protected"] || [item[@"safety"][@"hard_protected"] boolValue] ||
        [item[@"safety"][@"active_procs"] count]) return NO;
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) || !(S_ISREG(st.st_mode) || S_ISDIR(st.st_mode))) return NO;
    return [ident[@"device"] isEqual:@(st.st_dev)] && [ident[@"inode"] isEqual:@(st.st_ino)] &&
           [ident[@"mode"] isEqual:@(st.st_mode)] &&
           [ident[@"mtime_ns"] isEqual:@(st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec)] &&
           [ident[@"ctime_ns"] isEqual:@(st.st_ctimespec.tv_sec * 1000000000LL + st.st_ctimespec.tv_nsec)];
}
