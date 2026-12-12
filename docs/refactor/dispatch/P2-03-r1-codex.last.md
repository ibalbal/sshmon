**P2-03 返工 1 已完成，待复审。** 未提交，未修改 App、SSHMonKit 或契约。

- 存档编码失败统一抛出 `TerminalCheckpointError.encodingFailed`。
- OSC 133 改为协议分发，删除两处收集器类型判断。
- 新增 5 项回归测试，补齐交接、事件映射和未完成项。

| 验收 | 结果 |
|---|---|
| SwiftTerm 全包 | 69 项，2 跳过，0 失败 |
| TSan | 32 项，1 跳过，0 失败，无竞争报告 |
| 两项指定 grep | 均零匹配，含未跟踪文件 |
| Release 补测 | 3 项全部通过 |

一次既有 Metal 相邻帧断言失败，未改代码复跑通过，原因尚未确定。两份日志均已保留。

[返工结果与交接](docs/refactor/cards/P2-03.result.md) · [验收证据](docs/refactor/phase-2-evidence/)