# MAC-host-binding · 本机终端标签页缺少一半宿主接线：多行粘贴没有任何反应（P1，Grok 执行）

**不要使用任何 MCP 工具、记忆工具、技能或子代理。**命令被拒绝时不要重试，直接继续。开始前先读这三份：
- `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`
- `.claude/skills/emil-write-swift/SKILL.md`
- `docs/refactor/design/interaction-motion.md`

工作区：`/Users/y/data/ios/sshmon-wt/mac-host-binding`。只改 `App/macOS/**`、`App/Tests/SSHMonAppTests/**`，以及 `docs/refactor/cards/MAC-host-binding.result.md`。不要运行 git，也不要读 `.git`。所有命令都在前台运行，报告写完之前不要结束。

## 现象（用户实测，Claude 读代码确认）
在「This Mac」本机标签页里粘贴多行文本，什么都不发生：既没有确认框，也没有任何提示。

根因：`SSHShellView` 的宿主回调由两个宿主各自手工接线。
- `SSHTerminalSession` 接了约 45 个（见 `App/macOS/Terminal/Session/SSHTerminalSession+SplitPanes.swift:68` 一带，以及 `+InputAndPaste`、`+Appearance`、`+SemanticLinksAndHooks`、`TerminalSplitContainer+SSH.swift`）。
- `LocalPTYSession`（`App/macOS/Workbench/LocalPTYSession.swift`）只接了 18 个。
- 多行粘贴走 `SSHShellView+Paste.swift:194`：`multilinePasteRequested == nil` 时直接拒绝；拒绝提示通过 `pasteDeliveryFeedback` 发出，而本机宿主也没接这个回调，所以用户什么都看不到。
- 本机宿主同样缺少的还有：`clipboardCopiedFeedback`、`selectionDidChange`、`semanticLinkOpened`、`browserOpener`、`viewportChanged`、`windowKeyFocusChanged`、`toggleCopyOnSelectRequested`、`toggleOptionAsMetaRequested`、`toggleAllowMouseReportingRequested`、`toggleRightClickMouseReportingRequested`、`resetTerminalStateRequested`、`currentDirectoryProvider`、`semanticCommandStateChangedHandler`、`broadcast*` 等。

这是**同一族缺陷**：同一份终端宿主行为有两份手工接线，必然漂移。只给本机补一行 `multilinePasteRequested` 属于补丁，不接受。

## 要求（结构性修复）
1. **宿主行为只保留一个所有者**：把两类会话共有的 `SSHShellView` 宿主行为（粘贴确认与反馈、复制反馈、选区、链接打开、各项开关、重置、字体、外观、视口、焦点、广播等）收拢到一处，由一个类型统一接线。两类会话都使用它。
   - 具体形态你来设计，比如一个 `MacTerminalHostBinding`，或者让两类会话共用的 overlay/host 状态类型来接线。前提是更少的概念、单一所有者，不能新旧并存。
   - 只有真正属于 SSH 的回调（SFTP、远端文件 QuickLook、localhost 直连、连接菜单、链路状态摘要、Shell 集成注入等）由 `SSHTerminalSession` 额外接线。
   - 本机能做到但目前缺失的行为要接通，例如 `currentDirectoryProvider` 可以取本机 shell 的 cwd。做不到的，在报告里写明原因，并且对应菜单项、按钮按「零假按钮」规则处理：不显示，或者禁用并说明原因。
2. **多行粘贴确认的 UI**：本机标签页要出现与 SSH 标签页相同的多行粘贴确认（`TerminalMultilinePasteSlot`，状态在 `overlayState.pendingMultilinePaste`）。如果 overlay 状态目前只存在于 SSH 会话里，把它变成两类会话共有的单一状态，不要复制一份。
3. 删掉被取代的重复接线代码，在报告里列出删除了哪些符号。

## 测试（确定性，只等事件，不用 sleep）
- 本机标签页多行粘贴：出现确认；确认后三行按顺序写入，且只写入当前分屏；取消后什么都不写入。
- 本机标签页被拒绝时，粘贴提示能送到用户可见的状态里。
- 复制反馈和至少一项开关（例如 copy-on-select）在本机标签页真正生效。
- SSH 标签页原有的粘贴和链接测试保持通过。
- 定向测试命令：`.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/<类>/<方法>`；收尾跑 `./scripts/test-all.sh --only app` 和 `./scripts/test-all.sh --only standards`。

## 报告
写到 `docs/refactor/cards/MAC-host-binding.result.md`，内容包括：
- 新设计（单一所有者是谁）；
- 各回调的归属表（共有 / 仅 SSH / 本机不支持及原因）；
- 删除的符号；
- 测试命令和 summary 路径；
- 改动文件清单。
