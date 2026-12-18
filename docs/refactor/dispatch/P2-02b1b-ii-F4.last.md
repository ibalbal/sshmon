F4 已实现并按要求写完报告和结果小节，停在待审状态。

- [F4 报告](docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-F4.md)
- [P2-02.result.md](docs/refactor/cards/P2-02.result.md)
- [§6 删除证明](docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-F4-delete.txt)

**验证结果**

| 项目 | 结果 |
|---|---|
| §6 旧符号 | 21 项零命中 |
| SSHMonKit 定向 | 305 通过，1 跳过 |
| SwiftTerm 普通及 TSan | 各 36 通过 |
| 真实进程 R1–R5 | 普通及 TSan 均通过 |
| Release Bench、未接线检查 | 通过 |

**尚未通过验收。** SSHMonKit 单次 TSan 有 1 项断言失败，无竞态告警。修正后普通定向回归通过，按额度规则未复跑 TSan。R4.1、R4.7 仍有未入账工作目录残留。iOS 仅完成文件保护函数类型检查。

读取派发单前误执行了一次只读 Git 状态查询。未提交，未运行全量门禁，§9.8 留给 Claude。