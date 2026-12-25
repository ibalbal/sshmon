# 三轮复审（只读，省额度，≤ 15 行）：TERM-size-A Rework 1 (R3)

你上一轮（`docs/refactor/dispatch/TERM-size-A-r2-review-codex.last.md`）已确认 P1-7 关闭，仅余 1 项 P1 与 2 项 P2：
1. P1-4：`ErrPTYSizeDeferred` 未递增序号，SSH 断线期共享写入者提交 120×35 后，控制者延迟刷新仍会覆盖 `desired`。
   → 已修：`session.go:sizeIntentSeq` + `sizeCommitSeq`，`applyAndRecordSizeLocked` 在 `ErrPTYSizeDeferred` 时递增 `sizeIntentSeq`（不递增 `sizeCommitSeq`），`sizeCommitRefreshController` 在 `sizeIntentSeq != refreshSizeSeq && sizeIntentSeq != sizeCommitSeq` 时跳过刷新不覆写挂起意图；新增 `TestSharedWriterDeferredResizeDuringControllerReplayPreserved`。
2. P2-1：`stream_pty_ssh_test.go:227` 已改用 `checkPTYOutputGenExact`，严格断言同尺寸重连不重复宣告 `outputSize`。
3. P2-2：`size_test.go` `TestAttachStreamSerializesFreshControllerResizeAgainstResumedController` 已用无竞态 `Host.now` 钩子 + `resumedAtLock` 栅栏确认恢复附着在释放前已进入竞争窗口。

请只读核查 `/Users/y/data/ios/sshmon-wt/term-size-a` 当前 `git diff` 与 `size.go` / `size_test.go`：
以上 1 项 P1 与 2 项 P2 是否全部关闭？有无新引入的 P0/P1？输出 `文件:行` 与最终结论（APPROVE / REJECT）。不要改文件，中文。
