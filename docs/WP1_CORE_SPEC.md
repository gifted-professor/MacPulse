# Work Package 1 (WP1): Pure C11 Zero-Allocation Telemetry Core (`v2/core/`) + Benchmark (`benchmarks/bench_v2.c`)

**Owner**: Claude Code Local Execution Engineer  
**Reviewer / Verifier**: Antigravity Architect  
**STRICT SAFETY RULE**: **NEVER DELETE ANY FILES** (`rm` / `unlink` / `git clean` strictly forbidden). Do NOT modify `Sources/`, `scripts/`, or `archive/`. Only create/edit files inside `v2/core/` and `benchmarks/`.

---

## Deliverables
1. `v2/core/mp_core.h` — Clean C11 header defining all structs, enums, bitmask flags, and public functions.
2. `v2/core/mp_core.c` — Pure C11 implementation (compiled cleanly with `clang -O3 -std=c11 -Wall -Wextra -Werror`) with **ZERO `malloc`/`free` during steady-state `mp_tick()`**.
3. `benchmarks/bench_v2.c` — Standalone C11 micro-benchmark + correctness + malloc-interposition zero-allocation verifier comparing against v1 baseline numbers.

---

## Exact Technical Requirements

### 1. Data Structures (`mp_core.h`)
- Constants:
  - `MP_CPU_HIST_LEN = 32`
  - `MP_NET_HIST_LEN = 28`
  - `MP_MAX_VOLUMES = 16`
  - `MP_MAX_NICS = 16`
  - `MP_TOP_PROCS = 5`
  - `MP_PID_TABLE_CAP = 4096` (power of 2, open-addressing hash table for O(1) PID CPU delta tracking)
- Flags for `mp_tick(mp_engine_t *e, uint32_t flags)`:
  - `MP_SAMPLE_CPU_MEM   = (1u << 0)`
  - `MP_SAMPLE_NETWORK   = (1u << 1)`
  - `MP_SAMPLE_VOLUMES   = (1u << 2)`
  - `MP_SAMPLE_MOUNTLIST = (1u << 3)`
  - `MP_SAMPLE_NICLIST   = (1u << 4)`
  - `MP_SAMPLE_PROCS     = (1u << 5)`
- Types:
  - `mp_health_level_t`: `MP_HEALTH_GOOD = 0`, `MP_HEALTH_CAUTION = 1`, `MP_HEALTH_CRITICAL = 2`
  - `mp_pressure_t`: `MP_PRESSURE_NORMAL = 1`, `MP_PRESSURE_WARNING = 2`, `MP_PRESSURE_CRITICAL = 4`
  - `mp_thermal_t`: `MP_THERMAL_NOMINAL = 0`, `MP_THERMAL_FAIR = 1`, `MP_THERMAL_SERIOUS = 2`, `MP_THERMAL_CRITICAL = 3`
  - `mp_cpu_t`: `total_pct`, `user_pct`, `system_pct`, `idle_pct`, `load_1m`, `load_5m`, `load_15m`, `uint32_t core_count`, `char chip_name[64]`, ring buffer `float history[MP_CPU_HIST_LEN]`, `uint8_t hist_head`, `uint8_t hist_count`.
  - `mp_memory_t`: `uint64_t total_bytes`, `used_bytes`, `app_bytes`, `wired_bytes`, `compressed_bytes`, `cached_bytes`, `free_bytes`, `swap_used_bytes`, `swap_total_bytes`, `mp_pressure_t pressure`, `int32_t headroom_pct`, `float used_pct`.
  - `mp_volume_t`: `char name[128]`, `char path[256]`, `bool is_internal`, `bool is_system_root`, `int64_t total_bytes`, `int64_t available_bytes`, `int64_t purgeable_bytes`, `float used_pct`, `mp_health_level_t status`.
  - `mp_network_t`: `double rx_bps`, `double tx_bps`, `char iface_label[32]`, ring buffers `float rx_history[MP_NET_HIST_LEN]`, `float tx_history[MP_NET_HIST_LEN]`, `uint8_t hist_head`, `uint8_t hist_count`.
  - `mp_battery_t`: `bool present`, `int32_t percent`, `bool charging`, `bool plugged_in`, `int32_t time_remaining_min`.
  - `mp_proc_t`: `pid_t pid`, `char name[64]`, `float cpu_pct`, `uint64_t mem_bytes`.
  - `mp_health_t`: `mp_health_level_t level`, `char title[64]`, `char detail[128]`.

### 2. Zero-Allocation Fast Paths (`mp_core.c`)
- **`mp_engine_init(mp_engine_t *e)`**:
  - `memset(e, 0, sizeof(*e))`
  - Cache `host_port = mach_host_self()`
  - Cache `mach_timebase_info(&e->timebase)`
  - Cache `page_size` via `host_page_size`
  - Cache `total_ram_bytes` via `CTL_HW / HW_MEMSIZE`
  - Cache `core_count` via `CTL_HW / HW_NCPU`
  - Cache `chip_name` via `machdep.cpu.brand_string`
  - Pre-resolve numeric MIBs via `sysctlnametomib`:
    - `vm.swapusage`
    - `kern.memorystatus_vm_pressure_level`
    - `kern.memorystatus_level`
  - Prime CPU baseline, NIC list + baseline, mount list + volumes!
- **CPU + Load (`MP_SAMPLE_CPU_MEM`)**:
  - `host_statistics(e->host_port, HOST_CPU_LOAD_INFO, ...)` — 16-byte stack struct, 0 VM allocations!
  - Compute delta `user`, `system`, `idle`, `nice` using unsigned wrapping subtraction (`uint32_t`).
  - Push `total_pct` into circular ring buffer `history[hist_head]` (0 `memmove`!).
  - Load average via `sysctl({CTL_VM, VM_LOADAVG}, 2, &la, ...)` -> `fscale`.
  - Uptime uses `CLOCK_MONOTONIC` in v3.1. CPU and network deltas are coalesced for 200 ms.
- **Memory (`MP_SAMPLE_CPU_MEM`)**:
  - `host_statistics64(e->host_port, HOST_VM_INFO64, ...)` matching Activity Monitor exact formula:
    - `app_bytes = (internal > purgeable ? internal - purgeable : 0) * page_size`
    - `wired_bytes = wire_count * page_size`
    - `compressed_bytes = compressor_page_count * page_size`
    - `cached_bytes = (external_page_count + purgeable_count) * page_size`
    - `free_bytes = free_count * page_size` in v3.1. The kernel includes speculative pages in this count.
    - `used_bytes = min(total_ram, app + wired + compressed)`
  - Swap, pressure, headroom via pre-resolved numeric MIB `sysctl()`.
- **Network (`MP_SAMPLE_NICLIST` & `MP_SAMPLE_NETWORK`)**:
  - `MP_SAMPLE_NICLIST`: Scan `IFMIB_IFCOUNT` via `{CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, i, IFDATA_GENERAL}` to cache all active `en*` NIC indices where `(IFF_UP | IFF_RUNNING)` and traffic > 0 (fallback to all up/running `en*` if 0 bytes yet).
  - `MP_SAMPLE_NETWORK`: Query ONLY cached `nic_indices[0..nic_count-1]` via `IFMIB_IFDATA` (~0.9 µs total, native 64-bit `ifi_ibytes`/`ifi_obytes`!). Compute `rx_bps` and `tx_bps` using `clock_gettime_nsec_np(CLOCK_UPTIME_RAW)` delta! Push into circular ring buffers.
- **Storage (`MP_SAMPLE_MOUNTLIST` & `MP_SAMPLE_VOLUMES`)**:
  - `MP_SAMPLE_MOUNTLIST`: `getfsstat(mounts, sizeof(mounts), MNT_NOWAIT)` into stack array (`struct statfs mounts[32]`). Keep volumes where `(f_flags & MNT_LOCAL)` and `!(f_flags & MNT_DONTBROWSE)` and `!( (f_flags & MNT_RDONLY) && strcmp(path, "/") != 0 )`. Read display name via `getattrlist` (`ATTR_VOL_INFO | ATTR_VOL_SIZE | ATTR_VOL_SPACEFREE | ATTR_VOL_SPACEAVAIL | ATTR_VOL_NAME` — remember macOS bit order: `length, size, free_space, avail_space, name_ref, name_buf` and use `memcpy` to avoid arm64 unaligned access!). Ignore volumes < 1 GB. Sort: system root `/` first, then internal, then total_bytes descending, then name ascending. Preserve existing `purgeable_bytes` for matching paths.
  - `MP_SAMPLE_VOLUMES`: Fast hot loop calling `statfs(vol->path, &sf)` on each cached volume (~2.7 µs total!). Update `total_bytes = (int64_t)sf.f_blocks * sf.f_bsize`, `available_bytes = (int64_t)sf.f_bavail * sf.f_bsize`, `used_pct`, and `status` using exact v1 thresholds:
    - System root: `< 25 GB` or `>= 93%` -> critical; `< 55 GB` or `>= 86%` -> caution; else good.
    - External: `< 15 GB` or `>= 95%` -> critical; `< 40 GB` or `>= 88%` -> caution; else good.
- **Top Processes (`MP_SAMPLE_PROCS`, On-Demand)**:
  - `proc_listpids(PROC_UID_ONLY, getuid(), e->pid_buf, sizeof(e->pid_buf))` (no `malloc`, uses `e->pid_buf[4096]`).
  - Increment `e->pid_gen++`. Measure `now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)`.
  - For each valid PID, call `proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &pti, sizeof(pti))`.
  - Compute total CPU ticks `tot = pti.pti_total_user + pti.pti_total_system`. Look up/insert `pid` in `e->pid_table[MP_PID_TABLE_CAP]` (open addressing with linear probing, slot reusable if `slot.gen != e->pid_gen && slot.gen != e->pid_gen - 1`). If seen on previous generation (`slot.gen == prev_gen`) and `dt_ns > 0`, compute `delta_ns = (tot - slot.last_cpu) * numer / denom`, `cpu_pct = 100.0 * delta_ns / dt_ns`.
  - Maintain inline Top-5 CPU & Top-5 Memory insertion arrays during the scan (0 sorting, 0 allocations).
  - After scan, call `proc_name(pid, item.name, sizeof(item.name))` ONLY for the winning <= 10 PIDs (fallback to `proc_pidpath` basename if `proc_name` empty).
- **Health Summary & C Formatters**:
  - `mp_compute_health(const mp_engine_t *e, mp_health_t *out)` — exact same priority & Chinese messages as v1 (`主盘空间不足`, `主盘空间偏紧`, `内存非常紧张`, `内存占用偏高`, `Swap 交换偏高`, `CPU 满载运行`, `CPU 负载较高`, `设备温度过高`, `设备温度偏高`, `运行流畅`).
  - Zero-alloc stack formatters:
    - `int mp_fmt_disk_bytes(int64_t bytes, char *buf, size_t cap);` (decimal GB/TB matching Finder)
    - `int mp_fmt_mem_gb(uint64_t bytes, bool compact, char *buf, size_t cap);` (binary GiB/MiB matching Activity Monitor)
    - `int mp_fmt_mem_total_short(uint64_t bytes, char *buf, size_t cap);`
    - `int mp_fmt_speed(double bps, char *buf, size_t cap);`
    - `int mp_fmt_uptime(int64_t seconds, char *buf, size_t cap);`
  - Ring buffer helper: `float mp_ring_at(const float *buf, uint8_t len, uint8_t head, uint8_t count, uint8_t index);`

### 3. Benchmark & Verification (`benchmarks/bench_v2.c`)
- Compile cleanly with `clang -O3 -std=c11 -Wall -Wextra -Werror v2/core/mp_core.c benchmarks/bench_v2.c -o benchmarks/bench_v2`
- Verify:
  1. Print live parsed values (chip, cores, CPU %, load, RAM App/Wired/Compressed/Cached/Swap/Pressure, all 4 Volumes, Net RX/TX, Health summary, Top-5 CPU & Top-5 Mem processes).
  2. Benchmark average µs over 1,000 iterations for:
     - `CPU + Memory + Load` (`MP_SAMPLE_CPU_MEM`)
     - `Network` (`MP_SAMPLE_NETWORK`)
     - `Volumes` (`MP_SAMPLE_VOLUMES`)
     - `Steady Tick` (`CPU_MEM | NETWORK`)
     - `Full Tick (+Volumes)` (`CPU_MEM | NETWORK | VOLUMES`)
     - `Top Processes` (`MP_SAMPLE_PROCS`, 20 iterations)
  3. Verify `0` heap allocations during `mp_tick` steady + full ticks using `malloc_zone_statistics(NULL, &before/after)` (`stats.blocks_in_use` & `stats.size_in_use` delta == 0)!
  4. Print speedup multipliers vs v1 baseline (`57.54 µs` steady, `16,505.56 µs` full, `16,448.02 µs` volumes, `107,241.64 µs` procs).
