# P2-06A+B 合并返工交付报告

工作区：`/Users/y/data/ios/sshmon-wt/p2-06b`（未读取 `.git`、未运行 `git`）
模拟器：iPad Air 11-inch (M2) (`6A387E43-D49B-4E62-8676-5621EBED86DA`)、iPhone 16 (`7436860F-73B9-43C5-B03E-012154D958DA`)

## 0. 关键设计与取舍说明（AGY-CODE-RULES §0）

- **外观所有权（06B）**：`MobileAppModel` 提供无参生产入口 `convenience init()`（只创建一次 `TerminalAppearanceStore(defaults: .standard)`）与显式依赖入口 `init(autoBootstrap: Bool = false, terminalAppearanceStore: TerminalAppearanceStore)`（非可选必需参数，编译器直接阻止 Demo/Preview/测试遗漏注入）；`TerminalStore` 持有不可变 `public let appearanceStore` 并通过 `init(appearanceStore:...)` 注入，`wireSession(_:)` 用 `precondition(session.appearanceStore === appearanceStore)` 守住唯一所有权；`MobileTerminalSessionController` 持有不可变 `public let appearanceStore` 并在 `init` 中注册一次 Observation，删除动态重绑与观察代次。
- **右侧打开（06A B.1 二选一）**：采用**已在可见分屏中的叶不显示「置于右侧分屏」且 `openSessionInRightSplit` 拒绝**（而非位置交换）。理由：`TerminalStore.canOpenInRightSplit(_:)` 成为唯一所有者（不再由 `TerminalTabStrip` 重复判断 `sess.id != activeSession.id`），在 `[A, B]` 焦点 B 时 A/B 均不提供该动作，避免 3+ 叶模型树中交换语义模糊，也避免重建 split ID；后台标签 C 仍替换右侧叶并保持分屏比例。
- **单一环境同步与第一响应者所有者（06A B.2 + 06B #3）**：`MobileTerminalRepresentable` 改为轻量 SwiftUI `View` 包装私有 `TerminalHostViewRepresentable`，用单一 `.onChange(of: presentationEnvironment, initial: true)` 同步 `colorScheme`/`dynamicTypeSize`/`session.id`（删除 `TerminalSessionPage` 重复监听、`Coordinator`/`pendingSyncTask`/`applyTerminalViewThemeOnly`/`needsPresentationSync`）；`TerminalHostContainerView` 在 `didMoveToWindow()`/`attach(...)` 直接通知 `TerminalFirstResponderCoordinator.terminalHostDidMount(sessionID:)`，删除截图豁免、无条件异步 `becomeFirstResponder()`、`TerminalPaneResponderMountObserver` 与 `RunLoop.main.perform`。
- **A7 真实伴随操作（06A B.3）**：将 `MobileTerminalSessionController.start(resuming:source:)` 中解析 `ConnectionClient` 后的核心挂载逻辑拆为内部 `start(using service: any ConnectionService, resuming:source:)`（无运行时测试分支），让 A7-Ops 使用本地 `FakeConnectionService` 经真实 `AirTTYTerminalAttachment` + `MobileDiffReviewStore` + `MobileDiffTerminalBridge.deliver` 向指定终端 `s1` 的 `FakePTYHandle` 写入带 bracketed paste 封装的审查内容，并验证兄弟终端 `s2` 写入为 0 字节；同时验证监控伴随切主机重渲染与 SFTP 伴随导航栏标题随活动会话切换。

## 1. 改动文件清单（全部位于白名单内）

| 文件（相对 `App/iOS/`） | 改动摘要 |
| --- | --- |
| `Stores/TerminalStore+Appearance.swift` | 删除 `ObjectiveC` / 关联对象 / `MobileTerminalAppearanceAssembly` / `MobileIsolatedTerminalAppearanceStore` / 动态重绑 / 观察代次 / 重复同步辅助方法；新增 `TerminalAppearanceStore.makeIsolatedDefaults(suiteName:)`（失败抛错）与 `makeIsolated(suiteName:)`（失败 `preconditionFailure`），绝不回退 `UserDefaults()`；保留唯一 `syncPresentation(isDark:dynamicTypeSize:)` 与非可选 `appearanceStore` 读取 |
| `Stores/TerminalStore.swift` | 新增不可变 `public let appearanceStore` 与必需 `init(appearanceStore:...)`，4 处会话构造全部传入 `appearanceStore`；`wireSession` 改为 `precondition` 校验同源 store；删除 `resolvedWorkspaceLayout(for:)`，统一走 `displayedLayout`；`canOpenInRightSplit` / `openSessionInRightSplit` 对活动叶及已在分屏中的叶返回 `false` |
| `MobileAppModel.swift` | 删除 `isolatedTerminalAppearanceHandle` 与 `resolveStore`；改为 `convenience init()`（生产唯一 `.standard` store）与必需参数 `init(autoBootstrap: Bool = false, terminalAppearanceStore:)`，直接注入 `TerminalStore(appearanceStore:)` |
| `MobileTerminalSessionController.swift` | `appearanceStore` 改为非可选 `public let` 与必需构造参数，删除 `isolatedAppearanceHandle` / `appearanceObservationGeneration` / `bindAppearanceStore`；`adjustTerminalFontSize(by:)` 在显示未实际变化（封顶/触底）时保留 `temporaryFontSizeOffset`，边界触觉独立判断；拆分 `start(using:resuming:source:)` 供生产与本地夹具共用 |
| `MobileTerminalSessionController+BridgeAndPreview.swift` | `makePreviewSession` 保留签名并新增非可选默认隔离 `appearanceStore:` 参数，删除 `isolatedAppearanceHandle` |
| `Terminal/TerminalRepresentable.swift` | 删除 `Coordinator`、`pendingSyncTask`、`isFocusedSession`、`DebugLaunchOptions.isRouteSnapshot` 豁免、无条件 `DispatchQueue.main.async { becomeFirstResponder() }`；改为单一 `.onChange(of: presentationEnvironment, initial: true)` 同步外观，并在 `TerminalHostContainerView.didMoveToWindow()`/`attach` 直接通知 `TerminalFirstResponderCoordinator` |
| `Terminal/TerminalSessionPage.swift` | 删除重复的 `@Environment(\.colorScheme)` / `@Environment(\.dynamicTypeSize)` 与 4 处 `syncPresentation` 监听；透传 `responderCoordinator` 至 `MobileTerminalRepresentable`；HUD 自动隐藏改显式 `do/catch` 消除 `try?` |
| `Terminal/TerminalTabStrip.swift` | 「置于右侧分屏」条件统一委托给 `terminalStore.canOpenInRightSplit(sess.id)` |
| `Terminal/TerminalSplitWorkspaceView.swift` | 渲染直接消费 `terminalStore.displayedLayout`，用 `.onGeometryChange(for: CGSize.self)` 仅提交尺寸；删除 `TerminalPaneResponderMountObserver` 背景挂载，直接透传 `responderCoordinator` |
| `Terminal/MobileFullScreenTerminalView.swift` | 删除 `TerminalPaneResponderMountObserver` 与 `RunLoop.main.perform` 延迟重试；精简 `TerminalFirstResponderCoordinator`（`requestFocus` / `handleHandoff` / `terminalHostDidMount` / `cancel`），并在 `.onAppear` 统一请求初始焦点与交接 |
| `SSHMonIOSApp.swift` | 仅 Demo 分支创建一个共享隔离 `demoAppearanceStore`（suite `com.airtty.ios.demo.terminalAppearance`）注入 `MobileAppModel` 与 `s1/s2/s3` |
| `Terminal/TerminalPreviews.swift` | Preview 构造显式注入共享隔离 `TerminalAppearanceStore` |
| `Settings/MobileSettingsPreviews.swift` | Preview 构造显式注入隔离 `TerminalAppearanceStore` |
| `Alerts/AlertsInboxView.swift` | `#if DEBUG` Preview 构造显式注入隔离 `TerminalAppearanceStore` |
| `Fleet/HostDetail/FleetHostDetailView+Previews.swift` | Preview 构造显式注入隔离 `TerminalAppearanceStore` |
| `Fleet/List/FleetListView+Previews.swift` | Preview 构造显式注入隔离 `TerminalAppearanceStore` |
| `Testing/MobileIOSFeatureVerificationSuite.swift` | 迁移构造为显式注入隔离 `TerminalAppearanceStore`，注册 `runTerminalSplitAsyncChecks` |
| `Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift` | 迁移为显式隔离 store；补 A2 右侧打开反例、A5-Host 宿主不异步抢焦点回归、A7 监控/Diff/SFTP 实时宿主联动与 A7-Ops 真实 `FakeConnectionService` Diff 写入隔离验证、A8 改为临时缩放会话隔离断言（482 行） |
| `Testing/MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift` | 迁移为构造注入与 `registerSession(s)`；B1 增测 `UserDefaults.globalDomain` 抛错；B6 增测 AX5 上限与 9pt 下限缩放保留偏移及边界计数；B7 增测单一同步所有者同步主题+AX5 及快速切换；B8 增测 Demo 工作区共享隔离 store；消除全部 `try?` 与 `Task.sleep`，截图写入改抛错并校验文件非空（482 行） |

（`MobileSettingsView.swift` 与 `Settings/MobileSettingsDisplayTerminalCard.swift` 已直接读写 `model.terminalAppearanceStore`，无旧键/副本残留，未改动。）

## 2. 删除符号清单与零命中检查

环境无 `rg`（`which rg` 返回 `rg not found`），以下全部使用等价 `grep -rnE` 在 `App/iOS` 复核：

- **06B 返工删除符号（0 命中）**：`objc_setAssociatedObject`、`import ObjectiveC`、`productionStore`、`isPreviewProcess`、`XCODE_RUNNING_FOR_PREVIEWS`、`isolatedAppearanceHandle`、`isolatedTerminalAppearanceHandle`、`appearanceObservationGeneration`、`resolveStore`、`MobileTerminalAppearanceAssembly`、`MobileIsolatedTerminalAppearanceStore`、`TerminalStoreAppearanceHolder`、`TerminalStoreAppearanceAssociationKey`、`attachTerminalAppearanceStore`、`bindTerminalAppearance`、`bindAppearanceStore`、`applyTerminalViewThemeOnly`、`needsPresentationSync`、`pendingSyncTask`。
  ```sh
  grep -rnE 'objc_setAssociatedObject|ObjectiveC|productionStore|isPreviewProcess|XCODE_RUNNING_FOR_PREVIEWS|isolatedAppearanceHandle|isolatedTerminalAppearanceHandle|appearanceObservationGeneration|resolveStore|MobileTerminalAppearanceAssembly|MobileIsolatedTerminalAppearanceStore|TerminalStoreAppearanceHolder|TerminalStoreAppearanceAssociationKey|attachTerminalAppearanceStore|bindTerminalAppearance|bindAppearanceStore|applyTerminalViewThemeOnly|needsPresentationSync|pendingSyncTask' App/iOS
  # 输出：0 命中（exit 1）
  ```
- **06A 删除符号（0 命中）**：`SplitPaneFocus`、`secondarySessionID`、`focusedSplitPane`、`\bsplitFraction\b`、`stripFocusedSession`、`TerminalPaneResponderMountObserver`、`resolvedWorkspaceLayout`。
  ```sh
  grep -rnE 'SplitPaneFocus|secondarySessionID|focusedSplitPane|\bsplitFraction\b|stripFocusedSession|TerminalPaneResponderMountObserver|resolvedWorkspaceLayout' App/iOS
  # 输出：0 命中（exit 1）
  ```
- **06B 原卡旧字号符号（0 命中）**：
  ```sh
  grep -rnE 'MobileTerminalFontStore|ios\.terminal\.fontSize\.v1|onFontSizePersisted|applySharedFontSize' App/iOS
  # 输出：0 命中（exit 1）
  ```
- **保留符号核对说明**：
  ```sh
  grep -rnE 'autoBootstrap|airtty\.terminal\.|ios\.appearance\.mode\.v1|isRouteSnapshot|RunLoop\.main\.perform' App/iOS
  ```
  - `airtty.terminal.*`：0 命中（`App/iOS` 无直接读写共享终端偏好键）。
  - `RunLoop.main.perform`：0 命中（`MobileFullScreenTerminalView.swift` 延迟重试已彻底删除）。
  - `isRouteSnapshot`：`TerminalRepresentable.swift` 0 命中；仅保留 `SSHMonIOSApp.swift` 与 `MobileAppModel.swift` 原有截图轮询/连接抑制逻辑。
  - `autoBootstrap`：与外观所有权完全解耦，仅承担 `MobileAppModel.swift:103` 控制是否自动启动 `Task { await bootstrapSession() }`（网络/bridge 后台初始化）的原有职责。
  - `ios.appearance.mode.v1`：仅保留 `MobileAppModel.swift:36,82` 管理 App 全局外观模式（系统/浅色/深色）。

## 3. RED / GREEN 验证命令与结果摘要

### 3.1 RED（仅新增反例用例 + 最小测试合入编译迁移，未改生产代码）

- 构建命令：
  ```sh
  CONFIGURATION=Debug CODE_SIGNING_ALLOWED=NO \
    IOS_DESTINATION="platform=iOS Simulator,id=6A387E43-D49B-4E62-8676-5621EBED86DA" \
    bash scripts/build-ios.sh
  ```
- 运行命令（iPad Air 11-inch M2）：
  ```sh
  xcrun simctl launch --terminate-running-process --console \
    6A387E43-D49B-4E62-8676-5621EBED86DA com.airtty.ios \
    --run-ios-unit-tests --test-report=.../tmp/p2-06ab-red4-20261221.txt
  ```
- RED 结果：`PASSED=40 FAILED=6`（6 项反例全部按预期失败）：
  1. `P2-06A A2`：`Dual-pane right split initialization or already-visible guard failed`（`[s1, s2]` 焦点 `s2` 时 `canOpenInRightSplit(s1)` 为真且仅聚焦）。
  2. `P2-06A A5-Host`：`Old host async becomeFirstResponder stole focus from b back to a (aFR=true bFR=false)`（旧 `TerminalRepresentable` 异步抢焦点）。
  3. `P2-06A A7-Ops`：`Diff companion delivery to designated terminal failed (sent=0)`（旧 A7 未接真实本地夹具写入终端）。
  4. `P2-06A A8`：`P2-06-0 bindTerminalAppearance/adjustTerminalFontSize propagation regressed`（合并后旧跨会话传播断言冲突）。
  5. `P2-06B B6`：`Zooming at AX5 cap lost offset (0.0) or missed boundary feedback`（AX5 封顶再放大把 `+2.0` 偏移重算为 `0.0`）。
  6. `P2-06B B7`：`Split sync path: immediate=(dt:large, font:14.5, lum:0.9725) vs deferred=(dt:large, font:14.5)`（主题与动态字号分裂同步导致不同步）。

### 3.2 GREEN（全部修复完成后）

- 构建命令：
  ```sh
  CONFIGURATION=Debug CODE_SIGNING_ALLOWED=NO \
    IOS_DESTINATION="platform=iOS Simulator,id=6A387E43-D49B-4E62-8676-5621EBED86DA" \
    bash scripts/build-ios.sh
  # ** BUILD SUCCEEDED **
  ```
- **iPad Air 11-inch (M2)** (`6A387E43-D49B-4E62-8676-5621EBED86DA`)：
  - 报告：`.../A03DD944-9EF7-41D6-9799-5EE11BB7A193/tmp/p2-06ab-green-ipad-final.txt`
  - 摘要：`PASSED=46 FAILED=0`（`grep -Eq '^PASSED=[1-9][0-9]* FAILED=0$'` 退出码 0；8 张 B6 PNG 截图均非空落盘，39K–153K）。
- **iPhone 16** (`7436860F-73B9-43C5-B03E-012154D958DA`)：
  - 报告：`.../F54B6348-5880-4AF6-98B8-5525889BFDC5/tmp/p2-06ab-green-iphone-final.txt`
  - 摘要：`PASSED=46 FAILED=0`（`grep -Eq '^PASSED=[1-9][0-9]* FAILED=0$'` 退出码 0；8 张 B6 PNG 截图均非空落盘，72K–270K）。
- **门禁脚本**：
  - `bash scripts/check-unwired-hooks.sh` → `PASS: All non-allowlisted optional hooks are wired (141 scanned, 125 wired, 16 allowlisted across 693 files).`
  - `bash scripts/check-apple-standards.sh` → `PASS: All Apple development standard checks passed (with 19 advisory warning(s))!`（最大 App Swift 文件 496 行：`App/iOS/Stores/TerminalStore.swift`；全部 Swift 文件 ≤ 500 行；0 条强制错误；注：沙盒内未触碰 git，脚本第 6 步输出 `WARN: Not inside a git worktree`）。

## 4. AGY-CODE-RULES §2 自查（逐条核对无命中）

已对全部 19 个改动文件运行静态审计 `grep -rnE 'try\?|catch\s*\{\s*\}|Task\.yield|Task\.sleep|static\s+(let|var)|objc_|DispatchQueue\.main\.async|UserDefaults\(\)|isTesting|XCODE_RUNNING_FOR_PREVIEWS|reconcile|didSet'` 并逐行复核：

1. **绕过所有权**：无 `objc_setAssociatedObject` / `ObjectiveC` / 全局可变单例（`productionStore` 已删，仅余不可变常量如 `dividerThickness`/`defaultBaseFontSize`）/ 扩展偷挂状态 / 反射 / swizzle。
2. **豁免与特例**：无新增布尔特例参数或重入标志，无 `XCODE_RUNNING_FOR_PREVIEWS`/`isPreviewProcess`/`isTesting`，已删除 `TerminalRepresentable.swift` 中的 `isRouteSnapshot` 豁免，无为测试开的生产分支（`start(using:)` 与 `deliverInput` 同属生产/测试共用依赖注入）。
3. **事后对账**：无 `didSet` 对账/自我回退或 `reconcile...()`；`TerminalSplitWorkspaceView` 直接消费 `terminalStore.displayedLayout`，消除视图几何副本。
4. **可选依赖 + 回退**：`MobileAppModel(autoBootstrap:terminalAppearanceStore:)`、`TerminalStore(appearanceStore:)`、`MobileTerminalSessionController(..., appearanceStore:)` 均为非可选必需依赖；`makeIsolatedDefaults` 失败抛错、`makeIsolated` 失败 `preconditionFailure`，无 `UserDefaults()` 或 `?? defaultBaseFontSize` 回退；无新旧路径并存。
5. **吞错**：改动代码与测试中零 `try?`、零空 `catch`（`TerminalSessionPage` HUD 定时取消改显式 `do/catch`；`TerminalAppearanceTests` 截图创建目录/编码/写盘/非空校验全部抛错）。
6. **暂态拼凑**：无多游标/等待态拼凑；`TerminalFirstResponderCoordinator` 仅在目标视图尚未入窗时持有一个 `weak pendingSession`，入窗时于 `TerminalHostContainerView.didMoveToWindow()` 一次校验并交接。
7. **测试补丁**：`+TerminalSplitTests.swift` 与 `+TerminalAppearanceTests.swift` 中零 `Task.yield()`、零 `Task.sleep()`（异步连接就绪使用 `withObservationTracking` 事件等待；`A5-Host` 的 `DispatchQueue.main.async` 仅作为验证宿主不异步抢焦点的队列排空屏障）；所有断言均面向用户可见行为与真实传输字节。

## 5. 质询与未完成项

- **`TerminalSplitTree.replaceLeaf` 原生接口**：按任务卡说明，`Packages/**` 不在本轮修改范围内，由 Claude 另行处理以消除满树替换时 split ID 重建。
- **06C 待接能力（沿用 06B 冻结边界）**：SwiftTerm 外接键盘 `⌘0` 硬编码 13 pt 重置事件、独立终端调色板渲染、历史行数与 `scrollToBottomOnInput` 留待 06C 接入。
- **验收边界**：本轮仅完成两台 iOS 模拟器（iPad Air 11-inch M2 / iPhone 16）内置验证套件、零假按钮检查与 Apple 规范检查；未在真机执行，未运行全量 `scripts/test-all.sh`，不宣称阶段全量门禁 PASS。


---

## fix2（P2-06A+B 复审微修交付报告）

工作区：`/Users/y/data/ios/sshmon-wt/p2-06b`（未读取 `.git`、未运行 `git`）
模拟器：iPad Air 11-inch (M2) (`6A387E43-D49B-4E62-8676-5621EBED86DA`)、iPhone 16 (`7436860F-73B9-43C5-B03E-012154D958DA`)

### 0. 设计取舍说明（AGY-CODE-RULES §0）

- **第一响应者唯一入口收拢**：除卡中点名的搜索栏关闭（`TerminalSessionPage.swift` → `responderCoordinator.activate(_:)`）与键盘显隐（`TerminalTabStrip.swift` → `responderCoordinator.toggleKeyboard()`）外，同步将 `MobileFullScreenTerminalView.onDismissCover` 的直接 `resignFirstResponder()` 收拢进 `TerminalFirstResponderCoordinator.resignAndCancel()`，确保终端区与 Store 内所有 `becomeFirstResponder()` / `resignFirstResponder()` 调用严格仅存于协调器内部。
- **隔离外观域收敛**：将 `UserDefaults(suiteName:)` + `removePersistentDomain(forName:)` 收敛至唯一 throwing 实现 `TerminalAppearanceStore.makeIsolatedDefaults(suiteName:) throws -> UserDefaults`，删除 `makeIsolated` 中重复的域创建实现；保留 `#if DEBUG` 便利入口 `makeIsolated(suiteName:)` 委托调用 `try makeIsolatedDefaults(suiteName:)` 并以显式 `do/catch { preconditionFailure(...) }` 处理失败（零 `try?`）。优势：避免在 7 个 Preview/Demo 文件复制 `do/catch`，且兼容白名单外 `MobileIOSFeatureVerificationSuite.swift:334,343` 的既有 `.makeIsolated()` 调用；06 自身测试（`+TerminalSplitTests.swift` 与 `+TerminalAppearanceTests.swift`）全部直调 `try makeIsolatedDefaults`。

### 1. 改动文件清单（全部位于白名单内，单文件均 ≤ 496 行）

| 文件（相对 `App/iOS/`） | 行数 | 改动摘要 |
| --- | --- | --- |
| `Terminal/MobileFullScreenTerminalView.swift` | 203 | `TerminalFirstResponderCoordinator` 新增 `activate(_:)`、`toggleKeyboard()`、`resignAndCancel()`，并在 `claimOrDeferFocus` 跳过已为第一响应者的冗余调用；`MobileFullScreenTerminalView` 向 `TerminalTopStrip` 传入 `responderCoordinator`，`onDismissCover` 改为调用 `responderCoordinator.resignAndCancel()` |
| `Terminal/TerminalSessionPage.swift` | 388 | `responderCoordinator` 改为必需非可选 `let`；删除搜索栏关闭处的直接 `becomeFirstResponder()`，通过 `TerminalSessionPage.closeSearch(for:responderCoordinator:)` 统一委托 `responderCoordinator.activate(session)` |
| `Terminal/TerminalRepresentable.swift` | 91 | `MobileTerminalRepresentable`、`TerminalHostViewRepresentable` 及 `TerminalHostContainerView.attach` 的 `responderCoordinator` 均改为必需非可选（容器内部弱引用 `private weak var responderCoordinator` 保持可选） |
| `Terminal/TerminalTabStrip.swift` | 413 | `TerminalTopStrip` 接收必需 `let responderCoordinator`；软键盘显隐菜单按钮改调 `responderCoordinator.toggleKeyboard()`（仅作用于 `activeSession`） |
| `Stores/TerminalStore.swift` | 496 | `wireSession(_:)` 访问级别由 `public` 收紧为 `private` |
| `Stores/TerminalStore+Appearance.swift` | 273 | 删除 `makeIsolated` 中重复的 `UserDefaults(suiteName:)` + `removePersistentDomain` 逻辑，收敛到单一 throwing `makeIsolatedDefaults(suiteName:) throws -> UserDefaults`；`#if DEBUG makeIsolated` 仅作委托便利入口并显式 `do/catch { preconditionFailure(...) }` |
| `Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift` | 485 | 新增 `P2-06A A5-SearchClose`（关闭非活动窗格搜索栏焦点/响应者/真实输入三者一致 + `toggleKeyboard` 校验）；`waitUntilConnected` 增加超时（`Duration`）与 `.exited` 终止态处理并补负例断言；`A5-Host` 显式构造 `TerminalFirstResponderCoordinator`；隔离域构造迁移为直调 `try makeIsolatedDefaults` |
| `Testing/MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift` | 485 | `B3` / `B6` / `B7` 显式构造 `TerminalFirstResponderCoordinator` 并传入 `TerminalSessionPage` 与 `MobileTerminalRepresentable` |

（`Terminal/TerminalSplitWorkspaceView.swift` 已在上一轮将 `responderCoordinator` 设为必需非可选并透传至 `TerminalSessionPage`，本轮无需改动。）

### 2. 删除符号 / 旧路径与静态不变量检查

环境无 `rg`（`which rg` 不可用），使用等价 `grep -rnE` 复核：

- **删除的公开/可选入口与绕过路径（0 命中）**：
  - `public func wireSession`
  - `responderCoordinator: TerminalFirstResponderCoordinator? = nil`
  - `TerminalSessionPage` / `TerminalTabStrip` / `MobileFullScreenTerminalView` 视图体内的直接 `becomeFirstResponder()` / `resignFirstResponder()`
  - `TerminalStore+Appearance.swift` 中 `makeIsolated` 内重复的 `UserDefaults(suiteName:)` + `removePersistentDomain(forName:)` 实现
  ```sh
  grep -rnE 'public func wireSession|responderCoordinator:\s*TerminalFirstResponderCoordinator\?\s*=\s*nil' App/iOS
  # 输出：0 命中（exit 1）
  ```
- **第一响应者唯一所有者不变量（仅命中 `TerminalFirstResponderCoordinator` 第 8–77 行）**：
  ```sh
  grep -rnE 'becomeFirstResponder\(\)|resignFirstResponder\(\)' App/iOS/Terminal App/iOS/Stores
  # App/iOS/Terminal/MobileFullScreenTerminalView.swift:32:            _ = active.terminalView.resignFirstResponder()
  # App/iOS/Terminal/MobileFullScreenTerminalView.swift:56:        _ = target.terminalView.becomeFirstResponder()
  # App/iOS/Terminal/MobileFullScreenTerminalView.swift:61:        _ = store?.activeSession?.terminalView.resignFirstResponder()
  # App/iOS/Terminal/MobileFullScreenTerminalView.swift:72:                _ = session.terminalView.becomeFirstResponder()
  ```
- **单一隔离外观域创建实现（仅 1 命中，在 `makeIsolatedDefaults` 内）**：
  ```sh
  grep -rn 'UserDefaults(suiteName:' App/iOS/Stores/TerminalStore+Appearance.swift
  # App/iOS/Stores/TerminalStore+Appearance.swift:16:        guard let defaults = UserDefaults(suiteName: suiteName) else {
  ```

### 3. RED / GREEN 验证命令与结果摘要

#### 3.1 RED（保留旧关闭逻辑 `_ = session.terminalView.becomeFirstResponder()`，未修协调器）

- 构建命令：
  ```sh
  CONFIGURATION=Debug CODE_SIGNING_ALLOWED=NO \
    IOS_DESTINATION="platform=iOS Simulator,id=6A387E43-D49B-4E62-8676-5621EBED86DA" \
    bash scripts/build-ios.sh
  ```
- 运行命令（iPad Air 11-inch M2）：
  ```sh
  xcrun simctl launch --terminate-running-process --console \
    6A387E43-D49B-4E62-8676-5621EBED86DA com.airtty.ios \
    --run-ios-unit-tests --test-report=.../tmp/p2-06ab-fix2-red.txt
  ```
- RED 结果：`PASSED=46 FAILED=1`（按预期复现 P0 错投）：
  - `[IOS-TEST FAIL] P2-06A A5-SearchClose: Closing inactive pane search bar unifies activeSession, first responder, and real input target: Search close diverged: active=pane-b frIsS1=true frIsS2=false spy1="after_search_close\n" spy2=""`

#### 3.2 GREEN（全部 6 项修复完成后）

- 构建命令：
  ```sh
  CONFIGURATION=Debug CODE_SIGNING_ALLOWED=NO \
    IOS_DESTINATION="platform=iOS Simulator,id=6A387E43-D49B-4E62-8676-5621EBED86DA" \
    bash scripts/build-ios.sh
  # ** BUILD SUCCEEDED **（本次修改文件 0 条编译器警告）
  ```
- **iPad Air 11-inch (M2)** (`6A387E43-D49B-4E62-8676-5621EBED86DA`)：
  - 报告：`/Users/y/Library/Developer/CoreSimulator/Devices/6A387E43-D49B-4E62-8676-5621EBED86DA/data/Containers/Data/Application/45F69726-3518-4071-A271-FF3A93C30627/tmp/p2-06ab-fix2-green-ipad.txt`
  - 摘要：`PASSED=47 FAILED=0`（`A5-SearchClose`、`A5-Host`、`A7-Ops` 含 `waitUntilConnected` 退出/超时负例、B1–B8 全绿）
- **iPhone 16** (`7436860F-73B9-43C5-B03E-012154D958DA`)：
  - 报告：`/Users/y/Library/Developer/CoreSimulator/Devices/7436860F-73B9-43C5-B03E-012154D958DA/data/Containers/Data/Application/6C1300FE-662B-4E9E-A9A6-7E7DA3464646/tmp/p2-06ab-fix2-green-iphone.txt`
  - 摘要：`PASSED=47 FAILED=0`
- **门禁脚本**：
  - `bash scripts/check-unwired-hooks.sh` → `PASS: All non-allowlisted optional hooks are wired (141 scanned, 125 wired, 16 allowlisted across 693 files).`
  - `bash scripts/check-apple-standards.sh` → `PASS: All Apple development standard checks passed (with 19 advisory warning(s))!`（最大 App Swift 文件 496 行：`App/iOS/Stores/TerminalStore.swift`，0 条硬失败；沙盒内未触碰 git，步骤 6 跳过 tracked 扫描）

### 4. AGY-CODE-RULES §2 自查（逐条核对无命中）

已对本轮全部 8 个改动文件运行：
`grep -rnE 'try\?|catch\s*\{\s*\}|Task\.yield|Task\.sleep|static\s+(let|var)|objc_|DispatchQueue\.main\.async|UserDefaults\(\)|isTesting|XCODE_RUNNING_FOR_PREVIEWS|reconcile|didSet'` 并逐条复核：

1. **绕过所有权**：无关联对象、无全局可变单例/注册表、无扩展偷挂状态、无反射/swizzle（命中的 `static let/var` 仅为 `defaultMaxTerminalLeaves` 计算属性与字号上下限常量）。
2. **豁免与特例**：无新增布尔标志或重入标记，无环境变量/进程类型分支，无为测试开的生产分支（`TerminalSessionPage.closeSearch` 为 `TerminalSearchBar(onClose:)` 的唯一生产实现）。
3. **事后对账**：无 `didSet` 监听或 `reconcile...()`；第一响应者与树焦点由 `TerminalFirstResponderCoordinator` 单一路径同步推进。
4. **可选依赖 + 回退**：`TerminalSessionPage`、`MobileTerminalRepresentable`、`TerminalTopStrip` 的 `responderCoordinator` 均为非可选必需参数；隔离域创建无 `UserDefaults()` 回退，无新旧路径并存。
5. **吞错**：本轮改动与测试中零 `try?`、零空 `catch`（`+TerminalSplitTests.swift` 中对 `waitUntilConnected` 的负例断言为带条件过滤的 `catch let err as TestFailure where err.description.contains(...)`，其余错误均原样抛出）。
6. **暂态拼凑**：未引入任何新游标或中间等待态。
7. **测试补丁**：测试中零 `Task.yield()`、零 `Task.sleep()`（`TerminalSessionPage.swift:228` 为既有 800ms 字体 HUD 自动消失定时器；`waitUntilConnected` 使用 `withObservationTracking` + `DispatchWorkItem` 截止超时；`A5-Host` 的 `DispatchQueue.main.async` 为既有主队列排空屏障）；所有断言验证用户可见状态与真实传输字节。

### 5. 质询与未完成项

- **白名单外调用点提示**：`App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:334,343`（不在 fix2 文件白名单内）仍调用 `TerminalAppearanceStore.makeIsolated()`。当前 `#if DEBUG makeIsolated` 已收敛为直调单一 throwing `makeIsolatedDefaults` 并显式 `preconditionFailure` 的薄便利入口；若 Claude 希望连 `#if DEBUG makeIsolated` 也彻底移除，请扩大白名单以同步迁移上述两行及 Preview/Demo 调用处。
- **验收边界**：本轮仅执行双模拟器内置验证套件、静态不变量检查、`check-unwired-hooks.sh` 与 `check-apple-standards.sh`；未执行真机验证或全量 `scripts/test-all.sh`。
