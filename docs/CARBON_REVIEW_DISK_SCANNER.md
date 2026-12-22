# Gemini 4 Carbon — MacPulse AI 智能扫盘深度评审与 v3.0 升级方案

- **评审模型**：`gemini-4-carbon` (`--effort medium` via local `agy`)
- **耗时**：`87.8s`

---

# MacPulse v2.2「AI 智能扫盘」深度架构评审与 v3.0 升级方案

## 一、 v2.2 最致命的 6 个架构与产品死穴

1. **APFS 容器级空间失明（“消失的 123GB”直接摧毁信任）**
   APFS 采用 Container 共享池架构，`os.scandir` + `st_blocks*512` 只能统计 `/System/Volumes/Data` 下当前权限可见的普通文件。消失的 **123 GB** 藏在 5 个盲区：① **APFS 本地快照**（Time Machine / 系统更新留下的 `com.apple.TimeMachine.localsnapshots` 锁死的物理块）；② **同容器兄弟卷**（`System` 约 11–15GB、`VM` 交换文件 `swapfile*`、`Preboot`/`Recovery`）；③ **SIP/TCC 权限盲区**（`/.Spotlight-V100`、`/private/var/db/uuidtext`、其他用户目录）；④ **Top 32 截断丢弃的长尾碎片**。账对不上，专业用户第一眼就会判定工具不准。
2. **「伪 Agent」本质：单轮 JSON 文案翻译器**
   v2.2 把硬编码扫完的 32 条静态摘要一次性喂给 Gemini 填 JSON，无假设、无探针、无自主下钻。面对未知大目录还要用户手动点「深入透视」重跑全盘，LLM 沦为昂贵的正则替代品，根本不配叫 Agent。
3. **粗暴整目录锁死，制造巨型“不可触碰黑盒”**
   `HARD_PROTECTED_EXACT` 将 `Claude (24.8GB)`、`Quark (5.56GB)`、`/private/tmp (8.7GB)`、`/private/var/folders (8.56GB)` 整包锁死。实际上 Electron/桌面端 `Application Support` 内 70%+ 往往是 `vm_bundles`、`Code Cache`、`GPUCache` 或崩溃转储，真正需保护的只是 `Cookies/Local Storage/IndexedDB/config.json`；而 `~/.codex/thread_history_1.sqlite (3.02GB)` 既不该删也不该傻留，应检测空闲页执行 `VACUUM`。
4. **「移入废纸篓」制造“清完 0 释放”灾难**
   本机仅剩 **61.6 GB**，用户把 **64.1 GB** 桌面录屏或 **49.4 GB** AE 缓存点「移入废纸篓」，本质只是同卷 `rename()` 到 `~/.Trash`，**APFS 物理可用块一字节都不会增加**（若触发快照还会双重锁死）。用户操作完看剩余空间纹丝不动，体验直接崩盘。
5. **治标不治本，完全无视外接盘拓扑**
   示例中已挂载 `/Volumes/RenderCache (剩120G)`、`/Volumes/ExternalSSD (剩155G)`、`/Volumes/ArchiveDisk (剩248G)`，v2.2 却建议把 `age=1d` 的 `~/Library/Caches/Adobe (49.4GB)` 删掉——用户明天打开 AE 渲染一天又塞满！同理，桌面 **71.9 GB** 录屏只有 `action=move_external` 空头标签，既无跨盘校验搬移，也没改掉系统录屏默认落盘桌面这一根因。
6. **扫描与交互性能割裂，热数据判定失真**
   14.8s 的 Python 多进程 `scandir` 未缓存内存前缀树（Trie），下钻重跑开销极大；且仅凭目录 `mtime (age=0d)` 判定热数据极易误判（后台守护进程写一行日志即刷成 `0d`），缺少精准的 `lsof` 打开句柄与活跃进程交叉验证。

---

## 二、 v3.0 Agentic Disk Optimizer 核心架构

### 1. 100% 全盘空间对账账本（Zero-Gap APFS Ledger）
扫盘启动先用 200ms 构建容器级闭合账本，确保 **100% 严丝合缝（误差 < 0.5 GB）**：
- **容器底座采集**：解析 `diskutil apfs list -plist` 获取 Container `CapacityCeiling`、`CapacityFree` 及 `System / VM / Preboot / Recovery / Data` 各卷精确 `CapacityConsumed`。
- **可清除与快照核查**：通过 `NSURLVolumeAvailableCapacityForImportantUsageKey` 对比 `statvfs` 算出 macOS `Purgeable` 空间；调用 `tmutil listlocalsnapshots /` 枚举本地快照。
- **Data 卷闭合公式**：
  `Data卷已用 = Top-N治理项 + 长尾聚合桶(<500MB目录汇总) + 权限受限盲区(捕获 EPERM/EACCES 路径并估算差值：DataConsumed - ΣScanned)`，在 UI 明确提示是否缺 Full Disk Access。

### 2. 多轮只读侦察 Agent Loop（手术刀级黑盒拆解 + 延迟可控）
采用 **「确定性规则秒出首屏 + 预算受限 Agent 异步拆黑盒」** 双层架构：
- **第 0 层（0 LLM，< 3.5s）**：扫描器输出完整内存目录树（持久化于本地 UNIX Socket / 内存索引，下钻 0 重扫）。已知确定性缓存（Xcode DeviceSupport、HuggingFace 等）由本地指纹库 0ms 直接定级上屏。
- **第 1 层（只读侦察 Agent Loop）**：自动筛选 **「高价值黑盒节点」**（体积 > 1GB 且命中 `Application Support` / `/private/tmp` / 未知隐藏目录，如 `Claude 24.8GB`、`.slock/agents 19.9GB`、`lvpro 16.3GB`），唤醒 Gemini 执行 `max_turns <= 3` 的并发 Tool-Use，**仅开放 5 个纯只读工具**：
  1. `inspect_subtree(path, depth=2, top_k=12)`：从内存树秒取子目录体积分布与扩展名聚类，把 `Claude` 拆到子层（分离核心会话与 VM/缓存包）。
  2. `probe_artifact(path)`：只读探测文件特征（识别 Sparkle 未清理的 `.dmg/.zip` 更新包、SQLite `freelist_count` 膨胀率、多媒体时长/编码）。
  3. `check_active_locks(paths)`：按需查 `lsof +D`（限时降级为进程 `proc_pidinfo`）、`LaunchAgents` plist 引用与软链拓扑。
  4. `read_app_config(bundle_id_or_path)`：只读 `defaults export` / 应用 JSON 配置（读取 AE 磁盘缓存路径、`com.apple.screencapture location`、剪映草稿箱路径）。
  5. `get_mounted_volumes()`：获取外接盘文件系统格式（APFS / ExFAT）、剩余容量与挂载状态。
- **延迟硬控**：首屏确定性结果 **< 4s** 渲染；Agent 仅针对 Top 5~8 黑盒并发调工具，单轮上下文压缩至 4K Tokens 内，完整侦察流式回填 **< 5s**。

### 3. 治标 + 治本双轨策略

| 治理维度 | 执行协议与代码级防呆设计 |
| :--- | :--- |
| **缓存与状态外科切片** | 废除整包锁死，建立 **App 容器三态模型**：① `State`（Auth/DB/Prefs 硬件级禁删）；② `Sub-Cache`（Electron `Cache/Code Cache/GPUCache`、Sparkle `Caches/com.lemon.lvpro` 更新残留、`/private/tmp` 非存活 PID 且 >24h 孤儿文件 → 允许**物理直删 `unlink` 立即腾空间**，执行前校验目标 App 未运行）；③ `Compact/CLI`（`CoreSimulator` 执行白名单参数化命令 `xcrun simctl delete unavailable`；`.codex/*.sqlite` 备份后执行 `sqlite3 VACUUM`；`tmutil thinlocalsnapshots / 20000000000 4` 瘦身快照）。 |
| **外接盘无损搬移协议**<br>*(Atomic Offload)* | 针对 `录屏*.mov (71.9GB)`、`~/.slock/agents (19.9GB)`、`~/中台工作 (10GB)`：<br>1. **卷匹配**：纯视频/归档优先路由至 `ArchiveDisk (248G)` 或 `ExternalSSD (155G)`；若需建软链回指（如 `.slock/agents`），**强制校验目标盘必须为 APFS/HFS+**（ExFAT 不支持 POSIX 权限与可靠软链，拦截软链模式）。<br>2. **四步事务**：预检目标盘余量(>1.1x)与 `lsof` 无写入锁 → `copyfile(COPYFILE_ALL)` 保留 xattr/元数据 → 流式 `xxh64` 双端哈希比对 → 100% 一致后写 `~/.macpulse/offload_ledger.json`（支持一键回迁），再 `unlink` 源文件（或原子 `rename` 切换 symlink）。 |
| **根因配置诊断**<br>*(Root-Cause Doctor)* | 1. **AE 缓存重定向**：检测到 `Caches/Adobe` 49.4GB 且 `/Volumes/RenderCache` 已挂载 → 扫描 `com.adobe.AfterEffects*.plist` 磁盘缓存键，生成一键改写配置（AE 关闭态）或精准跳转指引，彻底根治内盘爆满。<br>2. **系统录屏改道**：检测到 `~/Desktop/录屏*.mov` > 10GB → 一键执行 `defaults write com.apple.screencapture location /Volumes/ExternalSSD/ScreenRecordings && killall SystemUIServer`。<br>3. **自更新垃圾拦截**：识别 Codex / 剪映 Sparkle 更新器堆积，附带定期清理策略。 |

---

## 三、 MacPulse v3.0 原生 AppKit UI 体验质变点（`MPDiskScanWindowController.m`）

1. **100% 容器级全息对账条（`MPStorageLedgerBarView`）**
   顶部用高精度分段色块条取代孤立数字：`macOS 系统与 VM` | `APFS 快照/可清除` | `可直删释放 (绿)` | `建议搬移外接盘 (蓝)` | `核心保护数据 (灰)` | `长尾与权限盲区 (斜纹)`。鼠标悬停任一色块即显示精确字节与构成，彻底消灭“123GB 去哪了”的疑虑。
2. **黑盒流式解剖大纲表（`NSOutlineView` 替代死板平铺大卡片）**
   弃用 32 张臃肿平铺卡，改用分组 `NSOutlineView`。例如 `Claude (24.8 GB)` 父节点默认锁定，Agent 3 秒内自动在下方流式展开子节点：`├─ [可清理] VM Bundles & GPUCache (19.2 GB)` 与 `└─ [强保护] 对话与登录态 (5.6 GB)`，支持子项独立勾选。
3. **底部常驻「瘦身购物车与物理释放模拟器」**
   勾选任意项时，底部毛玻璃栏实时动态推演：
   `当前可用 61.6 GB` ➔ **`预计立即跃升至 248.5 GB`**（拆分为：`直删释放 +98.2 GB` | `无损搬至外接盘 +88.7 GB`），并显式将按钮分为 **「立即释放物理空间（直删/官方 CLI）」** 与 **「移入废纸篓（暂不腾出空间）」**。
4. **外接盘智能路由坞（External Volume Pill Dock）**
   界面右上角实时列出已挂载的 `ArchiveDisk (剩248G)`、`ExternalSSD (剩155G)`、`RenderCache (剩120G)` 容量环。所有 `move_external` 行自带推荐目标盘下拉菜单，点击「安全搬移」展示字节级拷贝+XXH64 校验双进度条。
5. **内嵌式「治本处方条」（Root-Cause Action Banner）**
   在 `Adobe 49.4GB` 与 `桌面录屏 71.9GB` 行内嵌高亮黄色处方胶囊：`[根因修复：已检测到 RenderCache 盘，清理后将缓存路径迁至外接盘]`、`[一键将后续系统录屏改存至 ExternalSSD]`，一次点击永不复发。

---

## 四、 本次立刻执行的 v3.0 落地蓝图（P0 必做清单 + 验收标准）

### P0 必做开发清单
1. **`scanner/apfs_ledger.py` + `tree_index.py`**：接入 `diskutil apfs list -plist` 与 `tmutil` 实现 100% 空间对账；扫描结果保留内存目录树并提供毫秒级 `inspect_subtree` 接口，补齐权限盲区与长尾桶统计。
2. **`agent/recon_loop.py`**：将 `18860` 单轮 POST 升级为最多 3 轮的只读 Tool-Use 循环（实装上述 5 个只读探针工具），专门拆解 `Application Support`、`/private/tmp`、`/private/var/folders` 与隐藏巨型目录（`.slock` / `.codex`）。
3. **`executor/safe_executor.py`**：实现参数化命令白名单执行器（`xcrun simctl`、`tmutil`、`sqlite3 VACUUM`）、进程存活预检物理直删，以及带 `xxh64` 哈希校验 + JSON 台账回滚的外接盘搬移事务引擎；内置录屏路径与 AE 缓存根因检测器。
4. **`MPDiskScanWindowController.m` 重构**：落地顶部 100% 对账条、`NSOutlineView` 子树展开、外接盘目标选择器及底部批量瘦身计算执行栏。

### 硬核验收标准（Definition of Done）
- **对账精度**：`Σ(对账条所有分段)` 与 `diskutil apfs list` 容器总已用空间差值 **< 0.5 GB**（123 GB 黑洞 100% 归因透明）。
- **Agent 穿透力**：无需人工点“深入透视”，自动在 **8s 内**（含扫描）拆开 `Claude (24.8G)`、`/private/tmp (8.7G)` 等黑盒，分离出可安全清理的子目录且 **100% 不丢失任何 App 登录态与聊天记录**。
- **真实空间回收**：勾选 `safe` 清理 + `move_external` 搬移桌面 72GB 录屏至 `ArchiveDisk/ExternalSSD` 执行完毕后，`df -h` / APFS 可用物理空间**当场净增 > 150 GB**，搬移文件 `xxh64` 校验 100% 一致且可一键回迁。

