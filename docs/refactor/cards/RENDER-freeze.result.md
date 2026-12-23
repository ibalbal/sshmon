# RENDER-freeze 交付报告 · 待审查

派发单允许按 GPU 完成归还名额，或在可见性切换时回收。我采用前者，未改 App。  
提交前由取得 drawable 的渲染步骤负责归还，提交成功后由 GPU 完成回调独占归还职责。  
即使窗口隐藏、表面销毁或上屏通知丢失，完成回调仍持有原图层的归还动作。  
代价是 GPU 完成时系统可能仍在持有 drawable。系统池暂不可用时沿用原有 `nextDrawable()` 超时与退避。待上屏信息随既有 128 条提交记录一起淘汰，超出窗口的迟到回调不能再发布旧快照。

## 根因和证据

证据目录为 [render-freeze-20261223](../phase-2-evidence/render-freeze-20261223/)。现场 [采样 540–554 行](../phase-2-evidence/render-freeze-20261223/app-sample-frozen.txt#L540) 显示渲染线程 787 个样本都在 RunLoop 等待。[截图](../phase-2-evidence/render-freeze-20261223/frozen-window.png) 和采样未记录每帧回调或计数，不能单凭现场材料确定是哪一帧丢了上屏通知。

1. `Metal/TerminalMetalRenderer.swift:307–359` 将 GPU 完成与屏幕呈现分别上报。修改前 `TerminalRenderSurfaceMailbox.swift:222–264` 在成功完成时删掉 GPU 在途 ID，却只在失败时取出 drawable 归还动作。成功帧依赖后续的上屏、非屏幕完成或 watchdog 回收（旧 271–318、380–408）。当两个已提交的帧在遮挡期间都只完成 GPU 工作，GPU 已空闲，drawable 仍为 2/2。
2. `TerminalFrameScheduler.swift:309–319` 隐藏时按设计清空计时器。恢复时 `TerminalRenderSurfaceTypes.swift:363–379` 标记要重画，`TerminalRenderSurface.swift:470–477` 消费恢复请求，`TerminalFrameScheduler.swift:263–266` 也会清除旧 watchdog。调度确实恢复了，但 `TerminalRenderSurface.swift:233–240,324–331` 在取 drawable 前就因满额返回。只有新提交才会再次启动 watchdog（433 行）。没有新提交、剩余 GPU 工作或上屏回调，就没有能释放名额的事件。滚动、刷新或调整尺寸仍会遇到同一个满额判断。
3. [RED 日志](../phase-2-evidence/render-freeze-20261223/red.log#L10) 采用假时钟和两个名额。渲染策略已隐藏时不再提交，因此测试让两帧先进入在途状态，再收到遮挡通知，随后只触发 GPU 完成。恢复时日志为 `Occupied slots: 2, next wake: nil`，再推进 1 秒并触发表面更新仍无提交。另一个顺序先恢复可见，再完成第一帧，已收到 retry 仍无法提交。第三个失败用例验证了表面先销毁后名额也会泄漏。以上锁定了可确定性复现的冻结路径。

## 改动文件与行为对照

生产文件均位于 `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/`。没有迁移整页或改动公开协议、确认动作、UI 和 App 文件。

| 文件与行 | 行为和所有权 | 对应测试 |
| --- | --- | --- |
| TerminalSessionIsolation.swift:282–293 | 取得 drawable 时捕获来源及原图层 ID，旧图层完成不占用新图层名额 | testPhysicalCAMetalLayerSwapDriverDetachesHidesOldLayerAndInstallsFreshClearLayer、testCompletionOutlivesSurfaceAndReturnsCapacity |
| TerminalRenderSurface.swift:278–284,405–441,480–486 | 未提交统一归还。已提交先还名额再通知等待者，释放不依赖弱引用。恢复后显示最后一行和提示符，尺寸变化、后续输入继续出帧 | testResumeAfterOccludedCompletionsWithoutPresentation、testCompletionAfterResumeWakesWaitingFrameWithoutMoreOutput |
| TerminalSurfaceSubmitter.swift:138–168,198–256 | 准备、过期拒绝、错误与成功结果统一交回调用者，保留重试与设备失效语义 | testRejectedSubmissionAndNonScreenCompletionEachReturnOneSlot、testFailedCompletionWithoutPresentationReleasesSlotAndRetries |
| TerminalRenderSurfaceMailbox.swift:181–378 | GPU 完成唤醒等待者。硬件仍只由真实呈现发布快照及延迟，模拟器和无屏幕完成仍分开处理。watchdog 只处理未呈现目标及退避 | testB6GPUCompletionReturnsSlotAndWatchdogRetriesMissingPresentationWithoutPolling、testSimulatorNonScreenPublishesSnapshotPreservingB7WhileHeadlessUnbindAndRevokeStayNil |
| TerminalSubmissionRecordRing.swift:1–65（从 Types 提取） | 票据、诊断记录和待呈现区间同寿命。快照只取自提交记录，呈现、超时、撤销或淘汰后不会重复发布。避免持续缺回调时无限保留快照与区间 | testContinuousCompletionsWithoutPresentationThenRealScanout、testB7NonScreenCompletionO3CorrelationS5HiddenZeroWakeupsUnbindAndS6HeldPreErase |
| TerminalRenderSurfaceTypes.swift:47–75、TerminalSurfaceRenderAccess.swift:160–249 | 移除冗余快照清理，绑定代次更新改为专用状态操作。同会话延续、跨会话清屏和迟到回调隔离保持原行为 | testCrossSessionRapidRebindAndSameSessionContinuity、testB6OldGenInFlightSlotReleaseWakesNewSessionAndBackoffPreservesPresentationUpdates、testCrossSessionIsolation100SwitchesDoubleBindDEC2026AndLateGPUFrameZeroWrongPixels |

测试在 `Packages/SwiftTerm/Tests/SwiftTermTests/`。新增 `TerminalRenderOcclusionTests.swift:1–153`，覆盖上述两种恢复顺序、销毁、拒绝提交、模拟器、GPU 失败和连续 200 帧缺少上屏通知。修改 `TerminalRenderSurfaceTests.swift:407–453,494–495`，原来要求 watchdog 前仍占用名额的断言改为 GPU 完成即归还一次，继续验证无新输出时重画、真实上屏才发布、隐藏时无计时器以及不会二次归还。直接调用邮箱的测试也已迁移。9 个 Swift 文件最长 499 行。

## 删除及检查

删除 `OnceDrawableSlotRelease`（含 `make`、`releaseOnce` 和动作锁）、`SubmitContext.drawableSlotRelease`、邮箱 `inFlightDrawableReleases`、`inFlightSnapshots`、`inFlightPresentSignposts`，以及呈现、非屏幕回调和 watchdog 归还或唤醒名额的分支。环内原 `record(_:for:)` 和独立票据表由一次插入替代。旧 watchdog 测试已改名。以下查询零命中，退出码 1。

```sh
rg -n 'OnceDrawableSlotRelease|releaseOnce\(|inFlightDrawableReleases|drawableSlotRelease|inFlightSnapshots|inFlightPresentSignposts|testB6MissingPresentedHandlerWatchdogRecoversAndReclaimsDrawableSlotWithoutPolling' Packages/SwiftTerm/{Sources,Tests} App Packages/SSHMonKit/{Sources,Tests} scripts
rg -n 'submissionRecords\.record\(|func record\(_ ticket: TerminalRenderAccessTicket|private var tickets: \[UInt64: TerminalRenderAccessTicket\]' Packages/SwiftTerm/{Sources,Tests}
```

## 锁体逐项复核

- `TerminalRenderSurfaceTypes.swift:65` 新增 `advanceBinding` 的 tuple 锁体，仅写 sessionID、bindingGeneration 和 surfaceGeneration，返回值拷贝。删除旧归还令牌的动作锁。
- `TerminalSurfaceRenderAccess.swift:164,207,234` 三个邮箱锁体依次更新绑定、解绑、关闭状态及代次。移除快照副本清理，解绑和关闭取走区间。代次更新直接调用上述纯状态操作，未向锁内传入变更回调。颜色转换为本地数值运算。身份通知和结束区间都在锁外。
- `TerminalRenderSurfaceMailbox.swift:188` 登记在途 ID、时间、GPU 区间、目标和环记录，带出被淘汰区间。206 行撤销未提交记录并取走两个区间。
- 同文件 218 行处理 GPU 完成，更新在途、等待、统计时间和成功或失败状态，返回唤醒决定。264 行处理非屏幕完成，取出待呈现记录并更新模拟器快照和关联数据。297 行处理上屏，更新呈现状态、延迟、丢帧退避并带出观察者。保留原有代次及票据的只读状态校验，票据只读 published 快照，不等待提交授权 gate。
- 同文件 364 行 watchdog 取走已到期的呈现区间并记录丢帧和重试决定。所有区间结束、诊断上报、归还动作、通知和唤醒均在锁外。未改 Metal 提交锁，没有在修改的锁体中调用框架 API、回调或观察者。

## 测试与命令

从仓库根目录执行。沙箱内首次编译 Metal 着色器失败，使用已安装的 Xcode 及 Metal 工具链在沙箱外重跑。脚本登记的步骤名为 `swift-swiftterm`（`scripts/test-all.sh:158–160,263`）。包装脚本第 330 行的 snapshot 会运行 Git（`scripts/lib/test_all_report.py:78–93`），按派发单改用第 135–151 行的等价包测试和解析步骤。全包测试只运行一次，分步验收共用这次原始输出。

```sh
e="$PWD/docs/refactor/phase-2-evidence/render-freeze-20261223"
mkdir -p .build/spm-module-cache
metal_tc="$(xcodebuild -showComponent MetalToolchain 2>/dev/null | awk -F': ' '/^Toolchain Search Path:/{print $2}')"
if [[ -n "$metal_tc" ]]; then export EXTERNAL_TOOLCHAINS_DIR="$metal_tc"; fi
export CLANG_MODULE_CACHE_PATH="$PWD/.build/spm-module-cache" SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/spm-module-cache"
# RED 在修改生产代码前执行
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm --filter TerminalRenderOcclusionTests > "$e/red.log" 2>&1
# GREEN
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm --filter 'TerminalRenderOcclusionTests|TerminalRenderSurfaceTests' > "$e/focused.log" 2>&1
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm --filter 'TerminalRenderOcclusionTests|TerminalRenderSurfaceTests|TerminalSessionIsolationTests' > "$e/green.log" 2>&1
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm > "$e/swift-swiftterm.log" 2>&1
python3 -B scripts/lib/test_all_report.py swift "$e/swift-swiftterm.log" "$e/swift-swiftterm.tsv" swift-swiftterm
bash scripts/check-unwired-hooks.sh > "$e/unwired.log" 2>&1
```

| 证据 | 结果 |
| --- | --- |
| [red.log](../phase-2-evidence/render-freeze-20261223/red.log) | 旧代码 4 例，3 例产生 4 条失败断言，拒绝提交及模拟器对照通过，退出 1 |
| [focused.log](../phase-2-evidence/render-freeze-20261223/focused.log) | 中间验证 14/14，含 200 帧测试 |
| [green.log](../phase-2-evidence/render-freeze-20261223/green.log) | 最终定向 20/20，遮挡 6、表面 9、隔离 5，退出 0 |
| [swift-swiftterm.log](../phase-2-evidence/render-freeze-20261223/swift-swiftterm.log) · [解析明细](../phase-2-evidence/render-freeze-20261223/swift-swiftterm.tsv) | XCTest 299 项，292 通过、0 失败、7 项可选基准跳过，Swift Testing 0 项。测试与解析均退出 0。真实 macOS Metal 可见窗口恢复、多窗口迁移均通过。构建有资源包 Contents/MacOS 的 missing creator 警告 |
| [unwired.log](../phase-2-evidence/render-freeze-20261223/unwired.log) | PASS，756 文件，145 个 hook，132 已接线，13 在现有允许清单内 |

## AGY 第 2 节自查

1. 所有权检查覆盖关联对象、单例、静态可变缓存、扩展挂状态、反射与 swizzle，均未新增。drawable 扩展仅构造捕获原图层的动作。
2. 特例检查覆盖重入标志、布尔豁免、环境变量、进程类型与测试专用分支，均未新增。
3. 无新增 didSet、自回退或 reconcile 对账。
4. 无可选依赖兜底、双路径和兼容开关。没有 drawable 来源的直接目标本就没有名额，归还动作因此可空，未引入默认实现。
5. 无新增 try?、空 catch、错误转空结果。
6. 无新增中间状态或游标拼接，无定时补丁。原 watchdog 继续只针对未呈现目标重试。
7. 测试使用可控时钟和手动 GPU 事件，无 yield、sleep 或放宽断言。核验最终文字、尺寸、后续输出与名额守恒。

## 质询与未完成项

无白名单扩展请求。未运行 Git、未读取版本库元数据、未修改网络、未上传或下载工具链。现场台前调度下执行 `seq 1 200000` 的完整 App 手工复测尚未进行。以上为 SwiftTerm 分步结果，未生成全量门禁 summary，direct / mas 双轨按派发单由 Claude 运行。

## 返工

按 Claude 裁定只处理 drawable 池超时后的退避起点。上述行号和测试数为首轮记录，本节为返工增量。

- 生产代码仅改 `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurface.swift:292–296`。原先在获取前取时间，阻塞 1 秒会耗尽最长 250 毫秒的退避。在 `.unavailable` 返回处读取一次 `scheduler.clock.now`，把同一个 `returnedAt` 传给 `recordTransientFailure` 和 `finishTick`。其他路径不变。
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderOcclusionTests.swift:38–105` 通过同一个 `TerminalRenderThreadRuntime` 驱动两窗格。假源让前两次获取各消耗 1 秒假时间后返回不可用。首次返回后第 7 毫秒，由 B 的输出唤醒整窗，断言 B 已显示文字且 A 没有再次取 drawable。第 8 毫秒 A 才重试，第二次返回后第 15 毫秒仍不获取，第 16 毫秒恢复提交并显示原输出。
- [RED](../phase-2-evidence/render-freeze-20261223/rework-red.log#L13) 修改生产代码前运行，1 例 5 条断言失败。B 唤醒时 A 的获取次数已从 1 变为 2，整轮结束时距首次返回已过 1007 毫秒。[GREEN](../phase-2-evidence/render-freeze-20261223/rework-green.log) 同一测试 1/1 通过。
- 自查无新增或修改锁体、标志位、定时器、特殊生产分支、状态副本、回退路径、吞错或真实时间等待。无删除符号。两个 Swift 文件分别为 500 和 222 行。重入绑定、迟到上屏快照及 `update` 锁内闭包按裁定保留在 BACKLOG。
- 同窗仍串行执行，单次 `nextDrawable()` 正在阻塞时其他窗格仍须等待。本轮验证的是获取返回后退避期间的同窗出帧，未实测真实系统池耗尽。

沿用上节的工具链及缓存环境，以下定向命令在生产修改前后各执行一次，日志分别为 `rework-red.log` 和 `rework-green.log`。

```sh
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm --filter TerminalRenderOcclusionTests.testDrawableTimeoutBackoffStartsAtReturnAndLetsSiblingRender
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm > "$e/rework-swift-swiftterm.log" 2>&1
python3 -B scripts/lib/test_all_report.py swift "$e/rework-swift-swiftterm.log" "$e/rework-swift-swiftterm.tsv" swift-swiftterm
bash scripts/check-unwired-hooks.sh > "$e/rework-unwired.log" 2>&1
```

[返工后 SwiftTerm 全包](../phase-2-evidence/render-freeze-20261223/rework-swift-swiftterm.log) 共 300 项，[解析明细](../phase-2-evidence/render-freeze-20261223/rework-swift-swiftterm.tsv) 为 293 通过、0 失败、7 项基准跳过。测试及解析均退出 0。[未接线检查](../phase-2-evidence/render-freeze-20261223/rework-unwired.log) PASS。
