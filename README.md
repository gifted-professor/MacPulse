# MacPulse v3.1 · macOS 系统监控与磁盘分析

MacPulse 用 C11 采集系统指标，以 Objective-C、AppKit 和 CoreAnimation 显示桌面组件、菜单栏和 AI 额度。磁盘分析支持本地离线规则与可选的 Gemini 分析。报告会分开列出已分配文件块、可用容量和未归因空间。APFS 共享块与快照会影响实际释放量。

## 本轮结果

本机 5,200 个文件样本，使用窗口优先选择的 Python 3.14.4。首次扫描加一次子目录查询从 39.01 ms 降至 14.39 ms。单独复用同一次扫描的子目录摘要耗时 0.905 µs。原生完整采样间隔 210 ms 时，中位数从 79.50 µs 变为 82.00 µs。完整文件内容校验比原先抽查 3 个文件耗时更多。

[30 个优化维度、实测范围和复测方法](docs/OPTIMIZATION_V31.md) · [原始分轮结果](benchmarks/optimization_v31.json)

```bash
# 本地测试、编译和签名检查，保留现有安装与运行进程
bash scripts/check.sh

# 只用本机规则扫描。默认会写入当前用户的扫盘缓存
python3 scanner/smart_disk_scan.py scan --volume / --model rules-only
```

离线模式不发起模型请求。选择在线分析时，模型会收到所选项目的路径、大小、最近更新时间和部分文件名等摘要。扫盘窗口中的历史快照只供查看，重新扫描后才可操作文件。外移会先对照完整路径清单，再逐个核对普通文件内容、登记台账，最后请求将原件移入废纸篓。需要自行确认副本符合用途后再决定是否清空废纸篓。

## 历史基准（v2.0/v2.1 相对 v1.0，Apple M5 Pro / macOS 27.2）

- **磁盘空间读取**：`16,448 µs` → **`2.55 µs`**（提速 **6,461×**，纯 C `statfs` + 事件驱动挂载监听）
- **完整遥测周期（含 4 块 APFS 卷）**：`16,505 µs` → **`5.91 µs`**（提速 **2,792×**）
- **单次遥测堆分配**：数千次对象分配 → **`0 blocks / 0 bytes`**（`malloc_zone_statistics` + 64B canary 实测零分配）
- **Top 5 进程采样（按需触发）**：`107,242 µs` (`/bin/ps`) → **`1,362 µs`**（纯 C `libproc`，提速 **78.7×**，零进程 fork）
- **实时网速读取**：`33.46 µs` (`getifaddrs`) → **`1.19 µs`**（`IFMIB_IFDATA` 真 64 位计数器，提速 **28.1×**）
- **峰值物理内存 Footprint**：`227.5 MB` → **`23.5 MB`（v2.0）/ `24.6 MB`（v2.1 含 AI 额度）**
- **常驻物理内存 Footprint**：`56.7 MB` → **`23.0 MB`（v2.0）/ `23.9 MB`（v2.1 含 AI 额度）**，`0 leaks`
- **遮挡/息屏 CPU 消耗**：彻底消除 v1 `argb32_shade_conic_RGB` 后台空转（45 分钟 110 秒 CPU → 遮挡时 **0.0% CPU / 0 次活跃采样**）

## 目录结构

- [v2/core/](v2/core/)：纯 C11 零分配遥测内核 (`mp_core.h` / `mp_core.c`)
- [v2/ui/](v2/ui/)：纯 Objective-C AppKit + CoreAnimation 界面（含 `MPSettings` / `MPGauges` / `MPQuotaMonitor` / `MPDiskScanWindowController` / `MPDashboardView` / `MPWidgetController` / `main.m`）
- [scanner/smart_disk_scan.py](scanner/smart_disk_scan.py)：Gemini AI 智能扫盘引擎（纯标准库、多进程 APFS 扫描、跳过已知签名克隆目录、跨进程硬链接去重、本机 LaunchAgent/软链/核心应用硬护栏、支持 `scan` / `--drill` / `ask` / `report`）
- [v2/scripts/build_v2.sh](v2/scripts/build_v2.sh)：零删除安全编译与安装脚本（`-O3 -flto`，检查并打包全部扫描模块）
- [service/](service/)：本机服务定义与运维脚本（`com.giftedprofessor.macpulse.plist` + `macpulse-service.sh`）
- [docs/](docs/)：项目管理章程、架构设计、分阶段 Spec（WP1–WP4）、优化日志与完整基准报告
- [benchmarks/](benchmarks/)：v1/v2 可复现微基准测试与长时内存/泄漏压测脚本
- [Sources/](Sources/) 包含 v1 基线源码。全新检出时，构建脚本会用 [图标源码](scripts/generate_icon.swift) 生成应用图标。

## 本机服务与运行文件分布
| 角色 | 路径 | 说明 |
| :--- | :--- | :--- |
| 已安装应用本体 | `/Applications/MacPulse.app` | macOS App Bundle（`LSUIElement=true`，由 `build_v2.sh --install` 安装） |
| 开机自启 LaunchAgent | `~/Library/LaunchAgents/com.giftedprofessor.macpulse.plist` | 与仓库 `service/com.giftedprofessor.macpulse.plist` 同源；保持实体文件落在系统盘避免外接盘挂载竞态 |
| 用户偏好设置 | `~/Library/Preferences/com.giftedprofessor.macpulse.plist` | `defaults read com.giftedprofessor.macpulse` |
| AI 额度无密缓存 | `~/.claude/macpulse_quota_cache.json` | 仅存纯数值摘要（`0600` 权限，零 Token），并共享读写 `~/.claude/codex_rate_limits.json` |
| 扫盘缓存与搬移台账 | `~/.cache/macpulse/` | 本地扫描快照和 `offload_ledger.json`。文件中包含项目路径 |
| 运行日志 | `/tmp/macpulse.out.log` / `/tmp/macpulse.err.log` | LaunchAgent 标准输出与错误日志 |

## 构建、安装与服务管理

需要 macOS 13 或更新版本、Xcode 命令行工具和 Python 3.9 或更新版本。在线模型需要另外提供本机服务。部分保护规则和外接卷示例沿用原开发机的路径，包括 `/Volumes/SN580X/coding` 及其一级项目。处理文件前请核对实际路径和目标卷。

```bash
# 在仓库根目录执行。仅构建时无需安装或启用后台服务
bash v2/scripts/build_v2.sh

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
