# Apple Design 自查 · 本机终端文件夹访问

**Critical 0 · High 0。** 范围是 macOS SwiftUI 原型源码和 16 张本地渲染快照。终端保留命令和原始报错，授权说明和恢复动作出现在同一个终端区域。系统选择面板与确认框沿用原生样式。

| 维度 | 检查结果 |
| --- | --- |
| 可访问性 | 正文默认 13 pt，大字号 20.15 pt。按钮标签一起放大，主按钮在快照中的填色区域高 28 px 和 44 px（1×）。长文本可以换行，滚动区域保留完整内容。系统图标附文字，撤销控制的 VoiceOver 标签包含文件夹名。Return 和 Escape 对应打开与取消。依据 `accessibility.md › Vision / Mobility`、`typography.md › Supporting Dynamic Type`。 |
| macOS 惯例 | 选择面板使用 `NSOpenPanel`，带当前窗口时以 sheet 打开。撤销用原生确认框，取消可回到原处。设置说明使用 ⌘, 的标准入口。依据 `designing-for-macos.md › Best practices`、`settings.md › Best practices`、`buttons.md › Desktop (macOS)`。 |
| 排版、颜色与材质 | 文件路径与命令使用等宽字体，正文和名称用系统字体。终端内容保持实色，系统栏材质仅用于顶部标题控件。应用已在连接提示使用的动作色用于唯一主操作。依据 `layout.md › Visual hierarchy / Adaptability`、`color.md › Best practices`、`dark-mode.md › Dark Mode colors`。 |
| 交互反馈 | 取消系统权限申请回原位。成功、撤销和书签保存失败在原位置反馈。路径失败保留终端输出，并提供手动重试前的授权入口。依据 `feedback.md › Best practices`、`privacy.md › Requesting permission`。 |
| 文案 | 首次打开时说明授权用途和可访问范围，随后仍可从终端或设置管理。直装版的禁用项旁保留说明。「授权文件夹…」在各入口使用同一名称。依据 `onboarding.md › Additional requests`、`privacy.md › Best practices`。 |

从快照取字形实色和背景实色，按 WCAG sRGB 相对亮度计算。

| 位置 | 浅色 | 深色 |
| --- | --- | --- |
| 正文／终端背景 | `#272727`／`#FFFFFF`，14.94:1 | `#DCDCDC`／`#171717`，13.07:1 |
| 文件夹列表文字／列表背景 | `#262626`／`#F7F7F7`，14.13:1 | `#DDDDDD`／`#1E1E1E`，12.27:1 |
| 启动按钮文字／填色 | `#FFFFFF`／`#143C92`，10.04:1 | `#FFFFFF`／`#143C92`，10.04:1 |

本次检查覆盖原型里的键盘快捷键和无障碍标签定义。运行中 VoiceOver、设置菜单入口、书签跨重启恢复和对子进程的生效范围属于阶段二真实接线验证。
