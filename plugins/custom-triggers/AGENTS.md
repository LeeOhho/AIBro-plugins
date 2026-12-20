# 自定义触发

运行、暂停、停止和移除分别验证。保留用户写入的脚本与原条件。测试只能运行明确创建的隔离夹具。

- 权限 `process.userScripts` 只执行用户选定的操作，不能扩大为任意后台任务。
- 权限 `host.notifications` 由基座发出有用的执行结果。
- 选项 `notifyMode` 默认 `"failuresOnly"` 正常完成保持安静。
- 回归 `controlsPreserveSchedulesAndConfirmation` 调整控件不能改变原定计划和必要确认。仅在有真实成功记录时标记完成。弹层略去往日成功状态，但保留需要处理的失败和必要运行确认。
- 回归 `pauseAndManualConfigurationStayDistinctAndUnpinnedRunCanStop` 暂停与手动运行分别保留，未固定的执行也能停止。
- 回归 `runningIsAStatusAndNotACommand` 执行中状态不能误作可再次执行的动作。

- 回归 `testTimedActionRequiresDurableSlotAndRetriesOnlyOnce` 先持久化触发记录与单次计划状态，失败不启动。仅在原有有效期内重试。
- 回归 `testUnwritableTriggerChangesAndUnknownVersionsNeverReplaceOriginal` 编辑或暂停写入失败要撤回，不能执行或覆盖未知版本计划。
- 回归 `testScriptOutputOmitsCredentialLinesBeforeTruncation` 输出先剔除带凭据字段的行。自动通知和运行日志只发结果，不附脚本输出。

- 打包回归 `scripts/lib/verify_runtime.py` 验证未知及缺失的操作标识返回 `-32602`。未知操作不能变成执行、暂停或停止指令。

- 回归 `testStopConsentRejectsReplayedOrForeignRevisions` 停用和卸载只能暂停用户确认的那组计划。确认过期、对象变化、已消费都拒绝，恢复插件不恢复自动执行。

- 回归 `coverageConflictsIncludeEnableAndUndoButKeepPausedAndDistinctTargets` 新建、编辑、恢复与撤销共同校验生效计划的目标、参数、日期交集和时刻，暂停计划不占时段。
- 回归 `stopIsOneRequestForThatRunAndLateReceiptsCannotRewriteIt` 运行与重试要确认当前目标。停止以执行 ID 为准，收到回执前不显示已停止。
- 回归 `stopWaitsForSpawnedChildEvenAfterGroupLeaderExits` 父进程先退出时仍需收回同组子进程，等待超时不得报告已停止。
- 回归 `expiredOneShotAndChangedTargetsCannotReuseConsentOrOldResults` 过期单次任务只恢复配置，不补跑。旧确认不能批准新目标。命令和参数不作为展示名称。
- 回归 `createOnlyFromAnEmptyMenuOrAWindowWithSpace` 空菜单去主窗创建。已达 32 条只留已有操作。修改后仍暂停的定时要显示真实状态。

- 回归 `mainOnlyTriggersAreActionableInMenuOnlyWhileRunning` 主窗专属任务只在执行中给弹层停止入口，防止隐藏操作重新出现在快捷列表。
