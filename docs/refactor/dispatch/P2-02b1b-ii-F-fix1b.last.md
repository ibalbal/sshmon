仅修复展示保护跨归属回归，`signIn` 未改。

- RED 已复现 `capacityExceeded`，GREEN 确认 C 保存成功、A 被淘汰。
- 定向回归及 TSan 均通过，SSHMonKit 130/130，SwiftTerm 17/17，无竞态告警。

已追加至 [fix1 报告](docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-fix1.md)，按要求停止。