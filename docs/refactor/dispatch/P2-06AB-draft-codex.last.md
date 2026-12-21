# P2-06A / P2-06B 并行派发方案

**结论：两卡可以并行，但建议 Claude 先做一次极小的公共基线整理。** 当前主仓库有两处直接的跨卡编译依赖，单纯划分文件所有权无法保证两张卡分别完成删除、独立编译和独立验收。

已按当前主仓库源码核对。全程只读，未运行 git，未修改文件，未执行构建或测试。

## 一、文件归属与最小串行点

### 1.1 必须先解决的两个交叉引用

| 文件 | 当前代码 | 冲突 |
|---|---|---|
| `App/iOS/Stores/TerminalStore.swift:289–294` | `wireSession` 安装 `onFontSizePersisted`，遍历其他会话调用 `applySharedFontSize` | A 必须重写分屏与广播逻辑，B 必须删除字号广播及两个符号 |
| `App/iOS/Terminal/TerminalTabStrip.swift:198–208` | 放大、缩小直接调用终端视图，重置引用 `MobileTerminalFontStore.defaultSize` | A 必须迁移分屏菜单与右侧打开操作，B 必须删除旧字号 Store 并改变重置语义 |

如果两文件都归 A，B 单独删除旧符号后无法编译。如果都归 B，A 无法完整迁移分屏调用方。

### 1.2 推荐的最小串行点

由 Claude 在 `refactor/p1-03` 公共基线上完成以下**纯职责提取**，再让两个 worktree 使用同一整理后的基线。已有 worktree 由 Claude 负责同步，agy 不操作 git。

| 公共整理 | 具体操作 |
|---|---|
| 会话外观绑定 | 新建 `App/iOS/Stores/TerminalStore+Appearance.swift`，将 `wireSession` 中完整的字号广播安装代码原样移入 `bindTerminalAppearance(to:)`。原位置只调用该方法。 |
| 会话缩放操作 | 在 `MobileTerminalSessionController+BridgeAndPreview.swift` 提取 `adjustTerminalFontSize(by:)`、`resetTerminalFontSize()`，暂按现有行为实现。`TerminalTabStrip.swift` 的三个字号按钮只调用这两个方法。 |

这三个方法是最终职责边界。06B 直接替换其内部实现，保留真实的外观绑定与会话缩放职责，不保留旧偏好兼容层。

公共整理不改变行为，不提前实现任一卡，不修改冻结契约。整理后构建一次，确认两个 worktree 都具备这三个入口。

**这是唯一需要串行的代码准备工作。** 之后 06A、06B 可完全并行，两个方向均可先合入。

### 1.3 最终文件唯一归属

以下生产和测试路径均相对 `App/iOS/`。标有 ★ 的是需要特别处理的潜在重叠文件。

| 文件 | 唯一归属 | 另一卡处理方式 |
|---|---|---|
| ★ `Stores/TerminalStore.swift` | **06A** | B 只读，使用已提取的外观绑定入口 |
| `Stores/TerminalStore+Appearance.swift` | **06B** | A 保留调用，不改实现 |
| ★ `Terminal/TerminalTabStrip.swift` | **06A** | B 通过公共基线的控制器缩放方法接入 |
| ★ `Terminal/TerminalSplitWorkspaceView.swift` | **06A** | B 不在分屏视图传播外观，沿用每个会话自身的外观绑定 |
| `Terminal/MobileFullScreenTerminalView.swift` | **06A** | B 保留现有字号 HUD 参数 |
| `Lifecycle/MobileLifecycleCoordinator.swift` | **06A** | 仅迁移可见会话判断，不改通知策略 |
| ★ `SSHMonIOSApp.swift` | **06A** | 仅改 Demo 分屏初始化。B 在 `MobileAppModel` 和控制器侧装配外观，沿用现有 Demo 入口 |
| ★ `MobileAppModel.swift` | **06B** | A 保留 `selectedSessionID` 的计算属性入口，深链继续使用该入口 |
| ★ `MobileTerminalSessionController.swift` | **06B** | A 使用现有 `id`、`terminalView`、快捷键和广播回调，不修改控制器 |
| ★ `MobileTerminalSessionController+BridgeAndPreview.swift` | **06B** | A 保留现有 Preview 工厂调用与输入回调 |
| ★ `Terminal/TerminalSessionPage.swift` | **06B** | A 沿用 `isActive`、`onFocusRequested`，B 只处理字号 HUD 和边界反馈 |
| ★ `Terminal/TerminalRepresentable.swift` | **06B** | A 沿用 `isFocusedSession`，B 保留宿主、挂载及第一响应者职责 |
| `MobileSettingsView.swift` | **06B** | A 只读 |
| `Settings/MobileSettingsDisplayTerminalCard.swift` | **06B** | A 只读 |
| ★ `Testing/MobileIOSFeatureVerificationSuite.swift` | **06B** | 更新现有第 7 项的旧字号断言，注册 B 测试。A 不动 `runAll()` |
| `Testing/MobileIOSFeatureVerificationSuite+ProtocolTests.swift` | **06A** | 在已有 `runProtocolAndLifecycleChecks` 注册 A 测试 |
| `Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift`（新增） | **06A** | 独立分屏行为测试 |
| `Testing/MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift`（新增） | **06B** | 独立外观行为测试 |

另有以下文件两卡均只读。

| 文件 | 处理方式 |
|---|---|
| `Cockpit/TerminalSplitCompanionPanes.swift` | 现有监控、Diff、SFTP 伴随内容继续接受真实会话 |
| `Terminal/TerminalPreviews.swift` | 现有会话数组和选中 ID 初始化继续可用 |
| `Terminal/TerminalWorkspaceView.swift`、`Cockpit/CockpitTerminalsView.swift`、`Cockpit/CockpitInboxView.swift`、`Cockpit/MobileAppModel+Cockpit.swift` | 保留统一的会话选择入口，A 在所有者处改变实现 |
| `Fleet/List/FleetOpsSummaryCard.swift`、`Fleet/List/FleetSearchTabView.swift`、`Orchestration/CockpitAIOpsDetailSheet.swift` | 同上 |
| `Settings/MobileSettingsAppearancePill.swift` | 现有 App 级系统/浅色/深色切换仍归 `MobileAppModel.appearanceMode` |
| `SSHMon.xcodeproj/project.pbxproj` | `App/iOS` 使用 `PBXFileSystemSynchronizedRootGroup`，新增 Swift 文件自动纳入，无须编辑工程 |
| `App/Tests/SSHMonAppTests/**` | 当前是 macOS 测试目标，iOS 使用 App 内 Debug 验证套件 |

### 1.4 需要写进卡里的四项裁定

1. **iPad 上限 8，iPhone 上限 2。** 契约 §13.9.3 和用户裁定 E 优先于早期方案 §4.2 的推荐。06A 完成模型迁移及现有交互，多窗格新增交互仍受原型审批约束。
2. **iOS 基础字号 11–22 pt。** Store 本身接受 10–22 pt，由 iOS 平台限定下限。SwiftTerm 当前视图的物理字号范围仍为 9–24 pt，不能借本卡修改。
3. **冻结 Store 的实际版本存在差异。** 当前主仓库 `TerminalAppearanceStore.swift` 尚未出现 `scrollToBottomOnInput`，`ACTIVE.md` 显示 2b-2 B 段在独立 worktree。06B 将该字段视为 B1 所有，不补字段、不直接引用未合入的 API、不另存偏好。
4. **当前 SwiftTerm 外接键盘 ⌘0 硬编码 13 pt。** `MobileTerminalView+HardwareKeyboard.swift:35,91` 在 `Packages/**` 内。06B 能完成菜单重置及手势临时缩放，但无法在冻结边界内可靠区分 ⌘0 与普通缩放至 13 pt。该项记录给 06C，禁止猜测事件来源。

---

# 二、06A 卡全文

## P2-06A · iOS 终端分屏统一到 TerminalSplitTree

你是 AirTTY 重构执行代理 agy。只在 `/Users/y/data/ios/sshmon-wt/p2-06a` 工作，主仓库及其他 worktree 只读。与 06B 并行，文件严格独占。

### 0. 唯一目标

将 iOS 现有终端分屏布局、叶子、焦点、比例、增删、选择及广播目标统一到 `SSHMonCore.TerminalSplitTree`，删除独立终端分屏模型。保留 iPad 伴随模式、现有页面及会话生命周期。

本卡不接入 `TerminalSessionCore`，不切换渲染器，不实现存档恢复。

### 1. 先读

- `GEMINI.md`、`docs/refactor/PLAN.md` 执行总则、阶段 2、§5。
- `docs/refactor/TASKS.md`、`docs/refactor/cards/ACTIVE.md`。
- `docs/refactor/cards/P2-00-interface.md` §7、§10、用户裁定 E、§13.9.3。
- `docs/refactor/dispatch/P2-0506-plan-codex.last.md` §1.2、§2.3、§2.4、§3、§4.2-E。
- `docs/refactor/dispatch/P2-05A-agy.md` 的树操作与删除要求。
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift` 及对应 `TerminalSplitTreeTests.swift`。
- `.claude/skills/apple-design/SKILL.md`。

前置为 P2-02a、P2-09 已释放文件、Claude 已完成公共基线整理。确认 `wireSession` 已调用 `bindTerminalAppearance(to:)`，字号菜单已调用控制器缩放方法。缺少时写质询，停止依赖该基线的修改。

### 2. 范围

共享树拥有终端叶子、布局、比例和焦点。平台拥有会话对象、UUID 映射、伴随内容、窗口宽度、第一响应者、广播开关及生命周期。

iPad 每树最多 8 个终端叶子，iPhone 最多 2 个。保留现有双终端和伴随操作。新增多窗格入口、窄窗口新交互、Stage Manager 与外接键盘新增交互须先获原型审批，未批准时只完成模型能力和现有交互迁移。

保留监控 + 终端、Diff + 终端、SFTP + 终端。伴随内容不占终端叶子，不伪造 UUID。

### 3. 允许修改

以下路径相对 `App/iOS/`，仅限列明职责。

- `Stores/TerminalStore.swift`，分屏、选择、关闭、广播、现有创建与重新附着后的布局登记。
- `Terminal/TerminalSplitWorkspaceView.swift`，树布局、拖动、焦点、伴随组合。
- `Terminal/MobileFullScreenTerminalView.swift`，活动会话、标签选择、尺寸变化、已有第一响应者交接。
- `Terminal/TerminalTabStrip.swift`，仅分屏菜单、右侧打开、广播与选中状态。
- `Lifecycle/MobileLifecycleCoordinator.swift`，仅 `notifySessionEventIfNeeded` 的实际可见会话判断。
- `SSHMonIOSApp.swift`，仅 `terminal-split` Demo 现有会话初始化。
- `Testing/MobileIOSFeatureVerificationSuite+ProtocolTests.swift`，仅注册分屏验证。
- 新增 `Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift`。
- 本卡证据与报告 `docs/refactor/phase-2-evidence/p2-06a.md` 及 `p2-06a/`。

**禁止**修改其他文件，尤其 `mesh/**`、`Packages/**`、`project.pbxproj`、06B 全部文件、控制器及其扩展、`TerminalSessionPage.swift`、`TerminalRepresentable.swift`、`MobileAppModel.swift`、验证套件主文件。禁止改连接、认证、凭据、渲染、存档、外观、设置及新增页面。

### 4. 实现要求

1. `TerminalStore` 持有唯一可选 `TerminalSplitTree`。无会话时无树，首次展示使用真实 `session.id` 初始化。会话集合继续持有控制器，树只存 UUID。
2. `selectedSessionID` 保留既有读写入口，改为统一选择语义的计算属性。外部深链、Cockpit、Fleet、搜索、预览、快捷键走同一选择逻辑，禁止再存一份焦点。
3. 已在树中的目标直接 `focus`。选择其他标签时按既有目标窗格语义替换，保留其他可见会话及合理比例。不得把全部后台标签自动铺进树。
4. 新开、复用、重复分屏、右侧打开、重新附着和关闭均从所有者更新树。先检查容量及重复 ID，再创建会话，拒绝分屏不得额外启动连接。
5. 使用 `split`、`remove`、`focus`、`setRatio`、`leaves`、`neighbor` 和 `equalize` 对应共享操作。无冻结替换 API 时仅用公开树操作完成组合，禁止复制树算法。
6. 横向表示左右，纵向表示上下。按节点递归布局，终端分隔条按 split ID 更新比例，双击只复位该条至 0.5。树负责 0.1–0.9 限制，平台可按实际可用尺寸保护最小显示空间。
7. 关闭叶子后采用共享树的焦点结果，关闭最后可见叶时从剩余真实标签恢复展示，全部关闭时退出工作区。关闭明确 ID 不得因焦点变化误关其他会话。
8. 伴随内容作为平台组合状态，伴随比例可独立保存。切换伴随、单屏、双屏及紧凑宽度不得丢会话、重复挂载同一终端视图或遗留隐藏广播目标。
9. 广播只向当前实际展示的不同终端叶子发送，每目标一次，不回发来源。保留只读限制，离开有效广播布局立即停用。通知抑制只依据前台实际可见会话。
10. `TerminalSessionPage` 继续接收 `isActive`、`onFocusRequested`。标签、活动标题、快捷键、焦点描边和第一响应者应指向同一真实会话。
11. 保留公共基线的外观绑定与缩放调用。不得在 `TerminalStore` 添加任何外观传播、字号持久化或新外观状态。

### 5. 必须删除

- `TerminalStore.SplitPaneFocus`、`secondarySessionID`、`focusedSplitPane`、终端布局的独立 `splitFraction`。
- `primarySession` / `secondarySession` 的主副槽位推断及任意候补算法。
- 独立可写 `splitMode` 中记录终端单屏、双屏拓扑的状态。原 `SplitWorkspaceMode` 如保留仅作菜单展示或派生值，伴随模式可独立表达。
- `MobileFullScreenTerminalView.stripFocusedSession` 的主副分支和 `selectionBinding` 内的随机 UUID 兜底。
- `TerminalSplitWorkspaceView` 固定主副终端布局、所有直接主副槽位赋值及双元素广播目标数组。

保留 `duplicateSessionIntoSplit`、`toggleSplitModeOnRegularWidth` 等真实用户操作的语义，内部统一走树。不得用同义字段复刻旧模型。

### 6. 执行纪律

agy 不拆卡、不开 `/swarm`、不启动子代理。不读 `.git`，不运行 git，不 commit、不 push。Claude 维护任务表、占用表和合入。

先写 RED 行为测试，再建统一实现、迁移全部调用方、删除旧实现。禁止豁免标志、调用点补丁、新旧并存、吞错、测试特例及放宽断言。零假按钮，不修改系统网络配置，不上传文件。范围冲突写质询，禁止越界补接口。

### 7. RED-first 验收

| 编号 | 通过条件 |
|---|---|
| A1 | 空工作区、首个会话、重复 ID、无效目标、最后关闭均无虚假叶子 |
| A2 | 同主机、跨主机、已有标签右侧打开及新建分屏均使用唯一真实 UUID |
| A3 | iPad 第 8 叶成功、第 9 叶拒绝；iPhone 第 3 叶拒绝；拒绝无额外会话 |
| A4 | 嵌套布局、单条比例调整与复位、关闭主叶和非焦点叶符合共享树语义 |
| A5 | 点击、标签、编号快捷键、深链切换一致；明确 ID 的写入及关闭目标不漂移 |
| A6 | 广播关闭无误投，开启只发送到实际可见其他终端一次，隐藏或伴随不接收 |
| A7 | 监控、Diff、SFTP 伴随模式仍可操作，伴随叶子数为零，紧凑与常规宽度切换保留会话 |
| A8 | 前后台通知抑制、Demo、原有终端选择与关闭行为通过，旧分屏状态零残留 |

先记录 RED 的失败用例与原因，再记录 GREEN。使用真实 Store、共享树和现有 Preview 会话；测试不得启动未经授权的真实远端连接。新增测试通过现有 `runProtocolAndLifecycleChecks` 进入 `runAll()`。

### 8. 验证命令

执行本卡下方《两卡共用验证命令》，使用独立模拟器，保存 RED、GREEN、构建及删除检查证据。不运行 `test-all.sh`。

```sh
rg -n 'SplitPaneFocus|secondarySessionID|focusedSplitPane|\bsplitFraction\b|stripFocusedSession' App/iOS
```

上述旧符号应零命中。另人工核对 `selectedSessionID`、`splitMode`、主副会话推断与广播目标来源。

### 9. 证据与交付

一页报告写入 `docs/refactor/phase-2-evidence/p2-06a.md`。列明实际修改文件、删除符号、树与伴随职责、RED/GREEN 输出摘要、模拟器型号、截图/日志路径、未完成项及质询。

证据放 `docs/refactor/phase-2-evidence/p2-06a/`，至少覆盖 iPad 双终端、三种伴随、焦点切换、关闭主叶、iPhone 紧凑布局。缺少原型审批或真机证据如实标注，不宣称阶段门禁 PASS。

---

# 三、06B 卡全文

## P2-06B · iOS 终端外观统一到 TerminalAppearanceStore

你是 AirTTY 重构执行代理 agy。只在 `/Users/y/data/ios/sshmon-wt/p2-06b` 工作，主仓库及其他 worktree 只读。与 06A 并行，文件严格独占。

### 0. 唯一目标

将 iOS 终端已有的全局外观偏好、设置、会话初始化和实时更新统一到 `SSHMonCore.TerminalAppearanceStore`。删除 `MobileTerminalFontStore`、重复持久化及手工字号广播。保留单会话临时缩放、动态字体、主题与既有交互。

不接入 `TerminalSessionCore`，不切换渲染器，不增加设置项。

### 1. 先读

- `GEMINI.md`、`docs/refactor/PLAN.md` 执行总则、阶段 2、§5。
- `docs/refactor/TASKS.md`、`docs/refactor/cards/ACTIVE.md`。
- `docs/refactor/cards/P2-00-interface.md` §7、§10、§13.4、§13.7、用户裁定 F。
- `docs/refactor/dispatch/P2-0506-plan-codex.last.md` §1.2、§2.3、§2.4、§3、§4.2-F。
- `docs/refactor/dispatch/P2-05B-agy.md`。
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalAppearanceStore.swift` 及对应 `TerminalAppearanceStoreTests.swift`。
- `.claude/skills/apple-design/SKILL.md`。

前置为 P2-02a、P2-09 已释放文件、Claude 已完成公共基线整理。确认 `bindTerminalAppearance(to:)`、`adjustTerminalFontSize(by:)`、`resetTerminalFontSize()` 已存在。缺少时写质询，停止依赖该基线的修改。

### 2. 范围

共享 Store 拥有字体族、基础字号、行高、明暗终端主题 ID、连字、光标、视觉铃、OSC52、scrollback 及契约规定的输入跟随偏好。本卡只接通现有 iOS 设置和现有宿主能够真实应用的能力。

平台拥有单会话临时缩放、Dynamic Type 环境、实际显示字号、字号 HUD、系统配色及 App 全局外观选择。`MobileAppModel.appearanceMode` 继续管理 App 的系统/浅色/深色模式。

`scrollToBottomOnInput` 属于 2b-2 B1。以当前冻结源码为准，不补字段、不复制、不抢接输入跟随。既有 SwiftTerm 渲染、硬编码历史容量及 Core 布局版本接线留给 06C。

### 3. 允许修改

以下路径相对 `App/iOS/`，仅限列明职责。

- `MobileAppModel.swift`，仅终端外观实例装配、生产与 Demo 隔离，不改连接、启动及深链。
- `Stores/TerminalStore+Appearance.swift`，公共基线提取的外观绑定。
- `MobileTerminalSessionController.swift`，仅外观依赖、初始字号、临时缩放、观察与释放。
- `MobileTerminalSessionController+BridgeAndPreview.swift`，仅删除旧 Store、字号回调、缩放方法和 Preview 外观隔离。
- `MobileSettingsView.swift`、`Settings/MobileSettingsDisplayTerminalCard.swift`，仅终端外观数据来源、字号范围及预览。
- `Terminal/TerminalSessionPage.swift`，仅字号 HUD、边界反馈与动态字体呈现。
- `Terminal/TerminalRepresentable.swift`，仅现有外观、动态字体与终端视图同步。
- `Testing/MobileIOSFeatureVerificationSuite.swift`，仅迁移旧字号断言并注册外观验证。
- 新增 `Testing/MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift`。
- 本卡证据与报告 `docs/refactor/phase-2-evidence/p2-06b.md` 及 `p2-06b/`。

**禁止**修改其他文件，尤其 `mesh/**`、`Packages/**`、`project.pbxproj`、06A 全部文件、`Stores/TerminalStore.swift`、`SSHMonIOSApp.swift`、`TerminalTabStrip.swift`、分屏与全屏容器、生命周期协调器。禁止改连接、认证、凭据、输入队列、活动探测、渲染器及新增页面或设置项。

### 4. 实现要求

1. 生产 App 只创建一个 `@MainActor TerminalAppearanceStore`，设置、控制器和会话绑定取得同一实例。允许在本卡文件内定义唯一装配入口，禁止每会话新建 Store 或复制偏好。
2. 利用公共基线的 `bindTerminalAppearance(to:)` 完成真实绑定。所有既有会话、新开、复制分屏、重新附着、隐藏再显示均应用当前偏好。保留现有调用签名，不要求 A 改文件。
3. 使用 Observation 驱动更新，确保多次修改持续生效、会话释放后无观察泄漏。删除遍历 `sessions` 的字号传播、持久化回调及手工通知。
4. iOS 基础字号统一为 11–22 pt，默认沿用 Store 默认值 13 pt。平台集中处理读取、写入及边界，Store 中合法的 10 pt 在 iOS 不得显示成基础字号 10 pt。
5. 设置页直接读写共享基础字号，取消页面持久偏好副本。保留原有按钮、实时预览、无障碍布局及反馈，越界按钮正确禁用。
6. 捏合、现有菜单放大缩小只改当前会话临时偏移。全局字号改变时保留相对偏移，未缩放会话跟随全局。`resetTerminalFontSize()` 清除偏移，回到当前共享基础字号对应的显示值。
7. `mobileTerminalFontSizeChanged` 不再持久化或广播。程序应用外观与用户缩放走同一所有者，处理 SwiftTerm 的半点取整、有效范围和回调，禁止反馈循环、累计误差和临时豁免开关。
8. 区分基础字号、系统动态字体和临时缩放。实际显示按当前环境计算，Dynamic Type 变化与恢复不得写回基础字号、污染临时偏移或重复缩放。HUD 与预览反映各自实际语义。
9. 保留现有 `applyAppearance(isDark:)` 和系统/浅色/深色行为。按当前配色解析 Store 的明暗终端主题偏好，现有宿主无法表达的独立调色板留给 06C，禁止伪造主题支持。
10. `ios.appearance.mode.v1` 属于 App 全局外观，保留。旧终端字号键直接删除，不迁移。禁止直接写 `airtty.terminal.*` 或新增一套终端偏好键。
11. Demo、Preview、测试使用独立临时偏好域，不写生产 Store。保留现有预览工厂签名和 `TerminalSessionPage` 的焦点接口。
12. SwiftTerm 外接键盘 ⌘0 当前硬编码 13 pt，禁止以数值猜测其来源。若冻结 API 无法识别独立重置事件，在报告明确列为 06C 待接能力。

### 5. 必须删除

- `MobileTerminalFontStore` 及其 `defaultsKey`、`defaultSize`、`minSize`、`maxSize`、`currentSize`、`save(_:)`。
- `ios.terminal.fontSize.v1` 的常量、读取、写入及引用。
- `MobileTerminalSessionController.onFontSizePersisted`、`applySharedFontSize(_:)` 及全部调用。
- `bindTerminalAppearance(to:)` 内旧的跨会话字号广播实现，改为共享 Store 绑定。
- `MobileSettingsView` 的独立 `@State terminalFontSize`、重新读取旧键逻辑、设置卡中遍历会话应用字号的代码。
- 验证套件第 7 项对旧 Store 9–24 pt 基础字号的断言，保留原有搜索断言并改测真实平台边界。

允许保留表示当前实际显示值的会话 `fontSize`，不得作为全局偏好的第二来源。

### 6. 执行纪律

agy 不拆卡、不开 `/swarm`、不启动子代理。不读 `.git`，不运行 git，不 commit、不 push。Claude 维护任务表、占用表和合入。

先写 RED 行为测试，再建统一实现、迁移全部调用方、删除旧实现。禁止豁免标志、调用点补丁、新旧并存、吞错、测试特例及放宽断言。零假按钮，不修改系统网络配置，不上传文件。冻结能力不足写质询，禁止越界补接口。

### 7. RED-first 验收

| 编号 | 通过条件 |
|---|---|
| B1 | 设置与多个会话引用同一生产 Store，旧字号键和直接终端偏好持久化零残留 |
| B2 | 基础字号默认 13，11–22 边界正确，Store 原有 10 pt、越界与异常输入正确处理 |
| B3 | 两个会话及分屏会话连续修改全局字号实时一致，新开及重新显示读取最新值 |
| B4 | 捏合和菜单缩放只影响当前会话，Store 字号、版本及其他会话不变，菜单重置回当前基础值 |
| B5 | 全局 13→15，已缩放 +2 的会话保持相对关系，未缩放会话跟随；往返无累计漂移 |
| B6 | Dynamic Type 默认、最大辅助字号及恢复不污染偏好，设置布局与 HUD 正确 |
| B7 | 系统/浅色/深色切换保留既有表现，纯主题变化不触发额外字号修改 |
| B8 | Demo、Preview、测试不写生产偏好，会话释放无持续观察和重复回调 |
| B9 | 同偏好迁移前后截图对照，保留第 7 项原有多匹配搜索能力；删除清单零命中 |

先记录 RED 的失败用例与原因，再记录 GREEN。测试使用真实共享 Store、隔离的 UserDefaults 域、现有控制器及终端视图。不得仅测试常量或源码文本。

### 8. 验证命令

执行本卡下方《两卡共用验证命令》，使用独立模拟器，保存 RED、GREEN、构建及删除检查证据。不运行 `test-all.sh`。

```sh
rg -n 'MobileTerminalFontStore|ios\.terminal\.fontSize\.v1|onFontSizePersisted|applySharedFontSize' App/iOS
rg -n 'airtty\.terminal\.|ios\.appearance\.mode\.v1' App/iOS
```

第一条应零命中。第二条人工核对无直接读写共享终端偏好键，允许保留 App 全局外观键。

### 9. 证据与交付

一页报告写入 `docs/refactor/phase-2-evidence/p2-06b.md`。列明实际修改文件、删除符号、Store 装配、临时缩放与动态字体语义、RED/GREEN 输出摘要、截图/日志路径、冻结能力限制及质询。

证据放 `docs/refactor/phase-2-evidence/p2-06b/`，至少覆盖设置、双会话、分屏、明暗、最大辅助字号、临时缩放与重置。无法验证的真机行为及 06C 待接项单列，不宣称阶段门禁 PASS。

---

## 四、两卡共用验证命令

**Claude 保存时将本节分别附入两张卡的 §8。** 每张卡附入后仍低于 120 行。下面使用当前仓库已有的真实入口。

`scripts/test-all.sh:236–237` 的 iOS 步骤仅调用 `bash scripts/build-ios.sh`。当前工程没有独立的 iOS XCTest 目标，模拟器行为验证使用 `SSHMonIOSApp.swift:236–245` 的 Debug App 内置套件。

```sh
# 在本卡 worktree 根目录执行。A、B 分别使用不同的已启动模拟器。
xcrun simctl list devices available
export UDID='<本卡独占的模拟器 UDID>'

# RED 和 GREEN 各执行一次构建及 App 内验证。
CONFIGURATION=Debug CODE_SIGNING_ALLOWED=NO \
  IOS_DESTINATION="platform=iOS Simulator,id=$UDID" \
  bash scripts/build-ios.sh

APP="$PWD/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app"
test -d "$APP"
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")
xcrun simctl install "$UDID" "$APP"

# 使用本次运行独有的报告文件，避免误读上一次结果。
DATA=$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)
REPORT="$DATA/tmp/p2-06-$(date +%Y%m%d-%H%M%S).txt"
xcrun simctl launch --terminate-running-process --console \
  "$UDID" "$BUNDLE_ID" --run-ios-unit-tests "--test-report=$REPORT"
test -s "$REPORT"
cat "$REPORT"

# GREEN 要求报告存在、实际执行用例且失败数为零。
grep -Eq '^PASSED=[1-9][0-9]* FAILED=0$' "$REPORT"
bash scripts/check-unwired-hooks.sh
```

现有 Demo 截图入口可直接复用。

```sh
xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" \
  --demo --screen=terminal-split --appearance=dark

xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" \
  --demo --screen=terminal --appearance=light --dynamic-type=ax5
```

画面稳定后使用 `xcrun simctl io "$UDID" screenshot <本卡证据文件路径>` 保存。两卡分别使用自身证据目录，不共享模拟器、不覆盖对方报告。

RED 阶段保留预期失败输出。GREEN 阶段要求构建成功、验证套件实际运行且 `FAILED=0`、零假按钮检查通过。若模拟器、依赖或运行环境阻塞，记录具体失败及剩余验证，禁止将构建成功等同于行为验收通过。

**最终建议：Claude 先完成 §1.2 的公共整理，再同时派发两卡。** 两卡修改文件集合交集为零，无须串行等待对方实现。两卡合入后的双轨全量门禁和真实设备验收由主线统一安排。