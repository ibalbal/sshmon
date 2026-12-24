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
| 05C-D Mac 集成 | — | — | ✅ 2026-12-23 合入主线（返工 4 轮，Codex APPROVE） |
| 06C-D iOS 集成 | — | — | ✅ 2026-12-23 合入 3fede5e0（fix2 后 Codex APPROVE） |
| netd 事件环截断偶发失败 | — | — | ✅ 合入 8fbd5e4c |
| P2-06A+B | — | — | ✅ 合入 65a7b3a |
| 测试基础设施（偶发崩溃 + 产物保留） | — | — | ✅ 2026-12-23 合入 ef5d915c |
| 渲染授权锁 ABBA 死锁 | — | — | ✅ 2026-12-23 合入 d8aef7f4（Codex 实现 + 复审 APPROVE） |
| P2-06C-E 共同删除 | — | — | ✅ 2026-12-23 合入 3a29bbd8（返工 1 轮，Codex APPROVE，双轨 PASS） |
| P2-05D-1 Workbench 状态 App 级 / 窗口级拆分 | — | — | ✅ 2026-12-23 合入 470f0455（direct 20261223-130547-24959 / mas 20261223-125749-6895 PASS） |
| P2-0506D-0 Core 会话目录 + 存档 serverID | — | — | ✅ 2026-12-23 合入 423e4edf（direct 20261223-120041-93544 / mas 20261223-120938-14789 PASS） |

各卡完成情况见 [TASKS.md](../TASKS.md)。

| NETD-single-instance | — | — | ✅ 合入 0ce4315e（direct 20261223-165946-57440 / mas 20261223-164331-24819 PASS；契约 D/E/F/F.1/F.2/F.3） | 2026-12-23 |
| RENDER-freeze | — | — | ✅ 合入 000916d3（direct 20261223-114203-42676 / mas 20261223-115240-72455 PASS） | 2026-12-23 |
| P2-05D-2 Mac 会话列表与管理 | — | — | ✅ 2026-12-23 合入 c16da7c9（direct 20261223-170803-74512 / mas 20261223-172518-9903 PASS） | 2026-12-23 |
| P2-06D iOS 会话管理补全 | — | — | ✅ 合入 a949b6e5（direct 20261223-154348-56404 / mas 20261223-155418-86012 PASS；返工 1 轮，Codex 复审 APPROVE） | 2026-12-23 |
| RENDER-idle 呈现看门狗从 GPU 完成起算 | — | — | ✅ 合入 473238cf（direct 20261223-221207-52848 / mas 20261223-224946-59387 PASS；Codex APPROVE） | 2026-12-23 |
| DATA-isolation 单一数据根 | — | — | ✅ 合入 a11f2339（direct 20261223-225742-76686 / mas 20261223-230614-99950 PASS；返工 1 轮，Codex 复审 APPROVE） | 2026-12-23 |
| GATE-determinism 门禁确定性 | Claude 子代理 | `sshmon-wt/gate-determinism` | 🔄 Codex APPROVE；首轮双轨因锁屏失败，已加锁屏预检，重跑中 | 2026-12-24 |
| 叠卡 MAC-parity → SESSION-list → BOT-sync → TAB-identity | Claude 子代理 | `sshmon-wt/tab-identity`（栈顶） | 🔄 整串 Codex 复审中，随后双轨门禁、整串合入 | 2026-12-24 |
| P2-07 接线（滚动 / 回到最新） | Codex | `sshmon-wt/p2-07-wire` | 🔄 返工 1（Kitty 按键松开与锁定键不回底） | 2026-12-24 |
