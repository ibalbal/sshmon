# P2-02b-1a 返工 2 复审

## 最终裁定：**REJECT**

**暂不可合入，不可冻结 Connection 接口。**

按上次复审第三节的原始编号，8 项阻断中 **2 项闭合、6 项未闭合**。恢复触发风险已闭合。另外发现 3 项本轮引入的正确性或数据交付阻断。

本次全程只读，未修改任何文件，未重新执行构建或测试。以下结论来自源码、测试时序与已有验收证据的交叉核查。竞态反例属于静态审查结论，未通过新增测试实际复现。

### 审查基准

| 项目 | 核实结果 |
|---|---|
| Worktree | `/Users/y/data/ios/sshmon-wt/p2-02b1a` |
| 分支及 HEAD | `refactor/p2-02b1a`，`3d456fd` |
| 契约 | §2 阻断修复补定及协议名称冻结与主工作区一致，文件其他差异属于渲染规格 |
| 未暂存源码 SHA-256 | `ef8bae3f…22942f`，与两轨门禁一致 |
| 未跟踪源码 | 48 个，SHA-256 `2bdd8ccb…f5d817`，与两轨门禁一致 |
| direct | **PASS** |
| MAS | **FAIL**，唯一失败与 P2-10 既有基线一致 |

下文使用路径缩写。

- `C/` = `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`
- `T/` = `Packages/SSHMonKit/Tests/SSHMonCoreTests/`
- `G/` = `mesh/connsvc/`
- `H/` = `mesh/ptyhost/`
- `E/` = `docs/refactor/phase-2-evidence/`

---

# 一、8 项阻断及恢复触发逐项复审

| 编号 | 原阻断 | 裁定 | 主要依据 |
|---|---|---|---|
| P0-1 | ACK 早于 `.shellReplaced` 交付 | **闭合** | L2 实际消费通知、代次冻结、ACK 串行化已落实 |
| P0-2 | 无旧 pending 时交接屏障失效 | **闭合** | 每个新 handle 默认未放行，空队列、旧输入丢弃、Q44 均覆盖 |
| P0-3 | 输入等待期间获得权限后发送原无权输入 | **未闭合** | 同 handle 等待已修复，跨 handle 接管可丢失权限失效历史 |
| P0-4 | 跨 handle 续接丢失 observer 意图 | **未闭合** | 不同逻辑附着移交控制权时复用了原租约 |
| P0-5 | 关闭传输错误被报告为正常结束 | **未闭合** | Swift 裸 EOF、超时已修复，SSHCore 仍可把未确认退出转换为 Exit |
| P0-6 | 关闭拒绝在换链或拒绝洪峰下丢失 | **未闭合** | 新旧请求交界存在吞请求竞态，恢复窗口内仍可提前淘汰裁定 |
| P1-1 | 超大控制事件截断计费 | **未闭合** | 普通控制事件已修复，错误终态绕过派生事件成本校验 |
| P1-2 | 升级终态清空 L1 | **未闭合** | attached 已修复，opening 交接期间仍可丢失已接纳的新 L1 |
| R | 恢复触发被状态洪峰覆盖 | **闭合** | 有损合并前同步锁存，确定性测试成立 |

编号沿用上次复审第三节。结果文件把关闭两项合并，并将协议能力登记单列，本文不因此改变原阻断的验收口径。

## P0-1　ACK 早于交付 —— 闭合

关键调用链已经符合补定 1、2。

| 环节 | 源码 |
|---|---|
| 收到换代立即冻结并处置旧输入 | `C/AirTTYPTYActivity.swift:385–400,419–434` |
| 入队与实际消费分别处理 | `C/AirTTYStreamBuffer.swift:131–145,155–177` |
| L2 消费后通知对应 handle 和代次 | `C/AirTTYTerminalAttachment.swift:379–391` |
| ACK FIFO、身份校验、取消 | `C/AirTTYPTYHandshake.swift:13–55` |
| ACK 写入任务 | `C/AirTTYClientPTY.swift:442–456` |
| P1 在 L1 接纳后确认 | `C/AirTTYClientPTY.swift:263–273,303–313` |
| Go 输入快照后的等待钩子 | `G/stream_pty_peer_state.go:124–139,285–298` |

对应测试：

- `T/AirTTYPTYInputSafetyTests.swift:16–89`  
  `testShellReplacedAckDeferredUntilL2ConsumerDequeuesAndRejectsFrozenWrites`
- `:94–171`  
  `testConsecutiveShellReplacementsG1ToG2ToG3OldG2AckCannotReleaseG3`
- `:178–239`  
  `testShellReplacedAckWriteFailurePropagatesWriteFailureWithoutRetractingEvent`
- `:442–465`  
  `testDeliveryGateBindsToClientInstanceIDPreservesFIFOAndRejectsLateAfterCancel`
- `G/stream_pty_peer_host_test.go:144–292`  
  `TestPeerPTYRealHostG1ToG2MigrationBlocksStaleInputUntilAck`
- `G/stream_pty_peer_migration_test.go:180–186,225–241`  
  `TestPeerPTYCrossGenerationMigrationDropsOldInputAndAttributesAckAndClose`

**上次指出的 Go 假屏障已修复。** 真实宿主测试在第 258 行等待 bridge 内部钩子，第 259 行核对快照 G1，第 263 行才换代，第 267 行才放行 leg 2。

## P0-2　无旧 pending 时交接屏障 —— 闭合

`C/AirTTYPTYActivity.swift:43,118–129` 已使所有新 handle 从 `.unreleased` 开始。是否存在可接管的旧输入不再决定屏障是否存在。

`C/AirTTYTerminalAttachment.swift:319–334,350–376` 通过消费者实际取走 `attached`、初始 `controlChanged` 后的回调放行。

P1 等价放行见 `C/AirTTYPTYHandshake.swift:413–451`。

对应测试：

| 测试 | 位置 |
|---|---|
| `testUnconditionalHandoffBarrierBlocksWithEmptyOldPendingUntilControlChangedConsumed` | `T/AirTTYPTYHandoffBarrierTests.swift:17–114` |
| `testOldInputDiscardedAndConcurrentWriteDuringOpeningBlocksUntilReleased` | 同文件 `120–207` |
| `testUnconditionalHandoffBarrierBlocksOnQ44RecreatedSession` | 同文件 `213–285` |
| `testConsumerReentrantWritesDuringAttachedControlChangedAndShellReplacedNeverDeadlock` | 同文件 `368–445` |
| `testRealSocketHandoffUnderFullL2PreservesStrictFIFOForConcurrentWrites` | `T/AirTTYTerminalAttachmentControlTests.swift:339–432` |
| `testHandoffBarrierPreservesFIFOWithL2FullAndConcurrentWrites` | `T/ConnectionPTYSessionsTests.swift:316–405` |

这些测试已实际等待 `onHandoffStaged`，再恢复消费。原阻断闭合。

返工新增的补发中途终止反馈丢失另见第二节 N2。

## P0-3　写权限 —— 未闭合

同一 handle 内的处理已经明显改善。

- 发起前校验与权限失效序号见 `C/AirTTYPTYActivity.swift:101–116`。
- 等待 lane 后复查见 `:139–162`。
- 发送任务复查见 `:470–483`。
- 失权递增序号并清空暂存输入见 `:385–389`。
- P1 无权直接写入抛出 `.policyDenied`，见 `:105–109`。

但**旧 pending 跨 handle 接管时可以重新获得有效权限序号**。

具体执行顺序：

1. 旧 handle 有符合代次条件的 pending。
2. `C/ConnectionClient.swift:106–118` 创建新 handle，随后才调用 `adopt()`。
3. `C/AirTTYClientPTY.swift:169–181,286–295` 已启动独立读任务，可以先处理新流的权限变化。
4. 新 handle 初始为 exclusive observer，接管前收到升权通知。也可能先经历 controller → observer → controller。
5. `C/AirTTYPTYHandshake.swift:427–438` 只在接管时查询当前可写性。
6. `C/AirTTYPTYActivity.swift:221–246` 以**当前** `permissionRevocationSeq` 标记旧输入。
7. 随后补发检查能够通过。

如此，原本应因新附着无权或期间失权而丢弃的旧输入，可以在升权后发送。违反补定 4 第 205–207 行。

对应测试：

- `T/AirTTYPTYInputSafetyTests.swift:244–306`  
  `testPermissionUnauthorizedToAuthorizedNeverSendsOriginalInput`
- `:312–378`  
  `testPermissionAuthorizedToUnauthorizedToAuthorizedDiscardsOnceAndNeverSends`
- `:384–436`  
  `testDirectP1PTYHandleExclusiveObserverThrowsPermissionDeniedAndSharedObserverWrites`

以上三项能验证同一 handle 的目标窗口。

但 `T/AirTTYPTYHandoffBarrierTests.swift:291–357` 的 `testUnwritableOldInputDiscardedStillKeepsHandoffBarrierEvenIfPromotedBeforeConsume` 将初始 observer 和升权帧拼在同一响应中，**没有建立升权处理与 adopt 之间的先后屏障**。它不能排除上述反例。

## P0-4　跨 handle 旁观者升权 —— 未闭合

已修好的路径包括：

- Swift 从已交付控制状态与最新状态构造续接意图，见 `C/AirTTYPTYCloseTracker.swift:98–126`。
- 新 bridge 和同 bridge 使用 observe 或 auto + lease，见 `G/stream_pty_peer.go:68–96,259–294`。
- 宿主不再因 controller 空缺直接升权，见 `H/attach_leg.go:71–96`。
- 显式 claim、release 会更新或清除租约，见 `H/arbitration.go:229–231,258–267`。

**剩余反例发生在同一已鉴权调用方的不同逻辑附着之间。**

`H/attach_leg.go:82–90` 在凭有效租约恢复 controller 时，如果另一逻辑附着仍持有控制权，会将它降为 observer，随后把**同一个租约**交给新 controller。

`H/close_verdict.go:35–45,64–90,212–219` 的租约校验绑定调用方身份，但没有区分此次移交前后的控制权。

可发生：

```text
旧 bridge A 持有租约 L
→ 新 bridge B 用 L 续接
→ 宿主把 A 降为 observer，B 获得同一个 L
→ A 未收到降权通知即断链
→ A 仍按 controller + L 自动重附着
→ 宿主认可 L，A 自动抢回控制权
```

`G/stream_pty_clause5_test.go:179–193` 的 `TestClause5PeerNewBridgeResumeAndUndeliveredDemotion` 实际保留了在线旧 bridge，并在第 190 行明确断言新租约仍等于旧租约。随后测试通过另一个设备主动 takeover 才使租约失效，未验证旧 bridge 再次恢复。

这违反补定 5 第 213 行及协议名称冻结第 255 行的控制权移交失效规则。

其他有效测试：

- `H/clause5_role_test.go:12–145`  
  `TestPTYClause5ControlLeaseLifecycleAndNoAutoPromotion`
- `G/stream_pty_clause5_test.go:41–129`  
  `TestClause5LocalHostedResumeRoleAndUndeliveredDemotion`
- `G/stream_pty_peer_host_test.go:310–475`  
  `TestPeerPTYRealHostObserverPreservedAfterControllerLeavesAndLegRemoved`
- `T/AirTTYTerminalAttachmentClause5RoleTests.swift:148–202`  
  `testClause5UndeliveredDemotionStaleLeaseDowngradesToObserverAndClearsLease`

## P0-5　关闭传输错误误报正常结束 —— 未闭合

Swift 侧原有误判已修复。

- `C/AirTTYTerminalAttachment.swift:184–215` 区分宿主退出、未决关闭与上游错误。
- `C/AirTTYTerminalAttachment+Termination.swift:57–137` 管理关闭发送及结果超时。
- `C/AirTTYClientPTY.swift:358–409` 对发送失败及已接纳裁定分别处理。

相应断言也已恢复严格：

- `T/AirTTYTerminalAttachmentClosingTests.swift:205–240`  
  `testControllerCloseBareEOFSurfacesExplicitErrorWithoutReconnect`
- `:245–305`  
  `testHostArbitratedCloseWhenHostNotReadingCompletesWithoutHanging`

后者第 303 行明确要求 `.timedOut`，原错误验收条件已删除。

**但 SSHCore 宿主关闭仍可将缺少退出确认的传输错误转换为 `PTYFrameExit`。**

关键代码：

| 位置 | 行为 |
|---|---|
| `H/attach_input.go:221–248` | 接受关闭后标记 `closing`，调用 `Terminate()` |
| `G/stream_pty_reconnect.go:184–187` | `Terminate()` 取消上下文并关闭 pipe |
| 同文件 `307–338` | SSH channel 关闭后，`Wait()` 的非退出状态错误返回 `(1, err)` |
| 同文件 `293–295` | 上下文已取消时只保存退出码，丢弃该错误 |
| `H/session.go:156–173` | 将本地 Wait 结果记录为 exited |
| `G/stream_pty_hosted.go:124–131` | `IsClosing()` 为真时跳过 `metadata.exitError`，直接发 Exit |

因此 SSH 断链、缺少远端退出状态等情况下，仍可能交付 `.ended(exitCode: 1, error: nil)`。

现有 `TestSSHCoreHostedReplayRefreshAndClose` 在 `G/stream_pty_restore_test.go:80–84,119–128` 使用 `exitCode == nil` 的夹具，却要求收到退出帧。

`G/stream_pty_ssh_test.go:122–131` 明确显示该夹具只有在 `exitCode != nil` 时才发送 `exit-status`。

对照 `TestSSHCoreExitWhileDetachedReplaysFinalBytesAndStatus`，同文件 `stream_pty_restore_test.go:131–166` 明确发送并验证了远端退出码 23。

本轮仍不满足补定 6 第 225–227 行的退出确认要求。

## P0-6　关闭拒绝可靠交付 —— 未闭合

专用关闭拒绝帧、请求关联、重复结果过滤和普通换链重投已经实现。

- `H/attach_input.go:141–219`
- `H/attach.go:236–243`
- `H/pump.go:63–75`
- `C/AirTTYPTYCloseTracker.swift:35–83`
- `C/AirTTYPTYActivity.swift:413–416`

仍存在以下两个问题。

### ① 拒绝后立即再次关闭，第二个请求可能被吞掉

`H/pump.go:63–74` 先释放锁并写出拒绝帧，返回后再获取锁，设置 `st.active.sent = true`。

这允许以下时序：

```text
宿主写出请求 A 的 closeDenied
→ 客户端收到 A，立即发出请求 B
→ 宿主输入协程先取得 Session.mu
→ A 的 sent 仍为 false
→ 宿主重投 A，忽略 B
→ 客户端按 requestID 去重 A，B 最终超时
```

忽略 B 的分支位于 `H/attach_input.go:168–178`。

这条路径没有新增关闭请求的裁定，也没有向客户端交付 B 的拒绝。

### ② 恢复窗口内可以提前淘汰未确认裁定

`H/close_verdict.go:15–19,174–209` 限制最多 64 个逻辑关闭身份。超过上限时，会选择当前没有物理附着的最旧记录删除，未排除恢复窗口内仍有 `active` 未确认裁定的记录。

物理 leg 暂时断开期间，关闭拒绝仍有可能被提前删除，违反补定第 221 行。

有效但覆盖不完整的测试：

- `H/clause6_close_test.go:60–193`  
  `TestPTYClause6CloseRequestValidationAndDenialFlood`
- `:201–335`  
  `TestPTYClause6CloseVerdictLegSwitchDedupAndExpiry`
- `G/stream_pty_clause6_test.go:121–313`  
  `TestClause6PeerLegSwitchCloseVerdictRedeliveryDupAndReclose`
- `T/AirTTYTerminalAttachmentClause6CloseTests.swift:13–81`  
  `testClause6DuplicateCloseMergeAndWriteForeignDuplicateLateDenialIsolation`

当前测试验证了先裁定、后换链以及正常再次关闭。没有覆盖拒绝已经写出但 `sent` 尚未提交的窗口，也没有覆盖超过 64 个逻辑身份时的未确认裁定保留。

## P1-1　超大控制事件预算 —— 未闭合

普通控制帧和普通派生事件已修复。

`C/AirTTYStreamFrame.swift:31–36,103–112,168–185` 对原始帧及实际编码成本实施严格检查。

`C/AirTTYStreamBuffer.swift:64–69,319–353` 已删除原有成本截断。

`T/ConnectionPTYBackpressureTests.swift:455–464` 已把 400,000 字符的旧通过断言改为非重试协议错误。

**剩余旁路是错误终态。**

`C/AirTTYPTYActivity.swift:452` 对 `.error` 直接抛出错误，因而不会经过 `C/AirTTYClientPTY.swift:291–298` 的派生事件计费。

之后：

- `C/AirTTYTerminalAttachment+Termination.swift:192–194` 调用 `buffer.finish(delivering:)`。
- `C/AirTTYStreamBuffer.swift:432–442` 直接交给等待消费者或保存为 `terminalElement`。
- 全程没有执行 `C/AirTTYStreamFrame.swift:157–160` 已定义的 `.ended(error:)` 成本校验。

可以直接复用 `T/ConnectionPTYBudgetTests.swift:336–340` 的转义膨胀构造，将 140,000 个未转义 `/` 放进合法非重试错误的 `message`。

原始帧约 140 KB，通过线缆上限。重新 JSON 编码后超过 280 KB，超过 256 KiB 单项预算，但仍可作为原错误交付。

对应测试：

- `testControlEventAndWirePayloadExact256KiBBoundaryAndPlusOneByteRejection`，`T/ConnectionPTYBudgetTests.swift:22`
- `testJSONEscapeExpansionExceeding256KiBThrowsProtocolError`，`:62`
- `testEncodingFailureThrowsExplicitProtocolErrorNeverFallsBackToOneByte`，`:110`
- `testStreamBufferRejectsOversizedAndFailingCostAcrossAllEnqueuePathsAndReleasesReservation`，`:140`
- `testRealSocketControlFrameExact256KiBAcceptedAndPlusOneByteTerminatesWithoutHang`，`:251`
- `testRealSocketJSONEscapeExpansionOver256KiBTerminatesWithProtocolError`，`:330`

以上测试有效，但没有覆盖 `finish(delivering:)` 的终态路径。

## P1-2　升级终态排空 —— 未闭合

attached 阶段的主要修复成立。

`C/AirTTYClientPTY.swift:413–422` 停止新读取并保留已接纳 L1，`C/AirTTYTerminalAttachment.swift:379–395` 允许 draining 期间继续转发已有事件。

`T/AirTTYTerminalAttachmentDrainTests.swift` 的以下测试有效：

- `:14–125`  
  `testUpgradeRequiredWhileL1AndL2FullDrainsAllAcceptedEventsInOrderWithoutAckAndPreservesError`
- `:131–225`  
  `testCrossLayerInFlightEventBlockedCommittingToL2DrainsIntactBeforeUpgradeEnded`
- `:230–282`  
  `testMustDeliverFeedbackDrainsBeforeEndedAndRejectsNewInputsDuringDrain`
- `:286–367`  
  `testExplicitConsumerCancellationDuringFullDrainUnblocksImmediately`

**剩余问题是 opening 期间新 handle 已经拥有已接纳的 L1。**

现有测试已经提供了构造该窗口的基础。

1. 沿 `T/AirTTYPTYHandoffBarrierTests.swift:120–188`，使旧输入反馈卡在满 L2。
2. `C/AirTTYTerminalAttachment.swift:303–309` 安装新 handle，等待旧 `inputForwarder` 结束。
3. 此时新 handle 的读任务已经运行，可以接纳新的 L1 输出。
4. 触发 `upgradeRequired`。
5. 旧反馈排空后，`:311–314` 的 `.opening` 守卫失败，直接返回。
6. `:177–184` 进入 `completeDrainTermination()`，跳过新 handle 的 `forwardOutput()` 和新输入反馈转发。

已接纳的新 L1 输出因此丢失。

如果新 L1 还有半帧阻塞在 `commitFrame`，`C/AirTTYStreamBuffer.swift:429–431` 只解除容量等待，`C/AirTTYTerminalAttachment+Termination.swift:188` 还可能永久等待读任务结束。

另一个更早的窗口见 `C/AirTTYTerminalAttachment.swift:270–273`，opening 收到已创建的 handle 时直接执行 `abortTransport()`。

现有 `testUpgradeRequiredDuringOpeningUnblocksPendingOpenAndEndsOnce`，`T/AirTTYTerminalAttachmentDrainTests.swift:372–415`，只阻塞在 ticket 响应之前。该时点新 handle 尚未接纳 L1，无法证明上述情况。

## R　恢复触发 —— 闭合

此次实现解决了上次指出的有损状态订阅覆盖恢复边沿的问题。

- `C/ConnectionEventStore.swift:196–205,424–433` 在状态流有损合并之前同步通知锁存器。
- `C/AirTTYTerminalAttachmentObservers.swift:67–111,122–169,185–198` 实现有界锁存、重复 up 抑制、手动恢复合并与协议错误优先级。
- `C/AirTTYTerminalAttachment.swift:145–156,220–243` 在打开前订阅并通过原恢复循环消费。

对应 `T/AirTTYTerminalAttachmentRecoveryEdgeTests.swift`：

| 行号 | 测试 |
|---|---|
| 10 | `testPausedConsumerDownUpBuriedUnderStatusFloodStillTriggersOnce` |
| 59 | `testInitialUpDuplicateUpAndOrdinaryUpdatesNeverTriggerRecovery` |
| 92 | `testDownUpDownBeforeConsumptionDiscardsStaleLatchUntilLinkIsUpAgain` |
| 117 | `testManualReconnectAndAutomaticRecoveryCoalesceWithoutDoubleTrigger` |
| 159 | `testUpgradeRequiredStaysLatchedAcrossCompatibleStatusUpdatesAndRecovery` |
| 196 | `testRealSocketSameEpochRecoveryBuriedUnderStatusFloodAndManualReconnectOpensOnce` |

首项实际读取有损订阅中的 16 个状态，确认 `.down` 已被覆盖。最后一项通过第 16 槽预留、SSE 竞争、PTY EOF 和 revision 32 屏障，在恢复循环尚未消费时完成状态洪峰，再交错手动恢复，最终断言总 ticket 数为 2。

该风险闭合。

---

# 二、本轮新增阻断

以下只列正确性、权限和数据交付问题。

## N1 · P0　关闭裁定清理引入宿主锁与会话锁反向获取

**存在真实死锁路径。**

| 路径 | 加锁顺序 | 源码 |
|---|---|---|
| 处理关闭或重新附着 | `Session.mu → Host.mu` | `H/attach_input.go:150–155`、`H/attach.go:203–220`、`H/close_verdict.go:156–159,174–179`、`H/host.go:108–111` |
| 会话列表、重命名 | `Host.mu → Session.mu` | `H/info.go:95–107,124–133` |
| 撤权及关闭全部会话 | `Host.mu → Session.mu` | `H/host.go:125–130,198–209,213–239` |

只要会话已有一条关闭裁定，`pruneCloseStatesLocked()` 就需要获取宿主锁读取 TTL。

此时并发列表查询、撤权或 `CloseAll()` 可持有宿主锁等待同一个会话锁，从而形成永久等待。

该问题可能阻断授权撤销及整个宿主的会话操作。现有 race PASS 无法证明不存在锁顺序死锁。

## N2 · P1　交接补发中途终止，已接纳输入可能没有最终处置反馈

`C/AirTTYPTYActivity.swift:276–306` 在补发之前将 `handoffState` 改为 `.released`，尚未发送的多个暂存块只保留在异步函数的局部变量中。

若第一块发送阻塞期间发生 exit、上游错误或升级：

1. `:342–359` 的 `beginStop(false)` 无法从交接状态找到这些局部暂存块。
2. 它会直接执行 `feedback.finish()`。
3. 补发函数恢复后才尝试交付 `.flushed` 或 `.discarded`。
4. `C/AirTTYPTYHandshake.swift:208–219` 因反馈流已结束而拒绝接纳。
5. `C/AirTTYPTYActivity.swift:99` 忽略该返回值。

即使第二块完全没有发送，也可能缺少最终丢弃通知。

`T/ConnectionPTYSessionsTests.swift:417–499` 的 `testHandoffImmediateExitErrorEOFAndUnwritableAdoptDiscardExactlyOnce` 覆盖立即结束，但没有建立「已经进入多块补发、第一块阻塞、其余块尚未发送」窗口。

违反补定 3、4、8 对已接纳输入唯一处置和必须交付反馈的要求。

## N3 · P1　排空期间再次调用 `close()` 可永久等待

`C/AirTTYTerminalAttachment+Termination.swift:57–61`：

```swift
if case .draining = phase {
    await task?.value
    return
}
```

而负责排空的 `task` 可能正在 `C/AirTTYTerminalAttachment.swift:379–390` 等待 L2 容量。

当唯一消费者在处理某个事件时调用 `await attachment.close()`，且升级已经进入 draining、L2 又满时：

```text
消费者等待 close() 返回
→ close() 等待排空任务结束
→ 排空任务等待消费者继续取事件
```

这条路径没有 deadline，也没有解除该等待的取消处理。

`T/AirTTYTerminalAttachmentClosingTests.swift:131–200` 的 `testFullL1AndL2ActiveCloseAndDetachReturnWithoutDeadlockAndAreIdempotent` 在进入 draining 之前调用两次 close，无法覆盖此窗口。

违反补定 6 的关闭等待有界、可取消要求。

---

# 三、返工卡必测窗口真实性

以下单独判断测试是否建立目标时序。测试成立与实现完整闭合分别判断。

| 必测分组 | 窗口核验 | 结论 |
|---|---|---|
| 输入 | L2 已入队未消费、连续 G1→G2→G3、ACK 写失败、Go 输入代次快照后等待 leg | **成立**。`AirTTYPTYInputSafetyTests.swift:40–85,110–168,187–237`。Go `stream_pty_peer_host_test.go:247–278` 等内部到达钩子后才换代 |
| 交接 | 空 pending、旧输入丢弃、Q44、opening 并发写、写任务实际进入屏障、消费者重入 | **成立**。`AirTTYPTYHandoffBarrierTests.swift:65–110,168–205,254–283,408–445`。确实等待暂存钩子及验证 FIFO |
| 权限 | 无权→有权、有权→无权→有权、P1 直接拒绝、shared observer | **同 handle 成立，跨 handle 不完整**。`AirTTYPTYInputSafetyTests.swift:280–304,349–376,384–436`。`AirTTYPTYHandoffBarrierTests.swift:302–307` 未固定升权与 adopt 的先后 |
| 角色 | 新 bridge、本机托管、降权未送达即断链、原 controller 离开 | **指定窗口成立**。`H/clause5_role_test.go:97–129` 真正阻塞宿主出站。`G/stream_pty_peer_host_test.go:441–475` 核实旧 leg 已移除。未覆盖租约移交后旧 bridge 再次恢复 |
| 关闭 | 拒绝洪峰、裁定后送达前换链、重复请求、迟到拒绝、重新关闭、真实进程退出、写超时、裸 EOF | **指定窗口基本成立**。`H/clause6_close_test.go:127–193,227–278`、`G/stream_pty_clause6_test.go:226–309,315–343` 的阻塞和 Ping 屏障有效。遗漏 P0-5、P0-6 的反例 |
| 预算与终态 | 256 KiB、超一字节、转义膨胀、编码失败、双满升级、跨层在途排空、取消 | **指定窗口成立**。`ConnectionPTYBudgetTests.swift:22–207,251–367`、`AirTTYTerminalAttachmentDrainTests.swift:67–96,177–204,343–367`。遗漏错误终态预算及 opening 已接纳 L1 |
| 恢复 | 暂停消费后状态洪峰、同 epoch、重复 up、手动恢复交错、升级后兼容状态 | **成立**。`AirTTYTerminalAttachmentRecoveryEdgeTests.swift:10–193,255–290` |

### 三处需要明确区分的测试证据

**1. 真实进程退出有其他有效证据。**

`H/clause6_close_test.go:338–354` 的 `TestPTYClause6RealProcessExitSendsPTYFrameExitBeforeClose` 实际使用 `fake.Finish(42)`，本身不能算真实进程测试。

但 `G/stream_pty_openssh_test.go:25–42,83–98` 的 `TestHostedOpenSSHPTYAskpassDetachAndControlMaster` 确实运行 OpenSSH，验证关闭请求、Exit 帧、EOF 以及 `physical.Done()`。已核对 direct 原始 Go 测试记录，该用例实际通过。

**2. replayBoundary 测试的入队计数仍不够精确。**

`T/ConnectionPTYReplayBoundaryTests.swift:327–330,343–366` 使用累计 6/7 次入队作为 `.shellReplaced` 已入队的条件。SSE 和本地反馈同样能增加计数。

普通换代的独立确定性测试已经成立，因此该测试精度问题不单独阻断 P0-1。

**3. 两项指定的错误断言已经纠正。**

- 超大控制事件要求抛出非重试协议错误，见 `T/ConnectionPTYBackpressureTests.swift:455–464`。
- 宿主不读取时要求 `.timedOut`，见 `T/AirTTYTerminalAttachmentClosingTests.swift:299–304`。

未发现这两项继续放宽验收条件。

---

# 四、协议与验收证据

### 协议名称及能力

新增名称与冻结契约一致。

| 检查 | 证据 |
|---|---|
| `pty.resumeIntent`、`pty.closeRequest` 本机基线 | `C/AirTTYControlProtocol.swift:9–14`、`mesh/proto/control_protocol.go:85–90` |
| 对端八项能力 | `G/peer_control.go:195`、`mesh/conn/WIRE.md:39` |
| 本机缺能力时零 ticket | `T/AirTTYTerminalAttachmentClause5RoleTests.swift:271–299` |
| 对端缺能力时禁止打开业务流 | `G/stream_pty_clause6_test.go:381–402` |
| Golden 精确数量 | `T/ConnectionGoldenRoundTripTests.swift:73–95`、`mesh/conn/pty_contract_test.go:16–38` |

Golden 总数 121，typed 107，P2 子目录 18，根目录 76，null 14，P2-11 子目录 10。精确计数断言保留。

### 门禁

| 检查 | 核实结果 | 证据 |
|---|---|---|
| Go 全量及指定 race | PASS，32 个测试包、7 个 race 包 | `E/p2-02b1a-r2-go.log:1–43` |
| SSHMonKit | 662 通过，1 跳过 | `E/p2-02b1a-r2-spm.log:90,173,452,533,1898` |
| TSan | 178 + 12，共 190 项通过 | `E/p2-02b1a-r2-tsan.log:586–588,652–654` |
| direct 全量 | **PASS**，6 项必跑真实进程用例通过 | `E/p2-02b1a-r2-test-all-direct.summary.txt:10,340–367` |
| MAS 全量 | **FAIL**，3 项必跑真实进程用例通过 | `E/p2-02b1a-r2-test-all-mas.summary.txt:10,349–351,361–364,387` |

MAS 唯一失败为：

`MacOSOptimizationRegressionTests/testDaemonStderrWritesOver64KBWithoutPipeDeadlockAndReadsFailureDiagnosticFromOffset`

与 `E/p2-10-mas-app.summary.txt:94` 一致，不列为本卡阻断。

两份归档 summary 均与 `.build/test-all/` 下原始 summary 逐字节一致。当前源码差异指纹与两轨开始、结束记录一致。

---

# 五、非阻断 BACKLOG

以下意见均不参与本轮 REJECT 裁定。

| 建议归属 | 条目 |
|---|---|
| P2-08 | 校正 `P2-02.result.md:284–288` 的部分 Go 测试名。实际若干测试被合并或拆分，结果文件列出的名称无法直接定位 |
| P2-08 | 将 `TestPTYClause6RealProcessExitSendsPTYFrameExitBeforeClose` 的 fake 夹具说明写清，并单列真实 OpenSSH 退出证据 |
| P2-08 | replayBoundary 入队屏障按具体事件或代次识别，避免混入 SSE 与本地反馈计数 |
| P2-08 | 统一测试等待的整体 deadline、EOF 失败处理、失败时释放及任务退出验证 |
| P2-02b-2 | 同 epoch 超过 256 个历史认证提示后的去重策略 |
| P2-05 / P2-06 | 平台关闭期间保持事件消费，旁观者关闭被拒后保留页面及持久化记录 |
| P2-10 / MAS 门禁维护 | 修复既有 daemon stderr 测试的轨道归属问题 |

---

## 六、交付决定

**REJECT，不批准合入及冻结 Connection 接口。**

裁定仅基于第一节中尚未闭合的 P0-3、P0-4、P0-5、P0-6、P1-1、P1-2，以及第二节新增的 N1–N3。

ACK 实际交付、无条件交接屏障及恢复触发可以保留其通过结论。门禁结果及非阻断 BACKLOG 不构成退回理由。

按照最终轮次约束，建议将剩余阻断按接口责任重新拆卡，不再扩大为新一轮综合返工。