/* ~/.config/macpulse/safety_policy.json, read under the same trust rule as
 * scan_safety.py: a regular file that only this account can have written.
 * Header only, so each reader keeps its small test target. */
#ifndef MP_POLICY_FILE_H
#define MP_POLICY_FILE_H
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#define MP_POLICY_MAX_BYTES 262144

typedef enum {
    MP_POLICY_ABSENT,
    MP_POLICY_LOADED,
    MP_POLICY_REJECTED,        /* exists, but with a wrong owner, mode, size or content */
} mp_policy_state_t;

/* Keep in sync with _POLICY_KEYS in scan_safety.py. */
static inline BOOL MPSafetyPolicyKeysValid(NSDictionary *document) {
    NSSet *known = [NSSet setWithObjects:@"project_roots", @"service_trees", @"link_dirs", @"recovery_prefixes",
                    @"protected_globs", @"render_temp_dirs", @"render_artifact_globs", @"alerts", @"vps_script",
                    @"protected_daemons", nil];
    return [[NSSet setWithArray:document.allKeys] isSubsetOfSet:known];
}

/* Any JSON settings file of this account. The checks apply to the opened file, so
 * swapping the path has no effect. A file named safety_policy.json must also pass
 * the key check, whoever reads it. */
static inline NSDictionary *MPPolicyDocument(NSString *path, mp_policy_state_t *state) {
    int fd = open(path.fileSystemRepresentation ?: "", O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        if (state) *state = errno == ENOENT || errno == ENOTDIR ? MP_POLICY_ABSENT : MP_POLICY_REJECTED;
        return nil;
    }
    if (state) *state = MP_POLICY_REJECTED;
    struct stat st;
    NSMutableData *raw = nil;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == getuid() && !(st.st_mode & (S_IWGRP | S_IWOTH)) &&
        st.st_size > 0 && st.st_size <= MP_POLICY_MAX_BYTES) {
        raw = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
        size_t done = 0;
        while (done < raw.length) {
            ssize_t n = read(fd, (char *)raw.mutableBytes + done, raw.length - done);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            done += (size_t)n;
        }
        if (done != raw.length) raw = nil;
    }
    close(fd);
    id document = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL] : nil;
    if (![document isKindOfClass:NSDictionary.class]) return nil;
    if ([path.lastPathComponent isEqualToString:@"safety_policy.json"] && !MPSafetyPolicyKeysValid(document)) return nil;
    if (state) *state = MP_POLICY_LOADED;
    return document;
}

/* The safety policy. A misspelled key rejects the whole file, as in scan_safety.py:
 * ignoring it would silently drop a protection the user believes is on. */
static inline NSDictionary *MPSafetyPolicyDocument(NSString *path, mp_policy_state_t *state) {
    NSDictionary *document = MPPolicyDocument(path, state);
    if (!document || MPSafetyPolicyKeysValid(document)) return document;
    if (state) *state = MP_POLICY_REJECTED;
    return nil;
}

#endif
