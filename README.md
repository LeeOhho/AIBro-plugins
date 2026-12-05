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

```bash
scripts/build-and-package.sh 1.0.0
```
