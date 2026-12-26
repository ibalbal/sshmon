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
| GATE-determinism 门禁确定性 | — | — | ✅ 合入 8c2c24d4（direct 20261224-082053-33019 / mas 20261224-081323-13427 PASS；补：锁屏预检、吊销清理单一所有者、送达等待） | 2026-12-24 |
| 叠卡 MAC-parity → SESSION-list → BOT-sync → TAB-identity | — | — | ✅ 合入 89c0db2b（direct 20261224-101425-72184 / mas 20261224-095700-36797 PASS；TAB-identity 返工 1 改为标签 / 窗格 ID 类型化） | 2026-12-24 |
| RENDER-rebind-sync 同步输出期间重绑必呈现 | — | — | ✅ 合入 322de66b（direct 20261224-091621-59982 / mas 20261224-092354-76357 PASS） | 2026-12-24 |
| P2-07 接线（滚动 / 回到最新） | — | — | ✅ 合入 478347ef（direct 20261224-120927-72723 / mas 20261224-121737-89416 PASS；门禁修复由 Grok 做了 3 轮） | 2026-12-24 |
| DAEMON-handoff-timing + NETD-signal-early | — | — | ✅ 合入 c6d49f63（direct 20261224-152125-1134 / mas 20261224-153035-19736 PASS；测试替身对齐真实 netd；netd 在任何阶段收到 SIGTERM 都能干净退出） | 2026-12-24 |
| P2-08a 性能复测 / P2-08b 故障矩阵 | — | — | ✅ P2-08a 合入 dbf19973（门禁归档 1bcfea8e）；P2-08b 合入 7b334488（08c 端到端由 Claude 做，08d 连接场景等用户安排设备） | 2026-12-24 |
| MAC-restore-control 存档控制租约与终态提交边界 | — | — | ✅ 合入 61ed4eac（direct 20261225-193017-73046 / mas 20261225-194028-15137 PASS；Codex R3 + verifier #11 APPROVE） | 2026-12-25 |
| TERM-size-A/B/C 宿主权威有序 PTY 尺寸、GPU 视口缩放平移与 Mac/iOS 横幅 | — | — | ✅ 合入 d1864808（A `b79f3165` Codex R3–R5 + verifier #22 APPROVE；B `4eb30fc9` Codex R6 + verifier #40 APPROVE；C `90cc14b3` Codex R6 + verifier #47 APPROVE；direct 20261226-080644-88944 / mas 20261226-081601-8015 PASS） | 2026-12-26 |
| NETD-notice-visibility 正交守护进程生命周期反馈、全局 NetdNoticeCallout、LaunchAgent exit-113 恢复与跨缩放 P2-07 快照 | — | — | ✅ 合入 43543ff7（Codex R7/R9/R10 APPROVE + verifier #80 APPROVE；direct 20261226-143641-5633 / mas 20261226-145607-39064 PASS） | 2026-12-26 |
