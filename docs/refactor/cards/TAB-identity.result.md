# TAB-identity 结果

分支 `refactor/tab-identity`（工作区 `/Users/y/data/ios/sshmon-wt/tab-identity`），基线为 BOT-sync 栈顶。

## 做了什么

本机和远端标签现在共用一套身份模型：标签身份就是 `TerminalSplitContainer.id`。这个 UUID 在标签创建时生成，随布局清单持久化，冷启动时原样恢复，不会再指向标签里的任何窗格。窗格身份仍然是窗格自己的 `id`（持久化时用 `sessionID`）。

1. **远端标签有了自己的 UUID**
   - `TerminalSplitContainer<SSHTerminalSession>` 改为 `init(id:primarySession:)`，标签身份不再取锚点窗格的 `id`。
   - `SSHTerminalSession.init` 新增 `tabID` 参数，表示该会话作为标签打开时的身份，默认 `UUID()`。会话作为伴随窗格加入别的标签时，会丢弃自己的这个身份。
   - 新增 `SSHTerminalSession.tabID`（即 `splitContainer.id`）。对窗格来说，它返回的就是持有该窗格的标签的身份，换算由容器负责。
   - `makeTerminalSession(for:explicitID:tabID:instanceNumber:)` 把标签身份一路传下去。
2. **持久化与冷启动**
   - `makeTabRecord` 写入 `session.tabID`。
   - 删除 `layoutPrimary`，不再在首叶失效后改用幸存叶的 ID。
   - `MacTerminalColdRestoreCoordinator.buildTabPlan` 中，本机和远端标签都直接沿用 `tab.tabID`，不再从叶子推导。同时删除了「`leaves` 为空时用 `tabID` 造一个叶子」的旧格式兜底。
   - `restoreRemoteTab` 以第一个存活叶作为宿主，用 `plan.tabID` 创建标签。
   - Workspace 窗口的 `selectedTabID` 和 Workbench 窗口的选中项都写入标签 UUID。
3. **迁移全部「标签级」调用方**
   - 从 `x.id` 改为 `x.tabID` 的调用方：
     - 注册表：`session(byTabID:)`、`terminalSessions` 的查找与删除、`activeTerminalByHost`
     - 选中与标签切换：Workspace 窗口的 `openTabs` / `selectTab` / `closeTab` / `hasOpenTab`、Strip 的 `visibleTerminalTabIDs` / `activeTerminalTabID`、Workbench 的 `selectedSessionID` / `presentedRemoteSessionID`
     - SFTP 作用域键
     - 引用与通知：Directory ref 的 `tabID`、通知 payload 的 `tabID`、`TerminalApprovalRegistry.rootTabID`
     - Bot：Bot 新建远端会话时返回的绑定 ID
     - 界面：命令面板、标签条（`TerminalTopToolbar` / `TerminalStageView` 中只改了标签选择与关闭相关的几行）、快捷键处理、`WorkbenchSessionItem.id`
   - 新增 `remoteTab(containingPane:)`，与本机的 `localTab(containingPane:)` 对称。「窗格 → 标签」的换算只在这两个所有者处进行。
4. **消除「一个参数既可能是标签 ID 也可能是窗格 ID」的入口**
   - `selectWorkbenchSession` 的远端分支只接收标签 ID。需要聚焦某个窗格的调用方先自行聚焦，再选中标签。这条路径正是缺陷 2 的根源。
   - `focusDisplayedWorkbenchTerminal`、`focusTerminalTarget` 和 `resolveTargetTab` 对标签和窗格分开查找，删除了 `$0.id == x || contains(x)` 这类混合匹配。
   - `isSessionPresentedElsewhere` 改为只接收标签 ID，本机和远端走同一个判断。Workbench 关窗时，本机窗格也改为按所在标签判断。
   - `WorkbenchStageResolution.RemoteTabDescriptor` 删除了 `paneIDs`。选中项和 Bot 绑定都只认标签 ID。
   - 远端审批只按窗格匹配。`focusWorkbenchApproval` 的远端分支先换算出所在标签，再聚焦窗格。
5. **移除首窗格所在主机时，标签保留身份**（与缺陷 4 同属一类）
   - 新增 `SSHTerminalSession.hostTab(_:)`，让第一个幸存窗格以原标签 UUID 接管标签。
   - 原来的做法是用幸存窗格的 ID 新建一个标签，再关闭旧标签，这会解绑 Bot、丢失选中项。

## 4 个缺陷在栈顶的核实结果
| # | 栈顶（BOT-sync）状态 | 处理 |
| --- | --- | --- |
| 1 分离首窗格 A 后重新接回，覆盖持有 B 的标签 | 本机已由 SESSION-list 修复；远端在内存中不覆盖，但持久化时标签 ID 等于叶子 ID | 补回归测试 `testLocalFirstPaneFocusAndReopenKeepTheTab`（本机）。远端用例 `exerciseRemovedPrimary` 已改为断言新语义：原标签 UUID 保留 B，A 接回后得到一个新标签 |
| 2 从会话列表聚焦首窗格 A 时实际聚焦的是 B | 已由 SESSION-list 修复，但 `selectWorkbenchSession` 仍同时接受标签和窗格两种 ID | 结构上改为只接收标签 ID；回归测试 `testSessionListFocusOnRemoteFirstPaneLeavesSibling`、`testLocalFirstPaneFocusAndReopenKeepTheTab` |
| 3 冷启动时首叶失效，选中项丢失、工作区空白 | 本机已修复；**远端仍然存在** | 修复（见上文第 2 条）；测试 `testFirstLeafLostOnColdRestoreKeepsTabAndSelection`，本机和远端同时覆盖 |
| 4 远端关闭主窗格后冷启动，Bot 漏同步 | **仍然存在** | 修复；测试 `testRemoteTabKeepsIdentityAndBotAfterFirstPaneClosesAcrossColdRestore`，覆盖两次冷启动往返和 Bot 收到命令 |

## 删除的符号与 rg 零命中
- `SSHTerminalSession.layoutPrimary`
- `TerminalSplitContainer.init(primarySession:)`，由 `init(id:primarySession:)` 取代
- `RemoteTabDescriptor.paneIDs`，以及 `init(tabID:serverID:allServerIDs:paneIDs:displayedPaneID:)`
- `buildTabPlan` 中远端标签 ID 的推导（`leafPlans[0].sessionID`），以及空 `leaves` 的旧格式兜底
- `focusedSessionID` 的 `?? id`、`paneIDs(boundTo:)` 的 `?? [$0]`、`matchingApproval` 的 `$0.sessionID == remote.id`、`owningSplitContainer?.id ?? id`

核对命令：

```
rg -n "layoutPrimary|init\(primarySession|TerminalSplitContainer\(primarySession|paneIDs: Set<UUID>\? = nil|leaves\.isEmpty\s*\?|leafPlans\[0\]\.sessionID|leaves\.first \?\? id|\?\? \[\$0\]|sessionID == remote\.id|owningSplitContainer\?\.id \?\? " App
```

结果为 0 行。

## 改动文件
**生产代码（App/macOS）**
- Terminal/Session：`TerminalSplitContainer.swift`、`TerminalSplitContainer+SSH.swift`、`SSHTerminalSession.swift`、`SSHTerminalSession+StateForwarding.swift`、`SSHTerminalSession+SplitPanes.swift`、`SSHTerminalSession+InputAndPaste.swift`、`SSHTerminalSession+NotificationsAndViewport.swift`、`TerminalApprovalRegistry.swift`、`MacTerminalColdRestoreCoordinator.swift`、`AppModel+TerminalFeatures.swift`
- App：`AppModel+TerminalColdRestore.swift`、`AppModel+WorkspaceSessions.swift`、`AppModel+TerminalTabLifecycle.swift`、`AppModel+TerminalHostRemoval.swift`、`AppModel+SessionDirectory.swift`、`AppModel+SessionManagement.swift`、`AppModel+Workbench.swift`、`AppModel+WorkbenchActions.swift`、`AppModel+WorkbenchSessions.swift`、`ApplicationDelegate+MainMenu.swift`
- Workbench：`WorkbenchStageResolution.swift`、`WorkbenchState.swift`、`WorkbenchRootView.swift`、`WorkbenchWindowController.swift`、`WorkbenchCommandRouter.swift`、`WorkbenchCompanionDrawerView.swift`、`Bots/AppModel+WorkbenchBotIO.swift`、`Bots/AppModel+WorkbenchBots.swift`
- Fleet / MonitorPanels：`WorkspaceWindowController.swift`、`WorkspaceWindowController+Actions.swift`、`MonitorDockSession+Sync.swift`、`MultiHostStripController+PreviewAndGeometry.swift`
- Terminal 的命令面板与视图：`TerminalCommandPaletteController+Items.swift`、`TerminalAppearanceMenuButton.swift`，以及 `TerminalStageView.swift` 和 `TerminalTopToolbar.swift`（只改了标签选择与关闭相关的几行，未碰渲染、滚动和搜索）

**测试（App/Tests/SSHMonAppTests）**
- 新增 `TabIdentityTests.swift`，共 5 个用例。
- 以下文件把作为标签身份使用的 `x.id` 改为 `x.tabID`，窗格位置保持 `.id`：`AirTTYRouteBadgeRenderingTests`、`AirTTYWorkbenchPromptScreenshotTests`、`AppleStandardsRemediationTests`、`M2SFTPFilesAndPortForwardTests`、`MacColdRestoreAndLifecycleTests(+RevocationAndWiring)`、`MacOSOptimizationRegressionTests+SettingsAndMenu`、`MacP205CDFix1RegressionTests(+ColdRestore)`、`MacP205CDFix2RegressionTests(+Layout/+Review)`、`MacP205CDFix3RegressionTests(+StageMatrix)`、`MacP205CDFix4RegressionTests`、`MacSessionDirectoryReviewTests`、`MacSessionDirectoryTests`、`MacTerminalP205CDScreenshotTests`、`SFTPWorkspaceAppTests`、`TerminalArchitectureUpgradeTests+PaletteAndSplits`、`TerminalWorkspacePresentationTests`、`WorkbenchBotCommandSyncTests`、`WorkbenchSessionListTests`、`WorkbenchShellTests`、`WorkbenchV3RedesignTests`、`WorkbenchV3ScreenshotTests`、`WorkbenchWave2RedesignTests`、`WorkbenchWave2ScreenshotTests`
- `MacSessionDirectoryReviewTests.exerciseRemovedPrimary` 原先断言旧语义「标签 ID = 叶子 ID」，已改为断言：原标签 UUID 保留 B，A 接回后得到新标签。

## 测试
所有 xcodebuild 都设置了 `TEST_RUNNER_AIRTTY_DATA_ROOT=$(mktemp -d /tmp/airtty-app.XXXXXX)`，派生数据放在 `.build/XcodeDerivedData`，日志在 `.build/tab-identity/`。
- **RED**（`.build/tab-identity/red.log`）
  - 做法：把基线 bot-sync 复制到临时目录，只加入新测试文件，以及一个仅用于 RED 的 `tabID => splitContainer.id` 垫片。
  - 结果：5 个用例中 4 个失败，失败点如下：
    - `testRemoteTabKeeps…:55`：`XCTUnwrap failed … Cold restore keeps the tab UUID`
    - `testFirstLeafLost…:120/123/124`：远端标签不存在，选中项变为 `nil`，舞台为 `.empty`
    - `testRemovingFirstPanesHost…:218`：`The tab keeps its UUID`
    - `testSessionListFocusOnRemote…:153`：`A tab UUID never names one of its panes`
  - `testLocalFirstPaneFocusAndReopenKeepTheTab` 在基线上就能通过（本机部分已由 SESSION-list 修复），作为回归测试保留。
- **GREEN**（`.build/tab-identity/green.log`、`green-rerun.log`、`green2.log`）
  - 范围：引用终端标签的全部 42 个测试类，共 288 个用例。
  - `green.log` 中有 4 个失败：
    - `testColdRestoreFiveTenThousand…`：测试清单中的 `selectedTabID` 仍写成窗格 ID，已修正，单独重跑通过。
    - `TerminalCursorAndRenderLifecycleTests` 的 2 个用例：「visible output」等待超时。这 2 个用例在**基线上同样失败**（`red-cadence.log`），与本卡无关，可能是机器上另一个门禁占用了渲染。
  - `green2.log` 是修正后的最终整轮结果：288 个用例，6 个跳过，3 个失败。其中 2 个就是上面的渲染节奏用例。另一个是 `testAccountLogout…`，失败原因是清理临时目录时报 `Code=513`（权限问题，环境偶发）。
  - `green3.log`：`testAccountLogout…` 和 `testColdRestoreFiveTenThousand…` 单独重跑，2/2 通过。
- **四项检查**全部 PASS：
  - data-isolation
  - unwired-hooks（136 scanned / 124 wired / 12 allowlisted）
  - `SSHMON_MAS_BUILD=NO` apple-standards（最大 Swift 文件 497 行）
  - go-file-size
- 没有跑全量门禁。

## 身份清单
盘点方法：把 `SSHTerminalSession.id` 临时标为 deprecated 后编译，由编译器列出全部使用处（迁移前 245 处生产代码，迁移后剩 63 处，已全部核对为窗格身份）；`localTabs[` 和 `tabID` 用 rg 盘点。

- **标签身份（`tabID` / `TerminalSplitContainer.id`）**
  - 注册表与选中：`session(byTabID:)`、`terminalSessions` 的增删查、`activeTerminalByHost`、`setActiveTerminalTab`、`WorkbenchState.selectedSessionID` / `presentedRemoteSessionID`、`WorkbenchStageTerminal.tabID`、`RemoteTabDescriptor.tabID`、`displayedTabID` / `remoteTabID` / `localTabID`
  - 本机注册表：`localTabs[...]`（39 处，全部按标签 UUID 作键）
  - Workspace / Strip：`openTabs` 的匹配、`selectTab` / `closeTab` / `hasOpenTab` / `removeClosedTabFromWindow`、`visibleTerminalTabIDs` / `activeTerminalTabID`、`isSessionPresentedElsewhere`
  - 持久化：`TabRecord.tabID`、`TabPlan.tabID`、`WindowRecord.selectedTabID`
  - 引用、通知与审批：`TerminalOpenTabRef.tabID`、`TerminalNotificationPayload.tabID`、`TerminalApprovalRegistry.Entry.rootTabID`、`TerminalTabCommandCompletion.tabID`
  - Bot：`sessionIDs` / `terminalLinks.sessionID` / `ownedSessionIDs` / `bot(owningSession:)` / `removeClosedSession`
  - 其他：SFTP `SFTPSessionKey.sessionID`、`WorkbenchSessionItem.id`、`commandsForTab`、`openTabInCurrentDirectory(from:)`、快捷键的 `closeTab` / `selectTab`
- **窗格身份（`pane.id`；持久化时用 `sessionID`）**
  - 窗格树与分屏：`TerminalSplitTree` 的叶子、`focus` / `split(from:)` / `replaceLeaf` / `removeSettledPane` / `removeForgottenPane` / `requestClosePane`、`focusedSessionID`、`displaySession.id`、`displayedPaneID`、`WorkbenchStageTerminal.paneID`
  - 恢复与引用：`LeafRecord` / `LeafPlan.sessionID`、`TerminalOpenTabRef.paneID`
  - 审批与确认：`WorkbenchPendingApproval.sessionID`、`TerminalApprovalRegistry.paneID`、`MacConfirmedTermination.expectedIdentity(for:)`、`captureLiveAttachmentIdentities` 的键
  - 其他：`TerminalActivityAssertion`、广播排除、`TerminalEmulatorSurface(sessionID:)`、broker 事件的 `sessionId`
- **对象生命周期身份**（锚点对象的 `id`，自洽，不跨持久化）：端口转发 `ownerSessionID`（`AppModel+TerminalFeatures.swift:11`）、`requestContext.owner`
- **换算点（只在所有者处进行）**：`SSHTerminalSession.tabID`（交给容器）、`AppModel.remoteTab(containingPane:)`、`WorkbenchAppState.localTab(containingPane:)` / `boundSessionID(forPane:)` / `paneIDs(boundTo:)`、`AppModel.directoryLocalPane` / `directoryPane`

## 自查（AGY-CODE-RULES 第 2 节）
已检查以下模式：关联对象、全局单例、单场景布尔参数或标志、didSet 对账、可选依赖加回退、新旧路径并存、`try?` 或空 catch、`Task.yield` / `sleep`、为测试开的生产分支。均无新增。

两处值得说明：
- `stopAllCompanionsAndReset` 中的 `guard let primarySession else { return }`：唯一调用方是锚点自身的 `stop()`，`primarySession` 就是 `self`，所以这个分支走不到。
- `WorkbenchWindowController` 的 `guard let tab = local.tab … else { continue }`：不属于任何标签的窗格不会显示在任何窗口里，跳过它就是正确行为。

本卡没有新增或修改任何锁体。

## 未完成与质询
- `SSHTerminalSession+Connection.swift:198` 发给 netd 的 PTY 标签 `"tabId"` 仍写窗格 ID，与本机的 `LocalPTYLaunchSpec` 一致。它只用于诊断，改名属于协议文案，留待 Claude 决定是否进 BACKLOG。
- Autopilot `drillTerminal` 的 `primarySessionID` 来自外部报告，本卡没有追查，原样传给 `selectWorkbenchSession`（只接收标签 ID）。
- 远端标签仍由锚点对象持有容器（这是对象所有权，不再用作身份）。若以后要把 `terminalSessions` 改为直接存容器，需要单开一张卡。
- 旧版清单格式不兼容，也没有写迁移代码（按卡要求）。
- `TerminalCursorAndRenderLifecycleTests` 有 2 个用例在基线上同样失败，与本卡无关。
