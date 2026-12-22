# 复审：05C-D 返工 1（只读；只报 P0 / P1，≤ 8 行，节省额度）
卡：/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-05C-D-fix1-agy.md；报告在 p2-05c-d.md 末尾「返工 1」一节（含 A.5 调用点清单）。

你上一轮报的 8 条，Claude 采纳了 7 条，对应卡中 A–E 五项，另外两条处理如下：
- 孤儿 PTY：改为整段删除自动接回；后台会话列表放到 05D。
- DirectoryTracker：转入 BACKLOG。

请核对两件事：
1. 采纳的 7 条是否都已修好。重点看：
   - MacTerminalCloseConfirmation.swift / MacConfirmedTermination：结束进程是否只能凭用户确认后生成的令牌执行；stop / stopSinglePane / 窗口关闭 / ⌘Q 是否都只做 detach。
   - captureActiveWorkbenchWriteTarget(in:) 的所有调用方。
   - retryForgetFailedPane。
   - observeMeshStatus 是否在账号激活时触发恢复。
   - 多窗口保存与重建，包括 persistWorkspaceLayoutManifest 里的 !isShuttingDown 判断：退出过程中逐个关窗时会触发保存，这个判断用来防止覆盖已保存的清单。
   - 跨服分屏工厂。
2. 返工有没有引入新的 P0 / P1。

Claude 初判：APPROVE。
