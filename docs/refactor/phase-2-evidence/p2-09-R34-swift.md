# P2-09-R34 · 段 B · Swift 静默读取

2026-12-18，终点线第 1 项。定向测试 **15 通过、0 失败**。未改 Go、scripts、契约或 wire，未跑全量门禁。

## 实现

- SSHMonCore 的 `AirTTYProviderEvents` 按本次取材判断是否已绑定 PTY、监控流或转发。恢复和非交互请求使用后台上下文，不沿用首次主动连接的前台权限。`ConnectionClient+Provider` 将过期引用映射为 `stale`，其他平台读取失败返回 `unavailable`。
- macOS 分工涉及 `CredentialsStore+SSHKeyVault.swift`、`CredentialsStore+IdentityVault.swift`、`AirTTYConnectionCredentials.swift` 和 `P209R34MacBookmarkTests.swift`。安全作用域和旧书签均带 `.withoutUI`、`.withoutMounting`。过期即拒绝，不续签、不回退到路径。保留 Keychain 禁交互策略。
- iOS 的 `MobileKeychainStore`、修订读取和 `FleetCredentialVault` 凭据源统一使用查询入口。静默查询逐次创建 `LAContext` 并设置 `interactionNotAllowed = true`。主动连接的交互读取不附加该限制。没有删除公开符号。

## 验证与本地证据

| 命令与定向范围 | 结果 | 日志（相对 `.build/r34/`） |
| --- | --- | --- |
| `swift test --disable-sandbox --package-path Packages/SSHMonKit --filter` 精确选中书签 3、provider 生命周期 4、恢复不预读 1、authRequired 契约 1 | 9/9 | `kit.log` |
| `xcodebuild test -project SSHMon.xcodeproj -scheme SSHMon -destination platform=macOS`，逐项 `-only-testing:SSHMonAppTests/…`，首存恢复、证书替换、跳板修订 | 3/3 | `mac.log` |
| 在 `.build/r34/ios` 用 `xcodebuild test -scheme Probe -destination 'platform=iOS Simulator,id=BD29EE5D-BB1C-4CC2-9C8E-F8F57424CFC2' -parallel-testing-enabled NO`，逐项 `-only-testing:IOSCredentialsTests/P209R34SilentKeychainTests/…` | 2/2 + 1/1 | `ios.log`、`auth.log` |

SSHMonIOS 无 XCTest 目标。临时 Swift 包的测试目标直接链接 App 的 MobileKeychainStore 两文件、FleetCredentialVault 三文件、FleetCredentialSources、FleetConfigurationManifest 和 `App/Tests/Prototypes/P209R34SilentKeychainTests.swift`，依赖本地 SSHMonCore、SSHMonShared。未改 Xcode 工程。

注入 Keychain 验证禁止交互、认证失败均返回 `unavailable`，无交互重试。另用 FakeConnectionService 注入 `authRequired(credentialsRequired)`，确认恢复只请求一次并保留错误，等待用户操作。未联跑 Go，真机 Face ID、锁屏、硬件 SE 留给 P2-08。
