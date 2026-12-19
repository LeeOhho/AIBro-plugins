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
