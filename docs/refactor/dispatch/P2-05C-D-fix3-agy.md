# P2-05C-D fix3 · 舞台解析单一来源（结构性重设计）· agy

开始前先完整读一遍 `docs/refactor/cards/AGY-CODE-RULES.md`，全程遵守。

- 工作区：`/Users/y/data/ios/sshmon-wt/p2-05c-d`，在现有未提交 diff 上继续改。
- 不要运行 git，也不要读 `.git`。禁止大文件上传或下载。

## 为什么要重设计

「舞台显示哪个终端」和「批注投递给哪个终端」现在是两段独立的计算：

- 显示端：`WorkbenchRootView+Stage.swift:197–220` 的 `botMainBody` 按 `canSplit`（舞台宽度）判断，并用 `bot.activeSessionID ?? bot.sessionIDs.first` 选会话。
- 投递端：`WorkbenchM3Wiring.swift:315` 的 `displayedWorkbenchDeliverySessionID` 又单独算了一遍。

结果，舞台变窄后 Bot 终端已经隐藏，批注仍会投递给它；关闭本机标签后，回退选中了一个属于 Bot 的会话，舞台把它过滤掉了，投递端却没有过滤。同类问题已经是第三次出现，这次不再逐条修补。

## 方案

### 1. 新增纯值类型 `WorkbenchStageResolution`
放在 `App/macOS/Workbench/WorkbenchStageResolution.swift`，不超过 500 行。

```swift
enum WorkbenchStageContent: Equatable {
    case empty
    case botConversation(botID: UUID)
    case botSplit(botID: UUID, terminalSessionID: UUID)
    case botTerminal(botID: UUID, terminalSessionID: UUID)
    case localTerminal(sessionID: UUID)
    case remoteTerminal(tabID: UUID)
    // 其他非终端舞台内容（SFTP、设置等）按现有视图补全，没有终端时 terminalSessionID == nil
    var terminalSessionID: UUID? { ... }
}
static func resolve(state: WorkbenchState, bots: WorkbenchBotStore, localSessions: [...], remoteTabs: ..., stageWidth: CGFloat) -> WorkbenchStageContent
```

- 输入只有值和只读查询，不产生任何副作用。
- 宽度阈值（`canSplit`）、Bot 拥有的会话不能作为普通本机终端显示，以及其他所有现在写在舞台视图里的过滤规则，全部搬进这个函数。
- 选中的会话不存在时返回 `.empty`，不回退去取「第一个」。

### 2. 舞台宽度归窗口状态所有
- `WorkbenchState` 新增 `stageWidth: CGFloat`，由舞台视图的 GeometryReader 写入。只有变化时才写。
- `resolve` 只读这个值。

### 3. 视图和投递只读同一个结果
- 舞台视图（`WorkbenchRootView+Stage.swift` 以及相关视图）改为对 `resolve(...)` 的结果做 `switch` 来渲染，删掉视图里自己的判断和回退。
- `captureActiveWorkbenchWriteTarget(in:)` 改为读取 `resolve(...).terminalSessionID`。
- 删除 `displayedWorkbenchDeliverySessionID`。删除或改造 `activeWorkbenchLocalSessionID` / `activeWorkbenchRemoteSessionID` 里与舞台解析重复的部分；如果它们还有其他用途，就让它们内部也调用 `resolve`。
- 如果还有别的代码在判断「舞台当前显示什么」，例如窗口标题、标签高亮、命令路由，一律改为读 `resolve`。在报告里列出所有调用方。

### 4. 选中项回退不能指向 Bot 拥有的会话
`AppModel+WorkbenchSessions.swift:440` 的 `removeLocalPTYTabMetadata` 在关闭标签后回退选中 `localSessions.last`。改为：只从「可以作为本机终端显示」的会话中挑选，和 `resolve` 用同一个谓词；挑不到就设为 nil。


### 5. Codex 对抗审查后的补充（Claude 已采纳）
- **以实际挂载为准**：同一个会话可能在两个窗口里都被选中，但 `TerminalContainer.swift:223–253` 只让一个窗口真正持有视图。投递前要核对 `resolve` 得到的终端：它的视图必须挂在**发起窗口**里（`terminal.window === 发起窗口`），并且可见、未隐藏，不满足就拒绝。核对放在 `captureActiveWorkbenchWriteTarget(in:window:)` 这一个地方，调用方传入发起窗口。
- **远端分屏解析到窗格**：`.remoteTerminal` 必须带上实际显示的窗格 ID（`splitContainer` 的焦点或显示窗格），而不是只给 tabID。`TerminalWriteTarget` 在用户触发的那一刻同步捕获，之后不得再异步重新取焦点。
- **宽度未知时拒绝**：`stageWidth == 0`（还没布局）时，`resolve` 不输出分屏终端。
- **不要扩大依赖**：冷恢复、关窗存档、标签选择都不能依赖 `resolve` 或舞台是否可见，它们仍按会话注册表处理全部会话。
- **广播失败屏障归会话所有**：`SSHShellView+EventDelegate.swift:75–78,113–116` 把屏障放在视图里，关窗解绑后屏障就丢了，重开窗口后按回车可能执行没收到粘贴的窗格里的旧命令。把屏障状态移到 `SSHTerminalSession`（或它的 split container），视图只负责读取。补测试：广播失败后关窗、重开，再按回车，仍然被拦截。
- **新增测试**：
  - 两个窗口争用同一个会话，从没有挂载该视图的窗口提交批注，被拒绝；
  - 缩窄窗口后立即提交批注，被拒绝；
  - 远端分屏时，投递给显示中的那个窗格。

## 测试（先 RED 后 GREEN）

1. **舞台变窄**：Bot 处于分屏状态，`stageWidth` 降到阈值以下，此时提交批注，任何会话都收不到内容。
2. **关闭本机标签后**：被回退选中的不能是 Bot 拥有的会话，舞台显示和投递结果一致。
3. **表驱动一致性测试**：对每一种 `WorkbenchStageContent`，断言舞台渲染出的终端 ID 等于 `terminalSessionID`。渲染出的终端 ID 可以从视图暴露的标识取，也可以用快照方式取。

## 不做（已记入 BACKLOG）

- 删除主分屏后，恢复出的选中项会丢失。
- 广播失败屏障放在视图里，关窗重开后会被清掉。

## 验收

- 双轨门禁都要 PASS：`./scripts/test-all.sh --track direct` 和 `--track mas`，命令外面用 `caffeinate -u -d -i` 包住，防止熄屏。
- 运行时间长的任务，用 `sleep 60` 循环等待，不要提前退出。每次只执行一条简单命令（不要用管道、`&&` 或 `;`），输出写到 `.build/` 下的文件里。
- 在 `p2-05c-d.md` 末尾追加「fix3 舞台解析单一来源」一节，写明：
  - 设计说明；
  - 改了哪些文件、删了哪些符号；
  - `resolve` 的所有调用方清单；
  - RED/GREEN 记录；
  - 门禁 summary 路径。
