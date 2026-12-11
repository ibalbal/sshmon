# 5e-r C1 并发认证与记住密码

macOS 直装 App 测试宿主走真实 Unix socket 和隔离 netd。iPhone 模拟器的 C1 宿主链接正式 Swift 认证界面和实际 Go cbridge，并将独立钥匙串组写入模拟器 Mach-O。两端都使用本机 SSH 夹具与生产钥匙串实现。测试为每次运行分配独立主机 UUID 和钥匙串服务名，结束时清理测试密码。

| 阶段 | 两端实测 |
| --- | --- |
| 首次打开 Terminal、SFTP 与 Fleet | 同时请求同一主机，只发出一个指纹和一个密码提示。三个功能均可用，且各有不同的会话 ID。保持「记住」关闭，验证钥匙串中没有密码。 |
| 断开并重连，勾选「记住」 | 清理闲置 SSH 租约后再次打开三个功能。只发出一个密码提示。应答后观察到实际钥匙串写入，确认写入对应服务器 UUID。 |
| 使用已确认的密码再次重连 | 清理闲置租约，从钥匙串读取凭据并再次调用三个连接入口。没有发出提示，终端回显、SFTP 列表和 Fleet 样本均正常。 |

macOS 用例 `AirTTYNetdKillTests.testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce` 包含在 `test-all.sh` 的 App 测试中。 [运行日志](macos-direct-host/run.log) · [首次指纹](macos-direct-host/hostKeyUnknown.png) · [密码](macos-direct-host/password.png)

iPhone 用 `bash App/Tests/Prototypes/run-ios-concurrent-auth.sh <模拟器 UUID> "$PWD/.build/p1-05e2/c1-fixtures/connection-ssh" <输出目录>` 运行。日志中两条 UIKit appearance transition 消息来自测试宿主将表单渲染为 PNG。 [运行日志](iphone-cbridge/run.log) · [首次指纹](iphone-cbridge/hostKeyUnknown.png) · [密码](iphone-cbridge/password.png)

C1 通过 live presenter 提交应答。开关实际点击、启用状态和系统说明由独立的正式 App XCUITest 验证。 [开关证据](../iphone-toggle/README.md)
