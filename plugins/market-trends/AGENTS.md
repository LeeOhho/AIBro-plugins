# 投资趋势

按单条报价的来源时刻、时区和市场状态显示。刷新和重新渲染不能伪造行情时间。以固定交易日历和报价测试，避免依赖实时行情。

- 权限 `network.publicMarketData` 仅读取公开报价，不携带账户或交易凭据。
- 选项 `menuBarSymbol` 默认 `"xau"` 为首次启动提供直接可见的品种。
- 选项 `colorConvention` 默认 `"redUp"` 涨跌方向与已有配色习惯一致。
- 回归 `priceDirectionNeverUsesTheInterfaceAccent` 报价、涨跌幅、曲线和光标统一服从涨跌习惯，切换界面强调色不改变行情语义。
- 回归 `menuTimesFollowQuotesNotRenders` 菜单栏显示报价时间，不能用重绘时间代替。
- 回归 `missingQuotesStayDistinctFromEmptyChartsAndRealZeroChange` 缺失、空图和真实零涨跌必须能区分。
- 回归 `closedMarketsDoNotOversleepOpening` 休市降频不漏开盘。

- 回归 `failedMarketWritesRollbackEveryUserChoiceAndAllowRetry` 落盘失败时撤回全部关联选择，恢复写入后允许重试。
- 回归 `malformedAndFutureMarketStateSurviveRefreshAndShutdown` 损坏或未知版本的自选文件不可被后台报价冲掉。
- 回归 `cachedMarketDataRejectsLateMislabeledAndRemovedSamples` 只让同一品种、仍在跟踪且时间不倒退的报价和走势更新缓存。

- 打包回归 `scripts/lib/verify_runtime.py` 验证未知及缺失的操作标识返回 `-32602`。未知指令不能重新安排轮询或返回更新成功。

- 回归 `timelineKeepsQuoteAndSampleIndependentAcrossSessions` 3.6 菜单和主窗沿用各自来源时间。未知报价和昨收不从曲线推算。横轴跨零点保序，缺样、午休后首点断线。
- 回归 `periodUsesObservedFirstPriceAndKeepsVisibleExtremes` 多日首个实测值是变化基准。没有跨日数据不放区间选项。降采样保留端点、极值及断档。
- 回归 `goldUsesOnlyExactInstrumentWithoutAnchoringBarsToLivePrice` AU9999 不得套用 AU0 期货或随报价平移。XAU 日线收盘保持原值，错误来源的旧缓存不再投影。
- 回归 `chartRemovalUsesNeighbourAndUndoRestoresPositionAndSelection` 只移出当前标的，优先选后一项，撤销恢复原位和选中项。

- 回归 `cachedQuoteKeepsItsAcquisitionTimeOnBothSurfaces` 最新价与主涨幅必须可用同一基准复算。曲线点保留自己的时间、价格与涨幅，沿用缓存要给出日期与时间。
