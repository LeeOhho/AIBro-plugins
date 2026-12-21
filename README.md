# AI Bro Official Plugins (`AIBro-plugins`)

AI Bro 的独立官方插件仓库与商店索引。

AI Bro 从 `registry.json` 读取可安装插件，下载并核对 SHA-256。当前已发布的七款原生插件通过 JSON-RPC 2.0 标准输入输出与基座通信。谷歌翻译是由基座托管的 `webApp`，没有独立子进程，打开选区只带入草稿，点「发送至 Google」才翻译。插件不保存明文密钥，不开对外监听端口。

[AI 订阅开发手册](docs/ai-subscriptions.md) 按服务列出套餐、额度单位、重置规则、接口字段、显示取舍与回归案例。

## 官方插件列表

### AI Bro 3.7.0 配套版本

[AI Bro 3.7.0](https://github.com/LeeOhho/AIBro-releases/releases/tag/v3.7.0) 为主窗口和菜单栏加入局部动效。更新基座后，已安装的上一版插件也能使用这些动效。本次八款插件同步发布兼容补丁，权限、设置和最低基座版本均保持不变。

在「插件管理」中点「安装」或「更新」。[官方目录](registry.json)中的插件 ID 均以 `com.aibro.plugin.` 开头。各版改动见[变更记录](CHANGELOG.md)。

| 插件 | ID 后缀 | 版本 | 最低基座版本 | 搭配 AI Bro 3.7.0 的体验 |
| --- | --- | --- | --- | --- |
| AI 订阅 | `ai-subscriptions` | [1.17.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-subscriptions-v1.17.2) | 2.2.0 | 切换 Factory 额度池时，只有该服务的读数和重置时间移动。展开服务明细时，箭头随内容转动。 |
| AI 用量 | `local-usage` | [1.8.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/local-usage-v1.8.2) | 2.2.0 | 切换用量范围时，数字和柱图分开落位。点选时段只突出选中列，拖动时读数跟随指针。 |
| AI 环境 | `mac-monitor` | [2.9.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/mac-monitor-v2.9.2) | 1.1.0 | 在本机状态与工具之间切换时，内容按方向移入。按 CPU 或内存排序时，只有表头和进程列表移动。 |
| AI 任务 | `ai-tasks` | [1.7.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-tasks-v1.7.2) | 1.3.1 | 切换或清除筛选时，任务列表跟随生效的选项移动。后台刷新保持原位。 |
| 工作助手 | `attendance` | [2.9.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/attendance-v2.9.2) | 3.4.0 | 翻月时，月份与日历同向移动。打卡只带动今日工时，补卡时突出变化的日期。 |
| 投资趋势 | `market-trends` | [1.5.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/market-trends-v1.5.2) | 3.4.0 | 切换标的或时间范围时，走势按方向展开。点选行情时，光标轻微回弹。 |
| 自定义触发 | `custom-triggers` | [1.6.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/custom-triggers-v1.6.2) | 3.4.0 | 新增任务时整行移入。已有任务返回结果时，只有结果一栏移动。 |
| 谷歌翻译 | `google-translate` | [1.7.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/google-translate-v1.7.2) | 3.4.0 | 切换翻译方向时，两侧语言同步移动，箭头原地旋转。译文返回后单独移入。 |

## 历史版本

### AI Bro 3.6.1

[AI Bro 3.6.1](https://github.com/LeeOhho/AIBro-releases/releases/tag/v3.6.1) 修复了主窗口和菜单栏切换时的重影。已安装下表版本的用户只需更新基座。

### AI Bro 3.6.0 配套版本

[AI Bro 3.6.0](https://github.com/LeeOhho/AIBro-releases/releases/tag/v3.6.0) 和 3.6.1 使用同一组插件。在「插件管理」中，点卡片上的「安装」或「更新」。停用插件会保留数据和顺序。

| 插件 | ID 后缀 | 版本 | 最低基座版本 | 功能与改进 |
| --- | --- | --- | --- | --- |
| AI 用量 | `local-usage` | [1.8.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/local-usage-v1.8.1) | 2.2.0 | 按工具展开模型，区分今天和最近 24 小时。 |
| AI 订阅 | `ai-subscriptions` | [1.17.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-subscriptions-v1.17.1) | 2.2.0 | 按服务和周期查看剩余额度，到期自动补查。 |
| AI 环境 | `mac-monitor` | [2.9.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/mac-monitor-v2.9.1) | 1.1.0 | 磁盘空间并入本机状态，进程可按 CPU 和内存分别排序。 |
| AI 任务 | `ai-tasks` | [1.7.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-tasks-v1.7.1) | 1.3.1 | 区分运行中、待确认和失败，短暂漏读不会误报完成。 |
| 工作助手 | `attendance` | [2.9.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/attendance-v2.9.1) | 3.4.0 | 考勤和月报合页，月历每天显示工时与敲击次数。 |
| 投资趋势 | `market-trends` | [1.5.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/market-trends-v1.5.1) | 3.4.0 | 报价、涨幅和基准一致，历史曲线按真实时间显示。 |
| 自定义触发 | `custom-triggers` | [1.6.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/custom-triggers-v1.6.1) | 3.4.0 | 保留菜单栏显示偏好，运行中的任务可随时停止。 |
| 谷歌翻译 | `google-translate` | [1.7.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/google-translate-v1.7.1) | 3.4.0 | 替换原文后可撤销，交换语言可直接使用当前译文。 |

### AI Bro 3.5.0 配套版本

[AI Bro 3.5.0 更新说明](https://github.com/LeeOhho/AIBro-releases/releases/tag/v3.5.0)

| 插件 | ID 后缀 | 版本 | 最低基座版本 | 功能与改进 |
| --- | --- | --- | --- | --- |
| AI 用量 | `local-usage` | [1.7.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/local-usage-v1.7.0) | 2.2.0 | 按工具展开模型，点击主窗中的条目定位用量高峰。 |
| AI 订阅 | `ai-subscriptions` | [1.16.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-subscriptions-v1.16.0) | 2.2.0 | 按服务排列剩余额度，直接比较各个周期。 |
| AI 环境 | `mac-monitor` | [2.8.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/mac-monitor-v2.8.0) | 1.1.0 | 用数字和小环查看内存与磁盘，按列比较高占用应用。 |
| AI 任务 | `ai-tasks` | [1.6.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-tasks-v1.6.0) | 1.3.1 | 在任务下方直接查看待确认或出错时的处理位置。 |
| 工作助手 | `attendance` | [2.8.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/attendance-v2.8.0) | 3.4.0 | 在菜单栏查看今日敲击和亮屏时间，在主窗逐日查看工时。 |
| 投资趋势 | `market-trends` | [1.4.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/market-trends-v1.4.0) | 3.4.0 | 自选行情区分报价时间和休市状态，光标沿用涨跌配色。 |
| 谷歌翻译 | `google-translate` | [1.6.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/google-translate-v1.6.1) | 3.4.0 | 在菜单栏查看原文和译文，点「发送至 Google」才送译。 |
| 自定义触发 | `custom-triggers` | [1.5.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/custom-triggers-v1.5.0) | 3.4.0 | 区分执行成功、失败和暂无记录，保留运行确认与停止操作。 |

### AI Bro 3.4.5 配套版本

[AI Bro 3.4.5 更新说明](https://github.com/LeeOhho/AIBro-releases/releases/tag/v3.4.5)

- 在 AI 订阅的「添加服务」中点击「从本机导入」，先离线查找和去重。点某一行的「导入」才查询所选服务，其他候选不会发送。
- AI 用量在菜单栏按工具列出模型，切换时段后忽略上一次请求的结果。工作助手在保存失败时恢复原记录，定时切换 Wi-Fi 后核对实际状态。
- 安装或更新后，插件使用与侧栏相同的顺序。早期基座按已有能力显示，仍可手动添加服务。

| 插件 | ID 后缀 | 版本 | 最低基座版本 | 功能与改进 |
| --- | --- | --- | --- | --- |
| AI 用量 | `local-usage` | [1.6.4](https://github.com/LeeOhho/AIBro-plugins/releases/tag/local-usage-v1.6.4) | 2.2.0 | 按工具列出模型。改进写入中、改写和共享记录的去重与统计 |
| AI 订阅 | `ai-subscriptions` | [1.15.5](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-subscriptions-v1.15.5) | 2.2.0 | 从本机导入服务。切换账户后显示该账户的额度，订阅与余额分开显示 |
| AI 环境 | `mac-monitor` | [2.7.3](https://github.com/LeeOhho/AIBro-plugins/releases/tag/mac-monitor-v2.7.3) | 1.1.0 | 查看高占用应用。更新软件、卸载模型后核对结果，清理前复查文件 |
| AI 任务 | `ai-tasks` | [1.5.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-tasks-v1.5.2) | 1.3.1 | 按状态查看任务。修复任务重启后进度跳变和已结束任务再次出现的问题 |
| 工作助手 | `attendance` | [2.7.3](https://github.com/LeeOhho/AIBro-plugins/releases/tag/attendance-v2.7.3) | 3.4.0 | 查看今日考勤、敲击和亮屏。补卡可撤销，保存失败时保留原记录，定时切换 Wi-Fi 后核对状态 |
| 投资趋势 | `market-trends` | [1.3.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/market-trends-v1.3.2) | 3.4.0 | 查看分时、5 日和 30 日走势。修复旧报价覆盖新数据、移除后标的再次出现的问题 |
| 谷歌翻译 | `google-translate` | [1.6.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/google-translate-v1.6.0) | 3.4.0 | 选择方向，点击发送后才访问目标网页 |
| 自定义触发 | `custom-triggers` | [1.4.3](https://github.com/LeeOhho/AIBro-plugins/releases/tag/custom-triggers-v1.4.3) | 3.4.0 | 查看最近一次触发的时间和结果。避免重复执行，显示前过滤敏感输出 |

### AI Bro 3.4.3 配套版本

[AI Bro 3.4.3 更新说明](https://github.com/LeeOhho/AIBro-releases/releases/tag/v3.4.3)

| 插件 | ID 后缀 | 版本 | 最低基座版本 | 菜单栏功能 |
| --- | --- | --- | --- | --- |
| AI 用量 | `local-usage` | [1.6.2](https://github.com/LeeOhho/AIBro-plugins/releases/tag/local-usage-v1.6.2) | 2.2.0 | 按工具列出模型，点选或拖动柱图查看用量。支持 DSH 压缩记录，改进 WorkBuddy 和 Antigravity 历史读取 |
| AI 订阅 | `ai-subscriptions` | [1.15.3](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-subscriptions-v1.15.3) | 2.2.0 | Factory 在一张卡内切换 Standard 和 Core，自动刷新可用的 Factory 登录授权。订阅额度与 API 余额分开显示 |
| AI 环境 | `mac-monitor` | [2.7.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/mac-monitor-v2.7.1) | 1.1.0 | 查看高占用应用的 CPU 和内存用量 |
| AI 任务 | `ai-tasks` | [1.5.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/ai-tasks-v1.5.0) | 1.3.1 | 按状态筛选，待处理项优先 |
| 工作助手 | `attendance` | [2.7.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/attendance-v2.7.1) | 3.4.0 | 查看今日考勤、敲击分时图、亮屏、Wi-Fi 状态及近期记录。可直接打卡、补卡和撤销 |
| 投资趋势 | `market-trends` | [1.3.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/market-trends-v1.3.0) | 3.4.0 | 查看分时、5 日和 30 日走势 |
| 谷歌翻译 | `google-translate` | [1.6.0](https://github.com/LeeOhho/AIBro-plugins/releases/tag/google-translate-v1.6.0) | 3.4.0 | 选择方向，点击发送后才访问目标网页 |
| 自定义触发 | `custom-triggers` | [1.4.1](https://github.com/LeeOhho/AIBro-plugins/releases/tag/custom-triggers-v1.4.1) | 3.4.0 | 查看今天最近一次触发的时间和结果 |

### AI Bro 3.4.0 配套版本

[AI Bro 3.4.0 更新说明](https://github.com/LeeOhho/AIBro-releases/releases/tag/v3.4.0)

| 插件 | ID 后缀 | 版本 | 最低基座版本 | 主要变化 |
| --- | --- | --- | --- | --- |
| AI 用量 | `local-usage` | 1.6.0 | 2.2.0 | 五个时段，峰值与工具、模型构成联动。30 个来源默认自动采集，升级保留旧版明确关闭的来源 |
| AI 订阅 | `ai-subscriptions` | 1.14.0 | 2.2.0 | 分周期显示额度，切换账户只改变查看对象。添加服务只填地址、Key 与模型。移除后可撤销 |
| AI 环境 | `mac-monitor` | 2.7.0 | 1.1.0 | 本机状态、工具与空间。按对象更新，停止模型和清理可再生成缓存前确认影响 |
| AI 任务 | `ai-tasks` | 1.5.0 | 1.3.1 | 按状态筛选，待处理项优先，保留原工具的批准流程 |
| 工作助手 | `attendance` | 2.7.0 | 3.4.0 | 日历、今日考勤与月报按范围提供补卡，跨视图撤销。键盘统计和 Wi-Fi 计划需要用户主动开启 |
| 投资趋势 | `market-trends` | 1.3.0 | 3.4.0 | 选择即加入，移出可撤销。分时、5 日、30 日查看走势，缓存数据带状态 |
| 谷歌翻译 | `google-translate` | 1.6.0 | 3.4.0 | 原生输入共享草稿，明确方向并点击发送后才访问目标网页，无插件子进程 |
| 自定义触发 | `custom-triggers` | 1.4.0 | 3.4.0 | 手动、每天、工作日触发，兼容历史规则。敏感执行需确认，移除可撤销 |

工作助手和自定义触发支持卸载前查询与暂停计划，恢复插件时保持暂停。插件通过 `contracts/` 的协议 v1 快照和宿主协作，构建不读取基座源码。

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

> **基座最新能力变更日志（所有插件更新前必读）**：开发或更新任何插件前，请先阅读同步自基座的 **[contracts/host-changelog.md](contracts/host-changelog.md)**（按基座版本记录新增 `hostCapabilities`、RPC、声明式 UI 块与 `minHostVersion` 兼容速查表），并严格遵循 [contracts/plugin-visual-spec.md](contracts/plugin-visual-spec.md)（原生界面视觉合同）与 [contracts/plugin-protocol.md](contracts/plugin-protocol.md)，严禁硬编码颜色、Emoji 假图标、毛玻璃假设或自建 WebView。详见 [AGENTS.md](AGENTS.md)。

本仓库与 AI Bro 基座仓库（`AIBro`）完全物理拆分为独立平级仓库，零源码依赖。`contracts/` 是基座已发布版本的只读合同快照，由基座仓库显式运行 `node scripts/contracts.mjs publish ../AIBro-plugins` 写入；`scripts/test-plugin.sh` 与 `scripts/build-and-package.sh` 运行前自动执行 `scripts/lib/contract_tool.py check`，要求快照文档摘要完整、`minHostVersion` 不高于快照 `hostVersion`、握手 `protocolVersion` 与快照一致。插件私有共享代码（`local-usage` 用量模型、`ai-subscriptions` 的 Protobuf 与 `gen/`）由各插件自行维护。构建缓存与本地 Go 工具链统一写入 `.cache/`（缺少系统 Go 时运行一次 `scripts/setup.sh` 即可），开发联调使用独立的测试目录。

## 每次开发

阅读 [开发与验收](docs/development.md) 和对应插件目录的 `AGENTS.md`。日常用 `scripts/test-plugin.sh <slug>`，全部在用插件和检查脚本用 `scripts/test-plugin.sh --all`。检查会核对合同、分层、权限、选项默认值和实际通过的回归用例。开发变更记录见 [CHANGELOG](CHANGELOG.md)。

## 打包与发布

每个插件使用独立且不可变的版本标签 `<slug>-v<version>`。先从 GitHub Release 回下载并校验文件大小、SHA-256、包结构与签名，再以最新的 `registry.json` 为基础更新目录。发布脚本从客户端访问的公开地址回读该插件完整条目，确认与合并结果一致。批量发布时，等所有目标包通过验证后将目录变更合为一次提交。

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
