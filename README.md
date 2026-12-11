# MacPulse v3.0 — 极速原生 macOS 系统监控 + Gemini Agentic 智能扫盘驾驶舱

受 CleanMyMac 顶部面板启发，核心架构为 **纯 C11 零分配遥测核心 + 纯 Objective-C AppKit / GPU CoreAnimation 界面**（零 SwiftUI、零 Combine、零 AttributeGraph、零 Metal 离屏着色器、零常驻子进程），集成了 **Claude & Codex 实时 AI 额度** 与经 Gemini 4 Carbon 评审重构的 **v3.0 Agentic 智能扫盘驾驶舱**（100% APFS 闭环账本、多轮只读侦察 Agent 黑盒外科拆解、治本处方与 SHA-256 校验安全搬移外接盘），二进制仅 **376 KB**，扫盘窗口关闭即释放内存。

## 核心性能跃迁（v2.0/v2.1 相对 v1.0，Apple M5 Pro / macOS 27.2 实测）
- **磁盘空间读取**：`16,448 µs` → **`2.55 µs`**（提速 **6,461×**，纯 C `statfs` + 事件驱动挂载监听）
- **完整遥测周期（含 4 块 APFS 卷）**：`16,505 µs` → **`5.91 µs`**（提速 **2,792×**）
- **单次遥测堆分配**：数千次对象分配 → **`0 blocks / 0 bytes`**（`malloc_zone_statistics` + 64B canary 实测零分配）
- **Top 5 进程采样（按需触发）**：`107,242 µs` (`/bin/ps`) → **`1,362 µs`**（纯 C `libproc`，提速 **78.7×**，零进程 fork）
- **实时网速读取**：`33.46 µs` (`getifaddrs`) → **`1.19 µs`**（`IFMIB_IFDATA` 真 64 位计数器，提速 **28.1×**）
- **峰值物理内存 Footprint**：`227.5 MB` → **`23.5 MB`（v2.0）/ `24.6 MB`（v2.1 含 AI 额度）**
- **常驻物理内存 Footprint**：`56.7 MB` → **`23.0 MB`（v2.0）/ `23.9 MB`（v2.1 含 AI 额度）**，`0 leaks`
- **遮挡/息屏 CPU 消耗**：彻底消除 v1 `argb32_shade_conic_RGB` 后台空转（45 分钟 110 秒 CPU → 遮挡时 **0.0% CPU / 0 次活跃采样**）

## 目录结构（严格零删除原则）
> 规范目录：`/Volumes/SN580X/coding/05-本机服务与工具/电脑组件`（旧路径 `/Volumes/SN580X/coding/电脑问题/MacPulse` 保留软链兼容）

- [v2/core/](file:///Volumes/SN580X/coding/05-本机服务与工具/电脑组件/v2/core/)：纯 C11 零分配遥测内核 (`mp_core.h` / `mp_core.c`)
- [v2/ui/](file:///Volumes/SN580X/coding/05-本机服务与工具/电脑组件/v2/ui/)：纯 Objective-C AppKit + CoreAnimation 界面（含 `MPSettings` / `MPGauges` / `MPQuotaMonitor` / `MPDiskScanWindowController` / `MPDashboardView` / `MPWidgetController` / `main.m`）
- [scanner/smart_disk_scan.py](file:///Volumes/SN580X/coding/05-本机服务与工具/电脑组件/scanner/smart_disk_scan.py)：Gemini AI 智能扫盘引擎（纯标准库、多进程 APFS 扫描、过滤 APFS CoW 克隆体虚高、本机 LaunchAgent/软链/核心应用硬护栏、支持 `scan` / `--drill` / `ask` / `report`）
- [v2/scripts/build_v2.sh](file:///Volumes/SN580X/coding/05-本机服务与工具/电脑组件/v2/scripts/build_v2.sh)：零删除安全编译与安装脚本（`-O3 -flto`，自动将 `smart_disk_scan.py` 打入 App Bundle Resources）
- [service/](file:///Volumes/SN580X/coding/05-本机服务与工具/电脑组件/service/)：本机服务定义与运维脚本（`com.giftedprofessor.macpulse.plist` + `macpulse-service.sh`）
- [docs/](file:///Volumes/SN580X/coding/05-本机服务与工具/电脑组件/docs/)：项目管理章程、架构设计、分阶段 Spec（WP1–WP4）、优化日志与完整基准报告
- [benchmarks/](file:///Volumes/SN580X/coding/05-本机服务与工具/电脑组件/benchmarks/)：v1/v2 可复现微基准测试与长时内存/泄漏压测脚本
- `Sources/` 与 `archive/MacPulse-v1.app`：完整保留的 v1 基线版本

## 本机服务与运行文件分布
| 角色 | 路径 | 说明 |
| :--- | :--- | :--- |
| 已安装应用本体 | `/Applications/MacPulse.app` | macOS App Bundle（`LSUIElement=true`，由 `build_v2.sh --install` 安装） |
| 开机自启 LaunchAgent | `~/Library/LaunchAgents/com.giftedprofessor.macpulse.plist` | 与仓库 `service/com.giftedprofessor.macpulse.plist` 同源；保持实体文件落在系统盘避免外接盘挂载竞态 |
| 用户偏好设置 | `~/Library/Preferences/com.giftedprofessor.macpulse.plist` | `defaults read com.giftedprofessor.macpulse` |
| AI 额度无密缓存 | `~/.claude/macpulse_quota_cache.json` | 仅存纯数值摘要（`0600` 权限，零 Token），并共享读写 `~/.claude/codex_rate_limits.json` |
| 运行日志 | `/tmp/macpulse.out.log` / `/tmp/macpulse.err.log` | LaunchAgent 标准输出与错误日志 |

## 构建、安装与服务管理
```bash
cd "/Volumes/SN580X/coding/05-本机服务与工具/电脑组件"

# 1. 查看运行状态 / 安装一致性 / LaunchAgent / 偏好 / 额度缓存
bash service/macpulse-service.sh status

# 2. 重新编译并安装到 /Applications/MacPulse.app 后自动启动
bash service/macpulse-service.sh build-install

# 3. 启停与 LaunchAgent 同步
bash service/macpulse-service.sh restart
bash service/macpulse-service.sh install-agent

# 4. 命令行独立运行 Gemini AI 智能扫盘（同样可在 MacPulse「存储空间」点 ✦ AI 扫盘）
python3 scanner/smart_disk_scan.py scan --volume / --model agy/gemini-4-hydrogen --md-out /tmp/macpulse_scan.md
python3 scanner/smart_disk_scan.py ask --question "桌面录屏和 AE 缓存怎么处理最稳？"
```

## 基准复测
```bash
# 1. C11 遥测延迟 + 零堆分配验证
clang -O3 -std=c11 -Wall -Wextra -Werror v2/core/mp_core.c benchmarks/bench_v2.c -o benchmarks/bench_v2
./benchmarks/bench_v2

# 2. 长时内存 / 物理占用 / 泄漏压测（默认 300 秒）
bash benchmarks/soak_audit.sh 180 15 v2
```
