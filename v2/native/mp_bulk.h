#ifndef MP_BULK_H
#define MP_BULK_H

#include <limits.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct mp_bulk mp_bulk_t;

typedef struct {
    const char *path;
    int64_t dev, ino, mtime, physical_bytes, logical_bytes, nlink;
    bool is_dir;
} mp_entry_t;

typedef struct {
    int64_t errors, skipped_mounts, skipped_firmlinks, skipped_clones;
} mp_bulk_counts_t;

/* One immutable snapshot of the root, mount boundaries and firmlinks per
 * scan. Pass mp_bulk_root() and paths returned by visit() back to the API. */
mp_bulk_t *mp_bulk_create(const char *absolute_root);
const char *mp_bulk_root(const mp_bulk_t *scan);
void mp_bulk_destroy(mp_bulk_t *scan);

/* Lexical only, never resolves a symlink or probes a mount. canonical() also
 * maps Data-volume FSEvents back to their root-side firmlink spellings. */
int mp_bulk_normalize(const char *path, char out[PATH_MAX]);
int mp_bulk_canonical(mp_bulk_t *scan, const char *path, char out[PATH_MAX]);

/* Nonrecursive. Paths in callbacks are borrowed until the callback returns.
 * Returns 0 on success, -1 with errno on failure or nonzero callback result.
 * Counts are for this directory only, including skipped, malformed records. */
int mp_bulk_stat(mp_bulk_t *scan, const char *path, mp_entry_t *out);
int mp_bulk_read(mp_bulk_t *scan, const char *path,
                 int (*visit)(const mp_entry_t *entry, void *ctx), void *ctx,
                 mp_bulk_counts_t *counts);
/* Require the open directory to still have its queued identity. On a
 * same-volume swap return ESTALE before invoking any visitor. */
int mp_bulk_read_checked(mp_bulk_t *scan, const char *path, int64_t dev, int64_t ino,
                         int (*visit)(const mp_entry_t *entry, void *ctx), void *ctx,
                         mp_bulk_counts_t *counts);

/* Read-only bounded traversal. Prints JSON and returns a process exit code. */
int mp_bulk_root_smoke(void);

#endif
