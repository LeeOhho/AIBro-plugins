# AI 订阅开发手册

2026-12-20 核对本机实现，`ai-subscriptions` 1.17.1 和基座 3.6.0。厂商资料沿用 12 月 19 日的查阅记录。本文记录厂商如何计量、插件读到了什么、哪些读数可以交给用户。适用于额度解析、聚合、主窗、菜单栏和回归测试。

**先让用户看清当前套餐还剩多少。** Factory 的 Standard 和 Core 放在同一张卡。即使接口同时给出额外消费金额，也不在「余额与积分」列出 Factory。这个判断同时适用于 `$0` 和正数。

[服务速查](#services) · [读数判定](#rules) · [厂商记录](#details) · [回归用例](#checks) · [来源与维护](#sources)

<a id="services"></a>

新增验收覆盖[本机导入与回滚](../plugins/ai-subscriptions/internal/service/service_import_test.go)和[已保存账号的恢复](../plugins/ai-subscriptions/internal/service/saved_accounts_test.go)。

## 服务速查

「本机」指已有本机订阅读取路径。「服务」指已有专用 API 解析路径。「调研」指已有资料，当前版本没有专用适配。存在通用接口兼容的可能性不能算作接入成功。

| 服务 | 入口 | 用户首先要看的读数 | 最容易混淆的量 |
| --- | --- | --- | --- |
| [Factory / Droid](#factory) | 本机及已保存账号 | 一张卡，Standard 与 Core 分组，各自最多 5H、7 天、30 天 | 另购的 Extra Usage |
| [Codex](#codex) | 本机、CLI | 账号实际返回的 5H、周或月额度 | 独立积分、模型专属限制和 API 账单 |
| [ZCode、BigModel、Z.AI](#zcode) | 本机 | 编程套餐的 5H、周或有效体验权益 | 工具调用、赠送额度与个人、团队席位 |
| [MiniMax Code](#minimax) | 本机、服务 | 模型适用的周额度和可选短窗口 | 另购积分包、不同地区和 API 版本 |
| [OpenCode Go](#opencode) | 服务 | Go 的 5H、周和账单月 | 工作区按量余额、其他接入厂商 |
| [OpenKodo](#openkodo) | 服务 | 套餐 5H、7 天、月额度 | 模型次数、消费上限和独立钱包 |
| [OpenDesign Cloud](#opendesign) | 调研 | Coding Plan 的适用窗口 | 会员赠额、API 钱包和自带 Key |
| [Command Code](#commandcode) | 调研 | 月含额度及 5H、周消耗上限 | 购买额、赠额和纯按量账户 |
| [Google BigQuery](#bigquery) | 调研 | 项目或用户的每日输入、输出限制 | 数据查询费、计算容量与模型用量 |
| [Claude Code](#claude) | 本机 | 按返回值显示 5H、周和模型周额度。Verified Ultra 无 5H | 额外消费和其他模型的限额 |
| [Kimi Code](#kimi) | 本机 | 对应套餐返回的短周期、周或月额度 | 新旧套餐、总计、加油包 |
| [GitHub Copilot](#copilot) | 本机 | 可识别的月剩余比例 | AI Credits、旧高级请求和组织共享额度 |
| [Grok Build](#grok) | 本机 | 所属账号的共享额度 | 额外消费和单工具消耗 |
| [WorkBuddy](#workbuddy) | 本机 | 有效剩余积分 | 个人包、企业分配与相同积分的两套汇总 |
| [DeepSeek、OpenAI API 与兼容服务](#api) | 服务 | 余额、点数或有分母的周期额度 | 账户总额、明细、已用量和订阅 |

按产品域名、客户端和接口识别服务。检索词 Factor、Open code、Open design、Open codo 在本页分别指向 Factory、OpenCode、OpenDesign、OpenKodo。Google BigQuery 和智谱 BigModel 是不同产品。近似拼写不进入程序的域名匹配逻辑。

<a id="rules"></a>

## 读数判定

1. **先认归属。** 把厂商、账号或组织、工作区、套餐、额度组、适用模型和周期对齐。工具名只表示入口。同一把 Key 可访问不同模型，同一份额度也可经多把 Key 读出。
2. **再认单位。** 周期内还可用多少用百分比。独立可消费的余额用原币种，点数用原单位。成交费用、已用 tokens、充值额、赠送明细、速率、并发数和有效期不能直接填入剩余额度。金额字段要先回答「能买什么」及「是否独立消费」。
3. **核对方向和分母。** 已给剩余百分比时直接使用。已用百分比在 0 到 100 之间时用 `100 − 已用`。用量计数要求同一窗口、同一单位、正的总额。`已用 25 / 限额 100` 对应剩余 75%。如果返回的是 `剩余 25 / 限额 100`，结果是 25%。分母随套餐加赠变化时沿用实际总额。互相矛盾的字段不选一个凑数。
4. **识别缺失状态。** 真实 0% 表示该窗口耗尽。没有窗口、无限额、未登录、未订阅、缺字段、请求失败不能补成 0% 或 100%。查询失败后继续自动重试，不用历史缓存补当前读数。共享账户还有成功读数时使用它。没有可信读数的已添加服务仍可从主窗移除，不在菜单栏生成错误提示。缺少重置时间只省略时间。接口返回的重置点优先，区分秒、毫秒、相对时长与时区。只在有依据时把相对时长加到采样时间。过期时间、下次扣费时间不能代替重置时间。
5. **决定显示位置。** 3.6 主窗同一服务一行，已知重置时间分别紧跟窗口，相同时间合用。菜单只写最近已知时刻及所属周期。独立的模型周限列入「专项额度」，不和公共额度共取最低值。侧栏不展示孤立百分比或低额角标。依据未舍入读数判定，默认严格小于 20% 才标色，保留旧设置与静音。19.9% 读作 <20%，真实 0% 和显式 ∞ 可辨。
6. **核对时效。** 3.6 每一账号、本机来源、API Key 分别使用自己的成功检查时间。时间缺失、在未来、超过当前刷新周期或对应重置点已到，不展示为当前读数。启动和打开界面时[按失效来源补查](../plugins/ai-subscriptions/internal/service/period_refresh.go)，同一账号多个窗口只读一次，复用已排队的基座刷新。尊重已关闭的来源、请求退避和在途查询。局部刷新不延长其他读数的有效期。已保存连接留在主窗口。手动添加的服务只在所属行展开，移除时核对 Key 数，保留 30 秒撤销窗口，过期再清理本服务的凭据。确认必须本人登录的账号才显示 Droid 方向，网络问题不触发登录提示。

### 从本机导入

主窗点「添加服务 → 从本机导入」。要求宿主同时支持 `ui.metric.selection` 和 `ui.form.alternative`，不支持后一项时保留手填。日常订阅识别与自定义 API 查找分开，只有主动点击才读取工具配置。工具覆盖以[既有适配器](../plugins/ai-subscriptions/internal/localsubs/apis_scanner.go)为准，不扩展到任意项目或系统钥匙串。

1. 扫描仅在本机进行。按规范化地址和 Key 去重，排除已录入的组合、回环及非 HTTPS 地址。主窗只显示地址、工具名和掩码，菜单栏不显示候选。返回、切离主窗页面、15 分钟到期、重新扫描或退出即清除。`page.dismiss` 仅作用于原会话。
2. 点一行的「导入」只提交当次随机标识。插件从内存匹配原地址和 Key，对该地址查询目录和额度，不调用模型。保留可识别的配置模型，缺失或与目录不符时留空。同一地址可追加不同 Key。
3. 主窗显示真实保存结果。失败在对应候选旁允许重试，写入失败回滚凭据。成功后移除对应候选，全部导入后回到订阅页。禁止通过旧动作跳过选择或自动探测候选。

旧基座按地址导入时也只做离线发现，确认所选地址后才能查询该地址下的候选。每次扫描重建随机标识。退出、过期、返回或重新扫描后，旧标识不能导入、发起请求或恢复已清除的内容。

### 采集和保存的先后顺序

- 读取本机配置前后核对同一普通文件及其大小和修改时间。单个配置最多 4 MiB，Factory 元数据与登录快照另有更小上限。厂商响应最多 2 MiB，超限、拼接文档、错误应答和回显本次 Key 的模型名一律舍弃。
- 发起读取凭据前先记录本次刷新顺序。单项刷新只覆盖所属工具或 Key，较晚返回的旧请求不得改写新值。取消、停用、退出后也要重新判断请求是否有效。
- 基座每条配置最多 256 KiB。容量不足时去掉可重新获取的模型目录和检查时间，保留用户选择、服务与撤销记录。旧版编辑先构造副本，提交失败回退凭据，下一次刷新不能写入失败草稿。
- Factory 旧格式先保存新记录和待清理标志，再删除已迁移的旧密钥。中断后再次执行。未知版本、重复身份或读取失败时保留原记录。

### 多把 Key 如何计算

`AggregateProviderLocalized` 对同一共享账户选最近的有效读数。独立 Key 必须全部可读，币种、单位、作用范围和周期一致才合并。金额和点数按相应单位相加，百分比按每个窗口取最小剩余值，重置点取自同一读数。最小值相同但重置点冲突时省略时间。账户余额与 Key 限额混在一起时不显示合计。域名不能证明所有 Key 属于同一账号，已区分的独立账户沿用既有合并规则。[作用域识别](../plugins/ai-subscriptions/internal/store/store.go) · [聚合实现](../plugins/ai-subscriptions/internal/service/ui_models.go)

### 同一个「周」有不同起点

| 厂商及范围 | 周起点 | 验收时要排除的错误 |
| --- | --- | --- |
| OpenCode Go | 周一 00:00 UTC | 按设备时区的周一零点显示 |
| OpenKodo、智谱编程套餐、OpenDesign Coding Plan | 各自的开通或下单时刻，每 7 天 | 所有用户共用周一或每月 1 日 |
| MiniMax M Plan、Command Code | 相应窗口首次使用或首次请求 | 从付款时刻开始计时 |
| Claude、Codex、Factory | 使用账户读数里的实际时间 | 从套餐名推测，或用同一组的一个时间覆盖全部窗口 |

假设用户在周三 10:00 开通、周四 14:00 首次请求。按开通计时的周窗口从周三开始，按首次使用计时的从周四开始。OpenCode Go 以周一 00:00 UTC 为准，在北京时间显示为周一 08:00。这个例子只用于校验，不用于合成时间。

<a id="details"></a>

## 厂商记录

<a id="factory"></a>

### Factory / Droid

个人订阅优先消耗 Standard。Droid Core 有独立的模型范围和使用限制。两组各自可能有 5 小时、7 天、30 天三个窗口，短窗口恢复不代表长窗口也恢复。Extra Usage 是独立购买的预付额度。组织套餐的用量与上限可能另有约定。[个人套餐](https://docs.factory.com/pricing/individuals) · [组织套餐](https://docs.factory.com/pricing/organizations)

| 厂商读数 | AI Bro 的处理 |
| --- | --- |
| `limits.standard` 和 `limits.core` 或 `limits.droidCore` | 同一账号的一张卡。两组都有才显示 Standard / Core。切换只改变查看对象，不更改登录、路由或扣费顺序 |
| `fiveHour`、`weekly`、`monthly` | `100 − usedPercent`。`monthly` 在这里指 30 天窗口。`unlimited` 单独处理。用 `windowEnd` 或有效的 `secondsRemaining` 计算重置点 |
| `extraUsageBalanceCents`、`extraUsageAllowed` | 一个是额外消费金额，一个是是否允许额外消费。两者都不决定订阅剩余比例，不用于判断订阅是否有效，也不生成金额行、标题、提示或账号选项 |
| 只有金额、没有可读周期 | 不创建订阅卡或余额行。有其他可读账号时不遮挡该账号 |

[解析](../plugins/ai-subscriptions/internal/localsubs/factory.go)按窗口读取，`core` 与 `droidCore` 的同一周期只保留一份。坏字段只影响当前窗口。只有已读到周期才保留额外消费原值。[账号视图](../plugins/ai-subscriptions/internal/service/factory_ui.go)生成展示数据时只取周期读数。[主窗与弹层](../plugins/ai-subscriptions/internal/service/service_views.go)共用选择，只显示当前组的重置时间和低额度状态。[切换动作](../plugins/ai-subscriptions/internal/service/service_actions.go)核对账号，防止迟到的点击覆盖刚切换的账号。Magpie 的[额度实现](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/factory/index.mjs#L1274-L1335)与[样例](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/factory/usage.test.mjs#L52-L88)需要判断用尽后能否继续路由，AI Bro 只显示用户查看的订阅额度。

读取本机或已保存的 Droid 会话时，按会话选择全球或欧洲区域。每次仅用该会话指定的活动组织，兼容 `active_organization_id` 和 `activeOrganizationId`。WorkOS 的组织声明和 Factory 活动组织可能不同。刷新与重试都沿用当前会话的归属，同时查询多个账号不能共用组织头。[Droid 组织请求](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/factory/index.mjs#L455-L501) · [已保存登录](../plugins/ai-subscriptions/internal/service/factory.go)

当已保存的账号没有可用周期，主窗仍保留脱敏账号。其余账号正常时，菜单栏只列有读数的项。全部缺失时可标识已保存账号，不提示尚未添加，不补零。只在自动恢复结束、确认授权失效且没有可用替代时，主窗提示在 Droid 登录。网络失败或首次 401 不触发登录提示。

#### Factory 登录授权自动刷新

只刷新登录授权，不涉及订阅续费。Droid 的访问凭据和刷新凭据各有用途。额度接口返回 401 只说明本次访问没有通过。只有续期服务明确拒绝当前授权、又找不到同一账号的新登录，才能按登录失效处理。续期不改变套餐，不调用模型，不启动登录窗口。

| 情况 | 自动处理 |
| --- | --- |
| 访问凭据还剩两分钟以内，或读取额度时收到 401 | 先核对账号和活动组织。对本机 Droid 依次取得刷新锁、写入锁后重读。若另一个进程刚完成续期，直接复用新登录 |
| Droid 的访问凭据没有 `client_id` | 使用 Droid 公开应用标识，向 WorkOS 提交表单。省略例行续期不需要的组织参数。保留已有的客户端标识，不从 `iss` 路径猜测 |
| 续期服务返回 `400 invalid_grant` | 释放锁，再检查 Droid 和基座加密仓。除立即重读外，依次等待 250、500、750 毫秒。只接纳同账号、同组织的替代凭据。已确认拒绝的同一份快照停止重放，后续轮询仍检查新登录 |
| 网络中断或临时服务故障 | 仍有效的访问凭据继续读额度。没有可用访问凭据时，短暂等待后重读并限次重试。限流等到下一轮。普通请求错误和新授权后的额度 401 均不触发重新登录 |
| 续期成功 | 本机账号原子写回 Droid 密文，其他账号只更新各自的基座加密仓。先保存再查额度。写回失败会重试，仍失败时仅在进程内保留加密快照，后续补存前核对旧版本，避免覆盖新登录 |
| 已保存的授权被拒，但有新的登录或另一路有效的本机读数 | 启动和打开界面时检查本机登录变化。登录快照只在核对身份后采用。若只读探测已确认用户和组织完全相同，直接显示可读周期，保留原账号、历史和选择，不合并其他组织 |
| 会话被撤销、过期，或已无可用的续期凭据 | 保留原账号，不生成零额度。收到 `invalid_grant` 无法单独断定是撤销、到期还是旧凭据已被轮换 |

[WorkOS 会话与重试规则](https://workos.com/docs/authkit/session-resilience) · [WorkOS CLI 授权](https://workos.com/docs/authkit/cli-auth) · [Magpie 的客户端和提前续期](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/factory/index.mjs#L15-L34) · [续期表单和并发读取](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/factory/index.mjs#L369-L451) · [延迟补存](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/factory/index.mjs#L2373-L2414) · [额度读取前的续期](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/factory/index.mjs#L2456-L2499) · [AI Bro 续期实现](../plugins/ai-subscriptions/internal/service/factory_session.go) · [Droid 加密与文件锁](../plugins/ai-subscriptions/internal/localsubs/factory_auth.go)

<a id="codex"></a>

### Codex

套餐决定窗口组合。核对时 Plus 与 Business Standard 有 5 小时和周额度，部分 Pro 档及 Business Premium 为周额度，Go 有月度额度。额度可与其他功能共享，重置操作也可能改变下一次恢复时间。API 组织另行记账。一条请求的消耗量因任务而异，不能把剩余百分比换成固定的消息数。[共享额度](https://help.openai.com/en/articles/20001625-understanding-chatgpt-and-codex-shared-usage-limits) · [重置规则](https://help.openai.com/en/articles/20001498-how-resets-work-in-codex) · [计费归属](https://help.openai.com/en/articles/9039756-managing-billing-for-chatgpt-and-the-api-platform)

[本机读取](../plugins/ai-subscriptions/internal/codex/reader.go)的 `account/rateLimits/read` 与 [CLI](../plugins/ai-subscriptions/internal/localsubs/cli_tools.go) 共用 `ProjectQuota`。按返回的实际时长识别 300 分钟、10,080 分钟或 28 至 31 天，分别显示 5H、周、月。不按 `primary` 或 `secondary` 的位置定周期。`remainingPercent` 与 `100 − usedPercent` 同时存在时要相符。逐窗读取 `resetsAt`，切换套餐后不沿用已消失周期的历史。只有月限额就只画月，额外积分、专用模型限制不进入通用额度。[Magpie 窗口](https://github.com/yetone/magpie/blob/2cf5f35ef09add4d86eb5d5bdf613897b12688be/internal/provider/codex_limits.go#L12-L43) · [额外积分](https://github.com/yetone/magpie/blob/2cf5f35ef09add4d86eb5d5bdf613897b12688be/internal/provider/codex_credits.go#L3-L20)

<a id="zcode"></a>

### ZCode、智谱 BigModel 与 Z.AI

ZCode 是客户端。先确定连接的供应商及个人、团队席位或体验套餐。国内 GLM Coding Plan 的 5 小时积分按消耗时间动态恢复，周积分从下单起每 7 天刷新。周重置卡也能恢复短额度。海外 Z.AI 单独核对。工具调用和 MCP 指标与编程用量分开。Start Plan 有有效期，不能当作每日续发的编程套餐。[客户端与体验套餐](https://zcode.z.ai/cn/docs/configuration) · [国内规则](https://docs.bigmodel.cn/cn/coding-plan/overview) · [重置卡](https://docs.bigmodel.cn/cn/coding-plan/faq) · [海外规则](https://docs.z.ai/devpack/faq)

[本机解析](../plugins/ai-subscriptions/internal/localsubs/tools.go)只把 `TOKENS_LIMIT`、`CREDIT_LIMIT` 作为模型窗口。`unit` 为 1、3、4、5、6 时依次对应分钟、小时、天、月、周，配合 `number` 判周期。团队小时限额可省略数量，此时按 5H 处理。未知单位、`TIME_LIMIT`、零分母均跳过。`usage` 是总量，优先使用可校验的 `remaining` 或 `currentValue`，只有已用百分比时取补数。重置时间读取 `nextResetTime`。Start Plan 只累计生效中的有效点数，优先 `remaining_units`，否则核对总量与已用。[Magpie 分窗](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/zcode/index.mjs#L615-L672) · [MCP 与零分母样例](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/zcode/usage.test.mjs#L99-L161)

<a id="minimax"></a>

### MiniMax Code / M Plan

套餐各模型共享周额度。Scale 仅受周限额约束。其他档也有仅扣周额度的模型。窗口从首次使用开始独立计时。5H 用尽时，有些模型仍可用。积分包另有有效期，不能把积分加到套餐百分比上。[国内套餐](https://platform.minimax.cn/docs/m-plan/intro) · [重置与积分包](https://platform.minimax.cn/docs/m-plan/faq) · [字段说明](https://platform.minimax.cn/docs/m-plan/usage-rules) · [国际套餐](https://platform.minimax.io/docs/m-plan/intro)

- [本机路径](../plugins/ai-subscriptions/internal/localsubs/minimax.go)与自加服务共用 [套餐解析](../plugins/ai-subscriptions/internal/reading/minimax.go)。优先读 `model_remains` 的 `general`，兼容旧文本模型响应。短窗和周窗分别读 `current_interval_*` 与 `current_weekly_*`，状态 2 表示用尽，3 表示无此限制。独立使用 `end_time`、`weekly_end_time`。个人工作区按对应 ID 核对会员权益，独立有效积分单列。
- [自加服务](../plugins/ai-subscriptions/internal/probe/quota.go)可识别 `/v1/token_plan/remains` 与同站 `/backend/account/token_plan/remains_percent`，复用已验证的路由。支持 `"8%"`、数值及旧版剩余比例。已用 20、总量 125 得到剩余 84%。显式总量优先，周加赠仅在总量缺失时按 `weekly_boost_permille` 处理。零分母、冲突读数不显示。仅有周额度也可用，多模型共享额度只计一次。[Magpie 按模型及状态处理](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/minimax/index.mjs#L750-L842) · [加赠样例](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/minimax/usage.test.mjs#L15-L74)

<a id="opencode"></a>

### OpenCode Go、Go Plus 与 Go Teams

OpenCode 能连接多家供应商。只有识别到 Go 服务才应用这套规则。Go 付费模型共用额度，Go Teams 按成员区分。5H 从第一次使用启动，周限额在周一 00:00 UTC 重置，月额度按账单周期重置。各模型可用金额是单一额度按不同费率折算的结果，不能叠加。套餐用尽后，是否改用工作区余额由服务侧设置决定。[Go 官方用量规则](https://opencode.ai/docs/console/go/) · [按量模型](https://opencode.ai/docs/console/models/)

[识别](../plugins/ai-subscriptions/internal/opencode/go.go)后走 [Go 解析](../plugins/ai-subscriptions/internal/probe/service.go)。`usage.rolling`、`weekly`、`monthly` 各自解析。`percent` 为已用，明确限流时剩余 0%。缺字段时跳过该周期，保留其他有效读数。已使用或已限流的窗口保留实际 `resetsAt`，不展示未使用时随查询时间漂移的重置点。对照 Magpie [按存在的窗口解析](https://github.com/yetone/magpie/blob/2cf5f35ef09add4d86eb5d5bdf613897b12688be/internal/provider/planquota.go#L299-L340)。

<a id="openkodo"></a>

### OpenKodo

套餐含月度额度，另有 5 小时和 7 天的消费上限。这两个窗口从套餐启动时计时。独立按量钱包可以绕开套餐的短周期限制。套餐剩余、按量余额、特定模型请求次数分别回答不同问题。[官方方案与窗口说明](https://openkodo.ai/pricing)

[当前解析](../plugins/ai-subscriptions/internal/probe/quota.go)通过 `parseOpenKodoQuota` 读取已识别服务的 `/api/plugin/usage`。下表中的比值都换算为剩余百分比。相同单位做比值时不必换算金额。

| 返回字段 | 读数 |
| --- | --- |
| `cost_5h_micros / credits_per_5h_micros` | 5H 已用比例，取补数 |
| `cost_7d_micros / credits_per_week_micros` | 周已用比例，取补数 |
| `credits_remaining_micros / credits_included_micros` | 包含量为正时取月剩余比例，直接使用 |
| 只有 `credits_remaining_micros`，套餐包含量缺失或为零 | 以 1,000,000 微单位折算 1 点。没有月额度分母，不标成钱或月百分比 |
| `model_window.used / limit`、`requests_5h / requests_limit_5h` | 探测器单独标识单位，只作解析兼容测试。服务层不存入本轮额度。3.5 旧缓存同样剔除，两端、状态、辅助功能、聚合、低额判断和重置时间都不能包含次数 |

消费上限和成本必须同时存在。已用 0 可以得到 100%，缺少成本则跳过该窗口。只用对应窗口明确返回的重置点，例如 `reset_5h_at`、`reset_7d_at`、`monthly_reset_at` 和 `model_window.reset_at`。[AI Bro 测试样本](../plugins/ai-subscriptions/internal/probe/quota_test.go)覆盖孤立读数与并存情形。OpenKodo 和 OpenCode Go 分别维护。

<a id="opendesign"></a>

### OpenDesign Cloud

先区分 Cloud 托管用量和自带 Key。套餐内 Coding Plan、会员赠额（文档也称 Top Model Credits）、API 钱包各自记账。Go 的 Coding Plan 有 5H 和 7 天窗口，Go Plus、Go Pro、Go Max 只有 7 天窗口。周窗口从订阅生效时起算。会员赠额按账期刷新，不跟随短窗口。可用的扣费来源取决于模型与账户权益，付费钱包不会因为套餐重置变成新的月额度。[官方计费说明](https://open-design.ai/help/billing/) · [窗口与适用模型](https://open-design.ai/help/faq/)

**仅调研。** Magpie 从 `codingPlan.windows` 区分 `usedCredits`、`limitCredits` 与 `resetsAt`，`balanceUsd` 独立读取。后续按套餐和适用对象决定展示。只收到金额时不生成套餐表盘。自带 Key 的费用归属所连供应商。[窗口换算](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/opendesign/index.mjs#L838-L883) · [套餐与余额](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/opendesign/index.mjs#L1608-L1629)

<a id="commandcode"></a>

### Command Code

月度套餐有内含额度，5H 与周上限限制其消耗速度。两个窗口各自从首次请求开始，分别在 5 小时、7 天后重置。买入的额外额度不受这两个上限约束，纯按量账号不套用订阅窗口。套餐变更可能重设窗口。[厂商限额与重置示例](https://commandcode.ai/docs/resources/usage-limits) · [套餐](https://commandcode.ai/pricing)

**仅调研。** Magpie 用 `windowLimits.fiveHour` 和 `windowLimits.weekly` 的用量、上限和 `resetAt` 计算窗口，另读 `monthlyCredits`、`purchasedCredits`、`freeCredits`。要看 `planId` 所代表的单位，不能把使用价值点数、美元和赠额直接相加。有套餐时优先给月内剩余和适用窗口，纯按量账户才以独立余额为主。[源码](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/commandcode/index.mjs#L631-L719) · [订阅及纯按量样例](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/commandcode/usage.test.mjs#L35-L84)

<a id="bigquery"></a>

### Google BigQuery

BigQuery 按处理的数据量或预留计算容量等方式计费。使用特定 Gemini 生成式 SQL 函数时，还有按项目、按项目下用户分别设置的每日输入及输出 token 配额。输入可含缓存，输出可含推理 token。限额对象、计费对象和 SQL 查询扫描量须分别记录。[计算计费](https://cloud.google.com/bigquery/pricing) · [生成式 AI 每日配额](https://docs.cloud.google.com/bigquery/docs/control-genai-costs)

**仅调研。** 当前无 BigQuery 专用读取。未来需要先确认项目、用户范围、指标、实际生效上限与同一日窗口的已用量。项目与单用户的额度不能相加。既不从月账单推算 token 剩余，也不假设本地午夜重置。BigModel 的 ZCode 数据不能用于此项。

<a id="claude"></a>

### Claude Code

Claude Code 与网页、桌面客户端共享同一账号的使用限制。有 5 小时限制的账号从首次消息起算。Verified Ultra 账号没有 5 小时限制，周重置点由账号决定。某些模型另有独立周限额，付费额外使用也是独立权益。[限制与周期](https://support.claude.com/en/articles/11647753-how-do-usage-and-length-limits-work) · [额外消费](https://support.claude.com/en/articles/12429409-manage-usage-credits-for-paid-claude-plans)

[本机解析](../plugins/ai-subscriptions/internal/localsubs/cli_tools.go)分别读取 `five_hour`、`seven_day` 和已识别的模型周窗口，按 `100 − utilization` 计算，逐项取 `resets_at`。Opus、Sonnet、Fable 分别标注，缺少某个模型的读数不影响账号额度。缺失、为 `null` 或不含有效用量的 `five_hour` 不画表盘。仅凭字段缺失不能认定套餐。`extra_usage` 不产生余额行。Anthropic API Key 与本机订阅分开处理。[Magpie 模型窗口归类](https://github.com/yetone/magpie/blob/2cf5f35ef09add4d86eb5d5bdf613897b12688be/internal/provider/claude_limits.go#L51-L92)

<a id="kimi"></a>

### Kimi Code

新套餐中有 Kimi Code 权益的档位使用滚动 5 小时限制，取消了周限额。旧套餐可同时有 5 小时和周额度，周额度按订阅起点每 7 天恢复。加油包另计。只看见 5H 是正常情况。[会员调整说明](https://www.kimi.com/en/help/membership/membership-update-rules) · [Kimi Code 权益](https://www.kimi.com/code/docs/en/kimi-code/membership.html)

[当前解析](../plugins/ai-subscriptions/internal/localsubs/cli_tools.go)按 `limits[].window` 的时长与单位判断周期，`detail` 使用实际 `limit` 及 `remaining` 或 `used`。新格式按 `usages` 的 `limit_5h`、`limit_7d`、`limit_month_code` 或 `limit_month_total` 读取 `used_ratio`，支持驼峰写法。月度优先 Code 范围。重置点支持 `resetTime`、`resetAt` 及其下划线形式。旧格式只有顶层 `usage` 且周期未知时保留总量，不能当作周额度。[Magpie Kimi 解析](https://github.com/yetone/magpie/blob/2cf5f35ef09add4d86eb5d5bdf613897b12688be/internal/provider/planquota.go#L705-L845)

<a id="copilot"></a>

### GitHub Copilot

个人套餐的 GitHub AI Credits 按自然月授予，未用额度不结转，每月 1 日 00:00 UTC 恢复。组织或企业在计费实体层共享额度，管理权限和预算可能限制个人实际使用。历史高级请求次数与新版 AI Credits 不能 1:1 换算。[个人计费](https://docs.github.com/en/copilot/concepts/billing-and-usage/individuals/billing) · [组织计费](https://docs.github.com/en/copilot/concepts/billing-and-usage/organizations-and-enterprises/billing)

[当前解析](../plugins/ai-subscriptions/internal/localsubs/cli_tools.go)优先 `quota_snapshots.premium_interactions`，其次 `chat`，另兼容旧版月度计数。用 `quota_remaining` 或 `remaining` 除以有效的 `entitlement`，允许小数。只有 `percent_remaining` 时直接使用。区分个人积分、高级请求、聊天和组织共享。不限量不画成 100%，组织共享且明确无可用额度时显示 0%。优先本项 `quota_reset_at`，其次取账户的实际重置日期。[Magpie 处理计费方式与共享账户](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/copilot/usage.mjs#L37-L94)

<a id="grok"></a>

### Grok Build

SuperGrok 的共享周额度可同时被聊天、Build 等功能消耗，重置日以账号用量页为准。不能把账号的全部变化归到本机 Build。[共享周额度](https://grok.com/help/usage-and-limits/how-do-supergroks-weekly-usage-limits-work)

[当前解析](../plugins/ai-subscriptions/internal/localsubs/tools.go)用 `100 − creditUsagePercent` 计算剩余。按 `currentPeriod.type` 识别日、周、月，重置点取该周期的 `end`。无法确定周期时不标周，不用 `billingPeriodEnd` 续费日替代恢复时间。按量消费上限不进入订阅卡。[Magpie 对照](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/grok/index.mjs#L1437-L1477) · [跨周期样例](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/grok/usage.test.mjs#L35-L72)

<a id="workbuddy"></a>

### WorkBuddy

国内版个人套餐、奖励、加量包和企业分配都可能有积分。不同来源有效期可能不同。以当前可用积分为主，付款价格、套餐到期日不能替代剩余量和刷新时间。国际版须按当地权益单独核对。[国内用量](https://www.workbuddy.cn/docs/workbuddy/Usage) · [套餐和加量包](https://www.workbuddy.cn/docs/workbuddy/Pricing)

[当前解析](../plugins/ai-subscriptions/internal/localsubs/tools.go)优先使用有效的 `Packages`，再查 `CreditGroups`，两套汇总只取一份。优先 `CycleRemainCapacity`，否则需要总量和已用同时存在。剔除过期包。没有可读个人汇总时才看企业个人席位的 `limitNum − credit`。不把组织总量配给个人，不合成共同的重置日。[Magpie 积分分组](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/workbuddy/index.mjs#L5796-L5840) · [国际版与加量包样例](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/workbuddy/usage.test.mjs#L50-L112)

<a id="api"></a>

### DeepSeek、OpenAI API 与兼容服务

| 情形 | 正确解释与当前边界 |
| --- | --- |
| DeepSeek 官方 API | `balance_infos` 分币种读取 `total_balance`，不再叠加充值和赠送。总额缺失时要求 `granted_balance`、`topped_up_balance` 都明确返回。`is_available` 只指服务状态。[官方字段](https://api-docs.deepseek.com/api/get-user-balance/) |
| OpenAI API | `credit_grants` 只采信实际可用额，使用返回的币种，官方金额无币种时按美元。接口不可读时省略金额，不从 API 消耗或 Codex 额度推算。[官方账单归属](https://help.openai.com/en/articles/9039756-managing-billing-for-chatgpt-and-the-api-platform) |
| New API | `/api/user/self` 的 [quota](https://github.com/QuantumNous/new-api/blob/0143253591179419b6a1a374ee8e350018dd6c66/controller/user.go#L507-L508) 是已[扣款](https://github.com/QuantumNous/new-api/blob/0143253591179419b6a1a374ee8e350018dd6c66/model/user.go#L1343-L1345)后的当前余额，不能再减 `used_quota`。有限 Key 读 [total_available](https://github.com/QuantumNous/new-api/blob/0143253591179419b6a1a374ee8e350018dd6c66/controller/token.go#L245-L272)。无限额 Key 的 0 不代表余额耗尽，只在明确给出 `user_quota.total_available` 时读账户余额，多把 Key 不叠加该钱包 |
| Sub2API 及兼容站点 | 独立处理 5H、日、周、月限制及各自的重置点。相同周期优先 `rate_limits`，缺少时再读 `subscription`。金额、点数、请求、tokens 保留原单位，未知单位不强标美元。仅有已用量或旧版缓存的已用 tokens 不进入余额区 |
| 官方 Anthropic、Gemini API | 当前服务探测路径不从此类 Key 读取订阅余额。第三方兼容站点按该站的额度接口判断。模型列表可读、模型可调用和额度可读分别验证 |

实现与样本见 [路由和字段解释](../plugins/ai-subscriptions/internal/probe/quota.go)、[兼容性测试](../plugins/ai-subscriptions/internal/probe/quota_test.go)。测试只用脱敏或合成样本，不用真实 Key 调用计费模型。

<a id="checks"></a>

## 回归用例

在插件仓库根目录运行 `scripts/test-plugin.sh ai-subscriptions`。下列测试使用合成输入，用于核对字段含义和界面输出。它们不代表已用真实付费账号验证每个套餐。

| 输入与场景 | 预期结果 | 已有测试 |
| --- | --- | --- |
| Factory 两组各三个周期，额外金额为 0 | 只有一张卡。Standard 为 100%、99%、86%，Core 为 100%、100%、63%。周和月重置时间跟随选中组 | [TestFactorySixWindowsAtPopoverWidth](../plugins/ai-subscriptions/internal/service/service_views_test.go) |
| 本机或已保存账号只有 Factory，周剩余 72%，额外金额为 0 或 37.58 美元 | 主窗和弹层各一张卡，均无「余额与积分」。悬停也不出现金额，原始读数不变 | [TestFactorySubscriptionDoesNotExposeExtraUsageBalance](../plugins/ai-subscriptions/internal/service/service_views_test.go) |
| 账号 A 只有额外余额，账号 B 有周期 | A 不遮挡 B，不出现空账号选项 | [TestExtraUsageAloneCannotDisplaceFactoryPlan](../plugins/ai-subscriptions/internal/service/service_views_test.go) |
| 切换额度组后切账号，旧动作到达或存储失败 | 切换只动视图，拒绝迟到的动作，失败不覆盖上次选择 | [TestPoolSwitchUsesStoredReadingsAndPersistsOnlyTheView](../plugins/ai-subscriptions/internal/service/service_views_test.go) |
| Codex 只有一个 10,080 分钟的 primary，已用 25%，另有积分 | 只显示周剩余 75% 和对应重置点 | [TestProjectQuotaWeeklyOnlyIsNotFiveHoursOrCredits](../plugins/ai-subscriptions/internal/codex/reader_test.go) |
| Claude、Grok 已用 25%，Copilot 已给剩余 25% | 前两者显示 75%，后者显示 25% | [TestLocalSubscriptionQuotaMeaning](../plugins/ai-subscriptions/internal/localsubs/localsubs_test.go) |
| Kimi 只给 5H，MiniMax 短周期无限制，ZCode 同时有工具限额，WorkBuddy 两套汇总重复 | 分别保留单个 5H、单周、模型周期和一份积分 | [TestLocalSubscriptionQuotaMeaning](../plugins/ai-subscriptions/internal/localsubs/localsubs_test.go) |
| OpenCode Go 与 OpenKodo 的两种响应 | 前者按已用百分比换算，后者分别核对消费窗口、计量单位及请求上限 | [Go 样本](../plugins/ai-subscriptions/internal/probe/service_test.go) · [OpenKodo 样本](../plugins/ai-subscriptions/internal/probe/quota_test.go) |
| 同一账户有两把 Key，或独立 Key 的币种、可读性不同 | 共享余额只计一次，缺读、混币种不拼合 | [共享测试](../plugins/ai-subscriptions/internal/service/scan_and_v2_test.go) · [单位和缺读测试](../plugins/ai-subscriptions/internal/service/engine_test.go) |

### 1.15.2–1.15.3 Factory 续期回归

| 场景 | 测试 |
| --- | --- |
| 缺少客户端标识、表单编码、错误分类 | [TestFactoryDroidPublicClientAndGrantErrors](../plugins/ai-subscriptions/internal/localsubs/factory_test.go) |
| 迟到的 401、不同用户与不同组织 | [TestFactoryRotationRefusesCrossAccountAndLate401](../plugins/ai-subscriptions/internal/localsubs/factory_test.go) |
| 手动刷新与后台续期并发、移除或换新后的迟到响应 | [TestFactoryConcurrentRenewalAndLateRemoval](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 本机及独立账号轮换、加密仓写回重试 | [TestFactoryDroidRenewalAndSaveRecovery](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 另一进程稍后才保存新登录 | [TestFactoryGrantSettlement](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 提前续期失败仍能使用有效登录 | [TestFactoryTransientFailureKeepsValidAccess](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 授权失效后停止重放，检测新登录 | [TestFactoryExpiredGrantRechecksLoginWithoutReplaying](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 网络暂时不可达、Droid 正在续期 | [TestFactoryTransientNetworkAndLockContention](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 缓存命中且本机重新授权 | [TestFactoryRecoveredFromCachedRejection](../plugins/ai-subscriptions/internal/service/factory_session_test.go) · [TestFactoryVisibleLoginChangeTriggersOneRecovery](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 已有有效的本机读数 | [TestFactoryLiveQuotaSupersedesRejectedDuplicate](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 客户端与快照一致性、同秒轮换 | [TestFactoryRejectionRequiresMatchingDroidAndVault](../plugins/ai-subscriptions/internal/service/factory_session_test.go) · [TestFactorySameExpiryVaultReplacement](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |
| 成功续期后额度接口仍拒绝 | [TestFactoryLimits401AfterRotationIsNotLogout](../plugins/ai-subscriptions/internal/service/factory_session_test.go) |

### 1.15.1 兼容性回归

| 服务 | 验收条件 | 测试入口 |
| --- | --- | --- |
| Factory | 同组别名去重，坏窗口不覆盖可用读数。续期、账户切换及失效各自可复现。 | [TestFactoryIndependentWindowsAndAliases](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) · [TestFactoryRefreshOAuthTokenAndIssuerAllowlist](../plugins/ai-subscriptions/internal/localsubs/factory_test.go) · [TestFactoryKeylessMultiAccountLifecycleRefreshAndSwitch](../plugins/ai-subscriptions/internal/service/factory_test.go) |
| Factory 组织与区域 | 全球、欧洲和未指定组织的账号并行读取，各自请求正确的站点和活动组织。 | [TestFactoryRegionAndActiveOrganization](../plugins/ai-subscriptions/internal/localsubs/factory_test.go) · [TestFactorySavedOrganizationAndRegionIsolation](../plugins/ai-subscriptions/internal/service/factory_test.go) |
| Codex | App 与 CLI 对单月、单周及混合格式结果一致。换套餐后旧周期消失。 | [TestCodexActualPeriodAndPrecision](../plugins/ai-subscriptions/internal/codex/reader_test.go) · [TestCodexCLIWindowsMatchNative](../plugins/ai-subscriptions/internal/localsubs/localsubs_test.go) · [TestCodexSnapshotDoesNotLeakWindows](../plugins/ai-subscriptions/internal/service/quota_compat_test.go) |
| ZCode | 时长单位、团队 5H、零分母及生效中的体验权益分开验证。 | [TestZCodeUnitsAndLiveBalances](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) |
| MiniMax Code | 带百分号、仅周窗、加赠、冲突读数及个人工作区，两个接口分别验证。 | [TestMiniMaxPlanReadingMatrix](../plugins/ai-subscriptions/internal/reading/values_test.go) · [TestMiniMaxCurrentPlanLocal](../plugins/ai-subscriptions/internal/localsubs/localsubs_test.go) · [TestMiniMaxPersonalWorkspaceMembership](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) · [TestMiniMaxPlanEndpointCompatibility](../plugins/ai-subscriptions/internal/probe/quota_test.go) |
| OpenCode Go | 只读存在的窗口，未用、缺读与已限流可区分。 | [TestOpenCodeGoPartialWindowsAndResets](../plugins/ai-subscriptions/internal/probe/quota_test.go) |
| OpenKodo | 缺成本时不报满额。原响应同时含次数和消费上限时只展示消费额度。 | [TestOpenKodoScopeAndCompleteness](../plugins/ai-subscriptions/internal/probe/quota_test.go) |
| Claude Code | 模型周限额逐项标记，额外消费不生成钱包。缺少 5H 时不补表盘。 | [TestClaudeWeeklyWithoutFiveHourWindow](../plugins/ai-subscriptions/internal/localsubs/claude_quota_periods_test.go) · [TestClaudeModelWindowsAndUnknownBilling](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) |
| Kimi Code | 计数、比例、旧总量及新套餐分别核对，单个短窗口不添周。 | [TestKimiCountedAndSharedWindows](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) |
| Copilot | 小数积分、组织共享与旧版计数按不同口径处理。 | [TestCopilotPersonalManagedAndLegacy](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) |
| Grok Build | 账期不同于重置周期，未知时不推测。 | [TestGrokNoInferredPeriodOrBillingReset](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) |
| WorkBuddy | 有效个人包与备用汇总不重复，组织只取席位。 | [TestWorkBuddyActivePackagesSeatAndSummary](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) |
| DeepSeek、OpenAI API | 完整总额与拆分余额择一，保留币种，不根据消耗推算。 | [TestBalancesAndUnitSemantics](../plugins/ai-subscriptions/internal/probe/quota_test.go) · [TestConsumptionAndUnverifiedBalancesAreNotSpendable](../plugins/ai-subscriptions/internal/probe/quota_test.go) |
| New API、Sub2API | 无限额 Key 只读明确的账户余额。不同周期不串用重置时间。 | [TestNewAPIUnlimitedKeysShareExplicitWallet](../plugins/ai-subscriptions/internal/service/quota_compat_test.go) · [TestSub2APIIndependentResetsAndPriority](../plugins/ai-subscriptions/internal/probe/quota_test.go) |
| Anthropic、Gemini 官方 API | 模型目录与订阅余额分开，官方 Key 不路由到第三方钱包。 | [TestGeminiAndAnthropicAreNotSubscriptionBalanceSources](../plugins/ai-subscriptions/internal/probe/quota_test.go) |
| 聚合与隐藏 | 同名窗口按适用范围拆分。无可用读数时仍能移除服务，菜单栏不出现占位行。 | [TestScopedAggregationAndResetProvenance](../plugins/ai-subscriptions/internal/service/quota_compat_test.go) · [TestOnlyRealBalancesGetBalanceRows](../plugins/ai-subscriptions/internal/service/quota_compat_test.go) · [TestLocalBadOrIncompleteMeasurements](../plugins/ai-subscriptions/internal/localsubs/compatibility_test.go) |
| 主窗和菜单栏 | 用合成 HTTP 响应走完解析、插件内部消息传输和双语文档生成，逐项比较周期和数值。另核对本机模型与共享标签。 | [TestSubscriptionAPIToMenuAndPage](../plugins/ai-subscriptions/internal/service/quota_compat_test.go) · [TestClientScopeReadouts](../plugins/ai-subscriptions/internal/service/quota_compat_test.go) |
| 五项读数 | 账号额度与模型或请求额度分组。每项都能直接读出，低额度只标记所在组。 | [TestFiveDialsAreGroupedByScope](../plugins/ai-subscriptions/internal/service/quota_compat_test.go) |
| 自动恢复 | 失败的 Key 不提供新余额和告警。共享额度仍能取另一把成功的 Key。旧读数不进入菜单栏，服务仍可移除。 | [TestActiveSubscriptionExcludesFailedCacheAndRecovers](../plugins/ai-subscriptions/internal/service/quota_compat_test.go) · [TestQuotaFreshnessIndependentOfLowBalanceAndModelStatus](../plugins/ai-subscriptions/internal/service/service_views_test.go) |

BigQuery、OpenDesign 和 Command Code 仍为调研项。专用适配前需用该产品的脱敏响应核对控制台，不计入已接入服务。

<a id="sources"></a>

## 来源与维护

服务条目中的官方说明用于确认套餐、计量和扣费规则。接口样本用于验证数值、单位、方向和重置点。AI Bro [本机读取清单](../plugins/ai-subscriptions/internal/localsubs/scanner.go)、[服务路由](../plugins/ai-subscriptions/internal/probe/quota.go)和 [展示实现](../plugins/ai-subscriptions/internal/service/service_views.go)决定这一版能做到什么。公开资料不能证明某个账号已开通某项权益。

本次交叉核对了 [Magpie 主仓库](https://github.com/yetone/magpie/blob/2cf5f35ef09add4d86eb5d5bdf613897b12688be/internal/provider/planquota.go) 和 [社区插件库](https://github.com/magpie-community/plugins/blob/020ecc61a5e47439c06957cbaba7ebad77ab86c6/packages/factory/index.mjs)。引用固定到主仓库 `2cf5f35ef09a` 与插件库 `020ecc61a5e4`。主仓库的[插件额度转换](https://github.com/yetone/magpie/blob/2cf5f35ef09add4d86eb5d5bdf613897b12688be/internal/provider/plugin_usage.go#L335-L422)区分余额、窗口、重置和适用范围。其路由还需判断某个模型能否继续使用。AI Bro 可以参考这些字段与测试，用户只需看到与当前订阅有关的读数。不能把路由策略、备用金额、调试字段直接搬进卡片。

新增或修改一家服务时，在本页补齐以下信息，并在对应解析或展示测试中加入能复现错误的最小样本。

- 产品、域名或客户端、地区、账号或组织、套餐和核对日期。
- 官方规则链接，读数出处，单位、分母、方向和适用模型。
- 哪个时刻启动窗口，如何恢复，怎样区分重置、续费和失效。
- 额外购买、免费赠额、共享额度的关系。哪项展示，哪项省略，理由是什么。
- 正常、零值、缺失、无限、跨周期和多账号样本。仅使用合成或脱敏数据。
