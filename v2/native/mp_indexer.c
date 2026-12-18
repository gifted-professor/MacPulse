// MacPulse D1. One SQLite writer publishes a generation in a single transaction.
// Readers never see detached paths, half-transferred hardlinks or mixed totals.
#include "mp_indexer.h"
#include "mp_events.h"
#include "mp_json.h"
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define MP_APP_ID 1297105972
#define TEXT(s, i) ((const char *)sqlite3_column_text(s, i))
#define NUM(s, i) sqlite3_column_int64(s, i)
#define BIND(s, i, val) sqlite3_bind_int64(s, i, val)
#define STR(s, i, val) sqlite3_bind_text(s, i, val, -1, SQLITE_TRANSIENT)
#define REQUIRE(expr) do { if (!(expr)) return false; } while (0)

static const char schema[] =
    "CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT NOT NULL) WITHOUT ROWID;"
    "CREATE TABLE IF NOT EXISTS dirs("
    " dir_id INTEGER PRIMARY KEY,path TEXT NOT NULL UNIQUE,dev INTEGER NOT NULL,ino INTEGER NOT NULL,"
    " parent_id INTEGER,depth INTEGER NOT NULL,is_package INTEGER NOT NULL,scan_gen INTEGER NOT NULL,"
    " self_bytes INTEGER DEFAULT 0,self_files INTEGER DEFAULT 0,self_dirs INTEGER DEFAULT 0,"
    " self_logical_bytes INTEGER DEFAULT 0,self_newest INTEGER DEFAULT 0,self_oldest INTEGER DEFAULT 0,"
    " self_errors INTEGER DEFAULT 0,self_skipped INTEGER DEFAULT 0,"
    " subtree_bytes INTEGER DEFAULT 0,subtree_files INTEGER DEFAULT 0,subtree_dirs INTEGER DEFAULT 0,"
    " subtree_logical_bytes INTEGER DEFAULT 0,newest_mtime INTEGER DEFAULT 0,oldest_mtime INTEGER DEFAULT 0,"
    " errors INTEGER DEFAULT 0,skipped_mounts INTEGER DEFAULT 0, UNIQUE(dev,ino));"
    "CREATE INDEX IF NOT EXISTS idx_children ON dirs(parent_id,subtree_bytes DESC);"
    "CREATE TABLE IF NOT EXISTS files("
    " dir_id INTEGER NOT NULL,basename TEXT NOT NULL,"
    " dev INTEGER NOT NULL,ino INTEGER NOT NULL,"
    " physical_bytes INTEGER NOT NULL,logical_bytes INTEGER NOT NULL,"
    " mtime INTEGER NOT NULL,ext TEXT,nlink INTEGER NOT NULL,is_owner INTEGER NOT NULL,"
    " PRIMARY KEY(dir_id,basename)) WITHOUT ROWID;"
    "CREATE INDEX IF NOT EXISTS idx_files_large ON files(logical_bytes,dev,ino,physical_bytes)"
    " WHERE logical_bytes>=1048576;"
    "CREATE INDEX IF NOT EXISTS idx_files_hardlinks ON files(dev,ino,dir_id)"
    " WHERE nlink>1;"
    "CREATE INDEX IF NOT EXISTS idx_files_parent_big ON files(dir_id,physical_bytes DESC)"
    " WHERE physical_bytes>=65536;"
    "CREATE TABLE IF NOT EXISTS hardlink_refs(dev INTEGER,ino INTEGER,dir_id INTEGER,bytes INTEGER,"
    " PRIMARY KEY(dev,ino,dir_id)) WITHOUT ROWID;"
    "CREATE INDEX IF NOT EXISTS idx_link_parent ON hardlink_refs(dir_id);"
    "CREATE TABLE IF NOT EXISTS dir_history(dir_id INTEGER,day_bucket INTEGER,subtree_bytes INTEGER,"
    " PRIMARY KEY(dir_id,day_bucket)) WITHOUT ROWID;"
    "CREATE INDEX IF NOT EXISTS idx_history_day ON dir_history(day_bucket,dir_id);";

// Number of named objects above. An existing database is only written to when
// one is missing (or legacy top_files still needs migration), so that looking
// for changes never costs a transaction.
#define SCHEMA_OBJECTS 11
static const char schema_present[] =
    "SELECT count(*) FROM main.sqlite_master WHERE name IN ('meta','dirs','idx_children','files',"
    "'idx_files_large','idx_files_hardlinks','idx_files_parent_big','hardlink_refs','idx_link_parent',"
    "'dir_history','idx_history_day')";
static const char legacy_present[] =
    "SELECT count(*) FROM main.sqlite_master WHERE type='table' AND name='top_files'";

static const char scratch[] =
    "CREATE TEMP TABLE work(id INTEGER PRIMARY KEY,state INTEGER NOT NULL,"  // see work_state_t
    " reads INTEGER NOT NULL DEFAULT 0);"
    "CREATE TEMP TABLE missing(id INTEGER PRIMARY KEY);"    // reconcile after both sides of rename
    "CREATE TEMP TABLE affected(id INTEGER PRIMARY KEY);"   // direct changes, then ancestors
    "CREATE TEMP TABLE suspect(id INTEGER PRIMARY KEY);"    // renamed, writes below cannot be attributed
    "CREATE TEMP TABLE relocated(id INTEGER PRIMARY KEY);"  // found under another name in this run
    "CREATE TEMP TABLE links(dev INTEGER,ino INTEGER,PRIMARY KEY(dev,ino)) WITHOUT ROWID;"
    "CREATE TEMP TABLE fresh(dev INTEGER,ino INTEGER,bytes INTEGER,logical INTEGER,mtime INTEGER,"
    " nlink INTEGER,PRIMARY KEY(dev,ino)) WITHOUT ROWID;"
    "CREATE TEMP TABLE moved(id INTEGER PRIMARY KEY);";

// Work is keyed by directory identity (dir_id, i.e. dev+ino). A path is only
// looked up when the directory is read, because a rename found earlier in the
// same run may have moved it.
typedef enum {
    DISCOVERED,   // must be read, but not (yet) found where the index has it
    QUEUED,       // located, waiting for its turn
    DONE,         // read
    DIRTY_AGAIN   // read, then shown to be out of date: read once more
} work_state_t;
#define MAX_READS 3
#define RESCAN_MIN 20000       // subtree rescans below this size are never worth a cold scan
#define ATTRIBUTE_MAX 200000   // name combinations to try before rescanning subtrees instead

typedef struct { int64_t id; int depth; } job_t;

typedef struct {
    sqlite3 *db;
    mp_bulk_t *bulk;
    const char *db_path;
    sqlite3_stmt *lookup, *by_path, *by_dir, *upsert, *file, *seen, *finish, *state, *set_state;
    job_t *jobs;
    size_t job_count, job_capacity, processed;
    int64_t next_id, gen, current_id, scanned, renamed, deferred, unresolved;
    int depth;
    bool cold, failed, no_events;
    bool rescan;     // events below a renamed directory cannot be attributed
    bool unproven;   // the index contradicts the disk, only a cold scan settles it
    bool retry;      // nothing is wrong with the index, try the same update later
    bool foreign;    // not our database, or it describes another root
} index_t;

static bool sql(sqlite3 *db, const char *query) {
    return sqlite3_exec(db, query, NULL, NULL, NULL) == SQLITE_OK;
}

static bool prepare(sqlite3 *db, sqlite3_stmt **stmt, const char *query) {
    return sqlite3_prepare_v2(db, query, -1, stmt, NULL) == SQLITE_OK;
}

static bool done(sqlite3_stmt *s) {
    int rc = sqlite3_step(s);
    return sqlite3_reset(s) == SQLITE_OK && rc == SQLITE_DONE;
}

static bool by_id(sqlite3 *db, const char *query, int64_t id) {
    sqlite3_stmt *s = NULL;
    REQUIRE(prepare(db, &s, query));
    BIND(s, 1, id);
    bool ok = done(s);
    sqlite3_finalize(s);
    return ok;
}

static bool scalar(sqlite3 *db, const char *query, int64_t *out) {
    sqlite3_stmt *s = NULL;
    REQUIRE(prepare(db, &s, query));
    bool ok = sqlite3_step(s) == SQLITE_ROW;
    if (ok) *out = NUM(s, 0);
    sqlite3_finalize(s);
    return ok;
}

static bool get_meta(sqlite3 *db, const char *key, char *value, size_t size) {
    sqlite3_stmt *s = NULL;
    REQUIRE(prepare(db, &s, "SELECT value FROM meta WHERE key=?"));
    STR(s, 1, key);
    int rc = sqlite3_step(s);
    value[0] = 0;
    bool ok = rc == SQLITE_DONE || (rc == SQLITE_ROW && strlcpy(value, TEXT(s,0), size) < size);
    sqlite3_finalize(s);
    return ok;
}

static bool set_meta(sqlite3 *db, const char *key, const char *value) {
    sqlite3_stmt *s = NULL;
    REQUIRE(prepare(db, &s, "INSERT INTO meta VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"));
    STR(s, 1, key); STR(s, 2, value);
    bool ok = done(s);
    sqlite3_finalize(s);
    return ok;
}

static bool set_number(sqlite3 *db, const char *key, int64_t value) {
    char buf[32];
    snprintf(buf, sizeof(buf), "%" PRId64, value);
    return set_meta(db, key, buf);
}

static bool package_path(const char *path) {
    static const char *const suffixes[] = {".app",".photoslibrary",".musiclibrary",".tvlibrary",
        ".fcpbundle",".logicx",".xcodeproj",".xcworkspace",".sparsebundle",".framework",
        ".appex",".prefPane",".qlgenerator"};
    for (const char *p = path; (p = strchr(p, '.')); p++) {
        size_t n = strcspn(p, "/");
        for (size_t i = 0; i < sizeof(suffixes)/sizeof(*suffixes); i++)
            if (strlen(suffixes[i]) == n && !strncasecmp(p, suffixes[i], n)) return true;
    }
    return false;
}

static void sql_package(sqlite3_context *ctx, int argc, sqlite3_value **values) {
    (void)argc;
    sqlite3_result_int(ctx, package_path((const char *)sqlite3_value_text(values[0])));
}

// A deletion updates the link count even when the surviving owner was
// not itself dirty. Check just that one name before exposing it to Python.
static void sql_owner_links(sqlite3_context *ctx, int argc, sqlite3_value **values) {
    (void)argc;
    mp_entry_t entry;
    const char *path = (const char *)sqlite3_value_text(values[0]);
    if (path && !mp_bulk_stat(sqlite3_user_data(ctx), path, &entry) && !entry.is_dir &&
        entry.dev == sqlite3_value_int64(values[1]) && entry.ino == sqlite3_value_int64(values[2]))
        sqlite3_result_int64(ctx,entry.nlink);
    else
        sqlite3_result_value(ctx,values[3]);
}

static bool init_statements(index_t *x) {
    sqlite3 *db = x->db;
    REQUIRE(sqlite3_create_function(db,"mp_owner_links",4,SQLITE_UTF8|SQLITE_DIRECTONLY,
                                    x->bulk,sql_owner_links,NULL,NULL) == SQLITE_OK);
    return prepare(db, &x->lookup, "SELECT dir_id,path,parent_id,depth FROM dirs WHERE dev=? AND ino=?") &&
        prepare(db, &x->by_path, "SELECT dir_id,depth FROM dirs WHERE path=?") &&
        prepare(db, &x->by_dir, "SELECT path,depth,dev,ino,coalesce(parent_id,0) FROM dirs WHERE dir_id=?") &&
        prepare(db, &x->upsert,
            "INSERT INTO dirs(dir_id,dev,ino,path,parent_id,depth,is_package,scan_gen)"
            " VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(dev,ino) DO UPDATE SET"
            " path=excluded.path,parent_id=excluded.parent_id,depth=excluded.depth,"
            " is_package=excluded.is_package,scan_gen=excluded.scan_gen RETURNING dir_id") &&
        prepare(db, &x->file,
            "INSERT INTO files(dir_id,basename,dev,ino,physical_bytes,logical_bytes,mtime,ext,nlink,is_owner)"
            " VALUES(?,?,?,?,?,?,?,lower(?),?,?)") &&
        prepare(db, &x->seen, "DELETE FROM missing WHERE id=?") &&
        prepare(db, &x->state, "SELECT state,reads FROM work WHERE id=?") &&
        prepare(db, &x->set_state, "INSERT INTO work(id,state) VALUES(?1,?2) ON CONFLICT(id) DO UPDATE SET"
                " state=?2,reads=reads+(?2=2)") &&
        prepare(db, &x->finish, "UPDATE dirs SET self_errors=?,self_skipped=? WHERE dir_id=?");
}

// Recursive membership follows integer parent IDs, never LIKE on user paths.
// Prefix length is measured by SQLite (Unicode codepoints, not UTF-8 bytes).
// files stores (dir_id, basename), so directory renames never touch file rows.
static bool move_tree(index_t *x, int64_t id, const char *old, const char *path, int delta) {
    sqlite3 *db = x->db;
    REQUIRE(sql(db,"DELETE FROM moved") && by_id(db,
        "WITH RECURSIVE t(id) AS (VALUES(?) UNION SELECT dir_id FROM dirs JOIN t ON parent_id=t.id)"
        " INSERT INTO moved SELECT id FROM t", id));
    sqlite3_stmt *s = NULL;
    REQUIRE(prepare(db, &s,
        "UPDATE dirs SET path=?1||substr(path,length(?2)+1),depth=depth+?3,"
        "is_package=mp_package(?1||substr(path,length(?2)+1)),scan_gen=?4 WHERE dir_id IN moved"));
    STR(s, 1, path); STR(s, 2, old);
    BIND(s, 3, delta); BIND(s, 4, x->gen);
    bool ok = done(s);
    sqlite3_finalize(s);
    return ok;
}

static bool set_state(index_t *x, int64_t id, work_state_t state) {
    BIND(x->set_state, 1, id); BIND(x->set_state, 2, state);
    return done(x->set_state);
}

static bool get_state(index_t *x, int64_t id, int *state, int *reads) {
    BIND(x->state, 1, id);
    int rc = sqlite3_step(x->state);
    *state = rc == SQLITE_ROW ? sqlite3_column_int(x->state,0) : -1;
    *reads = rc == SQLITE_ROW ? sqlite3_column_int(x->state,1) : 0;
    sqlite3_reset(x->state);
    return rc == SQLITE_ROW || rc == SQLITE_DONE;
}

static bool push(index_t *x, int64_t id, int depth) {
    if (x->job_count == x->job_capacity) {
        size_t cap = x->job_capacity ? x->job_capacity * 2 : 256;
        if (cap > SIZE_MAX / sizeof(job_t)) return false;
        job_t *jobs = realloc(x->jobs, cap * sizeof(*jobs));
        if (!jobs) return false;
        x->jobs = jobs;
        x->job_capacity = cap;
    }
    x->jobs[x->job_count++] = (job_t){ id, depth };
    return true;
}

// The only way for a known directory to get (back) into the queue.
static bool mark_dirty(index_t *x, int64_t id, int depth) {
    int state, reads;
    REQUIRE(get_state(x, id, &state, &reads));
    if (state == QUEUED || state == DIRTY_AGAIN || reads >= MAX_READS) return true;
    if (state == DISCOVERED) x->deferred--;
    return set_state(x, id, state == DONE ? DIRTY_AGAIN : QUEUED) && push(x, id, depth);
}

static bool by_identity(index_t *x, int64_t dev, int64_t ino, const char *path, int64_t *id, int *depth, bool *here) {
    sqlite3_stmt *q = x->lookup;
    BIND(q,1,dev); BIND(q,2,ino);
    int rc = sqlite3_step(q);
    *id = rc == SQLITE_ROW ? NUM(q,0) : 0;
    *depth = rc == SQLITE_ROW ? sqlite3_column_int(q,3) : 0;
    *here = rc == SQLITE_ROW && !strcmp(TEXT(q,1),path);
    sqlite3_reset(q);
    return rc == SQLITE_ROW || rc == SQLITE_DONE;
}

static bool by_name(index_t *x, const char *path, int64_t *id, int *depth) {
    sqlite3_stmt *q = x->by_path;
    STR(q,1,path);
    int rc = sqlite3_step(q);
    *id = rc == SQLITE_ROW ? NUM(q,0) : 0;
    *depth = rc == SQLITE_ROW ? sqlite3_column_int(q,1) : 0;
    sqlite3_reset(q);
    return rc == SQLITE_ROW || rc == SQLITE_DONE;
}

// Once a subtree has been found, everything that waited for it can be read.
static bool resume_moved(index_t *x) {
    if (!x->deferred) return true;
    sqlite3_stmt *s = NULL;
    REQUIRE(prepare(x->db,&s,"SELECT w.id,d.depth FROM work w JOIN dirs d ON d.dir_id=w.id"
                             " WHERE w.state=0 AND w.id IN moved AND substr(d.path,1,1)='/'"));
    size_t first = x->job_count;
    int rc;
    bool ok = true;
    while (ok && (rc = sqlite3_step(s)) == SQLITE_ROW) ok = push(x, NUM(s,0), sqlite3_column_int(s,1));
    sqlite3_finalize(s);
    REQUIRE(ok && rc == SQLITE_DONE);
    for (size_t i = first; i < x->job_count; i++) REQUIRE(set_state(x, x->jobs[i].id, QUEUED));
    x->deferred -= (int64_t)(x->job_count - first);
    return true;
}

// Free a reused name without retiring its inode yet. A later event can
// still reattach the old directory (including a two-way rename).
static bool detach_collision(index_t *x, const char *path, int64_t incoming) {
    int64_t id;
    int depth;
    REQUIRE(by_name(x, path, &id, &depth));
    if (!id || id == incoming) return true;
    char detached[32];
    snprintf(detached,sizeof(detached),"#%" PRId64,id);
    return move_tree(x,id,path,detached,0) &&
           by_id(x->db,"INSERT OR IGNORE INTO missing VALUES(?)",id);
}

// A known inode turned up under another name or parent.
static bool relocate(index_t *x, int64_t id, const char *path, int64_t parent, int depth) {
    // The previous occupant may contain this directory (an inner folder that
    // replaces its parent). Free the name first: that can rewrite our old path.
    REQUIRE(detach_collision(x, path, id));
    sqlite3_stmt *q = x->by_dir;
    BIND(q,1,id);
    REQUIRE(sqlite3_step(q) == SQLITE_ROW);
    char old[PATH_MAX];
    size_t n = strlcpy(old, TEXT(q,0), sizeof(old));
    int old_depth = sqlite3_column_int(q,1);
    int64_t old_parent = NUM(q,4);
    sqlite3_reset(q);
    REQUIRE(n < sizeof(old));
    if (old_parent) REQUIRE(by_id(x->db, "INSERT OR IGNORE INTO affected VALUES(?)", old_parent));
    REQUIRE(move_tree(x, id, old, path, depth-old_depth));
    sqlite3_stmt *s = NULL;
    REQUIRE(prepare(x->db, &s, "SELECT 1 FROM moved WHERE id=?"));
    BIND(s,1,parent);
    bool cycle = sqlite3_step(s) == SQLITE_ROW;
    sqlite3_finalize(s);
    // A directory cannot be inside itself: the index has missed an earlier move.
    if (cycle) { x->unproven = true; return false; }
    x->renamed++;
    return by_id(x->db, "INSERT OR IGNORE INTO relocated VALUES(?)", id) && resume_moved(x);
}

static bool directory(index_t *x, const mp_entry_t *e, int64_t parent, int depth) {
    int64_t id = 0;
    if (!x->cold) {
        sqlite3_stmt *q = x->lookup;
        BIND(q, 1, e->dev); BIND(q, 2, e->ino);
        int rc = sqlite3_step(q);
        if (rc == SQLITE_ROW) {
            id = NUM(q,0);
            bool same = !strcmp(TEXT(q,1), e->path) && NUM(q,2) == parent;
            sqlite3_reset(q);
            BIND(x->seen, 1, id);
            REQUIRE(done(x->seen));
            if (same) {
                int state, reads;
                if (!x->deferred) return true;
                REQUIRE(get_state(x, id, &state, &reads));
                return state != DISCOVERED || mark_dirty(x, id, depth);
            }
            REQUIRE(relocate(x, id, e->path, parent, depth));
        } else {
            sqlite3_reset(q);
            REQUIRE(rc == SQLITE_DONE && detach_collision(x,e->path,0));
        }
    }
    sqlite3_stmt *s = x->upsert;
    int64_t proposed = x->next_id;
    BIND(s, 1, proposed); BIND(s, 2, e->dev); BIND(s, 3, e->ino); STR(s, 4, e->path);
    if (parent) BIND(s, 5, parent); else sqlite3_bind_null(s, 5);
    BIND(s, 6, depth); BIND(s, 7, package_path(e->path)); BIND(s, 8, x->gen);
    REQUIRE(sqlite3_step(s) == SQLITE_ROW);
    int64_t actual = NUM(s,0);
    REQUIRE(done(s));
    if (actual == proposed) { REQUIRE(x->next_id < INT64_MAX); x->next_id++; }
    return id || (set_state(x, actual, QUEUED) && push(x, actual, depth));
}

static int visit(const mp_entry_t *e, void *ctx) {
    index_t *x = ctx;
    if (e->is_dir) {
        x->failed = !directory(x, e, x->current_id, x->depth+1);
    } else if (!mp_database_file(x->db_path, e->path)) {
        const char *slash = strrchr(e->path, '/');
        const char *name = slash ? slash + 1 : e->path;
        const char *dot = strrchr(name, '.');
        sqlite3_stmt *s = x->file;
        BIND(s, 1, x->current_id); STR(s, 2, name);
        BIND(s, 3, e->dev); BIND(s, 4, e->ino);
        BIND(s, 5, e->physical_bytes); BIND(s, 6, e->logical_bytes);
        BIND(s, 7, e->mtime); STR(s, 8, dot && dot != name ? dot : "");
        BIND(s, 9, e->nlink); BIND(s, 10, e->nlink == 1);
        x->failed = !done(s);
    }
    return x->failed ? -1 : 0;
}

static void parent_path(char *path) {
    char *slash = strrchr(path, '/');
    slash[slash == path ? 1 : 0] = 0;
}

// Nearest directory that is still where the index has it. Reading it settles
// whatever is new, moved or gone below.
static bool nearest_known(index_t *x, char *dir, int64_t *id, int *depth) {
    const char *root = mp_bulk_root(x->bulk);
    for (;;) {
        mp_entry_t e;
        bool here = false;
        if (!mp_bulk_stat(x->bulk, dir, &e) && e.is_dir)
            REQUIRE(by_identity(x, e.dev, e.ino, dir, id, depth, &here));
        if (here) return true;
        REQUIRE(strcmp(dir, root));
        parent_path(dir);
    }
}

// The directory with this name now, if the index knows it. It may still be
// recorded elsewhere: it is then read after its new parent has been.
static bool seed_present(index_t *x, const char *path, bool *exists) {
    mp_entry_t e;
    int64_t id;
    int depth;
    bool here;
    *exists = !mp_bulk_stat(x->bulk, path, &e) && e.is_dir;
    if (!*exists) return true;
    REQUIRE(by_identity(x, e.dev, e.ino, path, &id, &depth, &here));
    return !id || mark_dirty(x, id, depth);
}

// A reported name can mean the directory that had it at the last commit, the
// one that has it now, or both. Neither is enough on its own.
static bool seed_dirty(index_t *x, const char *path) {
    char dir[PATH_MAX];
    const char *root = mp_bulk_root(x->bulk);
    size_t n = strlen(root);
    REQUIRE(!mp_bulk_canonical(x->bulk, path, dir) && !strncmp(dir,root,n) &&
            (n == 1 || !dir[n] || dir[n] == '/'));
    int64_t id;
    int depth;
    bool exists;
    REQUIRE(by_name(x, dir, &id, &depth) && (!id || mark_dirty(x, id, depth)));
    REQUIRE(seed_present(x, dir, &exists));
    if (!id && !exists) x->unresolved++;
    REQUIRE(nearest_known(x, dir, &id, &depth));
    return mark_dirty(x, id, depth);
}

static int compare_paths(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static void sort_unique(mp_paths_t *paths) {
    if (paths->count < 2) return;
    qsort(paths->items, paths->count, sizeof(*paths->items), compare_paths);
    size_t kept = 1;
    for (size_t i = 1; i < paths->count; i++) {
        if (strcmp(paths->items[i], paths->items[kept-1])) paths->items[kept++] = paths->items[i];
        else free(paths->items[i]);
    }
    paths->count = kept;
}

// Length of the longest prefix of path (itself, or only its ancestors) that is
// one of the renamed names.
static size_t renamed_prefix(const mp_paths_t *renamed, const char *path, bool itself) {
    char dir[PATH_MAX];
    if (strlcpy(dir, path, sizeof(dir)) >= sizeof(dir)) return 0;
    if (!itself) { if (!dir[1]) return 0; parent_path(dir); }
    for (;;) {
        const char *key = dir;
        if (bsearch(&key, renamed->items, renamed->count, sizeof(*renamed->items), compare_paths)) return strlen(dir);
        if (!dir[1]) return 0;
        parent_path(dir);
    }
}

static bool suspect(index_t *x, const char *path) {
    mp_entry_t e;
    if (mp_bulk_stat(x->bulk, path, &e) || !e.is_dir) return true;
    int64_t id;
    int depth;
    bool here;
    REQUIRE(by_identity(x, e.dev, e.ino, path, &id, &depth, &here));
    return !id || by_id(x->db, "INSERT OR IGNORE INTO suspect VALUES(?)", id);
}

// Events carry names, not identities. A name without a renamed ancestor has
// meant one directory since the cursor. Below a renamed one it can be a name
// that existed only in between (A -> B -> C, a write in B/sub), or one that
// several directories used in turn. While no renamed name lies inside another,
// the part below the renamed directory cannot have changed, so trying it in
// each directory that was renamed is exhaustive. Otherwise read the renamed
// subtrees again: every directory whose path ever changed is in one of them.
static bool seed_events(index_t *x, mp_paths_t *dirty, mp_paths_t *renamed, bool enclosed) {
    sort_unique(dirty);
    sort_unique(renamed);
    bool nested = false;
    for (size_t i = 0; i < renamed->count && !nested; i++)
        nested = renamed_prefix(renamed, renamed->items[i], false) > 0;
    // Outside the root nothing is reported. A directory moved out, changed and
    // moved back looks like a single rename.
    bool rescan = renamed->count && !enclosed;
    size_t combinations = 0;
    for (size_t i = 0; i < dirty->count; i++) {
        const char *path = dirty->items[i];
        REQUIRE(seed_dirty(x, path));
        size_t n = renamed->count ? renamed_prefix(renamed, path, true) : 0;
        if (!n || rescan) continue;
        combinations += renamed->count;
        if (nested || combinations > ATTRIBUTE_MAX) { rescan = true; continue; }
        for (size_t j = 0; j < renamed->count; j++) {
            char candidate[PATH_MAX];
            bool exists;
            if (snprintf(candidate, sizeof(candidate), "%s%s", renamed->items[j], path+n) < PATH_MAX)
                REQUIRE(seed_present(x, candidate, &exists));
        }
    }
    x->rescan = rescan;
    return true;
}

static int compare_jobs(const void *a, const void *b) {
    const job_t *l = a, *r = b;
    if (l->depth != r->depth) return l->depth < r->depth ? -1 : 1;
    return l->id < r->id ? -1 : l->id > r->id;
}

static bool gone(int reason) {
    return reason == ENOENT || reason == ENOTDIR || reason == ELOOP || reason == ESTALE;
}

// Not where the index has it. If its parent is yet to be read, that settles it.
// A parent already read that still listed it is itself out of date.
static bool defer(index_t *x, int64_t id, const char *path) {
    REQUIRE(set_state(x, id, DISCOVERED));
    x->deferred++;
    if (*path != '/') return true;
    char dir[PATH_MAX];
    int64_t parent, child = 0;
    int depth, unused, state, reads;
    REQUIRE(strlcpy(dir, path, sizeof(dir)) < sizeof(dir) && nearest_known(x, dir, &parent, &depth));
    REQUIRE(get_state(x, parent, &state, &reads));
    if (state == DONE) {
        size_t n = strlen(dir) > 1 ? strlen(dir) : 0;
        REQUIRE(!strncmp(path, dir, n) && path[n] == '/');
        size_t component = strcspn(path+n+1, "/");
        char listed[PATH_MAX];
        memcpy(listed, path, n+1+component);
        listed[n+1+component] = 0;
        REQUIRE(by_name(x, listed, &child, &unused));
        if (!child) return true;
        sqlite3_stmt *s = NULL;
        REQUIRE(prepare(x->db, &s, "SELECT 1 FROM missing WHERE id=?"));
        BIND(s,1,child);
        bool known_gone = sqlite3_step(s) == SQLITE_ROW;
        sqlite3_finalize(s);
        if (known_gone) return true;
    }
    return mark_dirty(x, parent, depth);
}

static bool scan_pending(index_t *x) {
    sqlite3 *db = x->db;
    // Parents first. Renames are then applied before anything below is read.
    if (!x->cold && x->job_count > x->processed)
        qsort(x->jobs+x->processed, x->job_count-x->processed, sizeof(*x->jobs), compare_jobs);
    while (x->processed < x->job_count) {
        int64_t id = x->jobs[x->processed++].id;
        char path[PATH_MAX];
        sqlite3_stmt *q = x->by_dir;
        BIND(q,1,id);
        REQUIRE(sqlite3_step(q) == SQLITE_ROW);
        size_t n = strlcpy(path, TEXT(q,0), sizeof(path));
        x->current_id = id;
        x->depth = sqlite3_column_int(q,1);
        int64_t dev = NUM(q,2), ino = NUM(q,3);
        sqlite3_reset(q);
        REQUIRE(n < sizeof(path));
        if (!x->cold) {
            // Keep the rows until the directory is known to be in its place.
            mp_entry_t e;
            bool there = *path == '/' && !mp_bulk_stat(x->bulk, path, &e);
            if (x->depth > 0 && (*path != '/' || (there ? e.dev != dev || e.ino != ino : gone(errno)))) {
                REQUIRE(defer(x, id, path));
                continue;
            }
            REQUIRE(by_id(db, "INSERT OR IGNORE INTO missing SELECT dir_id FROM dirs WHERE parent_id=?", id));
            REQUIRE(by_id(db, "INSERT OR IGNORE INTO links SELECT dev,ino FROM files WHERE dir_id=? AND nlink>1", id));
            REQUIRE(by_id(db, "DELETE FROM files WHERE dir_id=?", id));
        }
        mp_bulk_counts_t counts = {0};
        if (mp_bulk_read_checked(x->bulk,path,dev,ino,visit,x,&counts)) {
            REQUIRE(!x->failed && x->depth > 0 &&
                    (errno == EACCES || errno == EPERM || errno == EXDEV || gone(errno)));
            counts.errors++;
        }
        BIND(x->finish, 1, counts.errors); BIND(x->finish, 2, counts.skipped_mounts);
        BIND(x->finish, 3, id);
        REQUIRE(done(x->finish) && set_state(x, id, DONE));
        x->scanned++;
    }
    return true;
}

// Read the subtrees for which the events could not be attributed. The pass that
// located them may have read a few of these before their names were settled.
// Reading one can bring in directories from elsewhere, and those are no better
// known. Repeat until the subtree holds nothing that has not been read again.
static bool rescan_suspects(index_t *x, const mp_paths_t *renamed) {
    sqlite3 *db = x->db;
    bool names = x->unresolved && x->renamed;
    int64_t total, all;
    // Only now does a directory that was created and renamed in between have an
    // identity. It may hold older ones that were moved into it.
    for (size_t i = 0; x->rescan && i < renamed->count; i++) REQUIRE(suspect(x, renamed->items[i]));
    if (names) REQUIRE(sql(db,"INSERT OR IGNORE INTO suspect SELECT id FROM relocated"));
    REQUIRE(scalar(db,"SELECT count(*) FROM suspect",&total));
    if (!total) return true;
    REQUIRE(sql(db,"CREATE TEMP TABLE rescanned(id INTEGER PRIMARY KEY)"));
    for (;;) {
        if (names) REQUIRE(sql(db,"INSERT OR IGNORE INTO suspect SELECT id FROM relocated"));
        REQUIRE(sql(db,
            "DELETE FROM moved;"
            "WITH RECURSIVE gone(id) AS (SELECT id FROM missing UNION"
            " SELECT dir_id FROM dirs JOIN gone ON parent_id=gone.id),"
            " t(id) AS (SELECT id FROM suspect UNION SELECT dir_id FROM dirs JOIN t ON parent_id=t.id)"
            " INSERT INTO moved SELECT id FROM t WHERE id NOT IN (SELECT id FROM gone)"
            " AND id NOT IN (SELECT id FROM rescanned);"
            "INSERT INTO rescanned SELECT id FROM moved;"));
        REQUIRE(scalar(db,"SELECT count(*) FROM rescanned",&total) && scalar(db,"SELECT count(*) FROM dirs",&all));
        if (total > RESCAN_MIN && total > all/2) { x->unproven = true; return false; }
        sqlite3_stmt *s = NULL;
        REQUIRE(prepare(db,&s,"SELECT dir_id,depth FROM dirs WHERE dir_id IN moved ORDER BY depth"));
        int rc;
        bool ok = true, more = false;
        while (ok && (rc = sqlite3_step(s)) == SQLITE_ROW) {
            more = true;
            ok = mark_dirty(x, NUM(s,0), sqlite3_column_int(s,1));
        }
        sqlite3_finalize(s);
        REQUIRE(ok && rc == SQLITE_DONE);
        if (!more) return true;
        REQUIRE(scan_pending(x));
    }
}

static bool reconcile(index_t *x) {
    sqlite3 *db = x->db;
    if (x->cold) {
        REQUIRE(by_id(db, "DELETE FROM dirs WHERE scan_gen<>?", x->gen));
        REQUIRE(sql(db,
            "INSERT OR IGNORE INTO hardlink_refs SELECT dev,ino,dir_id,physical_bytes"
            " FROM files WHERE nlink>1;"
            "INSERT OR IGNORE INTO links SELECT dev,ino FROM hardlink_refs;"));
    } else {
        REQUIRE(sql(db,
            "WITH RECURSIVE gone(id) AS (SELECT id FROM missing UNION"
            " SELECT dir_id FROM dirs JOIN gone ON parent_id=gone.id)"
            " INSERT OR IGNORE INTO missing SELECT id FROM gone;"
            // Vanished while we were reading and not retired by its parent.
            // Keep the last facts, but not as if they had been verified.
            "UPDATE dirs SET self_errors=max(self_errors,1) WHERE dir_id NOT IN missing"
            " AND dir_id IN (SELECT id FROM work WHERE state<>2);"
            "INSERT OR IGNORE INTO affected SELECT id FROM work WHERE state<>2;"
            "DELETE FROM work WHERE reads=0;"   // from here on: directories read in this run
            "INSERT OR IGNORE INTO links SELECT dev,ino FROM hardlink_refs WHERE dir_id IN missing;"
            "DELETE FROM hardlink_refs WHERE dir_id IN missing;"
            "DELETE FROM hardlink_refs WHERE dir_id IN (SELECT id FROM work);"
            "DELETE FROM files WHERE dir_id IN missing;"
            "DELETE FROM dirs WHERE dir_id IN missing;"
            // Writing any alias changes the inode. Keep size/time consistent
            // even if its owner was never a dirty directory.
            "INSERT OR IGNORE INTO fresh SELECT dev,ino,physical_bytes,logical_bytes,mtime,nlink"
            " FROM files WHERE dir_id IN (SELECT id FROM work) AND nlink>1;"
            "INSERT OR IGNORE INTO links SELECT dev,ino FROM fresh;"));
        int64_t has_fresh = 0;
        REQUIRE(scalar(db, "SELECT EXISTS(SELECT 1 FROM fresh)", &has_fresh));
        if (has_fresh) {
            // Fast path uses partial index idx_files_hardlinks when all existing
            // links already have nlink>1; fallback catches a newly-linked peer
            // that previously had nlink=1 in an unmodified directory.
            int64_t needs_full_peer_scan = 0;
            REQUIRE(scalar(db,
                "SELECT EXISTS(SELECT 1 FROM fresh f WHERE"
                " (SELECT count(*) FROM files t WHERE t.nlink>1 AND t.dev=f.dev AND t.ino=f.ino) < f.nlink)",
                &needs_full_peer_scan));
            if (needs_full_peer_scan) {
                REQUIRE(sql(db,
                    "UPDATE files AS t SET (physical_bytes,logical_bytes,mtime,nlink,is_owner)="
                    " (SELECT bytes,logical,mtime,nlink,0 FROM fresh f WHERE f.dev=t.dev AND f.ino=t.ino)"
                    " WHERE (dev,ino) IN (SELECT dev,ino FROM fresh);"));
            } else {
                REQUIRE(sql(db,
                    "UPDATE files AS t SET (physical_bytes,logical_bytes,mtime,nlink,is_owner)="
                    " (SELECT bytes,logical,mtime,nlink,0 FROM fresh f WHERE f.dev=t.dev AND f.ino=t.ino)"
                    " WHERE t.nlink>1 AND (dev,ino) IN (SELECT dev,ino FROM fresh);"));
            }
            // After UPDATE above, every peer of fresh has nlink>1 and is indexed in idx_files_hardlinks.
            REQUIRE(sql(db,
                "INSERT OR IGNORE INTO affected SELECT dir_id FROM files"
                " WHERE nlink>1 AND (dev,ino) IN (SELECT dev,ino FROM fresh);"
                "INSERT INTO hardlink_refs SELECT dev,ino,dir_id,physical_bytes FROM files"
                " WHERE nlink>1 AND (dev,ino) IN (SELECT dev,ino FROM fresh)"
                " ON CONFLICT(dev,ino,dir_id) DO UPDATE SET bytes=excluded.bytes;"));
        }
    }
    // Deletion alone needs just an indexed first-key lookup, not a walk of
    // the other links. Within an owner directory charge only one pathname.
    REQUIRE(sql(db,
        "INSERT OR IGNORE INTO affected SELECT id FROM work;"
        "CREATE TEMP TABLE owners AS SELECT l.dev,l.ino,"
        " (SELECT MIN(r.dir_id) FROM hardlink_refs r WHERE r.dev=l.dev AND r.ino=l.ino) AS id"
        " FROM links l;"
        "INSERT OR IGNORE INTO affected SELECT id FROM owners WHERE id IS NOT NULL;"
        "CREATE TEMP TABLE owner_files(dir_id INTEGER,basename TEXT,dev INTEGER,ino INTEGER,"
        " PRIMARY KEY(dir_id,basename)) WITHOUT ROWID;"
        "INSERT OR IGNORE INTO owner_files"
        " SELECT l.id,"
        "  (SELECT f.basename FROM files f WHERE f.dev=l.dev AND f.ino=l.ino AND f.dir_id=l.id"
        "   AND f.nlink>1 ORDER BY f.basename LIMIT 1),"
        "  l.dev,l.ino FROM owners l WHERE l.id IS NOT NULL;"
        "DELETE FROM owner_files WHERE basename IS NULL;"
        "UPDATE files SET is_owner=1 WHERE (dir_id,basename) IN"
        " (SELECT dir_id,basename FROM owner_files);"));
    if (!x->cold) REQUIRE(sql(db,
        "UPDATE files AS f SET nlink=mp_owner_links("
        " (SELECT CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END"
        "  FROM dirs d WHERE d.dir_id=f.dir_id),f.dev,f.ino,f.nlink)"
        " WHERE f.is_owner=1 AND (f.dir_id,f.basename) IN ("
        "  SELECT o.dir_id,o.basename FROM owner_files o"
        "  WHERE NOT EXISTS (SELECT 1 FROM fresh t WHERE t.dev=o.dev AND t.ino=o.ino));"));
    REQUIRE(sql(db,
        "UPDATE dirs AS d SET (self_bytes,self_files,self_logical_bytes,self_newest,self_oldest)="
        " (SELECT coalesce(sum(physical_bytes),0),count(*),coalesce(sum(logical_bytes),0),"
        " coalesce(max(mtime),0),coalesce(min(CASE WHEN mtime>0 THEN mtime END),0)"
        " FROM files f WHERE f.dir_id=d.dir_id AND f.is_owner=1)"
        " WHERE dir_id IN affected;"));
    if (!x->cold) REQUIRE(sql(db,
        "WITH RECURSIVE ancestors(id) AS (SELECT id FROM affected UNION"
        " SELECT parent_id FROM dirs JOIN ancestors ON dir_id=ancestors.id WHERE parent_id IS NOT NULL)"
        " INSERT OR IGNORE INTO affected SELECT id FROM ancestors;"));
    return true;
}

static bool aggregate(index_t *x) {
    sqlite3 *db = x->db;
    // Materialize the order before touching dirs. No SQLite UPDATE iteration
    // ordering assumption: each child is complete before its parent reads it.
    REQUIRE(sql(db,"CREATE TEMP TABLE rollup AS SELECT dir_id,depth FROM dirs WHERE dir_id IN affected;"));
    sqlite3_stmt *order = NULL, *sum = NULL;
    REQUIRE(prepare(db, &order, "SELECT dir_id FROM rollup ORDER BY depth DESC"));
    REQUIRE(prepare(db, &sum,
        "UPDATE dirs AS d SET scan_gen=?1,"
        " (self_dirs,subtree_bytes,subtree_files,subtree_dirs,subtree_logical_bytes,"
        " newest_mtime,oldest_mtime,errors,skipped_mounts)="
        " (SELECT count(*),d.self_bytes+coalesce(sum(c.subtree_bytes),0),"
        " d.self_files+coalesce(sum(c.subtree_files),0),count(*)+coalesce(sum(c.subtree_dirs),0),"
        " d.self_logical_bytes+coalesce(sum(c.subtree_logical_bytes),0),"
        " max(d.self_newest,coalesce(max(c.newest_mtime),0)),"
        " coalesce(min(nullif(d.self_oldest,0),min(nullif(c.oldest_mtime,0))),"
        " nullif(d.self_oldest,0),min(nullif(c.oldest_mtime,0)),0),"
        " d.self_errors+coalesce(sum(c.errors),0),d.self_skipped+coalesce(sum(c.skipped_mounts),0)"
        " FROM dirs c WHERE c.parent_id=d.dir_id) WHERE dir_id=?2"));
    int rc;
    while ((rc = sqlite3_step(order)) == SQLITE_ROW) {
        BIND(sum, 1, x->gen); BIND(sum, 2, NUM(order,0));
        REQUIRE(done(sum));
    }
    sqlite3_finalize(order);
    sqlite3_finalize(sum);
    return rc == SQLITE_DONE;
}

static bool history(sqlite3 *db, int64_t day) {
    REQUIRE(by_id(db,"DELETE FROM dir_history WHERE day_bucket<=?1-14",day));
    // Seed the full sparse snapshot once per day. Within the day only
    // affected ancestors can change. Keep a significant drop below 10 MiB.
    char last_day[32];
    REQUIRE(get_meta(db,"history_day",last_day,sizeof(last_day)));
    if (strtoll(last_day,NULL,10) != day) {
        REQUIRE(by_id(db,
            "INSERT INTO dir_history SELECT dir_id,?1,subtree_bytes FROM dirs WHERE subtree_bytes>=10485760"
            " ON CONFLICT(dir_id,day_bucket) DO UPDATE SET subtree_bytes=excluded.subtree_bytes",day));
        REQUIRE(set_number(db,"history_day",day));
    }
    return by_id(db,
        "INSERT INTO dir_history(dir_id,day_bucket,subtree_bytes)"
        " SELECT d.dir_id,?1,d.subtree_bytes FROM dirs d WHERE d.dir_id IN affected AND"
        " (d.subtree_bytes>=10485760 OR EXISTS("
        " SELECT 1 FROM dir_history p WHERE p.dir_id=d.dir_id AND p.day_bucket>=?1-1"
        " AND (p.day_bucket=?1 OR abs(d.subtree_bytes-p.subtree_bytes)>=10485760)))"
        " ON CONFLICT(dir_id,day_bucket) DO UPDATE SET subtree_bytes=excluded.subtree_bytes"
        " WHERE subtree_bytes<>excluded.subtree_bytes", day);
}

typedef struct {
    const char *const *paths;   // --dirty-dirs
    size_t count;
    bool incremental, watch, wait_live, report;
    const char *cold_reason;    // set when an incremental attempt had to be given up
} request_t;

typedef struct {
    char uuid[64];
    uint64_t event;
    const char *reason;
} outcome_t;

static bool read_totals(sqlite3 *db, int64_t totals[6]) {
    sqlite3_stmt *s = NULL;
    REQUIRE(prepare(db,&s,"SELECT subtree_bytes,subtree_logical_bytes,subtree_files,"
        "subtree_dirs,errors,skipped_mounts FROM dirs WHERE parent_id IS NULL"));
    bool ok = sqlite3_step(s) == SQLITE_ROW;
    for (int i=0;ok && i<6;i++) totals[i]=NUM(s,i);
    ok = ok && sqlite3_step(s) == SQLITE_DONE;
    sqlite3_finalize(s);
    return ok;
}

static void print_report(index_t *x, const outcome_t *o, const int64_t totals[6], int64_t gen) {
    printf("{\"root_path\":"); mp_json_string(mp_bulk_root(x->bulk));
    printf(",\"mode\":\"%s\",\"reason\":\"%s\",\"scan_gen\":%" PRId64
           ",\"scanned_dirs\":%" PRId64 ",\"renamed\":%" PRId64
           ",\"physical_bytes\":%" PRId64 ",\"logical_bytes\":%" PRId64
           ",\"file_count\":%" PRId64 ",\"dir_count\":%" PRId64
           ",\"errors\":%" PRId64 ",\"skipped_mounts\":%" PRId64
           ",\"last_event_id\":%" PRIu64 ",\"fsevents_uuid\":\"%s\"}\n",
           x->cold?"cold":"incremental",o->reason,gen,x->scanned,x->renamed,
           totals[0],totals[1],totals[2],totals[3],totals[4],totals[5],o->event,o->uuid);
    fflush(stdout);
}

static int64_t today(int64_t now) { return (now+28800)/86400; }

static bool enclosed_volume(const char *root, int64_t dev) {
    char above[PATH_MAX];
    struct stat st;
    if (!strcmp(root,"/")) return true;
    if (strlcpy(above,root,sizeof(above)) >= sizeof(above)) return false;
    parent_path(above);
    return !lstat(above,&st) && st.st_dev != dev;
}

// Losslessly migrate legacy Scheme A (`top_files` full-path table) to Scheme B
// (`files(dir_id, basename)` WITHOUT ROWID). On cold scans we drop top_files
// directly because the scan will repopulate files while preserving dir_id & history.
static bool migrate_legacy_top_files(index_t *x, bool cold_requested, bool *parity_ok) {
    sqlite3 *db = x->db;
    *parity_ok = true;
    if (!cold_requested) {
        int64_t legacy_count = 0, copied_count = 0;
        REQUIRE(scalar(db, "SELECT count(*) FROM top_files", &legacy_count));
        REQUIRE(sql(db,
            "DELETE FROM files;"
            "INSERT OR REPLACE INTO files("
            " dir_id,basename,dev,ino,physical_bytes,logical_bytes,mtime,ext,nlink,is_owner)"
            " SELECT f.dir_id,"
            "  CASE WHEN d.path='/' THEN substr(f.path,2) ELSE substr(f.path,length(d.path)+2) END,"
            "  f.dev,f.ino,f.physical_bytes,f.logical_bytes,f.mtime,f.ext,f.nlink,f.is_owner"
            " FROM top_files f JOIN dirs d ON d.dir_id=f.dir_id"
            " WHERE (CASE WHEN d.path='/' THEN substr(f.path,2) ELSE substr(f.path,length(d.path)+2) END)<>''"
            "  AND instr(CASE WHEN d.path='/' THEN substr(f.path,2) ELSE substr(f.path,length(d.path)+2) END,'/')=0;"));
        REQUIRE(scalar(db, "SELECT count(*) FROM files", &copied_count));
        if (copied_count != legacy_count) *parity_ok = false;
    }
    REQUIRE(sql(db, "DROP TABLE top_files;"));
    return set_meta(db, "schema_version", "2") && set_meta(db, "needs_vacuum", "1");
}

static void compact_after_migration(sqlite3 *db) {
    // Non-fatal space reclamation after dropping legacy top_files (~66% shrink).
    // Must be called outside any open transaction.
    sqlite3_wal_checkpoint_v2(db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
    if (!sql(db, "VACUUM")) {
        fprintf(stderr, "mp_indexer: post-migration VACUUM deferred (%s)\n", sqlite3_errmsg(db));
        return;
    }
    if (sql(db, "BEGIN IMMEDIATE")) {
        if (sql(db, "DELETE FROM meta WHERE key='needs_vacuum'")) sql(db, "COMMIT");
        else sql(db, "ROLLBACK");
    }
    sql(db, "ANALYZE");
    sqlite3_wal_checkpoint_v2(db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
}

static bool run(index_t *x, const request_t *request, mp_paths_t *events, mp_paths_t *renames) {
    sqlite3 *db = x->db;
    int64_t app_id, objects, has_legacy = 0;
    REQUIRE(scalar(db, "PRAGMA application_id", &app_id));
    if (app_id != MP_APP_ID) {
        REQUIRE(scalar(db,"SELECT count(*) FROM sqlite_master",&objects));
        if (app_id || objects) { x->foreign = true; return false; }
    }
    REQUIRE(sql(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY;"
                    "PRAGMA trusted_schema=OFF; PRAGMA wal_autocheckpoint=0;"));
    int64_t wal_mode;
    REQUIRE(scalar(db,"SELECT journal_mode='wal' FROM pragma_journal_mode",&wal_mode) && wal_mode);
    REQUIRE(scalar(db,schema_present,&objects) && scalar(db,legacy_present,&has_legacy) && sql(db,scratch));
    REQUIRE(sqlite3_create_function(db,"mp_package",1,SQLITE_UTF8|SQLITE_DETERMINISTIC,NULL,
                                    sql_package,NULL,NULL) == SQLITE_OK);
    // Anything that may wait (events) or turn out to be a no-op happens before
    // the writer lock is taken. The schema alone is not worth a transaction.
    bool writing = objects != SCHEMA_OBJECTS || app_id != MP_APP_ID || has_legacy != 0;
    bool migrated = false;
    if (writing) REQUIRE(sql(db,"BEGIN IMMEDIATE") && sql(db,"PRAGMA application_id=1297105972;") && sql(db,schema));
    else REQUIRE(sql(db,"BEGIN"));
    const char *root = mp_bulk_root(x->bulk);
    char previous[PATH_MAX], saved_uuid[64], last[32], high[32], generation[32], seeded[32], needs_vac[8];
    outcome_t out = { .reason = "" };
    REQUIRE(get_meta(db,"root_path",previous,sizeof(previous)));
    if (*previous && strcmp(previous,root)) { x->foreign = true; return false; }
    REQUIRE(get_meta(db,"scan_gen",generation,sizeof(generation)) &&
            get_meta(db,"fsevents_uuid",saved_uuid,sizeof(saved_uuid)) &&
            get_meta(db,"last_event_id",last,sizeof(last)) && get_meta(db,"history_day",seeded,sizeof(seeded)) &&
            get_meta(db,"needs_vacuum",needs_vac,sizeof(needs_vac)));
    bool pending_vacuum = needs_vac[0] == '1';
    mp_entry_t top;
    REQUIRE(!mp_bulk_stat(x->bulk, root, &top) && top.is_dir);
    bool have_uuid = mp_event_uuid((dev_t)top.dev, out.uuid);
    uint64_t since = strtoull(last,NULL,10), fence = mp_event_cursor();
    x->cold = !request->incremental || !*previous;
    out.reason = !x->cold ? "" : request->cold_reason ? request->cold_reason : "initial_or_requested";
    if (has_legacy) {
        bool parity_ok = true;
        REQUIRE(migrate_legacy_top_files(x, x->cold, &parity_ok));
        migrated = true;
        if (!parity_ok) {
            x->cold = true;
            out.reason = "schema_migration_rebuild";
        }
    }
    if (!x->cold) {
        sqlite3_stmt *q = NULL;
        REQUIRE(prepare(db,&q,"SELECT 1 FROM dirs WHERE parent_id IS NULL AND dev=? AND ino=?"));
        BIND(q,1,top.dev); BIND(q,2,top.ino);
        bool known = sqlite3_step(q) == SQLITE_ROW;
        sqlite3_finalize(q);
        if (!known || strcmp(out.uuid,saved_uuid) || since > fence) {
            x->cold = true;
            out.reason = "root_or_uuid_changed";
        } else if (!request->count) {
            // Never hold a lock while waiting for FSEvents.
            REQUIRE(sql(db,"COMMIT"));
            writing = false;
            mp_replay_t replay = !have_uuid || !since ? MP_REPLAY_INVALID :
                mp_events_replay(x->bulk,x->db_path,since,request->wait_live,events,renames,&fence);
            // Nothing was lost, and the same cursor can be replayed later. Only
            // a single run has no later, and settles for a full scan.
            if (replay == MP_REPLAY_TIMEOUT && request->watch) {
                if (migrated) compact_after_migration(db);
                errno = ETIMEDOUT;
                x->retry = true;
                return false;
            }
            // The volume or the watched directory may have been replaced
            // during the replay. Rebuild the mount guard before any traversal.
            mp_bulk_t *fresh = mp_bulk_create(root);
            REQUIRE(fresh);
            mp_bulk_destroy(x->bulk);
            x->bulk = fresh;
            root = mp_bulk_root(fresh);
            mp_entry_t after;
            char new_uuid[64];
            REQUIRE(!mp_bulk_stat(fresh,root,&after) && after.is_dir);
            if (replay != MP_REPLAY_OK || !mp_event_uuid((dev_t)after.dev,new_uuid) ||
                strcmp(new_uuid,out.uuid) || top.dev != after.dev || top.ino != after.ino) {
                x->cold = true;
                out.reason = "event_stream_invalid";
                // A device without a usable event stream must not busy-loop
                // through back-to-back full scans under --watch.
                x->no_events = replay != MP_REPLAY_OK;
            } else if (request->watch && !events->count && !renames->count && fence == since &&
                       strtoll(seeded,NULL,10) == today(time(NULL))) {
                // Nothing to commit, so do not write at all: no transaction, no
                // checkpoint. (A new day still gets its history baseline.)
                if (migrated) compact_after_migration(db);
                out.event = since;
                out.reason = "idle";
                int64_t totals[6];
                REQUIRE(!request->report || read_totals(db,totals));
                if (request->report) print_report(x,&out,totals,strtoll(generation,NULL,10));
                return true;
            }
        }
    }
    if (!writing) {
        if (!sqlite3_get_autocommit(db)) REQUIRE(sql(db,"COMMIT"));
        REQUIRE(sql(db,"BEGIN IMMEDIATE"));
        char check[32];
        REQUIRE(get_meta(db,"scan_gen",check,sizeof(check)));
        if (strcmp(check,generation)) { x->retry = true; return false; }  // someone else just updated it
    }
    if (x->cold) {
        // Fence *before* enumeration. A later event can be seen twice but cannot
        // fall into the gap between reading a directory and committing the DB.
        REQUIRE(!mp_bulk_stat(x->bulk,root,&top) && top.is_dir);
        mp_event_uuid((dev_t)top.dev,out.uuid);
        fence = mp_event_cursor();
    }
    x->gen = strtoll(generation,NULL,10);
    REQUIRE(x->gen >= 0 && x->gen < INT64_MAX);
    x->gen++;
    // Take the high-water mark before retiring paths. Surviving inodes retain
    // their old ID on conflict, even when two old names have been exchanged.
    REQUIRE(get_meta(db,"next_dir_id",high,sizeof(high)));
    REQUIRE(scalar(db,"SELECT COALESCE(MAX(dir_id), 0) + 1 FROM dirs",&x->next_id));
    if (strtoll(high,NULL,10) > x->next_id) x->next_id = strtoll(high,NULL,10);
    REQUIRE(init_statements(x));
    if (x->cold) {
        // Detached names are private to this transaction and cannot collide
        // with absolute paths. Drop unvisited rows only after inode matching.
        REQUIRE(sql(db, "DELETE FROM files; DELETE FROM hardlink_refs;"
                        "UPDATE dirs SET path='#'||dir_id;"));
        REQUIRE(directory(x,&top,0,0) && scan_pending(x));
    } else {
        // Resolve every reported name before the first row changes.
        for (size_t i=0;i<request->count;i++) REQUIRE(seed_dirty(x,request->paths[i]));
        if (!request->count) {
            REQUIRE(seed_events(x,events,renames,enclosed_volume(root,top.dev)));
            x->unresolved = 0;   // already covered by the renamed names
        }
        if (!x->job_count) REQUIRE(sql(db,
            "INSERT OR IGNORE INTO affected SELECT dir_id FROM dirs WHERE parent_id IS NULL;"));
        REQUIRE(scan_pending(x) && rescan_suspects(x,renames));
    }
    REQUIRE(reconcile(x) && aggregate(x));
    int64_t now = (int64_t)time(NULL), totals[6];
    REQUIRE(history(db,today(now)) && read_totals(db,totals));
    if (!x->cold && request->count) fence = since;  // manual deltas cannot acknowledge unrelated events
    out.event = fence;
    REQUIRE(set_meta(db,"schema_version","2") &&
            set_meta(db,"root_path",root) && set_meta(db,"fsevents_uuid",out.uuid) &&
            set_number(db,"last_event_id",(int64_t)fence) && set_number(db,"scan_gen",x->gen) &&
            set_number(db,"updated_at",now) && set_number(db,"errors",totals[4]) &&
            set_number(db,"next_dir_id",x->next_id));
    REQUIRE(sql(db,"COMMIT"));
    if (migrated || pending_vacuum) {
        compact_after_migration(db);
    } else {
        sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_PASSIVE,NULL,NULL);
        char wal[PATH_MAX];
        struct stat st;
        if (snprintf(wal,sizeof(wal),"%s-wal",x->db_path) < PATH_MAX && !stat(wal,&st) &&
            st.st_size > 32*1024*1024)
            sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_TRUNCATE,NULL,NULL);
    }
    if (request->report) print_report(x,&out,totals,x->gen);
    return true;
}

typedef enum {
    UPDATED,
    UPDATED_NO_EVENTS,  // full scan because this device has no usable event stream
    UNPROVEN,           // the delta contradicts the index
    TRANSIENT,          // busy, disk full, timed out or changed underneath
    UNAVAILABLE,        // the root cannot be opened
    FATAL
} status_t;

static status_t classify(const index_t *x, int code) {
    if (x->foreign) return FATAL;
    if (x->retry) return TRANSIENT;
    if (!x->cold && (x->unproven || code == SQLITE_CONSTRAINT)) return UNPROVEN;
    switch (code) {
        case SQLITE_CORRUPT: case SQLITE_NOTADB: case SQLITE_READONLY: case SQLITE_PERM:
        case SQLITE_AUTH: case SQLITE_CANTOPEN: case SQLITE_CONSTRAINT: case SQLITE_MISUSE:
            return FATAL;
        default:
            return TRANSIENT;
    }
}

static status_t update_once(const char *root, const char *database, const request_t *request) {
    index_t x = {0};
    mp_paths_t events = {0}, renames = {0};
    char absolute[PATH_MAX], resolved[PATH_MAX], canonical[PATH_MAX];
    if (mp_bulk_normalize(database,absolute)) return FATAL;
    x.db_path = canonical;
    x.bulk = mp_bulk_create(root);
    if (!x.bulk) { perror("mp_indexer root"); return UNAVAILABLE; }
    status_t status = FATAL;
    if (sqlite3_open_v2(absolute,&x.db,SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE |
                          SQLITE_OPEN_NOFOLLOW,NULL) == SQLITE_OK &&
        realpath(absolute,resolved) && !mp_bulk_canonical(x.bulk,resolved,canonical) &&
        sqlite3_busy_timeout(x.db,3000) == SQLITE_OK)
        status = run(&x,request,&events,&renames) ? (x.no_events ? UPDATED_NO_EVENTS : UPDATED)
                                                  : classify(&x,sqlite3_errcode(x.db));
    if (status > UPDATED_NO_EVENTS) {
        const char *reason = x.foreign ? "not a MacPulse index of this root" :
            x.unproven ? "the index contradicts a renamed directory" :
            x.retry ? "events or another writer are still in progress" :
            sqlite3_errcode(x.db) == SQLITE_OK || sqlite3_errcode(x.db) == SQLITE_ROW ||
            sqlite3_errcode(x.db) == SQLITE_DONE ?
            "root, path or filesystem state changed or invalid" : sqlite3_errmsg(x.db);
        fprintf(stderr,"mp_indexer: update aborted (%s)\n",reason);
    }
    if (x.db) {
        sqlite3_stmt *s;
        while ((s=sqlite3_next_stmt(x.db,NULL))) sqlite3_finalize(s);
        if (!sqlite3_get_autocommit(x.db)) sql(x.db,"ROLLBACK");
        sqlite3_close(x.db);
    }
    mp_bulk_destroy(x.bulk);
    free(x.jobs);
    mp_paths_free(&events);
    mp_paths_free(&renames);
    return status;
}

static status_t update(const char *root, const char *database, request_t request) {
    status_t status = update_once(root,database,&request);
    if (status != UNPROVEN) return status;
    // Rolled back. A full scan keeps the dir_id of every surviving inode.
    request.incremental = false;
    request.count = 0;
    request.cold_reason = "unproven_rename";
    return update_once(root,database,&request);
}

int mp_index_update(const char *root, const char *database, bool incremental,
                    const char *const *paths, size_t count, bool wait_live, bool report) {
    status_t status = update(root,database,(request_t){ .paths = paths, .count = count,
        .incremental = incremental, .wait_live = wait_live, .report = report });
    return status > UPDATED_NO_EVENTS;
}

// Keeps the WAL and its index alive between two rounds. Without it every round
// is the last connection to close, which checkpoints, unlinks and recreates
// them even when nothing has changed.
typedef struct { sqlite3 *db; dev_t dev; ino_t ino; } anchor_t;

static void hold_wal(anchor_t *a, const char *database) {
    struct stat st;
    if (stat(database,&st)) return;
    if (a->db && a->dev == st.st_dev && a->ino == st.st_ino) return;
    sqlite3_close(a->db);
    a->db = NULL;
    int64_t unused;
    if (sqlite3_open_v2(database,&a->db,SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW,NULL) != SQLITE_OK ||
        sqlite3_busy_timeout(a->db,3000) != SQLITE_OK || !scalar(a->db,"SELECT count(*) FROM meta",&unused)) {
        sqlite3_close(a->db);
        a->db = NULL;
        return;
    }
    a->dev = st.st_dev;
    a->ino = st.st_ino;
}

int mp_index_watch(const char *root, const char *database) {
    request_t request = { .incremental = true, .watch = true, .report = true };
    anchor_t anchor = {0};
    bool updated = false;
    unsigned failures = 0, blind = 0;
    status_t status;
    for (;;) {
        status = update(root,database,request);
        // A root that never worked is a wrong argument. One that did may be a
        // volume that comes back.
        if (status == FATAL || status == UNPROVEN || (status == UNAVAILABLE && !updated)) break;
        unsigned delay = 0;
        if (status <= UPDATED_NO_EVENTS) {
            updated = request.wait_live = true;
            failures = 0;
            hold_wal(&anchor,database);
            blind = status == UPDATED_NO_EVENTS ? blind+1 : 0;
            if (blind) delay = blind < 6 ? 30u << (blind-1) : 900;   // repeated full scans
        } else {
            failures++;
            delay = failures < 7 ? 1u << (failures-1) : 60;
            fprintf(stderr,"mp_indexer: retrying in %us\n",delay);
        }
        if (delay) sleep(delay);
    }
    sqlite3_close(anchor.db);
    return 1;
}

#ifndef MP_INDEXER_NO_MAIN
static bool cache_path(char path[PATH_MAX]) {
    const char *home = getenv("HOME");
    REQUIRE(home && home[0]=='/' && !mp_bulk_normalize(home, path));
    struct stat st;
    REQUIRE(strlcat(path,"/.cache",PATH_MAX) < PATH_MAX && (!mkdir(path,0700) || errno==EEXIST));
    REQUIRE(!lstat(path,&st) && S_ISDIR(st.st_mode) && st.st_uid==geteuid());
    REQUIRE(strlcat(path,"/macpulse",PATH_MAX) < PATH_MAX && (!mkdir(path,0700) || errno==EEXIST));
    int fd = open(path,O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY);
    REQUIRE(fd>=0);
    bool secure = !fstat(fd,&st) && st.st_uid==geteuid() && !fchmod(fd,0700);
    close(fd);
    REQUIRE(secure);
    return strlcat(path,"/disk_index.sqlite",PATH_MAX) < PATH_MAX;
}

static int usage(void) {
    fprintf(stderr,"mp_indexer --root-smoke | --root PATH [--db PATH] "
                   "[--incremental | --watch | --dirty-dirs PATH ...]\n");
    return 2;
}

int main(int argc,char **argv) {
    umask(077);
    struct rlimit limit;
    if (getrlimit(RLIMIT_NOFILE,&limit)) return 1;
    rlim_t target = limit.rlim_max < 4096 ? limit.rlim_max : 4096;
    if (limit.rlim_cur < target) {
        limit.rlim_cur = target;
        if (setrlimit(RLIMIT_NOFILE,&limit)) { perror("RLIMIT_NOFILE"); return 1; }
    }
    if (argc==2 && !strcmp(argv[1],"--root-smoke")) return mp_bulk_root_smoke();
    const char *root=NULL,*db=NULL;
    bool watch=false, incremental=false;
    const char **dirty=calloc((size_t)argc,sizeof(*dirty));
    if (!dirty) return 1;
    size_t count=0;
    for (int i=1;i<argc;i++) {
        if (!strcmp(argv[i],"--root") && i+1<argc) root=argv[++i];
        else if (!strcmp(argv[i],"--db") && i+1<argc) db=argv[++i];
        else if (!strcmp(argv[i],"--watch")) watch=incremental=true;
        else if (!strcmp(argv[i],"--incremental")) incremental=true;
        else if (!strcmp(argv[i],"--dirty-dirs")) {
            size_t before=count;
            while (i+1<argc && strncmp(argv[i+1],"--",2)) dirty[count++]=argv[++i];
            if (count==before) return usage();
            incremental=true;
        } else return usage();
    }
    if (!root || (watch && count)) return usage();
    char path[PATH_MAX];
    if (!db) { if (!cache_path(path)) return 1; db=path; }
    int rc = watch ? mp_index_watch(root,db) : mp_index_update(root,db,incremental,dirty,count,false,true);
    free(dirty);
    return rc;
}
#endif
