#ifndef MP_EVENTS_H
#define MP_EVENTS_H
#include "mp_bulk.h"
#include <sys/types.h>

typedef struct {
    char **items;
    size_t count, capacity;
} mp_paths_t;

bool mp_paths_add(mp_paths_t *paths, const char *path);
void mp_paths_free(mp_paths_t *paths);
bool mp_database_file(const char *db, const char *path);
uint64_t mp_event_cursor(void);
bool mp_event_uuid(dev_t device, char uuid[64]);
bool mp_event_requires_scan(uint32_t flags);
typedef enum {
    MP_REPLAY_OK,
    MP_REPLAY_TIMEOUT,  /* no HistoryDone in time, the same cursor can be retried */
    MP_REPLAY_INVALID   /* dropped, wrapped or unmounted: only a full scan is safe */
} mp_replay_t;

/* Deliver everything after `since`. `dirty` gets the directories whose entries
 * may have changed, `renamed` each endpoint name of a directory rename. In watch
 * mode idle until an event or timeout. The cursor only moves to the last event
 * that was handed over: the caller must commit those before storing it. */
mp_replay_t mp_events_replay(mp_bulk_t *bulk, const char *db, uint64_t since, bool wait_live,
                             mp_paths_t *dirty, mp_paths_t *renamed, uint64_t *cursor);
#endif
