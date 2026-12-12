# AI Bro 深度主题包合同（`themeSchemaVersion: 1`）

> **权威来源**：本文件由基座拥有（`Contracts/theme-spec.md`），经 `node scripts/contracts.mjs export` 纳入 `Contracts/host-contract.json` 摘要校验，并随基座版本同步至独立生态仓 `AIBro-plugins/contracts/theme-spec.md`。

## 1. 定位与安全红线

AI Bro 自 `v2.2.0` 起将视觉主题彻底插件化：

- **内置保底基线（不可卸载）**：基座永久内置 **3 套** Direction A 精密工业默认主题——`com.aibro.theme.warm-light`（暖白）、`com.aibro.theme.warm-dark`（暖炭）、`com.aibro.theme.pure-light`（纯白），保证零网络、冷启动或误删主题目录时永不失效。
- **深度声明式换肤（零可执行代码）**：已安装与市场主题包可完整覆盖语义配色、表面材质（哑光 / macOS 原生 `NSVisualEffectView` 毛玻璃 / 轻颗粒 / 本地纹理图）、字体族、圆角与阴影，并自动同步驱动主窗口、菜单栏弹层、所有声明式插件与 `webApp` 沙箱网页微应用（通过实时注入 `--aibro-*` CSS 变量）。
- **严禁代码执行**：主题包只允许声明式 JSON（`theme.json`）与静态纹理图片（`.png` / `.jpg` / `.jpeg` / `.webp`），严禁包含任何脚本、二进制、符号链接或路径穿越条目。
- **体积与对比度门禁**：
  - `theme.json` ≤ `64 KiB`；
  - 单个纹理资源 ≤ `2 MiB`；
  - 整包 `.tar.gz` 压缩归档 ≤ `4 MiB`；
  - 导入与主题工坊保存时自动计算 `text/canvas`、`text/surface` 与 `onPrimary/accent` 的 WCAG 2.1 对比度，低于 AA（4.5:1）给出醒目风险提示，并随时支持快捷键 `⌘⌥⇧R` 应急复位至内置 `暖白`；自 `v2.9.0` 起，全部 16 套内置/经典主题的 `tertiaryText` 均达到 WCAG AA ≥ 4.5:1，且未显式覆盖 `tertiaryText` 的第三方主题由宿主自动按四表面（`canvas`/`sidebar`/`surface`/`objectSubtle`）对比度推导（≥ 4.55:1）。

## 2. 包形态与文件布局

支持以下三种等价分发/导入形态：

1. **纯 JSON 主题文件**：`*.aibrotheme.json` 或 `*.json`（不含纹理图片时推荐使用，通常 1–3 KiB）。
2. **压缩主题包**：`*.aibrotheme.tar.gz` 或 `*.tar.gz`（包含顶层 `theme.json` 与可选 `assets/<file>` 纹理图）。
3. **本地目录导入**：目录根下包含 `theme.json` 与可选 `assets/`。

宿主安装目录：`~/Library/Application Support/AI Bro/themes/installed/<theme-id>/`（目录权限 `0700`）。

## 3. `theme.json` 完整 Schema（`schemaVersion: 1`）

```json
{
  "schemaVersion": 1,
  "id": "com.aibro.theme.ocean",
  "name": "海盐晴空",
  "nameEn": "Salt Sky",
  "version": "1.0.0",
  "author": "AI Bro",
  "summary": "清爽低饱和蓝灰纸感表面，配深海军蓝强调色。",
  "summaryEn": "Crisp low-saturation sea-salt paper canvas with navy accent.",
  "minHostVersion": "2.2.0",
  "polarity": "light",
  "colors": {
    "canvas": "#EEF3F8",
    "sidebar": "#E5ECF4",
    "surface": "#FBFCFE",
    "well": "#E2EAF3",
    "text": "#132030",
    "secondaryText": "#4E6178",
    "accent": "#1B4B82",
    "border": "#C6D3E2",
    "overrides": {
      "tertiaryText": "#475B73",
      "onPrimary": "#FFFFFF",
      "success": "#148256",
      "warning": "#9A5800",
      "warningIndicator": "#C47608",
      "failure": "#C9454A",
      "separator": "#D6E0EC",
      "field": "#FFFFFF",
      "navigationSelected": "#DCE6F1",
      "objectSubtle": "#F1F5FA",
      "objectSelected": "#DCE5F0",
      "controlHovered": "#E7EFF7",
      "controlPressed": "#D8E3EE"
    }
  },
  "material": {
    "window": "matte",
    "sidebar": "matte",
    "popover": "matte",
    "glassTintOpacity": 0.72,
    "grainOpacity": 0.0,
    "texture": null
  },
  "typography": {
    "family": "systemSans",
    "customFontName": null,
    "numericDesign": "default"
  },
  "geometry": {
    "cardRadius": 8,
    "controlRadius": 4,
    "borderWidth": 0.75,
    "shadowStyle": "none"
  }
}
```

### 字段约束

| 字段 | 类型 | 必填 | 约束 |
|---|---|---|---|
| `schemaVersion` | `Int` | 是 | 必须为 `1` |
| `id` | `String` | 是 | 反向域名标识，正则 `^[a-z0-9]+([.-][a-z0-9]+)+$`，最长 `96` 字符 |
| `name` / `nameEn` | `String` | `name` 必填 | 非空，最长 `48` 字符 |
| `version` | `String` | 是 | SemVer `X.Y.Z` |
| `author` | `String?` | 否 | 最长 `48` 字符 |
| `minHostVersion` | `String` | 是 | SemVer `X.Y.Z`（例如 `"2.2.0"`） |
| `polarity` | `String` | 是 | `"light"` 或 `"dark"`，用于系统外观联动与浅/深自由配对 |
| `colors.*` | `String` | 核心 8 色必填 | 标准 6 位十六进制 `#RRGGBB`；未显式声明的派生色由宿主根据极性自动推导 |
| `material.window` / `sidebar` / `popover` | `String` | 否（默认 `"matte"`） | `"matte"` \| `"vibrancyGlass"` \| `"grain"` \| `"texture"` |
| `material.glassTintOpacity` | `Double` | 否（默认 `0.72`） | 范围 `0.25...0.98`，毛玻璃材质上叠加的半透明主色层不透明度 |
| `material.grainOpacity` | `Double` | 否（默认 `0.0`） | 范围 `0.0...0.20`，程序化细微颗粒纹理强度 |
| `material.texture` | `Object?` | 否 | `{ "path": "assets/bg.png", "mode": "tile"\|"fill"\|"fit", "opacity": 0.0...1.0 }`；路径禁止绝对路径与 `..` |
| `typography.family` | `String` | 否（默认 `"systemSans"`） | `"systemSans"` \| `"rounded"` \| `"serif"` \| `"monospaced"` \| `"custom"` |
| `typography.customFontName` | `String?` | 否 | 仅当 `family == "custom"` 时生效，引用 macOS 系统已安装字体名（`v2.9.0+` 完整解析 Regular/Medium/Semibold/Bold 多字重并在数字字体中保留该字体族），缺失时自动回退无衬线 |
| `typography.numericDesign` | `String` | 否（默认 `"default"`） | `"default"` \| `"monospaced"` \| `"rounded"` |
| `geometry.cardRadius` | `Double` | 否（默认 `8`） | 范围 `0...18`（pt） |
| `geometry.controlRadius` | `Double` | 否（默认 `4`） | 范围 `0...14`（pt） |
| `geometry.borderWidth` | `Double` | 否（默认 `0.75`） | 范围 `0...2`（pt） |
| `geometry.shadowStyle` | `String` | 否（默认 `"none"`） | `"none"` \| `"subtle"` \| `"elevated"` |

## 4. 向沙箱网页微应用（`webApp`）透传的 CSS 变量与承载属性

宿主在切换任意动态主题、切换弹层/侧栏承载容器或变更置顶状态时，自动向所有活跃 `WKWebView` 实时刷新以下变量与属性（零页面重载）：

- **语义色值（13 项）**：`--aibro-canvas`、`--aibro-surface`、`--aibro-well`、`--aibro-field`（`v2.7.2+`）、`--aibro-control-hovered`（`v2.7.2+`）、`--aibro-control-pressed`（`v2.7.2+`）、`--aibro-border`、`--aibro-separator`、`--aibro-text`、`--aibro-secondary-text`、`--aibro-tertiary-text`、`--aibro-accent`、`--aibro-on-accent`
- **几何、阴影、字体与材质（6 项）**：`--aibro-radius`、`--aibro-control-radius`、`--aibro-border-width`（带 `px`，`v2.7.2+`）、`--aibro-shadow`（`none` / 轻阴影 / 抬升阴影 CSS 值，`v2.7.2+`）、`--aibro-font-family`、`--aibro-material`
- **根节点属性（4 项）**：
  - `html[data-aibro-theme="light"|"dark"]`
  - `html[data-aibro-preset="<theme-id>"]`
  - `html[data-aibro-surface="popover"|"sidebar"]`（`v2.7.2+`，精准区分菜单栏弹层与主窗口侧栏，不受拖宽尺寸干扰）
  - `html[data-aibro-pinned="true"|"false"]`（`v2.7.2+`，实时反映弹层置顶态）
- **毛玻璃材质透明联动（`v2.7.2+`）**：当承载容器处于 `vibrancyGlass` 材质时，宿主自动对 `WKWebView` 关闭不透明底色（`drawsBackground = false`、`underPageBackgroundColor = .clear`），并将 `--aibro-canvas` 与 `--aibro-surface` 透传为按 `glassTintOpacity` 计算的半透明 `rgba(...)`，消除毛玻璃弹层中的不透明矩形接缝。

## 5. 主题市场索引格式（`themes-registry.json` / `community-themes-registry.json`）

官方与社区主题索引托管于 `LeeOhho/AIBro-plugins`：

- 官方主题索引：`https://raw.githubusercontent.com/LeeOhho/AIBro-plugins/main/themes-registry.json`
- 社区主题索引：`https://raw.githubusercontent.com/LeeOhho/AIBro-plugins/main/community-themes-registry.json`
- 第三方自定义主题源：遵循同一 JSON 结构，强制 HTTPS 与 SHA-256 校验。

```json
{
  "schemaVersion": 1,
  "updatedAt": "2026-12-09T08:00:00Z",
  "themes": [
    {
      "id": "com.aibro.theme.ocean",
      "name": "海盐晴空",
      "nameEn": "Salt Sky",
      "version": "1.0.0",
      "author": "AI Bro",
      "summary": "清爽低饱和蓝灰纸感表面，配深海军蓝强调色。",
      "summaryEn": "Crisp sea-salt paper surface with deep navy accent.",
      "minHostVersion": "2.2.0",
      "polarity": "light",
      "material": "matte",
      "previewColors": {
        "canvas": "#EEF3F8",
        "sidebar": "#E5ECF4",
        "surface": "#FBFCFE",
        "accent": "#1B4B82",
        "border": "#C6D3E2"
      },
      "downloadURL": "https://raw.githubusercontent.com/LeeOhho/AIBro-plugins/main/themes/ocean/theme.json",
      "sha256": "<64-hex-sha256>",
      "sizeBytes": 1248
    }
  ]
}
```
