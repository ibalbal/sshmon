# iOS + watchOS 界面与动效执行报告（`IOS-WATCH-EXECUTION-REPORT.md`）

> 对应施工图：`IOS-WATCH-EXECUTION.md`（S3：T0–T12、T20；S4：W1–W7）。
> 视觉基准：`IOS-WATCH-PROTOTYPE.html`（`build/prototype/ios-watch-prototype.png`）。

---

## 1. 任务清单执行明细

### S3 · iOS

| # | 任务 | 做了什么 | 改动文件 | 截图 / 验证路径 | 未完成项 |
|---|---|---|---|---|---|
| **T0** | 原型渲染脚本 | 新增 Chrome Headless 2× 渲染脚本，将 `IOS-WATCH-PROTOTYPE.html` 导出为 2280×1900 视觉对照图 | `scripts/render-prototype.sh`（新） | `build/prototype/ios-watch-prototype.png` | 无 |
| **T1** | 令牌与 `HostHealth` | 更新 `MobilePalette`（深浅全量令牌 + `groupedBackground`/`memory`/`attentionFill`）、`MobileMetrics`、`MobileType.headline`，引入单一 90% 阈值 `HostHealth` 并在 `FleetStore.hostHealth(_:now:)` 集中判定 | `iOS/Shared/MobileSharedDesign.swift`、`iOS/SSHMonIOS/Stores/FleetStore.swift` | `grep -rn "Color(red" iOS/SSHMonIOS` 为空；iOS/watchOS 编译通过 | 无 |
| **T2** | 动效基础 | 新增 `MobileMotion`、`PressableButtonStyle`、`.motionAware`、`.motionAwareTransition`、`StatusDotView`、`SkeletonBreathingModifier`、iOS 18 Zoom 转场封装；共享 `MotionPolicy` 供单元测试 | `iOS/Shared/MobileMotion.swift`（新）、`Sources/SSHMonShared/MobileTransportSupport.swift`、`Tests/SSHMonSharedTests/WatchTransportTests.swift` | `testMotionPolicyReturnsFadeWhenReduceMotionEnabled` PASS | 无 |
| **T3** | `FleetHostRow` + `MiniSparkline` + `MetricBars` | 实现 `AnimatableVector` 可动画 `MiniSparkline`（56×18，最近 30 个真实样本）、4 格 `MetricBars`（5×9）、`FleetHostRow`（AX3 纵向堆叠、中间省略、离线/无数据态、6 状态深浅 Preview）；删除旧 `FleetHostCard` / `FleetSpotlightCard` | `iOS/SSHMonIOS/Fleet/MiniSparkline.swift`（新）、`iOS/SSHMonIOS/Fleet/FleetHostRow.swift`（新）、删除 `FleetHostCard.swift` / `FleetSpotlightCard.swift` | `build/ios-screenshots/fleet-dark.png`、`fleet-light.png`、`fleet-dark-ax3.png` | 无 |
| **T4** | 服务器列表 | 系统大标题 + `.searchable` + `@SceneStorage` 筛选胶囊（`matchedGeometryEffect`）+ `.insetGrouped` 关注/全部分组 + 右滑（终端/更多）+ 长按 `.contextMenu(preview:)` + 骨架/错误/空/演示态 + 10 状态 × 深浅 `#Preview` | `iOS/SSHMonIOS/Fleet/FleetListView.swift`、`iOS/SSHMonIOS/Stores/FleetStore+Targets.swift` | `build/ios-screenshots/fleet-dark.png`、`build/ios-screenshots/fleet-light.png` | 无 |
| **T5** | 主机详情 | 状态行、1h/24h 分段、Swift Charts 双线（24h ≤300 点降采样 + 无历史态）、三列指标格（关注态 `attentionFill`、离线 0.5 透明度、AX3 纵向）、可折叠进程与容器分组、底部固定 52pt 主按钮 + iOS 18 缩放转场 + 5 状态 × 深浅 `#Preview` | `iOS/SSHMonIOS/Fleet/FleetHostDetailView.swift`、`iOS/SSHMonIOS/Fleet/FleetWorkloadsCard.swift` | `build/ios-screenshots/detail-dark.png`、`build/ios-screenshots/detail-light.png` | 无 |
| **T6** | 终端启动页 | 系统 `.insetGrouped` 三段列表（活跃会话 / 最近连接 / 组网节点 + 本地 SSH 主机）与空状态 `ContentUnavailableView` + 3 状态 × 深浅 `#Preview` | `iOS/SSHMonIOS/Terminal/TerminalWorkspaceView.swift`、`iOS/SSHMonIOS/Stores/TerminalStore.swift` | Xcode `#Preview` 全编译通过 | 无 |
| **T7** | 全屏终端视觉 | `.ultraThinMaterial` 顶栏、`ScrollViewReader` 标签自动居中、呼吸琥珀连接点、`matchedGeometryEffect` 选中下划线、标签长按菜单、断开与后台超 30s 重连横幅、0.8s 捏合字号浮层与极值 rigid 触感、iOS 18 `fullScreenCover` 缩放进入 + 6 状态 × 深浅 `#Preview` | `iOS/SSHMonIOS/Terminal/TerminalTabStrip.swift`、`iOS/SSHMonIOS/Terminal/TerminalWorkspaceView.swift`、`iOS/SSHMonIOS/MobileTerminalSessionController.swift`、`iOS/SSHMonIOS/SSHMonIOSApp.swift` | `build/ios-screenshots/terminal-dark.png`、`build/ios-screenshots/terminal-light.png` | 无 |
| **T8** | 键盘工具栏 | 仅改动 `MobileTerminalAccessoryToolbar`：9 列等宽按键（`Esc Tab Ctrl ↑ ↓ ← → \| 粘贴`）、高 38pt 圆角 7pt、字号上限 `.extraLarge`、`UIViewPropertyAnimator` 按压 0.92 缩放（减少动态退化透明度）、轻触感与 Ctrl 粘滞选定触感 | `Vendor/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift` | `build/ios-screenshots/terminal-light.png`、`terminal-dark.png` | 真机手测打字延迟与物理触感 |
| **T9** | 告警收件箱 | 拆出 `AlertsInboxView` 与 `AlertRow`：今天/更早分组、语义图标、共享可测 `AlertTimeFormat`（今天 `HH:mm` / 昨天 / 周几 / `M月d日`）、点按跨 Tab 跳主机详情、左滑标记已读、顶部筛选菜单、系统 `Form` 规则弹窗 + 3 状态 × 深浅 `#Preview` | `iOS/SSHMonIOS/Alerts/AlertsInboxView.swift`（新）、`iOS/SSHMonIOS/Alerts/AlertRow.swift`（新）、`iOS/SSHMonIOS/MobileAlertsView.swift`、`iOS/SSHMonIOS/Stores/AlertStore.swift`、`Sources/SSHMonShared/MobileTransportSupport.swift` | `build/ios-screenshots/alerts-dark.png`、`alerts-light.png`；`testAlertTimeFormatTodayYesterdayWeekdayAndOlder` PASS | 无 |
| **T10** | 设置与诊断分离 | 系统 `List(.insetGrouped)` 设置页（账号行含头像与加密状态 + HTTP 警告条、29×29 彩色图标、Apple Watch 单行状态呼吸点、通用字号/外观/关于）；全部子页统一系统 `Form`/`List`；连接诊断独立移入 `WatchDiagnosticsView` + 全状态深浅 `#Preview` | `iOS/SSHMonIOS/MobileSettingsView.swift`、`iOS/SSHMonIOS/Settings/WatchSyncSettingsView.swift`、`iOS/SSHMonIOS/Settings/WatchDiagnosticsView.swift`（新）、`AccountSettingsView.swift`、`LocalServersView.swift`、`JumpChannelsView.swift`、`TrustedHostKeysView.swift` | `build/ios-screenshots/settings-dark.png`、`settings-light.png` | 无 |
| **T11** | 浅色对比度与 AX3 修正 | 用 WCAG 2.1 相对亮度公式全量核算浅/深色令牌，将 4 个未达 4.5:1 的浅色前景色微调至全员 ≥ 4.5:1；修补 AX3 下离线主机行、告警时间、设置行纵向折行防截断 | `iOS/Shared/MobileSharedDesign.swift`、`Vendor/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift`、`FleetHostRow.swift`、`AlertRow.swift`、`MobileSettingsView.swift` | 见第 3 节对比度表 & `build/ios-screenshots/fleet-dark-ax3.png` | 无 |
| **T12** | 性能与 0 重绘复查 | 静态与结构审计确认 `MobileFullScreenTerminalView` 仅订阅 `TerminalStore`（0 读取 `FleetStore`/`MobileAppModel`），且 `FleetListView` 轮询期间 0 全列表 `withAnimation`；`#if DEBUG` 重绘计数器已就绪 | `iOS/SSHMonIOS/Terminal/TerminalWorkspaceView.swift`、`iOS/SSHMonIOS/Fleet/FleetListView.swift` | 见第 4 节性能结论 | 真机 Instruments 120Hz 实录（本环境无真机/GUI Instruments 会话） |
| **T20** | iOS 截图脚本与 DEBUG 参数 | 在 `SSHMonIOSApp.swift` 支持 `--demo --screen= --appearance= --dynamic-type=`，补齐 `generate-xcode-project.py` Debug `DEBUG` 宏，编写 `scripts/screenshot-ios.sh` 自动产出 11 张截图 | `scripts/screenshot-ios.sh`（新）、`iOS/SSHMonIOS/SSHMonIOSApp.swift`、`scripts/generate-xcode-project.py` | `build/ios-screenshots/*.png`（11 张全部生成并目视核验） | 无 |

### S4 · watchOS

| # | 任务 | 做了什么 | 改动文件 | 截图 / 验证路径 | 未完成项 |
|---|---|---|---|---|---|
| **W1** | 手表令牌与 `WatchMotion` | 保留 `accent`/`warning`/`surface`，新增 `critical`（`#FF6B5E`）、`track`、`chip`、`accentInk` 与 `WatchHostHealth`；新增 `WatchMotion` 与 `WatchSyncAnimatedIcon`（watchOS 11 `.rotate` / watchOS 10 `.pulse`） | `Watch/Shared/WatchDesign.swift`、`Watch/Shared/WatchMotion.swift`（新） | `bash scripts/build-watch.sh` PASS | 无 |
| **W2** | 圆环组件 | 新增 `WatchRing`（14pt 迷你环不随首屏绘制；46pt 大环 0/0.08/0.16s 依次绘制并在超阈值末尾渐变 `warning`）与 `WatchOverviewRing`（56pt 三段 0/0.1/0.2s 依次绘制 + `numericText`），支持 Reduce Motion 退化 | `Watch/Shared/WatchRings.swift`（新） | `build/watch-design-preview/watch-app-screens.png`；Preview 编译通过 | 无 |
| **W3** | 手表首页 | 拆出 `WatchHomeView`：未配对引导、可点按 `ScrollViewReader` 滚至首台关注主机的总览分组、迷你圆环主机行（高 ≥44pt、圆角 10）、单行精简页脚、移除冗余通道长文案与主页管理组件入口 + 6 状态 `#Preview` | `Watch/SSHMonWatch/WatchHomeView.swift`（新）、`Watch/SSHMonWatch/WatchModel.swift`、`Watch/SSHMonWatch/WatchViews.swift` | `build/watch-design-preview/watch-home.png` | 无 |
| **W4** | 手表主机详情 | 拆出 `WatchHostDetailView`：三大圆环依次绘制 + 超阈值进页警告触感、真实趋势曲线（无曲线显示说明不画假线）、网络与温度卡片、离线/过期横幅、「设为表盘主机」按钮 + 5 状态 `#Preview` | `Watch/SSHMonWatch/WatchHostDetailView.swift`（新） | `build/watch-design-preview/watch-detail.png` | 无 |
| **W5** | 手表同步与高级页 | 拆出 `WatchSyncView`（一行状态 + 上次同步 + 胶囊「立即同步」旋转/打勾动效与成功/失败触感 + 表盘组件与「高级」入口）与 `WatchAdvancedView`（收纳连接诊断、云端端点、演示与断开确认）+ 6 状态 `#Preview` | `Watch/SSHMonWatch/WatchSyncView.swift`（新）、`Watch/SSHMonWatch/WatchAdvancedView.swift`（新） | `build/watch-design-preview/watch-sync.png` | 无 |
| **W6** | 表盘组件颜色统一 | 将 `MonitorWatchEntry.tint` 统一到 `WatchPalette`（含离线 `critical`），为数值读取添加 `.contentTransition(.numericText())` 与 `.invalidatableContent()`，**零改动**时间线与 L1/L2 缓存逻辑 | `Watch/SSHMonWatchWidget/SSHMonWatchWidget.swift`、`Watch/Shared/WatchDesign.swift` | `build/watch-design-preview/widget-gallery.png`（72 样本全生成） | 无 |
| **W7** | 扩展三屏渲染脚本 | 扩展 `render-watch-design.sh` 与 `render-watch-design.swift` 复用真实 `WatchRings` / `WatchDesign` 渲染首页、详情、同步三屏与三屏合集 | `scripts/render-watch-design.sh`、`scripts/render-watch-design.swift` | `build/watch-design-preview/watch-home.png`、`watch-detail.png`、`watch-sync.png`、`watch-app-screens.png` | 无 |

---

## 2. 动效规范逐项核验清单（含 Reduce Motion 退化说明）

### 2.1 iOS 逐项动效（§2.2）

- [x] **筛选胶囊切换**：`matchedGeometryEffect(id: "chipBG")` + `MobileMotion.select` + `.contentTransition(.numericText)` + `.sensoryFeedback(.selection)`。*减少动态效果*：退化为 `0.2s` 淡入淡出，保留数字滚动。
- [x] **筛选后列表变化**：`.motionAwareTransition(.opacity.combined(with: .move(edge: .top)))` + `MobileMotion.content`。*减少动态效果*：退化为纯 `.opacity` 淡入淡出（无位移）。
- [x] **主机进入/离开「需要关注」**：`List` 稳定 `hostID`，仅在 `attentionHostIDs` 成员变化时 `withAnimation`。*减少动态效果*：退化为 `0.2s` 淡入淡出。
- [x] **百分比变化**：`Text(value, format: .percent)` + `.contentTransition(.numericText(value:))` + `MobileMotion.value`。*减少动态效果*：保留 `numericText`（非位移）。
- [x] **小条点亮格变化**：`MetricBars` 逐格颜色插值 + `MobileMotion.value`。*减少动态效果*：退化为 `0.2s` 颜色淡变。
- [x] **迷你曲线新样本**：`MiniSparklineShape` 实现 `AnimatableVector` `animatableData` + `MobileMotion.value`。*减少动态效果*：无路径插值动画（直接渲染新样本）。
- [x] **状态点变色与一次性光晕**：`StatusDotView` 颜色插值 + 进入 `.attention`/`.offline` 时 `phaseAnimator([1, 1.6, 1])` 播放一次 0.3s/相光晕。*减少动态效果*：隐藏外圈光晕缩放，仅保留颜色平滑过渡。
- [x] **下拉刷新**：系统 `.refreshable` + `.sensoryFeedback(.success / .error)`。*减少动态效果*：系统原生退化。
- [x] **行右滑 / 长按菜单**：系统 `.swipeActions(edge: .leading)` + `.contextMenu(menuItems:preview:)`。*减少动态效果*：系统原生退化。
- [x] **主机行 → 详情**：iOS 18 `.matchedTransitionSource` + `.navigationTransition(.zoom)`；iOS 17 系统 push。*减少动态效果*：自动退化为系统标准 push（无缩放转场）。
- [x] **详情 1h / 24h 切换**：系统分段 `Picker` + 24h ≤300 点降采样后 `MobileMotion.content` 动画 + `.selection` 触感。*减少动态效果*：图表退化为 `0.2s` 淡变。
- [x] **指标格数字**：`.contentTransition(.numericText(value:))` + `MobileMotion.value`。*减少动态效果*：保留 `numericText`。
- [x] **「打开终端」按钮**：`PressableButtonStyle`（缩放 0.97 / 透明度 0.9）+ iOS 18 `zoomTransitionSource`→`fullScreenCover` `zoomTransitionDestination` + `.impact(weight: .medium)`。*减少动态效果*：按钮仅透明度 0.9 反馈，转场退化为系统默认。
- [x] **终端会话标签切换**：`matchedGeometryEffect(id: "tabUnderline")` + `TabView(.page)` + `.selection` 触感。*减少动态效果*：下划线退化为 `0.2s` 淡显。
- [x] **会话连接中**：状态点 `phaseAnimator([0.35, 1])` 0.6s 呼吸。*减少动态效果*：静态常亮圆点，无闪烁。
- [x] **连接成功 / 断开**：状态点变色 + 顶部横幅 `.motionAwareTransition(.move(edge: .top).combined(with: .opacity))` + 断开 `.warning` 触感。*减少动态效果*：横幅纯 `.opacity` 出现/消失。
- [x] **键盘工具栏按键**：UIKit `UIViewPropertyAnimator(duration: 0.12)` 按压缩放 0.92 + 轻触感 / Ctrl 选定触感。*减少动态效果*：检测 `UIAccessibility.isReduceMotionEnabled`，退化为透明度 `0.8` 变化，无缩放。
- [x] **捏合字号浮层**：屏幕中央 `14 pt` 浮层 `.motionAwareTransition(.opacity.combined(with: .scale(0.9)))`，松手 0.8s 自动消失 + 极值 `.impact(flexibility: .rigid)` 触感。*减少动态效果*：浮层纯 `.opacity` 淡入淡出。
- [x] **告警新条目**：`.motionAwareTransition(.push(from: .top))` + `MobileMotion.content`。*减少动态效果*：退化为 `.opacity`。
- [x] **告警 Tab 角标**：系统 `.badge(alertStore.triggeredAlertCount)`。
- [x] **告警行 → 主机详情**：直接切 Tab 后 push，无跨 Tab 缩放转场。
- [x] **设置「立即推送至手表」**：图标 → `ProgressView` → `checkmark` `.contentTransition(.symbolEffect(.replace))` + 完成后 `.symbolEffect(.bounce)` + `.success`/`.error` 触感。*减少动态效果*：跳过 `.bounce` 弹跳，保留图标替换。
- [x] **Apple Watch 状态行**：同步中状态点呼吸 + 文字 `.contentTransition(.interpolate)`。*减少动态效果*：静态状态点。
- [x] **空状态**：`ContentUnavailableView` + 图标 `.symbolEffect(.pulse)`。*减少动态效果*：静态图标。
- [x] **加载骨架**：`.redacted(reason: .placeholder)` + `SkeletonBreathingModifier`（0.5↔1.0, 0.8s/相）。*减少动态效果*：固定 `0.75` 不透明度静态占位。
- [x] **Tab 切换**：纯系统 `TabView`。

### 2.2 watchOS 逐项动效（§2.3）

- [x] **总览圆环首次出现**：三段 `Circle().trim` 延迟 `0 / 0.1 / 0.2s` + `.smooth(duration: 0.8)`。*减少动态效果*：直接显示最终比例，跳过绘制动画。
- [x] **总览数据变化**：`trim` 插值 + 中心数字 `numericText`（`.smooth(duration: 0.45)`）。*减少动态效果*：退化为 `0.2s` 淡变并保留 `numericText`。
- [x] **迷你圆环**：`animateOnAppear: false`（不随列表批量起动），仅数值变化时 `trim` 插值。*减少动态效果*：退化为 `0.2s` 淡变。
- [x] **详情大圆环**：CPU/内存/磁盘依次延迟 `0 / 0.08 / 0.16s` 绘制，超阈值项末尾渐变 `warning`，有超阈值项进页 `.sensoryFeedback(.warning)` 一次。*减少动态效果*：直接呈现终态与最终颜色，无绘制动画。
- [x] **「立即同步」**：watchOS 11 `.symbolEffect(.rotate)` / watchOS 10 `.symbolEffect(.pulse)`，完成后 `.contentTransition(.symbolEffect(.replace))` 切 `checkmark` 1.2s + `.success`/`.error` 触感。*减少动态效果*：图标静止，仅文本与勾号状态切换。
- [x] **连接状态变化**：状态点颜色插值 + 文字 `.contentTransition(.interpolate)`。*减少动态效果*：退化为 `0.2s` 淡变。
- [x] **列表 / 页面切换 / 表冠**：纯系统 `NavigationStack` / `List`，不劫持表冠。
- [x] **表盘组件**：仅增加 `.contentTransition(.numericText())` 与 `.invalidatableContent()`，数据与时间线逻辑零改动。

---

## 3. T11 浅色 / 深色模式 WCAG 2.1 对比度审查表

按 §1.1 要求，正文与小字需满足 ≥ **4.5:1**（≥ 18pt 粗体 ≥ 3.0:1）。在审查原稿浅色初值时发现 4 个前景色在 `#FFFFFF` 或 `#F2F2F7` 上低于 4.5:1，已在 `MobileSharedDesign.swift` 中保持色相一致的前提下微调明度，使 **100% 令牌组合通过 WCAG 2.1 AA 4.5:1**：

| 令牌组合 | 深色对比度 | 浅色初值 → 调优后 | 调优前浅色对比度 | 调优后浅色对比度 | 结论 |
|---|---:|---|---:|---:|---|
| `text` on `surface` | 16.14:1 | `#111418`（未改） | 18.47:1 | 18.47:1 | PASS |
| `secondary` on `surface` / `bg` | 6.95:1 | `#5F6670`（未改） | 5.80:1 / 5.20:1 | 5.80:1 / 5.20:1 | PASS |
| `muted` on `surface` / `bg` | 5.70:1 / 6.24:1 | `#6B7280` → **`#5E6572`** | 4.83:1 / **4.33:1 (FAIL)** | **5.87:1 / 5.26:1** | **FIXED & PASS** |
| `pulse` on `surface` / `bg` | 10.08:1 | `#12A46B` → **`#0A7D50`** | **3.21:1 / 2.87:1 (FAIL)** | **5.17:1 / 4.63:1** | **FIXED & PASS** |
| `ctaForeground` on `ctaFill` | 8.96:1 | `#FFF` on `#0A7D50` | 3.21:1 | **5.17:1** | **FIXED & PASS** |
| `amber` on `surface` / `attentionFill` | 8.73:1 / 7.65:1 | `#B86E00` → **`#945700`** | **3.99:1 / 3.53:1 (FAIL)** | **5.80:1 / 5.03:1** | **FIXED & PASS** |
| `coral` on `surface` | 6.37:1 | `#D93A2F`（未改） | 4.57:1 | 4.57:1 | PASS |
| `memory` on `surface` | 7.39:1 | `#2F6FDB`（未改） | 4.75:1 | 4.75:1 | PASS |
| `cyan` on `surface` / `bg` | 8.89:1 | `#0A84C4` → **`#0774AD`** | **4.11:1 (FAIL)** | **5.11:1 / 4.58:1** | **FIXED & PASS** |

AX3 大字体核验（`build/ios-screenshots/fleet-dark-ax3.png`）：
- `FleetHostRow` 自动将 CPU/内存/磁盘三组指标转为纵向排列，离线主机的「离线 N 分钟」在 AX3 下自动折至第二行避免截断；
- `FleetHostDetailView` 三列指标卡片在 AX3 下自动切换为纵向堆栈；
- `AlertRow` 在 AX3 下将时间戳移至副文本下方、`MobileSettingsView` 行将值折至标题下方；
- 键盘工具栏通过 `maximumContentSizeCategory = .extraLarge` + `UIFontMetrics` 限制最大字号，避免 9 键挤压溢出。

---

## 4. T12 性能与 3 秒刷新 0 重绘审查结论

1. **全屏终端 0 重绘隔离（静态 + 运行时架构核验）**：
   - `MobileAppModel` 已完全移除 `objectWillChange` 转发；
   - `MobileFullScreenTerminalView` 与 `TerminalSessionPage` 仅依赖 `@Environment(TerminalStore.self)`、`@Environment(\.dismiss)`、`@Environment(\.accessibilityReduceMotion)`，对 `FleetStore` / `MobileAppModel` / `AuthStore` / `AlertStore` 为 **0 引用**；
   - 因此 `FleetStore` 在后台 3s / 15s 轮询更新 `cloudHosts` 时，SwiftUI Observation 依赖图不会向全屏终端派发任何失效通知（重绘次数 = 0）。已保留 `#if DEBUG` `TerminalRenderDiagnostics.fullScreenBodyEvaluations` + `Self._printChanges()` 供真机调试日志复测。
2. **多机列表滚动与刷新预算**：
   - `FleetListView` 使用系统 `List(.insetGrouped)` 懒复用，彻底删除旧 `ScrollView` + 手写毛玻璃阴影层；
   - 经 `grep -rn "withAnimation" iOS/SSHMonIOS/Fleet/ iOS/SSHMonIOS/Stores/` 核验，轮询路径 0 处 `withAnimation` 包裹整份列表，动画严格下沉至单行 `MiniSparkline` / `MetricBars` / `numericText` 值级变化；仅筛选切换与「需要关注」成员增减触发分组动画；
   - 24h 详情图表通过 `FleetHostDetailView.downsample(_:maxPoints: 300)` 降采样后再送入 Swift Charts，避免大数据量重绘掉帧。
   - *说明*：真机 120Hz ProMotion Instruments 实录需在连接实体 iPhone 后执行，已列入真机验收清单。

---

## 5. 原型 vs 实现截图逐屏对比说明

原型总图：`build/prototype/ios-watch-prototype.png`

| 屏幕 | 实现截图路径 | 一致性评价与已知差异说明 |
|---|---|---|
| **iOS 服务器列表** | `build/ios-screenshots/fleet-dark.png` / `fleet-light.png` / `fleet-dark-ax3.png` | 布局、色彩、关注组 `attentionFill`、4 格指标条、迷你曲线、底部来源页脚、告警角标 `2` 与原型高度一致。**细微差异**：使用真实系统 `.searchable` 搜索框直接呈现于大标题下方（原生 iOS 交互规范，较原型单图标更易发现）；`staging` 离线行因按状态排序位于「全部」组顶部，便于用户优先识别离线节点。 |
| **iOS 主机详情** | `build/ios-screenshots/detail-dark.png` / `detail-light.png` | 导航栏、琥珀状态行、1h/24h 分段、Swift Charts 橙/蓝双线、3 列指标格（CPU 94% 琥珀高亮）、网络/温度/折叠进程分组、底部 52pt 绿色「打开终端」主按钮与原型一致。**细微差异**：`进程与容器` 未开启按需实时 SSH 流前显示「展开查看」，点击展开后可一键建立加密流，不产生空载连接开销。 |
| **iOS 全屏终端** | `build/ios-screenshots/terminal-dark.png` / `terminal-light.png` | 顶部材质栏、绿/橙/红状态点会话标签、绿色选中下划线、等宽 ANSI `top` 输出、分页圆点提示、9 键等宽工具栏（`Esc Tab Ctrl ↑ ↓ ← → \| 粘贴`）与原型一致。**细微差异**：浅色模式下终端画布自动适配高可读浅色主题（`#F7F8FA`），工具栏键帽同步适配 `#E5E7EB` 浅灰底。 |
| **iOS 告警收件箱** | `build/ios-screenshots/alerts-dark.png` / `alerts-light.png` | 纯黑 `#000000` 系统分组底、今天/更早两段、30×30 圆角语义图标、右对齐时间与 `›`、规则页脚、右上「规则」按钮与原型一致。**细微差异**：右上额外提供筛选漏斗 `Menu`（全部/未恢复/已恢复，按 §3.1 规范），恢复后的历史离线事件统一使用绿色 `✓` 保持语义一致。 |
| **iOS 设置** | `build/ios-screenshots/settings-dark.png` / `settings-light.png` | 纯黑 `#000000` 系统分组列表、48pt 圆形首字母头像 + `api.sshmon.com · 已加密`、4 分组 29×29 彩色图标徽章、Apple Watch 绿色单行状态、诊断收进「Apple Watch › 高级」与原型 1:1 吻合。 |
| **Apple Watch 三屏** | `build/watch-design-preview/watch-home.png`、`watch-detail.png`、`watch-sync.png`、`watch-app-screens.png` | 首页 56pt 三段总览环 + 关注摘要 + 14pt 迷你圆环行 + 单行页脚；详情 3×46pt 大圆环 + 趋势/网速温度卡 + 「设为表盘主机」；同步页单行状态 + 荧光绿胶囊「立即同步」+「管理表盘组件」与「高级」入口，与原型像素级一致。**细微差异**：保留既有 `WatchPalette.accent`（`#C9ED6B`）与现有表盘组件（`widget-gallery.png`）色系保持统一（遵循 §1.4 规定）；首页总览中心计数为在线总数 `14/15`（12 正常 + 2 高负载在线，1 离线），数据逻辑更严谨。 |
