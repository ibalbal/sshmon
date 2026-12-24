# MAC-parity · 本机分屏与终端搜索

**分屏树由每个标签唯一的 `TerminalSplitContainer<Pane>` 独占。** 窗口选择标签，叶子管理各自的 PTY。  
采用卡片的共享所有者方案。容器私有保存树，统一处理创建、焦点、比例、关闭、恢复与快捷键，两个入口使用同一个递归视图。  
本机工作台按标签持有容器，原有的 SSH 标签由首会话持有容器，容器弱引用该锚点。SSH 跨主机、广播和连接策略留在受约束的扩展中。  
代价是两类标签的持有关系仍有差别，按会话 ID 枚举本机 PTY 时从标签即时生成索引。关闭首叶不改变运行时标签 ID，保存时用存活叶子的 ID 同步写入标签与窗口。

## 实现与现场诊断

- `AppModel+WorkbenchSessions.swift:37` 用来源叶子的实时目录创建登录 Shell，不重放原来的 Agent 或自定义命令。工作台按标签展示、按叶子投递。新建与恢复都复用本机工厂，未改 Store 的创建或注入。
- `TerminalSplitContainer.swift:223` 弹窗前捕获 pane ID 和 Core 的 `currentAttachmentIdentity`，确认令牌一路传给 `terminateAndForget(confirmed:)`。只有 `.forgotten` 才移除叶子。测试在确认期间切焦点、替换 PTY，验证新进程未关闭、两叶保留并显示「会话已变化，未执行」。原有多行粘贴和 Review 确认逻辑未改。
- 计数到帧的匹配数据已经存在。问题包括高亮底色与原字色的对比度仅 1.08–1.73、栏位没有预留高度、平滑滚动额外绘制的上一行进入栏位。共享材质化路径按实际合成背景选择可读字色，保留隐藏字符和底层 ANSI。Mac 加强普通和当前色差，沿用当前项描边。没有新增覆盖绘制层。
- 搜索栏依据真实高度调整网格并裁剪绘制区域，兼顾原边距、实时缩放和滚动余量。文本变化只产生搜索请求，回车导航。Esc 清空 Core 搜索并还原布局和焦点。
- 按 Claude 最新裁定仅改动三个开放的 AppModel 扩展。未改 `AppModel.swift`、`AppModel+WorkbenchBots.swift`、任何 `*Store.swift` 或 `SSHSFTPSession.swift`。

## 行为迁移对照

依据修改前工作区源码及原有测试核对。遵守禁用版本库操作的约束，未读取 HEAD。表中 A1–A16 对应 `TerminalSplitTreeMigrationTests.testA…`，P 表示 `MacP205CDFix1RegressionTests`，测试全名见 [green.txt](../phase-2-evidence/mac-parity/green.txt)。其余列出测试名的唯一前缀。未裁撤用户功能。

|原行为或本卡补齐的行为|新位置（文件与行）|覆盖测试|
|---|---|---|
|单叶起步，左右、上下切分，保留阅读次序与新叶焦点|TerminalSplitContainer.swift:66、143|A1、A2、testLocalCommandsLimitAndClose|
|本机 ⌘D、⇧⌘D、菜单校验、工具栏沿用当前目录开登录 Shell|AppModel+WorkbenchSessions.swift:37、ApplicationDelegate+MainMenu.swift:104、275、WorkbenchTopBar+Menus.swift:94|testLocalCommandsLimitAndClose、testLocalMenuAndSearchLayout，工具栏共用命令，未自动点按|
|达到 maxLeaves 后禁用两个新增动作，重复 ID、无效目标不产生孤叶|TerminalSplitContainer.swift:103、143、WorkbenchTopBar+Menus.swift:100|A4、testLocalCommandsLimitAndClose|
|同主机继承焦点目录、服务与登录上下文，跨主机独立目录和跳板，保留通知及快捷键转发|TerminalSplitContainer+SSH.swift:25、170、SSHTerminalSession+SplitPanes.swift:93、142|A6、A7、A16、testSingleAuthMultiplexingOverSSHCoreEngine、testSingleAuthMultiplexingOverOpenSSHFallbackEngine|
|分屏预览、按需连接与聚焦，远端主机条、连接按钮和状态提示|TerminalSplitContainer+SSH.swift:179、TerminalSplitTreeView.swift:22、SSHTerminalSession+Connection.swift:31|A8、A15、testVisualBellDurationFormattingAppearancePreferencesAndContainerReclaim|
|点击、响应者、菜单切焦，前后循环与方向邻居|TerminalSplitContainer.swift:169、187、201、WorkbenchCommandRouter.swift:403、WorkbenchLocalTerminalStage.swift:8|A3、A8、testLocalCommandsLimitAndClose|
|嵌套布局、分隔条拖动、比例边界、双击复位、小窗口与光标清理|TerminalSplitTreeView.swift:145、175、202、229、TerminalSplitContainer.swift:209、WorkbenchRootView+Resizers.swift:74|A5、A15、testSplitDividerGrabNSViewCleansUpDragAndCursorWithoutLeakingCursorStack|
|关闭当前或原始叶，最后一叶才走关标签，空窗口再关窗|TerminalSplitContainer.swift:223、263、WorkbenchCommandRouter.swift:357、AppModel+WorkbenchSessions.swift:143、193|A9、A10、testLocalCommandsLimitAndClose、testInstantShellCloseTabFirstAndSingleWindowRouting|
|⌘W 绑定确认对象、替换保护、未确认不杀、删除失败重试保留兄弟历史|TerminalSplitContainer.swift:223、255、LocalPTYSession.swift:324、WorkbenchLocalTerminalPane.swift:220|testLocalNestedLayoutColdRestore、testCloseDetachForgetStateMachineAndConfirmTargetBinding、P.testA、P.testC|
|本机重启、尺寸、退出提示与检查点状态条|WorkbenchLocalTerminalStage.swift:10、WorkbenchLocalTerminalPane.swift:125、AppModel+WorkbenchSessions.swift:116|testLocalPTYSessionStartAndRestart、testLocalPTYSessionRestartUsesCurrentSurfaceLayoutDimensions、testWorkbenchLocalTerminalPaneSurfacesReconciledExit|
|标签选择、当前叶命令、按发起窗口绑定投递目标|AppModel+WorkbenchActions.swift:213、MacSessionCommands.swift:80、WorkbenchM3Wiring.swift:306、343、368|P.testB、testSendShellCommandRoutesToActiveCompanionDisplaySessionAfterSplitSwitchOrPrimaryClose、testLocalCommandsLimitAndClose|
|广播输入不回发源、命令逐叶一次、退回单叶关闭广播|TerminalSplitContainer+SSH.swift:33、66、89、TerminalSplitContainer.swift:263|A11、A12、testCommandPaletteSnippetsCrossServerSplitsBroadcastInputAndPersistentSessionModes|
|未读、响铃、审批、连接与输入焦点聚合，外观偏好同步|TerminalSplitContainer+SSH.swift:40、97、102、121、SSHTerminalSession+SplitPanes.swift:142|TerminalSplitPolishTests、testMouseForwardingLinkContextMenusStickyBannerAndOSC52ConfirmToast|
|停止、释放伴随会话与避免重复停止|TerminalSplitContainer+SSH.swift:131、TerminalSplitContainer.swift:80、263|A13、testClosePrimaryPanePreservesSurvivingCompanionOnSinglePaneStopAndDirectorySync|
|保存与冷启恢复完整树、叶目录、焦点、窗口选中项、只读或延迟附着，单独打开历史仍保留|WorkbenchLocalTab.swift:39、AppModel+TerminalColdRestore.swift:147、159、252、303、TerminalSplitContainer.swift:86|A14、testLocalNestedLayoutColdRestore、P.testD2、P.testD3、testColdRestoreFiveTenThousandLineSessions|
|查找输入、计数、前后导航、过期结果抑制、Esc 清空并恢复终端输入|MacFindBarView.swift:301、325、330、SSHShellView+Viewport.swift:142、178、194、204、MacTerminalSurfaceView+Search.swift:72|testSearchNavigationRoutesThroughDriverAndIgnoresSupersededSummary、testFindFieldCountsAsTerminalInputFocus、testLocalMenuAndSearchLayout、testRemoteSearchAcrossScreens|
|所有可见匹配、当前项更强、字色可读、远距离跳转无遮挡，历史仍只读|TerminalRowMaterializer.swift:86、251、TerminalColorResolver.swift:237、MacTerminalAppearanceProvider.swift:178、MacTerminalSurfaceView+Layout.swift:109、MacTerminalSurfaceView.swift:397|MacParityTests.checkSearch 由 testLocalMenuAndSearchLayout、testRemoteSearchAcrossScreens、testColdRestoreFiveTenThousandLineSessions 调用|

## 删除与检索

删除 SSH 专属的 `requestCloseSplitPane`、`closeSplitOrTab`、`closePaneConfirmed`、`removeUnstartedOrDemoPane`、`ownedCompanions`、`splitActiveRemotePane`，以及 `activeSession(fallback:)`。删除本机 `onCloseRequested`、`WorkbenchAppState.register(_ session: LocalPTYSession)` 和包装层 `LocalPTYSession.closeUnattachedTab()`。原 Core 控制器接口保留。原 SSH 专用容器与递归视图的类型名由泛型共享实现接管。单叶历史请求仍使用 `restoreLocalLeaf`，与冷恢复共用 `restoredLocalPane`。

以下检索无输出，退出码 1。

```sh
rg -n 'requestCloseSplitPane|closeSplitOrTab|closePaneConfirmed|removeUnstartedOrDemoPane|ownedCompanions|splitActiveRemotePane|onCloseRequested|func register\(_ session: LocalPTYSession|func closeUnattachedTab\(|activeSession\(fallback:' App/macOS App/Tests/SSHMonAppTests
```

## 定向测试与证据

证据目录为 [mac-parity](../phase-2-evidence/mac-parity/)。[commands.txt](../phase-2-evidence/mac-parity/commands.txt) 保存完整 Xcode 参数、每次的选择器及检查脚本替换内容。所有测试只跑 macOS 的指定 XCTest，未跑全量门禁。

- 隔离执行。使用 `.build/parity` 下的工程副本，链接当前工作区源码，移除签名前置动作，临时 Go 构建脚本禁用版本库探测并使用已有离线模块。未修改原工程或原脚本。测试宿主的 `CFFIXED_USER_HOME` 指向 `.build/home`，`AIRTTY_DATA_ROOT` 每次使用新建的临时目录。冷启测试使用独立 defaults suite 和临时数据。未访问真实用户数据目录。
- RED。先在原实现执行 `bash .build/run`，`testLocalMenuAndSearchLayout` 两处失败，菜单不可用，搜索前后均为 20 行。后续先加对比度断言再改字色，观测到 1.73、1.08，低于 4.5。加裁剪断言后得到 0 < 44 pt。见 [red.txt](../phase-2-evidence/mac-parity/red.txt)。冷启初版夹具既没在线 PTY 也没检查点，协调器正确忽略空记录，改用三个在线模拟 PTY 后验证真实保存和读取。未放宽断言。
- GREEN。执行下面的命令。XCTest 共 48 个用例，0 失败，19.973 秒，`TEST SUCCEEDED`。含一个原有按需截图用例，未指定该旧输出目录，因此该用例直接返回，本卡截图由新测试独立产出。输出摘要见 [green.txt](../phase-2-evidence/mac-parity/green.txt)。

```sh
bash .build/run \
  -only-testing:SSHMonAppTests/TerminalSplitTreeMigrationTests \
  -only-testing:SSHMonAppTests/MacTerminalParityCoverageTests \
  -only-testing:SSHMonAppTests/MacColdRestoreAndLifecycleTests/testColdRestoreFiveTenThousandLineSessionsDeferredBackgroundHostNodeVerificationCorruptAndHistoryOnly \
  -only-testing:SSHMonAppTests/WorkbenchWave2RedesignTests/testInstantShellCloseTabFirstAndSingleWindowRouting \
  -only-testing:SSHMonAppTests/MacColdRestoreAndLifecycleTests/testLocalNestedLayoutColdRestore \
  -only-testing:SSHMonAppTests/TerminalSplitPolishTests \
  -only-testing:SSHMonAppTests/MacP205CDFix1RegressionTests \
  -only-testing:SSHMonAppTests/TerminalArchitectureUpgradeTests/testCommandPaletteSnippetsCrossServerSplitsBroadcastInputAndPersistentSessionModes \
  -only-testing:SSHMonAppTests/AppleStandardsRemediationTests/testSendShellCommandRoutesToActiveCompanionDisplaySessionAfterSplitSwitchOrPrimaryClose \
  -only-testing:SSHMonAppTests/AirTTYLocalPTYLaunchClientTests/testWorkbenchLocalTerminalPaneSurfacesReconciledExitWithoutRetryAndUnconfirmedClose \
  -only-testing:SSHMonAppTests/MacColdRestoreAndLifecycleTests/testRemoteSearchAcrossScreens \
  -only-testing:SSHMonAppTests/MacColdRestoreAndLifecycleTests/testCloseDetachForgetStateMachineAndConfirmTargetBinding \
  -only-testing:SSHMonAppTests/MacSingleAuthMultiplexingTests \
  -only-testing:SSHMonAppTests/MacTerminalInputIMEAccessibilityTests/testSearchNavigationRoutesThroughDriverAndIgnoresSupersededSummary \
  -only-testing:SSHMonAppTests/TerminalCoreEmulationTests/testFindFieldCountsAsTerminalInputFocus \
  -only-testing:SSHMonAppTests/AirTTYLocalPTYLaunchClientTests/testLocalPTYSessionStartAndRestartPreservePaneHookUUIDAndWorkspaceRoot \
  -only-testing:SSHMonAppTests/AirTTYLocalPTYLaunchClientTests/testLocalPTYSessionRestartUsesCurrentSurfaceLayoutDimensions
```

|检查命令|结果与范围|
|---|---|
|`bash scripts/check-go-file-size.sh`|[PASS](../phase-2-evidence/mac-parity/file-size.txt)，394 个文件，69 项既有例外。另核对本卡 Swift 文件，最长 481 行。|
|`bash .build/apple.sh`|[PASS](../phase-2-evidence/mac-parity/apple-standards.txt)，28 条提示来自既有 iOS 视图 25 条、CommandPalette 3 条。按禁用 Git 要求在临时副本调整根路径，第 6 步用相同正则的 rg 扫描 App、Packages、Config、mesh、SSHMon.xcodeproj、scripts，排除检查脚本自身和构建、版本库目录，零命中。该步未核验版本库的完整跟踪文件集。|
|`bash scripts/check-unwired-hooks.sh`|[PASS](../phase-2-evidence/mac-parity/unwired.txt)，775 个文件，134 个入口中 122 已接线、12 沿用允许清单。|

### 截图

AppKit/SwiftUI 离屏布局与 Metal 实际场景按各自的真实坐标合成。终端用 Demo 或 FakeConnectionService 输出。截图合成只在测试中，生产渲染不依赖快照。

- [本机分屏与焦点框](../phase-2-evidence/mac-parity/local-split.png) 和 [本机两处高亮](../phase-2-evidence/mac-parity/local-search.png)
- [SSH 跨屏定位](../phase-2-evidence/mac-parity/remote-search.png) 与 [裁剪前上一行进入搜索栏区域](../phase-2-evidence/mac-parity/remote-overscan-before.png)
- [只读历史搜索](../phase-2-evidence/mac-parity/history-search.png) 和 [改动前只恢复首叶的路径](../phase-2-evidence/mac-parity/cold-restore.txt)

## 自查

1. 所有权。新增逻辑无关联对象、进程级单例、全局表、扩展挂载状态、反射或 swizzle。树在容器中私有，本机 PTY 索引为计算值。会话到所属容器的反向引用为弱引用。
2. 豁免。没有新增场景布尔开关、重入标志、进程判断或生产测试分支。截图路径仅供 XCTest 选择写出目录。
3. 事后对账。无新增 didSet 同步、回退或 reconcile 修补路径。保存记录与显示会话从容器派生。
4. 可选依赖。没有新增可选依赖加默认实现、兼容桥或双轨切换。新叶创建、安装、启动、确认及关闭动作由创建方提供。原可选跨主机目标只在 SSH 扩展处理。
5. 错误处理。新增路径没有 try?、空 catch 或把失败伪装成空结果。确认目标变化、未确认终止与删除失败均不移除活叶。
6. 暂态。未新增游标和标志组合。确认时校验弹窗捕获的目标。查询导航沿用 Core 的 generation。
7. 测试。无新增 Task.yield 或 sleep 排序。按真实 PTY 事件、观察状态及解析完成等待，断言可见行、文字对比、菜单能力、布局和焦点。原 1147 行分屏测试拆为同一 XCTestCase 的几个文件，旧截图工具改为等待解析完成、请求窗口显示。
8. 锁。新增或修改的锁体为零。Apple 设计复核覆盖布局层次、原生控件、键盘与焦点、对比和非颜色提示、缩放与动效。分屏菜单到上限时两项新增动作置灰，菜单仍可操作焦点与关闭。

## 质询与未完成项

先前冷启动文件的归属问题已获裁定，无新越界需求。未实机手动操作真实 SSH、用户 Shell 或执行双轨全量验收。Xcode 日志有 AppKit 事务和线程 QoS 诊断，定向断言通过，未单独定位系统诊断。未改会话列表打磨、新建 Shell 原位替换或数据隔离。

## 改动文件

- `App/Tests/SSHMonAppTests/` 下的 `AirTTYLocalPTYLaunchClientTests.swift`、`AppleStandardsRemediationTests.swift`、`MacColdRestoreAndLifecycleTests.swift`、`MacP205CDFix1RegressionTests.swift`、`MacParityTests.swift`、`MacSingleAuthMultiplexingTests.swift`、`TerminalArchitectureUpgradeTests+PaletteAndSplits.swift`、`TerminalSplitPolishTests.swift`、`TerminalSplitTreeMigrationTests+Lifecycle.swift`、`TerminalSplitTreeMigrationTests+Rendering.swift`、`TerminalSplitTreeMigrationTests.swift`
- `App/macOS/App/` 下的 `AppModel+TerminalColdRestore.swift`、`AppModel+WorkbenchActions.swift`、`AppModel+WorkbenchSessions.swift`、`ApplicationDelegate+MainMenu.swift`
- `App/macOS/Terminal/Session/` 下的 `MacSessionCommands.swift`、`SSHTerminalSession+Connection.swift`、`SSHTerminalSession+SplitPanes.swift`、`SSHTerminalSession+StateForwarding.swift`、`SSHTerminalSession.swift`、`TerminalSplitContainer+SSH.swift`、`TerminalSplitContainer.swift`
- `App/macOS/Terminal/TerminalView/` 下的 `MacTerminalAppearanceProvider.swift`、`SSHShellView+LiveResize.swift`、`SSHShellView+Viewport.swift`
- `App/macOS/Terminal/Views/` 下的 `SSHTerminalPane.swift`、`TerminalSplitTreeView.swift`、`TerminalStageView.swift`、`TerminalStickyAndActionBars.swift`、`TerminalTopToolbar+Menus.swift`、`TerminalTopToolbar.swift`
- `App/macOS/Workbench/` 下的 `LocalPTYSession.swift`、`WorkbenchCommandRouter.swift`、`WorkbenchLocalTab.swift`、`WorkbenchLocalTerminalPane.swift`、`WorkbenchLocalTerminalStage.swift`、`WorkbenchM3Wiring.swift`、`WorkbenchRootView+Resizers.swift`、`WorkbenchRootView+Stage.swift`、`WorkbenchRootView.swift`、`WorkbenchStageResolution.swift`、`WorkbenchState.swift`、`WorkbenchTelemetryFooterBar.swift`、`WorkbenchTopBar+Menus.swift`、`WorkbenchTopBar.swift`、`WorkbenchWindowController.swift`
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/` 下的 `TerminalColorResolver.swift`、`TerminalRowMaterializer.swift`
- `Packages/SwiftTerm/Sources/SwiftTerm/Mac/` 下的 `MacFindBarView.swift`、`MacTerminalSurfaceView+Layout.swift`、`MacTerminalSurfaceView+Search.swift`、`MacTerminalSurfaceView.swift`
- `docs/refactor/cards/MAC-parity.result.md` 和 `docs/refactor/phase-2-evidence/mac-parity/` 下列出的测试、检查与图像证据。


## 变基到 DATA-isolation（2026-12-23）

基线从 `refactor/p1-03` 改为 `refactor/data-isolation`（7e7eb752）。卡片文档提交与功能提交自动合并。两边都改过 12 个文件，其中 11 个自动合并，只有 1 个出现文本冲突。另有 2 个只在 MAC-parity 新增的测试文件，需要按 DATA-isolation 的新接口改写。

| 文件 | 处理 |
|---|---|
| `App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests.swift`（文本冲突） | 本卡把第 367–1139 行的用例拆到 `+Lifecycle`、`+Rendering` 两个文件；DATA-isolation 改了其中两处 `HostState(...)`。冲突处采用本卡的拆分，再把 DATA-isolation 的两处 `defaults: .init()` 补到 `TerminalSplitTreeMigrationTests+Rendering.swift:47、178`。 |
| `App/Tests/SSHMonAppTests/MacParityTests.swift`（新文件，编译失败） | DATA-isolation 给 `LocalPTYSession.init` 新增了必需参数 `defaults`，改为注入 `model.defaults`，与注册它的 AppModel 共用同一个数据根。DATA-isolation 的 `makeIsolatedTestHarness` 已改用内存 `AirTTYPreferences`，不再返回 `suiteName`，因此按 DATA-isolation 对同类用例的做法，删去三处 `removePersistentDomain(forName:)` 清理。 |
| `LocalPTYSession.swift`、`WorkbenchState.swift`、`WorkbenchTopBar.swift`、`WorkbenchM3Wiring.swift`、`SSHTerminalSession.swift` 及 6 个测试文件 | 自动合并。持久化和偏好的写法沿用 DATA-isolation，分屏与搜索的逻辑沿用本卡。本卡新增的 `WorkbenchLocalTab.swift` 中的 `AppModel.makeLocalPane`注入 `AppModel.defaults`，即数据根的偏好，没有使用默认存储或 `.standard`。 |

`MacParityTests.swift` 的修正本应放进测试提交。但本次只允许修订最后一个提交，因此随本节一起并入了 docs 提交。

验证结果如下，未跑全量门禁：
- `check-data-isolation.sh` PASS。`check-unwired-hooks.sh` PASS（134/122/12）。`check-apple-standards.sh` PASS（28 条既有提示）。`check-go-file-size.sh` PASS。
- 定向 XCTest 共 50 个用例，0 失败，`TEST SUCCEEDED`。范围是上文的 17 个选择器，加上 `MacParityTests` 和 `AirTTYDataIsolationTests`。用 `xcodebuild -project SSHMon.xcodeproj` 直接测原工程，环境变量与 `test-all.sh` 的 `step_macos_app` 一致，每次运行新建 `TEST_RUNNER_AIRTTY_DATA_ROOT=/tmp/airtty-app.XXXXXX`，派生数据放在 `.build/DD`。结果包为 `.build/rebase-204805.xcresult`。第一次运行时 `MacParityTests` 还未完成上述修正，编译失败，结果包是 `.build/rebase-204345.xcresult`。
