## 06C-A · 返工 1（agy，worktree `sshmon-wt/p2-06c-a`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续。所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令（上一轮有后台任务，这次不允许）。不要执行 kill / pkill，不要读 `.git`，不要运行 git。

Claude 对报告 §7 质询的裁定：

### 1. 模拟器 presentedSnapshot：改到所有者处修，删除视图里的 `#if simulator` 分支
- 根因在渲染邮箱：`TerminalRenderSurfaceMailbox.handleNonScreenCompletion`（约 :345–375）在 `.simulator` 完成时丢弃了 `inFlightSnapshots` 中的快照，没有发布。
- 修法：在这个函数里，当 `event.kind == .simulator`、`event.succeeded` 且符合条件（eligible）时，按 `sceneRevision` 规则发布 `publishedSnapshot`，规则与 `handleGPUPresented` 相同。
  - `presentedTime` 保持 0，`lastPresentedSubmissionID`、帧率、延迟等诊断都不动，保持 B7 不变量。
  - `.headless` 不发布。
- 本块因此获准编辑 `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift` 及其对应测试，只限这一处改动。
- 删除 `MobileTerminalView.swift:315–343` 读取 `recentSubmissionRecords` 的 `#if targetEnvironment(simulator)` 分支。`presentedSnapshot` 在所有环境下都只转发 `renderSurface.latestPresentedSnapshot`。
- 测试：
  - 模拟器完成后，`latestPresentedSnapshot` 不为空，且 `presentedTime == 0`；
  - headless 完成后不发布；
  - 解绑 / 撤权后为 `nil`。

### 2. 删除 `defaultProvider`
- 删除 `MobileTerminalWindowRenderRegistry.defaultProvider` 和 `MobileTerminalView` 中依赖它的 `convenience init(frame:)`。只保留显式注入的指定初始化器。
- 唯一的 registry 实例由 App 持有，06C-D 负责注入。在报告的「留给其他块的编译断点」里补上这一条（归 06C-B / 06C-D）。

跑 iOS 模拟器 `MobileTerminalMetalHostTests`、SwiftTerm 全量（macOS + iOS 模拟器）和 `scripts/check-unwired-hooks.sh`。在报告末尾追加「返工 1」，然后停止。
