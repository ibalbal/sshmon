# P2-02b-2 B2a-S · fix1b 微修（agy）

**先读主仓库 `docs/refactor/cards/AGY-CODE-RULES.md`**，再读复审 `docs/refactor/dispatch/P2-02b2-B2a-rereview-codex.last.md`。只在 `/Users/y/data/ios/sshmon-wt/p2-02b2` 工作。

## Claude 裁定：滚动位置的所有者是 guard
Core 的 `state.scroll` 只是 guard `scrollState` 的发布镜像（现有代码在 `TerminalSessionCore.swift:452`、`TerminalSessionLifecycle.swift:247`、`TerminalSessionRestoration.swift:352` 都是「从所有者读取再发布」）。搜索完成时也必须如此：

1. `TerminalSessionSearch.swift` `finalizeSearchOutcome`：**每次**搜索 / 导航请求完成（含 `.superseded`、空查询、无匹配、命中已可见）都从 `stateGuard.scrollState` 读取实际位置；与 `state.scroll` 不同才推进 `scrollRevision` 并 `applyDirectState` 发布。不再以 `outcome.didScroll` 作为同步条件；若 `didScroll` 因此在 Core 无人使用，删除该字段及其在 SwiftTerm 提交结果中的仅为此存在的赋值（若 SwiftTerm 测试仍以它断言行为，保留并在报告说明）。
2. 删除 `TerminalSessionCore.swift:120` 的死属性 `searchGeneration`（本轮对你开放此一行）。

## RED → GREEN
复审反例：旧查询把 guard 滚到第 1 行后被新查询取代，新查询为空 / 无匹配 / 命中已可见（`didScroll == false`）→ 最终 `state.scroll` 必须等于 guard 实际位置。三种都写确定性用例，先失败后通过。跑 S 的搜索定向（SwiftTerm + SSHMonKit）与同过滤器 TSan 各一次。报告追加到 `docs/refactor/phase-2-evidence/p2-02b2-B2a-S.md`「fix1b」节（含 AGY-CODE-RULES §4 自查）后停止。不读 `.git`、不运行 git。
