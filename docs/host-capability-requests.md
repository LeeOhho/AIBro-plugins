# 历史能力请求（2026-12-09）

下文冻结在基座 2.0.0 的合同基线上，记录当时的缺口。当前能力以[合同快照](../contracts/host-contract.json)与[基座变更日志](../contracts/host-changelog.md)为准。A1 所需的 `host.schedule.list` 字段 `lastFiredAt` 和 `missedSlots` 已在基座 2.7.1 提供。按握手能力及字段存在性降级，勿将历史请求当作当前待办。

## 原始提案

> 记录人：插件仓库侧。时间：2026-12-09。
> 来源：本轮 8 个官方插件的 P0 修复、合规审计与 UI 改版中，**无法在插件侧解决、需要基座（AIBro）决策或补全**的问题。
> 约束：插件仓库不改基座，所有条目只提需求，不含基座实现。
> 合同基线：`contracts/host-contract.json` = host 2.0.0 / plugin protocol v1（17 项能力、27 个方法、3 个权限）。

---

## A. 阻塞性（不解决就只能继续手工绕）

### A1. `host.schedule` 缺少"错过槽位"的可判定信息

- **现状**：`plugin-protocol.md` §2.3 明确"插件未运行、已停用或熔断时不触发也不排队"，`plugin.scheduleFired` 只在运行中推送并带 `lateBySeconds`。
- **影响**：定时断网、考勤补齐、静默更新检查这类**必须补做**的语义无法实现。插件启动后无法知道自己错过了什么，只能退化成"启动时无条件补判一次"，既可能重复执行也可能漏判。
- **需求**：以下任选其一
  1. `host.schedule.list` 的返回项增加 `lastFiredAt` 与 `missedSlots`；
  2. 插件启动握手后，宿主对每个已登记定时补发一次 `plugin.scheduleFired`，参数带 `missedSlots: Int` 与 `coalesced: Bool`；
  3. 合同明文规定"补做由插件自行以宿主启动时间 + 自身 lastRun 推断"，并给出推荐算法（至少要能区分"宿主重启"与"插件重启"）。

### A2. `PluginMenuBarPayload` 在合同里没有字段表

- **现状**：`plugin-protocol.md` 只定义了 UI 块的 `PluginUITone`（`neutral/accent/success/warning/critical`），菜单栏载荷的 `tone` 取值没有任何权威说明。`mac-monitor` 用了 `healthy`，其自身测试把 `["neutral","healthy","warning","critical"]` 钉为合法值，但插件仓库无从验证。
- **影响**：无法判定一个菜单栏载荷是否合法；新插件只能靠猜或抄旧插件。
- **需求**：在 `plugin-protocol.md` 补 `PluginMenuBarPayload` 完整字段表，明确 `tone` 枚举（若与 `PluginUITone` 不同，请列出差异与语义）。

### A3. 握手示例与真实能力集不一致

- **现状**：`plugin-protocol.md` §2.1 的握手示例列 15 项能力，缺 `ui.visual` 与 `host.schedule`；`host-contract.json` 与 `host-changelog.md` 均为 17 项。
- **影响**：按示例写 `hostCapabilities.contains(...)` 的新插件会漏掉这两个能力。
- **需求**：示例改为从 `host-contract.json` 生成，或手工补全并加一致性校验。

---

## B. 表达力缺口（能实现，但要靠约定俗成）

### B1. `hero` 对 `visual` / `unit` 的支持未进合同

- **现状**：§3.3 只写"hero 额外支持 `visual` / `unit` 两个可选键"这一句出现在 `ui.visual` 小节，没有字段表；`PluginUIVisual` 在 hero 上的可用 `form` 集合未列。
- **需求**：明确 hero 支持的 `visual.form` 白名单，以及 `ring` 在 380pt 弹层的尺寸边界（当前插件只能目测）。

### B2. 弹层"一屏直读"缺定量预算

- **现状**：v1.3.8 建议"首屏核心读数控制在 `272pt` 内"，但没有说明该预算如何计算（是否含 hero？是否含 title bar？多少个 28–32pt 列表行算一屏？）。
- **影响**：`mac-monitor` 想在弹层加一个 hero 时，无法判断会不会超出预算，最后只能放弃 hero、把三态动效压进一张 2×2 卡片里。这是设计上的实质妥协。
- **需求**：给出可计算的规则（例如"title + N 个块 ≤ X pt，其中 hero=88pt、bento 两行=152pt、紧凑行=30pt"），并说明超出后宿主是滚动还是截断。

### B3. 缺少"进行中 / 完成"这个横切状态的声明式表达

- **现状**：清理、更新、下载这类"有生命周期"的动作，插件只能手工改写同一个 block 的 `value` / `badge` / `tone` 来模拟三态。
- **影响**：每个插件各写一套，动画一致性与无障碍播报都不统一。
- **需求**：建议新增可选的横切字段，例如 `state: "idle" | "running" | "done"`（块级），由宿主统一编排：扫描/进度、完成锁定、`Reduce Motion` 降级、VoiceOver 播报。

### B4. `progress` 与 `visual` 并存时的 badge 去重规则未定义

- **现状**：合同禁止"把相同百分比塞进 `badge` 重复展示"，但没有说明当 `progress` + `visual.form = segments` 时，再给一个带百分比的 `badge` 算不算重复。
- **需求**：明确去重规则（或由宿主在渲染层自动抑制重复百分比）。

---

## C. 可靠性契约（关系到数据安全）

### C1. `host.storage.get` 失败与"键不存在"的区分

- **现状**：`host.storage.get` 返回 `exists + value`，读失败以 error 形式返回，但合同没有规定插件在**首次加载失败**时的正确行为。
- **影响**：`ai-subscriptions` 本轮修掉的 P0 正是这个——一次读超时后内存停留在默认空状态，下一次自动写入就把用户的服务商列表覆盖成空，钥匙串里的 Key 全部变孤儿。
- **需求**：在 `plugin-protocol.md` §3.4（或新增小节）写明：**首次读取成功前禁止写入**；并建议宿主侧对同名 key 的首次写入做"必须存在过读取"的校验（或在读失败时拒绝后续写入同一 key，直到读取成功）。

### C2. 权限被拒时缺可判定的错误码

- **现状**：`host.wifi.requestAuthorization`、`ui.filePicker`、`host.notify` 等在用户拒绝或能力缺失时的返回形态，合同未统一。
- **影响**：插件只能靠 `nil` / 空结果猜，无法给出精准降级提示（例如"定位授权被拒，限定 Wi-Fi 名单暂不生效"）。
- **需求**：为每个受门控的 RPC 定义明确的错误码或状态字段（`denied` / `unavailable` / `unsupported`），列入合同。

### C3. 插件自带数据目录的持久化边界

- **现状**：握手下发 `dataDirectory`，插件普遍直接写 JSON/ SQLite；同时又有 `host.storage.*`。两者关系与保留策略（宿主清理、卸载时是否删除、迁移时是否保留）未写明。
- **影响**：本轮 `attendance` / `wifi-schedule` / `market-trends` 因为"只写 dataDirectory、从不调 host.storage"而撤掉了 `storage.pluginKV` 权限声明——权限面板与实际行为不符，根源是契约没界定。
- **需求**：明确两者的分工（敏感/非敏感、是否跨重装保留），以及 `storage.pluginKV` 是否真的门控任何东西（当前 `host-contract.json` 的 `permissions` 映射里没有它）。

---

## D. 工具与门禁（能让所有插件少犯错）

### D1. 基座侧提供声明式文档校验器

- **现状**：插件仓库自己实现了 `scripts/lib/contract_tool.py`，只能校 3 件事（快照哈希、`minHostVersion`、`protocolVersion` 字面量）。
- **本轮实证**：`optionsSchema` 超 2 项且含被禁的 `refreshIntervalSeconds`、`minHostVersion` 低于所用 UI 能力引入版本、非法 `badgeTone` 这类问题，原样绿灯通过发布门禁（共 3 处，已人工修掉）。
- **需求**：基座发布一个校验 CLI（或 JSON Schema），覆盖：`optionsSchema` 数量与键名黑名单、能力→`minHostVersion` 下限表、`tone`/`badgeTone`/`visual.form`/`unit` 取值域、单文档 `primary` ≤ 1 与 `hero` ≤ 1、块/动作 id 稳定性提示。插件仓库与基座 CI 都能跑同一份。

### D2. `host-changelog.md` 文档缺陷

- 速查表末行（`host.schedule` 那一行）串列：降级说明列里混进了下一行的 `插件完全自治，无破坏性协议变更（v1 兼容）`。
- 建议为 changelog 增加 markdown 表格结构校验，避免同类问题。

---

## E. 优先级建议

| 优先级 | 条目 | 理由 |
|---|---|---|
| P0 | A1、C1 | 直接决定"定时任务能否补判"与"配置会不会被覆盖"，本轮已有一个真实事故面（ai-subscriptions） |
| P1 | A2、A3、B2、D1 | 合同自洽与门禁，成本低、收益覆盖所有插件 |
| P2 | B1、B3、B4、C2 | 表达力与一致性，影响观感与降级体验 |
| P3 | C3、D2 | 文档与语义澄清 |

---

## F. 附：本轮插件侧已自行解决的（不需要基座）

- 出站请求时复查 scheme（远程强制 HTTPS、仅 loopback 允许明文）与重定向拒 TLS 降级 —— `ai-subscriptions`。
- 未签名应用替换必须满足"已校验校验和或通过 Gatekeeper" —— `mac-monitor`。
- 配置损坏先做 byte-exact 备份再重置 —— `custom-triggers`。
- 采样间隔 > 15s 重置基线，避免睡眠唤醒后算出假速率 —— `mac-monitor`。
- 页面周期选择写入自有 `preferences.v1.json` 并在握手后恢复（替代被禁止的 `defaultWindow` 选项）—— `local-usage`。
