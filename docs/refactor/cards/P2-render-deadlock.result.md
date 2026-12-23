# P2-render-deadlock · 复审修改完成，待亮屏验收

本轮按 fix2 复审意见恢复同步撤权栅栏。授权检查和最终交接都在 gate 内完成，删除提交组、二次提交入口和重试循环。
published 是唯一快照存储。持有这把叶子锁时只复制值，CA 回调读授权无需等待 gate。
撤权仍需等已经开始的 Metal 交接返回，交接不等待 GPU 完成。保留此前的颜色缓存、缓冲池、设备、图层驱动和绑定改动。

## 根因与修复

[原始线程采样](../phase-2-evidence/render-deadlock/deadlock-20261223-0824.sample.txt) 第 296–308 行显示提交持有授权锁，在 `addPresentedHandler` 等 CA。第 232–249 行显示 CA 的 presented 回调已进邮箱锁，在 `ticket.isCurrent → snapshot` 等授权锁。第 140–150 行显示语义栏刷新等邮箱锁，主线程被拖住。

- `TerminalRenderAccess.swift:8–9、40–44` 读票据只拿 published。主线程、邮箱和 CA 回调读取的模式、UInt64 代数与暂停位来自同一份快照。持锁时不执行外部 API 或回调，也不取其他锁。
- 第 46–55 行在 gate 内完成校验和 handoff，第 49–51 行注明撤权栅栏的理由。`TerminalRenderSceneContracts.swift:300–303` 将有票据的场景直接交给 `renderTicket.commit`。这保证撤权不会在授权校验与实际提交之间返回。帧交换和 Metal 交接共用这一入口。
- 第 57–92 行 observe、remove、pause、transition 均走 gate。写者按 gate → published 的顺序写暂停位或完整快照。撤权发布前在先交接已结束，之后旧票无法提交。重复撤权仍同步通知隔离，观察者回调在两把锁外执行。
- `TerminalMetalLayerSwapDriver.swift:120–151` 先取旧层及容器引用，解锁后读旧父层，随后克隆、隐藏并卸载旧层、安装新层、提交 CA 事务。再在锁外读取新父层，持锁发布引用和 ID，解锁后通知。新测试覆盖初始化后才挂载容器，以及卸载后再次安装。
- 其他同类点见锁体审计，包括驱动 ID、MTLDevice.registryID、MTLBuffer.length、NSColor 哈希和旧资源释放。未更改协议、UI 或部署版本。

## 文件与删除

以下生产文件相对 `Packages/SwiftTerm/Sources/SwiftTerm/`。

| 文件 | 改动 |
| --- | --- |
| Concurrency/TerminalRenderAccess.swift | 删除提交组和等待循环，gate 内同步交接，published 独立提供快照 |
| Apple/Rendering/Contracts/TerminalRenderSceneContracts.swift | commitIfAuthorized 恢复直接调用 renderTicket.commit |
| Apple/Rendering/Scheduling/TerminalMetalLayerSwapDriver.swift | 父层读取、令牌查找移出锁，延长旧模板生命周期 |
| Apple/Rendering/Scheduling/TerminalSurfaceRenderAccess.swift | 同步串行绑定、邮箱锁外读取源 ID |
| Apple/Rendering/Scheduling/TerminalSessionIsolation.swift | 锁外读取驱动 ID、释放原驱动 |
| Apple/Rendering/Metal/TerminalMetalRenderer.swift | 锁外读取设备 ID，延长旧管线、队列和设备生命周期 |
| Apple/Rendering/Metal/TerminalMetalBufferPool.swift | 锁外取长度、回收旧池 |
| Apple/Rendering/Metal/TerminalImageTextureCache.swift | 换设备时在锁外释放原设备 |
| Apple/Metal/MetalColorSpace.swift | 用数值 RGBA 作键，保留缓存上限和动态色绕过行为 |

测试位于 `Packages/SwiftTerm/Tests/SwiftTermTests/`。TerminalRenderAccessTests.swift:17、31、46 覆盖票据并发读、场景提交期间读授权、撤权和提交压力。TerminalSessionIsolationTests.swift:171 覆盖父层查询期间并发读取驱动、换装次序和容器保留。报告为 `docs/refactor/cards/P2-render-deadlock.result.md`，日志位于下方证据目录。

本轮删除 `TerminalRenderAccess.submission`、`TerminalRenderAccess.submit(_:_:)`、`withWriterGate` 和 `TerminalRenderAccessTicket.submit`。原 `testSceneSubmissionAllowsConcurrentObserverRegistration` 要求登记操作绕过 gate，与本轮明确的串行要求冲突。改为 `testSceneSubmissionAllowsConcurrentAccessReads`，在真实场景交接入口内验证另一线程能及时读到 `scene.hasRenderAccess`。原票据回归和混合压力用例保留。

此前移除原 `TerminalRenderAccess.State`、`State.snapshot`、`State.observers` 和 `storage`。删除 `Sources/AirTTYAtomics/include/AirTTYAtomics.h` 与 C target，撤销包依赖和目录排除，删除 PublishedSnapshot、AirTTYAtomicWord/Init/Load/Store、packed 编解码及代数上限检查。删除 tokenLocked(for:)、LegacyColorCacheBox 和绑定 NSRecursiveLock。以下五条 rg 均为零命中，退出码 1。

```sh
cd Packages/SwiftTerm
rg -n 'AirTTYAtomics|AirTTYAtomic(Word|Load|Init|Store)|PublishedSnapshot\b|tokenLocked\(|LegacyColorCacheBox' Package.swift Sources Tests
rg -n 'private (struct State|let storage)\b|state\.snapshot\b|storage\.withLock|var snapshot = Snapshot\(|\bpacked\b|precondition\(|UnsafeMutablePointer' Sources/SwiftTerm/Concurrency/TerminalRenderAccess.swift
rg -n 'NSRecursiveLock|lock\.lock\(' Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalSurfaceRenderAccess.swift
rg -n 'DispatchGroup|withWriterGate|func submit\(|submission\.(enter|leave|wait)|renderTicket\.submit|owner\.submit' Sources/SwiftTerm/{Concurrency/TerminalRenderAccess,Apple/Rendering/Contracts/TerminalRenderSceneContracts}.swift
rg -n 'testSceneSubmissionAllowsConcurrentObserverRegistration' Tests
```

### 既有行为对照

| 行为 | 位置 | 覆盖测试 |
| --- | --- | --- |
| 帧与场景交接期间可并发读授权 | TerminalRenderAccess:8–9、40–55 | testTicketReadsCompleteDuringHandoff、testSceneSubmissionAllowsConcurrentAccessReads |
| 断线保留画面、停止提交，恢复沿用原代 | TerminalRenderAccess:29–33、72–86 | testC15PausePreservesSurfaceAndFrameUntilRevocation |
| 挂起隔离旧画面，恢复换代，撤权不可逆 | TerminalRenderAccess:76–92 | testC14C16SuspendPublishAndPermanentRevocation、testC14C16BoundBeforeAuthorizationAndReboundAfterRevocation |
| 撤权后旧提交和迟到的截图无效 | TerminalRenderAccess:46–55、76–92 | testConcurrentCommitsCannotHandoffAfterRevokeReturns、testC10C11LateCaptureAndCommitAfterEncoding |
| 多面板先失效、再回调 | TerminalRenderAccess:86–90 | testC09BothSurfacesLoseSnapshotsBeforeLayerCallbacks |
| 换装保留容器和会话隔离 | TerminalMetalLayerSwapDriver:117–172 | testLayerSwapAllowsDriverReadsDuringParentLookup、testMandatoryCrossSessionLayerIsolatorRevokesOldLayerAndAppliesTargetClearColor |
| 颜色转换、动态色与缓存上限 | MetalColorSpace:162–202 | testMetalColorSpaceLinearSIMDMemoizesComponentColorsAndBoundsCache |

## 锁体审计

在 `Packages/SwiftTerm/Sources/SwiftTerm` 执行 `rg -n -o 'withLock(Unchecked)?' Apple/Rendering Apple/Metal Concurrency/TerminalRenderAccess.swift`，共 **201** 处，15 个文件。另检查绑定串行化及提交调用链。行号以复审修改后的源码为准，Scheduling、Contracts、Metal 相对 Apple/Rendering。

### 授权、邮箱、绑定和图层

| 文件及锁体位置 | 调用及处理结论 |
| --- | --- |
| Concurrency/TerminalRenderAccess 44、73、86 | published 仅读取值、写暂停位或整份赋值。无外部调用。 |
| 同上 47、58、66、73、77 | gate 串行最终交接、观察者登记和移除、暂停及授权变化。47 中只做授权校验及 TerminalRenderSource:442 的帧交换或下列最终提交。第 90 行解锁后通知。 |
| Contracts/TerminalRenderSceneContracts 300–303 | 有票据时，Metal/TerminalMetalRenderer:338–361 的 addPresentedHandler、present、addCompletedHandler、commit 以及 Metal/TerminalMetalOffscreenCapture:253、317–320 的同步和异步交接均在 gate 内。按复审要求保留此撤权栅栏。CA 回调只通过 published 读授权，编码、GPU 等待和客户端回调不在交接内。 |
| Scheduling/TerminalRenderSurfaceMailbox 84–96、99–100、104 | 86、87 各含读写两处。84 的 isVisible、96 和 104 经 TerminalRenderSurfaceTypes:157–166 的记录过滤只读 published。其余读取状态或存取闭包。 |
| 同上 109、133、155、163、191 | 时间源在 108 先取值。锁内更新策略、控制、提交记录和代数，嵌套 sessionGate 仅比较值。 |
| 同上 211、223、273、312、386 | 完成、离屏和呈现分别在 234、279、318 检查 isCurrent。槽释放在 216、261、298、371、406，观察者在 376，诊断及 signpost 也在邮箱锁外。 |
| Scheduling/TerminalSurfaceRenderAccess 164、203、211、239 | 邮箱扩展。163 在锁前读 sourceID，MetalColorSpace:59 纯数值换色。代数更新仅赋值。身份回调和诊断在邮箱锁外。 |
| 同上 55–124 | 去除持有递归锁进入 CA 事务与 AppKit/UIKit 回调的路径。每个 surface 的绑定队列同步执行 bind、授权变更和 unbind，同队列重入直接执行。GPU 读者不进该队列。仍要避免绑定通知同步等待另一个反向等待它的队列。 |
| Scheduling/TerminalRenderSurfaceTypes 54、57、64、118 | 57 在元组锁内调用 transform。调用点 TerminalSurfaceRenderAccess:180/223/248、TerminalRenderSurfaceMailbox:154、TerminalRenderSurface:124/146/489 只改代数或身份。118 取走槽释放闭包，119 锁外执行。 |
| Scheduling/TerminalSessionIsolation 158–160、164、177、199–203、217、231、257、260、261、275 | 逻辑图层、状态和观察者存取。225/228 换装或卸载、240 观察者、277 物理校验均在隔离器锁外。 |
| 同上 206、245、251 | 205、250 在锁外读 driver.activeLayerID。只在同驱动、同隔离代且仍缺 ID 时写回。换驱动时旧对象延寿至锁外。 |
| Scheduling/TerminalMetalLayerSwapDriver 91、92、96、102、111、155 | 引用和令牌比较、标记撤销。类型检查、令牌属性读取、卸载事务和通知在锁外。 |
| 同上 120、145 | 133 读旧父层，143 读新父层，都在锁外。144 延长旧模板生命周期。安装、通知均在锁外。 |
| 同上 219、220、225、233、247、256 | 槽锁只管计数、FIFO 和唤醒引用。驱动 ID、drawableSize、nextDrawable、wake 在槽锁外。 |

### 其余 Metal、调度与缓存

| 文件及锁体位置 | 调用及处理结论 |
| --- | --- |
| Metal/TerminalMetalRenderer 104、105、108、166、168、222、371、406、421、483、493 | 计数、预留槽、读取设备及管线引用、重建标记。编码和设备创建均在这些锁外。 |
| 同上 110、111、131、134、145、152、159 | 134 锁内调用私有 mutate，116/122/128 只写注册项。资格 gate、会话读取、图像就绪与设备通知均在 wakeState 锁外。 |
| 同上 318、345 | 完成与呈现回调共享时间值。Metal 时间属性在锁前读取，向上回调在锁后。 |
| 同上 387、433 | 旧设备、队列、管线保留到锁外释放，434 锁外读取 registryID。 |
| Metal/TerminalMetalBufferPool 45、49、59、86、101 | 66 用长度桶键记账，85 锁前一次读取各 MTLBuffer.length，重置时返回整个旧池在锁外释放。分配和 contents() 在锁外。 |
| Metal/TerminalImageTextureCache 96、101、104–110、341、364 | 闭包存取和统计量，342、365 才执行 hook 和 keyed 通知，均在锁外。 |
| 同上 127、182、191、201、217、231、251、266、274、290、311、345、348、355、382、386、390、410 | 预算、查表、内部谓词、异步票据和淘汰。251 换设备时将原设备带出锁。待丢弃纹理用 DroppedTexturesBox 延寿至解锁后。解码、textureAllocator 和 texture.replace 在锁外。保留。 |
| Metal/TerminalDisplayCadenceClock 60、64、73、81、96 | 槽状态和唤醒引用。drawableSize、nextDrawable、wake 均在锁外。 |
| Apple/Metal/MetalColorSpace 166、170、189、197 | 已改为 SIMD4<Float> 键和值，NSColor 解析、颜色空间转换和分量读取均在锁外。避免字典内部调用 AppKit 的 hash/isEqual。 |
| Scheduling/TerminalRenderSurface 35、413 | 只分配 surface 和提交 ID。 |
| Scheduling/TerminalWindowRenderThread 57、294、296、306、308 | ID 和测试结果传递。detach 与 tick 在结果锁外。 |
| Scheduling/TerminalWindowRunLoopRuntime 274–276、279、282–285、291、296、307、310、329、343、375、386、400、412 | 生命周期、命令与停止等待队列。线程启动、RunLoop 信号与停止、同步等待、命令和完成回调都在锁外。 |
| Scheduling/TerminalRenderDiagnostics 295–297、300、307、314、323、330、336、338–341、343、353、359、406、417–419、422、429、432–434、437、444–448、451、459、467 | 统计值、桶内计算和快照。withActiveBucket 仅内部更新，无可重入客户端回调或 Metal/CA API。 |

未列文件没有匹配的锁体。对持锁替换引用的地方，未将 ARC 释放等同于已证明的死锁。审计结论仅覆盖当前实现和调用链。

## 验证与证据

[本地证据目录](../phase-2-evidence/render-deadlock/)。原始 RED、默认 Metal 构建失败日志保留。本轮按复审意见使用 native。沙箱无法写默认模块缓存和启动嵌套 sandbox-exec，所以沿用工作区缓存并关闭 SwiftPM 自身的嵌套沙箱。

```sh
export CLANG_MODULE_CACHE_PATH="$PWD/Packages/SwiftTerm/.build/ModuleCache"
# 首轮 RED
swift test --package-path Packages/SwiftTerm --disable-sandbox --build-system native --filter 'TerminalRenderAccessTests.test(TicketReads|ConcurrentCommits)'
# 本轮 RED 在临时包副本运行，只有授权所有者切回原先的单锁实现。GREEN 在工作区运行。
swift test --package-path "$RED_PACKAGE" --disable-sandbox --build-system native --filter 'TerminalRenderAccessTests.test(TicketReads|ConcurrentCommits|SceneSubmission)|TerminalSessionIsolationTests.testLayerSwapAllows'
swift test --package-path Packages/SwiftTerm --disable-sandbox --build-system native --filter 'TerminalRenderAccessTests.test(TicketReads|ConcurrentCommits|SceneSubmission)|TerminalSessionIsolationTests.testLayerSwapAllows'
swift test --package-path Packages/SwiftTerm --disable-sandbox --build-system native
swift test --package-path Packages/SwiftTerm --disable-sandbox --build-system native --sanitize thread --scratch-path Packages/SwiftTerm/.build/tsan --filter 'TerminalRenderAccessTests|TerminalSessionIsolationTests'
./scripts/check-unwired-hooks.sh
cd Packages/SwiftTerm
swiftc -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -target arm64-apple-ios17.0 -module-cache-path .build/iOSCache -module-name SwiftTerm -swift-version 5 -parse-as-library -typecheck Sources/SwiftTerm/**/*.swift .build/arm64-apple-macosx/debug/SwiftTerm.build/DerivedSources/resource_bundle_accessor.swift
```

| 日志 | 结果 |
| --- | --- |
| [red.log](../phase-2-evidence/render-deadlock/red.log) | 原实现 2 项中 1 项失败。交接中读票据 3 秒超时。撤权压力通过。 |
| [layer-red.log](../phase-2-evidence/render-deadlock/layer-red.log) | 上轮旧图层驱动的父层查询曾阻塞并发读取。另一个超时项是已按本轮要求替换的观察者登记测试。仅作历史证据。 |
| [gate-red.log](../phase-2-evidence/render-deadlock/gate-red.log) | 本轮单锁对照。在临时目录复制 Package.swift、LICENSE、UPSTREAM.md、Sources、Tests，仅在副本的 TerminalRenderAccess.swift 重建原 State 存放快照和观察者、storage 同时保护读写与交接。4 项中场景和票据读取均在 3 秒后超时，压力与图层用例通过。日志首行记录 RED_PACKAGE 实际路径，临时目录已清理。 |
| [green.log](../phase-2-evidence/render-deadlock/green.log) | 同一组 4 项全部通过，票据与场景读测试均为 0.000 秒。压力覆盖 100 轮，每轮 2 个直接交接、2 个场景提交工作线程各尝试最多 100 次。首次交接触发撤权，检查迟到交接和两种显式重试。 |
| [swiftterm.log](../phase-2-evidence/render-deadlock/swiftterm.log) | 全包 native 293 项，238 通过、55 跳过、0 失败，4.198 秒。 |
| [tsan.log](../phase-2-evidence/render-deadlock/tsan.log) | 授权和隔离两组共 25 项，22 通过、3 项 Metal 跳过、0 失败，无 TSan 报告。 |
| [hooks.log](../phase-2-evidence/render-deadlock/hooks.log) | PASS。756 个文件，146 个 hook，133 已接线、13 在现有白名单。 |
| [ios17.log](../phase-2-evidence/render-deadlock/ios17.log) | 全部 SwiftTerm 源文件按 arm64 iOS 17 类型检查退出 0。MobileTerminalView+SearchAndText:57 和 MobileTerminalWindowRenderRegistry:89 原有主 actor 隔离警告仍在。 |
| [metal-build.log](../phase-2-evidence/render-deadlock/metal-build.log) | 上轮默认构建在 CompileMetalFile Shaders.metal 失败，未进入测试。本轮使用 native。 |

## AGY-CODE-RULES 第 2 节自查

- 所有权。无关联对象、全局注册表、新单例、扩展挂状态、反射或 swizzle。published 是唯一授权快照。原静态颜色缓存改为锁直接持有数值字典。
- 豁免与特例。无单场景布尔参数、重入标志或环境、测试分支。绑定队列用每实例 DispatchSpecificKey 识别执行上下文，避免同队列同步重入死锁。
- 事后对账。无 didSet、reconcile、自我回退。隔离器锁外读驱动后用原有 isolationEpoch 与驱动身份校验，避免并发换装后写回旧 ID。
- 可选依赖与回退。无双轨实现、桥接、可选依赖兜底或平台版本分支。
- 吞错。无新增 try?、空 catch 或错误转空结果。
- 暂态拼凑。无新授权状态或游标。授权所有者已无提交组、等待或重试循环。压力测试中的并发组只用于等待工作线程结束。
- 测试。保留原始回归并扩展压力场景。信号量限定超时，未用 sleep、Task.yield 或生产测试特例。改动的 11 个 Swift 文件均不超过 500 行。

## 质询与未完成项

无待裁定的接口改动。沙箱无 Metal 设备，原 App 假死场景和真实 GPU 未验证，亮屏 direct / mas 仍由 Claude 执行。未运行 Git，未读 .git 或凭据，未提交。

## 跳过用例明细

按 swiftterm.log 的 XCTest 跳过原因分组，TSan 跳过的是下列 TerminalRenderAccessTests 两项和 TerminalSessionIsolationTests 一项。

### Metal 设备不可用（48 项）

- **MacTerminalSurfaceHostTests**
  - `testCrossSessionIsolation100SwitchesDoubleBindDEC2026AndLateGPUFrameZeroWrongPixels`
  - `testCrossWindowMovePaneMigratesRenderThreadAndContinuesRendering`
  - `testIdleStaticAndHiddenPaneProduceZeroGPUSubmissions`
  - `testLayoutMonotonicityScaleRebuildAndZeroReshapeOnAppearanceAndSubrow`
  - `testRevokeRenderAccessInvalidatesSnapshotAndBlocksOffscreenCapture`
- **MacTerminalSurfaceIdentityAndTokenTests**
  - `testBackgroundPTYReplacementWithImmediateReauthResetsSessionPresentationEvenWhenLateDetachSkips`
  - `testMetalLayerSwapUsesMonotonicTokensAndSurvivesAddressReuse`
- **MacTerminalSurfaceRework2Tests**
  - `testCrossSessionDirectRebindClearsIMEPreeditFromScreenAndPresentedSnapshot`
  - `testRestoringExactPreviousSizeAfterZeroRestoresDrawableSizeAndContinuesRendering`
  - `testStaleBackgroundRevocationAndSwapCallbacksDoNotDetachOrOverwriteReboundLayer`
  - `testVoiceOverNotificationsDrivenByRealPresentedSnapshotPublication`
- **TerminalImageTextureCacheTests**
  - `testAsyncDecodeAtomicReverificationPreventsZombieResurrectionOnDeletePruneUnbindAndReplace`
  - `testByteBudgetLRUEvictionPinSafeBackpressureAndInFlightPinRetention`
  - `testCrossSessionIdenticalLocalKeyIsolationAndDeviceGenerationUnpinIsolation`
  - `testImmediateInvalidationOnReplacementDeleteRestoreDeviceRebuildAndTeardown`
  - `testOversizedOneShotHandoffNoDecodeDropLoopAndDecodedByteBudgetBackpressure`
- **TerminalMetalRendererTests**
  - `testB6PermanentSingleFrameAtlasExhaustionRendersAllGlyphsViaDeterministicBatchedPasses`
  - `testC3AsyncImageDecodeWakesRegisteredSurfaceAutomatically`
  - `testC4MultiFrameAtlasOverflowReclaimsPagesAndNeverWedges`
  - `testC7CrossRowImageZIndexOrderingAndVerticalOrientationForRGBAAndPNG`
  - `testGlyphAtlasManagerMultiPageOverflowNoLivelockAndPlacementGeometry`
  - `testHeadlessMetalEmitsNonScreenCompletionNeverSyntheticPresentedAndDeviceRemovalWakesSurfaces`
  - `testRealMetalOffscreenRenderingParityCursorBlinkProceduralFontImageAndAsyncCapture`
- **TerminalRenderAccessTests**
  - `testC11MetalRevokedBetweenEncodeAndCommit`
  - `testC12MetalLayerDetachedBeforeLatePresentation`
- **TerminalRenderIntegrationDiagnosticsAndAccessibilityTests**
  - `testAllFiveAccessibilityPreferencesAndAccentColorObservableWithoutReshaping`
  - `testDiagnosticsModeSeparationPrivacyAndVisibleDebugHUDScreenshot`
  - `testSignpostAllTenStagesWorkload`
- **TerminalRenderIntegrationPlatformHostTests**
  - `testCrossPlatformDeterministicGeometryAndProceduralPixelDigest`
  - `testMacOSMultiWindowThreePaneRealHostAndCrossWindowMigrationWithOwnedRenderer`
  - `testMacOSVisibleWindowRealMetalPresentationAndResume`
- **TerminalRenderIntegrationThreadAndFairnessTests**
  - `testMainThreadBlocked200msDoesNotStallRenderAndRenderBlockDoesNotStallMainOrParser`
  - `testRealPipelineDEC2026TimeoutNonDECEraseAndDECResizeCrossover`
  - `testRealPipelineWakeupSourcesGPURecoveryAnd60sAdaptiveIdle`
  - `testSameWindowThreePaneFairnessUnderPaneAAtlasGrowthAndGPUBackpressure`
  - `testThreeThreadIsolationAndTwoWindowsWithThreePanes`
- **TerminalRenderIntegrationVisualAndM2Tests**
  - `testEndToEndCorpusVisualConsistencyLigaturesProceduralAccessibilityAndIME`
  - `testEndToEndM2ImagesKittyDirectVirtualSixelAndITermLifecycle`
  - `testEndToEndPaletteOSCRoundtripAndAtomicLightDarkSwitch`
- **TerminalRenderIsolationRealMetalTests**
  - `testAllFourB4CounterexamplesEndToEnd`
  - `testRealMetal100CrossSessionMigrationsAndWindowMovesZeroWrongSessionPixels`
  - `testRealMetalTwoGuardsIdenticalLocalKittyIDAlternatingDrawsZeroLeakage`
  - `testRendererPrepareResourcesSurfacesImageBudgetBackpressure`
- **TerminalRenderStage0Tests**
  - `testGlyphAtlasPreservesInFlightTextureOnResetAndGrowAllocationFailure`
  - `testGlyphAtlasSingleFrameOverflowTerminatesDeterministicallyWithoutResetLivelock`
- **TerminalRenderingAndMetalTests**
  - `testGlyphAtlasGrowsWithGutterAndTracksIndependentGenerations`
  - `testMetalLibraryLoadsAllRequiredShaderFunctionsAndPipelines`
- **TerminalSessionIsolationTests**
  - `testPhysicalCAMetalLayerSwapDriverDetachesHidesOldLayerAndInstallsFreshClearLayer`

### 未开启的基准（7 项）

- **TerminalCheckpointTests**
  - `testBenchmark`
- **TerminalFeedBenchmarkTests**
  - `testFiftyMiBWith120HzDisplay`
- **TerminalRenderIntegrationLockBenchmarks**
  - `testLockAndFrameCorporaAllSeven`
- **TerminalRenderIntegrationUXContinuityBenchmarks**
  - `testUXContinuity100kLinesAnd50MiBConcurrentScroll`
  - `testUXFontThemeSwitch100kResizeReflowAndVisibleIdle`
- **TerminalRenderIntegrationUXLatencyBenchmarks**
  - `testUXColdAndWarmFirstFrameAndResumeLatency`
  - `testUXInteractionLatencyFourConditions`
