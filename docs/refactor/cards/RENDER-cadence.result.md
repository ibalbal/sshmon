# RENDER-cadence · 已实现，待 Claude 审查

按卡片让 Surface 独占待呈现版本，窗口宿主独占 Mac 生命周期和时钟锚点。
期限直接复用调度器的单调时钟和运行时已有的一次性计时器，删除模拟 60 Hz tick。这样能保留真实显示节拍，并让时钟停摆和未安装共用一条路径。
丢帧与 GPU 暂时失败复用同一个指数退避算法，各自保留不同的时序。代价是等待下一拍时要安排一个期限，真实 tick 先到就重算。
Mac 失活或遮挡时采用 30 Hz 目标上限。保留 iOS 后台挂起语义。没有改 Swift protocol、页面或系统配置。

## 行为与所有权

- Surface 在渲染线程推进 requested 版本。提交只记录该次提交覆盖的版本和 ID。邮箱只交付回执，旧 ID 无权确认或退避新提交。屏幕目标只有真实 presentedTime > 0 才算呈现，单纯 GPU 成功只释放容量和重置 GPU 失败退避。模拟器和无屏目标沿用各自的非屏幕完成语义，不计入真实呈现。
- 期限来自上次提交和真实 tick，不随持续输入向后滑动。测得周期最长取标称周期的两倍。首三次丢帧遵守正常节拍，后续同一版本按 16–500 ms 退避。内容或布局变化清除丢帧退避。缺少呈现回调时默认看门狗由 100 ms 调为 50 ms，仍在 GPU 执行中的提交继续等待。无工作时暂停输出节拍，手势退场上限仍为 500 ms。
- Mac 窗口以 contentView 的弱引用和对象身份决定重装。视图参数只用于识别所属窗口和订阅者。每个宿主用弱集合通知本窗口的 pane，不保存会话或第二份 pane 策略。窗口负责遮挡、最小化、App 激活、窗口尺寸、屏幕和缩放通知。SurfaceView 只提供局部挂接、隐藏、像素尺寸与交互。Shell 保留焦点上报、输入、布局与视口动作。

## 行为对照

依据编辑前工作区源码核对，遵照要求未读取版本库。没有删除用户功能。下表的文件名对应文末清单。

| 既有行为或本次修正 | 位置 | 覆盖用例 |
| --- | --- | --- |
| 输入回显、输出、字号、主题、选区和 IME 变化可合并，内容未改时不重新取帧 | TerminalRenderSurfaceTypes.swift:211,381，TerminalRenderSurface.swift:202,431，TerminalPresentationDemand.swift:15–46 | testBehaviorMatrixNoChangeContentCursorFontTransformBlinkIMEAndPrePrepare，testSilentDisplayLinkAfterDropPresentsLatestOutputAndFontThenSleeps，MacTerminalInputIMEAccessibilityTests |
| 单次更新即时提交，同周期合并，静默时钟按期提交最新帧并休眠 | TerminalFrameScheduler.swift:348–374，TerminalWindowRunLoopRuntime.swift:140,209 | testDiscreteUpdateSubmitsImmediatelyWithoutCadenceClockAndCoalescesWithinSamePeriod，testSilentDisplayLinkAfterDropPresentsLatestOutputAndFontThenSleeps |
| 连续滚动、拖动、低功耗、失焦、光标闪烁与清屏合并 | TerminalFrameScheduler.swift:289–430，TerminalBlinkAndEraseController.swift:45,181 | TerminalFrameSchedulerTests，testRealPipelineDEC2026TimeoutNonDECEraseAndDECResizeCrossover |
| 丢帧无新输出也重试，乱序确认不吞新帧，GPU 失败和无呈现回调可恢复 | TerminalPresentationDemand.swift:31，TerminalRenderSurfaceMailbox.swift:238,271,319，TerminalBlinkAndEraseController.swift:210 | testOlderPresentationCannotRetireNewerDroppedOutput，testB6DroppedPresentationExceedsThreeDropsRecoversWithZeroNewOutputAndPausesWhenHidden，testB6GPUCompletionReturnsSlotAndWatchdogRetriesMissingPresentationWithoutPolling |
| drawable 容量归还、跨会话隔离、隐藏后恢复、旧帧不串屏 | TerminalRenderSurface.swift:406–458，TerminalSurfaceSubmitter.swift:417，TerminalRenderSurfaceTypes.swift:358 | TerminalRenderOcclusionTests 原 7 项，TerminalRenderIsolationRealMetalTests，TerminalRenderAccessTests |
| 同窗切换标签、替换根视图、跨窗迁移、屏幕和缩放变化 | MacWindowRenderHost.swift:48–60,116，MacTerminalSurfaceView+Layout.swift:12–34,145 | testCadenceSurvivesPaneRemovalAndContentRootReplacement，testCrossWindowMovePaneMigratesRenderThreadAndContinuesRendering |
| 遮挡和失活仍可呈现，无遮挡通知也可恢复，最小化暂停和恢复 | MacWindowRenderHost.swift:40,65,116–149，SSHShellView+DisplayLifecycle.swift:57 | testAppReactivationWithoutOcclusionNotificationRestoresWindowCadence，testHiddenMinimizedZeroSizeBackgroundStopsDisplayLinkAndAllTimers，testResumeAfterOccludedCompletionsWithoutPresentation |
| 脱离、隐藏或零尺寸暂停，尺寸恢复和布局提交 | MacTerminalSurfaceView+Layout.swift:266–287，SSHShellView+LiveResize.swift:54 | testRestoringExactPreviousSizeAfterZeroRestoresDrawableSizeAndContinuesRendering，testIdleStaticAndHiddenPaneProduceZeroGPUSubmissions |
| 首次挂接、延后焦点、DEC 1004、移除和重新挂接、辅助功能 | SSHShellView+DisplayLifecycle.swift:24–69，SSHShellView+EventDelegate.swift:91–109,179 | testContainerReattachDeferredFocusAndSafeDismantle，testFocusReportingAndMouseWheelVsOptionLocalScroll，testVoiceOverNotificationsDrivenByRealPresentedSnapshotPublication |

## 文件与删除清单

改动 15 个 Swift 文件，含新增 TerminalPresentationDemand.swift。完整相对路径及行数见 [green-scope.log](../phase-2-evidence/render-cadence/green-scope.log)。

- Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/ 下的 TerminalPresentationDemand.swift、TerminalRenderSurface.swift、TerminalRenderSurfaceTypes.swift、TerminalRenderSurfaceMailbox.swift、TerminalSurfaceSubmitter.swift、TerminalFrameScheduler.swift、TerminalBlinkAndEraseController.swift、TerminalWindowRunLoopRuntime.swift。
- Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView+Layout.swift 和 Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderOcclusionTests.swift。
- App/macOS/Terminal/Session/MacWindowRenderHost.swift 和 App/macOS/Terminal/TerminalView/ 下的 SSHShellView+DisplayLifecycle.swift、SSHShellView+EventDelegate.swift、SSHShellView+LiveResize.swift。
- App/Tests/SSHMonAppTests/TerminalCursorAndRenderLifecycleTests.swift、本报告和 docs/refactor/phase-2-evidence/render-cadence/ 下 6 份日志。

删除的调度否决、备用 tick、旧待呈现标志、丢帧追踪器及其控制字段、窗口编号缓存和重复的策略函数按下列命令核对。退出码 1，零命中。唯一 App 安装点为 MacWindowRenderHost.swift:60 的 root。

```sh
rg --no-ignore -n 'pendingFastDropRetry|singleFrameWakePending|clearFastDropRetry|setDroppedPresentationBackoff|clearDroppedPresentationBackoff|fallbackCadenceDeadline|fallbackTickIndex|TerminalDroppedPresentationTracker|handleMissingPresentationWatchdog|pendingDroppedPresentation|hasUnpresentedTarget|installedCadence(Window|Screen)Number|currentSurfacePolicy|publishSurfacePolicy|handleWindowOcclusionChanged|handleWindowMiniaturized|updateVisibilityPolicyOnly|updateVisibilityAndBackingGeometry|\bneedsPresentation\b|\blastSubmittedID\b|\blastProcessedAsyncFailureID\b|droppedPresentationRetry|droppedPresentationWasEffective|droppedPresentationBackoffDeadline' App Packages/SwiftTerm/{Sources,Tests} Packages/SSHMonKit/{Sources,Tests} -g '*.swift'
rg -n 'installCadenceClock\(for:' App/macOS
```

## RED / GREEN

证据目录为 docs/refactor/phase-2-evidence/render-cadence/。App 日志保留 XCTest 逐项、断言和总结果，省略编译命令及系统服务噪声。

| 日志 | 实际结果 |
| --- | --- |
| red-swift.log | 旧实现 1 项失败，5 条断言。GPU 成功但 presentedTime 为零，静默时钟下虚拟 1 秒仍仅 1 次提交，无新文字和字号，时钟未暂停。首次编译排除了 Metal 路径和测试可选时间戳问题，记录的是行为失败。 |
| red-app.log | 旧实现 2 项失败，5 条断言。两次根视图建钟都是 0，替换 pane 等待呈现超时，失活及遮挡仍为 60 Hz。 |
| green-swift.log | 22 个套件，144 项，0 失败。含原遮挡与冻结回归、调度、窗口线程、真 Metal、行模型和隔离。绿测用运行时实际排定的期限推进虚拟时间，确认最新文字和 24 pt 行高、提交不晚于 2T + 50 ms、无下一期限，再推进到 1 秒。未注入 tick。另测新帧丢弃后旧帧迟到。 |
| green-app.log | 20 项，0 失败，TEST SUCCEEDED。曾有一次中间运行在解除遮挡时回到失活速率，改为由窗口消费激活事件后复跑通过。最终用同一会话的呈现快照检查失活、激活、模拟遮挡和更换根视图后的输出。 |
| green-standards.log | Go file-size 394 文件、69 项存量例外。unwired 135 项、123 已接线、12 白名单。Apple 检查可执行部分通过，29 条提示（iOS 25、CommandPalette 3、跳过跟踪文件检查 1）。补扫 Swift / Go 源码中的指定 IP 和元组，零命中。 |
| green-scope.log | 改动 Swift 文件最长 486 行。旧符号零命中，窗口级观察和锚点安装集中在宿主。 |

每次测试使用独立临时数据根。以下为工作区根目录下的复现命令，分别运行 RED 和 GREEN 时重新设置环境。Metal 路径来自本机已安装的工具链。

```sh
D="$PWD/.build/cadence"
mkdir -p "$D/home" "$D/cache"
export HOME="$D/home" CFFIXED_USER_HOME="$D/home"
export CLANG_MODULE_CACHE_PATH="$D/cache" SWIFTPM_MODULECACHE_OVERRIDE="$D/cache"
export AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-cadence.XXXXXX)"
export TEST_RUNNER_AIRTTY_DATA_ROOT="$AIRTTY_DATA_ROOT" TEST_RUNNER_CFFIXED_USER_HOME="$HOME" TEST_RUNNER_HOME="$HOME"
export GOPATH=/Users/y/go GOFLAGS=-buildvcs=false GOPROXY=off GOSUMDB=off SSHMON_SKIP_PREACTION_SYNC=1
export EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf
swift_case() {
  swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path "$D/swift" --filter "$1"
}
app_case() {
  xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug -destination 'platform=macOS' -derivedDataPath "$D/Xcode" -clonedSourcePackagesDirPath "$D/packages" -packageCachePath "$D/package-cache" -disableAutomaticPackageResolution -skipPackageUpdates -scmProvider xcode -IDEPackageSupportDisableManifestSandbox=YES CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=NO SSHMON_SKIP_PREACTION_SYNC=1 "CLANG_MODULE_CACHE_PATH=$CLANG_MODULE_CACHE_PATH" GOFLAGS=-buildvcs=false GOPATH=/Users/y/go GOPROXY=off test "$@"
}
# RED，改动生产代码前
swift_case TerminalRenderOcclusionTests/testSilentDisplayLink
app_case -only-testing:SSHMonAppTests/TerminalCursorAndRenderLifecycleTests/testCadenceSurvivesPaneRemovalAndContentRootReplacement -only-testing:SSHMonAppTests/TerminalCursorAndRenderLifecycleTests/testAppReactivationWithoutOcclusionNotificationRestoresWindowCadence
# GREEN
swift_case 'Terminal(FrameScheduler|WindowRenderThread|Render.*|MetalRenderer|RowModel|GlyphAtlas)Tests|MacTerminal(Surface.*|HostContractsAndFocus)Tests'
app_case -only-testing:SSHMonAppTests/TerminalCursorAndRenderLifecycleTests \
  -only-testing:SSHMonAppTests/MacTerminalHostContractsTests \
  -only-testing:SSHMonAppTests/MacTerminalInputIMEAccessibilityTests \
  -only-testing:SSHMonAppTests/TerminalCoreEmulationTests/testCursorStylePreferenceSurvivesFontChangesOnMetalSurface \
  -only-testing:SSHMonAppTests/TerminalCoreEmulationTests/testInverseVideoAndOpaqueMetalTerminalBackingPreserveAppearance \
  -only-testing:SSHMonAppTests/TerminalInputLatencyAndCoalescingTests/testMetalAppearanceBuildsDeterministicPaletteAndPreservesANSIAttributes
```

Apple 脚本第 6 步会执行 git。按用户禁令仅在输入流中改为走脚本原有跳过分支，未改仓库脚本。该步骤输出的跟踪文件统计不作为证据。其余检查与附加扫描如下。

```sh
set -eo pipefail
bash scripts/check-go-file-size.sh
bash scripts/check-unwired-hooks.sh
sed -e 's|^ROOT=.*|ROOT="$PWD"|' -e '/^if git rev-parse /s/.*/if false; then/' scripts/check-apple-standards.sh | bash
echo 'Supplementary IP scan for source paths (no VCS access)'
if rg --no-ignore --count '139\.224\.[0-9]+\.[0-9]+|139, *224, *[0-9]+, *[0-9]+' -g '*.swift' -g '*.go' -g '!**/.build/**' App Packages mesh; then exit 1; else test "$?" = 1; fi
echo 'No source matches.'
```

## 锁与代码自查

没有新增锁。生产锁体变动均在 TerminalRenderSurfaceMailbox.swift，以下为行号和操作。

- 83 读取屏幕呈现和非屏幕完成的最大 ID。123 更新策略、焦点和辅助功能，比较可绘制性。136 记录设备代次并清空回执。144 取出重绑、策略、设备和 GPU 回执。
- 165 写在途 ID、时间、区间标识和关联记录，移除原目标跟踪器写入。238 记录非屏幕成功 ID 和模拟器快照。271 更新实际呈现或丢帧 ID、快照、时间和关联记录，只取出观察者引用。原有授权代次及会话门检查保留，均为内部状态读取。
- 322 取出缺失呈现的区间与关联记录。336 的重置函数在原有设备、绑定、解绑及关闭锁体内仅将两个回执 ID 归零。诊断、唤醒、回调和框架调用都在锁外。无新增最后交接。
- 测试 TerminalCursorAndRenderLifecycleTests.swift:65 使用 TerminalStateGuard 既有写事务，只给测试终端送入文本。事务结束后由 guard 在锁外通知内容变化。

按 AGY-CODE-RULES 第 2 节逐类核对本次新增代码。

1. 无关联对象、全局表、单例、反射、swizzle 或扩展挂状态。弱订阅集合随窗口销毁。
2. 无单场景开关、重入标志、进程类型或生产测试分支。即时重试次数属于原有退避策略。
3. 无 didSet 对账、自我回退。可绘制变化直接比较前后策略。
4. 无可选依赖回退、过渡桥或第二条调度路径。时钟可缺席，运行时使用同一份期限。
5. 无新增 try?、空 catch 或静默转空结果。
6. 一个请求版本和对应投递记录，按 submission ID 消费回执，无多标志拼接的等待状态。
7. 不用 sleep 或 Task.yield 证明顺序。虚拟期限、实际呈现事件和快照断言均保留，原有用例未删减。

## 质询与未完成

无范围质询。按要求未运行 git、未提交、未跑全量 direct / MAS 门禁，跟踪文件 IP 扫描及全量验收交 Claude。未运行 iOS 真机或独立端到端延迟基准。2T + 50 ms 的确定性证据针对假 GPU 的提交及同步确认，macOS 实际呈现测试验证内容与恢复，不能据此推断所有设备在 GPU 阻塞时的物理上屏上限。
