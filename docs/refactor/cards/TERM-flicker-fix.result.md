# TERM-flicker-fix 执行结果报告

- **分支 / 基线**：`swarm-flicker-fix-c52d0a43`（基线 `c6db4e22`，未 push）
- **实现提交**：
  - `753ce5a5` — `feat(terminal): add stateless ViewportFit, scale policy, and top-left layer anchoring (F1/F2)`
  - `48bbc28e` — `refactor(macos-terminal): eliminate resize oscillation, stabilize flat stage identity, and unify container ownership (F1/F3/F4)`
  - `12d18f3c` — `test(terminal): add deterministic F1-F4 regression suites and real Metal anchoring tests`
- **Codex 6.3 只读对抗审查**：`VERDICT: APPROVE (P0: 0 | P1: 0 | P2: 0)`（详见 `docs/refactor/dispatch/TERM-flicker-fix-review-codex.last.md`；R1 `0/6/3` → R2 `0/2/1` → R3 `0/1/0` → R4 `0/1/0` → R5 `0/0/0`）

## 0. 结构性实现亮点（相比初始起点的进一步统一）
1. **平级分屏几何 + 实例自有 Slot Pool（F3）**：未保留递归 `.leaf`/`.split` 视图分支，而是用纯函数 `TerminalSplitTreeLayout.compute(node:in:)` 输出可见叶矩形与独立分隔条，并由视图实例自有 `TerminalStageSlotPool` 映射 `slotID`，使 local↔remote、单栏↔分屏↔嵌套分屏增删、关闭首栏与未启动↔已启动切换均复用存续 `TerminalContainer`，且隐藏 Tab 永不挂载。
2. **拖拽会话对象化（F1）**：将 `SplitDividerGrabNSView` 的可覆写三回调改为 `SplitDividerDragSession`，在 `mouseDown` 绑定原 `splitID` 与参与 `capturedPanes`，切 Tab / dismantle / `viewWillMove(toWindow: nil)` 统一释放旧会话，彻底杜绝 `.converging` 永久卡住。
3. **容器离屏几何过渡持有 + `NSView.layerContentsPlacement` 同步（F2/F4）**：实测确认 macOS AppKit 会在窗口附着时将 `CAMetalLayer.contentsGravity` 重置回 `.resize`，需同步设置 `NSView.layerContentsPlacement = .topLeft`；同时 `TerminalContainer` 延迟零 bounds 首挂并持有离屏 `offscreenHeldTerminal` 过渡，在 `viewWillMove(toWindow:)`（父先于子）与 `willRemoveSubview(_:)` 成对释放，使跨倍率首挂与跨容器回收仅在目标窗口提交唯一最终配置。

## 1. 完成了什么（F1 + F2 + F3 + F4）

### F1 — 消除尺寸不匹配反馈振荡循环（P0）
- **无状态同步 `ViewportFit.resolve(...)`**：
  - `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalViewportFit.swift`（219 行）与 `TerminalSessionPlugin.swift`（135 行）：新增 `TerminalResizePermission`（`.controller` / `.sharedWriter` / `.none`，对齐 `mesh/ptyhost/attach_input.go:124-132`）、`ViewportFitFacts`、`ViewportFit`（`.inactive` / `.matched` / `.converging(target:)` / `.constrained(remote:reason:)`）以及可注入 `@MainActor` `ViewportFitClock` / `SystemViewportFitClock`。
  - `App/macOS/Terminal/Host/MacTerminalHostBinding+ViewportFit.swift`（97 行）与 `MacTerminalHostBinding.swift`（400 行）：单一 `@MainActor` 所有者，同步求值 `viewportFit`，使用单次有界 `settleWindow = .milliseconds(500)` 定时器收敛，并将 `fit.allowsAutoFitScale ? .autoFit : .naturalScale` 同步至 GPU 表面。
  - 删除两份重复 macOS `hasViewportSizeMismatch`（`LocalPTYSession.swift` & `SSHTerminalSession+StateForwarding.swift`）。
- **单一 transform 消费方**：
  - `TerminalViewportTransform.swift` / `TerminalPresentationContracts.swift` / `TerminalRowModel.swift` / `TerminalRowModelTransform.swift` / `MacTerminalHostContracts.swift` / `MacTerminalSurfaceView+Layout.swift` / `MobileTerminalView+ViewportTransform.swift`：新增 `TerminalViewportScalePolicy`（`.autoFit` / `.naturalScale`），`.converging` 保持自然 `1.0` scale（保留 2D 溢出与 pan 边界，保留 iOS `manualViewportScale` pinch 优先），仅 `.constrained` 启用 `autoFit`。
- **布局高度稳定不变量**：
  - 移除 `WorkbenchLocalTerminalPane.swift` 外层 `VStack` 的 `.animation(quickFade, value: statusAnimationKey)` 及 `TerminalSessionStatusBanner.swift` 上会影响高度的动效；动效仅限浮动 HUD/pill 的 opacity。
  - 可写端 `.constrained(..., reason: .differentGrid)` 移入零布局占位浮动 `TerminalViewportFitHUD.swift`（`.allowsHitTesting(false)`），删除两份 `.constrainedWritable` 顶部横幅分支。
  - Observer 接管横幅在 `TerminalSessionStatusBanner.swift` 与 `WorkbenchLocalTerminalPane.swift` 固定单行高度（`lineLimit(1)` + `.truncationMode(.tail)` + `.help(text)`），避免窄分屏/长设备名换行振荡终端高度。
  - Sticky command banner（`SSHShellView+SemanticShellAndLinks.swift`）严格要求 `scrollbackDistance > 0`，底部运行实时 TUI（`claude`/`codex`）时隐藏，回看时以 `.overlay(alignment: .top)` 浮动渲染，零终端高度偏移且不遮挡 Row 1。
  - 保留所有真实可操作栏（`NetdNoticeCallout`、observer/claim、approvals、autopilot、paste、broadcast）在一遍布局中。
  - 绑定 `SplitDividerDragSession`（`SplitDividerGrabNSView.swift` / `SplitDividerHandleRepresentable.swift` / `TerminalSplitDividerView.swift` / `TerminalSplitTreeView.swift`），拖拽中切 Tab 自动释放原 pane 的 `isInteractiveDividerResizing`。

### F2 — 消除旧纹理拉伸（`contentsGravity` + `layerContentsPlacement`，P1）
- `TerminalGPUBackendContracts.swift` / `TerminalDisplayCadenceClock.swift` / `MacTerminalSurfaceView.swift` / `MacTerminalSurfaceHostSupport.swift` / `MacTerminalSurfaceView+Layout.swift`：新增 `TerminalLayerContentsGravity`（macOS 默认 `.topLeft`，iOS 保持 `.resize` 不变），在 `TerminalMetalLayerConfiguration.apply(to:)`、`MacTerminalSurfaceView` 与 `MacTerminalDirectMetalBackingView` 同步应用，并在 `TerminalMetalLayerSwapDriver` clone 时保留；以真实 `CAMetalLayer` + `CAMetalDrawable` + `CARenderer(mtlTexture:options:[kCARendererMetalCommandQueue: queue])` 验证 40→100 扩大、100→40 缩小、swap clone 与 `.bottomLeft` 反向对照。

### F3 — 仅挂载可见面板 & 稳定 Stage Leaf 身份（P1）
- 新增 `TerminalStageLeafHost.swift`（296 行）、`WorkbenchTerminalStageHost.swift`（237 行）、`WorkbenchUnifiedSplitTreeView.swift`（206 行），重构 `TerminalSplitTreeView.swift`（288 行）、`TerminalStageView.swift`（245 行）、`WorkbenchRootView+Stage.swift`、`WorkbenchRootView+Resizers.swift`、`WorkbenchStageResolution.swift`、`WorkbenchLocalTerminalStage.swift`、`TerminalEmulatorSurface.swift`、`TerminalEmulator.swift`、`TerminalSplitContainer.swift`。
- 隐藏 Tab 不挂载（零后台 `SIGWINCH` / 零额外 GPU drawable）；未启动分屏保留全区域点击逻辑聚焦，并通过 `setCanvasInteractive(_:)` + `acceptsFirstResponder` / `becomeFirstResponder()` + 兄弟 pane `cancelPendingFocusRequest()` 将逻辑焦点与键盘 responder 严格分离直至启动。不覆写 `MacTerminalSurfaceView.onPresentedSnapshot` AX 单播所有者。

### F4 — 统一 `TerminalContainer` 挂载入口 & 删除死代码（P2）
- `TerminalContainer.swift`（335 行）：合并全部 5 处挂载/回收入口为唯一零参数 `mountTargetIfReady()`，延迟零 bounds 首挂，以 `offscreenHeldTerminal` 管理离屏几何过渡，统一强制 `shouldClaimTerminal(_:)` 多窗口归属、先 detach 再判定剩余外部 `geometryHolds`、先设最终 frame 再 `addSubview`、保留 responder 焦点。
- 删除第二套死代码 render-thread handoff 所有者（`MacTerminalHostContracts.swift` / `SSHShellView+EventDelegate.swift` / `TerminalContainer.swift`）。

## 2. 改动文件清单（全部 Swift 文件 ≤ 499 行，SwiftUI Views ≤ 348 行）

| 分类 | 文件（行数） |
| --- | --- |
| Core (`SSHMonKit`) | `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalViewportFit.swift` (新增, 219), `TerminalSessionPlugin.swift` (135) |
| SwiftTerm | `TerminalGPUBackendContracts.swift` (490), `TerminalPresentationContracts.swift` (331), `TerminalViewportTransform.swift` (197), `TerminalDisplayCadenceClock.swift` (283), `TerminalRowModel.swift` (472), `TerminalRowModelTransform.swift` (178), `MacTerminalHostContracts.swift` (193), `MacTerminalSurfaceHostSupport.swift` (188), `MacTerminalSurfaceView+Layout.swift` (409), `MacTerminalSurfaceView.swift` (490), `iOS/MobileTerminalView+ViewportTransform.swift` (434) |
| App Host/Shell/Session | `MacTerminalHostBinding.swift` (400), `MacTerminalHostBinding+ViewportFit.swift` (新增, 97), `MacTerminalHostContracts.swift` (442), `SSHTerminalSession.swift` (308), `SSHTerminalSession+Connection.swift` (446), `SSHTerminalSession+Lifecycle.swift` (344), `SSHTerminalSession+StateForwarding.swift` (255), `TerminalSplitContainer.swift` (364), `SSHShellView.swift` (499), `SSHShellView+DisplayLifecycle.swift` (149), `SSHShellView+EventDelegate.swift` (275), `SSHShellView+LiveResize.swift` (201), `SSHShellView+SemanticShellAndLinks.swift` (412) |
| App Views/Workbench | `MacTerminalHostChrome.swift` (95), `SSHTerminalPane.swift` (183), `SplitDividerGrabNSView.swift` (143), `SplitDividerHandleRepresentable.swift` (39), `TerminalContainer.swift` (335), `TerminalEmulator.swift` (25), `TerminalEmulatorSurface.swift` (25), `TerminalFloatingOverlayPills.swift` (169), `TerminalSessionStatusBanner.swift` (321), `TerminalSplitDividerView.swift` (48), `TerminalSplitTreeView.swift` (288), `TerminalStageLeafHost.swift` (新增, 296), `TerminalStageView.swift` (245), `TerminalViewportFitHUD.swift` (新增, 60), `LocalPTYSession.swift` (476), `WorkbenchLocalTerminalOverlays.swift` (新增, 86), `WorkbenchLocalTerminalPane.swift` (346), `WorkbenchLocalTerminalStage.swift` (13), `WorkbenchRootView+Resizers.swift` (113), `WorkbenchRootView+Stage.swift` (305), `WorkbenchStageResolution.swift` (321), `WorkbenchTerminalStageHost.swift` (新增, 237), `WorkbenchUnifiedSplitTreeView.swift` (新增, 206) |
| Tests | `TerminalViewportFitTests.swift` (新增, 204), `TerminalViewportFitAndGravityTests.swift` (新增, 374), `MacTerminalHostContractsAndFocusTests.swift` (175), `MacTerminalFlickerStructuralTests.swift` (新增, 437), `MacTerminalFlickerStructuralTests+StageAndContainer.swift` (新增, 433), `MacTerminalHostContractsTests.swift` (476), `MacTerminalInputIMEAccessibilityTests+DeliveryAndHost.swift` (409), `MacTerminalInputTestSupport.swift` (368), `MacTerminalParityCoverageTests.swift` (336), `MacTerminalViewportPanningTests.swift` (433), `TerminalCursorAndRenderLifecycleTests.swift` (328), `TerminalSplitPolishTests.swift` (345), `TerminalSplitTreeMigrationTests+Rendering.swift` (367) |

**范围隔离确认**：未触碰 `MonitorDock*`、`MultiHostStripController*`、`mesh/**`、`scripts/`、`Config/`、`SSHMon.xcodeproj`、CJK shaping 11 文件、`.agents/skills/emil-*`、`docs/refactor/BACKLOG.md`。

## 3. 删除符号与零命中证明

已删除符号：
- `LocalPTYSession.hasViewportSizeMismatch`、`SSHTerminalSession.hasViewportSizeMismatch`
- `TerminalSessionStatusBanner.PrimaryState.constrainedWritable`、`WorkbenchLocalTerminalPane.PrimaryBanner.constrainedWritable`
- `WorkbenchRemoteTerminalStageHost`
- `MacTerminalViewEventDelegate.managesOwnRenderThreadHandoff`、`MacTerminalSurfaceView.managesOwnRenderThreadHandoff`
- `NSWindow.macWindowRenderThreadProvider`
- `TerminalContainer.attachedRenderThread`、`TerminalContainer.attachedSurfaceID`、`TerminalContainer.syncWindowRenderThreadBinding()`
- `SplitDividerGrabNSView.onDragStart` / `onDragDelta` / `onDragEnd`

零命中验证命令与输出（在 `12d18f3c` 执行；`rg` 未安装，使用 `git grep` 等价全仓检索）：
```sh
git grep -n 'hasViewportSizeMismatch' -- App/macOS App/Tests Packages
# -> ZERO HITS: hasViewportSizeMismatch (App/macOS, App/Tests, Packages)

git grep -n -E 'managesOwnRenderThreadHandoff|syncWindowRenderThreadBinding|attachedRenderThread|\battachedSurfaceID\b|macWindowRenderThreadProvider|\.constrainedWritable\b|case constrainedWritable|WorkbenchRemoteTerminalStageHost|\bonDragStart\b|\bonDragDelta\b|\bonDragEnd\b' -- App Packages
# -> ZERO HITS: all deleted F1/F3/F4 symbols
```

## 4. RED → GREEN 与测试验证汇总

- **RED（基线 `c6db4e22`）**：
  - `SSHMonCoreTests.TerminalViewportFitTests` 编译失败（缺少 `resizePermission` / `ViewportFit`）。
  - `SwiftTermTests.TerminalViewportFitAndGravityTests` 编译失败（缺少 `scalePolicy` / `viewportScalePolicy` / `contentsGravity` / `updateViewportScalePolicy`）。
- **GREEN（最终源码 `12d18f3c`）**：
  - `./scripts/test-all.sh --only standards,swift`（`Packages/` 自 `753ce5a5` 起未变更）：**EXIT 0（PASS/PARTIAL）**
    - Summary: `.build/test-all/20261226-195227-54948/summary.txt`
    - `apple-standards` / `data-isolation` / `unwired-hooks` / `go-file-size`：**PASS**
    - `swift-sshmonkit`：**1259 passed, 0 failed, 2 skipped**（含必跑 `testPlanPTYRoundTripAndExecAgainstRealNetd` PASS）
    - `swift-swiftterm`：**316 passed, 0 failed, 7 skipped**（含 `TerminalViewportFitAndGravityTests` 4/4 PASS；`testMacOSRealMetalDrawableExpandShrinkAndSwapAnchoringWithoutStretching` 额外连跑 5× 压力验证 **5/5 PASS**，单次 ~0.05s）
  - `./scripts/test-all.sh --only standards`（最新 `12d18f3c`）：**EXIT 0（PASS/PARTIAL）**
    - Summary: `.build/test-all/20261226-202149-79076/summary.txt`（0 macOS SwiftUI view warning，全部改动文件 ≤ 499 行）
  - Headless Direct macOS (`SSHMON_MAS_BUILD=NO`) `xcodebuild build-for-testing`：`** TEST BUILD SUCCEEDED **`（未执行 GUI `xcodebuild test`，遵守现场活测约束）
  - Headless MAS macOS (`SSHMON_MAS_BUILD=YES`) `xcodebuild build-for-testing`：`** TEST BUILD SUCCEEDED **`
  - Headless iOS Simulator (`SSHMonIOS`) `xcodebuild build`：`** BUILD SUCCEEDED **`

## 5. `AGY-CODE-RULES.md` §2 自查 & 锁体审计

### §2 逐项自查（`git diff c6db4e22..12d18f3c` 全量核查均 0 命中）
- 绕过所有权（`objc_setAssociatedObject`、`static let/var shared`、扩展偷挂状态、反射、swizzle）：**无命中**（`TerminalStageSlotPool` 为视图实例自有 `@State`，非全局表）。
- 豁免与特例（调用点布尔豁免如 `requireClaimCheck`/`forceReplace`、`XCODE_RUNNING_FOR_PREVIEWS`、`isTesting`、测试分支）：**无命中**（`requireClaimCheck`/`forceReplace` 已彻底删除）。
- 事后对账（新增 `didSet`、`reconcile…()`）：**无命中**（新增状态变化均经显式方法 `setCanvasInteractive(_:)` / `syncViewportFitState()`）。
- 可选依赖 + 回退 / 新旧路径并存 / 过渡桥接：**无命中**。
- 吞错（`try?`、空 `catch`）：**无命中**（测试临时目录清理统一用 `addTeardownBlock`）。
- 测试补丁（`Task.sleep`、`Task.yield`、放宽断言）：**无命中**（全部使用可注入 `ManualViewportFitClock` 与精确 1:1 事件计数）。

### 新增锁体审计
- 仅新增 1 处锁：`SystemViewportFitClock.DispatchTimerToken.lock`（`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalViewportFit.swift:178-190`）
  - 锁内仅读写 `DispatchSourceTimer?` 引用（取出并置 `nil`），`timer?.cancel()` 在锁外执行；零 Metal / QuartzCore / AppKit / UIKit / 闭包回调调用。

## 6. 用户可见行为对照表

| 原行为（`c6db4e22`） | 新位置 | 覆盖测试 / 验证 |
| --- | --- | --- |
| 远端/本机 `NetdNoticeCallout`、approvals、autopilot、paste、broadcast 顶栏 | `WorkbenchRootView+Stage.swift`, `WorkbenchTerminalStageHost.swift`, `MacTerminalHostChrome.swift`, `TerminalStageLeafHost.swift` | 保持一遍布局不变量；Direct/MAS 构建通过 |
| Observer 只读横幅与 `"接管控制"` 按钮 | `TerminalSessionStatusBanner.swift` / `WorkbenchLocalTerminalPane.swift`（固定单行高度 + tooltip） | `MacTerminalViewportPanningTests.swift`、`testNarrowSplitObserverMatchedVsMismatchedKeepsTerminalFrameHeightInvariant` |
| 可写端尺寸不同提示 | `TerminalViewportFitHUD.swift`（浮动不占高度，仅 `.constrained` 显示） | `testControllerNonDragAndDragResizeConvergeWithoutBannerOscillationAndSettleAtDeadline` |
| Sticky command banner | `SSHShellView+SemanticShellAndLinks.swift` + `TerminalStageLeafHost.swift` / `WorkbenchLocalTerminalOverlays.swift`（仅 `scrollbackDistance > 0` 浮动 overlay） | `testStickyCommandBannerHiddenAtBottomForRunningCommandAndOverlayWithoutFrameShiftWhenScrolledBack` |
| 分屏拖拽与双击重置 | `SplitDividerGrabNSView.swift` + `TerminalSplitTreeView.swift`（`SplitDividerDragSession`） | `testMidDragTabSwitchReleasesOriginalSplitInteractionAndNeverSticksInConverging`、`TerminalSplitPolishTests.swift` |
| 未启动分屏点击聚焦与启动后接管键盘 | `TerminalStageLeafHost.swift` + `TerminalSplitContainer.swift` + `SSHShellView.swift` | `testUnstartedSplitPaneSeparatesLogicalFocusFromResponderUntilStarted` |
| 多窗口共享终端 claim 与焦点恢复 | `TerminalContainer.swift`（统一 `mountTargetIfReady()`） | `testTerminalContainerDefersZeroBoundsInitSetsFinalFrameBeforeAddSubviewAndRespectsKeyWindowOwnership`、`TerminalCursorAndRenderLifecycleTests.swift` |
| 窗口切换 render thread 迁移与 cadence 刷新 | `MacTerminalSurfaceView+Layout.swift`（唯一所有者） | `MacTerminalInputIMEAccessibilityTests+DeliveryAndHost.swift` |
| iOS 视口缩放与双指 pinch 优先 | `TerminalViewportTransform.swift` + `MobileTerminalView+ViewportTransform.swift` | `TerminalViewportFitAndGravityTests.swift` + iOS Simulator `BUILD SUCCEEDED` |

## 7. 未完成项 / 说明
- 按派发约束（用户正在本机活测 macOS App），初版未运行 macOS GUI `xcodebuild test`；已在下方 §8 完成全部真实 AppKit GUI 回归修复与双轨验证。

## 8. 真实 AppKit GUI 回归修复（`flicker-gui-fix`）

- **分支 / 基线**：`swarm-flicker-gui-fix-09edebc4`（基线 `3a2dbfa6`，未 push）
- **实现提交**：`968ec94d` — `fix(macos-terminal): unify canvas interactivity, single-commit attach/rebind, and GUI flicker tests`
- **Codex 6.3 只读对抗审查**：`VERDICT: APPROVE (P0: 0 | P1: 0 | P2: 0)`（详见 `docs/refactor/dispatch/TERM-flicker-gui-fix-review-codex.last.md`；R1 `0/3/3` → R2 `0/0/3` → R3 `0/0/0`）

### 8.1 5 项 3/3 真实 AppKit 失败的根因与结构性修复
1. **`TerminalSplitPolishTests/testWorkspaceWindowControllerActiveConnectionsAndInputFocusAcrossSurvivingCompanion`（#5）**：
   - 根因：`SSHShellView` 持有重复可写状态 `isCanvasInteractive` 并由 SwiftUI `TerminalEmulator` 推送 `canvasState.hasStarted`，导致 `.connected` 但未置 `hasStarted` 的 companion 被标为非交互，拒绝 `makeFirstResponder`。同时 `SSHTerminalSession.hasStarted` 与 `canvasState.hasStarted` 存在双写存储，直接写 `tabState.status` / `canvasState.setHasStarted` 也可绕过焦点收回。
   - 结构性修复：删除重复存储 `SSHTerminalSession.hasStarted`、`SSHShellView.isCanvasInteractive` 存储与 `setCanvasInteractive(_:)`、`TerminalEmulator`/`TerminalEmulatorSurface` 的 `isCanvasInteractive` 推送参数；以 `SSHTerminalSession.isCanvasInteractive`（由唯一存储 `canvasState.hasStarted` 与 `tabState.status` 派生）作为单一真相源，由 `SSHShellView.isCanvasInteractiveProvider` 按需查询（`LocalPTYSession` 与独立 `SSHShellView` 默认 `true`）。`TerminalTabState.onStatusChanged` 与 `CanvasViewState.onHasStartedChanged` 统一驱动 `TerminalActivityAssertion` 与 `SSHShellView.resignFocusIfNonInteractive()`。
2. **`testTerminalContainerDefersZeroBoundsInitSetsFinalFrameBeforeAddSubviewAndRespectsKeyWindowOwnership`（#2）**：
   - 根因：`SSHShellView.handleViewDidMoveToWindow()` 先调用 `rebindSurfaceIfNeeded()` 再调用 `recomputeLayoutAndCommitIfNeeded(force: true)`，既缺少 `MacTerminalSurfaceHosting.isSurfaceBound` 判定，又在 `unbindSurface()` 后重挂或离屏显式 `rebindSurfaceIfNeeded()` 时双提交；同时 `geometrySuspended` 期间同框跨倍率变化在 `endGeometryTransition()` 后未对账。
   - 结构性修复：新增 `MacTerminalSurfaceHosting.isSurfaceBound`（`MacTerminalSurfaceView` 查 `currentBindingIdentity != .unbound`，`StubMacTerminalSurfaceHost` 维护 `isSurfaceBound`），拆分 `rebindSurfaceBindingIfNeeded()`；离屏 `rebindSurfaceIfNeeded()` 仅重绑不提前提交，由 `handleViewDidMoveToWindow()` 按目标窗口真实 scale 单次提交；`endGeometryTransition()` 在 `geometryHolds == 0 && window != nil` 时触发 `recomputeLayoutAndCommitIfNeeded(force: false)`，并由 `recomputeLayoutAndCommitIfNeeded` 统一同步 `lastAppliedBackingScaleFactor`。
3. **`testUnstartedSplitPaneSeparatesLogicalFocusFromResponderUntilStarted`（#4）**：
   - 根因：默认 `NSWindow`（`initialFirstResponder == nil`）首次 `orderFront(nil)` 会通过 key-view loop 自动选中未聚焦但已启动的 `primary.terminal` 或其托管子视图 `MacTerminalSurfaceView`；此外非交互切换仅检查 `window.firstResponder === self` 遗漏子视图/查找栏字段编辑器；而 AppKit `NSWindow.makeFirstResponder(_:)` 对 `acceptsFirstResponder == false` 视图按规范回退到 `window` 并返回 `true`。
   - 结构性修复：覆写 `SSHShellView.canBecomeKeyView`（由 `TerminalSplitContainer.bind` 注入 `isLogicallyFocusedPaneProvider`）；托管在 `eventDelegate` 下的 `MacTerminalSurfaceView` 拒绝 responder（`acceptsFirstResponder == false` / `becomeFirstResponder()` 保护，独立使用保持 `true`）；新增 `SSHShellView.resignInputResponderIfOwned()` 基于 `ownsInputResponder` 统一收回自身、子视图与 `NSTextView` 字段编辑器焦点；测试在默认 `NSWindow`（`initialFirstResponder == nil`）上校验 `ownsInputResponder`、子 `NSTextField`、托管 `surfaceView`、以及直接 `tabState.status` / `canvasState.setHasStarted` 切换。
4. **`testUnifiedStagePreservesSurvivingContainersAcrossSplitsAndNeverResizesHiddenTabs`（#3）**：
   - 根因：测试将非 `@Observable` 的 `OSAllocatedUnfairLock`（`resizesA`/`resizesB`）传入依赖 `withObservationTracking` 的 `waitForAirTTYTerminalState`，导致 30s 必超时。
   - 修复：改用 `AsyncStream<TerminalSize>` + `nextAirTTYTestEvent` 事件驱动等待，并在 `waitUntilParserIdle()` 后严格断言 `resizesA.last == mountedSizeA`、`resizesB.last == mountedSizeB`、`resizesB.last == resizedSizeB`，窗口缩放改用真实 `window.setContentSize`。
5. **`testNarrowSplitObserverMatchedVsMismatchedKeepsTerminalFrameHeightInvariant`（#1）**：
   - 根因：local observer 分支在附着 observer 横幅前采样 `localMatched`，附着后 48pt 横幅缩小终端行数导致永不 `.matched`。
   - 修复：与上方 remote observer 分支保持一致，先附着为 `.observer` 并等待 `local.isObserverReadOnly`，再挂载布局采样 `localMatched`、验证横幅已占位，最后验证 matched ↔ mismatched 终端 frame 零变化。

### 8.2 删除符号与零命中证明
- 已删除符号：`SSHShellView.setCanvasInteractive(_:)`、`TerminalEmulator.isCanvasInteractive`、`TerminalEmulatorSurface.isCanvasInteractive`、`SSHTerminalSession` 重复存储字段 `var hasStarted = false`（改为转发至唯一所有者 `canvasState.hasStarted`）。
- 零命中命令：`git grep -n 'setCanvasInteractive' -- App Packages` → 0 hits。

### 8.3 验证记录（全部基于最终代码提交 `968ec94d`）
- **改动文件（18 个，全部 Swift ≤ 498 行，SwiftUI Views ≤ 295 行，未触碰 `BACKLOG.md`/ACC/`.agents/skills/emil-*`）**：
  - `Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView.swift` (498)
  - `App/macOS/Fleet/TerminalTabState.swift` (26)
  - `App/macOS/Terminal/Session/SSHTerminalSession.swift` (267), `SSHTerminalSession+Lifecycle.swift` (342), `SSHTerminalSession+StateForwarding.swift` (231), `SSHTerminalSessionTypes.swift` (176), `TerminalSplitContainer.swift` (365)
  - `App/macOS/Terminal/TerminalView/SSHShellView.swift` (495), `SSHShellView+DisplayLifecycle.swift` (164), `SSHShellView+EventDelegate.swift` (284), `SSHShellView+LiveResize.swift` (204)
  - `App/macOS/Terminal/Views/TerminalEmulator.swift` (21), `TerminalEmulatorSurface.swift` (21), `TerminalStageLeafHost.swift` (295), `App/macOS/Workbench/WorkbenchUnifiedSplitTreeView.swift` (206)
  - `App/Tests/SSHMonAppTests/MacTerminalInputTestSupport.swift` (371), `MacTerminalFlickerStructuralTests.swift` (440), `MacTerminalFlickerStructuralTests+StageAndContainer.swift` (498)
- **Direct 轨道 5 套件连续 3/3 全绿**（独立隔离 `TEST_RUNNER_AIRTTY_DATA_ROOT`，含 `MacTerminalFlickerStructuralTests`、`TerminalSplitPolishTests`、`MacTerminalViewportPanningTests`、`NetdNoticeVisibilityUITests`、`ObservationAndActivitySnapshotTests`）：
  - Run 1/3 (`test`): **30 passed, 0 failed** (6.846s)
  - Run 2/3 (`test-without-building`): **30 passed, 0 failed** (5.936s)
  - Run 3/3 (`test-without-building`): **30 passed, 0 failed** (5.786s)
- **MAS 轨道（`SSHMON_MAS_BUILD=YES`）目标套件构建并实跑通过**：
  - `xcodebuild test`: **26 passed, 0 failed** (2.393s, `** TEST SUCCEEDED **`)
- **`./scripts/test-all.sh --only standards,swift`**：
  - Summary: `.build/test-all/20261226-214501-67312/summary.txt`（EXIT 0，verdict `PARTIAL`，`源码一致性: 一致`）
  - `apple-standards` / `data-isolation` / `unwired-hooks` / `go-file-size` / `required-tests`：**PASS**
  - `swift-sshmonkit`：**1259 passed, 0 failed, 2 skipped**（含 `testPlanPTYRoundTripAndExecAgainstRealNetd` PASS）
  - `swift-swiftterm`：**332 passed, 0 failed, 7 skipped**
- **`AGY-CODE-RULES.md` §2 自查**：无新增锁体、无 `Task.sleep`/`Task.yield`、无测试特例分支、无重复状态或绕过所有权。
