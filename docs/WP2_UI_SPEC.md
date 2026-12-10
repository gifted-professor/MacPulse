# Work Package 2 (WP2): Pure Objective-C AppKit + Direct CoreAnimation UI (`v2/ui/`) & Build Script (`v2/scripts/build_v2.sh`)

**Owner**: Claude Code Local Execution Engineer  
**Reviewer / Verifier**: Antigravity Architect  
**STRICT SAFETY RULE**: **NEVER DELETE ANY FILES OR DIRECTORIES** (`rm`, `unlink`, `git clean` strictly forbidden). Do NOT touch `Sources/`, `scripts/`, or `archive/`. Only create/edit inside `v2/ui/` and `v2/scripts/`. Even `build_v2.sh` MUST NOT use `rm -rf` — overwrite/replace files in place or use `ditto`!

---

## Architecture Goal
Achieve **100% visual & functional parity** with MacPulse v1's CleanMyMac-inspired dark glass desktop widget + menu bar popover using **ZERO Swift, ZERO SwiftUI, ZERO Combine, ZERO AttributeGraph, ZERO Metal offscreen renderers**:
- Link ONLY: `-framework AppKit -framework Foundation -framework QuartzCore -framework IOKit -framework CoreGraphics`
- Expected Steady Physical Footprint: **< 8–12 MB** (vs v1's 56.7 MB steady / 227.5 MB peak!)
- Expected Idle/Occluded CPU: **0.0%** (0.00s/min when occluded; < 0.05s/min when visible!)

---

## Visual & Interactive Parity Requirements (Match v1 CleanMyMac Glass Aesthetic!)

### 1. Window & Chrome (`MPWidgetController.h/.m`)
- Borderless, non-activating `MPWidgetPanel : NSPanel` (`NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel`, `canBecomeKey = YES`, `canBecomeMain = NO`).
- Fixed width **`356 pt`**; dynamic height anchored to **top edge (`frame.origin.y + frame.size.height`)** when switching Compact/Full or expanding CPU/Memory/Settings drawers!
- `isMovableByWindowBackground = YES`; persists `(widgetPosX, widgetPosTopY)` to `NSUserDefaults` (using the EXACT same preference keys as v1 so existing user settings carry over seamlessly!).
- Placement modes:
  - `floating`: `level = NSFloatingWindowLevel`, `collectionBehavior = CanJoinAllSpaces | FullScreenAuxiliary | Stationary? (no, FullScreenAuxiliary | IgnoresCycle)`
  - `desktop`: `level = CGWindowLevelForKey(kCGDesktopIconWindowLevelKey) + 1`, `collectionBehavior = CanJoinAllSpaces | Stationary | IgnoresCycle`
- **Occlusion-Aware Engine Hook**:
  - Observe `NSWindowDidChangeOcclusionStateNotification`!
  - Expose `BOOL isActuallyVisible` (`panel.isVisible && (panel.occlusionState & NSWindowOcclusionStateVisible) != 0`).
  - Notify delegate/coordinator whenever visibility changes so when BOTH the desktop widget is occluded/hidden AND the menu bar popover is closed, **ALL UI layer updates are skipped (0 CoreAnimation commits!)**.

### 2. Ultra-Lightweight GPU CoreAnimation Primitives (`MPGauges.h/.m`)
- **`MPArcGaugeLayer`** (or `NSView` wrapping `CALayer`):
  - **ZERO CPU conic shading (`argb32_shade_conic_RGB` BANNED!)**:
  - Pre-bake a single static 2x-Retina CGImage (`112×112` px) of the smooth 270° sweep gradient (`45° -> 315°`, starting at bottom-left, sweeping clockwise around the top to bottom-right — NO color seam!) ONCE per color palette (`cpu` coral-pink→tangerine; `memory` violet→cyan).
  - Track layer: `CAShapeLayer` (270° arc, `white 10%`, round lineCap, `lineWidth = 6.5`).
  - Active arc: static `CALayer` with `contents = (__bridge id)cachedGradientCGImage`, masked by a `CAShapeLayer` whose **`strokeEnd`** is updated directly (`0.015 .. 1.0`)!
  - Disable implicit CoreAnimation 0.25s actions when occluded or use crisp 0.18s GPU `strokeEnd` animation ONLY when visible!
  - Center text (`26%` + subtext `总占用` / `64 GB`) rendered via `CATextLayer` (`contentsScale = 2.0`, monospaced tabular digits) with dirty-flag string check!
- **`MPSparklineLayer`**:
  - Two `CAShapeLayer`s: crisp stroked smooth cubic-bezier path (`lineWidth = 1.5`) + translucent vertical gradient fill (`CAGradientLayer` masked by closed area `CAShapeLayer`)!
  - Builds `CGMutablePathRef` directly from `mp_ring_at(...)` into stack `CGPoint[32]` — **zero ObjC array allocations**!
- **`MPGradientBarView`**:
  - Rounded capsule track (`white 10%`) + `CAGradientLayer` clipped to rounded capsule whose `bounds.size.width` updates smoothly!
  - Supports dynamic color switch (`good` cyan→emerald, `caution` amber→gold, `critical` rose→coral) without reallocating layers!
- **`MPMemoryBreakdownView`**:
  - 4 horizontal `CALayer` segments inside a capsule (`App` violet, `Wired` coral-pink, `Compressed` amber, `Cached` sky-cyan) updated directly by setting frame widths inside `CATransaction` with animations disabled!

### 3. CleanMyMac Glass Bento Dashboard (`MPDashboardView.h/.m`)
- Exact same visual hierarchy and dark glass polish as v1:
  - Native `NSVisualEffectView` (`NSVisualEffectMaterialHUDWindow`, `NSVisualEffectBlendingModeBehindWindow`, darkAqua appearance, 20pt continuous corner radius).
  - Subtle dark midnight/obsidian/frosted tint gradient layer (`CAGradientLayer`) + top-left radial health aura (cached tiny `CGImage`, tinted/swapped ONLY when `health.level` changes!).
  - Crisp 1px top-to-bottom subtle white glass rim border.
  - **Header Strip**:
    - Glowing status orb (`10pt` core + soft halo) colored by `health.level`
    - Title (`运行流畅` / `主盘空间偏紧` / etc.) + pill badge (`置顶` / `桌面`) in desktop mode
    - Subtitle (`Macintosh HD 可用 48.9 GB` or `Apple M5 Pro · 已运行 ...`)
    - 3 circular glass hover buttons on right:
      1. Desktop mode: Pin toggle (`pin.fill` / `pin.slash`); Popover mode: Toggle desktop widget (`macwindow.badge.plus` / `macwindow`)
      2. Desktop mode only: Compact/Full toggle (`rectangle.compress.vertical` / `rectangle.expand.vertical`)
      3. Settings toggle (`gearshape.fill`)
  - **Full Mode Body**:
    - Row 1: Side-by-side interactive **CPU (`15核`)** and **内存** glass cards (`160pt` each, 10pt gap):
      - CPU card: `MPArcGaugeView` (56pt) + `MPSparklineView` (28pt height) + `负载 X.X` + bottom `用户 XX%` / `系统 XX%` + chevron. Clicking toggles **CPU Top-5 Drawer**!
      - Memory card: `MPArcGaugeView` (56pt) + bold `35.9 GB` + colored pressure pill (`● 压力正常`) + bottom `压缩 X.XG` / `Swap X.XG` + chevron. Clicking toggles **Memory Breakdown + Top-5 Drawer**!
    - Expandable **CPU Detail Drawer**: Load `1m · 5m · 15m` + Top 5 CPU processes (`name` + `XX.X%`) + button `打开活动监视器`.
    - Expandable **Memory Detail Drawer**: `剩余余量 XX%` + `MPMemoryBreakdownView` + 4-dot legend (`应用/联动/压缩/缓存`) + Top 5 Memory processes (`name` + `X.X GB`).
    - Row 2: **存储空间** card:
      - Header `存储空间` + `共 N 个卷宗 · 点击打开`
      - Primary row (`Macintosh HD`): name, bold `可用 48.9 GB`, 7pt gradient bar, bottom `已用 445 GB / 494 GB (90%)` + optional cyan `+10.0 GB 可释放` (when purgeable >= 1 GB). Click opens in Finder!
      - Up to 4 compact external drive rows (`GPFS`, `SN580X`, `AE_Cache`): drive icon + name + 5pt gradient bar + `剩 XXX GB`. Click opens in Finder!
    - Row 3: **Network & Thermal/Battery Footer**:
      - Left card: `↓ X KB/s`, `↑ X KB/s` + live download `MPSparklineView` (58×26pt).
      - Right card: Battery % + status (if `battery.present`) OR Thermal icon + label (`温控正常`/`机身温热`...) + `已运行 X天X小时` (on Desktop Macs).
  - **Compact Mode Body** (when `isCompactMode == YES` in desktop mode):
    - Row 1: Side-by-side compact pills (`CPU` + `%` + 5pt bar; `内存` + `36 / 64 GB` + 5pt bar).
    - Row 2: Single glass strip with `主盘剩 48.9 GB` on left, `↓ XX KB/s  ↑ XX KB/s` on right.
  - **Inline Settings Drawer** (when gear clicked):
    - 桌面层级 (`贴在桌面` / `悬浮置顶`)
    - 玻璃风格 (`星夜玻璃` / `深邃磨砂` / `通透轻盈`)
    - 刷新间隔 (`1秒` / `2秒` / `3秒` / `5秒`)
    - 顶部状态栏 (`CPU + 内存` / `仅 CPU` / `仅图标`)
    - 开机自动启动 (`NSSwitch`, manages `~/Library/LaunchAgents/com.giftedprofessor.macpulse.plist`)
    - Bottom buttons: `重置位置`, `隐藏组件`/`显示组件`, `退出`.
  - **C-String Dirty-Check Optimization**:
    - Cache `char last_xxx[64]` for every label (`headerTitle`, `headerDetail`, `cpuPct`, `cpuSub`, `memPct`, `memUsed`, `netRx`, `netTx`, etc.). Format into stack `char buf[64]` using `mp_fmt_*` / `snprintf`; ONLY allocate `NSString` and touch `CATextLayer`/`NSTextField` when `strcmp(buf, cached) != 0`!

### 4. App Lifecycle & Event-Driven Coordinator (`MPSettings.h/.m` & `main.m`)
- Single-instance guard (`NSRunningApplication` check on `com.giftedprofessor.macpulse`).
- `dispatch_source_t` GCD timer (`DISPATCH_SOURCE_TYPE_TIMER`) with generous leeway (20% of interval) for better macOS timer coalescing & battery/CPU savings!
- Event-driven hooks (ZERO polling!):
  - `NSProcessInfoThermalStateDidChangeNotification` → `mp_set_thermal_state()`
  - `NSWorkspaceDidMountNotification` / `NSWorkspaceDidUnmountNotification` → `mp_tick(e, MP_SAMPLE_MOUNTLIST | MP_SAMPLE_VOLUMES)`
  - IOKit `IOPSNotificationCreateRunLoopSource` (ONLY registered if initial battery probe detects an internal battery!) → `mp_set_battery_state()`
  - Cold async APFS purgeable refresh for `/` on a low-priority utility GCD queue every 60s ONLY while visible (`URLResourceValues` single call for `volumeAvailableCapacityForImportantUsage` — NEVER on main thread, NEVER in hot loop!).
- **Menu Bar (`NSStatusItem`)**:
  - Cache the 3 tinted status icons (`good`, `caution`, `critical`) ONCE at startup (do NOT recreate `NSImageSymbolConfiguration` on every tick!!).
  - Dirty-check menu bar title string (`strcmp`) before setting `button.title`!
  - Left-click toggles **lazily-created `NSPopover`** (`popoverDidClose:` destroys content view controller so 0 memory retained when closed!).
  - Right-click opens native `NSMenu` (显示/隐藏桌面小组件、切换贴桌面/悬浮置顶、完整/精简模式、重置位置、开机自动启动、打开活动监视器、退出).
- **On-Demand Process Sampling & Thread Safety**:
  - `mp_engine_t` is single-threaded by design (see `v2/core/mp_core.h`). Keep the primary `mp_engine_t` strictly on the main thread (takes only 3.4–5.9 µs per tick!).
  - For background Top-5 process scanning (`MP_SAMPLE_PROCS`, ~1.36 ms), lazily allocate a dedicated secondary `mp_engine_t` on a serial utility GCD queue ONLY while the CPU or Memory drawer is expanded (and `mp_engine_destroy` + `free` when the drawer closes, saving 91 KB in steady state and avoiding any lock contention with the main engine!). Copy the winning `top_cpu[5]` / `top_mem[5]` structs back to the main thread to update the drawer UI.
  - Also pass `MP_SAMPLE_NICLIST` periodically (~every 30s on the main engine, 16 µs) so hot-plugged USB/Thunderbolt Ethernet adapters are automatically picked up.
  - Match exact `mp_core.h` signatures (`mp_set_battery_state(e, &batt)` takes `const mp_battery_t *`, `mp_tick` returns completed flag bitmask).

### 5. Build Script (`v2/scripts/build_v2.sh`)
- **ZERO `rm` COMMANDS!** Use `mkdir -p` and overwrite outputs directly.
- Compile with `clang -O3 -flto -fobjc-arc -mmacosx-version-min=13.0 -Wall -Wextra -Wno-unused-parameter` (C11 for `mp_core.c`, ObjC for `v2/ui/*.m`).
- Reuse the generated `AppIcon.icns` from `build/MacPulse.app/Contents/Resources/AppIcon.icns` or `archive/MacPulse-v1.app/Contents/Resources/AppIcon.icns` (copy via `cp -f`).
- Output bundle to `build/v2/MacPulse.app`, ad-hoc sign, and with `--install` stop running `MacPulse` and `ditto` cleanly into `/Applications/MacPulse.app`!
- Verify `otool -L build/v2/MacPulse.app/Contents/MacOS/MacPulse` has ZERO Swift/SwiftUI/Combine/Metal dylibs!
