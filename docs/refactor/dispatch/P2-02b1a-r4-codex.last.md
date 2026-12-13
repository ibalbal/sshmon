**P2-02b-1a N2 已修复，direct 验收 PASS。**

写任务在 `wire.write` 成功返回后、发布 `.sent` 前完成原子记账，保留唯一的 `settleHandoff` 结算路径。

确定性屏障已在修复前复现三种误报。修复后，宿主退出、上游错误、升级均恰好交付 `.flushed(1)` 和 `.discarded(5)` 各一次，首块写失败仅交付 `.discarded(6)`，随后流结束。

| 验收项 | 最终结果 |
|---|---|
| SwiftPM | 669 通过，1 跳过 |
| 原卡 TSan | 185 全部通过 |
| direct | **PASS，12/12 步骤，6/6 必跑用例** |

此前偶发失败均在相同源码重跑后通过，日志已保留，未修改范围外代码。

[返工 4 结果](docs/refactor/cards/P2-02.result.md#L354) · [修复前复现](docs/refactor/phase-2-evidence/p2-02b1a-r4-regression.log) · [direct 验收摘要](docs/refactor/phase-2-evidence/p2-02b1a-r4-test-all-direct.summary.txt)

未 commit、未 push，待复审。