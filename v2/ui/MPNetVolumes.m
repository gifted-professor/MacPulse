#import <Foundation/Foundation.h>
#import "MPNetVolumes.h"
#include <stdlib.h>
#include <string.h>

static mp_health_level_t mp_net_status_for_pct(float used_pct, float warn_pct, float crit_pct) {
    if (!(warn_pct >= 0.0f && warn_pct <= 100.0f)) warn_pct = MP_NET_WARN_PCT;
    if (!(crit_pct >= 0.0f && crit_pct <= 100.0f)) crit_pct = MP_NET_CRIT_PCT;
    float eff_crit = crit_pct >= warn_pct ? crit_pct : warn_pct;
    if (used_pct >= eff_crit) return MP_HEALTH_CRITICAL;
    if (used_pct >= warn_pct) return MP_HEALTH_CAUTION;
    return MP_HEALTH_GOOD;
}

uint32_t mp_net_select(const struct statfs *mounts, int count, mp_net_volume_t *out, uint32_t cap) {
    uint32_t n = 0;
    for (int i = 0; i < count && n < cap; ++i) {
        const struct statfs *m = &mounts[i];
        if (strcmp(m->f_fstypename, "smbfs") || (m->f_flags & MNT_DONTBROWSE)) continue;
        bool duplicate = false;   /* one share mounted twice is one capacity */
        for (int j = 0; j < i && !duplicate; ++j)
            duplicate = !strcmp(mounts[j].f_fstypename, "smbfs") && !(mounts[j].f_flags & MNT_DONTBROWSE) &&
                        !strcmp(mounts[j].f_mntfromname, m->f_mntfromname);
        if (duplicate || strlen(m->f_mntonname) >= sizeof(out->path)) continue;

        mp_net_volume_t v = {0};
        strlcpy(v.path, m->f_mntonname, sizeof(v.path));
        const char *slash = strrchr(v.path, '/');
        size_t len = strlcpy(v.name, slash && slash[1] ? slash + 1 : v.path, sizeof(v.name));
        if (len >= sizeof(v.name)) {    /* do not cut a UTF-8 sequence */
            size_t end = sizeof(v.name) - 1;
            while (end && ((unsigned char)v.name[end - 1] & 0xC0) == 0x80) --end;
            if (end && (unsigned char)v.name[end - 1] >= 0xC0) --end;
            v.name[end] = '\0';
        }
        const double block = m->f_bsize, total = (double)m->f_blocks * block, avail = (double)m->f_bavail * block;
        if (total > 0 && total < 9e18) {
            v.total_bytes = (int64_t)total;
            v.available_bytes = (int64_t)(avail < total ? avail : total);
            v.used_pct = (float)((total - (double)v.available_bytes) * 100.0 / total);
            v.status = mp_net_status_for_pct(v.used_pct, MP_NET_WARN_PCT, MP_NET_CRIT_PCT);
        }
        out[n++] = v;
    }
    return n;
}

void mp_net_apply_thresholds(mp_net_volume_t *volumes, uint32_t count, float warn_pct, float crit_pct) {
    if (!volumes) return;
    for (uint32_t i = 0; i < count; ++i) {
        if (volumes[i].total_bytes <= 0) {
            volumes[i].status = MP_HEALTH_GOOD;
            continue;
        }
        volumes[i].status = mp_net_status_for_pct(volumes[i].used_pct, warn_pct, crit_pct);
    }
}

bool mp_net_collect(mp_net_volume_t *out, uint32_t cap, uint32_t *count) {
    /* Mounts can appear between the two calls. A full buffer may be truncated. */
    for (int attempt = 0; attempt < 3; ++attempt) {
        int need = getfsstat(NULL, 0, MNT_NOWAIT);
        if (need < 1) return false;
        int room = need + 8;
        struct statfs *mounts = calloc((size_t)room, sizeof(*mounts));
        if (!mounts) return false;
        int got = getfsstat(mounts, (int)((size_t)room * sizeof(*mounts)), MNT_NOWAIT);
        if (got > 0 && got < room) {
            *count = mp_net_select(mounts, got, out, cap);
            free(mounts);
            return true;
        }
        free(mounts);
        if (got < 1) return false;
    }
    return false;
}
