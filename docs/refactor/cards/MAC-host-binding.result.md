# MAC-host-binding · 本机与 SSH 共用一个终端宿主

**单一所有者是 `MacTerminalHostBinding`。** 卡片建议把两类会话共有的 `SSHShellView` 宿主行为收进一个类型。实现采用这个类型，没有另起第二套 overlay 或第二张回调表。

`SSHTerminalSession` 与 `LocalPTYSession` 各自持有一个 `host`。共有回调只在 `MacTerminalHostBinding.attach(shell:offersSFTP:)` 赋值一次。`ViewportOverlayState` 仍是原来的嵌套类型，实例只放在 `host.overlay`；SSH 的 `overlayState` 是指向它的计算属性。SSH 专属回调只在 `configureSSHOnlyCallbacks()` 赋值。分屏广播与同标签偏好同伴由通用 `TerminalSplitContainer.bind` 接线。本机确认条是 `LocalTerminalHostChrome`，放在 `.equatable()` 窗格外面，复用 SSH 已经在用的粘贴、OSC 52、粘滞命令和广播条。

确认时使用弹出时已经写进 `PendingTerminalPaste` 的 `target` 与 `broadcastTargets`。确认回调把这份暂存交给 `SSHShellView.confirmPendingMultilinePaste(_:)`，不再读取「当前」写入目标。

## 回调归属

菜单是否出现仍由对应回调是否为 `nil` 决定。`attach` 不覆盖调用方事先设置的 `browserOpener`。

| 回调 | 归属 | 位置 |
| --- | --- | --- |
| `multilinePasteRequested`、`pasteDeliveryFeedback` | 共有 | `MacTerminalHostBinding.swift:141-144`，状态 `overlay.pendingMultilinePaste`，提示 `overlay.statusToastMessage` |
| `clipboardCopiedFeedback`、`selectionDidChange` | 共有 | 复制条与 `overlay.canCopy`，`:111-114`、`:135` |
| `semanticLinkOpened` | 共有入口 | `:138`。SSH 把 `linkOverride` 指到 `handleSemanticLinkHit`。本机：网页与 localhost 交给 `browserOpener`；本机存在的文件同样打开；不存在则提示「本机没有这个文件」 |
| `currentDirectoryProvider` | 共有 | `:137`。SSH 读 `ownWorkingDirectoryForNewTab`。本机读实时 `workingDirectory`，空白则返回 nil（`LocalPTYSession+Host.swift:7`） |
| `viewportChanged`、`semanticCommandStateChangedHandler` | 共有 | 刷新粘滞命令条 |
| `windowKeyFocusChanged` | 共有 | 写入 `host.inputFocused` |
| `toggleCopyOnSelectRequested`、`toggleOptionAsMetaRequested`、`toggleAllowMouseReportingRequested`、`toggleRightClickMouseReportingRequested` | 共有 | 改宿主标志、壳层标志，并在值变化且 `persistsPreferences` 时写入偏好、同步 `peerHosts` |
| `resetTerminalStateRequested`、`fontAdjustment`、`resetFontRequested` | 共有 | 重置模式、临时字号 |
| `clearRequested`、`appearanceChanged`、连字 / 可视响铃 / OSC 52 策略 | 共有入口 | 宿主保存闭包，会话在 `installHostBindings` 填入自己的实现 |
| `osc52ConfirmRequested` | 共有 | 同一 `MacTerminalOSC52PromptSlot` |
| `newTabRequested`、`switchTabByDeltaRequested`、`selectTabIndexRequested`、`newTabInCurrentDirectoryRequested`、`openCommandPaletteRequested`、`requestControlRequested` | 共有入口 | 宿主闭包在调用时读取会话上的动作。本机在 `bindLocalPane` 填入之后即可用 |
| `openSFTPRequested` | 仅 SSH 显示 | `offersSFTP == false` 时保持 nil。本机不显示 SFTP |
| `toggleBroadcastInputRequested`、`isBroadcastInputActiveProvider`、`broadcastTargetsProvider` | 共有，分屏容器所有 | `TerminalSplitContainer.swift:93-100`。广播关闭时目标列表为空 |
| `injectShellIntegrationRequested` | 仅 SSH | `SSHTerminalSession+Host.swift:76`。本机目录来自 Core 的 `workingDirectory`，不注入 SSH hook；回调为 nil，注入菜单不出现 |
| `openRemoteFileInQuickLookRequested` | 仅 SSH | `:77`。本机右键：路径在本机存在时显示「打开文件」，否则不显示打开项，仍保留「复制路径」（`SSHShellView+ContextMenu.swift:75-87`） |
| `openLocalhostDirectRequested` | 仅 SSH | `:80`，打开前先做端口转发。本机不显示「一键端口转发…」；「直接在本机打开链接」仍走 `browserOpener` |
| `linkStatusSummaryProvider`、`connectionMenuAction` | 仅 SSH，且非 Demo | `:88-100`。本机没有 SSH 链路，两项保持 nil |
| `broadcastShellCommand` | 仅 SSH | `TerminalSplitContainer+SSH.swift:61`。本机分屏广播的是按键与粘贴，不提供远程命令广播 |

`windowAttachmentChanged` 由壳层在附着变化时调用，两类会话都没有赋值。它不对应菜单项。这次没有给它补一个空动作。

## 行为对照

| 用户可见行为 | 新位置 | 覆盖 |
| --- | --- | --- |
| 多行粘贴先出现确认，确认后按暂存目标写入 | `MacTerminalHostBinding+Chrome.swift:40`、`:45`；`TerminalMultilinePasteSlot.swift:12` | `testLocalMultilinePasteConfirmsIntoCurrentPaneOnlyAndCancelWritesNothing`；SSH `testMultilineConfirmationBindsWriteTargetRejectsAfterShellReplacedAndReportsFailure` |
| 取消后不写入 | `MacTerminalHostBinding+Chrome.swift:58` | 同上本机用例的后半段 |
| 无法投递时把原因放进状态条 | `MacTerminalHostBinding.swift:142`、`+Chrome.swift:8`；本机条 `MacTerminalHostChrome.swift:102` | `testLocalPasteRefusalReachesVisibleStatus`；SSH `testPasteFailsClosedWithoutConfirmationCallbackAndDelegateAndDragUseUnifiedPipeline` |
| 复制后出现「已复制」 | `+Chrome.swift:25`；本机条 `:111` | `testLocalCopyFeedbackAndCopyOnSelectToggleTakeEffect` |
| 复制即选中开关立刻生效并写入偏好 | `+Chrome.swift:146` | 同上；SSH 偏好同步仍由 `TerminalSplitPolishTests` 覆盖 |
| 本机当前目录提供给壳层 | `LocalPTYSession+Host.swift:7` | 本机复制用例断言 `"/tmp/airtty-cwd"` |
| 焦点变化进入宿主 | `MacTerminalHostBinding.swift:115` | 同上用例调用 `windowKeyFocusChanged` |
| SSH 链接、远程文件、localhost 转发、链路菜单保持原语义 | `configureSSHOnlyCallbacks`；localhost 条仍读 `overlayState.pendingLocalhostForward`（`TerminalStickyAndActionBars.swift:145`） | `MacTerminalSelectionScrollLinksTests`、`MacTerminalParityCoverageTests` |
| 分屏广播不回发当前叶 | `TerminalSplitContainer.swift:95` | `MacTerminalPasteAndBroadcastTests`；本机用例断言广播关闭时 `broadcastTargets` 为空且兄弟传输无写入 |
| 粘滞命令、OSC 52 确认 | `MacTerminalHostBinding.swift:196`、`MacTerminalOSC52PromptSlot` | `testMouseForwardingLinkContextMenusStickyBannerAndOSC52ConfirmToast` |

本机标签页现在能看到与 SSH 相同的多行粘贴确认。确认条没有新增动画：终端内容、选区和粘贴仍是即时落位，确认使用系统按钮。

## 删除的符号

从会话上删除、不再存在的实现：

- `SSHTerminalSession.configureTerminalCallbacks`
- `TerminalSplitContainer.bindBroadcast`
- `broadcastSiblingShells`
- SSH 容器上的 `setBroadcastInputEnabled` / `toggleBroadcastInput` 副本（通用容器保留同名方法）
- 会话与本机上存储的 `overlayState`、`inputFocused`、`temporaryFontSizeDelta`、五项偏好标志
- 会话上的 `copiedBannerTask`、`copiedBannerToken`、`statusToastTask`、`statusToastToken`
- `LocalPTYSession.configureTerminalView` 里的整表回调赋值，以及本机存储的 `temporaryFontSizeDelta` 和未再使用的 `defaults`
- 伴随会话上逐项重写的开关回调，以及会话开关方法里遍历伴随会话的循环
- `makeCompanionSplitSession` 里对伴随壳层五项标志的直接赋值

同名 API 仍留在会话上，方法体只转发到 `host`。`overlayState`、`inputFocused`、`temporaryFontSizeDelta` 和五项偏好是计算属性。这是调用点迁移，不是第二份实现。

下面两条检索没有匹配，退出码 1。

```sh
rg -n 'configureTerminalCallbacks|bindBroadcast|broadcastSiblingShells' App docs
rg -n 'copiedBannerTask|statusToastTask|configureTerminalCallbacks|bindBroadcast|broadcastSiblingShells' App/macOS/Terminal/Session App/macOS/Workbench
```

`copiedBannerTask` 与 `statusToastTask` 只出现在 `App/macOS/Terminal/Host/MacTerminalHostBinding.swift` 和 `MacTerminalHostBinding+Chrome.swift`。

## 测试

定向命令通过 `/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh`，工作目录是本工作区，轨道 `direct`。测试等待 `pasteDelivery` 与 overlay 状态，没有 `sleep`。

RED。先写 `MacLocalHostBindingTests`，当时 `LocalPTYSession` 还没有 `host` 和确认方法。

```sh
.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacLocalHostBindingTests/testLocalMultilinePasteConfirmsIntoCurrentPaneOnlyAndCancelWritesNothing
```

退出码 65。日志 `/tmp/airtty-app.4ksBSo/xcodebuild.log`。编译错误包括 `MacLocalHostBindingTests.swift:59` 起 `LocalPTYSession` 没有 `host`，`:66` 没有 `confirmPendingMultilinePaste`，`:85` 没有 `cancelPendingMultilinePaste`。结果 `Testing cancelled because the build failed` / `TEST FAILED`。

GREEN，本机三类行为：

```sh
.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacLocalHostBindingTests
```

日志 `/tmp/airtty-app.iXZEeq/xcodebuild.log`（2026-12-24 16:47:26）。`Executed 3 tests, with 0 failures`，`TEST SUCCEEDED`。三则用例是确认只写入当前分屏且取消不写、拒绝进入 `statusToastMessage`、复制条与 copy-on-select 持久化以及目录和焦点。

SSH 粘贴、链接与相关回归，一条命令：

```sh
.build/grok-tools/xctest.sh direct \
  -only-testing:SSHMonAppTests/MacTerminalParityCoverageTests \
  -only-testing:SSHMonAppTests/MacTerminalPasteAndBroadcastTests \
  -only-testing:SSHMonAppTests/MacTerminalSelectionScrollLinksTests \
  -only-testing:SSHMonAppTests/SFTPWorkspaceAppTests \
  -only-testing:SSHMonAppTests/TerminalAppearanceStoreMigrationTests \
  -only-testing:SSHMonAppTests/TerminalArchitectureUpgradeTests \
  -only-testing:SSHMonAppTests/TerminalSplitPolishTests
```

日志 `/tmp/airtty-app.nCIdth/xcodebuild.log`。合计 `Executed 36 tests, with 0 failures`，`TEST SUCCEEDED`。各类：Parity 3、PasteAndBroadcast 3、SelectionScrollLinks 5、SFTP 5、AppearanceStoreMigration 10、ArchitectureUpgrade 5、SplitPolish 5。

收尾：

| 命令 | 结论 | summary |
| --- | --- | --- |
| `./scripts/test-all.sh --only standards`（第一次） | 退出码 1。`data-isolation` 命中 `MacTerminalHostBinding.swift` 的 `defaults: AirTTYPreferences? =` | `.build/test-all/20261224-164801-20071/summary.txt` |
| 同上（把该局部量改名为推断类型的 `saved` 之后） | 退出码 0。脚本总结论 **PARTIAL**（因为 `--only`）。apple-standards、data-isolation、unwired-hooks、go-file-size 四步都是 PASS | `.build/test-all/20261224-164830-25000/summary.txt` |
| `./scripts/test-all.sh --only app` | 退出码 0。脚本总结论 **PARTIAL**。netd-fixture PASS，macos-app PASS（604 通过，0 失败，0 跳过，3m46s），required-tests 中本轨道已跑用例 PASS | `.build/test-all/20261224-164847-29873/summary.txt` |

没有跑不带 `--only` 的 `./scripts/test-all.sh`。按仓库规则，只有整次结论为 PASS 才算验收；这两次分步结论是 PARTIAL。direct 轨道必跑项里，go-test 与 swift-sshmonkit 因步骤未选而标 NOT-EVALUATED；两条 `MacAppStoreSandboxComplianceTests` 在 direct 轨道编译排除，不计为通过。未设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR`。

隔离检查失败的那次没有留下生产行为差异：随后的 app 套件编译的是改名之后的源码。

## 自查（AGY 第 2 节）

1. 绕过所有权。没有 `objc_setAssociatedObject`、`static let shared`、进程级注册表、反射或 swizzle。`peerHosts` 由当前标签在 `bind` 里设置，只包含该标签的叶子。
2. 豁免与特例。没有按测试、预览或进程类型分支。`offersSFTP` 表示这个会话有没有 SFTP：SSH 传 `true`，本机传 `false`，从而不给本机挂上一个空的 SFTP 动作。`persistsPreferences` 沿用原 Demo 语义：Demo 不写 UserDefaults，只通过 `peerHosts` 同步同一标签。
3. 事后对账。粘贴、复制、选区、焦点和偏好只有宿主这一份。`onNewTabInDirectory`、`onOpenCommandPalette`、`onOpenSFTP` 的 `didSet` 把宿主已持有的闭包写到壳层槽位，便于附着之后会话继续更换动作。没有「正在修改」标志，也没有 `reconcile`。
4. 可选依赖与双轨。旧的 `configureTerminalCallbacks` 与本机手写回调表已删除。会话上的同名方法只转发。
5. 吞错。新增路径没有 `try?` 或空 `catch`。提示条的 `Task.sleep` 在取消时返回，避免过期提示清掉新提示。
6. 暂态。确认状态就是已有的 `PendingTerminalPaste`。确认先清空 overlay，再按暂存目标投递。
7. 测试。没有 `Task.yield` 或 `sleep` 排序。断言写到传输层的字节、兄弟分屏为空、取消不写、提示非空、剪贴板与 copy-on-select 偏好。
8. 锁。新增或修改的锁体为零。

新文件行数：`MacTerminalHostBinding.swift` 235，`MacTerminalHostBinding+Chrome.swift` 201，`SSHTerminalSession+Host.swift` 103，`LocalPTYSession+Host.swift` 45，`MacTerminalHostChrome.swift` 124，`MacLocalHostBindingTests.swift` 161。改过的会话与容器文件都在 500 行以内。

## 质询与未完成项

没有需要改白名单外文件的项。`Packages/` 与 iOS 未改。

未做整仓 `./scripts/test-all.sh`，因此本次不能记为验收 PASS。没有在真实「This Mac」窗口里手工粘贴；本机行为由 `SSHShellView.submitPaste` 与 overlay 状态测试覆盖，确认条的视图接线在 `WorkbenchLocalTerminalStage.swift:13`。

`wireCompanionSplitSession` 先把主会话的调色板 / SFTP 闭包快照赋给伴随会话属性，随后再把宿主闭包改成调用时读取主会话的转发。伴随会话的 `_splitContainer` 会先清空，所以这次赋值不会再向外扇出。之后主会话属性变化仍会更新伴随会话。SSH 调色板、分屏与 SFTP 用例保持通过。

「新建同主机标签页」的菜单标题未改。本机动作在 `onNewTabRequested` 被填入后可用，回调为 nil 时菜单不出现。

## 改动文件

- 新增 `App/macOS/Terminal/Host/MacTerminalHostBinding.swift`
- 新增 `App/macOS/Terminal/Host/MacTerminalHostBinding+Chrome.swift`
- 新增 `App/macOS/Terminal/Session/SSHTerminalSession+Host.swift`
- 新增 `App/macOS/Terminal/Views/MacTerminalHostChrome.swift`
- 新增 `App/macOS/Workbench/LocalPTYSession+Host.swift`
- 新增 `App/Tests/SSHMonAppTests/MacLocalHostBindingTests.swift`
- `App/macOS/Terminal/Session/SSHTerminalSession.swift`
- `App/macOS/Terminal/Session/SSHTerminalSession+SplitPanes.swift`
- `App/macOS/Terminal/Session/SSHTerminalSession+InputAndPaste.swift`
- `App/macOS/Terminal/Session/SSHTerminalSession+Appearance.swift`
- `App/macOS/Terminal/Session/SSHTerminalSession+SemanticLinksAndHooks.swift`
- `App/macOS/Terminal/Session/SSHTerminalSession+Lifecycle.swift`
- `App/macOS/Terminal/Session/TerminalSplitContainer.swift`
- `App/macOS/Terminal/Session/TerminalSplitContainer+SSH.swift`
- `App/macOS/Terminal/TerminalView/SSHShellView+ContextMenu.swift`
- `App/macOS/Terminal/Views/TerminalMultilinePasteSlot.swift`
- `App/macOS/Terminal/Views/TerminalStickyAndActionBars.swift`
- `App/macOS/Terminal/Views/TerminalStageView.swift`
- `App/macOS/Terminal/Views/TerminalSplitTreeView.swift`
- `App/macOS/Workbench/LocalPTYSession.swift`
- `App/macOS/Workbench/LocalPTYSession+Appearance.swift`
- `App/macOS/Workbench/WorkbenchLocalTerminalStage.swift`
- `docs/refactor/cards/MAC-host-binding.result.md`

## 返工 1

关掉多行确认和清掉已经弹出的确认是两件事，所以 `applyConfirmMultilinePaste` 只改偏好和 shell 标志。宿主和 shell、core 的关系收成 `bind` / `detach`，两者都经过 `releaseBoundDriver`，在那里丢掉粘贴和 OSC 52。公共 chrome 放进 `MacTerminalOverlayState`，SSH 重连和端口转发留在 `SSHTerminalSession.LinkChrome`。会话上的转发属性删掉，调用点直接用 `host`。`isAutoReconnecting` 与 `reconnectStartedAt` 仍是会话读接口，数据在 `linkChrome`。

### 1. 关闭多行确认，保留已经弹出的确认

`applyConfirmMultilinePaste`（`MacTerminalHostBinding.swift:292-301`）只更新 `confirmMultilinePaste` 和 `shell.confirmMultilinePasteEnabled`。已经写在 `overlay.pendingMultilinePaste` 里的确认留到这个分屏自己确认或取消。同标签的同伴在 `propagateAndSave`（`:342-357`）里同步改偏好；其他标签通过 `SSHTerminalSession.preferencesDidChangeNotification` 再读自己的偏好。`testTurningOffMultilineConfirmationLeavesPastesAlreadyWaiting` 在分屏和另一个标签都已经弹出确认之后关掉偏好，两份确认都还在，随后仍能取消或确认。

### 2. 解除宿主关系时清理临时状态

`releaseBoundDriver`（`MacTerminalHostBinding.swift:181-184`）是唯一因换 core 或解绑而调用 `cancelTransientChrome` 的地方。`bind`（`:157-163`）在 core 对象不同时先走它，`detach`（`:166-169`）先走它再 `shell?.unbind()`。本机 `revokeRenderAccessAndUnbind` 调用 `host.detach()`（`LocalPTYSession.swift:353`），`syncTerminalDriverBinding` 在 `host.boundCore` 与当前 core 不同时调用 `host.bind`（`:412-416`）。SSH `installAndStartCore` 调用 `host.bind`（`SSHTerminalSession+Connection.swift:261`），`revokeRenderAccessAndUnbind` 调用 `host.detach()`（`SSHTerminalSession+Lifecycle.swift:131`）。

停止和忘记会话时 shell 仍然绑着，最后一帧要留着，所以 `resetTransientUIAfterTeardown`（`:169-185`）自己再清一次 chrome，并清掉 `linkChrome` 上的转发和重连。注释写明这条路径和 `bind` / `detach` 的分工（`MacTerminalHostBinding.swift:252-258`）。

### 3. 测试走真实路由

`MacLocalHostBindingTests` 与 `MacLocalHostBindingTests+Routing`：

- 分屏后焦点在新分屏。`testLocalMultilinePasteConfirmsIntoCurrentPaneOnlyAndCancelWritesNothing` 和 `testConfirmBarWritesOnlyTheFocusedPaneThatPresentedIt` 都从 `tab.sibling`（获得焦点的那一格）提交粘贴，并断言只有这一格的 transport 收到字节。
- `testBroadcastConfirmWritesCapturedTargetsThatRemainInTheGroup`：确认前把其中一个已捕获的分屏移出组，确认后只写入仍在组内的目标。
- `testFocusSwitchDuringConfirmationKeepsTheOriginalTarget`：确认期间把焦点切回另一格，写入的仍是弹出确认时的目标。
- `testNewSplitDoesNotReceiveAPasteThatWasAlreadyWaiting`：确认前再分出一个分屏，新分屏的 transport 为空。
- `testConfirmBarWritesOnlyTheFocusedPaneThatPresentedIt` 把 `TerminalMultilinePasteSlot` 放进 `NSHostingController`。这条视图读取 `host.overlay.pendingMultilinePaste`（`TerminalMultilinePasteSlot.swift:12`）。本机 SwiftUI 的 `Button` 装出来的是 key-view proxy，按确认条从左到右的「粘贴 / 粘贴且不再提示 / 取消」点击「粘贴」。若系统桥接出 `NSButton`，则走 `performClick`。断言写入的是弹出时那一格，并且 `confirmMultilinePaste` 仍为真。

### 4. 删除转发

删掉 `SSHTerminalSession+Host.swift` 上的 8 个转发属性：`overlayState`、`inputFocused`、`temporaryFontSizeDelta`、`optionAsMeta`、`confirmMultilinePaste`、`copyOnSelect`、`allowMouseReporting`、`allowRightClickMouseReporting`。

删掉 `SSHTerminalSession+InputAndPaste.swift` 上的转发：`toggleOptionAsMeta`、`toggleConfirmMultilinePaste`、`toggleCopyOnSelect`、`toggleAllowMouseReporting`、`toggleAllowRightClickMouseReporting`、`resetTerminalState`、`flashCopiedBanner`、`stageMultilinePaste`、`confirmPendingMultilinePaste`、`cancelPendingMultilinePaste`。`toggleAllowOSC52Clipboard` 仍是会话自己的策略切换。

删掉 `LocalPTYSession+Host.swift` 的 `confirmPendingMultilinePaste` / `cancelPendingMultilinePaste`。删掉 `SSHTerminalSession+StateForwarding.swift` 的 `canCopy`、`copiedBannerVisible`、`pendingMultilinePaste`。

留下的会话转发是语义链接上的 toast / OSC 52 / 粘滞命令，以及 `changeFont` / `resetFont`。它们不在这张返工的删除名单里。

分屏复制偏好改为 `host.adoptPreferences(from:)`（`MacTerminalHostBinding.swift:172-178`），内部走五个 `apply*`，同时写入 shell 标志。调用点是 `SSHTerminalSession+SplitPanes.swift:63`。五个偏好和 `temporaryFontSizeDelta` 都是 `private(set)`，外部不能直接赋值。

生产代码里改为 `host` 或 `linkChrome` 的语句共 67 处：`inputFocused` 14，外观菜单 10，`adoptPreferences` 1，`bind` 2，`detach` 2，`temporaryFontSizeDelta` 4，`overlay` 11，`linkChrome` 23。既有测试 12 个文件改为同一条路径：`MacLocalHostBindingTests`、`TerminalSplitPolishTests`、`TerminalSplitTreeMigrationTests+Lifecycle`、`TerminalAppearanceStoreMigrationTests`、`SFTPWorkspaceAppTests`、`TerminalCoreEmulationTests`、`ObservationAndActivitySnapshotTests`、`TerminalCursorAndRenderLifecycleTests`、`AirTTYWorkbenchPromptScreenshotTests`、`AirTTYTerminalConnectionTests`、`MacColdRestoreAndLifecycleTests`、`TerminalArchitectureUpgradeTests`。

### 5. 状态归属

`PendingOSC52ClipboardRequest` 与 `MacTerminalOverlayState` 在 `MacTerminalHostBinding` 自己的文件 `App/macOS/Terminal/Host/MacTerminalOverlayState.swift:5-22`。名字里没有 SSH。粘贴、复制、toast、OSC 52、粘滞命令都在 `host.overlay`。

`SSHTerminalSession.LinkChrome`（`SSHTerminalSessionTypes.swift:135-140`）持有 `reconnectStartedAt`、`isAutoReconnecting`、`pendingLocalhostForward`、`activeEphemeralForwards`。会话在 `SSHTerminalSession.swift:32` 持有 `linkChrome`。`cancelTransientChrome` 的注释（`MacTerminalHostBinding.swift:252-258`）写明：它清的是当前 shell / core 的 chrome；`bind` / `detach` 经 `releaseBoundDriver` 到达；停止时 shell 仍绑着，由会话 teardown 再调一次；SSH 重连和端口转发在 `linkChrome`。

### 6. 本机文件链接不显示行号

本机菜单项标题固定为 `tr("打开文件")`（`SSHShellView+ContextMenu.swift:81-85`）。`openSemanticLink` 的文件分支用路径打开（`MacTerminalHostBinding.swift:192-195`）。远程「在本地编辑器打开」仍带行号（`SSHShellView+ContextMenu.swift:76-78`），因为编辑器跳转会用到行号。

### `owningSplitContainer == nil`

`installHostBindings`（`SSHTerminalSession+Host.swift:26-32`）只在 `owningSplitContainer == nil` 时写入「在当前目录开标签 / 命令面板 / SFTP」。伴随分屏的路由在 `wireCompanionSplitSession`（`SSHTerminalSession+SplitPanes.swift:106-114`）：`onNewTabInDirectory` 先把焦点给这个伴随分屏，再打开标签。`hostTab` 和会话初始安装会先把 `owningSplitContainer` 清掉。这个判断让后来的 `installHostBindings` 不会用主会话的闭包盖掉伴随分屏那组「先聚焦再打开」的闭包。`onOpenTabInCurrentDirectory` 的 `didSet`（`SSHTerminalSession.swift:114-120`）用的是同一个判断。

### 不在本轮

右键「跳转到上一条命令提示符」「跳转到下一条命令提示符」在没有目标时仍可点。记在 `docs/refactor/BACKLOG.md` 末尾（2026-12-24）。菜单代码未改。

### 删除符号与 rg

会话上已不存在：`overlayState`、`ViewportOverlayState`、嵌套的 `PendingOSC52ClipboardRequest`、上一节列出的 8 个转发属性、`InputAndPaste` 的 10 个转发、本机 confirm/cancel 包装、`canCopy` / `copiedBannerVisible` / `pendingMultilinePaste` 的会话转发。

`rg` 在 `App` 与 `Packages` 的 Swift 里，`struct ViewportOverlayState`、`class ViewportOverlayState`、`var overlayState` 无命中。`ViewportOverlayState` 这个字符串只剩测试名 `testViewportOverlayStateIsolatesScrollPillsFromPerLineScrollOffsetUpdates`（`TerminalCursorAndRenderLifecycleTests.swift:288-290`）。`func toggleOptionAsMeta`、`func toggleConfirmMultilinePaste`、`func stageMultilinePaste`、`func flashCopiedBanner`、`func cancelPendingMultilinePaste` 的定义只在 `MacTerminalHostBinding.swift` 与 `MacTerminalHostBinding+Chrome.swift`。

### 行为对照

| 用户可见行为 | 位置 | 测试 |
| --- | --- | --- |
| 关掉多行确认后，已经弹出的确认还在，仍能确认或取消 | `MacTerminalHostBinding.swift:292-301` | `testTurningOffMultilineConfirmationLeavesPastesAlreadyWaiting` |
| 确认写入弹出时的那一格，焦点后来换了也一样 | 暂存的 `PendingTerminalPaste.target` | `testConfirmBarWritesOnlyTheFocusedPaneThatPresentedIt`、`testFocusSwitchDuringConfirmationKeepsTheOriginalTarget` |
| 广播只写入当时捕获且确认时仍在组内的目标 | 确认时按 `broadcastTargets` 再过滤 | `testBroadcastConfirmWritesCapturedTargetsThatRemainInTheGroup` |
| 新分屏不收到之前待确认的粘贴 | 同上，目标在弹出时捕获 | `testNewSplitDoesNotReceiveAPasteThatWasAlreadyWaiting` |
| 解绑或换 core 后，旧的粘贴和 OSC 52 不能再写 | `releaseBoundDriver` `:181-184` | `testUnbindAndCoreReplacementDropPendingPasteAndOSC52`、`testSSHCoreReplacementAndRevokeDropPendingPasteAndOSC52` |
| 本机「打开文件」不带行号 | `SSHShellView+ContextMenu.swift:84` | 本轮没有单独的菜单测试 |

### 测试

RED（改生产代码之前）：`/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct` 只跑 `testTurningOffMultilineConfirmationLeavesPastesAlreadyWaiting` 与 `testUnbindAndCoreReplacementDropPendingPasteAndOSC52`。退出码 65。日志 `/tmp/airtty-app.r4Oqgp/xcodebuild.log`。关掉偏好会清掉待确认粘贴；换 core 和解绑之后，旧的 OSC 52 仍能写入剪贴板。

GREEN：同一脚本加 `-test-iterations 10`，跑这 8 个用例：`testLocalMultilinePasteConfirmsIntoCurrentPaneOnlyAndCancelWritesNothing`、`testTurningOffMultilineConfirmationLeavesPastesAlreadyWaiting`、`testUnbindAndCoreReplacementDropPendingPasteAndOSC52`、`testConfirmBarWritesOnlyTheFocusedPaneThatPresentedIt`、`testBroadcastConfirmWritesCapturedTargetsThatRemainInTheGroup`、`testFocusSwitchDuringConfirmationKeepsTheOriginalTarget`、`testNewSplitDoesNotReceiveAPasteThatWasAlreadyWaiting`、`testSSHCoreReplacementAndRevokeDropPendingPasteAndOSC52`。日志 `/tmp/airtty-app.AIUWko/xcodebuild.log`。80 次执行，0 失败，每个用例 10 次。拆文件之后再跑整类一次，日志 `/tmp/airtty-app.EDta6D/xcodebuild.log`，10 个用例通过。

`./scripts/test-all.sh --only standards`：结论 PARTIAL，退出码 0。摘要 `.build/test-all/20261224-173500-54626/summary.txt`。apple-standards、data-isolation、unwired-hooks、go-file-size 均为 PASS。`--only` 不是验收 PASS。

`./scripts/test-all.sh --only app`：结论 FAIL，退出码 2。摘要 `.build/test-all/20261224-173500-54638/summary.txt`。脚本在 macos-app 之前退出：`ioreg` 读到 `CGSSessionScreenIsLocked` 为 true，窗口测试无法渲染。macos-app 没有执行。定向 `xctest.sh` 在同一台机器上已经跑完上面的用例。

### 自查（AGY 第 2 节）

- 绕过所有权：没有关联对象、进程级注册表、反射或 swizzle。偏好是 `private(set)`，只有 `apply*` 和 `adoptPreferences` 能改，并且同时写 shell。
- 豁免与特例：没有为单个场景加布尔参数，没有 `isTesting` 分支。
- 事后对账：没有 `didSet` 再修补另一份状态。
- 可选依赖与回退：会话转发已删除，调用点只走 `host` 或 `linkChrome`。
- 吞错：这次没有新增 `try?` 或空 `catch`。
- 暂态拼凑：待确认粘贴仍是 overlay 上的一份值。清理发生在 `releaseBoundDriver`。
- 测试补丁：没有用 `sleep` 或 `Task.yield` 排列粘贴和焦点。确认条测试在点击后等一个主队列回合，让按钮动作跑完，再看写入的字节。

没有新增锁。`Packages/` 与 iOS 未改。

### 未完成

整份 `./scripts/test-all.sh --only app` 因屏幕锁定没有跑到 macos-app。解锁后需要重跑。没有在真实「This Mac」窗口里手工点确认条；进程内测试把 `TerminalMultilinePasteSlot` 放进窗口并点击它装上的控件。
