# AI Bro Official Plugins (`AIBro-plugins`)

AI Bro 的独立官方插件仓库与商店索引。

AI Bro 基座通过 `registry.json` 发现可下载插件，从 GitHub Releases 下载并校验 SHA-256 后按需安装运行；所有插件通过统一的 **AIBro Plugin Protocol v1（JSON-RPC 2.0 over stdio）** 与基座通信，不持久化明文密钥、不开放对外 TCP 监听。

## 官方插件列表

| 插件 ID | 名称 | 语言/形态 | 能力 |
|---|---|---|---|
| `com.aibro.plugin.ai-subscriptions` | AI 订阅 | Go 按需插件（含 macOS Security 签名校验） | 合并监控官方 ChatGPT / Codex 双周期额度与自定义 API 服务，提供独立原生声明式页面、菜单栏弹层与盯盘；单 URL 支持用户命名、录入多把基座 AES-GCM 加密 Key、模型目录与调用诊断（需 AI Bro v2.2.0+） |
| `com.aibro.plugin.local-usage` | AI 用量 | Swift 按需插件 | 增量统计 30 个本机工具的 Token 用量、缓存命中率、工具与模型分布和实测生成速度。1.5.0 支持 AI Bro v2.2.0+。基座声明 `ui.linkedProbe` 时提供按小时、7 天、30 天、90 天和全部历史的联动时间轴。旧基座保留原分析页。 |
| `com.aibro.plugin.mac-monitor` | AI 环境 | Swift 常驻陪伴插件 | 实时监控网速曲线、代理/VPN、CPU/GPU 与各核心柱阵、内存与 Swap、磁盘读写与 SMART、本机电源/SMC 功耗、蓝牙外设电量与高占用应用；支持 AI 软件与本机 CLI 检查/一键更新（含签名主体校验与可选静默更新）、屏幕常亮、外接显示器开关及免密深度清理（需 AI Bro v1.1.0+，曲线与柱阵需 v1.2.2+） |
| `com.aibro.plugin.ai-tasks` | AI 任务 | Swift 常驻陪伴插件 | 只读展示会话状态、时长和活动变化。最近任务按插件原有策略显示，活动采样只在当前进程内保留（需 AI Bro v1.3.1+） |
| `com.aibro.plugin.attendance` | 工作助手 | Swift 常驻陪伴插件 | 一键打卡（当日持续实时计时，多次点击不中断、仅更新首末打卡时间，次日自动按首末结算）、工作日一键按亮屏首尾补齐空白考勤（支持可选锁定公司 Wi-Fi 名单，仅记录在司首末亮屏，带电脑回家用再晚也不补到 23:59；要求 ≥15 分钟有效亮屏，跳过周末、安装前与已清除日期，支持主页面与弹层撤销）、跨夜在岗延续、手动修改、每日/月均工时统计，以及有效亮屏时长（排除锁屏与屏保）与零权限匿名每日键盘敲击次数（需 AI Bro v1.2.4+，自动识别当前 Wi-Fi 名称需宿主开放 `host.wifi`） |
| `com.aibro.plugin.market-trends` | 投资趋势 | Swift 按需插件 | 免 API Key 实时查看纳指 100、标普 500、国际现货黄金（XAU）与国内上金所金价（AU9999）、上证指数、恒生指数的分时 / 5 日 / 30 日示波走势与昨收基准线，支持搜索添加 A 股 / 港股 / 美股自选并钉选顶部菜单栏（需 AI Bro v2.2.0+） |
| `com.aibro.plugin.custom-triggers` | 自定义触发 | Swift 常驻陪伴插件 | 支持通过原生访达或新建表单统一触发本地脚本（`.sh` / `.zsh` / `.py` / `.js` / `.command` / `.scpt` / `.workflow` 等）、macOS `.app` 应用、任意文档/文件夹（支持指定应用打开或访达定位）、自定义 Shell 命令、网址/URL Scheme 与 Apple 快捷指令（不移动或删除原文件），支持后台静默运行、模拟双击的终端窗口交互运行、自定义工作目录与环境变量、防误触二次确认、进程组同步回收，以及间隔 / 每天 / 工作日 / 每周 / 每月 / 一次性 / Cron / 休眠唤醒 / 启动 / 文件变更自动触发（需 AI Bro v1.2.4+，一键呼出访达需宿主开放 `ui.filePicker`） |
| `com.aibro.plugin.google-translate` | 谷歌翻译 | 零进程 WebApp 微应用 | 无框沉浸菜单栏与侧栏谷歌翻译，支持 `⌘⇧V` / 划词一键送译、中英双语入口实时联动、全量 19 变量深度主题（含动态圆角/字体/描边与毛玻璃半透明融合）、展开词典与二级释义深色适配及独立隔离会话（需 AI Bro v2.1.0+，划词送译与双语/承载感知需 v2.7.2+） |

### AI Bro 3.3.1 配套更新

可以先更新基座，也可以先更新插件。插件 ID、最低基座版本和权限保持不变。基座按到期时间统一安排查询，插件负责取数与计算。插件按握手返回的能力选择计时方式，旧版基座继续使用原有机制。按需插件固定到菜单栏后保持运行。

| 插件 | 本次改进 |
|---|---|
| AI 订阅 1.13.2 | 校准额度查询周期，避免启动补查与到期刷新重复。弹窗可以展开查看各把 Key 的余额。 |
| AI 用量 1.5.3 | 打开时检查已有统计和待处理计划，合并重复扫描。 |
| AI 环境 2.6.2 | 根据使用状态调整采样节奏，近期检查过的存储数据可以复用。 |
| AI 任务 1.4.0 | 采集中打开菜单先显示上次完整结果。后台采集完成后自动更新，切换筛选和隐私选项时使用新设置。 |
| 工作助手 2.5.0 | 根据考勤状态和 Wi-Fi 规则安排下一次检查，保留跨日处理。 |
| 投资趋势 1.2.0 | 按开市、休市和查看状态调整刷新时点。 |
| 自定义触发 1.3.0 | 按下次执行时点登记一次唤醒，继续由插件判断是否执行。 |

谷歌翻译保留 1.5.2。它通过基座的网页视图按需显示，无独立轮询进程。

### AI Bro 3.0.4 配套更新

Token、积分与余额按原值切换显示单位，满 1,000 用 k，满 1,000,000 用 M，满 1,000,000,000 用 B。最多保留两位小数，计算和存储保留原始精度。

| 插件 | 版本 | 菜单栏与主窗口 |
|---|---|---|
| AI 用量 | 1.5.0 | 弹层 L2 切换栏直接切换 **24 小时、近 7 天、近 30 天和全部**，并新增联动 `summaryMetrics` 四项核心指标（请求数、缓存命中、解码速度/活跃工具、输入/输出）。累计包含 90 天前仍可读取或已归档的记录。首次补读期间可查看同步进度。 |
| AI 订阅 | 1.10.2 | 各服务只显示自己可用的额度周期，弹层 Codex 表盘附带消耗历史趋势条，API 额度行展示 12 段微条，余额查询失败后可重试。过期账号在管理订阅中处理。 |
| AI 环境 | 2.4.2 | 弹层顶部新增 **本机状态 / 工具与模型 / 空间** L2 切换栏，无需打开主窗即可查看工具更新、本地模型与空间清理；增加内存压力、网络、磁盘和运行时信息，清理前确认范围，进行中显示步骤，完成后查看明细。 |
| AI 任务 | 1.3.2 | 按回合状态筛选，显示工具、事件、耗时及需处理项；弹层任务行支持原地展开阶段里程碑。 |
| 工作助手 | 2.2.2 | 弹层顶部新增 **考勤 / 键盘 / Wi-Fi** L2 切换栏，区分计时与结算，按现有记录显示亮屏、键盘分时柱图、补卡与 Wi-Fi 定时开关。 |
| 投资趋势 | 1.1.2 | 切换分时、5 日、30 日曲线，弹层自选行内置微折线图，展示全部已选品种、获取时间及缓存状态。 |
| 自定义触发 | 1.2.2 | 查看正在执行和已固定的任务，区分停用自动触发与停止当前任务，保留原有确认设置。 |
| 谷歌翻译 | 1.5.2 | 增加原文与译文空间，明确区分离线例句与主动在线翻译。 |

### AI Bro 3.0.2 配套更新

在「产品中心」更新已安装的插件。原有插件 ID、最低基座版本和权限不变，旧基座按支持的能力显示对应页面。

| 插件 | 版本 | 变化 |
|---|---|---|
| AI 订阅 | 1.10.1 | 额度面板只展示可用的周期。登录已过期的账号可在「管理订阅」中处理，真实的 0% 额度仍会显示。 |
| AI 用量 | 1.4.2 | 按来源说明哪些记录需要核实、原因及处理方式。区分用量为零和缺少记录，重新索引前可确认或取消。 |
| AI 环境 | 2.4.1 | 清理前列出范围和影响，结束后分别说明释放的空间、跳过的项目和失败项。进度动效由基座自动选择。 |
| AI 任务 | 1.3.1 | 分开展示正在运行、等待和需要处理的任务。状态变化时同步更新提示，减少过期角标。 |
| 工作助手 | 2.2.1 | 日均工时只计算已结算的工作日。跨夜计时默认显示所属工作日，补卡前可核对天数。减少重复读取设备状态。 |
| 投资趋势 | 1.1.1 | 按品种标出未更新的报价和缓存时间。查看历史曲线后，移开指针或退出键盘选择即可回到最新读数。 |
| 自定义触发 | 1.2.1 | 区分暂停自动执行与停止当前任务。未固定的运行中任务也能单独停止，执行时遵循已有确认设置。 |
| 谷歌翻译 | 1.5.1 | 新增确认收件、改期和回复等本地双语例句。搭配 AI Bro 3.0.2，切换例句时保留草稿，送译前检查整段原文。 |

### AI Bro 3.0.1 配套更新

升级基座后，在产品中心更新对应插件。已关闭自动更新的插件需要手动更新。支持新仪表的页面由基座按握手能力绘制，旧基座仍可使用原有页面。

| 插件 | 版本 | 变化 |
|---|---|---|
| AI 订阅 | 1.10.0 | 同一面板按周期切换，分列本地订阅和 API。提醒阈值可调，快捷添加仅使用地址、Key 和模型。 |
| AI 用量 | 1.4.1 | 选定时间点后直接查看本机来源并进入详细分析。 |
| AI 环境 | 2.4.0 | 系统仪表、开发工具、模型和空间分类显示。可以先查看清理范围，再决定是否开始优化。 |
| AI 任务 | 1.3.0 | 汇总本机会话状态，按已观察到的活动显示轨迹与阶段。 |
| 工作助手 | 2.2.0 | 16 周日历、匿名键盘计数和 Wi-Fi 规则分开管理。关闭计数后，重新启用从新基线开始。 |
| 投资趋势 | 1.1.0 | 拖动曲线查看历史采样，选择显示品种时保留置顶和已有记录。 |
| 自定义触发 | 1.2.0 | 列表可直接管理启用状态、编辑与执行。真实执行沿用各自的确认选项。 |
| 谷歌翻译 | 1.5.0 | 本地双语例句与网页共用入口，输入内容在主动送译后才发往在线服务。 |

定时断网功能现由工作助手提供，旧版独立插件不再单独分发。

> 注：旧版独立插件 `com.aibro.plugin.codex-quota` 与 `com.aibro.plugin.api-quota` 已合并至 `com.aibro.plugin.ai-subscriptions`（通过 `manifest.replaces` 在安装后自动停用旧版并迁移菜单栏绑定，保留旧版目录数据）。旧版源码归档于 `_archive/<slug>/`，只能按显式 slug 构建。

## 目录与基座合同

```text
plugins/<slug>/   活跃插件，每个插件一个独立子目录（源码、测试、manifest.json）
_archive/<slug>/  已被合并替代的旧插件源码
contracts/        AI Bro 基座已发布合同快照（host-changelog.md、host-contract.json、plugin-protocol.md、plugin-visual-spec.md），不手改
scripts/          构建、发布、索引与合同校验工具
```

> **基座最新能力变更日志（所有插件更新前必读）**：开发或更新任何插件前，请先阅读同步自基座的 **[contracts/host-changelog.md](contracts/host-changelog.md)**（按基座版本记录新增 `hostCapabilities`、RPC、声明式 UI 块与 `minHostVersion` 兼容速查表），并严格遵循 [contracts/plugin-visual-spec.md](contracts/plugin-visual-spec.md)（Direction A · 精密工业仪器视觉合同）与 [contracts/plugin-protocol.md](contracts/plugin-protocol.md)，严禁硬编码颜色、Emoji 假图标、毛玻璃假设或自建 WebView。详见 [AGENTS.md](AGENTS.md)。

本仓库与 AI Bro 基座仓库（`AIBro`）完全物理拆分为独立平级仓库，零源码依赖。`contracts/` 是基座已发布版本的只读合同快照，由基座仓库显式运行 `node scripts/contracts.mjs publish ../AIBro-plugins` 写入；`scripts/test-plugin.sh` 与 `scripts/build-and-package.sh` 运行前自动执行 `scripts/lib/contract_tool.py check`，要求快照文档摘要完整、`minHostVersion` 不高于快照 `hostVersion`、握手 `protocolVersion` 与快照一致。插件私有共享代码（`local-usage` 用量模型、`ai-subscriptions` 的 Protobuf 与 `gen/`）由各插件自行维护。构建缓存与本地 Go 工具链统一写入 `.cache/`（缺少系统 Go 时运行一次 `scripts/setup.sh` 即可），本地联调直接在 AI Bro 基座插件中心热挂载 `plugins/<slug>/`。

## 打包与发布

所有官方插件采用**按插件独立的不可变 Release Tag 命名空间**（`<slug>-v<version>`，例如 `local-usage-v1.1.0`、`mac-monitor-v1.3.0`、`ai-subscriptions-v1.1.0`），互不抢占版本号；`registry.json` 仅在 GitHub Release 资产线上 SHA-256 校验通过后，经隔离临时 `git worktree` 原子合并单条索引并推送，彻底避免并发发布覆盖或出现 404 死链。

### 1. 本地测试、构建与预检（不修改 `registry.json`）

```bash
# 构建并本地预检单个插件（自动跑单测、arm64 Release 编译、codesign 校验、tar 安全检查）
# 产物输出至独立隔离目录 dist/<slug>-v<version>/
scripts/build-and-package.sh local-usage

# 或构建全部活跃官方插件
scripts/build-and-package.sh --all
```

### 2. 一键原子发布（推荐）

先提交并推送目标插件目录（`plugins/<slug>/`）的源码与 `manifest.json` 版本号更新，再执行：

```bash
# 先试跑预检（不创建 Release、不推 Tag、不改 registry.json）
scripts/publish-plugin.sh local-usage --dry-run

# 正式发布：单测 → 编译签名 → 打独立 Tag → 上传 Release → 线上回拉校验 HTTP 200 & SHA-256 → 隔离 worktree 仅合并该插件条目并推送 registry.json
scripts/publish-plugin.sh local-usage
```

> 若 Release 已上传成功但最后推送 `registry.json` 时遇到网络中断，可执行 `scripts/publish-plugin.sh <slug> --sync-registry-only` 从线上真实资产重新校验并补齐索引。

### 3. 校验线上 `registry.json` 一致性

```bash
# 快速校验 schema + GitHub Release API + HTTP 可达性
scripts/verify-registry.sh

# 全量下载所有已发布插件包，严格复验 SHA-256、体积、tar 安全与 codesign
scripts/verify-registry.sh --full
```
