## 05C-0 · 返工 1（agy，worktree `sshmon-wt/p2-05c`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续。所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill/pkill，不要读 `.git`，不要运行 git。

Codex 审出 3 个 P1，Claude 逐条核实属实，全部采纳。

### 1. Driver 只保留 Core 已有的能力（归属问题）
- 现状：`MacTerminalSessionDriver`（`MacTerminalHostContracts.swift:370–398`）里有 `updateIMEComposition`、`updateInteraction`、`updateSubrowOffset`、`applyLayout`、`updateDisplayAppearance`，但 Core 没有这五个方法，也不持有 Surface，必然会再长出一层转发类。
- 裁定：Driver 只列 `TerminalSessionCore` 已有的公开能力，并在测试目标中加 `extension TerminalSessionCore: MacTerminalSessionDriver {}`。它能编译通过，就证明契约是 Core 的子集，05C-D 不需要转发类。
- 呈现相关的更新（IME 合成、交互、子行偏移、布局、外观）属于视图和 Surface 配置同步，另立一个协议 `MacTerminalPresentationSink`，唯一实现方为 05C-A 的视图宿主，调用 SwiftTerm Surface / Core 的配置 API。
- 两个协议的报告表格都要更新。

### 2. SwiftTerm 包可见的注入接口
- 05C-A 的视图在 SwiftTerm 包里，看不到 App 的 `MacWindowRenderThreadProviding`，也看不到 SSHMonCore 的 `TerminalSearchSummary`。
- 在 SwiftTerm（`Packages/SwiftTerm/Sources/SwiftTerm/Mac/` 下）冻结视图所需的注入接口：窗口渲染线程的提供方、视图向宿主上报事件的委托（输入、选区、滚动、搜索请求、IME），以及视图需要的查找结果值类型。只放值类型和协议，不放实现。
- App 侧原有协议改为直接采用 SwiftTerm 的这份，删除重复定义。

### 3. DEC 1004 焦点上报（共用，iOS 也会用）
- 迁移后 Core 没有把焦点进入 / 离开发给远端，vim / tmux 的 focus-events 会失效。
- 新增 `TerminalInput.focus(Bool)`。Core 在 `TerminalSessionInputs` 中按终端的 `sendFocus` 状态编码并写出。
- 编码复用 `Terminal.swift:760` 附近的现有逻辑：抽成返回 `[UInt8]` 的纯函数，原调用点也改为调用它，不复制。
- 不触发输入跟随（同 `.mouse`）。
- 测试：模式开启时编码为 `CSI I` / `CSI O`，关闭时不写出。

### 4. Demo
`DemoTerminalPTYTransport.reconnectNow` 保持无操作。在文档注释中写明：Demo 会话的 UI 不提供「重新连接」，由 05C-D 保证。

在报告末尾追加「返工 1」一节，列出改动文件和删除的重复定义，然后停止。
