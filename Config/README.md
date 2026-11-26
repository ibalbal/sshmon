# 原生多平台 Xcode 16 工程与签名配置

`SSHMon.xcodeproj` 采用 Xcode 16 Buildable Folders（`objectVersion = 77`、`PBXFileSystemSynchronizedRootGroup`）原生管理 macOS、iOS、watchOS 主应用及三端 WidgetKit 扩展；共享核心与终端组件以模块化本地 SwiftPM 包形式位于 `Packages/SSHMonKit` 与 `Packages/SwiftTerm`。三端 Widget 扩展均开启 `APPLICATION_EXTENSION_API_ONLY = YES` 且**仅链接 `SSHMonShared`**，不链接 SSH、Keychain、Core 或 SQLite。macOS helper（`SSHMonAskpass` 与 Go cgo 守护进程 `sshmon-netd`）嵌入 `Contents/Helpers`，小组件扩展嵌入 `Contents/PlugIns`。

另有独立的 `SSHMonIOS` 与 `SSHMonWatch` Scheme（包含 Watch App 与 `SSHMonWatchWidget`，支持表盘复杂功能和智能叠放）。两 Watch target 共用 Watch App Group、Keychain access group 和只读网络客户端；构建、签名及使用方式见 [WATCH.md](../WATCH.md)。全量门禁、SwiftPM 单测与多端构建可通过 `./scripts/test-all.sh` 一键运行。

## 无签名编译检查

```sh
./scripts/build-xcode.sh
```

脚本先执行 `python3 scripts/sync-signing-config.py` 将 `Config/Local.xcconfig` 同步到已忽略的 `.build/XcodeConfig/`（绝不改写受控源码与 `SSHMon.xcodeproj`），再调用 `xcodebuild`。默认 `CODE_SIGNING_ALLOWED=NO`、当前 Mac 架构。产物在 `.build/XcodeDerivedData/Build/Products/Debug/SSH Mon.app`，不覆盖 `build/SSH Mon.app`。无签名构建只能检查编译与嵌入结构，不能证明共享容器或 Widget gallery 可用；普通开发 App 继续使用 `scripts/build-app.sh`。

构建数据、模块缓存、包缓存与默认无签名构建的 Foundation 缓存均位于 `.build`。`IDEPackageSupportDisableManifestSandbox=YES` 与无签名 CLI 构建自动附带的 `-disable-sandbox` 用途相同，仅让本地 package manifest 构建工具在受限环境中运行，签名 Release 归档不会携带该标志，亦不改变 App/Widget 的 sandbox entitlement。CoreSimulator/XPC 警告不代表桌面小组件测试通过。

默认仅编译当前架构。可设置 `CONFIGURATION=Release` 或 `ONLY_ACTIVE_ARCH=NO` 构建其他配置/通用架构；是否成功以实际构建结果为准。

## 使用你自己的团队签名

1. 复制 `Config/Local.xcconfig.example` 为 `Config/Local.xcconfig`。
2. 填入真实 `DEVELOPMENT_TEAM`（10 位 Team ID）和 `SSHMON_APP_GROUP`。macOS App Group 使用真实 Team ID 前缀，例如“你的 Team ID + `.com.sshmon.shared`”；不要虚构 Team ID。
3. 在 Apple Developer / Xcode 中确认 App 与 Widget 的签名资源允许同一个 App Group。脚本不会注册证书、注册组、下载配置或自动启用 provisioning updates，也不读取私钥文件。
4. 运行 `CODE_SIGNING_ALLOWED=YES ./scripts/build-xcode.sh`，或直接在 Xcode 打开 `SSHMon.xcodeproj`（三个共享 Scheme 的 `BuildAction` Pre-Action 均已自动挂载 `scripts/sync-signing-config.py`）。有效签名身份及必要的 provisioning profile 必须已存在。

也可用同名环境变量覆盖本地配置。未配置 `SSHMON_APP_GROUP` 时，工程直接使用已入库的基线文件 `Config/macOS.entitlements`（非 sandbox）与 `Config/macOSWidget.entitlements`（启用 sandbox），因此新克隆仓库直接用 Xcode 打开 `SSHMon.xcodeproj` 即可编译（无需预先生成 `.build`）；当配置真实 Team/Group（或个人免费账号置空移动端受限权限）时，`scripts/sync-signing-config.py` 会在 `.build/XcodeConfig/` 下生成对应的 entitlements 与 `Signing.xcconfig` 覆盖项。`Config/Local.xcconfig` 和 `.build` 已忽略。签名能力取决于真实账号、证书、组和配置，字符串配置本身不能证明授权。

版本号统一由 `Config/Base.xcconfig` 中的 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION` 驱动全部 `Config/*-Info.plist`。Bundle ID 统一使用 `com.sshmon` 命名空间：Mac 主 App 为 `com.sshmon.mac`，helper 为 `com.sshmon.mac.askpass` / `com.sshmon.mac.netd`，Widget 为 `com.sshmon.mac.widgets`；iPhone 为 `com.sshmon.ios`（小组件 `com.sshmon.ios.widgets`），Watch 为 `com.sshmon.ios.watchkitapp`（表盘组件 `com.sshmon.ios.watchkitapp.widgets`）。正式安装前需在正常桌面验证签名、Keychain、共享容器和更新保留配置。

## 数据与刷新

App 与 Widget 都从各自 Info.plist 的 `SSHMonAppGroup` 读取同一个组标识，再调用 `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)`。目录为组容器下的 `Snapshots`；每台主机一个小写 UUID JSON，日期以毫秒编码。App 约每 30 秒合并写入，连接状态变化/删除/正常退出也落盘。

组标识为空或容器 API 返回 nil 时，App 明示共享未配置，保留自己的私有快照；Widget 显示配置说明，**不会读取 App 的私有 Application Support**。`--shared-snapshot-directory` 只服务集成验证，不能给 Widget 绕过 sandbox。

小号与中号用 AppIntent 选择已完成采样的服务器；未选择时使用名称排序的第一台。大号最多显示五台摘要，更多台数明确提示。没有凭据、地址、用户名、进程或容器详情进入共享文件。reader 限制 128 台主机、最多检查 1,024 个目录项、每文件 256 KiB，拒绝无效 schema/错 host ID/符号链接，单个损坏文件不影响其他主机。

Widget 显示采样时间、断开/连接中状态与缺失值“—”。超过 90 秒的采样显示过期；桌面快照曲线默认最近 60 秒（云端/手表 15 秒采样支持扩展窗口与间隔阈值）、CPU 0–100%，缺失值与采样中断在曲线上留空，不画成 0%。

依据：[Widget extension](https://developer.apple.com/documentation/widgetkit/creating-a-widget-extension)、[可配置 Widget](https://developer.apple.com/documentation/widgetkit/making-a-configurable-widget)、[App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups)、[刷新预算](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date)。
