**REJECT（只读静态审查，未运行测试）**
- **P0** `WorkbenchCommandRouter.swift:372`、`WorkbenchTopBar+Menus.swift:138`、`TerminalTopToolbar+Menus.swift:134` 直接调用 `closePane`，绕过活跃分屏的结束确认，且未等结束结果就移除窗格。
- **P0** `WorkbenchM3Wiring.swift:318–341` 使用主窗口 `workbenchState` 捕获目标，副窗口的 Diff / CI 批注可投递到主窗口会话。
- **P0** `MacTerminalColdRestoreCoordinator.swift:215–245` 自动接回所有未认领的本机 PTY，未核验账号归属；`mesh/ptyhost/caller.go:74` 放行本机调用者，切号后可重现旧账号输出。
- **P0** `AppModel+WorkspaceSessions.swift:203–207` 分屏删除存档失败后，主窗格的「重试删除」调用整标签 `forgetRemoteTabConfirmed`，会误删其他窗格历史。
- **P1** `AppModel+PanelsAndAppearance.swift:59–61` 冷恢复只触发一次，启动时 daemon 身份尚未返回便退出；`AppModel.swift:301–323` 后续验证成功不会补恢复。
- **P1** `AppModel+TerminalColdRestore.swift:34–50,150–198` 未重建独立窗口，也未逐个保存副工作台窗口，重启丢失窗口归属和布局。
- **P1** `SSHTerminalSession+SplitPanes.swift:136–152` 跨服分屏恢复绕过专属工厂，沿用主窗格身份提供器，异节点合法存档会被 Core 拒绝。
- **P1** `DirectoryTracker.swift:46` 仅记录未验证的 `cd` 目标，未传给 SFTP；旧版无 OSC 7、提示符不含路径时的目录跟随丢失。