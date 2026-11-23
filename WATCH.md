# Apple Watch：零输入蓝牙直推 + 云端多机自动回退

日常抬腕看表盘与智能叠放。手表端无需手动输入任何 IP、端口或长令牌——在 iPhone 打开 **SSH Mon** 登录账号后，手表通过蓝牙点对点自动完成配对并同步全部服务器；当手机不在身边时，手表自动切换至云端多机聚合只读接口回退拉取，表盘复杂功能全程无缝衔接。

## 展示与组件库

| 位置 | 内容 |
| --- | --- |
| 圆形复杂功能 | C / M / D 三行读数，分别代表 CPU / 内存 / 磁盘，单位为 % |
| 矩形复杂功能 / 智能叠放 | 六款独立组件，每款同时显示 CPU、内存、磁盘；按类型增加网络、曲线或多机比较 |
| 行内复杂功能 | C / M / D 三项百分比，旧数据前带感叹号 |
| 表盘角落 | 三项读数，外侧标注 C / M / D %；旧数据优先标记状态 |

组件库包含六个独立类型：**综合监控、资源趋势、网络监控、磁盘监控、多机总览、异常优先**。每款至少同时显示 CPU、内存和磁盘，缺失项保留「—」。`SSHMonWatchHost` 保留既有 kind，并且 `ComplicationHost` 统一采用纯 `UUID` 标识（同时向后兼容旧版 `mac:<uuid>` 与 `server:<uuid>` 复杂功能标识），无论是旧版升级还是在室内蓝牙 / 户外蜂窝之间切换，已安装的表盘组件都不会失效或静默切机。

视觉采用 [A 精密仪表](assets/watch/approved-instrument-a.png)，结合 [B 连续曲线与网络排布](assets/watch/reference-flow-b.png)：石墨黑底色、黄绿主强调、白色资源读数、青色网络、琥珀异常。轨迹仅绘制真实 CPU / 内存短期样本；磁盘容量显示刻度，绝不伪造历史曲线。

点按组件直达单机详情（`sshmon-watch://host/<uuid>`）；尚未配对时打开「跨端同步状态」引导页（`sshmon-watch://settings`）。演示数据仅用于 App 演示模式和系统组件预览，绝不覆盖真实组件缓存。

## 双轨自动同步架构（L1 蓝牙直推 + L2 云端回退）

手表彻底移除了旧版手工区分「Mac 18765 端口」与「单机 48 位令牌」的输入表单，统一使用 App Group 共享快照缓存（`watch-unified-snapshots-v2.json`，首次升级时自动迁移旧缓存），并按优先级自动双轨运行：

1. **L1 · iPhone 蓝牙直推（`WatchConnectivity` / `WCSession`）**
   - `SSHMonIOS` 登录后自动向手表下发 `serverURL`、只读范围令牌 `watchToken`（`smw_<48hex>`）、自适应体积裁剪的多机快照 `catalogData`（`WatchCatalog.encodedForWCSession()`，自动控制在 52 KB 上限以内）、登录态 `authState`、显式退出标志 `explicitClear` 及毫秒级 `syncedAt`。
   - **实时 `sendMessage` 直推 + 15s 节流后台同步**：当 `WCSession.isReachable` 为真（手表前台活跃）时，iPhone 优先通过实时 `sendMessage` 秒级直推最新快照；同时配合 `updateApplicationContext`（15 秒最小间隔节流合并，防止高频排队触发 `WCErrorCodeDeliveryFailed`）与 `transferCurrentComplicationUserInfo`（表盘高优推送）同步后台上下文。手表收到后立即将 `serverURL` 存入 App Group `UserDefaults`、将 `watchToken` 存入共享 Keychain（`WatchCredential`，**绝不写入 `UserDefaults`**），落盘 `WatchCatalog` 并触发 `WidgetCenter.shared.reloadAllTimelines()`。
   - **6 秒超时主动拉取**：手表 App 在前台刷新或用户点击「立即同步」时，若 `WCSession.default.isReachable` 为真，优先通过 `sendMessage(["action": "requestSync"])`（**6 秒超时**，预留蓝牙唤醒与 iPhone 实时聚合采样窗口）向 iPhone 拉取最新快照，状态标记为 **「iPhone 蓝牙同步」**。
   - **显式退出保护**：仅当 iPhone 端主动退出登录并下发 `explicitClear == true` 时，手表才自动擦除本地 Keychain 令牌与共享快照缓存；0 台主机的新账号或短暂网络波动不会误清空已配对状态。

2. **L2 · `sshmon-server` 云端多机聚合回退（`GET /v1/snapshots`）**
   - 当 iPhone 不在身边、蓝牙不可达或 6 秒拉取超时时，若手表已持有配对下发的 `serverURL` 与 Keychain `watchToken`，App 自动回退请求 `<serverURL>/v1/snapshots`（`Authorization: Bearer smw_...`），一次获取账号下全部在线/离线监控主机的聚合脱敏快照，状态标记为 **「云端多机聚合」**。
   - 服务端自动过滤未开启 `AllowHostMetrics` 的纯客户端组网节点（如登录账号的 iPhone 自身或仅转发子网的连接器节点），确保手机自身不会合成为无指标假主机出现在监控列表顶部。
   - 严守隐私与传输安全：公网地址强制校验 HTTPS、禁止 HTTP 重定向、限制响应体积上限（4 MB），且传输内容仅含 CPU / 内存 / 磁盘 / 网速 / 温度脱敏读数，零 SSH 地址、账号密码或私钥。

## 刷新与省电策略

- **WidgetKit 12 分钟 L1 缓存直读（零射频唤醒）**：表盘扩展 `MonitorWatchProvider` 每次生成时间线时优先检查 App Group 缓存；若最近 **12 分钟**内刚收到 iPhone `WCSession` 推送（或刚完成一次云端刷新），直接使用本地缓存渲染，完全不唤醒手表 Wi-Fi / 蜂窝基带。
- **超期自动 L2 云端兜底**：仅当本地缓存超过 12 分钟且已配置 `serverURL` + `watchToken` 时，组件扩展才自动发起一次 `GET /v1/snapshots` 拉取并更新共享缓存。
- 时间线建议刷新间隔为 15 分钟（实际调度由 watchOS 预算决定）。快照超过 **20 分钟**或主机非连接状态时标记过期/断开，时间线预先写入过期时间点以保证离线时状态诚实更新。
- App 前台每 15 秒自动同步一次，退至后台立即停止轮询；App 内过期阈值为 30 秒。

## 构建与验证

需要 Xcode 与 watchOS 10+ SDK。生成工程并编译验证（无签名编译 + SwiftPM 协议测试）：

```sh
bash scripts/build-watch.sh
WATCH_DESTINATION='generic/platform=watchOS' bash scripts/build-watch.sh
CLANG_MODULE_CACHE_PATH="/tmp/sm-clang-watch" SWIFTPM_MODULECACHE_OVERRIDE="/tmp/sm-clang-watch" swift test --disable-sandbox --scratch-path "/tmp/sm-spm-watch"
```

真机联调或打包前，在 `Xcode/Local.xcconfig`（参考 `Xcode/Local.xcconfig.example`）配置开发团队、自定义 Bundle ID 与可选内嵌构建：

```xcconfig
DEVELOPMENT_TEAM = YOURTEAMID
SSHMON_IOS_BUNDLE_ID = com.yourcompany.sshmon.ios
SSHMON_IOS_GROUP = group.com.yourcompany.sshmon.ios
SSHMON_WATCH_GROUP = group.com.yourcompany.sshmon.watch
// 真机联调一键连带安装手表 App 或 Archive 上架时开启（修改后重跑 python3 scripts/generate-xcode-project.py）：
SSHMON_EMBED_WATCH = YES
```

- **一行对齐全套 Bundle ID**：修改 `SSHMON_IOS_BUNDLE_ID` 后，`SSHMonIOS`、`SSHMonIOSWidget`（`.widgets`）、`SSHMonWatch`（`.watchkitapp`）、`SSHMonWatchWidget`（`.watchkitapp.widgets`）以及 `Watch-Info.plist` 中的 `WKCompanionAppBundleIdentifier` 全部自动严格对齐，避免真机自定义包名导致 `WCSession` 配对失联。
- **按需内嵌 Watch Target（`SSHMON_EMBED_WATCH`）**：默认 `NO` 保持 `SSHMonIOS` 与 `SSHMonWatch` 独立构建，确保 `./scripts/build-ios.sh` 纯 iOS Simulator 无签名校验零额外开销；设为 `YES` 并重新运行 `python3 scripts/generate-xcode-project.py` 后，会自动为 `SSHMonIOS` 挂载 `SSHMonWatch` 依赖、`Embed Watch Content` 阶段并将 `SSHMonWatch` 的 `SKIP_INSTALL` 设为 `YES`。
- **免费个人 Apple ID 兼容**：若使用不支持 App Groups / APNs / Time-Sensitive Notifications 的个人免费账号真机运行主 App，可在 `Xcode/Local.xcconfig` 中将 `SSHMON_IOS_GROUP =`、`SSHMON_WATCH_GROUP =` 置空并设 `SSHMON_IOS_PUSH = NO` 后重新运行 `python3 scripts/generate-xcode-project.py`，生成器会自动在 `.build/XcodeConfig/` 下剔除受限权限项（避免产生无效空串 `[""]`），自动降级使用应用沙盒本地目录与 `WCSession` 直连同步。

确保付费团队签名下 `SSHMonWatch` 与 `SSHMonWatchWidget` 使用同一团队、相同 App Group 与共同的 Keychain Sharing 权限（`WatchKeychainGroup`），以使主 App 与表盘组件共享脱敏快照缓存及只读 `watchToken`。

## 文件结构

- `Watch/Shared/WatchPhoneSync.swift`：`WCSession` 生命周期激活、iPhone 推送接收、6s 主动拉取与组件刷新联动。
- `Watch/Shared/WatchConnection.swift`：统一快照缓存（`watch-unified-snapshots-v2.json`）、旧版平滑迁移、共享 Keychain 令牌存储与 HTTPS 多机拉取。
- `Watch/Shared/WatchDesign.swift`：App、表盘组件与原生排版预览共用的精密仪表绘制组件。
- `Watch/SSHMonWatch/`：零输入蓝牙配对引导、「跨端同步状态」面板、异常优先多机列表、单机详情与组件样式预览。
- `Watch/SSHMonWatchWidget/`：六款 WidgetKit 表盘复杂功能 / 智能叠放组件、纯 UUID `ComplicationHost`（兼容旧版前缀）及 12 分钟省电缓存回退策略。
- `Sources/SSHMonShared/WatchSnapshotContract.swift`：`WatchCatalog` 快照契约、`WatchSyncContract` 跨端同步载荷解析与安全端点校验。

## 原生视图排版检查

执行 `bash scripts/render-watch-design.sh` 可使用同一套 SwiftUI 仪表绘制代码导出 156×72、172×76、188×84 pt 多尺寸与多状态原生渲染样张至 `build/watch-design-preview/`（总览为 `widget-gallery.png`）。
