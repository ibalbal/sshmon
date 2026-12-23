**REJECT｜0 P0，3 P1**
- **P1** `MacTerminalHostContracts.swift:370–398`：Core 无五个呈现方法，也不持有 Surface。仅映射 `updateInteraction` 无法满足协议。应将呈现动作归属视图与配置同步器，Driver 仅保留 Core 能力。
- **P1** `P2-05C.plan.md:134,267`：05C-A 的 SwiftTerm 无法引用 App 的 `MacWindowRenderThreadProviding` 或 SSHMonCore 的 `TerminalSearchSummary`。需冻结 SwiftTerm 可见的注入接口与查找结果值类型。
- **P1** `MacTerminalView.swift:1266,1282`、`TerminalSessionTypes.swift:26–31`：遗漏 DEC 1004 焦点上报。现有 `.focus` 仅更新呈现，迁移后 TUI 将收不到焦点切换事件。
- Demo 已验证真实 Core 解析与回显，Metal 集成尚待 05C-D。未发现第二份会话状态。`DemoTerminalPTYTransport.swift:183` 的重连为空实现，Demo 不应开放该动作。