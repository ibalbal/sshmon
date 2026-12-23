# SESSION-list 结果：Mac 侧栏会话列表打磨（H5 / H6 / H7）

执行：Claude 子代理，2026-12-23，工作区 `sshmon-wt/session-list`（分支 refactor/session-list）。未运行 git，未提交。

## 1. 做了什么

### H5 会话行改成原生侧栏样式
- **行内容只有一个来源**：新增 `WorkbenchSessionRowContent`（`App/macOS/Workbench/WorkbenchSessionRowContent.swift`）。它是纯值，输入是 Directory 的 `TerminalSessionRow` 加上本机已打开显示的 `Display`（标题、目录、本机控制角色、Agent 活动），输出标题、状态、次要行、例外提示和拒绝原因。视图不再自己推导状态。
- **动作只来自 Directory**：行的右键菜单和悬停时出现的「…」都用 `WorkbenchSessionActions`，内容就是 `AppModel.commands(for:)`，也就是 `row.actions` 按固定顺序映射出来的命令。视图里没有第二份能力判断。
- **标题**：用户改过的名字优先；否则用打开的显示所显示的 shell 或前台命令（本机取 `LocalPTYSession.title`，远端取 `activeCommand`，再退到 OSC 标题）；再退到存档标题；最后是「终端」。netd 的默认名就是设备名（`mesh/ptyhost/info.go:33`），不再拿来当标题。`AppModel.sessionName` 改为调用同一个函数，结束确认框、菜单栏「管理会话」、命令面板因此一起修好。
- **版式**：每行一个主标题，加一行次要信息（`~/路径 · 3小时14分钟`、`已断开 · ~/src`、`后台运行 · 1天1小时`、`已结束 · 16:06`、`离线 · 状态未知`）。路径在中间截断，命令在末尾截断。只有在需要时才出现第三行：别的设备在控制、有设备在旁观、共享访客、Agent 等待审批或有未读输出。拒绝原因以红色单独成行。
- **状态标记**：运行中或后台是绿色实心点，已断开是铜色虚线圈，已结束是灰色空心圈，离线用 `wifi.slash`，删除失败用三角警告。次要行的文字表达同一状态，所以状态不只靠颜色传达。
- **交互**：单击、双击或回车都执行主动作（可接回时接回，否则显示标签页，再否则查看上次画面）。双击的第二次点击会被忽略，避免重复提交。↑↓ 在行间移动焦点，焦点行显示强调色描边。悬停、选中或键盘聚焦时，行尾出现「…」。删除失败的行在行尾保留一个可见的「重试」，因为这是需要处理的错误。忙碌时行尾显示小菊花。
- **VoiceOver**：每行是一个元素。标签是标题，值是次要行加提示，提示语是主动作；其余命令和「关闭标签页」作为具名动作提供。

### H6「新建 Shell」改为原位替换
- **裁定：原位替换是正确的产品语义。** 用户此时正在看一个已结束会话的标签，点「新建 Shell」是想在这里继续工作，等同于 iTerm2 / Terminal 的「重新启动会话」。另开一个新标签会把已经没用的旧标签留在原处，用户还得手动关掉。没有打开的显示时（侧栏里的纯存档行）没有「原位」可言，仍然新开一个标签。
- **由所有者统一处理**：`AppModel.manage(.reconnectNew)` 调用新增的 `startShellReplacing(_:on:in:)`（`App/macOS/App/AppModel+SessionReplacement.swift`）。横幅、悬浮胶囊、侧栏菜单、菜单栏都走这一处，调用点没有改动。
  - 分屏中的窗格：先由该分屏容器从这个窗格分出新窗格，再移除旧窗格，新窗格正好占据原来的槽位。本机和远端用的是同一套容器 API。
  - 单窗格标签：在同一窗口新开 shell，工作目录沿用原会话，然后把新标签移到旧标签的位置，再关闭旧显示。
  - 新会话使用新的标识，旧会话的存档保留在侧栏历史中，不会被新会话的检查点覆盖。
- 为了拿到新标签，`launchWorkbenchSession` 现在返回新标签的 ID（`@discardableResult`，其他调用方不受影响）。

### H7「更多新建选项」的无障碍标签
- **根因**：只有图标的无边框 `Menu` 会落成 `SwiftUIPopupButton`（`NSPopUpButton`）。VoiceOver 读的是图片的描述，`chevron.down` 在中文下读作「向下移动」。`.accessibilityLabel`、`Label(...).labelStyle(.iconOnly)`、给图片加 `.accessibilityLabel` 这三种做法都不生效，已用测试逐一验证。
- **修复**：新增 `WorkbenchMenuSymbol`（`App/macOS/Workbench/WorkbenchMenuSymbol.swift`），用带 `accessibilityDescription` 的 `NSImage` 作为菜单图标。顶栏的新建菜单抽成独立的 `WorkbenchNewSessionMenu`，以便测试。同一文件里同类的「分屏菜单」「更多操作」以及会话行的「…」也一并改用它。

## 2. 删除了什么
- 旧 `WorkbenchSessionLine` 的整套字段与子视图：`name`、`subtitle`、`activity` 参数，以及 `symbol`、`detail`、`summary`、`actions` 计算属性。
- 行内的可见按钮：「聚焦标签 / 接回 / 查看上次画面」主按钮、整行宽的「重试删除」按钮、悬停时出现的 `xmark` 关闭按钮。
- 行内的 `RouteBadgeView(route: info.route, state: .observing)`，即「本机」chip。
- 文案「已在标签中打开」「后台运行 · 未开标签」「运行 Xh Ym」「上次画面 · 日期」，以及「本机控制 / 旁观」角色标签（`activityLabel` 的 `core` 参数和角色分支）。
- `MacSessionCommand` 中 `.focus` 的标题「聚焦标签」改为「显示标签页」。
- 零命中确认：`rg -n "activityLabel\(for: item, core|RouteBadgeView\(route: info.route|聚焦标签|subtitle: core\?.state.title" App` → zero hits。

### 旧行为对照
| 旧的可见行为 | 新位置 | 测试 |
|---|---|---|
| 路径（subtitle） | 次要行的目录，`RowContent.subtitle` | content 表 active / disconnected |
| 运行 Xh Ym | 次要行的时长 | content 表 active / renamed-background |
| 后台运行 · 未开标签 | 状态 `.background`，显示「后台运行 · 时长」 | renamed-background |
| 已在标签中打开 | 删除：单击即可打开；选中态表示当前标签 | 需 Claude 认可 |
| X 正在控制、N 台设备旁观 | 只在对方控制或有人旁观时出现在提示行 | multi-controller |
| 本机控制、旁观 | 本机是控制者时不再显示（默认状态）；旁观时显示「本机旁观」 | multi-controller / active |
| 共享访客 · 到期 | 提示行 | 截图未覆盖（访客行逻辑未改） |
| 已结束 · 退出码 N、上次画面 · 日期 | 「已结束 · 退出码 N · 时间」 | ended |
| 离线 · 状态未知 | 同 | offline |
| 本地历史删除失败 | 状态行，加行尾「重试」 | 截图 |
| 拒绝原因 | 红色问题行 | 截图（vim 行） |
| 正在处理… | 行尾菊花，读作「正在处理」 | — |
| 聚焦标签 / 接回 / 查看上次画面按钮 | 单击、双击、回车，菜单中也有 | actions 测试中的 primary 列 |
| 关闭标签页（菜单和悬停 x） | 右键菜单和「…」 | — |
| 本机 chip | 删除；节点标题行已有路线徽标 | 需 Claude 认可 |

## 3. 改动文件
新增：
- `App/macOS/Workbench/WorkbenchSessionRowContent.swift`（144 行）
- `App/macOS/Workbench/WorkbenchSessionLine.swift`（约 177 行）
- `App/macOS/Workbench/WorkbenchMenuSymbol.swift`
- `App/macOS/App/AppModel+SessionReplacement.swift`（49 行）
- `App/Tests/SSHMonAppTests/WorkbenchSessionListTests.swift`

修改：
- `App/macOS/Workbench/WorkbenchSessionList.swift`：只留列表；焦点、↑↓、回车由列表持有；空状态和离线状态分组
- `App/macOS/Workbench/WorkbenchSidebarView+Locations.swift`：构造 `Display`；`activityLabel` 只保留 Agent 关注项
- `App/macOS/Terminal/Session/MacSessionCommands.swift`：`.focus` 标题改为「显示标签页」
- `App/macOS/Workbench/WorkbenchTopBar+Menus.swift`：H7
- `App/macOS/App/AppModel+SessionManagement.swift`：H6，一行
- `App/macOS/App/AppModel+WorkbenchSessions.swift`：H6，`launchWorkbenchSession` 返回新标签 ID
- `App/macOS/App/AppModel+SessionDirectory.swift`：H5 标题的所有者（`sessionName`、`directoryDisplayTitle`、`directoryWorkingDirectory`）
- `App/Tests/SSHMonAppTests/MacSessionDirectoryScreenshots.swift`：迁移到新 API，加入最坏数据

没有碰终端视图、滚动或搜索相关文件。

## 4. 测试
命令（环境变量与 `step_macos_app` 一致，`TEST_RUNNER_AIRTTY_DATA_ROOT=$(mktemp -d /tmp/airtty-app.XXXXXX)`，派生数据放在 `.build/XcodeDerivedData`；脚本在 `.build/session-list/run-tests.sh`）：

```
xcodebuild … -only-testing:SSHMonAppTests/MacColdRestoreAndLifecycleTests \
  -only-testing:SSHMonAppTests/AirTTYTerminalConnectionTests -only-testing:SSHMonAppTests/MacParityTests test
```

- **RED**（`.build/session-list/red.log`，H6 临时改回旧调用；`red-h7.log`）：
  - `testNewShellReplacesEndedTabInPlace`：`("3") is not equal to ("2") - The ended tab is replaced, not joined by a second tab`；旧标签仍在；位置不对。
  - `testNewSessionMenuAccessibilityLabel`：`("向下移动") is not equal to ("更多新建选项") - label= title= image=向下移动`，与体验发现一致。
  - `testSessionRowContentDerivesFromDirectory` 和 `testSessionRowActionsAreTheDirectoryMatrix` 针对的是新类型，旧代码没有对应物，所以不适用 RED。
- **GREEN**（`.build/session-list/final.log`）：`** TEST SUCCEEDED **`，48 passed，0 failed。其中新增 5 个：表驱动的行内容（活动 / 已结束 / 已断开 / 多控制者 / 改名后台 / 离线）、动作与 Directory 矩阵一致加主动作、H6、H7、截图。原有的冷恢复、tab4「新建 Shell」、分屏和连接用例都通过。
- `scripts/check-unwired-hooks.sh`：PASS（134 scanned, 122 wired）
- `scripts/check-data-isolation.sh`：PASS
- `scripts/check-apple-standards.sh`：PASS（28 条为既有的建议性警告；最大 App 文件 497 行）
- `scripts/check-go-file-size.sh`：PASS
- 没有跑全量门禁（按卡要求）。

## 5. 截图（离屏）
`docs/refactor/phase-2-evidence/session-list/`：`light-default.png`、`light-large.png`、`dark-default.png`、`dark-large.png`。
左栏是典型数据：选中的 zsh、npm run dev 有未读、已断开并被拒绝的 vim、旁观中的 htop、改过名的后台会话、已结束、删除失败，以及离线节点和空节点。右栏是最坏数据：40 个会话，包括超长命令、超长路径、中文加 emoji、单字符、12 台设备连接。
由 `testSessionListScreenshots` 在设置 `TEST_RUNNER_AIRTTY_CAPTURE_P205D2_DIR` 后生成。`MacSessionDirectoryReviewTests` 也读这个变量，会多写一张 `running-local.png`，已删除。

## 6. apple-design 五维自查（Critical 0 / High 0）
1. **无障碍**：文字用系统文本样式；纯图标控件都有名字（「…」和三个顶栏菜单经 `WorkbenchMenuSymbol` 命名，H7 测试覆盖）；状态同时有文字；键盘可完成 ↑↓、回车和具名动作；开启增强对比度时加描边。无 Critical。
   - Medium：「…」点击区 24×28，高于桌面最小值 20，低于默认值 28。
   - Medium：macOS 不跟随 `dynamicTypeSize`，大字号是手动切换字体（title3 / body）实现的，放大幅度有限。
2. **平台惯例**：采用原生侧栏行（Finder / Mail 式两行），右键菜单，悬停反馈；所有命令也在菜单栏「管理会话」中。无 High。
3. **视觉**：一种颜色只表示一件事（绿 = 运行，铜 = 需关注，灰 = 结束，红 = 拒绝）；去掉了 chip 和按钮堆叠；最坏数据下没有溢出或重叠。
   - Low：选中态沿用节点行的灰色填充，而不是系统强调色，这是为了与节点行一致。
4. **交互**：忙碌时立即显示菊花；破坏性动作沿用现有 NSAlert 确认；双击不会重复提交。
5. **文案**：「显示标签页」「已断开」「后台运行」「本机旁观」都说明了状态或动作，不暴露实现细节。

## 7. 第 2 节补丁写法自查
检查过：关联对象、单例或全局表（只用了已有的 `AppLanguageStore.shared.tr`）、新增布尔标志或豁免、didSet 对账、可选依赖加回退、`try?` 或空 catch、暂态拼凑、测试里的 sleep / yield、断言实现细节。均无命中，以下两处说明理由：
- `NSApp.currentEvent?.clickCount ?? 1`：沿用节点行已有的写法，用来区分双击的第二次点击，不是依赖回退。
- `WorkbenchMenuSymbol` 的 `Image(systemName:)` 分支：只有符号名拼错时才会走到，依然保留可见且有名字的控件。它不是另一条业务路径。

新增锁体：无。

## 8. 质询 / 需 Claude 裁定
1. **白名单外的文件**：`AppModel+SessionDirectory.swift`（H5 标题的所有者是 `sessionName`；只在视图里改会留下两套命名）、`AppModel+SessionManagement.swift`（改一行）、`AppModel+WorkbenchSessions.swift`（返回值）、新增 `AppModel+SessionReplacement.swift`。这些都是 H5 / H6 的所有者修复，请确认。
2. **删除每行的路线 chip 和「已在标签中打开」**：理由是节点标题已经显示路线，单击即可打开。请确认。
3. **H6 的分屏主窗格边界**：已结束的窗格如果正好是分屏标签的主窗格，替换后沿用现有 `removeForgottenPane` / `removeSettledPane` 的语义（与「关闭显示」一致），本卡没有改动这部分。

## 9. 未完成 / 进 BACKLOG
- 只在宿主运行、本机没有显示的会话，标题是「终端」，因为 netd 不提供前台命令名。需要 netd 在 `AirTTYPTYSessionInfo` 中加前台命令字段（Go 契约，归 agy / 接口卡）。
- 会话列表的字符串（包括原有的「接回」「暂无会话」和新增的「显示标签页」）在 `Localizable.xcstrings` 中都没有英文条目。这是 05D-2 遗留，本卡没有补。
- H7 属于同一类问题：App 内其他纯图标的无边框 `Menu`（`MonitorDockView`、`PanelView*`、`TerminalTopToolbar*`、`SSHSFTPPane*`、`FleetServerRowView` 等）很可能同样被读成符号名，应统一改用 `WorkbenchMenuSymbol`（或把它移到 SharedUI）。这些文件不在本卡范围。
- 没有真机 VoiceOver 录屏。H7 的证据是测试直接读取 `NSPopUpButton` 会被朗读的名字。

## 返工 1（回应 Codex REJECT：`docs/refactor/dispatch/SESSION-list-review-codex.last.md`）

### 做了什么
- **H6：原地替换叶子。** 分屏树的所有者 `TerminalSplitContainer` 新增了 `replaceLeaf(_:) -> Pane?`。
  - 它在同一个位置换掉旧叶子，叶子数和布局都不变，不占分屏名额。
  - 单窗格和多窗格、本机和 SSH 走同一条路径。
  - `startShellReplacing` 改成 async，步骤是：先按「关闭显示」收尾旧窗格（detach），再 `replaceLeaf`，然后聚焦新窗格，最后 `persistWorkspaceLayoutManifest()`。冷启动时恢复的布局指向新叶子。
- **标签身份与窗格身份分离。**
  - 容器的 `primarySessionID` 改成 `id`（标签自身的身份）。
  - 本机标签在注册时分配新的 `UUID()`，不再用首个窗格 ID 当键。本机窗格 ID 就是存档 ID，重开历史时会复用，所以 P0「重开 A 的历史覆盖原标签」这一类问题由「标识不同即不复用」整体消除。
  - SSH 标签的身份仍是锚点对象的 `.id`。窗格对象每次都生成新的 `.id`，所以没有碰撞。侧栏的 SSH 标签项改为读取当前显示的窗格（`displaySession`）的状态，不再读锚点。
  - 舞台契约 `WorkbenchStageTerminal.local` 和 `WorkbenchStageContent.localTerminal` 由 `(sessionID)` 改成 `(tabID:, paneID:)`，与 remote 对称。`resolve` 的输入由 `localSessionIDs: Set` 改成 `localTabs: [tabID: 显示的 paneID]`，`localSessionID` 改名为 `localTabID`。
  - 迁移了按 ID 查找的调用点：`focusDisplayedWorkbenchTerminal`、`localPTYSession(for:)`（窗格 ID 或标签 ID）、冷启动 `restoreLocalTab` / `existingRestoredWorkbenchTabID`、bot 配额 / IO、通知 / 审批 / 动作中取容器 `id` 的地方。
- **P1 关闭。** 删除了视图层自行添加的「关闭标签页」。行的所有动作（包括 `.closeDisplay` / `.detach` / `.terminate`）都来自 Directory，并按行的 `openTab` ref 定位到该行自己的窗格。侧栏的选中判断、items 查找和 bot 过滤改用 `AppModel.directoryTab(ref)`，由所有者把 ref 映射到 `(标签 id, 是否为聚焦窗格)`。

### 删除的符号
- `startShellTab(...)`，以及 `Array.move` 辅助函数（整个「先分屏再删除」的替换路径）
- `TerminalSplitContainer.primarySessionID`
- `TerminalSplitContainer.resetToPrimary()`：由 `restoreSplitLayout(tree: .init(leaf: id), companions: [])` 取代
- `WorkbenchSessionLine.close`、`WorkbenchSessionActions`（视图层的关闭项）
- `WorkbenchSidebarView.onCloseSession`
- `WorkbenchStageContent.localSessionID`、`.local(sessionID:)`、`.localTerminal(sessionID:)`
- `launchWorkbenchSession` 的 `UUID?` 返回值（已无调用方，恢复为 Void）

### 改动的文件
- 生产代码：`App/macOS/Terminal/Session/TerminalSplitContainer.swift`、`TerminalSplitContainer+SSH.swift`、`SSHTerminalSession+NotificationsAndViewport.swift`、`TerminalApprovalRegistry.swift`、`AppModel+TerminalFeatures.swift`；`App/macOS/App/AppModel+SessionReplacement.swift`、`AppModel+SessionManagement.swift`、`AppModel+SessionDirectory.swift`、`AppModel+WorkbenchSessions.swift`、`AppModel+WorkbenchActions.swift`、`AppModel+TerminalColdRestore.swift`、`AppModel+Workbench.swift`；`App/macOS/Workbench/LocalPTYSession.swift`、`WorkbenchLocalTab.swift`、`WorkbenchStageResolution.swift`、`WorkbenchWindowController.swift`、`WorkbenchRootView.swift`、`WorkbenchRootView+Stage.swift`、`WorkbenchRootView+Sidebar.swift`、`WorkbenchCommandRouter.swift`、`WorkbenchM3Wiring.swift`、`WorkbenchSidebarView.swift`、`WorkbenchSidebarView+Locations.swift`、`WorkbenchSessionLine.swift`、`Bots/AppModel+WorkbenchBotIO.swift`。
- 测试：
  - 新增 `App/Tests/SSHMonAppTests/WorkbenchSessionReplacementTests.swift`。
  - 修改 `WorkbenchSessionListTests.swift`：H6 现在断言标签身份和位置不变，窗格被原地换掉。
  - 修改 `MacSessionDirectoryScreenshots.swift`、`MacParityTests.swift`、`MacP205CDFix3RegressionTests.swift`、`MacP205CDFix3RegressionTests+StageMatrix.swift`、`MacP205CDFix2RegressionTests+WindowIsolation.swift`：这些测试原来把窗格 ID 当标签 ID 用，现改为标签 ID / `localTab(containing:)` / `(tabID:, paneID:)`。

### 测试
- **RED**（`.build/session-list/rework-red.log`）：临时把生产代码改回旧行为（标签以窗格 ID 为键，替换受分屏名额限制），跑完已恢复。
  - `testNewShellReplacesPaneOfFullSplitInPlace` 报 `caught error: "unavailable"`。
  - `testReopeningReplacedFirstPaneKeepsItsFormerTab` 报 `("1") is not equal to ("2")`，标签被覆盖，并报出「A tab identity never names a pane」。
  - `testReplacedLayoutColdRestoresToNewLeaf` 和 `testClosingRowClosesItsOwnPaneNotTheFocusedOne` 在这次变异下仍通过，属于回归护栏。原来那个关闭缺陷在视图层，新增的关闭用例只覆盖 Directory 路径，没有复现它；它是靠删掉视图层的入口从结构上消除的。
- **GREEN**（`.build/session-list/rework-green.log`，使用 `TEST_RUNNER_AIRTTY_DATA_ROOT` 临时根）：`run-tests.sh rework-green`，覆盖 `MacColdRestoreAndLifecycleTests MacParityTests AirTTYTerminalConnectionTests WorkbenchShellTests MacP205CDFix1/2/3RegressionTests AirTTYLocalPTYLaunchClientTests WorkbenchBrokerAndLocalPTYTests TerminalArchitectureUpgradeTests TerminalSplitAndPasteSanitizationTests TerminalSplitPolishTests TerminalSplitTreeMigrationTests BotDomainAndPersistenceTests WorkbenchV31BotConversationTests AirTTYRouteBadgeRenderingTests MacSessionDirectoryTests MacSessionDirectoryReviewTests M2Wave2WorkbenchTests`。结果为 `** TEST SUCCEEDED **`、rc=0、165 passed、0 failed。
- **四项检查**全部 PASS：`check-unwired-hooks`（134 scanned / 122 wired / 12 allowlisted）、`check-data-isolation`、`SSHMON_MAS_BUILD=NO check-apple-standards`、`check-go-file-size`。
- 没有跑全量门禁。

### 未完成 / 进 BACKLOG
- 远端标签的身份仍取自锚点对象：锚点被原地替换后，它是一个不在树里的「标签对象」，生命周期由容器的 `panes` 管理。更彻底的做法是把 SSH 标签也拆成独立的标签对象，与 `terminalSessions: [SSHTerminalSession]` 的结构重构一起做。
- `activeWorkbenchLocalSessionID(in:)` 返回的已经是标签 ID，但名字没改，留待顺手重命名。

## 返工 1 补完（回应 `docs/refactor/dispatch/SESSION-list-rereview-codex.last.md` 的 3 处漏迁）

原则：标签身份（tab UUID）和窗格/会话身份（pane / session ID）是两种值。每个使用方只用其中一种，换算只发生在所有者处。

### 做了什么
1. **冷启动原样恢复 tab UUID。**
   - `layoutRecord.tabID` 改存容器自身的 `id`。
   - 规划阶段：本机标签保留记录里的 `tabID`；远端标签仍以主窗格为身份，主窗格丢失时改用第一个存活的窗格。
   - `registerLocalPTYSession(_:as:)` 改为由调用方传入身份，自己不再生成。新标签传 `UUID()`，`restoreLocalTab` 传 `plan.tabID`，`restoreLocalLeaf` 传 `UUID()` 并返回新 tab 的 id。
   - `existingRestoredWorkbenchTabID` 和 `resolveWorkbenchNodeID` 按 `localTabs[tabID]` 查找。
   - 旧清单格式不做兼容。
2. **命令完成回调**：本机回调先通过 `localTab(containingPane:)` 把窗格换成所在的 tab，再交给 Bot（远端原本就传 tab id）。broker 事件同样先换成 tab，再更新侧栏项并同步 Bot，走 `WorkbenchAppState.boundSessionID(forPane:)`。
3. **内联审批**：审批只认发起审批的窗格。
   - `matchingApproval` 改收 `localPaneIDs`（当前标签的叶子），以及 `botPaneIDs`（来自 `paneIDs(boundTo:)`：Bot 的本机标签下的窗格、远端会话、Bot 自身）。
   - 侧栏标签项用该标签任一窗格的审批。
   - 清除审批时用 `localTabs[item].contains(pane)` 判断。
   - `focusWorkbenchApproval` 先聚焦发起的窗格，再按 tab 选中。
   - Bot 自治授权按 `boundSessionID(forPane:)` 找 Bot。
4. **Directory ref 统一**：本机行的 ref 改为 `.init(tabID: tab.id, paneID: pane.id)`，与远端同形；原先 `tabID` 字段里存的是窗格 ID。
   - 新增 `directoryLocalPane(ref)`。`directoryCore`、`directoryDisplayTitle`、`directoryWorkingDirectory`、`directoryTab`、`focusDirectoryTab`、`openDirectorySession`、`removeDirectoryDisplay`、`bindManagement`、`startShellReplacing` 全部改为先取 tab 再取窗格。
   - `ref.paneID == nil` 不再用来判断「本机」。
5. **按身份拆分查找**：
   - `localTab(containing:)`（tab 或窗格都能传）拆成 `localTabs[tabID]` 和 `localTab(containingPane:)`。
   - `localPTYSession(for:)` 只接收窗格 ID。
   - `selectWorkbenchSession` 的本机分支只接收 tab ID；手里只有窗格的调用方（审批、`focusTerminalTarget`）先换算。
   - `focusDisplayedWorkbenchTerminal` 的 `tabID` / `paneID` 两个参数各按自己的身份查找。

### 删除的符号
- `WorkbenchAppState.localTab(containing:)`
- `registerLocalPTYSession(_:) -> UUID`（由 `registerLocalPTYSession(_:as:)` 取代）
- `matchingApproval(... localSession:bot:)` 的这两个参数
- `localPTYSession(for:)` 对 tab ID 的兜底
- 本机 ref「`paneID == nil`」的约定

### 改动的文件（本节新增）
- 生产代码：
  - `App/macOS/Workbench/WorkbenchState.swift`、`WorkbenchLocalTab.swift`、`WorkbenchRootView.swift`、`WorkbenchWindowController.swift`、`WorkbenchBrokerCoordinator.swift`
  - `App/macOS/Workbench/Bots/AppModel+WorkbenchBotIO.swift`、`Bots/AppModel+WorkbenchBots.swift`
  - `App/macOS/Terminal/Session/MacTerminalColdRestoreCoordinator.swift`、`AppModel+TerminalFeatures.swift`、`MacSessionCommands.swift`
  - `App/macOS/App/AppModel+TerminalColdRestore.swift`、`AppModel+WorkbenchSessions.swift`、`AppModel+WorkbenchActions.swift`、`AppModel+SessionDirectory.swift`、`AppModel+SessionManagement.swift`、`AppModel+SessionReplacement.swift`、`AppModel+Workbench.swift`
- 测试：
  - 新增 `App/Tests/SSHMonAppTests/WorkbenchTabIdentityTests.swift`。
  - 修改 `WorkbenchSessionReplacementTests.swift`、`MacParityTests.swift`（冷启动后 tab UUID 不变；丢失首个窗格后选中项仍是原 tab）、`MacSessionDirectoryReviewTests.swift`、`MacP205CDFix2RegressionTests+WindowIsolation.swift`、`MacP205CDFix3RegressionTests.swift`、`MacP205CDFix3RegressionTests+StageMatrix.swift`、`WorkbenchShellTests.swift`。

### 测试
- **RED**（`.build/session-list/rework-fin-red.log`）：临时把生产代码改回旧行为（恢复时生成新 UUID、完成回调传窗格 ID、侧栏按 tab ID 查审批），跑完已恢复。
  - `testBotBoundLocalTabSurvivesColdRestore` 报 `XCTUnwrap failed … The tab keeps its persisted identity`。
  - `testLocalCommandCompletionReachesTheTabsBot` 报 `Timed out waiting for completion synced to the bot`。
  - `testLocalInlineApprovalMatchesThePaneThatAsked` 报 `("nil") is not equal to ("Optional("local-ask")")`。
- **GREEN**（`.build/session-list/rework-fin-green.log`，使用 `TEST_RUNNER_AIRTTY_DATA_ROOT` 临时根）：在上一节 19 个类的基础上加 `ObservationAndActivitySnapshotTests`。结果为 `** TEST SUCCEEDED **`、rc=0、177 passed、0 failed。
- **四项检查**全部 PASS：unwired-hooks（134 / 122 / 12）、data-isolation、`SSHMON_MAS_BUILD=NO` apple-standards、go-file-size。
- 没有跑全量门禁。

### 身份清单（rg `localTab` / `localPTYSessions[` / `tabID`，App/macOS 生产代码）
- **tab UUID**
  - `localTabs[...]`：舞台 `.local(tabID:, paneID:)` / `.localTerminal`、`WorkbenchRootView`（`activeLocalPTYSession`、审批的叶子）、`WorkbenchRootView+Stage:282`、`+Resizers:90`、`WorkbenchCommandRouter` 222/368/383、`WorkbenchM3Wiring:339`、`WorkbenchWindowController` 129/227/368、`MacSessionCommands:81`
  - `AppModel+WorkbenchActions` 172/229（`selectWorkbenchSession`）、`AppModel+WorkbenchSessions` 62/71/78/259（注册、刷新、启动聚焦）
  - `AppModel+TerminalColdRestore`（恢复、存盘、选中、节点解析）、`AppModel+SessionDirectory` 的 `directoryTab` / `directoryLocalPane`、`AppModel+SessionReplacement`
  - Bot：`AppModel+WorkbenchBotIO` 30/128、`AppModel+WorkbenchBots:185`
  - `TerminalOpenTabRef.tabID`（本机和远端都是）、`TabRecord.tabID` / `TabPlan.tabID`（本机）
  - `WorkbenchSessionItem.id`（`LocalPTYSession.swift:383`）、`selectedSessionID`、Bot 的 `sessionIDs` / `terminalLinks`
- **窗格 ID**
  - `localPTYSessions[...]`：`AppModel+WorkbenchSessions` 122/149/180/190（重启、关闭；调用方是容器的 closeTab 和舞台的 restart，传的都是窗格）、`AppModel+TerminalColdRestore` 147/157 和 `AppModel+SessionManagement:210`（存档 ID 就是窗格 ID）、`WorkbenchBrokerCoordinator:194`、`localPTYSession(for:)`（`WorkbenchM3Wiring:372`，写入目标）
  - `localTab(containingPane:)`：`AppModel+WorkbenchActions:55`（呈现检测，调用方传窗格）、`AppModel+WorkbenchSessions` 200/304、`AppModel+WorkbenchBotIO:76`、`AppModel+TerminalFeatures` 118/173
  - 其他：`TerminalOpenTabRef.paneID`（本机）、`WorkbenchPendingApproval.sessionID`、broker 事件 `sessionId`、启动请求 `sessionID`（`LocalPTYSession.swift:279`）
- **换算点（只在所有者处）**：`WorkbenchAppState.localTab(containingPane:)`、`boundSessionID(forPane:)`、`paneIDs(boundTo:)`、`AppModel.directoryLocalPane(_:)`
- **未改，留待复核**
  - `TerminalSplitContainer.focusedSessionID` 的 `?? id`：活容器的树不会为空，这个分支走不到；SSH 的 `id` 就是锚点窗格。
  - Autopilot `drillTerminal` 的 `primarySessionID`：来源是外部报告，本卡没有追查。
  - 远端标签仍以锚点为身份，已在上一节记入 BACKLOG。
