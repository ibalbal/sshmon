# B2c fix2b 窄审（续接）
agy 已按 `dispatch/P2-02b2-B2c-fix2b-agy.md` 修改：`PTYOutputIdentity`（`TerminalSessionSemantics.swift:1–65`）只剩 `recordAttachment`（只记录身份，不推进）和 `prepareNonEmptyOutputFeed`（`ParserDriver.swift:213`，唯一推进点）；控制事件驱动的推进和 Core 冷恢复推进已删除；补了 G1 C → shellReplaced(G2) → G1 D 的乱序回归。SSHMonKit 191/0、SwiftTerm 99/0，TSan 干净。
Claude 裁定 APPROVE：首段（lastFed 为 nil）不推进是对的，冷恢复块用哨兵 0，新块用 1，不会重合；非托管重连每次 attachEpoch 都不同，必然推进；同一托管 PTY 回放不推进。
只回答：上轮 P1 是否闭合，有无新 P0/P1。APPROVE / REJECT，5 行以内，中文，只读，不运行 git。
