已完成 P2-02b-1a 返工 5，**全部指定验收通过**。

确认存在两个独立问题：原测试未固定恢复时序；生产代码在主动 `detach()` 时确实会遗漏排队输入的最终处置。修复前通过确定性屏障 **4/4 次复现**。

修复后，主动分离会在 `.ended` 前恰好一次交付剩余输入的 `.discarded`，内部换链仍保留待发输入。测试覆盖两种写入顺序、满队列及补发中断。

| 验收项 | 结果 |
|---|---|
| 目标用例循环 | **200/200 PASS** |
| 满 L2 分离回归 | **50/50 PASS** |
| SSHMonKit 全量 | 670 通过，0 失败，1 跳过 |
| 原卡 TSan | 186/186 通过，零竞态报告 |
| direct 全量门禁 | **PASS**，12/12 步骤，6/6 真实进程用例 |

[返工 5 结果及循环命令](docs/refactor/cards/P2-02.result.md#L379) · [200 次循环日志](docs/refactor/phase-2-evidence/p2-02b1a-r5-loop.log) · [direct 验收摘要](docs/refactor/phase-2-evidence/p2-02b1a-r5-test-all-direct.summary.txt)

未处理无关的 Agent 检测偶发失败，未 commit、未 push。