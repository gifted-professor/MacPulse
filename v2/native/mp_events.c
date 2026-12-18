#include "mp_events.h"
#include <CoreServices/CoreServices.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

bool mp_paths_add(mp_paths_t *paths, const char *path) {
    if (paths->count == paths->capacity) {
        size_t cap = paths->capacity ? paths->capacity * 2 : 32;
        if (cap > SIZE_MAX / sizeof(char *)) return false;
        char **items = realloc(paths->items, cap * sizeof(*items));
        if (!items) return false;
        paths->items = items;
        paths->capacity = cap;
    }
    char *copy = strdup(path);
    if (!copy) return false;
    paths->items[paths->count++] = copy;
    return true;
}

void mp_paths_free(mp_paths_t *paths) {
    for (size_t i = 0; i < paths->count; i++) free(paths->items[i]);
    free(paths->items);
    *paths = (mp_paths_t){0};
}

bool mp_database_file(const char *db, const char *path) {
    size_t n = strlen(db);
    if (strncmp(path, db, n)) return false;
    return !path[n] || !strcmp(path+n, "-wal") || !strcmp(path+n, "-shm") ||
           !strcmp(path+n, "-journal");
}

uint64_t mp_event_cursor(void) { return FSEventsGetCurrentEventId(); }

bool mp_event_uuid(dev_t device, char uuid[64]) {
    uuid[0] = 0;
    CFUUIDRef id = FSEventsCopyUUIDForDevice(device);
    if (!id) return false;
    CFStringRef s = CFUUIDCreateString(NULL, id);
    CFRelease(id);
    if (!s) return false;
    bool ok = CFStringGetCString(s, uuid, 64, kCFStringEncodingUTF8);
    CFRelease(s);
    return ok;
}

bool mp_event_requires_scan(uint32_t f) {
    return (f & (kFSEventStreamEventFlagMustScanSubDirs |
                 kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
                 kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged |
                 kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)) != 0;
}

static bool ignorable_mount_event(mp_bulk_t *bulk, uint32_t flags, const char *raw_path) {
    const uint32_t mount = kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount;
    const uint32_t fatal = kFSEventStreamEventFlagMustScanSubDirs |
        kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
        kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged |
        kFSEventStreamEventFlagHistoryDone;
    if (!(flags & mount) || (flags & fatal)) return false;
    if (!raw_path || *raw_path != '/') return false;
    char path[PATH_MAX];
    if (mp_bulk_canonical(bulk, raw_path, path)) return false;
    const char *root = mp_bulk_root(bulk);
    size_t plen = strlen(path);
    if (!strncasecmp(root, path, plen) && (!root[plen] || root[plen] == '/'))
        return false;
    static const char *const excluded[] = {
        "/Volumes/",
        "/Library/Developer/CoreSimulator/"
    };
    for (size_t i = 0; i < sizeof(excluded) / sizeof(*excluded); i++) {
        size_t n = strlen(excluded[i]);
        if (!strncasecmp(path, excluded[i], n) && path[n] != '\0') return true;
    }
    return false;
}

/* Both endpoints of a rename report the old or the new *name*. The flags of one
 * path are ORed, so a name reused by another type can be a file and a directory. */
static bool is_directory_event(uint32_t flags) {
    return (flags & kFSEventStreamEventFlagItemIsDir) ||
        !(flags & (kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsSymlink));
}

/* A plain rename leaves the directory's own entries alone. */
static bool renamed_only(uint32_t flags) {
    const uint32_t content = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
        kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemCloned |
        kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsSymlink;
    return (flags & kFSEventStreamEventFlagItemRenamed) && !(flags & content);
}

typedef struct {
    mp_bulk_t *bulk;
    const char *db;
    mp_paths_t *dirty, *renamed;
    dispatch_semaphore_t history, changed;
    atomic_uint delivered;
    bool failed;
    uint64_t since, last;
} replay_t;

static void collect(ConstFSEventStreamRef stream, void *info, size_t n, void *paths,
                    const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    (void)stream;
    replay_t *r = info;
    const char *root = mp_bulk_root(r->bulk);
    size_t len = strlen(root);
    bool history = false;
    atomic_fetch_add(&r->delivered, 1);
    for (size_t i = 0; i < n; i++) {
        if (flags[i] & kFSEventStreamEventFlagHistoryDone) { history = true; continue; }
        // sinceWhen may be delivered once more. Counting it again would keep an
        // idle watch busy for ever. RootChanged always carries ID zero.
        if (ids[i] && ids[i] <= r->since) continue;
        if (mp_event_requires_scan(flags[i])) {
            if (ignorable_mount_event(r->bulk, flags[i], ((char **)paths)[i])) {
                if (ids[i] > r->last) r->last = ids[i];
                continue;
            }
            r->failed = true;
            break;
        }
        char path[PATH_MAX];
        if (mp_bulk_canonical(r->bulk, ((char **)paths)[i], path)) { r->failed = true; break; }
        // Our own commits are not work, so they never move the cursor either:
        // storing it would be the next commit.
        if (mp_database_file(r->db, path)) continue;
        if (ids[i] > r->last) r->last = ids[i];
        if (strncmp(path, root, len) || (len > 1 && path[len] && path[len] != '/')) continue;
        // Directory-level coalescing may omit the names of changed children.
        // A rename also dirties both parents (one event for each endpoint).
        if (is_directory_event(flags[i])) {
            if ((flags[i] & kFSEventStreamEventFlagItemRenamed) && !mp_paths_add(r->renamed, path)) {
                r->failed = true;
                break;
            }
            if (!renamed_only(flags[i]) && !mp_paths_add(r->dirty, path)) { r->failed = true; break; }
        }
        if (strcmp(path, root)) {
            char *slash = strrchr(path, '/');
            slash[slash == path ? 1 : 0] = 0;
        }
        if (!mp_paths_add(r->dirty, path) || r->dirty->count > 100000) { r->failed = true; break; }
    }
    if (history || r->failed) dispatch_semaphore_signal(r->history);
    if (r->dirty->count || r->failed) dispatch_semaphore_signal(r->changed);
}

static void drain(void *unused) { (void)unused; }

/* A long history is fine as long as it keeps arriving. */
static bool await_history(replay_t *r) {
    for (int slice = 0; slice < 12; slice++) {
        unsigned before = atomic_load(&r->delivered);
        if (!dispatch_semaphore_wait(r->history, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC))) return true;
        if (atomic_load(&r->delivered) == before) return false;
    }
    return false;
}

mp_replay_t mp_events_replay(mp_bulk_t *bulk, const char *db, uint64_t since, bool wait_live,
                             mp_paths_t *dirty, mp_paths_t *renamed, uint64_t *cursor) {
    CFStringRef path = CFStringCreateWithFileSystemRepresentation(NULL, mp_bulk_root(bulk));
    if (!path) return MP_REPLAY_INVALID;
    CFArrayRef roots = CFArrayCreate(NULL, (const void **)&path, 1, &kCFTypeArrayCallBacks);
    CFRelease(path);
    if (!roots) return MP_REPLAY_INVALID;
    // Start from what is already committed, never from the current system-wide ID:
    // an event not seen by this replay must still be replayed by the next one.
    replay_t state = { .bulk = bulk, .db = db, .dirty = dirty, .renamed = renamed,
        .history = dispatch_semaphore_create(0), .changed = dispatch_semaphore_create(0),
        .since = since, .last = since };
    FSEventStreamContext context = {0, &state, NULL, NULL, NULL};
    dispatch_queue_t queue = dispatch_queue_create("com.macpulse.index.replay", DISPATCH_QUEUE_SERIAL);
    FSEventStreamRef stream = FSEventStreamCreate(NULL, collect, &context, roots, since, 0.1,
        kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents |
        kFSEventStreamCreateFlagNoDefer);
    CFRelease(roots);
    mp_replay_t result = MP_REPLAY_INVALID;
    if (stream) {
        FSEventStreamSetDispatchQueue(stream, queue);
        if (FSEventStreamStart(stream)) {
            result = await_history(&state) ? MP_REPLAY_OK : MP_REPLAY_TIMEOUT;
            if (result == MP_REPLAY_OK && wait_live)
                dispatch_semaphore_wait(state.changed, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_SEC));
            // Events still held back by the latency window belong to this batch.
            // This does not prove that history is complete: whatever is missed
            // stays above the cursor and is delivered again next time.
            if (result == MP_REPLAY_OK) FSEventStreamFlushSync(stream);
            FSEventStreamStop(stream);
        }
        FSEventStreamInvalidate(stream);
        dispatch_sync_f(queue, NULL, drain);
        FSEventStreamRelease(stream);
    }
    dispatch_release(queue);
    dispatch_release(state.history);
    dispatch_release(state.changed);
    if (state.failed) return MP_REPLAY_INVALID;
    if (result == MP_REPLAY_OK) *cursor = state.last;
    return result;
}
