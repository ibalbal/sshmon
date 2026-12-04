# SSH Mon 回归验证交接

2026-12-04 · Asia/Kuala_Lumpur

## 目标

在接手机器上完成 SSH 修复的剩余回归验证。交付逐项结果、失败日志和必要的基线对照。修复代码已提交，原机器只负责准备交接。本轮执行使用隔离的本地配置、测试夹具和模拟器。

| 检出 | Git 提交 |
| --- | --- |
| 待验版本 | `94143fa586fa8520166a08ecd8304c7027c04c5c` |
| 修改前基线 | `13f846b8b4b0d7d34d4413ff2551277c58567aa0` |

待验提交的标题是 `fix(ssh): enforce route and trust checks across connection lifecycles`。交接时提交在原机器的本地 `main`。开始前确认接手机器已收到提交对象，并在干净检出中核对 `git rev-parse HEAD`。只在定位失败时使用独立的基线检出。

## 当前状态

| 检查 | 原机器结果 |
| --- | --- |
| Go SSH 核心 | 完整 `go test -race ./sshcore` 通过。 |
| Go 移动桥接和守护进程 | SSH、跳板、主机信任、连接池和转发的定向竞态测试通过。一次广范围 netd 运行有五项失败。这五项在基线和待验版本上分别用同一筛选表达式重跑，均通过。 |
| SwiftPM | 15 项与跳板链、混合 SSH 引擎和进程内 SSH 桥接相关的测试分组通过。全量运行有一个 XCTest 进程收到 `SIGPIPE`，退出信号码为 `13`。 |
| Apple 工程 | macOS Direct 和 MAS 的静态门禁通过。macOS Direct 无签名构建与 iOS Debug 模拟器构建通过。 |
| 剩余验证 | Go 全量对照、SwiftPM 全量、macOS 宿主 App 测试，以及 iOS 应用内验证的实际运行。 |

## 修复边界与代码入口

| 行为约定 | 入口与测试 |
| --- | --- |
| 显式指定的跳板缺失或链路不完整时，连接报错。iOS 接受有效单跳，且拒绝嵌套跳板及跳板与 Mesh 的组合配置。保存的主机或下游跳板仍引用某个通道时，删除该通道会被阻止。macOS 保持完整多跳。 | `App/iOS/Stores/FleetStore+Targets.swift`、`App/iOS/Stores/FleetStore.swift`、`App/macOS/App/AppModel+ServerManagement.swift`、`Packages/SSHMonKit/Sources/SSHMonCore/Models/SSHConnectionConfiguration.swift`、`Packages/SSHMonKit/Tests/SSHMonCoreTests/SSHConfigIncludeAndMultiHopTests.swift` |
| 主机密钥已撤销、证书校验失败或信任文件读取失败时，握手失败。首次信任只适用于明确未知的密钥，重置指纹保留 CA 与撤销记录。 | `mesh/sshcore/knownhosts_ops.go`、`mesh/sshcore/auth.go`、`mesh/mobile/manager.go`、`mesh/sshcore/knownhosts_ops_test.go`、`Packages/SSHMonKit/Tests/SSHMonSSHMacTests/InProcessSSHBackendTests.swift` |
| 转发按 SSH 连接指纹管理。换路由时退役旧监听和转发流。新连接失败时返回错误，其他调用者持有的原 SSH 会话仍可继续。 | `mesh/sshcore/portforward.go`、`mesh/sshcore/portforward_route_test.go` |
| 连接池在同一个临界区判断空闲和摘除连接。旧定时器回调不能终结新一轮空闲期或已重新借出的连接。 | `mesh/sshcore/pool.go`、`mesh/sshcore/sshcore_test.go` 中的 `TestPoolIdleExpiryOnlyClosesCurrentIdleEntry` |
| iOS Debug 应用通过启动参数运行回归，写出文本报告并按结果退出。 | `App/iOS/SSHMonIOSApp.swift`、`App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift`、`scripts/build-ios.sh` |

`git diff --name-status 13f846b8b4b0d7d34d4413ff2551277c58567aa0 94143fa586fa8520166a08ecd8304c7027c04c5c` 列出完整改动范围。

## 已遇到的问题与排查方向

- **Go 环境**。原机器的默认沙盒拒绝绑定临时 Unix socket，出现 `bind: operation not permitted`。在具备本地 socket 权限的环境运行。原机器还曾因测试依赖缓存不完整、代理端口未监听而无法拉取 Go 依赖，依赖补齐后定向测试通过。
- **构建空间**。两套 Apple 构建并行曾报 `No space left on device`。清理本轮临时产物并顺序构建后，macOS 与 iOS 均通过。接手时为 DerivedData、SwiftPM 和 Go 缓存留足磁盘空间。
- **SwiftPM `SIGPIPE`**。单独执行整个 `SSHMonSSHMacTests.xctest` 时，日志最后启动的用例是 `HybridSSHEngineTests.testNativeSSHMonitorExecAndTerminalLauncherKeepSecretsOutOfArgv`，退出码为 `141`。包含该用例的定向分组曾通过。若再遇到同样情况，记录最后启动的用例、退出信号和单独重跑结果，再在基线用同样方式核对。
- **netd 的五项失败**。全量首跑出现超时与 `unauthorized caller`。五项隔离重跑在两个版本都通过，原因仍待确认。先串行执行完整包测试，再用同一条件比较失败用例。

## 执行规格

以下命令从接手机器的仓库根目录运行。每组单独执行并记录退出状态。先记录 `git rev-parse HEAD`、`sw_vers`、`xcodebuild -version`、`go version` 和 iOS 模拟器运行时版本。

### 1. Go 全量竞态测试

```sh
(cd mesh && go test -race -p 1 -count=1 ./sshcore ./mobile ./netd)
```

如果仍出现先前的 netd 失败，在待验提交和基线的独立检出中分别运行下面的命令，比较相同测试。其他新失败按实际用例名分别筛选。

```sh
netd_cases='^(TestStreamPeerPTYEndToEnd|TestCrossAccountGrantTicketAndInstantRevocation|TestInteractiveStreamUpgradesSynchronouslyFromRelayToDirect|TestPersistentPTYHotMigratesFromRelayToDirectWithoutDroppingShell|TestRunAttachPTYWithSessionTransparentReconnectOnConnDrop)$'
(cd mesh && go test -race -count=1 ./netd -run "$netd_cases" -v)
```

### 2. SwiftPM 与 macOS 宿主测试

```sh
swift test --disable-sandbox --package-path Packages/SSHMonKit \
  --scratch-path .build/ssh-handoff-spm
```

若出现上面的 `SIGPIPE`，单独执行下列命令并记录结果。

```sh
swift test --disable-sandbox --package-path Packages/SSHMonKit \
  --scratch-path .build/ssh-handoff-spm \
  --filter testNativeSSHMonitorExecAndTerminalLauncherKeepSecretsOutOfArgv
```

```sh
xcodebuild -project SSHMon.xcodeproj -scheme SSHMon \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/SSHRegressionMac \
  CODE_SIGNING_ALLOWED=NO SSHMON_MAS_BUILD=NO test
```

### 3. iOS 模拟器应用内回归

先启动一台专用模拟器，确保 `xcrun simctl list devices booted` 只显示这台测试设备。按顺序执行，每步成功后再继续。

```sh
CONFIGURATION=Debug CODE_SIGNING_ALLOWED=NO bash scripts/build-ios.sh

ios_app=.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
ios_bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ios_app/Info.plist")
xcrun simctl install booted "$ios_app"
ios_data_dir=$(xcrun simctl get_app_container booted "$ios_bundle_id" data)
mkdir -p "$ios_data_dir/Documents"
ios_report_dir=$(mktemp -d "$ios_data_dir/Documents/ssh-regression.XXXXXX")
ios_report="$ios_report_dir/report.txt"
xcrun simctl launch --console --terminate-running-process booted "$ios_bundle_id" \
  --run-ios-unit-tests "--test-report=$ios_report"
cat "$ios_report"
```

验收以本次启动日志中的 `[IOS-TEST SUMMARY]` 和报告中的 `FAILED=0` 为准，并确认以下两项各有一条 `[IOS-TEST PASS]`。启动成功与测试通过分别记录。

- `Saved SSH routes require a supported configured jump channel`
- `SSH jump deletion protects saved host and upstream references`

## 回传格式

- 提交、环境版本和执行命令。
- 每组的通过、失败或环境阻塞状态，附退出码及日志位置。iOS 单独列出构建结果、模拟器运行结果和报告中的通过／失败计数。
- 每个失败的完整用例名、首个错误、是否能单独复现，以及相同条件下的基线结果。无法确认原因时保留该项为待定位。
