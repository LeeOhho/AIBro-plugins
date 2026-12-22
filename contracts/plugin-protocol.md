# AI Bro 插件协议与基座 UI 遵循规范（v1）

本规范定义 AI Bro 基座与可执行插件的 JSON-RPC 2.0 标准输入输出协议、网页微应用的声明式清单、双语文案与安全边界。显示规则见同目录的[插件视觉规范](./plugin-visual-spec.md)。

---

## 1. 基座对所有插件的强制要求

所有官方与第三方插件在接入 AI Bro 基座时，必须遵循以下 5 条原则：

1. **以基座视觉规范为唯一权威（Host-First Design Language）**
   - 插件只输出声明式 JSON（`PluginPageDocument`、`PluginPopoverDocument`、`PluginMenuBarPayload`）。由 `AIBroDesignSystem` 提供语义颜色、8 档字阶、分组列表、数值与图表。新装默认纯白和蓝色强调，保留已有主题选择。详见 [插件视觉规范](./plugin-visual-spec.md)。
   - 优先使用独立 Bento 模组卡（`metrics style="bento"`）、内联多核 VU 微柱图（`miniBars`）/ 示波趋势线（`sparkline`）与单行紧凑列表（`list layout="compact"`），确保菜单栏 `380pt` 弹层一屏直读、主页面层次清晰。
   - 严禁硬编码颜色、严禁在文案中塞入 Emoji 充当图标（统一使用 SF Symbols `symbol`）、严禁自建原生视觉或假定浅/深色背景；若插件需将外部 HTTPS 工具网页作为菜单栏/侧栏微应用承载，必须通过基座受控的 `manifest.webApp` 或声明式 `type: "webView"` 块并声明 `ui.webView` 权限（见 §3.5）。
2. **插件使用宿主提供的语言**
   - 新配置从系统偏好依次匹配中文或英文，均未命中时用英文。升级沿用已有语言。插件读取 `plugin.handshake.locale`（`zh-Hans` 或 `en`），收到 `plugin.localeChanged` 后更新页面、弹层和菜单栏。此通知兼容内部偏好变更，设置面板没有语言选择。
   - `category` 和 `categoryEn` 是成对的可选清单元数据，各不超过 64 个 UTF-8 字节。正式插件管理用 `name` 或 `nameEn` 显示名称，仅按安装状态提供安装、更新、卸载。
   - `slots.sidebarPage.title` / `titleEn` 用于导航和点选后的通道名称，缺失时回退插件名。`compactTitle` / `compactTitleEn` 为兼容窄宽的可选短名，非空单行、最多 32 个 UTF-8 字节。安装前后不得用导航短名覆盖插件管理的名称。
   - `manifest.json` 与 `registry.json` 必须补齐 `nameEn`、`summaryEn` 与 `slots.sidebarPage.titleEn`。
3. **极简克制文案（简化说明文字）**
   - 标题、卡片副标题、徽章、空态与权限说明必须短句直达核心事实，禁止冗长解释、营销话术与重复控件选项含义的副标题。
   - 同一行的 `secondaryValue` 与 `badge` 不得堆叠重复信息（旧宿主兼容场景可同填，新版宿主在 `layout: "compact"` 下会自动去重）。
4. **能力驱动与零硬编码自描述**
   - 清单自描述 `capabilities`、`slots`、`icon`（SF Symbol）、`optionsSchema` 与可选 `replaces`（替代旧插件 ID 列表，安装时由宿主无缝迁移绑定并保留旧数据）。
5. **零明文凭据与严格隔离**
   - 密钥仅经 `host.secrets.*`（需声明 `secrets.pluginVault` 权限）存入宿主 AES-GCM 凭据仓，插件严禁明文落盘、打印日志或写入环境变量；非敏感配置使用 `host.storage.*`；停用或退出时必须可被整组回收。

---

## 2. 握手与双向 RPC 合同

### 2.1 `plugin.handshake`（Host → Plugin）

宿主拉起插件进程后发送首个握手请求，广播协议版本、当前语言与基座能力清单：

```json
{
  "protocolVersion": 1,
  "hostVersion": "3.0.0",
  "locale": "zh-Hans",
  "pluginID": "com.aibro.plugin.mac-monitor",
  "dataDirectory": "/Users/.../Application Support/AI Bro/plugins/data/com.aibro.plugin.mac-monitor",
  "options": {},
  "grantedContextReads": [],
  "hostCapabilities": [
    "design.hostFirst.v1",
    "ui.sparkline",
    "ui.bars",
    "ui.bentoMetrics",
    "ui.miniBars",
    "ui.rings",
    "ui.compactList",
    "ui.form",
    "ui.filePicker",
    "ui.visual",
    "ui.activityState",
    "ui.chartStyles",
    "ui.chartRawScale",
    "ui.composition",
    "ui.heatmap",
    "ui.mirrorTrace",
    "ui.linkedProbe",
    "ui.linkedProbe.compactHierarchy",
    "ui.instrument",
    "ui.webView",
    "ui.webView.surfaceContext",
    "host.secrets",
    "host.storage",
    "host.legacyProviders",
    "host.wifi",
    "host.schedule",
    "host.schedule.live",
    "host.locale",
    "host.surface.promote",
    "host.notify.route",
    "host.menubar.hideWhenIdle",
    "host.app.activate",
    "manifest.replaces",
    "manifest.webApp",
    "manifest.webApp.textQuery",
    "manifest.webApp.locale",
    "manifest.webApp.examples"
  ]
}
```

### 2.2 宿主 → 插件方法与通知

| 方法 | 类型 | 说明 |
|---|---|---|
| `plugin.handshake` | Request | 初始化握手，传入 `locale`、`options` 与 `hostCapabilities` |
| `plugin.localeChanged` | Notification | 宿主语言变化时广播 `{"locale": "zh-Hans" \| "en"}` |
| `plugin.optionsChanged` | Notification | 插件配置更新通知 |
| `page.render` | Request | 返回主窗 `PluginPageDocument`。可选 `{"forceRefresh": true}` 请求刷新。宿主按生命周期调度，顶栏无通用刷新按钮。 |
| `popover.render` | Request | 返回菜单栏弹层 `PluginPopoverDocument` |
| `page.action` | Request | 响应按钮点击或表单提交（`PluginUIAction.form`） |
| `menubar.render` | Request | 返回顶部状态栏 `PluginMenuBarPayload` |
| `plugin.scheduleTick` | Request | 进程内登记的采样到期，返回本轮处理状态（需 `host.schedule.live`，见下文） |
| `plugin.scheduleFired` | Notification | 宿主定时原语到点推送 `{"id", "scheduledFor", "lateBySeconds", "missedSlots", "coalesced"}`（需宿主广播 `host.schedule`；`missedSlots` 与 `coalesced` 自 `v2.7.1` 引入） |
| `plugin.vaultUpdated` | Notification | v3.2.1 起，基座更新凭据仓后可通知运行中的插件 `{"keys": [String], "profiles": [String]}`，同步使页面和弹层缓存失效。 |

> **时间槽语义（`host.schedule`）**：宿主拥有时钟与幂等簿记，插件只声明「什么时候想被叫醒」。每个时间槽最多触发一次；休眠唤醒或宿主重启后错过的多个槽**合并为一次** `plugin.scheduleFired`，并通过 `lateBySeconds`（迟延秒数）、`missedSlots`（本次合并覆盖的未触发槽数，至少为 `1`）与 `coalesced`（`missedSlots > 1` 时为 `true`）告知插件，插件自行决定补做还是跳过（例如定时断网可设宽限、行情轮询可直接跳过）。宿主不积压补发。新计划取登记后的第一个时间槽。休眠中的按需插件只由墙钟计划（`daily`、`once`）启动，周期检查保持休眠。`on-demand` 插件被用户唤醒后，可在握手完成时调用 `host.schedule.list` 读取 `lastFiredAt` 与 `missedSlots`，据此判定离线/休眠期间是否错过了时间槽。

### 2.3 插件 → 宿主原语

- `host.menubar.push` / `host.ui.invalidate` / `host.badge` / `host.notify` / `host.log`
  - **`host.ui.invalidate` 宿主合并语义（`v2.7.1+`）**：宿主对同一插件短时间内连续推送的 `host.ui.invalidate` 执行约 `180ms` 尾沿合并（自动并集合并 `page` 与 `popover` 目标），并对异步 `page.render` / `popover.render` / `menubar.render` 实行“最新请求胜出”与取消安全保护，确保进度型插件高频刷新时既不打断在途渲染、也不会将取消态显示为页面错误。
  - `host.notify` 要求声明 `host.notifications`、系统许可且未被用户拒绝。`host.notify.route` 接受可选 `target`，值为 `popover` 或 `page`。用户点击通知时定位发出通知的插件。弹层不可用时回退到可用的主窗页面。
- `host.permissions.status` / `host.permissions.request`（`v3.2.0+`，能力标识 `host.permissions`）：
  - **基座唯一权限所有权原则**：所有 macOS 系统授权与敏感能力归基座统一持有与一次性申请；插件严禁直接调用 `/usr/bin/security`、`SecItem*`、`sudo`、`osascript ... with administrator privileges`、`CLLocationManager`、`UNUserNotificationCenter` 等系统授权或密码接口。
  - `host.permissions.status`（空参数 `{}`）：返回本插件已声明权限在基座侧的实时状态 `{"permissions": { "<kind>": {"osStatus": "...", "grantedByUser": Bool, "reusable": Bool} }}`。自 `v3.2.1` 起，当插件声明 `system.keychainImport` 时，其条目额外携带 `"managedInSettings": true` 与 `"profiles": { "<profile>": {"vaultKey": "...", "inVault": Bool, "status": "imported" | "pendingSync" | "notInstalled"} }`，便于插件零弹窗判断入仓状态。
  - `host.permissions.request` 接收 `permission` 为 `host.notifications`、`system.wifiSSID` 或 `system.privilegedHelper`。仅允许在用户主动发起的 `page.action` 交互窗口内申请，后台返回 `-32004`。通知和读取 Wi-Fi 名称由基座按需请求系统授权。特权助手的 `requiresHostSettings: true` 表示插件无权自行安装，不代表应用内有相应页面。
  - 全部敏感宿主 RPC 实施双层强门控：未在 `manifest.json` 声明返回 `-32003`；用户已在基座关闭该插件复用权返回 `-32006`。
- `host.keychain.importOnce`（`v3.2.0+`，受 `system.keychainImport` + `secrets.pluginVault` + 用户显式 `page.action` 交互窗口三重门控，能力标识 `host.keychain.importOnce`；`v3.2.1+` 新增 `host.keychain.managedInSettings`）：
  - `host.keychain.managedInSettings` 与 `managedInSettings` 是沿用的宿主管理标识。插件读取 `host.secrets.get` 并监听 `plugin.vaultUpdated` 清除负缓存。仅由宿主校验用户手势和白名单后执行一次只读导入。启动、安装和后台刷新不自动申请。拒绝继续生效，不能引导用户寻找已撤下的面板。AI 订阅的本机配置导入不使用钥匙串接口。
  - **兜底与兼容 RPC 参数**：
    - 单项模式：`{"profile": "factory_cli" | "zcode_credential_encryption", "accountHint"?: String, "vaultKey"?: String, "force"?: Bool}`（仅接受基座硬编码白名单 `profile`，绝不接受插件传入任意钥匙串 `service` 名；`accountHint` 仅支持 64 位小写 hex 路径摘要）。若目标 `vaultKey` 已存在于插件 AES-GCM 加密凭据仓且 `force != true`，直接返回 `{"imported": true, "vaultKey": "...", "reason": "alreadyInVault"}` 且绝不触碰 macOS 钥匙串；否则由基座以固定签名身份只读一次并转存，返回 `{"imported": true, "vaultKey": "...", "reason": "imported"}`（失败返回 `notFound` / `userCancelled` / `invalidFormat` / `unavailable`）。
    - 批量模式（`v3.2.1+`）：`{"profile": "all", "force"?: Bool}` 或 `{"profiles": ["factory_cli", ...], "force"?: Bool}`，基座按序一次性处理所有本机存在且未入仓的白名单项（单项取消或缺失跳过不中断），返回 `{"imported": Bool, "importedCount": Int, "newlyImportedCount": Int, "results": [{"profile", "imported", "vaultKey", "reason"}]}` 并对新入仓项推送 `plugin.vaultUpdated`。
- `host.privileged.run`（`v3.2.0+`，受 `system.privilegedHelper` 权限与单一基座 `SMAppService.daemon` 特权助手门控，能力标识 `host.privilegedHelper`）：
  - 参数：`{"action": "wifi.power.set", "interfaceName": "en0", "enabled": Bool}`（严格枚举白名单，禁止任意命令或 Shell 参数；`interfaceName` 仅允许 `en0`–`en99`）。
  - 未安装或未批准时返回 `{"ok": false, "reason": "helperNotInstalled" \| "helperRequiresApproval", "helperStatus": "..."}`，不弹管理员密码框。已注册但系统待批准时才能引导至 macOS 登录项。具备授权时通过同签名校验的 XPC 执行，返回 `{"ok": Bool, "reason": String, "helperStatus": "authorized"}`。
- `host.app.activate`（`v3.1.0+`，受独立权限 `system.appFocus` 与显式用户交互窗口双重门控，能力标识 `host.app.activate`）：
  - 参数：`{"pid"?: Int, "bundleId"?: String}`（至少提供一项有效标识；`pid` 须为 `> 1` 的正整数，`bundleId` 须为非空无空白字符且 ≤ 160 字节的标识符）。
  - 返回：`{"activated": Bool, "reason": "activated" | "notRunning" | "activationFailed" | "rateLimited" | "unavailable"}`。
  - **安全边界**：未在 `manifest.json` 声明 `system.appFocus` 时返回 `-32003`；仅允许在用户显式点击声明式动作触发的 `page.action` 执行期间及完成后的短暂宽限窗（`1.5s`）内调用，后台自发调用一律返回 `-32004`，并实行单插件冷却节流。宿主仅通过 `NSRunningApplication.activate` 激活已运行的常规桌面应用（传入 CLI 子进程 PID 时自动沿只读父进程链查找所属终端或 IDE 窗口），绝不启动新进程、执行命令、模拟键鼠输入或读取窗口内容。
- `host.secrets.get` / `set` / `delete` / `list`（受 `secrets.pluginVault` 权限门控）
- `host.storage.get` / `set` / `delete` / `list`（隔离键值存储）
- `host.legacyProviders.export`（空参数 `{}`；双门控只读一次性继承旧版 `aibro.sqlite3` + `credentials.v1.aibro` API 服务与加密 Key，仅当已启用插件同时声明权限 `"migration.legacyApiProviders"` 且 `replaces` 包含 `"com.aibro.plugin.api-quota"` 时放行，绝不删除宿主旧库数据）
- `host.wifi.status` / `host.wifi.requestAuthorization`（受 `system.wifiSSID` 权限门控；由宿主签名 `.app` 包按需通过 CoreLocation + CoreWLAN 只读返回当前 Wi-Fi 名称 `ssid`、定位授权态 `authorizationStatus` 与本机已保存 Wi-Fi 列表 `savedSSIDs`；冷启动绝不主动申请定位权限，仅在用户显式点击触发 `requestAuthorization` 时弹出系统授权或跳转定位设置）
- `host.context.read`（只读共享无密钥摘要，需声明 `contextReads`）
- `host.schedule.set` / `host.schedule.cancel` / `host.schedule.list`（宿主定时原语，需宿主广播 `host.schedule`）：
  - `set` 参数 `{"id": "...", "kind": "interval" | "daily" | "once", ...}`；`interval` 需 `everySeconds`（`60…604800`），`daily` 需 `hour`（`0…23`）与 `minute`（`0…59`）及可选 `weekdays`（ISO `1`=周一…`7`=周日，缺省每天），`once` 需将来的 `at`（ISO8601）。返回 `{"id", "nextFireAt"}`。
  - `cancel` 参数 `{"id"}`；
  - `list` 返回 `{"items": [{"id", "kind", "nextFireAt", "lastFiredAt", "missedSlots"}]}`：
    - `nextFireAt`：下一次将触发时间槽（ISO8601 字符串，若无后续槽如已过期 `once` 则为 `null`）；
    - `lastFiredAt`（`v2.7.1+`）：最近一次实际触发的时间槽（ISO8601 字符串，尚未触发过则为 `null`）；
    - `missedSlots`（`v2.7.1+`）：严格晚于 `lastFiredAt ?? createdAt` 且不晚于当前时间、尚未触发的时间槽数量（整数 `>= 0`；含超过 6 小时宽限未补发的 `once` 槽）。
  - 每个插件最多 `16` 个定时，落盘于 `plugins/data/<id>/schedules.json`（`0600`）。同一 `id` 再次 `set` 会重置该定时（含已触发簿记，重置后 `lastFiredAt` 为 `null`、`missedSlots` 为 `0`）。
  - 到点由宿主推送 `plugin.scheduleFired`（含 `id` / `scheduledFor` / `lateBySeconds` / `missedSlots` / `coalesced`）；插件已停用或熔断时不触发也不排队（`on-demand` 插件的 `interval` 定时在休眠期不唤醒进程，醒来后可通过 `host.schedule.list` 的 `missedSlots` 判定是否需要补查）。

#### 2.3.1 进程存活期间的动态定时（协议 v1，基座 v3.3.1 起可选）

- 仅当握手有 `host.schedule.live` 时使用。插件向基座发 JSON-RPC 通知 `host.schedule.live`，例如 `{"seconds":9}`。每个运行中的进程共享一个活动计划，新通知替换旧计划。秒数允许小数，范围 1 至 604800，0 表示取消。可选 `once:true` 表示单次，`retryable:true` 仅限可重试的只读周期查询。退出即撤销，不写磁盘，不响应唤醒已退出的插件。旧基座沿用插件原有计时器，两路互斥。
- 到期由基座发送 `plugin.scheduleTick` 请求，参数 `{"attempt":0}`。插件返回 `{"status":"ok"}` 表示已处理本轮采样，`failed` 表示失败，`retry` 表示只读查询明确要求重试。它不代表异步启动的其他业务已经成功。每插件同时只允许一轮，错过多轮合并。只读周期查询明确返回 `retry` 时最多延后重试两次，超时、未知结果、单次动作和有副作用的操作都不会盲目补发。改期或取消优先于旧轮次的响应。
- 持久计划的 `host.schedule.list` 另返回实际配置（按类型给出 `everySeconds`、`hour`、`minute`、`weekdays` 或 `at`）。新进程握手后为过期的 `interval` 留一秒核对时间，墙钟计划不等待。基座已安排合并投递时，周期计划额外返回 `pendingDelivery: true`，插件应等待 `plugin.scheduleFired`，避免同时自主补查。字段缺省时兼容旧行为。尚未成功启动的插件不会把本轮记作已送达。通知保留每槽至多一次语义，插件仍需自行校验业务状态。

### 2.4 网络边界（插件自理，无宿主 HTTP 原语）

基座**不提供** `host.http.*` 类代理原语；网络请求由插件进程在自己的沙箱内自行发出，宿主不介入路由、不缓存、不转发任何请求内容。

- **仅允许 HTTPS**：插件对外通信必须使用 TLS；不得在未加密信道上传输任何用户数据或凭据片段。
- **凭据不出插件边界**：API Key 与密钥只通过 `host.secrets.*` 存取，严禁出现在请求 URL、HTTP Header 明文日志或传递给宿主的任何字段中。
- **不代理宿主内部接口**：插件不得将请求目标指向 `localhost`、`127.0.0.1`、`::1` 或宿主进程监听的任何地址；宿主不创建对外 TCP/HTTP listener，也不提供内网代理出口。
- 未来如有多个插件提出相同跨域网络需求，可在新协议版本中引入受限的匿名公网抓取原语（白名单域名 + 无凭据 + 限速）；在此之前，插件自行管理网络出口。

---

### 业务表单和对账（3.4.0）

- `ui.form.alternative` 下，空白录入表单可声明 `form.alternative`（`{id,title}`，分别为 1–256、1–80 UTF-8 字节）。只能与普通文本或密码输入共用，不与 `removal`、`submitOnChoice` 并用。用户显式点击才触发，关闭表单并只发动作编号，不传原动作参数、字段或文件。有草稿时不切换。未声明该能力的宿主保留原表单。AI 订阅用于「从本机导入」，本地读取与后续逐项授权导入分离。
- 3.5 起，`form.destructiveSubmit: true` 可标识清理等有损确认。要求 `fields: []`、非空影响说明 `subtitle` 与明确的 `submitTitle`，不能与 `removal`、`alternative`、`submitOnChoice: true` 组合。仅影响提交按钮强调色和键盘默认动作，不能代替服务端对象校验和授权。旧宿主仍须显示相同的确认内容。
- `ui.form.inlineFeedback` 下，`form.submitOnChoice: true` 仅接受一个可见 `choice` 字段（1–36 个唯一值，无删除动作或条件提示）。点选一行即提交该项，不预选、不自动提交。字段可携带 `notice`（仅字段展示时的影响提示）、`submitWhenVisible`（可见时的提交标题）或 `overnightStartKey`（指向之前普通文本时间字段，仅当结束时间较早时标明次日）。不得把密码字段用于显隐或时间比较。表单动作参数错误时，`page.action` 返回的页面可带 `formError` 短句（上限 120 字，不能含输入值或凭据）。仅在确认未生效时使用。宿主保持表单并允许修改，传输中断或结果未知时不得自动重试。`form.removal` 可声明 `{id,title}` 作为可撤销的移除按钮。按下只发送该动作编号和原动作已有的对象标识 payload，不附带草稿、文件或表单字段。插件在结果旁提供撤销。
- `ui.metric.selection` 下，`metrics.items[].choices` 可给出 2–64 个无表单、无文件选择、不跳转的动作，仅当前项使用 `primary`，其余为 `quiet`，标题为 1–256 UTF-8 字节。仅表示切换查看对象，不能触发外部登录切换。展示单个对象时省略。相同能力下可改用互斥的 `disclosure`，在卡片上展开或收起当前对象详情，只接受 `quiet` 且没有表单、文件选择、跳转的动作。
- `ui.metric.tabs` 下，`metrics.items[].tabs` 是同一对象两个视图的分段切换。恰好两项，标题不同、各 1–24 UTF-8 字节，一项 `primary` 表示当前视图，另一项 `quiet`。只允许无图标、无表单、无文件选择、不跳转的动作。同一动作可带不同 payload。可和 `choices` 并用，不能与 `disclosure` 同时提供。单一视图省略，切换后以插件返回的选中项和读数为准。缺少该能力时使用已有查看对象选择器。
- `ui.instrument.columns` 下，`rows` 的 `columnTitles` 为 4 个非空短标题，每项最多 64 UTF-8 字节。四列分别使用条目的 `title`、`subtitle`、`status`、`value`，条目自身的 `action` 可进入编辑。
- `ui.instrument.threeColumns` 下，`rows` 的 `columnTitles` 也可为 3 个非空短标题，每项最多 64 UTF-8 字节。按顺序使用 `title`、`status`、`value`，可用 `systemImage` 标识对象。缺少此能力沿用列表，四列格式不变。
- `ui.action.openInWindow` 下，弹层里用户点按的 `quiet` 动作可用 `openInWindow: true` 将对应主窗带到前台。仅适用于无表单和无文件选择的动作，在处理成功后打开当前插件。不支持的宿主忽略此属性。

### 卸载与自动计划（3.4.0）

提供自动执行的插件可在清单和握手声明 `plugin.removalProtection`。用户点击卸载后，支持 `host.removalProtection` 的宿主对运行中的此类插件发送 `plugin.removal.status`（无参数），返回 JSON 布尔值表示当前是否有启用的自动计划。查询不得改写任何配置。若为真，宿主先询问用户，取消时不执行任何变更。确认后发送 `plugin.removal.pause`（无参数），插件先持久化暂停，再返回 `true`。处理失败、返回值无效或超时都保留安装，禁止把失败计作卸载成功。手动执行、恢复安装或重新启动均不得重新激活被暂停的计划。旧插件继续原有生命周期。

3.6 对停用与卸载共用这一约束。握手含 `host.removalProtection.snapshot` 时，插件也可以返回 `{"count":1,"running":false,"revision":"本次标识"}`。count 只计生效中的计划。running 为真时保留插件并等待操作结束后重试。需暂停时，宿主只在用户确认后将本次 revision 传给 `plugin.removal.pause`。插件在同一临界区内比对生效中的计划、运行状态和修订号，单次消费标识，不一致返回 false。标识不得包含用户数据。老插件返回布尔值时不推断数量。停用后保留记录，重新启用或撤销卸载不恢复已暂停的自动化。

## 3. 声明式 UI Block 与菜单栏载荷契约（向后兼容，逐块容错解码）

`PluginPageDocument.blocks`（上限 24 块）与 `PluginPopoverDocument.blocks`（上限 8 块）均采用逐元素容错解码（未知 `type` 自动跳过，不影响同页其他合法块）。

### 3.0 菜单栏状态载荷（`PluginMenuBarPayload`，`menubar.render` / `host.menubar.push`）

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `pluginID` | `String` | 是 | 与 `manifest.id` 一致的插件标识 |
| `pluginName` | `String` | 是 | 当前语言下的插件名称（用于多段串联与悬浮提示） |
| `symbol` | `String?` | 否 | macOS 14+ 单色 SF Symbol 名称（缺省回退 `manifest.icon`） |
| `compactText` | `String` | 是 | 紧凑密度顶栏读数（建议 ≤ 8 字符，如 `84%`、`1.2M/s`、`3/5`；不要加冗余前缀） |
| `standardText` | `String` | 是 | 标准密度顶栏读数（如 `Codex 84%`、`↓1.2M`） |
| `detailedText` | `String?` | 否 | 详尽密度顶栏读数；缺省回退 `standardText` |
| `gaugeFraction` | `Double?` | 否 | 主微表盘/进度条比例（自动 clamp 至 `0...1`，用于「微表盘 / 柱条」顶栏样式） |
| `secondaryGaugeFraction` | `Double?` | 否 | 次级微表盘比例（自动 clamp 至 `0...1`，双环微表盘时生效） |
| `tone` | `PluginMenuBarTone` | 否 | 状态栏语义色，缺省 `"neutral"`（合法枚举见下表） |
| `tooltip` | `String?` | 否 | 顶栏悬浮提示文本（多插件串联时自动合并展示），缺省 `""` |
| `needsAttention` | `Bool?` | 否 | 是否在状态栏图标右上角叠加提醒点，缺省 `false`；`v3.1.0+` 中 `needsAttention: true` 自动等价触发 `activityLevel == "urgent"` |
| `activityLevel` | `"idle" \| "active" \| "urgent"` | 否 | `v3.1.0+` 事件型活跃度（能力 `host.surface.promote`）：`"urgent"` 需人工介入、优先浮起并附提醒点；`"active"` 进行中、按需临时浮起；`"idle"`（或缺省）空闲，回归用户原位置 / 折叠回「更多插件」。宿主统一做防抖、滞后回落与最多同时浮起 2 个限制，绝不改写用户 Top 3 常用设置 |
| `hideWhenIdle` | `Bool?` | 否 | `v3.1.0+` 顶栏空闲隐身建议（能力 `host.menubar.hideWhenIdle`）：为 `true` 时建议宿主在 `activityLevel == "idle"` 期间于系统顶栏 0 像素隐身、一旦进入 `active`/`urgent` 立即显现；用户可在菜单栏工作台对任意插件显式覆盖该开关 |

**`PluginMenuBarTone` 词表与兼容策略**：

| 取值 | 语义与视觉 | 兼容说明 |
|---|---|---|
| `"neutral"` | 默认哑光中性墨色（跟随系统顶栏浅/深色） | 稳态、无告警指标默认使用 |
| `"healthy"` | 瑞士仪器绿（充裕/健康态） | **协议 v1 规范值（永久保留兼容）**；若插件需兼容 `v2.7.0` 及更早宿主，**必须继续发送 `"healthy"`** |
| `"success"` | 等价映射为 `healthy`（`v2.7.1+` 兼容别名） | 为避免与 UI 块 `PluginUITone.success` 混淆，`v2.7.1+` 解码层自动接受 `"success"` 并映射为 `.healthy`；旧宿主不支持此别名 |
| `"warning"` | 仪表琥珀（偏低/需关注） | 与 `PluginUITone.warning` 同名 |
| `"critical"` | 氧化警示红（告急/故障） | 与 `PluginUITone.critical` 同名 |

> 兜底：`v2.7.1+` 遇到未知 `tone` 字符串（如误传 `"accent"`）会自动降级为 `"neutral"`，不再导致整条 `PluginMenuBarPayload` 解码失败。

### 3.1 `type: "metrics"`（支持独立 Bento 小卡片网格）

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `id` | `String` | 是 | 块唯一 ID |
| `title` | `String?` | 否 | 可选区段标题（弹层紧凑标题 / 主页面 `AIBroSectionHeader`） |
| `style` | `String?` | 否 | `"grouped"`（默认，单面板分割）或 `"bento"`（独立 `surface` 倒角模组卡网格，弹层 2 列 / 主页面 2–3 列，间距 8–10pt，等高对齐且按 `item.id` 原地复用插值；纯数值卡自动水平+垂直双居中） |
| `items` | `[PluginUIMetricItem]` | 是 | 最多 12 项（v2.8 放宽）；单项可声明 `span: 1...3` 实现不对称 Bento 宽卡 |

**`PluginUIMetricItem` 字段**：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `id` / `label` / `value` | `String` | 是 | 标识、简短标签、主数值 |
| `symbol` | `String?` | 否 | SF Symbol 头部图标（显示在 `label` 左侧） |
| `badge` / `badgeTone` | `String?` / `PluginUITone?` | 否 | 卡片首行右上角 `3.5pt` 倒角丝印 LED 徽章（默认 `neutral` 哑光灰） |
| `rings` | `[PluginUIRingItem]?` | 否 | 卡片内 1–4 个横向并排精密表盘（v2.8 缺省为 **270° 机械仪表弧**，圆心内嵌等宽数值 + 底部开口丝印标签，可通过 `visual.dialStyle: "ring360"` 切换 360° 嵌字环；单项 `{ id, label, value, fraction, tone, detail?, series? }`，悬浮显示 `detail`；未声明 `visual.form` 时以 `rings` 优先、不渲染 `progress`，且当 `item.value` 为纯百分比时不重复打印顶部大字百分比，仅含金额/积分余额时保留上方余额） |
| `miniBars` | `[Double]?` | 否 | 内置多核天际线微柱图（每项 clamp 至 `0...1`，最多前 24 项，峰值自动高亮） |
| `sparkline` / `sparklineSecondary` | `[Double]?` | 否 | 单/双轨示波趋势曲线（默认保形单调三次样条 + 真虚线次轨 + 0-RPC 磁吸探针；缺省 clamp 至 `0...1` 最多 60 点；声明 `scale.mode: "raw"` 后保留原始真值最多 240 点并自动绘制 Y 轴刻度与窄幅护栏） |
| `progress` | `Double?` | 否 | 单标量比例（clamp 至 `0...1`）。**只表达「按比例展示」，不隐含造型**：形态由 `visual.form` 决定，未声明时渲染为连续比例细轨 |
| `visual` | `PluginUIVisual?` | 否 | 图表形态、造型变体、卡内构图、色板槽位与刻度开关（见 3.1.1），需宿主广播 `ui.visual` / `ui.chartStyles` |
| `unit` | `String?` | 否 | 显式单位（≤12 字符）。命中 `value` 后缀时按光学值/单位基线拆分；未声明或未命中时沿用宿主内置单位词表 |
| `detail` | `String?` | 否 | 底部单行简短元信息 |
| `tone` | `PluginUITone` | 否 | 语义色：`neutral` / `accent` / `success` / `warning` / `critical` |
| `span` | `Int?` | 否 | 可选 Bento 跨列宽度（`1...3`，v2.8+），在 3 列主窗 / 2 列弹层中实现不对称宽卡 |
| `state` | `PluginUIActivityState?` | 否 | 可选声明式运行态（`"idle" \| "running" \| "done"`，见 §3.3.2，需宿主广播 `ui.activityState`）；`running` 在卡片左上图标位渲染原生旋转指示器，`done` 渲染完成确认态；未知值降级为 `nil` |

> 中间可视化区先看 `visual.form`：显式声明时按声明渲染，并压过 `rings` / `miniBars` / `sparkline`。未声明 `visual` 时沿用缺省顺序 **`rings`（1–4 项） > `miniBars`（≥2 项） > `sparkline`（≥2 项） > `progress`（连续细轨）**。形态由插件选择，宿主不再为某个字段指定唯一造型，也不会静默丢弃插件显式给出的可视化。

#### 3.1.1 `visual`：松散约束下的插件图表自主权词汇表（`ui.visual` / `ui.chartStyles` / `ui.chartRawScale`）

自 `v2.8.0` 起，基座仅守住安全防爆、主题色板和谐、原生工艺下限与窄视口不丢数据 4 条好约束，将数据量纲、图形变体与构图选择权全面下放给插件：

| 字段 | 可选值 / 类型 | 宿主缺省与说明 |
|---|---|---|
| `form` | `"track"` / `"segments"` / `"ring"` / `"readout"` / `"wash"` | 缺省连续刻度细轨；`"wash"` 为列表行整行微浸润背景占比条（v2.8+） |
| `segments` | `Int`（`4...48`）或 `"auto"` | 未声明或 `"auto"` 时按容器宽度自适应硬件 LED 晶格密度；显式整数 clamp 至 `4...48` |
| `dialStyle` | `"arc270"` / `"ring360"` | 缺省 **`"arc270"`**（270° 机械仪表弧，圆心嵌字 + 内圈刻度冠）；插件可自选 `"ring360"`（360° 中心嵌字环） |
| `barStyle` | `"skyline"` / `"capsules"` / `"ranked"` | 缺省 **`"skyline"`**（干净天际线 + 1pt 零基线）；可选 `"capsules"`（轻槽刻度）或 `"ranked"`（水平排行微浸润） |
| `curveStyle` | `"smooth"` / `"step"` / `"linear"` | 缺省 **`"smooth"`**（Monotone Cubic Hermite 保形样条，绝不超调）；可选 `"step"` 或 `"linear"` |
| `traceLayout` | `"overlay"` / `"mirror"` | 缺省 `"overlay"`（实线主轨 + 虚线次轨）；`"mirror"` 为中轴零线上下双向镜像示波器（`ui.mirrorTrace`） |
| `cardLayout` | `"stacked"` / `"split"` | 单环卡默认 **`"split"`**（左读数 + 右表盘，消除死白）；其他卡片默认 `"stacked"`，插件可自由指定 `"split"` |
| `series` / `secondarySeries` | `"series1"`…`"series6"` | 主题联动 6 槽图表色板（替代手写 RGB，换肤零破皮） |
| `scale` | `PluginUIChartScale?` | `{ mode: "raw" \| "normalized", unit?, min?, max?, benchmark?, benchmarkLabel?, labels? }`（`ui.chartRawScale`） |
| `showGrid` / `showTicks` / `showBenchmark` / `thermalGradient` / `interactiveProbe` | `Bool?` | 按需开关水平参考线、四分位/表盘刻度、均值基准线、VU 高负载热区渐变与 0-RPC 悬停探针 |
| `showsValue` | `Bool?` | 覆盖宿主「有 `rings` 且值为纯百分比时隐藏顶部大字」的缺省判断 |

- **前向兼容兜底**：所有字段均可选；未知枚举或错误 JSON 类型按字段静默降级为缺省，**绝不**导致整块被丢弃。

### 3.2 `type: "list"`（支持单行紧凑列表）

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `id` | `String` | 是 | 块唯一 ID |
| `title` | `String?` | 否 | 可选区段标题 |
| `layout` | `String?` | 否 | `"standard"`（默认）或 `"compact"`（单行紧凑行高约 28–32pt） |
| `rows` | `[PluginUIRowItem]` | 是 | 最多 100 项 |

**`PluginUIRowItem` 字段**：`id`、`title`、可选 `symbol`（左侧图标槽单色 SF Symbol）、`subtitle`、`secondaryValue`（右对齐等宽次级数值列，排在 `value` 左侧）、`value`、`badge`、`badgeTone`、`progress`、`visual`（可选，仅 `track` / `readout` 有效）、`action`、`indentLevel`（可选整数 `0...2`，解码自动 clamp；`nil` 或 `0` 为普通行/父分组行，`>= 1` 为缩进子行，向后兼容不升 `protocolVersion`）、`state`（可选 `"idle" | "running" | "done"`，见 §3.3.2；`running` / `done` 态在左侧图标槽原生展示旋转/完成指示器并覆盖静态 `symbol`，无需再手动替换 `arrow.triangle.2.circlepath`）。
> 兼容性去重与树形层级：`layout == "compact"` 且 `secondaryValue != nil` 时，若 `badge == secondaryValue` 宿主自动跳过重复胶囊，仅保留差异状态胶囊（如 `"持续高载"`）。当同一 `list` 中存在 `indentLevel > 0` 的行时，宿主自动切换为树形分组渲染：仅在 `indentLevel == 0` 的行上方绘制跨组分割线，子行按 `level * 24pt` 物理左缩进并附 `6pt` 前导圆点（显式 `symbol` 优先），副标题与 `2pt` 进度细轨与子行标题左对齐。

### 3.3 `type: "hero"` 与其他内置声明式块

#### 3.3.1 `type: "hero"` 正式字段表

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `id` | `String` | 是 | 块唯一 ID（刷新前后保持稳定） |
| `title` | `String` | 是 | 顶部区段标签（`13pt Medium`） |
| `value` | `String` | 是 | 核心大号等宽读数（`24pt Semibold`） |
| `unit` | `String?` | 否 | 显式单位（≤ 12 字符）。命中 `value` 尾部时自动做光学值/单位拆分（尾随带空格保留间隔，紧贴如 `%`/`°C` 保持紧密）；未声明或未命中时按宿主内置词表拆分（`MB/s`、`KB/s`、`GB/s`、`B/s`、`tok/s`、`RPM`、`TB`、`GB`、`MB`、`KB`、`W`、`ms`、`积分`、`pts`、`Token`、`tokens`、`°C`、`%`；含 `·` 或非 `/s` 斜杠的复合读数保持整串不拆） |
| `subtitle` | `String?` | 否 | 底部补充说明文字（支持自动换行） |
| `progress` | `Double?` | 否 | 单标量比例（自动 clamp 至 `0...1`） |
| `sparkline` / `sparklineSecondary` | `[Double]?` | 否 | 单/双轨示波趋势曲线（clamp 至 `0...1`，最多最近 60 点；主窗高 `46pt` / 弹层高 `28pt`） |
| `visual` | `PluginUIVisual?` | 否 | 单标量形态覆盖：`visual.form` 支持 `"track"`（连续细轨，`5pt`）、`"segments"`（分段电平条，`8pt`，段数 `4...24` 默认 `16`）、`"ring"`（12 刻度单环，`36pt`）、`"readout"`（仅读数，不画图形）；`visual.showsValue: false` 可隐藏大号读数。显式 `visual.form` 优先级高于 `sparkline` / `progress`；未声明时按 `sparkline（≥2 点） > progress（track） > readout` 自动选择 |
| `tone` | `PluginUITone` | 否 | 语义色，缺省 `"neutral"` |
| `actions` | `[PluginUIAction]` | 否 | 右上角键帽操作栏（弹层最多直露 2 个、主窗最多直露 4 个，超出自动收入「更多」菜单），缺省 `[]` |
| `state` | `PluginUIActivityState?` | 否 | 可选声明式运行态（`"idle" \| "running" \| "done"`，见 §3.3.2）；`running` / `done` 在 `title` 左侧呈现原生指示器 |

#### 3.3.2 声明式运行与完成态（`state`，`ui.activityState`，`v2.7.1+`）

`hero`、`PluginUIMetricItem` 与 `PluginUIRowItem` 共同支持可选横切字段 `state`（`PluginUIActivityState`）：

| 取值 | 基座原生呈现 | Reduce Motion 降级 |
|---|---|---|
| 省略 / `"idle"` | 保持默认静态图标与布局（零开销） | 一致 |
| `"running"` | 在图标槽 / 标题前导位渲染原生 `CALayer` 柔和旋转弧（默认主题色或沿用项 `tone`），视图离屏或隐藏时自动停止渲染，零后台能耗 | 自动停转，降级为静态 3/4 精密弧 + 中心点 |
| `"done"` | 在同一位置切换为瑞士仪器绿（`success`）圆环勾选确认态，并随 `running → done` 触发单次轻阻尼定格过渡 | 即时切换，无缩放动画 |

> 向后兼容：协议版本仍为 `1`；插件可检查 `hostCapabilities.contains("ui.activityState")` 判断宿主是否支持原生动效；旧宿主自动忽略未知的 `state` 键；未知字符串或错误 JSON 类型解码为 `nil`（不丢弃块）。

从 v2.9.1 起，基座可以在相邻的真实 `progress` 值之间连续绘制。任务只需提交最新测量值，保持同一对象的 ID 和单位稳定。未知总量时省略 `progress`。数值到达 1 不会自动触发成功提示，收到成功结果后再发送 `state: "done"`。系统减少动态效果时直接显示最新读数。

#### 3.3.3 其他内置块与交互原语

- `type: "bars"`：独立精密柱图块（v2.8 上限放宽至 **120 项**，支持 90 天趋势自动抽稀 X 轴；支持可选 `visual` / `scale`，单项支持 `fraction` 或原始 `value`、`highlight` 与 `series`，内置 0-RPC 悬停准星与均值参考线）。
- `type: "composition"`（`ui.composition`，v2.8+）：堆叠构成条（`{ id, title?, subtitle?, totalText?, segments: [{ id, label, value, valueText?, detail?, tone?, series? }], visual? }`，最多 12 段），内置分段条与图例双向悬停联动高亮。
- `type: "heatmap"`（`ui.heatmap`，v2.8+）：单色 4 阶活动热力矩阵（`{ id, title?, subtitle?, summary?, cells: [{ id, label?, date?, value, valueText?, level? }], columns?, rows?, visual? }`，最多 371 格 / 53 周），窄弹层自动裁保最近周数，内置 0-RPC 格子悬停探针。
- `type: "callout"` / `"actions"` / `"empty"`：语义提醒条、操作按钮栏（当 `actions` 含唯一 `primary` 与同排 `quiet` 且无图标/表单/文件选择时自动渲染为单选分段轨）与标准空态。
- `PluginUIAction.form`：基座统一原生表单（支持 `text` / `secret`（内置密码显隐切换与关闭自动清空）/ `multiline` / `toggle` / `choice` / `file`（含原生 `NSOpenPanel` 文件浏览按钮，需宿主广播 `ui.filePicker`），最多 12 字段）。
- `PluginUIAction.filePicker`：用户显式点击按钮时由宿主直接调起原生 `NSOpenPanel`（`{ title, prompt?, allowsMultipleSelection?, canChooseDirectories?, allowedExtensions? }`，需宿主广播 `ui.filePicker`），零 RPC 超时风险；用户选定后宿主将 `payload.paths: [String]` 透传至 `page.action`（取消则不发送）。
- `PluginPageDocument.headerActions`：顶栏操作按钮固定单行不折行，适配窄窗口多按钮对齐。
- 弹层的宽度、高度和滚动边界见[380pt 弹层预算](./plugin-visual-spec.md#popover-budget)。

#### 3.3.4 联动时间轴（`ui.linkedProbe`，3.0.0 起）

3.4.0 握手 `ui.linkedProbe.pointMetrics` 允许每个 `points[]` 另带 `summaryMetrics`，字段与探针总览相同（最多四项）。各时段独立汇总，禁止把区间百分比平均后当作时段百分比。`initialSelectionMode: "range"` 时进入页面先显示区间合计。

插件仅在握手收到 `ui.linkedProbe` 时发送 `{"type":"linkedProbe","id":"activity","probe":{…}}`，否则继续发送原有图表和列表。适用于可按分类精确加总的非负整数序列。一个页面或弹层只安排一个主时间轴。字段如下。

| 字段 | 约束 |
|---|---|
| `groupID`、`dataRevision` | 当前插件的稳定选择组与本批数据版本。主窗口与弹层共用相同语义时使用相同的组和点 ID |
| `title`、`unit`、`scaleTitle`、`breakdownTitle`、`comparisonTitle?` | 已本地化的区间标题、单位、表盘中心说明、构成区标题和对照说明 |
| `points` | 2 至 120 个按时间排序的点。各含唯一 `id`、表盘短值 `label`、轴刻度 `tick`、完整读数说明 `title`、整数 `value`。可选 `available: false` 标记尚未发生的点，值须为零且不可声明对照，界面显示破折号。可选 `previous` 表示同口径对照，缺测留空。可选 `samples` 包含 1 至 12 个按顺序排列的子区间值，须精确加总到 `value` |
| `initialPointID?` | 只能引用本组已有点，缺省为最后一点 |
| `initialSelectionMode?` | 可选 `"range" \| "point"`（`v3.2.0+`，缺省 `"point"`）。设为 `"range"` 时默认进入「区间总览态」：主读数展示区间合计、构成表按区间加总与占比展示、全部柱体常亮；用户点击柱体、转动表盘或点击「定位峰值」即切入单点下钻态，再次点击已选柱体或点「返回区间合计」切回总览态。无论总览态或单点态，构成表与展开子行均按当前展示值实时降序排列，当前为 0 的项自动折叠收起 |
| `compactHierarchy?` | 布尔值，仅在收到 `ui.linkedProbe.compactHierarchy`（3.4.2 起）后可声明。为 `true` 时，弹层及 3.5.0 起的主窗用第一维作组标题，列出该组下第二维的非零项，省略分组选择器。组值按行求和，子项取精确行列组合，组与子项占比均以当前区间或时点的总量为分母。子项占比通过悬停或读屏获取。旧主窗和未启用时保持分组选择器。弹层的周期动作与 `periods` 使用相同 ID 顺序时，历史日期可保留未选中任何预设的分段控件，仍可一键回到今天 |
| `dimensions` | 两个维度，各含 `title` 和 0 至 64 个 `members`。成员含维度内唯一 `id`、`title`、可选 SF Symbol 名 `symbol` |
| `series` | 最多 512 条。每条含从零开始的 `row`、`column` 成员索引及与时间点等长的 `values` 数组。每个组合只可出现一次。每列之和必须与对应时间点的值一致 |
| `periods?`、`dates?` | 最多 6 个周期和 92 个按从早到晚排列的日期选项，每项含唯一 `id`、`title`、可选 `selected`。非空集合恰好一项选中。用户选择时走原有 `page.action`，只传该项 ID，不支持表单和文件选择器 |

所有计数、子项和总量均在 0 至 Int64.max 之间。短文本使用 UTF-8，不含控制字符，长度上限 160 字节，单位 32、表盘说明和短值 48、刻度 24、图标名 80、选项标题 64 字节。不合法时舍弃整个块，其他合法块照常渲染。单帧仍为 4 MiB。

拨盘、方向键、峰值和分类切换只改变宿主视图的临时状态。只共享同一插件同一组仍存在的点 ID，不共享数值。数据版本变化后从新文档取数，旧点消失时回退到初始点。停用或重启后清除选择。不新增存储、网络、凭据或上下文权限。

#### 3.3.5 分组仪表（`ui.instrument`，3.0.1 起）

握手含 `ui.instrument` 时可发送 `{"type":"instrument","id":"stable","panel":{"layout":"meters","items":[{"id":"load","title":"CPU","value":"32","unit":"%","progress":0.32}]}}`。未广播时返回旧块。文档维持 24 / 8 块和 4 MiB 帧上限，非法块单独丢弃。

- `panel` 的 `layout` 必填。可选 `title/subtitle/systemImage/tone` 是区段信息，`actions` 为至多 6 个原有动作。首个面板可提供 `choices`（1 至 6 个动作，恰好一个 primary，不带表单或选取器），用 `tabs: true` 切换下划线导航。改变选择仍由插件回传状态。
- 表单 choice 字段可加 `slider: true`，2 至 101 个有效选项以步进滑杆呈现。提交值仍为原始选项 value。
- 在握手有 `ui.instrument` 时，表单字段 `multiChoice` 可把 1 至 36 个 `choices` 呈现为开关列表。每项 `value` 唯一且非空，`label` 为标题，可选 `caption` 为次行，分别最多 256、512、256 字节。默认值和提交值均为已选字符串 value 的无重复数组。`required` 要求至少选一项。取消不提交，插件仍须校验名单。旧基座使用原表单。
- 同一能力的表单可写 `visibleWhen: {"key":["value"]}`，最多两个条件，全部匹配时才显示、校验、提交该字段。只读取前面可见的 choice 或 toggle（`"true"` 或 `"false"`）选择值，不读取文本和秘密值。每个键至多 128 字节，1 至 36 个匹配值分别不超过 256 字节。插件自行处理未提交的字段，保留原来的值或使用表单约定的默认值。
- `items` 采用唯一非空 `id` 和 `title`。附加字段为 `subtitle/systemImage/value/unit/badge/detail/status/selected/tone/progress`。进度取 0 到 1，缺失表示未知。可选 `action`、`actions`（最多 8 项）、配对的 `toggle` 动作与 `isOn` 布尔值沿用原有 action 模型。禁止传入凭据。
- `dials/meters` 最多 12 项，`summary/readings` 最多 4 项。`segments/rows/services/events/commands/storage` 最多 128 项。`histogram` 最多 48 列，title 与 subtitle 分别标注含义和总量。各项 title 为横轴标签，value 为原始读数，progress 为相对高度，缺失即未知。`calendar` 固定 16 周 × 7 日，按周从左到右、周内从上到下排列，周日为首日，缺失日期省略 progress。`note` 不含数据项。
- `events` 的 `milestones` 可提供 1 至 4 个已观察到的步骤，每个最长 64 个 UTF-8 字节。3.0.4 起，带 `detail / badge / milestones` 的条目在 380pt 弹层点击即原地展开并同步主窗选中态，不再强行弹出主窗口；无展开内容的条目仍可携带无表单、无文件选取器的 quiet 动作。弹层 `services` 渲染紧凑 12 格分段微条，`series` 渲染行内迷你折线，`dials` 多周期表盘底部呈现选中项消耗节奏与内联动作。
- `linkedProbe` 可同时声明 `inspector: {title,caption,count,action?}` 与可选 `summaryMetrics: [{label,value,unit?,subtitle?,tone?}]`（最多 4 项，用于主窗 4 格遥测带与弹层紧凑双列摘要，如请求数、缓存命中率、解码速度与输入/输出构成）。摘要在宿主按当前游标对第一维分组求和，title、caption 和 count 分别最多 160、256 和 64 UTF-8 字节，action 沿用页面动作。
- `motion` 单项，必须有实测 progress。`selected` 标记正在执行。只有 progress 到 1 且 tone 为 success 才绘制成功。动效由基座按显示空间与系统动态偏好在本地决定。插件无需提供样式选项，面板不接受 choices，最多一个底部动作。
- `samples` 为最多 256 个有限采样值。`series` 最多 36 项，各项可带至多 512 个 `points`，按时间顺序提供 `label/amount/text` 及可选 `change/tone`。曲线只用 amount 定位，读数使用对应点的 text。采样与坐标绝对值均须低于 1e24。不得根据插值或缺失的时间点伪造实测值。指针移动不触发 RPC。

### 3.4 `manifest.optionsSchema` 极简配置与宿主渐进呈现规范

- `optionsSchema` 仅用于兼容既有配置。优先零配置，不再生成偏好按钮、更多菜单或设置页。业务对象需要用户输入时，在对象旁通过 `form` 提交。
- 轮询和采样由插件自行节流。保存上一次显式选择，避免重复暴露默认周期、排序或分散的探测开关。详见[插件视觉规范](./plugin-visual-spec.md)。
- 运维与调试使用开发工具和隔离目录。普通界面不以 Option 键或错误横幅开放日志、重启、权限页、手动校验或开发目录挂载。下载校验与进程监督由基座执行。

### 3.5 受控沙箱网页微应用（`ui.webView` 与零进程 `manifest.webApp`，`v2.1.0+`，`v2.7.2` 增强）

AI Bro `v2.1.0+` 广播 `"ui.webView"` 与 `"manifest.webApp"`，`v2.7.2+` 额外广播 `"manifest.webApp.textQuery"`、`"manifest.webApp.locale"` 与 `"ui.webView.surfaceContext"`（协议版本仍为 `1`，完全向后兼容），允许插件开发者以两种模式在菜单栏弹层或主窗口侧栏中承载外部 HTTPS 轻工具网页（如翻译、词典、AI 对话、速查表等）。所有网页均由宿主隔离模块调用 macOS 系统 `WKWebView` 按需渲染（零 Chromium、冷启动零实例、最多 3 个活跃实例 LRU 自动回收）。

#### 模式 A：零进程纯清单模式（`manifest.webApp` — 推荐用于纯网页封装）

`webApp` 只需 `manifest.json`，由基座托管，无独立可执行文件和子进程。正式安装通过插件管理，开发目录联调属于隔离开发流程。

- `runtime.kind` 设为 `"webApp"`（`runtime.entry` 可省略或留空 `""`；宿主安装器与监督器自动跳过可执行文件校验与子进程拉起）。
- `capabilities` 声明 `["ui.webView"]`（如需同时挂载侧栏/弹层，配置 `slots.popoverCard: true` 和/或 `slots.sidebarPage`）。
- `permissions` **必须**声明 `{"kind": "ui.webView", "reason": "..."}`。
- `webApp` 对象（`PluginWebAppSpec`）：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `url` | `String` | 是 | 默认（简体中文）初始入口地址，**强制 HTTPS**，禁止 `localhost` / 回环 / 私有内网 IP |
| `urlEn` | `String?` | 否 | 可选英文入口，同受公网 HTTPS 和 `allowedOrigins` 校验。英文环境优先使用，缺省回退 `url`。编辑文字不导航。 |
| `textQueryTemplate` | `String?` | 否 | 模板中的 `{{text}}` 只能位于路径、查询或片段。经公网 HTTPS 和允许域校验，系统服务「在 AI Bro 中打开所选文字」仅将 1–4000 个非空白选区字符带入可编辑草稿，过长拒绝且不截断。点「发送」才按 RFC 3986 编码并导航。无后台剪贴板访问。 |
| `examples` | `[{zh,en}]?` | 否 | `manifest.webApp.examples`。本机双语例句，1–12 组，每句为非空单行纯文本、至多 200 个字符且不超过 800 UTF-8 字节。须同时声明中英文查询模板。只在用户主动发起在线查询后向目标语言对应模板导航，旧宿主忽略并使用原网页。 |
| `textQueryTemplateEn` | `String?` | 否 | 可选英文查询模板（`v2.7.2+`，同受校验）；宿主为 `"en"` 时优先使用，缺省回退 `textQueryTemplate` |
| `allowedOrigins` | `[String]` | 是 | 允许在沙箱内直接导航的 HTTPS Origin 白名单（1–16 项，格式 `https://host[:port]`，必须包含 `url` / `urlEn` / `textQueryTemplate*` 的 Origin）；域外链接自动交由系统默认浏览器打开 |
| `popoverWidth` | `Int?` | 否 | 弹层初始宽度，范围 `360...760`（默认 `460`，用户也可拖拽右下角自由调整并按插件持久化） |
| `popoverHeight` | `Int?` | 否 | 弹层初始网页视口高度，范围 `280...820`（默认 `520`） |
| `userAgent` | `String?` | 否 | `"desktop"`（默认，现代桌面响应式布局更适合 macOS 键盘与翻译/对话类工具）或 `"mobile"` |
| `injectCSS` | `String?` | 否 | 可选声明式 CSS 样式裁剪与深度主题融合，上限 `32 KiB`，严禁注入 JS。可直接使用宿主实时注入的全部 19 个 `--aibro-*` 变量（色值：`--aibro-canvas` / `--aibro-surface` / `--aibro-well` / `--aibro-field` / `--aibro-control-hovered` / `--aibro-control-pressed` / `--aibro-border` / `--aibro-separator` / `--aibro-text` / `--aibro-secondary-text` / `--aibro-tertiary-text` / `--aibro-accent` / `--aibro-on-accent`；形态/字体/材质：`--aibro-radius` / `--aibro-control-radius` / `--aibro-border-width` / `--aibro-shadow` / `--aibro-font-family` / `--aibro-material`）与 `<html>` 根节点属性（`data-aibro-theme="light"\|"dark"`、`data-aibro-preset="<theme-id>"`、`data-aibro-surface="popover"\|"sidebar"`、`data-aibro-pinned="true"\|"false"`）；毛玻璃主题（`vibrancyGlass`）下宿主自动关闭不透明背景并向 `--aibro-canvas` / `--aibro-surface` 透传半透明 `rgba(...)`（完整清单见 [theme-spec.md §4](./theme-spec.md#4-向沙箱网页微应用webapp透传的-css-变量与承载属性)） |
| `showsToolbar` | `Bool?` | 否 | 兼容旧网页插件的可选声明，默认 `false`。不赋予读取剪贴板或替用户提交文本的权限。 |
| `allowPin` | `Bool?` | 否 | 是否允许置顶悬浮与拖拽顶栏离轨常显，默认 `true` |
| `resizable` | `Bool?` | 否 | 是否允许用户拖拽弹层右下角自由调大小并按插件记忆尺寸，默认 `true` |
| `darkModeStrategy` | `String?` | 否 | `"native"`（默认：同步 `prefers-color-scheme` 与 `--aibro-*` 变量）或 `"adaptive"`（深色主题下额外对不支持暗黑模式的旧站点应用校准反色兜底） |

**示例：零代码打造「Google 翻译」菜单栏微应用插件（`manifest.json`）**

```json
{
  "schemaVersion": 1,
  "id": "com.example.plugin.google-translate",
  "name": "谷歌翻译",
  "nameEn": "Google Translate",
  "version": "1.1.0",
  "minHostVersion": "2.7.2",
  "summary": "在菜单栏随时划词与互译，支持置顶对照阅读",
  "summaryEn": "Compact Google Translate right in your menu bar with pin-on-top",
  "icon": "character.book.closed",
  "runtime": { "kind": "webApp" },
  "capabilities": ["ui.webView"],
  "slots": {
    "popoverCard": true,
    "sidebarPage": {
      "id": "google-translate",
      "title": "翻译",
      "titleEn": "Translate",
      "systemImage": "character.book.closed",
      "order": 60
    }
  },
  "permissions": [
    { "kind": "ui.webView", "reason": "在隔离沙箱网页中加载 translate.google.com" }
  ],
  "webApp": {
    "url": "https://translate.google.com/?sl=auto&tl=zh-CN",
    "urlEn": "https://translate.google.com/?sl=auto&tl=en",
    "textQueryTemplate": "https://translate.google.com/?sl=auto&tl=zh-CN&text={{text}}",
    "textQueryTemplateEn": "https://translate.google.com/?sl=auto&tl=en&text={{text}}",
    "allowedOrigins": ["https://translate.google.com"],
    "popoverWidth": 480,
    "popoverHeight": 540,
    "userAgent": "desktop",
    "injectCSS": "body { background: var(--aibro-canvas) !important; color: var(--aibro-text) !important; } html[data-aibro-surface=\"popover\"] header, footer { display: none !important; }",
    "showsToolbar": false,
    "allowPin": true,
    "resizable": true
  }
}
```

#### 模式 B：混合声明式块（`type: "webView"`）

有子进程的插件（`executable` / `script`）在声明 `ui.webView` 权限且检测到 `hostCapabilities.contains("ui.webView")` 后，可在 `popover.render` 或 `page.render` 的 `blocks` 中返回（同样支持可选 `textQueryTemplate` 字段）：

```json
{
  "type": "webView",
  "id": "translator-view",
  "url": "https://translate.google.com/?sl=auto&tl=zh-CN",
  "textQueryTemplate": "https://translate.google.com/?sl=auto&tl=zh-CN&text={{text}}",
  "allowedOrigins": ["https://translate.google.com"],
  "preferredWidth": 460,
  "preferredHeight": 520,
  "userAgent": "desktop",
  "injectCSS": "header { display: none !important; }",
  "showsToolbar": false,
  "allowPin": true
}
```

#### 剪贴板、媒体设备与网络容错策略（`v2.7.2` 明确契约）

1. **剪贴板单向写入保障（禁读）**：
   - 在用户显式点击手势（如网页内「复制译文」按钮触发 `navigator.clipboard.writeText()`）或按下 `⌘C` 时，宿主确保标准 Edit 菜单与 HTTPS 上下文可用，允许网页**单向写入剪贴板**；
   - 宿主不向网页开放剪贴板静默读取或 JS 桥接。粘贴和系统服务只改草稿。菜单栏右键、工具栏和快捷键不直接提交选区或剪贴板内容。
2. **麦克风 / 摄像头默认拒绝（最小权限原则）**：
   - 宿主在 `WKUIDelegate` 的 `requestMediaCapturePermissionFor` 回调中对音频（麦克风）与视频（摄像头）统一返回 `.deny`（零弹窗打扰、零系统麦克风 TCC 申请）；
   - 因此，网页微应用（如谷歌翻译）可在 `injectCSS` 中放心隐藏依赖 `getUserMedia` 的语音输入/摄像头入口，避免留出无反馈的死按钮。
3. **网络不可达 / 超时原生兜底页**：
   - 主文档请求默认超时 `15` 秒；发生超时、断网、无法解析域名或 HTTPS 证书校验失败时，宿主自动以匹配当前主题的 **原生错误提示** 替代系统白屏，提供简要诊断原因、`重试 (⌘R)` 主键帽与 `在浏览器打开` 按钮。

#### 强安全边界（内核不可协商）

1. **权限门控**：未在 `manifest.json` 中声明 `"ui.webView"` 权限的插件，其 `type: "webView"` 块会被宿主直接拦截并提示缺少权限，绝不创建 `WKWebView`。
2. **仅 HTTPS + 非内网 + 显式白名单**：禁止 `http:`、`file:`、`javascript:`、`data:`、`about:` 及 `localhost` / `127.0.0.0/8` / `::1` / `10.0.0.0/8` / `172.16.0.0/12` / `192.168.0.0/16` / `169.254.0.0/16` / `.local`；`urlEn` 与 `textQueryTemplate*` 须通过相同校验，且 `{{text}}` 禁止出现在 scheme / host / port 位置。超出 `allowedOrigins` 的链接跳转自动交由 macOS 默认浏览器打开；网站发起的 OAuth 弹窗（`window.open` / `target="_blank"`）会在受管临时登录窗中共享同插件隔离会话，登录完成 `window.close()` 后自动关闭。
3. **独立持久化会话与彻底清理**：每个插件拥有按插件 ID 确定性派生的独立 `WKWebsiteDataStore(forIdentifier:)`，Cookie / LocalStorage 在插件之间严格隔离；卸载并选择清除数据时由宿主一并销毁该数据存储。
4. **纯 CSS 裁剪、零 JS 注入、零宿主桥接**：仅支持受长度限制（≤ 32 KiB）的纯声明式 `injectCSS`；宿主严禁向网页暴露 `host.secrets`、`host.storage`、`host.context` 或注册任何 `WKScriptMessageHandler`。

---

## 4. 插件发版自检清单

- [ ] 无任何硬编码颜色或 Emoji 假图标，原生界面全部使用声明式语义字段与 SF Symbols；若使用网页微应用，仅通过 `manifest.webApp` 或 `type: "webView"` 接入并声明 `ui.webView` 权限与最小 HTTPS `allowedOrigins` 白名单。
- [ ] 已完整响应 `plugin.handshake.locale` 与 `plugin.localeChanged`，`manifest.json` / `registry.json` 含 `nameEn` / `summaryEn` / `titleEn`。
- [ ] 文案已精简：无重复选项含义的副标题、无营销长句、无重复信息徽章。
- [ ] 已逐项核对 [plugin-visual-spec.md](./plugin-visual-spec.md)（主窗及菜单栏视觉规范）：单卡有色语义 ≤ 2 种、每页 `primary` 按钮 ≤ 1 个、纯数值卡自动居中不填伪造进度、`optionsSchema` 遵循零配置优先（≤ 2 项，无刷新秒数或重复默认项）。
- [ ] 零明文凭据落盘，权限描述精准克制，停用/退出可立即退出整个进程组。

## 3.6 三列读数排序

`ui.instrument.month`（3.6.0）支持 `month`。周日开头，每行 7 项，1–6 行，空日期用独立 ID 和空标题占位。`title` 为完整日期，`badge` 是当日数字，`value`、`subtitle` 为主读数和起止，`detail` 为当日辅助读数，`selected` 标记今天，`progress` 仅映射已结算结果。点击或按回车直接调用 `action`，方向键按日或周移动。`summary` 最多 5 个只读标题和数字，`actions` 最多 3 项。`calendar` 带 5 项 `columnTitles` 时为可直接编辑的双行格，标题为各档标尺，保留旧单行格兼容。`readings` 可通过面板动作的 `enabled=false` 暂时禁用操作，插件仍须再次校验。

`ui.form.review`（3.6.0）表单可声明 `reviewTitle`。首次需要确认的动作只在用户提交后由宿主列出当前填写的非敏感值和选中项名称，取消回到原草稿。限 1–6 个普通文本、多行文本或选项字段，不接受敏感字段、自动提交和替代动作。此交互本身不授予系统权限。

`ui.instrument.sortColumns` 仅配合 `ui.instrument.threeColumns`。`rows` 的 `columnTitles` 为三项时，可用 `columnActions` 依次为后两列给出两个标题与列名相同、ID 不同的直接动作。当前降序列的样式为 `primary`，另一列为 `quiet`。没有表单、文件选择或跳窗，不与 `choices` 或面板 `actions` 混用。点击直接指定列，重复点选不反转。宿主依返回文档绘制箭头和读屏选中态。未声明时只发静态表头。四列与旧文档保持原状。

## 3.6 媒体工作区和本机图像处理

`manifest.media` 只用于 `minHostVersion` 至少 3.6.0 的独立、按需原生可执行插件。`media.actions` 声明动作，`tools` 和 `toolbar` 控制原生画布和预览。旧宿主按最低版本拒绝安装，现有插件的服务方法、帧大小与标准输入输出不变。一个最小示例是以下清单片段，仍需提供完整的双语清单、入口与槽位。

```json
{
  "minHostVersion":"3.6.0",
  "runtime":{"kind":"executable","entry":"bin/capture","lifecycle":"on-demand"},
  "capabilities":["ui.page","ui.popover"],
  "permissions":[
    {"kind":"ui.media","reason":"显示当前图片"},
    {"kind":"system.screenCapture","reason":"框选后获取当前选区"},
    {"kind":"clipboard.write","reason":"点击后复制当前图片"}
  ],
  "media":{
    "actions":[{"id":"area","title":"区域截图","titleEn":"Capture area","symbol":"viewfinder"}],
    "tools":["move","mask","crop"],
    "toolbar":["copy","edit","save"]
  }
}
```

| 握手能力 | 清单权限与约束 |
|---|---|
| `host.hotkeys` | `system.hotkeys`，按插件和动作保存用户选定组合。保留键、已占用和新注册失败都保留旧键。关闭、停用、卸载、退出时注销。 |
| `host.screenCapture` | `system.screenCapture`。基座的可见按钮或已绑定热键发起一次选择。窗口、单屏和区域在用户确定后才采集。 |
| `host.screenSequence` | 额外声明 `system.screenSequence`。固定区域由用户手动滚动，帧间隔至少 260 ms，会话最长 120 秒，有可见停止入口。 |
| `host.screenRecording` | 额外声明 `system.screenRecording`。只有声明 `system.audio` 才可在本次录制时选择系统声音，默认关闭。单次会话最长一小时，暂停时停止采集。 |
| `host.assets.v1` | `media.process`。基座持有图像，只有本次选定的处理器收到本次操作所需的像素。录屏视频不传给插件。 |
| `host.clipboard` | `clipboard.read` 和 `clipboard.write` 分开。只在用户明确导入时读取。复制图片写入 PNG，满足预算时同时提供 TIFF。复制文件或绝对路径才建立私有临时文件。插件休眠仍可使用，停用、卸载和退出后回收。用户另存的文件不属于临时文件。 |
| `host.content.open` | `content.share`。接收端在清单顶层声明 `acceptsContent`。`text` 要求可编辑查询草稿，`image` 要求宿主管理的媒体视图。目标由用户选择，交接前复查启用状态，接收端获得副本，不能按来源路径回读。|

`host.permissions.status` 分开报告清单内的系统授权状态和用户复用许可。首次捕获前不探测屏幕，状态为 `notDetermined`。实际采集仍需本次操作和实时系统许可。普通 `host.permissions.request` 不能请求捕获，即使来自通用 `page.action` 也返回 -32004。旧权限名 `system.microphone` 只保留为协议 v1 的历史标识。宿主不查询、不授权、不提供录音，状态列表不含该项，直接请求按无效参数返回 -32602。未声明权限按 -32003 拒绝，已关闭复用按 -32006 拒绝。系统拒绝只影响该动作。取消、忙碌、过期、来源丢失在原生交互内结束，绝不转为其他捕获方式。未提供任意后台调用的捕获、热键注入、键盘监听、剪贴板读写或跨插件 RPC。

### 二进制帧

`plugin.handshake` 和 `page.render` / `popover.render` 仍走原协议。声明处理器的插件另获一个由宿主继承给该子进程的匿名双向描述符 `AIBRO_ASSET_FD`。无监听端口或共享目录。禁止继承给后代。宿主发起，每次只允许一帧在途，双方使用两个大端 UInt32（元数据字节、图像字节），接 UTF-8 JSON 和可选 PNG。元数据最多 1 MiB，图像最多 96 MiB。控制面 JSON-RPC 单帧上限仍是 4 MiB。不得把图片、识别文字、剪贴板内容写入普通日志或自动发送。

- 请求含 `id` 和 `session` 两个 UUID、`operation`、`source`、`scale` 和 Unix 秒 `capturedAt`。`read` 只处理一图。`begin` / `append` 处理固定区域首帧和后续帧。`finish` 取扁平长图，`cancel` 回收。无逐帧 JSON-RPC 消息。
- 回复需原样返回两个标识。`status` 取 `ok / same / gap / limit / empty / failed / expired`，可附 `width / height / frames`、`text / table / formula / codes` 和最多 512 个以左上角为原点的归一化 `sensitive` 矩形（x、y、width、height）。只有 `finish` 可附二进制结果。畸形帧、超时、请求错配和中断关闭通道。迟到结果不得覆盖当前图或剪贴板。
- 点击或热键是一次性的用户意图，不能被安装、后台刷新、插件回调、失败重试或普通 payload 伪造。识字、编辑、另存为、送到其他插件各自核对对象。停止捕获和取消录制不依赖插件响应。



### 从弹层打开主窗（3.6）

宿主广告 `ui.page.fromPopover` 时，`popover.render` 可返回 `alignPageOnOpen: true`。仅在用户从该弹层显式打开同一插件且通过导航检查后，宿主发一次 `page.render` 并带 `params.fromPopover: true`。插件据此取弹层对应的只读范围，如全部任务或正在查看的用量时段。此标志不代表刷新数据、提交表单、授权、运行操作或访问剪贴板。旧宿主、普通导航、被动预热、定时刷新均可缺省。显式打开优先于较早的读写结果，用户随后做的新选择继续优先。

宿主声明 `ui.popover.temporaryScope` 时，插件可在展示非默认范围的 `popover.render` 结果中标记 `temporaryScope: true`。本次查看期间的刷新保留选择。离开该通道或关闭弹层后，宿主丢弃临时文档，再次进入时用 `params.resetScope: true` 读取默认范围。该参数仅恢复只读视图，不执行 `page.action`，不写入主窗偏好。未成功取得默认文档时可重复请求。缺省和旧宿主沿用原行为。

### 临时页面

当基座声明 `ui.page.transient`，主窗的 `PluginPageDocument.transientSession` 可带 32 个十六进制字符的随机标识，只关联本次页面，不放地址、路径、凭据或用户标识。用户切换侧栏或关闭主窗时立即丢弃文档，基座仅给仍在运行的同一插件发无 id 的 `page.dismiss` 通知，参数 `{"session":"…"}`。即使该插件的菜单栏仍在展示也要清理，异步返回的已离页文档不能复活候选。插件只释放匹配的一轮，仍须实现主动返回、到期与退出回收。没有临时标识的常驻页面不产生新事件。

带 `ui.page.transient` 的宿主还支持由弹层 `openInWindow: true` 配合普通 `form` 打开同一插件的主窗表单。只在用户明确点击、同一运行版本和主窗能接纳编辑时执行。原按钮不提交，保存才走主窗 `page.action`，不允许混用文件选择或破坏性按钮。`ui.metric.periodDetails` 的可用字段和约束见视觉规范。

`ui.form.fileNotice`（3.6.0）允许表单字段附加 `fileNotices`，按前方唯一且常显的 `file` 字段的最后一个扩展名更新说明。只读文件名，不访问文件。最多 24 个小写字母数字后缀，每个 1–16 字符，文案 1–160 字符。未选择、无匹配和旧宿主使用必填的 `notice`。无输入的确认框默认聚焦取消，回车不会提交。
