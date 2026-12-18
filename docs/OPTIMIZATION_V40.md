# MacPulse 4.0.0 本机验收

实测日期为 2026-12-15，本文时间均为北京时间（UTC+8）。机器为 Apple M5 Pro，15 核，64 GiB，macOS 27.2（26B123）。主测试解释器为 Python 3.14.4，兼容测试用系统 Python 3.9.6。保留机器原有时区、代理、登录状态和隐藏偏好。

## 对照方法

升级前记录了正在运行的 v3.3.0，并保存应用和 LaunchAgent 副本。旧主程序 SHA-256 为 `079b3daea160e374cdd96ac596adf0b57660e2335b8160f767ec1c24883eb389`。磁盘配对测试使用旧包内的 Python 与新包中的生产代码。缓存保持自然状态。下文的首次建库指新 SQLite 文件，未清空操作系统页缓存。时间为本机中位数，样本范围见各行。

旧安装包没有等价接口的项目报告功能与正确性实测。AppKit 采用能离屏构建的旧提交，C 核心采用 M4 开始前的源码。两组来源单列。历史版本文档和上游原型的性能数字均未用作对照。

## D1 至 D10

| 项目 | 对照 | v4.0 本机结果 | 范围与取舍 |
|---|---|---|---|
| D1 首次遍历 | v3.3 测量 17.645 ms | 新库 66.812 ms | 7 组，含新进程、首次持久化和 WAL 提交。首次耗时增加到 3.79 倍 |
| D1 单目录变化 | 全遍历 16.066 ms | 脏目录增量 13.423 ms | 9 次逐次新增，代数到 10。初始 113 个目录、5,200 文件、25,559,040 B，结束 5,209 文件、25,632,768 B。路径与字节差均为 0 |
| D2 下钻 | 旧探针 16.462 ms | 索引探针 0.774 ms，直接查树 0.894 ms | 21 组，8 个子树逐项对齐，探针加速 21.27 倍。专项另测 15 层、包锁、分页 |
| D3 APFS | 旧概览 154.795 ms | 原生概览 43.179 ms | 7 组，含子进程与可清除容量。启动卷总容量 494,332,366,848 B，双卷快照合计 3 |
| D4 单文件锁检 | 持有 250.732 ms，空闲 278.594 ms | 持有 283.811 ms，空闲 303.049 ms | 各 7 组，14/14 一致。新路径额外覆盖可执行文件、工作目录、文件描述符和权限未知，单文件耗时上升 |
| D5 资产图谱 | 无同等图谱 | 见下方隔离 HOME 测试 | 通过开发者软链、同团队引用、原 inode 恢复和 root 仅生成脚本测试。未在实际应用上执行卸载 |
| D6 只读探针 | 旧包规划器允许 3 项 | 10/10，3 轮问答取证 2 次 | 真拒连套接字，150 ms 超时预算，预检 1 次、HTTP 调用 0 次。模型替身验证 stdin 超过 310 KB、模型透传与本地合成，未调用付费模型 |
| D7 遥测与提案 | 旧包只有 HTTP Hub | 保留 Hub，增加 6 个 stdio 工具和 36 KiB SHM | 31 组敏感输入、返回行与最大文件过滤、微信脱敏、0600 文件、600 秒过期、32 份并发上限通过 |
| D8 离屏列表 | 提交 `e89108c` 旧卡片 | 同夹具虚拟化列表 | 见下表。旧安装包只核实包含同名卡片类 |
| D9 归档校验 | 原拷贝和多轮清单 14.780 ms | 强制落盘和冷读校验 33.815 ms | 5 组，同一外置卷，16 × 256 KiB。16/16 SHA-256 一致，读写均禁页缓存，`media_sync=full`。完整性保证增加耗时 |
| D10 增量分析 | 旧包无等价接口 | 新目录 50 MiB、跨阈值 40 MiB、10 MiB 边界、90% 祖先剥离通过 | 10 条硬链接误报 0，真重复 1 对。APFS 克隆可能共享块，重复文件大小不可直接计为可释放容量 |

另用隔离目录实测跨卷迁移、入废纸篓与恢复，验证源文件占用、目标冲突和台账重放均受阻。带单引号路径的 SQLite 压缩及外部 DB、WAL、SHM 句柄否决均纳入回归。FAT 与 SMB 的边界测试包含模拟条件，未向真实网络存储写入数据。

### D8 同负载对照

每版各 5 个独立 AppKit 进程，窗口离屏，894 × 704 pt，500 行，逐次断言全部选中。内存为应用快照前后的 `ri_phys_footprint` 增量，和常驻应用的隐藏态内存分开计量。

| 指标 | 旧源码 | v4.0 |
|---|---:|---:|
| 行视图实例 | 500 | 9 |
| 文档视图及其后代 | 10,501 | 145 |
| 应用快照与布局 | 1,311.796 ms | 34.530 ms |
| 全选与布局 | 859.604 ms | 18.226 ms |
| 物理内存增量 | 160.485 MiB | 6.328 MiB |

## E1 硬件与热路径

进程表以 PID 与启动绝对时间辨别身份，内存采用 `RUSAGE_INFO_V6.ri_phys_footprint`。进程抽屉收起时后台仅保留同 UID 可读取进程中的最大值，每 10 秒采样一次。不会通过 Hub 或 SHM 发送进程名。抽屉刷新出的较新数值优先，预 UI 写者交接时连同已就绪的硬件快照一起移交。

GPU 使用 `AGXAccelerator` 的设备利用率和已分配系统内存，后者不能解释为独占显存。NVMe 吞吐按 IOKit 原生设备读写计数的时间差汇总，排除磁盘映像、虚拟设备与 USB/SCSI 桥。设备集合改变、计数回退或无有效时间基线时标为不可用。独立队列约 2 秒采样一次。卷归属的 IOMedia 探测只在引擎初始化与挂载处理时进行。

动态网卡与挂载缓冲在 tick 外扩容。防抖保留进程结果，进程表上限 3,072，断网重连首帧只建基线。测试覆盖 4,096 个合成 PID、复用、换代、134 个模拟挂载、空卷重扫、虚拟文件系统过滤以及零初始化、仅进程和普通引擎重复销毁。16 GiB 与 64 GiB 的 Swap 阈值分别为 4 和 12 GiB，微型合成样本沿用 12 GiB。864 组健康度组合均通过。

## E2 四池额度

完整刷新使用三路并发。Claude、Codex 和 AGY 各自写入私有结果，完成后合并发布。隐藏且没有弹窗时仅定时拉取 AGY，保留其余两池缓存和过期状态，避免仅为常驻监控唤醒钥匙串和网络会话。HTTP 使用 `agy_claude_gpt`，MCP 沿用已冻结 ABI 中的 `agy_3p`。HTTP 顶层 `ok` 表示至少一个池可用，16 种可用性组合全部覆盖。

AGY 读取 `command.data.groups[*].buckets[*]`，按 `(1 − remaining_fraction) × 100` 计算后限幅。满额且缺重置时间时填 0。使用本机只读额度查询核对格式，另用隔离的 CLI 与计时屏障验证并发、超时和路由。Codex 随实际命令和 nvm 版本发现 node，测试验证 v20.10.0 高于 v20.9.0。自定义、环境、系统 HTTP/HTTPS/SOCKS 与直连候选使用 300 ms 错峰启动，成功路径有期限地复用。此参数为调度间隔，实际回退时间见门禁记录。

## E3 测量与验收方式

下文保留当时的验收命令、门禁摘录和产物摘要。原始日志与附件存放在临时构建目录，已随旧产物清理。门禁输出中的旧基准工具仍会打印内置 v1 参考列，本文未使用该列。状态和额度只摘取运行字段，避免记录密钥、账号和网络拓扑。

```bash
TZ=Asia/Shanghai bash scripts/check.sh
bash service/macpulse-service.sh build-install
bash service/macpulse-service.sh status
codesign --verify --deep --strict /Applications/MacPulse.app
codesign --verify --deep --strict build/v2/MacPulse.app
```

- 线程守卫只装入测试程序。发布配置启动并预热后，先对 malloc、realloc、free、calloc、free 做阳性对照，再在采样线程以 TLS 划定测量区。STEADY 与 FULL 各 8 轮，每轮等待 210 ms 后连续执行 1,024 次。两种模式都覆盖真实提交和防抖。任何一次瞬时堆事件或采样位缺失都令测试失败。IOKit 工作队列、冷路径扩容、AppKit 与网络不在零分配声明内。
- 内存使用系统 footprint，FD 只数 lsof 数字描述符，泄漏使用 leaks 的汇总行。监视期间保持 isWidgetVisible 为 0。内存目标为近期有客户端时不超过 30 MB，无近期客户端时不超过 24 MB。空闲期停止本次 HTTP 探测，保持两处监听和 SHM 写入，不能排除其他既有客户端偶尔访问。
- 部署脚本按内部动态库、五个 Helper、主应用顺序签名，停止旧作业后用 ditto 安装，仅复验安装包。核对每个 Mach-O 的 SHA-256 和动态依赖。签名为本机 ad-hoc，未进行公证或分发签名。
- 旧服务的 LaunchAgent 配置和应用均在变更前留存。初次尝试复制后遇到启动观察阶段的 UID 误判，服务实际上已启动。修复把有界重试限定在拉起后的只读观察。对已有进程的检查和停止仍立即拒绝其他 UID。增加模拟短暂身份切换与拒绝跨用户停止的测试。
- 最早一次全套运行中，真实 FSEvents 用例在原 12 秒窗口内未看到新增文件。未改断言与超时，单独复跑 3 次和后续整轮均通过。没有证据能排除高负载下再次发生的可能。

### C 核心配对测试

使用同一份 bench_core_delta.c 和相同的 Clang 优化参数，交错运行 M3 和 M4 各 3 次，每次取 31 组样本中位数，再取 3 次中位数。首帧统计包含分配进程引擎和首次进程采集。该组与本机其他测试并行，未固定 CPU 频率或隔离负载。微秒级波动不宜据此推断通用加速比。

| 指标（µs） | M3 | M4 |
|---|---:|---:|
| FULL 真实提交 | 32.167 | 41.042 |
| FULL 连续调用 | 2.8575 | 2.9014 |
| 网络防抖 | 0.0094 | 0.0098 |
| 仅健康度级别 | 0.002971 | 0.003312 |
| 首次进程采集 | 1,777.541 | 2,603.042 |

本轮精度重构增加了真实提交与首次进程采集耗时。用同一线程守卫测试升级前后的两个核心，均为 0 次瞬时分配。零分配是维持的约束，未计为本轮提速。

门禁结束后独立按相同顺序再跑 3 对。M3 与 M4 的真实 FULL 提交中位数分别为 62.167 和 75.750 µs，连续调用为 6.092 和 7.278 µs，首次进程采集为 2,494.250 和 3,921.875 µs。绝对值随整机负载明显变化，两组观测的耗时变化方向一致。

### 冻结源码专项观测

| 本机项目 | 实测值 |
|---|---|
| 根目录烟测 | 深度 3，3,006 个目录，94.82 ms。双斜杠和 Data 别名泄漏均为 0，未打开 smbfs、autofs、fskit 和模拟器挂载，Users、Applications、Library 均命中 |
| APFS 账本 | 17 个挂载，6 个唯一切片，1 个重复切片，根系统卷已计入。闭合差 0 B。该测试环境 FDA 为 false，烟测有 22 个权限拒绝，不能据此宣称已扫描全部受保护内容 |
| D5 隔离 HOME | MDQuery 枚举 1,499 个图谱条目，含 363 个应用包、29 个团队，BTM 不可用。独立 4 应用夹具中差集 35 µs，足迹 283 µs。另有 BTM 解析夹具，未把夹具当作系统登录项授权成功 |
| 首个 Python 版本的 D6 / D7 | 40 次查树中位 596.5 µs，常驻 stdio 50 次遥测中位 61.9 µs，50 次目录树中位 444.7 µs。后文的单次启动包含 Python 冷启动和退出 |
| D8 常规构建 | 5,000 节点，10 个复用单元，全选方法耗时 0.421 ms。4 个回调两轮重建均有效，遮挡不销毁，101 次拖动合并为一次偏好写入 |
| E1 本机探针 | C 测试扫描 1,046 个进程，IOKit 识别 4 个卷、3 个外接，GPU 可读，2 个原生 NVMe 设备。该采样窗口为读 47,953 B/s、写 575,436 B/s |
| E2 代理隔离测试 | 常规构建回退 370.9 ms，ASan/UBSan 374.2 ms。验证路由记忆以及收到 429 不重试。仅 AGY 时重新核定旧池过期标记，自动节流按启动时间计，Codex 共享缓存按内嵌时间和可知账号校验 |
| E3 两版 Python | 3.14.4 通过 134 项，34.847 s。3.9.6 通过同组 134 项，40.256 s。两版均无跳过 |
| E3 线程守卫 | 阳性对照 5，STEADY 8,192 次、8 帧提交、掩码 0x3，FULL 8,192 次、8 帧提交、掩码 0x7。两组 transient_allocs 都是 0 |

### 最终全量门禁

北京时间 21:03:07 至 21:07:38，`bash scripts/check.sh` 退出 0。复查同一组 125 份冻结源码、脚本、测试与构建输入的 SHA-256 后执行部署。下方摘录了门禁输出。

```text
Ran 134 tests in 34.847s
OK
Ran 134 tests in 40.256s
OK
PASS 864 health combinations, formatter, process-only engine, sampling cadence, reset
PASS E1 pre-UI hardware continuity, cache freshness across drawer updates
PASS E1 hardware queue -> main -> hidden SHM, AGY primary/secondary intact
PASS E1/E2 /telemetry, /all, /metrics GPU NVMe footprint 64-bit, /ai-quota 4 pools ok masks=16/16
PASS E2 hidden AGY only -> 3 overlapping jobs / 4 pools, main + background updates, 0600 cache
malloc_logger TLS positive control events=5
malloc_logger STEADY ticks=8192 committing=8 transient_allocs=0 mask=0x3
malloc_logger FULL ticks=8192 committing=8 transient_allocs=0 mask=0x7
PASS malloc_logger TLS transient_allocs == 0
PASS ASan / UBSan
PASS TSan MPTelemetryServer
PASS TSan MPQuotaMonitor
PASS v4 SHM bytes=36864 slots=4 writes=100000 readers=3 reads=147094 retries=2044 torn=0 writer_ns=2143.87
PASS SHM concurrent restarts=256 reused_gen=1 reads=43 torn=0
PASS TSan SHM and application writer handoff
mp_indexer WAL: writers=1 readers=4 cold=1 updates=64 reads=266753 min_generations=65 SQLITE_BUSY=0 inconsistent=0 FSEvents_flags=OK
PASS TSan SQLite WAL 1 writer / 4 readers
PASS TSan mp_app_graph parallel login item discovery
PASS SIGTERM pre-ui: exit 0 (0.006s)
PASS SIGTERM ui: exit 0 (0.008s)
PASS SIGTERM watchdog: exit 0 (3.203s)
RESULT: PASS (0 failed checks)
PASS L-02 direct entry points and codesign --verify --deep --strict build/v2/MacPulse.app
```

常规构建的 100,000 次 SHM 写入有 998,363 次成功读取，撕裂数 0，竞争下写端 171.13 ns。TSan 版本的重试计数是并发覆盖时的读端退让。仪器化版本的耗时不用于推算发行版性能。单独的 1,000 次连续 FULL 调用测试平均 13.356 µs，p50 为 12.042 µs，p99 为 46.000 µs。

ASan 和 UBSan 以遇错终止运行。除 C 与 Objective-C 套件外，使用带检测的原生 Helper 重跑 7 组 Python 专项，分别为索引 8、查询 7、原生接口 8、传输 11、图谱 5、卸载 8、外移 4。实际跨卷夹具传输 2 个文件共 262,150 B 后安全回迁。8 MiB 同卷 clonefile 观测 103 µs。单引号路径数据库从 6,311,936 B 缩至 3,162,112 B，外部进程持有时拒绝替换，释放后 quick_check 与 integrity_check 均通过。

## 实机部署

北京时间 21:07:39 至 21:07:41，`bash service/macpulse-service.sh build-install` 退出 0。旧进程已停止，LaunchAgent 新进程为 26163，运行路径为 `/Applications/MacPulse.app/Contents/MacOS/MacPulse`。系统 LaunchAgent 与仓库渲染出的配置一致。日志和运行缓存目录均为 0700，遥测文件 0600、36,864 B。

**冷启动边界**。安装命令结束仅表示拉起了进程。本轮在安装后的第 57 次约每秒一次的回环探测才收到成功响应。启动期的调用栈采样显示主线程正在读取额度缓存并等待文件打开。本机 `~/.claude` 指向外置卷，未能区分授权等待与介质延迟。下表的稳态延迟不含这段首次就绪等待。

### 七个 Mach-O

每一行都是构建与安装两边独立计算后完全相同的摘要。对两套产物逐件运行 `otool -L` 和严格验签，均未见 Swift、SwiftUI、Combine、Metal 直接链接。两份应用均通过深层严格验签。

| Contents 下的路径 | 构建版与安装版共同的 SHA-256 |
|---|---|
| `MacOS/MacPulse` | `cf48d919dca0ee190938ae64e0c0e6abbda0e45e3dec906f8d15ff00c44752d8` |
| `Frameworks/libmp_shm.dylib` | `c0a9c9a0b49f12bccd44df4409c618d2ec03b9362bd2959724c3619c195f5964` |
| `Helpers/mp_apfs_ledger` | `118b2df5a439d9882345d105ce834063196ce37f5a2e3f8b9ef8b3e635d147ab` |
| `Helpers/mp_app_graph` | `1f851629778fb4fa8cda0506d3b932908230c3675226a973145ff6dbf7bb78ad` |
| `Helpers/mp_indexer` | `07e4cddb67969a9880f0f21f368a3426e5f0130cd7ad2a17e58100dc2e157bf0` |
| `Helpers/mp_locks` | `7befcc15d1786243722b739902e1514d1673860378173131ea91260d109306dd` |
| `Helpers/mp_transfer` | `306b7fcf9f60ffa7e501e5b000e92e8b40807728298dcf0adb8d600fa7b7cb86` |

### Hub、四池与 MCP

21:08:55，`curl --noproxy '*'` 对回环和 Tailscale 两个本机地址的 `/health` 均收到 HTTP 200，`ok=true`、`version="4.0.0"`。lsof 只列出 `127.0.0.1:18791` 和 `100.64.x.x:18791` 两个监听。测试的是本机 Tailscale 地址，未向其他节点发起探测。ACL、Bearer、HTTP/1.1 长连接、ETag 和 Prometheus 在 12 项服务端用例中验证。安装版 `/api/v1/all`、`/api/v1/telemetry`、`/api/v1/ai-quota` 与 `/metrics` 均为 HTTP 200。未修改的 `scripts/macpulse-fleet.py --local --json` 读到了 telemetry、ai_quota、vps 与 tailscale。

首组遥测显示 GPU 利用率 0%，已分配 7,289,896,960 B，NVMe 读 141,425 B/s、写 3,125,700 B/s，最大进程物理脚印 4,546,236,904 B，卷 4 个，其中 3 个外接。GPU、NVMe、脚印的可用标志均为真。Prometheus 对应值与 HTTP 一致。这些是采样时刻的读数，不代表设备峰值。

| HTTP 池 | 可用 | stale | 主窗口已用 | 次窗口已用 |
|---|---|---|---:|---:|
| claude | 是 | 是 | 3.4% | 无次窗口 |
| codex | 是 | 否 | 52.0% | 无次窗口 |
| agy_gemini | 是 | 否 | 6.1% | 20.7% |
| agy_claude_gpt | 是 | 否 | 0.0% | 50.0% |

本次保持组件隐藏，前两池为本地缓存。Claude 的数值只代表上次成功采样，未尝试重新登录。21:09:09 单独运行 `agy usage --json`，仅保留四个窗口的数字。按 Gemini 5 小时、周、第三方 5 小时、周的顺序，已用分别为 6.1428%、20.6777%、0%、50.0436%，和 Hub 一位小数的偏差均不超过 0.05 个百分点。第三方 5 小时池剩余比例为 1，原始数据无 reset_time，Hub 和 SHM 的重置时间均为 0。

安装包内的 `macpulse_mcp.py` 经真实 stdio JSON-RPC 调用 `macpulse_telemetry`，SHM 序号 10 → 12，`stale=false`，ABI 4 的硬件字段与全部四池可用。11 个独立 Python 进程的启动、调用与退出合计中位 65.641 ms。停止主动 HTTP 轮询 100 秒后再从 stdio 读取，序号 74 → 77，仍为 `stale=false`。SHM 新鲜度和各额度池的数据新鲜度分别判断。

### HTTP 连接复用实测

同一台设备的回环接口，每个端点各一条连接，预热一次后计 50 次 GET，读完响应体计时。每组最后以相同 ETag 发送一次条件请求。

| 端点 | v3.3 p50 / p95（µs） | v4.0 p50 / p95（µs） | 两版条件请求 |
|---|---:|---:|---|
| /health | 86.188 / 128.667 | 78.750 / 158.125 | 304 |
| /api/v1/telemetry | 85.313 / 116.916 | 91.646 / 129.417 | 304 |
| /api/v1/ai-quota | 76.563 / 97.916 | 109.146 / 158.333 | 304 |

该组展示启动完成后的本地开销。新版本的遥测与额度接口返回更多字段，两者中位耗时都上升。保留检测本机地址、认证、ETag 和老客户端的测试，未改变全局代理配置。

### 隐藏组件与内存

旧进程 PID 3604 在运行约 30 小时后采样，v4 取新进程的短时稳态。两者观测时长不同。所有 v4 样本均在 `isWidgetVisible=0` 下取得，未为测试改动偏好。测量的是应用自身的物理占用，未把 Python 测试进程或外部 CLI 子进程合入。

| 样本（北京时间） | 系统 footprint | 数字 FD | leaks |
|---|---:|---:|---:|
| v3.3，20:55:22 | 40 MB | 14 | 0 |
| v4，21:09:00，HTTP 与 Fleet 实测后 | 18 MB | 9 | 0 |
| v4，21:09:22，连续请求 /api/v1/all 后 | 18 MB | 9 | 0 |
| v4，21:09:53，暂停请求约 30 秒 | 18 MB | 9 | 0 |
| v4，21:11:03，暂停请求约 100 秒 | 18 MB | 9 | 0 |
| v4，21:12:03，暂停请求约 160 秒 | 18 MB | 9 | 0 |
| v4，21:13:08，暂停请求约 225 秒 | 18 MB | 9 | 0 |
| v4，21:14:28，暂停请求约 305 秒 | 18 MB | 9 | 0 |

21:13:35 至 21:14:11 追加 18 个约两秒一次的轻量样本。额度缓存修改时间从 1797340130 推进至 1797340430，相隔 300 秒。刷新窗口出现 10 个 FD 及 19 MB 的物理占用，随后回到 9 个 FD、18 MB。暂停 HTTP 轮询 305 秒后，MCP 序号仍从 177 增至 179，stale 为 false。活跃与空闲两组分别满足 30 MB 和 24 MB 目标。与旧服务的 40 MB 相比，18 MB 低 55%。这是观测窗口的对照，不能外推为全天峰值或无限期无泄漏。

### 最后一次核验

21:14:44，两处健康接口仍为 200，版本 4.0.0。四池均有数值。隐藏态第二次 AGY 刷新后，Gemini 为 6.2%，第三方为 0%，均新鲜。Claude 的 3.4% 与 Codex 的 52% 此时均已标记过期。最新 GPU 分配 7,068,975,104 B，利用率 0%，NVMe 读 2,052 B/s、写 568,466 B/s，最大进程物理脚印 4,573,123,048 B，卷数 4。MCP 序号 182 → 184，stale 为 false。

21:14:45，LaunchAgent 仍为同一 PID，运行 7 分 4 秒，启动次数 1。系统安装包与构建包再次通过 7/7 哈希、严格验签和依赖检查。`git diff --check` 通过，暂存与未暂存的已跟踪文件删除数均为 0。M3 的 `mp_shm.h`、`MPTailscaleMonitor.m`、`MPVpsMonitor.m`、`macpulse-fleet.py`、`scan_safety.py` 与 `test_scan_safety.py` 均与本阶段开始时哈希相同。

按 M4 开始时的工作树内容比对，本阶段共 27 个变更文件，包含原先未跟踪文件的变更，不统计本地构建与测试夹具。
