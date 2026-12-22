# 终端会话状态与生命周期操作 · Apple Design 审查

## Summary

审查对象为 macOS 终端窗口、iPhone 终端页与 iPad 分屏窗格的 SwiftUI 假数据原型（`App/Shared/InProcess/Prototypes/TerminalSessionState*.swift`）、平台预览、快照宿主及 56 张三端全矩阵 PNG 快照。设计主张为「**终端始终是主角，功能层安静交代三件事：连着谁、能不能写、有没有存；仅当确实需要用户介入时，亮起全局唯一的『需要你』语言**」。标志性识别点是复用 `RouteBadgeView` 的单层紧凑头部状态条与克制的青色「需要你」信号，与实色终端画布形成清晰的两层秩序。**总体评级：优秀（Excellent）。Critical 0，High 0。**

## PLAN §5.2 专项核查（第 1、2、7 条）

| 主张 | 核查结论 | 证据 |
| --- | --- | --- |
| **第 1 条 · 终端是主角** | 通过 | 终端画布保持实色不透明（`#12171F`），绝不使用毛玻璃或叠加气泡遮挡输出行；所有状态、控制申请、存档按钮与缺口条均位于画布上方功能层。即便同时出现只读旁观、存档失败与回放缺口三项状态，实色终端仍占据主视觉面积（macOS 约 73%，iPhone 约 69%，iPad 分屏左窗格约 74% / 右窗格约 84%）。 |
| **第 2 条 · 全局唯一的「需要你」语言** | 通过 | 严格复用 `Color.airttyConnectionAttention`（浅色 `#005752` / 深色 `#73E3D6`）+ `person.crop.circle.badge.exclamationmark` +「需要你」文字，与 `AirTTYConnectionAttention` 语义完全一致。仅用于三类必须由用户决定/处理的状态：**申请控制被拒绝（可重新申请）**、**存档写入失败或容量受限**、**忘记会话后存档删除失败重试**。普通连接中、断线自动重连中、前台/后台启动恢复、正在申请控制中、历史只读及敏感/访客不存档策略均使用中性语义色，绝不滥用「需要你」。 |
| **第 7 条 · 动效克制且有意义** | 通过 | 仅在有意义的状态跃迁（控制权变化 180 ms 淡入淡出、复用 `RouteBadgeView` 路由类型切换 160 ms 淡入淡出）使用短促过渡；高频终端输出与列表滚动零额外动画。系统开启 `accessibilityReduceMotion` 时动画设为 `nil` 且所有进度指示器退化为静态 SF Symbol（`arrow.triangle.2.circlepath` / `hourglass`）。 |

## 五个审查维度

| 维度 | 审查结果与 HIG 依据 |
| --- | --- |
| **1. 可访问性**（Critical 0） | 全部状态由「SF Symbol + 文字」双通道表达，不单靠颜色传递信息（`accessibility.md › Vision`：“Offer visual indicators, like distinct shapes or icons, in addition to color”）。macOS 控件热区 ≥ 28×28 pt，iPhone / iPad 控件热区 ≥ 44×44 pt（`accessibility.md › Mobility`：“iOS, iPadOS: 44x44 pt; macOS: 28x28 pt”）。全量文本遵循动态字体（macOS 最小 10 pt、iOS/iPadOS 最小 11 pt），在 macOS AX2（1.55×）与 iPhone/iPad AX1 大字号下经 `ViewThatFits` 自动折行堆叠且零截断（`typography.md › Supporting Dynamic Type`）。支持 `colorSchemeContrast == .increased` 加深描边与 `accessibilityReduceMotion` 停用动效。VoiceOver 对每个状态控件组合朗读语义与操作提示，装饰图标 `accessibilityHidden(true)`。 |
| **2. 平台惯例**（High 0） | macOS 终端窗格使用窗口标签栏、菜单栏与右键入口、锚定 popover 展示存档详情（`designing-for-macos.md › Best practices`、`popovers.md › Best practices`），且不在窗口底部摆放关键控制（`layout.md › Desktop (macOS)`）。iPhone 合并顶栏与会话标题，使用单层带抓手与显式「关闭」按钮的原生 `pageSheet` 展示详情，滑动与长按入口均在更多菜单保留显式替代（`designing-for-ios.md › Best practices`、`sheets.md › Mobile (iOS, iPadOS)`、`accessibility.md › Mobility`）。iPad 分屏窗格采用 1 pt 细分隔线隔开双独立窗格，宽屏用原生 `formSheet` 展示详情，同时支持触控与外接键盘 `⌘W`（`designing-for-ipados.md › Best practices`、`split-views.md › Tablet (iPadOS) / Desktop (macOS)`）。标准快捷键仅使用 `⌘W` 关闭标签，不劫持 `⇧⌘W` / `⌥⌘W` 等系统组合键（`keyboards.md › Standard keyboard shortcuts`）。功能层与实色内容层严格分离，不在内容层滥用透明/毛玻璃（`liquid-glass.md › The two layers`）。 |
| **3. 排版、颜色与材质**（High 0） | 仅使用系统字体 SF Pro 与等宽 SF Mono（用于终端内容、时间与快捷键），零多余字体（`typography.md › Conveying hierarchy`）。所有界面表面采用系统语义背景色，自动适配浅色与深色模式，无应用级外观开关（`dark-mode.md › Best practices`）。一种颜色只表达一种含义：青色仅代表「需要你」，深蓝 `#1752A3` 仅代表显式主操作（「重新连接」「重试保存」「重试删除存档」），深红 `#B81C24` 仅代表破坏性确认按钮（`color.md › Best practices`）。策略性不存档（`lock.shield` 敏感会话、`shield` 访客会话）采用中性样式，绝不伪装为失败。 |
| **4. 交互与反馈**（High 0） | 启动恢复立即可见本地合法存档画面，后台标签切换时才附着，不空白等待（`loading.md › Best practices`：“Show something as soon as possible”）。断线重连完全委托给 `RouteBadgeView`，避免出现两套重连计时与按钮。存档失败与回放缺口采用界面内持续/单次低干扰条，绝不重复弹窗打断（`feedback.md › Best practices`、`alerts.md › Best practices`：“Avoid using an alert merely to provide information”）。非破坏性的「关闭标签（保留会话）」不弹确认框；破坏性的「结束会话」与「忘记会话（同时结束进程）」均设明确二次确认、清晰「取消」按钮，且破坏性按钮绝不设为 Return 默认键（`buttons.md › Role`：“Don’t assign the primary role to a button that performs a destructive action”、`alerts.md › Buttons`）。宿主拒绝结束或未确认退出时保留标签与存档，删除失败明确告知重试不会重复终止进程。 |
| **5. 文案**（High 0） | 按钮全部使用结果导向的动词短语（「申请控制」「重新申请」「重新连接」「结束进程」「删除历史画面」「结束进程并删除」「重试删除存档」），不出现含糊的「确定」（`writing.md › Best practices`、`alerts.md › Buttons`）。结束确认明确写出「进程将被结束」，忘记确认明确写出「历史画面将被删除」，存档失败严格对齐用户裁定 A「最新画面暂未保存 · 上次保存 HH:mm」。中英文双语结构齐备，按平台分别表述「菜单栏 / 右键」与「左滑 / 长按菜单」（`writing.md › Best practices`：“Write for how people use each device”）。 |

## Improvements（Medium / Low）

- **[Medium] 历史只读内联查找栏与快捷复制反馈**：当前原型在历史只读状态条标注「可复制与搜索」以明确能力边界；进入 05C / 06C 真实接线时，应直接复用终端已有 `⌘F` 搜索栏（§13.3）与选区复制，无需新增重复按钮。依据：`design-principles.md › Simplicity`（“Include just what’s necessary.”）。
- **[Low] 后台标签悬停提示与长会话名折行**：macOS 标签栏在 6–8 个并发标签且会话名较长时，正式接入应限制单个标签最大宽度并在 tooltip 展示完整会话名与「本地存档 · 切换后附着」说明。依据：`buttons.md › Content`（macOS tooltip 说明）。

## Craft Notes

该设计具备清晰克制的工具性格：正常连接、正常保存时头部几乎退隐为「会话名 + 路由徽标 + 已保存 HH:mm」，把全部舞台留给终端正文；只在真正需要人工决策时亮出青色「需要你」或深蓝恢复按钮。首轮视觉巡检中移除了 iPhone 端冗余的顶部副标题栏（“Remove one accessory”），使移动端默认字号下终端占比从约 58% 提升至约 69%。

## 对比度实测（WCAG 2.1）

全部色彩对均按代码实际 sRGB 值计算 WCAG 相对亮度对比度（底线：普通字号 ≥ 4.5:1；自定义色力争 ≥ 7:1），无任何一项低于 4.5:1：

| 元素 | 前景 | 背景 | 对比度 | 达标 |
| --- | --- | --- | ---: | --- |
| 需要你标签（浅色） | `#005752` | `#E8F0EF`（9% 叠白） | **7.33:1** | AAA |
| 需要你标签（深色） | `#73E3D6` | `#344646`（16% 叠深面板） | **6.49:1** | AA+ |
| 主操作按钮（重新连接 / 重试保存 / 重试删除） | `#FFFFFF` | `#1752A3` | **7.60:1** | AAA |
| 破坏性确认按钮（结束进程 / 结束进程并删除） | `#FFFFFF` | `#B81C24` | **6.52:1** | AA+ |
| 破坏性菜单文字（浅色面板） | `#B2171F` | `#FFFFFF` | **6.89:1** | AA+ |
| 破坏性菜单文字（深色面板） | `#FF7A73` | `#28282A` | **5.81:1** | AA+ |
| 辅助说明文字（浅色面板） | `#474747` | `#FFFFFF` | **9.23:1** | AAA |
| 辅助说明文字（深色面板） | `#C7C7C7` | `#28282A` | **8.69:1** | AAA |
| 中性状态胶囊（浅色） | `#000000` | `#F0F0F0` | **18.38:1** | AAA |
| 中性状态胶囊（深色） | `#FFFFFF` | `#353537` | **12.25:1** | AAA |
| 终端正文（白字 / 实色底） | `#FFFFFF` | `#12171F` | **18.00:1** | AAA |
| 终端提示符（薄荷绿 / 实色底） | `#82DEBF` | `#12171F` | **11.26:1** | AAA |
| 只读旁观提示（`#B8B8B8` / 实色底） | `#B8B8B8` | `#12171F` | **9.03:1** | AAA |

## 首轮快照巡检中发现并已修复的问题

1. **iPad 浅色模式主操作按钮对比度缺陷（原 Critical，已清零）**：首轮渲染发现根视图 `.foregroundStyle(.primary)` 渗入 `.buttonStyle(.borderedProminent)`，导致 iPad 浅色模式下「重新连接」「重试删除存档」出现黑字配深蓝底。改为独立 `TerminalSessionStateActionButton` 并显式锁定 `.foregroundStyle(.white)` 后，全平台稳定达到 7.60:1。
2. **iPhone 头部过高与按钮胶囊膨胀（原 High，已清零）**：合并 iPhone 返回键与会话标题行、统一紧凑热区按钮样式（保持 ≥ 44×44 pt 命中区且不额外叠加外框厚度），回收约 90 pt 垂直高度还给终端画布。
3. **macOS 状态矩阵与详情高度裁切（原 High，已清零）**：扩大 macOS 快照与详情视图高度，确保底部「Shell 已替换」与「访客不存档策略」完整可见；同时扩展 iPad `formSheet` 尺寸并增加状态页滚动底端图。
4. **iPad 生命周期入口文案未体现触控+外接键盘双模式（原 Medium，已清零）**：按 `macOS / iPhone / iPadSplit` 三端区分入口标签，iPad 同时标注 `⌘W / 左滑 / 更多` 与 `长按 / 右键 / 左滑` 并展示 ≥ 44 pt 触控操作预览。

## What Works（下一阶段接入时应保留）

- 直接组合已有 `RouteBadgeView`，彻底避免重连倒计时与「立即重连」重复表达。
- `TerminalSessionStateHeaderBar` + `TerminalSessionStateInlineNoticeStrip` 通过 `ViewThatFits` 在宽窗口、iPad 窄分屏、iPhone 竖屏与 AX1/AX2 大字号间平滑降级。
- 「策略不存档」（敏感/访客）与「存档失败」（需要你）在图标、色系与详情操作上彻底分道，用户不会把安全策略误判为故障。
- 结束进程与忘记会话（含可选结束进程）的二次确认文案直接点明不可逆后果，并保留宿主拒绝与删除失败后的现场恢复路径。

## Platform Notes 与验证范围

- **已完成验证**：macOS `SSHMon` 与 iOS 模拟器 `SSHMonIOS` 完整 Xcode 构建通过；Swift 6 严格并发模式编译快照宿主并在 macOS、iPhone 17 Pro 模拟器、iPad Pro 11-inch (M4) 模拟器导出并校验 **56 张 PNG 快照**；逐张抽查浅色/深色与默认/大字号渲染；`check-unwired-hooks.sh` 零违规；所有新建 Swift 文件 ≤ 346 行且无 `ObservableObject` / `try?` / 单例补丁。
- **留待 05C / 06C 生产接线后实测**：真实物理设备 VoiceOver 朗读顺序、Full Keyboard Access 完整焦点环与 Switch Control、macOS 真实菜单栏与右键菜单交互、iOS 真机列表左滑手势与 `UIActionSheet` / `UIAlertController` 触感反馈。
