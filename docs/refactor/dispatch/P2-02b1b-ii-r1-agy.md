P2-02b-1b-ii 返工 1（唯一一轮）。在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b-ii` 当前改动上继续，不要从头开始。

**唯一依据**：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1b-ii-review-codex.last.md` 第二节 B1–B9（文件:行与场景）、第四节测试与证据问题、第六节返工清单（A Store 与资格 / B 冷恢复与生命周期 / C 快照与保存状态 / D 证据与维护）。B1–B4（账号与授权隔离）优先。禁止扩大到 Connection、SwiftTerm 或 App 生产迁移。

要求：
- 每条先写在当前补丁上会失败的确定性测试并保存原始失败日志（`phase-2-evidence/p2-02b1b-ii-r1-red-*.log`），再修复；结果逐条「修复前失败日志 → 修复 → 测试名」。
- 「已经成立的实现」（第三节）保持不变，不重写主链路。
- 验收：SSHMonKit、SwiftTerm、定向 TSan（0 竞态）、真实 netd R1–R3、Release Bench 编译、`./scripts/check-unwired-hooks.sh`、`./scripts/test-all.sh` direct **PASS**。
- 结果追加 `docs/refactor/cards/P2-02.result.md`「2b-1b-ii 返工 1」，证据前缀 `p2-02b1b-ii-r1-*`；契约不足以实现的写「质询」并停在该项。
- 约束：只用 Gemini 4 Neon (XHigh)，**禁止切换到任何其他模型**；最多 3 个子 agent（按 A/B/C 分组，文件唯一归属）；不要 monitor；不 commit、不 push；不要用读文件工具读取 `.git`；遇弹窗或锁屏只记录不等待。
