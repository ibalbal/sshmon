VERDICT: REJECT (P0: 0 | P1: 0 | P2: 2)

Round 6 的三个原始反例均已修复，但 Creator 严格一次性契约仍存在一个失效窗口，新增并发测试也存在覆盖缺口。

## P2 #1 — 请求作废时提前释放单飞句柄，允许重复提交

**位置**

- `TerminalSessionControl.swift:42–47,57–70,165,189–191`
- `TerminalSessionCore.swift:71–75`

**反例**

1. E1 的首次 Creator 请求已进入 transport，实际发送完成，但尚未返回 `true`。
2. 调用 `invalidateControlRequest()`，取消任务并立即清空 `inFlightInitialClaim` 和 `pendingControl`。
3. transport 尚未响应取消，此时 `hasSubmittedInitialClaimOnWire` 仍为 `false`。
4. 在同一 Core 仍满足 admission 条件时，再次调用 `claimInitialControlOnce`。
5. 第二次请求通过检查并发送。第一次 transport 随后返回 `true`，最终产生两次 wire 提交。

Swift 任务取消是协作式的，不能保证 transport 已经停止或尚未发送。

限定文件内无法确认生产生命周期是否允许此时重新进入，因此按内部契约缺口列为 P2。

**建议**：让在途请求持续独占 Creator 资格，直至 transport 结果结算。作废操作可以取消任务，但不应提前释放尚未结算的提交资格。

## P2 #2 — 新增并发回归测试可能退化为串行验证

**位置**

- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalInputLatencyRegressionTests.swift:697–701`

**反例**

1. 第一次请求阻塞在 `releaseClaim.wait()`。
2. 创建第二个 Task 后仅执行一次 `Task.yield()`。
3. 调度器允许测试任务先恢复并释放第一次请求。
4. 第一次请求完成并消耗提交资格后，第二次调用才进入检查，返回 `.unavailable`。
5. `wireCount == 1` 仍然成立，测试通过。

此外，即使将同目标并发复用错误地改为直接返回 `.unavailable`，当前测试仍可能全绿，因为两个调用结果均被丢弃。

**建议**：使用确定性同步屏障确认第二次调用进入复用路径，并断言两次调用取得一致的有效结果及 `wireCount == 1`。

## Round 6 复核

| 原问题 | Round 7 结论 |
|---|---|
| P1 缓存复用导致多行移动误判 | 通过 |
| P2 缺失连接服务导致等待标志悬挂 | 通过 |
| P2 E1→E2 并发重复提交 | 原反例通过，作废窗口仍有缺口 |
| 基线既有 `.policyDenied` 跨目标投递 | 按 #195 排除，不计入裁决 |

已确认分支及基线 `ef6f1395`，限定路径 `git diff --check` 通过。两个未追踪的回归测试文件均已直接审阅。

本轮仅执行静态只读复审，测试结果采用你提供的证据，未重新运行测试，未修改任何文件。