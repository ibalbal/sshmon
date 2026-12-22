# 正在执行的任务卡与文件占用（Claude 维护）

| 卡 | 执行方 | 占用范围 | 状态 |
| --- | --- | --- | --- |
| P2-02b-2 B1 / B2a | — | — | ✅ B1 合入 4b1dd2b；B2a 合入 12dfe5b，主线 direct 20261221-212715-40868 / mas 20261221-211041-36575 PASS |
| P2-02b-2 B2b 引擎配置 | — | — | ✅ 合入主线 |
| P2-02b-2 B2c 语义 / 完成 / 端口 | — | — | ✅ 合入 34d15d5 |
| 接口补充 replaceLeaf | — | — | ✅ 2026-12-22 |
| B1 回归 · 旧控制器指定投递 | — | — | ✅ 2026-12-22（f4a0c00–bf59a5b，direct/mas PASS） |
| P2-0506-pre 共用接口 | — | — | ✅ 2026-12-22（e4efe26） |
| 05C-0 / 06C-0 边界契约 | — | — | ✅ 2026-12-22（63b907f / 60c2aee，direct/mas PASS） |
| 05C / 06C Wave 1（A/B/C × 2） | — | — | ✅ 六块均已提交到分支，并分别合入 `refactor/p2-05c-d` / `refactor/p2-06c-d` |
| P2-0506 确认绑定目标（内核） | — | — | ✅ 2026-12-22 合入 4731169；direct 20261222-214145-26274 PASS，mas 20261222-215738-59818 PASS（首轮 mas 被 Go 偶发失败挡下） |
| 05C-D Mac 集成 | agy（worktree `sshmon-wt/p2-05c-d`） | App/macOS、App/Tests，见 [卡](P2-05C-D.md) | 执行中（2026-12-22） |
| 06C-D iOS 集成 | agy（worktree `sshmon-wt/p2-06c-d`） | App/iOS、Config/iOS-Info.plist、test-all.sh 中 iOS 部分，见 [卡](P2-06C-D.md) | 执行中（2026-12-22） |
| netd 事件环截断偶发失败 | agy（worktree `sshmon-wt/p2-flake-ring`） | mesh/netd | 执行中（2026-12-22） |
| P2-06A+B | — | — | ✅ 合入 65a7b3a |

各卡完成情况见 [TASKS.md](../TASKS.md)。
