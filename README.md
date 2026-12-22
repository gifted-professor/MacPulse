# MacPulse v5.0.1 · macOS 系统监控与磁盘分析

**[下载 Apple 芯片 Mac 试用版（ZIP）](https://github.com/gifted-professor/MacPulse/releases/download/v5.0.1-beta.1/MacPulse-5.0.1-arm64.zip)** · [版本说明和 SHA-256 校验值](https://github.com/gifted-professor/MacPulse/releases/tag/v5.0.1-beta.1) · [从源码运行](#从源码运行)

在桌面或菜单栏看 CPU、内存、GPU、磁盘和网速。点开 CPU 或内存卡片可以查看占用高的进程，点「AI 扫盘」可以查找占空间的文件。基础监控无需登录账号、安装 Python 或授予完全磁盘访问权限。

<img src="docs/widget.png" width="320" alt="MacPulse 桌面组件，使用模拟数据展示系统负载、存储空间与网速">

*真实组件界面，图中为模拟数据。*

## 第一次试用

**适用于 Apple 芯片 Mac，最低系统版本为 macOS 13。** 下载 `MacPulse-5.0.1-arm64.zip`，解压后把 `MacPulse.app` 拖到「应用程序」，双击打开。这个试用包不支持 Intel Mac。

试用包使用临时签名，未经 Apple 公证。首次打开时，macOS 可能提示无法验证开发者。只在确认来源和文件完整性后，参考 [Apple 的安全打开说明](https://support.apple.com/zh-cn/102445)。如果提示文件损坏或存在恶意软件，请停止安装。

1. **找到组件**。MacPulse 不显示在程序坞。点屏幕顶部菜单栏的 CPU 和内存数字可以展开面板。看不到桌面组件时，右键点菜单栏数字，选「显示桌面小组件」或「重置小组件位置」。
2. **试试精简模式**。右键点菜单栏数字，选「切换为精简模式」。想让它留在其他窗口后面，选「贴在桌面」。
3. **查磁盘占用**。点「存储空间」旁的「AI 扫盘」，确认选中「离线规则模式」，再点「开始扫盘」。第一次先看「空间大纲」即可。扫描不会自动清理文件，缺少读取权限时结果可能不完整。扫盘需 Python 3.9+，可在终端运行 `xcode-select --install` 安装命令行工具。
4. **退出或移除**。若开启过「开机自动启动」，先把它关闭。右键点菜单栏数字，选「退出 MacPulse」，再把应用移到废纸篓。设置、扫描缓存和回迁台账会留在本机，详见[运行文件分布](#本机服务与运行文件分布)。有待回迁的文件时请保留台账。

### 从源码运行

需要 Git、Xcode 命令行工具（建议使用含 macOS 14.2 或更新 SDK 的版本）和 Python 3.9+。下面的命令只在仓库内构建并打开应用，不替换「应用程序」里的版本，不注册开机启动。若已有 MacPulse 在运行，请先退出。

```bash
git clone https://github.com/gifted-professor/MacPulse.git
cd MacPulse
MACPULSE_SIGN_ID=- bash v2/scripts/build_v2.sh && open build/v2/MacPulse.app
```

在 Apple 芯片 Mac 上运行 [`bash scripts/package-trial.sh`](scripts/package-trial.sh) 可在 `build/` 下生成临时签名 ZIP 和校验文件。脚本会解包核对文件清单、架构和签名，不会安装或上传应用。

### 默认行为与可选功能

- 新用户的扫盘和命令行扫描默认使用本机规则。选择在线模型可能发送扫描条目的路径、用途和大小等信息，并消耗模型额度。工作台会记住上次选择。会话调研需[另外授权](#v5-调研授权与-ai-建议审核)。
- 「显示 AI 额度」和「显示 VPS 流量」默认关闭。点齿轮可以按需开启。开启 AI 额度后会读取本机登录信息并查询已配置的服务。点击任一 AI 展示项也会开启查询，单项开关仅控制显示。
- 本机和 Tailscale HTTP 接口默认关闭。仅靠桌面组件、菜单栏或本机 MCP 就能查看指标。升级时保留已有的显式偏好，过去依赖旧默认值的用户需[手动重新启用](#构建安装与服务管理)。
- 遇到问题可[提交反馈](https://github.com/gifted-professor/MacPulse/issues)，附上 macOS 版本、芯片类型和复现步骤。公开截图前请遮住账号、路径和设备名，切勿上传登录文件或完整扫描报告。

## v4.3–v5.0 架构演进

| 阶段 | 关键能力 |
| --- | --- |
| Wave 0A · v4.3 | 工作台记住上次选择的扫描模型，设置面板区分应用告警开关和 macOS 实际通知授权。版本统一从 `VERSION` 读取，下钻不覆盖全盘快照，历史记录只供查看。 |
| Wave 0B · v4.3.1 | 启动顺序为监控队列 → 采样引擎与首帧共享内存（SHM）→ HTTP → AppKit。后台加载额度缓存，外接盘读取慢时仍能交接采样。网关与 CLI 共用请求时限，计费状态不明时停止重试。 |
| Wave 1A · v4.4 索引实验 | 在同一只读快照上比较两种 SQLite 结构，核对完整文件事实、硬链接、历史和小文件。详见[无损索引压缩实测](#无损索引压缩实测)。 |
| Wave 1B · 离线关系 | 把本机项目线索、用户确认过的标记和空间测量关联到每个条目。离线和在线共用这一步。 |
| Wave 2 · 受控调研 | 按来源授权检索本机会话，模型输出交给独立审核层。对照评测同时检查保护项、误判、可操作性、可读性和延迟。 |
| Wave 3 · v5.0 | AppKit 工作台显示工作脉络、行动路线、证据与反证，支持个人记忆反馈。MCP v2 和 `macpulse-disk-advisor` 将外部建议送入本机审阅台。 |

原生助手负责索引、应用图谱、占用检查和搬移。工作台经 `MPJSONTask` 调用包内扫描脚本，先接收初步结果，再更新最终报告。扫描结果沿用 `schema_version=4`，新增 `context_schema_version=1`。可选的 `offline_profile`、`context_profile`、`action_roadmap` 缺失时，窗口沿用原摘要。工作台在回顾废纸篓操作时检查原路径，若有身份记录，还会比对设备和 inode，以区分访达「放回原处」与同名新文件。

**算力共享单独授权。** 从菜单栏或右键桌面组件打开「算力共享」，按姓名和成员 ID 选择一名受信任成员。仅此人可按 SessionMesh 已有权限使用本机 Codex、Claude、Antigravity、预览和问答，无需逐个项目授权。原生工具可执行命令、读写本机账户可访问的文件，可能消耗模型额度。策略缺失或无效时锁定。准入规则与警戒线由 SessionMesh 执行，详见该项目自带的《算力共享》说明。

### 离线也懂用户

[本地关系引擎](scanner/local_context.py) 在有限时间内检查目录结构、Git 元数据、创作工程、模型引用和既有的进程、启动项、软链等依赖证据。这一步不读取聊天、文档正文或源码。每项分别判断**使用状态、项目阶段、内容角色、可恢复性、用户意图、操作权限**。

例如，刚复制到「影片」的原片目录，即使没有进程占用，也可能因最近 7 天内有写入而标为活跃，暂不提供外移。工程已交付仍可能返工，引用中的母版要保留。目录里如有可再生的渲染缓存，可以单独核实。

在大纲中右键标记「长期有用」「已完结待归档」或「确认已废弃」。[个人记忆](scanner/user_memory.py) 绑定设备、用户、卷和文件身份。长期保留覆盖子树，废弃标记仅适用于当时确认的对象，有新写入或身份变化须重新确认。问答提出的记忆建议须经用户点击才写入。可从「调研」查看、撤销或清空，标记本身不授予操作权限。

[五维空间口径](scanner/space_metrics.py) 分开回答以下问题。未核实的值为 `null`，扫描不完整时已统计的占用只是下限。

| 问题 | 字段 | 读数含义 |
| --- | --- | --- |
| 内容有多大 | `logical_bytes` | 文件的逻辑长度，目标卷可能需要按此准备空间 |
| 当前占多少块 | `allocated_bytes` | 本机已分配的文件块，可能含 APFS 共享块 |
| 哪些块归它独占 | `exclusive_bytes_est` | 完整测量后扣除已核实的共享量，未核实则未知 |
| 操作结束立即腾多少 | `immediate_reclaim_bytes` | 保留、移入同卷废纸篓、外移后原件入废纸篓、保留原件的归档均为 0 |
| 实际变化多少 | `measured_delta_bytes` | 操作后观测到的可用空间增减，可为负数 |

### v5 调研授权与 AI 建议审核

「调研」菜单中的四项授权默认全关，互不代开（MF-10）。配置保存在 `~/.config/macpulse/context_consent.json`，权限为 `0600`。只打开菜单读取状态不会发起索引同步或模型请求。

| 独立开关 | 允许的范围 |
| --- | --- |
| `allow_project_discovery` | 发现所选来源的项目、会话标题、工作区路径和时间，按路径关联条目 |
| `allow_session_read` | 按需、限量核对有关会话片段。只允许发现时跳过需要从正文推导标题的记录 |
| `allow_cloud_summary` | 在线分析时允许附带经过两轮脱敏的工作画像。可从「调研」预览摘要，发送前重新核对授权 |
| `allow_mcp_context` | 允许外部 MCP 获取受限的会话关联计数。还需开启项目发现并有可用索引，绝不返回聊天正文 |

[会话索引](scanner/session_context.py)（MF-11、MF-13）可分别选择 Antigravity、Codex、Claude Code、SessionMesh。默认只预选 Antigravity，仍须单独授权发现。默认保留 90 天，归档会话和来源中的记忆默认排除。源数据只读，拒读凭据，按指纹增量更新私有 SQLite/FTS5 索引。采样、截断、同名冲突和缺权限会限制结论。可在「调研」清除索引缓存，个人标记单独管理。

[独立建议审核层](scanner/advice_reviewer.py) 处理诊断、问答与外部提案的文字，即使界面按钮已锁定，也要审查措辞。

- **MF-08** 按硬保护、占用或覆盖未知、创作资产、完结工程、可再生缓存、规则确认候选六级限制建议。硬保护项只解释用途和依赖，不引导用户手动删除或搬移。
- **MF-09** 逐项对照本机证据 ID、反证、路径和会话引用，用本机测量替换模型给出的容量数字。冲突或证据不足时标为 `needs_review` 或驳回。模型无权扩大 `can_trash`、`can_offload`。
- **MF-12** [推理适配器](scanner/llm_adapters.py) 支持离线规则、Gemini 网关与 `agy`。Codex 和 Claude Code 须显式选择。每次分析共享时限和调用次数上限。外部 CLI 可能留下自身运行记录，例如 Codex 的临时会话仍可能更新信任元数据。
- **MF-14** [九场景 A/B/C 评测](tests/eval_v5_abc.py) 比较 A 规则、B 规则加离线关系、C 再加会话和审核。三组保护项危险建议必须为 0。C 的误判废弃率和可操作建议准确率须优于 A 且不差于 B，可理解性评分须 C > B > A。热缓存单项、50 项批量 P95 上限分别为 30 ms 和 300 ms。评测采用本地夹具与程序评分，不能推断真实用户的误判率。

## 扫盘与文件操作

扫盘先核对启动项、常用软链入口、运行进程和本机保护目录。恢复目录、服务数据、开发环境和应用状态会连同子项一起保护。软链目标即使缺失也参与判断。常见目录名、修改时间和未检测到进程都不足以证明可以清理。

模型只能选择实测项目、标注用途和提示额外风险。摘要、报告、问答和操作按钮使用本地核定的结果。旧版快照不再展示历史操作建议。应用包优先读取 60 秒内的本地索引。缺失或过期时由原生扫描器冷扫或增量刷新。没有可用的原生扫描器或刷新失败时，保留 Python 遍历。原生和后备扫描各有 900 秒看门狗，未读完的项目仅展示已统计的部分。

- 目录默认保留，不能直接移入废纸篓。只有完整扫描、通过依赖和占用复核的用户数据目录才能逐项确认外移。
- 扫盘通道禁止删除或外移应用包、图库等封装包及其内部项目，也保护 `~/Applications`。整包卸载使用下方独立协议。可在 `~/.config/macpulse/safety_policy.json` 增补工作室规则。可选键 `project_roots`、`service_trees`、`link_dirs` 和 `recovery_prefixes` 分别指定工程根、服务目录、软链探查目录和恢复目录前缀，值为绝对路径或 `~/` 路径组成的数组。缺省时保留原有保护，配置无效时暂停文件操作。
- 外接卷的保护范围不写死盘名。程序查看当前挂载的本地卷，自动保护各卷根目录下的 `coding`、`服务器` 和迁移过来的 `Users/*/Desktop/Coding`。任意卷下的 `MacMini-恢复-*` 始终受保护。其他目录请写入上述配置。
- 同一配置文件还支持以下可选键。`protected_globs` 在内置规则上追加，命中的目录不能整体外移，内置规则涵盖成片、原材料、剪辑与三维工程、源码、数据库和 `.git`。`render_temp_dirs` 和 `render_artifact_globs` 登记渲染临时目录与中间文件名规则，后者会替换默认值，供「渲染中间层」视图与定向清理使用。`alerts.nas_min_free_pct` 是归档后 NAS 须保留的剩余比例，默认 15，低于 10 按 10 计算。`alerts` 设置磁盘、NAS 和开机时长的提醒阈值，MacPulse 约每 20 秒读取一次，格式无效时采用内置值。`vps_script` 指定 VPS 流量查询脚本。`protected_daemons` 在内置的远程与网络服务名单上追加，见 v4.2。
- 该文件须归当前用户所有，且其他用户和用户组不可写，否则按无效处理并暂停文件操作。`render_artifact_globs` 的每条规则须含至少 3 个字符的名称特征，`*`、`*.mov`、`**/*` 这类宽泛写法会使整份配置失效。
- 原件只会移入所在卷的废纸篓。主卷使用 `~/.Trash`，外接卷使用 `/Volumes/<卷名>/.Trashes/<uid>`。废纸篓的所有权、权限或所在卷不符时停止操作并保留原件，不会改用跨卷拷贝后删除。
- 仅检查指定应用更新缓存中的独立安装包或压缩包。最近七天内变更过、所属程序仍在运行或占用检查失败的文件不能移入废纸篓。操作前仍须确认无需回退。
- 桌面、下载和影片目录直接包含的部分大媒体文件可核对后外移。项目文件内的素材引用可能无法识别，外移前请先确认原路径可以失效。
- 确认后逐项重新检查文件身份、依赖和文件占用。外移在拷贝前和处理原件前分别复核。单独及批量移入废纸篓的操作写入 `~/Library/Logs/MacPulse/trash.jsonl`，包括北京时间、原路径和操作结果。只有 `pending` 记录时需在访达核对。外移另有独立台账。

## M1 原生索引与只读分析

运行 `bash v2/scripts/build_v2.sh` 后，可以在仓库根目录用独立数据库验证索引。以下命令只扫描源码目录，不会安装应用或更新主卷索引。

```bash
helpers="$PWD/build/v2/MacPulse.app/Contents/Helpers"
sample="$(mktemp -d "$PWD/build/index-sample.XXXXXXXX")"
"$helpers/mp_indexer" --root-smoke
"$helpers/mp_indexer" --root "$PWD/v2" --db "$sample/index.sqlite"
"$helpers/mp_indexer" --root "$PWD/v2" --db "$sample/index.sqlite" --incremental
"$helpers/mp_indexer" --root "$PWD/v2" --db "$sample/index.sqlite" --dirty-dirs "$PWD/v2/native"
"$helpers/mp_apfs_ledger"
"$helpers/mp_apfs_ledger" --purgeable
"$helpers/mp_locks" --db "$sample/index.sqlite"
```

- `mp_indexer` 接受绝对路径。主卷默认索引为 `~/.cache/macpulse/disk_index.sqlite`，缓存目录权限为 0700。应用为其他卷按根路径分库。数据库包含文件名和路径，请按本机私有数据保管。冷扫时间与索引占用随文件数增长。
- `--watch` 等待 FSEvents 并持续输出 JSON。显式 `--dirty-dirs` 接受一个或多个目录，只重扫给定目录及新发现的子树，保留未消费事件的游标。移动目录时传入两端的父目录。目录重命名按设备和 inode 跟踪，硬链接只计一次。相同 APFS 块可能属于不同 inode，不能直接把重复簇大小当成可回收量。
- `scanner/index_query.py` 提供 `query_tree`、`inspect_growth_diff` 和 `find_duplicate_files`。下钻分页返回子目录和文件，可传 `spotlight=True` 获取可选语义提示。历史按北京时间自然日保留 14 天。差分只展示至少 10 MiB 的独立增长，上一期没有记录时按零计算。
- `--root-smoke` 只做深度 3 的路径路由验证，单列权限拒绝并跳过用户内容目录。实际可见范围取决于 macOS 授权。账本将可清除容量单列，SMB 只标记可用归档目标。锁检发生权限盲区或调用失败时保守标为占用。

### 无损索引压缩（Scheme B，现已默认启用）

[benchmarks/bench_index_compression.py](benchmarks/bench_index_compression.py) 在同一份磁盘索引的只读快照上重建两套临时数据库：基准记录为 **Scheme A `995.81 MiB` → Scheme B `333.43 MiB`（`-66.52%`）**，校验项 **100% 零偏差对齐**。

Scheme B 已作为 `mp_indexer` 生产结构默认启用（`meta.schema_version = 2`）：保留目录全路径，以 `files(dir_id, basename)` 为 `WITHOUT ROWID` 表主键，对大文件（`>= 1 MiB`）、硬链接（`nlink > 1`）与单目录大子文件（`>= 64 KiB`）使用部分索引；所有文件行、硬链接引用、14 天历史与微小 Ollama 清单全部 100% 无损保留，目录重命名无需改写文件行。旧版 `top_files` 索引在首次更新时自动原子迁移并执行非阻塞 `VACUUM`（1.10 GiB 实机索引约 4 秒无损收缩至 `320.41 MiB`，`-70.86%`）；`scanner/index_query.py` 同时向后兼容读取旧版 `top_files` 索引。数据库本身占用的空间差不计入用户文件的可回收量。

```bash
python3 -B benchmarks/bench_index_compression.py --source "$HOME/.cache/macpulse/disk_index.sqlite" --iters 50
```

## M2 应用资产图谱与可逆搬移

先用 `bash v2/scripts/build_v2.sh` 构建。请使用应用包内的 Python 入口，它们只加载同包的原生助手。以下命令只更新图谱与查询候选，保留原应用。

```bash
contents="$PWD/build/v2/MacPulse.app/Contents"
scanner="$contents/Resources/scanner"
graph="$contents/Helpers/mp_app_graph"
"$graph" scan
"$graph" orphans
# APP_PATH 为需审阅的第三方 .app 的绝对路径
"$graph" footprint "$APP_PATH"
python3 "$scanner/app_uninstaller.py" plan "$APP_PATH"
```

- 图谱保存于私有目录 `~/.cache/macpulse/app_graph.sqlite`。可用 `--db` 指定隔离数据库。孤儿查询列出待核对的支持目录，不自动清理。登录项改为只读解析本机 BTM 磁盘数据库，不调用 `sfltool` 也不触发管理员授权弹窗；若磁盘访问受限或格式不可读会返回 `btm_available=false`，可在系统设置授予「完全磁盘访问权限」或另行查看系统登录项。
- 审阅 `plan` 的完整足迹、同厂引用、登录项和阻断原因后，只有本人明确同意时才执行 `python3 "$scanner/app_uninstaller.py" uninstall "$APP_PATH" --review-token "$TOKEN" --confirm`。再次检查实时图谱和占用后，只移动一个非系统顶层应用。同厂资料、登录项和系统组件留在原位。根组件的审阅脚本只生成文本，不自动执行。按 `uninstall_ledger.json` 的事务编号执行 `python3 "$scanner/app_uninstaller.py" restore "$ID" --confirm` 可从废纸篓还原。要求原父目录身份不变、原路径空闲、废纸篓仍保留该应用。
- 目录限于桌面、文稿、下载、影片或图片下的用户数据子目录。目录内有封装包、数据库、软链、共享硬链接、运行组件、其他挂载点或未能核实的依赖时，外移会被拒绝。确认前请核对工程里的素材引用。命令行工具 `safe_executor.py offload` 要求 `--source`、`--target-volume` 和本次扫描的 `--identity` JSON，整目录另需 `--review-directory`。
- 外移先检查目标文件系统与空间，逐个文件写入并冷读核验 SHA-256，再登记 `~/.cache/macpulse/offload_ledger.json` 并复核源与副本。SMB 仅作归档，可手动指定 `--post-action archive` 保留原件。遇不支持全盘同步的设备，`media_sync=degraded` 表示仅完成较低等级同步。无法安全保留元数据或同步目录时保留原件。中途失败可能留下独立的未发布副本。
- 根据外移台账的 `id` 执行 `python3 "$scanner/safe_executor.py" restore --id "$ID"`。回迁重验归档身份、元数据和全部文件内容，拒绝覆盖现有路径，并保留归档与废纸篓内原件。
- `python3 "$scanner/safe_executor.py" sqlite-vacuum --source "$DB"` 会替换指定的空闲用户数据库。仅支持与私有缓存同卷的本地 APFS 文件，需先关闭使用它的应用。请保留独立备份。任何外部数据库、WAL 或 SHM 句柄，或无法核实占用时均中止。配置改写前可调用 `"$contents/Helpers/mp_transfer" clone "$SOURCE" "$BACKUP"` 创建同卷 CoW 备份。
- `bash scripts/check.sh` 的真实回迁测试使用内置盘的隔离 HOME 和外接盘上的独立测试目录。若仓库在内置盘，请将 `MP_TEST_OUT` 设为可写外接卷上的私有目录。

## M3 扫盘窗口与 Agent

| 标签 | 使用方式 |
| --- | --- |
| 空间大纲 | 在扫描建议和目录索引间切换。先看用途徽章、空间提示和证据，再按需右键标记个人偏好。展开目录时后台预取两层，分批加载更多。封装包只读。全选范围是本次扫描允许移入废纸篓的候选项。 |
| 应用卸载台 | 查看应用足迹、厂商共用资料、开发者软链和孤儿候选。确认前重新核验图谱和占用。卸载台账提供还原和系统组件脚本预览，脚本不会自动执行。 |
| 治理与外移 | 查看处方、外移、回迁、暴涨目录、重复簇、外部提案、渲染中间层、应用垃圾、旧安装包和模型副本。重复簇合并同一 inode 的多个路径，APFS 共享块可能使实际释放量低于文件大小之和。 |
| AI 顾问与权限 | 查看完全磁盘访问状态。完成扫描后选择在线模型，输入问题或选快捷问题。对照回答下方的本机核验卡片，只有确认后才记录建议的个人偏好。 |

在线问答最多四轮、共十次只读取证。除目录、文件、增长、占用、应用足迹和挂载卷等探针外，顾问还可核对项目活跃度，按授权查找关联会话、核实片段。下钻结果写入独立的 `last_drill_*.json`，保留最近一次全盘快照。

Gemini 的 Hydrogen、Neon、Carbon 走 `agy/gemini-4-*`，默认网关为 `127.0.0.1:18860`。仅在预检失败或确定请求尚未发送时回退到 `agy` CLI。另可显式选择 `codex/gpt-6.3-astra` 或 `claude/claude-opus-5-5`。选择 `rules-only` 可关闭模型调用。四维授权单独控制会话调研和工作画像的使用。

### 本机 stdio MCP v2

在 Claude Code、Codex 或 Antigravity 中配置本机 stdio 服务。命令为 `python3`，参数依次为 `-B` 和包内 [macpulse_mcp.py](scanner/macpulse_mcp.py) 的绝对路径。安装版入口位于 `/Applications/MacPulse.app/Contents/Resources/scanner/macpulse_mcp.py`。也可以直接验证构建版。

```bash
bash v2/scripts/build_v2.sh
server="$PWD/build/v2/MacPulse.app/Contents/Resources/scanner/macpulse_mcp.py"
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"local-check","version":"1"}}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | python3 -B "$server"
```

检查 `initialize` 返回的 `serverInfo.version` 与 `tools/list`。v2 提供八个只读工具和一个只写审阅记录的工具。按实际 `inputSchema` 传参。查询过滤敏感路径、凭据名和微信标识。遇到 `coverage.complete=false` 时须说明覆盖缺口，不能从空结果推断没有文件或依赖。

| 工具 | 用法与限制 |
| --- | --- |
| `macpulse_telemetry` | 无参数。读取本机硬件数值及四池额度，检查 `stale` 和各池可用性 |
| `macpulse_disk_overview` | 无参数。核对主卷 APFS 闭合账本、最近一次扫描归因、已挂载本地外接卷和治本建议 |
| `macpulse_targeted_candidates` | 四类定向候选，`limit` 为每组 1–20 个示例，默认 5。核对组内覆盖率和 `eligible_bytes`，模型副本只读 |
| `macpulse_context_summary` | 传 `path`，读本地关系标签、证据计数和覆盖范围。仅授权后附带已有索引的会话提及计数，另看 `session_coverage`。未授权返回 `session_context_authorized=false` |
| `macpulse_disk_tree` | 传 `path` 下钻索引，列出子目录和大文件。外接卷使用实际挂载路径 |
| `macpulse_find_files` | 按 `path`、文件名通配符 `pattern`、逻辑大小下限 `min_bytes` 查单卷文件 |
| `macpulse_growth_diff` | 主索引按北京时间比较增长，可传整数日桶 `from_day`、`to_day`，只列至少 10 MiB 的增长 |
| `macpulse_app_remnants` | 列出未匹配到应用别名的 Application Support 目录，仅作核实线索 |
| `macpulse_propose_plan` | 提交 `items`，每份 1–16 个不同路径。每项必填 `path` 和 `action`（`trash` 或 `move_external`），可附 `reason`（最多 200 字）及 `verdict_tag`（`obsolete`、`archive`、`cache`、`review`） |

**官方 Skill** 位于 `~/.agents/skills/macpulse-disk-advisor/SKILL.md`，可由支持该目录的客户端发现，也可指定路径加载。示例请求为「用 macpulse-disk-advisor 查主卷最近的增长，优先保留还在返工的项目，按能核实的回收量排，先别提交提案」。

用户要求送审时，Skill 为每项附上理由和标签。MacPulse 在本地审核外部提交的文字及动作，核对身份、保护规则、占用和容量，在 `~/.cache/macpulse/plans/` 写入 `0600` 记录。每份有效 10 分钟，最多保留 32 份。`review_only=true` 且 `executed=false` 表示已送审、未执行。用户在「治理与外移 → 外部提案」查看，重新扫描并逐项确认。执行前须再做 TOCTOU 复核，文件身份变化、依赖或占用冲突、目标容量不足均会阻止操作。外部 Agent 禁止直接执行 `rm`、搬移文件或绕过护栏。

实时遥测要求运行含 v4 写端的应用。读端通过包内 `libmp_shm.dylib` 读取 0600 的 `~/.cache/macpulse/telemetry.shm`。请检查返回的 `stale`，写者退出、开机会话失配或数据超时都不能当作当前值。36 KiB 映射含 4 KiB 头和四个 8 KiB 槽，隐藏小组件后仍发布数值。关闭小组件持续 5 秒释放面板，仅被其他窗口遮挡时保留。

## M4 硬件遥测与四池额度

后台通过 IOKit 采集 GPU 利用率、已分配字节和原生 NVMe 设备的合计读写速率。进程内存使用物理脚印。HTTP、Prometheus 和 MCP 仅传递最大进程物理脚印数值。设备不可读或速率尚无基线时请先检查对应的可用标志。参见[本机实测与部署记录](docs/OPTIMIZATION_V40.md)。

`/api/v1/ai-quota` 保留 `claude` 和 `codex`，增加 `agy_gemini` 与 `agy_claude_gpt`。后者在 SHM 和 MCP 中叫 `agy_3p`。使用 `agy usage --json` 的剩余比例换算已用百分比。额度显示开启时，隐藏态按需刷新 AGY，打开组件或菜单时才触发完整的三路并发刷新。请逐池检查 `available` 和 `stale`。应用偏好 `quotaProxyURL` 或环境变量 `MACPULSE_QUOTA_PROXY` 指定代理后，额度请求只走该代理，地址无效时不发请求，也不回退直连。值为 `direct` 时仅用直连。两者都未设置时，依次从 `HTTPS_PROXY`、`ALL_PROXY` 和系统代理（含 PAC）寻找候选，并保留直连回退。

运行 `bash scripts/check.sh` 可验证真实 stdio 管道、共享内存并发、离线 AppKit、各阶段回归和签名。Python 3.14 和系统 Python 3.9 各自发现并运行 `tests/test*.py`，再单独运行 `tests/eval_v5_abc.py`。L-02 在两版解释器上取消环境中的字节码保护，逐个进程加载包内所有 `scanner/*.py`，确认未生成 `__pycache__` 后复验签名。问答默认使用模型替身。

## v4.1 进程、网络存储与系统告警

- **进程面板**：默认按应用聚合，例如 `ffmpeg ×4`，可切回单个进程。面板打开时，或采样发现有超过 60% 单核的占用无法归到当前用户时，才运行 `/bin/ps` 补充其他用户的进程。它们标为 `[系统]`，仅供查看。`ps` 的 CPU 数值是系统给出的衰减平均值，与本用户进程的区间采样口径不同。
- **脚本名**：点选自己的进程后才读取启动参数，按 `argc` 截止，不读环境变量，只显示首个脚本的文件名。
- **进程操作**：可降为后台优先级、恢复，或发送 `SIGTERM`，每次都需确认。执行前再次核对 PID 与启动时间。系统组件、其他用户的进程和 MacPulse 自身不可操作。聚合行的操作只影响标明的那一个 PID。
- **换页**：Swap 占用高但没有压力和换页时，内存面板标为历史残留。持续换入换出才按换页抖动处理。
- **SMB 容量**：只读取内核缓存的挂载记录，不向服务器发请求，因此离线的 NAS 不会卡住界面。数值可能滞后，最多显示 4 个共享，85% 和 92% 变色。
- **系统告警**：可在设置中关闭，首次真正需要提醒时才请求通知权限。同一条件同一级别 30 分钟内不重复。

| 条件 | 提醒 | 解除 |
| --- | --- | --- |
| 系统盘可用空间 | 低于 15 GB，低于 10 GB 为严重 | 回到 18 GB，严重级回到 13 GB |
| SMB 已用比例 | 达到 85%，达到 92% 为严重 | 降到 80% |
| 持续换页 | 超过 30 秒 | 换页停止 |
| CPU 总占用 | 90% 以上超过 60 秒，附占用最高的进程 | 低于 80% |
| 开机满 14 天 | 同时 Swap 达到严重值、内存压力持续，或 WindowServer 达到 1.5 GiB | 条件消失 |

## v4.1 定向清理、NAS 归档与治本项

列表来自最近一次扫盘的索引，逐项确认，从不预先勾选。点击「移入废纸篓」后，`safe_executor.py trash-targeted` 只接收类别、路径和文件标识，重新推导规则并在改名前后两次核对全部条件，再原子移入同卷废纸篓并登记台账。任何一项无法证实即中止，普通目录仍不能直接移入废纸篓。

| 视图 | 可移入废纸篓的范围 | 额外条件 |
| --- | --- | --- |
| 渲染中间层 | `overlay_chunks`、`.render_tmp`、`render_tmp`、`tmp*` 或 `render_temp_dirs` 内符合 `render_artifact_globs` 的条目，以及 `overlay_chunks` 目录本身 | 内部文件 72 小时无写入，不含受保护内容，同目录及上两级的剪辑工程未引用，ffmpeg、render_overlay、After Effects、剪映均已退出 |
| 应用垃圾 | Claude `claudevm.bundle`，剪映 `Cache` 下的 `effect`、`sticker`、`music_cache`、`temp`，`/private/tmp` 中的无头 Chrome 目录，Chrome 的 `Cache` 与 `Code Cache` | Claude 镜像 14 天无写入，无头 Chrome 48 小时无写入且 `SingletonLock` 记录的进程已不存在，对应应用均已退出 |
| 旧安装包 | 「下载」「桌面」中 20 MB 以上的 `.dmg`、`.pkg` | 7 天前下载，未挂载，同名应用已安装且安装时间不早于安装包 |
| 模型副本 | 无，仅供查看 | 列出 Hugging Face 与 Ollama 中同族的多精度、多快照 |

- 所有条目还要求 `mp_locks` 未发现打开的句柄。Chrome 的 `Service Worker/CacheStorage` 只显示占用，请在 `chrome://settings/content/all` 按站点清理。
- 外移弹窗分为本地外接盘和 NAS 两组。NAS 只接收校验过的归档副本，原件保留。没有可用的本地外接盘时，只要 NAS 余量满足下述红线，扫描结果仍可进入归档。归档后剩余空间须不低于 `max(20 GiB, min(250 GiB, 总容量 × 比例))`，Python 与 `mp_transfer` 各自检查一次。写入时先用同目录的 `.macpulse_part_<pid>_<ts>`，核验后改名，失败时清理。
- 处方新增 Chrome 多版本、Spotlight 状态提示，以及「停止在网络盘写入 .DS_Store」。后者的原值保存在 `~/.cache/macpulse/tweaks_backup.json`（0600），可用 `revert-fix --fix-id ds_dont_write_network_stores` 或处方中的按钮恢复，重新登录后生效。
- 开启系统告警后，每 7 天在无人操作 5 分钟以上且 CPU 低于 30% 时发送一条磁盘体检摘要，由 `cockpit.py weekly` 只读生成，不改动任何文件。

## v4.2 保护标记、诊断包与启动前检查

**渲染前检查**：`MacPulse --preflight` 在加载界面之前用纯 C 完成判断，输出一行 JSON，可放在渲染脚本开头。

```bash
"/Applications/MacPulse.app/Contents/MacOS/MacPulse" --preflight --min-free-gb 20 --max-swap-ratio 0.35 --volume / || exit 1
```

退出码 0 为通过，2 为空间不足或 Swap 占内存比例过高，1 为参数错误或无法读取。GB 按十进制计算，只认 `statfs` 的物理可用空间，不含可清除缓存。

**保护目录**：扫盘结果每行有「🔒 保护此目录」，两种方式都会让目录及全部子项禁止清理和外移。

- 放置标记：在目录内新建空文件 `.macpulse-protect`。检查会从目标及其真实路径逐级向上找到所在卷的根，删除该文件即解除。
- 仅记录路径：写入 `~/.config/macpulse/pinned_decisions.json`（0600），键为 `keep_paths` 和 `protected_dirs`。文件可被他人写入、是软链或内容无效时，全部路径按受保护处理。
- 命令行为 `safe_executor.py protect-dir --path <目录> --mode sentinel|pin`。

**受保护的后台服务**：`tailscaled`、`clash`、`mihomo`、`uuremote`、`raft`、`phone-publish`、`session-bridge` 等进程在进程抽屉中不显示降级和停止按钮，执行层同样拒绝。名称从单词开头匹配，解释器进程按所运行的脚本路径判断。

**脱敏诊断包**：「导出 ▾」菜单或 `smart_disk_scan.py diag-bundle --out <文件.json> [--scan-file <json>]`，权限 0600。内容包括账本、快照、占用最高的项目、专项摘要、处方、近期增长、系统压力和渲染与浏览器进程计数，不含命令行。链接参数、密钥、令牌、邮箱、`wxid_*` 和账号名会被替换。文件名与目录名仍会保留，转交前请核对。

**空间没有增加时**：移入废纸篓只提示清空后才释放。命令清理后的实际增量不足预期 40% 时，会列出时间机器快照、更新快照或 APFS 共享块等原因。操作记录会在清空废纸篓后 24 小时内给出同样的对比。系统卷可用空间低于 45 GiB 时，待装更新的处方改为先清出 50 GiB 再重启。

| 新增范围 | 条件 |
| --- | --- |
| Electron `Partitions/<分区>/` 内的 `Cache`、`Code Cache`、`GPUCache` 等纯缓存 | 50 MB 以上，同名应用在「应用程序」中且已退出。分区根目录与登录状态始终锁定 |
| 剪映草稿的 `Resources/combination`、`Resources/proxy`、`proxy` | 整个草稿 21 天无修改，剪映已退出，无打开的句柄。人声分离、抠像等算法结果可能来自付费云端，不在范围内 |
| FCP 资源库的 `Render Files`、`Transcoded Media/Proxy Media` | 整个资源库 21 天无修改，Final Cut Pro、Compressor、Motion 已退出 |

- 名为 `scratch`、`tmp`、`temp` 的目录若含 14 天内或超过 100 MB 的音视频、工程文件，其中项目只供查看。其下的 `overlay_chunks`、`render_tmp` 子目录仍按原规则处理。`*full_rgba*.mov` 在 72 小时内有变化时锁定。
- 模型副本视图会标出被其他目录软链引用的共享数据宿主、硬链接占用，以及源码中的引用位置。源码查找限时 1.5 秒，只给出文件、行号和关键词，未从 iCloud 下载的文件直接跳过。
- 处方新增 Chrome 后台运行提示、渲染编码建议和清空废纸篓前的近 72 小时文件提醒。SQLite 检查区分适合 `VACUUM` 的空闲页与需要检查点的大 `-wal`，只给出建议，不代为执行。

## v4.2 逐簇 CPU、系统更新哨兵与占用处理

**逐簇 CPU**：有两种以上核心时，CPU 详情显示 `E-Core 12% · P-Core 45% · S-Core 30%`，没有的核心类型不显示。拓扑在启动时从 IORegistry 的 `cluster-type` 读取一次，再用 `hw.perflevel*.name` 校正名称。两者都不可用时只显示整体占用。逐簇采样在冷路径，不进入 `mp_tick`。

**系统更新哨兵**：每 5 分钟读取一次 Preboot、Update 与 VM 卷的占用，主盘空间紧张时改为每分钟一次，无需扫盘。当 Preboot 达到 15 GiB，或 Update 卷达到 512 MiB 且 Preboot 达到 5 GiB 时，面板顶部提示系统更新占用空间并可打开软件更新；常规新版 macOS 约 8–12 GB 的 Cryptex 基准不再误报。

**多个问题并存**：磁盘、内存、Swap、CPU、温度与 Preboot 分别判断，标题显示最严重的一项，如「主盘空间不足 +2 项」，悬停可看全部原因。`/api/v1/telemetry` 与 `/api/v1/all` 增加 `cpu.clusters`、`apfs_system` 和 `health.issue_count`、`crit_mask`、`warn_mask`。`/metrics` 增加 `macpulse_cpu_cluster_pct`、`macpulse_preboot_bytes` 和 `macpulse_health_issue_count`。位值依次为磁盘 1、内存 2、Swap 4、CPU 8、温度 16、Preboot 32。共享内存 v4 和 `macpulse_telemetry` 在同一份快照中提供 `health_warn_mask`、`health_crit_mask`。旧采集器没有详细原因时返回 0。若综合健康有预警且预警掩码为 0，SessionMesh 暂缓新的原生任务。

**优雅退出占用应用**：移入废纸篓、外移或定向清理时，如果条目只被普通应用占用，窗口会询问「跳过」或「优雅退出并继续」。

- 退出请求等同于按 ⌘Q，未保存的内容由应用自己询问。MacPulse 不会强制结束应用。
- 最长等待 10 秒，界面不会卡住。应用及其包内辅助进程全部退出，并再次确认没有打开的句柄后，才从头重新执行原操作和全部检查。
- 超时、占用者是命令行工具、系统组件、受保护的后台服务或无法核实时，操作中止并提示手动保存后退出。
- 外移一旦选定目标路径就不再自动重试，需先核对副本。
- 「应用垃圾」等视图中仅因应用未退出而锁定的条目，按钮为「优雅退出并继续…」。退出后列表会刷新，再按平常的方式确认。
- 扫描时已被占用的条目没有清理按钮，请退出应用后重新扫描。`safe_executor.py blockers --source <路径>` 可只读查看占用者。

**高对比度与无障碍**：设置中新增「高对比度」主题，使用不透明深色背景、白色文字与清晰边框。系统开启「减少透明度」时自动切换，关闭后恢复所选主题。开启「减弱动态效果」时停用动画。处方会显示这两项的当前状态，并可打开辅助功能设置，MacPulse 不代为修改。

**应用使用情况**：「应用足迹」为「应用程序」中的应用标出休眠、近期使用或未知。

| 标签 | 依据 |
| --- | --- |
| 休眠 N 天 | Spotlight 索引正常，且最后使用日期在 90 天以前 |
| N 天内用过 | 最后使用日期，或该应用的 `Saved Application State`、`Preferences` 在 90 天内有变化 |
| 使用情况未知 | `mdutil -s /` 显示索引关闭、只读或异常，或没有有效日期。不代表可以卸载 |
| 不评估 | 系统应用、浏览器、通讯软件、受保护的服务、已标记保护或正在运行的应用 |

iMovie、库乐队等由系统安装的 `root:wheel` 应用不提供移入废纸篓，请前往 系统设置 → 通用 → 储存空间 → 应用程序 卸载。`/Library` 下的库乐队、Logic 与 Apple Loops 素材库单独列出占用、可写性和使用它的应用，仅供审阅。

## v3.1 性能基准

本机 5,200 个文件样本，使用窗口优先选择的 Python 3.14.4。首次扫描加一次子目录查询从 39.01 ms 降至 14.39 ms。单独复用同一次扫描的子目录摘要耗时 0.905 µs。原生完整采样间隔 210 ms 时，中位数从 79.50 µs 变为 82.00 µs。完整文件内容校验比原先抽查 3 个文件耗时更多。

[30 个优化维度、实测范围和复测方法](docs/OPTIMIZATION_V31.md) · [原始分轮结果](benchmarks/optimization_v31.json)

```bash
# 本地测试、编译和签名检查，保留现有安装与运行进程
bash scripts/check.sh

# 只用本机规则扫描。默认会写入当前用户的扫盘缓存（请先用 build_v2.sh 构建）
APP="$PWD/build/v2/MacPulse.app"
python3 -B "$APP/Contents/Resources/scanner/smart_disk_scan.py" scan --volume / --model rules-only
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

- [v2/native/](v2/native/) 提供 C11 扫盘索引、APFS 账本和进程占用检查，原生程序签名后打包至 `Contents/Helpers`。
- [v2/core/](v2/core/)：纯 C11 零分配遥测内核 (`mp_core.h` / `mp_core.c`)
- [v2/ui/](v2/ui/)：纯 Objective-C AppKit + CoreAnimation 界面（含 `MPSettings` / `MPGauges` / `MPQuotaMonitor` / `MPCodexAccountManager` / `MPDiskScanWindowController` / `MPDashboardView` / `MPWidgetController` / `MPProcInspector` / `MPNetVolumes` / `MPAlertManager` / `MPGracefulQuit` / `main.m`）
- [scanner/smart_disk_scan.py](scanner/smart_disk_scan.py) 负责扫描、下钻、问答和报告，提供 `context-status`、`context-consent`、`context-purge` 和 `memory` 入口。授权、索引、用户标记和执行权限分开处理。
- [VERSION](VERSION) 是应用版本来源。构建时写入 `Info.plist` 和 `MP_APP_VERSION` 编译宏，同时复制到 `Contents/Resources/VERSION` 供 MCP 读取。v5.0.1 对应 `CFBundleVersion=14`。
- [v2/scripts/build_v2.sh](v2/scripts/build_v2.sh)：增量编译、打包、签名与原子安装脚本（`-O3 -flto`）。删除范围仅限构建目录内应用包的 `Helpers`、`Frameworks`、`Resources/scanner`，以及安装时的临时交换目录。
- [scripts/check.sh](scripts/check.sh)：完整回归测试，构建产物写入独立的临时目录，不覆盖 `build/v2`
- [service/](service/)：本机服务定义与运维脚本（`com.giftedprofessor.macpulse.plist` + `macpulse-service.sh`）
- [docs/](docs/)：项目管理章程、架构设计、分阶段 Spec（WP1–WP4）、优化日志与完整基准报告
- [benchmarks/](benchmarks/)：v1/v2 可复现微基准测试与长时内存/泄漏压测脚本
- [scripts/macpulse-fleet.py](scripts/macpulse-fleet.py)：本机与 Tailscale 车队遥测客户端（Keep-Alive、ETag `304`、先探测无鉴权 `/health` 再拉取 `/api/v1/all`，支持 `--local`、`--vps`、`--fleet`、`--metrics`、`--watch`、`--timeout`）。
- [Sources/](Sources/) 与 `scripts/build.sh --legacy-v1` 为已归档的 v1 基线，不再用于日常构建；日常构建直接使用 [v2/scripts/build_v2.sh](v2/scripts/build_v2.sh) 与 [AppIcon.icns](v2/resources/AppIcon.icns)。

## GPT / Codex OAuth 切号与未配置自动隐藏

MacPulse 内置 **零反代 GPT / Codex OAuth 切号**，以及对所有外部依赖模块的**未配置自动隐藏**：

- **纯 OAuth 直连切号**：点击「AI 额度」卡片中的 `Codex` 行可展开内联切号抽屉（或右键菜单栏/桌面组件打开「GPT OAuth 切号」子菜单）。切号仅原子替换 `~/.codex/auth.json`（`0600`），不修改 `~/.codex/config.toml`，不走反代；切号后立即向新账号刷新 Codex 额度。
- **双模自动适配**：
  - 本机已安装 `magpie` 时，通过 `MAGPIE_NO_KEYCHAIN=1 magpie accounts ...` 与 Magpie 共用账号库与锁，避免轮换 `refresh_token` 互顶。
  - 未安装 `magpie` 时，启动或刷新列表不会把当前登录凭据自动加入原生账号池。主动添加账号或切号时，凭据会以明文保存在本机 `~/.config/macpulse/codex_accounts.json`（权限 `0600`）。添加使用临时 `CODEX_HOME` 调用 `codex login`，切换前回存当前账号的最新凭据。请勿分享此文件。
- **未配置自动隐藏与按池自定义展示（新机开箱干净）**：
  - **AI 额度卡片**：仅显示本机已登录或已安装的池（Claude / Codex / AGY），未登录/未安装的池不占位；四池均未配置时整张卡片自动隐藏。可在设置抽屉的「AI 展示项」按需单独开关 `Claude`、`Codex`、`Gemini`、`AGY 3P`（持久化于偏好 `aiQuotaPoolMask`），卡片与精简条自动伸缩高度。
  - **VPS 流量卡片**：无节点配置/缓存/远程 URL 时自动隐藏，不显示空白占位或报错。
  - **右键菜单**在启用 AI 额度且存在 Codex 登录、账号库或相关 CLI 时显示「GPT OAuth 切号」。缺少 `~/.local/session-mesh-compute/` 下的策略和状态文件时隐藏「算力共享」。

### 从源码安装并启动

```bash
git clone https://github.com/gifted-professor/MacPulse.git
cd MacPulse
bash service/macpulse-service.sh build-install
# 可选：注册开机自启 LaunchAgent
bash service/macpulse-service.sh install-agent --bootstrap
```

新 Mac 编译启动后，系统监控、硬件条和本地规则扫盘即可直接运行；后续可在设置里开启对应卡片，按需登录 `claude` / `codex` / `agy`、配置 `~/.config/studio-ip/vps_quota_config.json`（或通过 Tailscale 指向主机的 `vpsQuotaURL`），对应卡片与菜单会自动出现。

## 本机服务与运行文件分布
| 角色 | 路径 | 说明 |
| :--- | :--- | :--- |
| 已安装应用本体 | `/Applications/MacPulse.app` | macOS App Bundle（`LSUIElement=true`，由 `build_v2.sh --install` 安装） |
| 构建产物 | `build/v2/MacPulse.app` | 默认输出位置，可用 `MACPULSE_BUILD_DIR` 改为其他目录 |
| 开机自启 LaunchAgent | `~/Library/LaunchAgents/com.giftedprofessor.macpulse.plist` | 与仓库 `service/com.giftedprofessor.macpulse.plist` 同源；保持实体文件落在系统盘避免外接盘挂载竞态 |
| 用户偏好设置 | `~/Library/Preferences/com.giftedprofessor.macpulse.plist` | `defaults read com.giftedprofessor.macpulse` |
| AI 额度无密缓存 | `~/.cache/macpulse/macpulse_quota_cache.json` | 仅存纯数值摘要（`0600` 权限，零 Token），并共享读写 `~/.claude/codex_rate_limits.json`。首次开启额度监控时从旧位置 `~/.claude/macpulse_quota_cache.json` 迁移 |
| 扫盘缓存与搬移台账 | `~/.cache/macpulse/` | 本地扫描快照和 `offload_ledger.json`。文件中包含项目路径 |
| 用户确认的标记 | `~/.config/macpulse/user_context_memory.json` | 保留、待归档、确认废弃，可撤销 |
| 调研授权 | `~/.config/macpulse/context_consent.json` | 四项权限、来源、排除路径与保留天数 |
| 会话关联索引 | `~/.cache/macpulse/context/context_index.sqlite` | 本机私有缓存，清理索引不删除原会话 |
| MCP 审阅提案 | `~/.cache/macpulse/plans/` | 有时限的待核实记录，不自动执行 |
| 废纸篓操作日志 | `~/Library/Logs/MacPulse/trash.jsonl` | 首次操作时创建，记录本应用内的逐项结果，不跟踪访达中的手动操作 |
| 运行日志 | `~/Library/Logs/MacPulse/macpulse.out.log` 和 `macpulse.err.log` | LaunchAgent 标准输出与错误日志，目录权限 0700。服务脚本启动应用前，把超过 5 MiB 的日志改名为 `.1`（0600），只保留一份旧日志 |
| 服务脚本锁文件 | `~/.cache/macpulse/.service.lock` | 权限 0600，防止两个终端同时启停或安装。脚本退出后自动失效，文件可以留着 |
| SSH 复用套接字 | `~/.cache/macpulse/ssh/cm-%C` | 目录权限 0700，路径过长时跳过复用 |

## 构建、安装与服务管理

从源码构建需要 macOS 13 或更新版本、Xcode 命令行工具和 Python 3.9 或更新版本。完整回归另需可由 `python3.14` 或 `python3` 找到的 Python 3.14，以及系统 `/usr/bin/python3` 3.9。在线模型需要配置对应网关或 CLI。处理文件前请核对实际路径和目标卷。

VPS 流量卡片的命令行后备脚本没有内置路径，依次读取环境变量 `MACPULSE_VPS_SCRIPT`、偏好设置 `vpsScriptPath` 和 `safety_policy.json` 中的 `vps_script`，并兼容旧键 `vpsQuotaScriptPath`。未配置或脚本不存在时不报错，有缓存则显示为旧数据。

仓库中的 LaunchAgent plist 是模板，安装脚本会将日志路径展开为当前用户的绝对路径。启用 HTTP 接口时默认使用端口 `18791`。本机客户端如需访问，可先退出应用，在终端运行 `defaults write com.giftedprofessor.macpulse enableLocalAPI -bool true`，再重新打开。将 `true` 改为 `false` 可关闭。Tailscale 接口由独立偏好 `enableTailscaleAPI` 控制。健康检查 `/health` 无需令牌。未设置 `apiToken` 时，能访问监听地址的设备或本机进程也可读取监控数据。请先配置访问控制再决定是否开放。

在应用内关闭「开机自动启动」会删除 `~/Library/LaunchAgents` 中的 plist，随后的处理取决于当前实例由谁启动：

- **由 launchd 启动**：执行 `launchctl disable`，当前实例继续运行，不会退出。下次登录不再自动启动。
- **手动打开**：用 `launchctl bootout` 卸载作业，当前实例不受影响。

重新打开开关，或执行 `install-agent --bootstrap`，都会先用 `launchctl enable` 解除禁用。

```bash
# 在仓库根目录执行。仅构建时无需安装或启用后台服务
bash v2/scripts/build_v2.sh

# 仅构建到其他目录，保留 build/v2
MACPULSE_BUILD_DIR=build/release bash v2/scripts/build_v2.sh

# 1. 查看运行状态 / 安装一致性 / LaunchAgent / 偏好 / 额度缓存
bash service/macpulse-service.sh status

# 2. 重新编译并安装到 /Applications/MacPulse.app 后自动启动
bash service/macpulse-service.sh build-install

# 3. 启停与 LaunchAgent 同步
bash service/macpulse-service.sh restart
bash service/macpulse-service.sh install-agent --bootstrap

# 4. 命令行独立运行 Gemini AI 智能扫盘（使用应用包内入口；同样可在 MacPulse「存储空间」点 ✦ AI 扫盘）
APP="/Applications/MacPulse.app"  # 仅构建未安装时改为 "$PWD/build/v2/MacPulse.app"
python3 -B "$APP/Contents/Resources/scanner/smart_disk_scan.py" scan --volume / --model agy/gemini-4-hydrogen --md-out "$HOME/.cache/macpulse/macpulse_scan.md"
python3 -B "$APP/Contents/Resources/scanner/smart_disk_scan.py" ask --model agy/gemini-4-hydrogen --question "桌面录屏和 AE 缓存怎么处理最稳？"

# 5. 查询已启用 HTTP 接口的本机或 Tailscale 设备
python3 -B scripts/macpulse-fleet.py --local --fleet
```

**签名连续性**：macOS 按应用的 Designated Requirement 记录完全磁盘访问权限。安装前会比较新旧两版，不一致时在停止旧版之前中止，原应用继续运行。确需变更时，降级为 ad-hoc 签名传入 `--allow-adhoc`，更换证书传入 `--allow-dr-change`，之后需重新授予权限。已安装版本本身是 ad-hoc 签名时只提示，不拦截。两个参数也可以接在 `build-install` 后面。

**服务脚本的返回值**：`start`、`restart` 和 `install-agent --bootstrap` 在应用未能启动，或启动后随即退出时返回非零。其他终端正在启停或安装时最多等待 15 秒，可用 `MACPULSE_LOCK_TIMEOUT` 调整秒数。`status` 和 `logs` 只读，不受影响。脚本与应用使用同一套 Python 查找顺序：Homebrew、`/usr/local`、Xcode 命令行工具。

**回归测试的延迟门禁**：`scripts/check.sh` 默认按发布上限的 10 倍判断，避免机器繁忙时误报，耗时照常打印。发布前请在空闲时用 `MP_STRICT_PERF=1 bash scripts/check.sh` 按原上限验证。

## 基准复测
```bash
# 1. C11 遥测延迟 + 零堆分配验证
mkdir -p build
clang -O3 -std=c11 -Wall -Wextra -Werror v2/core/mp_core.c benchmarks/bench_v2.c -framework IOKit -framework CoreFoundation -o build/bench_v2
./build/bench_v2

# 2. 长时内存 / 物理占用 / 泄漏压测（默认 300 秒）
bash benchmarks/soak_audit.sh 180 15 v2
```
