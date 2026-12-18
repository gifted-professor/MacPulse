#ifndef MP_LOCKS_H
#define MP_LOCKS_H

#include <stdbool.h>
#include <stdint.h>

/* Layers of evidence, strongest first:
 *   held       matched_pids or exact_pids is not zero
 *   unknown    cross_uid_unknown, evidence about this target is incomplete
 *   clear      neither, within the scope that this user can inspect
 * foreign_uid_uninspected limits that scope. It counts processes of other
 * users which macOS hides from us, is never zero in a normal session, and does
 * not by itself say anything about the target. */
typedef struct {
    bool cross_uid_unknown;
    const char *reason;
    unsigned pids_listed, eperm_pids, matched_pids, matched_fds, fds_checked;
    unsigned executable_hits, cwd_hits;
    unsigned exact_pids;           /* file targets only, may repeat matched_pids */
    unsigned foreign_uid_uninspected;
    unsigned names_count;
    char names[8][128];
    unsigned holders_count;        /* below matched_pids once the list is full */
    int holders[64];
} mp_lock_report_t;

/* A negative return means incomplete evidence. Never authorize a change
 * without a complete scan and zero matches. */
int mp_check_active_locks(const char *path, mp_lock_report_t *report);

/* Reconcile unavailable same-user paths against each vnode for a
 * user-owned directory. Walk physical entries only, never a nested mount.
 * The walk has a fixed budget. Past it the answer is unknown, with the
 * reason "tree_scan_timeout". */
int mp_check_tree_locks(const char *path, mp_lock_report_t *report);

/* Count distinct external PIDs with a reference to path, path-wal or
 * path-shm. For a DB replacement this must run under the caller's lock. */
int mp_count_external_db_pids(const char *path);

#endif
