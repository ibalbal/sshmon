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

## 返工 1（2026-12-24）

### 0. 设计取舍（比卡片多走的几步）
- **分屏树改成泛型 `TerminalSplitLayout<Leaf>`**。macOS 用 `TerminalSplitTree = TerminalSplitLayout<TerminalPaneID>`。iOS 的一个会话同时就是标签和它唯一的窗格，所以 iOS 用 `MobileSplitTree = TerminalSplitLayout<UUID>`；原型夹具用 `TerminalSessionManagementSplitTree = TerminalSplitLayout<UUID>`。分隔条 ID 仍是 `UUID`。
- **新增 `WorkbenchAgentRequester { .pane(TerminalPaneID), .bot(UUID) }`**。broker 的 `AIRTTY_SESSION_ID` 是窗格 UUID；Bot 自己跑 CLI 时，这个值是 Bot UUID。这两种情况在 netd 字符串边界（`WorkbenchBrokerCoordinator.requester(for:in:)`）就区分开，因此 `?? paneID` 回退可以整个删掉，不再需要在调用点区分。
- **窗格 ID 就是存档 ID**。删除 `SSHTerminalSession.sessionID`（原先是 `core?.id ?? id`）；Core 一律用 `id.rawValue` 创建。从会话列表重开远端存档时，用 `explicitID: TerminalPaneID(checkpoint.sessionID)` 还原成原来的窗格。
- **诊断标签改名为 `paneId`**。PTY 的启动标签在启动时就定下了，而窗格之后可能移到别的标签，写成标签 ID 迟早会过期。`mesh/**` 和 App 里都没有读取这个标签的代码。
- **Bot 的请求方集合移到 `AppModel.requesters(boundTo:)` / `bot(requesting:)`**，同时覆盖本机和远端标签。顺带修掉了 BACKLOG 里「远端分屏窗格的审批归属」这一条 P2。

### 新类型
`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalIdentity.swift`：`TerminalTabID` 和 `TerminalPaneID`，都是 `Hashable, Sendable, Codable`，提供 `rawValue`、`init()`、`init(_:)`、`uuidString` 和 `description`。编解码用 singleValueContainer，所以 JSON 与裸 UUID 字节相同。
相关类型：`TerminalSplitLayout<Leaf>`（含顶层 `TerminalSplitAxis` / `TerminalSplitDirection`）和 `WorkbenchAgentRequester`。

### 结构性修复（第 3 步）
- **额度接力**：`WorkbenchQuotaCoordinator` 按 `TerminalPaneID?` 缓冲和上报，删除了原来的零 UUID 默认键。`onQuotaExhausted` 的回调参数现在是窗格 ID。`AppModel` 用 `tabID(containingPane:)`（本机或远端的拥有者查询）找到标签，再调用 `WorkbenchBotStore.handleQuotaExhausted(tabID: TerminalTabID, …)`。远端窗格没有 `onOutputChunk` 路径，所以不需要额外接线。
- **时间线**：`WorkbenchCompanionDrawerView.timelineSessionID(for:isDemo:)` 用舞台上显示的窗格作键（`stage.terminalSessionID`），切换窗格时键随之改变。
- **跨主机通知**：`focusTerminalTarget` 的工作台分支在所有标签里查找：先用 `tabID` 找标签，再用 `paneID` 经拥有者找，两者都没有时才按主机回退。不再先按主机筛选。
- **跨主机冷恢复**：
  - `MacTerminalColdRestoreCoordinator.buildTabPlan` 删掉了按 `tab.serverID` 的整标签过滤，只要还有一个叶子能恢复就保留该标签，`TabPlan.serverID` 取第一个存活叶子的主机。
  - `resolveWorkbenchNodeID` 先看选中的标签：如果持久化的节点不在这个标签的 `allServerIDs` 里，就改用当前持有这个标签的主机。

### 删除的符号与回退（`rg` 零命中，范围 `App Packages/SSHMonKit/Sources`）
- `WorkbenchAppState.boundSessionID(forPane:)`、`paneIDs(boundTo:)`：`rg -n 'boundSessionID|paneIDs\(boundTo'` → 0。
- `LocalPTYSession.toSessionItem()` 中的 `tab?.id ?? id`：`rg -n 'tab\?\.id \?\? id'` → 0。现在必须显式传入 `tabID:`。
- `WorkbenchPendingApproval.sessionID`：改为 `requester`。`rg -n 'sessionID: Self\.stableUUID'` → 0。
- `SSHTerminalSession.sessionID`：删除后编译器保证没有调用方。
- 诊断标签 `"tabId"`：`rg -n '"tabId"'` → 0。`SSHMonSSHMac` 测试里的 `"tabId"` 只是任意标签透传的样例，与本卡无关。
- `AppModel+Workbench` 中的 `approvalsBySession`：改为按窗格建字典。`rg -n approvalsBySession` → 0。
- 冷恢复中 `makeTabRecord` 的 `tree.replaceLeaf(pane.id, with: pane.sessionID)` 映射：已删除，树的叶子就是窗格 ID。
- `WorkbenchCompanionDrawerView.activeLocalSession` 入参：改为传入 `stage`。

### `init(_ uuid:)` 边界调用点（非测试代码，共 7 处）
| 位置 | 原因 |
| --- | --- |
| `TerminalIdentity.swift` 中的 `init(from:)` | 持久化解码（布局清单、Bot 存储） |
| `App/macOS/Workbench/WorkbenchBrokerCoordinator.swift:226` | netd broker 的 `sessionId` 字符串 → `.pane` |
| `App/macOS/App/RuntimeOptions.swift:188-189` | 系统通知 userInfo 中的字符串 → 标签 / 窗格 |
| `App/macOS/Workbench/WorkbenchStageResolution.swift:135` | 无障碍标识符字符串 → 窗格（UI 测试读取） |
| `App/macOS/Workbench/WorkbenchM3Wiring.swift:373` | `TerminalWriteTarget.sessionID`（Core 的 UUID）→ 窗格 |
| `App/macOS/App/AppModel+SessionManagement.swift:209` | 检查点的 `sessionID` → 重开时还原的窗格 |
| `App/iOS/Stores/TerminalStore+Directory.swift:104` | iOS 会话同时是标签和窗格，在会话列表边界包装 |

### 改动文件
- **Core**：`TerminalIdentity.swift`（新增）、`TerminalSplitTree.swift`、`TerminalSessionDirectoryTypes.swift`、`Bot/WorkbenchBotModels.swift`、`Bot/WorkbenchBotConversationModels.swift`、`Files/WorkspaceFileProvider.swift`（SFTP 作用域键里的 `sessionID: TerminalTabID?`）。
- **Core 测试**：`TerminalSplitTreeTests`、`TerminalSessionDirectoryTests`、`WorkbenchBotModelsAndPersistenceTests`、`WorkspaceFileProviderTests`。
- **macOS**：
  - App 层：`AppModel`、`+SessionDirectory`、`+SessionManagement`、`+TerminalColdRestore`、`+TerminalTabLifecycle`、`+Workbench`、`+WorkbenchActions`、`+WorkbenchSessions`、`+WorkspaceSessions`、`RuntimeOptions`。
  - Terminal/Session：`AppModel+TerminalFeatures`、`MacSessionCommands`、`MacTerminalCloseConfirmation`、`MacTerminalColdRestoreCoordinator`、`MacWorkspaceLayoutStore`、`SSHTerminalSession`（含 `+Connection`、`+InputAndPaste`、`+SplitPanes`、`+StateForwarding`）、`TerminalActivityAssertion`、`TerminalApprovalRegistry`、`TerminalSplitContainer`、`TerminalSplitContainer+SSH`。
  - Terminal/Views：`SSHTerminalPane`、`TerminalAppearanceMenuButton`、`TerminalEmulatorSurface`、`TerminalStageView`、`TerminalTopToolbar`。
  - CommandPalette：`TerminalCommandPaletteController`、`+Items`。
  - Workbench：`LocalPTYLaunchSpec`、`LocalPTYSession`、`WorkbenchBrokerCoordinator`、`WorkbenchCommandRouter`、`WorkbenchCompanionDrawerView`、`WorkbenchLocalTab`、`WorkbenchLocalTerminalStage`、`WorkbenchM3Wiring`、`WorkbenchModels`、`WorkbenchRootView`（含 `+BotStage`、`+Resizers`、`+Sidebar`）、`WorkbenchSidebarView`（含 `+Locations`）、`WorkbenchStageResolution`、`WorkbenchState`、`WorkbenchTopBar`、`WorkbenchWindowController`、`Quota/WorkbenchQuotaCoordinator`。
  - Autopilot：`AutopilotWorkbenchModels`、`AutopilotWorkbenchStore`。
  - Bots：`AppModel+WorkbenchBotIO`、`AppModel+WorkbenchBots`、`WorkbenchBotConversationView`、`WorkbenchBotDemoFixtures`、`WorkbenchBotHeaderBar`、`WorkbenchBotStore`（含 `+Execution`、`+Resume`、`+TerminalSync`）。
  - Fleet：`WorkspaceWindowController`（含 `+Actions`）、`ServerDetailColumnsStage`、`ServerDetailWorkspace`、`WorkspaceTerminalColumnHost`。
  - MonitorPanels：`MonitorDockSession`（含 `+Sync`）、`MultiHostStripController+PreviewAndGeometry`。
- **iOS**：`TerminalStore`（新增 `MobileSplitTree`）、`+ColdRestore`、`+SplitLayout`、`+Directory`、`TerminalSplitWorkspaceView`、`TerminalWorkspaceLayoutStore`、`MobileIOSFeatureVerificationSuite+CockpitTests`、`+TerminalSplitTests`。
- **Shared 原型**：`TerminalSessionManagementStore`、`Fixtures`、`IPadSplitControlsView`、`IPadWorkspaceView`。
- **App 测试**：
  - 新增 `TabIdentityRework1Tests.swift`（7 个用例）。
  - 迁移：`TabIdentityTests`、`WorkbenchTabIdentityTests`、`WorkbenchSessionReplacementTests`、`WorkbenchBotCommandSyncTests`、`WorkbenchBrokerAndLocalPTYTests`、`WorkbenchShellTests`、`WorkbenchV3RedesignTests`、`WorkbenchV31BotConversationTests`、`WorkbenchV3ScreenshotTests`、`WorkbenchWave2RedesignTests`、`WorkbenchWave2ScreenshotTests`、`WorkbenchSessionListTests`、`BotDomainAndPersistenceTests`、`M2Wave2WorkbenchTests`、`MacColdRestoreAndLifecycleTests`（含 `+RevocationAndWiring`）、`MacSessionDirectoryTests`、`MacSessionDirectoryReviewTests`、`MacSessionDirectoryScreenshots`、`MacParityTests`、`MacP205CDFix1/2/3/4RegressionTests`（含 `Fix2+Review`、`Fix3+StageMatrix`）、`MacOSOptimizationRegressionTests`、`TerminalArchitectureUpgradeTests`（含 `+PaletteAndSplits`）、`TerminalSplitTreeMigrationTests`（含 `+Lifecycle`）、`TerminalWorkspacePresentationTests`、`AirTTYLocalPTYLaunchClientTests`（含 `+LaunchSpec`）。
- **文档**：`docs/refactor/BACKLOG.md`、本文件。

类型化后，编译器在旧测试里查出 3 处把窗格 ID 当标签 ID 用的错误，已改成 `.tabID`：
- `MacOSOptimizationRegressionTests:233`
- `TerminalWorkspacePresentationTests:198`
- `MacP205CDFix4RegressionTests:324`

另有几个旧测试依赖已删除的 `?? paneID` 回退，即拿标签 ID 冒充窗格 ID。这些测试改成真实的窗格加标签：
- `WorkbenchBrokerAndLocalPTYTests`：按 broker 的 UUID 注册本机窗格。
- `WorkbenchV3RedesignTests`：自主审批用真实窗格；额度测试显式写出「窗格 → 标签」映射。
- `WorkbenchShellTests`：审批串扰用例改用窗格 ID。

### 测试（RED → GREEN）
- **RED**（基线副本：类型是 UUID 别名，逻辑同 HEAD；`red-base/.build/tab-identity/rw1-red2.log`）：6 个用例中 5 个按预期失败。
  - 额度：Bot 没有进入 `.pausedQuota`。
  - 时间线：键是标签 ID。
  - 跨主机丢失首叶：窗口仍停在 A，舞台为 `empty`。
  - 删除 A：标签不存在。
  - 通知：新开了第二个终端，舞台不对。
  - 字节测试在迁移前代码上也通过。它本来就是不变量：迁移前后排序后的 JSON 完全一致，金样取自迁移前那次运行。
- **GREEN**：
  - 新用例：`rw1-green1` 加 `rw1-dbg2`，6 个全过；`rw1-green3` 加上远端分屏审批归属用例，也通过。
  - macOS 相关测试类：`.build/tab-identity/rw1-green4.log`，25 个类（`MacColdRestoreAndLifecycleTests` 及其全部扩展、MacP205CDFix1–4、MacParity、TerminalSplit*、TerminalTabsAndInputMethod、TerminalWorkspacePresentation、TerminalArchitectureUpgrade、AirTTYLocalPTYLaunchClient、BotDomainAndPersistence、M2Wave2*、WorkbenchBrokerAndLocalPTY、WorkbenchShell、WorkbenchV3*/V31*/Wave2*），**203 个用例，0 失败**。
    - 上一轮 `rw1-green2` 有 3 个失败：
      - `testDetachedPrimaryReturnsIndependently`：`core?.id` 与窗格 ID 比较时，编译器选了 `ObjectIdentifier` 的重载，已改为 `.rawValue`。
      - 登出用例：清理临时目录时报权限错误，单独重跑和最终全量都通过，基线上单独运行也通过。
  - SSHMonKit `swift test --filter "TerminalSplitTreeTests|TerminalSessionDirectoryTests|WorkbenchBotModelsAndPersistenceTests|WorkspaceFileProviderTests|TerminalIdentity"`：`.build/tab-identity/rw1-kit3.log`，37 个用例，0 失败。
  - iOS 构建（`scripts/build-ios.sh`，只构建）：`.build/tab-identity/rw1-ios.log`，**BUILD SUCCEEDED**。
  - 四项检查全部 PASS：`check-unwired-hooks.sh`、`check-data-isolation.sh`、`check-go-file-size.sh`、`SSHMON_MAS_BUILD=NO check-apple-standards.sh`。日志在 `.build/tab-identity/rw1-check-*.log` 和 `rw1-apple.log`。
- 所有 xcodebuild 都设置了 `TEST_RUNNER_AIRTTY_DATA_ROOT=$(mktemp -d /tmp/airtty-app.XXXXXX)`，派生数据放在 `.build/XcodeDerivedData`。

### 自查（AGY-CODE-RULES 第 2 节）
- 没有新旧并存，也没有为单个场景加标志：`?? paneID`、`tab?.id ?? id` 和零 UUID 默认键都已删除。
- 新代码里的 `a ?? b` 只出现在拥有者查询中，例如 `localTab(containingPane:) ?? remoteTab(containingPane:)`：一个标签要么在本机，要么在远端，不属于回退。
- 没有新增 `try?` 或空 catch。
- 测试里没有新增 `sleep` / `Task.yield`。通知用例原来用局部变量配合观察等待，那样永远等不到变化，已改为 `AsyncStream` 加 `nextAirTTYTestEvent`。
- 没有在锁内调用外部代码。
- 改动文件都不超过 500 行。`WorkbenchBotHeaderBar.swift` 是 365 行，但这是原有大小，本卡只改了一行。

### 遗留与质询
- 已写入 BACKLOG（P2）：
  - Bot 归属在异步读取期间可能被改绑。
  - 布局清单仍接受旧写入：仍是 schemaVersion 2，旧清单里的窗格 ID 会被当成标签 ID 读入。
  - `AppModel+WorkbenchBotIO.swift:76-84` 的吞错早已在 BACKLOG（「命令输出读取过期即丢」），没有重复登记。
- BACKLOG 中已标记修复的两条：「netd 诊断标签 `tabId`」「远端分屏窗格的审批归属」。
- 端口转发的 owner 令牌和 `AirTTYTerminalAttachment.requestContext.owner` 仍是通用 UUID 所有者令牌。传给它们的是 `pane.id.rawValue`（`AppModel+TerminalFeatures.swift:11`、`SSHTerminalSession+Connection.swift:211`），这两个类型没有改。

### 返工 1 补充：Codex 复审的两个 P1（2026-12-24）
- **远端首窗格离开后，用原 ID 重开，绑定粘贴被拒**
  - 修法：在拥有者 `TerminalSplitContainer` 处定一条规则：一个窗格属于这个标签，当且仅当它是该标签分屏树的叶子。`session(for:)` 先检查 `tree.leaves.contains`，再依次查 `ownedPanes` 和锚点；`contains` 就是 `session(for:) != nil`；`focusedSession` 改为 `tree.focused.flatMap(session(for:)) ?? panes.first`，去掉了 `?? primarySession` 回退。`panes`、`companions`、`displaySession` 都由这几个派生，互相一致，也没有递归。`WorkbenchM3Wiring` 没有改动。
  - 先查 `ownedPanes` 的原因：已离开的锚点 UUID 回到同一标签时（例如会话列表按窗格 ID 重开存档），标签应当返回新加入的窗格，而不是已关闭的锚点。
  - `TerminalSplitTreeMigrationTests` 的 A4 用例原先断言「复用已关闭锚点的 UUID 会被拒绝」，这条断言保护的正是这个缺陷，已改为验证新窗格加入，并且查询返回的是新窗格。
  - 测试：在 `MacSessionDirectoryReviewTests.exerciseRemovedPrimary` 里补充验证：旧标签的 `session(for: a.id)` 返回 nil；`remoteTab(containingPane:)` 指向新标签；`deliverTextToBoundWorkbenchTerminal` 返回 `.written`，新 PTY 收到了内容。
- **收件箱里点 Bot 自己发起的审批没有反应**
  - 修法：`focusWorkbenchApproval` 按请求方分支处理。`.bot(id)` 调用 `selectWorkbenchBot(id, stageMode: .conversation, in:)`，对话页的审批条（`requesters(boundTo:)` 含 `.bot`）会显示这条审批。原先那条提前返回已删除。
  - 测试：`TabIdentityRework1Tests.testBotsOwnApprovalOpensItsConversation`，断言点击后选中该 Bot、舞台为对话模式，并且审批条匹配到这条审批。
- **RED**：
  - 拿掉修复后，粘贴测试在第 87 行失败，结果为 `rejected(wrongSession)`，第 76 行旧标签也仍返回旧窗格（`rw1b-red2.log`）。
  - 拿掉修复后，Bot 审批测试失败，`selectedBotID == nil`（`rw1b-red.log`）。
- **GREEN**：
  - 相关 25 个类共 204 个用例，0 失败（`rw1b-green3.log`）。
  - iOS 构建 SUCCEEDED，四项检查全部 PASS（`rw1b-*.log`）。
