# Work Package 3 (WP3): Pass 2 Visual Perfection & Deep Memory Crush

**Owner**: Claude Code Local Execution Engineer  
**Reviewer / Verifier**: Antigravity Architect  
**STRICT SAFETY RULE**: **NEVER DELETE ANY FILES OR DIRECTORIES** (`rm`, `unlink`, `git clean` strictly forbidden). Only edit inside `v2/ui/`.

---

## Forensic Audit Findings from MacPulse v2.0 Pass 1 (PID 56675)
- Empty macOS 27.2 AppKit + `NSVisualEffectView` + `NSStatusItem` hard OS floor: **15.0 MB Physical Footprint**.
- MacPulse v2.0 Pass 1 measured: **24.0 MB Physical Footprint** (24.5 MB peak — down **9.3×** from v1's 227.5 MB peak!), **0 leaks**, **0.0% CPU** (0 active samples over 3s!).
- Remaining **9.0 MB** above the 15.0 MB OS floor breaks down into:
  1. **6.19 MB** malloc magazine fragmentation (`DefaultMallocZone` 43% frag after startup).
  2. **178 `_NSViewLayoutAux` + 618 `NSAutoresizingMaskLayoutConstraint` + `NSTextFieldCell` + `CG Raster Data` (288 KB)** from using full `NSTextField` controls for static/read-only labels and container views lacking `NSViewLayerContentsRedrawNever`.
- Three visual / first-frame bugs caught on `macpulse_v2_full.png`:
  1. Header title truncated (`"主盘空间..."`) and mode pill truncated (`"..."` instead of `"置顶"` / `"桌面"`).
  2. Memory pressure pill truncated (`"● 压力..."` instead of `"● 压力正常"`).
  3. First frame after launch showed `CPU 0%` and `0 B/s` (and no `+10.0 GB 可释放` badge yet) when launched while occluded because `mp_engine_init` had not yet crossed the 200ms delta window.

---

## Exact Required Changes

### 1. Fix All Visual Truncation & Polish (`v2/ui/MPDashboardView.m`)
- **Header Title & Mode Pill**:
  - Size header title dynamically using actual measured text width (`[title sizeWithAttributes:]` + 4pt padding, capped safely before the right icon buttons), NEVER truncating 6-character Chinese titles like `"主盘空间偏紧"` or `"内存非常紧张"`.
  - Size mode pill (`"置顶"` / `"桌面"`) cleanly to `34pt` wide × `16pt` tall (or measured text width + `12pt` horizontal padding) positioned `6pt` to the right of the title's measured width, centered vertically!
- **Memory Pressure Pill**:
  - Give the pressure pill container enough width (`68pt` wide, or dynamically sized to `dot + 4pt + measuredTextWidth + 12pt`) so `"● 压力正常"` / `"● 压力偏高"` / `"● 内存紧张"` ALWAYS fits completely on one line with crisp breathing room!
- **Verify Compact Mode, CPU Drawer, Memory Drawer, Settings Drawer** text widths so ZERO Chinese labels truncate with `"..."` anywhere!

### 2. Deep Memory Reduction (`v2/ui/MPDashboardView.m` & `v2/ui/main.m`)
- **Set `layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever`** on `MPDashboardView` and every non-drawing container/card `NSView` so AppKit never allocates backing `CG Raster Data` bitmaps for container views!
- **Convert read-only labels in `MPDashboardView.m` from `NSTextField` to ultra-lightweight `CATextLayer`** (with `contentsScale = 2.0`, `truncationMode = kCATruncationEnd`, `actions = @{@"contents": [NSNull null], @"string": [NSNull null], @"position": [NSNull null], @"bounds": [NSNull null]}` to suppress implicit animations!) — eliminates hundreds of `NSTextField`, `NSTextFieldCell`, `_NSViewLayoutAux`, and `NSAutoresizingMaskLayoutConstraint` objects!
  - Helper `mp_make_text_layer(font, color, alignment)` makes this super clean and concise!
  - Keep `NSView` ONLY for clickable areas / `NSSwitch` / `MPGlassIconButton` / gauges.
- **Reclaim Startup & Transient Malloc Fragmentation (`malloc_zone_pressure_relief`)** in `v2/ui/main.m`:
  - `#include <malloc/malloc.h>`
  - Call `malloc_zone_pressure_relief(NULL, 0)` once `1.5s` after launch (after AppKit/CoreServices init + warm-up tick finishes!), whenever the Menu Bar `NSPopover` closes (`popoverDidClose:`), whenever the background process sampler engine is torn down, and whenever `onVisibilityChange` transitions to `NO` (occluded)!
- **Immediate Warm-Up Frame & Cold Purgeable Prime** in `v2/ui/main.m`:
  - Schedule a one-shot `280ms` post-launch tick (`MP_SAMPLE_FULL`) and force-update the widget dashboard view ONCE even if currently occluded, so the widget immediately holds real CPU % + sparkline + Network rate + Health summary from second 0.3!
  - Also run the initial background async APFS purgeable check for `/` ~400ms after launch (on `DISPATCH_QUEUE_PRIORITY_LOW`) and apply it once ready so `+10.0 GB 可释放` renders cleanly on Macintosh HD!

### 3. Build & Verify
- Run `bash v2/scripts/build_v2.sh` (WITHOUT `--install` yet).
- Confirm 0 warnings, 0 errors, `otool -L` still zero Swift/SwiftUI/Combine/Metal, and report binary size.
