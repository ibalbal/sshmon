你是 AirTTY 重构执行代理（agy），在**独立 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b`**（分支 `refactor/p2-02b1b`，基线为 P2-04 合入后的 HEAD）执行 **P2-02b-1b 第 i 段：`TerminalSessionCore` 会话核心**。只在该 worktree 内改文件；主工作区只读。

规格：`docs/refactor/dispatch/P2-02b1b-codex.md`（原卡，执行方改为你）+ 卡末「规格就绪补定」1–7 条。**本段范围**：原卡第 1 节（字节路径、屏障、回放副作用隔离、插件与探测、状态发布、视口与搜索）、第 2 节（SwiftTerm `resetParserState()` 与 `selectionSnapshot()`，放独立扩展文件）、补定 1–7。**不做**：第 3 节存档与冷恢复、补定 8（属第 ii 段）；Core 的存档入口本段不暴露（不留空壳）。
验收：原卡第 4 节中与存档无关的全部项（输出上屏、插件状态、OSC 133、备用屏、DEC 2026、`.send` 回写、`shellReplaced` 与重连信号、`pendingInputBytes`、回放副作用全集、主线程不阻塞与 50 MiB 吞吐 ≥ 3.42 MiB/s、TSan），加补定 1–7 各至少一条确定性测试；`./scripts/test-all.sh`（direct）须 PASS。
结果写 `docs/refactor/cards/P2-02.result.md` 新节「2b-1b-i」，证据 `docs/refactor/phase-2-evidence/p2-02b1b-i-*`。规格有缺口：写进结果「质询」并停在该项，不要自行改契约或 Connection。

执行约束（节省配额）：只用 Gemini 4 Neon (XHigh)；**不要 monitor 子 agent**，最多 3 个子 agent，按文件归属拆分（共享类型由主 agent 先写）；不 commit、不 push；构建目录 `.build/p2-02b1b*`；遇系统弹窗或锁屏只记录不等待。
