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

---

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
