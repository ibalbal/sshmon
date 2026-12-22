## 06C-B · 返工 1（agy，worktree `sshmon-wt/p2-06c-b`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续。所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill / pkill，不要读 `.git`，不要运行 git。模拟器只用 iPhone 16 Plus `E9D4FEE9-F423-41CD-BFE5-D92D0C75B82C`。

Codex 审出 3 个 P0、2 个 P1。Claude 逐条读代码核实，全部成立，全部采纳。

### P0-1 · 可信身份必须 fail-closed
`MobileTerminalTrustAndHosting.make`（:188–219）只要有 `authBundle` 就会签发 login。它没有校验当前处于已登录状态，也没有校验账号和服务端的归属，缓存的旧凭据配上旧节点也能拿到存档授权。
- 修法：login 只从 App 唯一的「已验证登录状态」派生，要求已登录、账号与服务端一致、本机节点身份已验证，任何一项缺失都返回 `nil`。
- 删除测试 `Tests+Flows.swift:120–124` 中「默认未登录也有效」的断言，改为断言 `nil`。

### P0-2 · 恢复上下文必须与实际开流目标一致
`checkpointContext(forRestoring:)`（:243–249）和 `MobileTerminalSessionController.swift:235–246` 直接使用了存档里记录的宿主，没有和实际要连接的目标比对，可能出现 A 节点的存档配 B 节点的连接。
- 修法：恢复时只用 `checkpointContext(for: target)` 这一条路径派生上下文。只有当它的 `(account, hostNodeID)` 与存档完全一致时，才允许恢复；不一致就按「仅历史」打开，或者拒绝，不能混用。
- 测试：A 存档配 B 目标时被拒绝。

### P0-3 · 多行粘贴确认要绑定提示时的写入目标
`confirmPendingMultilinePaste`（BridgeAndPreview :35–38、:48–52）确认时用的是当时最新的 shell。如果提示之后 shell 被替换，旧命令会被送进新 shell。
- 修法：`PendingMultilinePasteItem` 在弹出提示时记录 `writeTarget`；确认时用 `core.deliver(.paste, to: 记录的 target)`。目标已失效时如实反馈，不能静默丢弃。
- 测试：提示之后 shell 被替换，确认后旧内容不进入新 shell，并有失效提示。

### P1-1 · 未登录直连会话确认退出后无法关闭标签
未登录的直连会话没有存档绑定，宿主确认退出后，`TerminalSessionLifecycle.swift:159–167、225–229` 仍返回 `.removalFailed`，重试也关不掉这个标签。
- 修法：在 Core 的所有者处修。没有存档绑定时，确认退出即算 `.forgotten`，因为没有可删的存档。
- 本块因此获准编辑 `TerminalSessionLifecycle.swift` 及其测试，只限这一处。

### P1-2 · OSC 52「需确认」的复制请求被直接丢弃
`MobileTerminalSessionController.swift:168–172` 把 `.confirmToast` 策略下的复制请求直接丢掉了，用户永远没法完成这次复制。
- 修法：通过 `pendingPresentationEvent` 发出「远端请求复制，确认？」事件，由 06C-C 呈现。确认后才写入剪贴板，超时或取消则丢弃。
- 测试覆盖确认、取消两种情况。

跑本块的模拟器测试、SSHMonKit 全量（因为改了 Lifecycle）和 `scripts/check-unwired-hooks.sh`。在报告末尾追加「返工 1」，然后停止。

### Claude 裁定（回复 2 项质询，2026-12-22）
两项都批准。契约由 Claude 改，本块代为执行：
1. **P0-3**：本块获准编辑 `App/iOS/Terminal/TerminalMultilinePasteBar.swift`。这个文件不在任何 Wave 1 块的白名单里。`PendingMultilinePasteItem` 在**弹出提示时**记录 `writeTarget`，规则见 `AGY-CODE-RULES.md` 末尾的「确认绑定目标」。
2. **契约扩展**：本块获准修改 `App/iOS/Terminal/MobileTerminalSessionContracts.swift` 中的 `MobileTerminalPresentationEvent`，新增两个事件：
   - `.clipboardCopyRequest(id:, preview:)`：OSC 52 需要确认时发出，配套控制器动作 `confirmClipboardCopy(id:)` / `cancelClipboardCopy(id:)`；
   - `.deliveryFailed(reason:)`：投递目标失效或被拒绝时发出。

   06C-C 的 switch 因此出现的编译断点，交给 06C-D 处理，在报告中写明。

完成这两项后，在报告「返工 1」末尾追加一节说明，然后停止。
