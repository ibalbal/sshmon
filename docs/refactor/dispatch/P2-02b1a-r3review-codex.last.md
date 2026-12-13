# P2-02b-1a 返工 3 限定范围复审

## 最终裁定：**REJECT**

**暂不可合入，不可冻结 Connection 接口。**

11 项中 **10 项闭合、1 项未闭合**。全部指定必测时序的屏障均成立，但 N2 的新结算实现引入了一处正确性竞态，是本次唯一阻断。

全程只读，未修改任何文件，未重新运行构建或测试。结论来自指定 worktree 的源码、测试时序及已有验收证据。

## 一、11 项逐条复审

| 编号 | 裁定 | 测试名及屏障核验 |
|---|---|---|
| N1 | **闭合** | `TestCloseVerdictIndependentOfHostLock`。已有首条裁定，测试线程持有 `Host.mu`，并发启动 CloseAll、撤权及列表，在释放锁前限时取得第二条裁定。TTL 已移入 Session。 |
| P0-4 | **闭合** | `TestResumeRotatesLeaseBeforeUndeliveredDemotion`。阻塞 A 出站后，B 凭 L 获得 L′，关闭 A 并等待旧 leg 结束，再凭 L 续接，断言 observer 且租约为空。 |
| P0-3 | **闭合** | `testUnwritableOldInputDiscardedStillKeepsHandoffBarrierEvenIfPromotedBeforeConsume`。两种权限变化均在 adopt 前完成。初始权限失效序号及接管双重检查有效。 |
| P0-5 | **闭合** | `TestSSHCoreHostedReplayRefreshAndClose`、`TestSSHCorePTYClientProcessRecovery`。缺状态时核对 `ExitMissingError` 对应错误及 EOF；有状态时先发送 `exit-status`，经 live 回显确认顺序，再关闭并断言 Exit 23。 |
| P0-6① | **闭合** | `TestCloseAgainBeforeDenialWriteReturns`。A 已被客户端读到而宿主 Write 尚未返回，发送 B，再以无缓冲 Ping 确认 B 已被输入协程处理，最后放行并收到 B 的裁定。 |
| P0-6② | **闭合** | `TestCloseCapacityPreservesAllUnconfirmedVerdicts`。固定时钟，逐一等待 64 个 leg 断开，第 65 个收到不可重试 `invalidRequest`，随后逐个核实原 64 条 active 裁定。 |
| P1-1 | **闭合** | `testOversizedEscapedErrorIsReplacedByProtocolError`。真实 socket 与终态缓冲入口均覆盖 140,000 个 `/` 的编码膨胀，核实协议错误、先前输出完整及唯一终态。 |
| P1-2 | **闭合** | `testUpgradeWhileInstalledBehindOldFeedbackDrainsPartialFramePrefix`、`testUpgradeAfterCreationBeforeAdoptDrainsAcceptedOutput`。两个 opening 窗口均真实建立，半帧测试还确认未接纳后缀释放后才恢复消费。 |
| N2 | **未闭合** | `testInterruptedHandoffSettlesEveryChunkBeforeFeedbackEnds`。指定的三种终止方式及第一、第二块写前阻塞共六种时序均成立。但新实现存在已成功写出却被结算为丢弃的窗口，详见下节。 |
| N3 | **闭合** | `testConsumerCloseDuringFullDrainReturnsBeforeNextRead`。唯一消费者暂停读取，确认 L2 满且生产者等待，进入 draining 后限时调用 close，返回后才继续消费。 |
| 测试屏障 | **闭合** | `testUnwritableOldInputDiscardedStillKeepsHandoffBarrierEvenIfPromotedBeforeConsume`。`onBeforeAdopt` 等待第二或第三次读开始，确保对应权限变化已经处理并提交至 L1。 |

## 二、本轮新增阻断

### N2 · P1 — 已成功写出的补发输入可能被报告为丢弃

文件 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift`。

| 行号 | 实际行为 |
|---|---|
| `454–467` | 独立 Task 执行 `wire.write`，成功后返回 `.sent`，外层等待 `task.value`。 |
| `285–288` | 外层恢复执行后才移除队首并累加 `flushedBytes`。 |
| `302–313` | `settleHandoff` 将全部 `stagedBytes` 作为未发送字节，随后清空状态。 |
| `321–329,350` | `acceptHostExit` 可进入 `beginStop`，执行结算并结束反馈流。 |

**成立的反例时序**

```text
暂存三块输入 "a"、"bc"、"def"，合计 6 字节
→ 第一块 wire.write 成功，独立 Task 返回 .sent
→ 外层 flushHandoffLocked 尚未恢复执行
→ 读任务先进入 acceptHostExit → beginStop
→ settleHandoff 读取 flushedBytes = 0、stagedBytes = 6
→ 交付 discarded(6)，清空状态并结束反馈流
→ 补发函数恢复，第 286 行发现队列已空，退出
```

正确结果应为 `.flushed(1)` 和 `.discarded(5)`，实际可能得到 `.discarded(6)`。

这里存在两个独立的 actor 执行片段。写任务完成与外层更新队列之间，没有保证外层先于退出处理恢复执行的同步关系。

这违反了补定 §2 第 207 行关于按照**未发送字节数**交付丢弃反馈的要求，属于本轮新增结算逻辑直接引入的正确性问题。

#### 为什么现有测试没有排除该反例

`AirTTYTerminalAttachmentFlushTests.swift:19–67` 的屏障确实有效，但其覆盖的是：

- 第一块写入前阻塞，此时尚无成功写出的块。
- 第二块写入前阻塞，此时第一块已经完成 `retireFirst()` 和 `flushedBytes` 更新。

两个窗口均未经过「第一块写成功、外层尚未记账」时触发终止的交错。

**该阻断是静态源码审查结论，未通过新增测试实际复现。** 它与指定必测用例通过的事实并不冲突。

未在其余十项相关改动中发现新的可证实阻断。

## 三、验收证据核验

| 验收项 | 核验结果 |
|---|---|
| 分支及 HEAD | `refactor/p2-02b1a`，`3d456fd` |
| Go 全量及指定 race | PASS，10 个具名 Go 用例均有普通及 race 通过记录 |
| SwiftPM | 667 通过，1 跳过，0 失败 |
| TSan | 183 + 12 项通过，相关新增测试均有通过记录 |
| `check-unwired-hooks.sh` | PASS |
| direct | **PASS**，12/12 步骤通过 |
| MAS 首跑 | FAIL，既有基线及 AgentBroker 用例失败 |
| MAS 完整重跑 | FAIL，仅余允许的既有基线 |

三份归档 summary 均已与 `.build/test-all/` 下对应原始 summary 逐字节比较，一致。

## 四、非阻断列表

| 建议归属 | 事项 |
|---|---|
| P2-08 | N3 测试 `AirTTYTerminalAttachmentDrainTests.swift:439–459` 已固定 L2 满的必测窗口，但额外断言收到 17 个输出时，未独立确认第 17 个在升级前已进入 L1，存在偶发测试误报的可能。 |
| P2-08 | MAS 首跑 `TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth` 失败，完整重跑通过，原因尚未确定。 |
| P2-10 / MAS 门禁维护 | `testDaemonStderrWritesOver64KBWithoutPipeDeadlockAndReadsFailureDiagnosticFromOffset` 缺少 `netd.log`，与既有基线一致。 |

以上均不参与退回裁定。

---

**最终裁定：REJECT。**

唯一依据是本轮 N2 新引入的补发处置错误。其余十项保留闭合结论，不扩大复审范围。