**REJECT。有一项 P1，建议采用你的单点简化。**

1. **简化成立，但保留附着身份来源。** `AirTTYPTYFrameSplitter.swift:240–265` 对 live、replay 都按真实输出代次切段，shell 横幅也走此路径。synthetic 虽然进入 `feed`，但生产端仅生成终端恢复控制序列（`mesh/ptyhost/budget.go:32`），不含业务文本。segment 自身不携带 host，需从 parsed attachment 取得，保留托管 `ptySessionID`、非托管附着身份及 `replacedSession` 的区分。冷恢复已有引擎清除活动块及哨兵机制，可以删除 Core 重复推进。

2. **P1：当前实现可能漏掉真实完成事件。** `mesh/ptyhost/pump.go:56–63,131–132` 优先发送 `shellReplaced`，旧代已产生的输出仍可能随后交付。反例：G1 的 C 已解析 → 收到 `shellReplaced(G2)` → 收到仍属于 G1 的实时 D。`TerminalSessionSemantics.swift:106–111` 提前清除了活动块，`:130–140` 即使切回 G1 也无法恢复，真实 D 被当作孤立标记丢失。契约 §2 明确可写代次仅用于输入安全。

**最小返工**：只在非空、非合成段首次 feed 前比较实际生产身份。删除控制事件驱动的语义换代，保留原有输入安全与探测撤销逻辑。补上述乱序回归，并修改 `TerminalSemanticSnapshotTests.swift:493–495` 对控制帧立即失效的断言。

未发现新的 P0。