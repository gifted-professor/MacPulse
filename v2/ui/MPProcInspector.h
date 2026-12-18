/*
 * Process drawer back end: other users' processes, families, script names and
 * the two gentle actions. Everything here is a cold path on the serial process
 * queue. mp_core stays free of heap use and never calls into this file.
 */
#ifndef MP_PROC_INSPECTOR_H
#define MP_PROC_INSPECTOR_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include "../core/mp_core.h"

#define MP_UNACCOUNTED_TRIGGER_PCT 60.0f   /* per-core %, 100 = one full core */
#define MP_SYSTEM_PROC_MIN_PCT     1.0f
#define MP_PS_TIMEOUT_MS           2000

typedef struct {
    pid_t    pid;              /* heaviest member when count > 1 */
    uint64_t start_abstime;    /* identity, zero for other users' processes */
    char     name[64];
    float    cpu_pct;          /* per-core %, summed over the family */
    uint64_t mem_bytes;        /* own: physical footprint, others: resident size */
    uint32_t count;
    bool     system;           /* another user's process: display only */
} mp_proc_item_t;

/* Everything the drawer needs for one refresh, in both groupings. */
typedef struct {
    mp_proc_item_t cpu[MP_TOP_PROCS], mem[MP_TOP_PROCS];
    mp_proc_item_t cpu_family[MP_TOP_PROCS], mem_family[MP_TOP_PROCS];
    uint32_t cpu_count, mem_count, cpu_family_count, mem_family_count;
    float    self_uid_cpu_pct, unaccounted_cpu_pct;
    bool     system_sampled;       /* ps completed, the next field is current */
    uint64_t window_server_bytes;
} mp_proc_board_t;

/* ---- /bin/ps ---- */
typedef struct {
    pid_t    pid, ppid;
    uid_t    uid;
    float    cpu_pct;
    uint64_t rss_bytes;
    char     command[256];     /* rest of the line: full path, may hold spaces */
} mp_ps_row_t;

/* "pid ppid uid %cpu rss comm", as printed under LC_ALL=C. */
bool mp_ps_parse_line(const char *line, mp_ps_row_t *out);
/* Last path component, or the leading word of a rewritten process title. */
void mp_ps_display_name(const char *command, char *out, size_t cap);

typedef void (*mp_ps_visitor_t)(const mp_ps_row_t *row, void *context);
/* Streams a child's stdout through one stack line. False on a spawn failure or
 * once timeout_ms elapsed, in which case the child is killed. Always reaped. */
bool mp_ps_stream(const char *const argv[], unsigned timeout_ms, mp_ps_visitor_t visit, void *context);
bool mp_ps_snapshot(mp_ps_visitor_t visit, void *context);

/* ---- ranking ---- */
/* "Google Chrome Helper (Renderer)" and "(GPU)" belong to one family. */
void mp_proc_family_name(const char *name, char *out, size_t cap);

typedef struct mp_roster mp_roster_t;
mp_roster_t *mp_roster_create(void);
void mp_roster_free(mp_roster_t *r);
void mp_roster_reset(mp_roster_t *r);
void mp_roster_add(mp_roster_t *r, const mp_proc_item_t *item);
void mp_roster_finish(mp_roster_t *r, mp_proc_board_t *out);

/* Ranks the engine's last process scan, adding other users' processes from ps
 * when asked to. A failed ps leaves the own-user lists intact. */
void mp_proc_collect(mp_engine_t *e, mp_roster_t *r, bool include_system, mp_proc_board_t *out);

/* ---- one selected process ---- */
/* Walks exactly argc strings of a KERN_PROCARGS2 block. The environment that
 * follows them is never looked at. Yields only the base name of the first
 * script argument, or the module of "python -m". Always false for a program
 * that is no interpreter: "vim notes.py" does not run notes.py. */
bool mp_script_from_procargs(const char *block, size_t length, char *out, size_t cap);
bool mp_proc_script_name(pid_t pid, char *out, size_t cap);

/* System components and MacPulse itself. An unknown path counts as protected. */
bool mp_proc_path_protected(const char *path);

/* Remote access, network and studio services, matched by program, .app bundle
 * or, for an interpreter, by the script it runs. "raft" covers raft-computer
 * but not aircraft. daemons holds one name per line, NULL means the defaults. */
bool mp_daemon_name_matches(const char *component, const char *daemons);
bool mp_proc_is_daemon(const char *path, const char *procargs, size_t length, const char *daemons);
/* Defaults plus protected_daemons of the policy file. False when that file
 * exists but is untrusted or invalid: no process may be touched then. */
bool mp_load_daemons(const char *policy_path, char *out, size_t cap);

typedef struct {
    pid_t    pid;
    uint64_t start_abstime;
    char     script[64];
    bool     alive;            /* still the same process */
    bool     actionable;
    bool     daemon;           /* a protected service, never actionable */
    bool     policy_invalid;   /* safety_policy.json is rejected: nothing is actionable */
    bool     background;       /* already demoted */
} mp_proc_detail_t;
void mp_proc_inspect(pid_t pid, uint64_t start_abstime, mp_proc_detail_t *out);

typedef enum {
    MP_PROC_ACTION_BACKGROUND,
    MP_PROC_ACTION_RESTORE,
    MP_PROC_ACTION_TERMINATE,
} mp_proc_action_t;
typedef enum {
    MP_PROC_DONE,
    MP_PROC_GONE,              /* exited, or the PID now names another process */
    MP_PROC_PROTECTED,
    MP_PROC_FAILED,
} mp_proc_result_t;
/* Identity, owner and path are checked again immediately before the call. */
mp_proc_result_t mp_proc_perform(pid_t pid, uint64_t start_abstime, mp_proc_action_t action);

#endif
