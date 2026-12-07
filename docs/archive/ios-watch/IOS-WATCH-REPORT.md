# iOS + watchOS 优化执行报告（P0 → P1 → P2 → P3）

> 分支：`refactor/ios-watch`  
> 依据规范：`IOS-WATCH-OPTIMIZATION.md`  
> 执行策略：严格按 `P0 → P1 → P2 → P3` 顺序逐步推进，每阶段独立执行完整构建与全量单元测试验收，签名与 `Xcode/Local.xcconfig` 保持不变，`WatchSyncContract` 键名、`WatchCatalog` 编码、L2 云端 `/v1/snapshots` 回退及 Widget 12 分钟缓存逻辑完全保持向后兼容。

---

## 1. 各阶段完成内容

### P0 · 连接诊断（`WatchLinkDiagnostics`）
- 在 `Sources/SSHMonShared/WatchSnapshotContract.swift` 新增跨端共享值类型 `WatchLinkDiagnostics`（含 `Platform`、`ActivationState`、`RecordedError` 与 `formattedReport()`）：
  - 覆盖字段：`activationState`、`isPaired`（iOS）、`isWatchAppInstalled`（iOS）、`isCompanionAppInstalled`（watch）、`isReachable`、`isComplicationEnabled`（iOS）、本端 `bundleID`、配对端 `companionBundleID`（watch 读取 `WKCompanionAppBundleIdentifier`）、`outstandingUserInfoTransfers` 数量、各通道（`applicationContext` / `userInfo` / `complication` / `sendMessage`）最近发送与接收时间、最近一次 `WCError`（domain + code + 描述 + 时间戳）。
- **iOS 端**：在「设置 → Apple Watch 同步」详情弹窗底部新增「连接诊断」卡片，实时刷新并展示全部会话指标，提供「复制全部诊断文本」一键复制按钮。
- **watchOS 端**：在「跨端同步状态」页（无论是否已完成首次配对配置均可见）底部新增紧凑版「连接诊断」分组，直接展示链路状态、激活态、手机端安装态、实时可达、包名对照、各通道收发时间与最近错误。
- **测试**：在 `Tests/SSHMonSharedTests/WatchTransportTests.swift` 增加 `testWatchLinkDiagnosticsFormattingAndErrorRecording`，并同步修正 `Tests/SSHMonPersistenceTests/PersistenceTests.swift` 中与 `f1d73e7` 解码期清洗策略不一致的历史断言。

### P1 · 同步层重构（`WatchLink`）
- **统一状态机与单一事实来源**：
  - 在 `WatchSnapshotContract.swift` 定义 `WatchLinkState`（`inactive / notPaired / appNotInstalled / backgroundOnly / reachable`）。
  - iOS（`iOS/SSHMonIOS/WatchSyncCoordinator.swift`）与 watchOS（`Watch/Shared/WatchPhoneSync.swift`）重构为各自唯一的 `@MainActor` `WatchLink.shared` 单例持有 `WCSession` 状态标志；`WatchModel` 移除自存的 `isPaired / isPhoneReachable / isCompanionAppInstalled` 副本，改为单向订阅 `WatchLink.shared`（修复 **C6**）。
- **三条职责清晰的传输通道**：
  1. `updateApplicationContext`：承载最新全量状态（`serverURL`、`watchToken`、`authState`、`explicitClear`、`syncedAt`、`catalogData`）。只要 `activationState == .activated && isPaired` 即写入，**不再以 `isWatchAppInstalled` 拦截**（修复 **C2**）。
  2. `transferUserInfo`：仅在 `explicitClear`（退出登录）或 `watchToken` 发生变更时投递必达事件；表盘开启时保留 5 分钟节流的 `transferCurrentComplicationUserInfo`。
  3. `sendMessage`：仅用于手表主动 `requestSync` 拉取；iOS 收到请求时将全量 `catalog` 写入 `updateApplicationContext`，同时回包 `WatchSyncContract.makeReplyDictionary(...)` **仅含小字段 + `syncedAt`**（带 `< 48KB` 断言）；手表收到轻量化回包后自动从 `receivedApplicationContext` 补齐 `catalog`（修复 **C5**，规避 `WCErrorCodePayloadTooLarge`）。
- **未激活暂存重放与诚实状态反馈**：
  - 会话未激活时缓存 `pendingActivationSnapshot`，待 `activationDidCompleteWith` 激活后自动重放，并如实返回 `.pendingActivation`，UI 明确显示「等待连接」而非「已排队」（修复 **C3**）。
- **冷启动尽早挂载**：
  - 在 `SSHMonWatchApp.init()` 中第一时间调用 `WatchLink.shared.activate()`（Widget 扩展不触发），避免冷启动进入前台前的后台投递丢失（修复 **C4**）。
- **单入口单调去重与断开恢复**：
  - 新增纯函数 `WatchSyncContract.evaluateIngest(...)`，手表端所有入站通道（启动上下文、`didReceiveApplicationContext`、`didReceiveUserInfo`、`didReceiveMessage`、`requestSync` 回包）统一走 `WatchLink.ingest(_:)`：按 `syncedAt` 单调去重、支持同时间戳轻回包后全量上下文补齐升级；手表点「断开」时清空缓存并记录 `disconnectedAt`，后续收到 `syncedAt > disconnectedAt` 的新推送自动恢复配对（修复 **C6**）。
- **代码体量收敛**：纯传输层 `WatchSyncCoordinator.swift`（427 行）+ `WatchPhoneSync.swift`（375 行）较重构前大幅精简，移除冗余的 iOS 端主动 `sendMessage` 实时阻塞网关。

### P2 · iOS 导航与交互重做
- **系统原生导航栏恢复（修复 U1）**：
  - 四个一级 Tab（服务器、终端、告警、设置）全部移除 `.toolbar(.hidden, for: .navigationBar)` 与手写 `topHeader`，恢复系统 `NavigationStack` + `.navigationTitle` 大标题折叠 + `.toolbar` 按钮；「服务器」页接入原生 `.searchable` 搜索栏；全程保留 `MobileAmbientCanvas` 与 `.scrollContentBackground(.hidden)` 视觉质感。
- **主机卡片与详情页交互减负（修复 U6）**：
  - 主机卡片（`AnomalySpotlightCard`、`StocksFleetHostCard`）点按统一进入 `MobileHostDetailView`（含实时监控曲线、2×2 Bento 指标卡、主按钮「打开终端」及「SSH 与通道配置」卡片）。
  - 列表卡片移除左侧全滑（`.leading` `allowsFullSwipe: true`），仅保留右侧滑出（`.trailing` `allowsFullSwipe: false`）「终端」「更多」与长按 `contextMenu`（操作项保持一致）。
- **全屏终端覆盖与零重建多会话切换（修复 U2、U3、U4）**：
  - 终端打开方式统一改为根级 `.fullScreenCover(isPresented: $model.isPresentingTerminal)`，无论从主机详情、服务器列表、告警卡片还是终端启动页进入，点击左上角关闭按钮均原路返回来源页面，不再强制切换 Tab 或隐藏 TabBar。
  - 「终端」Tab 保留为清爽的「活跃终端会话 + 已保存主机 + 在线组网节点 + 新建」启动页。
  - 终端顶栏：精简为「关闭」「横向滚动会话标签」「新建」「更多菜单」，移除重复的顶栏软键盘图标（保留在更多菜单与键盘辅助栏）；顶栏所有按钮点击热区均保证 `≥ 44×44pt`。
  - 每个 `MobileTerminalSessionController` 直接持有独立的 `MobileTerminalView` 实例，`MobileTerminalRepresentable` 仅通过轻量容器视图挂载，**彻底移除 `.id()` 重建**；配合 `TabView(.page)` 与垂直滚屏手势方向过滤（`gestureRecognizerShouldBegin`），支持顺滑左右滑动切换会话且不丢屏显与光标状态。
  - 双指捏合手势调用 `stepFontSize(delta:)` 调整字号，并通过 `MobileTerminalFontStore` 持久化至 `UserDefaults` 且同步所有已打开会话。
  - 键盘辅助栏（`MobileTerminalAccessoryToolbar`）：补齐直达「粘贴」键，包含 `Esc`、`Tab`、`Ctrl`（粘滞）、`↑` `↓` `←` `→`、`|`、`~`、`/`、`-`、`粘贴`、`^C`、`^D`、快捷指令菜单与收起键盘；所有按键高度提升至 `≥ 36pt`，底部约束适配横竖屏切换。
- **Dynamic Type 动态字号令牌（修复 U5）**：
  - 在 `iOS/Shared/MobileSharedDesign.swift` 新增基于 `Font.TextStyle` + `relativeTo:` 的 `MobileType` 字体令牌体系，全面替换 `iOS/` 下全部固定 `.font(.system(size:))`，数值读数统一启用 `.monospacedDigit()` 与缩放保底。
- **入口收敛（修复 U6）**：
  - 「本地 SSH 主机」与「SSH 跳板通道」统一收敛至「设置 → 主机与跳板管理」，删除首页与终端启动页的重复跳板管理按钮（新建会话与主机编辑表单内仍正常选择已配跳板）。

### P3 · 拆分与状态层解耦（修复 U7）
- **状态层拆分（`iOS/SSHMonIOS/Stores/`）**：
  - 将原 1264 行的 `MobileAppModel` 拆分为职责独立的 5 个模块：`AuthStore`（账号/令牌/指纹）、`FleetStore` + `FleetStore+Targets`（主机快照/3s 轮询/SQLite 历史/筛选/连接解析）、`TerminalStore`（多终端会话生命周期与字号同步）、`AlertStore`（告警阈值与事件）、`WatchBridge`（组装 `WatchCatalog`、签发轮换只读 Watch Token、桥接 `WatchLink`）。
  - `MobileAppModel.swift` 保留为 326 行的薄组合根（Combine 转发子 Store 变更），零回归兼容所有视图绑定。
- **视图层按子页面拆分（单文件全部 `< 500` 行）**：
  - `iOS/SSHMonIOS/Fleet/`：`FleetListView.swift`（428 行）、`FleetHostDetailView.swift`（497 行）、`FleetWorkloadsCard.swift`（199 行）、`FleetHostCard.swift`（73 行）、`FleetSpotlightCard.swift`（67 行）。
  - `iOS/SSHMonIOS/Settings/`：`AccountSettingsView.swift`（248 行）、`JumpChannelsView.swift`（230 行）、`WatchSyncSettingsView.swift`（227 行）、`ServerEditorView.swift`（185 行）、`LocalServersView.swift`（147 行）、`TrustedHostKeysView.swift`（89 行），以及根页 `MobileSettingsView.swift`（282 行）。
  - `iOS/SSHMonIOS/Terminal/`：`TerminalWorkspaceView.swift`（399 行）、`NewSessionSheet.swift`（241 行）、`TerminalTabStrip.swift`（188 行）、`HostKeyModal.swift`（97 行）、`TerminalRepresentable.swift`（45 行）。
- **工程生成器更新**：
  - `scripts/generate-xcode-project.py` 对 `SSHMonIOS` 目标启用 `.rglob('*.swift')` 自动递归收录子目录源码，不影响 macOS 目标。

---

## 2. 改动文件列表

### 共享协议与跨端诊断
- `Sources/SSHMonShared/WatchSnapshotContract.swift`（新增 `WatchLinkDiagnostics`、`WatchLinkState`、`WatchSyncContract.makeReplyDictionary`、`< 48KB` 断言、`evaluateIngest` 单调去重网关）

### watchOS 端
- `Watch/Shared/WatchPhoneSync.swift`（重构为 `WatchLink` 单例状态机与统一 `ingest(_:)` 入口、轻回包自动补齐上下文 `catalog`）
- `Watch/Shared/WatchConnection.swift`（新增 `lastPhonePayloadHadCatalog` 标记配合同时间戳升级去重）
- `Watch/SSHMonWatch/SSHMonWatchApp.swift`（`init()` 尽早激活 `WatchLink.shared.activate()`）
- `Watch/SSHMonWatch/WatchModel.swift`（移除重复连接状态字段，改为订阅 `WatchLink.shared`，保留 L2 云端回退）
- `Watch/SSHMonWatch/WatchViews.swift`（接入 `WatchLink.shared.state` 展示与「连接诊断」分组）

### iOS 端与终端组件
- `iOS/Shared/MobileSharedDesign.swift`（新增 `MobileType` 动态字体令牌）
- `Vendor/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift`（捏合调字号走 `stepFontSize` + 持久化回调、垂直滚屏手势方向过滤、键盘工具栏 `≥ 36pt` + 直达「粘贴」键）
- `iOS/SSHMonIOS/SSHMonIOSApp.swift`（挂载根级 `.fullScreenCover` 全屏终端）
- `iOS/SSHMonIOS/WatchSyncCoordinator.swift`（精简为纯 `WatchLink` 状态机与三通道传输层）
- `iOS/SSHMonIOS/MobileTerminalSessionController.swift`（会话直接持有持久化 `MobileTerminalView` 实例与 `MobileTerminalFontStore`）
- `iOS/SSHMonIOS/MobileAppModel.swift`（重构为薄组合根）
- `iOS/SSHMonIOS/MobileAlertsView.swift`（恢复系统导航栏与 `MobileType` 动态字体）
- `iOS/SSHMonIOS/MobileSettingsView.swift`（恢复系统导航栏、收敛本地主机与跳板入口）
- `iOS/SSHMonIOS/Stores/AuthStore.swift`（新增）
- `iOS/SSHMonIOS/Stores/FleetStore.swift`（新增）
- `iOS/SSHMonIOS/Stores/FleetStore+Targets.swift`（新增）
- `iOS/SSHMonIOS/Stores/TerminalStore.swift`（新增）
- `iOS/SSHMonIOS/Stores/AlertStore.swift`（新增）
- `iOS/SSHMonIOS/Stores/WatchBridge.swift`（新增）
- `iOS/SSHMonIOS/Fleet/FleetListView.swift`（新增，替代原 `FleetDashboardView.swift`）
- `iOS/SSHMonIOS/Fleet/FleetHostCard.swift`（新增）
- `iOS/SSHMonIOS/Fleet/FleetSpotlightCard.swift`（新增）
- `iOS/SSHMonIOS/Fleet/FleetHostDetailView.swift`（新增）
- `iOS/SSHMonIOS/Fleet/FleetWorkloadsCard.swift`（新增）
- `iOS/SSHMonIOS/Settings/AccountSettingsView.swift`（新增）
- `iOS/SSHMonIOS/Settings/WatchSyncSettingsView.swift`（新增）
- `iOS/SSHMonIOS/Settings/LocalServersView.swift`（新增）
- `iOS/SSHMonIOS/Settings/JumpChannelsView.swift`（新增）
- `iOS/SSHMonIOS/Settings/TrustedHostKeysView.swift`（新增）
- `iOS/SSHMonIOS/Settings/ServerEditorView.swift`（新增）
- `iOS/SSHMonIOS/Terminal/TerminalWorkspaceView.swift`（新增，替代原 `MobileTerminalWorkspaceView.swift`）
- `iOS/SSHMonIOS/Terminal/TerminalTabStrip.swift`（新增）
- `iOS/SSHMonIOS/Terminal/TerminalRepresentable.swift`（新增）
- `iOS/SSHMonIOS/Terminal/NewSessionSheet.swift`（新增）
- `iOS/SSHMonIOS/Terminal/HostKeyModal.swift`（新增）
- `iOS/SSHMonIOSWidget/SSHMonIOSWidget.swift`（迁移至 `MobileType` 动态字号令牌）

### 工程生成与单元测试
- `scripts/generate-xcode-project.py`（`SSHMonIOS` 支持子目录 `.rglob('*.swift')` 收录）
- `SSHMon.xcodeproj/project.pbxproj`（重新生成工程索引）
- `Tests/SSHMonSharedTests/WatchTransportTests.swift`（新增 `WatchLinkDiagnostics`、`< 48KB` 轻回包与 `evaluateIngest` 去重/恢复单测）
- `Tests/SSHMonPersistenceTests/PersistenceTests.swift`（对齐解码清洗语义断言）

---

## 3. 验证命令与输出结论

每个阶段（P0、P1、P2、P3）完成后均完整执行以下验证流水线，最终结果全部通过（退出码 `0`）：

| 验证命令 | 输出结论 |
|---------|---------|
| `python3 scripts/generate-xcode-project.py` | 成功生成 `SSHMon.xcodeproj`，正确收录 `Stores/`、`Fleet/`、`Settings/`、`Terminal/` 全部源码且 `SSHMON_EMBED_WATCH = YES` 生效 |
| `bash scripts/build-ios.sh` | `** BUILD SUCCEEDED **`（含 `SSHMonIOS`、`SSHMonIOSWidget` 及内嵌 `SSHMonWatch`、`SSHMonWatchWidget`，Swift 6 Strict Concurrency 零错误） |
| `bash scripts/build-watch.sh` | `** BUILD SUCCEEDED **`（`SSHMonWatch` 与 `SSHMonWatchWidget` 独立编译通过） |
| `swift build --disable-sandbox` | `Build complete!`（macOS `SSHMonApp` / `SSHMonAskpass` / `SSHMonCore` 目标完好无损） |
| `swift test --disable-sandbox` | 全部 4 个测试包 100% 通过：`SSHMonSharedTests`（27 tests, 0 failures）、`SSHMonPersistenceTests`（13 tests, 0 failures）、`SSHMonCoreTests`（159 tests, 0 failures）、`SSHMonAppTests`（71 tests, 0 failures） |

---

## 4. 未完成项或需真机确认的点

代码层面的 P0 → P3 计划项已 **100% 完成**。以下物理链路行为受限于无模拟器配对蓝牙栈，需在已配对的 iPhone + Apple Watch 真机上最终确认：
1. **C4 冷启动后台投递时序（推断项）**：`SSHMonWatchApp.init()` 已提前挂载 `WatchLink.shared.activate()`，需在真机冷启动场景确认后台 `applicationContext` / `userInfo` 首次唤醒无丢包。
2. **C5 大主机数 BLE 上下文到达延迟（推断项）**：当账号下有数十台服务器时，`sendMessage` 轻回包（`< 1KB`）先到达手表，`hydrateCatalogFromContext` 会轮询等待最多约 `480ms` 读取 `receivedApplicationContext`，若蓝牙传输更慢则由随后的 `didReceiveApplicationContext` 回调自动升级刷新，需真机观察弱信号下的体感延迟。
3. **真机签名与 App Group 容器权限**：确认开发者账号下 `group.com.sshmon.ios` 与 `group.com.sshmon.watch` 描述文件在真机安装后小组件能直接读取共享容器快照。

---

## 5. 给用户的真机测试步骤

1. **安装与自动嵌入部署**
   - 在 Xcode 打开 `SSHMon.xcodeproj`，顶部 Scheme 选择 **`SSHMonIOS`**，目标设备选择你的 **iPhone 真机**，点击 **Run (`⌘R`)**。
   - 等待 iPhone 端启动，并在 Apple Watch 上确认自动安装好 **SSH Mon** 手表应用（如未自动安装，可在 iPhone「Watch」App 底部点击安装）。
2. **核验双端连接诊断（P0）**
   - 在 iPhone 打开「设置 → Apple Watch 同步」，滑到底部查看「连接诊断」：`activationState = 已激活`、`isPaired = 是`、`isWatchAppInstalled = 是`；点击「复制全部诊断文本」验证可复制完整报告。
   - 在手表打开右上角「跨端同步状态」，滑到底部查看「连接诊断」：确认 **手机应用已装 = 是**、**实时可达 = 是**（两台设备均在前台时），且 `本端包名` 为 `<iOS包名>.watchkitapp`、`配对包名` 与 iPhone `Bundle ID` 完全一致。
3. **测试登录秒级同步与主动拉取（P1）**
   - 在 iPhone「设置 → 登录 / 注册组网账号」完成登录（或添加一台本地 SSH 主机）。
   - 观察手表端 10 秒内自动出现主机列表；下拉列表或点击「立即同步」，顶部通道状态应显示 **「iPhone 蓝牙同步」**，且无 `WCErrorCodePayloadTooLarge (7011)` 报错。
4. **测试离线云端 L2 自动回退（P1）**
   - 在 iPhone「设置 → 蓝牙」中彻底关闭蓝牙（保持手表连接 Wi-Fi 或蜂窝网络）。
   - 在手表端下拉刷新或点击「立即同步」，确认自动切换显示 **「云端多机聚合」** 且主机数据正常刷新。
5. **测试断开恢复与退出清空（P1）**
   - 恢复手机蓝牙；在手表「跨端同步状态」点击「断开并清除手表缓存」，确认手表回到初始引导页且旧上下文不会静默重灌；随后在 iPhone 点击「立即推送至手表」，确认手表凭借更新的 `syncedAt` 自动恢复配对。
   - 在 iPhone「设置 → 当前组网账号」点击「退出登录」，确认手表端自动清空主机列表与令牌。
6. **测试 iOS 导航、全屏终端与无障碍大字号（P2 / P3）**
   - 在 iPhone 依次切换 4 个 Tab，向下滚动验证原生大标题折叠，在「服务器」页下拉呼出系统搜索框过滤主机，右滑主机卡体验「终端」「更多」操作。
   - 点击任意主机进入详情页 → 点击主按钮 **「打开终端」** 弹出全屏终端 → 再点右上角 `+` 新建第二个会话 → **左右滑动**切换两个终端会话（验证无闪烁、屏显与光标保留）→ **双指捏合**缩放字号并重开终端验证字号已持久化 → 测试键盘上方工具栏（`Esc`、`Tab`、`Ctrl` 粘滞、方向键、`| ~ / -`、`粘贴`）及横屏显示 → 点击左上角 `×` 关闭终端，确认直接回到刚才的主机详情页且底部 TabBar 正常。
   - 在系统「设置 → 辅助功能 → 显示与文字大小 → 更大字体」将字号拉到最大，返回 SSH Mon 检查各页面卡片与读数无截断溢出。
