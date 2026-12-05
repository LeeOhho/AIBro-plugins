# AI Pro Official Plugins (`AIBro-plugins`)

AI Pro（AIBro）的独立官方插件仓库与商店索引。

AI Pro 基座通过 `registry.json` 发现可下载插件，从 GitHub Releases 下载并校验 SHA-256 后按需安装运行；所有插件通过统一的 **AIBro Plugin Protocol v1（JSON-RPC 2.0 over stdio）** 与基座通信，不持久化明文密钥、不开放对外 TCP 监听。

## 官方插件列表

| 插件 ID | 名称 | 语言/形态 | 能力 |
|---|---|---|---|
| `com.aibro.plugin.codex-quota` | Codex 额度监控 | Swift 可执行插件 | 只读监控官方 ChatGPT/Codex 5 小时与每周剩余额度 |
| `com.aibro.plugin.api-quota` | API 额度监控 | Go 可执行插件 | 支持自定义 URL + 多把 Key 的模型目录读取、额度监控与显式调用诊断 |
| `com.aibro.plugin.local-usage` | 本机用量统计 | Swift 可执行插件 | 增量统计 30 个本机 AI 工具用量、缓存命中率与调用速度 |
| `com.aibro.plugin.mac-monitor` | Mac 状态监控 | Swift 常驻陪伴插件 | 纯只读实时监控网速、代理/VPN、CPU/GPU、内存与 Swap、磁盘读写与 SMART、本机电源/SMC 功耗、蓝牙外设电量与失控进程（需 AI Bro v1.1.0+） |

## 打包与发布

```bash
scripts/build-and-package.sh 1.0.0
```
