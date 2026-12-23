# AI Bro 基座能力变更日志（面向插件）

> **权威来源与同步机制**：本文件由 AI Bro 基座仓库（`AIBro/Contracts/host-changelog.md`）维护并随基座版本强制更新，经 `node scripts/contracts.mjs publish ../AIBro-plugins` 发布至插件仓库 `contracts/host-changelog.md` 并受 `host-contract.json` SHA-256 锁定。**所有插件在新增功能、改版 UI 或升级版本前，必须先阅读本日志与 `contracts/host-contract.json`，以了解基座最新已发布能力、声明式组件、RPC 契约与兼容边界。**

## 能力与 `minHostVersion` 速查表

| 能力 / 特性 | `hostCapabilities` / 字段 | 引入基座版本 | 旧宿主降级说明 |
|---|---|---|---|
| 声明式页面/弹层/菜单栏基础协议 v1 | `ui.page` / `ui.popover` / `menubar.render` | `v1.1.0` | 最低基线 |
| 自描述图标、替代迁移、加密仓、KV、曲线/柱阵/表单 | `ui.sparkline` / `ui.bars` / `ui.form` / `host.secrets` / `host.storage` / `manifest.replaces` | `v1.2.2` | 未知块逐项跳过；按 `hostCapabilities` 检测 |
| 中英文双语实时跟随 | `host.locale` + `plugin.localeChanged` | `v1.2.3` | 缺 `locale` 时默认 `zh-Hans` |
| Bento 卡片、微柱图、紧凑列表 | `ui.bentoMetrics` / `ui.miniBars` / `ui.compactList` | `v1.2.4` | 旧宿主自动回退标准分组/列表 |
| 卡片多周期圆环、旧版 API 只读迁移 | `ui.rings` / `host.legacyProviders` | `v1.2.5` | 缺 `host.legacyProviders` 时严禁调用迁移 RPC |
| Direction A 精密仪器视觉合同与纯数值居中 | `design.hostFirst.v1` | `v1.2.7` | 声明式渲染自动生效，零插件硬编码色值 |
| 声明式树形缩进列表 & 零配置优先规范 | `PluginUIRowItem.indentLevel`（`0...2`） | `v1.3.1` | 旧宿主忽略未知字段，按扁平列表展示 |
| 8pt 独立闭合模块与多主题纯平背景 | 4 套主题（v1.3.2）→ 16 套主题（v1.3.6） | `v1.3.2` / `v1.3.6` | 插件只用语义 `tone`，自动适配全部主题 |
| 菜单栏 5–9+ 多插件图标展开轨 | 自适应顶栏切换轨 + `1–9` / `Tab` 快捷键 | `v1.3.3` | 无需插件适配，自动生效 |
| 宿主受控只读 Wi-Fi SSID 读取 | `host.wifi`（`host.wifi.status` / `requestAuthorization`） | `v1.3.4`（`v1.3.5` 补齐授权 entitlement） | 需检测 `hostCapabilities.contains("host.wifi")` |
| 零超时原生访达文件选择器 | `ui.filePicker`（`action.filePicker` / 表单 `file` 字段） | `v1.3.7` | 缺 `ui.filePicker` 时可降级保留手动路径输入 |
| 多插件菜单栏串联与实时工作台 | `MenuBarLayoutConfiguration` 多段串联 | `v1.3.7` | 插件保持 `compactText` 简短不加冗余前缀 |
| 纯微内核收口（移除宿主旧业务页与 Protobuf） | 宿主仅保留「插件中心 + 设置」 | `v1.4.0` |
| 宿主定时原语（幂等时间槽 + 唤醒合并） | `host.schedule`（`set` / `cancel` / `list`）+ `plugin.scheduleFired` | `v2.0.0` | 需检测 `hostCapabilities.contains("host.schedule")`，缺省保留自建定时 |
| 受控沙箱网页微应用（零进程 `webApp` + `ui.webView` 块） | `ui.webView` / `manifest.webApp` + 权限 `ui.webView` | `v2.1.0` | 需设置 `minHostVersion: "2.1.0"` 或检测 `hostCapabilities.contains("ui.webView")` |
| 深度主题插件化与双管理架构（`theme-spec.md` v1） | 左侧「插件管理 + 主题管理」，主题包扩展 `--aibro-radius` / `--aibro-font-family` / `--aibro-material` | `v2.2.0` | 插件协议仍为 v1（现有插件零改动，自动随深度主题换肤） |
| 声明式运行/完成态微动效与定时错槽判定 | `ui.activityState`（`state: "idle" \| "running" \| "done"`）、`host.schedule.list` `lastFiredAt` / `missedSlots`、`PluginMenuBarTone` 兼容 `success` | `v2.7.1` | 协议仍为 v1；旧宿主自动忽略 `state`，兼容旧宿主时菜单栏 `tone` 仍建议发送 `healthy` |
| `webApp` 划词/剪贴板送译、双语入口、深度主题变量与原生容错 | `manifest.webApp.textQuery`（`textQueryTemplate` / `textQueryTemplateEn`）、`manifest.webApp.locale`（`urlEn`）、`ui.webView.surfaceContext`（`data-aibro-surface` / `data-aibro-pinned` / 19 变量 / 毛玻璃透明） | `v2.7.2` | 协议仍为 v1；旧宿主忽略新增可选字段并沿用 `url` |
| 松散好约束、全套精密图表引擎、原始量纲、6 槽色板与 3 类新原语 | `ui.chartStyles` / `ui.chartRawScale` / `ui.composition` / `ui.heatmap` / `ui.mirrorTrace`（`series1...series6`、270° 缺省机械表盘 + 360° 自选、`skyline/capsules/ranked`、`smooth/step/linear`、`split` / `span`、`wash` 行） | `v2.8.0` | 协议仍为 v1；现有插件零改动自动获得新图表渲染与 0-RPC 悬停探针；新增 `composition` / `heatmap` 块在旧宿主按未知块安全跳过 |
| 视觉大方向规范、渲染层自动兜底、图表避让与平滑过渡 | `Contracts/plugin-visual-spec.md` 五条视觉母原则、`scripts/contracts.mjs lint-doc`、单环 `unit: "%"` 去重、长文本 `value` 自动降阶、WebView 进度细线与无闪切页 | `v2.8.1` | 协议仍为 v1；零破坏性变更，所有插件自动继承基座渲染兜底与更平滑的窗口/切页动效 |
| 菜单栏选中频道悬停防盖灰与按钮单次绘制修复 | `AIBroButton.suppressesHoverBackdrop`、屏幕态单次背景/描边合成与 `PopoverChannelRail` 选中标签悬停保护 | `v2.8.2` | 协议仍为 v1；零破坏性变更，所有插件菜单栏页签与侧栏选中态自动生效 |
| 全站四维度 UI 精修、8 档整数字阶、Bento 原地复用与 Direction A 表单 | `AIBroType` 8 档整数字阶（`20pt` 标题/`10pt` 底线）、全主题 `tertiaryText` WCAG AA、`AIBroFormControls`、`PluginBentoMetricsBlockView` 原地图表插值与 `KeyActivatableTableView` | `v2.9.0` | 协议仍为 v1；零破坏性变更，所有插件表单、Bento 图表刷新、列表键盘激活与双语报错自动受益 |
| 连续进度与同窗绘制 | 沿用 `ui.activityState`、`progress` 和声明式图表样式 | `v2.9.1` | 旧基座按原有样式显示同一读数，插件无须提高最低版本 |
| 双语例句 | `manifest.webApp.examples` | `v3.0.1` | 可选本地例句，旧版直接进入网页 |
| 分组仪表与可选读数 | `ui.instrument` | `v3.0.1` | 无该能力时沿用原有块 |
| 可加总时间轴、两维构成与跨窗口选点 | `ui.linkedProbe` | `v3.0.0` | 未广播时使用现有图表与列表 |
| 事件型插件动态浮起、通知/顶栏直达、空闲隐身与受控聚焦 | `host.surface.promote` / `host.notify.route` / `host.menubar.hideWhenIdle` / `host.app.activate`（权限 `system.appFocus`）+ `PluginMenuBarPayload.activityLevel` / `hideWhenIdle` + `host.notify.target` | `v3.1.0` | 协议仍为 v1；旧宿主忽略新增可选字段，未广播 `host.app.activate` 时不得调用聚焦 RPC |
| 权限全量收归基座、`ui.linkedProbe` 区间总览态与声明式图表渲染精修 | `host.permissions`（`host.permissions.status` / `request`）、`host.keychain.importOnce`（`system.keychainImport`）、`host.privilegedHelper`（`system.privilegedHelper`）、`PluginUILinkedProbe.initialSelectionMode`（`"range" \| "point"`） | `v3.2.0` | 协议仍为 v1；插件禁止直连 macOS 钥匙串/管理员提权；旧宿主忽略 `initialSelectionMode` 按单点态展示 |
| 权限中心统一托管钥匙串一键同步、`plugin.vaultUpdated`、Wi-Fi 实时同步与 App 管理引导 | `host.keychain.managedInSettings`、`plugin.vaultUpdated`、`host.permissions.status`（`managedInSettings` / `profiles`）、`host.keychain.importOnce`（`profile: "all"` / `profiles`） | `v3.2.1` | 协议仍为 v1，零破坏性变更；旧插件可继续使用原有单项 RPC，新插件可直接移除导入按钮并监听 `plugin.vaultUpdated` |
| 随所选文件显示影响 | `ui.form.fileNotice` | `v3.6.0` | 只匹配已选文件的扩展名，缺省沿用 notice |
| 逐日月历和确认计划 | `ui.instrument.month` / `ui.form.review` | `v3.6.0` | 月历格直接提交其对应操作。确认只列非敏感输入 |
| 交互排序列 | `ui.instrument.sortColumns` | `v3.6.0` | 旧宿主只发送静态表头 |
| 紧凑三列读数 | `ui.instrument.threeColumns` | `v3.5.0` | 未声明时沿用列表或原四列 |
| 弹层两级构成 | `ui.linkedProbe.compactHierarchy` | `v3.4.2` | 省略 `compactHierarchy`，保留两维选择器 |
| 读数卡双项切换 | `ui.metric.tabs` | `v3.4.1` | 缺少该能力时沿用查看对象选择器 |
| 进程内动态定时、到期唤醒与独立预热 | `host.schedule.live`、`plugin.scheduleTick` | `v3.3.1` | 协议 v1，按能力协商，缺省保留原计时器 |
| 非阻塞通知权限申请与插件管理详情页去噪 | 基座通知横幅非阻塞调度与插件详情页移除底层工程字段 | `v3.2.2` | 协议仍为 v1，零破坏性变更，所有插件零改动受益 |

---

## v3.8.0（2026-12-23）

- 主窗和菜单栏的原生控件在操作时提供液态玻璃反馈。分段切换在有效松手时发出一次原动作，仍按返回的文档标记选中。八个现有插件沿用原清单、协议、权限和最低版本。

## v3.7.2（2026-12-22）

- `ui.popover.temporaryScope` 支持本次弹层内浏览其他时段。返回 `temporaryScope: true` 的文档在离开后失效，下次进入通过 `popover.render` 的 `resetScope` 恢复默认范围。原有插件无需更改。
- 基座在设置中恢复检查更新，修复静默替换失败后的重试。协议 v1、数据格式与 8 个官方插件保持兼容。
- 正式包移除麦克风签名声明、系统请求和录音。旧清单的 `system.microphone` 仅作保留字，不能授权，状态中不提供，录屏可选系统声音。

## v3.7.0（2026-12-21）

- 主窗口标题与正文分层移动，菜单栏按插件 ID 移动图标并展开当前名称。基座根据已生效的选项、日期和读数变化，只为对应内容播放一次动效。系统开启「减少动态效果」时立即落位。
- 插件继续使用原有声明和稳定的项目标识。协议 v1、能力、权限、存储和最低基座要求均不变。旧版插件在新基座上同样获得动效，新版插件在旧基座上沿用原有呈现。

## v3.6.1（2026-12-21）

- 主窗和菜单栏在切换时先移除旧正文，再平滑移入目标内容。快速切换、弹层调整尺寸和从菜单栏打开主窗时，基座保留最后一次选择。后台刷新不重播切页动画。
- 基座统一处理分段选择、开关与详情展开的动效，跟随系统「减少动态效果」。协议、权限、插件字段和能力声明保持不变，现有插件无需改包或提高 `minHostVersion`。

## v3.6.0（2026-12-20）

- `ui.instrument.timeAxis` 支持真实时间位置、断线与独立的报价及观测基准。旧宿主只识别等距点。
- `ui.linkedProbe.localTime` 支持独立弹层与页面选点、已过空时段和真实零计量的区分、按时段提供的精确读数提示、重算峰值。
- `ui.page.transient` 绑定一次性页面和 `page.dismiss`，`ui.metric.periodDetails` 允许把只读元信息与一个操作展开在所属周期行下，主窗可分列显示各周期时间。旧宿主沿用手动返回、自动失效和单独详情。
- `ui.page.fromPopover` 允许弹层按需声明显式打开时对齐主窗的只读范围。预热和普通切页不带该标志。

- 新增 `manifest.media`、`host.hotkeys`、`host.screenCapture`、`host.screenSequence`、`host.screenRecording`、`host.assets.v1`、`host.clipboard`、`host.content.open` 及原生图片工作区。参见协议的媒体章节。仅有明确手势才可启动。图片限时交接，文字先到草稿，复制路径不转交用户原始文件。带媒体清单的插件最低要求 3.6.0。

- `host.menubar.sidebar` 独立声明导航尾标和关注点。空串隐藏孤立读数，未提供时沿用原有状态。

- `host.removalProtection.snapshot` 使停用和卸载共享同一检查。可返回生效计划数、运行中标志和一次性修订号。暂停前原子复核计划，旧插件仍返回布尔值。

- `ui.form.fileNotice` 允许按用户选择的文件扩展名更新就地提示，零额外读盘。
- `ui.instrument.month` 由插件提供自然周日期格、月汇总和热力图标尺。`ui.form.review` 允许提交前核对具体计划。旧表单不变。
- `ui.instrument.sortColumns` 在原三列表头上声明两个独立降序动作。选中列仅由已返回文档决定，旧宿主仍可用静态三列表。
- 管理页恢复启停，保留安装、更新、卸载和原偏好。协议仍为 v1。

## v3.5.0（2026-12-19）

- 可选 `form.destructiveSubmit` 仅适用于有影响说明的无字段确认。宿主以警示色标明执行按钮，无默认回车提交。旧宿主忽略样式提示，仍显示原确认单。
- 可选 `ui.instrument.threeColumns` 允许 `rows` 的 `columnTitles` 带三项，分别展示对象与两项读数。保留四列对账表，旧宿主仅发送原有列表。
- 现有 `ui.linkedProbe.compactHierarchy` 声明同时适用于主窗和弹层。两处直接展开两级，按组合定位峰值。未声明时保留原协议行为。
- 内置主题、导航、表面、周期额度与设备读数由基座统一呈现。旧文档的周期、进度和每日工时沿用原始数据。无新增权限、RPC 或存储。

## v3.4.5（2026-12-19）

- 首次对外提供 3.4.4 开发版的 `ui.form.alternative`。插件按握手返回的能力启用替代操作，较早的基座仍可手动填写。
- 保持协议 v1、能力名、权限和最低版本约定。可执行插件的 `plugin.handshake` 必须回报与安装清单一致的 ID 和版本。启动期间变化的语言和选项在首个业务调用前送达。替换安装包、变更清单或来源时重新建立会话，旧操作和页面不跨进程沿用。
- 目录、归档与清单核对大小、摘要、能力、权限和替代关系。隔离存储和凭据写入失败保留原值。外部授权撤销后不继续导入凭据、导出旧服务或重试系统操作。
- 网页查询模板只允许一个占位符。主动提交的长选区只放行到本次核对过的主框架地址，普通导航与重定向继续遵守原限制。

## v3.4.4（2026-12-18，内部开发版）

- 账户卡为服务名、切换项与额度周期留出完整空间。插件管理安装前后使用清单名称。系统服务先带入翻译草稿，提交须用户点击发送。应用与插件的更新检查由宿主调度。
- 新增可选 `ui.form.alternative`。空白手填表单可提供一个不提交字段的替代动作，旧宿主保留手填。协议仍为 v1，权限和最低版本要求不变。兼容标识不承诺设置页入口。操作受阻时只提供能执行的恢复动作，后台重试和空值不冒充读数。

## v3.4.3（2026-12-18）

- `linkedProbe` 的紧凑区间总览（`initialSelectionMode: "range"` 且无 `inspector`）使用单行读数和全宽柱图。弹层通过柱图直接选点，主窗保留拨盘。复用原有文档，协议 v1、能力、权限与最低版本要求不变。

## v3.4.2（2026-12-18）

- 可选 `ui.linkedProbe.compactHierarchy` 允许插件在弹层探针设置 `compactHierarchy: true`。第一维为组，第二维为直接可见的子项，沿用现有 `series`。主窗、未启用该布局的插件和旧宿主仍按维度切换。协议 v1、权限和最低版本要求不变。

## v3.4.1（2026-12-18）

- 可选 `ui.metric.tabs` 在同一读数卡内直接切换两个视图，支持与 `choices` 的查看对象选择器并用。只有一项时省略。协议仍为 v1，权限和已有字段不变。

## v3.4.0（2026-12-18）

- 可选 `ui.metric.selection` 提供读数旁的查看对象选择器或内联详情。`ui.form.inlineFeedback` 支持点击候选即提交、原位修正和可撤销的移除操作，`ui.instrument.columns` 支持四列对账，`ui.action.openInWindow` 允许点击紧凑摘要后打开对应主窗。

- 新增可选 `ui.linkedProbe.pointMetrics`。`points[].summaryMetrics` 与区间的 `summaryMetrics` 同结构，上限四项。点击时按所选时段展示，旧基座仍可读取区间汇总。
- 新增 `host.removalProtection`。带自动执行能力的插件可声明 `plugin.removalProtection`，由宿主在卸载前查询 `plugin.removal.status`，有计划且用户确认停止才调用 `plugin.removal.pause`。恢复安装不自动恢复计划。

- 协议仍为 v1，保留旧清单、方法、权限和持久化读写兼容。3.4 将用户可见的管理动作收敛为安装、更新和卸载。侧栏和 380pt 图标通道共用顺序。
- 插件应把业务动作放在相应对象旁。不得依赖宿主提供常驻偏好、日志、来源配置或权限列表。默认返回有效结果，在操作受阻时给出当前任务所需的恢复动作。

## v3.3.1（2026-12-17）

- 首次对外提供下述 3.3.0 开发版的 `host.schedule.live` 和 `plugin.scheduleTick`。请以握手返回的能力判断支持情况，旧版基座保留插件原有计时路径。

- 基座可以合并后台 `host.schedule.live` 的整倍数周期采样。首次到期不变。后续仅在普通采样成功后使用已耗时微调下一次到期，每次最多 150 毫秒。可见页面、单次任务、持久计划和重试沿用原有规则。插件无需新增字段。
- 插件页面和菜单弹窗都隐藏时，基座合并保存页面和弹窗的失效范围，重新显示时一次消费。可见界面仍合并连续推送，菜单栏读数和通知照常更新。插件无需改动或重设查询周期，协议维持 v1。

## v3.3.0（2026-12-16，内部开发版）

- 新增可选的 `host.schedule.live` 和 `plugin.scheduleTick`。秒级采样随进程存活，支持动态改期、取消、单次触发、响应状态与只读查询的有界重试。
- 旧协议维持持久计划和通知方式，首次执行从登记之后算起，`host.schedule.list` 增加可选配置字段及周期计划待投递标记 `pendingDelivery`，便于避免启动补查与定时任务重复。按需插件不因后台推送而续期。主窗口与菜单栏预热结果可独立使用。

## v3.2.2（2026-12-14）

- **修复首次通知授权横幅阻塞后续权限编排的问题**：`AppModel.ensureNeededHostPermissionsIfUntried()` 与 `requestHostPermission(.notifications)` 改为非阻塞调度，避免 macOS 右上角通知横幅未点掉时锁死权限控件或延迟数分钟后才突然触发后续钥匙串同步；同时修复插件状态变更误取消在途权限编排任务的问题。
- **插件管理详情页去工程噪音**：移除插件详情卡片中的 `运行模式（stdio） / 协议与兼容（v1） / 完整性校验（SHA-256）` 三格技术参数卡及「权限说明」弹窗里的裸 SHA-256 哈希串，底层 SHA-256 与协议兼容校验继续由基座静默强门控，界面仅保留用户可理解的「权限说明」与运行状态。
- 协议版本仍为 `v1`，能力、方法、权限常量完全兼容 `v3.2.1` 及更早插件。

## v3.2.1（2026-12-14）

- **基座按需直接自动申请权限 + 设置页「已授权 / 可点击未授权」极简状态（`host.keychain.managedInSettings` + `plugin.vaultUpdated`）**：
  - 基座在首次存在已启用插件需要某项系统权限且从未询问过时，**直接由基座统一发起那一次申请**（涵盖桌面通知、Wi-Fi 定位、本机检测到的白名单钥匙串 `Factory CLI` / `zCode` 一次性转存加密仓，以及 `host.privileged.run` 首次实际需要特权时的特权助手安装），并通过 `autoPromptedHostPermissions` 持久化记账确保用户拒绝/取消后**绝不二次自动弹窗**。
  - 「设置 → 权限管理」移除所有常驻的显式「授予一次 / 同步本机钥匙串凭据 / 安装助手」操作按钮：已授权项只显示安静绿标「已授权」，未授权项直接以可点击的「未授权」状态展示（点击即可立即发起授权、重新同步或直达系统设置），让插件与设置页都零按钮噪声。
  - 新增宿主 → 插件通知 **`plugin.vaultUpdated`**（`{"keys": [...], "profiles": [...]}`），基座入仓后即时推送给运行中插件并触发页面/弹层失效刷新，插件无需重启即可清除负缓存并展示额度。
  - `host.permissions.status` 为声明 `system.keychainImport` 的插件增补 `managedInSettings: true` 与 `profiles` 状态映射；`host.keychain.importOnce` 保留原有单项兼容并新增 `profile: "all"` / `profiles: [...]` 批量兜底模式。
- **Wi-Fi 定位授权异步回刷设置页**：`PluginHostSupervisor` 暴露 `setPermissionStateChangeHandler` 并在 `currentHostPermissionStates()` / `requestHostPermission(.wifiSSID)` / `host.wifi.*` 路径统一注册 `CLLocationManagerDelegate.locationManagerDidChangeAuthorization` 观察器；用户在系统弹窗点击「允许」后，`SettingsPage` 权限中心立即变更为「已授权」，无需手动刷新或切换窗口。
- **macOS「App 管理」权限纳入设置页引导**：当已启用插件声明 `network.aiSoftwareUpdates`（如 `AI 环境 / mac-monitor`）时，「设置 → 权限管理」自动呈现「应用更新管理（App 管理）」条目、关联插件与直达 `隐私与安全性 → App 管理` 的点击入口，零冷启动探针、零未强制开关。
- 协议版本仍为 `v1`，能力、方法、权限常量完全兼容 `v3.2.0` 及更早插件。

## v3.2.0（2026-12-14）

- **权限全量收归基座（`host.permissions`）**：所有系统权限（桌面通知、当前 Wi-Fi 名称、应用聚焦、加密凭据仓、网页微应用沙箱、第三方钥匙串一次性导入、基座特权助手）由固定证书签名的 `AI Bro.app` 基座统一持有、解释与申请一次，在「设置 → 权限管理」中集中展示实时授权态与逐插件复用开关。
  - 新增 `host.permissions.status`（只读返回本插件声明权限的 `{ osStatus, grantedByUser, reusable }`）与 `host.permissions.request`（仅限用户显式点击 `page.action` 交互窗口内向基座申请 `host.notifications` / `system.wifiSSID`，后台静默调用一律返回 `-32004`）。
  - `PluginHostSupervisor` 对全部敏感宿主原语实施双层门控（`manifest.permissions` 声明 ∧ 用户未在设置中关闭该插件复用权；被用户撤回时返回 `-32006`），`host.notify` 同步强校验 `host.notifications` 权限，`host.wifi.requestAuthorization` 同步纳入显式用户交互窗口门控。
- **第三方钥匙串白名单一次性导入（`host.keychain.importOnce`，权限 `system.keychainImport`）**：
  - **严格禁止插件直接调用 `/usr/bin/security` 或 `SecItem*` 访问 macOS 钥匙串**。仅在用户显式点击 `page.action` 时，插件可调用 `host.keychain.importOnce({ profile, accountHint?, vaultKey?, force? })`（仅限基座白名单 `factory_cli` / `zcode_credential_encryption`）；基座以自身固定签名身份只读一次并立即转存至该插件的 AES-GCM 凭据仓，后续刷新与插件升级永久只读 `host.secrets.get`，零密码框复弹。
- **单一基座特权助手（`host.privilegedHelper`，权限 `system.privilegedHelper`）**：
  - **严格禁止插件自行调用 `sudo` 或 `osascript ... with administrator privileges`**。基座内置单一按需 `SMAppService.daemon`（复签 `Contents/MacOS/AIBro --privileged-helper`，内核级 XPC 同签名校验），仅由用户在「设置 → 权限管理」显式安装一次（一次管理员批准），通过 `host.privileged.run` 仅开放严格枚举白名单操作（首批 `wifi.power.set`）；未安装时绝不弹密码框，直接返回 `helperNotInstalled`。
- **`ui.linkedProbe` 区间总览态、实时降序排序与 380pt 弹层排版修复**：
  - `PluginUILinkedProbe` 新增可选字段 `initialSelectionMode?: "range" | "point"`（缺省兼容旧插件语义：非 `hourly` 且未指定 `selectedId` 时进入 `"range"` 区间总览态，指定 `selectedId` 时进入 `"point"` 单点态）。区间总览态展示整段区间合计读数、全柱常亮与区间加总构成表；点击任意柱、拨动表盘或点「定位峰值」进入单点下钻态，再次点击已选中柱、按 `Esc` 或点击「返回区间合计」切回区间总览态并跨窗口同步。
  - 构成表父行及展开子行按当前选点（或区间态）的实时值降序排列（同值按原序稳定兜底），当前值为 `0` 的行自动折叠至底部「其余 N 项当日/区间无记录」可展开行，避免零值行挤占首屏。
  - 修复 380pt 弹层内 `linkedProbe` 高度变化未回传面板尺寸导致 ~488pt 处裁切的问题（随展开/切换动态延展至 820pt / 屏幕上限并闪烁悬浮滚动条）；修复无 `< / >` 步进按钮时标题左侧 24pt 多余缩进；扩大弹层表盘与柱图间距并做横轴边沿避让，消除表盘末标与柱图首标碰撞。
- **原始量纲图表右轴自适应精度与 `composition` 极小占比 `<1%`**：
  - `AIBroBarChartView`、`AIBroTraceChartView`（含镜像模式）与 `AIBroInstrument` 右轴刻度按量级自适应精度（`<10` 最多 2 位、`10–99` 最多 1 位、`≥100` 取整），在窄容器/弹层省略冗余 `tok` / `tokens` 后缀并按真实字宽动态计算右轴槽宽，消除 `...` 截断。
  - `composition` 组件对 `value > 0` 且占比 `< 0.5%` 的极小非零分段统一展示 `<1%`（不再四舍五入为误导性的 `0%`），构成表子行对 `0 < ratio < 0.05%` 展示 `<0.1%`。
- 协议版本仍为 `v1`，通过 `hostCapabilities`（`host.permissions`、`host.keychain.importOnce`、`host.privilegedHelper`）增量协商，向后兼容旧插件与旧基座。

## v3.1.0（2026-12-14）

- **事件驱动型插件动态浮起（`host.surface.promote`）**：`PluginMenuBarPayload` 新增可选字段 `activityLevel?: "idle" | "active" | "urgent"`（兼容旧插件：`needsAttention: true` 自动视为 `"urgent"`）。当折叠在「更多插件」中的已启用插件进入 `"active"` 或 `"urgent"` 状态时，宿主在 380pt 弹层顶层频道轨与主窗侧栏（「活跃中」临时分区）自动将其浮起展示（不改动用户保存的 Top 3 常用顺序，最多同时浮起 2 个，`urgent` 优先；宿主统一执行防抖与回落滞后防闪烁，恢复空闲后自动沉回）。
- **系统通知与顶栏分段点击直达（`host.notify.route`）**：
  - `host.notify` 新增可选 `target?: "popover" | "page"`（缺省优先打开 380pt 弹层）；用户点击系统通知后，宿主自动激活并直接切换至对应插件频道（即使折叠在「更多插件」中，若弹层已隐藏则平滑回退至主窗页面）。
  - 顶栏多插件串联分段与单插件活跃/紧急段点击均按命中区域精准直达被点击插件频道。
- **菜单栏空闲自动隐藏（`host.menubar.hideWhenIdle`）**：`PluginMenuBarPayload` 新增可选建议字段 `hideWhenIdle?: Bool`，菜单栏工作台（`MenuBarStudio`）同步提供插件级「空闲时自动隐藏」开关（用户显式开关优先于插件建议）。空闲时在系统顶栏 0 像素隐身（全隐身时优雅回退紧凑 AI Bro 图标），进入 `active` / `urgent` 立即显现。
- **受控应用前置聚焦原语（`host.app.activate`）**：新增 RPC 方法 `host.app.activate`（参数 `{ pid?: Int, bundleId?: String }`，返回 `{ activated: Bool, reason: String }`），受独立权限 `system.appFocus` 与「用户显式点击 `page.action` 交互窗口（含 1.5s 尾窗 + 0.8s 冷却）」双重门控；宿主仅通过 `NSRunningApplication.activate` 激活已运行常规桌面应用（CLI 子进程自动沿父进程链解析至所属终端/IDE 窗口），绝不启动新进程、执行命令、模拟输入或读取窗口内容。
- **跨插件紧急轻提示条**：380pt 弹层内浏览其他插件时，若后台存在 `urgent` 插件，顶部自动展示 `24pt` 轻提示条，单击即可直达处理。
- 协议版本仍为 `v1`，所有新增字段均可选，向后 100% 兼容旧插件与旧基座。

## v3.0.4（2026-12-13）

- 380pt 菜单栏弹层确立严格 L1 / L2 层级：实心信号橙胶囊仅保留给顶层频道切换轨，弹层内二级周期/分组切换器（`actions` 单选块与 `instrument.choices`）自动降级为 `24pt` 无框下划线细游标条（推荐周期文案使用「24 小时 / 近 7 天 / 近 30 天 / 全部」）。
- 380pt 弹层增强为高信息密度自给自足工作台：多周期 `dials` 底部补齐选中项消耗节奏与内联动作，`events` 支持在弹层内原地展开详情与 4 步回合管线（不再强行跳主窗），`series` 自选列表补齐行内迷你折线，`services` 补齐 12 格分段微条，`linkedProbe` 新增可选 `summaryMetrics`（≤ 4 项遥测摘要）及弹层日期步进/对比开关，时间拨盘支持滚轮逐格拨动。
- 系统导航与页面统一恢复「插件管理 / 主题管理 / 设置」口径（无全局 `⌘K`），插件管理补齐「已安装 / 插件市场」顶栏切签、批量更新横幅与运行态校验卡；主题管理补齐「主窗 / 弹层」双表面卷帘对比、实时 WCAG 材质规格条与保底内置锁标；设置页补齐快捷键速览。
- 协议 v1、方法、权限、帧上限与 `minHostVersion` 保持不变，旧插件零改动即可直接受益。

## v3.0.3（2026-12-13）

- 菜单栏弹层按实际信息量布局。联动时间轴支持就地切换维度，仪器行提供辅助读数。按服务标明适用周期。原始整数和预格式化文字的 Token、积分及余额使用十进制 k / M / B 展示规则，见视觉合同。
- 继续使用现有 `ui.instrument`、`ui.linkedProbe`、动作和弹层协议。未增加权限、握手字段或最低基座版本要求。旧基座按已有布局显示。

## v3.0.2（2026-12-13）

- 菜单栏优先请求可见的弹层。读取失败时保留最近内容，操作结果未确认时提供刷新入口，避免重复提交。时间轴忽略无法读取的峰值候选，日历保留手动选择的日期。
- 网页翻译各入口使用当前语言方向并校验完整原文。弹层通道隐藏时通过主窗口打开，无法切换时不发送查询。

- `motion` 的动效选择由宿主管理。插件只需传入实测进度、状态与操作。准备和结果可以使用行、说明与动作块，不依赖宿主提供特效选择器。协议、`minHostVersion` 和握手字段不变。

## v3.0.1（2026-12-13）

- 握手可选 `ui.instrument`，用于主窗口和弹层的表盘、摘要、行操作、日历和折线读数。插件使用 `instrument` 块，旧基座继续返回已有块。协议 v1、原权限和帧上限保持不变。
- 同一能力还可选用步进滑杆和 `multiChoice` 开关列表表单，输入在提交前留在原生窗口。
- 呈现选项和动作均由插件声明。时间点、状态和百分比以插件明确提供的值为准。没有记录时不生成趋势。

## v3.0.0（2026-12-13）

- 新增可选 `ui.linkedProbe`，支持同一插件的弹层与主页面按稳定点 ID 共享选点。完整约束见插件协议 §3.3.4。拖动与分类查看不产生 RPC。
- 三个常用入口跨侧栏与弹层共用，弹层尊重隐藏设置。产品中心的只读预览不会启动未运行的插件。全局快速跳转已移除，网页微应用保留顶栏、菜单与系统服务入口。原有主题包、交互动作和网页权限继续生效。
- 插件协议仍为 v1。方法、权限和帧上限不变。有降级路径的插件无需提高最低宿主版本。

## v2.9.1（2026-12-12）

- 任务主卡的细轨和分段进度可以显示火箭。运行中的指标与列表使用波浪或原有比例底色，表盘与分段支持连续推进。已有 `state`、`progress` 与 `visual` 声明直接生效。
- 同一窗口的图表共享按需启停的显示时钟。复用同一项的 ID、单位与样式时可延续当前读数。总量未知时省略 `progress`，确认成功后再发送 `state: "done"`。
- 协议仍为 v1，能力、方法、权限与帧上限不变。旧插件无需更新，使用本次视觉改进无需提高 `minHostVersion`。

## v2.9.0（2026-12-11）

基于 `v2.8.2` 全站四维度深度审查完成一次到位 UI 精修与文档漂移根治（协议仍为 `v1`，100% 向后兼容全部现网插件，插件零改动即可自动受益）：

- **字阶、对比度与主题渲染升级**：
  - 确立 8 档整数级字阶（`24 / 20 / 18 / 14 / 13 / 12 / 11 / 10pt`，页面标题 `20pt Semibold`，彻底消除 `10.5/12.5/14.5/25pt` 半点数与 `< 10pt` 极小字），修复自定义字体多字重解析与数字字体家族继承；
  - 全部 16 套内置/经典主题 `tertiaryText` 校准至 WCAG AA ≥ 4.5:1，第三方动态主题缺省 `tertiaryText` 由引擎自动按四表面对比度推导；`AIBroColor.*` 全面动态实时解析（含深浅模式均保持深色的 `scrim` / `shadow`），杜绝固定浅/深切换残色；主题圆角与描边宽度解除硬上限截断。
- **插件声明式渲染、表单与网页微应用体验升级（插件零改动受益）**：
  - `PluginDeclarativeBlocksView` 新增 `PluginBentoMetricsBlockView` 按 `block.id` / `item.id` 原地复用 Bento 卡片与图表，刷新时平滑保持 230ms 临界阻尼过渡与悬停探针状态；
  - `PluginTable` 升级为 `KeyActivatableTableView` 支持 `Return`/`Space` 键盘触发、动态字号行高、`indentLevel > 0` `1pt` 树脊线与 `running → done` 原生完成动效；**弹层内 `list` 块彻底取消 9 行截断与嵌套内部滚动条（全弹层单一外层悬浮细滚动条 `.overlay`）**，声明式弹层最大高度从 `620pt` 放宽至 **`820pt`（并自动随屏幕 `visibleFrame.height - 24` 适配）**，点击「展开」时整窗顺滑下拉告别双下滑栏；`PluginMeasureVisualResolver.isDescriptiveTextValue` 豁免 `tokens/pts/left/ago/days/hrs/mins/secs/把/个/Key` 量词；
  - `PluginActionFormSheet` 全面升级为统一 Direction A 表单原语（`AIBroTextField` 含安全密码框显隐眼键与关闭自动清空、`AIBroTextEditor`、`AIBroSelectButton`）；
  - `PluginWebViewHost` 持久化顶栏控件与平滑 `CALayer` 进度细线，修复 `estimatedProgress` 每次回调拆毁重绘工具栏与旋转指示器的 P0 闪烁，并统一底栏与顶栏微栏防重复按钮逻辑。
- **临界阻尼动效与全站交互细节精修**：
  - 修复 `AIBroSwitch` / `AIBroChoiceBar` 无效弹簧并升级为真临界阻尼 `CASpringAnimation`（$\zeta = 1.0, \le 290\text{ms}$）；侧栏新增持久化滑行选中胶囊与 Top-5 平滑披露（`展开其余 N 项`）；`PopoverChannelRail` 按钮与胶囊同弹簧同步；`MenuBarController` 锁定入场期间 `intendedTargetMaxY` 顶边锚点并为离轨悬浮态增加底边防裁切；
  - `PluginsPage` 启用按插件 ID 派生的低饱和工业识别色槽（`AIBroServiceHue`，侧栏保持单色）；`MenuBarStudioView` 支持整行拖拽与右键上下移；全站错误提示统一遵循 `AIBroLocalizedError` 通俗双语规范。

## v2.8.2（2026-12-11）

修复菜单栏弹层顶部已选中信号橙插件名称在鼠标悬停时被灰色悬停底色覆盖的视觉缺陷，以及 `AIBroButton` 屏幕态半透明背景双重叠色问题（协议仍为 `v1`，100% 向后兼容全部现网插件）：

- **`AIBroButton` 悬停抑制与单次绘制修复**：新增 `suppressesHoverBackdrop` 属性与离窗清悬停（`viewDidMoveToWindow`），并避免在屏幕 GPU 渲染态同时通过 `layer.backgroundColor` 与 `draw(_:)` 双重叠加半透明底色和 `0.5pt` 描边（离屏 `cacheDisplay` 仍保持 1:1 自绘）。
- **菜单栏弹层频道轨与折叠侧栏临时激活行修复**：`PopoverChannelRail` 对当前已选中信号橙标签开启 `suppressesHoverBackdrop`，光标移至顶部选中插件名称上时保持纯粹信号橙胶囊不再盖灰；同步保护 `RootView` 收起态侧栏临时激活行，避免在共享选中胶囊内叠加异色悬停块。

## v2.8.1（2026-12-11）

确立面向全插件生态的 **5 条视觉大方向母原则**，并由基座渲染层自动兜底、补齐 CLI 软性体检，同时集中修复 `v2.8.0` 真机全页审计中发现的图表碰撞、切换动画竞态、WebView 白屏与留白失衡（协议仍为 `v1`，100% 向后兼容全部现网插件）：

- **视觉大方向规范重写与软性体检 CLI**：
  - 重写 `Contracts/plugin-visual-spec.md`，以「一页一焦点、同行同量级、信号同向与安静底色、动作归位不悬空、双画布严格分工」5 条大方向原则统领全生态插件排版，清除过时口径；
  - 新增 `node scripts/contracts.mjs lint-doc <file.json|-> [--surface popover|page] [--json]` 软性视觉体检工具，自动提示长文本抢占 `value`、同行高图/纯字混排、红标配绿环极性冲突、单环 `span > 1`、孤立悬浮动作与弹层超高等问题。
- **基座渲染层自动视觉兜底（插件零改动即可受益）**：
  - `PluginMeasureVisualResolver.isPurePercentageReadout` 补齐 `unit == "%"` 拆分识别，单环 `rings`（`rings.count == 1`）支持 `cardLayout: "split"` 左数右环构图，修复 `value: "87", unit: "%"` 与 `rings` 并存时重复打印双百分比并撑高卡片的问题；
  - 新增 `isDescriptiveTextValue` 启发式降阶：当 `value` 含 ≥4 个非数字/非货币文字（如「不支持查额」）时自动降为克制状态字号；
  - `AIBroBarChartView` 增加均值参考线与 50%/100% 刻度标签碰撞避让及自适应右槽宽；`AIBroTraceChartView` 仅在 `raw`/`mirror` 模式下预留右轴（消除无右轴 46pt 空隙）并扩大右轴起点至实时圆点外缘防压字；`AIBroCompositionView` 在宽窗（≥680pt）支持 5 列与 6 段 3×2 对称消除孤儿行；`AIBroGauge(.track)` 四分刻度移至填充上层保持可见；
  - `PluginRowCell` `wash` 行补齐 `8pt` 左内距并支持左侧单行标题独立垂直居中，列表行尾无图标 `.quiet` 短操作（如「盯盘」）补齐轻量按钮描边；紧凑弹层 2–3 按钮 `actions` 条自动等宽齐平。
- **WebView 揭幕、弹层原子缩放与全站切换动效打磨**：
  - `PluginWebViewSession` 取消 550ms 盲揭幕，改在 `didCommit`/`didFinish` 揭幕并新增 `2pt` 信号橙顶部实时进度条，居中显示加载占位，主窗 `sync()` 改判 `!window.isMiniaturized` 避免被局部遮挡时退回占位；
  - `MenuBarController` 新增原子 `updatePanelSize(width:height:)` 锚定顶边消除宽高双动画竞态与 `y` 跳动，切入 WebView 频道不再主动抢占系统前台焦点；`PopoverChannelRail` 在 9 插件紧凑轨下改为原位复用按钮并联动弹簧动画，底栏预留缩放手柄边距，正文切页增加 110ms 轻柔淡入；
  - `RootView` 引入 4 页轻量缓存与「先首帧布局再淡入」消除主窗切页空画布闪烁，补齐 `⌘K` 打开/关闭动效与行高整数对齐+底部渐隐，侧栏收起态临时项 `📌` 收纳进选中胶囊内并保持严格左对齐；`PluginsPage`/`ThemesPage` 固定顶部切换轨避免重挂载打断滑块动效，`PluginsPage` 对零进程 `webApp` 显示「微应用已就绪」；`SettingsPage` 持久化顶部外观条消除 1Hz 重建并为 `MiniThemeDot` 补齐稳定的 `FlippedView` 无障碍树与 `accessibilityPerformPress()`，`MenuBarStudioView` 补齐左列表底缘渐隐并与模拟顶栏首项默认同步。

## v2.8.0（2026-12-11）

基座确立「**只守松散的好约束，把数据、图形造型、构图与密度选择权下放给插件**」原则，完成全套 AppKit / CoreGraphics 精密图表引擎重构与声明式协议松绑扩容（协议仍为 `v1`，100% 向后兼容全部现网插件，现网插件零改动即可自动升级）：

- **基座只守 4 条松散好约束 + 新增 6 槽主题图表色板（`ui.chartStyles`）**：
  - 基座仅守住「安全隔离与帧防爆」「主题和谐（5 语义 `tone` + 6 槽 `series1...series6`）」「原生 120fps 工艺与无障碍下限」「窄视口自动抽稀不丢数据」；不再替插件限制图形造型与卡内构图；
  - `PluginUIVisual` 开放 `dialStyle`（缺省 `arc270` 270° 机械仪表弧，可选 `ring360` 360° 嵌字环）、`barStyle`（缺省 `skyline` 天际线，可选 `capsules` / `ranked`）、`curveStyle`（缺省 `smooth` 单调保形三次样条，可选 `step` / `linear`）、`cardLayout`（`stacked` / `split` 左数右图，单环卡默认 `split`）、`series` / `secondarySeries`、`showGrid` / `showTicks` / `showBenchmark` / `thermalGradient` / `interactiveProbe`；
  - `PluginUIMetricItem` 新增可选 `span`（`1...3`）支持不对称 Bento 宽卡，`PluginUIRowItem` 新增 `visual.form: "wash"` 支持整行微浸润排行条。
- **解除强制归一化与过紧数据上限（`ui.chartRawScale`）**：
  - 新增 `PluginUIChartScale`（`mode: "raw" | "normalized"`、`unit`、`min`、`max`、`benchmark`、`benchmarkLabel`、`labels`）；开启 `raw` 模式后 `sparkline` / `sparklineSecondary` 保留原始真值并放宽至最多 `240` 点，宿主自动绘制真实 Y 轴标尺、窄幅防过山车保护与时间锚点（未声明时 100% 沿用旧版 `0...1` 兼容行为）；
  - `bars` 上限从 `32` 放宽至 `120` 项（支持 90 天趋势按月抽稀 X 轴），`PluginUIBarItem` 新增可选 `value`（`rawValue`）、`highlight` 与 `series`；`segments` 放宽至 `4...48` 并支持 `"segments": "auto"` 按容器宽度自适应 LED 晶格密度。
- **新增 3 类高阶图表原语（`ui.composition` / `ui.heatmap` / `ui.mirrorTrace`）**：
  - `type: "composition"`：堆叠构成条（最多 12 段）+ 双向悬停高亮联动图例；
  - `type: "heatmap"`：单色 4 阶精密活动热力矩阵（最多 371 格 / 53 周，窄弹层自动裁保最近周数清晰可读）；
  - `visual.traceLayout: "mirror"`：中轴零线上下双向镜像示波器（适配上下行网速 / 磁盘读写）。
- **原地复用阻尼动效、0-RPC 悬停探针与菜单栏微图升级**：
  - `PluginDeclarativeBlocksView.apply()` 按 `block.id` 原地复用 `bars` / `hero` / `composition` / `heatmap` 视图并启用 `230ms` 临界阻尼插值（自动遵循 Reduce Motion，静止 0% CPU）；所有图表内置客户端 `NSTrackingArea` 悬停准星与实时读数回传顶栏；
  - 菜单栏 `AIBroMark.dialImage` 真正渲染同心双弧（外弧主周期 + 内弧 `secondaryFraction`），`barImage` 升级为 5 格精密微 VU 电平条，新增 `sparkImage` 微示波折线渲染能力。

## v2.7.3（2026-12-10）

声明式 UI 交互热区与主窗口刷新可靠性修复（协议仍为 `v1`，完全向后兼容 `v2.7.2` 与全部现网插件，插件无需适配）：
- **修复声明式单选分段轨热区缩水与 `AXRadioButton` 偏移**：插件返回唯一 `primary` + 其余 `quiet` 且无图标的 `type: "actions"` 块时，宿主改由支持等宽槽位与动态 `AXRadioButton` 子元素的 `AIBroChoiceBar` 渲染，使 380pt 弹层、主窗口与拖拽改宽后的视觉等分槽位、鼠标点击命中、`accessibilityHitTest` 与 `AXRadioButton` 坐标严格 1:1 对齐；文档未变化时选态自动回弹至权威状态，并修正禁用态橙色胶囊文字对比度。
- **修复主窗口 `page.action` 与刷新结果在遮挡/非前台窗口下被静默扣留及并发乱序**：
  - `RootView` 仅在主窗口真正关闭、隐藏（`orderOut`）或最小化时停用观察链，不再因临时被其他窗口遮挡或后台 `AXPress` 触发 `occlusionState` 变化而冻结插件正文更新；
  - `page.action` 在发出 RPC 前分配单调请求令牌确保并发点击“最后一次胜出”，完成后同步递增 `popoverRevisions` 保证弹层与主窗口状态一致；等高文档切换强制触发布局与重绘。

## v2.7.2（2026-12-10）

零进程 `webApp` 微应用核心体验与深度主题融合升级（协议仍为 `v1`，完全向后兼容 `v2.7.1` 与全部现网插件）：
- **声明式划词 / 剪贴板一键送译（`hostCapabilities` 新增 `"manifest.webApp.textQuery"`）**：
  - `PluginWebAppSpec` 与 `type: "webView"` 块新增可选 `textQueryTemplate: String?`（与 `textQueryTemplateEn: String?`），强制校验公网 HTTPS、`allowedOrigins` 与 `{{text}}` 禁止出现在 scheme/host/port；
  - 宿主在菜单栏弹层底栏/主窗顶栏一键按钮、`⌘⇧V` 快捷键、菜单栏右键菜单、`⌘K` 快速跳转以及 macOS 系统「服务 → 用 AI Bro 查询选中文本」（`NSServices`，零辅助功能权限）提供用户显式触发入口，单次读取选区/剪贴板（≤ 4000 字符）做严格 RFC 3986 编码后纯 HTTPS URL 导航（零 JS 注入、严禁后台轮询）。
- **`webApp` 双语入口随宿主实时联动（`hostCapabilities` 新增 `"manifest.webApp.locale"`）**：
  - `PluginWebAppSpec` 新增可选 `urlEn: String?`（同受公网 HTTPS + `allowedOrigins` 校验），切换 AI Bro 中英文界面时弹层与侧栏 `webApp` 自动切换对应语言入口与查询模板。
- **深度主题 19 变量、承载上下文属性与毛玻璃透明背景（`hostCapabilities` 新增 `"ui.webView.surfaceContext"`）**：
  - 向 `WKWebView` 增补透传 `--aibro-field`、`--aibro-control-hovered`、`--aibro-control-pressed`、`--aibro-border-width`、`--aibro-shadow`，并在 `<html>` 增补 `data-aibro-surface="popover"|"sidebar"` 与 `data-aibro-pinned="true"|"false"`（切换置顶/主题零重载实时生效）；
  - 毛玻璃主题（`vibrancyGlass`）下自动关闭 `WKWebView` 不透明底色并透传半透明 `--aibro-canvas` / `--aibro-surface`。
- **明确剪贴板写入与麦克风权限契约 + Direction A 原生网络容错页**：
  - 合同明确用户显式点击手势下允许单向写入剪贴板（禁静默读）；`WKUIDelegate` 对麦克风与摄像头统一默认拒绝（`.deny`），便于插件在 `injectCSS` 中裁剪无效语音入口；
  - 主文档加载设置 `15s` 超时，失败或超时时渲染主题一致的 Direction A 原生错误兜底卡片（含诊断原因、`重试 (⌘R)` 与 `在浏览器打开`）。
- **统一三份合同口径**：同步修订 `plugin-protocol.md`、`plugin-visual-spec.md` 与 `theme-spec.md`，消除早期 `v2.1.0` 草案关于默认 `userAgent`、`showsToolbar` 与变量清单的不一致。

---

## v2.7.1（2026-12-10）

基于插件真机实测的可靠性修复、协议合同补齐与声明式运行态微动效升级（协议仍为 `v1`，完全向后兼容 `v2.7.0` 与所有现网插件）：
- **修复高频 `host.ui.invalidate` 触发 `Swift.CancellationError` 整页红字报错（P0）**：
  - 插件页面与弹层的所有异步渲染/动作 `catch` 块统一忽略取消异常（`CancellationError` / `Task.isCancelled` / `URLError.cancelled`），不再覆盖当前已渲染文档；
  - 引入按插件单调递增的请求代际令牌，仅允许最新一次请求的结果或错误写回界面，过时返回自动丢弃；
  - 宿主侧对同一插件的 `host.ui.invalidate` 增加 `180ms` 尾沿合并（自动并集合并 `page` / `popover` 目标），避免长任务进度推送高频打断在途渲染。
- **补齐 `host.schedule` 离线/休眠错过时间槽判定能力**：
  - `host.schedule.list` 返回项新增 `lastFiredAt`（ISO8601 或 `null`）与 `missedSlots`（整数 `>= 0`，统计 `(lastFiredAt ?? createdAt, now]` 内尚未触发的时间槽数量，含过期 `once` 槽），方便 `on-demand` 插件启动后立即判断是否需要补检；
  - `plugin.scheduleFired` 通知新增 `missedSlots` 与 `coalesced`（`missedSlots > 1` 时为 `true`）。
- **新增声明式运行/完成态原语（`hostCapabilities` 新增 `"ui.activityState"`）**：
  - `hero`、`PluginUIMetricItem` 与 `PluginUIRowItem` 支持可选横切字段 `state: "idle" | "running" | "done"`（未知值安全解码为 `nil`）；
  - `running` 态由基座渲染原生 `CALayer` 柔和旋转精密弧（遵循系统 Reduce Motion，离屏/隐藏自动停转零耗电），`done` 态统一呈现瑞士仪器绿圆环勾选确认态。
- **补全协议与视觉规范合同**：
  - `Contracts/plugin-protocol.md` 补全 `PluginMenuBarPayload` 正式字段表与 `PluginMenuBarTone` 枚举说明（明确 `healthy` 永久兼容，`v2.7.1+` 解码层同时接受 `success` 别名并安全兜底未知值）；补齐 `hero` 完整字段表（`visual.form`、`unit` 光学拆分规则与 `state`）；
  - `Contracts/plugin-visual-spec.md` 新增 `v2.7.x` `380pt` 弹层一屏直读定量高度预算表与滚动阈值（内容区 `≤ 516pt` 零滚动、`≤ 460pt` 推荐、单列表最多直展 9 行）。

---

## v2.7.0（2026-12-10）

纯 AppKit 新一代「克制编辑风 × 精密仪器」（Editorial Instrument · AppKit Native v3）视觉与动效架构重构（沿用协议 v1、全部能力与主题格式，完全向后兼容 `v2.6.0`，插件无需修改或重新打包）：
- **修复字体混排与图标锐度**：放弃强制 `PingFang SC` 覆盖西文，改用 macOS 原生 `NSFont.systemFont`（SF Pro 西文 + PingFang SC 正规字重级联）与 `monospacedDigitSystemFont` 等宽数字，SF Symbols 统一采用像素对齐的 `.light`/`.regular` 细线字重，拉大 5 档编辑字阶对比度。
- **落实单层表面铁律（彻底去除“框套框”）**：默认暖白/暖炭色板升级为更清透的 Editorial Chalk（`#F3F1EC` / `#FAF9F6` / `0.5pt` 极细描边）；声明式 `metrics(style: "bento")` 与设置工作台左栏直铺画布、移除外层冗余大框，380pt 弹层释放更多横向呼吸空间且 4 环卡片零截断。
- **持久化 `CALayer` 弹簧动效与 Top 5 侧栏**：`AIBroSwitch`、`AIBroChoiceBar` 与菜单栏通道轨 `PopoverChannelRail` 改由持久化 `CALayer` + 临界阻尼 `CASpringAnimation` 驱动，悬停与页面切换引入柔和阻尼过渡；左侧 184pt 导航栏支持插件默认 Top 5 +「展开全部」独立滚动，且选态切换改为原位更新零整页重建。

---

## v2.6.0（2026-12-10）

纯 AppKit 前端视觉与工业控件精雕修复（沿用协议 v1、全部能力与主题格式，完全向后兼容 `v2.5.0`，插件无需修改或重新打包）：
- 修复声明式图表与卡片回归：12 刻度圆环进度弧置于刻度之上不再断裂；柱状图改用圆角顶槽与居中刻度读数；折线图增加底面积渐变与端点圆点；水平 Bento / 列表卡片等高拉伸并恢复语义胶囊徽章、行间细线与图标槽。
- 替换失焦变灰的系统原生 `NSSwitch`、`NSPopUpButton`、`NSSearchField` 与原生分段控件为纯 AppKit Direction A 工业控件（`AIBroSwitch` 机械拨片开关、`AIBroChoiceBar` 凹槽分段、`AIBroSearchField` 搜索框、`AIBroBadge` 语义徽章、`AIBroIconTile`、`AIBroDivider`、`AIBroLiveDot`、`AIBroBrandMarkView`）。
- 恢复 184pt 侧栏分隔线、底部 `AI BRO` 矢量徽标与信号橙选中指示点；菜单栏弹层恢复双层精雕描边、单页签标题栏、多页签凹槽通道轨与底缘滚动渐隐；设置页恢复主题速切色点与 1:1 真实模拟顶栏工作台；主题管理恢复 3 列微型窗口画廊卡片；`⌘K` 快速跳转升级双行悬浮命令面板。

---

## v2.5.0（2026-12-10）

基座改用 AppKit 渲染已有页面、弹层和主题。沿用协议 v1、原有能力、权限和数据目录。插件无需为此次界面迁移提高最低基座版本或重新打包。

---

## v2.2.0（2026-12-09）

- **深度主题插件化与双管理架构（插件协议仍为 v1，完全向后兼容 `v2.1.0`）**：
  - 宿主左侧栏系统区拆分为平等的一级入口：**插件管理**、**主题管理**与**设置**；设置页移走原 16 色悬浮色卡，收敛为极简当前主题状态与直达「主题管理」链接。
  - 新增独立主题包合同 `Contracts/theme-spec.md`（`themeSchemaVersion: 1`，零可执行代码）：支持语义配色、表面材质（哑光 / macOS 原生 `NSVisualEffectView` 毛玻璃 / 轻颗粒 / 本地纹理图 ≤ 2 MiB）、字体族（系统已装字体 + 通用族）、圆角与阴影配置；基座仅保留 **3 套不可卸载保底主题**（暖白 / 暖炭 / 纯白），其余 13 套迁入官方主题市场（老用户升级自动无损保留当前主题）。
  - 主题管理页支持「固定单一主题」与「跟随系统（自由指定任意已装浅色主题 + 深色主题配对）」，并内置可视化「主题工坊」（克隆微调、实时窗口与弹层预览、WCAG 对比度校验、一键导入导出 `.aibrotheme.json` / `.aibrotheme.tar.gz`）及官方 / 社区 / 第三方主题源。
  - 向 `webApp` 沙箱网页微应用额外注入 `--aibro-radius`、`--aibro-control-radius`、`--aibro-font-family` 与 `--aibro-material` CSS 变量，使网页微应用与原生声明式插件同步跟随深度主题换肤。
- **插件适配建议**：
  - 现有所有声明式插件无需改动，继续使用 `AIBroDesignSystem` 语义 `tone` 与标准块即可自动适配哑光、毛玻璃、纹理与自定义字体主题；
  - `webApp` 插件可在 `injectCSS` 中额外读取 `--aibro-radius` 与 `--aibro-font-family` 进一步贴合用户所选深度主题。

## v2.1.0（2026-12-09）

- **新增受控沙箱网页微应用能力（`ui.webView` + 零进程 `manifest.webApp`，协议仍为 v1，完全向后兼容 `v2.0.0`）**：
  - `hostCapabilities` 新增 `"ui.webView"` 与 `"manifest.webApp"`；新增权限 `"ui.webView"`（`PluginProtocol.hostWebViewPermission`）。
  - **模式 A（零进程 `manifest.webApp`）**：支持 `runtime.kind = "webApp"`（无需可执行文件、无需子进程，仅需一个 `manifest.json`）与顶层 `webApp: PluginWebAppSpec` 字段，开发者 30 行清单即可把谷歌翻译、在线词典、网页工具直接做成 AI Bro 菜单栏与侧栏微应用插件。
  - **模式 B（混合声明式 `type: "webView"` 块）**：有子进程的插件可在 `popover.render` / `page.render` 返回 `PluginUIBlock.webView`（受 `ui.webView` 权限门控），与原生 Bento / 操作栏块混排。
  - **安全与体验内核保障**：
    - 仅在隔离模块 `PluginWebViewHost` 按需调用 macOS 系统 `WKWebView`（零 Chromium，冷启动零加载，最多 2 个常驻实例 LRU 回收），并由 `scripts/check-doc-drift.sh` 禁止其他模块 `import WebKit` 及禁止任何 `WKScriptMessageHandler`。
    - 强制 HTTPS、`allowedOrigins` 域名白名单（1–16 项）及非回环/非内网地址校验；域外链接自动交由系统默认浏览器打开，OAuth 登录弹窗复用同插件隔离 `WKWebsiteDataStore(forIdentifier:)` 并在完成后自动关闭。
    - 仅允许声明式 `injectCSS`（≤ 32 KiB，安全注入 `<style>`），严禁任意 JS 注入，严禁向网页暴露 `host.secrets` / `host.storage` 或宿主 RPC。
    - 弹层默认采用无地址栏、零多余内边距的全出血原生微应用机身（`showsToolbar` 默认 `false`，`popoverWidth` 支持 `360...760pt`、`popoverHeight` 支持 `280...820pt`）；支持拖拽顶栏离轨浮窗（自动置顶）、拖拽右下角自由调整并记忆尺寸、顶栏单图标一键直达、宿主实时注入 16 套主题 `--aibro-*` CSS 变量与 `data-aibro-theme`（外加可选 `darkModeStrategy: "adaptive"`）、首屏防白屏渐显，以及置顶切回焦点/中文 IME、`⌘[` / `⌘R` / `⌘W` / `⌘⇧P` / `⌃Tab` / `⌘X/C/V/A/Z` 全套快捷键。
- **插件适配建议**：
  - 纯网页封装插件直接采用 `runtime.kind = "webApp"` 并设置 `minHostVersion: "2.1.0"`，默认使用 `userAgent: "mobile"` 与最小 `allowedOrigins` 白名单；可用 `injectCSS` 去除冗余页头/页脚。
  - 原有原生数据型插件无需任何改动；混合插件在发送 `type: "webView"` 块前应检查 `hostCapabilities.contains("ui.webView")` 并在 `manifest.json` 中声明 `"ui.webView"` 权限。

## v2.0.0（2026-12-08）

- **产品版本换代，协议 v1 逐字冻结（插件零改动）**：
  - 宿主版本升至 `2.0.0`，但 `PluginProtocol.version` 仍为 `1`、能力/方法/权限集合对 v1 只增不减；握手、帧上限与错误码语义保持不变，已发布插件无需重新构建即可运行。
  - 基座侧新增冻结回归测试，逐条钉住 v1 的 17 项能力、27 个方法、3 个权限与帧上限；删除或改名会先在基座测试里失败。
- **新增宿主定时原语 `host.schedule`（协议仍为 v1，完全向后兼容）**：
  - `hostCapabilities` 新增 `"host.schedule"`；新增 `host.schedule.set` / `host.schedule.cancel` / `host.schedule.list` 与宿主推送通知 `plugin.scheduleFired`。
  - 宿主拥有时钟与幂等时间槽：每个槽最多触发一次；休眠唤醒或宿主重启后错过的多个槽合并为一次推送，并以 `lateBySeconds` 告知迟延，插件自行决定补做或跳过。插件未运行 / 未启用 / 熔断时不触发也不排队。
  - 支持 `interval`（`60…604800` 秒）、`daily`（`hour`/`minute` + 可选 ISO `weekdays`）、`once`（将来的 `at`）；每插件上限 `16` 条，落盘 `plugins/data/<id>/schedules.json`。
- **明确网络边界：基座不提供 HTTP 代理原语（无新增能力，仅合同澄清）**：
  - `plugin-protocol.md` 新增 §2.4：插件网络请求自理，宿主不路由、不缓存、不转发；对外通信必须 HTTPS，凭据不得出现在 URL 与明文日志中，插件不得把请求指向本机或宿主监听的地址。
  - 理由：代理原语不带来插件做不到的能力，却会把 SSRF 面与凭据过境责任集中到基座。若未来多个插件提出相同跨域需求，再以「白名单域名 + 无凭据 + 限速」的受限公网抓取形式新增。
- **插件适配建议**：
（定时断网、自定义触发、考勤补齐、行情轮询等）应改为检测 `hostCapabilities.contains("host.schedule")` 后使用宿主定时，而不是自建 `Timer`：这样休眠唤醒、宿主重启与多实例的宽限行为才一致。
  - 旧宿主不会广播 `host.schedule`，请保留既有自建定时作为降级路径。

## v1.4.0（2026-12-08）

- **纯插件基座收口（协议仍为 v1，完全向后兼容 `v1.3.8`）**：
  - 宿主彻底移除遗留的内建服务、模型、用量与便利贴页面及其适配器，以及旧 `AIBroGatewayProtocol` / Protobuf 探测层；宿主侧栏仅常驻「插件中心」与「设置」，所有业务页面与指标完全由已启用插件以声明式 UI 提供。
  - 基座仓库（`AIBro`）与官方插件仓库（`AIBro-plugins`）完成彻底物理拆分；合同 schema 2 仅导出基座事实（版本、协议、帧上限、能力、方法、权限与合同文档 SHA-256），插件私有模型与 Protobuf 生成代码完全由各插件自行拥有。
- **基座定位三层化与新能力 `ui.visual`（协议仍为 v1，完全向后兼容）**：
  - 设计合同从「基座是唯一设计权威、字段到造型一一映射」改为**内核 / 设计基础 / 呈现词汇表**三层：内核与设计基础由基座拥有，呈现形态交由插件在宿主词汇表内选择。基座不再为某类数据指定唯一造型，也不再静默丢弃插件显式给出的可视化。
- **插件适配建议**：
  - 无需调整 `protocolVersion`（保持 `1`）；如插件仍依赖宿主旧内建兼容回退页，应确保已迁移至完整 `ui.page` / `ui.popover` / `menubar.render` 声明式输出。
  - `item.progress` 只表达比例，不再隐含造型：缺省渲染为**连续比例细轨**（历史版本为 16 段分段条）。需要分段造型的插件请在 `metrics` 项上显式声明 `"visual": { "form": "segments", "segments": 4...24 }`；需要只显示读数不画图形时用 `"form": "readout"`；`"ring"` 提供单值表盘。
  - 卡片内 `progress` 与 `rings` / `miniBars` / `sparkline` 同时存在时，显式 `visual.form` 优先；未声明时维持 `rings > miniBars > sparkline > progress` 的缺省顺序。
  - 新增可选 `unit`（≤12 字符）声明单位，避免宿主词表猜测；`visual.showsValue` 可覆盖「有 `rings` 且值为纯百分比时隐藏顶部大字」的缺省判断。
  - 未知 `form` 与错误 JSON 类型一律降级为「未声明」，不会导致整块被丢弃；`list` 行仅 `track` / `readout` 有效，`hero` 同样支持 `visual` / `unit`，旧宿主会忽略这些未知键，无需等待基座升级即可开始发送。

## v1.3.8（2026-12-08）

- **全界面轻盈 `PingFang SC` 字阶与极细图标统一**：
  - 基座 `pageTitle`、`telemetryHero`、`quota`、`AIBroReadoutText` 默认字重收敛至 `.medium`，`AIBroSectionHeader` 与非激活列表行采用常规字重 + 暖炭灰；声明式卡片、弹层页签与列表图标统一为 `.light` 极细单色 SF Symbols。
  - 设置页升级为默认折叠的悬浮 16 色调色盘，菜单栏工作台右侧真实复用 `MenuBarDashboardView`（正文限高 `272pt` 预览）。
- **插件适配建议**：
  - 弹层首屏核心读数尽量控制在 `272pt` 内直读，避免在菜单栏工作台 1:1 模拟器中需要滚动才能看到关键指标。

## v1.3.7（2026-12-07）

- **新增原生文件选择器能力（`hostCapabilities` 新增 `"ui.filePicker"`）**：
  - 新增 `PluginUIAction.filePicker`（`PluginUIFilePickerSpec`：支持标题、按钮文案、多选、选目录、扩展名过滤）与表单字段 `PluginUIFormFieldKind.file`（直开原生 `NSOpenPanel` 文件选择卡）。
  - 由宿主主线程异步弹出系统访达，**零 JSON-RPC 超时风险**；选定路径通过 `page.action` 的 `payload.paths` 回传插件，预览态自动屏蔽误触发。
  - `PluginPermission` 新增 `process.userScripts` 展示文案；冷启动零个人目录扫描。
- **菜单栏多插件并排串联与 1:1 实时工作台**：
  - 顶栏支持同时串联展示多个已启用插件的 `PluginMenuBarPayload`，点击不同段直达对应弹层页签；基座对超宽或超过 3 项会提示刘海屏风险。
- **插件适配建议**：
  - 需要选择本地文件/目录的插件，请优先检测 `hostCapabilities.contains("ui.filePicker")` 并使用原生访达选择，避免让用户手输文件路径。
  - `menubar.render` 的 `compactText` / `standardText` 应保持极简（不要在有图标时再加重复英文/中文前缀），以适配多插件顶栏串联宽度预算。

## v1.3.6（2026-12-07）

- **16 套主题背景色板（8 浅色 + 8 深色，默认暖白）**：
  - 新增 6 套浅色纸感主题与 6 套深色 OLED 高定主题，全部经 `AIBroThemeStore` 统一驱动画布、卡面、文字、强调色与图表色，严守 WCAG AA ≥ 4.5:1。
- **插件适配建议**：
  - 严禁插件假定固定背景色或输出硬编码 RGB/Hex；严格使用 5 个语义 `tone`（`neutral` / `accent` / `success` / `warning` / `critical`），即可自动适配全部 16 套主题。

## v1.3.5（2026-12-07）

- **补全 `host.wifi` 系统定位授权 Hardened Runtime Entitlement**：
  - 宿主正式包补齐 `com.apple.security.personal-information.location = true` 与 `NSLocationAlwaysAndWhenInUseUsageDescription`，`host.wifi.requestAuthorization` 调用前自动置前应用以确保系统授权弹窗可见。
- **插件适配建议**：
  - 依赖自动读取当前 Wi-Fi SSID 的插件，建议提示用户升级基座至 `v1.3.5+` 以正常弹出定位授权框。

## v1.3.4（2026-12-07）

- **新增受控只读 Wi-Fi SSID 读取原语（`hostCapabilities` 新增 `"host.wifi"`）**：
  - 新增反向 RPC `host.wifi.status` 与 `host.wifi.requestAuthorization`，受 manifest 权限 `"system.wifiSSID"` 门控。
  - 返回 `authorizationStatus`、`interfaceName`、`powerOn`、`ssid`、`savedSSIDs`；冷启动零定位初始化，授权变更时宿主自动广播 `pageInvalidated` / `popoverInvalidated`。

## v1.3.3（2026-12-07）

- **菜单栏 380pt 弹层多插件图标展开轨**：
  - 启用插件 ≤ 4 个时展示完整标题滑轨；启用 ≥ 5 个（或英文标题超宽）自动切换为「当前项信号橙展开全名 + 其余项单色图标键帽」，支持 5–9 个插件一屏全露、`10+` 自动收敛至末位 `+N ▾` 溢出菜单；快捷键扩展至弹层 `1–9` / `Tab` / `←→`、主窗 `⌘1–⌘8`。
- **插件适配建议**：
  - 请为每个插件在 `manifest.json` 的 `icon` 与 `slots.sidebarPage.systemImage` 指定高辨识度单色 SF Symbol，确保在图标轨模式下清晰可辨。

## v1.3.2（2026-12-07）

- **8pt 独立闭合模块与四套纯平哑光主题（默认暖白）**：
  - `metrics(style: "bento")` 与主页面模块升级为独立 `8pt` 闭合卡片网格（主窗 `10pt` / 弹层 `8pt` 呼吸缝隙），`380pt` 弹层采用双环机身外框；树形列表（`indentLevel > 0`）增加 `1pt` 垂直树脊线。

## v1.3.1（2026-12-06）

- **声明式树形缩进列表（`PluginUIRowItem.indentLevel`）**：
  - 列表项支持可选 `indentLevel`（自动 clamp 至 `0...2`），当列表含子行时宿主自动切换树形分组排版（同组无硬分割线、跨组全宽分隔线、子行缩进 `level × 24pt`、缺图标时自动绘制按 `badgeTone` 着色的 `6pt` 圆点）。
- **渐进运维层与零配置优先约束**：
  - 宿主将运行日志、重载、SHA-256 权限详情与本地目录热挂载收纳至按住 `⌥ Option` 展开；零配置插件自动隐藏顶栏齿轮。
  - `plugin-visual-spec.md` 强制要求新插件 `optionsSchema` 默认空数组、上限 ≤ 2 项，禁止自建日志/重启等运维按钮。

## v1.3.0（2026-12-06）

- **精密工业仪器设计语言全面减法与光学数值拆分**：
  - 清除伪 3D 高光边与阴影，锁定整数排版字阶（`24 / 22 / 18 / 14 / 13 / 12 / 11 / 10pt`），新增 `AIBroReadoutText` 自动在首基线拆分数值与常见单位（`%`、`MB/s`、`°C`、`W`、`GB`、`tok/s` 等）。
  - 稳态/常规低负载指标默认归入 `neutral` 哑光中性态，确保国际信号橙成为唯一视觉焦点；支持主窗 `⌘R` 与弹层 `⌘R` 强制刷新（传入 `page.render` 参数 `{"forceRefresh": true}`）。

## v1.2.7（2026-12-06）

- **Direction A 精密工业仪器视觉语言正式确立（`hostCapabilities` 新增 `"design.hostFirst.v1"`）**：
  - 确立实体哑光阳极表面、国际信号橙单主色、12 刻度环形表盘、16 格分段 LED 电平条与 `1.5pt` 切削矩形 VU 柱阵，全面禁止毛玻璃、圆体字、Emoji 假图标与紫蓝渐变。
  - 新增 `Contracts/plugin-visual-spec.md` 作为插件唯一视觉权威并受 `host-contract.json` SHA-256 锁定。

## v1.2.6（2026-12-06）

- **Bento 纯数值卡片自动双居中 & 插件更新链路加固**：
  - `metrics(style: "bento")` 中不含 `rings` / `miniBars` / `sparkline` / `progress` 的纯读数卡由宿主自动水平+垂直双居中渲染（插件无需塞入无意义的 `progress: 0`）。
  - 插件版本升级时宿主自动重置崩溃计数与熔断锁并即时递增页面/弹层修订号刷新 UI。

## v1.2.5（2026-12-06）

- **卡片内多周期圆环（`hostCapabilities` 新增 `"ui.rings"`）**：
  - `PluginUIMetricItem.rings` 支持单卡内横向并排渲染 1–4 个 12 刻度精密环形表盘（`{ id, label, value, fraction, tone, detail? }`），中间可视化优先级确立为 **`rings > miniBars > sparkline > progress`**；纯百分比 `value` 不重复打印顶部大字。
- **旧版 API 受控一次性只读迁移（`hostCapabilities` 新增 `"host.legacyProviders"`）**：
  - 新增 `host.legacyProviders.export`，双门控要求已启用插件同时声明权限 `"migration.legacyApiProviders"` 且 `replaces` 包含 `"com.aibro.plugin.api-quota"`。
- **顶栏 `headerActions` 按钮单行防折行**。

## v1.2.4（2026-12-06）

- **高密度 Bento 卡片、微柱图与紧凑列表（`hostCapabilities` 新增 `"ui.bentoMetrics"`、`"ui.miniBars"`、`"ui.compactList"`）**：
  - `metrics` 支持 `style: "bento"` 与 `title`；`PluginUIMetricItem` 新增 `symbol`、`badge`、`badgeTone`、`miniBars`（最多 24 项）。
  - `list` 支持 `layout: "compact"`；`PluginUIRowItem` 新增 `symbol` 与 `secondaryValue`（紧凑模式自动去重与 `secondaryValue` 同值的 `badge`）。

## v1.2.3（2026-12-06）

- **中英双语实时跟随协议（`hostCapabilities` 新增 `"host.locale"`）**：
  - `plugin.handshake` 下发当前 `locale`（`"zh-Hans"` / `"en"`），语言切换时实时推送 `plugin.localeChanged` 通知；`manifest.json` 与 `registry.json` 支持 `nameEn` / `summaryEn` / `slots.sidebarPage.titleEn`。

## v1.2.2（2026-12-06）

- **纯微内核架构与插件自主声明式 UI 无条件优先**：
  - `hostCapabilities` 广播 `"ui.sparkline"`、`"ui.bars"`、`"ui.form"`、`"host.secrets"`、`"host.storage"`、`"manifest.replaces"`。
  - 新增受 `secrets.pluginVault` 门控的插件命名空间隔离 AES-GCM 加密仓 RPC（`host.secrets.get/set/delete/list`）与隔离键值存储 RPC（`host.storage.get/set/delete/list`）。
  - 新增 `PluginUIBlock.bars` 紧凑柱阵、单/双 `sparkline` 趋势曲线、逐块容错解码、带 `secret` 密码框的 `PluginUIAction.form` 表单弹窗，以及 `manifest.icon` 与 `manifest.replaces` 平滑替代迁移。

## v1.1.0（2026-12-05）

- **插件基座 2.0 首发（Plugin Protocol v1）**：
  - 确立 newline-delimited JSON-RPC 2.0 over stdio 双向通信、独立进程组两阶段回收、4 MiB 帧上限与崩溃熔断机制。
  - 开放声明式侧栏页（`page.render` / `page.action`）、380pt 菜单栏弹层（`popover.render`）、顶栏指标（`menubar.render`）、配置表单（`optionsSchema`）、只读上下文（`host.context.read`）及双向推送事件（`host.menubar.push` / `host.ui.invalidate` / `host.badge` / `host.notify` / `host.log`）。
