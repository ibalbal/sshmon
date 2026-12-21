# P2-02b-2 B2a-S · fix1c 微修（agy）

**先读主仓库 `docs/refactor/cards/AGY-CODE-RULES.md`**，再读复审 `docs/refactor/dispatch/P2-02b2-B2a-rereview2-codex.last.md`。只在 `/Users/y/data/ios/sshmon-wt/p2-02b2` 工作。

## Claude 裁定：`scrollRevision` 只表示「用户滚动意图的受理顺序」
- 它只在 MainActor **受理**一个滚动意图时推进：用户滚动、输入跟随受理、`search` 受理（已有，`TerminalSessionSearch.swift` 约 245 行）、当前代次的 `moveSearch` 受理（已有）。
- **镜像同步不是意图**：`finalizeSearchOutcome` 从 guard 同步 `state.scroll` 时不得推进 `scrollRevision`（删除该处的 `scrollRevision &+= 1`），只发布状态。
- 检查 Core 其他「从 guard 读回 scrollState 再发布」的位置，若也推进了 `scrollRevision`，按同一原则处理并在报告列出（只改搜索与镜像相关处；其他文件若需改，写质询）。

## RED → GREEN
复审反例：旧搜索已滚动 guard → 新空查询取代 → 用户键入（跟随捕获当前 revision）→ 旧搜索返回 `.superseded` 并同步镜像 → 跟随仍须执行回底。再保留 fix1b 的三个镜像反例与原有「搜索受理使先前跟随失效」用例全绿。跑 S 搜索定向 + 输入跟随相关（`TerminalSessionB1bTests`、`TerminalAppearanceStoreTests`）与同过滤器 TSan 各一次。报告追加「fix1c」节（含 AGY-CODE-RULES §4 自查）后停止。不读 `.git`、不运行 git。
