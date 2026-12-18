#ifndef MP_INDEXER_H
#define MP_INDEXER_H
#include <stdbool.h>
#include <stddef.h>

int mp_index_update(const char *root, const char *database, bool incremental,
                    const char *const *paths, size_t count, bool wait_live, bool report);
/* Follow the root until a permanent error. Rounds without a change only read.
 * Busy databases, timeouts and absent volumes are retried with a backoff. */
int mp_index_watch(const char *root, const char *database);
#endif
