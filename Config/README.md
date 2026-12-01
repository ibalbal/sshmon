# 原生多平台 Xcode 16 工程与分发签名配置

`SSHMon.xcodeproj` 采用 Xcode 16 Buildable Folders（`PBXFileSystemSynchronizedRootGroup`）原生管理 **macOS** 与 **iOS** 主应用及各自 WidgetKit 小组件扩展；共享核心与终端组件以模块化本地 SwiftPM 包形式位于 `Packages/SSHMonKit` 与 `Packages/SwiftTerm`。两平台 Widget 扩展均开启 `APPLICATION_EXTENSION_API_ONLY = YES` 且**仅链接 `SSHMonShared`**，不链接 SSH、Keychain、Core 或 SQLite；小组件扩展嵌入 `Contents/PlugIns`（macOS）或 `PlugIns`（iOS）。

- **macOS（官网直发 Developer ID 为默认主轨）**：默认以非沙盒 `SSHMON_MAS_BUILD = NO` 构建，完整提供 `Contents/Helpers/sshmon-netd`、`Contents/Helpers/SSHMonAskpass` 与内置 Go 引擎 `libSSHMonCoreMac.a`（`scripts/xcode/build-mac-core.sh`），支持零 SSHD 宿主 PTY（`PEER_PTY` / `PEER_SFTP`）、完整本机 macOS 指标与系统 OpenSSH，并内置 Hardened Runtime + 安全时间戳，直接面向通用二进制（`arm64` + `x86_64`）与 Apple 公证发布。同时保留 `--track mas` / `SSHMON_MAS_BUILD=YES` 可选沙盒轨道。
- **iOS（App Store 独立分发）**：独立 `SSHMonIOS` Scheme 包含 iPhone / iPad 主应用与 `SSHMonIOSWidget` 小组件（不附带 Apple Watch 伴侣端或 WatchConnectivity 依赖）。全量门禁、SwiftPM 单测与双端构建可通过 `./scripts/test-all.sh` 一键运行。

## 双轨 macOS 分发（Dual-Track Distribution）

macOS 工程由 `Config/Base.xcconfig` 中的 `SSHMON_MAS_BUILD`（**默认 `NO`**）与 `scripts/sync-signing-config.py` 统一驱动两条分发轨道，**绝不修改受控源码、`SSHMon.xcodeproj` 或开发者私有的 `Config/Local.xcconfig`**：

| 维度 | Primary Track — 官网直发 Developer ID 版（默认） | Optional Track — Mac App Store 沙盒版（显式启用） |
| --- | --- | --- |
| 开关（CLI / 环境变量 / xcconfig） | 默认 / `--track direct` / `SSHMON_TRACK=direct` / `SSHMON_MAS_BUILD=NO` | `--track mas` / `SSHMON_TRACK=mas` / `SSHMON_MAS_BUILD=YES` |
| Swift 条件编译宏 | 未定义 `SSHMON_MAS` | `SSHMON_MAS`（定义） |
| App Sandbox 权限 | **关闭**（零 `com.apple.security.app-sandbox`，基线见 `Config/macOS.entitlements` `<dict/>`） | **启用**（`com.apple.security.app-sandbox = true`，基线见 `Config/macOS-MAS.entitlements`） |
| 进程内 Go 核心（`SSHMonMobileCore`） | **启用**（静态链接 `libSSHMonCoreMac.a`，支持进程内 NativeSSH 引擎） | **启用**（Mesh + NativeSSH + `HOST_SSH` 全进程内运行） |
| `Contents/Helpers` 外部可执行文件 | **完整嵌入** `Contents/Helpers/sshmon-netd` 与 `Contents/Helpers/SSHMonAskpass`（Hardened Runtime 嵌套签名） | **零外部 helper**（构建期自动删除 `Contents/Helpers`，禁止包含 `sshmon-netd` / `SSHMonAskpass`） |
| 入站远程访问本机 Mac 终端与指标 | 完整零 SSHD 宿主 PTY（`PEER_PTY` / `PEER_SFTP`）+ 完整本机 macOS 指标（`PEER_METRICS`）+ `HOST_SSH` | 通过 opt-in `HOST_SSH` 隧道连接本机 macOS 远程登录（`127.0.0.1:<port>`）+ `PEER_METRICS` |
| 出站 SSH 能力 | 完整系统 OpenSSH + `~/.ssh/config` + `ssh-agent` + 进程内 NativeSSH | 进程内 NativeSSH + Keychain 私钥 / 安全书签 + `~/.ssh/config` 导入 |
| 分发与签名方式 | `Developer ID Application` + Hardened Runtime + 安全时间戳 + `xcrun notarytool` 公证 / Universal ZIP | Xcode Archive / App Store Connect / TestFlight（`Apple Distribution`） |

> **跨轨道切换防残留保证**：
> - **MAS → Direct**：`scripts/xcode/build-netd.sh` 自动恢复缺失的 `Contents/Helpers/SSHMonAskpass` 并重新构建/签名 `Contents/Helpers/sshmon-netd`，确保产物中零 `com.apple.security.app-sandbox`、含通用架构与嵌套 Hardened Runtime 严格签名。
> - **Direct → MAS**：`scripts/xcode/build-netd.sh` 与 `scripts/build-app.sh` 自动清理 `Contents/Helpers` 与旧 `netd.stamp`，确保产物中零 helper、必带 `Config/macOS-MAS.entitlements` 沙盒权限且链接 `SMMobile_Init`。
> - **Xcode GUI 防漂移**：CLI 构建脚本在调用 `xcodebuild` 时显式传递 `SSHMON_MAS_BUILD` 与 `SSHMON_SKIP_PREACTION_SYNC=1`；当开发者随后直接在 Xcode GUI 中编译时，Scheme Pre-Action 会忽略上一次 CLI 留下的旧 `Signing.xcconfig` 回显，以 `Config/Local.xcconfig`（未设置时回落 `Base.xcconfig` 默认 Direct `NO`）为准。

### 常用构建、官网公证发布与校验命令

所有 macOS 构建脚本均同时支持 `--track direct|mas`、`SSHMON_TRACK=direct|mas` 及向后兼容的 `SSHMON_MAS_BUILD=NO|YES`（优先级：CLI `--track` > 环境变量 > `Config/Local.xcconfig` > 默认 `direct`；若同一层级同时传入冲突的 `SSHMON_TRACK` 与 `SSHMON_MAS_BUILD`，脚本会立即报错退出）。

```sh
# 1. 无签名 Xcode 编译检查（产物位于 .build/XcodeDerivedData，不覆盖 build/SSH Mon.app）
./scripts/build-xcode.sh                    # 默认：官网直发 Direct Developer ID (SSHMON_MAS_BUILD=NO)
./scripts/build-xcode.sh --track mas        # 可选：MAS 沙盒版 (SSHMON_MAS_BUILD=YES)

# 2. 构建并签名本地开发包（默认输出 build/SSH Mon.app，自动执行轨道不变量校验）
./scripts/build-app.sh                      # 默认：官网直发 Direct Developer ID
./scripts/build-app.sh --track mas          # 可选：MAS 沙盒版

# 3. 构建官网直发 Release 通用包（arm64 + x86_64）与 ZIP 归档（面向 Apple 公证）
./scripts/build-universal.sh                # 默认输出 build/SSH-Mon-<ver>-macOS-direct-universal.zip
./scripts/build-universal.sh --track mas    # 可选输出 build/SSH-Mon-<ver>-macOS-mas-universal.zip

# 4. 仅同步 .build/XcodeConfig/ 签名与 entitlements（不改动 Config/Local.xcconfig）
python3 scripts/sync-signing-config.py --print-summary              # 默认 direct
python3 scripts/sync-signing-config.py --track mas --print-summary  # 可选 mas

# 5. 工程规范与产物校验
./scripts/check-apple-standards.sh --app "build/SSH Mon.app"              # 默认 direct
./scripts/check-apple-standards.sh --track mas --app "build/SSH Mon.app"  # 可选 mas

# 6. iOS App Store 独立客户端与小组件模拟器构建（无 Watch）
./scripts/build-ios.sh

# 7. 全量门禁 + SwiftPM 单测 + macOS App 单测 + iOS 模拟器构建（默认按 Direct 轨道运行）
./scripts/test-all.sh
```

官网直发版使用真实 `Developer ID Application` 证书执行 `./scripts/build-universal.sh`（自动对主应用、`SSHMonAskpass`、`sshmon-netd` 与小组件启用 `--options runtime --timestamp` 并校验通用架构与零 `app-sandbox`）后，直接提交 Apple 公证并装订票据：

```sh
codesign --verify --deep --strict --verbose=2 "build/SSH Mon.app"
codesign -d --entitlements - --xml "build/SSH Mon.app"
xcrun notarytool submit "build/SSH-Mon-<ver>-macOS-direct-universal.zip" --keychain-profile "<PROFILE>" --wait
xcrun stapler staple "build/SSH Mon.app"
spctl --assess --type execute --verbose=4 "build/SSH Mon.app"
```

## 无签名编译检查细节

`./scripts/build-xcode.sh` 先执行 `python3 scripts/sync-signing-config.py` 将 `Config/Local.xcconfig` 与环境变量同步到已忽略的 `.build/XcodeConfig/`（绝不改写受控源码与 `SSHMon.xcodeproj`），再调用 `xcodebuild`。默认 `CODE_SIGNING_ALLOWED=NO`、当前 Mac 架构。产物在 `.build/XcodeDerivedData/Build/Products/Debug/SSH Mon.app`，不覆盖 `build/SSH Mon.app`。无签名构建只能检查编译与嵌入结构，不能证明共享容器或 Widget gallery 可用；本地可直接运行的签名开发 App 请使用 `./scripts/build-app.sh`。

构建数据、模块缓存、包缓存与默认无签名构建的 Foundation 缓存均位于 `.build`。`IDEPackageSupportDisableManifestSandbox=YES` 与无签名 CLI 构建自动附带的 `-disable-sandbox` 用途相同，仅让本地 package manifest 构建工具在受限环境中运行，签名 Release 归档不会携带该标志，亦不改变 App/Widget 的 entitlement。CoreSimulator/XPC 警告不代表桌面小组件测试通过。

默认仅编译当前架构。可设置 `CONFIGURATION=Release`（或 `--configuration Release`）及 `ONLY_ACTIVE_ARCH=NO` 构建其他配置/通用架构；是否成功以实际构建结果为准。

## 使用你自己的团队签名

1. 复制 `Config/Local.xcconfig.example` 为 `Config/Local.xcconfig`。
2. 填入真实 `DEVELOPMENT_TEAM`（10 位 Team ID）和 `SSHMON_APP_GROUP`。macOS App Group 使用真实 Team ID 前缀，例如“你的 Team ID + `.com.sshmon.shared`”；不要虚构 Team ID。
3. 工程默认按**官网直发 Direct Developer ID（`SSHMON_MAS_BUILD = NO`）**构建；正式直发归档可在 `Config/Local.xcconfig` 中配置 `CODE_SIGN_STYLE = Manual` 与 `CODE_SIGN_IDENTITY = Developer ID Application: ...`。如需临时或默认构建 Mac App Store 沙盒版，可传入 `--track mas` 或在 `Config/Local.xcconfig` 中设置 `SSHMON_MAS_BUILD = YES`。
4. 在 Apple Developer / Xcode 中确认 App 与 Widget 的签名资源允许同一个 App Group。脚本不会注册证书、注册组、下载配置或自动启用 provisioning updates，也不读取私钥文件。
5. 运行 `CODE_SIGNING_ALLOWED=YES ./scripts/build-xcode.sh`（或 `./scripts/build-universal.sh`），或直接在 Xcode 打开 `SSHMon.xcodeproj`（共享 Scheme 的 `BuildAction` Pre-Action 已自动挂载 `scripts/sync-signing-config.py --xcode-preaction`）。有效签名身份及必要的 provisioning profile 必须已存在。

也可用同名环境变量覆盖本地配置。已入库的基线文件 `Config/macOS.entitlements`（洁净 `<dict/>`，无 `app-sandbox`，对应默认官网直发版）、`Config/macOS-MAS.entitlements`（启用 App Sandbox，对应 `--track mas` 可选沙盒版）与 `Config/macOSWidget.entitlements`（启用 App Sandbox）保证新克隆仓库直接用 Xcode 打开 `SSHMon.xcodeproj` 即可零预处理按官网直发版编译运行；当配置真实 Team/Group、启用 `--track mas`，或 iOS 个人免费账号置空受限权限时，`scripts/sync-signing-config.py` 会在 `.build/XcodeConfig/` 下生成对应的 entitlements 与 `Signing.xcconfig` 覆盖项。`Config/Local.xcconfig` 和 `.build` 已忽略。签名能力取决于真实账号、证书、组和配置，字符串配置本身不能证明授权。

版本号统一由 `Config/Base.xcconfig` 中的 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION` 驱动全部 `Config/*-Info.plist`。Bundle ID 统一使用 `com.sshmon` 命名空间：Mac 主 App 为 `com.sshmon.mac`，直发版 helper 为 `com.sshmon.mac.askpass` / `com.sshmon.mac.netd`，macOS Widget 为 `com.sshmon.mac.widgets`；iOS 主 App 为 `com.sshmon.ios`（iOS 小组件 `com.sshmon.ios.widgets`）。正式安装前需在正常桌面验证签名、Keychain、共享容器和更新保留配置。

## 数据与刷新

App 与 Widget 都从各自 Info.plist 的 `SSHMonAppGroup` 读取同一个组标识，再调用 `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)`。目录为组容器下的 `Snapshots`；每台主机一个小写 UUID JSON，日期以毫秒编码。App 约每 30 秒合并写入，连接状态变化/删除/正常退出也落盘。

组标识为空或容器 API 返回 nil 时，App 明示共享未配置，保留自己的私有快照；Widget 显示配置说明，**不会读取 App 的私有 Application Support**。`--shared-snapshot-directory` 只服务集成验证，不能给 Widget 绕过 sandbox。

小号与中号用 AppIntent 选择已完成采样的服务器；未选择时使用名称排序的第一台。大号最多显示五台摘要，更多台数明确提示。没有凭据、地址、用户名、进程或容器详情进入共享文件。reader 限制 128 台主机、最多检查 1,024 个目录项、每文件 256 KiB，拒绝无效 schema/错 host ID/符号链接，单个损坏文件不影响其他主机。

Widget 显示采样时间、断开/连接中状态与缺失值“—”。超过 90 秒的采样显示过期；桌面快照曲线默认最近 60 秒（云端 15 秒采样支持扩展窗口与间隔阈值）、CPU 0–100%，缺失值与采样中断在曲线上留空，不画成 0%。

依据：[Widget extension](https://developer.apple.com/documentation/widgetkit/creating-a-widget-extension)、[可配置 Widget](https://developer.apple.com/documentation/widgetkit/making-a-configurable-widget)、[App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups)、[刷新预算](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date)。
