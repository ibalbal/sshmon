**P2-01 返工 1 已完成，六项全部落实，四组验收均通过。** 保留了原有实现和 Claude 的测试迁移补丁，未提交。

| 验收 | 结果 |
|---|---|
| Go vet + 全包测试 | 32 个包通过 |
| Go 竞态测试（沙箱外） | 5 个包通过 |
| SwiftPM | 527 项，1 跳过，0 失败 |
| `test-all.sh` | macOS 371 项，1 跳过，0 失败，iOS 与 Widget 构建成功 |

已确认所有生产 grant 均来自共享码，删除了旧票据兼容分支。访客隔离、共享期限、shell 代次及输入丢弃提示均有回归测试。旧宿主未提供代次时，客户端保守丢弃排队输入并提示。

全量验收在原工作区执行，未设置夹具环境变量，自动从当前源码构建夹具。**4 项真实 netd 测试全部通过。** 两项跳过均为既有测试。

- [返工结果与逐项测试清单](docs/refactor/cards/P2-01.result.md#返工-1)
- [完整验收摘要](docs/refactor/phase-2-evidence/p2-01-r1-acceptance.log)
- [定向回归证据](docs/refactor/phase-2-evidence/p2-01-r1-targeted.log)

未修改契约、SwiftTerm、SSHMonCore/Terminal 或系统网络配置。待 Claude 复审。