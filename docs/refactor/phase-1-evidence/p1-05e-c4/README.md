# P1-05 5e 阶段二 · 浅色默认字号对照

对照图左侧为获批原型，右侧为阶段二 App 界面。真实事件、App 夹具及专用实现宿主的来源分别标注。模拟器原图保留在本目录。

## macOS

45 个场景均有对照。首次指纹和密码源自真实直装 netd 的回环测试。其余 43 个场景在直装 App XCTest 宿主中通过带类型的夹具捕获正式视图。模态画面保留生产 Workbench 和对话内容，合成不依赖桌面焦点。 [全部 45 组对照与五维自查](macos/README.md) · [截图测试日志](macos/run.log)

## iPhone

45 个场景均有对照，其中 14 个来自隔离安装的 iPhone 模拟器 App，经 XCUITest 实际操作。其余 31 个由临时 XCTest 宿主链接正式 App 可执行文件，使用带类型的夹具呈现正式 SwiftUI 界面。开流拒绝的夹具使用 UIKit 原生 sheet，途中拒绝使用各功能共用的状态横幅，背景为测试终端。恢复、队列与凭据夹具使用正式表单和事件展示组件。 [实际 App 原图](iphone-live/) · [App 宿主测试](iphone-app-fixture/run.log) · [截图导出记录](iphone-app-fixture/attachments.log) · [复跑脚本](../../../../App/Tests/Prototypes/run-ios-app-hosted-snapshots.sh) · [复跑日志](iphone-app-fixture/reproducer.log)

| 分类 | 实际 App | App 测试宿主 |
| --- | --- | --- |
| 主机指纹 | [首次](iphone-live-comparison/hostKeyUnknown.png) · [跳板](iphone-live-comparison/hostKeyUnknown-jump.png) · [已变化](iphone-live-comparison/hostKeyChanged.png) · [替换确认](iphone-live-comparison/hostKeyChanged-confirm.png) · [吊销](iphone-live-comparison/revoked.png) | |
| 凭据 | [钥匙串不可用](iphone-live-comparison/password.png) · [验证码](iphone-live-comparison/oneTimeCode.png) · [多问题](iphone-live-comparison/challenge.png) | [可用的密码保存](iphone-app-fixture/credentials/password.png) · [密钥口令](iphone-app-fixture/credentials/passphrase.png) · [外部签名](iphone-app-fixture/credentials/externalSign.png) |
| 等待队列 | [等待主机](iphone-live-comparison/hosts.png) · [重新打开](iphone-live-comparison/review.png) · [下滑稍后处理](iphone-live-comparison/deferred.png) · [明确取消](iphone-live/cancelled.png) | [前台](iphone-app-fixture/queue/foreground.png) · [后台](iphone-app-fixture/queue/background.png) · [快照撤下](iphone-app-fixture/queue/snapshot-dismissed.png) |
| 拒绝 | | [20 类组合](iphone-app-fixture/denied/) |
| 连接与恢复 | [认证失败](iphone-live-comparison/auth-failed.png) · [重连](iphone-live-comparison/reconnecting.png) | [队列已满](iphone-app-fixture/reconnect/queue-full.png) · [连接服务重启](iphone-app-fixture/reconnect/service-restarting.png) · [输入未发送](iphone-app-fixture/reconnect/new-session.png) · [需要认证](iphone-app-fixture/reconnect/auth-required.png) |
| 连接请求 | [为空](iphone-live-comparison/empty.png) · [离线](iphone-live-comparison/offline.png) | [检查中](iphone-app-fixture/availability/loading.png) |

实际操作包括指纹和凭据验证、终端断线恢复、密码输入失败，以及下滑后重开并明确取消。无访问权限的 Keychain 分支在真实模拟器表单中显示为置灰。截图索引中的下滑和取消是额外的交互证据，共用 C1 专用宿主的两张对照也保留。 [键盘和下滑](iphone-live/run-focus-and-deferral.log) · [指纹和凭据](iphone-live/run-expanded.log) · [重连与空状态](iphone-live/run-reconnect-availability.log) · [离线](iphone-live/run-offline.log) · [真实 cbridge 三流测试](../p1-05e-c1/iphone-cbridge/run.log)

## Apple Design 五维自查

| 维度 | 自查 |
| --- | --- |
| 可访问性 | 状态都有文字和图标。iPhone 的凭据字段拥有持续可见标签和对应的无障碍名称，原生输入控件保持焦点。XCUITest 验证了实际输入后提交和主机拒绝。iPhone 主按钮和取消控件均使用 44 pt 点击区。代码色值的普通蓝色主按钮白字对比约 7.60∶1，浅色青色待办文字对白底约 8.49∶1。 [Accessibility › Vision 与 Mobility](../../../../.claude/skills/apple-design/references/hig/accessibility.md#vision) |
| 平台惯例 | 使用原生 sheet、iPhone detent 和 drag indicator。实际模拟器验证下滑保留待办，原终端页可重新打开，明确取消后才移除。Mac 指纹变化首步以取消为主操作，最后替换无 Return 默认动作。 [Sheets › Best practices](../../../../.claude/skills/apple-design/references/hig/sheets.md#best-practices) · [Buttons › Role](../../../../.claude/skills/apple-design/references/hig/buttons.md#role) |
| 排版、颜色和层级 | 端点、确认问题和输入按同一顺序排列。SHA256 以等宽显示且可换行，双指纹保留完整信息。工作台原内容和曾经的采样在错误状态仍可读。 [Typography › Conveying hierarchy](../../../../.claude/skills/apple-design/references/hig/typography.md#conveying-hierarchy) · [Layout › Visual hierarchy](../../../../.claude/skills/apple-design/references/hig/layout.md#visual-hierarchy) |
| 交互 | 完整快照原子地移除失效表单。iPhone 键盘输入经单一可滚动表单，键盘弹出时焦点不会因副本交换而丢失。模拟器用真实的回环断线触发重连。Mac 终端显示排队、队列已满及输入丢弃。 [Feedback › Best practices](../../../../.claude/skills/apple-design/references/hig/feedback.md#best-practices) |
| 文案 | 信任确认解释对象与保存结果，禁用钥匙串控件旁展示原因。拒绝理由由类型决定并支持结构化时间。重连说明输入将于续上后发送，字节数只保留于无障碍描述。 [Writing › Best practices](../../../../.claude/skills/apple-design/references/hig/writing.md#best-practices) |

浅色默认字号的双端对照与已实测交互自查 Critical 0、High 0。真机 VoiceOver 和硬件安全密钥操作属于独立的实机验证。 [iPhone 自查明细](iphone-live/audit.md) · [macOS 自查明细](macos/README.md#apple-design-自查)
