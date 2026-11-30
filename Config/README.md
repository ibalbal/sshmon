# 原生多平台 Xcode 16 工程与双轨分发签名配置

`SSHMon.xcodeproj` 采用 Xcode 16 Buildable Folders（`objectVersion = 77`、`PBXFileSystemSynchronizedRootGroup`）原生管理 macOS、iOS、watchOS 主应用及三端 WidgetKit 扩展；共享核心与终端组件以模块化本地 SwiftPM 包形式位于 `Packages/SSHMonKit` 与 `Packages/SwiftTerm`。三端 Widget 扩展均开启 `APPLICATION_EXTENSION_API_ONLY = YES` 且**仅链接 `SSHMonShared`**，不链接 SSH、Keychain、Core 或 SQLite；小组件扩展嵌入 `Contents/PlugIns`。macOS 主应用在两条分发轨道下均静态链接内置 Go 引擎 `SSHMonMobileCore`（`$DERIVED_FILE_DIR/libSSHMonCoreMac.a`，由 `scripts/xcode/build-mac-core.sh` 编译），而外部 helper（`SSHMonAskpass` 与 `sshmon-netd`）**仅在直发版（Track B）嵌入 `Contents/Helpers`**，App Store 沙盒版（Track A）会自动剔除整个 `Contents/Helpers` 目录。

另有独立的 `SSHMonIOS` 与 `SSHMonWatch` Scheme（包含 Watch App 与 `SSHMonWatchWidget`，支持表盘复杂功能和智能叠放）。两 Watch target 共用 Watch App Group、Keychain access group 和只读网络客户端；构建、签名及使用方式见 [WATCH.md](../WATCH.md)。全量门禁、SwiftPM 单测与多端构建可通过 `./scripts/test-all.sh` 一键运行。

## 双轨 macOS 分发（Dual-Track Distribution）

macOS 工程由 `Config/Base.xcconfig` 中的 `SSHMON_MAS_BUILD`（默认 `YES`）与 `scripts/sync-signing-config.py` 统一驱动两条分发轨道，**绝不修改受控源码、`SSHMon.xcodeproj` 或开发者私有的 `Config/Local.xcconfig`**：

| 维度 | Track A — Mac App Store 沙盒版（默认） | Track B — Direct Developer ID 直发版 |
| --- | --- | --- |
| 开关（CLI / 环境变量 / xcconfig） | `--track mas` / `SSHMON_TRACK=mas` / `SSHMON_MAS_BUILD=YES` | `--track direct` / `SSHMON_TRACK=direct` / `SSHMON_MAS_BUILD=NO` |
| Swift 条件编译宏 | `SSHMON_MAS`（定义） | 未定义 |
| App Sandbox 权限 | **启用**（`com.apple.security.app-sandbox = true`，基线见 `Config/macOS.entitlements`） | **关闭**（无 `app-sandbox`，由 `sync-signing-config.py` 生成 `.build/XcodeConfig/macOS.entitlements`） |
| 进程内 Go 核心（`SSHMonMobileCore`） | **启用**（Mesh + NativeSSH + `HOST_SSH` 全进程内运行） | **启用**（支持进程内 NativeSSH 引擎） |
| `Contents/Helpers` 外部可执行文件 | **零外部 helper**（构建期自动删除 `Contents/Helpers`，禁止包含 `sshmon-netd` / `SSHMonAskpass`） | **完整嵌入** `Contents/Helpers/sshmon-netd` 与 `Contents/Helpers/SSHMonAskpass`（均带 Hardened Runtime 嵌套签名） |
| 入站远程访问本机 Mac 终端 | 通过 opt-in `HOST_SSH` 隧道连接本机 macOS 远程登录（`127.0.0.1:<port>`），符合 App Sandbox 规范 | 完整零 SSHD 宿主 PTY（`PEER_PTY` / `PEER_SFTP`）+ `HOST_SSH` |
| 出站 SSH 能力 | 进程内 NativeSSH + Keychain 私钥 / 安全书签 + `~/.ssh/config` 导入 | 完整系统 OpenSSH + `~/.ssh/config` + `ssh-agent` + 进程内 NativeSSH |
| 分发与签名方式 | Xcode Archive / App Store Connect / TestFlight（`Apple Distribution`） | `Developer ID Application` + Hardened Runtime + 安全时间戳 + `xcrun notarytool` 公证 / Universal ZIP |

> **跨轨道切换防残留保证**：
> - **Direct → MAS**：`scripts/xcode/build-netd.sh` 与 `scripts/build-app.sh` 自动清理 `Contents/Helpers` 与旧 `netd.stamp`，确保产物中零 helper、必带 `com.apple.security.app-sandbox = true` 且链接 `SMMobile_Init`。
> - **MAS → Direct**：`scripts/xcode/build-netd.sh` 自动恢复缺失的 `Contents/Helpers/SSHMonAskpass` 并重新构建/签名 `Contents/Helpers/sshmon-netd`，确保产物中无 `com.apple.security.app-sandbox` 且全部嵌套 helper 通过严格签名校验。
> - **Xcode GUI 防漂移**：CLI 构建脚本在调用 `xcodebuild` 时显式传递 `SSHMON_MAS_BUILD` 与 `SSHMON_SKIP_PREACTION_SYNC=1`；当开发者随后直接在 Xcode GUI 中编译时，Scheme Pre-Action 会忽略上一次 CLI 留下的旧 `Signing.xcconfig` 回显，以 `Config/Local.xcconfig`（未设置时回落 `Base.xcconfig` 默认 MAS）为准。

### 常用双轨构建、打包与校验命令

所有 macOS 构建脚本均同时支持 `--track mas|direct`、`SSHMON_TRACK=mas|direct` 及向后兼容的 `SSHMON_MAS_BUILD=YES|NO`（优先级：CLI `--track` > 环境变量 > `Config/Local.xcconfig` > 默认 `mas`；若同一层级同时传入冲突的 `SSHMON_TRACK` 与 `SSHMON_MAS_BUILD`，脚本会立即报错退出）。

```sh
# 1. 无签名 Xcode 编译检查（产物位于 .build/XcodeDerivedData，不覆盖 build/SSH Mon.app）
./scripts/build-xcode.sh                    # 默认 Track A (MAS Sandbox)
./scripts/build-xcode.sh --track direct     # Track B (Direct Developer ID)，等价于 SSHMON_MAS_BUILD=NO ./scripts/build-xcode.sh

# 2. 构建并签名本地开发包（默认输出 build/SSH Mon.app，自动执行轨道不变量校验）
./scripts/build-app.sh --track mas          # Track A (MAS Sandbox)
./scripts/build-app.sh --track direct       # Track B (Direct Developer ID)

# 3. 构建 Release 通用包（arm64 + x86_64）与分轨 ZIP 归档
./scripts/build-universal.sh --track direct # 输出 build/SSH-Mon-<ver>-macOS-direct-universal.zip
./scripts/build-universal.sh --track mas    # 输出 build/SSH-Mon-<ver>-macOS-mas-universal.zip

# 4. 仅同步 .build/XcodeConfig/ 签名与 entitlements（不改动 Config/Local.xcconfig）
python3 scripts/sync-signing-config.py --track mas --print-summary
python3 scripts/sync-signing-config.py --track direct --print-summary

# 5. 工程规范与双轨产物校验
./scripts/check-apple-standards.sh --track mas --app "build/SSH Mon.app"
./scripts/check-apple-standards.sh --track direct --app "build/SSH Mon.app"

# 6. 全量门禁 + 单测 + iOS/watchOS 模拟器构建（默认按 MAS 轨道跑单测，不受 Local.xcconfig 中直发配置干扰）
./scripts/test-all.sh
```

Track B（Direct Developer ID）使用真实 `Developer ID Application` 证书构建通用包后，可直接提交 Apple 公证：

```sh
codesign --verify --deep --strict --verbose=2 "build/SSH Mon.app"
codesign -d --entitlements - --xml "build/SSH Mon.app"
xcrun notarytool submit "build/SSH-Mon-<ver>-macOS-direct-universal.zip" --keychain-profile "<PROFILE>" --wait
xcrun stapler staple "build/SSH Mon.app"
```

## 无签名编译检查细节

`./scripts/build-xcode.sh` 先执行 `python3 scripts/sync-signing-config.py` 将 `Config/Local.xcconfig` 与环境变量同步到已忽略的 `.build/XcodeConfig/`（绝不改写受控源码与 `SSHMon.xcodeproj`），再调用 `xcodebuild`。默认 `CODE_SIGNING_ALLOWED=NO`、当前 Mac 架构。产物在 `.build/XcodeDerivedData/Build/Products/Debug/SSH Mon.app`，不覆盖 `build/SSH Mon.app`。无签名构建只能检查编译与嵌入结构，不能证明共享容器或 Widget gallery 可用；本地可直接运行的签名开发 App 请使用 `./scripts/build-app.sh`。

构建数据、模块缓存、包缓存与默认无签名构建的 Foundation 缓存均位于 `.build`。`IDEPackageSupportDisableManifestSandbox=YES` 与无签名 CLI 构建自动附带的 `-disable-sandbox` 用途相同，仅让本地 package manifest 构建工具在受限环境中运行，签名 Release 归档不会携带该标志，亦不改变 App/Widget 的 sandbox entitlement。CoreSimulator/XPC 警告不代表桌面小组件测试通过。

默认仅编译当前架构。可设置 `CONFIGURATION=Release`（或 `--configuration Release`）及 `ONLY_ACTIVE_ARCH=NO` 构建其他配置/通用架构；是否成功以实际构建结果为准。

## 使用你自己的团队签名

1. 复制 `Config/Local.xcconfig.example` 为 `Config/Local.xcconfig`。
2. 填入真实 `DEVELOPMENT_TEAM`（10 位 Team ID）和 `SSHMON_APP_GROUP`。macOS App Group 使用真实 Team ID 前缀，例如“你的 Team ID + `.com.sshmon.shared`”；不要虚构 Team ID。
3. 如需将本机 Xcode 默认切换为直发版（Track B），可在 `Config/Local.xcconfig` 中取消注释 `SSHMON_MAS_BUILD = NO` 及 `CODE_SIGN_STYLE` / `CODE_SIGN_IDENTITY`；否则默认构建 Track A（MAS 沙盒版）。也可随时通过 `--track mas|direct` 临时覆盖而无需改动 `Config/Local.xcconfig`。
4. 在 Apple Developer / Xcode 中确认 App 与 Widget 的签名资源允许同一个 App Group。脚本不会注册证书、注册组、下载配置或自动启用 provisioning updates，也不读取私钥文件。
5. 运行 `CODE_SIGNING_ALLOWED=YES ./scripts/build-xcode.sh`（或加 `--track direct`），或直接在 Xcode 打开 `SSHMon.xcodeproj`（共享 Scheme 的 `BuildAction` Pre-Action 已自动挂载 `scripts/sync-signing-config.py --xcode-preaction`）。有效签名身份及必要的 provisioning profile 必须已存在。

也可用同名环境变量覆盖本地配置。已入库的基线文件 `Config/macOS.entitlements`（**启用 App Sandbox**，对应默认 Track A MAS 模式）与 `Config/macOSWidget.entitlements`（启用 App Sandbox）保证新克隆仓库直接用 Xcode 打开 `SSHMon.xcodeproj` 即可按默认 MAS 轨道编译（无需预先生成 `.build`）；当配置真实 Team/Group、切换至 Track B 直发版（`SSHMON_MAS_BUILD=NO`，移除 `app-sandbox`），或个人免费账号置空移动端受限权限时，`scripts/sync-signing-config.py` 会在 `.build/XcodeConfig/` 下生成对应的 entitlements 与 `Signing.xcconfig` 覆盖项。`Config/Local.xcconfig` 和 `.build` 已忽略。签名能力取决于真实账号、证书、组和配置，字符串配置本身不能证明授权。

版本号统一由 `Config/Base.xcconfig` 中的 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION` 驱动全部 `Config/*-Info.plist`。Bundle ID 统一使用 `com.sshmon` 命名空间：Mac 主 App 为 `com.sshmon.mac`，Track B helper 为 `com.sshmon.mac.askpass` / `com.sshmon.mac.netd`，Widget 为 `com.sshmon.mac.widgets`；iPhone 为 `com.sshmon.ios`（小组件 `com.sshmon.ios.widgets`），Watch 为 `com.sshmon.ios.watchkitapp`（表盘组件 `com.sshmon.ios.watchkitapp.widgets`）。正式安装前需在正常桌面验证签名、Keychain、共享容器和更新保留配置。

## 数据与刷新

App 与 Widget 都从各自 Info.plist 的 `SSHMonAppGroup` 读取同一个组标识，再调用 `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)`。目录为组容器下的 `Snapshots`；每台主机一个小写 UUID JSON，日期以毫秒编码。App 约每 30 秒合并写入，连接状态变化/删除/正常退出也落盘。

组标识为空或容器 API 返回 nil 时，App 明示共享未配置，保留自己的私有快照；Widget 显示配置说明，**不会读取 App 的私有 Application Support**。`--shared-snapshot-directory` 只服务集成验证，不能给 Widget 绕过 sandbox。

小号与中号用 AppIntent 选择已完成采样的服务器；未选择时使用名称排序的第一台。大号最多显示五台摘要，更多台数明确提示。没有凭据、地址、用户名、进程或容器详情进入共享文件。reader 限制 128 台主机、最多检查 1,024 个目录项、每文件 256 KiB，拒绝无效 schema/错 host ID/符号链接，单个损坏文件不影响其他主机。

Widget 显示采样时间、断开/连接中状态与缺失值“—”。超过 90 秒的采样显示过期；桌面快照曲线默认最近 60 秒（云端/手表 15 秒采样支持扩展窗口与间隔阈值）、CPU 0–100%，缺失值与采样中断在曲线上留空，不画成 0%。

依据：[Widget extension](https://developer.apple.com/documentation/widgetkit/creating-a-widget-extension)、[可配置 Widget](https://developer.apple.com/documentation/widgetkit/making-a-configurable-widget)、[App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups)、[刷新预算](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date)。
