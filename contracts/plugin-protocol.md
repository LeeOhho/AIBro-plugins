# AI Bro 插件协议与基座 UI 遵循规范（v1）

本规范定义 AI Bro 宿主基座与独立插件之间的通信协议（JSON-RPC 2.0 over stdio），以及**基座对所有插件开发的强制性 UI 设计语言、双语、文案与安全要求**。插件必须同时严格遵守同步至本目录的 [AI Bro 插件统一视觉规范（Direction A · 精密工业仪器）](./plugin-visual-spec.md)；完整基座视觉令牌与排版规则见 [AI Bro 基座统一 UI 设计语言](../design/DESIGN.md)。

---

## 1. 基座对所有插件的强制要求

所有官方与第三方插件在接入 AI Bro 基座时，必须遵循以下 5 条原则：

1. **以基座 Direction A（精密工业仪器）视觉规范为唯一权威（Host-First Design Language）**
   - 插件只输出结构化声明式 JSON（`PluginPageDocument`、`PluginPopoverDocument`、`PluginMenuBarPayload`），所有视觉渲染完全交给基座 `AIBroDesignSystem`（实体哑光阳极表面、`4/5/6pt` 机加工倒角、国际信号橙单主色、12 刻度表盘与 16 格 LED 电平条；零毛玻璃、零圆体字、零紫蓝渐变）。详尽组件映射、布局模板与验收清单见 [plugin-visual-spec.md](./plugin-visual-spec.md)。
   - 优先使用独立 Bento 模组卡（`metrics style="bento"`）、内联多核 VU 微柱图（`miniBars`）/ 示波趋势线（`sparkline`）与单行紧凑列表（`list layout="compact"`），确保菜单栏 `380pt` 弹层一屏直读、主页面层次清晰。
   - 严禁硬编码颜色、严禁在文案中塞入 Emoji 充当图标（统一使用 SF Symbols `symbol`）、严禁自建 WebView 或假定浅/深色背景。
2. **中英文双语实时跟随（默认简体中文）**
   - 启动时读取 `plugin.handshake` 参数中的 `locale`（`"zh-Hans"` 或 `"en"`），并在收到宿主通知 `plugin.localeChanged`（`{"locale": "zh-Hans" | "en"}`）时立即切换内存语言态并刷新菜单栏、弹层与主页面内容。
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
  "hostVersion": "1.3.6",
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
    "host.secrets",
    "host.storage",
    "host.legacyProviders",
    "host.wifi",
    "host.locale",
    "manifest.replaces"
  ]
}
```

### 2.2 宿主 → 插件方法与通知

| 方法 | 类型 | 说明 |
|---|---|---|
| `plugin.handshake` | Request | 初始化握手，传入 `locale`、`options` 与 `hostCapabilities` |
| `plugin.localeChanged` | Notification | 用户切换中英文时实时广播 `{"locale": "zh-Hans" \| "en"}` |
| `plugin.optionsChanged` | Notification | 插件配置更新通知 |
| `page.render` | Request | 返回主页面 `PluginPageDocument`；可选参数 `{"forceRefresh": true}`（用户点击宿主顶栏刷新键时传入，插件应绕过缓存执行实时采集/刷新） |
| `popover.render` | Request | 返回菜单栏弹层 `PluginPopoverDocument` |
| `page.action` | Request | 响应按钮点击或表单提交（`PluginUIAction.form`） |
| `menubar.render` | Request | 返回顶部状态栏 `PluginMenuBarPayload` |
| `plugin.scheduleFired` | Notification | 宿主定时原语到点推送 `{"id", "scheduledFor", "lateBySeconds"}`（需宿主广播 `host.schedule`） |

> **时间槽语义（`host.schedule`）**：宿主拥有时钟与幂等簿记，插件只声明「什么时候想被叫醒」。每个时间槽最多触发一次；休眠唤醒或宿主重启后错过的多个槽**合并为一次** `plugin.scheduleFired`，并通过 `lateBySeconds` 告知迟了多久，插件自行决定补做还是跳过（例如定时断网可设宽限、行情轮询可直接跳过）。宿主不会积压补发，也不会在插件未运行时排队。

### 2.3 插件 → 宿主原语

- `host.menubar.push` / `host.ui.invalidate` / `host.badge` / `host.notify` / `host.log`
- `host.secrets.get` / `set` / `delete` / `list`（受 `secrets.pluginVault` 权限门控）
- `host.storage.get` / `set` / `delete` / `list`（隔离键值存储）
- `host.legacyProviders.export`（空参数 `{}`；双门控只读一次性继承旧版 `aibro.sqlite3` + `credentials.v1.aibro` API 服务与加密 Key，仅当已启用插件同时声明权限 `"migration.legacyApiProviders"` 且 `replaces` 包含 `"com.aibro.plugin.api-quota"` 时放行，绝不删除宿主旧库数据）
- `host.wifi.status` / `host.wifi.requestAuthorization`（受 `system.wifiSSID` 权限门控；由宿主签名 `.app` 包按需通过 CoreLocation + CoreWLAN 只读返回当前 Wi-Fi 名称 `ssid`、定位授权态 `authorizationStatus` 与本机已保存 Wi-Fi 列表 `savedSSIDs`；冷启动绝不主动申请定位权限，仅在用户显式点击触发 `requestAuthorization` 时弹出系统授权或跳转定位设置）
- `host.context.read`（只读共享无密钥摘要，需声明 `contextReads`）
- `host.schedule.set` / `host.schedule.cancel` / `host.schedule.list`（宿主定时原语，需宿主广播 `host.schedule`）：
  - `set` 参数 `{"id": "...", "kind": "interval" | "daily" | "once", ...}`；`interval` 需 `everySeconds`（`60…604800`），`daily` 需 `hour`（`0…23`）与 `minute`（`0…59`）及可选 `weekdays`（ISO `1`=周一…`7`=周日，缺省每天），`once` 需将来的 `at`（ISO8601）。返回 `{"id", "nextFireAt"}`。
  - `cancel` 参数 `{"id"}`；`list` 返回 `{"items": [{"id", "kind", "nextFireAt"}]}`。
  - 每个插件最多 `16` 个定时，落盘于 `plugins/data/<id>/schedules.json`（`0600`）。同一 `id` 再次 `set` 会重置该定时（含已触发簿记）。
  - 到点由宿主推送 `plugin.scheduleFired`；插件未运行、已停用或熔断时不触发也不排队。

### 2.4 网络边界（插件自理，无宿主 HTTP 原语）

基座**不提供** `host.http.*` 类代理原语；网络请求由插件进程在自己的沙箱内自行发出，宿主不介入路由、不缓存、不转发任何请求内容。

- **仅允许 HTTPS**：插件对外通信必须使用 TLS；不得在未加密信道上传输任何用户数据或凭据片段。
- **凭据不出插件边界**：API Key 与密钥只通过 `host.secrets.*` 存取，严禁出现在请求 URL、HTTP Header 明文日志或传递给宿主的任何字段中。
- **不代理宿主内部接口**：插件不得将请求目标指向 `localhost`、`127.0.0.1`、`::1` 或宿主进程监听的任何地址；宿主不创建对外 TCP/HTTP listener，也不提供内网代理出口。
- 未来如有多个插件提出相同跨域网络需求，可在新协议版本中引入受限的匿名公网抓取原语（白名单域名 + 无凭据 + 限速）；在此之前，插件自行管理网络出口。

---

## 3. 声明式 UI Block 契约（向后兼容，逐块容错解码）

`PluginPageDocument.blocks` 与 `PluginPopoverDocument.blocks` 均采用逐元素容错解码（未知 `type` 自动跳过，不影响同页其他合法块）。

### 3.1 `type: "metrics"`（支持独立 Bento 小卡片网格）

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `id` | `String` | 是 | 块唯一 ID |
| `title` | `String?` | 否 | 可选区段标题（弹层紧凑标题 / 主页面 `AIBroSectionHeader`） |
| `style` | `String?` | 否 | `"grouped"`（默认，单面板分割）或 `"bento"`（独立 `6pt` 机加工倒角模组卡 `LazyVGrid`，弹层 2 列 / 主页面 3 列，间距 8pt，等高对齐；纯数值卡自动水平+垂直双居中） |
| `items` | `[PluginUIMetricItem]` | 是 | 最多 8 项 |

**`PluginUIMetricItem` 字段**：

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `id` / `label` / `value` | `String` | 是 | 标识、简短标签、主数值 |
| `symbol` | `String?` | 否 | SF Symbol 头部图标（显示在 `label` 左侧） |
| `badge` / `badgeTone` | `String?` / `PluginUITone?` | 否 | 卡片首行右上角 `3.5pt` 倒角丝印 LED 徽章（默认 `neutral` 哑光灰） |
| `rings` | `[PluginUIRingItem]?` | 否 | 卡片内 1–4 个横向并排 12 刻度精密环形表盘（适配 `5H`/`日`/`周`/`月` 多周期额度；单项 `{ id, label, value, fraction, tone, detail? }`，悬浮显示 `detail`；未声明 `visual.form` 时以 `rings` 优先、不渲染 `progress`，且当 `item.value` 为纯百分比时不重复打印顶部大字百分比，仅含金额/积分余额时保留上方余额） |
| `miniBars` | `[Double]?` | 否 | 内置多核 `1.5pt` 切削矩形 VU 微柱图（每项 clamp 至 `0...1`，最多前 24 项，高负载自动切换 warning/critical 色） |
| `sparkline` / `sparklineSecondary` | `[Double]?` | 否 | 单/双示波趋势曲线（clamp 至 `0...1`，最多最近 60 点） |
| `progress` | `Double?` | 否 | 单标量比例（clamp 至 `0...1`）。**只表达「按比例展示」，不隐含造型**：形态由 `visual.form` 决定，未声明时渲染为连续比例细轨 |
| `visual` | `PluginUIVisual?` | 否 | 单标量测度的形态选择与边界参数（见 3.1.1），需宿主广播 `ui.visual` |
| `unit` | `String?` | 否 | 显式单位（≤12 字符）。命中 `value` 后缀时按光学值/单位基线拆分；未声明或未命中时沿用宿主内置单位词表 |
| `detail` | `String?` | 否 | 底部单行简短元信息 |
| `tone` | `PluginUITone` | 否 | 语义色：`neutral` / `accent` / `success` / `warning` / `critical` |

> 中间可视化区先看 `visual.form`：显式声明时按声明渲染，并压过 `rings` / `miniBars` / `sparkline`。未声明 `visual` 时沿用缺省顺序 **`rings`（1–4 项） > `miniBars`（≥2 项） > `sparkline`（≥2 项） > `progress`（连续细轨）**。形态由插件选择，宿主不再为某个字段指定唯一造型，也不会静默丢弃插件显式给出的可视化。

#### 3.1.1 `visual`：单标量测度形态词汇表（`ui.visual`）

`progress` 只表达比例，不表达造型。插件用 `visual` 在宿主提供的形态中选择，宿主仍拥有全部像素与语义色：

| `visual.form` | 宿主渲染 | 适用 |
|---|---|---|
| 缺省 / 未知值 | **连续比例细轨**（凹槽底轨 + 单色填充，`3–5pt`） | 连续量：CPU / 内存 / 磁盘 / 缓存命中率 |
| `"segments"` | 分段 LED 电平条，段数由 `visual.segments` 决定 | 有「格」含义的额度与配额 |
| `"ring"` | 单值 12 刻度精密环形表盘 | 单周期额度、单值达成率 |
| `"readout"` | 不画图形，仅保留读数 | 只需数值即可判断的指标 |

- `segments`：整数，解码自动 clamp 至 `4...24`，缺省 `16`。
- `showsValue`：`Bool?`。覆盖宿主「有 `rings` 且值为纯百分比时隐藏顶部大字」的缺省判断；未声明时维持缺省行为。
- **兜底**：未知 `form`、错误 JSON 类型一律降级为「未声明」，**不会**导致该块解码失败；`visual` 与 `unit` 均为可选，缺省组合的渲染结果与历史版本一致，旧宿主会忽略这些未知键。
- **行与 hero**：`list` 行只有 `track` / `readout` 两种有效形态，其余取值按细轨降级（行高不足，分段与环形不可读）；`hero` 额外支持 `visual` / `unit` 两个可选键，`progress` 缺省渲染为细轨。

### 3.2 `type: "list"`（支持单行紧凑列表）

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `id` | `String` | 是 | 块唯一 ID |
| `title` | `String?` | 否 | 可选区段标题 |
| `layout` | `String?` | 否 | `"standard"`（默认）或 `"compact"`（单行紧凑行高约 28–32pt） |
| `rows` | `[PluginUIRowItem]` | 是 | 最多 100 项 |

**`PluginUIRowItem` 字段**：`id`、`title`、可选 `symbol`（16pt 固定宽度左对齐 SF Symbol）、`subtitle`、`secondaryValue`（右对齐等宽次级数值列，排在 `value` 左侧）、`value`、`badge`、`badgeTone`、`progress`、`visual`（可选，仅 `track` / `readout` 有效）、`action`、`indentLevel`（可选整数 `0...2`，解码自动 clamp；`nil` 或 `0` 为普通行/父分组行，`>= 1` 为缩进子行，向后兼容不升 `protocolVersion`）。
> 兼容性去重与树形层级：`layout == "compact"` 且 `secondaryValue != nil` 时，若 `badge == secondaryValue` 宿主自动跳过重复胶囊，仅保留差异状态胶囊（如 `"持续高载"`）。当同一 `list` 中存在 `indentLevel > 0` 的行时，宿主自动切换为树形分组渲染：仅在 `indentLevel == 0` 的行上方绘制跨组分割线，子行按 `level * 24pt` 物理左缩进并附 `6pt` 前导圆点（显式 `symbol` 优先），副标题与 `2pt` 进度细轨与子行标题左对齐。

### 3.3 其他内置声明式块

- `type: "hero"`：核心摘要大卡片，支持可选 `sparkline` / `sparklineSecondary` / `progress` / `visual` / `unit` 与头部 `actions`；`progress` 缺省渲染为连续细轨，`visual.form` 可取 `track` / `segments` / `ring` / `readout`。
- `type: "bars"`：独立多核心竖向 `1.5pt` 切削矩形 VU 柱阵（最多 32 项，带底部等宽核心标签与悬浮读数）。
- `type: "callout"` / `"actions"` / `"empty"`：语义提醒条、操作按钮栏与标准空态。
- `PluginUIAction.form`：原生弹窗表单（支持 `text` / `secret`（原生 `SecureField`）/ `multiline` / `toggle` / `choice` / `file`（含原生 `NSOpenPanel` 文件浏览按钮，需宿主广播 `ui.filePicker`），最多 12 字段）。
- `PluginUIAction.filePicker`：用户显式点击按钮时由宿主直接调起原生 `NSOpenPanel`（`{ title, prompt?, allowsMultipleSelection?, canChooseDirectories?, allowedExtensions? }`，需宿主广播 `ui.filePicker`），零 RPC 超时风险；用户选定后宿主将 `payload.paths: [String]` 透传至 `page.action`（取消则不发送）。
- `PluginPageDocument.headerActions`：顶栏操作按钮固定单行不折行（`.lineLimit(1)` + `.fixedSize(horizontal: true, vertical: false)`），适配窄窗口多按钮对齐。

### 3.4 `manifest.optionsSchema` 极简配置与宿主渐进呈现规范

- **零配置优先（建议 0 项，硬上限 ≤ 2 项）**：当 `optionsSchema` 为空时，宿主在插件主页面顶栏与插件中心卡片菜单中**自动隐藏设置入口**；仅当 `optionsSchema` 非空时，宿主在主页面顶栏展示 1 枚直达偏好图标按钮，并在插件卡片 `⋯` 菜单中保留「偏好设置…」。
- **禁止项**：严禁在 `optionsSchema` 暴露轮询/采样秒数（由插件内部自适应节流）、与页面实时切换重复的默认项（如默认周期/默认排序，应直接通过 `host.storage` 持久化上次选择），或超过 1 个的同类碎片提醒/探测开关（详见 [plugin-visual-spec.md](./plugin-visual-spec.md) 第 4.1 节）。
- **运维入口由宿主托管**：日志查看、进程重启、权限与 SHA-256 校验、本地目录热重载均由宿主默认收敛至 `⌥ Option` 渐进层或故障横幅就地恢复，插件不得在声明式页面中重复自建。

---

## 4. 插件发版自检清单

- [ ] 无任何硬编码颜色、自建 WebView 或 Emoji 假图标，全部使用声明式语义字段与 SF Symbols。
- [ ] 已完整响应 `plugin.handshake.locale` 与 `plugin.localeChanged`，`manifest.json` / `registry.json` 含 `nameEn` / `summaryEn` / `titleEn`。
- [ ] 文案已精简：无重复选项含义的副标题、无营销长句、无重复信息徽章。
- [ ] 已逐项核对 [plugin-visual-spec.md](./plugin-visual-spec.md)（Direction A 精密工业仪器视觉规范）：单卡有色语义 ≤ 2 种、每页 `primary` 按钮 ≤ 1 个、纯数值卡自动居中不填伪造进度、`optionsSchema` 遵循零配置优先（≤ 2 项，无刷新秒数或重复默认项）。
- [ ] 零明文凭据落盘，权限描述精准克制，停用/退出可立即退出整个进程组。
