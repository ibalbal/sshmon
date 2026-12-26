# 增量核查（只读，省额度，≤ 10 行）：TERM-size-A `stream_pty_openssh.go` `unlink()` 修复

你上一轮（`docs/refactor/dispatch/TERM-size-A-r3-review-codex.last.md`）已对 TERM-size-A Rework 1 给出 APPROVE（0 P0, 0 P1）。
随后的 `--only go` 门禁暴露了一处因首次立即发 `outputSize` 放大的既有 OpenSSH 退出竞态：`mesh/connsvc/stream_pty_openssh.go:95` 原先丢弃了 `b.owner.Track(ticketCancellation(terminate))` 返回的 `unlink`，导致 OpenSSH 认证失败退出（`<-pty.Done()`）后清理 goroutine 调 `b.Close()` 误触发 `host.TerminateIfMatch` 终止会话，`runAttachmentPump` 在写完 `outputSize`、尚未走到 `s.exited`/`WriteExit` 前被踢出，返回 `cancelled` 而非 `authRequired`。
已在 `mesh/connsvc/stream_pty_openssh.go:95-108` 捕获 `unlink` 并在 `<-pty.Done()` 后、`b.Close()` 前调用 `unlink()`（与 `openssh_runtime.go:81,121` 一致）。

请只读核查这一处增量改动是否安全、有无副作用或回归（含 `s.Close()` 关停、作用域失效终止、退出记录保留），给出最终结论（APPROVE / REJECT）。不要改文件，中文。
