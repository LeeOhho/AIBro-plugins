# AI 环境

监控只呈现真实测量。清理、常亮、更新和电源控制要验证对象身份与恢复。测试使用替身，禁止实际删除用户缓存或操作显示器。

- 权限 `system.telemetry` 只读设备负载、存储、网络和电源等状态。
- 权限 `network.aiSoftwareUpdates` 从相应官方来源获取已装软件的更新信息或授权的包。
- 权限 `system.maintenance` 只对当前确认的目标执行维护操作。
- 权限 `host.notifications` 由基座报告需要干预的设备异常。
- 选项 `silentAutoUpdate` 默认 `false` 后台安装需要用户意愿。
- 选项 `menuBarMetric` 默认 `"network"` 直接提供网络读数，保留原有选择。
- 回归 `usesMeasuredValuesAndSeparatesReviewFromCleanup` 仅展示真实读数，检查与清理必须分开。工具图标、更新动作和清理前显示的容量两端一致。
- 回归 `buildCacheConfirmationIsScopedAndFresh` 过期确认不能删除扫描后变化的文件。
- 回归 `optimizationCoordinatorFailsClosed` 状态检查失败时停止有副作用的优化。
- 回归 `powerMenuBarMetricRendering` 电源读数遵守菜单栏显示口径。
- 回归 `menuBarDedupeQuantizesGaugeAndSyncsLocale` 相同读数不重复刷新，语言变化仍要同步。

- 回归 `environmentUpdatesRequireReadback` 命令返回成功后必须按同一来源复读版本，未达到目标不计成功。
- 回归 `environmentLocalVersionProbes` 工具版本只读本机实装结果，失败与依赖声明不能填充实装版本。
- 回归 `atomicReplaceProtectsChangedTargets` 复查目标身份、签名、版本与运行状态，无法证明已退出就不交换。
- 回归 `updateEligibilityUsesExactPackage` 自动更新用完整包名，二进制别名只能用于分组。
- 回归 `boundedCommandPreservesCompleteness` 超时、管道残留、输出截断都不能充当完整结果。
- 回归 `cachePlanRequiresUnchangedIdentity` 仅可清理确认时的原件，等长改写和下级变化都要失效。
- 回归 `externalDisplayPartialRecovery` 断开前记录恢复目标，部分成功时保留未恢复的显示器。
- 回归 `ignoredStorageIsTransactional` 忽略列表只在原子写入成功后生效，隔离数据目录。
- 回归 `ollamaTelemetryRequiresMeasuredMemory` 负数或布尔值不能当作字节数。
- 回归 `modelReleaseRequiresFreshInventory` 只释放仍在运行的模型，重新读取成功且不再驻留才计成功。
- 回归 `environmentRejectsAmbiguousSources` 更新地址只接受外部 HTTPS 域名，拒绝本机别名和用户信息。

- 打包回归 `scripts/lib/verify_runtime.py` 验证未知及缺失的操作标识返回 `-32602`。退役命令不能触发刷新、清理或优化。旧标签仍可定位到系统页。

- 回归 `retiredActionsAndStaleConfirmationsCannotRun` 对退役命令明确返回拒绝，页面仍能读取，过期的释放请求不执行。
- `usesMeasuredValuesAndSeparatesReviewFromCleanup` 校验两端读数顺序和小环，风扇无已知上限时不显示百分比。只向声明 `ui.instrument.threeColumns` 的基座返回三列表格。
- 高占用应用先按进程全名匹配图标，再按类别匹配。用 Xcode 和 Codex 覆盖两者都含 code 的情况。

- 回归 `eachMetricChoosesItsOwnLeaders` 两端按同一完整候选各取前五并声明对应的降序列。压力变化不改选择，可用空间环与数值同向。

- 回归 `distinctApplicationPathsCannotStealTheTopSpot` 按最外层应用包路径合并，嵌套辅助进程归入原应用。同名异路径的应用和行标识分开，不外显路径。
