已修复 P2-02b-1a 最后一项生命周期竞态。`detach()` 返回后，即使释放 attachment、仅保留 `events`，仍能收到恰好一次 `.discarded` 和唯一 `.ended`。消费者取消迭代或丢弃流后，背压解除，弱引用探针确认 attachment 析构。

| 验收项 | 结果 |
|---|---|
| 回归循环 | 100/100 轮通过，共 700 项 |
| SwiftPM 全量 | 674 通过，1 项环境跳过 |
| TSan | 190/190 通过，无竞争报告 |
| direct 全量门禁 | **PASS**，12/12 步，必跑用例 6/6 |

已追加[返工 6 结果](docs/refactor/cards/P2-02.result.md#L421)，并归档[循环日志](docs/refactor/phase-2-evidence/p2-02b1a-r6-loop.log)和[门禁摘要](docs/refactor/phase-2-evidence/p2-02b1a-r6-test-all-direct.summary.txt)。

未 commit、未 push，待复审。