P2-02b-1b-ii 收尾 1（按 Codex 最小收尾清单，非新返工轮）。在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b-ii` 当前改动上继续，不要从头开始，不重写主链路。

**唯一依据**：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1b-ii-r1review-codex.last.md` 第三节 P0-1、P0-2、P0-3、P1-1、P1-2、P1-3、P1-4（文件:行与场景）与第八节分组；第五节已闭合的五项修复与既有实现保持不变。
分三组（每组一个子 agent，文件唯一归属，开始前在 progress 写明）：
- **A 删除与身份失效**：P0-1、P0-2、P1-1 —— 删除资格绑定完整会话身份与失效代次（含未启动时的显式 PTY 校验）；成功忘记后公开 Store 保存不得复活存档；无法确认归属时不得报 `.forgotten`（区分读取失败并可重试）。
- **B 恢复撤权与初始化**：P0-3、P1-4 —— 撤权后立即读取公开帧 / Reader 启动前撤权 / 迟到连接全部拒绝；账号撤权回调注册与注销无跨队列竞态（TSan 证明）。
- **C 容量提交一致性**：P1-2、P1-3 —— 多项淘汰失败不丢旧档、未完成提交对读取方不可见、中断后重建收敛；共享协调器初始扫描完成前不可被使用（同目录并发首次初始化）。
顺带处理第七节非阻断 2（TSan 子进程 stderr 读取 / 归档失败直接使测试失败）与 4（显式保存有界合并，删除未使用的 `inFlightExplicitSave` 或接通它）。

要求：每项先写在当前补丁上会失败的确定性测试并保存原始失败日志 `phase-2-evidence/p2-02b1b-ii-c1-red-*.log`，再修复；结果追加 `docs/refactor/cards/P2-02.result.md`「2b-1b-ii 收尾 1」逐条「失败日志 → 修复 → 测试名」。验收：SSHMonKit 全量、SwiftTerm 全量、定向 TSan 0 竞态、真实 netd R1–R3、Release Bench 编译、`./scripts/check-unwired-hooks.sh`、`./scripts/test-all.sh` direct **PASS**。证据前缀 `p2-02b1b-ii-c1-*`。
约束：只用 Gemini 4 Neon (XHigh)，**禁止切换到任何其他模型**；最多 3 个子 agent；不要 monitor；不 commit、不 push；不要用读文件工具读取 `.git`；遇弹窗或锁屏只记录不等待；规格缺口写「质询」并停在该项。
