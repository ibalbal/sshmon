# ACC-00-H · 交付结果报告（ACC 远程访问 SwiftUI 原型、流程规格与 HIG 自查）

- **卡片**：`ACC-00-H`（M0 原型与设计定稿）
- **基线提交**：`c6db4e22`
- **规格依据**：`docs/refactor/cards/ACC-00-interface.md`（§2.1、§2.2、§2.4、§2.7、§2.8、§3.5、§4.1、§4.2、§4.4、§5.3、§6.1）、`docs/refactor/design/mesh-membership.md`（D1–D17）、`docs/refactor/PLAN.md`（§5.2 / §5.3）、`.agents/skills/apple-design/SKILL.md`

---

## 1. 做了什么

### 1.1 SwiftUI 原型代码（纯假数据 + 单调活时钟/单终态权威/模拟回执，零未接线生产 hook，全部文件 ≤ 500 行）
因 `SSHMon.xcodeproj` 使用 Xcode 16 Buildable Folders（`App/macOS` 同步编译至 `SSHMonApp` 并由 `SSHMonAppTests` 测试，`App/iOS` 独立同步至 `SSHMonIOS` 且无独立 `SSHMonIOSTests` 目标），全部 6 个界面的 macOS 与 iPhone 平台样式统一以单一真相实现于 `App/macOS/RemoteAccess/Prototypes/`：

- `App/macOS/RemoteAccess/Prototypes/RemoteAccessPrototypeTokens.swift`（451 行）：`RemoteAccessPlatformStyle`（macOS `28pt` / iPhone `44pt`）、精确 `RemoteAccessRGBA` 语义调色板（含实色 `#0A6B47` `safeMintFill`，实测 `6.54:1`）、忠实 Apple HIG `RemoteAccessTypographySpec`（iPhone Large `17pt` Body / `11pt` Caption2，AX2 `33pt` Body / `30pt` Subheadline / `27pt` Footnote）、按字号等比扩展的 `iconColumnWidth`（`ceil(pt * 1.75)` → iOS AX2 下 `53pt`），以及零副作用的 `RemoteAccessLayoutFramesPreferenceKey`（用于实测控件渲染布局帧高度、图文间距与滚动后边界）。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessPrototypeModels.swift`（487 行）：纯结构化模型，含 `RemoteAccessConfirmationRequest.requiredPrivacyDisclosures`、`RemoteAccessResourceScope`（分离 `forwardedPorts` 与 `RemoteAccessLANRule`）、`RemoteAccessWorkOwnership`、正交 `RemoteAccessRevocationScope` / `RemoteAccessRevocationReceipt`（不可变 `leaseExpiresAt`）、完整未截断 64 位 SHA-256 指纹与结构化 `RemoteAccessRetainedLocalWorkNote`、以及支撑真实交互列表与抽屉的 `RemoteAccessDeviceRosterEntry`、`RemoteAccessAuditLogEntry`、`RemoteAccessLocalPolicyEntry`。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessPrototypeStateMachines.swift`（493 行）：严格分离的 macOS 宿主单模态队列 `RemoteAccessConfirmationQueueState` 与 iPhone 客户端单请求等待态 `RemoteAccessClientPendingRequestState`（经 `RemoteAccessConfirmationBus` 由宿主独占单 `requestID` 终态裁决权，消除取消与超时双终态分叉）；Surface 2 持有动态 `selectedDevice`、`requestToken` 与异步 `performRetry` 取消/错误（含独立 `CancellationError`）恢复；Surface 4 经同步 `responder.serverPlanVersionForSubmission` 驱动预检→`409 impactChanged`→刷新→退役/取消闭环；Surface 5 管理本机互斥监控引导；Surface 6 经异步 `performDisconnect` 驱动非乐观断开、失败保留与错误恢复（`tapDisconnectAll()` 返回按 `accessID` 索引的任务字典，零测试专用手动回执后门，零 `try?` 吞错）。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessPrototypeCopy.swift`（446 行）：完整 `zh-Hans` / `en` 双语格式化层（含 Surface 2 `connectedToHost*`、4 组撤销说明、按移除阶段动态生成标题/影响时态/409 后取消说明、`retainedLocalWorkNote`、英文 D15 含 `"Allow Once"` 与 `"offline alerts"`）与 §4.4 全部 5 条冻结隐私披露。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessConfirmationModalView.swift`（282 行）+ `RemoteAccessConfirmationScopeCard.swift`（332 行）：**界面 1 · 60 秒远程访问确认弹窗**（Mac 宿主单模态队列）与 iPhone 客户端单请求等待页，共用由 `request.requiredPrivacyDisclosures` 派生的 `RemoteAccessConfirmationDisclosuresStack`（Mac 与 iPhone 两端在请求 `terminal.operate` 时均强制呈现 D10 披露）与 `53pt` AX2 图标列。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessRejectionAndRevocationViews.swift`（438 行）：**界面 2 · `interactionUnavailable` 即时拒绝页**（异步重试完成、过期令牌丢弃、真实可交互「我的设备」列表与按目标设备/路径派生的已连入页）与 **界面 3 · 共享撤销两态反馈**（监听 `clock.now` 真实递减不可变 `leaseExpiresAt`，到期不伪装为设备确认 + 正交撤销范围 + D17 Relay-Only 与 §4.4 #1/#2/#5）。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessDeviceRemovalView.swift`（395 行）：**界面 4 · 移除设备不可变影响确认**（同步预检提交命中 `409 impactChanged` → `⌘R` 刷新清空旧勾选 → 提交退役；标题/影响清单/取消说明随阶段切换；由 `target.retainedLocalWorkNote` 驱动本机工作保留安心卡；破坏性按钮无默认 Return）。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessMetricsOnboardingView.swift`（267 行）：**界面 5 · 首次登录实时监控静默引导**（D3 默认关一键开启、D15 虚线隔离云端快照默认关、选择后进入互斥终态）与 iPhone 伴生未开启说明。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessMenuBarRosterView.swift`（430 行）：**界面 6 · 菜单栏活跃远程访问常驻指示与在线名单浮层**（`minHeight: 28pt` 可点击菜单栏绿胶囊切换浮层开关、0 连接隐藏指示器、异步非乐观 `tapDisconnect`/`tapDisconnectAll` 与失败保留、结构化「本机远程访问记录」与「本机远程访问策略」抽屉、§4.4 #1 披露，与静态示意背景中的 `NetdNoticeCallout` 严格正交）。
- `App/macOS/RemoteAccess/Prototypes/RemoteAccessPrototypeGallery.swift`（370 行）：单调活时钟 `RemoteAccessPrototypeClockSource`（`ContinuousClock` 或可注入单调经过时间源，`sampleNow()` 独立重采真实经过时间）、`RemoteAccessPrototypeResponder`、统一 `RemoteAccessPrototypeSceneController` 与 `RemoteAccessPrototypeRoot`（iPhone 固定 `393 × 852` 视口 + `ScrollView`）。

### 1.2 流程规格、HIG 五维自查与确定性测试
- `docs/refactor/design/remote-access/FLOW.md`
- `docs/refactor/design/remote-access/apple-design-review.md`（14 篇 HIG 引用、全表面直接落底与多层叠底对比度表、真实 `393 × 852` `NSScrollView` 滚动与实测控件帧/图标余量记录，结论 **Excellent · Critical = 0, High = 0**）
- `App/Tests/SSHMonAppTests/RemoteAccessPrototypeTests.swift`（447 行）+ `App/Tests/SSHMonAppTests/RemoteAccessPrototypeTests+VisualAudit.swift`（292 行）：8 项确定性测试，覆盖单调 `.live()` 无定时器滴答超时拒收、按采样计数防双采样竞态的宿主单终态裁决、预检→409→取消/刷新→退役、4 组撤销范围×回执组合中英文校验与视图渲染、按请求键且有界等待的 `KeyedAsyncTestGate`（`.stillUnavailable` 业务失败、非取消错误及独立 `CancellationError` 恢复、陈旧令牌忽略、动态设备选择、按 `accessID` 乱序 `tapDisconnectAll()` 部分失败与重试）、`metricsOnboarding` 与 `toggleDrawer` 完整状态断言、`RemoteAccessPrototypeCopy(locale: .en)` 全量输出零 CJK 与全部 5 条 §4.4 完整双语期望值精确断言、直接落底与多层合成 WCAG AA 对比度、HIG 字号基准、全部 9 个能力 SF Symbol 实测 AX2 余量、经 `RemoteAccessLayoutFramesPreferenceKey` 实测渲染后的菜单栏药丸（`>= 28pt`）/ iPhone 取消按钮（`>= 44pt`）布局帧高度与 AX2 图文间距（`>= 7.5pt`）、真实 `393 × 852` `NSScrollView` 滚动验证底部取消按钮初始完全位于视口外（`minY >= 852pt`）并在滚动后完整落入可见视口（`visibleViewportRect.contains(postScrollCancel)`）、独立 D10 披露栈与下区像素断言，以及 64 张分辨率无关 PNG 导出。

---

## 2. 删了什么

无（本卡为 M0 纯增量原型与设计交付卡，未修改或删除任何现有生产文件与既有 M0 契约文档）。

---

## 3. 已执行验证命令与输出摘要（仅声明实测范围）

### 3.1 原型单测与 64 张分辨率无关 PNG 导出
由统筹于本工作区以隔离宿主（`AIRTTY_MAC_BUNDLE_ID=com.airtty.isolation-host`、`TEST_RUNNER_AIRTTY_REMOTE_ACCESS_PROTOTYPES=.../docs/refactor/design/remote-access`）执行 `xcodebuild ... -only-testing:SSHMonAppTests/RemoteAccessPrototypeTests test`，**8/8 通过（`TEST SUCCEEDED`，17.92s），64 张 PNG 全量校验与导出**：
- `testAsyncResponderRetryErrorsStaleCancelDevicesAndDisconnectAll` — PASS（0.076s；含 50ms 挂起任务超时回归校验）
- `testDeviceRemovalControllerPreflight409CancelAndRefreshLifecycle` — PASS（0.001s）
- `testExhaustiveEnglishCopyParityAndAllFivePrivacyDisclosures` — PASS（0.002s）
- `testExportRemoteAccessSnapshotsAndVisualInvariants` — PASS（17.303s；64 张 PNG 导出 + macOS/iPhone 全 8 场景双语渲染差异 + 菜单栏顶部 30px 像素断言 + 独立 D10 披露栈与下区像素断言 + 真实 `393 × 852` `NSScrollView` 滚动验证完整取消按钮自 `minY >= 852` 完整落入 `0...852` 可见视口 + 实测 AX2 图文间距）
- `testFullWCAGAAContrastHitTargetsAndAX2IconClearance` — PASS（0.481s；直接落底与多层对比度 `4.82:1 – 17.66:1`、HIG 字号基准、全部 9 个能力 SF Symbol 实测 AX2 余量 `>= 4pt`、实测菜单栏药丸 `>= 28pt` 与 iPhone 取消按钮 `>= 44pt` 渲染布局帧高度）
- `testLiveMonotonicClockAndBidirectionalConfirmationBridge` — PASS（0.001s）
- `testShareRevocationClockAllFourCombinationsAndViewRender` — PASS（0.054s）
- `testStructuredResourceTargetsAndWorkOwnershipConsequences` — PASS（0.001s）

### 3.2 静态门禁脚本
- `./scripts/check-unwired-hooks.sh`：PASS（0 新增未接线可选闭包）
- `./scripts/check-apple-standards.sh`：PASS（0 failures，新增 Swift 文件全部 ≤ 493 行，0 `ObservableObject`，0 `139.224.*.*`）
- `./scripts/check-data-isolation.sh`：PASS

---

## 4. 证据路径

- 流程与操作说明：`docs/refactor/design/remote-access/FLOW.md`
- Apple HIG 五维审查报告：`docs/refactor/design/remote-access/apple-design-review.md`（Critical = 0, High = 0）
- 64 张确定性快照：`docs/refactor/design/remote-access/{macos,iphone}-{confirmation-own,confirmation-guest,interaction-unavailable,share-revocation,device-removal,device-removal-changed,metrics-onboarding,menubar-roster}-{light-default,dark-default,light-large,dark-large}.png`

---

## 5. 未验证项与未完成项（如实记录）

- **全量双轨验收门禁（`./scripts/test-all.sh` `--track direct` 与 `--track mas` `summary.txt`）**：本卡为 M0 纯原型设计卡，未运行全仓 Go + Swift packages + 完整 App/iOS 双轨门禁（仅执行上述 `RemoteAccessPrototypeTests` 与全部静态检查脚本）。
- **待正式接线阶段验证（`ACC-01-H` / M4 / M5）**：真实 iOS 模拟器/真机触摸滚动与指针/触摸命中测试、全局菜单栏 `⇧⌘R` 入口、60s 倒计时 VoiceOver 分阶段播报（打开 / 15s / 超时）及原生 AppKit 悬停高亮与焦点环。
- **待用户审批（`PLAN.md §5.3` / `ACC-00-interface.md §6.1`）**：原型与流程文档尚待审查收口与用户最终审批，审批通过前不接入生产后端或修改现网界面。
