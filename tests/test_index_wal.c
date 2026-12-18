#define _DARWIN_C_SOURCE
#include "mp_events.h"
#include "mp_indexer.h"
#include <CoreServices/CoreServices.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <sqlite3.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "test_index_wal:%d: %s (errno=%d)\n", __LINE__, #expr, errno); \
    exit(1); \
} } while (0)

enum { READERS = 4, UPDATES = 64, STEP = 4096 };
typedef struct {
    const char *database;
    atomic_int observed;
    unsigned reads, generations;
} reader_t;

static void expect_sql(int rc, int expected, sqlite3 *db) {
    if (rc != expected) {
        fprintf(stderr, "reader: %s (%d), expected %d: %s\n",
                sqlite3_errstr(rc), rc, expected, sqlite3_errmsg(db));
        exit(1);
    }
}

static void *read_snapshots(void *context) {
    reader_t *reader = context;
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(reader->database, &db, SQLITE_OPEN_READONLY |
                             SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_NOMUTEX, NULL);
    expect_sql(rc, SQLITE_OK, db);
    CHECK(sqlite3_db_readonly(db, "main") == 1);
    expect_sql(sqlite3_busy_timeout(db, 3000), SQLITE_OK, db);
    sqlite3_stmt *s = NULL;
    expect_sql(sqlite3_prepare_v2(db, "PRAGMA journal_mode", -1, &s, NULL), SQLITE_OK, db);
    expect_sql(sqlite3_step(s), SQLITE_ROW, db);
    CHECK(!strcmp((const char *)sqlite3_column_text(s, 0), "wal"));
    expect_sql(sqlite3_finalize(s), SQLITE_OK, db);

    /* One statement = one snapshot. Verify the generation-specific file
     * length and both self/subtree totals all the way up to the root. */
    const char *query =
        "SELECT CAST(g.value AS INTEGER),"
        " r.scan_gen, m.scan_gen, d.scan_gen, f.logical_bytes,"
        " d.self_logical_bytes, m.subtree_logical_bytes, r.subtree_logical_bytes,"
        " f.physical_bytes, d.self_bytes, m.subtree_bytes, r.subtree_bytes,"
        " r.subtree_files, r.subtree_dirs, r.errors"
        " FROM meta g JOIN dirs r ON r.parent_id IS NULL"
        " JOIN dirs m ON m.parent_id=r.dir_id JOIN dirs d ON d.parent_id=m.dir_id"
        " JOIN files f ON f.dir_id=d.dir_id WHERE g.key='scan_gen'";
    expect_sql(sqlite3_prepare_v2(db, query, -1, &s, NULL), SQLITE_OK, db);
    int previous = 0;
    while (previous < UPDATES + 1) {
        expect_sql(sqlite3_step(s), SQLITE_ROW, db);
        int generation = sqlite3_column_int(s, 0);
        CHECK(generation >= previous && generation > 0 && generation <= UPDATES + 1);
        for (int i = 1; i <= 3; i++) CHECK(sqlite3_column_int(s, i) == generation);
        for (int i = 4; i <= 7; i++) CHECK(sqlite3_column_int64(s, i) == generation * STEP);
        sqlite3_int64 physical = sqlite3_column_int64(s, 8);
        CHECK(physical > 0);
        for (int i = 9; i <= 11; i++) CHECK(sqlite3_column_int64(s, i) == physical);
        CHECK(sqlite3_column_int(s, 12) == 1 && sqlite3_column_int(s, 13) == 2);
        CHECK(sqlite3_column_int(s, 14) == 0);
        expect_sql(sqlite3_step(s), SQLITE_DONE, db);
        expect_sql(sqlite3_reset(s), SQLITE_OK, db);
        reader->reads++;
        if (previous != generation) {
            previous = generation;
            reader->generations++;
            atomic_store(&reader->observed, generation);
        }
        sched_yield();
    }
    expect_sql(sqlite3_finalize(s), SQLITE_OK, db);
    CHECK(sqlite3_close(db) == SQLITE_OK);
    return NULL;
}

static void await_readers(reader_t readers[READERS], int generation) {
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 10ull * 1000000000;
    for (int i = 0; i < READERS; i++) {
        while (atomic_load(&readers[i].observed) < generation) {
            CHECK(clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline);
            sched_yield();
        }
    }
}

static void test_event_fallback(void) {
    const uint32_t flags[] = {
        kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped,
        kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagEventIdsWrapped,
        kFSEventStreamEventFlagRootChanged, kFSEventStreamEventFlagMount,
        kFSEventStreamEventFlagUnmount
    };
    for (size_t i = 0; i < sizeof(flags)/sizeof(*flags); i++)
        CHECK(mp_event_requires_scan(flags[i]));
    CHECK(!mp_event_requires_scan(kFSEventStreamEventFlagItemRenamed |
                                   kFSEventStreamEventFlagItemIsDir));
    CHECK(!mp_event_requires_scan(kFSEventStreamEventFlagHistoryDone));
}

int main(int argc, char **argv) {
    test_event_fallback();
    umask(077);
    char base[PATH_MAX], database[PATH_MAX], root[PATH_MAX], mid[PATH_MAX];
    char dirty[PATH_MAX], payload[PATH_MAX];
    CHECK(argc == 2 && realpath(argv[1], base));
    CHECK(snprintf(database, sizeof(database), "%s/wal.sqlite", base) < PATH_MAX);
    CHECK(snprintf(root, sizeof(root), "%s/tree", base) < PATH_MAX);
    CHECK(snprintf(mid, sizeof(mid), "%s/a", root) < PATH_MAX);
    CHECK(snprintf(dirty, sizeof(dirty), "%s/b", mid) < PATH_MAX);
    CHECK(snprintf(payload, sizeof(payload), "%s/data", dirty) < PATH_MAX);
    struct stat st;
    CHECK(lstat(database, &st) < 0 && errno == ENOENT);
    CHECK(!mkdir(root, 0700) && !mkdir(mid, 0700) && !mkdir(dirty, 0700));
    int fd = open(payload, O_CREAT | O_EXCL | O_WRONLY, 0600);
    CHECK(fd >= 0);
    CHECK(pwrite(fd, "x", 1, STEP - 1) == 1);
    CHECK(mp_index_update(root, database, false, NULL, 0, false, false) == 0);

    pthread_t threads[READERS];
    reader_t readers[READERS] = {0};
    for (int i = 0; i < READERS; i++) {
        atomic_init(&readers[i].observed, 0);
        readers[i].database = database;
        CHECK(!pthread_create(&threads[i], NULL, read_snapshots, readers + i));
    }
    await_readers(readers, 1);
    const char *paths[] = {dirty};
    for (int generation = 2; generation <= UPDATES + 1; generation++) {
        CHECK(pwrite(fd, "x", 1, generation * STEP - 1) == 1);
        CHECK(mp_index_update(root, database, true, paths, 1, false, false) == 0);
        /* Do not let a reader pass just by observing the final generation. */
        if (generation % 8 == 0 || generation == UPDATES + 1)
            await_readers(readers, generation);
    }
    CHECK(!close(fd));
    unsigned reads = 0, minimum = UPDATES + 1;
    for (int i = 0; i < READERS; i++) {
        CHECK(!pthread_join(threads[i], NULL));
        reads += readers[i].reads;
        if (readers[i].generations < minimum) minimum = readers[i].generations;
    }
    CHECK(minimum >= UPDATES / 8 + 2);
    printf("mp_indexer WAL: writers=1 readers=%d cold=1 updates=%d reads=%u "
           "min_generations=%u SQLITE_BUSY=0 inconsistent=0 FSEvents_flags=OK\n",
           READERS, UPDATES, reads, minimum);
    return 0;
}
