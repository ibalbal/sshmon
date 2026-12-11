# iPhone 认证提示与连接状态自查

使用 iPhone 模拟器、iOS 26.4、浅色、默认 Dynamic Type。实际 App 的 14 个场景用真实回环 SSH 或隔离的本地 cbridge 状态生成。其余 31 个场景用同一 App 可执行文件作为 XCTest 宿主，向已编译的生产表单、状态视图和 presenter 提供结构化夹具。五类开流拒绝使用 UIKit 原生页面 sheet。途中拒绝的三组截图验证各功能的生产横幅本身，工作区背景为终端夹具。真实 SFTP 传输和 Fleet 采样过期展示另由功能测试验证。

| 维度 | 审查结果 |
| --- | --- |
| 可访问性 | 校验中发现密码 sheet 在键盘挤压时切换了输入子树，XCTest 不能键入。现在可编辑表单在单一滚动视图中保留同一输入控件，焦点和问题名称直接绑定在字段。最终测试验证密码字段辅助功能名称、键入、提交和认证失败结果。提示同时使用文本和图标。浅色主按钮白字与蓝底约 7.6:1，深青待办图标及文字与终端浅色底约 8.0:1。 [Accessibility › Vision](../../../../../.claude/skills/apple-design/references/hig/accessibility.md#vision) · [Text fields › Best practices](../../../../../.claude/skills/apple-design/references/hig/text-fields.md#best-practices) |
| 平台惯例 | 真实 App 使用系统 sheet 和拖动指示器。下滑后待办仍显示，列表可以继续处理原提示。取消清理该请求。指纹变化的第一步以取消为突出选项，准备替换和最后确认名称、层级明确。吊销时信任按钮禁用且提示联系管理员。 [Sheets › Mobile](../../../../../.claude/skills/apple-design/references/hig/sheets.md#mobile-ios-ipados) · [Buttons › Role](../../../../../.claude/skills/apple-design/references/hig/buttons.md#role) |
| 排版、颜色与材质 | 端点置于说明之前。新旧指纹各有标题，长 SHA256 值以等宽字完整换行。原生 sheet 背景与终端层次清晰，同一区域的文字、按钮和图标在宽度 402 pt 的手机退出和回退路径中可见。 [Layout › Visual hierarchy](../../../../../.claude/skills/apple-design/references/hig/layout.md#visual-hierarchy) · [Typography › Conveying hierarchy](../../../../../.claude/skills/apple-design/references/hig/typography.md#conveying-hierarchy) · [Color › Inclusive color](../../../../../.claude/skills/apple-design/references/hig/color.md#inclusive-color) |
| 交互反馈 | 真正断开 SSH 后，终端显示正在重连、等待时长和立即重连入口。队列满、服务重启和输入未发送在 App 宿主夹具中各有可区分文案。输入排队横幅只说明续上后发送，视觉不显示字节数。 [Feedback › Best practices](../../../../../.claude/skills/apple-design/references/hig/feedback.md#best-practices) |
| 文案 | 密码、一次性验证码与多问题认证分别说明输入用途。钥匙串不可用时，开关置灰且原因在表单上可见。五种拒绝按结构化原因显示对应文案，撤销与到期时间按本地时区显示。 [Writing › Best practices](../../../../../.claude/skills/apple-design/references/hig/writing.md#best-practices) |

已观察界面无 Critical 或 High 发现。审查范围为浅色默认字号、实际手势与键盘、以及有夹具覆盖的截图。VoiceOver 完整导航和更大字号下的实际 App 页面未做专项实测。

[密码输入与下滑日志](run-focus-and-deferral.log) · [重连日志](run-reconnect-availability.log) · [31 个结构化夹具场景的 App 宿主日志](../iphone-app-fixture/run.log)
