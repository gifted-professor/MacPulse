#define _DARWIN_C_SOURCE
#include "mp_locks.h"
#include <errno.h>
#include <libproc.h>
#include <fts.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* Both proc_listpids and proc_listpidspath deal in bytes, including the
 * capacity probe. Leave room for concurrent spawns and retry a full list. */
static int list_pids(const char *path, pid_t **out) {
    int bytes = path ? proc_listpidspath(PROC_ALL_PIDS, 0, path, 0, NULL, 0)
                     : proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (bytes < 0 || (!path && bytes == 0)) return -1;
    for (int attempt = 0; attempt < 4; ++attempt) {
        if (bytes > INT_MAX / 2 - 4096) return -1;
        int capacity = bytes * 2 + 4096;
        pid_t *pids = malloc((size_t)capacity);
        if (!pids) return -1;
        bytes = path ? proc_listpidspath(PROC_ALL_PIDS, 0, path, 0, pids, capacity)
                     : proc_listpids(PROC_ALL_PIDS, 0, pids, capacity);
        if (bytes < 0 || (!path && bytes == 0) || bytes % sizeof(pid_t)) {
            free(pids);
            return -1;
        }
        if (bytes < capacity) {
            *out = pids;
            return (int)((size_t)bytes / sizeof(*pids));
        }
        free(pids);
    }
    return -1;
}

static bool same_file(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino && a->st_uid == b->st_uid;
}

static int count_references(const char *path, int file_count) {
    static const char *const suffixes[] = { "", "-wal", "-shm" };
    if (!path || !*path) return -1;
    pid_t *lists[3] = {0};
    int lengths[3] = {0}, total = -1;
    char files[3][PATH_MAX];
    struct stat before[3];
    bool exists[3] = {false};
    for (int i = 0; i < file_count; ++i) {
        int n = snprintf(files[i], PATH_MAX, "%s%s", path, suffixes[i]);
        if (n < 0 || n >= PATH_MAX) goto done;
        if (lstat(files[i], &before[i]) < 0) {
            if (i && errno == ENOENT) continue;
            goto done;
        }
        if (!S_ISREG(before[i].st_mode) || before[i].st_uid != getuid()) goto done;
        exists[i] = true;
        lengths[i] = list_pids(files[i], &lists[i]);
        if (lengths[i] < 0) goto done;
    }
    /* A disappearing/replaced DB or newly appearing sidecar is not idle. */
    for (int i = 0; i < file_count; ++i) {
        struct stat after;
        if (lstat(files[i], &after) == 0) {
            if (!exists[i] || !same_file(&before[i], &after)) goto done;
        } else if (exists[i] || errno != ENOENT) goto done;
    }
    total = 0;
    for (int i = 0; i < file_count; ++i) {
        for (int j = 0; j < lengths[i]; ++j) {
            pid_t pid = lists[i][j];
            if (pid <= 0 || pid == getpid()) continue;
            bool duplicate = false;
            for (int k = 0; k <= i && !duplicate; ++k)
                for (int l = 0; l < (k == i ? j : lengths[k]); ++l)
                    if (lists[k][l] == pid) { duplicate = true; break; }
            if (!duplicate) ++total;
        }
    }
done:
    for (int i = 0; i < 3; ++i) free(lists[i]);
    return total;
}

int mp_count_external_db_pids(const char *path) {
    return count_references(path, 3);
}

/* Darwin's vnode paths are already kernel-resolved. Normalize the APFS
 * Data firmlink without traversing thousands of unrelated paths (e.g. SMB). */
static const char *root_alias(const char *path) {
    static const char prefix[] = "/System/Volumes/Data";
    size_t n = sizeof(prefix) - 1;
    return strncmp(path, prefix, n) == 0 && path[n] == '/' ? path + n : path;
}

/* The kernel may return another spelling than realpath() on a volume that
 * ignores case. Unless the volume is known to be case sensitive, prefer a match
 * too many over a missed holder. */
static bool ignores_case(const char *target) {
    return pathconf(target, _PC_CASE_SENSITIVE) <= 0;
}

static bool matches(const char *target, const char *candidate, bool directory, bool fold) {
    target = root_alias(target);
    candidate = root_alias(candidate);
    size_t n = strlen(target);
    if (n == 1 && target[0] == '/') return candidate[0] == '/';
    return (fold ? strncasecmp(target, candidate, n) : strncmp(target, candidate, n)) == 0 &&
           (candidate[n] == '\0' || (directory && candidate[n] == '/'));
}

static bool vnode_match(const char *target, const struct stat *st, bool fold, const struct vnode_info_path *vp) {
    const struct vinfo_stat *v = &vp->vip_vi.vi_stat;
    if (v->vst_dev == (uint32_t)st->st_dev && v->vst_ino == st->st_ino) return true;
    return matches(target, vp->vip_path, S_ISDIR(st->st_mode), fold);
}

static void note_match(mp_lock_report_t *out, pid_t pid) {
    ++out->matched_pids;
    if (out->holders_count < sizeof(out->holders) / sizeof(out->holders[0])) out->holders[out->holders_count++] = pid;
    if (out->names_count >= sizeof(out->names) / sizeof(out->names[0])) return;
    char *name = out->names[out->names_count];
    if (proc_name(pid, name, sizeof(out->names[0]) - 1) <= 0 || !*name)
        snprintf(name, sizeof(out->names[0]), "PID %d", pid);
    for (unsigned i = 0; i < out->names_count; ++i)
        if (strcmp(name, out->names[i]) == 0) return;
    ++out->names_count;
}

static int list_fds(pid_t pid, struct proc_fdinfo **out) {
    errno = 0;
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    for (int attempt = 0; attempt < 4; ++attempt) {
        if (bytes <= 0) return bytes == 0 && !errno ? 0 : -1;
        if (bytes > INT_MAX / 2 - 512) { errno = EOVERFLOW; return -1; }
        int capacity = bytes * 2 + 512;
        struct proc_fdinfo *fds = malloc((size_t)capacity);
        if (!fds) return -1;
        errno = 0;
        bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, capacity);
        if (bytes >= 0 && bytes < capacity && !(bytes % sizeof(*fds)) && (bytes || !errno)) {
            *out = fds;
            return (int)((size_t)bytes / sizeof(*fds));
        }
        int error = errno;
        free(fds);
        if (bytes < capacity) { errno = error ? error : EIO; return -1; }
    }
    errno = EAGAIN;
    return -1;
}

/* Exited processes and FDs that have closed cease to be references. A
 * foreign process hidden by macOS is a blind spot on non-owned paths. */
static void note_error(mp_lock_report_t *out, int error, bool owned, bool fd,
                       bool exact_check, bool *denied) {
    if (error == ESRCH || (fd && error == EBADF)) return;
    /* A running process may have an unlinked executable or descriptor.
     * Only the file-specific kernel query can disambiguate those references. */
    if (error == ENOENT && exact_check) return;
    if (error == EPERM || error == EACCES) {
        if (!*denied) ++out->eperm_pids;
        *denied = true;
        if (owned) return;
        out->reason = "foreign_owner_denied";
    }
    if (!out->reason) out->reason = error == ENOENT ? "unresolved_vnode" : "proc_query_failed";
    out->cross_uid_unknown = true;
}

// If the kernel cannot supply a vnode pathname (e.g. a removed binary),
// first resolve non-path device/inode identity via PROC_PIDREGIONPATHINFO /
// PROC_PIDFDVNODEINFO and match against a single fts walk; only when a
// same-UID process cannot be inspected that way, fall back to a single
// two-step dynamically-sized proc_listpidspath(PROC_ALL_PIDS, ...) per vnode.
// Unknown ownership, traversal error or failed syscall never means "idle".
typedef struct { uint64_t ino; pid_t pid; } unresolved_ino_t;
typedef struct {
    unresolved_ino_t *items;
    size_t count, capacity;
} ino_list_t;

static bool add_unresolved_ino(ino_list_t *list, uint64_t ino, pid_t pid) {
    if (!ino) return true;
    for (size_t i = 0; i < list->count; ++i)
        if (list->items[i].ino == ino && list->items[i].pid == pid) return true;
    if (list->count == list->capacity) {
        size_t cap = list->capacity ? list->capacity * 2 : 32;
        if (cap > SIZE_MAX / sizeof(*list->items)) return false;
        unresolved_ino_t *grown = realloc(list->items, cap * sizeof(*grown));
        if (!grown) return false;
        list->items = grown;
        list->capacity = cap;
    }
    list->items[list->count++] = (unresolved_ino_t){ .ino = ino, .pid = pid };
    return true;
}

static bool resolve_exe_regions(pid_t pid, const char *target, const struct stat *st,
                                bool fold, ino_list_t *inos, bool *matched, mp_lock_report_t *out,
                                bool *oom) {
    uint64_t addr = 0;
    unsigned regs = 0;
    struct proc_regionwithpathinfo reg;
    for (; regs < 65536; ++regs) {
        errno = 0;
        int rc = proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, addr, &reg, sizeof(reg));
        if (rc != (int)sizeof(reg)) {
            if (rc == 0 && errno == ESRCH) return true;
            return rc == 0 && errno == EINVAL && regs > 0;
        }
        const struct vinfo_stat *v = &reg.prp_vip.vip_vi.vi_stat;
        if (v->vst_ino) {
            if (vnode_match(target, st, fold, &reg.prp_vip)) {
                *matched = true;
                ++out->executable_hits;
            } else if (v->vst_dev == (uint32_t)st->st_dev) {
                if (!add_unresolved_ino(inos, v->vst_ino, pid)) { *oom = true; return false; }
            }
        }
        if (reg.prp_prinfo.pri_size == 0) return false;
        uint64_t next = reg.prp_prinfo.pri_address + reg.prp_prinfo.pri_size;
        if (next <= addr) return true;
        addr = next;
    }
    return false;
}

/* One proc_listpidspath() visits every descriptor and mapping on the system,
 * measured at up to 200 ms with 900 processes, so those queries get a tight
 * budget. Walking alone takes 4 us per entry warm and 20 to 30 us cold. A normal
 * session needs that walk for most folders, and a tight limit there would lock
 * every large folder. */
enum { VNODE_MAX_QUERIES = 2000 };
#define VNODE_QUERY_NS 1500000000ULL
#define VNODE_WALK_NS  15000000000ULL

typedef enum {
    VNODE_INODES = 0,   /* compare known inodes, no process queries */
    VNODE_ALL = 1,      /* the unresolved reference may be any entry */
    VNODE_DIRS = 2      /* it is a working directory, files cannot match */
} vnode_scan_t;

/* Holders go to matched_pids alone. exact_pids would count them twice. */
static int check_vnodes(char *root, const struct stat *st,
                        const unresolved_ino_t *inos, size_t ino_count,
                        vnode_scan_t scan, mp_lock_report_t *out) {
    char *paths[] = {root, NULL};
    FTS *walk = fts_open(paths, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, NULL);
    if (!walk) return -1;
    pid_t *buf = NULL;
    int cap = 0;
    int rc = 0;
    unsigned queries = 0;
    bool held = false, timed_out = false;
    pid_t self = getpid();
    uid_t me = getuid();
    const uint64_t budget = scan == VNODE_INODES ? VNODE_WALK_NS : VNODE_QUERY_NS;
    const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (;;) {
        errno = 0;
        FTSENT *entry = fts_read(walk);
        if (!entry) { if (errno) rc = -1; break; }
        if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start > budget) { timed_out = true; break; }
        if (entry->fts_info == FTS_DP || entry->fts_info == FTS_SL) continue;
        if ((entry->fts_info != FTS_D && entry->fts_info != FTS_F) ||
            entry->fts_statp->st_dev != st->st_dev || entry->fts_statp->st_uid != me
#ifdef UF_DATAVAULT
            || (entry->fts_statp->st_flags & UF_DATAVAULT)
#endif
        ) {
            rc = -1;
            break;
        }
        for (size_t i = 0; i < ino_count; ++i) {
            if (inos[i].ino == (uint64_t)entry->fts_statp->st_ino && inos[i].pid != self) {
                note_match(out, inos[i].pid);
                held = true;
            }
        }
        if (held) break;
        if (scan == VNODE_INODES || (scan == VNODE_DIRS && entry->fts_info != FTS_D)) continue;
        if (++queries > VNODE_MAX_QUERIES) { timed_out = true; break; }
        int bytes = proc_listpidspath(PROC_ALL_PIDS, 0, entry->fts_path, 0, NULL, 0);
        if (bytes < 0) { rc = -1; break; }
        int n = -1;
        for (int attempt = 0; attempt < 4; ++attempt) {
            if (bytes > INT_MAX / 2 - 4096) { rc = -1; break; }
            int need = bytes * 2 + 4096;
            if (need > cap) {
                pid_t *grown = realloc(buf, (size_t)need);
                if (!grown) { rc = -1; break; }
                buf = grown;
                cap = need;
            }
            n = proc_listpidspath(PROC_ALL_PIDS, 0, entry->fts_path, 0, buf, cap);
            if (n < 0 || n % sizeof(pid_t)) { rc = -1; break; }
            if (n < cap) break;
            bytes = n;
            n = -1;
        }
        if (rc || n < 0) { rc = -1; break; }
        int found = n / (int)sizeof(pid_t);
        for (int j = 0; j < found; ++j) {
            if (buf[j] <= 0 || buf[j] == self) continue;
            bool dup = false;
            for (int k = 0; k < j; ++k)
                if (buf[k] == buf[j]) { dup = true; break; }
            if (dup) continue;
            note_match(out, buf[j]);
            held = true;
        }
        if (held) break;
    }
    if (timed_out) {
        out->reason = "tree_scan_timeout";
        out->cross_uid_unknown = true;
        rc = -1;
    }
    free(buf);
    if (fts_close(walk)) rc = -1;
    return rc;
}

static int check_locks(const char *path, mp_lock_report_t *out, bool tree) {
    if (!out) return -1;
    memset(out, 0, sizeof(*out));
    char target[PATH_MAX];
    struct stat st, after;
    pid_t *pids = NULL;
    ino_list_t inos = {0};
    bool needs_vnode_scan = false, needs_cwd_scan = false, need_tree_verify = false;
    if (!path || !realpath(path, target) || stat(target, &st) != 0) {
        out->reason = "target_unavailable";
        goto failed;
    }
    int count = list_pids(NULL, &pids);
    if (count < 0) { out->reason = "pid_list_failed"; goto failed; }
    bool owned = st.st_uid == getuid();
    bool exact = owned && S_ISREG(st.st_mode);
    if (tree) {
        if (!S_ISDIR(st.st_mode) || !owned) {
            out->reason = "tree_unavailable";
            goto failed;
        }
    }
    const bool fold = ignores_case(target);
    out->pids_listed = (unsigned)count;
    for (int i = 0; i < count; ++i) {
        pid_t pid = pids[i];
        if (pid <= 0 || pid == getpid()) continue;
        bool matched = false, denied = false, proc_denied = false;
        char exe[PROC_PIDPATHINFO_MAXSIZE] = {0};
        errno = 0;
        if (proc_pidpath(pid, exe, sizeof(exe)) > 0) {
            if (matches(target, exe, S_ISDIR(st.st_mode), fold)) {
                matched = true;
                ++out->executable_hits;
            }
        } else if (tree && errno == ENOENT) {
            bool oom = false;
            if (!resolve_exe_regions(pid, target, &st, fold, &inos, &matched, out, &oom)) {
                if (oom) { out->reason = "tree_query_failed"; goto failed; }
                needs_vnode_scan = true;
            }
        } else {
            bool was_denied = denied;
            note_error(out, errno, owned, false, exact, &denied);
            if (denied && !was_denied) proc_denied = true;
        }

        struct proc_vnodepathinfo cwd;
        errno = 0;
        if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &cwd, sizeof(cwd)) == (int)sizeof(cwd)) {
            if (vnode_match(target, &st, fold, &cwd.pvi_cdir)) {
                matched = true;
                ++out->cwd_hits;
            }
        } else if (tree && errno == ENOENT) needs_cwd_scan = true;
        else {
            bool was_denied = denied;
            note_error(out, errno, owned, false, exact, &denied);
            if (denied && !was_denied) proc_denied = true;
        }

        struct proc_fdinfo *fds = NULL;
        int nfds = list_fds(pid, &fds);
        if (nfds < 0) {
            bool was_denied = denied;
            note_error(out, errno, owned, false, false, &denied);
            if (denied && !was_denied) proc_denied = true;
        }
        for (int j = 0; j < nfds; ++j) {
            if (fds[j].proc_fdtype != PROX_FDTYPE_VNODE) continue;
            struct vnode_fdinfowithpath fd;
            errno = 0;
            if (proc_pidfdinfo(pid, fds[j].proc_fd, PROC_PIDFDVNODEPATHINFO,
                               &fd, sizeof(fd)) != (int)sizeof(fd)) {
                int fd_err = errno;
                if (tree && fd_err == ENOENT) {
                    struct vnode_fdinfo vfd;
                    errno = 0;
                    if (proc_pidfdinfo(pid, fds[j].proc_fd, PROC_PIDFDVNODEINFO,
                                       &vfd, sizeof(vfd)) == (int)sizeof(vfd)) {
                        const struct vinfo_stat *v = &vfd.pvi.vi_stat;
                        if (v->vst_dev == (uint32_t)st.st_dev) {
                            if (v->vst_ino == st.st_ino) {
                                ++out->matched_fds;
                                matched = true;
                            } else if (!add_unresolved_ino(&inos, v->vst_ino, pid)) {
                                free(fds);
                                out->reason = "tree_query_failed";
                                goto failed;
                            }
                        }
                    } else if (errno != EBADF && errno != ESRCH) {
                        needs_vnode_scan = true;
                    }
                } else {
                    note_error(out, fd_err, owned, true, exact, &denied);
                    if (fd_err == EACCES) proc_denied = true;
                }
                continue;
            }
            ++out->fds_checked;
            if (vnode_match(target, &st, fold, &fd.pvip)) {
                ++out->matched_fds;
                matched = true;
            }
        }
        free(fds);
        if (denied) {
            struct proc_bsdshortinfo identity;
            errno = 0;
            bool known = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &identity,
                                      sizeof(identity)) == (int)sizeof(identity);
            if (known && identity.pbsi_uid != getuid()) {
                /* A limit of this session, not a finding about the target. On
                 * paths of another owner note_error() already answered unknown. */
                ++out->foreign_uid_uninspected;
            } else if (!owned || exact) {
                /* Unknown already, or settled by the exact query below. */
            } else if (tree && known) {
                /* Process-level denial or EACCES requires a vnode-level fallback;
                 * per-FD EPERM after PROC_PIDLISTFDS succeeded comes from a MACF /
                 * DataVault vnode check, so verifying the target tree has no
                 * unreadable or UF_DATAVAULT entries proves disjointness. */
                if (proc_denied) needs_vnode_scan = true;
                else need_tree_verify = true;
            } else if (known || errno != ESRCH) {
                out->cross_uid_unknown = true;
                out->reason = "inaccessible_process";
            }
        }
        if (matched) note_match(out, pid);
    }
    vnode_scan_t scan = needs_vnode_scan ? VNODE_ALL : needs_cwd_scan ? VNODE_DIRS : VNODE_INODES;
    if ((inos.count || scan != VNODE_INODES || need_tree_verify) && !out->matched_pids &&
        !out->cross_uid_unknown &&
        check_vnodes(target, &st, inos.items, inos.count, scan, out)) {
        if (!out->reason) out->reason = "tree_query_failed";
        goto failed;
    }
    if (exact) {
        const char *suffix = strrchr(target, '.');
        bool db = suffix && (!strcasecmp(suffix, ".db") || !strcasecmp(suffix, ".sqlite") ||
                             !strcasecmp(suffix, ".sqlite3"));
        int exact_pids = db ? mp_count_external_db_pids(target) : count_references(target, 1);
        if (exact_pids < 0) { out->reason = "exact_query_failed"; goto failed; }
        out->exact_pids = (unsigned)exact_pids;
    }
    if (stat(path, &after) != 0 || !same_file(&st, &after)) {
        out->reason = "target_changed";
        goto failed;
    }
    free(inos.items);
    free(pids);
    return out->cross_uid_unknown ? -1 : 0;
failed:
    free(inos.items);
    free(pids);
    out->cross_uid_unknown = true;
    return -1;
}

int mp_check_tree_locks(const char *path, mp_lock_report_t *out) {
    return check_locks(path, out, true);
}

int mp_check_active_locks(const char *path, mp_lock_report_t *out) {
    return check_locks(path, out, false);
}
