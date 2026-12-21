# 06A 复审（续接你的审查会话）
06A 已按 `docs/refactor/dispatch/P2-06A-fix1-agy.md` 返工，报告 worktree `/Users/y/data/ios/sshmon-wt/p2-06a/docs/refactor/phase-2-evidence/p2-06a.md`「fix1」节（§0 列了与卡不同的设计取舍）。Claude 已读，请重点裁定：
- `TerminalStore` 收拢 `WorkspaceLayout`（含 `viewportSize`、`isPresenting`）与唯一 `updateLayout(_:)`，几何由 `TerminalSplitWorkspaceLayout.compute` 同时驱动渲染与可见集合/广播/通知——所有权是否合理，会不会出现视图几何与 Store 不一致的第二份状态。
- `TerminalStore.init(deliverInput:)` 默认 `{ $0.sendData($1) }`：是否属于为测试开的生产接缝（AGY-CODE-RULES §2），还是可接受的依赖注入；有无更好做法。
- `TerminalSplitTree.replaceLeaf(_:with:)`（App 内用公开 API 重建满树）是否等于复制树算法，是否应为 SSHMonCore 接口补充（质询）。
- `TerminalFirstResponderCoordinator` + `TerminalPaneResponderMountObserver`（`didMoveToWindow`/`layoutSubviews`）是否真正统一了交接、有无新的异步抢夺。
- Demo `#if DEBUG` 首次有效布局后单次开启广播。
另：你上轮 P0/P1 与证据缺口（A5 输入目标、A6 发送次数、A7 伴随可操作）是否闭合；是否引入新 P0/P1；是否残留补丁式写法。结论 APPROVE / REJECT。只读、不运行 git、只读改动片段、1 页内、中文。
