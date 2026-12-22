## B2c fix2b · 换代只在一个点判断（agy，单进程；微修）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 依据 `docs/refactor/dispatch/P2-02b2-B2c-fix2-review-codex.last.md`（Claude 提出简化，Codex 确认，并指出现有多入口导致的 P1）。worktree `/Users/y/data/ios/sshmon-wt/p2-02b2c`，在现有未提交改动上修改。**所有测试在前台运行。** 不读 `.git`、不运行 git、不跑 test-all.sh。

**目标**：换代只关心「另一个 PTY 或 shell 产生的字节是否写进了缓冲区」，所以只在一个点判断。

1. `PTYOutputIdentity` 只保留一个推进入口：每个**非空、非合成**的输出段在第一次 feed 之前，比较它的生产身份与上一次实际喂入的是否相同，不同就推进一次。
   - 生产身份 = 附着身份 + 段的 `shellGeneration`。
   - 附着身份取自 parsed attachment：托管 PTY 用 `ptySessionID`；非托管用附着身份；`replacedSession` 视为另一个身份。
2. **删除**控制事件驱动的语义换代，包括 `observeAttached`、`observeShellReplaced`、`observeReplayEnded` 中推进代次的部分，以及 `observeColdRestore` 的推进。
   - 附着事件只负责记录「下一段字节的附着身份」，不推进代次。
   - 冷恢复依靠引擎已有的哨兵 0 和活动块清理。
   - 输入安全（可写代次）和探测撤销逻辑保持不变，它们不属于语义换代。
3. **P1 回归**：G1 的 C 已解析 → 收到 `shellReplaced(G2)` → 仍属于 G1 的实时 D 到达。断言 G1 块正常完成，完成事件交付一次，输出可读。修改 `TerminalSemanticSnapshotTests.swift:493–495` 中「控制帧立即失效」的断言：控制帧本身不再使输出失效，G2 的第一段字节喂入后才失效。
4. 删除的方法和分支 grep 零命中。

验证：SSHMonKit 与 SwiftTerm B2c 定向测试 + 同过滤器 TSan；B1 / B2a / B2b 定向不回归。报告追加到 `docs/refactor/phase-2-evidence/p2-02b2-B2c.md`「fix2b」节后停止。
