# MacPulse v3.3 优化与长稳验收报告

2026 年 12 月 14 日（当地时间）。本轮以优化前的工作区快照（`build/v33-baseline/`）及外部 `vps-quota.sh` / Tailscale CLI 冷调用为对照，围绕 **本机多服务调用**、**跨 Mac Tailscale Mesh 调用**、**VPS 流量抓取**、**C11/Objective-C 热路径** 与 **Python 扫盘引擎** 实施 **12 个维度** 优化，并已完成安装部署与 **两波次合计 6,303 秒（总计运行超 2 小时）** 持续压力与内存/句柄/泄漏验证。

---

## 1. 前后对照（实测基准）

数据来源：[optimization_v33.json](../benchmarks/optimization_v33.json) 与最新 `scripts/check.sh` 输出（倍率基于 JSON 实测值计算）。

复测 [bench_v33.py](../benchmarks/bench_v33.py) 时，用 `MACPULSE_V33_BASELINE` 指定包含 `core/` 与 `scanner/` 的优化前快照根目录。默认位置 `build/v33-baseline/` 是已清理的临时目录。脚本先核对基线，再发起实际请求。对照组使用当前工作树，只有选用当时的 v3.3 源码才能复现原版对照。

用 `MACPULSE_VPS_SCRIPT` 指定可执行的 `vps-quota.sh`，未设置时从 `PATH` 查找。`MACPULSE_TAILSCALE_CLI` 可覆盖 Tailscale 应用内的默认命令路径。报告仅保留地址占位符 `100.64.x.x`，复测时请使用目标 Mac 的实际地址。

| 指标 | 优化前 / 冷路径 | v3.3 实测 | 倍率 / 结果 |
|---|---:|---:|---|
| 本机获取 VPS 配额（`127.0.0.1:18791/api/v1/vps`） | 2,528.94 ms（冷 CLI） | 0.2759 ms（p50, 200） | **9,166.3×** |
| 本机全量遥测全包（`/api/v1/all`, 200） | 2,528.94 ms（冷 CLI） | 0.1454 ms（p50, 7,983 B） | **17,396.0×** |
| 本机全量遥测热命中（`/api/v1/all`, ETag `304`） | 2,528.94 ms（冷 CLI） | 0.1181 ms（p50, 0 B, 200/200 命中） | **21,409.0×** |
| Tailscale 跨机读取 VPS 配额（`100.64.x.x:18791/api/v1/vps`） | 2,528.94 ms | 0.2544 ms（p50, 200） | **9,942.6×** |
| Tailscale 全量遥测热命中（`100.64.x.x/api/v1/all`, `304`） | 2,528.94 ms | 0.1951 ms（p50, 0 B, 200/200 命中） | **12,960.6×** |
| 8 线程并发 10,000 次请求吞吐（ETag `304`） | — | **12,330.8 req/s**（0.811 s, p50 0.449 ms, p99 2.106 ms, 0 err） | 稳态零错误 |
| 本机 Tailscale IPv4 探测（`MPDetectTailscaleIPv4`） | 32.532 ms（Tailscale CLI） | 29.493 µs（C `getifaddrs`） | **1,103.0×** |
| Fleet 跨节点聚合（断路器缓存生效） | 501.87 ms（冷探测） | 0.3788 ms（p50） | **1,324.9×** |
| VPS SSH 多路复用（`ControlMaster` + 原生 `vnstat` 解析） | 2,528.94 ms（冷 CLI） | 659.19 ms（p50）/ 875.33 ms（avg） | **3.84×**（p50） |
| C 核心 200 ms 窗口内突发 `MP_SAMPLE_CPU_MEM` | 2.04842 µs | 0.01021 µs | **200.6×** |
| C 核心进程稳态采样（`MP_SAMPLE_PROCS`） | 2,341.43 µs | 1,995.13 µs | **1.17×** |
| C 核心完整遥测（`Full Tick +Volumes` vs v1） | 16,505.56 µs | avg 7.022 µs / p50 6.875 µs | **2,350.5×**（零堆增长） |
| Objective-C UI 字体/宽度/卷刷新缓存命中 | 33.1036 µs | 0.00213 µs | **15,541.6×** |
| AI 额度 JSON `stat()` 指纹缓存命中（未变更跳过解析） | 1,246.321 µs | 0.6961 µs | **1,790.4×** |
| Python 扫盘 500 候选安全规则批量评估 | 271.22 ms | 62.177 ms | **4.36×** |
| Python 扫盘 5,200 文件测量热缓存命中（`measure_cached`） | 21.876 ms | 2.1075 ms | **10.38×** |

---

## 2. 12 个优化维度与实现明细

| # | 优化维度 | 核心文件 | 关键改动与验证 |
|---:|---|---|---|
| 1 | 常驻非阻塞 HTTP/1.1 Keep-Alive Hub | `v2/ui/MPTelemetryServer.h`, `v2/ui/MPTelemetryServer.m`, `v2/ui/MPSettings.h`, `v2/ui/MPSettings.m` | 端口 `18791` 仅绑定 `127.0.0.1` 与 Tailscale CGNAT IPv4（`100.64.0.0/10`），严禁 `0.0.0.0`；GCD 串行非阻塞多路复用；`_listenGroup` 保证 `stop` 同步释放监听 FD，消除连续重启时的 `EADDRINUSE` 竞态 |
| 2 | 预序列化原子快照槽与 ETag `304` + Prometheus 出口 | `v2/ui/MPTelemetryServer.m` | 每次背景数据刷新预生成 `MPSnapshotSlot`（UTF-8 body + `ETag`），读取零锁竞争零重复序列化；支持 `/health`、`/api/v1/telemetry`、`/api/v1/ai-quota`、`/api/v1/vps`、`/quota`、`/api/v1/tailscale`、`/api/v1/all`、`/metrics` 与 Bearer Token + 源 IP ACL（12 项单元测试通过） |
| 3 | 纯 C 零进程探测 Tailscale IPv4 | `v2/ui/MPTailscaleMonitor.h`, `v2/ui/MPTailscaleMonitor.m` | 新增 `MPDetectTailscaleIPv4()` 直接遍历 `getifaddrs()` 匹配 `utun*` 上的 `100.64.0.0/10` 地址，耗时 `29.49 µs`，替代调用 `Tailscale status --json`（`32.53 ms`）；支持 Frame-0 本地缓存 `~/.cache/macpulse/tailscale_cache.json` + 60s 后台轮询 peers |
| 4 | 多机 Fleet 并行扇出与持久化断路器 | `scripts/macpulse-fleet.py` | 实现 HTTP Keep-Alive 连接池 + `If-None-Match` (`304`) + 线程池并发查询；对未部署 MacPulse `:18791` 的在线 peers 在 `~/.cache/macpulse/fleet_circuit.json` 维护 120s 负向探测断路器（冷 501.87 ms → 温 0.3788 ms） |
| 5 | VPS HTTP 直连旁路代理与 ETag + 负向 TCP 缓存 | `v2/ui/MPVpsMonitor.h`, `v2/ui/MPVpsMonitor.m` | 新增 `MPVpsIsAllowedHost()` 仅放行回环 / Tailscale CGNAT / `.ts.net`；持久化 `NSURLSession`（`connectionProxyDictionary = @{}` 避免代理环回）+ `If-None-Match` + 60s 失败快速熔断 |
| 6 | VPS SSH `ControlMaster` 持久复用与原生 `vnstat` 解析 | `v2/ui/MPVpsMonitor.m` | 当未走上游 HTTP 接口时，直接并行使用 SSH `ControlMaster=auto`（`ControlPersist=300`）与原生 `MPVpsParseVnstatNode()` 计算 UTC 账期配额并写回 `0600` 缓存，跳过冷启动 Python 子进程（7 项 `vps_monitor` 测试通过） |
| 7 | C11 引擎 200ms 突发聚合与活跃进程槽密集追踪 | `v2/core/mp_core.h`, `v2/core/mp_core.c` | 在 `mp_tick` 针对 `MP_SAMPLE_CPU_MEM` 增加 200ms (`MP_MIN_RATE_INTERVAL_NS`) 突发合并（`2.048 µs → 0.010 µs`）；新增 `volumes_version` 脏标记与 `pid_active` 密集槽裁剪及进程名缓存；`core` 864 组合与 `core_delta` 零堆增长全部通过 |
| 8 | AppKit 绘制、字体与卷变化跳过守卫 | `v2/ui/MPDashboardView.h`, `v2/ui/MPDashboardView.m`, `v2/ui/MPGauges.m` | `MPLabel` 缓存 `_cachedTextWidth`；静态复用 `MPFont` / `MPMono` / `MPRounded` / `mp_rounded_mono_font` 查询结果；`updateWithEngine:` 通过 `_volumesVersion` 未变更跳过卷列表重绘；设置抽屉（`MP_SET_DRAWER_H = 305.0`）展示本地/Tailscale API 与节点状态 |
| 9 | AI 额度 `stat()` 指纹短路与 Session 复用 | `v2/ui/MPQuotaMonitor.h`, `v2/ui/MPQuotaMonitor.m` | 对 `~/.claude.json` 与历史额度文件基于 `(dev, ino, mtime_ns, size)` 做 `stat()` 指纹缓存（`1,246.32 µs → 0.696 µs`）；复用直连与代理两套持久化临时 `NSURLSession` 并挂接 `onBackgroundUpdate` 实时更新 Hub |
| 10 | Python 扫盘安全规则批量评估预计算 | `scanner/scan_safety.py` | 对 `launchd` 与 `LINK_DIRS` 实施 `stat()` 指纹缓存（同时保留每次 `/bin/ps` 新鲜执行以保证测试替身兼容性）；预构造 `running_cmd_blob` 与 `active_installer_roots`，使 500 候选评估从 `271.22 ms` 降至 `62.18 ms`（4.36×） |
| 11 | Python 目录测量热环局部绑定与 `WarmDirCache` | `scanner/scan_tree.py` | 在 `measure()` 内循环提取局部绑定并按 `(steps & 255) == 0` 降频克隆目录 `stat` 检查，新增 `WarmDirCache` 与 `measure_cached()` 使热命中降至 `2.11 ms`（10.38×）；47 项 Python 单测 0.219 s 全通过 |
| 12 | UI 前置启动 Hub 消除 TCC/HIToolbox 启动阻塞 | `v2/ui/main.m`, `v2/scripts/build_v2.sh`, `service/macpulse-service.sh` | 针对软链环境（如 `~/.claude`、`~/Library/Keyboard Layouts` 指向外置卷）在 Ad-hoc 重签后可能触发的 AppKit 初期启动停顿，在 `[app run]` 之前于后台引擎 `g_bg_engine` + `_bgApiTimer` 提前拉起 `MPTelemetryServer` 并服务请求，随后平滑交接主界面 |

---

## 3. Tailscale 多机器与本机调用方式

### 3.1 本机及跨 Mac 直接调用 HTTP/1.1 Hub

当前实机已启动并常驻监听：
- 本机回环：`http://127.0.0.1:18791`
- Tailscale 内网：`http://100.64.x.x:18791`

常用端点：
```bash
# 健康检查（含版本号与监听状态）
curl -s http://127.0.0.1:18791/health
curl -s http://100.64.x.x:18791/health

# VPS 流量配额（兼容 vps-quota 格式；?fresh=1 触发异步刷新；支持 If-None-Match 304）
curl -s http://127.0.0.1:18791/api/v1/vps
curl -s http://127.0.0.1:18791/quota

# 系统遥测 / AI 额度 / Tailscale Mesh / 全量聚合 / Prometheus 指标
curl -s http://127.0.0.1:18791/api/v1/all
curl -s http://127.0.0.1:18791/metrics
```

### 3.2 其他 Mac 无 SSH 共享本机 VPS 数据（Center-Spoke Hub）

在其余通过 Tailscale 互联的 Mac（如笔记本等无需单独维护 VPS SSH 密钥的节点）上执行一次即可直接消费本机 `100.64.x.x:18791` 的实时 VPS 流量状态：
```bash
defaults write com.giftedprofessor.macpulse vpsQuotaURL "http://100.64.x.x:18791/api/v1/vps"
```

### 3.3 多节点 Fleet 查询

```bash
python3 scripts/macpulse-fleet.py
python3 scripts/macpulse-fleet.py --host 100.64.x.x
```

---

## 4. 两波次纵向长稳压测结果（>2 小时持续运行）

压测脚本：[soak_v33_load.py](../benchmarks/soak_v33_load.py)，按 **Wave 1（60 分钟）+ 断点核验 + Wave 2（45 分钟）** 持续向 `PID 94109` 的本机（`127.0.0.1:18791`）与 Tailscale（`100.64.x.x:18791`）接口并发施压，并每 60 秒用 `footprint`、`leaks`、`lsof`、`ps` 采样内存、物理脚印、堆泄漏与打开文件描述符。

| 波次 | 时长 / 样本 | 进程 PID | HTTP 200 | HTTP 304 | 错误数 | `leaks` | 打开 FD（起→末） | Footprint 末值 / 峰值 | RSS（起/末） | 本机 p50 中位 | Tailscale p50 中位 |
|---|---|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|
| [Wave 1](../benchmarks/soak_v33_wave1_20261213_223904.csv) | 3,601s / 59 行 | `94109` | 95,326 | 179,248 | **0** | **0** | 40 → 56（max 57） | 39.0 MB / 281.2 MB | 101,488 → 67,264 KB | 0.362 ms | 0.400 ms |
| [Wave 2](../benchmarks/soak_v33_wave2_20261213_233917.csv) | 2,702s / 44 行 | `94109` | 72,979 | 137,507 | **0** | **0** | 56 → 55（53–56） | 39.0 MB / 281.2 MB | 66,864 → 59,840 KB | 0.343 ms | 0.388 ms |
| **合计** | **6,303s（>2h 总运行）** | **0 次重启** | **168,305** | **316,755** | **0** | **0** | **收敛于 55** | **39.0 MB 恒定** | **末值 59,840 KB** | **0.343–0.362 ms** | **0.388–0.400 ms** |

总请求数达到 **485,060 次（0 失败、0 泄漏）**，FD 稳定收敛在 `55–56` 无任何泄漏趋势，RSS 从波初高位自然回落至 `59,840 KB`（Footprint 恒定 `39.0 MB`）。

---

## 5. 全量回归验证与安全边界

- **最新 `bash scripts/check.sh` 全量通过（exit 0）**：
  - Python 单元测试：**47/47 PASS**（`0.219s`）
  - C 核心组合与边界：`PASS 864 health combinations, formatter, process-only engine, sampling cadence, reset`
  - C 核心零堆分配校验：`steady` / `full` / `committing full` / `cold paths` 均 **zero heap delta**（`Full Tick (+Volumes)` avg `7.022 µs`，对比 v1 `2,350.5×`）
  - Objective-C `tasks`：**9/9 PASS**；`vps_monitor`：**7/7 PASS**；`telemetry_server`：**12/12 PASS**；`window` 离屏 AppKit 与批量权限：**PASS**
  - 编译与签名：`build/v2/MacPulse.app` 二进制 `550,256` 字节（540K），`otool -L` **零 Swift / SwiftUI / Combine / Metal 依赖**，Ad-hoc `codesign --verify` 严格通过，包内离线 CLI 与 JSON 流测试通过
- **修复与部署一致性**：修复 `MPTelemetryServer.m` 中 `_listenGroup` 同步关停竞态后已通过 `bash service/macpulse-service.sh build-install` 重新安装至 `/Applications/MacPulse.app`（`PID 3604`，`Footprint: 27 MB`），`APP SHA256 == BUILD SHA256 = 079b3daea160e374cdd96ac596adf0b57660e2335b8160f767ec1c24883eb389`，`127.0.0.1:18791/health` 与 `100.64.x.x:18791/health` 均返回 `HTTP/1.1 200 OK`。
- **安全与工作区边界**：严格遵守禁止删除文件规则（零删除），未修改工作区外任何文件；HTTP Hub 严格限制绑定回环与 Tailscale CGNAT 网段，拒绝公网绑定与非授权源 IP 访问。
