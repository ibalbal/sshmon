# replaceLeaf 窄审（新会话）
项目：AirTTY 终端 App。卡 `docs/refactor/cards/P2-SPLIT-replaceLeaf.md`；agy 交付见主仓库未提交 diff：`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift`（新增 `replaceLeaf`，用 `mapLeaves` 实现）、对应测试，以及删除 `App/iOS/Terminal/TerminalSplitWorkspaceView.swift` 里的 App 侧整树重建扩展。报告 `docs/refactor/phase-2-evidence/p2-split-replaceLeaf.md` 第 5 节。
Claude 裁定：实现 APPROVE。质询 1：旧扩展替换后总是聚焦新叶；Core 版只在替换焦点叶时移动焦点。因此 `App/iOS/Stores/TerminalStore.swift:251` `openSessionInRightSplit` 在左叶聚焦时，焦点会留在左侧。这与同函数的 1 叶、>2 叶分支（都聚焦新会话）不一致，属于用户可见回退。我准备派一个微修：在该动作中替换后显式 `tree.focus(sessionID)`，因为「置于右侧分屏」的意图本来就包括聚焦，所有者是 Store 的这个动作；并补上左叶聚焦这条分支的测试。
只回答：实现有无 P0 / P1；我对质询 1 的裁定是否正确，焦点的所有者是否应该在这里（注意 iOS 由 `TerminalFirstResponderCoordinator` 独占 become / resign，tree.focused 是布局焦点）。5 行以内，中文，只读，不运行 git。
