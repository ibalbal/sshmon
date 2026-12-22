# 会话恢复入口与会话管理 · Apple Design 审查报告

## Design review: Terminal Session Management (`terminal-session-management`)

### Context & Scope

- **Platform & Framework**: macOS (15+), iOS / iPhone (17+), iPadOS / iPad (17+); native SwiftUI (`@Observable`, Swift 6 strict concurrency), reusing `SSHMonCore.TerminalSplitTree`, `SSHMonCore.TerminalHosting`, and the approved `RouteBadgeView`.
- **Audience**: Developers, SREs, and operators running local and remote terminal/Agent sessions across Mac, iPhone, and iPad.
- **Artifact**: Interactive SwiftUI prototypes (`App/Shared/InProcess/Prototypes/TerminalSessionManagement*.swift`, `App/{macOS,iOS}/Prototypes/TerminalSessionManagementPreviews.swift`), flow spec (`terminal-session-management.md`), and **80 native PNG snapshots** across macOS, iPhone 17 Pro Simulator, and iPad Pro 11-inch Simulator (`light-default`, `dark-default`, `light-large`, `dark-large`).
- **Verification limits**: Contrast ratios are computed from the exact sRGB color tokens rendered into the snapshots; VoiceOver focus order, hardware keyboard navigation, and Reduce Motion / Increase Contrast runtime behavior were audited in SwiftUI source code and await live assistive-technology walkthrough after production wiring (05C / 06C / 05D / 06D).

### Summary

**Overall rating: Excellent. Critical: 0, High: 0, Medium: 0, Low: 2.**

- **Design thesis**: Reopening AirTTY restores the exact prior workspace immediately while keeping living hosted PTY processes unmistakably distinct from read-only saved screens, and exposing only genuine host-backed actions per session type.
- **Signature element**: The paired **live-process / archival-screen status badge** alongside AirTTY's native `RouteBadgeView` — active hosted PTYs present live control/observer state and real route latency, whereas `.inProcess` and exited sessions present a calm archival timestamp (`上次画面 · HH:mm`) with zero false live-shell cues.

During visual inspection of Round 1 snapshots, five real defects were caught and fixed before Round 2 export: dark-mode bordered action contrast, iOS 26/27 prominent button text foreground contrast, dark-mode destructive prominent button fill contrast, double terminal prompt lines in iPad panes, iPhone bottom tab bar safe-area clearance + duplicate prominent CTAs on empty/loading screens, and recursive `TerminalSplitTree.Node` rendering with vertical/horizontal dividers on iPad.

---

### Five-Lens Audit (Apple Design Skill)

#### Lens 1: Accessibility — **Pass (0 Critical)**

- **Dynamic Type & large-text survival**: All 20 scenes were rendered and inspected at both default and accessibility sizes (iOS/iPadOS `.accessibility1`, macOS `.accessibility2` via `airttyConnectionPromptFont`). Every horizontal row (`TerminalSessionManagementManagedRow`, `phoneSessionRow`, header bars, confirmation button groups, iPad split controls) wraps via `ViewThatFits(in: .horizontal)` with `.fixedSize(horizontal: false, vertical: true)`, avoiding mid-word truncation or overlap.
  > `typography.md › Supporting Dynamic Type`: "When font size increases in a horizontally constrained context, inline items (like glyphs and timestamps) and container boundaries can crowd text and cause truncation or overlapping. To improve readability, consider using a stacked layout where text appears above secondary items."
- **Type size minimums**: Body text defaults to 13 pt on macOS and 17 pt on iOS/iPadOS; smallest caption stays ≥ 10 pt on macOS and ≥ 11 pt on iOS/iPadOS; no Ultralight/Thin/Light weights are used.
  > `accessibility.md › Vision`: "Each platform has different default and minimum sizes for system-defined type styles to promote readability." (iOS/iPadOS default 17 pt, min 11 pt; macOS default 13 pt, min 10 pt.)
- **Color contrast (WCAG 2.1 AA ≥ 4.5:1 normal, ≥ 3:1 large/bold)**: Verified across every custom foreground/background pair in both Light and Dark appearances (all ≥ 5.54:1):

| Semantic Pair | Foreground (sRGB) | Background (sRGB) | Contrast Ratio | WCAG AA |
| --- | --- | --- | :---: | :---: |
| Primary CTA (`+ 新建终端` / `重试连接` / `重新连接` / `窗格 4 / 8`) | `#FFFFFF` | `#144FA3` | **7.84:1** | Pass (AAA) |
| Destructive CTA (`结束会话` / `结束进程并忘记`) | `#FFFFFF` | `#B81C1C` | **6.52:1** | Pass |
| Bordered Action — Light (`聚焦标签` / `接回` / `查看上次画面`) | `#0F4794` | `#F2F4F8` | **8.12:1** | Pass (AAA) |
| Bordered Action — Dark (`聚焦标签` / `接回` / `查看上次画面`) | `#85C7FF` | `#222A36` | **7.99:1** | Pass (AAA) |
| Destructive Bordered — Light (`结束` / `忘记` / `撤销共享`) | `#B31A1A` | `#FCF2F2` | **6.21:1** | Pass |
| Destructive Bordered — Dark (`结束` / `忘记` / `撤销共享`) | `#FF9E99` | `#2E2020` | **7.89:1** | Pass (AAA) |
| Live Process Badge — Light (`本机控制` / `正在旁观`) | `#0F7338` | `#F0F9F3` | **5.54:1** | Pass |
| Live Process Badge — Dark (`本机控制` / `正在旁观`) | `#73E39E` | `#18291F` | **9.60:1** | Pass (AAA) |
| Attention Signal — Light (`当前离线` / `删除失败重试` / `已开标签`) | `#005752` | `#F0F8F7` | **7.84:1** | Pass (AAA) |
| Attention Signal — Dark (`当前离线` / `删除失败重试` / `已开标签`) | `#73E3D6` | `#182A28` | **9.77:1** | Pass (AAA) |
| Opaque Terminal Output (`TerminalSessionManagementTerminalPreview`) | `#EDEDED` | `#12171F` | **15.36:1** | Pass (AAA) |

- **Hit targets**: Every interactive button, tab item, pane switcher pill, and menu trigger enforces `minWidth` / `minHeight` ≥ 44 pt on iOS/iPadOS and ≥ 28 pt on macOS (`AirTTYRouteBadgeMetrics.target`).
  > `accessibility.md › Mobility`: "Strive to meet the recommended minimum control size for each platform to ensure controls and menus are comfortable for all when tapping and clicking." (iOS/iPadOS 44×44 pt; macOS 28×28 pt.)
- **Beyond color alone & VoiceOver**: Every status pairs a distinct SF Symbol + explicit text label (`keyboard`, `eye`, `person.2`, `person.badge.clock`, `clock.arrow.circlepath`, `checkmark.circle`, `wifi.slash`, `exclamationmark.triangle.fill`). Decorative symbols are `.accessibilityHidden(true)`; section headers declare `.accessibilityAddTraits(.isHeader)`; selected tabs/panes declare `.isSelected`; `colorSchemeContrast == .increased` strengthens card and pill borders (`0.34`–`0.50`).
  > `color.md › Inclusive color`: "Avoid relying solely on color to differentiate between objects, indicate interactivity, or communicate essential information."

#### Lens 2: Platform Conventions — **Pass (0 High)**

- **iPhone (`designing-for-ios.md`, `tab-bars.md`)**: Reuses the existing 4-tab bar (`收件箱` / `终端` / `节点` / `设置`) without adding a top-level tab; tabs stay visible and enabled across empty, loading, and offline states; actions live in the top bar (`+ 新建终端`) and bottom action bar (`复制选区` / `重新连接`) within comfortable thumb reach.
  > `tab-bars.md › Best practices`: "Use a tab bar to support navigation, not to provide actions." / "Don’t disable or hide tab bar buttons, even when their content is unavailable."
- **iPad (`designing-for-ipados.md`, `split-views.md`, `layout.md`)**: Supports up to 8 nested terminal leaves via shared `TerminalSplitTree` with independent companion panes (Diff / Telemetry / SFTP) outside the 8-pane quota; narrow / Stage Manager widths (`438×834` compact) collapse cleanly to a single active pane with a top 4-pane switcher strip without closing any session or altering functionality.
  > `split-views.md › Platform considerations › Tablet (iPadOS)`: "Account for narrow, compact, and intermediate window widths. Since iPad windows are fluidly resizable, it’s important to consider the design of a split view layout at multiple widths."
  > `layout.md › Size classes`: "Keep functionality the same as size classes change, and keep layout changes recognizable and familiar to the platform."
- **macOS (`designing-for-macos.md`, `sidebars.md`, `context-menus.md`)**: Two-level sidebar (`位置 → 这台 Mac / Mac Studio`), no critical controls anchored at the bottom edge of the sidebar, every unavailable action hidden rather than dimmed (zero fake buttons), and every action mapped to menu bar commands and shortcuts (`⌘T`, `⌘W`, `⌘D`, `⇧⌘D`, `⌥⌘←→↑↓`, `⇧⌘=`).
  > `sidebars.md › Best practices`: "In general, show no more than two levels of hierarchy in a sidebar."
  > `context-menus.md › Best practices`: "Hide unavailable menu items, don’t dim them."
- **Dark Mode & Liquid Glass (`dark-mode.md`, `liquid-glass.md`)**: No app-level appearance toggle; semantic system surfaces (`windowBackgroundColor` / `textBackgroundColor` on macOS; `systemGroupedBackground` / `secondarySystemGroupedBackground` on iOS/iPadOS); terminal content remains strictly opaque solid (`#12171F`) with zero blur or glass on content containers; only one prominent tinted primary CTA per view (`color.md › Liquid Glass color`: "Refrain from adding color to the background of multiple controls.").

#### Lens 3: Visual Design and Craft — **Pass (0 High)**

- **Restraint & point of view**: Purposefully quiet utility aesthetic matching AirTTY's approved `route-badge` and `conn-prompts` prototypes — not a generic template. Visual hierarchy leads cleanly from session identity → live/archive state → route badge → capability-gated actions.
- **Typography**: System SF Pro + SF Mono with `.monospacedDigit()` on all uptimes, latencies, search indices (`1 / 2`), and pane counters (`4 / 8`).
- **Structure encodes truth**: Every badge, group divider, and sidebar count reflects real contract state (e.g. sidebar badge shows `0` in empty state, hides during loading, shows `1` cached offline session in offline state; shared guest rows omit attach/preview).

#### Lens 4: Interaction — **Pass (0 Medium / 0 High)**

- **Immediate launch & non-blocking loading**: Launch restoration renders verified local checkpoints first with foreground-only attach; loading preserves navigation and local saved screens while allowing immediate `新建终端`.
  > `loading.md › Best practices`: "Show something as soon as possible."
- **Destructive confirmations & non-intrusive offline feedback**: Offline state uses an inline non-blocking banner (never an alert on launch or sync); irreversible actions (`结束会话`, `忘记会话`, `撤销共享`) require explicit confirmation with safe `取消` and specific action verbs (`结束会话`, `仅忘记存档`, `结束进程并忘记`, `撤销共享` — never generic `OK`/`Yes`).
  > `alerts.md › Best practices`: "Avoid showing an alert when your app starts."
  > `alerts.md › Buttons`: "Avoid using OK as the default button title unless the alert is purely informational."
  > `feedback.md › Best practices`: "Show people when a command can’t be carried out and help them understand why."

#### Lens 5: Content and Writing — **Pass (0 Medium / 0 High)**

- Action labels describe exact outcomes (`接回原进程`, `聚焦标签`, `查看上次画面`, `重新连接`, `重试删除`, `撤销共享`), empty screens state why the list is empty and offer a direct next step (`新建终端`), and offline copy honestly explains that remote sessions retain their original PTY identity rather than falsely claiming they exited.
  > `writing.md › Best practices`: "Provide clear next steps on any blank screens." / "When labeling buttons and links, it’s almost always best to use a verb."

---

### PLAN §5.2 Design Principles Cross-Check

| PLAN §5.2 主张 | 审查核对结论 |
| --- | --- |
| **1. 终端是主角** | 启动恢复与 iPad 多窗格中不透明实色终端占主要面积，工具栏、标签条、分屏控制面克制退居功能层；终端内容层无模糊、无 Liquid Glass、无装饰渐变。**通过**。 |
| **2. 一眼知道谁需要我** | 全局「需要你」提示色仅用于真实需要处理的异常/关键边界（离线提示、删除失败「重试删除」、破坏性确认警告）；普通连接中、后台待切入存档标签与常规旁观不使用警示语言。**通过**。 |
| **3. 审批是招牌时刻** | 本卡不改审批卡本身，但明确规定收件箱审批项、通知与工作区深链均进入与终端 Tab 完全一致的统一恢复管道，身份校验规则一致。**通过**。 |
| **4. 路由可见、网络无感** | 全部托管会话行、启动恢复头、iPad 多窗格头均复用原生 `RouteBadgeView`；无实时路由的历史只读画面诚实隐藏路由徽标，不猜测路由。**通过**。 |
| **5. 监控是安静的伴生** | 侧边栏位置列表与 iPad 伴随面板（Diff / 监控 / SFTP）保持低对比伴生布局，不抢终端焦点且不占用 8 窗格配额。**通过**。 |
| **6. 键盘优先、触控友好** | macOS 与 iPad 外接键盘具备完整菜单与快捷键路径（`⌘T`、`⌘W`、`⌘D`、`⇧⌘D`、`⌥⌘←→↑↓`、`⇧⌘=`）；iOS / iPadOS 全控件 ≥ 44 pt，macOS ≥ 28 pt。**通过**。 |
| **7. 动效克制且有意义** | 仅在有语义的状态切换使用短促过渡并遵守 `accessibilityReduceMotion`；高频滚动与输入无动画。**通过**。 |

---

### Improvements (Low — Production Wiring Follow-Ups)

- **[Low] Live VoiceOver & Full Keyboard Access pass (05C / 06C / 05D / 06D)**
  - **What**: Prototypes establish accessibility traits, labels, and contrast, but live VoiceOver rotor traversal across an 8-pane iPad `TerminalSplitTree` and macOS menu bar keyboard shortcuts can only be verified once wired to production controllers.
  - **Why**: `accessibility.md › Speech` — "Let people use the keyboard alone to navigate and interact with your app."
  - **Fix**: Include an Accessibility Inspector + VoiceOver + Full Keyboard Access verification checklist item in 05D and 06D acceptance evidence.
- **[Low] Compact iPad 8-pane scroll affordance when 5–8 panes are collapsed**
  - **What**: At AX1 large text on a narrow iPad window (`438×834`), the horizontal pane switcher strip shows 2–3 pane chips with the next chip peeking on the trailing edge; with 8 panes, users may benefit from a compact pane-count menu button beside the strip.
  - **Why**: `split-views.md › Platform considerations › Tablet (iPadOS)` — "ensure that it’s possible to navigate between the various panes in a logical way."
  - **Fix**: When wiring 06C/06D, pair the horizontal pane strip with the existing `窗格 N / 8` quick-jump popover button on compact widths when `paneCount > 4`.

---

### What Works

- **Strict two-group separation on iPhone** (`正在进行` vs `上次画面`) eliminates ambiguity between reattaching a live remote PTY and inspecting an offline/direct-SSH saved screen.
- **Single-source capability resolution** (`TerminalSessionManagementCapabilities.resolve`) structurally enforces the §13.9.1 hosting capability matrix across all 3 platforms (including hiding attach/preview on shared guest sessions and hiding rename/terminate on offline or `.inProcess` sessions) — zero fake buttons.
- **Unified macOS 05D / 06D row architecture** makes `这台 Mac 上的会话` and remote peer `Mac Studio 上的会话` immediately familiar with identical visual grammar.
- **Explicit iPad 8-pane split control surface + Stage Manager narrow collapse** gives touch and keyboard users clear visibility into the 8-pane quota, independent companion panes, and lossless narrow-window folding.

### Platform Notes

- **macOS (`980×640`–`1240` @1×)**: Tested with `.aqua` / `.darkAqua` and `.large` / `.accessibility2` (1.55× equivalent). All 28 renders verified distinct and unclipped.
- **iPhone (`402×874` @2×, iPhone 17 Pro Simulator)**: Tested across Light/Dark × Default/AX1. All 24 renders verified with clean safe-area clearance above the home indicator and single-line `RouteBadgeView` fitting.
- **iPad (`1210×834` landscape @2× & `438×834` narrow multitasking @2×, iPad Pro 11-inch Simulator)**: Tested across Light/Dark × Default/AX1. All 28 renders verified, including recursive 4-pane `TerminalSplitTree` layout, dedicated 8-pane split-controls view, and narrow Stage Manager folding view.
