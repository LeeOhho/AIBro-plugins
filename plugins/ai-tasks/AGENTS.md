# AI 任务

只读显示会话状态，按生命周期移除结束的任务。关注状态由后台事实驱动，不能要求打开主窗刷新。测试只用隔离会话样本。

- 权限 `process.aiSessions` 识别相关进程与会话的必要元数据，避免读取无关输入。
- 回归 `menuAndPanelUseSameTaskNames` 菜单栏和主窗对同一任务用同一名称。
- 回归 `sessionInstrumentsRespectSelectionAndLifetime` 切换与结束后不沿用旧会话读数。待确认和错误信息标明原工具，同行不重复。两个界面都只展示互斥状态与可核实耗时。
- 回归 `backgroundAttentionBadgeFollowsSessionWithoutPageRefresh` 需要关注时直接更新菜单栏。

- 回归 `taskMetadataExcludesPayloadsAndInvalidClocks` 先筛候选，识别只保留必要标志。不得缓存命令行、提示词或完整路径；拒绝格式损坏和溢出的时长。
- 回归 `taskSamplingHasNoCrossSessionHistoryOrSyntheticSteps` 复用 PID、切换项目或计数回退时重置驻留计时。首次看到计数只能作为基线。
- 回归 `indexedProgressBelongsToOneToolAndOneTurn` 工具和轮次共同限定会话，新观察本身不能激活历史任务。
- 回归 `stoppedTaskServerDiscardsLateCollection` 关闭后返回的采集结果不能再投递。
- 回归 `orphanShmDoesNotCreateOrChangeAnExternalDatabaseSidecar` 孤立的共享内存文件不能被当作活跃日志，不能创建或改写外部数据库的伴随文件。

- 打包回归 `scripts/lib/verify_runtime.py` 验证未知及缺失的操作标识返回 `-32602`。无效筛选不能触发任务扫描。

- 回归 `openingTasksFromMenuOverridesOnlyThePreviousWindowFilter` 菜单只读全量，点打开才清主窗筛选。计数、提示和列表共用已去重的轮次。移除没有共同量纲的波形后不再缓存行活动，继续用进程连续性测试防止计数重用。
- 回归 `terminalTurnElapsedCannotGrowWhenMetadataIsTouched` 已结束轮次按完成时刻冻结。后续元数据写入不能使失败复活，标题不显示路径或命令。
- 回归 `taskOrderRangeAndStableTurnIdentity` 顶部数量先去重再按状态合计，128 行上限必须给出所见范围。不同轮次不能借用同一进程号充当身份。

- 回归 `absentTurnIsNotProofOfCompletion` 进程或索引短暂缺失不能推断完成。仅保留来源确认的结束状态，重复读取不延长提示。
