你是 Codex，**只读审查，不改任何文件**，中文回答。这是 **P2-02b-1a 返工 3（收口）** 的**限定范围复审**，也是本卡最后一次审查。

**范围严格限定**（Claude 裁定的收敛规则）：
1. 只核对返工卡 `docs/refactor/dispatch/P2-02b1a-r3-codex.md` 列出的 11 项是否按「修法」闭合，且「必测」列的反例时序是否被确定性测试真实复现（屏障是否真的建立了该时序）。
2. 只审查本轮改动过的文件中与这 11 项相关的改动，判断是否引入**新的**正确性 / 死锁 / 数据丢失 / 权限问题。
3. 不重审其他代码，不提出新的设计意见；范围外发现一律列为非阻断（建议归属卡），**不得**作为 REJECT 理由。

代码：worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`（未提交）。结果：worktree 内 `docs/refactor/cards/P2-02.result.md`「2b-1a 返工 3（收口）」。证据：worktree 内 `docs/refactor/phase-2-evidence/p2-02b1a-r3-*`。上一轮复审：`docs/refactor/dispatch/P2-02b1a-r2review-codex.last.md`。

本轮改动的源码文件（按修改时间）：
- `mesh/connsvc/stream_pty_clause5_test.go`
- `mesh/connsvc/stream_pty_demo_test.go`
- `mesh/connsvc/stream_pty_generation_test.go`
- `mesh/connsvc/stream_pty_hosted.go`
- `mesh/connsvc/stream_pty_peer_transport.go`
- `mesh/connsvc/stream_pty_reconnect.go`
- `mesh/connsvc/stream_pty_restore_test.go`
- `mesh/ptyhost/arbitration.go`
- `mesh/ptyhost/attach_input.go`
- `mesh/ptyhost/attach_leg.go`
- `mesh/ptyhost/attach.go`
- `mesh/ptyhost/clause5_role_test.go`
- `mesh/ptyhost/clause6_close_test.go`
- `mesh/ptyhost/close_concurrency_test.go`
- `mesh/ptyhost/close_verdict.go`
- `mesh/ptyhost/create.go`
- `mesh/ptyhost/host.go`
- `mesh/ptyhost/pump.go`
- `mesh/ptyhost/session.go`
- `mesh/ptyhost/winch_unix_test.go`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYClientPTY.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYHandshake.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYStreamBuffer.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYStreamFrame.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Termination.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/ConnectionClient.swift`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYPTYHandoffBarrierTests.swift`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentDrainTests.swift`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentFlushTests.swift`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentOpeningDrainTests.swift`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBudgetTests.swift`

输出：11 项逐条「闭合 / 未闭合」+ 测试名；本轮引入的新阻断（如有）；最终裁定 **PASS（可合入并冻结 Connection 接口）** 或 **REJECT**；非阻断列表。
