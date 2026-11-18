# Apple Watch：以表盘和智能叠放为主要入口

日常抬腕看组件。App 用于首次连接、选择主机和偶尔查看详情，不要求先打开 App 才能刷新组件。

## 展示

| 位置 | 内容 |
| --- | --- |
| 圆形复杂功能 | C / M / D 三行读数，分别代表 CPU / 内存 / 磁盘，单位为 % |
| 矩形复杂功能 / 智能叠放 | 六款独立组件，每款同时显示 CPU、内存、磁盘；按类型增加网络、曲线或多机比较 |
| 行内复杂功能 | C / M / D 三项百分比，旧数据前带感叹号 |
| 表盘角落 | 三项读数，外侧标注 C / M / D %；旧数据优先标记状态 |

组件库中有六个独立类型：**综合监控、资源趋势、网络监控、磁盘监控、多机总览、异常优先**。每款至少同时显示 CPU、内存和磁盘，缺失项保留「—」。综合监控保留原来的 kind，已有组件无需重建配置。

视觉采用用户确认的 [A 精密仪表](assets/watch/approved-instrument-a.png)，借鉴 [B 连续曲线与网络排布](assets/watch/reference-flow-b.png)：石墨黑、黄绿主强调、白色资源读数、青色网络、琥珀异常。轨迹仅使用真实 CPU/内存短期样本；磁盘容量显示刻度，不伪造磁盘或网络历史。

长按组件选择服务器；综合监控可保留旧版的矩形布局配置，圆形首项可排序。新组件只呈现有用的服务器选项。可以添加多个组件看不同主机。多机总览最多显示三台，明确选中的主机优先；异常优先在未指定主机时选择断线/过期或资源占用最高的主机，并突出 CPU、内存、磁盘中占用最高的指标。固定主机组件删除主机后不会静默改看其他机器。

App 的「管理组件」提供六种样式预览与添加说明；预览使用当前来源的数据或明确标记的演示数据，不会修改已安装的组件。单机详情可设置默认组件主机。

点组件跳到对应数据来源的单机详情；尚未配置时跳到连接设置。演示数据仅在 App 的演示模式和系统组件预览中出现，绝不覆盖真实组件缓存。

## 两种数据来源

**Mac 共享**：Mac 设置 → Apple Watch → 开启共享。手表连接设置选「Mac 共享」，输入地址和令牌。Mac 使用原有 SSH 会话采集，接口只输出脱敏快照；不向手表提供 SSH 地址、密码、私钥、命令行或完整进程信息。

- 默认关闭，每次启动 Mac App 后手动开启；端口 `18765`。
- 在可信局域网使用 `http://Mac名称.local:18765`，也支持私有 IPv4 地址。HTTP 令牌与指标不加密，不能做公网端口映射。
- Mac 必须在线且正在采集；退出、休眠、断开后没有新数据。
- 令牌存储于 Mac Keychain，可复制、重置。关闭共享会取消已有客户端。

**服务器直连**：在 Linux 上部署 [watch-agent](watch-agent/README.md)，手表直接通过受信任的 HTTPS 地址拉取。无需 Mac 在线；此模式不在手表上建立 SSH 会话。当前每个直连地址对应一台 Linux 主机，多机可使用 Mac 共享；协议允许自建服务返回多机目录。两种来源分别保存地址、令牌及快照，切换不会覆盖另一套配置。

## 刷新规则

- 组件扩展可以自行请求当前组件配置的数据源，不依赖 App 常驻。
- 请求下一次 timeline 的建议间隔是 15 分钟；实际刷新由 watchOS / WidgetKit 的预算与调度决定，可能更晚，不能承诺每分钟或秒级实时。
- 每份组件快照显示采样时间。超过 **20 分钟**，或服务返回非连接状态时，显示过期/断开；连接请求失败时保留旧读数并显示失败状态。时间线预先包含过期项，即使后台请求未及时执行，也会按已知采样时间改变状态。
- App 前台每 15 秒读取一次，退到后台停止轮询；App 里的过期阈值为 30 秒。App 请求组件 reload 至少间隔 5 分钟，配置/默认主机改变时立即请求。
- 缺失读数保留「—」，不填 0；趋势对断线缺口保留中断。高占用提示使用 90% 固定展示阈值，不是服务器持续告警或手表推送服务。

## 构建与安装

需要 Xcode、watchOS 10+。生成工程和编译（不签名）：

```sh
bash scripts/build-watch.sh
WATCH_DESTINATION='generic/platform=watchOS' bash scripts/build-watch.sh
```

打开 `ServerMonitor.xcodeproj`，选择 **ServerMonitorWatch** Scheme。该 Scheme 会同时构建并嵌入 **ServerMonitorWatchWidget**。macOS Scheme 不会嵌入手表 App。

安装到真机前，在 `Xcode/Local.xcconfig` 设置自己的开发团队及唯一的 Watch App Group，例如：

```xcconfig
DEVELOPMENT_TEAM = YOURTEAMID
SERVERMONITOR_WATCH_GROUP = group.com.yourcompany.servermonitor.watch
```

在 Xcode 为两个 Watch target 使用同一个团队、相同 App Group 和 Keychain Sharing 权限；必要时将两个 bundle identifier 一并改为你的唯一标识（修改工程生成脚本，避免下次生成覆盖）。Watch App 与组件通过 App Group 分享连接偏好与脱敏快照，通过共同的 Keychain access group 分享访问令牌，令牌不写入 UserDefaults、JSON 缓存或 URL。正式签名、权限配置和真机验证是组件可独立联网的必要步骤；无签名编译不能验证这些能力。

手表上首次打开 App 配置连接、刷新并选择默认服务器。随后长按表盘 → 编辑 → 复杂功能，或在智能叠放添加「SSH Mon」。推荐先添加「综合监控」和「多机总览」，需要突出网络时再添加「网络监控」。

## 文件

- `Watch/ServerMonitorWatch/`：轻量配置、主机选择、详情与演示。
- `Watch/ServerMonitorWatchWidget/`：四种 WidgetKit 复杂功能及 Smart Stack。
- `Watch/Shared/`：两 target 共用的网络请求、共享缓存和 Keychain 访问。
- `Sources/ServerMonitorShared/WatchSnapshotContract.swift`：版本化快照协议、验证及 LAN 请求解析。
- `Sources/ServerMonitorApp/WatchBridgeServer.swift`：Mac 只读共享服务及设置入口。
- `watch-agent/`：服务器直连采集服务及测试。

Apple 参考：[复杂功能与附件组件](https://developer.apple.com/documentation/WidgetKit/Creating-accessory-widgets-and-watch-complications)、[组件刷新调度](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date)、[watchOS 网络限制](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)。

## 原生视图排版检查

执行 `bash scripts/render-watch-design.sh` 可用与 App / 组件相同的 SwiftUI 绘制代码导出 156×72、172×76、188×84 pt 三种尺寸，以及 100%、长主机名、高速率、离线和缺失值样例。导出目录 `build/watch-design-preview/`，总览为 `widget-gallery.png`。这不是 ImageGen 样张，也不能替代 WidgetKit 系统着色与真机验收。
