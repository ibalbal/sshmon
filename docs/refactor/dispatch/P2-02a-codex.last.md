**P2-02a 已完成，待审查。** 保留前两轮实现，修正了活动门控、命令行截断和标题清理问题，补齐了 7 个测试。

| 验收项 | 结果 |
|---|---|
| 本卡专项测试 | 54 全部通过 |
| SSHMonKit 全包 | 523 通过，1 跳过，0 失败 |
| 未接线门禁 | PASS |
| iOS 存档代码 | Swift 6 严格并发类型检查通过 |

唯一跳过的测试需要预先构建 `SSHMonAskpass`。

已合并进度文件并删除旧副本，交付文档如下。

- [P2-02.progress.md](docs/refactor/cards/P2-02.progress.md)
- [P2-02.result.md](docs/refactor/cards/P2-02.result.md)

**2b 需关注**生产传输的无界事件流和 Q40 队列所有权。异步合并器的 2 MiB 上限已验证，端到端背压仍需连接层配合。iOS 文件保护尚未做运行时验证。

未修改并行卡、App、SwiftTerm 或包清单，未 commit。