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
