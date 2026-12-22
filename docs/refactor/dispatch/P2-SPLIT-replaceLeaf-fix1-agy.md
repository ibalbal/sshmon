## replaceLeaf · 微修 1（agy，单进程）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 依据 `docs/refactor/dispatch/P2-SPLIT-replaceLeaf-review-codex.last.md`（Claude 裁定，Codex 确认）。主仓库，在现有未提交改动上修改。所有测试在前台运行，命令加 `timeout 900`。不要执行 kill / pkill，不读 `.git`，不运行 git。

1. **（P1）** `App/iOS/Stores/TerminalStore.swift:251` 的 `openSessionInRightSplit`：`replaceLeaf` 成功后显式调用 `tree.focus(sessionID)`，再统一 `updateLayout`。原因：「置于右侧分屏」的意图本来就包括聚焦新会话，与同函数的 1 叶、>2 叶分支一致；这是布局焦点，策略归 Store 的这个动作所有。UIKit 的 become / resign 仍由 `TerminalFirstResponderCoordinator` 独占，不要改动它。
2. 在 `App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift` 补回归：双屏且左叶聚焦时，把后台标签 C 置于右侧分屏，断言结果为 `[A, C*]`，焦点在 C。同一文件 `:181` 的 `matchesReplaced` 收紧为比较 split ID（`idA == idB`）。
3. 验证：`SSHMonIOS` 编译通过；在 iPad 和 iPhone 模拟器上跑 `--run-ios-unit-tests`，方法同 `p2-split-replaceLeaf.md` §3。P2-06A 全部用例通过。`P2-06A A7-Ops` 由 Claude 另行排查，本卡不处理。
4. 结果追加到 `docs/refactor/phase-2-evidence/p2-split-replaceLeaf.md`「微修 1」节后停止。
