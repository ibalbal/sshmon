# iOS + watchOS 界面与动效 · 详细执行方案

> 本文件是 S3（iOS 界面）与 S4（手表界面）的**施工图**。背景、问题清单、S0（HTTPS）/ S1（状态层）/ S2（手表同步）见 `IOS-WATCH-REDESIGN.md`。
> 视觉基准：`IOS-WATCH-PROTOTYPE.html`（浏览器打开），截图 `build/prototype/ios-watch-prototype.png`（用 `bash scripts/render-prototype.sh` 生成，见 T0）。**像素、颜色、层级以原型为准；原型没画到的状态以本文为准。**
> 平台：iOS 17+、watchOS 10+（`Xcode/Config.xcconfig`）。iOS 18 / watchOS 11 专属 API 一律 `if #available` 包裹并给出 17 / 10 的退化效果。

---

## 0. 执行规则

1. 前置：S1（`@Observable` 状态层）完成后才能开始 S3；S2 完成后才能开始 S4。S3 与 S4 可并行（不同文件）。
2. 按第 6 节任务表顺序做，每个任务独立可编译。每完成一个任务跑：
   ```sh
   python3 scripts/generate-xcode-project.py && bash scripts/build-ios.sh && bash scripts/build-watch.sh
   ```
   每完成一个阶段（S3 / S4）再跑全部测试：
   ```sh
   swift build --disable-sandbox
   CLANG_MODULE_CACHE_PATH="/tmp/sm-clang" SWIFTPM_MODULECACHE_OVERRIDE="/tmp/sm-clang" swift test --disable-sandbox --scratch-path "/tmp/sm-spm"
   ```
3. 每个屏幕必须有 `#Preview`，覆盖第 4 节列出的全部状态（用演示数据），浅色 + 深色各一个。
4. 每个阶段结束用 T0 / T20 的截图脚本出图，与原型并排对比，差异写进报告。
5. 禁止事项同 `IOS-WATCH-REDESIGN.md` 第 0 节（不改 macOS、签名、包名、协议键名；不提交）。
6. 报告：`IOS-WATCH-EXECUTION-REPORT.md`，按任务编号逐条写「做了什么 / 改了哪些文件 / 截图路径 / 未完成项」。

---

## 1. 设计令牌

### 1.1 iOS 颜色（`iOS/Shared/MobileSharedDesign.swift` `MobilePalette`）

保留现有名字，按下表改值（`dynamic(light:dark:)`）。原型是深色，浅色值按下表补齐。

| 令牌 | 深色 | 浅色 | 用途 |
|---|---|---|---|
| `background` | `#0B0D0F` | `#F2F2F7` | 服务器页、详情页底色 |
| `groupedBackground`（新增） | `#000000` | `#F2F2F7` | 告警、设置（系统分组风格） |
| `surface` | `#15181C` | `#FFFFFF` | 分组卡片、指标格 |
| `elevated` | `#1C2025` | `#FFFFFF` | 键盘工具栏、浮层 |
| `line` | `#2A2F35` | `#E3E5E8` | 分隔线（0.5pt）、未点亮小条 |
| `text` | `#F2F4F5` | `#111418` | 主文字 |
| `secondary` | `#9AA3AB` | `#5F6670` | 次要文字、分组标题 |
| `muted` | `#8A939B` | `#6B7280` | 时间、页脚、离线名称 |
| `pulse` | `#3DDC97` | `#12A46B` | 正常 / 主操作 / 选中 Tab |
| `amber` | `#F5A524` | `#B86E00` | 需要关注 |
| `coral` | `#FF6B5E` | `#D93A2F` | 离线 / 错误 / 角标 |
| `memory`（新增） | `#6FA8FF` | `#2F6FDB` | 图表内存线 |
| `cyan` | `#4FC3F7` | `#0A84C4` | 网络 |
| `ctaFill` | `#3DDC97` | `#12A46B` | 「打开终端」按钮底色 |
| `ctaForeground` | `#06281A` | `#FFFFFF` | 「打开终端」文字 |
| `attentionFill`（新增） | `amber` 8% 不透明 | `amber` 10% | 需要关注分组底色、CPU 告警格 |

- 浅色值必须满足正文 4.5:1、≥ 18pt 粗体 3:1 的对比度；用 Xcode Accessibility Inspector 抽查并写进报告。
- 状态判断只有一个来源：`FleetStore.isHostHighLoad` / `isHostOffline`（阈值 90%）。颜色由新的 `HostHealth` 枚举（`.normal / .attention / .offline / .noData`）映射，**视图里不准直接写阈值**。

### 1.2 iOS 字体（`MobileType`，全部 Dynamic Type）

| 位置 | 令牌 |
|---|---|
| 页面大标题 | 系统 `.navigationTitle` + `.navigationBarTitleDisplayMode(.large)`，不自绘 |
| 主机行名称 | `MobileType.headline`（17 semibold） |
| 主机行指标标签 / 百分比 | `MobileType.caption` / `MobileType.captionStrong` + `.monospacedDigit()` |
| 筛选胶囊 | `MobileType.subheadlineStrong` |
| 分组标题 | `MobileType.footnoteStrong`（关注组用 `amber`） |
| 指标格大数字 | `MobileType.tileMetric`（title2 rounded bold） |
| 指标格副文字 | `MobileType.caption` |
| 告警行主机 / 详情 / 时间 | `bodyStrong` / `footnote` / `footnote` |
| 终端会话标签 | `subheadline`（选中 `subheadlineStrong`） |
| 键盘工具栏 | `footnoteStrong`，固定不随 Dynamic Type 放大超过 `.xLarge`（`.dynamicTypeSize(...DynamicTypeSize.xLarge)`） |

### 1.3 iOS 间距 / 尺寸（新增 `MobileMetrics`）

| 名称 | 值 |
|---|---|
| 页面左右边距 | 16 |
| 分组卡片圆角 | 14（设置、告警用系统 `insetGrouped`，不手写） |
| 指标格圆角 / 内边距 | 14 / 12 |
| 主机行上下内边距 | 12；行内两行间距 6；指标组间距 14 |
| 状态点 | 8 × 8 |
| 迷你曲线 | 56 × 18，线宽 1.6，最近 30 个真实样本 |
| 小条 | 4 格，每格 5 × 9，间距 2，圆角 1；点亮格数 = `max(1, round(v / 25))` |
| 最小点击区 | 44 × 44（视觉更小时用 `contentShape` 扩） |
| 「打开终端」按钮 | 高 52，圆角 14，距底部安全区 12 |
| 终端键盘工具栏按键 | 高 38，圆角 7，9 列等宽，间距 4 |

### 1.4 手表令牌（`Watch/Shared/WatchDesign.swift`）

| 令牌 | 值 | 说明 |
|---|---|---|
| `WatchPalette.accent` | 保留现值（≈ `#C9ED6B`） | 原型 `#C6F432` 只是近似，以现有为准 |
| `WatchPalette.warning` | 保留 | 关注 |
| `WatchPalette.critical`（新增） | `#FF6B5E` | 离线 |
| `WatchPalette.surface` | 保留 | 行背景 |
| `WatchPalette.track`（新增） | `white 12%` | 圆环底轨 |
| 字体 | 全部系统样式：`.title3.bold()` 页面标题、`.headline` 主机名、`.footnote` 说明；数字 `.monospacedDigit()`，圆环内数字 `.system(.title3, design: .rounded).bold()` |
| 行 | 高 ≥ 44pt（原型 2× 画为 64），圆角 10 |
| 圆环 | 总览 56pt / 线宽 6；详情 46pt / 线宽 5.5；迷你 14pt / 线宽 2.5 |

---

## 2. 动效规范（Apple 原生动画）

### 2.1 原则

1. 只用系统动画：SwiftUI spring（`.smooth`、`.snappy`、`.bouncy`）、`contentTransition`、`symbolEffect`、`matchedGeometryEffect`、`navigationTransition`、`sensoryFeedback`、`phaseAnimator`。不引第三方库，不写手动 `CADisplayLink`。
2. 新建 `iOS/Shared/MobileMotion.swift`（手表新建 `Watch/Shared/WatchMotion.swift`）集中定义：
   ```swift
   enum MobileMotion {
       static let select   = Animation.snappy(duration: 0.25)      // 筛选、标签切换
       static let content  = Animation.smooth(duration: 0.35)      // 列表增删、分组变化
       static let value    = Animation.smooth(duration: 0.45)      // 数字、小条、曲线
       static let press    = Animation.snappy(duration: 0.15)      // 按压
       static let drawIn   = Animation.smooth(duration: 0.8)       // 圆环首次绘制
   }
   ```
   以及 `PressableButtonStyle`（按下缩放 0.97、透明度 0.9，`MobileMotion.press`）和 `.motionAware(_ animation:value:)` 修饰器（读取 `accessibilityReduceMotion`，开启时把位移 / 缩放 / 绘制动画替换为 0.2s 淡入淡出或直接无动画）。
3. **数据刷新不能让整个列表一起动**。每 3 秒轮询只对**变了的值**做动画：动画挂在行内具体视图上（`.animation(MobileMotion.value, value: host.cpuPercent)`），**禁止** `withAnimation { catalog = new }` 包住整份数据。
4. 被动数据变化不震动；只有用户操作触发触感。
5. 「减少动态效果」开启：无缩放、无位移、无圆环绘制、无缩放转场；保留淡入淡出与数字滚动（`numericText` 本身不算位移）。
6. 主线程预算：任何动画期间滚动列表保持 60fps（ProMotion 设备 120fps）。T19 用 Instruments「SwiftUI」模板抽查服务器列表 50 台主机滚动与刷新，写进报告。

### 2.2 iOS 逐项动效

| 场景 | 实现 | 参数 | 触感 |
|---|---|---|---|
| 筛选胶囊切换 | 选中底色用 `matchedGeometryEffect(id: "chipBG", in: ns)` 在胶囊间滑动；计数 `.contentTransition(.numericText())` | `MobileMotion.select` | `.sensoryFeedback(.selection, trigger: filter)` |
| 筛选后列表变化 | 行 `.transition(.opacity.combined(with: .move(edge: .top)))`，分组出现 / 消失同样过渡 | `MobileMotion.content` | — |
| 主机进入 / 离开「需要关注」 | `List` 用稳定 `hostID`，分组变化由系统动画移动行；只在**分组成员变化**时 `withAnimation(MobileMotion.content)` | — | — |
| 百分比变化 | `Text(value, format:)` + `.contentTransition(.numericText(value: v))` | `MobileMotion.value` | — |
| 小条点亮格变化 | 每格颜色 / 不透明度插值 | `MobileMotion.value` | — |
| 迷你曲线新样本 | 自定义 `Shape` 实现 `animatableData`（点数组用 `AnimatableVector`），或用 Swift Charts `LineMark` + `.animation(MobileMotion.value, value: samples)` | — | — |
| 状态点变色（正常→关注→离线） | 颜色插值；变为关注 / 离线时状态点播放一次 `phaseAnimator([1, 1.6, 1])` 缩放光晕（外圈同色 30% 不透明度） | 每相位 0.3s，仅一次 | — |
| 下拉刷新 | 系统 `.refreshable` | — | 完成：`.sensoryFeedback(.success, trigger: lastRefreshAt)`；失败 `.error` |
| 行右滑 / 长按菜单 | 系统 | — | 系统 |
| 主机行 → 详情 | iOS 18：行加 `.matchedTransitionSource(id: hostID, in: ns)`，目标 `.navigationTransition(.zoom(sourceID: hostID, in: ns))`；iOS 17：系统 push | — | — |
| 详情 1h / 24h 切换 | 系统 `Picker(.segmented)`；图表 `.animation(MobileMotion.content, value: range)`，24h 数据降采样后再动画 | — | `.selection` |
| 指标格数字 | `numericText` | `MobileMotion.value` | — |
| 「打开终端」按钮 | `PressableButtonStyle`；iOS 18 按钮作为 `matchedTransitionSource`，`fullScreenCover` 内容 `.navigationTransition(.zoom(...))`；iOS 17 系统上滑 | — | `.impact(weight: .medium)` |
| 终端会话标签切换 | 选中下划线 `matchedGeometryEffect(id: "tabUnderline")`；终端区域 `TabView(.page)` 系统滑动 | `MobileMotion.select` | `.selection` |
| 会话连接中 | 状态点 `phaseAnimator([0.35, 1])` 呼吸，`repeating`，每相位 0.6s | — | — |
| 连接成功 / 断开 | 点变色；断开时顶部横幅 `.transition(.move(edge: .top).combined(with: .opacity))` | `MobileMotion.content` | 断开：`.warning`（用户正在看这个会话时） |
| 键盘工具栏按键 | 按下缩放 0.92（UIKit 实现：`UIView.animate(withDuration: 0.12)` 或 `UIViewPropertyAnimator` spring） | — | `UIImpactFeedbackGenerator(.light)`；Ctrl 粘滞切换用 `UISelectionFeedbackGenerator` |
| 捏合字号 | 实时缩放；屏幕中央浮层「14 pt」`.transition(.opacity.combined(with: .scale(0.9)))`，松手 0.8s 后消失 | `MobileMotion.select` | 到达最小 / 最大字号：`.rigid` 一次 |
| 告警新条目 | `.transition(.push(from: .top))` | `MobileMotion.content` | — |
| 告警 Tab 角标 | `.badge(count)`（系统） | — | — |
| 告警行 → 主机详情 | 切 Tab 后 push；不做跨 Tab 缩放转场 | — | — |
| 设置「立即推送至手表」 | 按钮内容：图标 → `ProgressView` → `checkmark` 用 `.contentTransition(.symbolEffect(.replace))`，完成后 `.symbolEffect(.bounce, value:)` | — | 成功 `.success`；失败 `.error` |
| Apple Watch 状态行 | 同步中状态点 `phaseAnimator` 呼吸；文字 `.contentTransition(.interpolate)` | — | — |
| 空状态 | `ContentUnavailableView`；首次加载图标 `.symbolEffect(.pulse)` | — | — |
| 加载骨架 | 首次无缓存时行用 `.redacted(reason: .placeholder)` + `phaseAnimator` 透明度 0.5↔1 | 每相位 0.8s | — |
| Tab 切换 | 系统 `TabView`，不自定义 | — | — |

### 2.3 手表逐项动效

| 场景 | 实现 | 参数 | 触感 |
|---|---|---|---|
| 总览圆环首次出现 | 三段 `Circle().trim(from:to:)` 从 0 画到目标值，依次延迟 0 / 0.1 / 0.2s | `.smooth(duration: 0.8)` | — |
| 总览数据变化 | `trim` 插值；中心数字 `numericText` | `.smooth(duration: 0.45)` | — |
| 迷你圆环 | 值变化时 `trim` 插值；首次出现不画（避免列表一屏几十个同时动） | `.smooth(duration: 0.45)` | — |
| 详情大圆环 | 进入页面依次绘制 CPU / 内存 / 磁盘，延迟 0 / 0.08 / 0.16s；超阈值时颜色在绘制结束时渐变到 `warning` | `.smooth(duration: 0.8)` | 有超阈值项时进入页面 `.sensoryFeedback(.warning)` 一次 |
| 「立即同步」 | 图标 `arrow.triangle.2.circlepath`：watchOS 11 `.symbolEffect(.rotate)`，watchOS 10 `.symbolEffect(.pulse)`；完成后 `.contentTransition(.symbolEffect(.replace))` 换 `checkmark` 1.2s 再换回 | — | 成功 `.success`，失败 `.failure` |
| 连接状态变化 | 点颜色插值 + 文字 `.contentTransition(.interpolate)` | `.smooth` | — |
| 列表 / 页面切换 | 系统 `NavigationStack`、`List`；表冠滚动系统处理 | — | 系统 |
| 表盘组件 | 允许加 `.contentTransition(.numericText())` 与 `.invalidatableContent()`；**不改时间线与数据逻辑** | — | — |

---

## 3. 交互细节

### 3.1 iOS

- 服务器页：
  - 搜索：`.searchable(text:placement: .navigationBarDrawer(displayMode: .automatic))`，按名称 / 地址 / 标签模糊匹配；搜索时隐藏「需要关注」分组，结果按名称排序。
  - 筛选与搜索可叠加；筛选状态存 `@SceneStorage`。
  - 右滑：「终端」（绿色，`terminal` 图标）、「更多」（灰色，打开与长按相同的菜单）。
  - 长按菜单：打开终端、查看详情、复制地址、编辑 SSH 配置、（本地主机）删除（destructive，二次确认）。菜单带 `.contextMenu(menuItems:preview:)` 预览：主机详情缩略。
  - 主机名过长：单行 `.truncationMode(.middle)`（保留前后缀，如 `prod-…-01`）。
  - 下拉刷新期间不清空列表。
- 主机详情：
  - 导航栏标题 = 主机名（inline），返回按钮系统；右上「⋯」`Menu`。
  - 无历史数据：图表区显示「正在收集数据」+ 当前值，不画假曲线。
  - 离线主机：顶部状态行改 `coral`「离线 N 分钟 · 最后数据 12:03」，指标格显示最后值并降低不透明度 0.5，主按钮仍可点（尝试连接）。
- 终端：
  - 全屏终端顶栏：关闭（返回来源页）/ 标签条（横向滚动，自动滚到选中项）/ 新建 / 更多。
  - 标签长按：重命名、复制主机地址、断开。
  - 切到后台超过 30 秒再回来：显示「重新连接中」横幅并自动重连（沿用现有重连逻辑，只加 UI）。
- 告警：
  - 行左滑「标记已读」；顶部 `Menu` 筛选「全部 / 未恢复 / 已恢复」。
  - 时间：今天内显示 `HH:mm`，昨天显示「昨天」，一周内显示星期，更早显示 `M月d日`。
- 设置：
  - 账号行显示服务器域名 + 「已加密 / 未加密」（HTTP 时 `amber`）。
  - 所有子页用系统 `Form` / `List(.insetGrouped)`。

### 3.2 手表

- 首页：未配对时整页只显示引导；已配对时总览分组 + 主机分组 + 页脚（同步时间 · 通道）。
- 总览分组点按 → 滚动到第一台关注主机（`ScrollViewReader`）。
- 主机行点按 → 详情；详情底部「设为表盘主机」按钮（已是表盘主机时显示「表盘主机 ✓」，禁用）。
- 右上同步按钮 → 同步状态页（sheet）；页内「高级」push 到诊断页。
- 表冠：列表、详情都靠系统滚动；不劫持表冠。

---

## 4. 各屏状态清单（每个都要 `#Preview`）

| 屏幕 | 必须覆盖的状态 |
|---|---|
| 服务器列表 | 首次加载（骨架）· 正常（有关注 + 无关注两种）· 只有离线 · 0 台（未登录）· 0 台（已登录）· 200 台 · 搜索无结果 · 网络错误横幅（保留旧数据）· 演示模式 · Dynamic Type AX3 |
| 主机行 | 正常 · 关注（任一指标 ≥ 90）· 离线 · 无数据（`noData`，灰色「等待数据」）· 名称超长 · AX3（指标三组改为纵向排列） |
| 主机详情 | 正常 · 关注 · 离线 · 无历史 · 未配置 SSH（主按钮文案变化） |
| 终端启动页 | 无会话 · 有会话 · 无最近连接 |
| 全屏终端 | 连接中 · 已连接 · 断开横幅 · 3 个以上会话（标签滚动）· 横屏 · 捏合字号浮层 |
| 告警 | 空（一切正常）· 今天 + 更早 · 只有恢复事件 |
| 设置 | 已登录 HTTPS · 已登录 HTTP（警告条）· 未登录 · 手表未配对 / 未安装 / 已连接 |
| 手表首页 | 未配对 · 正常 · 全部正常（无关注，显示「全部正常」）· 全部离线 · 30 台 · 数据过期 |
| 手表详情 | 正常 · 关注 · 离线 · 过期 · 无曲线数据 |
| 手表同步页 | iPhone 已连接 · 仅后台 · 云端 · 未配对 · 同步中 · 同步失败 |

---

## 5. 截图与对比

- T0 新增 `scripts/render-prototype.sh`：用本机 Chrome headless 把 `IOS-WATCH-PROTOTYPE.html` 渲染到 `build/prototype/ios-watch-prototype.png`（2× 缩放，窗口 2280×1900）。
- T20 新增 `scripts/screenshot-ios.sh`：
  1. `xcrun simctl` 启动 iPhone 16 Pro 模拟器（找不到则用任一可用 iPhone），`build-ios.sh` 产物安装。
  2. App 支持启动参数 `--demo --screen=<fleet|detail|terminal|alerts|settings> [--appearance=dark|light] [--dynamic-type=<size>]`，直接进入对应屏幕（仅 DEBUG 生效）。
  3. 逐屏截图到 `build/ios-screenshots/<screen>-<appearance>.png`。
- 手表沿用 `scripts/render-watch-design.sh`，扩展输出首页 / 详情 / 同步页三屏（`build/watch-design-preview/`）。
- 报告里给出每屏「原型截图 vs 实现截图」路径与差异说明。

---

## 6. 任务表

### S3 · iOS

| # | 任务 | 文件 | 验收 |
|---|---|---|---|
| T0 | 原型渲染脚本 | `scripts/render-prototype.sh` | 运行后生成 PNG |
| T1 | 颜色 / 字体 / 尺寸令牌按第 1 节更新；新增 `HostHealth` | `iOS/Shared/MobileSharedDesign.swift`、`Stores/FleetStore.swift` | 编译通过；视图中无硬编码颜色与阈值（`grep -rn "Color(red" iOS/SSHMonIOS` 为空） |
| T2 | 动效基础：`MobileMotion`、`PressableButtonStyle`、`motionAware` | 新 `iOS/Shared/MobileMotion.swift` | 单测：减少动态效果开启时 `motionAware` 返回淡入淡出 |
| T3 | `FleetHostRow` + `MiniSparkline`（可动画 Shape）+ `MetricBars`；删除 `FleetHostCard`、`FleetSpotlightCard` | `Fleet/FleetHostRow.swift`（新）、`Fleet/MiniSparkline.swift`（新） | 第 4 节主机行全部 Preview |
| T4 | 服务器列表：系统大标题、搜索、筛选胶囊（matchedGeometry）、分组、页脚、空 / 错误 / 骨架状态、右滑与长按菜单 | `Fleet/FleetListView.swift` | 第 4 节列表全部 Preview；2.2 表中前 8 项动效 |
| T5 | 主机详情：状态行、分段、Swift Charts 双线、指标格、信息分组、底部固定主按钮、iOS 18 缩放转场 | `Fleet/FleetHostDetailView.swift`、`FleetWorkloadsCard.swift` | Preview + 动效 |
| T6 | 终端启动页（List 三段） | `Terminal/TerminalWorkspaceView.swift` | Preview |
| T7 | 全屏终端视觉：材质顶栏、标签状态点与下划线、断开横幅、捏合浮层、iOS 18 缩放进入 | `Terminal/TerminalTabStrip.swift`、`TerminalWorkspaceView.swift` | Preview + 动效 |
| T8 | 键盘工具栏：9 键布局、按压动画、触感、Ctrl 粘滞高亮 | `Vendor/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift`（只动工具栏部分） | 模拟器手测截图 |
| T9 | 告警收件箱：分组、图标、时间格式、跳转、左滑已读、筛选菜单 | `MobileAlertsView.swift` → 拆 `Alerts/AlertsInboxView.swift`、`Alerts/AlertRow.swift` | Preview；时间格式单测 |
| T10 | 设置：系统分组列表、账号行（加密状态）、Apple Watch 状态行；诊断移入 `WatchDiagnosticsView` | `MobileSettingsView.swift`、`Settings/*`、新 `Settings/WatchDiagnosticsView.swift` | Preview 全状态 |
| T11 | 浅色模式与对比度检查；Dynamic Type AX3 布局修正 | 以上全部 | 报告附对比度结果 |
| T12 | 性能检查：Instruments 抽查 + 3 秒刷新时终端无重绘（S1 已做计数，复测） | — | 报告附结论 |
| T20 | iOS 截图脚本与 DEBUG 启动参数 | `scripts/screenshot-ios.sh`、`SSHMonIOSApp.swift` | 生成 10 张截图（5 屏 × 深浅） |

### S4 · 手表

| # | 任务 | 文件 | 验收 |
|---|---|---|---|
| W1 | 令牌（1.4）+ `WatchMotion` | `Watch/Shared/WatchDesign.swift`、新 `Watch/Shared/WatchMotion.swift` | 编译 |
| W2 | 圆环组件：`WatchRing`（单值）、`WatchOverviewRing`（三段），支持首次绘制与值动画、减少动态效果退化 | `Watch/Shared/WatchDesign.swift` 或新 `WatchRings.swift` | Preview |
| W3 | 首页：未配对引导、总览分组、主机行（迷你圆环）、页脚、滚动到关注主机 | `Watch/SSHMonWatch/WatchViews.swift`（拆出 `WatchHomeView.swift`） | 第 4 节全部 Preview |
| W4 | 主机详情：大圆环依次绘制、趋势、网络温度、过期提示、设为表盘主机 | 拆出 `WatchHostDetailView.swift` | Preview |
| W5 | 同步页 + 「高级」诊断页；同步按钮动效与触感 | 拆出 `WatchSyncView.swift`、`WatchAdvancedView.swift` | Preview |
| W6 | 表盘组件颜色统一 + `numericText`（不改数据逻辑） | `Watch/SSHMonWatchWidget/SSHMonWatchWidget.swift` | `render-watch-design.sh` 出图 |
| W7 | 扩展 `render-watch-design.sh` 输出三屏 | `scripts/render-watch-design.swift` | 生成 PNG |

---

## 7. 完成标准

1. 第 0 节命令全部通过。
2. 第 4 节所有状态都有 Preview，深浅各一。
3. 第 2 节每一项动效都已实现，并在报告里逐项打勾；「减少动态效果」开启时逐项说明退化效果。
4. `build/ios-screenshots/` 与 `build/watch-design-preview/` 截图与原型对比无明显偏差（颜色、层级、间距），差异已在报告说明。
5. Instruments 抽查：50 台主机列表滚动无掉帧，3 秒刷新不触发终端重绘。
