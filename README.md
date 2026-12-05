# AI Pro Official Plugins (`AIBro-plugins`)

AI Pro（AIBro）的独立官方插件仓库与商店索引。

AI Pro 基座通过 `registry.json` 发现可下载插件，从 GitHub Releases 下载并校验 SHA-256 后按需安装运行；所有插件通过统一的 **AIBro Plugin Protocol v1（JSON-RPC 2.0 over stdio）** 与基座通信，不持久化明文密钥、不开放对外 TCP 监听。

## 官方插件列表

| 插件 ID | 名称 | 语言/形态 | 能力 |
|---|---|---|---|
| `com.aibro.plugin.ai-subscriptions` | AI 订阅 | Go 常驻陪伴插件（含 macOS Security 签名校验） | 合并监控官方 ChatGPT / Codex 双周期额度与自定义 API 服务，提供独立原生声明式页面、菜单栏弹层与盯盘；单 URL 支持用户命名、录入多把基座 AES-GCM 加密 Key、模型目录与调用诊断（需 AI Bro v1.2.2+） |
| `com.aibro.plugin.local-usage` | 本机用量统计 | Swift 可执行插件 | 增量统计 30 个本机 AI 工具用量、缓存命中率与调用速度 |
| `com.aibro.plugin.mac-monitor` | Mac 状态监控 | Swift 常驻陪伴插件 | 纯只读实时监控网速曲线、代理/VPN、CPU/GPU 与各核心柱阵、内存与 Swap、磁盘读写与 SMART、本机电源/SMC 功耗、蓝牙外设电量与失控进程（需 AI Bro v1.1.0+，曲线与柱阵需 v1.2.2+） |

> 注：旧版独立插件 `com.aibro.plugin.codex-quota` 与 `com.aibro.plugin.api-quota` 已合并至 `com.aibro.plugin.ai-subscriptions`（通过 `manifest.replaces` 在安装后自动停用旧版并迁移菜单栏绑定，保留旧版目录数据）。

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
