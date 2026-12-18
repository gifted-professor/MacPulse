#define _DARWIN_C_SOURCE
#include "mp_bulk.h"

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <time.h>
#include <unistd.h>

#define DATA_ROOT "/System/Volumes/Data"
#define BLOCKED_MOUNT (DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER)

typedef struct {
    char *alias, *canonical;
} firmlink_t;

typedef struct {
    bool smbfs, autofs, fskit, simulator;
    int failures;
} mount_audit_t;

struct mp_bulk {
    char root[PATH_MAX], supplied_root[PATH_MAX];
    dev_t root_dev, data_dev;
    firmlink_t *links;
    size_t link_count;
    char **mounts;
    size_t mount_count;
    mount_audit_t *audit; /* enabled only for the single-threaded root smoke */
};

static int fail(int error) {
    errno = error;
    return -1;
}

static bool below(const char *path, const char *base) {
    size_t n = strlen(base);
    return strncasecmp(path, base, n) == 0 &&
           (path[n] == 0 || path[n] == '/' || n == 1);
}

int mp_bulk_normalize(const char *path, char out[PATH_MAX]) {
    if (!path || *path != '/') return fail(EINVAL);
    char result[PATH_MAX];
    size_t len = 0;
    while (*path) {
        while (*path == '/') path++;
        size_t n = strcspn(path, "/");
        if (!n) break;
        if (n == 2 && !strncmp(path, "..", n)) return fail(EINVAL);
        if (!(n == 1 && *path == '.')) {
            if (len == 0 && n == 3) {
                const char *alias = !strncasecmp(path, "tmp", 3) ? "/private/tmp" :
                                    !strncasecmp(path, "var", 3) ? "/private/var" :
                                    !strncasecmp(path, "etc", 3) ? "/private/etc" : NULL;
                if (alias) {
                    memcpy(result, alias, 12);
                    len = 12;
                    path += n;
                    continue;
                }
            }
            if (n + 1 >= sizeof(result) - len) return fail(ENAMETOOLONG);
            result[len++] = '/';
            memcpy(result + len, path, n);
            len += n;
        }
        path += n;
    }
    if (!len) result[len++] = '/';
    result[len] = 0;
    memcpy(out, result, len + 1);
    return 0;
}

static int load_firmlinks(mp_bulk_t *scan) {
    FILE *file = fopen("/usr/share/firmlinks", "r");
    if (!file) return -1;
    char *line = NULL;
    size_t cap = 0;
    int rc = -1;
    while (getline(&line, &cap, file) >= 0) {
        line[strcspn(line, "\r\n")] = 0;
        if (!*line || *line == '#') continue;
        char *rel = strchr(line, '\t');
        if (!rel || *line != '/') { errno = EINVAL; goto done; }
        *rel++ = 0;
        while (*rel == '/') rel++;
        if (!*rel) { errno = EINVAL; goto done; }
        if (scan->link_count >= SIZE_MAX / sizeof(firmlink_t)) { errno = EOVERFLOW; goto done; }
        firmlink_t *links = realloc(scan->links, (scan->link_count + 1) * sizeof(*links));
        if (!links) goto done;
        scan->links = links;
        char alias[PATH_MAX];
        if (snprintf(alias, sizeof(alias), DATA_ROOT "/%s", rel) >= PATH_MAX) {
            errno = ENAMETOOLONG;
            goto done;
        }
        firmlink_t *link = &links[scan->link_count++];
        *link = (firmlink_t){ .canonical = strdup(line), .alias = strdup(alias) };
        if (!link->canonical || !link->alias) goto done;
    }
    if (feof(file) && scan->link_count) rc = 0;
    else errno = EIO;
done:
    free(line);
    fclose(file);
    return rc;
}

static const firmlink_t *alias_for(mp_bulk_t *scan, const char *path) {
    if (!below(path, DATA_ROOT)) return NULL;
    const firmlink_t *best = NULL;
    for (size_t i = 0; i < scan->link_count; i++) {
        const firmlink_t *link = &scan->links[i];
        if (below(path, link->alias) && (!best || strlen(link->alias) > strlen(best->alias)))
            best = link;
    }
    return best;
}

int mp_bulk_canonical(mp_bulk_t *scan, const char *path, char out[PATH_MAX]) {
    char normalized[PATH_MAX];
    if (mp_bulk_normalize(path, normalized)) return -1;
    const firmlink_t *link = alias_for(scan, normalized);
    char routed[PATH_MAX];
    const char *result = normalized;
    if (link) {
        const char *suffix = normalized + strlen(link->alias);
        if (snprintf(routed, PATH_MAX, "%s%s", link->canonical, suffix) >= PATH_MAX)
            return fail(ENAMETOOLONG);
        result = routed;
    }
    /* The CLI may still use the supplied spelling in --dirty-dirs.
     * Only translate that exact original prefix, never fold a sibling. */
    size_t n = strlen(scan->supplied_root);
    if (n && !strncmp(result, scan->supplied_root, n) && (!result[n] || result[n] == '/')) {
        if (snprintf(out, PATH_MAX, "%s%s", scan->root, result + n) >= PATH_MAX)
            return fail(ENAMETOOLONG);
    } else {
        memcpy(out, result, strlen(result) + 1);
    }
    return 0;
}

static bool fskit(const struct statfs *fs) {
#ifdef MNT_EXT_FSKIT
    if (fs->f_flags_ext & MNT_EXT_FSKIT) return true;
#endif
    const char *type = fs->f_fstypename;
    return !strncasecmp(type, "fskit", 5) || !strcasecmp(type, "devicefs");
}

static bool simulator(const char *path) {
    return strcasestr(path, "/CoreSimulator/") != NULL;
}

/* A dirty path can arrive without a parent bulk record. Snapshot mount
 * boundaries without doing I/O on any mounted network filesystem. Only
 * an explicitly selected local volume may establish a new scan root. */
static int load_mounts(mp_bulk_t *scan) {
    struct statfs *fs = NULL;
    int count;
    for (;;) {
        int n = getfsstat(NULL, 0, MNT_NOWAIT);
        if (n < 0) return -1;
        if (n >= INT_MAX / (int)sizeof(*fs) - 8) return fail(EOVERFLOW);
        int cap = n + 8;
        fs = calloc((size_t)cap, sizeof(*fs));
        if (!fs) return -1;
        count = getfsstat(fs, (int)(cap * sizeof(*fs)), MNT_NOWAIT);
        if (count > 0 && count < cap) break;
        free(fs);
        if (count <= 0) return fail(count ? errno : EIO);
    }
    scan->mounts = calloc((size_t)count, sizeof(*scan->mounts));
    int rc = -1;
    if (!scan->mounts) goto done;
    for (int i = 0; i < count; i++) {
        char mount[PATH_MAX];
        if (mp_bulk_canonical(scan, fs[i].f_mntonname, mount)) goto done;
        if (!strcmp(mount, "/")) continue;
        const char *type = fs[i].f_fstypename;
        if (!strcmp(mount, DATA_ROOT) && !strcmp(scan->root, "/") &&
            !strcmp(type, "apfs") && (fs[i].f_flags & MNT_LOCAL) && !fskit(fs+i))
            continue;
        if (below(scan->root, mount)) {
            if (!(fs[i].f_flags & MNT_LOCAL) || !strcasecmp(type, "smbfs") ||
                !strcasecmp(type, "autofs") || !strcasecmp(type, "devfs") ||
                fskit(fs+i) || simulator(mount)) {
                errno = EXDEV;
                goto done;
            }
        } else if (below(mount, scan->root)) {
            char *copy = strdup(mount);
            if (!copy) goto done;
            scan->mounts[scan->mount_count++] = copy;
        }
    }
    rc = 0;
done:
    free(fs);
    return rc;
}

static void clear_mounts(mp_bulk_t *scan) {
    for (size_t i = 0; i < scan->mount_count; i++) free(scan->mounts[i]);
    free(scan->mounts);
    scan->mounts = NULL;
    scan->mount_count = 0;
}

void mp_bulk_destroy(mp_bulk_t *scan) {
    if (!scan) return;
    for (size_t i = 0; i < scan->link_count; i++) {
        free(scan->links[i].alias);
        free(scan->links[i].canonical);
    }
    clear_mounts(scan);
    free(scan->links);
    free(scan);
}

const char *mp_bulk_root(const mp_bulk_t *scan) {
    return scan->root;
}

static bool crosses_mount(mp_bulk_t *scan, const char *path) {
    for (size_t i = 0; i < scan->mount_count; i++) {
        if (below(path, scan->mounts[i])) return true;
    }
    return false;
}

static int check_path(mp_bulk_t *scan, const char *path) {
    char clean[PATH_MAX];
    if (mp_bulk_normalize(path, clean)) return -1;
    if (strcmp(path, clean) || !below(path, scan->root) ||
        strncmp(path, scan->root, strlen(scan->root))) return fail(EINVAL);
    if (alias_for(scan, path) || crosses_mount(scan, path)) return fail(EXDEV);
    return 0;
}

mp_bulk_t *mp_bulk_create(const char *absolute_root) {
    mp_bulk_t *scan = calloc(1, sizeof(*scan));
    if (!scan) return NULL;
    struct stat root, data;
    int fd = -1;
    if (load_firmlinks(scan) || mp_bulk_canonical(scan, absolute_root, scan->root) ||
        load_mounts(scan) || check_path(scan, scan->root)) goto bad;
    /* The spelling returned by FSEvents is case-preserving, even when the
     * caller used different casing on a case-insensitive APFS volume. */
    char actual[PATH_MAX], canonical[PATH_MAX];
    fd = open(scan->root, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY);
    if (fd < 0 || fstat(fd, &root) || fcntl(fd, F_GETPATH, actual) < 0 ||
        mp_bulk_canonical(scan, actual, canonical)) goto bad;
    if (strcmp(scan->root, canonical)) {
        char original[PATH_MAX];
        strlcpy(original, scan->root, sizeof(original));
        strlcpy(scan->root, canonical, sizeof(scan->root));
        clear_mounts(scan);
        if (load_mounts(scan) || check_path(scan, canonical)) goto bad;
        if (crosses_mount(scan, original)) { errno = EXDEV; goto bad; }
        /* Refuse a concurrent rename outside the requested tree. Both
         * spellings must still identify this exact open directory. */
        struct stat supplied, resolved;
        if (fstatat(AT_FDCWD, original, &supplied, AT_SYMLINK_NOFOLLOW_ANY) ||
            fstatat(AT_FDCWD, canonical, &resolved, AT_SYMLINK_NOFOLLOW_ANY)) goto bad;
        if (root.st_dev != supplied.st_dev || root.st_ino != supplied.st_ino ||
            root.st_dev != resolved.st_dev || root.st_ino != resolved.st_ino) {
            errno = ESTALE;
            goto bad;
        }
        strlcpy(scan->supplied_root, original, sizeof(scan->supplied_root));
    }
    close(fd);
    scan->root_dev = scan->data_dev = root.st_dev;
    if (!strcmp(scan->root, "/") && !crosses_mount(scan, DATA_ROOT) &&
        !fstatat(AT_FDCWD, DATA_ROOT, &data, AT_SYMLINK_NOFOLLOW_ANY))
        scan->data_dev = data.st_dev;
    return scan;
bad: {
        int reason = errno;
        if (fd >= 0) close(fd);
        mp_bulk_destroy(scan);
        errno = reason;
        return NULL;
    }
}

static bool allowed_device(mp_bulk_t *scan, dev_t dev) {
    return dev == scan->root_dev || dev == scan->data_dev;
}

int mp_bulk_stat(mp_bulk_t *scan, const char *path, mp_entry_t *out) {
    struct stat st;
    if (check_path(scan, path) ||
        fstatat(AT_FDCWD, path, &st, AT_SYMLINK_NOFOLLOW_ANY)) return -1;
    if (!allowed_device(scan, st.st_dev)) return fail(EXDEV);
    if (!S_ISDIR(st.st_mode) && !S_ISREG(st.st_mode)) return fail(EINVAL);
    *out = (mp_entry_t){
        .path = path, .dev = st.st_dev, .ino = (int64_t)st.st_ino,
        .mtime = st.st_mtime, .is_dir = S_ISDIR(st.st_mode), .nlink = st.st_nlink,
        .logical_bytes = S_ISREG(st.st_mode) ? st.st_size : 0,
        .physical_bytes = S_ISREG(st.st_mode) ? st.st_blocks * 512 : 0
    };
    return 0;
}

#define COMMON_REQUIRED (ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_DEVID | \
                         ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FILEID)
#define COMMON_FIELDS (COMMON_REQUIRED | ATTR_CMN_FLAGS)
#define FILE_REQUIRED (ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
#define FILE_FIELDS (ATTR_FILE_LINKCOUNT | FILE_REQUIRED)

typedef struct {
    mp_entry_t item;
    const char *name;
    size_t name_len;
    uint32_t flags, mntstatus;
} bulk_record_t;

/* Kernel records are only 4-byte aligned. Check field lengths before
 * advancing and bound the variable-length reference before pointer math.
 * Optional attributes (FLAGS, LINKCOUNT, MOUNTSTATUS) may be omitted by
 * non-APFS local filesystems (e.g. FAT32/ExFAT/FUSE) and take safe defaults.
 * Returns 1 for a file/dir, 0 for an ignored type, -1 for an error record. */
static int decode_record(const unsigned char *record, size_t len, bulk_record_t *out) {
    size_t pos = sizeof(uint32_t);
    if (len < pos) return -1;
#define TAKE(value) do { \
    if (sizeof(value) > len - pos) return -1; \
    memcpy(&(value), record + pos, sizeof(value)); \
    pos += sizeof(value); \
} while (0)
    attribute_set_t attrs;
    TAKE(attrs);
    if (attrs.commonattr & ATTR_CMN_ERROR) {
        uint32_t errcode;
        TAKE(errcode);
        return fail(errcode ? (int)errcode : EIO);
    }
    if ((attrs.commonattr & COMMON_REQUIRED) != COMMON_REQUIRED ||
        (attrs.commonattr & ~COMMON_FIELDS) || attrs.volattr || attrs.forkattr)
        return -1;
    attrreference_t ref;
    dev_t dev;
    fsobj_type_t type;
    struct timespec mt;
    uint64_t ino;
    size_t name_ref = pos;
    TAKE(ref);
    TAKE(dev);
    TAKE(type);
    TAKE(mt);
    out->flags = 0;
    if (attrs.commonattr & ATTR_CMN_FLAGS) TAKE(out->flags);
    TAKE(ino);
    uint32_t links = 1;
    off_t physical = 0, logical = 0;
    out->mntstatus = 0;
    if (type == VDIR) {
        if ((attrs.dirattr & ~ATTR_DIR_MOUNTSTATUS) || attrs.fileattr) return -1;
        if (attrs.dirattr & ATTR_DIR_MOUNTSTATUS) TAKE(out->mntstatus);
    } else if (type == VREG) {
        if ((attrs.fileattr & FILE_REQUIRED) != FILE_REQUIRED ||
            (attrs.fileattr & ~FILE_FIELDS) || attrs.dirattr)
            return -1;
        if (attrs.fileattr & ATTR_FILE_LINKCOUNT) TAKE(links);
        TAKE(physical);
        TAKE(logical);
        if (physical < 0 || logical < 0 || !links) return -1;
    } else return 0;
#undef TAKE
    if (ref.attr_dataoffset < 0 || (size_t)ref.attr_dataoffset > len - name_ref) return -1;
    size_t offset = name_ref + (size_t)ref.attr_dataoffset;
    if (offset < pos || ref.attr_length < 2 || ref.attr_length > len - offset) return -1;
    const char *name = (const char *)record + offset;
    size_t n = ref.attr_length - 1;
    if (name[n] || memchr(name, 0, n) || memchr(name, '/', n)) return -1;
    if (!strcmp(name, ".") || !strcmp(name, "..")) return 0;
    out->name = name;
    out->name_len = n;
    out->item = (mp_entry_t){
        .dev = dev, .ino = (int64_t)ino, .mtime = mt.tv_sec,
        .physical_bytes = physical, .logical_bytes = logical,
        .nlink = links, .is_dir = type == VDIR
    };
    return 1;
}

/* Never stat a mount to discover whether to skip it: in a bulk record
 * ATTR_CMN_DEVID describes the covered directory on the underlying FS. */
static bool admit_directory(mp_bulk_t *scan, bulk_record_t *rec, mp_bulk_counts_t *counts) {
    const char *path = rec->item.path;
    bool allow_data = !strcmp(scan->root, "/") && !strcmp(path, DATA_ROOT);
    if (((rec->mntstatus & BLOCKED_MOUNT) && !allow_data) || crosses_mount(scan, path)) {
        counts->skipped_mounts++;
        return false;
    }
    if (alias_for(scan, path)) {
        counts->skipped_firmlinks++;
        return false;
    }
    if (rec->name_len >= 16 && (!strcmp(rec->name + rec->name_len - 16, ".code_sign_clone") ||
                                 !strncmp(rec->name, "code_sign_clone.", 16))) {
        counts->skipped_clones++;
        return false;
    }
    /* Bulk FILEID on the System volume describes the covered vnode, not
     * the target seen by fstat. Keep one identity across cold/warm scans. */
    if (allow_data || (rec->flags & SF_FIRMLINK)) {
        if (mp_bulk_stat(scan, path, &rec->item) || !rec->item.is_dir) {
            counts->errors++;
            return false;
        }
    }
    return true;
}

static void audit_open(mount_audit_t *audit, int fd) {
    struct statfs fs;
    if (fstatfs(fd, &fs)) { audit->failures++; return; }
    audit->smbfs |= !strcasecmp(fs.f_fstypename, "smbfs");
    audit->autofs |= !strcasecmp(fs.f_fstypename, "autofs");
    audit->fskit |= fskit(&fs);
    audit->simulator |= simulator(fs.f_mntonname);
}

static int read_directory(mp_bulk_t *scan, const char *path, const mp_entry_t *expected,
                          int (*visit)(const mp_entry_t *, void *), void *ctx,
                          mp_bulk_counts_t *counts) {
    *counts = (mp_bulk_counts_t){0};
    if (check_path(scan, path)) return -1;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY);
    if (fd < 0) return -1;
    if (scan->audit) audit_open(scan->audit, fd);
    struct stat st;
    if (fstat(fd, &st)) goto bad;
    if (!allowed_device(scan, st.st_dev)) { errno = EXDEV; goto bad; }
    if (expected && (st.st_dev != expected->dev || (int64_t)st.st_ino != expected->ino)) {
        errno = ESTALE;
        goto bad;
    }

    struct attrlist attrs = {
        .bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = COMMON_FIELDS | ATTR_CMN_ERROR,
        .dirattr = ATTR_DIR_MOUNTSTATUS, .fileattr = FILE_FIELDS
    };
    unsigned char buf[65536];
    char child[PATH_MAX];
    size_t base_len = !strcmp(path, "/") ? 0 : strlen(path);
    memcpy(child, path, base_len);
    child[base_len] = '/';
    for (;;) {
        int n = getattrlistbulk(fd, &attrs, buf, sizeof(buf), 0);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) goto bad;
        if (n == 0) break;
        size_t off = 0;
        for (int i = 0; i < n; i++) {
            uint32_t len;
            if (sizeof(len) > sizeof(buf) - off) { errno = EIO; goto bad; }
            memcpy(&len, buf + off, sizeof(len));
            if (len < sizeof(len) + sizeof(attribute_set_t) || len > sizeof(buf) - off) {
                errno = EIO;
                goto bad;
            }
            bulk_record_t rec;
            int decoded = decode_record(buf + off, len, &rec);
            off += len;
            if (decoded < 0) { counts->errors++; continue; }
            if (!decoded) continue;
            if (rec.name_len + 2 > sizeof(child) - base_len) { counts->errors++; continue; }
            memcpy(child + base_len + 1, rec.name, rec.name_len + 1);
            rec.item.path = child;
            if (rec.item.is_dir && !admit_directory(scan, &rec, counts)) continue;
            if (!allowed_device(scan, (dev_t)rec.item.dev)) { counts->skipped_mounts++; continue; }
            if (visit(&rec.item, ctx)) { errno = ECANCELED; goto bad; }
        }
    }
    close(fd);
    return 0;
bad: {
        int reason = errno;
        close(fd);
        return fail(reason);
    }
}

int mp_bulk_read(mp_bulk_t *scan, const char *path,
                 int (*visit)(const mp_entry_t *, void *), void *ctx,
                 mp_bulk_counts_t *counts) {
    return read_directory(scan, path, NULL, visit, ctx, counts);
}

int mp_bulk_read_checked(mp_bulk_t *scan, const char *path, int64_t dev, int64_t ino,
                         int (*visit)(const mp_entry_t *, void *), void *ctx,
                         mp_bulk_counts_t *counts) {
    const mp_entry_t expected = { .dev = dev, .ino = ino };
    return read_directory(scan, path, &expected, visit, ctx, counts);
}

typedef struct {
    mp_bulk_t *scan;
    int depth;
    int64_t dirs, double_slash, alias_leaks, errors, skipped_mounts, skipped_firmlinks;
    int64_t skipped_user_content, permission_denied;
    bool users, apps, library;
} smoke_t;

static int smoke_visit(const mp_entry_t *entry, void *ctx) {
    smoke_t *s = ctx;
    const char *path = entry->path;
    if (strstr(path, "//")) s->double_slash++;
    if (!entry->is_dir) return 0;
    if (alias_for(s->scan, path)) s->alias_leaks++;
    if (s->depth > 3) return 0;
    /* Routing smoke never needs to open personal content (e.g. Documents
     * can block on an interactive TCC prompt). Full scans do not use this. */
    if (s->depth == 3 && below(path, "/Users")) {
        s->skipped_user_content++;
        return 0;
    }
    mp_bulk_counts_t counts;
    s->depth++;
    int rc = s->depth == 1 ? mp_bulk_read(s->scan, path, smoke_visit, s, &counts) :
             mp_bulk_read_checked(s->scan, path, entry->dev, entry->ino, smoke_visit, s, &counts);
    s->depth--;
    s->errors += counts.errors;
    if (rc && (errno == EPERM || errno == EACCES)) s->permission_denied++;
    else if (rc) s->errors++;
    s->skipped_mounts += counts.skipped_mounts;
    s->skipped_firmlinks += counts.skipped_firmlinks;
    if (!rc) {
        s->dirs++;
        s->users |= !strcmp(path, "/Users");
        s->apps |= !strcmp(path, "/Applications");
        s->library |= !strcmp(path, "/Library");
    }
    return 0;
}

static const char *json_bool(bool value) { return value ? "true" : "false"; }

int mp_bulk_root_smoke(void) {
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    smoke_t s = { .scan = mp_bulk_create("/") };
    if (!s.scan) { perror("root smoke"); return 1; }
    mount_audit_t audit = {0};
    s.scan->audit = &audit;
    smoke_visit(&(mp_entry_t){ .path = "/", .is_dir = true }, &s);
    mp_bulk_destroy(s.scan);
    double ms = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1e6;
    printf("{\"root_smoke_max_depth\":3,\"elapsed_ms\":%.2f,\"dirs_collected\":%" PRId64
           ",\"double_slash_paths\":%" PRId64 ",\"data_firmlink_alias_leaks\":%" PRId64
           ",\"smbfs_opened\":%s,\"autofs_opened\":%s,\"fskit_opened\":%s,\"simulator_opened\":%s"
           ",\"canonical_users_found\":%s,\"canonical_apps_found\":%s,\"canonical_library_found\":%s"
           ",\"skipped_mounts\":%" PRId64 ",\"skipped_firmlinks\":%" PRId64
           ",\"skipped_user_content\":%" PRId64 ",\"permission_denied\":%" PRId64
           ",\"errors\":%" PRId64
           ",\"mount_audit_errors\":%d}\n",
           ms, s.dirs, s.double_slash, s.alias_leaks, json_bool(audit.smbfs),
           json_bool(audit.autofs), json_bool(audit.fskit), json_bool(audit.simulator),
           json_bool(s.users), json_bool(s.apps), json_bool(s.library),
           s.skipped_mounts, s.skipped_firmlinks, s.skipped_user_content,
           s.permission_denied, s.errors, audit.failures);
    return s.double_slash || s.alias_leaks || audit.smbfs || audit.autofs || audit.fskit ||
           audit.simulator || audit.failures || !s.users || !s.apps || !s.library;
}
