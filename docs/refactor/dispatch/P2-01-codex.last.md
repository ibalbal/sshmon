P2-01 第 3 次续跑已完成授权范围内的工作，未提交。

本轮补齐了重绘次数、SSHCore 离线退出和交互边界测试，修复了重连期间输入队列误报已发送的问题，并更新了指定的 App 测试断言。

| 验收项 | 结果 |
|---|---|
| Go 全包与竞态 | 隔离迁移后通过，原工作区仍有阻塞 |
| Swift 包 | 522 项，0 失败 |
| test-all.sh | 两次通过，含 4 项真实 netd 测试 |
| 客户端 SIGKILL 演示 | 通过，41 字节连续无重复、无丢失 |

**唯一剩余阻塞**是两份旧 netd 测试仍引用已删除的接口。它们超出原卡允许的修改范围，因此保留原文件，迁移补丁已在隔离副本验证通过。

交付文件：

- [结果报告](docs/refactor/cards/P2-01.result.md)
- [续跑记录](docs/refactor/cards/P2-01.progress.md)
- [真实演示日志](docs/refactor/phase-2-evidence/p2-01-demo.log)
- [验收日志](docs/refactor/phase-2-evidence/p2-01-acceptance.log)
- [旧测试迁移补丁](docs/refactor/phase-2-evidence/p2-01-netd-tests.patch)

未修改 SwiftTerm、SSHMonCore/Terminal 或接口契约。