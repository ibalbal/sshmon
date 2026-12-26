# 增量核查（只读，省额度，≤ 10 行）：TERM-size-A 自然退出与 `openAttachmentWithSize` 竞态修复

你在 R3/R4（`TERM-size-A-r3-review-codex.last.md`、`TERM-size-A-r4-review-codex.last.md`）已给出 APPROVE。
随后独立审计发现一处 P1 回归：快速退出的进程在 `openAttachmentWithSize` 调用 `applyAndRecordSizeLocked` 期间自然退出时，原实现存在两个窗口导致附着被错误拒绝并丢失已缓冲输出、退出码与 OpenSSH `ClassifyExit`：
1. `mesh/ptyhost/session.go` `readPTYLoop` 先调用 `_ = s.pty.Close()` 再在 `s.mu` 下置 `s.exited = true`，导致因 `Close()` 失败的 `Resize`/`RefreshSize` 仍可能观测到 `s.exited == false`；
2. `mesh/ptyhost/attach.go` `openAttachmentWithSize` 在 `applyAndRecordSizeLocked` 返回 `ErrSessionClosed` 或 `os.ErrClosed` 时未区分自然退出（`s.exited && !s.closed && !s.closing`）与真正的会话关闭/在线 ioctl 失败，直接拒绝附着。

本次增量改动仅限 3 个文件：
- `mesh/ptyhost/session.go:166-190`：`readPTYLoop` 在 `s.pty.Wait()` 后先在 `s.mu` 下置 `s.exited = true; s.exitCode = code`，再调用 `_ = s.pty.Close()`，随后再执行 `publishLocked`、`exitedTimer` 与 `broadcastLocked`。
- `mesh/ptyhost/attach.go:183-199`：`openAttachmentWithSize` 在 `applyAndRecordSizeLocked` 返回后统一于 `s.mu` 下先跑 `validateAttachOpenLocked`（拒绝已关闭/关闭中会话），再仅于 `!s.exited` 时拒绝非延迟错误；自然退出则继续 `openAttachmentLocked` 交付 `outputSize`、缓冲输出与 `PTYFrameExit`。
- `mesh/ptyhost/size_test.go`：清理两处无用 `m.now` 钩子、将 `TestConcurrentTakeoverAndRefreshCannotOverwriteNewerSize` 中 `s.mu` 自旋替换为 `blockingResizeHandle.notified` 通道同步，并新增确定性回归测试 `TestAttachStreamNaturalExitDuringResizeDeliversOutputAndExit`。

请只读核查这 3 处增量改动是否安全、有无副作用或锁/生命周期回归（含 `Session.Terminate`、`runAttachmentPump`、`streamHostedPTY`），给出最终结论（APPROVE / REJECT）。不要改文件，中文。
