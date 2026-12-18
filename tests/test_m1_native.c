/* Inject only the kernel APIs whose edge cases cannot be created by a
 * normal user. Exercise the production code without mounting a filesystem. */
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int mount_calls;
static int fake_getfsstat(struct statfs *table, int bytes, int flags) {
    if (flags != MNT_NOWAIT) return -1;
    ++mount_calls;
    if (!table) return mount_calls == 1 ? 1 : 149;
    int capacity = (int)((size_t)bytes / sizeof(*table));
    return capacity < 149 ? capacity : 149;
}

static int fail_at;
static int listpidspath_mode;
static int listpidspath_calls, file_queries;
static int fake_listpidspath(uint32_t type, uint32_t info, const char *path,
                             uint32_t flags, void *buf, int bytes) {
    (void)flags;
    ++listpidspath_calls;
    struct stat st;
    if (!lstat(path, &st) && S_ISREG(st.st_mode)) ++file_queries;
    if (listpidspath_mode == 1) {
        if (type != PROC_ALL_PIDS || info != 0) { errno = EINVAL; return -1; }
        if (!buf) return (int)sizeof(pid_t);
        if (listpidspath_calls == 2) {
            /* Simulate a full buffer on the first fill to exercise dynamic retry. */
            return bytes;
        }
        pid_t *out = buf;
        out[0] = 99999;
        out[1] = 99999; /* duplicate must be deduplicated */
        return 2 * (int)sizeof(pid_t);
    }
    if ((!buf && fail_at == 1) || (buf && fail_at == 2)) {
        errno = EPERM;
        return -1;
    }
    return buf ? 0 : 256;
}

/* One visible process, with a chosen failure for everything we ask about it. */
enum { LIVE, CWD_GONE, DENIED, DENIED_FOREIGN };
static int process_mode;
static pid_t process_pid;
static int fake_listpids(uint32_t type, uint32_t info, void *buf, int bytes) {
    if (process_mode == LIVE) return proc_listpids(type, info, buf, bytes);
    if (buf) *(pid_t *)buf = process_pid;
    return (int)sizeof(pid_t);
}
static int fake_pidinfo(int pid, int flavor, uint64_t arg, void *buf, int bytes) {
    if (process_mode == CWD_GONE && flavor == PROC_PIDVNODEPATHINFO) { errno = ENOENT; return 0; }
    if (process_mode >= DENIED && flavor != PROC_PIDT_SHORTBSDINFO) { errno = EPERM; return 0; }
    int rc = proc_pidinfo(pid, flavor, arg, buf, bytes);
    if (process_mode == DENIED_FOREIGN && rc == (int)sizeof(struct proc_bsdshortinfo))
        ((struct proc_bsdshortinfo *)buf)->pbsi_uid = getuid() + 1;
    return rc;
}

static bool clock_fake;
static uint64_t clock_now, clock_step;
static uint64_t fake_clock(clockid_t id) {
    return clock_fake ? (clock_now += clock_step) : clock_gettime_nsec_np(id);
}

#define getfsstat fake_getfsstat
#define main ledger_entry
#include "../v2/native/mp_apfs_ledger.c"
#undef main
#undef getfsstat
#define proc_listpidspath fake_listpidspath
#define proc_listpids fake_listpids
#define proc_pidinfo fake_pidinfo
#define clock_gettime_nsec_np fake_clock
#include "../v2/native/mp_locks.c"
#undef clock_gettime_nsec_np
#undef proc_pidinfo
#undef proc_listpids
#undef proc_listpidspath

static void check(bool ok, const char *label) {
    if (!ok) { fprintf(stderr, "FAIL native: %s\n", label); exit(1); }
}

static void touch(const char *path) {
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    check(fd >= 0 && close(fd) == 0, "create fixture file");
}

static mp_lock_report_t probe(const char *path, int mode, bool tree, int expected, const char *label) {
    mp_lock_report_t r;
    process_mode = mode;
    listpidspath_calls = file_queries = 0;
    check((tree ? mp_check_tree_locks : mp_check_active_locks)(path, &r) == expected, label);
    process_mode = LIVE;
    return r;
}

/* Which gaps concern the target, and which only limit what this user can see. */
static void test_evidence_layers(void) {
    char root[] = "/private/tmp/mp_locks_tree.XXXXXX", sub[PATH_MAX], file[3][PATH_MAX];
    check(mkdtemp(root) != NULL, "mkdtemp for evidence layers");
    snprintf(sub, sizeof(sub), "%s/sub", root);
    check(mkdir(sub, 0700) == 0, "fixture folder");
    for (int i = 0; i < 3; ++i) {
        snprintf(file[i], sizeof(file[i]), "%s/%d", i ? sub : root, i);
        touch(file[i]);
    }
    /* The child leaves at EOF, so a failed check cannot orphan it. */
    int hold[2];
    check(pipe(hold) == 0, "fixture pipe");
    process_pid = fork();
    if (!process_pid) {
        char byte;
        close(hold[1]);
        (void)chdir("/");
        _exit(read(hold[0], &byte, 1) != 0);
    }
    check(process_pid > 0 && close(hold[0]) == 0, "fixture process");

    /* Another user's process never locks our own files, but stays on record. */
    for (int tree = 0; tree < 2; ++tree) {
        mp_lock_report_t r = probe(tree ? root : file[0], DENIED_FOREIGN, tree, 0, "foreign UID must not lock an owned target");
        check(!r.cross_uid_unknown && !r.reason && r.eperm_pids == 1 && r.foreign_uid_uninspected == 1 && !r.matched_pids,
              "foreign UID recorded as a coverage limit");
        check(!tree || !listpidspath_calls, "foreign UID needs no vnode scan");
    }
    /* On another owner's path the same gap does concern the target. */
    mp_lock_report_t r = probe("/usr/bin/true", DENIED_FOREIGN, false, -1, "foreign owner stays unknown");
    check(r.cross_uid_unknown && !strcmp(r.reason, "foreign_owner_denied") && r.foreign_uid_uninspected == 1, "foreign owner reason");

    /* A lost working directory can only be a directory. */
    r = probe(root, CWD_GONE, true, 0, "unresolved CWD");
    check(!r.cross_uid_unknown && !r.eperm_pids && listpidspath_calls == 4 && !file_queries, "CWD fallback asks about 2 directories, no files");
    /* A hidden process of our own could hold any entry. */
    r = probe(root, DENIED, true, 0, "same-UID denial");
    check(r.eperm_pids == 1 && !r.foreign_uid_uninspected && listpidspath_calls == 10 && file_queries == 6,
          "same-UID denial asks about every entry");
    listpidspath_mode = 1;
    r = probe(root, DENIED, true, 0, "holder found by the fallback");
    check(r.matched_pids + r.exact_pids == 1 && r.holders_count == 1, "one holder counts once");
    listpidspath_mode = 0;

    /* Out of time is unknown, never idle. The clock advances per entry. */
    clock_fake = true;
    for (int mode = CWD_GONE; mode <= DENIED; ++mode) {
        clock_step = mode == CWD_GONE ? 1600000000 : 400000000;
        r = probe(root, mode, true, -1, "time budget");
        check(r.cross_uid_unknown && !strcmp(r.reason, "tree_scan_timeout") && !r.matched_pids, "time budget fails closed");
    }
    clock_fake = false;
    clock_step = 0;

    /* A normal session always has processes of other users. */
    check(mp_check_active_locks(file[0], &r) == 0 && !r.cross_uid_unknown, "live owned file");
    check(!getuid() || (r.foreign_uid_uninspected > 0 && r.foreign_uid_uninspected <= r.eperm_pids), "live coverage limit");

    close(hold[1]);
    check(waitpid(process_pid, NULL, 0) == process_pid, "fixture process exits");
    for (int i = 0; i < 3; ++i) check(unlink(file[i]) == 0, "cleanup file");
    check(rmdir(sub) == 0 && rmdir(root) == 0, "cleanup tree");
}

/* The query budget holds even when every query is instant. */
static void test_entry_budget(void) {
    char root[] = "/private/tmp/mp_locks_budget.XXXXXX", path[PATH_MAX];
    check(mkdtemp(root) != NULL, "mkdtemp for entry budget");
    struct stat st;
    for (int i = 0; i < VNODE_MAX_QUERIES; ++i) {
        if (i == VNODE_MAX_QUERIES - 1) {
            mp_lock_report_t r = {0};
            listpidspath_calls = 0;
            clock_fake = true;
            check(stat(root, &st) == 0 && check_vnodes(root, &st, NULL, 0, VNODE_ALL, &r) == 0 &&
                  listpidspath_calls == 2 * VNODE_MAX_QUERIES, "a tree at the budget completes");
        }
        snprintf(path, sizeof(path), "%s/%d", root, i);
        touch(path);
    }
    const struct { vnode_scan_t scan; int rc, calls; } cases[] = {
        { VNODE_ALL, -1, 2 * VNODE_MAX_QUERIES }, { VNODE_DIRS, 0, 2 }, { VNODE_INODES, 0, 0 },
    };
    check(stat(root, &st) == 0, "stat budget fixture");
    for (unsigned i = 0; i < sizeof(cases) / sizeof(*cases); ++i) {
        mp_lock_report_t r = {0};
        unresolved_ino_t other = { .ino = 1, .pid = 88888 };
        listpidspath_calls = 0;
        check(check_vnodes(root, &st, &other, 1, cases[i].scan, &r) == cases[i].rc &&
              listpidspath_calls == cases[i].calls, "entry budget");
        check(r.cross_uid_unknown == (cases[i].rc != 0) &&
              (cases[i].rc ? r.reason && !strcmp(r.reason, "tree_scan_timeout") : !r.reason), "entry budget reason");
    }
    /* The walk without queries has a limit as well. */
    mp_lock_report_t r = {0};
    clock_step = 10000000;
    check(check_vnodes(root, &st, NULL, 0, VNODE_INODES, &r) == -1 && r.cross_uid_unknown &&
          !strcmp(r.reason, "tree_scan_timeout"), "walk budget");
    clock_fake = false;
    clock_step = 0;
    for (int i = 0; i < VNODE_MAX_QUERIES; ++i) {
        snprintf(path, sizeof(path), "%s/%d", root, i);
        check(unlink(path) == 0, "cleanup budget file");
    }
    check(rmdir(root) == 0, "cleanup budget tree");
}

static void test_case_folding(void) {
    check(!matches("/Data/App", "/data/app/File", true, false), "case sensitive volume");
    check(matches("/Data/App", "/data/app/File", true, true) && matches("/Data/App", "/DATA/APP", true, true), "case insensitive volume");
    check(!matches("/data/app", "/DATA/APP2/file", true, true), "boundary with case folding");
    check(!matches("/data/app", "/DATA/APP/file", false, true), "file target with case folding");
    char root[] = "/private/tmp/mp_locks_case.XXXXXX", lower[PATH_MAX], upper[PATH_MAX];
    check(mkdtemp(root) != NULL, "mkdtemp for case");
    snprintf(lower, sizeof(lower), "%s/held", root);
    snprintf(upper, sizeof(upper), "%s/HELD", root);
    touch(lower);
    check(ignores_case(root) == (access(upper, F_OK) == 0), "volume case rule");
    check(ignores_case("/nonexistent/volume"), "unknown case rule folds");
    check(unlink(lower) == 0 && rmdir(root) == 0, "cleanup case");
}

int main(int argc, char **argv) {
    (void)argc;
    int count = 0;
    struct statfs *table = mount_table(&count);
    check(table && count == 149 && mount_calls == 4, "retry growing mount table");
    free(table);
    struct statfs mount = {0};
    strlcpy(mount.f_fstypename, "smbfs", sizeof(mount.f_fstypename));
    strlcpy(mount.f_mntonname, ".", sizeof(mount.f_mntonname));
    check(smb_candidate(&mount, true), "writable SMB fixture");
    mount.f_flags = MNT_RDONLY;
    check(!smb_candidate(&mount, false), "read-only SMB mount");
    mount.f_flags = 0;
    mount.f_mntonname[0] = '\0';
    check(smb_candidate(&mount, false) && !smb_candidate(&mount, true), "SMB access verification");
    // Capacity comes straight from the cached mount table, without another statfs.
    struct statfs shares[2] = {mount, mount};
    for (int i = 0; i < 2; ++i) strlcpy(shares[i].f_mntonname, i ? "/Volumes/空" : "/Volumes/Archive", 64);
    shares[0].f_bsize = 1u << 20;
    shares[0].f_blocks = 8ull << 20;  // 8 TiB overflows 32 bits several times over.
    shares[0].f_bavail = 2ull << 20;
    char json[1024] = {0};
    int pipes[2], saved = dup(STDOUT_FILENO);
    fflush(stdout);
    check(saved >= 0 && !pipe(pipes) && dup2(pipes[1], STDOUT_FILENO) >= 0, "capture stdout");
    emit_smb(shares, 2, false);
    fflush(stdout);
    dup2(saved, STDOUT_FILENO);
    close(saved);
    close(pipes[1]);
    ssize_t got = read(pipes[0], json, sizeof(json) - 1);
    close(pipes[0]);
    check(got > 0 && strstr(json, "\"path\":\"/Volumes/Archive\"") &&
          strstr(json, "\"total_bytes\":8796093022208,\"avail_bytes\":2199023255552,\"used_pct\":75.0}"),
          "SMB capacity from the mount table");
    check(strstr(json, "\"total_bytes\":0,\"avail_bytes\":0,\"used_pct\":0.0}"), "unknown SMB capacity stays finite");
    for (fail_at = 0; fail_at <= 2; ++fail_at) {
        int found = mp_count_external_db_pids(argv[0]);
        check(found == (fail_at == 0 ? 0 : -1), "PID query error must not imply zero");
    }
    /* fail_at is past both failure points. The same PID twice in one list is one holder. */
    listpidspath_mode = 1;
    listpidspath_calls = 0;
    check(mp_count_external_db_pids(argv[0]) == 1, "duplicate PIDs in one list");
    listpidspath_mode = 0;
    mp_lock_report_t r = {0};
    bool denied = false;
    note_error(&r, EPERM, false, false, false, &denied);
    check(r.cross_uid_unknown && r.eperm_pids == 1, "foreign UID permission denial");
    check(!matches("/data/app", "/data/app2/file", true, false), "directory boundary");
    check(matches("/data/app", "/System/Volumes/Data/data/app/file", true, false), "firmlink alias");

    /* Exercise check_vnodes() with both inode-set matching and two-step PROC_ALL_PIDS fallback. */
    char tmp_dir[] = "/private/tmp/mp_locks_unit.XXXXXX";
    check(mkdtemp(tmp_dir) != NULL, "mkdtemp for check_vnodes");
    char tmp_file[PATH_MAX];
    check(snprintf(tmp_file, sizeof(tmp_file), "%s/held", tmp_dir) < (int)sizeof(tmp_file), "tmp_file path");
    FILE *fp = fopen(tmp_file, "wb");
    check(fp != NULL && fclose(fp) == 0, "create fixture file");
    struct stat dir_st, file_st;
    check(stat(tmp_dir, &dir_st) == 0 && stat(tmp_file, &file_st) == 0, "stat fixture");

    /* 1. Inode match succeeds without invoking proc_listpidspath. */
    mp_lock_report_t ino_rep = {0};
    unresolved_ino_t target_ino = { .ino = (uint64_t)file_st.st_ino, .pid = 88888 };
    listpidspath_calls = 0;
    check(check_vnodes(tmp_dir, &dir_st, &target_ino, 1, VNODE_INODES, &ino_rep) == 0, "check_vnodes inode match");
    check(ino_rep.matched_pids == 1 && ino_rep.exact_pids == 0 && ino_rep.holders[0] == 88888 && listpidspath_calls == 0,
          "inode match recorded without proc_listpidspath");

    /* 2. Two-step PROC_ALL_PIDS probe + retry-on-full + deduplication. */
    mp_lock_report_t all_rep = {0};
    listpidspath_mode = 1;
    listpidspath_calls = 0;
    check(check_vnodes(tmp_dir, &dir_st, NULL, 0, VNODE_ALL, &all_rep) == 0, "check_vnodes PROC_ALL_PIDS");
    check(all_rep.matched_pids == 1 && all_rep.exact_pids == 0 && all_rep.holders[0] == 99999 && listpidspath_calls == 3,
          "PROC_ALL_PIDS probe + full-buffer retry + dedup");

    /* 3. Error from proc_listpidspath fails closed. */
    listpidspath_mode = 0;
    fail_at = 2;
    mp_lock_report_t err_rep = {0};
    check(check_vnodes(tmp_dir, &dir_st, NULL, 0, VNODE_ALL, &err_rep) == -1, "check_vnodes fails closed on syscall error");
    fail_at = 0;
    check(unlink(tmp_file) == 0 && rmdir(tmp_dir) == 0, "cleanup tmp_dir");

    test_case_folding();
    test_evidence_layers();
    test_entry_budget();
    puts("PASS mp_locks evidence layers: foreign UID is a coverage limit, CWD fallback asks directories only, "
         "query and time budgets fail closed, case rule per volume, one holder counts once");

    puts("PASS M1 native: getfsstat growth to 149, SMB eligibility, proc_listpidspath errors, cross-UID EPERM, path boundary, check_vnodes");
    return 0;
}
