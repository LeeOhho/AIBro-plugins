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
