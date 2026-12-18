**结论：REJECT。1 项 P0，3 项 P1。**

### 1. 六项闭合情况

| 项目 | 闭合 | 审查依据 |
|---|---|---|
| Q1 写入代次 | 否 | `TerminalPTYTransport.swift:23` 旧 transport 签名已删除，但跨附着校验依赖可缺省的 TaskLocal。 |
| Q2 选区锚点 | 是 | `TerminalSessionTextAndSearch.swift:62` 历史行、缓冲及重排代次共同约束提交。 |
| Q3 提示基线 | 否 | `TerminalScreenActivityProbe+Patterns.swift:306` 菜单指纹遗漏中间选项。 |
| Q4 未启动结束反馈 | 是 | `TerminalSessionLifecycle.swift:269` 关队后排空通知并等待最终发布。 |
| §13.1① 控制申请 | 是 | `AirTTYPTYActivity.swift:468` 写前复核身份与代次，申请本身不授予写权限，仍由宿主控制状态决定。 |
| §13.2② 锚定选区 | 是 | `TerminalSessionCore.swift:341` 新意图先作废旧计算，再原样返回锚定提交结果。 |

### 2. 阻断问题

- **P0 · 旧输入送入新会话。** `TerminalConnectionDriver.swift:103`、`AirTTYPTYActivity.swift:99`。首写阻塞，第二笔输入在 App 排队，Q44 新开另一 PTY，前后 shellGeneration 均为 1。释放阻塞后，App 直写没有 Core 的 TaskLocal 校验，Connection 接受旧输入并送入新会话。iOS 同样存在该路径。
- **P1 · 启动前输入静默丢失。** `TerminalSessionStreamReader.swift:24`、`AirTTYTerminalAttachment+Input.swift:50`。先 `send` 再 `start`，延迟真实 PTY 打开。`.started` 即放行队列，此时 handle 尚为空，写入直接返回，既未送达也无 `.discarded`。
- **P1 · 菜单选项变化漏报。** `TerminalScreenActivityProbe+Patterns.swift:306`。回放 `1. Yes / 2. Yes, allow A / 3. No`，实时仅将第二项改为 B。第二项未纳入指纹，审批提示不触发。
- **P1 · busy 期间新增审批永久漏报。** `TerminalHints.swift:130`。实时新增 `Permission required`，同屏保留 `esc to interrupt` 至一次探测完成。新提示已进入基线但被 busy 抑制，随后擦除 busy 行，审批仍在却不再触发。

只读静态审查，未运行 Git 或测试。