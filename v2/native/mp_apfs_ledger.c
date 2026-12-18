/* APFS metadata only. Remote write access and purgeable capacity are
 * separate opt-in probes, never performed in the core accounting path. */
#define _DARWIN_C_SOURCE
#include <CoreFoundation/CoreFoundation.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/snapshot.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "mp_json.h"

#define DATA "/System/Volumes/Data"
#ifndef SMB_ACCESS_TIMEOUT_MS
#define SMB_ACCESS_TIMEOUT_MS 1500
#endif
typedef struct {
    char container[32];     /* disk3, not a text prefix that also matches disk30 */
    char base_slice[64];    /* /dev/disk3s1 for both the SSV and its live slice */
} apfs_dev_t;

static bool parse_apfs_dev(const char *raw, apfs_dev_t *out) {
    const char *at = strchr(raw, '@');
    if (at && strncmp(raw, "com.apple.os.update-", strlen("com.apple.os.update-")) != 0) return false;
    const char *dev = at ? at + 1 : raw;
    if (strncmp(dev, "/dev/disk", 9) != 0) return false;
    const char *p = dev + 9;
    if (!isdigit((unsigned char)*p)) return false;
    while (isdigit((unsigned char)*p)) ++p;
    if (*p != 's' || !isdigit((unsigned char)p[1])) return false;
    size_t container_len = (size_t)(p - (dev + 5));
    ++p;
    while (isdigit((unsigned char)*p)) ++p;
    size_t slice_len = (size_t)(p - dev);
    if (*p == 's' && isdigit((unsigned char)p[1])) {
        ++p;
        while (isdigit((unsigned char)*p)) ++p;
    }
    if (*p || container_len >= sizeof(out->container) || slice_len >= sizeof(out->base_slice)) return false;
    memcpy(out->container, dev + 5, container_len);
    out->container[container_len] = '\0';
    memcpy(out->base_slice, dev, slice_len);
    out->base_slice[slice_len] = '\0';
    return true;
}

static struct statfs *mount_table(int *count) {
    for (int attempt = 0; attempt < 4; ++attempt) {
        int n = getfsstat(NULL, 0, MNT_NOWAIT);
        if (n <= 0 || (size_t)n + 8 > INT_MAX / sizeof(struct statfs)) return NULL;
        int cap = n + 8;
        struct statfs *table = calloc((size_t)cap, sizeof(*table));
        if (!table) return NULL;
        int got = getfsstat(table, (int)((size_t)cap * sizeof(*table)), MNT_NOWAIT);
        if (got > 0 && got < cap) { *count = got; return table; }
        free(table);
    }
    return NULL;
}

typedef struct {
    apfs_dev_t dev;
    const char *mount;
    const char *role;
    char name[PATH_MAX];
    int64_t total, free, used;
    bool readable;
} volume_t;

static const char *system_volume_role(const char *mount) {
    if (!mount) return NULL;
    if (!strcmp(mount, "/")) return "System";
    if (!strcmp(mount, DATA)) return "Data";
    if (!strcmp(mount, "/System/Volumes/Preboot")) return "Preboot";
    if (!strcmp(mount, "/System/Volumes/VM")) return "VM";
    if (!strcmp(mount, "/System/Volumes/Update")) return "Update";
    if (!strcmp(mount, "/Volumes/Recovery")) return "Recovery";
    return NULL;
}

static bool read_volume(volume_t *v) {
    struct attrlist attrs = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .volattr = ATTR_VOL_INFO | ATTR_VOL_SIZE | ATTR_VOL_SPACEFREE | ATTR_VOL_SPACEUSED | ATTR_VOL_NAME
    };
    struct __attribute__((packed)) volume_attrs {
        uint32_t length;
        /* XNU packs SPACEUSED with the other capacities before VOL_NAME. */
        off_t total, free, used;
        attrreference_t name;
        char payload[PATH_MAX];
    } data = {0};
    if (getattrlist(v->mount, &attrs, &data, sizeof(data), 0) != 0 ||
        data.length > sizeof(data) || data.length < sizeof(data) - sizeof(data.payload) ||
        data.total <= 0 || data.free < 0 || data.free > data.total || data.used < 0 ||
        data.name.attr_dataoffset < 0 || !data.name.attr_length) return false;
    size_t offset = offsetof(struct volume_attrs, name) + (size_t)data.name.attr_dataoffset;
    if (offset > data.length || data.name.attr_length > data.length - offset) return false;
    const char *name = (const char *)&data + offset;
    if (!memchr(name, 0, data.name.attr_length)) return false;
    strlcpy(v->name, name, sizeof(v->name));
    v->total = data.total;
    v->free = data.free;
    v->used = data.used;
    v->role = system_volume_role(v->mount);
    return true;
}

typedef struct {
    char **names;
    size_t count, capacity;
} snapshots_t;

static bool add_snapshot(snapshots_t *snaps, const char *name) {
    if (snaps->count == snaps->capacity) {
        size_t next = snaps->capacity ? snaps->capacity * 2 : 16;
        if (next <= snaps->capacity || next > SIZE_MAX / sizeof(char *)) return false;
        char **names = realloc(snaps->names, next * sizeof(*names));
        if (!names) return false;
        snaps->names = names;
        snaps->capacity = next;
    }
    char *copy = strdup(name);
    if (!copy) return false;
    snaps->names[snaps->count++] = copy;
    return true;
}

static bool collect_snapshots(int fd, snapshots_t *snaps) {
    struct attrlist attrs = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME
    };
    unsigned char buf[8192];
    for (;;) {
        int count = fs_snapshot_list(fd, &attrs, buf, sizeof(buf), 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return count == 0;
        size_t pos = 0;
        for (int i = 0; i < count; ++i) {
            struct snapshot_record {
                uint32_t length;
                attribute_set_t returned;
                attrreference_t name;
            } record;
            if (sizeof(buf) - pos < sizeof(record)) return false;
            memcpy(&record, buf + pos, sizeof(record));
            if (record.length < sizeof(record) || record.length > sizeof(buf) - pos ||
                !(record.returned.commonattr & ATTR_CMN_NAME) || record.name.attr_dataoffset < 0) return false;
            size_t offset = offsetof(struct snapshot_record, name) + (size_t)record.name.attr_dataoffset;
            if (offset > record.length || record.name.attr_length > record.length - offset) return false;
            const char *name = (const char *)buf + pos + offset;
            if (!memchr(name, 0, record.name.attr_length) || !add_snapshot(snaps, name)) return false;
            pos += record.length;
        }
    }
}

/* Check whether the system TCC store can be opened. Never read its contents.
 * Other errors are unknown, not evidence of either permission state. */
static int mp_check_fda(void) {
    int fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno == EACCES || errno == EPERM ? 0 : -1;
    close(fd);
    return 1;
}

static int show_purgeable(const char *path) {
    int64_t result = -1;
    struct statfs st;
    if (statfs(path, &st) == 0 && (st.f_flags & MNT_LOCAL) && !strcmp(st.f_fstypename, "apfs")) {
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), true);
        CFNumberRef important = NULL;
        int64_t capacity = 0;
        if (url && CFURLCopyResourcePropertyForKey(url, kCFURLVolumeAvailableCapacityForImportantUsageKey,
                                                  &important, NULL) && important &&
            CFGetTypeID(important) == CFNumberGetTypeID() &&
            CFNumberGetValue(important, kCFNumberSInt64Type, &capacity) && capacity >= 0) {
            int64_t available = (int64_t)(st.f_bavail * st.f_bsize);
            result = capacity > available ? capacity - available : 0;
        }
        if (important) CFRelease(important);
        if (url) CFRelease(url);
    }
    if (result < 0) puts("{\"ok\":false,\"purgeable_bytes\":null}");
    else printf("{\"ok\":true,\"purgeable_bytes\":%" PRId64 "}\n", result);
    return 0;
}

/* Bound SMB write probes so sleeping NAS mounts never stall for 60s. */
static bool bounded_write_access(const char *path, int timeout_ms) {
    if (!path || !*path) return false;
    int pfd[2];
    if (pipe(pfd) != 0) return false;
    (void)fcntl(pfd[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(pfd[1], F_SETFD, FD_CLOEXEC);
    fflush(stdout);
    fflush(stderr);
    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]);
        close(pfd[1]);
        return false;
    }
    if (pid == 0) {
        close(pfd[0]);
        unsigned secs = (unsigned)((timeout_ms + 999) / 1000) + 1;
        alarm(secs);
        int ok = access(path, W_OK | X_OK) == 0 ? 0 : 1;
        close(pfd[1]);
        _exit(ok);
    }
    close(pfd[1]);
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + (uint64_t)timeout_ms * 1000000ULL;
    bool exited = false;
    for (;;) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        if (now >= deadline) break;
        int remain_ms = (int)((deadline - now + 999999ULL) / 1000000ULL);
        struct pollfd p = { .fd = pfd[0], .events = POLLIN };
        int rc = poll(&p, 1, remain_ms);
        if (rc < 0 && errno == EINTR) continue;
        if (rc > 0) { exited = true; break; }
        break;
    }
    close(pfd[0]);
    int status = 0;
    if (exited) {
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        return WIFEXITED(status) && WEXITSTATUS(status) == 0;
    }
    (void)kill(pid, SIGKILL);
    for (int i = 0; i < 10; ++i) {
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid || w < 0) break;
        struct timespec ts = { .tv_sec = 0, .tv_nsec = 5000000L };
        nanosleep(&ts, NULL);
    }
    return false;
}

static bool smb_candidate(const struct statfs *m, bool verify) {
    if (strcmp(m->f_fstypename, "smbfs") || (m->f_flags & MNT_RDONLY)) return false;
    return !verify || bounded_write_access(m->f_mntonname, SMB_ACCESS_TIMEOUT_MS);
}

static void emit_smb(const struct statfs *table, int count, bool verify) {
    bool first = true;
    printf("\"smbfs_targets\":[");
    for (int i = 0; i < count; ++i) {
        const struct statfs *m = &table[i];
        if (!smb_candidate(m, verify)) continue;
        if (!first) putchar(',');
        first = false;
        printf("{\"path\":");
        mp_json_string(m->f_mntonname);
        // Cached by the MNT_NOWAIT table. A fresh statfs could block on the server.
        uint64_t total = m->f_blocks * (uint64_t)m->f_bsize;
        uint64_t avail = m->f_bavail * (uint64_t)m->f_bsize;
        if (avail > total) avail = total;
        printf(",\"fs_type\":\"smbfs\",\"archive_only\":true,\"write_access_verified\":%s,"
               "\"total_bytes\":%" PRIu64 ",\"avail_bytes\":%" PRIu64 ",\"used_pct\":%.1f}",
               verify ? "true" : "false", total, avail,
               total ? (double)(total - avail) * 100 / (double)total : 0.0);
    }
    putchar(']');
}

static void emit_local_mounts(const struct statfs *table, int count) {
    bool first = true;
    printf("\"local_mounts\":{");
    for (int i = 0; i < count; ++i) {
        const struct statfs *m = &table[i];
        if (!(m->f_flags & MNT_LOCAL) || strncmp(m->f_mntonname, "/Volumes/", 9)) continue;
        if (!first) putchar(',');
        first = false;
        mp_json_string(m->f_mntonname);
        putchar(':');
        mp_json_string(m->f_fstypename);
    }
    putchar('}');
}

static int ledger(const struct statfs *table, int count) {
    struct statfs data_mount;
    apfs_dev_t boot;
    if (statfs(DATA, &data_mount) != 0 || strcmp(data_mount.f_fstypename, "apfs") ||
        !parse_apfs_dev(data_mount.f_mntfromname, &boot)) return 1;
    volume_t *volumes = calloc((size_t)count, sizeof(*volumes));
    if (!volumes) return 1;
    int n = 0, duplicates = 0;
    for (int i = 0; i < count; ++i) {
        const struct statfs *m = &table[i];
        apfs_dev_t dev;
        if (!(m->f_flags & MNT_LOCAL) || strcmp(m->f_fstypename, "apfs") ||
            !parse_apfs_dev(m->f_mntfromname, &dev) || strcmp(dev.container, boot.container)) continue;
        int j = 0;
        while (j < n && strcmp(volumes[j].dev.base_slice, dev.base_slice)) ++j;
        if (j == n) ++n;
        else {
            ++duplicates;
            /* The sealed SSV and Data mounts always win; exact system roles beat aliases. */
            bool is_core = !strcmp(m->f_mntonname, "/") || !strcmp(m->f_mntonname, DATA);
            if (!is_core && (!system_volume_role(m->f_mntonname) || system_volume_role(volumes[j].mount)))
                continue;
        }
        volumes[j].dev = dev;
        volumes[j].mount = m->f_mntonname;
    }
    volume_t *data = NULL;
    bool root = false, partial = false;
    int64_t system_vm = 0, sibling_volumes = 0, preboot = 0;
    for (int i = 0; i < n; ++i) {
        volume_t *v = &volumes[i];
        bool is_root = !strcmp(v->mount, "/");
        bool is_data = !strcmp(v->mount, DATA);
        if (!read_volume(v)) {
            if (is_root || is_data) { free(volumes); return 1; }
            partial = true;
            continue;
        }
        v->readable = true;
        if (is_data) data = v;
        else if (v->role) system_vm += v->used;
        else sibling_volumes += v->used;
        if (is_root) root = true;
        if (v->role && !strcmp(v->role, "Preboot")) preboot += v->used;
    }
    if (!root || !data) { free(volumes); return 1; }
    const char *paths[] = { "/", DATA };
    snapshots_t snaps = {0};
    size_t counts[2];
    bool complete = true;
    for (int i = 0; i < 2; ++i) {
        size_t before = snaps.count;
        int fd = open(paths[i], O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd < 0 || !collect_snapshots(fd, &snaps)) complete = false;
        if (fd >= 0) close(fd);
        counts[i] = snaps.count - before;
    }

    int fda = mp_check_fda();
    printf("{\"ok\":true,\"partial\":%s,\"mount_count\":%d,\"duplicate_slices\":%d,\"root_system_vol_included\":true,"
           "\"fda_granted\":%s,\"purgeable_bytes\":null,\"apfs_container\":{\"container_ref\":",
           partial ? "true" : "false", count, duplicates, fda < 0 ? "null" : fda ? "true" : "false");
    mp_json_string(boot.container);
    printf(",\"ceiling_bytes\":%" PRId64 ",\"free_bytes\":%" PRId64 ",\"container_used_bytes\":%" PRId64
           ",\"data_consumed_bytes\":%" PRId64 ",\"system_vm_bytes\":%" PRId64
           ",\"sibling_volumes_bytes\":%" PRId64 ",\"preboot_bytes\":%" PRId64
           ",\"partial\":%s,\"volumes\":[",
           data->total, data->free, data->total - data->free, data->used,
           system_vm, sibling_volumes, preboot, partial ? "true" : "false");
    bool first_vol = true;
    for (int i = 0; i < n; ++i) {
        volume_t *v = &volumes[i];
        if (!v->readable) continue;
        if (!first_vol) putchar(',');
        first_vol = false;
        printf("{\"device\":"); mp_json_string(v->dev.base_slice + 5);
        printf(",\"base_slice\":"); mp_json_string(v->dev.base_slice);
        printf(",\"mount\":"); mp_json_string(v->mount);
        printf(",\"name\":"); mp_json_string(v->name);
        printf(",\"roles\":[");
        if (v->role) mp_json_string(v->role);
        printf("],\"is_data\":%s,\"used_bytes\":%" PRId64 "}", v == data ? "true" : "false", v->used);
    }
    printf("]},\"snapshots_complete\":%s,\"root_snapshot_count\":%zu,\"data_snapshot_count\":%zu,"
           "\"local_snapshots\":[", complete ? "true" : "false", counts[0], counts[1]);
    for (size_t i = 0; i < snaps.count; ++i) {
        if (i) putchar(',');
        mp_json_string(snaps.names[i]);
    }
    printf("],\"msu_prepare_update_snapshots\":[");
    bool first = true;
    for (size_t i = 0; i < snaps.count; ++i) {
        if (strstr(snaps.names[i], "MSUPrepareUpdate")) {
            if (!first) putchar(',');
            first = false;
            mp_json_string(snaps.names[i]);
        }
        free(snaps.names[i]);
    }
    free(snaps.names);
    printf("],");
    emit_local_mounts(table, count);
    putchar(',');
    emit_smb(table, count, false);
    puts("}");
    free(volumes);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "--parse-device")) {
        apfs_dev_t d;
        if (!parse_apfs_dev(argv[2], &d)) { puts("{\"ok\":false}"); return 1; }
        printf("{\"ok\":true,\"container_ref\":\"%s\",\"base_slice\":\"%s\"}\n", d.container, d.base_slice);
        return 0;
    }
    if ((argc == 2 || argc == 3) && !strcmp(argv[1], "--purgeable"))
        return show_purgeable(argc == 3 ? argv[2] : DATA);
    bool smb = argc == 2 && !strcmp(argv[1], "--smbfs-targets");
    if (!smb && argc != 1) {
        fputs("usage: mp_apfs_ledger [--purgeable [volume] | --smbfs-targets | --parse-device dev]\n", stderr);
        return 2;
    }
    int count = 0;
    struct statfs *table = mount_table(&count);
    int rc = 1;
    if (table && smb) {
        printf("{\"ok\":true,");
        emit_smb(table, count, true);
        puts("}");
        rc = 0;
    } else if (table) rc = ledger(table, count);
    free(table);
    if (rc != 0) puts("{\"ok\":false}");
    return rc;
}
