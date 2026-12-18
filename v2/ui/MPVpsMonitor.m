/*
 * MacPulse v4.3.1 — live Studio VPS traffic & remaining quota monitor.
 *
 *  - Frame-0 cache from ~/Library/Caches/studio-ip/vps-quota-cache.json
 *    or ~/.cache/macpulse/vps_quota_cache.json.
 *  - Refresh waterfall:
 *      1) Loopback / Tailscale HTTP hub (`127.0.0.1` / `100.64.0.0/10` / `.ts.net`)
 *         using persistent Keep-Alive NSURLSession, proxy bypass, negative TCP probe
 *         TTL cache (60s), and ETag `304 Not Modified`.
 *      2) Direct parallel SSH ControlMaster multiplexing (`ControlPersist=300`) to the
 *         nodes listed in ~/.config/studio-ip/vps_quota_config.json. None are built in.
 *         Runs `vnstat -i <iface> --json` directly (~0.5s warm vs ~2.7s cold).
 *      3) Fallback to the user-configured quota CLI, if any, when direct SSH fails.
 */
#import "MPVpsMonitor.h"
#import "MPPolicyFile.h"
#import "MPChildReaper.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <malloc/malloc.h>
#include <math.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

#define MP_VPS_CACHE_STALE_SEC    600
#define MP_VPS_HTTP_TIMEOUT_SEC   12.0
#define MP_VPS_CLI_TIMEOUT_MS     15000
#define MP_VPS_SSH_TIMEOUT_MS     9000
#define MP_VPS_NEG_PROBE_TTL_SEC  60
#define MP_VPS_DNS_TIMEOUT_MS     2000
#define MP_VPS_MAX_JSON_BYTES     (512 * 1024)
#define MP_VPS_GB                 1000000000.0
#define MP_VPS_GIB                1073741824.0
#define MP_VPS_TB                 1000000000000.0

static NSString *const kMPDefaultVpsURL    = @"http://127.0.0.1:18790/quota";
static NSString *const kMPVpsConfigPath    = @".config/studio-ip/vps_quota_config.json";
static NSString *const kMPSafetyPolicyPath = @".config/macpulse/safety_policy.json";
static NSString *const kMPVpsTokenPath     = @".config/macpulse/vps_token";

static inline NSDictionary *MPVpsDict(id o) { return [o isKindOfClass:[NSDictionary class]] ? o : nil; }
static inline NSArray *MPVpsArr(id o) { return [o isKindOfClass:[NSArray class]] ? o : nil; }
static inline NSNumber *MPVpsNum(id o) { return [o isKindOfClass:[NSNumber class]] ? o : nil; }
static inline NSString *MPVpsStr(id o) { return [o isKindOfClass:[NSString class]] ? o : nil; }

static inline int64_t mp_vps_now_sec(void) { return (int64_t)time(NULL); }

static void mp_vps_set_cstr(char *dst, size_t len, const char *src) {
    if (!dst || len == 0) return;
    strlcpy(dst, src ? src : "", len);
}

static float mp_vps_clamp_pct(double v) {
    if (!(v >= 0.0)) return 0.0f;
    if (v > 100.0) return 100.0f;
    return (float)v;
}

static double mp_vps_round(double v, double scale) {
    return round(v * scale) / scale;
}

static NSString *mp_vps_shared_cache_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/studio-ip/vps-quota-cache.json"];
}

static NSString *mp_vps_own_cache_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".cache/macpulse/vps_quota_cache.json"];
}

static NSString *mp_vps_config_file_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:kMPVpsConfigPath];
}

BOOL MPVpsIsAllowedHost(NSString *host) {
    if (!host.length) return NO;
    NSString *h = host.lowercaseString;
    if ([h hasPrefix:@"["] && [h hasSuffix:@"]"] && h.length > 2) {
        h = [h substringWithRange:NSMakeRange(1, h.length - 2)];
    }
    if ([h isEqualToString:@"127.0.0.1"] || [h isEqualToString:@"localhost"] || [h isEqualToString:@"::1"]) {
        return YES;
    }
    struct in_addr addr;
    if (inet_pton(AF_INET, h.UTF8String, &addr) == 1) {
        uint32_t ip = ntohl(addr.s_addr);
        /* Loopback 127.0.0.0/8 or Tailscale CGNAT 100.64.0.0/10 */
        return ((ip & 0xFF000000u) == 0x7F000000u) || ((ip & 0xFFC00000u) == 0x64400000u);
    }
    if ([h hasSuffix:@".ts.net"] && h.length > 7) {
        return YES;
    }
    return NO;
}

static void mp_vps_short_error(NSString *raw, char *out, size_t outLen) {
    if (!raw.length) {
        mp_vps_set_cstr(out, outLen, "连接失败");
        return;
    }
    NSString *low = raw.lowercaseString;
    if ([low containsString:@"timeout"] || [low containsString:@"timed out"]) {
        mp_vps_set_cstr(out, outLen, "SSH 超时");
        return;
    }
    if ([low containsString:@"refused"] || [low containsString:@"unreachable"] ||
        [low containsString:@"resolve"] || [low containsString:@"ssh"]) {
        mp_vps_set_cstr(out, outLen, "连接失败");
        return;
    }
    if ([low containsString:@"vnstat"]) {
        mp_vps_set_cstr(out, outLen, "vnstat 异常");
        return;
    }
    mp_vps_set_cstr(out, outLen, raw.UTF8String);
}

static const mp_vps_node_t *mp_vps_find_prev_node(const mp_vps_quota_t *prev, const char *nodeId) {
    if (!prev || !nodeId || !nodeId[0]) return NULL;
    uint32_t count = prev->node_count > MP_VPS_MAX_NODES ? MP_VPS_MAX_NODES : prev->node_count;
    for (uint32_t i = 0; i < count; i++) {
        if (prev->nodes[i].valid && strcmp(prev->nodes[i].node_id, nodeId) == 0) {
            return &prev->nodes[i];
        }
    }
    return NULL;
}

static void mp_vps_recompute_summary(mp_vps_quota_t *q, NSDictionary *root) {
    if (!q) return;
    bool rootOK = [MPVpsNum(root[@"ok"]) boolValue];
    NSDictionary *sum = MPVpsDict(root[@"summary"]);
    if (rootOK && sum && MPVpsNum(sum[@"total_quota_gb"]) && MPVpsNum(sum[@"total_remaining_gb"])) {
        q->has_summary = true;
        q->total_quota_gb = MPVpsNum(sum[@"total_quota_gb"]).doubleValue;
        q->total_used_gb = MPVpsNum(sum[@"total_used_gb"]).doubleValue;
        q->total_remaining_gb = MPVpsNum(sum[@"total_remaining_gb"]).doubleValue;
        q->total_pct_remaining = mp_vps_clamp_pct(MPVpsNum(sum[@"total_pct_remaining"]).doubleValue);
        q->today_used_gb = MPVpsNum(sum[@"today_used_gb"]).doubleValue;
        q->last_24h_used_gb = MPVpsNum(sum[@"last_24h_used_gb"]).doubleValue;
        return;
    }

    double totQuota = 0.0, totUsed = 0.0, totRem = 0.0, totToday = 0.0, tot24h = 0.0;
    int availCount = 0;
    uint32_t count = q->node_count > MP_VPS_MAX_NODES ? MP_VPS_MAX_NODES : q->node_count;
    for (uint32_t i = 0; i < count; i++) {
        const mp_vps_node_t *n = &q->nodes[i];
        if (!n->valid || !n->ok) continue;
        availCount++;
        totQuota += n->monthly_quota_gb;
        totUsed += n->used_gb;
        totRem += n->remaining_gb;
        totToday += n->today_used_gb;
        tot24h += n->last_24h_used_gb;
    }
    if (availCount > 0) {
        q->has_summary = true;
        q->total_quota_gb = totQuota;
        q->total_used_gb = totUsed;
        q->total_remaining_gb = totRem;
        q->total_pct_remaining = totQuota > 0.0 ? mp_vps_clamp_pct(100.0 - (totUsed / totQuota) * 100.0) : 0.0f;
        q->today_used_gb = totToday;
        q->last_24h_used_gb = tot24h;
    } else {
        q->has_summary = false;
    }
}

BOOL MPVpsParsePayload(NSDictionary *root,
                       const mp_vps_quota_t * _Nullable prev,
                       int64_t nowSec,
                       const char *source,
                       mp_vps_quota_t *out) {
    if (!root || !out) return NO;
    id hostFilter = root[@"host_filter"];
    if (hostFilter && hostFilter != [NSNull null]) {
        NSString *hf = MPVpsStr(hostFilter);
        if (hf.length > 0) return NO;
    }
    NSArray *nodesArr = MPVpsArr(root[@"nodes"]);
    if (!nodesArr || nodesArr.count == 0) return NO;

    mp_vps_quota_t next;
    memset(&next, 0, sizeof next);
    int64_t genTs = MPVpsNum(root[@"generated_ts"]).longLongValue;
    if (genTs <= 0 || genTs > nowSec) genTs = nowSec;
    BOOL oldPayload = nowSec - genTs > MP_VPS_CACHE_STALE_SEC;
    next.updated_at = genTs;
    next.from_cache = [MPVpsNum(root[@"from_cache"]) boolValue];
    mp_vps_set_cstr(next.source, sizeof next.source, source);

    uint32_t idx = 0;
    int okCount = 0;
    int staleCount = 0;
    char firstErr[64] = { 0 };

    for (id rawItem in nodesArr) {
        if (idx >= MP_VPS_MAX_NODES) break;
        NSDictionary *item = MPVpsDict(rawItem);
        if (!item) continue;

        NSString *nodeIdStr = MPVpsStr(item[@"id"]);
        if (!nodeIdStr.length) continue;

        mp_vps_node_t node;
        memset(&node, 0, sizeof node);
        node.valid = true;
        node.recent_5m_mbps = -1.0f;
        mp_vps_set_cstr(node.node_id, sizeof node.node_id, nodeIdStr.UTF8String);
        NSString *labelStr = MPVpsStr(item[@"label"]) ?: nodeIdStr;
        NSString *roleStr = MPVpsStr(item[@"role"]) ?: @"";
        mp_vps_set_cstr(node.label, sizeof node.label, labelStr.UTF8String);
        mp_vps_set_cstr(node.role, sizeof node.role, roleStr.UTF8String);

        BOOL nodeOK = [MPVpsNum(item[@"ok"]) boolValue];
        if (nodeOK) {
            NSDictionary *quota = MPVpsDict(item[@"quota"]);
            NSDictionary *rt = MPVpsDict(item[@"realtime"]);
            NSDictionary *bill = MPVpsDict(item[@"billing"]);
            if (!quota || !rt || !bill) {
                nodeOK = NO;
            } else {
                node.ok = true;
                /* A hub also serves the numbers it kept after a failure. They stay as old as they are. */
                node.stale = oldPayload || [MPVpsNum(item[@"stale"]) boolValue];
                node.loading = false;
                node.monthly_quota_gb = MPVpsNum(quota[@"monthly_quota_gb"]).doubleValue;
                node.used_gb = MPVpsNum(quota[@"used_gb"]).doubleValue;
                node.remaining_gb = MPVpsNum(quota[@"remaining_gb"]).doubleValue;
                node.pct_used = mp_vps_clamp_pct(MPVpsNum(quota[@"pct_used"]).doubleValue);
                node.pct_remaining = mp_vps_clamp_pct(MPVpsNum(quota[@"pct_remaining"]).doubleValue);
                node.today_used_gb = MPVpsNum(rt[@"today_used_gb"]).doubleValue;
                node.last_24h_used_gb = MPVpsNum(rt[@"last_24h_used_gb"]).doubleValue;
                NSNumber *mbps = MPVpsNum(rt[@"recent_5m_mbps"]);
                node.recent_5m_mbps = mbps ? (float)mbps.doubleValue : -1.0f;
                NSNumber *est = MPVpsNum(rt[@"est_days_until_exhausted"]);
                node.est_days_until_exhausted = (est && est.doubleValue > 0.0) ? (float)est.doubleValue : 0.0f;
                node.days_left = (float)MPVpsNum(bill[@"days_left"]).doubleValue;
                NSString *nr = MPVpsStr(bill[@"next_reset"]) ?: @"";
                mp_vps_set_cstr(node.next_reset, sizeof node.next_reset, nr.UTF8String);
                node.updated_at = genTs;
                if (node.stale && MPVpsStr(item[@"error"]).length)
                    mp_vps_short_error(item[@"error"], node.error_msg, sizeof node.error_msg);
                okCount++;
            }
        }

        if (!nodeOK) {
            char shortErr[64];
            mp_vps_short_error(MPVpsStr(item[@"error"]), shortErr, sizeof shortErr);
            if (!firstErr[0]) mp_vps_set_cstr(firstErr, sizeof firstErr, shortErr);

            const mp_vps_node_t *prevNode = mp_vps_find_prev_node(prev, node.node_id);
            if (prevNode && prevNode->ok) {
                node = *prevNode;
                node.valid = true;
                node.ok = true;
                node.stale = true;
                node.loading = false;
                mp_vps_set_cstr(node.error_msg, sizeof node.error_msg, shortErr);
                staleCount++;
            } else {
                node.ok = false;
                node.stale = false;
                node.loading = false;
                mp_vps_set_cstr(node.error_msg, sizeof node.error_msg, shortErr);
            }
        }

        next.nodes[idx++] = node;
    }

    if (idx == 0) return NO;
    next.node_count = idx;

    if (okCount == 0 && staleCount > 0 && prev && prev->updated_at > 0) {
        next.updated_at = prev->updated_at;
    }

    mp_vps_recompute_summary(&next, root);
    if (firstErr[0]) mp_vps_set_cstr(next.error_msg, sizeof next.error_msg, firstErr);
    *out = next;
    return YES;
}

/* ------------------------------------------------------------------------ */
/* Native vnstat parser + billing window math in the node's billing_tz       */
/* ------------------------------------------------------------------------ */
static int mp_days_in_month(int year, int month) {
    static const int kDays[12] = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (month < 1 || month > 12) return 30;
    if (month == 2) {
        BOOL leap = ((year % 4 == 0) && (year % 100 != 0)) || (year % 400 == 0);
        return leap ? 29 : 28;
    }
    return kDays[month - 1];
}

static int64_t mp_vps_midnight_epoch(NSCalendar *cal, int y, int m, int d) {
    NSDateComponents *c = [[NSDateComponents alloc] init];
    c.year = y;
    c.month = m;
    c.day = d;
    return (int64_t)floor([cal dateFromComponents:c].timeIntervalSince1970);
}

/* vnStat prints dates and times in its own server clock. Read one as if it were UTC: only differences count. */
static BOOL mp_vps_vnstat_clock(NSDictionary *entry, int64_t *out) {
    NSDictionary *d = MPVpsDict(entry[@"date"]), *t = MPVpsDict(entry[@"time"]);
    if (!MPVpsNum(d[@"year"]) || !MPVpsNum(d[@"month"]) || !MPVpsNum(d[@"day"]) || !MPVpsNum(t[@"hour"])) return NO;
    struct tm tm;
    memset(&tm, 0, sizeof tm);
    tm.tm_year = MPVpsNum(d[@"year"]).intValue - 1900;
    tm.tm_mon = MPVpsNum(d[@"month"]).intValue - 1;
    tm.tm_mday = MPVpsNum(d[@"day"]).intValue;
    tm.tm_hour = MPVpsNum(t[@"hour"]).intValue;
    tm.tm_min = MPVpsNum(t[@"minute"]).intValue;
    *out = (int64_t)timegm(&tm);
    return YES;
}

BOOL MPVpsParseVnstatNode(NSDictionary *nodeConfig,
                          NSDictionary *vnstatPayload,
                          int64_t nowSec,
                          int latencyMs,
                          mp_vps_node_t * _Nullable outNode,
                          NSDictionary * _Nullable * _Nullable nodeJsonOut) {
    if (!nodeConfig || !vnstatPayload) return NO;
    NSString *nodeId = MPVpsStr(nodeConfig[@"id"]);
    if (!nodeId.length) return NO;

    NSArray *ifaces = MPVpsArr(vnstatPayload[@"interfaces"]);
    NSDictionary *ifaceObj = MPVpsDict(ifaces.firstObject);
    NSDictionary *traffic = MPVpsDict(ifaceObj[@"traffic"]);
    if (!traffic) return NO;

    NSString *label = MPVpsStr(nodeConfig[@"label"]) ?: nodeId;
    NSString *role = MPVpsStr(nodeConfig[@"role"]) ?: @"";
    NSString *iface = MPVpsStr(nodeConfig[@"iface"]) ?: @"eth0";
    double quotaGB = MPVpsNum(nodeConfig[@"monthly_quota_gb"]).doubleValue;
    if (quotaGB <= 0.0) quotaGB = 2000.0;
    int64_t quotaBytes = llround(quotaGB * MP_VPS_GB);
    int resetDay = MPVpsNum(nodeConfig[@"reset_day"]).intValue;
    if (resetDay < 1) resetDay = 1;
    if (resetDay > 31) resetDay = 31; /* a short month resets on its last day */
    double baselineOffsetGB = MPVpsNum(nodeConfig[@"baseline_offset_gb"]).doubleValue;
    int64_t baselineOffsetBytes = llround(baselineOffsetGB * MP_VPS_GB);

    time_t tsNow = (time_t)(nowSec > 0 ? nowSec : mp_vps_now_sec());
    NSString *billingTZ = MPVpsStr(nodeConfig[@"billing_tz"]);
    NSTimeZone *zone = billingTZ.length ? [NSTimeZone timeZoneWithName:billingTZ] : nil;
    if (!zone) billingTZ = @"UTC";
    NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = zone ?: [NSTimeZone timeZoneForSecondsFromGMT:0];
    NSDateComponents *today = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay
                                     fromDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)tsNow]];
    int year = (int)today.year, month = (int)today.month, day = (int)today.day;

    int startY, startM, endY, endM;
    if (day >= MIN(resetDay, mp_days_in_month(year, month))) {
        startY = year; startM = month;
        if (month == 12) { endY = year + 1; endM = 1; }
        else { endY = year; endM = month + 1; }
    } else {
        if (month == 1) { startY = year - 1; startM = 12; }
        else { startY = year; startM = month - 1; }
        endY = year; endM = month;
    }

    int startD = MIN(resetDay, mp_days_in_month(startY, startM));
    int endD = MIN(resetDay, mp_days_in_month(endY, endM));
    int64_t cycleStartSec = mp_vps_midnight_epoch(cal, startY, startM, startD);
    int64_t nextResetSec = mp_vps_midnight_epoch(cal, endY, endM, endD);
    int cycleDays = (int)lround((double)(nextResetSec - cycleStartSec) / 86400.0); /* a DST day has 23 or 25 hours */
    if (cycleDays < 1) cycleDays = 1;

    int cycleStartKey = startY * 10000 + startM * 100 + startD;
    int todayKey = year * 10000 + month * 100 + day;

    /* The daily buckets follow the server's clock. Its last update names its current day, unless it is
     * further from now than any time zone: then vnstatd has stopped and the clock says nothing. */
    NSDictionary *updated = MPVpsDict(ifaceObj[@"updated"]);
    int64_t serverClock = 0;
    BOOL hasServerClock = mp_vps_vnstat_clock(updated, &serverClock) &&
        serverClock - (int64_t)tsNow > -13 * 3600 && serverClock - (int64_t)tsNow < 15 * 3600;
    if (hasServerClock) {
        NSDictionary *ud = updated[@"date"];
        todayKey = MPVpsNum(ud[@"year"]).intValue * 10000 + MPVpsNum(ud[@"month"]).intValue * 100 +
                   MPVpsNum(ud[@"day"]).intValue;
    }

    int64_t cycleRx = 0, cycleTx = 0, todayRx = 0, todayTx = 0;
    for (id rawDay in (MPVpsArr(traffic[@"day"]) ?: @[])) {
        NSDictionary *d = MPVpsDict(rawDay);
        NSDictionary *dt = MPVpsDict(d[@"date"]);
        if (!dt) continue;
        int dy = MPVpsNum(dt[@"year"]).intValue;
        int dm = MPVpsNum(dt[@"month"]).intValue;
        int dd = MPVpsNum(dt[@"day"]).intValue;
        int dkey = dy * 10000 + dm * 100 + dd;
        int64_t rx = MPVpsNum(d[@"rx"]).longLongValue;
        int64_t tx = MPVpsNum(d[@"tx"]).longLongValue;
        if (dkey >= cycleStartKey) {
            cycleRx += rx;
            cycleTx += tx;
        }
        if (dkey == todayKey) {
            todayRx += rx;
            todayTx += tx;
        }
    }

    int64_t cutoff24h = (int64_t)tsNow - 86400;
    int64_t last24hBytes = 0;
    for (id rawHour in (MPVpsArr(traffic[@"hour"]) ?: @[])) {
        NSDictionary *h = MPVpsDict(rawHour);
        if (!h) continue;
        int64_t hts = MPVpsNum(h[@"timestamp"]).longLongValue;
        int64_t bucket = 0;
        /* vnStat before 2.10 has no timestamp, only the server's local date and time. */
        if (hts <= 0 && mp_vps_vnstat_clock(h, &bucket))
            hts = hasServerClock ? (int64_t)tsNow - (serverClock - bucket) : bucket;
        if (hts >= cutoff24h) {
            last24hBytes += MPVpsNum(h[@"rx"]).longLongValue + MPVpsNum(h[@"tx"]).longLongValue;
        }
    }

    double recent5mMbps = -1.0, recent5mMB = -1.0;
    NSArray *fives = MPVpsArr(traffic[@"fiveminute"]);
    NSDictionary *last5 = MPVpsDict(fives.lastObject);
    if (last5) {
        int64_t b5 = MPVpsNum(last5[@"rx"]).longLongValue + MPVpsNum(last5[@"tx"]).longLongValue;
        recent5mMB = mp_vps_round((double)b5 / 1e6, 100.0);
        recent5mMbps = mp_vps_round(((double)b5 * 8.0) / (300.0 * 1e6), 100.0);
    }

    int64_t vnstatCycleBytes = cycleRx + cycleTx;
    int64_t usedBytes = vnstatCycleBytes + baselineOffsetBytes;
    if (usedBytes < 0) usedBytes = 0;
    int64_t remBytes = quotaBytes > usedBytes ? (quotaBytes - usedBytes) : 0;
    int64_t overBytes = usedBytes > quotaBytes ? (usedBytes - quotaBytes) : 0;

    double pctUsed = quotaBytes > 0 ? mp_vps_round(((double)usedBytes / (double)quotaBytes) * 100.0, 100.0) : 0.0;
    double pctRem = mp_vps_round(fmax(0.0, 100.0 - pctUsed), 100.0);
    double elapsedDays = fmax((double)((int64_t)tsNow - cycleStartSec) / 86400.0, 1.0 / 24.0);
    double daysLeft = mp_vps_round(fmax((double)(nextResetSec - (int64_t)tsNow) / 86400.0, 0.0), 100.0);
    double cycleAvgDailyGB = mp_vps_round(((double)usedBytes / MP_VPS_GB) / elapsedDays, 100.0);
    double last24hGB = mp_vps_round((double)last24hBytes / MP_VPS_GB, 1000.0);
    double burnRate = last24hGB >= 1.0 ? last24hGB : cycleAvgDailyGB;
    double estDays = burnRate > 0.01 ? mp_vps_round(((double)remBytes / MP_VPS_GB) / burnRate, 10.0) : -1.0;

    char cycleStartStr[16], nextResetStr[16];
    snprintf(cycleStartStr, sizeof cycleStartStr, "%04d-%02d-%02d", startY, startM, startD);
    snprintf(nextResetStr, sizeof nextResetStr, "%04d-%02d-%02d", endY, endM, endD);

    if (outNode) {
        mp_vps_node_t n;
        memset(&n, 0, sizeof n);
        n.valid = true;
        n.ok = true;
        n.stale = false;
        n.loading = false;
        mp_vps_set_cstr(n.node_id, sizeof n.node_id, nodeId.UTF8String);
        mp_vps_set_cstr(n.label, sizeof n.label, label.UTF8String);
        mp_vps_set_cstr(n.role, sizeof n.role, role.UTF8String);
        n.monthly_quota_gb = mp_vps_round(quotaGB, 100.0);
        n.used_gb = mp_vps_round((double)usedBytes / MP_VPS_GB, 1000.0);
        n.remaining_gb = mp_vps_round((double)remBytes / MP_VPS_GB, 1000.0);
        n.pct_used = mp_vps_clamp_pct(pctUsed);
        n.pct_remaining = mp_vps_clamp_pct(pctRem);
        n.today_used_gb = mp_vps_round((double)(todayRx + todayTx) / MP_VPS_GB, 1000.0);
        n.last_24h_used_gb = last24hGB;
        n.recent_5m_mbps = (float)recent5mMbps;
        n.days_left = (float)daysLeft;
        n.est_days_until_exhausted = estDays > 0.0 ? (float)estDays : 0.0f;
        mp_vps_set_cstr(n.next_reset, sizeof n.next_reset, nextResetStr);
        n.updated_at = (int64_t)tsNow;
        *outNode = n;
    }

    if (nodeJsonOut) {
        *nodeJsonOut = @{
            @"id": nodeId,
            @"label": label,
            @"role": role,
            @"iface": iface,
            @"ok": @YES,
            @"error": [NSNull null],
            @"latency_ms": @(latencyMs),
            @"billing": @{
                @"cycle_start": [NSString stringWithUTF8String:cycleStartStr],
                @"next_reset": [NSString stringWithUTF8String:nextResetStr],
                @"reset_day": @(resetDay),
                @"billing_tz": billingTZ,
                @"cycle_days": @(cycleDays),
                @"days_left": @(daysLeft),
                @"baseline_offset_gb": @(mp_vps_round(baselineOffsetGB, 1000.0)),
            },
            @"quota": @{
                @"monthly_quota_bytes": @(quotaBytes),
                @"monthly_quota_gb": @(mp_vps_round(quotaGB, 100.0)),
                @"monthly_quota_tb": @(mp_vps_round((double)quotaBytes / MP_VPS_TB, 1000.0)),
                @"used_bytes": @(usedBytes),
                @"used_gb": @(mp_vps_round((double)usedBytes / MP_VPS_GB, 1000.0)),
                @"used_gib": @(mp_vps_round((double)usedBytes / MP_VPS_GIB, 1000.0)),
                @"rx_gb": @(mp_vps_round((double)cycleRx / MP_VPS_GB, 1000.0)),
                @"tx_gb": @(mp_vps_round((double)cycleTx / MP_VPS_GB, 1000.0)),
                @"remaining_bytes": @(remBytes),
                @"remaining_gb": @(mp_vps_round((double)remBytes / MP_VPS_GB, 1000.0)),
                @"remaining_gib": @(mp_vps_round((double)remBytes / MP_VPS_GIB, 1000.0)),
                @"remaining_tb": @(mp_vps_round((double)remBytes / MP_VPS_TB, 10000.0)),
                @"overage_gb": @(mp_vps_round((double)overBytes / MP_VPS_GB, 1000.0)),
                @"pct_used": @(pctUsed),
                @"pct_remaining": @(pctRem),
            },
            @"realtime": @{
                @"today_used_gb": @(mp_vps_round((double)(todayRx + todayTx) / MP_VPS_GB, 1000.0)),
                @"last_24h_used_gb": @(last24hGB),
                @"recent_5m_mb": recent5mMB >= 0.0 ? @(recent5mMB) : [NSNull null],
                @"recent_5m_mbps": recent5mMbps >= 0.0 ? @(recent5mMbps) : [NSNull null],
                @"cycle_avg_daily_gb": @(cycleAvgDailyGB),
                @"est_days_until_exhausted": estDays > 0.0 ? @(estDays) : [NSNull null],
            },
        };
    }
    return YES;
}

BOOL MPVpsLoadCacheFile(NSString *path, int64_t nowSec, mp_vps_quota_t *out) {
    if (!path.length || !out) return NO;
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return NO;
    if (st.st_size <= 0 || (size_t)st.st_size > MP_VPS_MAX_JSON_BYTES) return NO;

    NSData *d = [NSData dataWithContentsOfFile:path options:0 error:NULL];
    if (!d.length) return NO;
    NSDictionary *root = MPVpsDict([NSJSONSerialization JSONObjectWithData:d options:0 error:NULL]);
    if (!root) return NO;

    mp_vps_quota_t parsed;
    if (!MPVpsParsePayload(root, NULL, nowSec, "cache", &parsed)) return NO;
    parsed.from_cache = true;

    *out = parsed;
    return YES;
}

BOOL MPVpsWriteCacheFile(NSString *path, NSDictionary *payload) {
    if (!path.length || !payload) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
    if (!data.length) return NO;

    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:@{ NSFilePosixPermissions: @0700 }
                                                    error:NULL];

    char tmp[PATH_MAX];
    if (snprintf(tmp, sizeof tmp, "%s/.vps_quota_cache.XXXXXX", dir.fileSystemRepresentation) >= (int)sizeof tmp) return NO;
    int fd = mkostemp(tmp, O_CLOEXEC);
    if (fd < 0) return NO;
    BOOL ok = fchmod(fd, 0600) == 0;
    const uint8_t *p = data.bytes;
    size_t left = data.length;
    while (ok && left > 0) {
        ssize_t w = write(fd, p, left);
        if (w < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        p += w;
        left -= (size_t)w;
    }
    if (close(fd) != 0) ok = NO;
    if (ok && rename(tmp, path.fileSystemRepresentation) == 0) return YES;
    unlink(tmp);
    return NO;
}

/* ------------------------------------------------------------------------ */
/* Live transport: Keep-Alive + ETag HTTP -> SSH ControlMaster -> CLI        */
/* ------------------------------------------------------------------------ */

static BOOL mp_vps_is_loopback_host(NSString *host) {
    if (!host.length) return NO;
    NSString *h = host.lowercaseString;
    if ([h hasPrefix:@"["] && [h hasSuffix:@"]"] && h.length > 2) {
        h = [h substringWithRange:NSMakeRange(1, h.length - 2)];
    }
    if ([h isEqualToString:@"127.0.0.1"] || [h isEqualToString:@"localhost"] || [h isEqualToString:@"::1"]) {
        return YES;
    }
    struct in_addr addr;
    if (inet_pton(AF_INET, h.UTF8String, &addr) == 1) {
        return (ntohl(addr.s_addr) & 0xFF000000u) == 0x7F000000u;
    }
    return NO;
}

BOOL MPVpsIsValidSSHHost(NSString *host) {
    if (![host isKindOfClass:[NSString class]] || host.length == 0 || host.length > 255) return NO;
    if ([host characterAtIndex:0] == '-') return NO;
    for (NSUInteger i = 0; i < host.length; i++) {
        unichar c = [host characterAtIndex:i];
        BOOL ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
                  c == '.' || c == '_' || c == ':' || c == '@' || c == '-';
        if (!ok) return NO;
    }
    return YES;
}

BOOL MPVpsIsValidIface(NSString *iface) {
    if (![iface isKindOfClass:[NSString class]] || iface.length == 0 || iface.length > 64) return NO;
    for (NSUInteger i = 0; i < iface.length; i++) {
        unichar c = [iface characterAtIndex:i];
        BOOL ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
                  c == '_' || c == '.' || c == ':' || c == '-';
        if (!ok) return NO;
    }
    return YES;
}

static struct timespec mp_vps_deadline_ms(int timeoutMs) {
    struct timespec dl;
    clock_gettime(CLOCK_MONOTONIC, &dl);
    dl.tv_sec += timeoutMs / 1000;
    dl.tv_nsec += (long)(timeoutMs % 1000) * 1000000L;
    if (dl.tv_nsec >= 1000000000L) {
        dl.tv_sec += 1;
        dl.tv_nsec -= 1000000000L;
    }
    return dl;
}

static int64_t mp_vps_ms_left(struct timespec deadline) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)(deadline.tv_sec - now.tv_sec) * 1000 + (deadline.tv_nsec - now.tv_nsec) / 1000000;
}

/* getaddrinfo has no timeout: with a dead resolver it blocks for 30-75 s, and this queue with it.
 * Literals never ask a resolver. A name is looked up on another thread, at most one at a time. */
static struct addrinfo *mp_vps_resolve(NSString *host, int port) {
    if ([host hasPrefix:@"["] && [host hasSuffix:@"]"] && host.length > 2)
        host = [host substringWithRange:NSMakeRange(1, host.length - 2)];
    if ([host.lowercaseString isEqualToString:@"localhost"]) host = @"127.0.0.1";
    NSString *portStr = [NSString stringWithFormat:@"%d", port];

    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host.UTF8String, portStr.UTF8String, &hints, &res) == 0) return res;

    static _Atomic bool lookupRunning;
    if (atomic_exchange(&lookupRunning, true)) return NULL;
    hints.ai_flags = AI_NUMERICSERV;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block struct addrinfo *found = NULL;
    __block _Atomic int owner = 0; /* whoever moves it off 0 first decides who frees the result */
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        struct addrinfo *r = NULL;
        if (getaddrinfo(host.UTF8String, portStr.UTF8String, &hints, &r) != 0) r = NULL;
        found = r;
        int expected = 0;
        if (!atomic_compare_exchange_strong(&owner, &expected, 1) && r) freeaddrinfo(r);
        atomic_store(&lookupRunning, false);
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, MP_VPS_DNS_TIMEOUT_MS * NSEC_PER_MSEC)) != 0) {
        int expected = 0;
        if (atomic_compare_exchange_strong(&owner, &expected, 2)) return NULL;
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER); /* it finished just now: the signal is next */
    }
    return found;
}

static BOOL mp_vps_tcp_probe(NSString *host, int port) {
    if (!host.length || port <= 0 || port > 65535) return NO;
    struct addrinfo *res = mp_vps_resolve(host, port);
    if (!res) return NO;

    const int timeoutMs = mp_vps_is_loopback_host(host) ? 80 : 1500;
    BOOL alive = NO;
    for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc == 0) {
            alive = YES;
        } else if (errno == EINPROGRESS) {
            struct timespec deadline = mp_vps_deadline_ms(timeoutMs);
            for (;;) {
                int64_t left = mp_vps_ms_left(deadline);
                if (left <= 0) break;
                struct pollfd pfd = { fd, POLLOUT, 0 };
                int pr = poll(&pfd, 1, (int)left);
                if (pr < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                if (pr > 0 && (pfd.revents & POLLOUT)) {
                    int soErr = 0;
                    socklen_t slen = sizeof soErr;
                    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &slen) == 0 && soErr == 0) {
                        alive = YES;
                    }
                }
                break;
            }
        }
        close(fd);
        if (alive) break;
    }
    freeaddrinfo(res);
    return alive;
}

/* The host was checked before the request. A redirect would leave it, and take the token along. */
@interface MPVpsNoRedirect : NSObject <NSURLSessionTaskDelegate>
@end
@implementation MPVpsNoRedirect
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)task; (void)response; (void)request;
    completionHandler(nil);
}
@end

static NSURLSession *mp_vps_shared_http_session(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = MP_VPS_HTTP_TIMEOUT_SEC;
        cfg.timeoutIntervalForResource = MP_VPS_HTTP_TIMEOUT_SEC + 3.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.URLCache = nil;
        cfg.HTTPCookieStorage = nil;
        cfg.HTTPShouldSetCookies = NO;
        cfg.URLCredentialStorage = nil;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        /* Explicitly disable HTTP/HTTPS/SOCKS/PAC proxies for loopback & Tailscale hubs. */
        cfg.connectionProxyDictionary = @{
            @"HTTPEnable": @0,
            @"HTTPSEnable": @0,
            @"SOCKSEnable": @0,
            @"ProxyAutoConfigEnable": @0,
        };
        session = [NSURLSession sessionWithConfiguration:cfg delegate:[[MPVpsNoRedirect alloc] init] delegateQueue:nil];
    });
    return session;
}

NSString *MPVpsLoadTokenFile(NSString *path) {
    if (!path.isAbsolutePath) return nil;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return nil;
    struct stat st;
    char buf[1025];
    ssize_t n = -1;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid() && !(st.st_mode & 077))
        n = read(fd, buf, sizeof buf);
    close(fd);
    if (n <= 0 || n == (ssize_t)sizeof buf) return nil;
    NSString *token = [[[NSString alloc] initWithBytes:buf length:(NSUInteger)n encoding:NSUTF8StringEncoding]
                       stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    for (NSUInteger i = 0; i < token.length; i++) {
        unichar c = [token characterAtIndex:i];
        if (c <= ' ' || c > '~') return nil; /* one printable ASCII word, or it could forge a header */
    }
    return token.length ? token : nil;
}

void MPVpsApplyNotModified(const mp_vps_quota_t *validated, const mp_vps_quota_t *current,
                           int64_t nowSec, mp_vps_quota_t *out) {
    /* "Not modified" vouches for the body it was sent with, not for newer numbers from SSH or the script,
     * and it says nothing about their age. */
    mp_vps_quota_t next = current && current->updated_at > validated->updated_at ? *current : *validated;
    uint32_t count = next.node_count > MP_VPS_MAX_NODES ? MP_VPS_MAX_NODES : next.node_count;
    for (uint32_t i = 0; i < count; i++) {
        mp_vps_node_t *n = &next.nodes[i];
        if (n->ok && nowSec - n->updated_at > MP_VPS_CACHE_STALE_SEC) n->stale = true;
    }
    *out = next;
}

@implementation MPVpsHTTPSource {
    NSString *_etagURL;
    NSString *_etag;
    mp_vps_quota_t _validated; /* parsed from the body _etag belongs to */
    BOOL _hasValidated;
    NSString *_deadURL;
    int64_t _deadUntil;
}

- (void)rememberSnapshot:(const mp_vps_quota_t *)quota {
    if (!_etag) return;
    _validated = *quota;
    _hasValidated = YES;
}

- (NSDictionary *)fetchURL:(NSString *)urlString
                  explicit:(BOOL)explicitURL
                     force:(BOOL)force
                     token:(NSString *)token
                  snapshot:(mp_vps_quota_t *)notModified
               notModified:(BOOL *)notModifiedOut {
    *notModifiedOut = NO;
    _attempted = explicitURL;
    _error = @"";
    NSDictionary *(^fail)(NSString *) = ^NSDictionary *(NSString *why) {
        self->_error = why;
        return nil;
    };

    NSURLComponents *comp = [NSURLComponents componentsWithString:urlString];
    if (![comp.scheme.lowercaseString isEqualToString:@"http"]) return fail(explicitURL ? @"地址无效" : @"");
    NSString *host = comp.host;
    if (!MPVpsIsAllowedHost(host)) return fail(explicitURL ? @"地址受限" : @"");
    int port = comp.port ? comp.port.intValue : 80;

    int64_t now = mp_vps_now_sec();
    if (!force && [_deadURL isEqualToString:urlString] && _deadUntil > now) return fail(explicitURL ? @"连接失败" : @"");
    if (!mp_vps_tcp_probe(host, port)) {
        _deadURL = [urlString copy];
        _deadUntil = now + MP_VPS_NEG_PROBE_TTL_SEC;
        return fail(explicitURL ? @"连接失败" : @"");
    }
    _deadURL = nil;
    _attempted = YES;

    if (force) {
        NSMutableArray<NSURLQueryItem *> *qItems = comp.queryItems ? [comp.queryItems mutableCopy] : [NSMutableArray array];
        BOOL hasFresh = NO;
        for (NSURLQueryItem *qi in qItems) {
            if ([qi.name isEqualToString:@"fresh"]) { hasFresh = YES; break; }
        }
        if (!hasFresh) [qItems addObject:[NSURLQueryItem queryItemWithName:@"fresh" value:@"1"]];
        comp.queryItems = qItems;
    }
    NSURL *url = comp.URL;
    if (!url) return fail(@"地址无效");

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"GET";
    req.timeoutInterval = MP_VPS_HTTP_TIMEOUT_SEC;
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    if (token.length) [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    /* An ETag only means something to the URL that issued it, and only while we still hold its body. */
    BOOL conditional = !force && _etag && _hasValidated && [_etagURL isEqualToString:urlString];
    if (conditional) [req setValue:_etag forHTTPHeaderField:@"If-None-Match"];

    NSURLSession *session = mp_vps_shared_http_session();
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *outData = nil;
    __block NSInteger statusCode = 0;
    __block NSString *respETag = nil;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (!err && [resp isKindOfClass:[NSHTTPURLResponse class]]) {
            NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
            statusCode = hr.statusCode;
            respETag = [hr valueForHTTPHeaderField:@"ETag"];
            if ((statusCode == 200 || statusCode == 503) && data.length > 0 && data.length <= MP_VPS_MAX_JSON_BYTES) {
                outData = data;
            }
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];

    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((MP_VPS_HTTP_TIMEOUT_SEC + 4.0) * NSEC_PER_SEC))) != 0) {
        [task cancel];
        return fail(@"查询超时");
    }
    if (statusCode == 304 && conditional) {
        *notModifiedOut = YES;
        *notModified = _validated;
        return nil;
    }
    if (statusCode == 401 || statusCode == 403) return fail(@"鉴权失败");
    NSDictionary *dict = outData ? MPVpsDict([NSJSONSerialization JSONObjectWithData:outData options:0 error:NULL]) : nil;
    if (MPVpsArr(dict[@"nodes"]).count == 0) return fail(@"查询失败");
    _hasValidated = NO; /* until rememberSnapshot: */
    _etag = statusCode == 200 && respETag.length ? [respETag copy] : nil;
    _etagURL = _etag ? [urlString copy] : nil;
    return dict;
}

@end

static NSArray<NSString *> *mp_vps_build_env(char ***envpOut) {
    NSString *home = NSHomeDirectory();
    NSMutableArray<NSString *> *envStrs = [NSMutableArray array];
    NSString *path = [NSString stringWithFormat:
                      @"PATH=%@/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                      home];
    [envStrs addObject:path];
    for (char **e = environ; e && *e; e++) {
        NSString *s = [NSString stringWithUTF8String:*e];
        if (!s) continue;
        if ([s hasPrefix:@"PATH="]) continue;
        [envStrs addObject:s];
    }
    size_t envc = envStrs.count;
    char **envp = calloc(envc + 1, sizeof(char *));
    if (!envp) { *envpOut = NULL; return nil; }
    for (size_t i = 0; i < envc; i++) envp[i] = (char *)envStrs[i].UTF8String;
    *envpOut = envp;
    return envStrs;
}

static NSData *mp_vps_run_spawn(char *const argv[], int timeoutMs, int *exitCodeOut, BOOL *timedOutOut) {
    if (exitCodeOut) *exitCodeOut = -1;
    if (timedOutOut) *timedOutOut = NO;
    int outPipe[2] = { -1, -1 };
    if (pipe(outPipe) != 0) return nil;
    fcntl(outPipe[0], F_SETFD, FD_CLOEXEC);

    char **envp = NULL;
    NSArray<NSString *> *envOwner __attribute__((objc_precise_lifetime)) = mp_vps_build_env(&envp);
    if (!envp) { close(outPipe[0]); close(outPipe[1]); return nil; }

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
#if defined(__MAC_OS_X_VERSION_MIN_REQUIRED) && __MAC_OS_X_VERSION_MIN_REQUIRED >= 260000
    posix_spawn_file_actions_addchdir(&fa, "/tmp");
#else
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    posix_spawn_file_actions_addchdir_np(&fa, "/tmp");
#pragma clang diagnostic pop
#endif
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    sigset_t defSigs, noMask;
    sigemptyset(&defSigs);
    sigaddset(&defSigs, SIGPIPE);
    sigaddset(&defSigs, SIGTERM);
    sigemptyset(&noMask);
    posix_spawnattr_setsigdefault(&attr, &defSigs);
    posix_spawnattr_setsigmask(&attr, &noMask);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT |
                                    POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &fa, &attr, argv, envp);
    (void)envOwner;
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    free(envp);
    close(outPipe[1]);
    if (rc != 0) { close(outPipe[0]); return nil; }

    struct timespec deadline = mp_vps_deadline_ms(timeoutMs);

    NSMutableData *buf = [NSMutableData dataWithCapacity:8192];
    BOOL complete = NO;
    BOOL timedOut = NO;
    for (;;) {
        int64_t left = mp_vps_ms_left(deadline);
        if (left <= 0) { timedOut = YES; break; }
        struct pollfd pfd = { outPipe[0], POLLIN, 0 };
        int pr = poll(&pfd, 1, (int)left);
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) { timedOut = YES; break; }
        uint8_t chunk[8192];
        ssize_t n = read(outPipe[0], chunk, sizeof chunk);
        if (n < 0) { if (errno == EINTR || errno == EAGAIN) continue; break; }
        if (n == 0) { complete = YES; break; }
        if (buf.length + (NSUInteger)n > 256 * 1024) break;
        [buf appendBytes:chunk length:(NSUInteger)n];
    }
    close(outPipe[0]);
    if (timedOutOut) *timedOutOut = timedOut;
    /* Peek at any immediate exit code for SSH diagnostics. WNOWAIT leaves
     * exclusive ownership of the PID with the asynchronous reaper. */
    siginfo_t info = { 0 };
    if (complete && exitCodeOut &&
        waitid(P_PID, pid, &info, WEXITED | WNOHANG | WNOWAIT) == 0 &&
        info.si_pid == pid && info.si_code == CLD_EXITED) *exitCodeOut = info.si_status;
    mp_reap_child_async(pid, complete ? 1000 : 0, nil);
    return (complete && buf.length > 0) ? buf : nil;
}

/* Direct SSH only goes where the user said so. No file, or one that others can write, means no hosts. */
NSArray<NSDictionary *> *MPVpsLoadNodeConfigsFromPath(NSString *cfgPath) {
    NSDictionary *config = cfgPath.length ? MPPolicyDocument(cfgPath, NULL) : nil;
    NSMutableArray<NSDictionary *> *nodes = [NSMutableArray array];
    for (id raw in (MPVpsArr(config[@"nodes"]) ?: @[])) {
        NSDictionary *item = MPVpsDict(raw);
        if (!MPVpsStr(item[@"id"]).length) continue;
        /* vps_quota.py reads the same file. An entry with neither field only adjusts that script's own table. */
        if (MPVpsStr(item[@"ssh_host"]).length || MPVpsStr(item[@"iface"]).length) [nodes addObject:item];
    }
    if (nodes.count) return nodes;
    for (NSString *key in [config.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *item = MPVpsDict(config[key]); /* {"<id>": {"ssh_host": …}} */
        if (!MPVpsStr(item[@"ssh_host"]).length) continue;
        NSMutableDictionary *node = [item mutableCopy];
        node[@"id"] = key;
        [nodes addObject:node];
    }
    return nodes;
}

static NSArray<NSDictionary *> *mp_vps_load_node_configs(void) {
    return MPVpsLoadNodeConfigsFromPath(mp_vps_config_file_path());
}

static BOOL mp_vps_prepare_ssh_dir(NSString *home) {
    int fd = open(home.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return NO;
    for (NSString *part in @[@".cache", @"macpulse", @"ssh"]) {
        const char *name = part.fileSystemRepresentation;
        if (mkdirat(fd, name, 0700) != 0 && errno != EEXIST) { close(fd); return NO; }
        int next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(fd);
        if (next < 0) return NO;
        fd = next;
        struct stat st;
        if (fstat(fd, &st) != 0 || st.st_uid != getuid() ||
            ([part isEqualToString:@"ssh"] ? fchmod(fd, 0700) != 0 : (st.st_mode & 0022) != 0)) {
            close(fd);
            return NO;
        }
    }
    close(fd);
    return YES;
}

static NSString *mp_vps_control_path_pattern(NSString *home) {
    if (!home.isAbsolutePath || [home containsString:@"%"]) return nil;
    NSString *path = [home stringByAppendingPathComponent:@".cache/macpulse/ssh/cm-%C"];
    /* %C expands to 40 hex bytes. OpenSSH creates a temporary socket with
     * a dot and 12 random characters before linking it at the final path. */
    size_t expanded = strlen(path.fileSystemRepresentation) - 2 + 40;
    if (expanded + 13 >= sizeof(((struct sockaddr_un *)0)->sun_path)) return nil;
    return path;
}

#if MP_MONITOR_PATH_TEST
BOOL MPTestPrepareSSHDir(NSString *home) { return mp_vps_prepare_ssh_dir(home); }
NSString *MPTestControlPath(NSString *home) { return mp_vps_control_path_pattern(home); }
#endif

/* Direct parallel SSH ControlMaster multiplexing (~0.5s warm vs ~2.7s cold). */
static NSDictionary *mp_vps_fetch_ssh_mux(BOOL *attemptedOut, char *errOut, size_t errCap) {
    if (attemptedOut) *attemptedOut = NO;
    if (errOut && errCap) errOut[0] = '\0';
    NSArray<NSDictionary *> *nodes = mp_vps_load_node_configs();
    if (!nodes.count) return nil;
    NSString *home = NSHomeDirectory();
    NSString *ctrlPath __attribute__((objc_precise_lifetime)) = mp_vps_control_path_pattern(home);
    if (!ctrlPath.length || access("/usr/bin/ssh", X_OK) != 0 || !mp_vps_prepare_ssh_dir(home)) return nil;

    NSUInteger count = MIN(nodes.count, (NSUInteger)MP_VPS_MAX_NODES);
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) [results addObject:[NSNull null]];

    dispatch_group_t grp = dispatch_group_create();
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    int64_t nowSec = mp_vps_now_sec();
    __block BOOL anyAttempted = NO;

    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *nodeCfg = nodes[i];
        dispatch_group_async(grp, q, ^{
            @autoreleasepool {
                struct timespec t0, t1;
                clock_gettime(CLOCK_MONOTONIC, &t0);
                NSString *sshHost __attribute__((objc_precise_lifetime)) =
                    MPVpsStr(nodeCfg[@"ssh_host"]) ?: MPVpsStr(nodeCfg[@"id"]);
                NSString *iface = MPVpsStr(nodeCfg[@"iface"]) ?: @"eth0";
                if (!MPVpsIsValidSSHHost(sshHost) || !MPVpsIsValidIface(iface)) {
                    NSDictionary *badJson = @{
                        @"id": nodeCfg[@"id"],
                        @"label": nodeCfg[@"label"] ?: nodeCfg[@"id"],
                        @"role": nodeCfg[@"role"] ?: @"",
                        @"ok": @NO,
                        @"error": @"invalid node config",
                        @"latency_ms": @0,
                    };
                    @synchronized (results) { results[i] = badJson; }
                    return;
                }
                @synchronized (results) { anyAttempted = YES; }
                NSString *remoteCmd __attribute__((objc_precise_lifetime)) =
                    [NSString stringWithFormat:@"vnstat -i %@ --json", iface];

                char *argv[] = {
                    "/usr/bin/ssh",
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=6",
                    "-o", "ServerAliveInterval=4",
                    "-o", "ServerAliveCountMax=1",
                    "-o", "ControlMaster=auto",
                    "-o", "ControlPersist=300",
                    "-S", (char *)ctrlPath.fileSystemRepresentation,
                    "--",
                    (char *)sshHost.UTF8String,
                    (char *)remoteCmd.UTF8String,
                    NULL
                };
                int exitCode = -1;
                BOOL timedOut = NO;
                NSData *out = mp_vps_run_spawn(argv, MP_VPS_SSH_TIMEOUT_MS, &exitCode, &timedOut);
                clock_gettime(CLOCK_MONOTONIC, &t1);
                int latencyMs = (int)((t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000);

                NSDictionary *vnstat = out.length ? MPVpsDict([NSJSONSerialization JSONObjectWithData:out options:0 error:NULL]) : nil;
                NSDictionary *nodeJson = nil;
                if (!vnstat || !MPVpsParseVnstatNode(nodeCfg, vnstat, nowSec, latencyMs, NULL, &nodeJson) || !nodeJson) {
                    NSString *errText = timedOut ? @"ssh timeout"
                                      : (exitCode == 0 ? @"vnstat json parse error" : @"ssh mux error");
                    nodeJson = @{
                        @"id": nodeCfg[@"id"],
                        @"label": nodeCfg[@"label"] ?: nodeCfg[@"id"],
                        @"role": nodeCfg[@"role"] ?: @"",
                        @"ok": @NO,
                        @"error": errText,
                        @"latency_ms": @(latencyMs),
                    };
                }
                @synchronized (results) { results[i] = nodeJson; }
            }
        });
    }
    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    if (attemptedOut) *attemptedOut = anyAttempted;

    int okCount = 0;
    double totQuota = 0, totUsed = 0, totRem = 0, totToday = 0, tot24h = 0;
    NSString *firstErrRaw = nil;
    NSMutableDictionary *byId = [NSMutableDictionary dictionaryWithCapacity:count];
    for (id item in results) {
        NSDictionary *d = MPVpsDict(item);
        if (!d) continue;
        byId[d[@"id"]] = d;
        if ([MPVpsNum(d[@"ok"]) boolValue]) {
            okCount++;
            NSDictionary *qd = d[@"quota"];
            NSDictionary *rt = d[@"realtime"];
            totQuota += MPVpsNum(qd[@"monthly_quota_gb"]).doubleValue;
            totUsed += MPVpsNum(qd[@"used_gb"]).doubleValue;
            totRem += MPVpsNum(qd[@"remaining_gb"]).doubleValue;
            totToday += MPVpsNum(rt[@"today_used_gb"]).doubleValue;
            tot24h += MPVpsNum(rt[@"last_24h_used_gb"]).doubleValue;
        } else if (!firstErrRaw) {
            firstErrRaw = MPVpsStr(d[@"error"]);
        }
    }
    if (okCount == 0) {
        if (errOut && errCap) mp_vps_short_error(firstErrRaw, errOut, errCap);
        return nil; /* Fall back to the configured CLI */
    }

    double totPctUsed = totQuota > 0 ? mp_vps_round((totUsed / totQuota) * 100.0, 100.0) : 0.0;
    char utcBuf[32];
    time_t ts = (time_t)nowSec;
    struct tm tmUtc;
    gmtime_r(&ts, &tmUtc);
    strftime(utcBuf, sizeof utcBuf, "%Y-%m-%dT%H:%M:%SZ", &tmUtc);

    return @{
        @"schema_version": @"v1.0",
        @"ok": @(okCount == (int)count),
        @"partial_ok": @(okCount > 0),
        @"generated_utc": [NSString stringWithUTF8String:utcBuf],
        @"generated_ts": @(nowSec),
        @"host_filter": [NSNull null],
        @"from_cache": @NO,
        @"summary": @{
            @"nodes_total": @(count),
            @"nodes_ok": @(okCount),
            @"total_quota_gb": @(mp_vps_round(totQuota, 100.0)),
            @"total_used_gb": @(mp_vps_round(totUsed, 1000.0)),
            @"total_remaining_gb": @(mp_vps_round(totRem, 1000.0)),
            @"total_remaining_tb": @(mp_vps_round(totRem / 1000.0, 10000.0)),
            @"total_pct_used": @(totPctUsed),
            @"total_pct_remaining": @(mp_vps_round(fmax(0.0, 100.0 - totPctUsed), 100.0)),
            @"today_used_gb": @(mp_vps_round(totToday, 1000.0)),
            @"last_24h_used_gb": @(mp_vps_round(tot24h, 1000.0)),
        },
        @"nodes": results,
        @"by_id": byId,
    };
}

static BOOL mp_vps_has_any_ok(const mp_vps_quota_t *q) {
    if (!q) return NO;
    uint32_t count = q->node_count > MP_VPS_MAX_NODES ? MP_VPS_MAX_NODES : q->node_count;
    for (uint32_t i = 0; i < count; i++) {
        if (q->nodes[i].valid && q->nodes[i].ok) return YES;
    }
    return NO;
}

/* Absolute or ~/ paths only. A relative path would depend on launchd's working directory. */
static NSString *mp_vps_clean_script_path(id value) {
    NSString *path = [MPVpsStr(value) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([path hasPrefix:@"~/"]) path = path.stringByExpandingTildeInPath;
    if (!path.isAbsolutePath || [path rangeOfString:@"\0"].location != NSNotFound) return nil;
    return path;
}

NSString *MPVpsResolveScriptPath(NSDictionary<NSString *, NSString *> *environment,
                                 NSUserDefaults *defaults,
                                 NSString *policyPath) {
    NSString *path = mp_vps_clean_script_path(environment[@"MACPULSE_VPS_SCRIPT"])
        ?: mp_vps_clean_script_path([defaults objectForKey:@"vpsScriptPath"])
        ?: mp_vps_clean_script_path([defaults objectForKey:@"vpsQuotaScriptPath"]);
    if (path) return path;
    /* This names a program to run, so a file that others can write is ignored. */
    return mp_vps_clean_script_path(MPPolicyDocument(policyPath, NULL)[@"vps_script"]);
}

void MPVpsApplyFailureWithError(const mp_vps_quota_t *prev,
                                BOOL scriptMissing,
                                const char * _Nullable transportError,
                                mp_vps_quota_t *out) {
    const char *err = (transportError && transportError[0]) ? transportError
                    : (scriptMissing ? "" : "查询失败");
    mp_vps_quota_t next = *prev;
    next.from_cache = mp_vps_has_any_ok(prev);
    mp_vps_set_cstr(next.error_msg, sizeof next.error_msg, err);
    uint32_t count = next.node_count > MP_VPS_MAX_NODES ? MP_VPS_MAX_NODES : next.node_count;
    for (uint32_t i = 0; i < count; i++) {
        if (next.nodes[i].ok) next.nodes[i].stale = true;
        mp_vps_set_cstr(next.nodes[i].error_msg, sizeof next.nodes[i].error_msg, err);
    }
    *out = next;
}

void MPVpsApplyFailure(const mp_vps_quota_t *prev, BOOL scriptMissing, mp_vps_quota_t *out) {
    MPVpsApplyFailureWithError(prev, scriptMissing, NULL, out);
}

NSString *MPVpsResolveTokenPath(NSDictionary<NSString *, NSString *> *environment, NSUserDefaults *defaults) {
    return mp_vps_clean_script_path(environment[@"MACPULSE_VPS_TOKEN_FILE"])
        ?: mp_vps_clean_script_path([defaults objectForKey:@"vpsTokenFile"])
        ?: [NSHomeDirectory() stringByAppendingPathComponent:kMPVpsTokenPath];
}

static NSDictionary *mp_vps_fetch_cli(NSString *scriptPath, BOOL force, BOOL *scriptMissingOut) {
    if (scriptMissingOut) *scriptMissingOut = NO;
    if (!scriptPath.length || access(scriptPath.fileSystemRepresentation, X_OK) != 0) {
        if (scriptMissingOut) *scriptMissingOut = YES;
        return nil;
    }

    char *argvCache[] = {
        (char *)scriptPath.fileSystemRepresentation,
        "--json", "--cache", "60", "--timeout", "8",
        NULL
    };
    char *argvFresh[] = {
        (char *)scriptPath.fileSystemRepresentation,
        "--json", "--timeout", "8",
        NULL
    };
    NSData *buf = mp_vps_run_spawn(force ? argvFresh : argvCache, MP_VPS_CLI_TIMEOUT_MS, NULL, NULL);
    if (!buf.length) return nil;
    NSDictionary *dict = MPVpsDict([NSJSONSerialization JSONObjectWithData:buf options:0 error:NULL]);
    return (dict && MPVpsArr(dict[@"nodes"]).count > 0) ? dict : nil;
}

/* ------------------------------------------------------------------------ */
/* MPVpsMonitor                                                              */
/* ------------------------------------------------------------------------ */
@implementation MPVpsMonitor {
    mp_vps_quota_t _q;        /* main-thread snapshot */
    mp_vps_quota_t _workerQ;  /* serial _queue snapshot */
    dispatch_queue_t _queue;
    int64_t _lastStartAt;     /* _queue only */

    MPVpsHTTPSource *_http;   /* _queue only */
}

- (instancetype)init {
    if ((self = [super init])) {
        memset(&_q, 0, sizeof _q);
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _queue = dispatch_queue_create("com.giftedprofessor.macpulse.vps", attr);
        _http = [[MPVpsHTTPSource alloc] init];
    }
    return self;
}

- (const mp_vps_quota_t *)quota { return &_q; }

- (void)notify {
    if (_onUpdate) _onUpdate(&_q);
}

/* _queue only. The one way a snapshot leaves the worker, so main sees them in the order they were made. */
- (void)publishOnQueue:(mp_vps_quota_t)next {
    _workerQ = next;
    void (^bgCb)(const mp_vps_quota_t *) = self.onBackgroundUpdate;
    if (bgCb) bgCb(&next);
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        MPVpsMonitor *s = weakSelf;
        if (!s) return;
        s->_q = next;
        [s notify];
    });
}

- (void)loadCachedAsync {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        mp_vps_quota_t cached;
        BOOL found;
        @autoreleasepool {
            int64_t now = mp_vps_now_sec();
            mp_vps_quota_t shared;
            found = MPVpsLoadCacheFile(mp_vps_own_cache_path(), now, &cached);
            if (MPVpsLoadCacheFile(mp_vps_shared_cache_path(), now, &shared) &&
                (!found || shared.updated_at > cached.updated_at)) {
                cached = shared;
                found = YES;
            }
        }
        MPVpsMonitor *owner = weakSelf;
        if (!found || !owner) return;
        dispatch_async(owner->_queue, ^{
            MPVpsMonitor *s = weakSelf;
            if (!s || mp_vps_has_any_ok(&s->_workerQ)) return; /* live numbers overtook the disk */
            mp_vps_quota_t next = cached;
            if (s->_workerQ.last_refresh_at > 0) { /* a refresh already failed: keep its reason */
                MPVpsApplyFailureWithError(&cached, YES, s->_workerQ.error_msg, &next);
                next.last_refresh_at = s->_workerQ.last_refresh_at;
            }
            [s publishOnQueue:next];
        });
    });
}

static BOOL mp_vps_has_stale_or_unavailable(const mp_vps_quota_t *q) {
    if (!q || q->node_count == 0) return YES;
    uint32_t count = q->node_count > MP_VPS_MAX_NODES ? MP_VPS_MAX_NODES : q->node_count;
    for (uint32_t i = 0; i < count; i++) {
        if (!q->nodes[i].ok || q->nodes[i].stale) return YES;
    }
    return NO;
}

- (void)refreshIfStale:(BOOL)force {
    const BOOL forced = force;
    __weak __typeof__(self) weakSelf = self;

    dispatch_async(_queue, ^{
        MPVpsMonitor *workerSelf = weakSelf;
        if (!workerSelf) return;

        int64_t now = mp_vps_now_sec();
        int64_t minGap = forced ? MP_VPS_MANUAL_THROTTLE_SEC
            : mp_vps_has_stale_or_unavailable(&workerSelf->_workerQ) ? MP_VPS_STALE_RETRY_SEC : MP_VPS_AUTO_INTERVAL_SEC - 2;
        int64_t since = now - workerSelf->_lastStartAt;
        if (workerSelf->_lastStartAt > 0 && since >= 0 && since < minGap) return;
        workerSelf->_lastStartAt = now;

        if (workerSelf->_workerQ.node_count > 0) {
            mp_vps_quota_t loadingSnap = workerSelf->_workerQ;
            loadingSnap.refreshing = true;
            for (uint32_t i = 0; i < loadingSnap.node_count && i < MP_VPS_MAX_NODES; i++) {
                loadingSnap.nodes[i].loading = true;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                MPVpsMonitor *s = weakSelf;
                if (!s) return;
                s->_q = loadingSnap;
                [s notify];
            });
        }

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSString *customUrlStr = [[ud stringForKey:@"vpsQuotaURL"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL explicitHttpURL = customUrlStr.length > 0;
        NSString *urlStr = explicitHttpURL ? customUrlStr : kMPDefaultVpsURL;
        NSString *policyPath = [NSHomeDirectory() stringByAppendingPathComponent:kMPSafetyPolicyPath];
        NSDictionary *env = NSProcessInfo.processInfo.environment;
        NSString *scriptPath = MPVpsResolveScriptPath(env, ud, policyPath);
        /* Only the address the user typed gets the token, never whatever listens on the default port. */
        NSString *token = explicitHttpURL ? MPVpsLoadTokenFile(MPVpsResolveTokenPath(env, ud)) : nil;
        BOOL disableDirectSSH = [ud boolForKey:@"vpsDisableDirectSSH"];

        const mp_vps_quota_t snapshot = workerSelf->_workerQ;
        mp_vps_quota_t next = snapshot;
        @autoreleasepool {
            int64_t tnow = mp_vps_now_sec();
            const char *usedSource = "http";
            BOOL notModified = NO;
            mp_vps_quota_t validated;
            NSDictionary *payload = [workerSelf->_http fetchURL:urlStr explicit:explicitHttpURL force:forced
                                                          token:token snapshot:&validated notModified:&notModified];
            BOOL fromHTTP = payload != nil;
            BOOL sshAttempted = NO;
            char sshErr[64] = { 0 };
            BOOL scriptMissing = NO;
            if (notModified) {
                MPVpsApplyNotModified(&validated, &snapshot, tnow, &next);
            } else {
                if (!payload && !disableDirectSSH) {
                    usedSource = "ssh_mux";
                    payload = mp_vps_fetch_ssh_mux(&sshAttempted, sshErr, sizeof sshErr);
                }
                if (!payload) {
                    usedSource = "cli";
                    payload = mp_vps_fetch_cli(scriptPath, forced, &scriptMissing);
                }

                if (payload && MPVpsParsePayload(payload, &snapshot, tnow, usedSource, &next)) {
                    if (fromHTTP) [workerSelf->_http rememberSnapshot:&next];
                    if ([MPVpsNum(payload[@"partial_ok"]) boolValue] || [MPVpsNum(payload[@"ok"]) boolValue]) {
                        MPVpsWriteCacheFile(mp_vps_own_cache_path(), payload);
                    }
                } else {
                    const char *transportErr = NULL;
                    const char *httpErr = workerSelf->_http.error.UTF8String;
                    if (sshAttempted) {
                        transportErr = sshErr[0] ? sshErr : (httpErr[0] ? httpErr : "查询失败");
                    } else if (workerSelf->_http.attempted) {
                        transportErr = httpErr[0] ? httpErr : "查询失败";
                    }
                    MPVpsApplyFailureWithError(&snapshot, scriptMissing, transportErr, &next);
                }
            }

            next.refreshing = false;
            next.last_refresh_at = mp_vps_now_sec();
            uint32_t count = next.node_count > MP_VPS_MAX_NODES ? MP_VPS_MAX_NODES : next.node_count;
            for (uint32_t i = 0; i < count; i++) {
                next.nodes[i].loading = false;
            }
        }

        [workerSelf publishOnQueue:next];
        malloc_zone_pressure_relief(NULL, 0);
    });
}

@end
