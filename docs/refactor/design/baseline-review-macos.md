## Design review: AirTTY macOS Workbench Main Window (P0-02 Baseline)

> **基线日期**：2026-12-08（基线提交 `338fd38`，重构阶段 0；只记录，不修改界面）
> **审查依据**：`.claude/skills/apple-design/SKILL.md`（commit `f3379aca`）+ `references/code-audit.md` + `docs/refactor/PLAN.md` 第 5 节
> **平台与框架**：macOS（最低部署 `15.0`，`NSWindow` + SwiftUI + AppKit 混合宿主）
> **应用类别与受众**：面向开发者的多机 SSH / Mesh 终端与 AI Agent 工作台
> **审查材料与范围限制**：静态源码审查（主文件见文末索引），未采集动态运行截图与 VoiceOver 实机录制。颜色对比度均由 `App/macOS/SharedUI/Styles/Appearance.swift` 的 sRGB 数值精确计算；实际渲染中的 `.ultraThinMaterial` 透叠对比度、动态桌面染色、以及窗口缩放动画帧率标记为「未实机验证（unverified）」。
> **已加载 HIG 参考**：`accessibility.md`、`typography.md`、`color.md`、`layout.md`、`dark-mode.md`、`writing.md`、`designing-for-macos.md`、`liquid-glass.md`、`sidebars.md`、`split-views.md`、`toolbars.md`、`the-menu-bar.md`、`windows.md`、`sheets.md`、`buttons.md`、`code-audit.md`。

### Summary

当前 macOS Workbench 主窗口（`WorkbenchRootView`）采用了紧凑的三栏壳层（`38pt` 顶栏 + 可缩放侧边栏/主舞台/检查器 + `26pt` 底栏），在窄窗互斥保护（`< 960pt`）和 `AirTTYPalette` 高对比变体上已有较好工程基础。但作为对照基线，它存在多项必须解决的 **Critical**（低对比度文本/控件、侧边栏行仅靠 `.onTapGesture` 导致键盘不可达、状态色单维度表达）与 **High**（手写 `HStack` 顶栏与分栏取代 `NavigationSplitView`/系统工具栏、菜单栏缺失标准项且与工具栏未完全对齐、应用内独立外观切换、底部栏与侧边栏底部放关键信息/入口）问题。**Overall rating: Critical issues**（Critical: 4, High: 7, Medium: 6, Low: 2）。

**设计主张（Thesis）**：在一扇以终端为核心的单窗口内统一管理 Bot、独立终端与主机节点，并将等待审批与链路状态保持克制可见。当前最容易被记住的特征是极低的默认壳层高度（`64pt`）与 Bot 行的 `12×12` 像素精灵；但同时承载 Autopilot / Worktree / DAG / 沙盒 / 团队治理等多套半成品入口，使「一眼知道谁需要我」的主线被稀释。

---

### Critical

1. **小字号与低对比度叠加色（多处 `< 4.5:1`）** `[Critical · Lens 1: Accessibility]`
   - **What**：基于 `App/macOS/SharedUI/Styles/Appearance.swift` 的 sRGB 精确计算（合成半透明背景后），以下默认外观（非 Increase Contrast）文本/图标对比度低于 `4.5:1`：
     - `WorkbenchSidebarBotRow.swift:101-102`：未 hover/未选中态 `···` 菜单按钮使用 `Ink.tertiary` + `.opacity(0.48)`，在 `Surface.sidebar` 上仅为 **2.23:1**（Dark）/ **1.94:1**（Light）。
     - `WorkbenchInboxSection.swift:35-52`：`10pt` `.semibold` 待审批计数胶囊（`badgeTint` 在 `0.16` 胶囊叠 `0.10` 容器底上）：Coral 浅色 **3.41:1**、深色 **3.95:1**；Copper 浅色 **3.68:1**。
     - `WorkbenchInlineApprovalBar.swift:208-215`：`10pt` `.semibold` 风险徽章（`accentColor` 在 `0.16` 胶囊叠 `0.08` 横幅底上）：Coral 浅色 **3.72:1**、深色 **4.43:1**；Copper 浅色 **4.00:1**。
     - `WorkbenchTopBar.swift:117-128`：`10.5pt` `.semibold` Tier C 待审批徽章（Coral 在 `0.14` 胶囊叠 `Surface.toolbar`）：浅色 **4.28:1**。
     - `WorkbenchSidebarBotRow.swift:85-87`、`WorkbenchSidebarRows.swift:210-214`：选中行中 `Ink.tertiary`（`10pt` Regular）在 `Surface.selectedSidebar` 上为 **4.24:1**（Dark）/ **4.26:1**（Light）。
     - `WorkbenchTopBar.swift:300-303`：选中标签芯片未 hover 时关闭 `×` 图标（`Ink.tertiary` 在 `Surface.segmentThumb` 上）深色 **4.12:1**。
     - 注：虽然 HIG `accessibility.md` 对 Bold 标注 `3:1`，但上述徽章均为 `10–10.5pt` `.semibold`/Regular 小字，且 `dark-mode.md` 要求自定义前景/背景至少 `4.5:1`（小字建议 `7:1`）。
   - **Why**：
     - `accessibility.md › Vision`: "Up to 17 pts | All | 4.5:1."
     - `dark-mode.md › Dark Mode colors`: "At a minimum, make sure the contrast ratio between colors is no lower than 4.5:1. For custom foreground and background colors, strive for a contrast ratio of 7:1, especially in small text."
   - **Fix**：取消 `···` 按钮 `.opacity(0.48)`（改为 `Ink.secondary` 或实色低饱和）；在选中行背景上将辅助文字由 `Ink.tertiary` 提升至 `Ink.secondary`（Dark `8.10:1`、Light `5.36:1`）；待审批/风险徽章改用更高对比度实底配 `Ink.onCoral` / `Ink.onCopper` 或加深浅色文字色值，确保所有默认态 `>= 4.5:1`。

2. **侧边栏核心导航行使用 `.onTapGesture` 而非原生 `Button`/`List`，破坏纯键盘导航与 Full Keyboard Access** `[Critical · Lens 1: Accessibility]`
   - **What**：三类侧边栏行全部通过非交互容器 + `.onTapGesture` 触发选中：
     - `WorkbenchSidebarRows.swift:54`（`WorkbenchSidebarSessionRow`）
     - `WorkbenchSidebarRows.swift:224-230`（`WorkbenchSidebarNodeRow`，且依赖 `NSApp.currentEvent?.clickCount == 2` 区分双击新建终端）
     - `WorkbenchSidebarBotRow.swift:125`（`WorkbenchSidebarBotRow`，且 `accessibilityElement(children: .contain)` 下行本身无键盘焦点环和回车激活）
     此外，侧边栏 `ScrollView` + `LazyVStack`（`WorkbenchSidebarView.swift:84-85`）缺少上下方向键切换选中项支持，无法通过 Tab / 方向键完成完整键盘操作。
   - **Why**：
     - `accessibility.md › Speech`: "Let people use the keyboard alone to navigate and interact with your app. … Avoid overriding system-defined keyboard shortcuts and evaluate your app to ensure it works well with Full Keyboard Access."
     - `designing-for-macos.md › Best practices`: "Handle keyboard shortcuts to help people accelerate actions and use keyboard-only work styles."
   - **Fix**：阶段 4/5 迁移至系统 `List(selection:)`（`listStyle(.sidebar)`）配合 `NavigationSplitView`，或将行主点击区域改为 `.focusable()` 的 `Button` 并在上下文菜单/快捷键提供双击等价动作。

3. **仅靠颜色区分的会话与节点状态圆点** `[Critical · Lens 1: Accessibility]`
   - **What**：
     - `WorkbenchTopBar.swift:268-282`：`WorkbenchTopBarTabChip` 仅用 `6×6pt` 实心圆点区分等待审批（Copper）、离线/失败（Coral）、已连接（Mint）、空闲（Tertiary），且标记 `.accessibilityHidden(true)`，文字标签与 `accessibilityValue` 均未暴露状态。
     - `WorkbenchSidebarRows.swift:16-33` 与 `132-182`：会话行/节点行左侧 `6pt` / `5.5pt` 圆点对「工作中」「已完成未读」「已连接」均使用 Mint 绿色，离线与在线仅靠圆点颜色/透明度差异区分（离线暗色圆点 `Ink.tertiary.opacity(0.65)` 对比度仅 **3.01:1**）；色盲用户无法仅凭视觉区分等待审批（Copper）、失败（Coral）与在线（Mint）。
   - **Why**：
     - `accessibility.md › Vision`: "Convey information with more than color alone. … Offer visual indicators, like distinct shapes or icons, in addition to color to help people perceive differences in function and changes in state."
     - `color.md › Inclusive color`: "Avoid relying solely on color to differentiate between objects, indicate interactivity, or communicate essential information."
   - **Fix**：按 `PLAN.md §5.2` 建立统一的「需要你」视觉语言（唯一强调色 + 图标 + 文字），为等待审批、失败、离线、工作中提供不同 SF Symbol 形状，并为 `WorkbenchTopBarTabChip` 补齐 `accessibilityValue`。

4. **仅悬停（hover）才出现的行内关闭/新建按钮缺少键盘替代路径（VoiceOver 合并遮蔽）** `[Critical · Lens 1: Accessibility]`
   - **What**：
     - `WorkbenchSidebarRows.swift:59-62, 77-92`：`WorkbenchSidebarSessionRow` 的 `×` 关闭按钮仅在 `isHovered == true` 时渲染，且父容器声明 `.accessibilityElement(children: .combine)`，导致 VoiceOver 与键盘用户无法发现或聚焦行内关闭按钮（仅能依赖右键菜单或先选中再 `⌘W`）。
     - `WorkbenchSidebarRows.swift:193-209, 236`：`WorkbenchSidebarNodeRow` 的 `+` 新建终端按钮存在完全相同的 `isHovered` + `.combine` 问题。
   - **Why**：
     - `accessibility.md › Mobility`: "Offer alternatives to gestures. … Support mobility-related assistive technologies."
     - `accessibility.md › Speech`: "Let people use the keyboard alone to navigate and interact with your app."
   - **Fix**：为合并后的无障碍行显式挂载 `.accessibilityAction(named:)`（关闭终端 / 新建终端），并在焦点位于该行时显示尾随操作按钮。

---

### Improvements

1. **手写 `GeometryReader` + `HStack` 三栏与自定义 `WorkbenchTopBar`，绕过系统 `NavigationSplitView` / `.toolbar` 与原生 Liquid Glass** `[High · Lens 2: Platform conventions]`
   - **What**：`WorkbenchRootView.swift:202-307` 手工计算三栏宽度并隐藏原生标题栏（`WorkbenchWindowController.swift:63-65`：`titleVisibility = .hidden`、`titlebarAppearsTransparent = true`），用 `WorkbenchTopBar`（`38pt` 自定义 `HStack` + 硬编码 `trafficLightLeadingInset = 68pt`）+ `WorkbenchWindowDragArea` 模拟窗口工具栏。背景（`WorkbenchTopBar.swift:237-248`）在 macOS 26+ 仍叠放 `headerBar.opacity(0.72)` 与 `.ultraThinMaterial` 实色底，而非系统工具栏材质与 `scrollEdgeEffect`；不支持工具栏自定义（Customize Toolbar）或自动溢出菜单，且窗口标题栏非激活态（inactive）外观退化未自动适配。
   - **Why**：
     - `windows.md › Best practices`: "Avoid creating custom window UI. … Avoid making custom window frames or controls, and don’t try to replicate the system-provided appearance."
     - `toolbars.md › Best practices`: "Reduce the use of toolbar backgrounds and tinted controls. … In iPadOS and macOS apps, consider letting people customize the toolbar…"
     - `code-audit.md › Liquid Glass in code`: "A hand-built tab bar or toolbar … misses the system material, its adaptations…"
   - **Fix**：阶段 4/5 迁移至 `NavigationSplitView` + `.inspector(isPresented:)` + 原生 `.toolbar`，移除硬编码 `68pt` 红绿灯偏移与手动 `WorkbenchWindowDragArea`。

2. **菜单栏缺少 macOS 标准菜单与菜单项，且未覆盖全部工具栏动作** `[High · Lens 2: Platform conventions]`
   - **What**：`App/macOS/App/ApplicationDelegate+MainMenuBuilder.swift:10-162` 手工构建主菜单，存在以下缺口：
     - App 菜单缺少 `About AirTTY`（应排在首位并加分隔线）、`Services`、`Hide AirTTY`、`Hide Others`、`Show All`；
     - 顶层缺少 `Help` 菜单；
     - Edit 菜单缺少 `Redo`、`Delete`、`Paste and Match Style`；
     - View 菜单所有显隐命令为静态标题 `"显示 / 隐藏侧边栏"`，未按当前状态动态切换为 `"显示侧边栏"` / `"隐藏侧边栏"`；
     - 顶栏 `moreActionsMenu`（`WorkbenchTopBar+Menus.swift:211-285`）中的「终端配色方案」「终端字体」「编程字体连字」「升级直连通道」「断开当前连接」「跨主机分屏」「关闭当前分屏」在主菜单栏中缺失。
   - **Why**：
     - `the-menu-bar.md › Best practices`: "Support the default system-defined menus and their ordering."
     - `the-menu-bar.md › App menu`: "Display the About menu item first."
     - `the-menu-bar.md › View menu`: "Ensure that each show/hide item title reflects the current state of the corresponding view."
     - `toolbars.md › Desktop (macOS)`: "Make every toolbar item available as a command in the menu bar."
   - **Fix**：补全标准 App / Edit / Help 菜单，使用 `NSMenuItemValidation` 动态更新「显示/隐藏」文案，并将全部工具栏子菜单命令同步暴露至主菜单栏。

3. **提供应用内独立外观切换，覆写系统 Dark/Light 模式** `[High · Lens 2: Platform conventions]`
   - **What**：`WorkbenchWindowController.swift:71, 92, 130-132` 将 `window.appearance = model.appAppearance.nativeAppearance` 注入窗口，其他窗口亦显式调用 `.preferredColorScheme(model.appAppearance.colorScheme)`。
   - **Why**：
     - `dark-mode.md › Best practices`: "Avoid offering an app-specific appearance setting. … Worse, they may think your app is broken because it doesn’t respond to their systemwide appearance choice."
   - **Fix**：窗口壳层默认跟随系统外观（移除 App 级浅色/深色强制覆写），仅允许终端内容画布独立选择配色主题（`TerminalColorTheme`）。

4. **窗口底栏与侧边栏底部承载高频交互入口与关键状态** `[High · Lens 2: Platform conventions]`
   - **What**：
     - `WorkbenchSidebarView.swift:297-322` 将账号状态（`SidebarAccountFooter`）与设置按钮 `[⚙]` 固定在侧边栏底部 `44pt` 栏；
     - `WorkbenchTelemetryFooterBar.swift:69-95` 将路由链路/RTT、遥测抽屉触发按钮、以及 CLI 额度/引擎切换弹窗（`QuotaFooterSlotView`）全部放在 `26pt` 窗口底栏。
   - **Why**：
     - `layout.md › Desktop (macOS)`: "Avoid placing controls or critical information at the bottom of a window. People often move windows so that the bottom edge is below the bottom of the screen."
     - `sidebars.md › Desktop (macOS)`: "Avoid putting critical information or actions at the bottom of a sidebar."
     - `windows.md › Desktop (macOS)`: "Avoid putting critical information or actions in a bottom bar…"
   - **Fix**：按 `PLAN.md §5.2 & §5.4`，将路由徽标提升至顶部工具栏（当前会话标题旁），将额度/引擎切换迁入可隐藏的右侧检查器，底栏仅保留低对比只读伴生监控摘要；设置入口归属 App 菜单 `⌘,` 与工具栏。

5. **同一颜色承担多种冲突语义，违背「一种颜色只代表一件事」** `[High · Lens 3: Visual design and craft]`
   - **What**：在 `AirTTYPalette` 与 Workbench 中：
     - `Signal.copper` 同时表示：Tier B 待审批（`WorkbenchInlineApprovalBar.swift:32`）、Bot 额度耗尽暂停（`WorkbenchSidebarBotRow.swift:34`）、SSH 中继回退（`WorkbenchTelemetryFooterBar.swift:137`）、连接中（`line 138`）、高延迟 `>= 150ms`（`line 186`）、节点告警（`WorkbenchSidebarRows.swift:134`）；
     - `Signal.coral` 同时表示：Tier C 高危审批（`WorkbenchTopBar.swift:88`）、会话失败/离线（`WorkbenchSidebarRows.swift:21`）、超时倒计时、破坏性按钮。
     - `Signal.mint` 同时表示：焦点环（`WorkbenchDesignCraft.swift:105`）、健康在线、工作中、已完成未读、Tier 3 Mesh 链路、允许审批按钮。
   - **Why**：
     - `color.md › Best practices`: "Avoid using the same color to mean different things. Use color consistently throughout your interface, especially when you use it to help communicate information like status or interactivity."
   - **Fix**：按 `PLAN.md §5.2` 第 2 条收敛色彩预算：保留一个专属「需要你」强调色（配合统一图标），将焦点环交还系统 `keyboardFocusIndicatorColor`，连接中/中继/高延迟与待审批彻底解耦。

6. **快捷键 `⌘K` 与平台/命令面板心智冲突，且侧边栏空态文案内部自相矛盾** `[High · Lens 2 & Lens 5]`
   - **What**：
     - `ApplicationDelegate+MainMenuBuilder.swift:45, 65`：`⌘K` 绑定为「召唤 / 聚焦 Bot 指令栏」，传统终端清屏被挪到 `⌥⌘K`，命令面板在 `⇧⌘P`/`⌘O`（与 macOS/终端常见心智 `⌘K` 冲突）。
     - `WorkbenchSidebarView.swift:204, 215`：空 Bots 提示行按钮文字写 `"一句话派给 Bot (⌘K)"`，但点击实际调用 `onCreateBot(nil)`，`.help` 却写 `"(⇧⌘B)"`——文案、快捷键提示与实际动作三者不一致！
   - **Why**：
     - `writing.md › Best practices`: "Be clear. Choose words that are easily understood and convey the right thing. … Build language patterns."
     - `the-menu-bar.md › Best practices`: "Define custom keyboard shortcuts only when necessary."
   - **Fix**：阶段 5 重定快捷键表（`⌘K` 归命令面板，见 `PLAN.md §5.2` 第 6 条），并同步修正空态文案与动作一致。

7. **同一视图上串联 12 个独立 `.sheet` 修饰符，存在多 sheet 竞争/叠层风险，且暴露未接通半成品入口** `[High · Lens 4: Interaction]`
   - **What**：`WorkbenchRootView+Sheets.swift:26-205` 在根视图上连续挂载了 12 个 `.sheet(...)`（账号、新建 Bot、目录编辑、重命名、快速启动、审计、Worktree、TrustConfig、DAG 编排、Handoff、沙盒、团队治理），未通过单一路由枚举互斥管理；同时 `WorkbenchTopBar+Menus.swift:179-190` 菜单直接暴露 Worktree（回调未接通）、DAG、沙盒、团队治理等半成品入口，且 `QuotaPopoverView` 的 `onOpenAutonomySettings` / `onCopyClaudeSetupCommand` 未在 `WorkbenchTelemetryFooterBar.swift:69` 传入（详见 `scripts/unwired-allowlist.txt`）。
   - **Why**：
     - `sheets.md › Best practices`: "Display only one sheet at a time from the main interface."
     - `PLAN.md §1.4`：零假按钮原则。
   - **Fix**：阶段 4.0 删除未接通 M4/M5 模块后，将剩余弹窗统一收敛为单个 `enum ActiveWorkbenchSheet: Identifiable` 配合单一 `.sheet(item:)`。

8. **字号整体偏小且全量硬编码点值，未使用 macOS 动态字体变体** `[Medium · Lens 3: Visual design and craft]`
   - **What**：Workbench 全部正文/标签均使用 `.font(.system(size: ...))` 硬编码：`10pt`–`12.5pt`（如 `WorkbenchTelemetryFooterBar.swift:92` `10.5pt`、`WorkbenchSidebarView.swift:170` `10.5pt`、`WorkbenchSidebarRows.swift:36` `12pt`、`WorkbenchTopBar.swift:159` `12.5pt`），低于 macOS 默认正文 `13pt`（虽均 `>= 10pt` 最低值）。
   - **Why**：
     - `typography.md › Ensuring legibility`: "macOS | Default size 13 pt | Minimum size 10 pt."
     - `typography.md › Desktop (macOS)`: "When necessary, use dynamic system font variants to match the text in standard controls."
   - **Fix**：将侧边栏主行与标题提升至接近系统侧边栏默认尺度（`13pt` 或 `.body` / `.callout`），辅助元信息控制在 `11pt`–`12pt`，减少 `10pt` 出现频率。

9. **多个交互按钮命中区低于 macOS 默认 `28×28pt`（贴近 `20pt` 下限）且间距偏紧** `[Medium · Lens 1 & Lens 2]`
   - **What**：`WorkbenchTopBar+Menus.swift:42, 76` 新建分体按钮宽 `24pt` / 下拉宽 `20pt`；`WorkbenchTopBar.swift:127` 待审批胶囊高 `22pt`；`WorkbenchTopBar.swift:303` 与 `WorkbenchSidebarRows.swift:82, 198` 行内操作按钮 `20×20pt`；`WorkbenchSidebarView.swift:188, 287` 分区 `+` 为 `22×22pt`；`WorkbenchSidebarView.swift:243` 排序按钮高 `20pt`；`WorkbenchTopBar+Menus.swift:8` 尾随按钮间距仅 `2pt`。
   - **Why**：
     - `accessibility.md › Mobility`: "macOS | Default control size 28x28 pt | Minimum control size 20x20 pt. Consider spacing between controls as important as size."
   - **Fix**：工具栏主要控件统一 `>= 28×28pt` 且保留 `4–6pt` 间距（或由原生 `ToolbarItemGroup` 管理）；待审批胶囊增高至 `24–26pt`。

10. **浅色与深色模式下「允许本次」按钮使用两套完全不同的视觉样式** `[Medium · Lens 2 & Lens 3]`
    - **What**：`WorkbenchInlineApprovalBar.swift:129-169` 在 `colorScheme == .light` 时手绘 `.plain` 浅绿描边按钮（`22pt` 高、带 checkmark），在 Dark 时改用系统 `.borderedProminent` 实心按钮（无 checkmark），破坏跨外观一致性，且手绘按钮丢失系统 hover/focus/按压态反馈。
    - **Why**：
      - `buttons.md › Style`: "System buttons offer a range of styles that support customization while providing built-in interaction states, accessibility support, and appearance adaptation."
      - `buttons.md › Best practices`: "Always include a press state for a custom button."
    - **Fix**：浅色/深色统一采用 `.buttonStyle(.borderedProminent).tint(...)`（`AirTTYPalette.Signal.mint` 浅色 `#0A6B47` 配白色文字已达 `6.55:1` 对比度，完全无需为浅色退回描边样式）。

11. **菜单项内用双空格手动拼接快捷键字符串，而非原生 `.keyboardShortcut()`** `[Medium · Lens 2: Platform conventions]`
    - **What**：`WorkbenchTopBar+Menus.swift:55, 58, 63, 66, 70, 96, 101, 129, 132, 135, 170, 174, 180, 183, 231, 279-281, 286` 与 `WorkbenchSidebarRows.swift:242, 245` 直接把 `"  ⌘T"`、`"  ⇧⌘B"` 写进 `Label` 文本，导致无法右对齐且 VoiceOver 将符号读作标题一部分。
    - **Why**：
      - `the-menu-bar.md › Best practices`: "Support the keyboard shortcuts defined for the standard menu items you include."（以及 macOS 菜单项快捷键列对齐惯例——judgment。）
    - **Fix**：移除标题内硬编码空格与符号，改用 SwiftUI `.keyboardShortcut(...)`（或在右键菜单中省略快捷键文本）。

12. **中英混排与内部技术术语直接暴露给用户** `[Medium · Lens 5: Content and writing]`
    - **What**：`WorkbenchRootView.swift:57` 与 `WorkbenchWindowController.swift:144` 硬编码 `"This Mac"`（而非本地化 `"这台 Mac"`）；`WorkbenchCompanionDrawerView.swift:202` 混用 `"请先在 This Mac 打开…"`；`WorkbenchInboxSection.swift:57, 80` 直接向用户暴露 `Tier C` / `riskTier.rawValue`；`WorkbenchDesignCraft.swift:181-187` 暴露 `T1 SSH`、`T2 SMLD`、`T3 Mesh`；`WorkbenchTopBar.swift:169` 等多处 `Text(verbatim:)` 跳过 String Catalog 本地化。
    - **Why**：
      - `writing.md › Getting started`: "Choose simple, plain language and write with accessibility and localization in mind, avoiding jargon…"
    - **Fix**：统一术语表：`"This Mac"` → `"这台 Mac"`，`T1/T2/T3 SMLD` → `局域网 / 直连 / 中继 / 跳板`，`Tier C` → `"高危"`；用户可见文案走 `Localizable.xcstrings`。

13. **自定义按钮 `WorkbenchPressableStyle` 使用硬编码 `scaleEffect` 与 `opacity`，未随系统标准无障碍按钮形状适配** `[Medium · Lens 3 & Lens 4]`
    - **What**：`WorkbenchDesignCraft.swift:114-126` 正确读取了 `reduceMotion`，但在每个悬停/按压按钮上都附加 `.focused($isFocused)` 与 Mint 描边环，覆盖了 macOS 系统焦点环（`keyboardFocusIndicatorColor`）。
    - **Why**：
      - `color.md › Desktop (macOS)`: "Keyboard focus indicator color | The ring that appears around the currently focused control when using the keyboard for interface navigation."
    - **Fix**：优先采用原生 SwiftUI/AppKit 按钮样式，自定义样式使用 `.focusEffectDisabled(false)` 或系统 `Color.accentColor` 焦点指示。

14. **窗口默认标题回退为应用名 `AirTTY`** `[Low · Lens 2: Platform conventions]`
    - **What**：`WorkbenchWindowController.swift:62, 136, 148` 在无匹配节点时设置 `window.title = BrandConstants.displayName`；有节点时拼接 `" — AirTTY"`。
    - **Why**：
      - `toolbars.md › Titles`: "Don’t title windows with your app name."
    - **Fix**：直接显示当前 Workspace / 节点名称（无 `" — AirTTY"` 后缀），空态使用 `"工作台"` 或留空。

15. **顶栏与底栏存在非本地化省略号/符号不一致** `[Low · Lens 5: Content and writing]`
    - **What**：`WorkbenchTopBar+Menus.swift:63` 为 `"新建 Bot  ⇧⌘B"`（无省略号），同文件 `line 170` 为 `"新建 Bot…  ⇧⌘B"`（有省略号），均打开同一个 `CreateBotSheet`。
    - **Why**：
      - `buttons.md › Push buttons`: "Append a trailing ellipsis to the title when a push button opens another window, view, or app."
      - `writing.md › Best practices`: "Build language patterns."
    - **Fix**：统一为带省略号的 `"新建 Bot…"`。

---

### Craft notes

- **Point of view & signature element（`Medium`）**：极简 `64pt` 上下壳层 + 内联终端审批条（`WorkbenchInlineApprovalBar`）方向正确，紧扣「终端是主角」；但审批条在 `PLAN.md §5.2` 中定位为「全 App 打磨最细的招牌时刻」，当前仅是一条带 `3pt` 左侧彩条的紧凑横幅，且浅色/深色按钮风格割裂、风险徽章对比度偏低，尚不足以作为视觉记忆点。
- **Pixel sprites（`Medium`）**：`PixelSpriteView`（`WorkbenchSidebarBotRow.swift:62`）目前被严格限制在 Bot 行与 Bot 顶栏，没有污染终端/节点行，这是克制的做法；但像素风与 macOS 26 Liquid Glass / SF Symbols 的视觉语言存在轻微割裂，阶段 5 需按 `PLAN.md` 评估保留为可选装饰或移除。
- **Remove one accessory（`Medium`）**：顶栏 `moreActionsMenu`（`···`）同时塞入了 Bot、Worktree、DAG、沙盒、团队治理、审批审计、配色方案、字体、连字、清屏、重连共 11 类命令，实质是一个「杂物抽屉」。按 `PLAN.md §5.4` 清理 M4/M5 入口并将外观归入设置/菜单栏后，可大幅瘦身。
- **Code audit (`references/code-audit.md`)**：未检出 Apple Pay 自绘图标/按钮；`Config/macOS-Info.plist` 未设置 `UIDesignRequiresCompatibility`；未在滚动列表行内滥用 `.glassEffect`（仅 4 处功能层使用 `WorkbenchGlassSurface`，且均带 `accessibilityReduceTransparency` 实色回退与 `colorSchemeContrast == .increased` 描边加强）。

---

### What works

- **窄窗防溢出数学模型**：`WorkbenchLayoutMetrics.resolveColumns`（`WorkbenchLayoutMetrics.swift:67-155`）严格保证 `< 960pt` 时侧边栏与检查器互斥且终端舞台始终 `>= 420pt`，零横向溢出。
- **按节点能力过滤检查器标签**：`WorkbenchCompanionDrawerView`（`line 24-30, 88-114`）区分远端（文件/遥测/时间线）与本机（Diff/Git/CI/时间线），且按 `.task(id:)` 懒加载。
- **Tier C 高危审批安全护栏**：`WorkbenchInlineApprovalBar`（`line 6-9, 117-128, 171`）强制禁止高危操作绑定键盘快捷放行与「本工作区放行」，并用 `⌃⌥↩`/`⌃⌥⌫` 规避 `⌘↩` 提交冲突。
- **动态高对比色板基础设施**：`AirTTYPalette.adaptive`（`Appearance.swift:7-30`）原生响应 `.accessibilityHighContrastDarkAqua` / `.accessibilityHighContrastAqua`；`WorkbenchMotion` 统一桥接 `accessibilityReduceMotion`。
- **静默收件箱折叠**：无待审批时隐藏 `WorkbenchInboxSection`，避免常态噪声。

---

### Platform notes & AirTTY「灵魂」基线核对（`PLAN.md §5.2`）

| # | 设计主张 | 当前基线状态 |
| --- | --- | --- |
| 1 | 终端是主角（功能层可用 Liquid Glass，内容层实色） | **部分达标**：内容层保持实色，但顶栏/分栏为手写视图而非原生 Liquid Glass 工具栏与 `NavigationSplitView`。 |
| 2 | 一眼知道谁需要我（一种强调色 + 图标 + 文字） | **未达标**：`copper`/`coral` 与中继、高延迟、连接中、离线混用。 |
| 3 | 审批是招牌时刻（三端同构、命令/风险/目录/倒计时/三选一） | **部分达标**：macOS 有命令/风险/目录/倒计时，但缺「所属 Workspace」与浅/深色统一按钮，徽章对比度 `< 4.5:1`。 |
| 4 | 路由可见、网络无感（标题旁路由徽标） | **未达标**：路由与 RTT 藏在 `26pt` 底部栏，未在会话标题旁显示。 |
| 5 | 监控是安静的伴生 | **达标**：底栏低对比常驻（但交互触发器与额度弹窗也塞在底栏）。 |
| 6 | 键盘优先、触控友好（`⌘K` 归命令面板） | **未达标**：`⌘K` 被 Bot 占用；侧边栏行 `.onTapGesture` 不可键盘聚焦。 |
| 7 | 动效克制且有意义（支持减弱动效） | **达标**：`WorkbenchMotion` 响应 `accessibilityReduceMotion`。 |

### 审查文件索引

- `App/macOS/Workbench/WorkbenchRootView.swift`
- `App/macOS/Workbench/WorkbenchRootView+Stage.swift`
- `App/macOS/Workbench/WorkbenchRootView+Sheets.swift`
- `App/macOS/Workbench/WorkbenchTopBar.swift`
- `App/macOS/Workbench/WorkbenchTopBar+Menus.swift`
- `App/macOS/Workbench/WorkbenchSidebarView.swift`
- `App/macOS/Workbench/WorkbenchSidebarRows.swift`
- `App/macOS/Workbench/Bots/WorkbenchSidebarBotRow.swift`
- `App/macOS/Workbench/WorkbenchInboxSection.swift`
- `App/macOS/Workbench/WorkbenchInlineApprovalBar.swift`
- `App/macOS/Workbench/WorkbenchTelemetryFooterBar.swift`
- `App/macOS/Workbench/WorkbenchCompanionDrawerView.swift`
- `App/macOS/Workbench/WorkbenchDesignCraft.swift`
- `App/macOS/Workbench/WorkbenchLayoutMetrics.swift`
- `App/macOS/Workbench/WorkbenchWindowController.swift`
- `App/macOS/App/ApplicationDelegate+MainMenuBuilder.swift`
- `App/macOS/SharedUI/Styles/Appearance.swift`
- `Config/macOS-Info.plist`
