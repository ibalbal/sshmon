# P2-05D-1 · Workbench 状态按「App 级 / 窗口级」拆分（修 P1：副窗口改写主窗口选中）· Codex 实现

先读 `docs/refactor/cards/AGY-CODE-RULES.md`（含第 3 条锁规则），规则全部适用。
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-05d-1`
- 不运行 git，不读 `.git`，不读凭据。

## 用户可见的问题（P1，旧代码就有）
在副工作台窗口新建本机终端时，主窗口的选中项被改掉（`App/macOS/App/AppModel+WorkbenchSessions.swift:48`、`:285-299`）。

## 根因（同一类问题，一次整体修）
`App/macOS/Workbench/WorkbenchState.swift:130` 的 `WorkbenchState` 同时装了两类状态：
- **App 级**（整个 App 只该有一份）：`localPTYSessions`、`localSessions`、`localPTYRevision`、broker（`brokerCoordinator` / `isBrokerAuthoritative` / `brokerConnected` / `brokerLastError`）、`pendingApprovals`、`auditEntries`、`autoApprovedCount`、`workspaceAllowedRules`、各个 Store（diffReview / sourceControl / autopilot / worktree / orchestration / ecosystem / bot / quota）、`activeQuotaSnapshot`、`defaultHooksInstalled`、`onSpawnLocalPTYSession` 等等；
- **窗口级**（每个窗口一份）：选中项（`selectedSessionID` / `selectedBotID` / `selectedNodeID`）、侧边栏 / 伴随面板 / 宽度、`stageWidth`、各种 sheet 和 popover 的开关、`presentedRemoteSessionID` / `presentedSFTPHostID`、`isFullScreen`、`expandedNodeIDs` 等等。

每个窗口都会 new 一个 `WorkbenchState`（`AppModel+WorkbenchActions.swift:68`、`AppModel+TerminalColdRestore.swift:111`），App 级的东西实际只挂在主窗口那一份上，副窗口要用就去改主窗口的。

## 要求
1. 新建 App 级对象 `WorkbenchAppState`（名字可以更好），由 `AppModel` 独占，整个 App 只有一份。逐个字段归类，在报告里列一张表：每个字段 → 归 App 还是归窗口，以及理由。
2. `WorkbenchState` 只保留窗口级字段，可以改名为 `WorkbenchWindowState`。每个窗口持有自己的一份，同时引用唯一的 App 级对象。
3. 迁移所有调用方：
   - 注册会话时**只写注册表**；
   - 只有发起操作的那个窗口，才改自己的选中项；
   - 不要以任何方式回写主窗口。
   - 冷恢复、布局保存、命令路由、菜单栏、侧边栏、Bot、Diff 都要按新的归属来读写。
4. 删除旧的混合字段，不留兼容转发属性，也不留「主窗口状态」的便捷入口。如果确实需要「当前 key window」，从 `NSApp.keyWindow` 对应的窗口控制器去取。

## 测试（先 RED 后 GREEN）
- 副窗口新建本机终端：主窗口的 `selectedSessionID` 不变，副窗口选中这个新会话。
- 两个窗口各自选中不同会话、各自开关侧边栏，互不影响。
- 关闭副窗口后，App 级注册表里的会话仍然存在（会话不归窗口所有）。
- 冷恢复多窗口后，每个窗口的选中项各自正确。

## 不做
- 会话列表 UI，那是 05D-2。
- 不改 SSHMonKit / SwiftTerm / mesh。

## 交付
写 `docs/refactor/cards/P2-05D-1.result.md`：字段归属表、改动文件、删除的符号和 rg 零命中、RED/GREEN 结果。
你的沙箱跑不了 App 测试的话，就说明情况。双轨门禁由 Claude 跑。
节省额度：用 grep 定位。
