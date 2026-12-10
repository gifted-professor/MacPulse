# MacPulse v2.0 Architecture Specification

## Design Philosophy
1. **Zero-SwiftUI, Zero-Combine, Zero-Swift-Runtime**: Pure C11 telemetry engine + Pure Objective-C AppKit/CoreAnimation UI (`-O3 -flto`, ARC). Eliminates `SwiftUI.framework`, `SwiftUICore.framework`, `AttributeGraph.framework`, `Combine.framework`, `libswiftCore.dylib`, and Metal offscreen shader caches.
2. **Zero-Allocation Hot Loop**: Every steady-state telemetry sample (`mp_tick`) operates strictly on pre-allocated fixed structs inside `mp_engine_t` with `0` `malloc`/`free` calls.
3. **Kernel-Direct Fast Paths**:
   - CPU: `host_statistics(HOST_CPU_LOAD_INFO)` (~0.50 µs, 0 VM page allocations vs `host_processor_info`).
   - Memory + Load: `host_statistics64(HOST_VM_INFO64)` + pre-resolved numeric MIB `sysctl()` for `vm.swapusage`, `kern.memorystatus_vm_pressure_level`, `kern.memorystatus_level`, `{CTL_VM, VM_LOADAVG}` (~2.21 µs).
   - Network: `IFMIB_IFDATA` (`CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, idx, IFDATA_GENERAL`) on cached active `en*` indices (~0.89 µs, native 64-bit byte counters).
   - Storage: `getfsstat(..., MNT_NOWAIT)` + `getattrlist()` ONLY on startup & mount/unmount events; hot refresh via direct `statfs()` on cached paths (~2.66 µs — **>6,000× faster** than `URLResourceValues`).
   - Top Processes: Pure C `libproc` (`proc_listpids(PROC_UID_ONLY)` + `proc_pidinfo(PROC_PIDTASKINFO)` + fixed open-addressing PID hash table for Mach timebase CPU% delta + O(N) Top-5 scan + `proc_name()` ONLY on winning <=10 PIDs) — **zero `/bin/ps` forks**.
   - Static / Event-Driven: Chip name, core count, RAM size, page size, `kern.boottime` cached once; Thermal via `NSProcessInfoThermalStateDidChangeNotification`; Battery via IOKit RunLoop source (0 polls on desktop Macs).
4. **GPU-Native Occlusion-Aware Rendering**:
   - Pre-baked static arc gradient CGImage (generated once on init) masked by GPU `CAShapeLayer.strokeEnd` — completely eliminates `argb32_shade_conic_RGB` CPU rasterization!
   - Direct `CAShapeLayer` sparklines updated only when window is visible (`occlusionState & NSWindowOcclusionStateVisible`) or popover is open.
   - C-level `snprintf` + `strcmp` dirty checks before creating any `NSString` or touching any `CATextLayer`.
   - Lazy `NSPopover` view lifecycle (created on click, torn down on close).

## Directory Layout (Zero-Deletion Policy)
```text
MacPulse/
├── Sources/                # Preserved v1 SwiftUI source (untouched)
├── scripts/                # Preserved v1 build scripts (untouched)
├── archive/MacPulse-v1.app # Preserved v1 installed bundle backup
├── docs/
│   ├── PROJECT_CHARTER.md
│   ├── ARCHITECTURE_V2.md
│   ├── OPTIMIZATION_LOG.md
│   └── BENCHMARKS.md
├── benchmarks/
│   ├── bench_v1.swift      # Reproducible v1 telemetry benchmark
│   └── bench_v2.c          # Reproducible v2 C11 telemetry + allocation benchmark
└── v2/
    ├── core/
    │   ├── mp_core.h       # Zero-alloc C11 public API & data structures
    │   └── mp_core.c       # Pure Darwin/Mach/BSD/libproc engine
    ├── ui/
    │   ├── MPSettings.h/.m       # UserDefaults + LaunchAgent manager
    │   ├── MPGauges.h/.m         # Pre-baked ArcGauge, Sparkline, GradientBar, MemoryBreakdown CALayers
    │   ├── MPDashboardView.h/.m  # CleanMyMac dark glass Bento UI (Full + Compact + CPU/Mem/Settings drawers)
    │   ├── MPWidgetController.h/.m # Borderless non-activating NSPanel, occlusion tracking, smooth height anchoring
    │   └── main.m                # AppDelegate, NSStatusItem, lazy NSPopover, IOKit/Thermal/Mount event bridges
    └── scripts/
        └── build_v2.sh     # Clang -O3 -flto builder & zero-deletion safe installer
```
