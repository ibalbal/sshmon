# iOS + Apple Watch 重塑验收报告（`IOS-WATCH-REDESIGN-REPORT.md`）

> 对应需求文档：`IOS-WATCH-REDESIGN.md`（S0 → S1 → S2 → S3 → S4）与 `IOS-WATCH-EXECUTION.md`。
> 严守第 0 节规则：未修改任何 macOS 端文件（`Sources/SSHMonApp`、`Sources/SSHMonCore`）、未改动 `Xcode/Local.xcconfig` / Bundle ID / 签名 / ATS 配置、未破坏 `WatchSyncContract` 既有键名兼容性、未改动手表表盘组件数据/时间线逻辑、未执行 `git commit` 或 `git push`。

---

## 1. 分阶段改动总结与文件清单

### S0 · 服务端 HTTPS 部署配置、可信代理与客户端校验
- **部署配置（新增）**：
  - `deploy/caddy/Caddyfile`：自动签发 Let's Encrypt TLS，将 TCP 80/443 反代至本地 `127.0.0.1:8090`（覆盖 REST API、`/ws/signal`、`/relay`、`/healthz`，支持 WebSocket 与长连接流式刷新；明确不代理 UDP 3478/3479 STUN）。
  - `deploy/caddy/sshmon-server.env.example`：环境变量模板（含 `SSHMON_TRUSTED_PROXIES=127.0.0.1,::1`）。
  - `deploy/caddy/README.md`：端口表、最小部署步骤与 HTTPS / WebSocket / STUN 验通方法。
- **服务端可信代理与真实客户端 IP（修改）**：
  - `mesh/server/config.go`：新增 `TrustedProxies []string`，读取 `SSHMON_TRUSTED_PROXIES`（逗号分隔 CIDR / IP，默认空，不信任 `X-Forwarded-For`）。
  - `mesh/server/security.go`：新增 `parseTrustedProxies` 与 `extractClientIP`（基于 `net/netip`）；仅当 `RemoteAddr` 命中 `trustedProxies` 时从右向左取首个非可信代理 XFF IP（回退 `X-Real-IP`），防止伪造 XFF 绕过登录限流。
  - `mesh/server/server.go`、`mesh/server/handlers_auth.go`、`mesh/server/handlers_shares.go`：接入 `s.clientIP(r)` 到鉴权与共享码限流路径。
  - `mesh/server/security_test.go`：新增 `TestExtractClientIP_TrustedProxiesAndXFF`（8 项子测试：空配置直取 `RemoteAddr`、反代可信单跳/多跳、伪造 XFF 防护、IPv6 代理、`X-Real-IP` 回退、以及反向代理后多客户端 `AuthRateLimiter` 隔离与直连防绕过验证）。
- **iOS 传输错误映射、URL 实时校验与 WatchBridge 透传（新增/修改）**：
  - `Sources/SSHMonShared/MobileTransportSupport.swift`：新增跨端可测 `MobileAPIError`（`.insecureTransport` / `.timeout` / `.offline` / `.endpointMissing` 等友好中文提示）、`WatchEndpoint.validateServerAddress`（裸域名自动补全 `https://`，公网 `http://` 明确提示拦截，局域网 / `.local` / Tailscale 允许 `http://`）、`WatchEndpoint.isInsecurePublicHTTP`、`WatchEndpoint.isEncrypted`。
  - `iOS/SSHMonIOS/MobileServerAPIClient.swift`：复用共享 `MobileAPIError`，正确映射 `URLError` `-1022`（ATS）/ 超时 / 断网与 HTTP 404。
  - `iOS/SSHMonIOS/Stores/WatchBridge.swift`：直接透传 `MobileAPIError.friendlyMessage`，消除原始英文 `localizedDescription` 泄漏。
  - `iOS/SSHMonIOS/Settings/AccountSettingsView.swift` & `iOS/SSHMonIOS/MobileSettingsView.swift`：实时校验输入地址与自动补全提示，已登录公网 HTTP 账号展示黄色不安全警告条与「改用 HTTPS 重新登录」入口。
  - `Tests/SSHMonSharedTests/WatchTransportTests.swift`：补充 S0 错误映射与 URL 校验单测。

### S1 · iOS `@Observable` 状态层重构与可见性驱动轮询
- **全量迁移至 `@Observable`（修改）**：
  - `iOS/SSHMonIOS/Stores/AuthStore.swift`
  - `iOS/SSHMonIOS/Stores/FleetStore.swift`、`iOS/SSHMonIOS/Stores/FleetStore+Targets.swift`
  - `iOS/SSHMonIOS/Stores/TerminalStore.swift`（新增持久化 `recentHostIDs` 最近连接前 5 台）
  - `iOS/SSHMonIOS/Stores/AlertStore.swift`
  - `iOS/SSHMonIOS/Stores/WatchBridge.swift`
  - `iOS/SSHMonIOS/MobileAppModel.swift`（删除 `bindStores()` `objectWillChange` 转发与全部数据转发属性，新增后台超 30 秒自动重连标记 `isAutoReconnectingAfterBackground`）
  - `iOS/SSHMonIOS/MobileTerminalSessionController.swift`
  - `iOS/SSHMonIOS/SSHMonIOSApp.swift`（分别通过 `.environment(...)` 注入独立 Store）
- **视图订阅解耦与全屏终端 0 重绘隔离（修改）**：
  - 全部 iOS 视图迁移至 `@Environment(Store.self)` / `@Bindable`，`grep -rn "EnvironmentObject\|environmentObject\|objectWillChange" iOS/SSHMonIOS` 在代码中为 0 命中。
  - `MobileFullScreenTerminalView` 严格仅声明 `@Environment(TerminalStore.self)` 与 `@Environment(\.dismiss)`，不读取 `FleetStore` / `MobileAppModel`，并附 `#if DEBUG` `TerminalRenderDiagnostics.fullScreenBodyEvaluations` 计数与 `Self._printChanges()`。
- **可见性驱动轮询与历史去重（新增/修改）**：
  - `Sources/SSHMonShared/MobileTransportSupport.swift`：新增 `FleetVisibility` 与 `FleetPollingPolicy`（服务器页/详情页 3s、其它 Tab/全屏终端 15s、后台停止）。
  - `FleetStore.setVisibility(_:)` 接入该策略；`recordHistorySamples` 保持 `sampledAt` 单调去重；补充 `testFleetPollingPolicyVisibilityToIntervalMapping` 单测。

### S2 · watchOS 事件驱动同步改造
- **契约与双向协议（修改）**：
  - `Sources/SSHMonShared/WatchSnapshotContract.swift`：新增 `contextSyncedAtKey = "contextSyncedAt"`、`WatchSyncPayload.contextSyncedAt`、`makeReplyDictionary(..., contextSyncedAt:)`（向后兼容旧版缺省字段）、`shouldRefreshInForeground(lastUpdatedAt:now:)`（前台每 60s 检查，缓存年龄 ≥ `widgetL1FreshnessInterval / 2` = 6 分钟才触发拉取）、`timestampsMatch`。
  - `iOS/SSHMonIOS/WatchSyncCoordinator.swift`：成功 `updateApplicationContext` 后在 `makeReplyDictionary` 中回传 `contextSyncedAt`。
- **移除 480ms 轮询与多余回拉（修改）**：
  - `Watch/Shared/WatchPhoneSync.swift`：删除 `hydrateCatalogFromContext` 480ms 睡眠轮询；改为同步读取一次匹配的 `receivedApplicationContext`，未到达则进入事件驱动 `awaitingContext` 等待（6s 超时自动清理），收到匹配 `didReceiveApplicationContext` 时立即结束等待。
  - `Watch/SSHMonWatch/SSHMonWatchApp.swift`：前台激活时拉取一次，随后每 60s 检查缓存年龄，仅在满足 `shouldRefreshInForeground` 时刷新。
  - `Watch/SSHMonWatch/WatchModel.swift`：新增 `isAwaitingContext` / `isSyncingIndicatorVisible` / `effectiveCacheUpdatedAt`；移除 `handleIngestedPayload` 收到 iPhone 推送后的额外 `refresh()` 回拉。
  - `Tests/SSHMonSharedTests/WatchTransportTests.swift`：新增 `testReplyContextSyncedAtEncodingParsingAndLegacyCompatibility` 单测。

### S3 · iOS 界面与 Apple 原生动效重塑（T0–T12, T20）
- **设计令牌与动效基础**：
  - `iOS/Shared/MobileSharedDesign.swift`：按执行方案 §1.1–1.3 更新深浅双色令牌（T11 浅色对比度全项提升至 WCAG 2.1 AA ≥ 4.5:1）、新增 `HostHealth` 单一 90% 阈值映射与 `MobileMetrics`。
  - `iOS/Shared/MobileMotion.swift`（新增）：`MobileMotion`、`PressableButtonStyle`、`.motionAware`、`.motionAwareTransition`、`StatusDotView`（一次性光晕）、`SkeletonBreathingModifier`、iOS 18 `.zoomTransitionSource`/`.zoomTransitionDestination`（含 iOS 17 与 Reduce Motion 退化）。
  - `scripts/generate-xcode-project.py`：在 Debug 配置补齐 `SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG`（确保 `#Preview`、`#if DEBUG` 诊断计数与 T20 启动参数真正生效）。
- **核心页面重构**：
  - 服务器页：`iOS/SSHMonIOS/Fleet/MiniSparkline.swift`（新增）、`iOS/SSHMonIOS/Fleet/FleetHostRow.swift`（新增）、`iOS/SSHMonIOS/Fleet/FleetListView.swift`（重写）；删除旧 `FleetHostCard.swift` 与 `FleetSpotlightCard.swift`。
  - 主机详情：`iOS/SSHMonIOS/Fleet/FleetHostDetailView.swift`、`iOS/SSHMonIOS/Fleet/FleetWorkloadsCard.swift`。
  - 终端与键盘工具栏：`iOS/SSHMonIOS/Terminal/TerminalTabStrip.swift`、`iOS/SSHMonIOS/Terminal/TerminalWorkspaceView.swift`、`Vendor/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift`（仅重构 `MobileTerminalAccessoryToolbar` 为 9 列等宽按键）。
  - 告警收件箱：`iOS/SSHMonIOS/Alerts/AlertRow.swift`（新增）、`iOS/SSHMonIOS/Alerts/AlertsInboxView.swift`（新增）、`iOS/SSHMonIOS/MobileAlertsView.swift`（系统 `Form` 规则弹窗）。
  - 设置与诊断：`iOS/SSHMonIOS/MobileSettingsView.swift`、`iOS/SSHMonIOS/Settings/AccountSettingsView.swift`、`iOS/SSHMonIOS/Settings/WatchSyncSettingsView.swift`、`iOS/SSHMonIOS/Settings/WatchDiagnosticsView.swift`（新增）、`iOS/SSHMonIOS/Settings/LocalServersView.swift`、`iOS/SSHMonIOS/Settings/JumpChannelsView.swift`、`iOS/SSHMonIOS/Settings/TrustedHostKeysView.swift`。
- **原型渲染与模拟器截图脚本**：
  - `scripts/render-prototype.sh`（新增）：Chrome Headless 2× 输出 `build/prototype/ios-watch-prototype.png`。
  - `scripts/screenshot-ios.sh`（新增）+ `SSHMonIOSApp.swift` DEBUG 启动参数：全自动输出 5 屏 × 深浅色 + AX3 共 11 张 iOS 模拟器截图。

### S4 · watchOS 界面、圆环动效与表盘组件统一（W1–W7）
- **令牌、动效与圆环组件**：
  - `Watch/Shared/WatchDesign.swift`：保留 `accent` / `warning` / `surface`，新增 `critical`（`#FF6B5E`）、`track`、`chip`、`accentInk` 与 `WatchHostHealth`。
  - `Watch/Shared/WatchMotion.swift`（新增）：`WatchMotion`、`.watchMotionAware`、`WatchSyncAnimatedIcon`（watchOS 11 `.symbolEffect(.rotate)` / watchOS 10 `.pulse` 退化）。
  - `Watch/Shared/WatchRings.swift`（新增）：`WatchRing`（14pt 迷你环与 46pt 详情大环，依次绘制 + 超阈值末尾渐变 `warning`）与 `WatchOverviewRing`（56pt 三段总览环，0 / 0.1 / 0.2s 依次绘制 + `numericText`）。
- **三屏视图与高级诊断分离**：
  - `Watch/SSHMonWatch/WatchHomeView.swift`（新增）：未配对引导、可点按滚动到关注主机的总览分组、迷你圆环主机行、精简页脚、6 状态 `#Preview`。
  - `Watch/SSHMonWatch/WatchHostDetailView.swift`（新增）：三大圆环依次绘制、超阈值进页震动、趋势曲线/网络温度卡片、过期/离线横幅、「设为表盘主机」按钮、5 状态 `#Preview`。
  - `Watch/SSHMonWatch/WatchSyncView.swift`（新增）与 `Watch/SSHMonWatch/WatchAdvancedView.swift`（新增）：精简同步状态页（诊断收进「高级」）、按钮旋转/打勾动效与触感、6 状态 `#Preview`。
  - `Watch/SSHMonWatch/WatchViews.swift`：收敛为 `WatchColor`、`WatchFleetView` 入口与 `WatchWidgetGallery`。
- **表盘组件统一与三屏渲染脚本**：
  - `Watch/SSHMonWatchWidget/SSHMonWatchWidget.swift`：统一 `tint` 到 `WatchPalette` 令牌，增加 `.contentTransition(.numericText())` 与 `.invalidatableContent()`（未触碰 `MonitorWatchProvider` 时间线与 L1/L2 缓存逻辑）。
  - `scripts/render-watch-design.sh` & `scripts/render-watch-design.swift`：扩展输出首页 / 详情 / 同步三屏独立图及三屏合集 `watch-app-screens.png`。

---

## 2. 验证与测试结果

| 验证项 | 命令 | 结果 |
|---|---|---|
| Xcode 工程生成 | `python3 scripts/generate-xcode-project.py` | **PASS**（生成 `SSHMon.xcodeproj` 且 Debug 含 `DEBUG` 条件） |
| iOS 模拟器编译（含全部 `#Preview`） | `bash scripts/build-ios.sh` | **PASS**（`** BUILD SUCCEEDED **`） |
| watchOS + Widget 编译（含全部 `#Preview`） | `bash scripts/build-watch.sh` | **PASS**（`** BUILD SUCCEEDED **`） |
| SwiftPM 构建 | `CLANG_MODULE_CACHE_PATH="/tmp/sm-clang" SWIFTPM_MODULECACHE_OVERRIDE="/tmp/sm-clang" swift build --disable-sandbox --scratch-path "/tmp/sm-spm"` | **PASS** |
| SwiftPM 全部单元测试 | `CLANG_MODULE_CACHE_PATH="/tmp/sm-clang" SWIFTPM_MODULECACHE_OVERRIDE="/tmp/sm-clang" swift test --disable-sandbox --scratch-path "/tmp/sm-spm"` | **PASS**（全部套件 0 failures，含 `WatchTransportTests` 17/17 通过） |
| Go 服务端可信代理与限流单测 | `(cd mesh && GOCACHE=/tmp/sm-gocache go test ./server/...)` | **PASS**（`sshmon/mesh/server` 全绿） |
| 原型渲染 | `bash scripts/render-prototype.sh` | **PASS**（`build/prototype/ios-watch-prototype.png`） |
| watchOS 界面与表盘组件渲染 | `bash scripts/render-watch-design.sh` | **PASS**（72 张表盘尺寸/状态样本 + `widget-gallery.png` + 三屏图 + 合集） |
| iOS 模拟器逐屏截图 | `SKIP_BUILD=1 bash scripts/screenshot-ios.sh` | **PASS**（iPhone 16 Pro，11 张 PNG） |
| 静态红线检查 | 禁止路径 / 硬编码颜色 / 旧 Combine 转发检查 | **PASS**（`Sources/SSHMonApp`、`Sources/SSHMonCore`、`Xcode/Local.xcconfig` 0 改动；`Color(red` 0 命中；`EnvironmentObject` / `objectWillChange` 代码 0 命中） |

---

## 3. 截图产物路径

### 原型基准
- `build/prototype/ios-watch-prototype.png`

### Apple Watch 渲染图（`build/watch-design-preview/`）
- 三屏合集：`build/watch-design-preview/watch-app-screens.png`
- 手表首页：`build/watch-design-preview/watch-home.png`
- 手表主机详情：`build/watch-design-preview/watch-detail.png`
- 手表同步状态：`build/watch-design-preview/watch-sync.png`
- 表盘组件画廊：`build/watch-design-preview/widget-gallery.png`（另含 72 张 156/172/188pt × normal/stress/offline/missing 样本及 `circular-100.png`）

### iOS 模拟器截图（`build/ios-screenshots/`）
- 服务器列表：`build/ios-screenshots/fleet-dark.png`、`build/ios-screenshots/fleet-light.png`、`build/ios-screenshots/fleet-dark-ax3.png`
- 主机详情：`build/ios-screenshots/detail-dark.png`、`build/ios-screenshots/detail-light.png`
- 全屏终端：`build/ios-screenshots/terminal-dark.png`、`build/ios-screenshots/terminal-light.png`
- 告警收件箱：`build/ios-screenshots/alerts-dark.png`、`build/ios-screenshots/alerts-light.png`
- 设置：`build/ios-screenshots/settings-dark.png`、`build/ios-screenshots/settings-light.png`

---

## 4. 需要真机 / 真实环境手测的项目

以下能力受模拟器或离线环境限制，需在真机 + 实际部署环境完成后逐项确认：

1. **Caddy HTTPS 与服务端反代实测（S0）**：在云主机部署 `deploy/caddy/Caddyfile` 与 `SSHMON_TRUSTED_PROXIES=127.0.0.1,::1`，用真实域名验证 REST API、`/ws/signal`、`/relay` 与 UDP 3478/3479 STUN 穿透，并确认错误登录限流按真实客户端 IP 生效。
2. **真机 iPhone ↔ Apple Watch `WCSession` 双通道（S2 / S4）**：
   - 手机在旁时验证 `requestSync` 回复带 `contextSyncedAt` 后无轮询直接事件驱动更新；
   - 关闭手机蓝牙 / 离开手机后验证手表 L2 HTTPS 只读令牌回退拉取；
   - 验证表盘 Complication 刷新与「设为表盘主机」即时联动；
   - 验证设置页「立即推送至手表」及手表「立即同步」的图标替换动画与 Taptic Engine 触感反馈。
3. **真机全屏终端交互（S1 / S3）**：
   - 真机 SSH 会话下验证 9 键键盘工具栏（按压缩放 0.92、轻触感、Ctrl 粘滞切换选定触感、`Ctrl+C` / 方向键 / 粘贴）；
   - 双指捏合字号浮层（0.8s 消失、到达最小/最大字号 rigid 触感）；
   - 切后台超过 30 秒返回前台的「重新连接中…」横幅与自动重连；
   - 3 秒 / 15 秒轮询期间通过 `#if DEBUG` 日志确认 `MobileFullScreenTerminalView` 无额外 `body` 重绘。
4. **ProMotion 120fps 与 Instruments 实测（T12）**：在支持 120Hz 的真机上用 Xcode Instruments「SwiftUI」与「Core Animation Commits」模板实测 50 台主机列表快速滚动与每 3 秒数据刷新时的帧率表现。
5. **系统辅助功能与 APNs 实测**：在真机开启「减少动态效果（Reduce Motion）」、VoiceOver 与最大辅助字体（AX3）复核全部动效退化与朗读顺序，并测试真实 APNs 时效性告警推送点击直达主机详情。
