# 返工复审（只读，省额度，≤ 25 行）：TERM-size-A Rework 1

你上一轮对 TERM-size-A 给出 REJECT（`/Users/y/data/ios/sshmon-wt/term-size-a/docs/refactor/dispatch/TERM-size-A-review-codex.last.md`，6 项 P1 + 4 项 P2）。
返工已在 `/Users/y/data/ios/sshmon-wt/term-size-a`（未提交，`git diff` 及新增文件 `mesh/ptyhost/size.go`、`size_test.go`、`mesh/proto/pty_output_size_test.go` 可看）。
注：Grok 初版遗留的两个未跟踪文件 `mesh/ptyhost/size_unix.go`、`size_windows.go` 因 `rm -f` 权限弹窗超时暂未删除，已无任何调用方引用 `appliedPTYSize`，会在提交前清理，请忽略它们本身的存在（核查无引用即可）。

请逐项对抗核查：
1. 你上一轮的 6 项 P1（静默冷恢复漏发尺寸、SSH 重连覆盖较新 resize、SSH 新旧 leg 的 applied 串用、控制权移交/延迟刷新覆盖较新尺寸、SSH 提前发布未启动 shell、SSH 启动丢失取消保护）以及额外的 P1 #7（`AttachStream` `CommitSize` 失败未走 `rejectAttach`/`hooks.Open` 且提前踢旧 leg / 发陈旧 presence）是否全部结构性解决？
2. P2（`AppliedSizeReporter` + 去掉 Windows 全局 clamp、SSH 1 列归一、`unixPTYHandle.RefreshSize` 顺序、测试补全与收紧）是否到位？
3. 有无新引入的 P0/P1 竞态、死锁（检查 `Session.sizeMu -> s.mu / legMu / ioctlMu / windowsPTYHandle.mu`）或补丁写法？

给出具体 `文件:行` 与结论（APPROVE / REJECT）。不要改文件，中文。
