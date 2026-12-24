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
