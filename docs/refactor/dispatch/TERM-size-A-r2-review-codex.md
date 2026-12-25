# 二轮复审（只读，省额度，≤ 20 行）：TERM-size-A Rework 1 (R2)

你上一轮对 TERM-size-A Rework 1 指出剩余 2 项 P1（`docs/refactor/dispatch/TERM-size-A-r1-review-codex.last.md`）：
- P1-4：共享写入者在控制者延迟刷新期间提交新尺寸，被控制者旧附着尺寸覆盖。
- P1-7：`AttachStream` 预判控制者后释放 `s.mu`，并发恢复附着绕过 `sizeMu` 抢占控制权，导致最终为 observer 的请求已改实际尺寸；以及重复角色预判逻辑。
- P2：`stream_pty_ssh_test.go:707–713` `checkPTYOutputGen` 仍允许额外尺寸帧。

请核查 `/Users/y/data/ios/sshmon-wt/term-size-a` 当前 `git diff` 及新增测试：
1. P1-4：`session.go:sizeCommitSeq` + `arbitration.go:refreshSizeSeq` + `attach.go` + `size.go:sizeCommitRefreshController` + `TestSharedWriterResizeDuringControllerReplayNotOverwrittenByRefresh` 是否结构性关闭？
2. P1-7：`attach_leg.go:freshAttachWillBeControllerLocked` + `attach.go:openAttachmentWithSize` + `arbitration.go:claim_control` 全部在 `s.sizeMu` 串行边界内完成角色迁移与尺寸提交（`UpdateShare` 提前到锁外），加 `TestAttachStreamSerializesFreshControllerResizeAgainstResumedController`，是否结构性关闭且无死锁（`sizeMu -> s.mu / legMu / ioctlMu / windowsPTYHandle.mu`，无 `sizeMu -> Host.mu`）？
3. P2：`checkPTYOutputGenExact` 是否收紧所有已读 `outputSize` 的测试？注：`size_unix.go`/`size_windows.go` 仍为无引用的遗留未跟踪文件（待清理）。

按 P0 / P1 / P2 输出具体 `文件:行` 与结论（APPROVE / REJECT）。不要改文件，中文。
