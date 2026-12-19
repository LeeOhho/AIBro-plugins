# AI Bro Official Plugins (`AIBro-plugins`) 开发规范

本仓库是 AI Bro 的**独立官方插件仓库**（公开仓库 `https://github.com/LeeOhho/AIBro-plugins.git`），与基座仓库 `AIBro` 彻底物理隔离、平级放置，不再作为基座子模块。所有活跃官方插件位于 `plugins/<slug>/`。

## 强制前置阅读（开发新插件或更新任何现有插件前必读）

> **每次新增功能、修改 UI 或发布插件更新前，必须先读取下方第 1 项变更日志与第 4 项合同快照**，了解基座最新已发布能力、声明式组件扩展、视觉规范变动与 `minHostVersion` 兼容/降级策略，避免沿用旧写法或漏用新基座能力。

1. **[contracts/host-changelog.md](contracts/host-changelog.md)** — **基座能力变更日志（按基座版本列出新增 `hostCapabilities`、RPC、声明式 UI 块与 `minHostVersion` 速查表；所有插件更新前置必读）**
2. **[contracts/plugin-visual-spec.md](contracts/plugin-visual-spec.md)** — **基座统一视觉规范（Direction A · 精密工业仪器）**
3. **[contracts/plugin-protocol.md](contracts/plugin-protocol.md)** — **JSON-RPC 2.0 over stdio 通信协议与声明式块契约**
4. **[contracts/host-contract.json](contracts/host-contract.json)** — **基座锁定合同快照（只读，由基座仓库 `node scripts/contracts.mjs publish ../AIBro-plugins` 写入，严禁手改）**

## 每次开发都执行

- 先读 [开发与验收](docs/development.md) 和 `plugins/<slug>/AGENTS.md`。每个活跃插件都有自己的职责、权限、配置默认值与必跑回归。新增插件从第一版就提供这些内容和可执行的行为测试。
- 明确用户真正要看的事实和动作。当天信息在弹层直接可见，主窗承接历史与必要操作。安装即用，避免新增配置、解释页、后台轮询和权限。新增入口、外发、依赖或权限先说明用户价值、风险和更简单的选择，由人决定产品边界。
- 每个真实缺陷先复现旧实现，再修复并核对相邻路径。保留会拦住旧错误的测试，在所属插件补充行为规则及原因。未复现的部分说明证据缺口。改名一起改引用，退役时复核原因与替代覆盖。不得削弱断言、删规则或跳过测试换取通过。
- 实现者执行自动检查并处理失败。日常用 `scripts/test-plugin.sh <slug>`，共享工具、合同、跨插件变更及整体验收用 `scripts/test-plugin.sh --all`。打包自动重跑相同检查，Go 增加竞争检测。只编译、零测试、缺关键用例、检查过程中输入变化都不能交付。
- 在 [变更记录](CHANGELOG.md) 登记变更及对应风险。区分本地、干净环境、包校验、基座实际交互和线上可用性。没有取得证据的阶段明确标注。未经授权不写线上。

## 视觉统一铁律（面向所有后续插件）

- **彻底服从基座 Direction A（Braun / Leica / TE Field 精密工业仪器）视觉系统**：实体哑光阳极表面、4–6pt 机加工倒角、国际信号橙单主色、12 刻度环形表盘、16 格分段 LED 条与 `1.5pt` 切削 VU 柱阵；禁止毛玻璃、圆体字、紫蓝 AI 渐变。
- **纯声明式 JSON 驱动（或受控沙箱 `webApp`）**：常规插件只能返回 `PluginPageDocument` / `PluginPopoverDocument` / `PluginMenuBarPayload`，**严禁**硬编码 RGB/Hex 颜色、**严禁**使用 Emoji 替代 SF Symbols、**严禁**绕过基座自建 WebView；纯网页工具微应用可通过 `v2.1.0+` 的零进程 `runtime.kind = "webApp"` + `manifest.webApp` 或 `type: "webView"` 接入并遵守 HTTPS 白名单与纯 CSS 裁剪约束（见 `contracts/plugin-protocol.md` §3.5）。
- **每卡 ≤ 2 种有色语义、每页 ≤ 1 个信号橙主按钮 (`primary`)**：优先使用 `metrics(style: "bento")`（支持 `rings` / `miniBars` / `sparkline` / `progress` 或自动居中的纯读数卡）与 `list(layout: "compact")`，适配 380pt 菜单栏弹层一屏直读。
- **强制中英双语实时跟随**：必须处理 `plugin.handshake.locale` 与 `plugin.localeChanged`，`manifest.json` 与 `registry.json` 补全 `nameEn` / `summaryEn` / `titleEn`。
- **零明文凭据 & 安全隔离**：敏感密钥仅经 `host.secrets.*` 存入宿主 AES-GCM 凭据仓，严禁写入明文文件、日志、argv 或环境变量；禁止对外监听 TCP 端口。

## 构建与校验

- 本仓库完全独立克隆、测试、构建与发布；**严禁**引用 `../AIBro/`、`Host/`、`Contracts/` 或任何基座源码与私有材料（本仓库为公开仓库）。
- `contracts/` 是基座已发布合同的只读快照（含 `host-changelog.md`、`host-contract.json`、`plugin-protocol.md`、`plugin-visual-spec.md`），只由基座仓库执行 `node scripts/contracts.mjs publish ../AIBro-plugins` 写入；插件只依赖快照中的已发布能力、方法、权限与文档。每次更新插件前必须先阅读 `contracts/host-changelog.md`。
- 构建前 `scripts/lib/contract_tool.py check` 校验：快照文档摘要完整、`manifest.json` 的 `minHostVersion` 不高于快照 `hostVersion`、握手 `protocolVersion` 与快照一致。
- 插件私有代码完全由插件自己拥有：`local-usage` 的 `Sources/AIBroDomain/`（用量模型）与 `ai-subscriptions` 的 `proto/`、`gen/`（宿主探测通道 Protobuf）都在插件内维护，不再由基座同步写入。
- 构建缓存与本地 Go 工具链统一写入 `.cache/`（`scripts/setup.sh` 可在缺少系统 Go 时安装固定版本 Go 到 `.cache/toolchains/`），不在插件目录下生成 `.build/`。
- 本地预检使用 `scripts/test-plugin.sh <slug>...|--all` 与 `scripts/build-and-package.sh <slug>|--all`。联调使用脱敏的声明文档或插件包，在隔离开发环境验收。正式插件管理只提供安装、更新和卸载。
- 发布流程见 [README.md](README.md)。
