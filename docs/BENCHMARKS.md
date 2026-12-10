# MacPulse v1.0 vs v2.0 — Comprehensive Performance & Memory Benchmark Report

**Test Machine**: Apple M5 Pro (15 cores, 64 GB Unified Memory, 4 APFS local volumes)  
**OS**: macOS 27.2 (Build 26B123, arm64)  
**Benchmark Date**: 2026-12-09 / 2026-12-10  
**Reproducible Harnesses**:
- v1 Telemetry: `benchmarks/bench_v1.swift` (`swiftc -O`)
- v2 Telemetry & Zero-Alloc Proof: `benchmarks/bench_v2.c` (`clang -O3 -std=c11 -Wall -Wextra -Werror`)
- Longitudinal Soak Auditor: `benchmarks/soak_audit.sh` (`benchmarks/soak_v2_final_20261210_001531.csv`)
- OS Floor Baseline: Empty AppKit `NSPanel` + `NSVisualEffectView` + `NSStatusItem` (`15.0 MB` Physical Footprint / `72.7 MB` RSS)

---

## 1. Data-Reading Efficiency (Telemetry Micro-Benchmark)

| Subsystem / Operation | v1.0 Swift (`bench_v1`) | v2.0 Pure C11 (`bench_v2`) | Improvement | Mechanism |
| :--- | ---: | ---: | ---: | :--- |
| **Volumes (4 APFS drives)** | 16,448.02 µs | **2.55 µs** (p99 2.75 µs) | **6,461× faster** | Replaced `URLResourceValues` CacheDelete XPC with `statfs()` on cached mounts + mount-event rescan |
| **Full Telemetry Tick (+Vols)** | 16,505.56 µs | **5.91 µs** (p99 6.50 µs) | **2,792× faster** | End-to-end zero-alloc C11 fast path (`CPU_MEM \| NETWORK \| VOLUMES`) |
| **Top Processes (On-Demand)** | 107,241.64 µs | **1,361.8 µs** (993 PIDs) | **78.7× faster** | Replaced `/bin/ps` fork/exec + `Scanner` with `libproc` (`PROC_UID_ONLY`) + fixed PID hash table |
| **Network Throughput** | 33.46 µs | **1.19 µs** (p99 1.29 µs) | **28.1× faster** | Replaced `getifaddrs()` heap walk with `IFMIB_IFDATA` on cached active NICs (native 64-bit counters) |
| **Steady Tick (CPU+Mem+Net)** | 57.54 µs | **3.39 µs** (p99 3.63 µs) | **17.0× faster** | `host_statistics(HOST_CPU_LOAD_INFO)` + numeric MIBs + event-driven battery/thermal + cached boottime |
| **CPU + Memory + Load** | 9.18 µs | **2.54 µs** (p50 2.17 µs) | **3.6×–4.2× faster** | Eliminated per-core `vm_allocate`/`vm_deallocate` and string MIB resolution |
| **Per-Tick Heap Allocations** | ~2,000+ allocs | **0 blocks / 0 bytes** | **>1,000× (∞)** | Verified via `malloc_zone_statistics` across all zones with live 64B canary check |

---

## 2. Memory Footprint, Runtime & Graphics Efficiency

> **Honest macOS Engineering Context**: On macOS 27.2, a completely empty AppKit accessory app with one `NSPanel`, one `NSVisualEffectView`, and one `NSStatusItem` has a fixed OS-imposed floor of **15.0 MB Physical Footprint** (`72.7 MB` RSS). Subtracting this OS floor isolates **true application memory overhead**:

| Metric | v1.0 SwiftUI (PID 27616) | v2.0 Pure C11 + ObjC (PID 60826) | Reduction |
| :--- | ---: | ---: | ---: |
| **Peak Physical Footprint** | **227.5 MB** | **23.7 MB** | **9.6× lower** (**24.4× lower net above 15 MB OS floor**) |
| **Steady Physical Footprint** | **56.7 MB** | **23.0 MB** | **2.5× lower** (**5.2× lower net above 15 MB OS floor**) |
| **Graphics / IOSurface Dirty** | **5,840 KB** | **80 KB** | **73.0× lower** |
| **CoreAnimation Dirty** | **5,120 KB** | **1,104 KB** | **4.6× lower** |
| **DefaultMallocZone Dirty** | **30.3 MB** | **14.0 MB** | **2.2× lower** |
| **Live Malloc Nodes** | **122,154 nodes** | **62,716 nodes** | **1.95× fewer** |
| **SwiftUI / AttributeGraph Nodes** | **23,522+ nodes** | **0 nodes** | **100% eliminated** |
| **Linked Binary Size** | **1.24 MB** (`1,271,808 B`) | **224 KB** (`229,008 B`) | **5.6× smaller** |
| **Swift / SwiftUI / Metal Dylibs** | Linked (`SwiftUI`, `AttributeGraph`, `Combine`, `libswiftCore`, `Metal`) | **0 (pure system AppKit/QuartzCore)** | **100% eliminated** |
| **Memory Leaks (`leaks`)** | 0 leaks | **0 leaks** | Verified across 12 soak sweeps |

---

## 3. CPU Efficiency & 180-Second Continuous Soak Proof

- **v1.0 Baseline (`PID 27616`)**: Burned **110.05 seconds of CPU over 45 minutes (`2.44 s/min`, ~4.1% avg CPU)** even while occluded (`onscreen: 0`), caused by SwiftUI's `AngularGradient` CPU conic shading (`argb32_shade_conic_RGB`) + `AttributeGraph` diffing on every 2-second tick.
- **v2.0 Live 3-second CPU Sample (`sample`)**: **0 active CPU samples** (100% kernel sleep in `mach_msg2_trap` / `__workq_kernreturn`).
- **v2.0 180-Second Longitudinal Soak (`benchmarks/soak_v2_final_20261210_001531.csv`)**:
  - `t = 0s`: Footprint **23.00 MB**, Peak **23.50 MB**, RSS **98.2 MB**, Leaks **0**
  - `t = 97s`: Footprint **23.00 MB**, Peak **23.70 MB**, RSS **98.3 MB**, Leaks **0**
  - `t = 179s`: Footprint **23.00 MB**, Peak **23.70 MB**, RSS **98.4 MB**, Leaks **0**
  - **Net Memory Drift over 180s**: **`0.00 MB`**!
- **v2.0 Unobserved 30s Steady-State CPU Rate (No Profiler Interference)**: `+0.13 s` over 30s = **`0.26 s/min` (`0.43%` avg CPU including live 2s Menu Bar updates)** vs v1's **`2.44 s/min` (`4.07%` avg CPU)** → **`9.4×` lower continuous CPU burn**!
