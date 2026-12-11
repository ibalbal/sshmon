# iPhone「记住密码」开关核对

在专用 iPhone 模拟器中，从实际 AirTTY 的 Fleet 页面打开终端。正式 cbridge 连接本机 SSH 夹具后显示密码界面。XCUITest 逐项读取开关的无障碍启用状态，点击开关并截图。

| 钥匙串 | 实测状态 | 证据 |
| --- | --- | --- |
| 可用 | 开关为原生的灰色关闭态，值为 0，可点击。点击后开关变绿，值变为 1。两个状态都显示普通保存说明。 | [点击前](iphone-password-keychain-available-off.png) · [点击后](iphone-password-keychain-available-on.png) · [XCUITest 日志](available-xcui.log) |
| 不可用 | 开关处于禁用态，值为 0。只显示 `prompt.keychainUnavailable` 的英文资源 “Keychain is unavailable on this device.” | [截图](iphone-password-keychain-unavailable.png) · [XCUITest 日志](unavailable-xcui.log) |

两项 XCUITest 均通过。可用版本以同一批 App 构建对象重链隔离测试副本，在 Mach-O 的 `__TEXT,__entitlements` 写入仅供该副本使用的模拟器钥匙串组。不可用版本使用同一构建产物的普通 ad hoc 签名。截图为原始 XCTest 附件，1206 × 2622。已导出附件并清理两个 `.xcresult`。

本轮 Apple Design 自查聚焦密码开关行和相邻文案，Critical 0、High 0。

| 核对项 | 结果 |
| --- | --- |
| 无障碍 | XCUITest 从无障碍树读取名称、启用状态和开关值。开关位置、禁用状态与说明文字一起表达状态。参照 `accessibility.md › Vision`。 |
| 平台惯例 | 表单行采用系统开关及其默认色；标题栏可取消，输入为空时继续按钮禁用。参照 `toggles.md › Mobile`、`sheets.md › Mobile`。 |
| 视觉 | 截图中标签、开关和说明在同一分组。开启和关闭时滑块位置清楚。说明使用系统文字样式，原型导出覆盖深色与较大字号。参照 `layout.md › Visual hierarchy`、`typography.md › Supporting Dynamic Type`。 |
| 交互 | 实际点击可用状态时开关从 0 变为 1。不可用状态禁止操作。密码提交、会话确认与写入另由 C1 验证。参照 `entering-data.md › Best practices`。 |
| 文案 | 普通说明说明了保存目的，不可用说明解释无法保存的原因。两种状态通过同一套本地化资源输出。参照 `writing.md › Best practices`。 |
