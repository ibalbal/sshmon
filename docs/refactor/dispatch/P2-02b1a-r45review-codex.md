你是 Codex，**只读审查，不改任何文件**，中文回答。这是 P2-02b-1a 合入前最后一次**限定范围**复审，只看返工 4（N2 结算）与返工 5（主动 detach 时排队输入缺最终处置）的改动。

范围：worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a` 中下列文件里与这两项相关的改动：
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYClientPTY.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYHandshake.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Termination.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift`
- 测试：`AirTTYTerminalAttachmentFlushTests.swift`、`AirTTYTerminalAttachmentOpeningDrainTests.swift`、`ConnectionPTYSessionsTests.swift`

依据：worktree 内 `docs/refactor/cards/P2-02.result.md` 的「2b-1a 返工 4」「2b-1a 返工 5」两节；卡 `docs/refactor/dispatch/P2-02b1a-r4-codex.md`、`P2-02b1a-r5-codex.md`；契约 §2「2b-1a 阻断修复补定」3、4、6、8 条。

只回答：
1. N2 与 detach 处置是否闭合；测试屏障是否真实建立所述时序。
2. 这两轮改动是否引入新的正确性 / 死锁 / 数据丢失问题（尤其：内部换链与主动 detach 的区分是否会让换链时错误丢弃输入；`detach()` 是否会因等待反馈而在满 L2 时挂起）。
3. 裁定 **PASS（可合入）** 或 **REJECT**（只能基于 1、2）。范围外意见列为非阻断。
