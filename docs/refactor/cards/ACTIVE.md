# 正在执行的任务卡与文件占用（Claude 维护）

| 卡 | 执行方 | 占用范围 | 状态 |
| --- | --- | --- | --- |
| P2-02b-2 B1 输入 | Codex（用户指定收尾）；worktree `../sshmon-wt/p2-02b2` | SSHMonKit Terminal 输入 / 控制 / 投递 / 跟随 | ✅ 合入 4b1dd2b，主线双轨 PASS（2026-12-21） |
| P2-02b-2 B2a-P 进度 / B2a-S 搜索 | agy ×2（neon xhigh，无 /swarm）；同一 worktree `../sshmon-wt/p2-02b2` | 见 [P](P2-02b2-B2a-P.md)、[S](P2-02b2-B2a-S.md) 文件白名单，互不重叠 | 两个 agy 执行中（2026-12-21） |
| P2-06-0 公共基线 | agy（单进程）；worktree `../sshmon-wt/p2-06`（分支 `refactor/p2-06`） | [卡](../dispatch/P2-06-0-agy.md)：`TerminalStore(+Appearance)`、控制器扩展字号入口、`TerminalTabStrip` 字号按钮 | ✅ 48e16d9（行为不变的职责提取，Claude 已读 diff） |
| P2-06A 分屏 / P2-06B 外观 | agy ×2；worktree `../sshmon-wt/p2-06a`、`p2-06b`（从 06-0 提交切出） | 见 [06A](../dispatch/P2-06A-agy.md)、[06B](../dispatch/P2-06B-agy.md) 文件归属，互不重叠 | 两个 agy 执行中；06A 模拟器 iPad Pro 11 + iPhone 16 Pro，06B iPad Air 11 + iPhone 16（2026-12-21） |

各卡完成情况见 [TASKS.md](../TASKS.md)。
