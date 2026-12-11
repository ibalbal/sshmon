# 本机终端文件夹访问

在这台 Mac 上打开终端时，用户可以了解当前发行版的文件访问范围，授权一个文件夹，并在设置里撤销访问。原型使用同一个终端入口展示 App Store 版的权限说明和路径错误恢复。

## 工作台流程

1. 用户首次从「这台 Mac」打开本机终端时，App Store 版在终端区域展示一次「本机终端的文件访问」。终端以 AirTTY 的专用主目录为主目录，可以运行 macOS 系统命令。桌面、文稿及其他个人文件夹按需授权，仍受 macOS 访问限制。
2. Return 选择「打开终端」，无需先授权。Escape 或「取消」返回上一视图，下次打开仍可看到说明。「授权文件夹…」打开 macOS 文件夹选择面板，允许选择一个文件夹。用户在系统面板内取消时回到原位置。
3. 成功选择后，列表新增这一项。首次说明保持在原位置，用户可以继续打开终端。若创建书签失败，显示本次选择的文件夹名称和重试方式。
4. 当用户从 AirTTY 打开或切换一个已知未获授权的文件夹时，保留终端原始错误，并在对应终端区域显示路径和「授权文件夹…」。授权完成后用户自行重试。来自任意 shell 命令的输出仍由终端原样展示。
5. 「文件夹访问…」在终端中打开管理视图。正式接线时在菜单栏「终端」提供同名命令，焦点返回触发控件。关闭选择面板或确认框后可继续使用原终端。

## 设置

从 AirTTY「设置」或 ⌘, 进入「终端」的「文件夹访问」区域。每项显示文件夹名称、路径和「撤销访问…」。确认框列出受影响的文件夹，提供「取消」和「撤销访问」。撤销后仅移除该授权，文件留在原处。

| 发行版 | 主目录 | 文件夹访问控件 |
| --- | --- | --- |
| App Store 版 | AirTTY 的专用主目录 | 可授权、查看和撤销。空列表说明可通过「授权文件夹…」添加。 |
| 官网直装版 | macOS 用户主目录 | 保留「授权文件夹…」并置灰。附注说明直装版使用 macOS 的文件权限。列表区域说明此版本无需管理 AirTTY 授权。 |

加载以选择面板本身和就地状态呈现。保存失败时保留此前列表。权限恢复失败或书签失效时，正式实现提示重新选择对应文件夹。上述本机操作离线可用。

## 原型边界

SwiftUI 源码在 `App/macOS/Prototypes/AirTTYLocalFolderAuthorizationPrototype.swift`。系统选择面板按文件夹选择，SwiftUI 原型模型保存生成的 `withSecurityScope` 书签数据，在原型撤销时从状态中移除。样例路径和终端记录使用固定夹具。正式接线时需验证应用与已有 shell、新 shell 之间的权限生效和撤销时机，再决定提示是否需要重启会话。当前原型不会运行 shell 或修改正式设置。

`snapshots/` 按首次打开、未授权路径、App Store 设置和官网直装设置分组。每组包含 macOS 浅色和深色、默认字号和大字号。审查结果见 [DESIGN-REVIEW.md](DESIGN-REVIEW.md)。

## 导出快照

从仓库根目录运行。四种版式分别使用 `.large` 和 `.accessibility2`，每张图片 820 × 500 像素。

```sh
mkdir -p .build/p1-05f-c3
xcrun --sdk macosx swiftc -swift-version 6 -strict-concurrency=complete -disable-sandbox \
  -module-cache-path .build/p1-05f-c3/modules -target "$(uname -m)-apple-macosx15.0" \
  App/macOS/Prototypes/AirTTYLocalFolderAuthorizationPrototype.swift \
  App/Shared/ConnectionPrompts/AirTTYConnectionPromptTypography.swift \
  App/Tests/Prototypes/AirTTYLocalFolderAuthorizationSnapshotHost.swift \
  -o .build/p1-05f-c3/export-snapshots
.build/p1-05f-c3/export-snapshots docs/refactor/design/mas-local-terminal/snapshots
```
