# 工作助手

当日工时、亮屏、敲击和计划状态从弹层直读。月报和 Wi-Fi 规则留在主窗。补卡只填可补空位，数量为零时隐藏，直接执行且能撤销。用模拟时钟、网络和临时档案验证。

- 权限 `system.telemetry` 依据亮屏和锁定记录计算真实在司时段。
- 权限 `system.wifiSSID` 在用户指定办公网络时区分在司与其他地点。
- 权限 `system.networkControl` 只执行明确设定的 Wi-Fi 操作。
- 权限 `system.privilegedHelper` 常规切换受限时由基座按需处理已授权动作。
- 权限 `host.notifications` 断网前由基座提醒，给用户干预机会。
- 选项 `disconnectAlert` 默认 `"warnAndNotify"` 让计划断网前有机会延后。
- 回归 `calendarIsSundayFirstAndKeysDoNotRecoverPausedCounts` 当日四项读数同源。格内时长使用已记录或正在计时的实际工时，不把亮屏、缺卡或未来日期当成已工作。分时敲击紧随当日读数。键盘页只从实测分时值标峰值，跨日、刚启动或只有日累计时不得补造柱子。
- 回归 `directFillActions` 日历、菜单栏和月报按当前月份显示补卡数，双语入口直接执行并提供撤销。
- 回归 `attendanceChangesFailClosed` 写入失败保留原记录，撤销不能覆盖后续人工修改。
- 回归 `oneClickAutoFillAndUndo` 跳过周末、已有手工记录和不可补的日期，撤销仅回退本次补卡。
- 回归 `menuHourlyKeysShowOnlyMeasuredSlotsAndNeverInventAStartupOrNextDaySample` 当日敲击按已采样小时展示，跨日不能伪造或带入旧值。
- 回归 `switchDescribesActualWiFiPlan` 开关文案与实际计划动作方向一致。
- 回归 `legacyWifiScheduleMigration` 旧计划重复迁移不得丢失或重复。

- 回归 `wifiMigrationRetriesAfterReadFailureAndDeduplicatesRules` 旧规则读取失败不得写成迁移完成。重启后按 ID 去重，保留原始文件和暂停意愿。
- 回归 `futureAttendanceLedgerIsNotRewrittenOrArmed` 未知账本不能被采样覆盖，也不能据此启动计划。
- 回归 `unwritableAttendanceStateMustNotSwitchWifiOrLoseRetry` 无法保存本次计划时不切换硬件。恢复后仅在有效时间内重试。
- 回归 `interruptedWifiSlotIsRecoveredWithoutReplayingTheSwitch` 硬件调用前只记录到期事件编号和时刻。重启去重，不能凭此推断执行成功。
- 回归 `v230Host320PrivilegedHelperFlowAndBilingualGuidance` 切换 Wi-Fi 后必须核对接口和电源读数，命令回执不能代替硬件状态。

- 回归 `oldActionsCannotAcknowledgeAnUnwrittenPunchOrSchedule` 旧宿主的打卡、Wi-Fi 计划和网络偏好同样须先写盘。失败回滚内存与撤销入口，不能被下一次采样顺带保存。

- 回归 `wifiCommandDrainsLongOutputAndStopsOnTimeoutOrOverflow` 同时排空命令输出与错误，限时限量。部分读数不能作为电源状态。测试仅用无副作用的替身命令。

- 打包回归 `scripts/lib/verify_runtime.py` 验证未知及缺失的操作标识返回 `-32602`。无效操作不能被当作打卡或日程已保存。
- 近期考勤只给已结算的行使用绿色勾。未打卡和缺卡保持各自状态，避免将记录误读成已结算。
