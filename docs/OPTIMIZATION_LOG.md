# MacPulse v2.0 Optimization Engineering Log

## 2026-12-09 23:28–23:35 CST — Phase 1 & 2: Forensic Baseline & Syscall Probes

### Key Forensic Findings on MacPulse v1 (PID 27616, ~45 min uptime)
1. **Memory & Heap Bloat**:
   - Steady Physical Footprint: **56.7 MB** (`footprint -p 27616`), **Peak Physical Footprint: 227.5 MB**!
   - RSS: **140.2 MB**, Live Malloc Nodes: **122,154 nodes (18.8 MB)** with 45% heap fragmentation in `DefaultMallocZone`.
   - Top culprits in `heap` & `vmmap`: SwiftUI `AttributeGraph` (18,301 nodes), `SwiftUICore PropertyList.Element` (5,221 nodes), `Swift Metadata` (1.60 MB), `CoreAnimation` (5.12 MB dirty), `IOSurface` + `IOAccelerator` + graphics (5.84 MB dirty), `CFString` (5,989), `NSMutableDictionary` (1,586).
2. **Hidden Occluded CPU Burn**:
   - Cumulative CPU time in 45 min: **110.05 s (~2.44 s/min, ~4.1% average CPU)** even while widget window was occluded (`onscreen: 0`).
   - `sample 27616 3` caught the exact hotspot: `argb32_shade_conic_RGB` (CoreGraphics CPU conic gradient rasterization triggered by SwiftUI `AngularGradient` + 0.45s `.animation()` firing every 2s tick) + `UnaryLayoutEngine.sizeThatFits` + `AG::Graph::propagate_dirty`.
3. **Telemetry Micro-Benchmark (`benchmarks/bench_v1.swift`)**:
   - `v1 CPU (host_processor_info)`: **5.55 µs**
   - `v1 Memory (host_stat64 + sysctlbyname)`: **3.34 µs**
   - `v1 Network (getifaddrs)`: **33.46 µs**
   - `v1 Battery (IOPS poll)`: **14.90 µs**
   - `v1 Uptime (sysctl)`: **0.29 µs**
   - `v1 Volumes (URLResourceValues)`: **16,448.02 µs** (blocking XPC IPC to CacheDelete!)
   - `v1 TopProcs (/bin/ps + Scanner)`: **107,241.64 µs** (process fork/exec + string scanning!)
   - **v1 Steady Tick**: **57.54 µs** | **v1 Full Tick (+Volumes)**: **16,505.56 µs** | **v1 Full (+Vol+Procs)**: **123,747.20 µs**

### Raw Darwin C Syscall Probes (Apple M5 Pro / macOS 27.2)
- `host_statistics(HOST_CPU_LOAD_INFO)`: **0.50 µs** (**11.1× faster**, 0 VM allocs)
- `host_statistics64` + pre-resolved numeric MIBs + `VM_LOADAVG`: **2.21 µs**
- `IFMIB_IFDATA` on cached active `en*` indices (64-bit counters): **0.89 µs** (**37.6× faster**, 0 allocs)
- `statfs` on 4 cached local volumes: **2.66 µs** (**6,183× faster** than `URLResourceValues`!)
- `libproc` (`PROC_UID_ONLY` + `PROC_PIDTASKINFO`, 973 procs): **1,827.54 µs** (**58.7× faster** than `/bin/ps`, 0 forks!)
- **Projected v2 Full Tick (+Volumes)**: **~6.3 µs** vs v1 **16,505.56 µs** → **>2,600× faster!**

### Project Safety & Setup
- Archived v1 app bundle safely to `archive/MacPulse-v1.app`.
- Initialized git repository at commit `499bc40`.
- Registered `claude_local` project `MacPulse-v2-Perf`.

## 2026-12-09 23:38–23:48 CST — Phase 3 & 4: WP1 Pure C11 Telemetry Core Completed & Verified

Executed by local Claude Code (`opus`, `effort: high`) and independently verified via `./benchmarks/bench_v2`:
- **Compiler**: `clang -O3 -std=c11 -Wall -Wextra -Werror` — **0 warnings, 0 errors**.
- **Correctness**: `RESULT: PASS (0 failed checks)` across kernel cross-checks (`hw.memsize`, `hw.logicalcpu`, `getloadavg`, `CLOCK_MONOTONIC`, `statfs`, `libproc` Top-5, UTF-8-safe C formatters, ring buffer).
- **Heap Allocation Proof (`malloc_zone_statistics` with 64B canary)**:
  - `1,000 × steady tick`: **+0 blocks, +0 bytes**
  - `1,000 × full tick (+volumes)`: **+0 blocks, +0 bytes**
  - `10 × cold mount/NIC/proc rescans`: **+0 blocks, +0 bytes**
- **Measured Speedup vs v1 Baseline**:
  - **Volumes (4 APFS drives)**: `16,448.02 µs` → **`2.55 µs`** (**6,461× faster**)
  - **Full Tick (+Volumes)**: `16,505.56 µs` → **`5.91 µs`** (`p99 = 6.50 µs`) (**2,792× faster**)
  - **Network**: `33.46 µs` → **`1.19 µs`** (**28.1× faster**, true 64-bit counters)
  - **Steady Tick**: `57.54 µs` → **`3.39 µs`** (**17.0× faster**)
  - **Top Processes**: `107,241.64 µs` → **`1,361.8 µs`** (**78.7× faster**, zero `/bin/ps` forks)

## 2026-12-09 23:54–00:18 CST — Phase 5, 6 & 7: WP2/WP3 Pure ObjC UI Rewrite, Pass 2 Tuning & 180s Soak Audit

### WP2 (Parallel Claude Code Workers 2A & 2B)
- Rewrote entire UI in Pure Objective-C (ARC) + AppKit + GPU CoreAnimation (`v2/ui/MPSettings.m`, `MPGauges.m`, `MPWidgetController.m`, `MPDashboardView.m`, `main.m`) with zero-deletion build script `v2/scripts/build_v2.sh`.
- Verified `otool -L`: **0 Swift, 0 SwiftUI, 0 AttributeGraph, 0 Combine, 0 Metal** dependencies!
- Binary size dropped **6×**: `1.24 MB` → **`207 KB`** (Pass 2: **`224 KB`**).
- Pass 1 live profile (`PID 56675`): Peak Footprint plunged **`227.5 MB` → `24.5 MB` (9.3×)**, Steady Footprint **`56.7 MB` → `24.0 MB`**, `CoreAnimation` dirty **`5.12 MB` → `1.10 MB` (4.6×)**, Graphics/IOSurface dirty **`5.84 MB` → `80 KB` (73×)**, 3s live CPU sample **0 active frames**, **0 leaks**.
- Measured empty macOS 27.2 AppKit + `NSVisualEffectView` + `NSStatusItem` OS floor: **`15.0 MB` Physical Footprint (`72.7 MB` RSS)**.

### WP3 (Pass 2 Visual Perfection & Deep Memory Crush)
- Converted all read-only labels in `MPDashboardView.m` from `NSTextField` to `CATextLayer` (`NSTextFieldCell` reduced to `1`, `NSAutoresizingMaskLayoutConstraint` dropped `618 → 362`, `_NSViewLayoutAux` dropped `178 → 114`).
- Added `NSViewLayerContentsRedrawNever` on container views and `malloc_zone_pressure_relief(NULL, 0)` on post-init, popover-close, proc-teardown, and occlusion-sleep.
- Fixed Chinese title/pill dynamic sizing (`主盘空间偏紧`, `置顶`, `压力正常`, `+10.1 GB 可释放`), added 280ms post-launch warm-up + 400ms cold APFS purgeable prime + Frame-1 sparkline rendering.
- Visually inspected all 6 UI states (`full`, `compact`, `cpu drawer`, `memory drawer`, `settings drawer`, `popover`) via screenshots — **0 clipped labels, seamless arc gradients**.

### 180-Second Continuous Soak Test (`benchmarks/soak_v2_final_20261210_001531.csv`)
- **Physical Footprint**: flat **`23.00 MB`** from `t=0s` to `t=179s` (**`+0.00 MB` drift!**).
- **Peak Physical Footprint**: capped at **`23.70 MB`** (vs v1 **`227.50 MB`**).
- **Memory Leaks**: **`0 leaks`** across all 12 periodic `leaks` sweeps.

## 2026-12-10 03:40–03:58 CST — v2.1.0 (WP4): Live Claude & Codex Quota Card

- Implemented `v2/ui/MPQuotaMonitor.h/.m` (pure Objective-C + C structs, background serial utility queue, zero-token persistence):
  - **Claude (`Max 20x`)**: Silent Keychain OAuth lookup via `/usr/bin/security` (raw buffer explicitly zeroed immediately after single ephemeral `NSURLSession` request to `https://api.anthropic.com/api/oauth/usage` with automatic `127.0.0.1:7897` proxy fallback). Live verified: `70.5%` used (`剩 30%`), `2天11小时后重置`.
  - **Codex (`Pro Lite`)**: Fast path reads `~/.claude/codex_rate_limits.json`; live refresh uses `codex app-server --stdio` JSON-RPC (`initialize` + `initialized` + `account/rateLimits/read`) and atomically updates the shared `0600` cache. Live verified: `3%` used (`剩 97%`), `赠 1次重置`, `6天18小时后重置`.
  - Non-secret cache saved to `~/.claude/macpulse_quota_cache.json` (`0600`) for instant Frame-0 rendering; 300s auto-refresh timer automatically pauses/cancels while widget & popover are occluded/hidden; calls `malloc_zone_pressure_relief(NULL, 0)` after every refresh.
- Added CleanMyMac dark-glass **`AI 额度`** card (Full Mode + Compact Mode strip + Settings `显示 AI 额度` switch + manual refresh button).
- Live verified on PID `70240`: **Physical Footprint `23.9 MB` (Peak `24.6 MB`)**, **`0.0%` CPU**, **`0 leaks`**, binary **`259 KB`**, zero Swift/SwiftUI/Combine/Metal dependencies, zero text truncation across all views.

## 2026-12-11 20:45–21:15 CST — v3.0.1 AI Quota Resilience & Direct-HTTP Upgrade

- **Root cause fixed**: Claude Code's 8-hour Keychain OAuth `accessToken` expired during Claude Desktop usage, returning HTTP `401` and freezing Claude at stale morning percentages while the card header used `MAX(claude, codex)` timestamps and hid `stale`/`error_msg`.
- **Claude 3-layer zero-downtime waterfall (`v2/ui/MPQuotaMonitor.m`)**:
  - **L1 Direct OAuth HTTP** (~150 ms, zero subprocess, `utilization_precise` + exact `resets_at`, volatile `mp_secure_zero` buffer wipe).
  - **L2 Zero-token CLI auto-heal** (inspired by `Juejin Usage.app`): on expired token / `401`/`403`, spawns `claude -p /usage --output-format json --tools "" --strict-mcp-config --setting-sources "" --no-session-persistence` in `/tmp` with `DISABLE_TELEMETRY=1` (0 tokens, 0 turns, \$0) so Claude Code safely renews its own Keychain token under its own locks, then re-queries OAuth (with ANSI-stripped `/usage` + reset-time text parsing fallback on 429).
  - **L3 Live Desktop / abtop fallback**: reads `~/Library/Application Support/Claude/plan-usage-history.json` (org-UUID matched, 7-day reset rollover) and `~/.claude/abtop-rate-limits.json` (`used_percentage` supported).
  - Plan badge now reads `~/.claude.json` `oauthAccount.planDisplayName` (`Ultra`) with Keychain tier fallback; account switches (`account_id`) immediately invalidate stale snapshots.
- **Codex 2-layer direct-HTTP fast path (`v2/ui/MPQuotaMonitor.m`)**:
  - Reads `~/.codex/auth.json` read-only (JWT `exp` check + `mp_secure_zero`), calls `GET https://chatgpt.com/backend-api/wham/usage` directly (~200 ms, zero `codex app-server` subprocess!) with 429 backoff & API-key detection, and atomically writes `aiusage`-compatible `~/.claude/codex_rate_limits.json`. Falls back to `codex app-server --stdio` only for token auto-heal.
- **Concurrent refresh, Wake hook & Truthful UI (`MPQuotaMonitor.m`, `MPDashboardView.m`, `main.m`)**:
  - Claude & Codex refresh concurrently via `dispatch_group_t` (**713 ms** end-to-end live force refresh across both providers).
  - Added `NSWorkspaceDidWakeNotification` observer (+2 s settle delay) for instant post-sleep refresh.
  - Honest per-row & header staleness indicators (`部分过期` / `缓存数据`, amber `X小时前·Token过期`, compact `(旧)`), fixed sub-label width clamping (`MAX` → clamped remaining width), and added dynamic source+freshness hover tooltip on the refresh button.
- **Verified**: 29/29 unit + live integration checks passed (`0` compiler warnings on macOS 13–26 SDKs), **Physical Footprint `25 MB`**, **`0.0%` CPU**, binary **`408 KB`**, zero Swift/SwiftUI/Combine/Metal dependencies.
