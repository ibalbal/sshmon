# iOS + watchOS 端优化方案

> 范围：`iOS/`（SSHMonIOS、SSHMonIOSWidget、Shared）、`Watch/`（SSHMonWatch、SSHMonWatchWidget、Shared）、`Sources/SSHMonShared/WatchSnapshotContract.swift`、`Vendor/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift`（仅 iOS 输入/工具栏部分）。
> 基线（2026-11-23，`7154b0e`）。签名已由 `Xcode/Local.xcconfig` 固定：团队 `KFP79FTT2F`，包名 `com.sshmon.ios` / `.widgets` / `.watchkitapp` / `.watchkitapp.widgets`，`SSHMON_EMBED_WATCH = YES`。
> 标注：**代码确认** = 读代码可直接确认；**推断** = 待真机验证。

---

## 0. 结论

**不重写。先修配置与连接链路，再重构同步层，最后重做 iOS 导航与交互、拆分大文件。**

用户反馈两个问题：
1. iPhone 与 Apple Watch 连接不上。
2. iOS 布局与操作不方便。

---

## 1. 问题清单

### 1.1 手机 ↔ 手表连接

| # | 问题 | 位置 | 标注 |
|---|------|------|------|
| C1 | 工程未选团队、未嵌入 Watch App（`DEVELOPMENT_TEAM` 空、`SSHMON_EMBED_WATCH = NO`），本机从无 SSHMon 描述文件。手表 `WKCompanionAppBundleIdentifier` 与实际装的 iOS 包名可能不一致 → `isCompanionAppInstalled/isReachable` 恒 false | `Xcode/Config.xcconfig`、生成器 | **已修**（Local.xcconfig + 重新生成） |
| C2 | iOS `pushToWatch` 在 `!isWatchAppInstalled && !isReachable` 时直接 return，**连 `updateApplicationContext` 都不写**；手表后装/状态延迟时永远收不到 | `WatchSyncCoordinator.swift` `pushToWatch` | 代码确认 |
| C3 | 会话未激活时返回 `.queuedBackground`，UI 显示“已排队”但实际没发任何东西 | 同上 | 代码确认 |
| C4 | 手表 `WCSession` delegate 只在 `WatchModel.init` / 前台 `.task` 中挂载，App 冷启动到前台前的后台投递可能丢失 | `SSHMonWatchApp.swift`、`WatchPhoneSync.swift` | 推断 |
| C5 | 手表拉取（`sendMessage` reply）回包含 52KB catalog + 其它字段，接近 `sendMessage` ~65KB 上限，超限即 `WCErrorCodePayloadTooLarge` | `WatchSyncContract.wcSessionMaximumCatalogBytes`、iOS `didReceiveMessage(replyHandler:)` | 推断 |
| C6 | 状态重复：`isPaired/isReachable/isCompanionAppInstalled` 在 `WatchModel` 与 `WatchPhoneSync` 各一份；`syncedAt` 去重、`disconnectedAt` 过滤分散多处，手表点“断开”后旧 context 被静默丢弃 | `WatchModel.swift`、`WatchPhoneSync.swift` | 代码确认 |
| C7 | 无任何真实诊断：用户看不到 activationState / isPaired / isWatchAppInstalled / isCompanionAppInstalled / isReachable / 包名 / 最近 WCError code | 两端设置页 | 代码确认 |

### 1.2 iOS 布局与操作

| # | 问题 | 位置 |
|---|------|------|
| U1 | 4 个 Tab 全部 `.toolbar(.hidden, for: .navigationBar)` 手写头部：无大标题折叠、无系统搜索、返回行为不一致 | 各 `*View.swift` |
| U2 | 终端“返回”实为切 Tab（`model.selectedTab = .dashboard`），且进入终端隐藏 TabBar，导航模型混乱 | `MobileTerminalWorkspaceView.swift` |
| U3 | 切换终端会话用 `.id(activeSession.id)` 重建 `UIViewRepresentable`，丢失视图状态、闪烁 | 同上 |
| U4 | 终端顶部条按钮 28pt（<44pt HIG）；软键盘开关在顶栏与菜单重复；字号/复制/粘贴藏在菜单里；会话不能左右滑切换；无双指缩放字号 | 同上 |
| U5 | ~199 处 `.font(.system(size:))` 固定字号，不支持 Dynamic Type；多处 28–34pt 点击区 | 全部视图 |
| U6 | 跳板通道 / 编辑服务器在首页、终端、设置三处重复入口；主机卡同时挂点按 + 左滑 + 右滑 + 长按，操作过载 | Dashboard / Terminal / Settings |
| U7 | 巨型文件：`MobileAppModel` 1264 行、`FleetDashboardView` 1514 行、`MobileSettingsView` 1425 行 | — |

---

## 2. 方案

### P0 · 连接诊断（先做，帮助真机定位）

- 新增 `WatchLinkDiagnostics`（值类型，两端共享定义放 `Sources/SSHMonShared` 或各自实现）：activationState、isPaired（iOS）、isWatchAppInstalled（iOS）、isCompanionAppInstalled（watch）、isReachable、isComplicationEnabled（iOS）、本端 bundleID、companion bundleID（watch 读 Info.plist `WKCompanionAppBundleIdentifier`）、最近一次各通道发送/接收时间、最近 WCError domain+code+描述、outstandingUserInfoTransfers 数量。
- iOS：设置 → Apple Watch 详情页底部「连接诊断」分组，可一键复制全部文本。
- watch：「跨端同步状态」页增加同样信息（精简排版）。

### P1 · 同步层重构（`WatchLink`）

目标：一个状态机、三条职责清晰的通道、一个事实来源。

- 状态：`inactive / notPaired / appNotInstalled / backgroundOnly / reachable`，iOS 与 watch 各一个 `@MainActor` 单例，唯一持有 WCSession flags；`WatchModel` 只订阅，不再自存副本。
- 通道职责：
  - `updateApplicationContext`：**最新全量状态**（serverURL、authState、explicitClear、syncedAt、catalog）。只要 `activationState == .activated && isPaired` 就写，**不再**以 `isWatchAppInstalled` 拦截（修 C2）。
  - `transferUserInfo`：仅用于 explicitClear（登出）和 watchToken 变更这类“必须送达”的事件；表盘开启时继续用 `transferCurrentComplicationUserInfo`（保留 5 分钟节流）。
  - `sendMessage`：只用于手表主动 `requestSync`；**回包只含小字段 + `syncedAt`**，catalog 同时由 iOS 写入 applicationContext，手表收到 reply 后若 reply 无 catalog 则读 `receivedApplicationContext`（修 C5）。回包总大小加断言 < 48KB。
- 未激活时：记录 pending，`activationDidComplete` 后自动重放；返回值如实为 `.pendingActivation`，UI 显示“等待连接”而非“已排队”（修 C3）。
- 手表：在 `SSHMonWatchApp.init()`（及 Widget 扩展无需）里尽早 `WatchLink.shared.activate()`（修 C4）。
- 去重统一：所有入站 payload 走 `WatchLink.ingest(_:)` 一个入口，用 `syncedAt` 单调比较；“断开”改为：清本地 + 记录 `disconnectedAt`，下一次 **syncedAt 更新的** payload 自动恢复（保留现有语义，但集中在一处）（修 C6）。
- 保持 `WatchSyncContract` 键名与 `WatchCatalog` 编码兼容（旧版本手表/手机互通），保持 L2 云端 `/v1/snapshots` 回退逻辑与 12 分钟 widget L1 缓存逻辑不变。
- 预计 `WatchSyncCoordinator.swift` + `WatchPhoneSync.swift` 由 ~1140 行降到 ~600 行。

### P2 · iOS 导航与交互

- 导航：四个 Tab 恢复系统 `NavigationStack` 导航栏 + `.navigationTitle` 大标题 + `.toolbar` 按钮 + `.searchable`（服务器页）。删除手写 `topHeader` 等自绘头部；保留 `MobileAmbientCanvas` 背景（`scrollContentBackground(.hidden)`）。
- 主机：点按 → `MobileHostDetailView`（监控 + 主按钮「打开终端」+ SSH 配置）。卡片只保留：点按进入详情、**右滑**「终端」「更多」、长按 contextMenu（与右滑同内容）。去掉左滑全滑。
- 终端：
  - 打开方式统一为 `fullScreenCover`（从主机详情 / 列表 / 终端 Tab 都可打开），关闭按钮真正“返回”到来源，不再切 Tab、不再隐藏 TabBar。
  - 终端 Tab 本身保留为“会话列表 + 新建”启动页。
  - 顶栏：关闭、会话标签（可横向滚动）、新建、更多菜单；所有按钮命中区 ≥ 44pt（视觉可小，`contentShape` + `frame(minWidth:44,minHeight:44)`）。删掉顶栏的键盘按钮（只留菜单与工具栏中的一处）。
  - 会话左右滑动切换（`TabView(.page)` 或手势），每个会话保持各自的 `MobileTerminalView` 实例（在 `MobileTerminalSessionController` 中持有视图，Representable 只做 attach），**去掉 `.id()` 重建**（修 U3）。
  - 双指捏合调整字号（调用已有 `stepFontSize`），并持久化字号。
  - 键盘工具栏（`MobileTerminalView.inputAccessoryView` 已有一行）：检查并保证含 Esc、Tab、Ctrl（粘滞）、↑↓←→、`|`、`~`、`/`、`-`、粘贴；按钮 ≥ 36pt 高；横屏可用。
- 字体：在 `iOS/Shared/MobileSharedDesign.swift` 新增 `MobileType` 字体令牌（基于 `Font.TextStyle` + `relativeTo:`），替换视图里的 `.font(.system(size:))`。数值等宽读数可用 `.monospacedDigit()`。
- 入口收敛：跳板通道 / 本地服务器管理只在「设置」；首页与终端里的跳板按钮删除（新建会话表单内仍可选跳板）。

### P3 · 拆分与状态层

- `MobileAppModel` 拆为：`AuthStore`（登录/令牌/账号）、`FleetStore`（主机、轮询、历史、筛选）、`TerminalStore`（会话）、`AlertStore`（规则/事件）、`WatchBridge`（组装 catalog、调用 WatchLink）。`MobileAppModel` 保留为薄壳/组合根以减少视图改动。
- 视图文件按子页面拆：`Settings/`（Account、WatchSync、LocalServers、JumpChannels、TrustedHostKeys、ServerEditor 各一文件）、`Fleet/`（List、HostCard、Spotlight、HostDetail）、`Terminal/`（Workspace、TabStrip、Representable、NewSessionSheet、HostKeyModal）。单文件目标 < 500 行。
- 新文件需能被 `scripts/generate-xcode-project.py` 收录（检查其是否按目录 glob；否则同步更新生成器），之后重新生成工程。
- 部署目标 iOS 17，可选把 Store 改 `@Observable`；**不强制**，以不引入回归为准。

---

## 3. 执行与验收

顺序：P0 → P1 → P2 → P3，每阶段独立可编译。

每阶段必须通过：
```sh
python3 scripts/generate-xcode-project.py
bash scripts/build-ios.sh
bash scripts/build-watch.sh
CLANG_MODULE_CACHE_PATH="/tmp/sm-clang-watch" SWIFTPM_MODULECACHE_OVERRIDE="/tmp/sm-clang-watch" swift test --disable-sandbox --scratch-path "/tmp/sm-spm-watch"
```
（`swift build` 的 macOS 目标不得被破坏。）

真机手测清单（用户执行）：
1. Xcode 选 SSHMonIOS scheme → 真机 Run，手表自动安装。
2. 手表诊断页：companion 已安装 = 是，可达 = 是（手表前台时）。
3. iPhone 登录 → 10 秒内手表出现主机列表；手表点「立即同步」→ 显示「iPhone 蓝牙同步」。
4. 手机关蓝牙 → 手表回退「云端多机聚合」。
5. iPhone 退出登录 → 手表清空。
6. iOS：从主机详情打开终端、左右滑切会话、捏合改字号、关闭返回原页面；Dynamic Type 调到最大不溢出。

不在范围：macOS 端（见 `MACOS-OPTIMIZATION.md`）、服务端协议、Go mesh。
