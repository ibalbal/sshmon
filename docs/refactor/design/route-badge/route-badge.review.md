# 路由徽标 · Apple Design 审查

审查对象为 macOS 和 iPhone 的 SwiftUI 组件、状态矩阵、六处摆放位置和原生详情内容。用户在终端或设备列表中可以直接辨认当前路径，详情用于排查连接。**评级：优秀。Critical 0，High 0。**

2026-12-12 复审已移除徽标右侧的下拉箭头。整个带边框的徽标都能打开详情，悬停、键盘焦点和 VoiceOver 提示「打开路由详情」仍然保留。演示路径变化的按钮独立放在状态样例下方。参照 `buttons.md › Content` 对按钮用途的要求 “Ensure that each button clearly communicates its purpose.”，对应 [RouteBadgeView.swift 第 50–79 行](../../../../App/Shared/InProcess/Prototypes/RouteBadgeView.swift#L50-L79)。

## 五个维度

| 维度 | 审查结果 |
| --- | --- |
| 可访问性 | 路径和状态都有图标与文字。VoiceOver 标签含路径、已测延迟和绕过代理状态；重连时长和动作分别可访问。徽标和重连按钮的目标尺寸分别至少为 macOS 28 pt、iOS 44 pt。按系统设置使用大字；行在窄宽度或大字号下可堆叠，详情和状态长页可滚动。参照 `accessibility.md › Vision / Mobility`、`typography.md › Supporting Dynamic Type`。 |
| 平台惯例 | macOS 使用有锚点的 SwiftUI popover，iOS 使用单个系统 sheet，带抓手、关闭按钮和系统下滑退出。会话标题保留主要位置。参照 `popovers.md › Best practices`、`sheets.md › Best practices / Mobile`。 |
| 排版、颜色与材质 | 系统文字、背景和描边适配浅色与深色，延迟用等宽数字。路径种类靠符号和字词区分。详情按路径、技术数据和原因组织，终端保留最大内容面积。参照 `color.md › Inclusive color / System colors`、`layout.md › Visual hierarchy / Adaptability`。 |
| 交互与反馈 | 路由类型变化触发 160 ms 淡入淡出，减弱动效下直接更新。等待、断开、自动重连各有文字说明。重连样例按钮只推进预览状态。参照 `motion.md › Providing feedback`、`buttons.md › Best practices`。 |
| 文案 | 入口文案区分「等待路由」「已断开」「正在重新连接」。已观测延迟和绕过代理在徽标可见，技术字段及选择原因可从详情读取。无会话的普通 SSH 主机行省略路径。参照 `writing.md › Getting started / Best practices`。 |

## 对比度

从默认字号状态矩阵的直连徽标取样，使用 PNG 色彩配置转换到 sRGB。前景取实色字芯，背景取内部实色区域。下表按 WCAG 相对亮度公式计算。

| 平台与外观 | 文字 | 填充 | 对比度 |
| --- | --- | --- | --- |
| macOS 浅色 | `#313131` | `#F5F5F5` | 11.93:1 |
| macOS 深色 | `#E4E4E4` | `#2D2D2D` | 10.83:1 |
| iPhone 浅色 | `#000000` | `#F1F1F1` | 18.59:1 |
| iPhone 深色 | `#FFFFFF` | `#28282A` | 14.71:1 |

第一版快照中短路径名出现逐字母折行，macOS 详情中原因落在裁切边缘。复查前已调整徽标和状态行的理想宽度，并让详情按可用空间排版。大字号下较窄的行将完整徽标移到下一行。

## 验证范围

两端直接编译 `App/Shared/InProcess/Prototypes/` 中的组件和样例。已用 Swift 6 严格并发模式重新编译快照宿主，在 macOS 和 iPhone 17 Pro 模拟器[导出 24 张快照](../../phase-1-evidence/p1-06-route-snapshots.log)。[逐张校验](../../phase-1-evidence/p1-06-png-check.log)确认含徽标的 16 张均已更新，8 张详情与上版逐字节一致。复测直连徽标在两端浅色和深色下的文字对比度，结果与上表一致。

macOS 详情快照展示 SwiftUI 弹窗内容，iPhone 快照展示原生 sheet。VoiceOver 和减弱动效依据代码审核，此轮未做真机辅助技术走查。生产接线后的交互走查属于阶段二。
