# AI Bro 插件统一视觉规范（Direction A · 精密工业仪器）

> **基座唯一视觉权威**：所有官方与第三方插件在接入 AI Bro 基座（`v1.2.7+`）时，必须严格遵循本规范。本文件由宿主基座拥有（`Contracts/plugin-visual-spec.md`），经 `scripts/workspace.sh contracts sync` 同步至插件仓库 `Plugins/contracts/plugin-visual-spec.md` 并受 `host-contract.json` SHA-256 锁定。

---

## 1. 视觉美学锚点（绝对红线）

AI Bro 基座采用 **Braun / Dieter Rams / Leica / Teenage Engineering Field 精密工业仪器** 美学（Direction A），彻底摒弃 macOS 原生毛玻璃（Liquid Glass）、模糊半透明、圆体字与紫蓝 AI 渐变：

| 维度 | 基座渲染规范 | 插件约束 |
|---|---|---|
| **材质与表面** | 浅色暖白阳极铝（`#ECEAE3` 画布 / `#F6F4EE` 模组卡）；深色暖炭阳极石（`#161614` 画布 / `#1E1E1B` 模组卡）；实体哑光 + `1pt` 实体轮廓边 + `0.5pt` 顶部机加工倒角高光 | **禁止**假设透明/毛玻璃背景；**禁止**自绘背景色或内联 WebView；**禁止**要求基座展示装饰阴影 |
| **几何倒角** | `4pt` 控件键帽 / `5pt` 行项 / `6pt` Bento 模组卡 / `8pt` 面板容器 / `1.5pt` 图表切削矩形 | 所有区块由声明式 JSON 驱动，不得依赖大圆角或圆形胶囊排版 |
| **字体体系** | 几何无衬线体 + 强制等宽数字（`.monospacedDigit()`）；丝印标签微字距；零圆体字（禁用 `.rounded`） | 主数值精炼、带明确单位，保证等宽数字垂直对齐 |
| **色彩纪律** | **国际信号橙**（浅 `#D24514` / 深 `#FF6B35`）仅作唯一主操作/选中/遥测高亮色；**瑞士仪器绿**（健康）/ **仪表琥珀**（预警）/ **氧化警示红**（告急）；零紫蓝霓虹 | 只能声明 5 个语义 `tone`，**禁止**输出任何 RGB/Hex/色板猜测；**单张卡片至多使用 2 种有色语义**（黑/白/灰不计） |

---

## 2. 声明式字段 → 硬件仪表渲染映射

插件通过 JSON-RPC 2.0 输出 `PluginPageDocument`、`PluginPopoverDocument` 与 `PluginMenuBarPayload`，基座 `AIBroDesignSystem` 将每个声明式字段渲染为统一物理仪器部件：

| 声明式结构 / 字段 | 基座渲染形态 | 使用规则 |
|---|---|---|
| `metrics` (`style: "bento"`) | `6pt` 机加工倒角独立模组卡网格（主窗口 3 列 / `380pt` 弹层 2 列，等高对齐） | **所有插件首屏核心读数首选**。纯读数卡（无圆环/图表/进度条）由基座自动**水平+垂直双居中**并以光学放大字号展示；带可视化卡主内容区垂直居中 |
| `item.rings` (1–4 项) | **12 刻度精密环形表盘**（平头切角 `.butt` + 放射状刻度槽） | 用于 `5H` / `日` / `周` / `月` 等多周期剩余额度。当 `item.value` 为纯百分比时，基座自动隐藏顶部重复大字仅留表盘；当含余额/积分（如 `$42.50`）时，主值居于表盘上方 |
| `item.progress` (`0...1`) | **16 格分段 LED 电平条**（`1.25pt` 切削矩形槽） | 用于单维度百分比或额度条，严禁再把相同百分比塞进 `badge` 重复展示 |
| `item.miniBars` (2–24 项) | **`1.5pt` 切削矩形内联 VU 电平柱** | 用于多核负载、多节点并发等微柱阵，高负载自动映射琥珀/信号橙 |
| `type: "bars"` (≤32 项) | 独立多核心竖向 VU 电平柱阵 + 底部等宽丝印标签 | 仅用于需要明确标注每个核心/通道标签的硬件或节点矩阵 |
| `item.sparkline` / `sparklineSecondary` | 精密示波折线（实线主轨 + 虚线次轨，最多 60 点） | 用于实时速率、吞吐或延迟趋势 |
| `item.badge` + `badgeTone` | **`3.5pt` 倒角丝印 LED 徽章**（圆点灯 + 紧凑状态词） | 保持 2–5 字（如 `正常` / `盯盘` / `48°C` / `压力偏高`）；无异常时优先用 `neutral` 灰度，切勿整排铺满彩色 |
| `list` (`layout: "compact"`) | `28–32pt` 紧凑仪器数据行（左侧 16pt 单色 SF Symbol + 右对齐等宽 `secondaryValue` / `value`） | 明细、外设、服务项、进程列表首选；与 `secondaryValue` 文本相同的 `badge` 会被基座自动去重 |
| `hero` | 全宽核心遥测面板（大号等宽主值 + 可选双轨示波线 / 16 格 LED 条 + 顶部键帽操作） | 每页至多 1 个，仅当存在唯一绝对核心实时指标（如实时总网速、今日总 Token）时使用 |
| `headerActions` / `actions` | `4pt` 切削哑光硬件键帽（单行不折行）；当 `actions` 块含唯一 `primary` 与同排切换项（如 `24小时 / 7天 / 30天 / 刷新`）时，基座自动通过共享 `matchedGeometryEffect` 呈现信号橙滑块阻尼过渡 | 顶栏按钮最多 2–3 个，**每页至多 1 个 `style: "primary"`（信号橙主操作键）**，其余用 `secondary` / `quiet`；互斥时间窗/筛选器请固定使用同一 `actions` 块 ID 并以单个 `primary` 标记当前态 |
| `PluginUIAction.form` | 基座统一硬件弹窗（`4pt` 输入槽、34×19pt 机械滑块开关、凹槽分段拨片） | 最多 12 字段；敏感密钥字段必须用 `type: "secret"`（原生 `SecureField`），经 `host.secrets.*` 加密落盘 |

> **Bento 卡片中间可视化区渲染优先级**（基座强制固定）：
> `rings`（1–4 项） > `miniBars`（≥2 项） > `sparkline`（≥2 项） > `progress` > 纯数值居中读数。

### 2.1 精密阻尼动效纪律（Direction A · 零果冻弹跳）

- **全站阻尼缓出曲线**：按压反馈 `120ms`（`cubic-bezier(0.23, 1, 0.32, 1)`，键帽按压缩放 `0.96–0.97`）；滑块选框与侧栏 LED 滑轨 `260ms`（`cubic-bezier(0.22, 1, 0.36, 1)`）；页面/弹层内容入场 `200–220ms`（轻透明度 + `3.5–5pt` 柔和上浮）；弹层高度变更 `240ms` 锚定顶边平滑伸缩；数值变化自动应用 `.contentTransition(.numericText())`。
- **插件侧配合原则**：
  - 保持 `PluginUIBlock.id` 与 `PluginUIAction.id` 在刷新前后稳定（勿每次生成随机 UUID），使基座共享滑块、16 格 LED 进度条、12 刻度表盘与数字滚动动画连续衔接；
  - 严禁使用抖动、弹跳或无限闪烁文案替代基座自身的状态过渡；系统开启「减弱动态效果（Reduce Motion）」时基座自动切换为即时态。

---

## 3. 5 语义色使用纪律（`PluginUITone`）

| `tone` | 物理语义 | 正确用法 | 禁止用法 |
|---|---|---|---|
| `neutral` | 哑光灰/机身墨色 | 默认数值、普通标签、温度/容量静态标定（`51°C`、`2.00 TB`） | — |
| `accent` | 国际信号橙 | 主操作按钮、实时活跃遥测（网速/主曲线）、`盯盘` 标记 | 当作普通装饰边框或铺满多张卡片 |
| `success` | 瑞士仪器绿 | 充裕额度（≥40%）、低负载、连接正常、服务在线 | 静态说明文字 |
| `warning` | 仪表琥珀 | 额度偏低（15%–40%）、中高负载、内存压力偏高、需关注 | 正常状态 |
| `critical` | 氧化警示红 | 额度告急（<15%）、超载、断连、凭据失效、校验失败 | 轻微提醒 |

---

## 4. 图标、文案与双语规范

1. **纯 SF Symbols 单色线性图标**
   - `manifest.json` 的 `icon`、卡片 `symbol`、列表行 `symbol`、菜单栏 `symbol` 必须使用 macOS 14+ 内置 SF Symbols 名称（如 `gauge.with.dots.needle.67percent`、`key.horizontal`、`cpu`、`network`）。
   - **严禁**在任何标题、标签、徽章或菜单栏文本中塞入 Emoji（如 🔥、⚡️、✅、🟢）充当图标。
2. **丝印级极简文案**
   - 卡片 `label`：中文 ≤ 8 字 / 英文 ≤ 16 字符（如 `5 小时额度` / `CPU` / `磁盘 I/O`）。
   - 卡片 `value`：数值 + 明确单位（如 `84%`、`14.8 MB/s`、`$810.70`、`4.98M 积分`），未知态统一输出 `"—"`，绝不伪造 `"0"` 或 `"0%"`。
   - 卡片 `detail`：单行短事实（如 `12-10 15:26 重置`、`1/1 Key 启用`、`Apple M6 · 显存 1.4 GB`），严禁整段解释。
   - 禁用一切营销措辞、感叹号、重复选项含义的副标题。
3. **中英双语零延迟切换**
   - 启动时读取 `plugin.handshake` 的 `locale`（`"zh-Hans"` / `"en"`），收到 `plugin.localeChanged` 通知后立即切换内存语言并调用 `host.ui.invalidate` + `host.menubar.push`。
   - `manifest.json` 与 `registry.json` 必须完整提供 `nameEn`、`summaryEn` 与 `slots.sidebarPage.titleEn`。

---

## 5. 标准布局模板（按插件类型选用）

### A. 额度 / 订阅 / 状态面板型（如 `ai-subscriptions`）
- **主页面**：顶部 `headerActions`（1 个 `primary` 添加 + 1 个 `secondary` 刷新） → `metrics(style: "bento")`（多周期用 `rings`，纯积分/余额用纯读数卡自动居中） → 可选分组 `list(layout: "compact")` 明细与操作。
- **菜单栏 `380pt` 弹层**：核心 `metrics(style: "bento")`（2 列，2–4 张卡） + 1 行紧凑更新/状态提示；确保一屏直读。

### B. 实时硬件 / 遥测监控型（如 `mac-monitor`）
- **主页面**：1 个 `hero`（带双轨 `sparkline`） → 可选 1 个 `bars`（多核/通道柱阵） → `metrics(style: "bento")`（3 列系统状态格） → 1–2 个 `list(layout: "compact")`（外设/异常进程）。
- **菜单栏 `380pt` 弹层**：紧凑 `hero` → 紧凑 `bars` → 2 列 `metrics(style: "bento")`（最多 4 张核心卡）。

### C. 统计分析 / 计量型（如 `local-usage`）
- **主页面**：顶部范围/分组筛选 → 核心总量与命中率摘要 → 趋势图（`1.5pt` 切削矩形柱/折线） → 紧凑占比排行列表。
- **菜单栏 `380pt` 弹层**：顶部周期切换 + 累计读数 + 紧凑分段构成条 + Top 3 来源排行 + 活动热力图（信号橙阶梯）。

### D. 在场任务型（如 `ai-tasks`）
- **主页面**：1 个 `secondary` 刷新 → `metrics(style: "bento")` 两张纯读数卡（任务数、最久时长，不填进度）→ 有进程时 `list(layout: "compact")`，没有时 `empty`。
- **菜单栏 `380pt` 弹层**：同样两张卡 + 最多 6 行当前进程。进程退出即消失，不保留历史。

---

## 6. 新插件视觉验收清单（PR / 发版门禁）

任何新增插件或插件 UI 改版在提交与发布前，必须逐项核对：

- [ ] **零违禁视觉元素**：无硬编码颜色、无 Emoji 假图标、无自建 WebView、无毛玻璃/渐变假设。
- [ ] **Bento 混排协调**：同排混排圆环卡与纯数值卡时，纯数值卡不塞入无意义 `progress: 0`，交由基座自动双居中渲染。
- [ ] **色阶克制**：单张卡片有色语义 ≤ 2 种，每页 `primary` 信号橙按钮 ≤ 1 个，`neutral` 占主体。
- [ ] **380pt 弹层与双模式**：在浅色（暖白阳极铝）与深色（暖炭阳极石）模式下，菜单栏 380pt 弹层与主窗口最小宽度（`758pt`）均无截断、无重叠、无重复徽章。
- [ ] **双语与未知态**：完整响应 `zh-Hans` / `en` 实时切换；无数据或未读取时显式展示 `"—"` 或标准 `empty` 块，绝不伪造零值。
- [ ] **合同校验通过**：已运行 `scripts/workspace.sh contracts check` 与 `scripts/workspace.sh check plugin <slug>` 且 0 报错。
