# GATE-sidebar-hover-flake 交付结果 · 2026-12-26

> 范围：根因定位并结构性修复 `docs/refactor/BACKLOG.md:274–276` 登记的 2 次 macOS App 门禁偶发失败 `ObservationAndActivitySnapshotTests.testSidebarRowHoverPreviewsAndAllowsMovingIntoMonitoring`（Occurrence 1：P2-08a mas `20261224-194247-96426`；Occurrence 2：`TERM-size` direct `20261226-075335-68909`）。  
> 工作分支：`swarm-sidebar-flake-fix-c4311332`（基于 `c6db4e22deb0ba92e93fcc60cdfb56aa78bd8ad3`，未合入 `main`，未 push）。

## 设计方案说明（按 `AGY-CODE-RULES.md` §0）

- **问题与方向**：旧实现将实时时钟、鼠标位置、系统桌面事件（应用激活、全局/本地鼠标点击、屏幕变更、菜单追踪）与 `Task.sleep` / `Timer` 散落硬编码在 `MonitorDockSession`、`MonitorDockEdgeController` 与 `MultiHostStripController` 中，导致测试只能局部替换 `edge.pointerLocation` 并用 `Task.sleep(440ms/420ms)` 与真实桌面事件赛跑。
- **本次方案**：在所有者层引入统一的 `MonitorDockEnvironment` 桌面边界协议（生产默认 `LiveMonitorDockEnvironment`），并在 `MonitorDockInteraction` 提供共用可执行谓词（`canFireHover` / `canFireClose`）的精确截止时间 `nextTransitionTime`；所有悬停/关闭期限由 50ms 轮询升级为精确一次性定时器调度，仅在桥接走廊追踪期间保留 50ms 轮询且离开走廊立即停表；测试注入整数纳秒级 `ControlledMonitorDockEnvironment`。
- **优势与代价**：生产与测试执行完全一致的状态机、调度器、事件转换与几何判定，零测试专用生产分支、零 `sleep` / `yield`、零桌面环境泄露、零 IEEE-754 累加误差；代价是新增 1 个生产环境边界文件（337 行）和 2 个测试文件（185 行 + 329 行）。

## 根因分析与 CA-commit 核查结论

### 1. CA-commit `[NSCGS]` 警告核查结论

- 交叉核对 2026-12-10 至 2026-12-23 多份历史日志（`p1-05b-r-review`、`p2-02b1b-ii-c1`、`p2-04`、`p2-04-r1`、`render-idle`）确认：6 行 `[NSCGS] Warning: Invalid attempt to open a new transaction during CA commit` 在 30+ 无关测试套件（包括无窗口的 socket / file / pipe 测试）中普遍出现，且在 `testSidebarRowHoverPreviewsAndAllowsMovingIntoMonitoring` 自 12-10 以来每次**通过**的运行中均出现 2 次。
- 全量代码审计 `MultiHostStripController`、`MonitorDockEdgeController`、`MonitorDockSession`、`ServerDetailPresentation`、`DockTrackingHostView`、`FloatingHostingView`、`DockServerRow` 与 `MonitorEdgeDockView`：**未发现**在 `layout()`、`draw()`、`updateTrackingAreas()`、`viewDidMoveToWindow()` 或 `onDisappear` 中同步 `orderFront` / `setFrame` 的 CA-commit 重入缺陷。
- 同时一并消除了两处对隐藏窗口或动画中间帧不必要的同步 `display: true`（`MonitorDockEdgeController.updateFrames()` 改为 `display: dock.panel.isVisible`、动画步进 `display: false`；`ServerDetailPresentation.swift:110` 改为 `display: window.isVisible`），并将跨主机预览切换的 `Task.sleep` 淡入淡出替换为 `NSAnimationContext.runAnimationGroup(_:completionHandler:)`。

### 2. Occurrence 1（P2-08a mas `20261224-194247-96426`，另见 P2-07-gatefix `20261224-111639-8141`）

- 旧用例在 `:407`（指针已移入 `preview`，`overPreview == true`）时内部没有任何活跃定时器，随后执行固定 `Task.sleep(for: .milliseconds(420))`。
- `:408–409` 同时断言 `preview.isVisible == true` 和 `edge.drawerOpen == true` 全部失败的唯一触发链路，是真实桌面事件渗入存活的 `MultiHostStripController`：
  1. 并发或前台焦点切换发出 `NSWorkspace.didActivateApplicationNotification` -> `applicationActivated` -> `session.dismiss()`（立即关闭预览并将 `overPreview` 置 `false`）-> `edge.pointerChanged()` -> `schedule(.retract)`（380ms < 420ms），420ms 睡醒时预览与抽屉均已关闭；或
  2. 全局鼠标点击触发 `closeIfOutside(event:)`，该函数直接读取真实 `NSEvent.mouseLocation`（绕过了旧测试唯一注入的 `edge.pointerLocation`），瞬间关闭预览与抽屉。

### 3. Occurrence 2（`TERM-size` direct `20261226-075335-68909`）

- 旧用例在真实 120ms 悬停延迟窗口后调用 `waitForAirTTYTerminalState("sidebar presentation") { strip.session.previewID == host && strip.preview.isVisible }`（`:391`）。若在 120ms 窗口内发生外部应用激活（例如解锁屏幕后前台焦点变更）、全局窗口外点击或物理鼠标触发 `.onHover`，`pendingHover` 会被取消或覆盖，`previewID` 永远不会变为 `host`，最终挂满 30.06s 超时。
- 此外，旧代码还叠加三处脆弱点：`preview.isVisible` 非 `@Observable`（对 `withObservationTracking` 不可见）；旧 `waitForDrawer` 在动画 `progress ≈ 0.89` 即提前返回；三处等待复用相同 `"sidebar presentation"` 标签，超时日志无法区分具体失败步骤。

### 4. 一并修复的生产问题

1. **`closeIfOutside` 指针来源分裂**：旧 `closeIfOutside(event:)` 直接读 `NSEvent.mouseLocation`，与 `edge` 的指针来源不一致；统一为 `closeIfOutside(window: NSWindow? = nil)` 经由 `environment.pointerLocation()` 读取。
2. **离开桥接走廊未立即停表**：旧 `syncHoverTargets` 指针从桥接走廊进入 `preview.frame` 时未重新对账调度，50ms 轮询多空转至少一拍；现比较 `wasTrackingBridge != isTrackingBridgeCorridor` 立即调用 `reconcileTimerSchedule()` 停表。
3. **50ms 轮询过冲、浮点误差与阻塞空转**：悬停/关闭等待由 50ms 轮询改为 `MonitorDockInteraction.nextTransitionTime` 精确一次性截止调度，并通过共享 `canFireHover` / `canFireClose` 谓词在 `menuOpen` 期间暂停暴露悬停期限（零延迟自旋彻底消除），菜单关闭后立即恢复调度，过期失效主机期限在 `tick` 中同步清除。
4. **边缘控制器生命周期与收起守卫**：`MonitorDockEdgeController` 补齐 `TimerSlots`（`nonisolated deinit` 自动清理）以及 `.retract` 触发前 `!manuallyOpened && !dragging && !dock.stopped` 复核。

## 改动文件清单（11 个文件，最长 447 行）

| 文件 | 行数 | 变更摘要 |
| --- | ---: | --- |
| `Packages/SSHMonKit/Sources/SSHMonCore/Layout/MonitorDock.swift` | 213 | 抽取 `canFireHover` / `canFireClose` 共享谓词；新增 `nextTransitionTime`；失效主机过期期限清除 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/MonitorDockTests.swift` | 201 | 扩展快速切换与菜单/拖拽阻塞用例，断言 `nextTransitionTime` 调度、停表与恢复语义 |
| `App/macOS/MonitorPanels/Panels/MonitorDockEnvironment.swift`（新增） | 337 | 统一桌面边界协议 `MonitorDockEnvironment`、`MonitorDockSystemEvent`、`MonitorDockCancellationHandle` 与 `LiveMonitorDockEnvironment` |
| `App/macOS/MonitorPanels/MonitorDockSession.swift` | 213 | 注入 `clock`；`hoverServer(_:entered:)` 校验 `ids.contains(id)` |
| `App/macOS/MonitorPanels/Panels/MonitorDockEdgeController.swift` | 227 | 移除 `pointerLocation` / `pointerTask` / `drawerAnimation` `Task.sleep`；改为 `environment` 调度 + `TimerSlots` + `deinit` 清理 + 收起守卫 + 隐藏窗口免 `display: true` |
| `App/macOS/MonitorPanels/Panels/MultiHostStripController.swift` | 384 | 注入 `environment`；`CleanupBox` 收敛为 `systemEvents`/`timer` 两个取消句柄；`TimerSchedule` 精确一次性调度 + 桥接走廊退出立即停表 |
| `App/macOS/MonitorPanels/Panels/MultiHostStripController+PreviewAndGeometry.swift` | 371 | 删除 `closeIfOutside(event:)` 统一为 `closeIfOutside(window:)`；淡入淡出改 `NSAnimationContext` + `reduceMotionEnabled()`；异步布局刷新守卫 `!stopped` |
| `App/macOS/Fleet/Workspace/ServerDetailPresentation.swift` | 189 | `:110` 隐藏窗口 `setFrame` 改为 `display: window.isVisible` |
| `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift` | 447 | 3 个侧栏测试全部迁移至 `ControlledMonitorDockEnvironment`；删除两处 `Task.sleep` 与 `waitForDrawer`；精确断言 65ms/160ms/120ms/420ms/350ms/380ms 边界 |
| `App/Tests/SSHMonAppTests/ControlledMonitorDockEnvironment.swift`（新增） | 185 | 整数纳秒级虚拟时钟与调度器（零 IEEE-754 累积误差、精确 1-ULP 向上对齐、FIFO 同刻序、受控系统事件投递） |
| `App/Tests/SSHMonAppTests/SidebarHoverDeterminismTests.swift`（新增） | 329 | 7 项确定性回归与 Live 生命周期测试（外部应用激活、快速切换、窗口外点击、减弱动态、关闭停表、菜单跨越悬停期限不自旋并恢复、`LiveMonitorDockEnvironment` 真实 `Timer.isValid` 与隔离 `NotificationCenter` 验证） |

## 删除符号与零命中核验

删除以下旧符号与阻塞路径：
- `MonitorDockEdgeController.pointerLocation`（旧局部指针注入闭包）
- `MonitorDockEdgeController.pointerTask`、`MonitorDockEdgeController.drawerAnimation`（两处非结构化 `Task.sleep` 循环）
- `MultiHostStripController.closeIfOutside(event:)`（绕过注入指针读 `NSEvent.mouseLocation` 的旧方法）
- `MultiHostStripController+PreviewAndGeometry` 跨主机淡入淡出 `Task { try? await Task.sleep(for: .seconds(duration)) }`
- `ObservationAndActivitySnapshotTests.waitForDrawer(_:)` 及两处固定 `Task.sleep(for: .milliseconds(440))` / `Task.sleep(for: .milliseconds(420))`

零命中核验命令（均返回退出码 `1`，零命中；本机沙箱限制 `rg` 执行，改用等价 `git grep` / `grep`）：

```sh
git grep -nE 'edge\.pointerLocation|var pointerLocation|func waitForDrawer|closeIfOutside\(event:' App/ Packages/
# exit 1 (0 matches)

grep -rnE 'Task\.sleep|Task\.yield' \
  App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift \
  App/Tests/SSHMonAppTests/SidebarHoverDeterminismTests.swift \
  App/Tests/SSHMonAppTests/ControlledMonitorDockEnvironment.swift \
  App/macOS/MonitorPanels/Panels/MonitorDockEdgeController.swift \
  App/macOS/MonitorPanels/Panels/MultiHostStripController+PreviewAndGeometry.swift
# exit 1 (0 matches)

git diff --check
# exit 0 (clean)
```

## 锁体审计（严格遵守「锁内不调用外部代码」）

以下列出本次新增与修改的全部锁体；**所有锁体仅读写自身值/引用状态，零 AppKit / Foundation / 闭包 / 观察者调用**：

| 位置 | 锁实例 | 锁体内操作 | 锁外清理/动作 |
| --- | --- | --- | --- |
| `MonitorDockEnvironment.swift:14,21–25` | `MonitorDockCancellationHandle.cancelAction` (`OSAllocatedUnfairLock`) | 取出并置空 `cancelAction` 闭包引用 | `action?()` 在锁外调用 |
| `MonitorDockEnvironment.swift:64,69–100` | `LiveMonitorDockEnvironment.TimerState.lock` (`NSLock`) | 读写 `cancelled: Bool` 与 `timer: Timer?`（`attach`、`claimOneShotFire`、`isCancelled`、`cancel`） | `Timer.invalidate()` 经 `invalidateOnMain` 在锁外执行 |
| `MonitorDockEnvironment.swift:123,138–181` | `LiveMonitorDockEnvironment.ObserverState.lock` (`NSLock`) | 读写 `cancelled`、`notifications`、`workspace`、`localMouse`、`globalMouse` 并打包 `Snapshot` | `NotificationCenter.removeObserver`、`NSEvent.removeMonitor` 在锁外 `removeAll(_:)` 执行 |
| `MonitorDockEdgeController.swift:19,21–49` | `TimerSlots.state` (`OSAllocatedUnfairLock`) | 读 `animation != nil`；交换或置空 `pointer` / `animation` 两个句柄 | `old?.cancel()`、`pointer?.cancel()`、`animation?.cancel()` 均在锁外调用 |
| `MultiHostStripController.swift:24,26–54` | `CleanupBox.state` (`OSAllocatedUnfairLock`) | 读 `timer != nil`；交换或置空 `systemEvents` / `timer` 两个句柄 | `old?.cancel()`、`events?.cancel()`、`activeTimer?.cancel()` 均在锁外调用 |

## 行为对照表

| 用户可见行为 | 新实现位置 | 覆盖测试 |
| --- | --- | --- |
| 单窗口收起态初始化零轮询 | `MultiHostStripController.swift:120–175,247–278` | `ObservationAndActivitySnapshotTests.testServerSidebarUsesOneWindowAndStartsCollapsedWithoutPolling` |
| 指针贴边 65ms 弹出抽屉、160ms 动画展开、移出 380ms 收起且不关已固定详情页 | `MonitorDockEdgeController.swift:103–226` | `ObservationAndActivitySnapshotTests.testEdgeDockHoverRevealsAndRetractsWithoutClosingPinnedDetail` |
| 悬停行 120ms 展示预览、经桥接走廊移入预览不关闭、移入后立即停止桥接轮询、离开 350ms 关预览且抽屉在 380ms 才收起 | `MonitorDock.swift:136–162`、`MultiHostStripController.swift:252–298,371–384` | `ObservationAndActivitySnapshotTests.testSidebarRowHoverPreviewsAndAllowsMovingIntoMonitoring` |
| 切换其他应用立即取消待悬停并关闭预览、380ms 后收起抽屉 | `MultiHostStripController.swift:177–190`、`MultiHostStripController+PreviewAndGeometry.swift:67–73` | `SidebarHoverDeterminismTests.testExternalAppActivationDismissesPreviewAndRetractsDrawerAndCancelsPendingHover` |
| 快速滑过主机 A 到 B，取消 A 并在 B 的 120ms 处精准展示 B | `MonitorDock.swift:86–92,136–162`、`MultiHostStripController.swift:252–278` | `SidebarHoverDeterminismTests.testFastHoverSwitchReschedulesExactDeadlineToSecondHost`、`MonitorDockTests.testFastHoverSwitchDoesNotOpenWrongServer` |
| 点击抽屉/预览外区域按统一指针位置关闭，点击内部不误关 | `MultiHostStripController+PreviewAndGeometry.swift:75–84`、`MonitorDockEdgeController.swift:146–152` | `SidebarHoverDeterminismTests.testOutsideMouseDownUsesEnvironmentPointerLocation` |
| 减弱动态偏好下抽屉与预览切换无动画等待立即到位 | `MonitorDockEdgeController.swift:188–226`、`MultiHostStripController+PreviewAndGeometry.swift:236–269` | `SidebarHoverDeterminismTests.testReduceMotionRevealsAndRetractsDrawerSynchronouslyWithoutAnimationTimer` |
| 关闭 `shutdown()` 取消全部活跃定时器与系统监听 | `MultiHostStripController.swift:330–335`、`MonitorDockEdgeController.swift:69–75,154–157` | `SidebarHoverDeterminismTests.testShutdownCancelsPendingTimersAndDetachesSystemObservers` |
| 菜单打开跨越悬停截止点期间停表不空转，菜单关闭后恢复展示 | `MonitorDock.swift:100–104,136–162`、`MonitorDockSession.swift:151` | `SidebarHoverDeterminismTests.testMenuOpenAcrossHoverDeadlinePausesTimerWithoutSpinningAndResumesAfterMenuCloses`、`MonitorDockTests.testMenusAndDraggingPauseAndPreventAccidentalPreview` |
| 真实 RunLoop 定时器取消/连续重复触发及系统通知隔离与取消后丢弃已排队异步派发 | `MonitorDockEnvironment.swift:228–337` | `SidebarHoverDeterminismTests.testLiveMonitorDockEnvironmentSchedulesTimersAndForwardsSystemEvents` |

## Codex 只读对抗审查闭环（`gpt-6.3-astra`, `model_reasoning_effort=high`）

全部三轮审查均以只读模式执行并原封不动附带省额度要求（仅保留 `*.last.md`，不入库原始 stdout 日志）：

| 轮次 | 结论产物 | 判定 | 摘要与处置 |
| --- | --- | --- | --- |
| R1 | [GATE-sidebar-hover-flake-review-r1-codex.last.md](../dispatch/GATE-sidebar-hover-flake-review-r1-codex.last.md) | `REQUEST_CHANGES (P0: 0 \| P1: 1 \| P2: 2)` | 捕获双精度浮点累加漂移（`1001.1649999999996 < 1001.165`）、Live 测试广播 `NotificationCenter.default` 污染、重复定时器仅 1 拍假通过 -> 改为整数纳秒 `ControlledMonitorDockEnvironment` + `nextTransitionTime` 精确调度 + 注入 `NotificationCenter` + 3 拍触发与已排队异步丢弃断言 |
| R2 | [GATE-sidebar-hover-flake-review-r2-codex.last.md](../dispatch/GATE-sidebar-hover-flake-review-r2-codex.last.md) | `REQUEST_CHANGES (P0: 0 \| P1: 1 \| P2: 1)` | 捕获菜单打开跨越过期悬停期限时的零延迟自旋、以及重复定时器 `cancel()` 后的竞争窗口 -> 抽取 `canFireHover`/`canFireClose` 共享谓词阻塞期停表 + 注入 `TimerFactory` 断言真实 `Timer.isValid` 立即失效 |
| R3 | [GATE-sidebar-hover-flake-review-codex.last.md](../dispatch/GATE-sidebar-hover-flake-review-codex.last.md) | **`APPROVE (P0: 0 \| P1: 0 \| P2: 0)`** | 确认 R2 两项全部闭环，零测试专用生产分支/吞错/双轨残留，11 个文件最长 447 行 |

## 无头验证命令与结果摘要

> 按 `@coordinator` 指示，因用户当前在本机实测 `HandsOnSignedE`，**严格未执行任何会弹窗抢焦点的 macOS GUI `xcodebuild test`**；全部验证均在无头模式下完成，未触碰 `~/Library/Application Support/AirTTY`。

1. **Direct 轨道无头构建测试产物（`SSHMON_MAS_BUILD=NO`）**：
   ```sh
   xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug -destination platform=macOS \
     -derivedDataPath .build/XcodeDerivedData -clonedSourcePackagesDirPath .build/XcodeSourcePackages \
     -packageCachePath .build/xcode-package-cache -disableAutomaticPackageResolution \
     -IDEPackageSupportDisableManifestSandbox=YES AIRTTY_MAC_BUNDLE_ID=com.airtty.isolation-host \
     CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=NO SSHMON_SKIP_PREACTION_SYNC=1 \
     CLANG_MODULE_CACHE_PATH=.build/xcode-module-cache build-for-testing
   ```
   结果：`** TEST BUILD SUCCEEDED **`（耗时 29s，exit 0，修改文件零错误零警告）。

2. **MAS 轨道无头构建测试产物（`SSHMON_MAS_BUILD=YES`）**：
   ```sh
   xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug -destination platform=macOS \
     -derivedDataPath .build/XcodeDerivedDataMAS -clonedSourcePackagesDirPath .build/XcodeSourcePackages \
     -packageCachePath .build/xcode-package-cache -disableAutomaticPackageResolution \
     -IDEPackageSupportDisableManifestSandbox=YES AIRTTY_MAC_BUNDLE_ID=com.airtty.isolation-host \
     CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=YES SSHMON_SKIP_PREACTION_SYNC=1 \
     CLANG_MODULE_CACHE_PATH=.build/xcode-module-cache build-for-testing
   ```
   结果：`** TEST BUILD SUCCEEDED **`（耗时 25s，exit 0，修改文件零错误零警告）。

3. **标准检查与 Swift 单元测试（`./scripts/test-all.sh --only standards,swift`）**：
   - 汇总文件：`.build/test-all/20261226-163338-18573/summary.txt`
   - 结论：`PARTIAL`（exit 0，耗时 2m34s，源码一致性：`一致`）
   - 各项结果：
     - `apple-standards`: `PASS` (0m08s)
     - `data-isolation`: `PASS` (0m02s)
     - `unwired-hooks`: `PASS` (0m00s)
     - `go-file-size`: `PASS` (0m00s)
     - `swift-sshmonkit`: `PASS` (2m05s) — **通过 1256，失败 0，跳过 2**（含扩展后的 `MonitorDockTests`）
     - `swift-swiftterm`: `PASS` (0m17s) — **通过 312，失败 0，跳过 7**
     - `required-tests`: `PASS` (`SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd`)

## `AGY-CODE-RULES.md` §2 逐条自查

1. **绕过所有权**：未新增 `objc_setAssociatedObject`、进程级单例、`static var` 缓存、扩展偷挂状态、反射或 swizzle；状态归属唯一所有者（`MonitorDockInteraction` / `MonitorDockSession` / `MonitorDockEdgeController` / `MultiHostStripController`）。
2. **豁免与特例**：未新增场景布尔开关、重入标志、环境变量或进程类型生产分支、测试专用生产分支。`LiveMonitorDockEnvironment` 默认注入真实系统中心与 `Timer.scheduledTimer`，仅接受依赖注入参数。
3. **事后对账**：未新增 `didSet` 监听或自我回退；`reconcileTimerSchedule()` 是纯单向的「状态机派生下一截止点 -> 定时器句柄同步」，不是两份状态互修。
4. **可选依赖 + 回退**：无新旧双轨、兼容桥或过渡开关；`environment` 为非可选必需依赖（仅保留默认参数指向生产实现）。
5. **吞错**：本次新增/修改路径零新增 `try?`、空 `catch` 或吞错返回；已删除跨主机淡入淡出的 `try? await Task.sleep`。
6. **暂态拼凑**：未新增游标/多标志拼凑的中间态；悬停与关闭调度直接由 `MonitorDockInteraction.nextTransitionTime` 唯一决定。
7. **测试补丁**：零 `Task.sleep`、零 `Task.yield()`；不仅未放宽断言，反而将 350ms 预览关闭与 380ms 抽屉收起收紧为彼此独立的精确时间边界断言（340ms/360ms/560ms）。

## 未完成项与交接说明

1. **待放行后执行的 GUI / 双轨验收**：受用户当前实测 `HandsOnSignedE` 限制，以下验证刻意暂缓，待 `@coordinator` 发出放行信号后执行：
   - 定向运行 `ObservationAndActivitySnapshotTests`（3 个侧栏用例）与 `SidebarHoverDeterminismTests`（7 个新增用例，Direct + MAS）。
   - 全量双轨门禁 `./scripts/test-all.sh`（Direct）与 `./scripts/test-all.sh --track mas`（MAS）取得 `PASS`。
2. **BACKLOG 登记**：`docs/refactor/BACKLOG.md:274–276` 暂保持开放，待双轨门禁 `PASS` 后由收口阶段关闭。
3. **工作区边界**：未合入 `main`、未 push、未改动工作区既有未跟踪的 `.agents/skills/emil-*` 目录。
