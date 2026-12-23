# RENDER-idle · 已实现，待 Claude 审查

工作区：`/Users/y/data/ios/sshmon-wt/render-idle`（refactor/render-idle）。没有运行 git，没有跑全量门禁。

## 0. 结论先行：两条用例的根因不同

派发时推测「回执迟到超过 50ms 被当成丢帧」。这只对 HUD 用例成立。空闲用例的根因是另一个问题：

| 用例 | 根因 | 处理 |
| --- | --- | --- |
| HUD `testDiagnosticsModeSeparationPrivacyAndVisibleDebugHUDScreenshot` | 看门狗在**提交时**起算 50ms，到期时只要 GPU 已完成就判为丢帧。可是帧在 GPU 完成后还要在合成器队列里等几个刷新周期才回执。负载下回执晚于 50ms，于是重画一帧本来已经上屏的内容 | 改所有者：看门狗从 **GPU 完成时刻**起算，期限 500ms |
| 空闲 `testIdleStaticAndHiddenPaneProduceZeroGPUSubmissions` | 测试窗口从未上屏（`makeTestWindow` 没有 order front）。真实 Metal 对每一帧都回 `presentedTime == 0`，是确认丢帧，B6 按规格重试。这条用例能通过，只是因为假时钟循环约 1ms 跑完，抢在约 0.6ms 后到达的丢帧回执之前；负载一高，回执落进循环里，就多出提交 | 产品行为符合 B6，错的是夹具前提。改为确定性呈现的 `FakeTerminalGPUBackend`，断言不变 |

## 1. 复现统计（修复前）

负载：12 个 `yes > /dev/null`，同时机器上有其他代理在跑测试，load average 为 44–204（见 `before/uptime.txt`）。两条用例各单独连跑 20 次：

| 用例 | 通过 | 失败 | 失败形态 |
| --- | --- | --- | --- |
| HUD | 20 | 0 | — |
| 空闲 | 6 | 14 | `"2"…"10" != "1"/"2"`，Idle static pane must submit 0 frames（见 `before/failures.txt`） |

HUD 在这一轮负载下没有失败。于是再加 GPU 负载，另开 4 个循环跑 Metal 重型测试类（`gpuload.sh`），并给源码临时加了打点，打点已全部删除，`rg DBGRI` 零命中。共跑 18 次：

- 合成器回执的延迟，从提交算起 p50 为 26.6ms、p90 为 42.8ms、最大 46.9ms；从 GPU 完成算起几乎相同（p90 42.3ms）。GPU 执行本身不到 1ms，延迟几乎全在合成器。
- 抓到两次误判（`trace-hud-before-watchdog.txt`）：`watchdog id=6 ack=5 done=6`。此时 GPU 已完成，回执尚未到达。看门狗在 +50ms 判为丢帧，提交了 id=7，而 id=6 的真实回执随后在 +54ms 到达（`presented id=6 t=1560387.00…`），说明这一帧其实已经上屏。这两次误判都落在计数窗口之前，所以用例仍然通过。门禁那次 `11 != 8` 是同一机制落进了 600ms 计数窗口：每次重试的回执同样迟到，于是连锁触发。

空闲用例的打点（`trace-idle-before-offscreen-drops.txt`）里，每一帧都是 `presented id=N t=0.0` 紧跟 `dropped`，没有任何一次看门狗触发。

## 2. 根因（修复前的文件:行）

HUD 用例：
- `TerminalRenderSurface.swift:432`：在提交时调用 `markFrameSubmitted(armWatchdog:)` 布防看门狗。
- `TerminalFrameScheduler.swift:93`：期限默认 `.milliseconds(50)`，大约等于 60Hz 下 3 个可绘制对象的正常合成延迟，正好压在正常值的边界上。
- `TerminalPresentationDemand.swift:54-61`：看门狗到期时，唯一的「还在进行」证据是 `mailbox.hasActiveGPUWork`（`TerminalRenderSurfaceMailbox.swift:84`）。而 `activeSubmissionIDs` 在 GPU 完成时就清空了（`:193`），合成器排队阶段不算在内，所以回执迟到被当作丢帧，触发 `demand.retry()`。
- 放大因素：真实呈现回执不唤醒渲染线程（`TerminalRenderSurface.swift:460-464` 只在丢帧时唤醒）。空闲时确认回执要靠看门狗定时器这一次唤醒，所以**每一帧空闲提交都要和 50ms 竞速一次**。

空闲用例：
- `MacTerminalSurfaceHostTests.swift:93-109`：测试窗口从未上屏，每帧回执都是 `presentedTime == 0`。
- `TerminalPresentationDemand.swift:51-53`：`droppedID == id` 时按 B6 重试。这是规格行为（RENDER-cadence「丢帧无新输出也重试」）。

## 3. 修法（在所有者处）

新的语义：只有「GPU 已完成」并且「从完成算起满一个期限仍没有回执」，才判为回执丢失。GPU 仍在执行时不算丢帧，在合成器里排队时也不算。

- `TerminalRenderSurfaceMailbox.swift:30,43,153,222`：邮箱本来就记录 `lastCompletedSuccessSubmissionID`，现在同时记录这次完成的 `event.completedTime`，经 `DrainedControl.completedSuccessTime` 交给渲染线程。锁内只写自身状态。
- `TerminalFrameScheduler.swift:280-285`：用一个函数 `consumeOverduePresentationReceipt(gpuCompletedAt:at:)` 替换 `armPresentationWatchdog` 和 `consumeExpiredPresentationWatchdog` 两个函数。到期时计算 `overdueAt = (GPU 完成时刻 ?? now) + 期限`：GPU 已完成且已过 `overdueAt`，判为丢失；否则把截止时间移到 `overdueAt`，GPU 未完成时就是 now + 期限。截止时间由调度器独占，锚点来自邮箱的完成回执，状态只有一份。
- `TerminalPresentationDemand.swift:54-56`：删除 `hasActiveGPUWork` 分支和重新布防分支，改为一次调用。
- `TerminalFrameScheduler.swift:62-66,97`：期限从 50ms 改为 500ms，并在注释里写明语义。理由如下：
  - 60Hz 下 3 个可绘制对象的合成延迟约 50ms，30Hz 低功耗下约 100ms，24Hz 下约 125ms；500ms 留出 4 倍以上余量给负载下的回调投递。
  - 500ms 与现有的丢帧退避上限、活跃窗口上限一致，没有新增魔数量级。
  - 它只限制「回执真的丢了」时的恢复速度。新内容不受影响，因为 demand 的新版本会立即就绪并提交，RENDER-cadence「≤ 2 个刷新周期 + 50ms」的上屏保证不变（`testSilentDisplayLink…` 通过）。
- 代价：空闲时一帧的确认唤醒从 +50ms 推迟到 +500ms，仍然只有一次，回执丢失时恢复也晚 450ms。

不是固定小值随负载失效：期限的起点是 GPU 完成这个真实事件，长度覆盖合成器队列的最坏情况，而不是压在正常延迟上。

空闲用例的夹具（`MacTerminalSurfaceHostTests.swift:449-453`）：后端从真实 `TerminalMetalRenderer` 改为 `FakeTerminalGPUBackend(clock:)`。后者同步完成并回真实的 `presentedTime`，符合「空闲 = 最新帧已上屏」这个前提。断言一条没改，也没有加等待或特判。真实 Metal、真实上屏窗口、真实时钟下的空闲零提交，仍由 HUD 用例覆盖。

## 4. 删除的符号

- `TerminalFrameScheduler.armPresentationWatchdog(at:)`（public）
- `TerminalFrameScheduler.consumeExpiredPresentationWatchdog(at:)`（public）
- `TerminalSurfaceMailbox.hasActiveGPUWork`

```sh
rg --no-ignore -n 'hasActiveGPUWork|armPresentationWatchdog|consumeExpiredPresentationWatchdog' App Packages/SwiftTerm/Sources Packages/SwiftTerm/Tests Packages/SSHMonKit/Sources Packages/SSHMonKit/Tests -g '*.swift'
# 零命中（rg exit=1）
```

## 5. 改动文件

- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalFrameScheduler.swift`（491 行）
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift`（353 行）
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalPresentationDemand.swift`（62 行）
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderOcclusionTests.swift`：新增两条用例（321 行）
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderTestDoubles.swift`：`finishCompletionOnly` 保留回执，新增 `finishPresentationOnly`（500 行）
- `Packages/SwiftTerm/Tests/SwiftTermTests/MacTerminalSurfaceHostTests.swift`：空闲用例夹具（500 行）

## 6. 新增用例与 RED / GREEN

- `testLatePresentationReceiptAfterGPUCompletionIsNotADrop`：GPU 完成后过 120ms 回执才到。期望不重试，回执到达后没有定时器，提交数为 1，快照为原内容。
- `testLostReceiptRetriesOneTimeoutAfterSlowGPUCompletion`：GPU 执行超过期限，回执始终不来。期望 GPU 忙时不重试，完成时不重试，在「完成 + 期限 − 1ms」时不重试并且截止时间恰为「完成 + 期限」，到「完成 + 期限」时重试一次，重试上屏后不再有定时器。

RED：把源码临时还原为旧逻辑后运行（`red-receipt-tests.log`），12 条用例中 6 处失败：
- 迟到回执被重试（`submitted(... submissionID: 211)` - A late receipt is not a drop），提交数为 2，原快照丢失为 nil。原因是 `recordMissingPresentation` 抽走了快照，迟到的真回执无法再发布。
- GPU 慢时一完成就立即重试（`submitted(... 213)` - Completion is not a drop）。

第二条用例的末段断言后来改写过，从读取截止时间改为在「完成 + 期限 − 1ms」和「完成 + 期限」两个时刻检查行为。RED 失败点「Completion is not a drop」在被改写的断言之前，没有变。

GREEN：

```sh
source scratchpad/env.sh   # 与 scripts/test-all.sh 相同的 EXTERNAL_TOOLCHAINS_DIR、模块缓存和 --scratch-path .build/spm-swiftterm
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm --filter 'Render|Scheduler|Occlusion|Surface|Diagnostics'
#  Executed 146 tests, with 5 tests skipped and 0 failures   → swiftterm-render-scope.log
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm --skip-build
#  Executed 304 tests, with 7 tests skipped and 0 failures   → swiftterm-all.log
```

146 条里包含 `TerminalRenderOcclusionTests` 的全部 11 条，其中有 RENDER-cadence 的永不回调时钟红测 `testSilentDisplayLinkAfterDropPresentsLatestOutputAndFontThenSleeps`。还包含 `testB6GPUCompletionReturnsSlotAndWatchdogRetriesMissingPresentationWithoutPolling`、B6 丢帧和退避各用例，以及 `MacTerminalSurface*`、`TerminalRenderIntegration*`。

App 定向测试：

```sh
TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)" \
xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/render-idle/Xcode -clonedSourcePackagesDirPath .build/render-idle/packages \
  -packageCachePath .build/render-idle/package-cache -resultBundlePath .build/render-idle/app-occlusion.xcresult \
  -IDEPackageSupportDisableManifestSandbox=YES CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=NO SSHMON_SKIP_PREACTION_SYNC=1 test \
  -only-testing:SSHMonAppTests/TerminalCursorAndRenderLifecycleTests -only-testing:SSHMonAppTests/MacTerminalHostContractsTests
#  Executed 8 tests, with 0 failures ** TEST SUCCEEDED **   → app-render-occlusion.log
```

其中包括 `testAppReactivationWithoutOcclusionNotificationRestoresWindowCadence` 和 `testCadenceSurvivesPaneRemovalAndContentRootReplacement`。临时数据目录用后已删除。

## 7. 负载下各 20 次（修复后）

| 负载 | HUD | 空闲 | 证据 |
| --- | --- | --- | --- |
| 12 个 `yes`，load 12.9–138.8 | 20/20 | 20/20 | `after/` |
| 12 个 `yes` 加 4 个 Metal 测试循环，load 20.6–287.2 | 20/20 | 20/20 | `after-gpu/` |

负载进程（`yes`、`gpuload.sh` 及其派生的 `swift test`）均已结束，`pgrep` 无残留。

## 8. 自查（AGY-CODE-RULES 第 2 节）

- 绕过所有权：无。没有关联对象、单例或全局表。完成时间存放在已有的邮箱状态里，截止时间仍由调度器独占。
- 豁免与特例：无。没有新增布尔参数、环境分支或测试分支，反而删掉了 `hasActiveGPUWork` 分支和重新布防分支。
- 事后对账：无。没有 `didSet` 或 `reconcile`。
- 可选依赖回退：`gpuCompletedAt ?? now` 不是回退。它表达的是「GPU 还没完成，从现在起再等一个期限」，属于语义本身，不是缺失依赖时的默认值。
- 吞错：无。没有 `try?` 和空 `catch`。
- 暂态拼凑：无新增标志。丢失判定由「完成时刻 + 期限」一个值得出。
- 测试补丁：没有放宽断言，没有 sleep 或 yield。空闲用例只换了后端，理由见第 3 节，请 Claude 裁定。
- 锁内：`handleGPUCompletion` 锁体内新增的只是写入 `box.lastCompletedSuccessTime`（自身状态）；`drainControl` 锁体内新增的只是读取它。

## 9. 质询 / 未完成项

1. **空闲用例的夹具改动需要 Claude 裁定**。不换后端的另一种做法，是把窗口 order front，再等真实回执到达后才进入空闲阶段。但真实合成器回执是实时的，而用例用的是假时钟，任何基于时间的看门狗都会和它竞速，还需要在测试里加等待，这是派发明确禁止的。所以选了确定性后端。
2. **产品问题，建议进 BACKLOG（P2）**：窗口不在屏幕上但策略仍可渲染时（锁屏且 `isAppActive` 仍为真，HUD 用例的注释已承认这一点；或者窗口被 order out），B6 会以最长 500ms 的退避**永远**重试同一版本，每个面板空闲时每秒约 2 次 GPU 提交。这与「空闲零提交」相冲突。修法属于策略层（例如把「窗口不在屏幕上」并入 `isRenderable`，或者在连续丢帧后等可见性变化再重试），超出本卡范围，没有动。
3. 取舍：回执真丢失时恢复变慢（GPU 完成后 500ms），空闲确认唤醒推迟到 +500ms。
