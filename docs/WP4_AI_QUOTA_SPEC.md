# Work Package 4 (WP4): Live Claude & Codex Quota Card in MacPulse v2.1

**Owner**: Claude Code Local Execution Engineer  
**Reviewer / Verifier**: Antigravity Architect  
**STRICT SAFETY RULE**: **NEVER DELETE ANY FILES OR DIRECTORIES** (`rm`, `unlink`, `git clean` strictly forbidden). Only create/edit files inside `v2/ui/` and `v2/scripts/` (if needed). Never print, log, or cache any OAuth tokens or secrets!

---

## Live Verified Data Sources on This Mac

### 1. Claude Official Quota
- **Token source**: Run `/usr/bin/security find-generic-password -s "Claude Code-credentials" -w` on a background utility queue (verified silent `EXIT=0` with ZERO Keychain popup even from ad-hoc signed binaries!). Parse JSON `claudeAiOauth.accessToken`, `subscriptionType`, `rateLimitTier`. NEVER log or persist the token!
- **Plan label mapping**:
  - `rateLimitTier` containing `20x` -> `"Max 20x"`
  - `rateLimitTier` containing `5x` -> `"Max 5x"`
  - `subscriptionType == "max"` -> `"Max"`
  - `subscriptionType == "pro"` -> `"Pro"`
  - `subscriptionType == "team"` -> `"Team"`
- **HTTP request**:
  - `GET https://api.anthropic.com/api/oauth/usage`
  - Headers: `Authorization: Bearer <token>`, `anthropic-beta: oauth-2025-04-20`, `User-Agent: claude-code/2.1`, `Accept: application/json`
  - Use `[NSURLSessionConfiguration ephemeralSessionConfiguration]` (zero disk HTTP cache!), `timeoutIntervalForRequest = 10.0`.
  - Default ephemeral session respects macOS System Proxy / Clash Verge TUN automatically. If the request fails with a transport error (e.g. system proxy off while Clash Verge listens on `127.0.0.1:7897`), retry ONCE with `connectionProxyDictionary` pointing HTTP/HTTPS to `127.0.0.1:7897`.
  - Call `finishTasksAndInvalidate` immediately after completion so no `NSURLSession` leaks!
- **Response schema** (verified live HTTP 200):
  - `seven_day`: `{ "utilization": 71.0, "utilization_precise": 70.3, "resets_at": "2026-12-12T20:59:59.785469+00:00" }`
  - `five_hour`: `null` or `{ "utilization": ..., "utilization_precise": ..., "resets_at": "..." }`
  - Prefer `utilization_precise` if present & numeric, else `utilization`.
  - Primary window selection:
    - If `seven_day` is present: set primary = `seven_day` (`window_mins = 10080`); if `five_hour` is ALSO present, set secondary = `five_hour` (`window_mins = 300`).
    - Else if only `five_hour` is present: set primary = `five_hour` (`window_mins = 300`).
  - Fallback if network fails: read `~/.claude/abtop-rate-limits.json` if present, else retain last cached quota from `~/.claude/macpulse_quota_cache.json`.

### 2. Codex Official Quota
- **Cache path**: `~/.claude/codex_rate_limits.json` (shared official cache maintained by `aiusage` / `codex app-server`).
- **Schema** (verified live):
  ```json
  {
    "updated_at": "2026-12-10T03:40:43-06:00",
    "data": {
      "rateLimits": {
        "primary": { "usedPercent": 3, "windowDurationMins": 10080, "resetsAt": 1797480723 },
        "secondary": null,
        "planType": "prolite"
      },
      "rateLimitResetCredits": { "availableCount": 1 }
    }
  }
  ```
- **Plan label mapping**: `"prolite"` -> `"Pro Lite"`, `"pro"` -> `"Pro"`, `"plus"` -> `"Plus"`, `"team"` -> `"Team"`, `"enterprise"` -> `"Enterprise"`.
- **Fast path**: Check `stat()` mtime on `~/.claude/codex_rate_limits.json`. If file exists and age < 240s (and not user forced refresh), read JSON directly (~10 µs, ZERO subprocess!).
- **Live refresh path** (when cache missing, age >= 240s, or forced refresh):
  - Spawn `/Users/giftedprofessor/.local/bin/codex` (fallback `/opt/homebrew/bin/codex`, `/usr/local/bin/codex`) with args `["app-server", "--stdio"]`, passing `PATH` containing `/Users/giftedprofessor/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin` and proxy env if needed (inherits Clash Verge TUN/system proxy).
  - Write line 1: `{"id":1,"method":"initialize","params":{"clientInfo":{"name":"macpulse","version":"2.1"},"capabilities":{"experimentalApi":true}}}\n`
  - Read until JSON line with `"id": 1`, then write line 2: `{"id":2,"method":"account/rateLimits/read","params":{}}\n`
  - Read until JSON line with `"id": 2` (hard timeout 10s; always terminate child cleanly).
  - Extract `result`, atomically write `~/.claude/codex_rate_limits.json` (`0600`) in exact `aiusage`-compatible `{"updated_at": "<ISO8601>", "data": result}` format!
  - If live call fails, fall back cleanly to existing `~/.claude/codex_rate_limits.json`.

### 3. Non-Secret Persistent Cache
- Save parsed non-secret quota summary (`claude` + `codex` percentages, windows, resets_at, plan_label, updated_at — ZERO tokens!) to `~/.claude/macpulse_quota_cache.json` (`0600`) so Frame 0 on app launch shows live numbers instantaneously!

---

## Deliverables & Exact API

### 1. New Files: `v2/ui/MPQuotaMonitor.h` & `v2/ui/MPQuotaMonitor.m`
- Pure C structs in `MPQuotaMonitor.h`:
  ```c
  typedef struct {
      bool    available;
      bool    stale;
      bool    loading;
      float   primary_used_pct;      /* 0..100 */
      int32_t primary_window_mins;   /* 300 = 5h, 10080 = 7d */
      int64_t primary_resets_at;     /* epoch seconds, 0 = unknown */
      bool    has_secondary;
      float   secondary_used_pct;
      int32_t secondary_window_mins;
      int64_t secondary_resets_at;
      int32_t reset_credits;         /* >0 for Codex free reset credit */
      int64_t updated_at;            /* epoch seconds */
      char    plan_label[32];        /* "Max 20x", "Pro Lite", etc. */
      char    error_msg[64];         /* short Chinese status on error */
  } mp_provider_quota_t;

  typedef struct {
      mp_provider_quota_t claude;
      mp_provider_quota_t codex;
      bool                refreshing;
      int64_t             last_refresh_at;
  } mp_ai_quota_t;
  ```
- `@interface MPQuotaMonitor : NSObject`
  - `@property (nonatomic, readonly) const mp_ai_quota_t *quota;`
  - `@property (nonatomic, copy, nullable) void (^onUpdate)(const mp_ai_quota_t *quota);`
  - `- (void)loadCachedSync;` (instant Frame-0 load from `~/.claude/macpulse_quota_cache.json` and `~/.claude/codex_rate_limits.json`)
  - `- (void)refreshIfStale:(BOOL)force;` (runs strictly on serial utility GCD queue; throttled to >= 15s between manual refreshes, auto-refresh interval 300s; calls `malloc_zone_pressure_relief(NULL, 0)` after completion!)

### 2. `v2/ui/MPSettings.h` & `v2/ui/MPSettings.m`
- Add `@property (nonatomic, assign) BOOL showAIQuota;` (UserDefaults key `"showAIQuota"`, default `YES`).

### 3. `v2/ui/MPDashboardView.h` & `v2/ui/MPDashboardView.m`
- Add `@property (nonatomic, copy, nullable) void (^onRefreshAIQuota)(void);`
- Add `- (void)updateAIQuota:(const mp_ai_quota_t *)quota animated:(BOOL)animated;`
- **Full Mode `AI 额度` Card** (placed cleanly between **存储空间** card and **Network & Thermal** footer when `settings.showAIQuota == YES`):
  - Exact same dark glass card styling (`cornerRadius = 14`, `cardFill`, `cardBorder`, `CATextLayer` labels + C-string `strcmp` dirty checks!).
  - Header row: sparkles SF symbol (warm gold/violet) + `AI 额度` + right side: subtle freshness text (`刚刚` / `X分钟前` / `刷新中…`) + crisp clickable refresh icon button (`arrow.clockwise`, 18×18 or 20×20).
  - **Row 1 (Claude)**:
    - Left: 6pt terracotta dot (`#E07A5F`) + bold `Claude` + subtle pill `Max 20x` (dynamically sized, never truncated!).
    - Right: bold **`剩 XX%`** (monospaced rounded, dynamic color: white/warm-amber `<70%` used, amber `70–89%`, coral-red `>=90%`; if unavailable show `未获取`).
    - Progress bar (`MPGradientBarView`, 5pt tall): filled to `used_pct / 100.0` (terracotta `#E07A5F` → warm orange `#F59E0B` when `<70%`, amber `70–89%`, rose-red `>=90%`).
    - Sub-line: left = `周额度已用 70.3%` (or `5h已用 XX%`, appending ` · 5h XX%` if secondary window also present!); right = `2天11小时后重置` (formatted concisely from `resets_at - now`, or `即将重置` if <=0).
  - **Row 2 (Codex)**:
    - Left: 6pt emerald dot (`#10B981`) + bold `Codex` + subtle pill `Pro Lite`.
    - Right: bold **`剩 XX%`** (emerald/white `<70%` used, amber `70–89%`, coral-red `>=90%`).
    - Progress bar (`MPGradientBarView`, 5pt tall): emerald `#10B981` → cyan `#38BDF8` when `<70%`, amber `70–89%`, rose-red `>=90%`.
    - Sub-line: left = `周额度已用 3%` (appending ` · 5h XX%` if secondary present, or ` · 赠 1次重置` if `reset_credits > 0`); right = `6天3小时后重置`.
- **Compact Mode**:
  - When `settings.showAIQuota == YES`, add a crisp compact strip below the disk/net strip:
    - Left half: terracotta dot + `Claude 剩 XX%`
    - Right half: emerald dot + `Codex 剩 XX%`
- **Settings Drawer**:
  - Add row `显示 AI 额度` with `NSSwitch` bound to `settings.showAIQuota`!
- Keep ALL heights computed cleanly via `idealHeight` -> `onHeightChange` (ensure zero text truncation across all Chinese labels!).

### 4. `v2/ui/main.m` & `v2/scripts/build_v2.sh`
- Instantiate `MPQuotaMonitor`, call `[quotaMonitor loadCachedSync]` before initial UI render.
- Schedule non-blocking refresh ~600ms after launch, and every **300 seconds (5 min)** ONLY while `settings.showAIQuota == YES` and widget/popover is visible (and on popover open if stale > 300s!).
- Wire `dashboard.onRefreshAIQuota` for both desktop widget and menu bar popover to `[quotaMonitor refreshIfStale:YES]`.
- Ensure `v2/scripts/build_v2.sh` compiles `MPQuotaMonitor.m` cleanly (already uses `v2/ui/*.m` glob!), zero `rm` commands, zero warnings, `CFBundleShortVersionString` bumped to `2.1.0`, `otool -L` still zero Swift/SwiftUI/Combine/Metal!
