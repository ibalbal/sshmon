# 原生 WidgetKit 工程

`SSHMon.xcodeproj` 的 macOS Scheme 包含 App、askpass 命令行 helper 和 WidgetKit 扩展三个原生 target，库来自根目录本地 Swift package。macOS Widget **只链接 SSHMonShared**，不链接 SSH、Keychain、Core 或 SQLite。helper 嵌入 `Contents/Helpers`；扩展嵌入 `Contents/PlugIns`。

另有独立的 `SSHMonWatch` Scheme，包含 Watch App 与 `SSHMonWatchWidget`，支持表盘复杂功能和智能叠放。两 target 共用 Watch App Group、Keychain access group 和只读网络客户端；构建、签名及使用方式见 [WATCH.md](../WATCH.md)。

## 无签名编译检查

```sh
./scripts/build-xcode.sh
```

脚本仅使用 Python 标准库生成工程，再调用 `xcodebuild`；无需 XcodeGen 或外部依赖。默认 `CODE_SIGNING_ALLOWED=NO`、当前 Mac 架构。产物在 `.build/XcodeDerivedData/Build/Products/Debug/SSH Mon.app`，不覆盖 `build/SSH Mon.app`。无签名构建只能检查编译与嵌入结构，不能证明共享容器或 Widget gallery 可用；普通开发 App 继续使用 `scripts/build-app.sh`。

构建数据、模块缓存、包缓存与默认无签名构建的 Foundation 缓存均位于 `.build`。`IDEPackageSupportDisableManifestSandbox=YES` 与 SwiftPM 的 `--disable-sandbox` 用途相同，仅让本地 package manifest 构建工具在受限环境中运行，不改变 App/Widget 的 sandbox entitlement。CoreSimulator/XPC 警告不代表桌面小组件测试通过。

默认仅编译当前架构。可设置 `CONFIGURATION=Release` 或 `ONLY_ACTIVE_ARCH=NO` 构建其他配置/通用架构；是否成功以实际构建结果为准。

## 使用你自己的团队签名

1. 复制 `Xcode/Local.xcconfig.example` 为 `Xcode/Local.xcconfig`。
2. 填入真实 `DEVELOPMENT_TEAM`（10 位 Team ID）和 `SSHMON_APP_GROUP`。macOS App Group 使用真实 Team ID 前缀，例如“你的 Team ID + `.com.sshmon.shared`”；不要虚构 Team ID。
3. 在 Apple Developer / Xcode 中确认 App 与 Widget 的签名资源允许同一个 App Group。脚本不会注册证书、注册组、下载配置或自动启用 provisioning updates，也不读取私钥文件。
4. 运行 `CODE_SIGNING_ALLOWED=YES ./scripts/build-xcode.sh`，或先运行生成脚本再在 Xcode 打开工程。有效签名身份及必要的 provisioning profile 必须已存在。GUI 中若更改 Team/Group，需同步 `Local.xcconfig` 并重新运行生成脚本。

也可用同名环境变量覆盖本地配置。未配置 `SSHMON_APP_GROUP` 时，工程直接使用已入库的基线文件 `Xcode/App.entitlements`（非 sandbox）与 `Xcode/Widget.entitlements`（启用 sandbox），因此新克隆仓库直接用 Xcode 打开 `SSHMon.xcodeproj` 即可编译（无需预先生成 `.build`）；当配置真实 Team/Group 并运行生成器时，会在 `.build/XcodeConfig/` 下生成带 App Group 的 entitlements 与 `Signing.xcconfig` 覆盖项。`Local.xcconfig` 和 `.build` 已忽略。签名能力取决于真实账号、证书、组和配置，字符串配置本身不能证明授权。

Bundle ID 统一使用 `com.sshmon` 命名空间：Mac 主 App 为 `com.sshmon.mac`，helper 为 `com.sshmon.mac.askpass`，Widget 为 `com.sshmon.mac.widgets`；iPhone 为 `com.sshmon.ios`（小组件 `com.sshmon.ios.widgets`），Watch 为 `com.sshmon.ios.watchkitapp`（表盘组件 `com.sshmon.ios.watchkitapp.widgets`）。两个 App 包不应同时运行；正式安装前需在正常桌面验证签名、Keychain、共享容器和更新保留配置。

## 数据与刷新

App 与 Widget 都从各自 Info.plist 的 `SSHMonAppGroup` 读取同一个组标识，再调用 `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)`。目录为组容器下的 `Snapshots`；每台主机一个小写 UUID JSON，日期以毫秒编码。App 约每 30 秒合并写入，连接状态变化/删除/正常退出也落盘。

组标识为空或容器 API 返回 nil 时，App 明示共享未配置，保留自己的私有快照；Widget 显示配置说明，**不会读取 App 的私有 Application Support**。`--shared-snapshot-directory` 只服务集成验证，不能给 Widget 绕过 sandbox。

小号与中号用 AppIntent 选择已完成采样的服务器；未选择时使用名称排序的第一台。大号最多显示五台摘要，更多台数明确提示。没有凭据、地址、用户名、进程或容器详情进入共享文件。reader 限制 128 台主机、最多检查 1,024 个目录项、每文件 256 KiB，拒绝无效 schema/错 host ID/符号链接，单个损坏文件不影响其他主机。

Widget 显示采样时间、断开/连接中状态与缺失值“—”。超过 90 秒的采样显示过期；快照曲线固定最近 60 秒、CPU 0–100%，缺失值与采样缺口断开。App 写入成功后合并 WidgetKit reload 请求，至少间隔 5 分钟；timeline 同样以约 5 分钟请求后续刷新，并在可用时安排过期状态变更。所有实际刷新仍由 macOS 调度，不承诺固定间隔或实时更新。App 退出后小组件只能显示最后快照。

点击 `sshmon://host/<UUID>` 只打开已配置主机的悬浮面板，不启动连接。额外路径、端口、用户名、query 和 fragment 会被拒绝。删除主机后的旧链接不执行任何操作。

## 目标桌面验收

当前无有效开发团队签名，因此未声称 gallery、App Group 或点击回到面板已端到端通过。配置有效签名后，在正常 macOS 15+ 桌面中打开 App 完成采样，再从系统“编辑小组件”添加小/中/大组件；验证单机选择、缺失温度、离线、App 退出超过 90 秒、删除选中主机、重启与点击回到对应面板。确认 Widget 不产生 SSH 子进程，签名 entitlement 的组在 App/扩展中一致。系统刷新预算可能推迟变更的显示。

依据：[Widget extension](https://developer.apple.com/documentation/widgetkit/creating-a-widget-extension)、[可配置 Widget](https://developer.apple.com/documentation/widgetkit/making-a-configurable-widget)、[App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups)、[刷新预算](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date)。
