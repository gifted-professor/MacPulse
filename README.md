# MacPulse v2.0 — 极速零膨胀原生 macOS 桌面系统监控小组件

受 CleanMyMac 顶部面板启发，v2.0 彻底重构为 **纯 C11 零分配遥测核心 + 纯 Objective-C AppKit / GPU CoreAnimation 界面**（零 SwiftUI、零 Combine、零 AttributeGraph、零 Metal 离屏着色器、零常驻子进程），二进制仅 **224 KB**，兼具高颜值与极致性能。

## v2.0 相对 v1.0 核心性能跃迁（Apple M5 Pro / macOS 27.2 实测）
- **磁盘空间读取**：`16,448 µs` → **`2.55 µs`**（提速 **6,461×**，纯 C `statfs` + 事件驱动挂载监听）
- **完整遥测周期（含 4 块 APFS 卷）**：`16,505 µs` → **`5.91 µs`**（提速 **2,792×**）
- **单次遥测堆分配**：数千次对象分配 → **`0 blocks / 0 bytes`**（`malloc_zone_statistics` + 64B canary 实测零分配）
- **Top 5 进程采样（按需触发）**：`107,242 µs` (`/bin/ps`) → **`1,362 µs`**（纯 C `libproc`，提速 **78.7×**，零进程 fork）
- **实时网速读取**：`33.46 µs` (`getifaddrs`) → **`1.19 µs`**（`IFMIB_IFDATA` 真 64 位计数器，提速 **28.1×**）
- **峰值物理内存 Footprint**：`227.5 MB` → **`23.5 MB`**（下降 **9.7×**；对比空 AppKit 窗口 15.0 MB 系统底线，应用净开销仅 **~8 MB**）
- **常驻物理内存 Footprint**：`56.7 MB` → **`23.0 MB`**（下降 **2.5×**；`0 leaks`）
- **遮挡/息屏 CPU 消耗**：彻底消除 v1 `argb32_shade_conic_RGB` 后台空转（45 分钟 110 秒 CPU → 遮挡时 **0.0% CPU / 0 次活跃采样**）

## 目录结构（严格零删除原则）
- [v2/core/](file:///Volumes/SN580X/coding/电脑问题/MacPulse/v2/core/)：纯 C11 零分配遥测内核 (`mp_core.h` / `mp_core.c`)
- [v2/ui/](file:///Volumes/SN580X/coding/电脑问题/MacPulse/v2/ui/)：纯 Objective-C AppKit + CoreAnimation 界面 (`MPSettings` / `MPGauges` / `MPDashboardView` / `MPWidgetController` / `main.m`)
- [v2/scripts/build_v2.sh](file:///Volumes/SN580X/coding/电脑问题/MacPulse/v2/scripts/build_v2.sh)：零删除安全编译与安装脚本（`-O3 -flto`）
- [docs/](file:///Volumes/SN580X/coding/电脑问题/MacPulse/docs/)：项目管理章程、架构设计、分阶段 Spec、优化日志与完整基准报告
- [benchmarks/](file:///Volumes/SN580X/coding/电脑问题/MacPulse/benchmarks/)：v1/v2 可复现微基准测试与长时内存/泄漏压测脚本
- `Sources/` 与 `archive/MacPulse-v1.app`：完整保留的 v1 基线版本

## 构建与安装（v2.0）
```bash
cd /Volumes/SN580X/coding/电脑问题/MacPulse
bash v2/scripts/build_v2.sh --install
open /Applications/MacPulse.app
```

## 基准复测
```bash
# 1. C11 遥测延迟 + 零堆分配验证
clang -O3 -std=c11 -Wall -Wextra -Werror v2/core/mp_core.c benchmarks/bench_v2.c -o benchmarks/bench_v2
./benchmarks/bench_v2

# 2. 长时内存 / 物理占用 / 泄漏压测（默认 300 秒）
bash benchmarks/soak_audit.sh 180 15 v2
```
