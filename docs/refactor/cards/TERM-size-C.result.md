# TERM-size-C 交付结果报告

- **任务卡**: `TERM-size-C`（iOS 视口缩放、单源双指平移/捏合仲裁、缩放泪滴手柄与命中测试、跨布局连贯光标跟随、`TabView(.page)` 手势解耦、旁观/受限/手动缩放横幅与全量 iOS 确定性验证）
- **基线分支 / 合并点**: `refactor/p1-03` (`1e63aafd`) → `--no-ff` 合并 `TERM-size-A` (`b79f3165`) + `TERM-size-B` (`b887e272`, 合并提交 `e2035609`) → `--no-ff` 合并 `@verifier` 审批后的 `TERM-size-B` 返工 (`4eb30fc9`, 合并提交 `ddd0b664`)
- **工作分支**: `swarm-term-size-c-96c38710`（独立 `share` worktree，未合并至主分支、未推送远端）
- **代码实现提交**（基于 `ddd0b664`）:
  1. `062fc15e` — `feat(term-size-c): add iOS viewport contracts, shared geometry owner, and simulator snapshot parity`
  2. `50c11435` — `feat(swiftterm-ios): implement viewport scaling, single-owner multitouch pan/pinch, scaled handles, and coherent reveal`
  3. `babfcae2` — `feat(ios): wire canonical viewport transform, TabView paging decoupling, and observer/zoom banners`
  4. `67b94084` — `test(term-size-c): add deterministic iOS viewport scaling, multitouch, reveal, and banner verification suites`
  5. （本结果报告与 Codex R1–R6 审查记录见随后的 `docs(refactor)` 提交）
- **Codex 只读对抗审查结论**: **R6 `Verdict: APPROVE` (`P0: 0 | P1: 0 | P2: 0`)**
- **受保护边界检查**:
  - `git diff 4eb30fc9..67b94084 --stat -- mesh/ Packages/SSHMonKit/ App/macOS/ Packages/SwiftTerm/Sources/SwiftTerm/Mac/` 返回 **空（0 修改）**。
  - `Packages/SwiftTerm/Sources/SwiftTerm/Apple/` 下唯一变更文件为协调者 `#44` 批准的 `TerminalRenderSurfaceMailbox.swift`（`+6/-4` 行，Simulator 路径在 `storage.withLock` 外派发 `onPresentedSnapshot`）。

---

## 1. 做了什么

### 1.1 契约、单源 iOS 几何所有者与 Simulator 快照回调对齐（Commit `062fc15e`）
- 新增无 UIKit 依赖的单源几何模块 `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift`：
  - `defaultMinReadableFontPointSize = 9.0 pt`（自动适配可读字号下限）、`minManualViewportFontPointSize = 5.0 pt`（捏合手动缩放下限）与 `normalizeManualViewportScale(_:fontPointSize:)`（在 `Cmd−`、Dynamic Type 或字体缩小时自动重钳，永不低于 `5.0 pt`）。
  - `anchoredPinch(...)`：围绕指尖锚点保持 `[0, maxPan]` 内网格点不变，边界外自动钳位，完全容纳时清零 `panOffset` 并左上角对齐。
  - `shouldYieldTwoFingerPanToPinch(pinchScale:)`：直接与闭区间 `[1.0 - 0.08, 1.0 + 0.08]`（`[0.92, 1.08]`）比较，消除 IEEE-754 `1.08 - 1.0` 舍入误判。
  - `shouldAllowOuterHorizontalPaging(...)` / `blocksOuterHorizontalPaging(...)`：双指平移或画布中段水平平移期间阻断外层 `TabView(.page)` 翻页，仅在到达水平边缘继续向外拖拽时放行。
  - `selectionHandleLayouts(startRect:endRect:)`：严格分离缩放后的视觉泪滴几何（`stemRect` 与缩放行高一致、按比例缩放 `knobRadius`）和 `>= 44×44 pt` Apple HIG 触控框（`touchFrame`）。
  - `hasLogicalInsertionAnchorMoved(from:to:)`（仅比较 `col`、`bufferRow`、`viewportRow`、`isPendingWrap`，忽略 `isCursorVisible` 瞬态隐藏）与 `panOffsetToRevealLogicalInsertionPoint(...)`（始终基于 `currentLayout` 与呈现行 `renderMode` 现算 `TerminalPresentedLineTransform.make(...)`，对高度收缩、宽度收缩、字体变更及 DECDWL/DECDHL 双宽行均保持单一代几何连贯且幂等）。
- 扩展 `MobileTerminalHostContracts.swift` 与 `MobileTerminalSessionContracts.swift`：新增 `authoritativeColumns`/`authoritativeRows`、`viewportTransform`、`minReadableFontPointSize`、`manualViewportScale`、`resetViewportZoom()`、`revealInsertionPointAfterAcceptedInput()`、`shouldAllowOuterHorizontalPaging(...)`、`blocksOuterHorizontalPaging` 与 6/6 iOS 宿主及会话驱动协议一致实现。
- 协调者 `#44` 批准修复 `TerminalRenderSurfaceMailbox.swift`：`handleNonScreenCompletion` 在 `storage.withLock` 内原子捕获 `(newlyPublished, box.onPresentedSnapshot)` 并在锁外调用 `observer?(published)`，使 iOS Simulator 与真机 `handleGPUPresented` 拥有一致的呈现快照回调语义。

### 1.2 SwiftTerm iOS 视图、单源多点触控状态机与交互（Commit `50c11435`）
- 新增 `MobileTerminalView+ViewportTransform.swift`，在 `MobileTerminalView` 上建立单源 `MultitouchViewportOwner`（`.none` / `.twoFingerPan` / `.pinch`）：
  - 可平移视口上 `|scale - 1| <= 0.08` 期间由双指平移独占 `panOffset`，捏合仅更新最后预接管质心 `pinchFallbackAnchorPoint`、不提前向桥接发送 `.began`/`.changed`/`.cancelled`（消除同帧双倍平移、消除回调顺序依赖、消除纯双指平移误触发手动缩放横幅或取消回弹）。
  - 跨越 `[0.92, 1.08]` 时由任一先到达识别器锁存 `.pinch` 直至双识别器均结束，捏合以最后消费质心发送合成 `.began` + `.changed` 实现 `0.0 pt` 质心平滑交接，并彻底抑制双指平移尾速惯性反弹；取消时精准恢复捏合前状态。
  - 非可平移视口或匹配尺寸的字体捏合路径立即声明 `.pinch`，保留零死区 `temporaryFontSizeOffset` 交互。
- 更新 `MobileTerminalView+SelectionAndSearch.swift`、`MobileTerminalView+ScrollPhysics.swift`、`MobileTerminalView+SearchAndText.swift`、`MobileTerminalView+TextInput.swift`、`MobileTerminalView+Accessibility.swift`：
  - 只读旁观者（`!isWritable || isHistoryOnly`）永不激活远端鼠标上报（`isRemoteMouseReportingActive == false`），拖拽始终本地平移/滚动；可写 TUI 开启鼠标上报时单指拖拽发送 SGR 鼠标按压/拖拽/释放，双指平移本地平移视口。
  - 纵向拖拽优先消耗 `panOffset.y`，剩余增量按 `1 / viewportTransform.scale` 换算后交给 scrollback 或可写备用屏方向键（携带 `revealCursor: false`，浏览不破坏水平平移）；选区边缘自动滚动同步支持水平自动平移；Reduce Motion 开启时禁用惯性衰减。
  - `UIGestureRecognizerDelegate.shouldBeRequiredToFailBy` 对祖先分页滚动视图的 pan 手势建立显式仲裁。
  - 键盘/IME/确认粘贴后通过单源 `requestInsertionPointRevealForUserInput` 执行即时 + 呈现后连贯光标揭示，手动平移/捏合/`resetViewportZoom()` 立即清除待决揭示。
  - VoiceOver 缓存键纳入 `viewportTransform`，平移/缩放后自动重建无障碍元素位置与可见行。

### 1.3 iOS 桥接、控制器、`TabView(.page)` 解耦与横幅 UI（Commit `babfcae2`）
- 新增 `MobileTerminalSessionCoreBridge+Viewport.swift`：集中管理 `reconcileCanonicalViewportTransform(...)`、`resetViewportZoom()`、`applyViewportTransformUpdate(...)`、`panToVerticalBottomIfNeeded()` 与捏合会话状态机（含 `.cancelled` 精确回滚与零远端 resize）。
- 单一光标揭示所有权：`TerminalSessionPlatformCallbacks.inputFollowRequested` 仅执行 `bridge.resetSubrowOffsetAtomically()`，不再混杂水平平移；单行可写粘贴（`handlePasteRequest`）与多行确认粘贴在 `.written` 确认后（`confirmPendingMultilinePaste`）显式调用 `revealInsertionPointAfterConfirmedInput()`。
- `MobileFullScreenTerminalView.swift` 接入 `.scrollDisabled(session.blocksOuterHorizontalPaging)`，与 `MobileTerminalView` UIKit 识别器失败依赖双重协作解耦 `TabView(.page)`。
- `TerminalSessionStatePresentation.swift`、`TerminalSessionStateControls.swift`、`TerminalSessionStateControls+FeedbackBars.swift`、`TerminalSessionPage.swift`：
  - 旁观者失配横幅展示 `"远端尺寸 \(cols)×\(rows)（由 \(holder) 控制）"` / `"远端尺寸 \(cols)×\(rows)（只读旁观）"` / `"远端尺寸 \(cols)×\(rows)（共享旁观）"` 并接线 `"接管控制"`（`performTakeoverAction()` → `requestControl()`）。
  - 受限可写横幅展示 `"实际尺寸 \(cols)×\(rows)"`（不展示接管按钮）。
  - 手动缩放开启时展示已接线的 `"适应屏幕"`（`performResetViewportZoomAction()` → `resetViewportZoom()`）。
  - 所有操作按钮满足 `>= 44×44 pt` 触控区；`compactWrappedLayout` 保证 iPhone 390pt 与 Split View 320pt 在 `xxLarge` 动态字体下零溢出，iPad 1210pt 高度 `<= 72 pt`。

### 1.4 确定性验证套（Commit `67b94084`）
- 新增 `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift`（SwiftTerm 侧全量无 UIKit 几何与跨布局回归：9pt/5pt 下限、锚点捏合、精确 `0.92`/`1.08` 边界、外层分页仲裁、泪滴 `>=44pt` 触控框与缩放茎高、宽度/高度收缩、字体增大、DECDWL 双宽行字体变更、逻辑光标移动忽略可见性）。
- 新增 `App/iOS/Testing/MobileTerminalViewportScalingTests.swift` 与 `MobileTerminalViewportScalingTests+UI.swift`（iPhone + iPad 模拟器端到端套）：
  - `TERM-size-C #1`: 9pt 自动缩放下限、`24×8` 小网格 1:1 左上角对齐零平移。
  - `TERM-size-C #2`: 5pt 手动缩放、锚点不变性、取消精准回滚、`Cmd−` 字体收缩保持 `>= 5.0 pt` 与零远端 resize、`resetFontSize`/`resetViewportZoom`。
  - `TERM-size-C #3`: 挂载真实 `UIWindow` 验证双识别器两种结束顺序零惯性反弹（`-600 pt/s`）、同帧双指平移+捏合在两种回调顺序下经由亚阈值移动 → 跨越阈值（`<= 0.5 pt` 质心零滑移）→ 取消回滚的逐位一致性、备用屏部分消耗 `panY` + 剩余方向键保留 `panX`、真实 `TabView(.page)` 挂载验证与祖先失败依赖。
  - `TERM-size-C #4`: 可写 TUI SGR 鼠标按压/拖拽/释放载荷、泪滴手柄 `>= 44×44 pt` + 缩放茎高、呈现前重复 IME 揭示幂等、IME `caretRect`/`firstRect`/`hitTest` UIKit 边界 `<= 1.0 pt` 一致性、VoiceOver 平移刷新、`hide -> present -> move+show -> present` 跨可见性揭示、预呈现 `780->390pt` 收缩即时揭示、以及基于 `@Observable` `FakeHostView.RevealTracker` 的门控多行粘贴精确计数 `0 -> 0 -> 0 -> 0 -> 0 -> 1 -> 1`（跨越未确认/在途挂起/拒绝/二次挂起/确认写入及后续两帧）。
  - `TERM-size-C #5`: 旁观者/匿名旁观/受限可写/手动缩放横幅文案、已接线接管与重置动作、iPad 1210pt `<= 72 pt` 与 390pt/320pt `xxLarge` 零溢出布局。
- 迁移全部 6/6 iOS 宿主遵从者与现有控制器/契约/恢复测试。

---

## 2. 删除与移除的旧实现 / 符号（含 0 命中证明）

- 删除 `MobileTerminalView.physicalPixels(for:)`（统一路由至 `presentedSnapshot?.mouseCoordinates(atViewPoint:)` -> `TerminalLayoutSnapshot.sgrPixelCoordinates` 单一实现）。
  - 验证：`grep -rn "physicalPixels" Packages/SwiftTerm/Sources/SwiftTerm/iOS/` → **0 命中**。
- 删除 `MobileTerminalView+SearchAndText.swift` 中以未缩放 `cellMetrics.heightPoints` 计算泪滴手柄高度的旧路径（改为 `MobileTerminalViewportGeometry.selectionHandleLayouts` 统一计算缩放视觉茎高与 `>= 44×44 pt` 触控区）。
  - 验证：`grep -rn "cellMetrics.heightPoints" Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SearchAndText.swift` → **0 命中**。
- 删除 `MobileTerminalView` 中单布尔补丁标志 `pinchClaimedActiveMultitouch`（替换为单源 `MultitouchViewportOwner` 枚举状态机，根除亚阈值双写与取消回弹）。
- 删除 `MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint` 中复用旧快照 `rowOriginYPixels` 的 `sameMetrics` 分支（改为无条件以 `currentLayout` + 呈现行 `renderMode` 构建 `TerminalPresentedLineTransform.make(...)`）。

---

## 3. 新增与扩展修改文件清单（含 `#44` 协调批准记录）

### 3.1 新增代码与测试文件（7 个，全部 `<= 500` 行）
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalViewportGeometry.swift`（347 行）
- `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+ViewportTransform.swift`（433 行）
- `Packages/SwiftTerm/Tests/SwiftTermTests/MobileTerminalViewportGeometryTests.swift`（449 行）
- `App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift`（280 行）
- `App/iOS/Terminal/TerminalSessionStateControls+FeedbackBars.swift`（102 行）
- `App/iOS/Testing/MobileTerminalViewportScalingTests.swift`（500 行）
- `App/iOS/Testing/MobileTerminalViewportScalingTests+UI.swift`（465 行）

### 3.2 协调者 `#44` 批准的扩展范围
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift`（`+6/-4` 行，Simulator 呈现快照回调锁外派发对齐）
- 5 个 `<= 500` 行同级拆分文件（见上）与 4 个既有 iOS 测试套件适配文件（`MobileIOSFeatureVerificationSuite.swift`、`MobileIOSFeatureVerificationSuite+SessionContractTests.swift`、`MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift`、`MobileTerminalSessionControllerTests.swift`）。
- 全部 30 个修改/新增 Swift 文件严格 `<= 500` 行（最大 `500` 行）。

---

## 4. `AGY-CODE-RULES.md` §2、锁安全与 Apple HIG 自检

### 4.1 架构与卫生自检
- **单源所有权**: 视口几何归属 `MobileTerminalViewportGeometry`，iOS 变换状态归属 `MobileTerminalSessionCoreBridge+Viewport`，双指平移/捏合仲裁归属 `MultitouchViewportOwner`，光标揭示与 `Core.inputFollowRequested` 彻底解耦。
- **零补丁 / 零测试特例**: 无 `objc_setAssociatedObject` / swizzling / `*ForTesting` 生产钩子 / 新旧双轨开关；新增 diff 中 0 处 `Task.yield()`、`Task.sleep`、`usleep`、`try?`、空 `catch`；`git diff 4eb30fc9..67b94084 --check` 0 告警。
- **锁纪律**: `TerminalRenderSurfaceMailbox.handleNonScreenCompletion` 仅在 `storage.withLock` 内读取状态并提前返回，将 `observer?(published)` 严格置于锁外调用；其余全部新增 iOS 逻辑运行于 `@MainActor` 或纯无状态值类型函数，无新增锁。

### 4.2 Apple HIG 五维自查（依据 `.agents/skills/apple-design/SKILL.md` 及已阅 `references/hig/{accessibility,buttons,color,designing-for-ios,gestures,layout,typography}.md`）
- **Accessibility**: 泪滴手柄触控框与横幅主/次动作按钮全部 `>= 44×44 pt`；`compactWrappedLayout` 在 `xxLarge` 动态字体与 320pt 分屏宽度下零裁切；Reduce Motion 禁用惯性滚屏/平移；VoiceOver 缓存键随 `viewportTransform` 实时失效更新。
- **Platform Conventions**: 遵循 iOS 原生手势优先级与直觉（双指平移 vs 捏合死区、边缘放行外层分页、取消回滚）。
- **Visual Craft / Layout**: 横幅采用语义颜色与系统间距，iPad 1210pt 高度 `<= 72 pt`，紧凑屏自动换行不拥挤。
- **Interaction**: 所有可见按钮均真实接线至后端动作（`unwired-hooks` 0 未接线）。
- **Copy**: 旁观者、匿名旁观、共享旁观、受限可写与适应屏幕文案简明一致。
- **结论**: **Critical: 0 / High: 0**。

---

## 5. Codex 只读对抗审查收敛记录（R1 → R6）

| 轮次 | 报告路径 | 结论 | P0 / P1 / P2 | 关键关闭项 |
| --- | --- | --- | --- | --- |
| R1 | `docs/refactor/dispatch/TERM-size-C-review1-codex.last.md` | `REQUEST_CHANGES` | `0 / 7 / 3` | 泪滴视觉茎高与 `>=44pt` 触控框分离；`Cmd−` 保持 `5.0pt` 手动下限；备用屏纵向先耗 `panY` 再发方向键；呈现前重复揭示幂等；挂载 `UIWindow` 双顺序零反弹测试；真实 `TabView(.page)` 测试；扩展横幅与 SGR 鼠标测试 |
| R2 | `docs/refactor/dispatch/TERM-size-C-review2-codex.last.md` | `REQUEST_CHANGES` | `0 / 4 / 2` | 解耦 `Core.inputFollowRequested`（确认粘贴仅 `.written` 后揭示一次）；备用屏单行粘贴直连揭示；备用屏滚屏方向键传 `revealCursor: false`；跨宽度/字体变化连贯揭示；协调者 `#44` 批准 mailbox Simulator 回调对齐与扩展清单 |
| R3 | `docs/refactor/dispatch/TERM-size-C-review3-codex.last.md` | `REQUEST_CHANGES` | `0 / 2 / 1` | 移除 `sameMetrics` 旧 `rowOriginYPixels` 复用，始终按 `currentLayout` + `renderMode` 重建行变换（修复高度收缩与 DECDWL 字体变化）；`hasLogicalInsertionAnchorMoved` 忽略 `isCursorVisible`（修复 `hide->present->move+show->present`）；新增门控粘贴 `@Observable` `revealInsertionPointCount` `0->0->0->0->0->1->1` 断言 |
| R4 | `docs/refactor/dispatch/TERM-size-C-review4-codex.last.md` | `REQUEST_CHANGES` | `0 / 1 / 0` | 引入单源 `MultitouchViewportOwner` 消除亚阈值同帧双指平移+捏合双倍位移与回调顺序依赖 |
| R5 | `docs/refactor/dispatch/TERM-size-C-review5-codex.last.md` | `REQUEST_CHANGES` | `0 / 1 / 1` | 亚阈值更新 `pinchFallbackAnchorPoint` 消除阈值交接 `8.5pt` 质心滑移（实测 `0.0 pt` 滑移）；闭区间 `[0.92, 1.08]` 端点直比消除 `1.08` 浮点误判 |
| **R6** | **`docs/refactor/dispatch/TERM-size-C-review6-codex.last.md`** | **`APPROVE`** | **`0 / 0 / 0`** | **全部 P0/P1/P2 清零，30/30 文件 `<= 500` 行，0 禁止目录改动** |

---

## 6. 提交后测试命令与完整输出摘要

- **命令**: `./scripts/test-all.sh --only standards,swift,ios`
- **Summary 路径**: `.build/test-all/20261226-011217-16414/summary.txt`
- **被测 HEAD**: `67b94084cec1c0b711d4054fd82d702f7b2323ce`
- **源码一致性**: **`一致`**（开始/结束源码范围未提交改动均为 `0 项`）
- **退出码**: **`0`**（所选 9 步全部 `PASS`，总耗时 `2m24s`，`失败用例: 0`；按协调者 `#36` 指令暂不执行全量 `direct`+`mas` 门禁，结论标记为 `PARTIAL`）

| 步骤 | 结果 | 耗时 | 摘要 |
| --- | --- | --- | --- |
| `apple-standards` | **PASS** | `0m07s` | `Localizable.xcstrings` 校验通过（macOS 2604 / iOS 846 键，0 缺失）；全仓库 Swift 源码 `<= 500` 行；纯 `@Observable` 与脱敏检查通过 |
| `data-isolation` | **PASS** | `0m01s` | 严格遵守 `TEST_RUNNER_AIRTTY_DATA_ROOT`，未触碰 `~/Library/Application Support/AirTTY` |
| `unwired-hooks` | **PASS** | `0m01s` | 151 扫描 / 139 已接线 / 12 白名单（覆盖 798 文件），0 未接线 UI 动作 |
| `go-file-size` | **PASS** | `0m00s` | Go 文件行数合规 |
| `swift-sshmonkit` | **PASS** | `1m18s` | **1,256 通过 / 0 失败 / 2 跳过**（含真实 `netd` 集成用例） |
| `swift-swiftterm` | **PASS** | `0m20s` | **312 通过 / 0 失败 / 7 跳过**（含 `MobileTerminalViewportGeometryTests`、`MobileTerminalHostContractsTests`、`MobileTerminalMetalHostTests`） |
| `ios-build` | **PASS** | `0m07s` | iOS App 与 Widget 完整编译通过 |
| `ios-tests` | **PASS** | `0m29s` | **179 通过 / 0 失败 / 0 跳过**（iPhone 17 Pro 89/89 + iPad Pro 11-inch M4 90/90，含全部 `TERM-size-C #1–#5`） |
| `required-tests` | **PASS** | `0m00s` | 本次选择范围内必跑真实进程用例通过 |

---

## 7. 未完成项 / 后续协调

- 完整双轨验收门禁（`./scripts/test-all.sh` 全量 `--track direct` 与 `--track mas`，含解锁屏幕后的 `macos-app` 全量测试与 Go 测试）已完成（见下节）。
- `TERM-size-A` + `TERM-size-B` + `TERM-size-C` 已合入 `refactor/p1-03`（合并提交 `d1864808`），未推送远端。

---

## Full Dual-Track Gate Evidence

在合入 `refactor/p1-03`（`d1864808`）前，于 `90cc14b30120d023c26ce52a3f724684f384c9f8`（完整 `TERM-size-A` + `TERM-size-B` + `TERM-size-C`）串行执行全量双轨门禁，均全新从当前源码构建 `netd-fixture`，未设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR`，源码一致性均为 `一致`：

- **`--track direct`（`./scripts/test-all.sh`）**: **PASS**（`14/14` 步骤 PASS，`9/9` direct 必跑真实进程用例 PASS，耗时 `8m43s`）— **5,779 通过 / 0 失败**（`go-test` 2,156/0、`go-race` 1,253/0、`swift-sshmonkit` 1,256/0、`swift-swiftterm` 312/0、`macos-app` 623/0、`ios-tests` 179/0）。
  - 归档摘要：`docs/refactor/phase-2-evidence/p2-08/gates/term-size-direct-20261226-080644-88944.summary.txt`
- **`--track mas`（`./scripts/test-all.sh --track mas`）**: **PASS**（`14/14` 步骤 PASS，`6/6` mas 必跑真实进程用例 PASS，耗时 `9m05s`）— **5,737 通过 / 0 失败**（`go-test` 2,156/0、`go-race` 1,253/0、`swift-sshmonkit` 1,256/0、`swift-swiftterm` 312/0、`macos-app` 581/0、`ios-tests` 179/0）。
  - 归档摘要：`docs/refactor/phase-2-evidence/p2-08/gates/term-size-mas-20261226-081601-8015.summary.txt`
