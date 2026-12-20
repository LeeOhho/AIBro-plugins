# AI 订阅

按 [服务规则](../../docs/ai-subscriptions.md) 分辨订阅窗口、余额、积分。缺失不能当作零。Factory 在同一卡片切换账户，自动续期先核对组织和区域。失效、断网和过期响应不得删掉已保存服务。

- 权限 `local.codexRuntime` 只读已有登录状态。用户主动导入时才发现可选地址和 Key。
- 权限 `system.keychainImport` 明确点击后由基座按白名单代读，不自行操作钥匙串。
- 权限 `network.userConfiguredOrigins` 只访问对应服务核对额度，避免凭据跨来源发送。
- 权限 `secrets.pluginVault` 令牌与 Key 只由基座加密保存。
- 权限 `storage.pluginKV` 只保存非敏感服务配置和选择状态。
- 权限 `migration.legacyApiProviders` 受控继承旧配置，重复升级不重复创建。
- 选项 `enableLocalAutoDetect` 默认 `true` 识别已有订阅。自定义服务的发现、选择和联网查询分开。
- 回归 `internal/service.TestExplicitLocalImportIsOfflineUntilChosen` 本机导入由用户触发，选择前不联网。
- 回归 `internal/service.TestSavedAccountSurvivesMissingReading` 缺读数仍保留账户。
- 回归 `internal/service.TestFactorySavedOrganizationAndRegionIsolation` 组织和区域必须匹配，防止错误续期。
- 回归 `internal/localsubs.TestClaudeWeeklyWithoutFiveHourWindow` 没有短窗口时保留真实周额度。额度周期文件避免 `_windows_test.go` 后缀，Go 会限于 Windows 执行。
- 回归 `internal/localsubs.TestFactoryRotationRefusesCrossAccountAndLate401` 迟到的 401 和其他账号的令牌不能覆盖当前会话。
- 回归 `internal/localsubs.TestFactoryAbsentAndDeniedAreNotZero` 缺失或拒绝访问时不生成零余额。

- 回归 `internal/service.TestRejectUnsafeSubscriptionState` 跳过未知版本或身份冲突的存档，避免后台自动保存覆盖原文件。
- 回归 `internal/hostrpc.TestIncompleteVaultOrStorageResponseIsNotSuccess` 空应答不能证明凭据缺失或写入成功。
- 回归 `internal/service.TestFactoryMigrationCommitsBeforeCleanup` 旧版迁移先提交新记录与清理标记，重开后只清理已移交的旧凭据。
- 回归 `internal/service.TestLegacyMigrationOnlyMarksDurableImports` 迁移中断允许重试，原凭据保留。
- 回归 `internal/service.TestQuotaIgnoresLateAndUnmeasuredResults` 同一服务只采纳最新有效响应。旧余额不计作当前。
- 回归 `internal/service.TestVaultDelayCannotReverseRefreshOrder` 在读取凭据前确定刷新顺序，避免迟到的旧凭据触发新查询。
- 回归 `internal/service.TestLocalSubscriptionLatestRequestWinsPerTool` 单项和批量刷新按工具独立判断先后。
- 回归 `internal/service.TestShutdownDoesNotRecreatePendingImport` 关闭后丢弃扫描结果和待执行的采集。
- 回归 `internal/service.TestLegacyDeleteDoesNotOrphanCredentials` 旧版删除必须验证目标、操作和保存结果。
- 回归 `internal/service.TestLegacyEditsNeverPublishFailedWrites` 旧表单保存失败时，内存和凭据仍与磁盘一致。
- 回归 `internal/service.TestCatalogCacheCannotBlockServicePersistence` 服务配置超过单值限制时先去掉可重建的模型目录，不裁剪用户选择。
- 回归 `internal/service.TestLegacyScanRequiresCurrentExplicitSelection` 旧版按地址导入也只在有效提交后查询所选地址。重新扫描使旧操作失效。
- 回归 `internal/localsubs.TestRejectPartialLocalInput` 本机配置按文件身份、长度和修改时间核对，超限响应整份丢弃。
- 回归 `internal/probe.TestRejectAmbiguousOrSensitiveResponses` 不接受尾随内容、失败响应或含本次 Key 的模型名。
- 回归 `internal/probe.TestNumericQuotaInputsMatchLocalReaders` 金额和用量只读十进制，检查嵌套失败标志。
- 回归 `internal/codex.TestRejectPartialCodexReply` 每行只接受一份完整的 Codex 消息。
- 回归 `internal/codex.TestCodexReaderStopsAtMessageLimit` 消费者提前返回也要回收读取任务。

- 回归 `internal/service.TestMenuBarAggregatesMultiKeyProviderAndCyclesByProvider` 启动就绪时首次推送仍可能并发。测试与正式展示都要在锁内读取聚合状态和焦点，不依赖调度顺序。

- 打包回归 `scripts/lib/verify_runtime.py` 验证未知及缺失的操作标识返回 `-32602`。旧动作不能清掉当前导入反馈或改变账号。

- 回归 `internal/service.TestRejectedActionPreservesBannerAndDoesNotEchoPayload` 新旧布局都要拒绝未知或畸形请求，保留正在显示的反馈。
- 回归 `internal/service.TestPushDeduplicationAndScanPageOnlyCoalescing` 初始数据可用时，首次全局刷新可能尚未完成。采集扫描刷新范围前须等待首次推送完成，不能放宽仅刷新主窗的要求。

- 回归 `internal/service.TestVisibleWindowsKeepTheirOwnReadingAndDeadline` OpenKodo 的消费窗口只看额度。模型次数和请求次数在接入、旧缓存、读屏、聚合及告警一并剔除。
- 回归 `internal/service.TestServicePoolsAndSpecializedWindowsStayIdentifiable` 模型专项不代替公共额度，独立总和与共享账号不能混用。
- 回归 `internal/service.TestPickerIsBoundToCurrentVisit` 主窗离开即清除对应轮次候选，不影响新一轮。失败只归属所选行。
- 回归 `internal/service.TestServiceRemovalRequiresTheShownKeyCount` 旧按钮不移除后来增加的 Key，撤销要还原位置与凭据。
- 回归 `internal/service.TestPeriodStalenessIsPerAccountWithoutMutatingOriginal` 每账户读数独立到期，过滤副本不能改写原始快照。

- 回归 `internal/service.TestExpiredPeriodIsNotCoveredByFreshGlobalRefresh` 全局刷新不能续期单个失效的额度窗口。复用排队的定时投递，避免同一次启动重复请求。
- 回归 `internal/service.TestRenderRechecksOnlyTheExpiredAccountOnce` 多个窗口到期只读所属账号一次，不调用模型，不推进全局检查时间。
- 回归 `internal/service.TestExpiredReadingsStayScopedDuringActivity` 在途请求、退避和限定刷新间隔必须跨界面重绘生效，不能复活过期会话或旧次数项。
- 回归 `internal/service.TestFreshReadingCanReachAnotherResetBeforeTheNextTick` 同一账号的短周期和周额度可能紧邻重置。成功补查后释放该次去重记录，不依赖中间恰好发生重绘。
