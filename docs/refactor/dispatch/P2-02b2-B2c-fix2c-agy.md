## B2c fix2c · 门禁挂起回归（agy，单进程）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** worktree `/Users/y/data/ios/sshmon-wt/p2-02b2c`（分支已提交到 `c1cb5085`）。**所有测试在前台运行，并且每条命令都加 `timeout`。** 不读 `.git`、不运行 git、不跑 test-all.sh。

## 现象（Claude 实测）
- `swift test --package-path Packages/SSHMonKit --filter "TerminalCheckpointClosureGroupBTests/testP14"`：在 B2c 分支上 **15/15 挂起**，CPU 为 0；在主线 `refactor/p1-03` 上 3/3 通过，每次约 0.07 s。
- 进程采样显示所有线程空闲，主线程停在 `XCTWaiter`，说明某个 `await` 永远不会恢复。测试在 B2c 之前就已存在（`TerminalCheckpointClosureGroupBTests.swift:317`）。很可能卡在 `core.waitUntilParserIdle()`（`TerminalSessionParserDriver.swift:338–355`），或者卡在它之前的初始化 / 退出登录交叠中。
- 可疑改动：B2c 让探测计时器无条件启用（`TerminalSessionProbes.swift` 删除了 `minProbeInterval` 的门槛，加入常驻的 `portProbe`），以及 `TerminalSessionCore.swift:211` 新增的 `applySemanticSummary`、`TerminalSessionRestoration.swift` 的改动。这只是线索，请自己定位，不要照猜测去改。

## 要求
1. 先定位根因：加临时日志或二分都可以，交付前删除。在报告里写明是哪一个 await 不再恢复、为什么。
2. **修生产代码的根因，不改这个测试**：不放宽、不跳过、不加超时绕过。如果结论是测试本身错误，写明证据并停下，由 Claude 裁定。
3. 若根因是「探测计时器常驻」：端口提示应当和其他提示一样，只在有输出活动时调度，空闲会话不能有常驻计时器。请在同一个所有者（`TerminalSessionProbes`）里结构化地解决。
4. 验证：SSHMonKit **全量** `swift test`（不是定向测试，B2c 前几轮都只跑了定向测试，所以漏了这个问题），加 SwiftTerm 全量，加同过滤器 TSan。P14 连续 20 次通过。
5. 报告追加到 `docs/refactor/phase-2-evidence/p2-02b2-B2c.md`「fix2c」节后停止。
