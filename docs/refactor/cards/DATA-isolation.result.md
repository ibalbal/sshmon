# DATA-isolation · 已实现，待审查

卡片要求文件与偏好从同一根构造，测试默认在内存中运行。  
保留 AirTTYDataPaths 的路径与 socket 规则，由 AirTTYDataRoot 组合路径、落盘策略和偏好。  
覆盖目录使用根内原子写的 preferences.plist。命名 UserDefaults suite 仍由系统选择落盘位置，根内 plist 可以随目录一起删除。  
代价是维护一个很小的偏好接口。覆盖目录按单进程使用，生产默认域仍使用系统偏好，原有键名、文件名及 iOS 沙箱路径保持不变。

## 实现与边界

- 入口在 `SSHMonShared/AirTTYDataRoot.swift:10–48`。生产进程只构造一次，覆盖根优先，XCTest 进程和普通测试模型均使用内存偏好。每个默认 AppModel 都拥有独立的内存数据，模拟重启需显式复用同一份偏好。App 启动在 XCTest 早退前解析根。缺根、相对路径、socket 超长或测试根不在临时目录下都拒绝启动。测试根限定为 test-all 使用的 /tmp 子目录，兼容 /private/tmp。
- macOS 的 `ApplicationDelegate.swift:187–227` 把生产根交给 AppModel 与守护进程控制器。AppModel 同时负责组装外观、面板、监控、工作台、SFTP、终端、通知和休眠偏好。内存模型的 Bot 存在 Store 内，历史用 SQLite 的 `:memory:`，快照保留在监控服务内存中，diff 用内存后端，工作树无磁盘信任写入。生产与覆盖根的数据库打开失败仍上报。只有生产根可以解析 App Group。显式快照导出目录继续支持。
- SSHMonKit 的身份查询仅访问 AppModel 发布的配置，签名时传入已有服务器元数据快照，监控脚本从注入的偏好读取策略。语言、外观、命令面板和跨连接发布序号保留原进程级所有者，用统一根组装。没有新增跨模型的可变注册表。
- iOS 的 `MobileAppModel.swift:70–151` 将同一根传给业务 Store。原有 Application Support 同级目录保留，覆盖和内存模型将它们收在各自根内。终端片段和同步服务共用同一份片段数据。预览、Demo 和内置验证使用隔离模型。Widget、历史、配置、终端布局、检查点、Diff、端口规则、审批和 Mesh 目录均已迁移。需要文件系统的组件使用隔离路径。
- `scripts/test-all.sh:102,161,218–233,271,291` 接入静态检查，Swift 包和宿主都注入临时根与 TMPDIR。宿主另用独立 bundle id 与 CFFIXED_USER_HOME，防止框架自己写入正式偏好域。检查也覆盖宿主测试、包测试、夹具和基准。
- 未清理或迁移真实用户数据。未读取凭据、正式数据库、JSON 或偏好值。宿主回归对真实路径仅取修改时间，对偏好域仅取键名，不打印键名。没有运行 Git、全量门禁或下载工具链，没有改系统网络配置。

## 删除与替换

- 删除 `WorkbenchBotPersistence.defaultURL()`、`AppModel.customDefaults` 初始化参数、`defaultWorkspaceDatabaseURL`、`ephemeralAppearanceSuiteName`、`SSHTerminalAppearance.makeEphemeralDemoStore/discardEphemeralDemoStore`。移除懒加载数据库上的 Demo 标志，由 AppModel 直接选择后端。
- 删除 `SSHIdentityRegistry.hasExplicitSnapshot` 及未命中后回读偏好的路径。删除 RemoteCollectorScript 的无参 basic、slow 和 preferDarwinNetd 属性。去掉 TerminalSnippetStore.shared、MobileSnippetSyncService.shared、无参 syncToolbarSnippets()。
- 删除 `MobileSecureJSONFile.applicationSupportDirectory(named:)`、`FleetConfigurationStore.defaultConfigDirectory()`、`MobileBridgeClient.defaultStateDirectoryURL()`、`MobileTerminalTrustContext.defaultCheckpointDirectoryURL()`、`TerminalWorkspaceLayoutStore.defaultDirectoryURL()` 和 `MobileDiffCommentBackend.defaultJSONFile(workspaceID:)`。
- 去掉各 Store、会话、运行选项及偏好读写函数隐含的默认 URL、默认系统偏好和 suite 创建失败回退。LocalPTY、SFTP、HostState、终端 shell 集成、外观、片段、Bot、编排、休眠与 Mesh 调用方均显式传参。实际零命中命令见 [removed.log](../phase-2-evidence/data-isolation/removed.log)。

```sh
rg -n 'defaultURL\(|\.current\(\)\.file|UserDefaults\.standard|UserDefaults\(suiteName:|\.applicationSupportDirectory\b|\bcustomDefaults:|makeEphemeralDemoStore|discardEphemeralDemoStore|ephemeralAppearanceSuiteName|defaultCheckpointDirectoryURL|defaultStateDirectoryURL|defaultConfigDirectory|defaultWorkspaceDatabaseURL|TerminalWorkspaceLayoutStore\.defaultDirectoryURL|TerminalSnippetStore.shared|MobileSnippetSyncService.shared|\.defaultJSONFile\(|hasExplicitSnapshot|\b(defaults|storage): (AirTTYPreferences|UserDefaults)\?? = \.standard' App Packages/SSHMonKit -g '*.swift'
```

## 保留的 .standard

只有 `AirTTYDataRoot.swift:18` 引用系统偏好。仅在非 XCTest 且没有 AIRTTY_DATA_ROOT 时打开原域，保证现有用户设置延续。系统语言与双击标题栏行为通过 `CFPreferencesCopyValue` 仅读全局域的 AppleLanguages、AppleActionOnDoubleClick。

[standard.log](../phase-2-evidence/data-isolation/standard.log) 列出每一处文件与行号。其余 37 处均属以下类型，与偏好无关。

| 类型 | 位置与保留理由 |
| --- | --- |
| AuthDetail | AirTTYConnectionPromptFixtures 23、62、146，AirTTYConnectionPromptPrototype 350。原型的默认认证详情样式 |
| MotionPolicy | MobileMotion 17–21，MobileTransportSupport 234，HostSnapshotCatalogTests 261–263。标准动效模式与断言 |
| PixelSpriteGridSize | CoralAndAmber、GoldAndRose、MintAndCobalt 各 12、180，VioletAndCyan 12、181，PixelSpriteDefinition 21、52，PixelSpriteKitTests 12、14。默认像素网格及断言 |
| TerminalSessionPlugins | TerminalSessionCore 108、142，TerminalCheckpointClosureGroupBTests 90、TerminalPluginTests 18、TerminalProgressChainTests 144、TerminalSemanticSnapshotTests 14、TerminalSessionB1bTests 32、TerminalSessionBaselineTests 32、TerminalSessionCoreTests 12、TerminalSessionRework1Tests 84、100、459。默认插件组合及回归验证 |

## 行为对照

按工作区修改前的源码核对，未查询版本库。没有删除用户功能。下表区分已执行的用例与仅编译的路径。

| 原行为 | 新位置 | 验证 |
| --- | --- | --- |
| 生产目录、长路径 socket 回退、覆盖根及缺根拒绝 | AirTTYDataPaths.swift:91–125，AirTTYDataRoot.swift:10 | AirTTYDataPathsTests、AirTTYProcessKindTests、AirTTYDataRootTests |
| Bot 创建、工作台快捷键、置顶偏好与会话归属 | AppModel+WorkbenchBots.swift:13，WorkbenchState.swift:325–359 | AirTTYDataIsolationTests、WorkbenchV3RedesignTests 的 CommandK 用例 |
| 历史重开、快照缓存、App Group 共享、工作台批注与信任持久化 | MonitoringServices.swift:79–97，PersistenceBackend.swift:19–48，HistoryStore.swift:41、79，WorkbenchM3Wiring.swift:53–74、128 | PersistenceTests 的历史重开、HostStateTelemetryHistoryTests、M3DiffAndSourceControlSecurityTests 的持久化失败与重试。真实共享容器与信任写入未运行 |
| 外观切换、面板继承、终端外观和缩放、鼠标与粘贴偏好、Demo 隔离 | AppAppearanceStore.swift:51–70，AppModel+PanelsAndAppearance.swift:281–319，SSHTerminalSession.swift:170–183，LocalPTYSession.swift:61、452 | TerminalAppearanceStoreTests、TerminalAppearanceStoreMigrationTests、PanelPreferencesStoreTests、TerminalCoreEmulationTests、AppleStandardsRemediationTests |
| SFTP 隐藏文件与跟随目录的保存、重建时读取 | SSHSFTPSession.swift:39、49、166、205–206 | AirTTYDataIsolationTests 两次建模并核验偏好 |
| 监控策略、观察开关、通知、休眠 | RemoteCollectorScript.swift:6，HostState.swift:56，RuntimeOptions.swift:54，IdleSleepAssertionController.swift:93 | AirTTYSSHCoordinatorTests、ObservationAndActivitySnapshotTests、MacDaemonLifecycleTests。系统通知未触发 |
| 片段、命令面板、自治与编排设置 | TerminalSnippetStore.swift:177，TerminalCommandPaletteController.swift:25，AutonomyDefaultsStore.swift:63，WorkbenchM3Wiring.swift:165 | TerminalSnippetStoreTests。设置页面仅编译 |
| 身份、外部签名候选、序号重启续接 | SSHIdentityProfile.swift:175–193，AirTTYExternalSignMac.swift:10、136，AirTTYPublicationSequence.swift:7 | P209RetireTests 的序号重启用例。真实身份与签名未运行 |
| 语言切换、标题栏双击和侧栏详情位置 | AppLanguageStore.swift:13、55，L10n.swift:48、97，WorkbenchTopBar.swift:18，MultiHostStripController.swift:113、336 | App 编译与外观回归。未逐项做系统交互 |
| iOS 原有外观、最近主机、配置和历史、Widget、片段、布局、批注、审批、转发、Mesh | MobileAppModel.swift:70–151，FleetStore.swift:123–143，MobileAppGroupCache.swift:25，MobileDiffReviewStore.swift:17，MobileBridgeClient.swift:53 | SSHMonIOS Debug 模拟器目标及内置验证代码编译通过，未运行模拟器用例 |

## RED → GREEN 与证据

[命令和验证脚本](../phase-2-evidence/data-isolation/commands.log) 包含筛选条件、环境、Xcode 参数和构建脚本替换细节。证据目录为 `docs/refactor/phase-2-evidence/data-isolation/`，仅保存必要输出摘要。

- 先在 App/DataIsolationNegativeProbe.swift 故意加入 `UserDefaults.standard`。运行 `bash scripts/check-data-isolation.sh` 退出 1，见 static-red.log。新根测试在旧实现上编译失败，见 kit-red.log。为避免再次污染，未在旧宿主上执行真实写入回归。
- 迁移期间发现内存数字桥接及重启测试错误地新建第二个偏好实例，见 kit-migration.log。改为保留 Foundation 数字语义，并让同一重启夹具复用原存储，保留原断言。最终再同时加入两种违规，均被拦截，见 static-probe.log。移除探针后 static-green.log 为 PASS。
- `swift test --filter …` 运行 SSHMonKit 47 个用例，0 失败。共享层 13、SSHMac 2、持久化 1、Core 31。见 kit-green.log。
- `xcodebuild … test -only-testing:…` 运行 macOS 宿主 21 个用例，0 失败。新用例 AirTTYDataIsolationTests.swift:37 在非 Demo 模型中创建 Bot、修改外观、打开两项 SFTP 偏好，关停后再建模型检查隔离。真实目录、Bot 文件、两个 SQLite 及 WAL、Snapshots 和正式偏好文件的修改时间与偏好键集合未变。见 app-green.log。
- `xcodebuild … -scheme SSHMonIOS -configuration Debug -destination 'generic/platform=iOS Simulator' build` 仅编译受影响的 iOS 目标及内置测试，见 ios-compile.log。没有新建设备或启动模拟器。
- `bash scripts/check-go-file-size.sh` PASS，394 个文件、69 个既有例外。Apple 的 Swift 行数检查通过，App 最大 497 行、SSHMonKit 最大 500 行。`bash scripts/check-unwired-hooks.sh` PASS，扫描 772 个文件，135 处里 123 已接线、12 个既有白名单。见 file-size.log、unwired.log。
- `bash .build/standards.sh` 通过，28 条建议级行数警告。原 check-apple-standards.sh 第 6 步调用 Git，按用户限制在验证副本中替换为 rg 扫描工作区指定源码和文档，命中 0，不能声称核验了 Git 跟踪文件集合。其余步骤不变，见 apple-standards.log。Xcode 构建也在本地验证副本中禁用了 go-env.sh 的 Git 探测，直接指定已有离线模块缓存。

## 自查、锁与未完成项

1. 所有权。无关联对象、动态替换、反射、全局可变缓存或注册表。process 是启动时唯一的不可变根引用。原有跨进程生命周期内共享的服务从该根取依赖。未给单个测试设置生产特例。
2. 豁免。未加白名单、临时功能开关、重入标志或测试专用 Store 分支。根解析沿用卡片要求的 XCTest 守卫，测试目录再校验临时路径。内存路径由存储所有者选择。
3. 对账与回退。没有新增 didSet 对账、状态副本或失败后退回真实目录的路径。保留已有的值变更持久化。组合层可接受显式检查点与布局测试夹具，缺省时由同一个根组装。可选磁盘路径表达内存模式。
4. 错误。新增偏好文件加载损坏或写入失败会显式停止，避免在错误目录重建。未新增 try? 或空 catch。回归只把文件确实不存在视为无时间戳。没有靠延时、yield 或放宽断言通过测试。
5. 锁。SSHIdentityProfile.swift:165–193 的 makeRestorer 捕获和恢复字典，replaceAll、upsert、reset、profile 只在锁内替换、更新、清空或查询字典。没有新增锁。偏好实例通过私有串行队列管理隔离字典和本地 plist 顺序，系统偏好直接委托 Foundation。未修改发布序号原有锁体。没有新增 UI、渲染或确认动作。
6. MAC-parity 重叠。必须改 `App/macOS/Workbench/LocalPTYSession.swift` 的偏好类型和必填参数，涉及 40、61、452 行。WorkbenchState.swift 只改持久化参数，WorkbenchTopBar.swift 只改系统双击设置读取。相关测试含 TerminalSplitTreeMigrationTests、TerminalArchitectureUpgradeTests+PaletteAndSplits、MacTerminalParityCoverageTests、WorkbenchBrokerAndLocalPTYTests、AirTTYLocalPTYLaunchClientTests。没有修改本机分屏算法、SSHShellView 搜索或 MacTerminalSurfaceView 搜索。
7. 质询与未完成。无待扩大目录范围。按指示未运行全量门禁、未验证真实用户配置、真实 App Group、签名、凭据或 iOS 运行时。未清理历史库与工作区库。未提交，待审查。任务总表没有 DATA-isolation 条目。

## 改动文件

下列清单按工作开始时间记录工作区触及的源码、夹具和脚本，包含迁移后又简化的文件。未查询 Git。另有本结果文件及上述证据目录。

<details><summary>展开路径清单</summary>

```text
App/Shared/InProcess/AirTTYConnectionPresentation.swift
App/Shared/iOS/MobileAppGroupCache.swift
App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift
App/Tests/SSHMonAppTests/AirTTYDataIsolationTests.swift
App/Tests/SSHMonAppTests/AirTTYLocalPTYLaunchClientTests.swift
App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift
App/Tests/SSHMonAppTests/AirTTYNetdSingleInstanceTests.swift
App/Tests/SSHMonAppTests/AirTTYRouteBadgeRenderingTests.swift
App/Tests/SSHMonAppTests/AirTTYTerminalTestSupport.swift
App/Tests/SSHMonAppTests/AirTTYWorkbenchPromptScreenshotTests.swift
App/Tests/SSHMonAppTests/AppleStandardsRemediationTests.swift
App/Tests/SSHMonAppTests/AutonomySettingsTests.swift
App/Tests/SSHMonAppTests/BilingualAndMeshIntegrationTests.swift
App/Tests/SSHMonAppTests/BotDomainAndPersistenceTests.swift
App/Tests/SSHMonAppTests/HostStateTelemetryHistoryTests.swift
App/Tests/SSHMonAppTests/HybridSSHEngineAndOperationsTests.swift
App/Tests/SSHMonAppTests/M2SFTPFilesAndPortForwardTests.swift
App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests.swift
App/Tests/SSHMonAppTests/M3DiffAndSourceControlSecurityTests.swift
App/Tests/SSHMonAppTests/M4OrchestrationAndDesignTests.swift
App/Tests/SSHMonAppTests/MacAppStoreSandboxComplianceTests.swift
App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift
App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift
App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift
App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+RunModes.swift
App/Tests/SSHMonAppTests/MacDaemonLifecycleTests.swift
App/Tests/SSHMonAppTests/MacOSAuthAndTwoFactorUXTests.swift
App/Tests/SSHMonAppTests/MacOSOptimizationRegressionTests+SettingsAndMenu.swift
App/Tests/SSHMonAppTests/MacOSOptimizationRegressionTests.swift
App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift
App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift
App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests+Layout.swift
App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests.swift
App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests+StageMatrix.swift
App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift
App/Tests/SSHMonAppTests/MacSessionDirectoryReviewTests.swift
App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift
App/Tests/SSHMonAppTests/MacSingleAuthMultiplexingTests.swift
App/Tests/SSHMonAppTests/MacTerminalInputTestSupport+Fixtures.swift
App/Tests/SSHMonAppTests/MacTerminalP205CDScreenshotTests.swift
App/Tests/SSHMonAppTests/MacTerminalParityCoverageTests.swift
App/Tests/SSHMonAppTests/MeshAppTests+PeerDirect.swift
App/Tests/SSHMonAppTests/MeshAppTests+PlanASync.swift
App/Tests/SSHMonAppTests/MeshAppTests.swift
App/Tests/SSHMonAppTests/MeshHostSSHAppTests+MonitoringAndUpgrade.swift
App/Tests/SSHMonAppTests/MeshHostSSHAppTests.swift
App/Tests/SSHMonAppTests/MeshNodeManagementAppTests.swift
App/Tests/SSHMonAppTests/MonitorDockStalePolishTests.swift
App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift
App/Tests/SSHMonAppTests/P209Closure1AppTests.swift
App/Tests/SSHMonAppTests/P209MacMaterialWriteTests.swift
App/Tests/SSHMonAppTests/P209PullMacTests.swift
App/Tests/SSHMonAppTests/P209R2MacCallerTests.swift
App/Tests/SSHMonAppTests/P209R2MacRegistryIdentityTests.swift
App/Tests/SSHMonAppTests/P209Rework1MacAuthTests.swift
App/Tests/SSHMonAppTests/P209Rework1MacCallerTests.swift
App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift
App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests.swift
App/Tests/SSHMonAppTests/SFTPStagingAndAutoReconnectTests.swift
App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift
App/Tests/SSHMonAppTests/ServerSpritePersistenceTests.swift
App/Tests/SSHMonAppTests/SettingsTokensAndSafeSaveTests.swift
App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift
App/Tests/SSHMonAppTests/TerminalAppearanceStoreMigrationTests.swift
App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests+PaletteAndSplits.swift
App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests.swift
App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift
App/Tests/SSHMonAppTests/TerminalPerformanceBaselineBench.swift
App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests.swift
App/Tests/SSHMonAppTests/TerminalWorkspacePresentationTests.swift
App/Tests/SSHMonAppTests/TestSupport/AirTTYNetdLifecycleTestSupport.swift
App/Tests/SSHMonAppTests/WorkbenchBrokerAndLocalPTYTests.swift
App/Tests/SSHMonAppTests/WorkbenchShellTests.swift
App/Tests/SSHMonAppTests/WorkbenchV31BotConversationTests.swift
App/Tests/SSHMonAppTests/WorkbenchV3RedesignTests.swift
App/Tests/SSHMonAppTests/WorkbenchWave2RedesignTests.swift
App/Widgets/iOS/Timeline/IOSWidgetCatalogLoader.swift
App/iOS/Alerts/AlertsInboxView.swift
App/iOS/Cockpit/ApprovalDecisionSigner.swift
App/iOS/Cockpit/CockpitApprovalDetailSheet.swift
App/iOS/Cockpit/CockpitAutopilotDiffSheet.swift
App/iOS/Cockpit/CockpitInboxStore.swift
App/iOS/Cockpit/DeviceNodeIdentityLoader.swift
App/iOS/Cockpit/MobileAppModel+Cockpit.swift
App/iOS/Cockpit/MobileSnippetAccountJournal.swift
App/iOS/Cockpit/MobileSnippetSyncButton.swift
App/iOS/Cockpit/MobileSnippetSyncService.swift
App/iOS/Cockpit/TerminalSplitCompanionPanes.swift
App/iOS/Diff/MobileDiffReviewStore.swift
App/iOS/Diff/MobileSecureJSONFile.swift
App/iOS/Ecosystem/MobileEcosystemStore+Governance.swift
App/iOS/Ecosystem/MobileEcosystemStore.swift
App/iOS/Fleet/FleetHostDetailView.swift
App/iOS/Fleet/HostDetail/FleetHostDetailView+Previews.swift
App/iOS/Fleet/List/FleetListView+Previews.swift
App/iOS/MobileAppModel.swift
App/iOS/MobileBridgeClient.swift
App/iOS/MobileSettingsView.swift
App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift
App/iOS/Orchestration/CockpitAIOpsDetailSheet.swift
App/iOS/Orchestration/CockpitDecisionGateCard.swift
App/iOS/Orchestration/CockpitOrchestrationStore+ScoringAndAIOps.swift
App/iOS/Orchestration/CockpitOrchestrationStore.swift
App/iOS/Orchestration/MobileServerAPIClient+Gates.swift
App/iOS/PortForward/MobilePortForwardSheet+Operations.swift
App/iOS/PortForward/MobilePortForwardSheet.swift
App/iOS/SSHMonIOSApp.swift
App/iOS/Settings/MobileSettingsAutoApprovalCard.swift
App/iOS/Settings/MobileSettingsPreviews.swift
App/iOS/Stores/AlertStore.swift
App/iOS/Stores/FleetConfigurationStore.swift
App/iOS/Stores/FleetStore.swift
App/iOS/Stores/TerminalStore+Appearance.swift
App/iOS/Stores/TerminalStore.swift
App/iOS/Terminal/MobileFullScreenTerminalView.swift
App/iOS/Terminal/MobileTerminalTrustAndHosting.swift
App/iOS/Terminal/TerminalPreviews.swift
App/iOS/Terminal/TerminalSnippetsSheet.swift
App/iOS/Terminal/TerminalWorkspaceLayoutStore.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+CockpitSecurityTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+CockpitTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+DiffAndSyncTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+DirectoryTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+EcosystemTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+M3ReviewRegressions.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+OrchestrationTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+ProtocolTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+Rework1Tests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift
App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift
App/iOS/Testing/MobileTerminalSessionControllerTests+Flows.swift
App/iOS/Testing/MobileTerminalSessionControllerTests+PasteAndClipboard.swift
App/iOS/Testing/MobileTerminalSessionControllerTests.swift
App/macOS/App/AppModel+PanelsAndAppearance.swift
App/macOS/App/AppModel+WorkspaceSessions.swift
App/macOS/App/AppModel.swift
App/macOS/App/ApplicationDelegate.swift
App/macOS/App/IdleSleepAssertionController.swift
App/macOS/App/RuntimeOptions.swift
App/macOS/App/SSHMonCLIRenderer.swift
App/macOS/Fleet/ConnectionController.swift
App/macOS/Fleet/HostState.swift
App/macOS/Fleet/MonitoringServices.swift
App/macOS/Fleet/ObservationMigrationSwitch.swift
App/macOS/Fleet/PersistenceBackend.swift
App/macOS/Mesh/MeshDaemonController.swift
App/macOS/MonitorPanels/Panels/MultiHostStripController.swift
App/macOS/SFTP/Session/SSHSFTPSession.swift
App/macOS/Settings/General/AutonomyAndQuotaSettingsView.swift
App/macOS/Settings/General/AutonomyDefaultsStore.swift
App/macOS/SharedUI/Styles/AppAppearanceStore.swift
App/macOS/SharedUI/Styles/AppLanguageStore.swift
App/macOS/Snippets/SnippetMeshSyncService.swift
App/macOS/Terminal/CommandPalette/TerminalCommandPaletteController.swift
App/macOS/Terminal/Session/SSHTerminalSession+Appearance.swift
App/macOS/Terminal/Session/SSHTerminalSession+InputAndPaste.swift
App/macOS/Terminal/Session/SSHTerminalSession+SemanticLinksAndHooks.swift
App/macOS/Terminal/Session/SSHTerminalSession.swift
App/macOS/Terminal/TerminalView/SSHTerminalAppearance.swift
App/macOS/Workbench/Bots/AppModel+WorkbenchBots.swift
App/macOS/Workbench/Bots/WorkbenchBotStore.swift
App/macOS/Workbench/LocalPTYSession.swift
App/macOS/Workbench/Orchestration/OrchestrationWorkbenchStore.swift
App/macOS/Workbench/Quota/QuotaPopoverView.swift
App/macOS/Workbench/WorkbenchM3Wiring.swift
App/macOS/Workbench/WorkbenchState.swift
App/macOS/Workbench/WorkbenchTopBar.swift
Packages/SSHMonKit/Benchmarks/TerminalSessionBench/main.swift
Packages/SSHMonKit/Sources/SSHMonCore/Bot/WorkbenchBotPersistence.swift
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPublicationSequence.swift
Packages/SSHMonKit/Sources/SSHMonCore/Layout/PanelPreferencesStore.swift
Packages/SSHMonKit/Sources/SSHMonCore/Metrics/AirTTYMonitorStreamRunner.swift
Packages/SSHMonKit/Sources/SSHMonCore/Metrics/RemoteCollectorScript.swift
Packages/SSHMonKit/Sources/SSHMonCore/Models/SSHIdentityProfile.swift
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalAppearanceStore.swift
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalShellIntegration.swift
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSnippetStore.swift
Packages/SSHMonKit/Sources/SSHMonPersistence/HistoryStore.swift
Packages/SSHMonKit/Sources/SSHMonSSHMac/Credentials/AirTTYExternalSignMac.swift
Packages/SSHMonKit/Sources/SSHMonSSHMac/SSH/SSHCoordinator.swift
Packages/SSHMonKit/Sources/SSHMonShared/AirTTYDataPaths.swift
Packages/SSHMonKit/Sources/SSHMonShared/AirTTYDataRoot.swift
Packages/SSHMonKit/Sources/SSHMonShared/L10n.swift
Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/main.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/P209RetireTests.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/PanelPreferencesStoreTests.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAppearanceStoreTests.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionB1bTests.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionTestHelpers.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/TerminalSnippetStoreTests.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/AirTTYLocalPTYLaunchClientTests.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/AirTTYSSHCoordinatorTests.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/P209Rework1MacTests.swift
Packages/SSHMonKit/Tests/SSHMonSharedTests/AirTTYDataRootTests.swift
scripts/check-data-isolation.sh
scripts/test-all.sh
```

</details>

## 返工 1

本节以返工后的代码和证据为准。原卡要求从数据根注入所有存储，复审补充了钥匙串、快照和工具栏三个遗漏入口。  
Mac 端用 `MacAppStorage` 把根、外观和 SSH 材料一起交给 AppModel。默认构造只提供独立内存对象，生产组合由 ApplicationDelegate 显式选择。  
这样测试不会因漏传某个客户端而访问正式钥匙串，代价是维护一个支持公钥元数据的内存材料实现。SwiftTerm 只收初始槽位和保存闭包，不增加包依赖。  
本轮证据均在 [rework1](../phase-2-evidence/data-isolation/rework1/) 下。首轮报告中的未跑 iOS、构造签名与行号以本节为准。

### 故障、行为对照与验证

| 项目 | 最终行为与代码位置 | 覆盖 |
| --- | --- | --- |
| 门禁退出 127 | 两条轨道都缺少 rg。scripts/check-data-isolation.sh:5 起用系统 python3 -B 按完整文件扫描 App、SSHMonKit 和 SwiftTerm/Sources。拦截偏好、路径、正式服务名及其旧常量、无参材料构造和外传快照目录 | gate-red.log、static-red.log、static-probe-red.log、static-green.log |
| B1 多写 | 两台模拟器的写键追踪均显示 ios.demo.mode.v1。统一偏好后，FleetStore 在 loadLocalConfigurations 之后还原演示模式，触发 didSet，把缺省 false 写回。FleetStore.swift:24–29、127–130 改为无初值属性的首次赋值，后续用户切换仍持久化并通知 | MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift:96–138。原来的共享实例、初始化加缩放和重置零键、显式字号单键与读回断言全部保留 |
| 工具栏 | MobileTerminalSessionController.swift:221–230 提供宿主外观根的槽位和保存闭包。MobileTerminalAccessoryToolbar.swift:100、125–138 保留原键、过滤未知值、空值默认布局、编辑与重建。MobileTerminalView 移除自行构建的工具栏 | B1 在原断言完成后才调整槽位，检查重建的第三个会话读回相同顺序且写入注入的偏好 |
| Mac 材料读写与删除 | ApplicationDelegate.swift:184–211、SSHMaterialStorage.swift:10–82、AppModel.swift:148–161。交互、静默客户端在同一根下共享材料。普通测试使用新建的内存字典，专用测试显式注入替身。CredentialsStore.swift:25 强制传服务名 | AirTTYDataIsolationTests:37、MeshAppTests 的身份保存与迁移、P209MacMaterialWriteTests 13 例、P209PullMacTests 的冷启动、MacAppStoreSandboxComplianceTests 的导入、重开与删除。导入新增断言必须成功写入 1 份材料 |
| 服务名与隔离 | AirTTYDataRoot.swift:43–60 保持正式 Mac 和 iOS 服务名。隔离服务名加根路径的 Base64 标识，根相同则稳定，根不同则分开。MobileAppModel.swift:70–114 让 Auth 和 Fleet 使用同一个注入客户端。内置验证由 simctl 启动，scripts/lib/test_all_ios_suite.py:128–145 为每次启动传入单独临时根。认证验证改为在同一个内存后端跨用例比较合成哨兵，移除读取真实共享登录项的操作 | AirTTYDataRootTests 的服务名及持久覆盖根测试、两台模拟器 B1 均输出 root isolated true。其他 iOS 验证只编译 |
| 快照写入、删除及 Widget 共享 | AirTTYDataRoot.swift:46–51 只允许生产根使用 App Group，私有及覆盖根使用其下的 Snapshots，内存根没有目录。PersistenceBackend.swift:16–18、33–34、46、58 同一位置用于写删，MonitoringServices.swift:79–90 从 backend 得知是否通知 Widget。按复审裁定删除任意目录参数、对应 CLI 和指定测试目录提示 | AirTTYDataRootTests:15–41，AirTTYDataIsolationTests:58，静态检查。未访问真实 App Group |
| Mac 外观 | AppAppearanceStore.swift:50–79 独占主键和兼容条带键。读取顺序为 App、条带、面板默认外观。AppModel.swift:65–67、242 直接派生显示值，AppModel+PanelsAndAppearance.swift:282 起更新面板、窗口和终端，ApplicationDelegate.swift:125–129 将外观应用到 NSApp | AirTTYDataIsolationTests 两例、AppleStandardsRemediationTests 的独立偏好回归、TerminalAppearanceStoreMigrationTests 10 例 |
| 预览、Demo、测试 | TerminalStore+Appearance.swift:11–17 直接构造内存外观，移除不存在的 suite 失败情形。保留演示与预览各自的内存数据和原有测试入口 | iOS Debug 编译和 B1 |

### 删除与静态核对

- 删除 BrandConstants.macCredentialsKeychainService、BrandConstants.iosSecretsKeychainService，去掉 CredentialsStore 的默认服务名、SSHMaterialStorage 的默认两个客户端及 AppModel 的 sshMaterialStorage 默认构造。AppModel 现在接收 storage，移除分开的 dataRoot 和 sshMaterialStorage 参数。
- 删除 --shared-snapshot-directory、ApplicationDelegate.makeAppModel、AppModel 与 MonitoringServices 的 sharedDirectory 参数及 PersistenceBackend.init(directory:sharedDirectory:)。保留 WidgetSnapshotContract.sharedDirectory() 供正式根和 Widget 使用。
- 删除 AppModel 上可独立写入的 appAppearance 与 stripAppearance、按 defaults 身份比较的分支、重复的偏好写入，以及 AppAppearanceStore.persists。外观读写不再以对象身份选择所有者。
- 删除 IsolatedTerminalAppearanceDefaultsError、makeIsolatedDefaults(suiteName:)、makeIsolated(suiteName:)、makeSplitAppearanceStore(tag:)、NSGlobalDomain 特例及其断言。删除 MobileTerminalAccessoryToolbar.init(frame:)、无参 loadSavedSlots()、从解码器绕过注入的初始化和两处标准域读写。
- [removed.log](../phase-2-evidence/data-isolation/rework1/removed.log) 记录完整 rg 命令及零命中，包含以下核对。

```sh
rg -n -g '*.swift' 'macCredentialsKeychainService|iosSecretsKeychainService|SSHMaterialStorage\(\)|CredentialsStore\(\)|sharedDirectory:|--shared-snapshot-directory|defaults === AirTTYDataRoot\.process\.defaults|makeIsolatedDefaults|IsolatedTerminalAppearanceDefaultsError|makeIsolated\(suiteName:|makeSplitAppearanceStore|UserDefaults\.standard' App Packages/SSHMonKit/{Sources,Tests,Benchmarks} Packages/SwiftTerm/Sources
```

[standard.log](../phase-2-evidence/data-isolation/rework1/standard.log) 扩展扫描到 SwiftTerm 后仍为 38 处，排序后与首轮逐行相同。唯一偏好域引用仍是 AirTTYDataRoot.swift:18，为无覆盖的正式进程保留原用户设置。其余 37 处按本文「保留的 .standard」逐处列出的动效、认证原型、像素网格和终端插件理由保留。SwiftTerm 新增扫描范围内为零。

### RED → GREEN 与命令

1. direct 和 mas 失败摘要见 gate-red.log。先运行 `PATH=/usr/bin:/bin bash scripts/check-data-isolation.sh`，发现现有 13 处违规。再在 SwiftTerm 临时放入跨行标准域、两个正式服务名与无参材料构造，四处都命中，退出 1。删除探针后同一命令退出 0。新增根用例在旧接口编译失败，见 kit-red.log。没有在未隔离的旧 Mac 宿主里执行材料操作。
2. `swift test --disable-sandbox --disable-automatic-resolution --package-path Packages/SSHMonKit --scratch-path .build/kit --filter 'AirTTYData(Root|Paths)Tests|BrandConstantsTests|TerminalAppearanceStoreTests|AirTTYSSHCoordinatorTests'`。AIRTTY_DATA_ROOT 与 TMPDIR 指向同一新临时目录。kit-green.log 共 20 例，0 失败。
3. `xcodebuild -scheme SSHMon -destination 'platform=macOS' -parallel-testing-enabled NO test -only-testing:SSHMonAppTests/…`。app-filter.txt 列出全部筛选器，xcode-command.txt 记录构建参数、隔离宿主、临时目录与离线副本设置。app-green.log 共 30 例，0 失败。真实数据的回归比较仅用修改时间和偏好键名。
4. 依照 06D，在构建副本用 B1Runner.swift.txt 替换入口，只分派同步 B1。b1-prepare.py.txt 记录副本中注入内存钥匙串及仅打印写入键名的探针。运行 `xcodebuild -scheme SSHMonIOS -configuration Debug -destination 'generic/platform=iOS Simulator' ARCHS=arm64 build`，再用 b1-launch.py.txt 中的 simctl install 和 launch 命令。b1-red.log 两端各 1 失败，b1-green.log 修正后各 1 通过。最后 b1-isolated-green.log 验证启动器的临时根，已启动的 iPhone 16 Pro 和 iPad Pro 11 M4 各 1 通过。只有主动改字号和编辑槽位时各写 1 个键。
5. `bash scripts/check-go-file-size.sh` 通过，394 个非测试文件、69 个既有例外。`bash scripts/check-unwired-hooks.sh` 通过，135 个钩子中 123 已接线、12 个在许可表。Apple 标准按首轮无 Git 副本执行 `bash .build/standards.sh`，仅把 scripts/check-apple-standards.sh 第 292–293 行的 Git 扫描换成工作区 rg 扫描。通过，28 条建议。见 file-size.log、unwired.log、apple-standards.log。

### 自查与锁

- 所有权。未新增关联对象、全局注册表、进程单例、反射、swizzle 或扩展藏状态。MacAppStorage 只组装依赖，AppModel 只引用注入的实例。
- 特例。未加测试环境判断、进程类型判断、单场景布尔参数、重入标志或事后对账。沿用既有数据根策略，B1 修复在 FleetStore 的初始化处完成。工具栏仅在具体 UIKit 终端视图上安装，协议测试替身不持有视图。
- 未引入可选依赖回退、兼容桥、吞错、空 catch、try? 或临时游标。槽位、旧外观键和面板的回退属于已有用户行为。未加 yield、睡眠或放宽断言。未修改确认类动作。
- 新锁只有 SSHMaterialStorage.swift 中 MemoryCredentials.entries。第 49 行读对应材料，第 50 行读公钥元数据，第 56 行写入已构造的条目，第 58 行删除单项，第 60–62 行按前缀遍历并删除自身字典项。锁内没有框架、回调、观察者或外部闭包调用。未改其他锁体。

### 质询与未完成

未运行全量、双轨或其余 iOS 用例。未验证真实钥匙串、真实 App Group、签名和设备上的持久化。Apple 标准的文件枚举使用上述无 Git 替代。未操作用户历史库。netd 子进程 HOME 按裁定留给 Claude 记入 BACKLOG。未修改 MAC-parity 所列本机终端、搜索或分屏实现。Workbench 两个测试文件只迁移存储参数，iOS TerminalSplitTests 仅移除 suite 构造。没有待扩大范围的质询。

### 测试文件行数复核

Apple 标准检查未计入 App/Tests。逐个复核时发现两个既有测试文件仍超限。MeshAppTests 中两个独立模型直接使用默认内存组合。TerminalAppearanceStoreMigrationTests 保留 B1–B5，B6 的 Demo 隔离、B7 的 OSC52 类型、B8 的边界、B9 的旧键和按需截图入口移到同一 XCTestCase 的 +IsolationAndLimits.swift 第 16、104、117、185、262 行。测试名、断言与截图开关全部保留，未启动截图。变更 Swift 文件最大 499 行，见 changed-swift-lines.log。

### 返工文件

[完整路径清单](../phase-2-evidence/data-isolation/rework1/files.txt) 共 68 个源码、测试与脚本文件，另有本报告和本节链接的本地证据。

<details><summary>展开文件清单</summary>

```text
App/Shared/InProcess/AirTTYCredentials.swift
App/Tests/SSHMonAppTests/AirTTYDataIsolationTests.swift
App/Tests/SSHMonAppTests/AirTTYRouteBadgeRenderingTests.swift
App/Tests/SSHMonAppTests/AirTTYWorkbenchPromptScreenshotTests.swift
App/Tests/SSHMonAppTests/AppleStandardsRemediationTests.swift
App/Tests/SSHMonAppTests/BilingualAndMeshIntegrationTests.swift
App/Tests/SSHMonAppTests/HybridSSHEngineAndOperationsTests.swift
App/Tests/SSHMonAppTests/M2SFTPFilesAndPortForwardTests.swift
App/Tests/SSHMonAppTests/MacAppStoreSandboxComplianceTests.swift
App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift
App/Tests/SSHMonAppTests/MacOSAuthAndTwoFactorUXTests.swift
App/Tests/SSHMonAppTests/MacOSOptimizationRegressionTests+SettingsAndMenu.swift
App/Tests/SSHMonAppTests/MacOSOptimizationRegressionTests.swift
App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift
App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests.swift
App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests+StageMatrix.swift
App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift
App/Tests/SSHMonAppTests/MacSingleAuthMultiplexingTests.swift
App/Tests/SSHMonAppTests/MeshAppTests+PlanASync.swift
App/Tests/SSHMonAppTests/MeshAppTests.swift
App/Tests/SSHMonAppTests/MeshHostSSHAppTests+MonitoringAndUpgrade.swift
App/Tests/SSHMonAppTests/MeshHostSSHAppTests.swift
App/Tests/SSHMonAppTests/MeshNodeManagementAppTests.swift
App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift
App/Tests/SSHMonAppTests/P209MacMaterialWriteTests.swift
App/Tests/SSHMonAppTests/P209PullMacTests.swift
App/Tests/SSHMonAppTests/P209R2MacRegistryIdentityTests.swift
App/Tests/SSHMonAppTests/P209Rework1MacAuthTests.swift
App/Tests/SSHMonAppTests/P209Rework1MacCallerTests.swift
App/Tests/SSHMonAppTests/ServerSpritePersistenceTests.swift
App/Tests/SSHMonAppTests/SettingsTokensAndSafeSaveTests.swift
App/Tests/SSHMonAppTests/TerminalAppearanceStoreMigrationTests+IsolationAndLimits.swift
App/Tests/SSHMonAppTests/TerminalAppearanceStoreMigrationTests.swift
App/Tests/SSHMonAppTests/WorkbenchShellTests.swift
App/Tests/SSHMonAppTests/WorkbenchV3RedesignTests.swift
App/iOS/MobileAppModel.swift
App/iOS/MobileKeychainStore.swift
App/iOS/MobileTerminalSessionController.swift
App/iOS/SSHMonIOSApp.swift
App/iOS/Stores/FleetStore.swift
App/iOS/Stores/TerminalStore+Appearance.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+CoreIntegrationTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+DirectoryTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+EcosystemTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+Fix2Tests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+Rework1Tests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift
App/macOS/App/AppModel+PanelsAndAppearance.swift
App/macOS/App/AppModel.swift
App/macOS/App/ApplicationDelegate.swift
App/macOS/App/SSHMaterialStorage.swift
App/macOS/Fleet/MonitoringServices.swift
App/macOS/Fleet/PersistenceBackend.swift
App/macOS/SharedUI/Styles/AppAppearanceStore.swift
Packages/SSHMonKit/Sources/SSHMonSSHMac/Credentials/AirTTYConnectionCredentials.swift
Packages/SSHMonKit/Sources/SSHMonSSHMac/Credentials/CredentialsStore.swift
Packages/SSHMonKit/Sources/SSHMonSSHMac/Credentials/SSHConnectionConfiguration+Target.swift
Packages/SSHMonKit/Sources/SSHMonSSHMac/Credentials/SecureEnclaveKeyManager.swift
Packages/SSHMonKit/Sources/SSHMonShared/AirTTYDataRoot.swift
Packages/SSHMonKit/Sources/SSHMonShared/BrandConstants.swift
Packages/SSHMonKit/Tests/SSHMonSharedTests/AirTTYDataRootTests.swift
Packages/SSHMonKit/Tests/SSHMonSharedTests/BrandConstantsTests.swift
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalAccessoryToolbar.swift
Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift
scripts/check-data-isolation.sh
scripts/lib/test_all_ios_suite.py
```

</details>
