# MacPulse v2.0 — 1000× Performance & Zero-Bloat Optimization Charter

**Start Timestamp**: 2026-12-09 23:28 CST  
**Workspace**: `/Volumes/SN580X/coding/05-本机服务与工具/电脑组件` (migrated from `/Volumes/SN580X/coding/电脑问题/MacPulse`, symlink preserved)  
**Safety Policy**: **STRICT ZERO-DELETION** — All v1 source files (`Sources/`) and v1 binary (`archive/MacPulse-v1.app`) are preserved untouched. All v2 engineering lives cleanly in `v2/`, `docs/`, and `benchmarks/`.

---

## 1. Forensically Measured v1 Baseline (Apple M5 Pro / macOS 27.2)

Measured live on PID `27616` after ~45 minutes runtime (`footprint`, `vmmap`, `heap`, `leaks`, `sample`, `benchmarks/bench_v1`):

| Metric | v1 SwiftUI Baseline | Root Cause Identified | v2 Target |
| :--- | ---: | :--- | ---: |
| **Physical Footprint (Steady)** | **56.7 MB** | SwiftUI + AttributeGraph + Combine + libswiftCore + CoreAnimation/Metal backing stores | **< 8–10 MB** (~6–10× reduction) |
| **Physical Footprint (Peak)** | **227.5 MB** | 60fps `AngularGradient` CPU conic rasterization + offscreen shadow buffers | **< 12–16 MB** (~15–20× reduction) |
| **RSS** | **140.2 MB** | 1,143 `__TEXT` dylib regions + Swift metadata + SwiftUI views | **< 25–35 MB** |
| **Live Malloc Nodes** | **122,154 nodes (18.8 MB)** | SwiftUI PropertyList, AttributeGraph, NSDictionary/CFString churn | **< 8,000 nodes** (>15× reduction) |
| **45-min Cumulative CPU** | **110.05 s (~2.44 s/min)** | `argb32_shade_conic_RGB` animating while window occluded (`onscreen: 0`) | **< 0.05 s/min** (>50×–1000× occluded) |
| **Volume Read Latency** | **16,448.02 µs** | `FileManager.mountedVolumeURLs` + `URL.resourceValues` IPC | **< 15 µs** (**>1,000× faster**) |
| **Top Processes Latency** | **107,241.64 µs** | Spawning `/bin/ps` + pipe + `Scanner` string parsing | **< 500 µs** (**>200× faster**, 0 forks) |
| **Full Telemetry Tick (+Vol)** | **16,505.56 µs** | Foundation + IOPS poll + `getifaddrs` + `host_processor_info` VM alloc | **< 16 µs** (**>1,000× faster**) |
| **Steady Tick (No Vol/Proc)** | **57.54 µs** | Per-core VM alloc + `getifaddrs` malloc + IOPS poll every tick | **< 10 µs** (**>5× faster**, **0 allocs**) |
| **Per-Tick Heap Allocations** | **~2,000+ allocs/tick** | Swift arrays, Foundation dicts, ObjC strings, SwiftUI diffing | **0 allocs/tick** in C core (**>1,000×**) |

---

## 2. Target Architecture: MacPulse v2.0 ("Zero-SwiftUI")

### Layer 1 — Pure C11 Zero-Allocation Telemetry Core (`v2/core/mp_core.h`, `v2/core/mp_core.c`)
- **Single fixed static/heap engine struct (`mp_engine_t`, < 64 KB)** — zero `malloc`/`free` during steady-state sampling.
- **CPU**: `host_statistics(HOST_CPU_LOAD_INFO)` (16-byte stack struct, 0 VM pages allocated!) + pre-resolved `{CTL_VM, VM_LOADAVG}` MIB.
- **Memory**: `host_statistics64(HOST_VM_INFO64)` + pre-resolved numeric MIBs (`sysctlnametomib` once at init) for `vm.swapusage`, `kern.memorystatus_vm_pressure_level`, `kern.memorystatus_level`.
- **Network**: `sysctl(NET_RT_IFLIST2)` into reusable buffer inside `mp_engine_t` reading native **64-bit** `ifi_ibytes`/`ifi_obytes` from `if_msghdr2` (zero `getifaddrs` linked-list churn, zero 32-bit wrap bugs).
- **Storage**: `getfsstat(..., MNT_NOWAIT)` on startup & mount/unmount events; steady-state refresh via direct `statfs()` + `getattrlist()` into fixed `mp_volume_t[16]` array (**~10 µs total**, **>1,000× faster** than `URLResourceValues`).
- **Top Processes**: Pure C `libproc` (`proc_listallpids` + `proc_pidinfo(PROC_PIDTASKINFO)` + fixed open-addressing hash table for CPU delta + `proc_name` ONLY for final Top 5 winners) — **zero `/bin/ps` subprocess forks**.
- **Event-Driven Static/Slow Metrics**: `kern.boottime`, `machdep.cpu.brand_string`, `hw.ncpu`, `hw.memsize`, `vm_kernel_page_size` cached ONCE at init; Battery via IOKit RunLoop notification (0 polling on desktop Macs); Thermal via `NSProcessInfoThermalStateDidChangeNotification`.

### Layer 2 — Pure Objective-C / AppKit + Direct CoreAnimation UI (`v2/ui/`)
- **ZERO SwiftUI, ZERO Combine, ZERO `libswiftCore`, ZERO `AttributeGraph`!**
- **100% Visual & Feature Parity** with CleanMyMac-inspired dark glass card:
  - Header health orb + ambient aura + mode pill + pin/compact/settings glass buttons
  - Side-by-side CPU & Memory arc gauges rendered via **pre-baked gradient image + GPU-driven `CAShapeLayer.strokeEnd`** (0 CPU conic shading!)
  - Direct `CAShapeLayer` smooth sparklines (CPU + Network) using fixed stack `CGPoint[32]` ring buffers
  - Multi-drive Storage rows (click to reveal in Finder) with dynamic amber/red warnings
  - Expandable CPU Top-5 drawer, Memory 4-color breakdown + Top-5 drawer, inline Settings drawer
  - Compact Mode toggle + Desktop/Floating placement toggle + 3 Glass Themes + Menu Bar live status + Lazy Popover + Right-click Menu + LaunchAgent auto-start
- **Occlusion-Aware Power Saving**: Suspends all UI layer commits when widget is occluded/hidden and popover is closed; dirty-checks C strings via `snprintf` + `memcmp` before allocating any `NSString`!

---

## 3. Workstream Division & Execution Plan

- **Architect, Profiler, Verifier & Project Manager**: Antigravity (benchmarks, kernel probes, code review, `vmmap`/`footprint`/`leaks`/`sample` audits, visual verification, sustained soak test)
- **Implementation Engineer**: `claude_local` (`claude-opus-5-5`, project `MacPulse-v2-Perf`, strict zero-deletion policy enforced in every task brief)

| Phase | Milestone | Verification Gate |
| :--- | :--- | :--- |
| **P1** | Baseline profiling & `claude_local` setup | `footprint`, `vmmap`, `heap`, `sample`, `bench_v1` recorded |
| **P2** | Project docs, git init, C syscall verification | `statfs`/`getattrlist`/`libproc`/`NET_RT_IFLIST2` verified accurate |
| **P3** | C11 Telemetry Core (`mp_core.c`) + unit & micro-benchmarks | Full tick < 20 µs (**>800–1000× vs v1**), 0 allocs/tick, exact data match |
| **P4** | Pure ObjC AppKit/CoreAnimation UI (`v2/ui/`) + v2 build script | Compiles cleanly with `-O3 -Wall -Wextra`, 0 Swift/SwiftUI dylibs |
| **P5** | Visual parity & interaction audit | Screenshots of Full, Compact, CPU/Mem/Settings drawers verified |
| **P6** | Deep profiling (`footprint`, `vmmap`, `heap`, `leaks`, `sample`) + Pass 2 tuning | Footprint < 10–12 MB, 0 leaks, 0.0% idle/occluded CPU |
| **P7** | Sustained multi-minute soak test & final report | Zero memory drift across continuous soak + final `BENCHMARKS.md` |
