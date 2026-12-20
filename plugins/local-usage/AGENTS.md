# AI 用量

自动读取允许的本机计量元数据，保护旧版关闭意愿。只采集计量事实，不读正文。坏文件单独跳过，内部处理可恢复的错误。先按工具再按模型，菜单栏与主窗同一统计口径。

- 权限 `filesystem.localUsageLogs` 在本机增量读取已支持来源的计量数据，不扫描任意项目。
- 选项 `menuBarMetric` 默认 `"total"` 直接给出合计，保留已有显示选择。
- 回归 `bothSurfacesShareTheSelectedPeriodWithoutSourceControls` 3.5 兼容界面共享周期，不增加来源设置。主窗、弹层均按协商能力声明两级构成，工具和模型直接展开。旧版缺少能力时两处都省略新字段。周期命令与联动图使用一致的 ID 顺序，历史单日不高亮今天。
- 回归 `liveDayKeepsSharedModelsInTheirOwnToolAndLeavesFutureHoursEmpty` 共享同一模型的工具分别计量，缓存读取属于输入子集，未来时段不可伪造成零。
- 回归 `weeksClipBothBoundariesWithoutLosingTotalsAndSelectedMetrics` 跨周边界截取后总量与选中指标可对账。
- 回归 `fullPeriodPopoverShowsYesterdayCodexAlongsideTodayAndTrimsFutureHours` 旧协议周视图不遗漏昨日来源，不填未来小时。
- 回归 `testDSHCompressedHistoryIsLocalBoundedAndIndependentOfBrokenFiles` 坏压缩记录不能阻断其他可用计量。
- 回归 `testAllTimeRollsForwardWithoutLosingOrDuplicatingBuckets` 增量滚动时不重复或丢失历史桶。

- 回归 `testSameLengthRewriteAwayFromTheTailReconcilesAndKeepsPartialLines` 发现、回放和计量核对文件身份与变更时间。等长改写应重算，追加半行只在闭合后入账，重启结果一致。
- 回归 `testInvalidCalendarTimestampsCannotFallThroughToANormalizedDay` 日期、时区和尾部都须完整合法。不能把日期错误的记录归到另一天。

- 回归 `testReadDescriptorLosesAuthorityWhenPathIsReplaced` 读取前后的路径和已经打开的句柄须指向同一文件版本，变化时仅重试该文件。
- 回归 `testSpeedOwnershipAndInvalidReplaysKeepTheLastVerifiedSample` 速度样本归属随文件重放核对，完整且可信的重放才能删除最后一个来源，速度单独变化也须刷新读数。
- 回归 `testZCodeSpeedCheckpointCannotAdvancePastAnAbortedCommit` zCode 的完成时间与速度样本必须同时提交。事务失败后重试仍要覆盖回看窗口外的未提交记录。

- 回归 `testLateDashboardReadsNeverRewindMenuOrRetagHeatmapWithNewerRevision` 同一次读取的统计和修订号必须来自同一份数据库快照。切换周期、采集或退出后旧异步结果不得回写。

- 打包回归 `scripts/lib/verify_runtime.py` 验证未知及缺失的操作标识返回 `-32602`。非法日期、工具或动作不能改写当前统计范围。

- 回归 `localHourLedgerUsesTheSameCutoffAndLeavesMissingHoursUnknown` 3.6 的弹层和尾标固定本地今天，只在主窗切周期。每小时只有一柱，截止时刻不计入，空时段、仅有请求和未来状态分别表达。最早记录限定可选日期和等价周期。原周期联动测试保留在 3.5 协议兼容层。
- 回归 `emptyLocalDayOmitsUnavailableRequestHelpOnBothSurfaces` 首装或当天无请求时省略请求明细。空字符串会令基座拒绝整块用量面板，主窗、菜单栏和双语都要验收。

- 回归 `noReadingAndARecordedZeroHaveDistinctMenuLabels` 状态栏紧凑、标准、详细和悬停读数都区分无记录与有请求但零用量。
