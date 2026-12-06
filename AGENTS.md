# AI Bro Official Plugins (`AIBro-plugins`) 开发规范

本仓库承载 AI Bro（AI Pro）的所有官方插件（位于 `plugins/<slug>/`），并作为基座主仓库 `AIBro` 的 `Plugins/` 子模块协作开发。

## 强制前置阅读（开发任何新插件或修改 UI 前必读）

1. **[contracts/plugin-visual-spec.md](contracts/plugin-visual-spec.md)** — **基座统一视觉规范（Direction A · 精密工业仪器）**
2. **[contracts/plugin-protocol.md](contracts/plugin-protocol.md)** — **JSON-RPC 2.0 over stdio 通信协议与声明式块契约**
3. **[contracts/host-contract.json](contracts/host-contract.json)** — **基座锁定合同快照（只读，由基座 `scripts/workspace.sh contracts sync` 写入，严禁手改）**

## 视觉统一铁律（面向所有后续插件）

- **彻底服从基座 Direction A（Braun / Leica / TE Field 精密工业仪器）视觉系统**：实体哑光阳极表面、4–6pt 机加工倒角、国际信号橙单主色、12 刻度环形表盘、16 格分段 LED 条与 `1.5pt` 切削 VU 柱阵；禁止毛玻璃、圆体字、紫蓝 AI 渐变。
- **纯声明式 JSON 驱动**：插件只能返回 `PluginPageDocument` / `PluginPopoverDocument` / `PluginMenuBarPayload`，**严禁**硬编码 RGB/Hex 颜色、**严禁**使用 Emoji 替代 SF Symbols、**严禁**内嵌 WebView。
- **每卡 ≤ 2 种有色语义、每页 ≤ 1 个信号橙主按钮 (`primary`)**：优先使用 `metrics(style: "bento")`（支持 `rings` / `miniBars` / `sparkline` / `progress` 或自动居中的纯读数卡）与 `list(layout: "compact")`，适配 380pt 菜单栏弹层一屏直读。
- **强制中英双语实时跟随**：必须处理 `plugin.handshake.locale` 与 `plugin.localeChanged`，`manifest.json` 与 `registry.json` 补全 `nameEn` / `summaryEn` / `titleEn`。
- **零明文凭据 & 安全隔离**：敏感密钥仅经 `host.secrets.*` 存入宿主 AES-GCM 凭据仓，严禁写入明文文件、日志、argv 或环境变量；禁止对外监听 TCP 端口。

## 构建与校验

- 禁止直接引用 `../Host/` 源码；所有共享类型与协议文档只读 `contracts/`。
- 本地预检：`scripts/build-and-package.sh <slug>`（在基座根目录用 `scripts/workspace.sh check plugin <slug>`）。
- 发布流程见 [README.md](README.md)。
