# P2-09 D5b · iOS 按需认证与端点匹配 · 2026-12-17

**实现与删除**

- 清单组修改 iOS Stores 下的 `FleetConfigurationManifest`、`FleetCredentialVault`、`FleetCredentialVault+Material` 和 R2 的 ManifestLoad、Edit 用例。校验完整跳板链和 Keychain 字段，缺失或不可读时拒绝发布、写入与 GC。重载和提交在同一文件锁内发布，旧写入者不能覆盖新提交。分离存储地址与认证修订，补齐旧空记录，首次记住密码保留修订，替换时轮换。
- 主代理修改 `FleetConfigurationStore`、`FleetStore+Targets`、`FleetCredentialSources`、`FleetCredentialEditor`、转发注释及 R2 的 TransactionSimulator、InProcess、Fleet、Restart 用例。移除 `prepareLeader`、`leaderPreparation`、`migrationReferences` 和整包读取，清除测试对 `AirTTYDialCredentials`、`dialCredentials`、`authorizationLedger` 的依赖。预览只查元数据，显式操作迁移旧加密 PEM，供材按端点和 need 读字段。
- Core 组修改 `AirTTYProviderEvents.swift`、`P209ProviderEventTests.swift`。删除解析地址、端口和用户名比较，凭据按 recordId、role、index、credentialRevision 及当前完整绑定核验。真实认证组新增 `AirTTYP209PullBridge.swift`、`run-ios-p209-pull-bridge.sh`。

**定向验证**

旧实现已复现悬空跳板、缺字段仍 GC、空记录与迁移重启修订漂移、过度读取、旧 PEM 无法连接及编辑器失效，见 `.build/d5b-red{3,4,5,6}.log`。

| 命令（仓库根目录执行） | 结果 |
| --- | --- |
| `cd Packages/SSHMonKit && swift test --filter P209ProviderEventTests` | 先红后绿，8/8。模拟 netd 解析 ssh_config 别名，三项地址字段均变化仍供材，错记录或修订拒绝 |
| `bash App/Tests/Prototypes/run-ios-p209-r2.sh F9CCA35F-6EFE-4AE1-8461-5FB87CBC0255 .build/d5b-final` | 72/72，含 9 个进程重启点。加强存储断言后 `AIRTTY_R2_PHASES=restart` 复跑 9/9。见 `.build/d5b-{final,restart}.log` |
| `AIRTTY_PULL_BRIDGE="$PWD/.build/p2-09-r2-ios/libSSHMonMobileCore.a" App/Tests/Prototypes/run-ios-p209-pull-bridge.sh BD29EE5D-BB1C-4CC2-9C8E-F8F57424CFC2 .build/d5a-fixture/connection-ssh` | 源码编译 arm64 cbridge，3 个独立进程各一次真实 SSH 认证和 SFTP 读目录，跨重启修订一致，私钥目标一次性密码覆盖不改原材料。见 `.build/d5b-bridge-final.log` |

**边界**　iOS 模拟器验证，未跑真机或真实 OpenSSH 别名解析。双轨全量门禁由主代理执行。本段无新增契约问题。
