**结论：REJECT。1 项 P0，无 P1。**

| 验收项 | 闭合 | 依据 |
|---|---|---|
| R1 按键 | 是 | `TerminalSessionInputs.swift:94` 解析队列读取实时模式，空编码无副作用。 |
| R3 写权限 | 是 | `TerminalSessionInputGate.swift:205` 统一准入，显式令牌写入，未发现资格旁路。 |
| R4 申请控制 | 是 | `TerminalSessionControl.swift:34` 合并并发申请，迟到结果失效，授权依赖真实事件。 |
| R8 指定投递 | **否** | `TerminalSessionTextAndSearch.swift:336` 粘贴标记清理存在遗漏。投递结算本身未发现重复或误报成功。 |
| R9 输入跟随 | 是 | `TerminalSessionInputs.swift:81` 仅由准入后的用户输入意图触发，符合裁定 2。 |

**P0 · R8 多行粘贴安全边界失效**

`TerminalSessionTextAndSearch.swift:336–338`、`TerminalSessionWriteQueue.swift:212`

开启 bracketed paste 后，通过 `deliver(.paste(..., requireBracketedForMultiline: true))` 投递包含嵌套粘贴结束标记的多行内容。现有清理对每种标记只替换一遍，删除内层标记后可能重新拼出完整结束标记。编码器仍将其包装并发送，接收端可能提前退出粘贴模式，后续换行成为命令提交。

该问题直接影响 B1 新增的指定投递安全保证，阻断验收。

以上为只读静态审查，未运行测试或 Git。