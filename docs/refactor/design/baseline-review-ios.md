## Design review: AirTTY iOS Home (`CockpitInboxView` / `RootTabShell`, P0-02 Baseline)

> **基线日期**：2026-12-08（基线提交 `338fd38`，重构阶段 0；只记录，不修改界面）
> **审查依据**：`.claude/skills/apple-design/SKILL.md`（commit `f3379aca`）+ `references/code-audit.md` + `docs/refactor/PLAN.md` 第 5 节
> **平台与框架**：iOS / iPadOS（SwiftUI + UIKit，`TabView(.sidebarAdaptable)`；默认启动 Tab `MobileTab.inbox` → `CockpitInboxView`）
> **应用类别与受众**：面向开发者的移动端 SSH / Mesh 终端监控与 AI Agent 审批收件箱
> **审查材料与范围限制**：静态源码审查（主文件见文末索引），未在真机/模拟器或 Xcode Device Hub（含 iPhone Duo 外屏/内屏/半折/Split View）运行截屏。颜色对比度均由 `App/Shared/iOS/Design/MobilePalette.swift` 的 Hex 数值精确计算；Dynamic Type AX5 换行截断、Liquid Glass 滚动边缘效果与触觉反馈标记为「未实机验证（unverified）」。
> **已加载 HIG 参考**：`accessibility.md`、`typography.md`、`color.md`、`layout.md`、`dark-mode.md`、`writing.md`、`designing-for-ios.md`、`designing-for-iphone-duo.md`、`liquid-glass.md`、`tab-bars.md`、`toolbars.md`、`sheets.md`、`buttons.md`、`code-audit.md`。

### Summary

当前 iOS 首页（默认启动 Tab「待处理」`CockpitInboxView` 及宿主 `RootTabShell`）在基础平台现代性上做得不错：采用了 iOS 26+ `TabView(.sidebarAdaptable)`、`.tabBarMinimizeBehavior(.onScrollDown)`、独立 `.search` 角色 Tab、基于 `Font.TextStyle` 的 `MobileType` Dynamic Type 体系，以及 `44×44pt` 最小触控区。但基线存在 **Critical**（`MobilePalette` 缺少 Increase Contrast 颜色变体且浅色下禁用发送按钮对比度仅 `1.48:1`、首屏麦克风按钮名不副实仅聚焦输入框、无障碍模式下卡片内多处图标不随 Dynamic Type 缩放且审批命令强截断）与多项 **High**（单页堆叠 7 类异构区块且首屏置顶后端不存在的 Autopilot 输入条、应用内强制 `.preferredColorScheme` 覆写、6+ 个并发 `.sheet` 修饰符、工具栏仅图标无标题、Tab 图标未优先实心、`scrollIndicators` 隐藏、信息架构与 `PLAN.md §5.4` 错位）问题。**Overall rating: Critical issues**（Critical: 2, High: 7, Medium: 5, Low: 2）。

**设计主张（Thesis）**：打开手机即可在 30 秒内拍板待审批操作、扫一眼异常，并一键续接最近活跃终端。当前最清晰的元素是 `CockpitApprovalCard`（倒计时 + 等宽脱敏命令 + Tier C 禁止内联放行）；但首屏同时塞入 Autopilot 输入框、决策门、DAG 编排、Autopilot 验收摘要、AIOps 巡检、系统告警与最近终端共 7 类区块，加上未接通的 `/api/v1/autopilot/runs` 后端，削弱了「高信噪比收件箱」的聚焦感。

---

### Critical

1. **`MobilePalette` 缺失 Increase Contrast 无障碍色板，且禁用发送按钮与浅色 Coral 按钮处于/低于对比度阈值** `[Critical · Lens 1: Accessibility]`
   - **What**：
     - `App/Shared/iOS/Design/MobilePalette.swift:6-10` 的 `dynamic(light:dark:)` 仅检查 `traits.userInterfaceStyle == .dark`，完全忽略 `traits.accessibilityContrast == .high`（与 macOS `AirTTYPalette` 形成明显断层；iOS 仅 `MobileBentoSurface.swift:18` 增加了卡片描边，文字/信号色均无高对比变体）。
     - `CockpitInboxSections.swift:64-65`：Autopilot 输入条未输入时的禁用发送按钮（白色 `arrow.up` `#FFFFFF` 叠在 `muted.opacity(0.28)` 合成于 `#FFFFFF` 卡片上 = `#D2D5D9`），浅色对比度仅 **1.48:1**（深色为 `11.67:1`）。
     - `CockpitApprovalCard.swift:116-117, 143-144`：「拒绝」按钮前景 `MobilePalette.coral`（`#C82323`）在 `coral.opacity(0.14)` 合成于 `#FFFFFF` 上 = **4.50:1**（精确值 `4.4961:1`，紧贴 4.5:1 下限；因使用 `.footnoteBold` 满足 Bold `3:1`，但在非 Bold 标签上会跌破 `4.5:1`）。
     - `MobilePalette.swift:41-50`：全部表面与文字使用硬编码 Hex（如 `#000000`、`#15171B`、`#F2F3F7`），未采用 iOS 系统动态色（`systemGroupedBackground` / `secondarySystemGroupedBackground` / `label` / `secondaryLabel`），无法自动响应系统 base/elevated 层级与 Increase Contrast。
   - **Why**：
     - `color.md › Best practices`: "If you define a custom color, make sure to supply light and dark variants, and an increased contrast option for each variant that provides a significantly higher amount of visual differentiation."
     - `accessibility.md › Vision`: "Prefer system-defined colors. … ensure it at least provides a higher contrast color scheme when the system setting Increase Contrast is turned on."
     - `dark-mode.md › Mobile (iOS, iPadOS)`: "Prefer the system background colors. … Using a custom background color can make it harder for people to perceive these system-provided visual distinctions."
   - **Fix**：为 `MobilePalette.dynamic` 增加 `accessibilityContrast == .high` 分支（或直接回退至 `UIColor.systemGroupedBackground` / `secondarySystemGroupedBackground` / `label` / `secondaryLabel`）；禁用发送按钮在浅色下改为 `MobilePalette.secondary` 图标配 `MobilePalette.elevated` 实底（`>= 4.5:1`）。

2. **首屏多处关键图标与控件使用固定 `.system(size:)` 且非按钮点击区/截断策略在 AX 大字号下易丢失关键信息** `[Critical · Lens 1: Accessibility]`
   - **What**：
     - `CockpitInboxView.swift:255, 282, 296, 318`、`CockpitApprovalCard.swift:36, 124`、`CockpitInboxSections.swift:21, 40, 60, 100, 178` 中的功能性 SF Symbol 全部使用固定 `.font(.system(size: 12–22))`，不随 Dynamic Type 放大。
     - `CockpitInboxView.swift:288`（告警消息）、`CockpitInboxSections.swift:106, 111, 183`（终端名称/PTY 状态）、`CockpitApprovalCard.swift:50, 65, 79`（分支、Agent/风险层、目标路径）均硬编码 `.lineLimit(1)`；且 `CockpitInboxSections.swift:147` 的 `"全部终端"` 按钮未设置 `minHeight: 44pt`（`MobileMetrics.minTapSize`），实际点击高度仅 ~`16pt`（低于 iOS 最低 `28×28pt` 控件尺寸！）。
     - `CockpitApprovalCard.swift:34-56` 头部 `HStack`（图标 + 标题 + 分支胶囊 + 倒计时胶囊）未像 `actionRow` 那样在 `dynamicTypeSize.isAccessibilitySize` 时折行堆叠，在 AX3–AX5 下必然严重挤压截断（实际像素截断标记为 unverified）。
   - **Why**：
     - `accessibility.md › Mobility`: "iOS, iPadOS | Default control size 44x44 pt | Minimum control size 28x28 pt."
     - `typography.md › Supporting Dynamic Type`: "Increase the size of meaningful interface icons as font size increases. … Keep text truncation to a minimum as font size increases. … Consider adjusting your layout at large font sizes."
   - **Fix**：`"全部终端"` 按钮补齐 `frame(minWidth: 44, minHeight: 44)`；功能性图标改用语义 `Font.TextStyle` 或 `@ScaledMetric`；`CockpitApprovalCard` 头部在 `isAccessibilitySize` 时切换垂直堆叠，放宽关键告警/路径行数限制。

---

### Improvements

1. **首页顶置未接通后端的 Autopilot 输入栏，且麦克风按钮为误导性交互** `[High · Lens 4: Interaction & PLAN.md §1.4]`
   - **What**：
     - `CockpitInboxView.swift:68-73` 将 `CockpitAutopilotPromptBar` 置于首屏最顶部（甚至高于待拍板审批卡片！）；而 `PLAN.md §0` 已确认 iOS 调用的 `/api/v1/autopilot/runs` 服务端端点不存在，用户提交必然失败。
     - `CockpitInboxSections.swift:36-48` 展示显眼的 `mic.fill` 圆形按钮，但点击仅执行 `isFocused = true`（弹出键盘，并未启动语音听写），虽有 `accessibilityLabel("聚焦输入框以使用系统听写")`，视觉用户会误以为点击即开始录音。
   - **Why**：
     - `layout.md › Visual hierarchy`: "Order content by relative importance. … place the most important items near the top and leading side of the window or display."
     - `buttons.md › Content`: "Ensure that each button clearly communicates its purpose."
     - `writing.md › Best practices`: "Be clear. Choose words that are easily understood and convey the right thing."
   - **Fix**：阶段 4.0 移除未接通的 Autopilot 输入栏；将待拍板审批直接置顶；切勿用 `mic.fill` 伪装聚焦动作（iOS 系统键盘已内置听写键）。

2. **首页单页堆叠 7 类异构内容，违反渐进披露与「先看到要处理的事」主张** `[High · Lens 3: Visual design and craft]`
   - **What**：`CockpitInboxView.swift:50-182` 在同一条 `ScrollView` 内平铺：4 个独立状态横幅 + Autopilot 输入栏 + 空态卡 + 待拍板审批 + 待拍板决策门 + 跨机 DAG 编排 + Autopilot 验收摘要 + AIOps 只读巡检 + 系统告警 + 最近活跃终端（+ 顶部 `safeAreaInset` Handoff 横幅）。4 个状态横幅使用 `if` 独立并列而非合并队列，极端情况下顶部可同时出现 5 条横幅。且与 `PLAN.md §5.4` 定稿的 iPhone 4 标签架构（收件箱 / Workspace / 设备 / 设置）不同步。
   - **Why**：
     - `designing-for-ios.md › Best practices`: "Help people concentrate on primary tasks and content by limiting the number of onscreen controls while making secondary details and actions discoverable with minimal interaction."
     - `layout.md › Visual hierarchy`: "Use progressive disclosure to make layouts cleaner and easier to interact with."
   - **Fix**：阶段 4 重构为纯净「收件箱」（仅审批、等待输入、需要你、失败告警），删除 DAG/Autopilot/AIOps 假卡片；状态反馈合并为单条可关闭提示条。

3. **提供应用内独立外观切换，在根壳层及每个 `.sheet` 重复注入 `.preferredColorScheme`** `[High · Lens 2: Platform conventions]`
   - **What**：`SSHMonIOSApp.swift:244, 255, 261, 266, 271, 277, 285` 在 `RootTabShell`、`fullScreenCover` 与 5 个 `.sheet` 上全部强行注入 `.preferredColorScheme(model.appearanceMode.colorScheme)`。
   - **Why**：
     - `dark-mode.md › Best practices`: "Avoid offering an app-specific appearance setting. … Worse, they may think your app is broken because it doesn’t respond to their systemwide appearance choice."
   - **Fix**：移除 App 级浅色/深色覆写，直接遵循系统 Appearance（仅保留终端画布配色选择）。

4. **根视图与首页共挂载 8+ 个独立 `.sheet` 修饰符，无互斥状态机** `[High · Lens 2 & Lens 4]`
   - **What**：`SSHMonIOSApp.swift:258-287` 挂载 5 个 `.sheet(item:)` + `MobileEcosystemSheetsModifier`；`CockpitInboxView.swift:236-248` 又挂载 2 个 `.sheet(...)`（新建会话与快捷回复），若推送深链或审批详情与新建会话同时触发，会产生 sheet 竞争或叠层关闭困惑。
   - **Why**：
     - `sheets.md › Best practices`: "Display only one sheet at a time from the main interface."
   - **Fix**：收敛为单一 `enum ActiveMobileSheet: Identifiable` 路由，并确保推送打开审批详情前先关闭已有 sheet。

5. **工具栏按钮仅传 `Image(systemName:)` 而未提供 `Label` 标题（影响 iPhone Duo 竖向工具栏与溢出菜单）** `[High · Lens 2: Platform conventions / iPhone Duo]`
   - **What**：`CockpitInboxView.swift:207-217` 的顶部右侧按钮仅使用 `Image(systemName: "plus")`（尽管有 `.accessibilityLabel("新建终端会话")`），未使用 `Label("新建终端会话", systemImage: "plus")`。同时未设置 `ToolbarItemVisibilityPriority`。
   - **Why**：
     - `designing-for-iphone-duo.md › Vertical controls`: "Provide both a title and a symbol for each toolbar item that isn’t text-only. … Include a title even when an item shows a symbol, because the system uses the title in overflow menus and expanded forms."
     - `code-audit.md › iPhone Duo readiness in code`: "Toolbar items with a symbol and no title: `Image(systemName:)` alone … Give both, for example with `Label`."
   - **Fix**：替换为 `Label("新建终端", systemImage: "plus")`。

6. **双端色板与审批卡结构不统一（iOS 品牌主色为蓝色，macOS 为薄荷绿；缺「本工作区总是允许」）** `[High · Lens 3: Visual design and craft & PLAN.md §5.2]`
   - **What**：
     - iOS `MobilePalette.accent` / `ctaFill` 为蓝色 `#2563EB`（`MobilePalette.swift:41, 52`），macOS `AirTTYPalette.Signal.mint` 为薄荷绿 `#0A6B47`/`#7DE3AD`（`Appearance.swift:185`）；iOS 待审批色 `amber`（`#A15C00`/`#F59E0B`）与 macOS `copper` 也不同源。
     - `CockpitApprovalCard`（`line 135-177`）提供 `[拒绝] [允许本次] [回复]`，缺少 `PLAN.md §5.2` 第 3 条要求的「允许 / 拒绝 / 本工作区总是允许」三选一结构与所属 Workspace 标识；Tier C 下「查看全文确认」按钮使用 `destructiveFill`（实心红色 `#C82323`），易将「查看详情」误读为「立即破坏性执行」。
   - **Why**：
     - `color.md › Best practices`: "Avoid using the same color to mean different things."
     - `buttons.md › Role`: "Don’t assign the primary role to a button that performs a destructive action, even if that action is the most likely choice."
   - **Fix**：阶段 5 将 `MobilePalette` 与 `AirTTYPalette` 合并为跨平台共享 token；审批卡统一三端字段与操作结构；「查看全文确认」改为中性或次级强调样式（红色仅用于确认拒绝或真正破坏性操作）。

7. **同一 `amber` / `coral` 颜色复用在多种非审批状态上，且 Section 标题使用 5 种不同彩虹色** `[High · Lens 3: Visual design and craft]`
   - **What**：`CockpitInboxView.swift:83-167, 275` 中相邻区块标题分别使用 Coral/Amber（审批）、Amber（决策门）、Blue（DAG）、Emerald（Autopilot）、Cyan（AIOps）、Amber（告警）、Gray（最近终端）——5 种强调色铺满一屏；同时 `MobilePalette.amber` 既代表待审批又代表 CPU/内存高负载与系统告警。
   - **Why**：
     - `color.md › Best practices`: "Avoid using the same color to mean different things."
     - `liquid-glass.md › Color on glass`: "Keep brand color off most controls and save it for primary actions and status indicators."
   - **Fix**：区块标题统一使用低对比中性色 `secondaryLabel`（仅「需要你」徽章/计数使用唯一强调色）。

8. **Tab 栏图标使用线框变体而非实心变体，且 iOS <26 降级路径缺少「搜索」Tab** `[Medium · Lens 2: Platform conventions]`
   - **What**：`SSHMonIOSApp.swift:295-315` 与 `328-346` 使用 `tray.and.arrow.down`、`terminal`、`gearshape`（注意 SwiftUI 在 iOS 选中态会自动尝试 `.fill` 变体，但 `terminal` 等默认声明为描边）；且 `legacyTabView`（`line 327`）只有 4 个 Tab，完全丢失了 `FleetSearchTabView`（`iOS 26+` 有 5 个 Tab 含 `.search`）。
   - **Why**：
     - `tab-bars.md › Best practices`: "Prefer filled symbols or icons for consistency with the platform."
     - `tab-bars.md › Best practices`: "Don’t disable or hide tab bar buttons…"（跨版本功能缺失为一致性风险）。
   - **Fix**：显式核查各 Tab 图标实心渲染效果，确保支持的所有 iOS 版本均可到达搜索入口。

9. **审批按钮宽度不均且把破坏性「拒绝」与「允许本次」混用不同尺寸比例** `[Medium · Lens 3: Visual design and craft]`
   - **What**：`CockpitApprovalCard.swift:136-176` 中「拒绝」为 `minWidth: 64`、「允许本次」为 `maxWidth: .infinity`、「回复」为 `minWidth: 58`——三个并列操作宽度差异显著，用尺寸而非仅靠样式强调主选项。
   - **Why**：
     - `buttons.md › Style`: "Use style — not size — to visually distinguish the preferred choice among multiple options."
   - **Fix**：等宽排布或使用一致的按钮尺寸比例，仅通过 `.borderedProminent` vs `.bordered` 区分主次。

10. **强制隐藏主列表滚动指示条（`showsIndicators: false`）** `[Medium · Lens 4: Interaction]`
    - **What**：`CockpitInboxView.swift:49` `ScrollView(showsIndicators: false)`，在多张审批卡/告警/终端堆叠时用户无法感知页面长度与当前位置。
    - **Why**：`layout.md › Visual hierarchy` 与 iOS 列表/滚动反馈惯例（judgment：长内容收件箱应保留系统自动隐现滚动条，仅横向短芯片栏适合隐藏）。
    - **Fix**：移除 `showsIndicators: false`（或迁移至 `List` 以免费获得原生滑动操作 `swipeActions`）。

11. **使用 `ScrollView + VStack` 渲染交互列表，缺少 iOS 原生行滑动操作（Swipe Actions）** `[Medium · Lens 2: Platform conventions]`
    - **What**：`CockpitInboxView.swift:49-182` 与 `CockpitRecentTerminalsSection`（`line 152`）全部用手工 `VStack` + `Divider` 搭建，不支持单手滑动拒绝/归档/关闭终端。
    - **Why**：
      - `designing-for-ios.md › Best practices`: "…it’s especially important to let people swipe to navigate back or initiate actions in a list row."
    - **Fix**：最近活跃终端与可恢复会话行评估迁移至 `List(.insetGrouped)` 并提供 `.swipeActions`（同时保留长按/行内按钮作为无障碍替代）。

12. **空态文案泄露内部枚举 `rawValue` 与技术术语** `[Medium · Lens 5: Content and writing]`
    - **What**：
      - `CockpitInboxView.swift:261`：`"策略预设 \(cockpitStore.autoApprovalPreset.rawValue) · 已静默放行 …"` 直接输出内部枚举原始值（英文 snake/camel case）；
      - `CockpitInboxSections.swift:93`：`"12h PTY · 已收 …"` 暴露协议缩写 `PTY`；
      - `CockpitInboxView.swift:42`：硬编码 `"This Mac"` 未本地化；
      - `CockpitInboxView.swift:127, 139, 156`：`"DAG"`、`"Autopilot"`、`"AIOps"` 术语密集。
    - **Why**：
      - `writing.md › Getting started`: "Choose simple, plain language and write with accessibility and localization in mind, avoiding jargon…"
    - **Fix**：用本地化显示名替换 `.rawValue`；`"12h PTY"` 改为 `"可续接会话"`；`"This Mac"` 改为 `"这台 Mac"`。

13. **Tab 角标叠加三类不同紧急度的计数，稀释警示信号** `[Low · Lens 2: Platform conventions]`
    - **What**：`SSHMonIOSApp.swift:233-235` `inboxBadgeTotal` 将 `cockpitStore.inboxBadgeCount + orchestrationStore.inboxBadgeCount + alertStore.triggeredAlertCount` 相加；同时「终端」Tab 又独立显示 `waitingApprovalCount`（与「待处理」存在重复计数可能）。
    - **Why**：
      - `tab-bars.md › Best practices`: "Reserve badges for critical information so you don’t dilute their impact and meaning."
    - **Fix**：统一由 Go `EventBus` 输出去重后的「需要你」总数，避免同一审批在两个 Tab 重复挂红点。

14. **`CockpitInboxView.swift` 硬编码 `16pt` 水平边距与状态横幅不可手动关闭** `[Low · Lens 4: Interaction]`
    - **What**：`CockpitInboxView.swift:51-66, 315-329` 的 `statusBanner` 仅展示文本和图标，没有显式关闭按钮；若 `lastError` 未自动清除会一直占据顶部空间。
    - **Why**：
      - `accessibility.md › Cognitive`: "Prefer dismissing views with an explicit action."
    - **Fix**：为错误/反馈横幅添加 `×` 关闭按钮（或明确重试按钮）。

---

### Craft notes

- **Point of view（`Medium`）**：`CockpitApprovalCard` 的结构（风险图标 + 倒计时胶囊 + 等宽脱敏命令框 + Tier C 二次确认护栏）具备鲜明的「口袋里的值班审批台」定位，且同心圆角（`AirTTYDesignTokens.concentricInnerRadius`：`20pt` 外圆角 - `12pt` 内边距 → `8pt` 内圆角）体现了不错的细节打磨。但首页其余 6 个区块让整体滑向「通用暗黑仪表盘卡片墙」。
- **Liquid Glass & Code audit（`references/code-audit.md`）**：
  - 未检出 Apple Pay 自绘图标/按钮；
  - `Config/iOS-Info.plist` **未**设置 `UIDesignRequiresCompatibility`（合规）；
  - 未检出 `UIScreen.main` 或 `userInterfaceIdiom` 分支破坏 iPhone Duo 适配（合规）；
  - 滚动列表卡片均使用实色 `MobileBentoSurface`（`.serverCard()`），未在内容层滥用 `.glassEffect`（合规；`MobileGlassCard` 仅用于 `HostKeyModal` 与 `TwoFactorPromptModal`）；
  - 仍需在 **Xcode Device Hub** 实机验证 iPhone Duo 外屏、内屏、半折与 Split View（`code-audit.md` 要求，静态审查无法替代）。
- **Remove one accessory（`High`）**：直接移除首屏顶部的 `CockpitAutopilotPromptBar`（后端不存在且抢占审批主视觉位）。

---

### What works

- **现代 TabView 架构**：`SSHMonIOSApp.swift:294-318` 在 iOS 26+ 采用 `TabView` + `.tabViewStyle(.sidebarAdaptable)` + `.tabBarMinimizeBehavior(.onScrollDown)` + `role: .search` 独立搜索 Tab，天然支持 iPad 侧边栏转换与 Liquid Glass 浮动标签栏。
- **Dynamic Type 语义字体系统**：`MobileType`（`App/Shared/iOS/Design/MobileType.swift`）全量基于 `Font.TextStyle`（`.body`、`.subheadline`、`.footnote`、`.caption`、`.caption2`），并已在 `CockpitApprovalCard.actionRow`（`line 105-106`）使用 `dynamicTypeSize.isAccessibilitySize` 自动切换 `VStackLayout`。
- **隔离的 1 秒倒计时**：`ApprovalCountdownPill`（`CockpitApprovalCard.swift:182-200`）用独立 `TimelineView(.periodic(from: .now, by: 1.0))` 避免整页每秒重绘，且使用 `.monospacedDigit()` 防抖动。
- **触控尺寸与触觉反馈**：审批卡与最近终端行统一采用 `MobileMetrics.minTapSize = 44pt`，并配合原生 `.sensoryFeedback(...)` 与 `.motionAware(...)` 减弱动效封装。
- **非空白收件箱空态**：无待审批时展示 `quietInboxCard` 与「最近活跃终端」快捷续接，给予明确下一步。

---

### Platform notes & AirTTY「灵魂」基线核对（`PLAN.md §5.2`）

| # | 设计主张 | 当前基线状态 |
| --- | --- | --- |
| 1 | 终端是主角（功能层可用 Liquid Glass，内容层实色） | **达标**：内容卡片全部实色（`.serverCard()`），Tab 栏交由系统 Liquid Glass。 |
| 2 | 一眼知道谁需要我（一种强调色 + 图标 + 文字） | **未达标**：首页标题混用 5 种强调色；`amber` 与告警/高负载复用；与 macOS 色板不统一。 |
| 3 | 审批是招牌时刻（三端同构、三选一、倒计时） | **部分达标**：有倒计时、等宽命令与 Tier C 护栏，但缺「本工作区总是允许」与 Workspace 标识，且双端按钮/色板不一致。 |
| 4 | 路由可见、网络无感 | **未验证**：收件箱终端行未突出路由徽标（需第 1/4 阶段接入 `AirTTYRoute`）。 |
| 5 | 监控是安静的伴生 | **达标**：首页告警折叠为单行摘要卡。 |
| 6 | 键盘优先、触控友好（iOS `>= 44pt`） | **部分达标**：主按钮均为 `44pt`，但 `"全部终端"` 文字按钮未达 `44pt`（低于 `28pt` 最低值）。 |
| 7 | 动效克制且有意义（支持减弱动效） | **达标**：统一使用 `.motionAware` / `.motionAwareTransition`。 |

### 审查文件索引

- `App/iOS/SSHMonIOSApp.swift`
- `App/iOS/MobileAppModel.swift`
- `App/iOS/Cockpit/CockpitInboxView.swift`
- `App/iOS/Cockpit/CockpitInboxSections.swift`
- `App/iOS/Cockpit/CockpitApprovalCard.swift`
- `App/Shared/iOS/Design/MobilePalette.swift`
- `App/Shared/iOS/Design/MobileType.swift`
- `App/Shared/iOS/Design/MobileMetrics.swift`
- `App/Shared/iOS/Design/MobileBentoSurface.swift`
- `Config/iOS-Info.plist`
