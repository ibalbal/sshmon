# B2a 拆卡审查（只读，新会话）
主仓库 `docs/refactor/cards/P2-02b2-B2a-common.md`、`P2-02b2-B2a-P.md`（OSC 9;4 进度）、`P2-02b2-B2a-S.md`（搜索）是 Claude 拆给两个 agy 进程**同时**执行的子卡，规格原文 `docs/refactor/dispatch/P2-02b2-agy.md` §4 §6 §12.1 §13 R2/R5。对照 worktree `/Users/y/data/ios/sshmon-wt/p2-02b2` 当前代码（B1 已完成）只回答：
1) 两卡「只能修改」是否真的互不重叠且各自足够完成目标？指出必须改却未列入、或会被另一卡同时改的文件（尤其 `TerminalStateGuard.swift`、`TerminalSessionTypes.swift`、`TerminalSessionEventHandler.swift`、`TerminalSessionParserDriver.swift` 中的搜索 / 进度入口、测试文件）。
2) 方案上是否有会导致补丁式实现的缺口（例如搜索需要的 guard 能力只能放进 `TerminalStateGuard.swift`、进度需要的状态字段在 `TerminalSessionTypes.swift`），给出最小调整。
3) 与 B1 / Q2 / 2b-1b-ii 已有机制（锚定选区、渲染撤权、历史只读）是否有冲突。
中文，1 页内，只读，不运行 git，只读相关片段，省额度。结论：可派发 / 调整后派发（列出改动）。
