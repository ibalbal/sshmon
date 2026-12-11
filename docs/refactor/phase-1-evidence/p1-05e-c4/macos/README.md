# macOS 浅色默认字号对照

左侧是阶段一批准原型，右侧来自直装 App 的 XCTest 宿主。首次指纹和密码画面使用真实 netd 的回环 SSH 事件。其余 43 张使用带类型的夹具，展示阶段二 Workbench、认证表单和终端、文件、Fleet 界面。为了在不依赖桌面焦点的情况下采集，模态画面在 App 宿主中把生产 Workbench 和生产对话内容合成。文件和 Fleet 只采集对应功能面板。截图可验证布局与文案。宿主窗口未激活，画面中的原生主按钮可能呈灰色；阶段二 Gallery 的活动窗口样例另行验证指纹变化页「取消」主按钮的蓝色填充。原生窗口切换、键盘焦点和硬件签名流程仍需实际交互复核。 [活动窗口 Gallery 补充截图](host-key-review-active-window.png) · [三项截图测试日志](run.log) · [真实 netd 验证](../../p1-05e-c1/macos-direct-host/)

| 分类 | 对照 |
| --- | --- |
| 连接请求 | [空](availability/empty.png) · [检查中](availability/loading.png) · [离线](availability/offline.png) |
| 主机指纹 | [首次](host-key/hostKeyUnknown.png) · [经跳板](host-key/hostKeyUnknown-jump.png) · [变化](host-key/hostKeyChanged.png) · [替换确认](host-key/hostKeyChanged-confirm.png) · [已吊销](host-key/revoked.png) |
| 凭据 | [密码](credentials/password.png) · [钥匙串不可用](credentials/password-keychain-unavailable.png) · [密钥口令](credentials/passphrase.png) · [验证码](credentials/oneTimeCode.png) · [多问题](credentials/challenge.png) · [硬件签名](credentials/externalSign.png) |
| 等待队列 | [前台](queue/foreground.png) · [后台](queue/background.png) · [等待主机](queue/hosts.png) · [处理下一台](queue/review.png) · [快照撤去](queue/snapshot-dismissed.png) |
| 开流拒绝 | [未授权](denied/open-notPermitted.png) · [撤销](denied/open-revoked.png) · [过期](denied/open-expired.png) · [移除](denied/open-deviceRemoved.png) · [身份未知](denied/open-unidentified.png) |
| 终端流拒绝 | [未授权](denied/terminal-notPermitted.png) · [撤销](denied/terminal-revoked.png) · [过期](denied/terminal-expired.png) · [移除](denied/terminal-deviceRemoved.png) · [身份未知](denied/terminal-unidentified.png) |
| 文件流拒绝 | [未授权](denied/sftp-notPermitted.png) · [撤销](denied/sftp-revoked.png) · [过期](denied/sftp-expired.png) · [移除](denied/sftp-deviceRemoved.png) · [身份未知](denied/sftp-unidentified.png) |
| Fleet 流拒绝 | [未授权](denied/fleet-notPermitted.png) · [撤销](denied/fleet-revoked.png) · [过期](denied/fleet-expired.png) · [移除](denied/fleet-deviceRemoved.png) · [身份未知](denied/fleet-unidentified.png) |
| 恢复 | [重连](reconnect/reconnecting.png) · [队列已满](reconnect/queue-full.png) · [服务重启](reconnect/service-restarting.png) · [输入未发送](reconnect/new-session.png) · [认证失败](reconnect/auth-failed.png) · [需要认证](reconnect/auth-required.png) |

## Apple Design 自查

| 维度 | 结论 |
| --- | --- |
| 可访问性 | 状态使用图标、标题和文字原因。保密字段使用遮挡输入和可见标签，指纹可以选择复制。检查了浅色默认字号和控制状态，增大字号及辅助技术焦点顺序需要实际交互验证。 [Accessibility › Vision](../../../../../.claude/skills/apple-design/references/hig/accessibility.md#vision) |
| 平台惯例 | 连接请求和拒绝使用标准 SwiftUI 控件。普通确认场景有明确的取消或关闭动作，替换指纹最后一步要求主动执行。 [Designing for macOS › Best practices](../../../../../.claude/skills/apple-design/references/hig/designing-for-macos.md#best-practices) · [Sheets › Best practices](../../../../../.claude/skills/apple-design/references/hig/sheets.md#best-practices) |
| 排版、颜色与层级 | 主机端点、状态、说明和操作顺序保持一致。文件、Fleet 和终端仍可读取已有内容。以代码所用颜色按白底计算，普通主按钮白字对深蓝底约 7.60∶1，青色待办文字约 8.49∶1。 [Typography › Conveying hierarchy](../../../../../.claude/skills/apple-design/references/hig/typography.md#conveying-hierarchy) · [Color › Best practices](../../../../../.claude/skills/apple-design/references/hig/color.md#best-practices) |
| 交互 | 后台等待保留在工具栏，快照撤去旧表单后仍显示其余待办。终端重连保留输出，输入已满与未发送有各自的文字反馈。 [Feedback › Best practices](../../../../../.claude/skills/apple-design/references/hig/feedback.md#best-practices) |
| 文案 | 拒绝原因告知发生了什么及如何处理。输入排队说明续上后发送，字节数只保留于无障碍值。生产 `authRequired` 对话保留关闭入口，原型另有「打开主机」动作；无法从某一来源安全路由到主机时，截图如实反映该差异。 [Writing › Best practices](../../../../../.claude/skills/apple-design/references/hig/writing.md#best-practices) |

在已捕获 macOS 画面的静态检查内未发现 Critical 或 High 项。全链路交互、VoiceOver 和全键盘访问未由这些截图验证。
