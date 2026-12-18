/*
 * Mounted SMB shares, from the kernel's cached statfs records only.
 *
 * getfsstat(MNT_NOWAIT) never sends a request to the server, so an offline
 * NAS cannot leave the caller in an uninterruptible wait. The numbers are as
 * old as the last time anything on this Mac asked the share for its capacity.
 * Nothing here may stat, open or enumerate a path below a network mount.
 */
#ifndef MP_NET_VOLUMES_H
#define MP_NET_VOLUMES_H
#include <stdbool.h>
#include <stdint.h>
#include <sys/param.h>
#include <sys/mount.h>
#include "../core/mp_core.h"

#define MP_NET_MAX_VOLUMES 4
#define MP_NET_WARN_PCT    85.0f
#define MP_NET_CRIT_PCT    92.0f

typedef struct {
    char              name[64];
    char              path[256];
    int64_t           total_bytes;      /* zero while the kernel has no record */
    int64_t           available_bytes;
    float             used_pct;
    mp_health_level_t status;
} mp_net_volume_t;

/* Pure projection of mount records. Never exposes f_mntfromname, which holds
 * the server account. */
uint32_t mp_net_select(const struct statfs *mounts, int count, mp_net_volume_t *out, uint32_t cap);

/* Cold path, any queue except main. False keeps the caller's last snapshot. */
bool mp_net_collect(mp_net_volume_t *out, uint32_t cap, uint32_t *count);

/* Recompute volume health status using custom warning/critical percent thresholds. */
void mp_net_apply_thresholds(mp_net_volume_t *volumes, uint32_t count, float warn_pct, float crit_pct);

#endif
