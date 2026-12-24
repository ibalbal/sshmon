# P2-08b 故障验收矩阵

规格：`docs/refactor/PLAN.md`「故障验收矩阵」第 430–436 行，以及阶段 2 门 1（约第 275 行）。本文件只覆盖这七行。判定依据是测试断言和状态所有者，不是测试名字。

本卡没有新增测试。下面每一行的「已有测试证明」都是阅读现有用例后的判断，本会话没有重跑这些用例。

## 1. 杀 App，netd 存活

必须证明：原进程身份保持不变，输出正确续接。

结论：**已有测试证明**。

| 文件:测试 | 证明了什么 |
| --- | --- |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdIntegrationTests.swift`:`testRealNetdTwoColdRestoresKeepSameHostedPTY` | 真实 netd。shell 打印 `HOST_PID=$$`。客户端干净 detach 后，离线期间写入的 `OFFLINEB` / `OFFLINEC` 按序回放。后续 `PONG_* HOST_PID` 等于最初的宿主 PID。`restoreGap` 与 `shellReplacedNotice` 均为 false。列表里仍是同一个会话。退出方式是 `clean_detach`，不是 SIGKILL。 |
| 同文件:`testRealNetdObserverOverflowCrashAndColdRestore` | 对真实 `TerminalCheckpointClient` 子进程发 `SIGKILL`。断言 `netdProc.isRunning`、`kill(hostPID, 0) == 0`、列表仍是同一 `ptySessionID` 且 `exited == false`。新客户端从存档偏移续接，之后的 `R3_CHECK_PID` 仍是原来的宿主 PID。 |
| `mesh/ptyhost/attach.go`:`finishAttachment`（362–367 行） | 附着结束一律 `detach`。客户端 EOF / `context.Canceled` 在 356–357 行被当成正常结束，不杀托管进程。因此 R1 的「detach 后输出仍进入同一进程、再附着时按序回放」适用于 App 崩溃导致的 socket EOF；R3 补上 SIGKILL 之后 netd 与 shell 仍在。 |

名字沾边、不引用为证明：`WorkbenchSessionReplacementTests` 替换的是工作台窗格，不是 shell 进程身份。

## 2. 杀 netd

必须证明：明确哪些进程仍然存活，不误报恢复成功。

结论：**不误报恢复成功已有测试证明。操作系统级的「哪些进程还活着」只能手工验收**（步骤在 `docs/refactor/cards/P2-08b.result.md`，留给 08d）。

| 文件:测试 | 证明了什么 |
| --- | --- |
| `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift`:`testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested` | 隔离 netd 被 `SIGKILL`。本机与直连 SSH 会话都进入 `.daemonRestarting`，路由清空。停机期间排队的按键在新 shell 里不出现（画面不含 `stale-local-input`、`pty-reply:not-sent`）。新 netd 的 PID 与 epoch 都变了，新旧 PTY 标识不同，`shellReplacedNotice == true`。旧画面作为本地缓冲保留，状态不是「已恢复会话」。需要夹具环境，否则跳过；全量门禁用源码构建的夹具，外部 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR` 记为 NOT-ACCEPTANCE。 |
| `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift`:`testDaemonRestartAndReplacementRenderWithRetainedOutputAndDiscardNotice` | 假连接服务。停机文案是「连接服务重启中…」，`recoveryNotice == .serviceRestarting`。新 shell 带 `shellReplacedNotice`，排队字节被丢弃，停机前画面仍在。 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentTests.swift`:`testColdRestoreMissingSessionEndsWithoutRecreateOrSecondAuth` | 会话不存在时结束，只发一次恢复请求，不进行第二次认证，也不假装恢复成功。 |
| 同文件:`testColdRestoreRetriesOriginalRestoreAfterDaemonUnavailableThenEndsIfMissing` | 守护进程不可用之后若原会话仍缺失，以该错误结束，不伪造恢复成功。 |
| 同文件:`testMissingManagedSessionDuringRunningResumeDiscardsInputAndOpensFreshShell` | 运行中恢复遇到 `sessionNotFound` 时丢弃排队输入，打开带 `replacedSession` 的新 shell，`writtenData` 为空。 |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionDirectory.swift`:`Sources.liveness`（87–108 行），由 `TerminalSessionDirectoryTests.swift` 覆盖 | 宿主不可达是 `.unknownOffline`，已退出是 `.ended`，列表里仍在且未退出才是 `.live`。这是分类所有者，不是一次真实的 netd SIGKILL。 |

用户可见绑定：`LocalPTYSession.swift` 197 行停机文案「本地后台服务正在重启…」；`TerminalSessionStatusBanner.swift` 77–78 行一次性「已建立新终端，断线期间输入未发送」。

未证明的一半：上述用例没有在杀 netd 前后登记子进程 PID，因此不能回答「远端上忽略 SIGHUP 的 tmux / nohup 是否还在」。`mesh/netd/daemon_restart_test.go` 测的是可执行文件替换重启，不是 SIGKILL，不引用。

## 3. 远端 shell 被替换

必须证明：旧输入绝不进入新进程。

结论：**已有测试证明**。

| 文件:测试 | 证明了什么 |
| --- | --- |
| `mesh/ptyhost/input_safety_test.go`:`TestPTYInputSafetyRequiresAckShellGeneration` | 未确认新 shell 代次之前，过期输入和非法 ack 都不会出现在新代次的已写字节里。丢弃量通过 `inputDropped` 报告。ack 只打开这一路附着。 |
| 同文件:`TestPTYReattachHonorsAckedShellGeneration` | detach 后 shell 换到代次 3。以代次 1 重新附着时，ack 前的写入被丢弃，只有 ack 之后的 `ok-g3` 进入代次 3。未来的 ack 被拒绝。 |
| `mesh/ptyhost/input_race_test.go`:`TestPTYInputDroppedWhileShellReplacedBlockedByOutputBackpressure` | 输出背压期间替换 shell，过期字节不进入新进程，并报告 `inputDropped`。等待的是通道，不是 sleep。 |
| 同文件:`TestPTYInputWriteGenerationBarrierRace` | 写入进行到一半时代次变了，屏障之前的字节留在旧代次，屏障之后才进入新进程。 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentTests.swift`:`testSamePTYWithNewShellReportsDiscardBeforeReplacementAttachment` | 同一 PTY、新 shell。排队的 `queued` 先被丢弃，代次为 2，`writtenData` 为空。 |
| `mesh/connsvc/stream_pty_ssh_open.go`（约 241–249 行） | SSH 打开新腿之前先 `ReplaceShell`，走同一道 ack 门。 |

`AirTTYNetdKillTests` 里新画面不含停机期间按键，是第 2 行的旁证。`mesh/ptyhost/route_test.go`:`TestPTYShellReplacementBroadcastAndOffsets` 只证明广播了 `shellReplaced` 与偏移，不单独证明输入隔离。`WorkbenchSessionReplacementTests` 不引用。

## 4. 回放缓冲溢出后再强退

必须证明：偏移正确，明确提示缺口。

结论：**已有测试证明**。提示是一次性的；已经写入存档之后再强退，恢复时不再重复提示。见下方限度。

| 文件:测试 | 证明了什么 |
| --- | --- |
| `TerminalCheckpointNetdIntegrationTests.swift`:`testRealNetdDetachedReplayGapResumesAtAdvertisedOffset` | 客户端先离开，再灌超过 1 MiB、冲过回放环。恢复客户端的 `replayFrom` 大于存档偏移，`streamGapResumeOffsets == [replayFrom]`，`state.restoreGap == true`，同时能看见缺口之后的 `R2-BURST-DONE`。下一次从新存档恢复的客户端缺口列表为空，`restoreGap == false`（不重复提示）。退出方式是干净 detach。 |
| 同文件:`testRealNetdObserverOverflowCrashAndColdRestore` | 在线观察者先收到真实 `streamGap` 和合成恢复字节，存档偏移等于解析偏移，然后子进程被 `SIGKILL`。重新加载的存档偏移不变。新客户端 `replayFrom == loaded.streamOffset`，`streamGapResumeOffsets` 为空，467 行 `XCTAssertFalse(c.core.state.restoreGap)`。宿主 PID 不变。 |
| `mesh/ptyhost/session_test.go`:`TestManagedPTYSessionDetachedOverflowAlignsBoundaryAndForcesRefreshSize` | 离线溢出把 `BaseOffset` 对齐到 UTF-8 边界。 |
| `mesh/connsvc/stream_regression_test.go`:`TestPeerPTYResumeOffsetAfterOverflowReset` | 两次 `overflow_reset` 之后，下一次恢复偏移是绝对当前偏移。 |
| `mesh/connsvc/stream_pty_restore_test.go`:`TestHostedPTYAdvertisesActualReplayAfterGap` | 宿主按实际回放起点广告，而不是按旧的请求偏移。 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentRecoveryTests.swift`:`testL2DeliveredOffsetTracksGapAndIgnoresSyntheticAndUndeliveredL1Bytes` | `.streamGap(resumeAt:)` 推进已交付偏移，合成字节不计入。 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointDriverTests.swift`:`testGapAdvancesCheckpointOffsetWithoutRealOutput` | 缺口本身就把存档偏移推到 `resumeAt`。 |

提示文案直接绑定 `state.restoreGap`：

- `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift` 72–74 行：「部分输出未能恢复」。
- `App/macOS/Workbench/WorkbenchLocalTerminalPane.swift` 283–284 行：「部分历史输出未能恢复」。
- `App/iOS/Terminal/TerminalSessionStatePresentation.swift` 357–360 行：同一标题，主动作「查看详情」。`TerminalSessionPage.swift` 274–278、377–378 行打开 `TerminalRestoreGapDetailSheet`。

限度：`TerminalSessionEventHandler.swift` 176–196 行把 `state.restoreGap` 放在内存里并 `markDirty`，不写入存档。`TerminalCheckpoint.swift` 4–20 行没有缺口字段。设计 `docs/refactor/design/terminal-session-state/terminal-session-state.md` 第 79 行要求关闭提示后详情仍保留记录；iOS 详情表只活在当前进程的 `@State` 里。因此「溢出时人还在、提示已出现、存档已推进、然后强退」这条路径上，R3 故意不再显示缺口。P2-02 已按这个口径验收。本卡不把它当成要修的缺陷，也不新增会失败的测试。

## 5. 两台设备同时附着

必须证明：控制权归属明确，被拒绝的操作有反馈。

结论：**协议层已有测试证明**。两台物理设备的画面留给 08c，步骤见结果文件。

| 文件:测试 | 证明了什么 |
| --- | --- |
| `mesh/ptyhost/arbitration_test.go`:`TestMultiAttachObserverInputDeniedAndResizeIgnored` | 两个调用方，设备名分别是 MacBook Pro 与 iPhone 16。观察者写入 `rm -rf /` 得到 `control_denied`，`ControllerDeviceName == "MacBook Pro"`，`YourRole == observer`，进程已写缓冲为空。观察者改尺寸被忽略，PTY 保持 180×50。观察者不能切换写模式。控制方改成共享后，观察者的写入和尺寸才生效。顺序用 ping/pong 挡住，不用 sleep。 |
| 同文件:`TestMultiAttachClaimControlHandoffAndResizeAdoption` | `claim_control` 把控制权交给 iPhone，双方都收到带设备名的 presence。降级后的 Mac 再写得到 `control_denied`，点名「iPhone 16」。`release_control` 不会自动把 Mac 升回控制方。 |
| `mesh/ptyhost/input_safety_test.go`:`TestPTYObserverCloseDeniedInSharedModeKeepsAttachmentAlive` | 共享模式下观察者关闭被拒绝，附着还在。 |
| `mesh/ptyhost/close_feedback_test.go`:`TestPTYObserverCloseDeniedSurvivesPresenceFlood` | presence 洪峰下关闭拒绝仍然送达。 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionB1aTests.swift`:`testR3PermissionMatrixAndNotices` | 观察者或空角色写入 0 次，并记下 `.inputNotice(.denied)`。共享或控制方的写入才会发出。 |

用户可见绑定：`LocalPTYSession.swift` 199–203 行与 `WorkbenchLocalTerminalPane.swift` 181–184 行「正在旁观 · 只读（持有者 控制中）」；被拒绝时文案带错误原因。这是两个模拟附着（不同公钥、节点和设备名），不是两块物理屏幕。

## 6. 共享到期、撤销、离线

必须证明：在规定时限内停止访问和托管。规定时限是票据与目录截止里较早的那个；两边都未知时，最后一路附着离开即结束，且不允许在无人附着时创建。所有者会话不按计时器过期。撤销立即结束。时钟是测试里的手动时钟。

结论：**已有测试证明**。

| 文件:测试 | 证明了什么 |
| --- | --- |
| `mesh/ptyhost/detach_test.go`:`TestPTYUnknownShareEndsOnLastDetach` | 没有截止时间时，还留着观察者就不会结束；最后一路 detach 同步关闭，不武装计时器。 |
| 同文件:`TestPTYUnknownShareRejectsDetachedCreation` | 没有截止时间又无人附着时，创建被拒绝，活动会话数为 0。 |
| 同文件:`TestPTYDetachedShareUsesEarliestDeadline` | 六种票据 / 目录 / 更新组合都停在较早的那一个时刻：早 1 纳秒仍在，再过 1 纳秒关闭。目录不能把票据延长。 |
| 同文件:`TestPTYDetachLifetimeAndShareExpiry` | 提前 24 小时三个会话都在。`RevokeByGrantOrShare("", "qa")` 立刻只去掉访客。所有者在 365 天之后仍在。 |
| 同文件:`TestPTYExitHistoryAndLateShareExpiry` | 旧计时器不能杀掉复用同一标识的新进程。 |
| `mesh/ptyhost/info_test.go`:`TestPTYShareRevokedDuringLaunch` | 启动等待期间撤销，返回拒绝，活动数为 0，句柄不留下继续跑。 |
| `mesh/ptyhost/attach_fanout_test.go`（约 250–256 行） | `RevokeByGrantOrShare("grant-1", "")` 只结束匹配授权的会话。 |
| `mesh/netd/security_netd_test.go`:`TestManagedPTYCleanCloseVsStructuredRevocation` | 流还开着时撤销：先收到 `PTYControlTypeDenied` / `DenyRevoked` 和 `RevokedAt`，再 EOF，假 PTY 的 `WaitDone` 触发，进程结束。`time.After` 只是失败上限。 |
| `mesh/ptyhost/info.go`:`UpdateShare`（186–190 行）、`scheduleShareEndLocked`（203–210 行） | 新截止时间已经不在未来则立刻 `CloseSessionClean`；否则在截止点调用同一个关闭。 |

`mesh/ptyhost/generation_test.go` 里的 “offline” 是观察者实例名，不引用。票据 API 层的过期测试不是托管所有者，不作为本行证明。

## 7. 切换账号

必须证明：不展示上一个账号的存档和审批。

结论：**存档已有测试证明。审批发现缺陷**，本卡不修。

存档：

| 文件:测试 | 证明了什么 |
| --- | --- |
| `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift`:`testAccountLogoutAndSwitchSynchronouslySealRenderAccessAndPurgeCheckpointsAndLayout` | 登出解开驱动、清掉已展示快照、标题、目录和会话列表，删掉账号 A 的布局。被撤的登录读存档得到 `TerminalCheckpointStoreError.staleWrite`，磁盘上的 `.checkpoint` 消失。B 切到 C 时，异步清盘之前 `terminalSessions` 已空且驱动已解绑，快照为 nil。关闭后 B 的布局和存档目录都空。 |
| 同文件:`testImmediateShutdownAfterAccountSwitchFinishesRevocation` | 切换后立刻关闭仍完成撤权；迟到的 `all(for: revokedLogin)` 不会把目录建回来。 |

产品路径：`AppModel.swift` 280–284 行登出、296–299 行 `synchronizeMeshAccount` 都调用 `revokeAccountCheckpointsAndSessions`。`AppModel+TerminalColdRestore.swift` 345–375 行同步封存会话与画面，379–394 行异步删除该登录的存档和该账号的布局。

审批缺陷见结果文件。远程 SSH 窗格自己的探针登记会在 `SSHTerminalSession+Lifecycle.swift` 173 行按窗格删掉。`workbenchApp.pendingApprovals` 不在封存路径上清空。iOS 登录与登出会调用 `CockpitInboxStore.clearForLogout`（`CockpitInboxStore.swift` 70–80 行，`MobileAppModel.swift` 315 行与 333 行），这只说明 iOS 收件箱有清空，不能证明 Mac 侧栏。

名字沾边、不引用：`TestPullTicketAccountSwitch`、片段库的账号切换、`testLocalAccountSwitchRejectsOldProviderAndSave`。

## 汇总

| 行 | 结论 |
| --- | --- |
| 1 杀 App，netd 存活 | 已有测试证明 |
| 2 杀 netd | 不误报：已有测试证明。存活进程普查：只能手工验收 |
| 3 shell 被替换 | 已有测试证明 |
| 4 溢出后再强退 | 已有测试证明（提示一次性；存档之后不再重复） |
| 5 两台设备同时附着 | 协议层已有测试证明。物理双屏留给 08c |
| 6 共享到期、撤销、离线 | 已有测试证明 |
| 7 切换账号 | 移入账号专项 ACC（2026-12-24 用户定）。阶段 2 验收列为已知问题：登出后旧手机已附着的流仍有效、本机标签被清空、同服务器换号 403 等，见 `design/mesh-membership.md` 第 1 节 |
