三项门禁回归均已修复。

- Apple 行数检查：direct、MAS 均通过。
- PTY 恢复：按契约 §8 修正旧测试预期，定向竞态测试通过。
- macOS 完整测试：424 通过、1 跳过、0 失败。

**Go 全量竞态测试未全绿**：27 包通过，5 包的 16 个用例因禁止调用 Git 而无法创建临时仓库。未发现其他失败或数据竞争。

[报告已追加「门禁回归」](docs/refactor/phase-2-evidence/p2-09-pull-fix2.md)。未运行 Git 或 test-all。