WARNING: This thread is configured to ask a human for approval. `codex exec` runs non-interactively and immediately rejects approval requests it receives.
- To review requests yourself, run this turn from the TUI.
- To change the thread's saved reviewer, pass `--config 'approvals_reviewer="auto_review"'` to `codex exec resume`.
- To disable approval prompts for this and future turns, pass `--config 'approval_policy="never"'` to `codex exec resume`.
OpenAI Codex v0.177.1
--------
workdir: /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
model: gpt-6.3-astra
provider: openai
approval: on-request
sandbox: read-only
reasoning effort: low
reasoning summaries: none
session id: 01a2ad77-5c58-78b2-8be3-2477c7b7aff9
--------
user
You are performing **Round 2 adversarial code review** of **TERM-size-B** in the current git worktree (`/Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7`).

IMPORTANT: You are strictly READ-ONLY. Do NOT modify any files.

## Context
Round 1 review (`docs/refactor/dispatch/TERM-size-B-review-codex.last.md`) returned `REQUEST_CHANGES` with `P0: 0 | P1: 7 | P2: 7`.
All 7 P1s and 7 P2s have been structurally addressed without patches:

1. **P1 #1 (Unconfirmed claim polluting reconnect size)**: Removed `self.size = size` from `AirTTYTerminalAttachment.claimControl` (`AirTTYTerminalAttachment+Input.swift`). `attachment.resize(_:token:)` is now the sole reconnect-size mutator. Added `TerminalAuthoritativeSizeAdmissionTests.testUnconfirmedClaimDisconnectPreserves80x24WhileConfirmedPromotionSyncs120x40AcrossReconnect` proving BOTH (a) unconfirmed claim + disconnect preserves `80×24` and (b) full Core+Attachment confirmed promotion triggers `requestControllerLayoutSync(force: true)` -> `resize(120×40)` -> reconnect ticket `120×40`.
2. **P1 #2 (Overflow reset retaining stale size when `baseOffset == offset && recoveryBytes == 0`)**: `AirTTYPTYFrameSplitter.applyOverflowReset` now unconditionally clears `currentOutputSize = nil` and retires pending sizes through `offset`. Covered in `TerminalAuthoritativeSizeTests`.
3. **P1 #3 (Rejected resize retry loop)**: `TerminalSessionTransportWriter.ResizeQueueState` now records `FailedResizeAttempt(layoutRevision, stamp)` on failed resize, never tight-loops, lets `drain()` return immediately after 1 attempt, and automatically retries once when a newer `localLayoutRevision`, changed admission stamp (e.g. `replayLeg` advance), or forced promotion sync arrives. Covered in `TerminalAuthoritativeSizeTests.testRejectedResizeConsumesOnceWithoutRetryLoopAndRetriesOnReplayLegAdvance`.
4. **P1 #4 (Mid-gesture demotion continuing remote mouse reporting)**: `SSHShellView+MouseAndMenu.swift` enforces live `isRemoteMouseReportingActive` at every remote dispatch boundary (wheel, drag, release), revoking cached `.remoteMouse` ownership and active remote buttons on demotion and routing remaining wheel/momentum motion locally. Covered in `MacTerminalViewportPanningTests`.
5. **P1 #5 (Zero-delta `.began` + horizontal gesture leaking remote wheel)**: `SSHShellView+MouseAndMenu.swift` defers directional classification on zero-delta `.began`/`.mayBegin` until first meaningful movement and routes horizontal-dominant (`abs(deltaX) > abs(deltaY)`) locally independent of `canPanHorizontally`. Covered in `MacTerminalViewportPanningTests`.
6. **P1 #6 (Pre-presentation consecutive pan deltas lost)**: `MacTerminalPresentationSink.adjustViewportPanOffset(deltaX:deltaY:)` + `MacTerminalSurfaceView.liveViewportTransform` accumulate incremental pan deltas against live `presentationState.transform.panOffset` rather than stale `latestPresentedSnapshot`. Covered on both `SSHShellView` and real `MacTerminalSurfaceView` in `MacTerminalViewportPanningTests`.
7. **P1 #7 (SGR-Pixel including viewport padding)**: Added `TerminalPresentedSnapshot.mouseCoordinates(atViewPoint:)` subtracting `contentInsets.leading` and `layout.rowTopPoints(viewportRow: 0)` and clamping to authoritative grid; fallback also subtracts insets and clamps to authoritative `driver?.state.gridSize`. Covered in both `TerminalViewportTransformTests` and `MacTerminalViewportPanningTests`.
8. **P2 #1–#7**:
   - P2 #1: `AirTTYClientPTY` now stamps `initialControl.arbitrationEpoch = 1` matching splitter; asserted on real socket in `TerminalAuthoritativeSizeTests` & `TerminalAuthoritativeSizeAdmissionTests`.
   - P2 #2: `TerminalGuardConfigurationCommitResult` now exposes `scrollbackChanged`; remote `drainPendingConfiguration` only calls `checkpointController.markDirty` when `commit.gridChanged || commit.scrollbackChanged`. Asserted `dirtySequence` unchanged on shared theme switch!
   - P2 #3: `applyLocalViewportPan` settles `.interactiveGesture(false)` unconditionally on `.ended`/`.cancelled`/momentum-ended/discrete wheel. Covered in `MacTerminalViewportPanningTests`.
   - P2 #4: Removed racing `sizeChanged` direct mutation of `columns`/`rows` in `SSHTerminalSession+Lifecycle.swift`; unified into single `syncDisplayedDimensions()` helper projecting from `remoteGridSize ?? localViewportCapacity`.
   - P2 #5: `FakePTYHandle` evaluates `claim.matches` and `token.isCurrent()` outside `lock`; `FakeTerminalPTYTransport` requires exact positive `arbitrationEpoch == expectedArbitrationEpoch` without epoch-0 wildcard.
   - P2 #6: Eliminated `try?` in wire barriers (explicit `XCTFail`), deterministic interleaving waits, col-159 selection + IME geometry assertions, real BGRA pixel assertions for Metal GPU scissor clipping + Kitty image + empty-scissor zero-leak, wired `"接管控制"` banner + takeover test.
   - P2 #7: Split `TerminalAuthoritativeSizeTests.swift` (358L) + `TerminalAuthoritativeSizeAdmissionTests.swift` (350L).

## Your Task
1. Inspect the updated uncommitted diff (`git diff HEAD`) and the 8 new TERM-size-B files (including new `TerminalAuthoritativeSizeAdmissionTests.swift`).
2. Verify EVERY SINGLE ONE of Round 1's 7 P1s and 7 P2s against the actual code — check for edge cases, subtle races, lock inversions, sign errors, or regressions introduced by the Round 2 fixes!
3. Confirm ZERO TERM-size-A protected files were modified.

## Output Format
Start with:
`VERDICT: APPROVE` or `VERDICT: REQUEST_CHANGES`
Counts: `P0: <n> | P1: <n> | P2: <n>`

Then list verification status for R1 P1 #1–#7 and P2 #1–#7, followed by any remaining/new findings grouped by severity (`P0`, `P1`, `P2`) with exact `file:line`, counterexample, and minimal structural fix.

hook: SessionStart
hook: SessionStart Completed
hook: UserPromptSubmit
hook: UserPromptSubmit
hook: UserPromptSubmit Completed
hook: UserPromptSubmit Completed
codex
I’ll check the task boundaries and Round 1 report, then trace each fix through the diff and tests. I’ll keep the worktree read-only.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export GIT_OPTIONAL_LOCKS=0; ls -d .codegraph; head -15 docs/refactor/PLAN.md; head -10 docs/refactor/TASKS.md; git status --short; ls docs/refactor/cards/TERM-size*' in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 2638ms:
ls: .codegraph: No such file or directory
# AirTTY（原 SSH Mon）分层重构方案：连接 → 终端 → Agent CLI → Bots/编排 → 页面

> 执行方：Codex 6.1（high，Go/协议侧）+ Antigravity agy Neon（xhigh，Swift/渲染/页面侧）；大脑与审查：Claude（本会话）。分工见第 3 节，功能验收见第 4 节，页面与操作设计规范见第 5 节。每个阶段结束必须过审查门（第 2 节）才能进入下一阶段。
> 基线提交：`338fd38`（2026-12-08）。本文件即执行规格，执行方不得自行扩大范围。

---

## 0. 背景（为什么重构）

12-06 至 12-08 共 107 个提交、+22.7 万行，按 `docs/AIRTTY-MASTER-PLAN.md` 一次性铺满 M0–M5。审查发现：

1. **大量功能只有界面**：Worktree 的 create/sleep/wake/close 回调从未赋值，创建只插入假路径（`App/macOS/Workbench/Worktree/WorktreeWorkbenchStore.swift:76`）；Autopilot 的 `startRunHandler/launchRaceHandler/cancelRunHandler` 未赋值，Go `autopilot.Engine` 无生产调用；DAG 只记账不启动 Agent（`mesh/dispatch/dag.go:704`）；iOS 审批收件箱无人写入（netd 从不 POST `/api/v1/events/ingest`），iOS 调用的 `/api/v1/autopilot/runs` 服务端不存在；`sshcore.ReverseHookTunnel` 无调用方。
2. **同一件事做了多遍**：Mac 有 3 套 SSH 引擎（进程内 Go / netd IPC / 系统 ssh），引擎选择梯子在终端、监控、SFTP 各复制一份；主机信任 5 处、认证提示 4 处、重连 6 处、保活 5 处、链路状态枚举 7 种；终端会话 3 个类、输出合并器 2 份（另一处没有）、渲染器 macOS Metal 与 iOS CoreGraphics 各一套；Agent 输出解析、配额解析、PATH 增强、引擎目录在 Swift 与 Go 各一份。
3. **没有核心领域对象**：工作台是「节点→终端会话」，没有 Project/Workspace/Task；diff 批注、CI 修复、AIOps 都通过 `sendTextToActiveWorkbenchTerminal`（`WorkbenchM3Wiring.swift:291`）发给「当前选中终端」，会发错 Agent。
4. **本机 Agent 在 App 进程内 fork**（`LocalPTYProcessTransport.swift:107`），App 退出即终止；netd 的 `/v1/agent/local-pty` 未被使用。
# AirTTY 重构 · 全部任务清单（执行顺序）

> **分工（2026-12-08 用户最终调整）**：全部实现（Go + Swift）由 agy 执行，用户在 agy 中统一调度。Claude 只写接口契约卡（P1-00、P2-00、P3-00、P4-01）并审查每张卡，在 agy 中启动 Claude 审查的方法见 [`REVIEW.md`](REVIEW.md)。
>
> **执行 AI 必读**：
> 1. 先读 `AGENTS.md`（Claude）/ `GEMINI.md`（agy）与 `docs/refactor/PLAN.md`。
> 2. 在下方总表中找到**第一个状态为 ⬜ 且依赖全部为 ✅ 的、执行方是你的任务**，只做这一个。
> 3. 若该任务有独立任务卡（`cards/` 下的链接），以任务卡为准；否则以本文件该任务的小节为准。
> 4. 开始时把总表状态改为 🔄，完成后改为 🔍（待审查），写 `docs/refactor/cards/<任务号>.result.md`（格式见 AGENTS.md「完成交付」）。**不要自己改成 ✅**——只有 Claude 审查通过后才改 ✅。
> 5. 不 commit、不 push、不建分支（除非用户另行指示）；按 AGENTS.md「并行执行」用你的子 agent 拆分并行。
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-NRFMeFYR' (errno=Operation not permitted)
2026-12-25 21:50:20.233 xcodebuild[59143:118295908]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 21:50:20.399 xcodebuild[59143:118295906] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-4kKNBozK' (errno=Operation not permitted)
2026-12-25 21:50:21.105 xcodebuild[59146:118295962]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 21:50:21.250 xcodebuild[59146:118295959] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
 M App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift
 M App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift
 M App/Tests/SSHMonAppTests/MacTerminalInputTestSupport+Fixtures.swift
 M App/Tests/SSHMonAppTests/MacTerminalInputTestSupport.swift
 M App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift
 M App/iOS/Stores/TerminalStore+ColdRestore.swift
 M App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift
 M App/macOS/App/AppModel+SessionManagement.swift
 M App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift
 M App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift
 M App/macOS/Terminal/Session/SSHTerminalSession+Lifecycle.swift
 M App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift
 M App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift
 M App/macOS/Terminal/Session/SSHTerminalSessionTypes.swift
 M App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift
 M App/macOS/Terminal/TerminalView/SSHShellView+Viewport.swift
 M App/macOS/Terminal/TerminalView/SSHShellView.swift
 M App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift
 M App/macOS/Workbench/LocalPTYSession.swift
 M App/macOS/Workbench/WorkbenchLocalTerminalPane.swift
 M Packages/SSHMonKit/Benchmarks/TerminalSessionBench/main.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYClientPTY.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYControlProtocol.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYHandshake.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYStreamFrame.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Input.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalEvent.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/ConnectionWireTypes.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Connection/PTYControlWireTypes.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalEngineConfiguration.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalPTYTransport.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionConfiguration.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionControl.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionParserDriver.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionPlugin.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionRestoration.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionStreamReader.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift
 M Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift
 M Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/main.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYAttachmentSocketTestHelpers.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYGenerationAdmissionTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYPTYHandoffBarrierTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYPTYInputSafetyTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentAuthDedupTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentClause6CloseTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentClosingTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentControlTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentDrainTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentOpeningDrainTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentRecoveryEdgeTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentRecoveryTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentTests+HalfClose.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionClientSocketTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionContractRegistry.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionControlNegotiationRecoveryTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionControlNegotiationTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionGoldenRoundTripTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBackpressureTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBudgetTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYContractGoldenTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYFrameSplittingTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYProtocolTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYReplayBoundaryTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYSessionsTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionStreamTerminationTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionUnknownFieldTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/FakeTerminalPTYTransportTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointBoundedTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointDriverTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdFixture.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalEngineConfigurationTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSemanticSnapshotTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionCoreTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1ExtraTests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1Tests.swift
 M Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionTestHelpers.swift
 M Packages/SSHMonKit/Tests/SSHMonSSHMacTests/MeshCoreTests+DaemonIPC.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/Shaders.metal
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalGPUShaderABI.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalLayoutContracts.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentationContracts.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Metal/TerminalMetalSceneEncoder.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalIMEGeometryBuilder.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalOverlayBuilder.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalPresentedSnapshotBuilder.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalRowCache.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalRowMaterializer.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalRowModel.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalRowModelTransform.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalSurfaceRenderAccess.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/TerminalSurfaceSubmitter.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/TerminalGuardResize.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalHostContracts.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView+Layout.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
 M Packages/SwiftTerm/Sources/SwiftTerm/TerminalOptions.swift
 M Packages/SwiftTerm/Tests/SwiftTermTests/MacTerminalHostContractsAndFocusTests.swift
 M Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRowModelReworkTests.swift
 M Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRowModelTests.swift
 M mesh/conn/WIRE.md
 M mesh/conn/pty_contract_test.go
?? .agents/skills/emil-animation-vocabulary/
?? .agents/skills/emil-apple-design/
?? .agents/skills/emil-break-ui/
?? .agents/skills/emil-choreograph/
?? .agents/skills/emil-gestures/
?? .agents/skills/emil-interrupt-ui/
?? .agents/skills/emil-remove-animations/
?? .agents/skills/emil-review-animations/
?? .agents/skills/emil-write-swift/
?? App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift
?? Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionAdmissionTypes.swift
?? Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift
?? Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift
?? Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift
?? Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift
?? Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift
?? docs/refactor/cards/TERM-size-contract.md
?? docs/refactor/dispatch/TERM-observer-size-card-codex.last.md
?? docs/refactor/dispatch/TERM-observer-size-card-codex.md
?? docs/refactor/dispatch/TERM-size-A-card-codex.last.md
?? docs/refactor/dispatch/TERM-size-A-card-codex.md
?? docs/refactor/dispatch/TERM-size-B-review-codex.last.md
?? docs/refactor/dispatch/TERM-size-B-review-codex.md
?? docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md
?? docs/refactor/dispatch/TERM-size-B-review-r2-codex.md
?? mesh/conn/testdata/contract/p2/pty.control.outputSize.json
docs/refactor/cards/TERM-size-A.result.md
docs/refactor/cards/TERM-size-contract.md

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export GIT_OPTIONAL_LOCKS=0; cat docs/refactor/dispatch/TERM-size-B-review-codex.last.md; head -25 docs/refactor/dispatch/TERM-size-B-review-codex.md; head -16 docs/refactor/cards/TERM-size-A.result.md' in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 7 | P2: 7

## P0

None.

## P1

### 1. An unconfirmed claim pollutes the reconnect size

**Location:** `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Input.swift:128–135`

`claimControl` assigns `self.size` immediately after the claim frame is written. A successful socket write does not establish that the host accepted the claim.

**Counterexample:** An observer attached at `80×24` requests control at `120×40`. The frame is written, but the connection drops before the host processes it. The next attachment opens at `120×40` despite no confirmed promotion.

The new test at `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:467–478` explicitly asserts this incorrect behavior without delivering a promotion.

**Structural fix:** Remove the size assignment from `claimControl`. Keep the successful, current `resize` path as the sole reconnect-size mutation. Test both disconnect-before-promotion and confirmed-promotion reconnect through Core.

### 2. Overflow reset can retain stale authoritative dimensions

**Location:** `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift:159–179`

Size invalidation occurs only when `baseOffset > offset` or `recoveryBytes > 0`.

**Counterexample:** Establish size `94×37` at offset 100, receive `overflow_reset(baseOffset: 100, recoveryBytes: 0)`, then receive real data without a new `outputSize`. The splitter accepts it using the old size because `currentOutputSize` remains populated.

This violates the frozen reset invariant and the newly updated `WIRE.md`.

**Structural fix:** Unconditionally invalidate `currentOutputSize` on every accepted overflow reset. Perform boundary retirement independently of whether the reset advances the real cursor or carries synthetic bytes.

### 3. A rejected resize can enter an unbounded retry loop

**Location:** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:162–183, 288–298`

After `transport.resize` returns `false`, the writer recreates its pending request whenever the revision remains unsubmitted and Core still considers the attachment writable.

**Counterexample:** Connection advances its replay leg while Core consumption is paused. The old resize repeatedly fails Activity admission. Core's unchanged snapshot immediately admits the same request again, producing a tight asynchronous retry loop until Core catches up. A transport that persistently returns `false` can prevent `drain()` from completing.

**Structural fix:** Consume the failed attempt once. Rearm only when a newer layout revision, changed admission identity, or explicit controller synchronization supplies a new reason to send. Preserve the unsubmitted revision without continuously rescheduling it.

### 4. Gesture ownership can continue remote reporting after demotion

**Location:** `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:31–76, 127–142, 295–331`

Mouse authorization is evaluated when the scroll destination is selected. Subsequent events use the cached `.remoteMouse` destination without checking the current permission. Active mouse-button drag and release paths have the same problem.

**Counterexample:** Begin a vertical wheel gesture as a writable TUI controller. Become a read-only observer during momentum. Subsequent wheel events still call `driver.send(.mouse(...))` and bypass local panning.

Core may reject the write, but the observer still loses the required local interaction.

**Structural fix:** Make current mouse-reporting authorization an invariant at the remote dispatch boundary. On revocation, invalidate remote gesture ownership and active remote buttons, then route remaining wheel motion locally.

### 5. Horizontal gesture classification can forward unintended remote wheel input

**Location:** `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:31–44, 58–67`

Horizontal ownership requires both `canPanHorizontally` and an extra `abs(deltaX) > 0.1` threshold. A zero-delta trackpad begin also locks ownership to remote mouse before the gesture has established direction.

**Counterexample:** A writable mouse-reporting TUI receives a zero-delta `.began`, followed by `.changed` with `deltaX = -80`, `deltaY = -4`. The cached destination remains remote and the vertical component can generate remote wheel input.

The same misrouting occurs for horizontal-dominant gestures when the grid has no horizontal overflow.

**Structural fix:** Resolve directional ownership on the first meaningful movement. Apply the coordinator's horizontal-dominance rule independently of available pan distance. Clamp the resulting local movement separately.

### 6. Panning loses deltas between rendered frames

**Location:**  
- `App/macOS/Terminal/TerminalView/SSHShellView+Viewport.swift:96–116`
- `App/macOS/Terminal/TerminalView/SSHShellView.swift:149–157`
- `Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView+Layout.swift:18–43`

Each incremental pan starts from the latest **presented** snapshot, while the requested offset is written into `presentationState.transform.panOffset`.

**Counterexample:** Starting at zero, two horizontal deltas of `-20 pt` arrive before another frame is presented. Both compute a target of `20 pt`. The second update is discarded as unchanged. The requested movement should total `40 pt`.

At a vertical boundary, this also makes the residual scrollback calculation incorrect.

**Structural fix:** Let the surface own incremental pan accumulation against its latest requested offset. Clamp against current geometry and return the actual consumed delta to the shell. Use the presented snapshot for presented-frame hit testing.

### 7. SGR-Pixel coordinates include viewport padding

**Location:** `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:334–351`

`viewToGrid` returns coordinates in the unscaled layout coordinate system, including the content origin. The mouse encoder multiplies those coordinates directly by backing scale.

**Counterexample:** With a `12 pt` leading inset at `2×`, a click at the first grid pixel reports approximately pixel X `24` instead of `0`. The cell hit correctly resolves column zero, so cell and SGR-Pixel coordinates disagree.

The fallback also uses untransformed local capacity when snapshot hit testing fails.

**Structural fix:** Derive cell and pixel coordinates from one authoritative snapshot conversion. Subtract the grid origin, account for the row transform, and clamp to the authoritative grid before encoding.

## P2

### 1. Initial arbitration epoch is minted but never delivered

**Location:**  
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift:76–78`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYClientPTY.swift:146`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift:329–343`

The splitter stamps initial control with epoch `1`, but the actual handshake exposes `session.control`. Attachment forwards that unstamped value.

Core currently reconstructs epoch `1` through its synthetic-fixture fallback. Production therefore depends on the fallback that the specification reserves for test doubles.

**Structural fix:** Export the splitter-minted initial control through the handshake and assert the epoch on the first real socket-delivered `.controlChanged`.

### 2. Remote appearance configuration dirties checkpoints

**Location:** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionConfiguration.swift:211–225`

The remote configuration path calls `checkpointController.markDirty` whenever `commit.anythingChanged` is true. That includes palette, cursor-style and cell-metric changes.

**Counterexample:** Switching the shared observer's theme with unchanged capacity preserves the grid and sends no resize, but still dirties the checkpoint.

**Structural fix:** Separate presentation invalidation from checkpoint-relevant mutations. Add a checkpoint dirty-state or save-count assertion to the theme-only test.

### 3. Gesture completion can leave interactive rendering active

**Location:**  
- `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:80–101`
- `App/macOS/Terminal/TerminalView/SSHShellView+Viewport.swift:110–116`

Pan updates publish `.interactiveGesture(!ended)` only when movement occurs. A zero-delta terminal event or an event already clamped at the pan boundary skips the update. Discrete wheel events also have no explicit gesture-ending phase.

**Counterexample:** Pan once on an alternate screen, then receive `.ended` with zero movement. The rendering scheduler can retain interactive state indefinitely.

**Structural fix:** Settle interaction lifecycle independently of consumed movement, including cancellation, momentum completion and discrete events.

### 4. SSH dimension projection retains duplicate mutable state

**Location:**  
- `App/macOS/Terminal/Session/SSHTerminalSessionTypes.swift:127–130`
- `App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift:26–33, 112–127`
- `App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:149–168`
- `App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:396–399`

The SSH session stores both local and displayed dimensions while also exposing `core.state.gridSize`. Several callbacks independently reconcile those values.

**Counterexample:** A host size notification updates the displayed dimensions before the coalesced Core snapshot is published. A viewport callback can subsequently copy the previous Core dimensions back into the display cache.

**Structural fix:** Derive displayed columns and rows from the authoritative Core grid while attached, with local capacity as the detached fallback. Remove the independent displayed-size reconciliation paths.

### 5. Test doubles violate lock discipline and weaken admission identity

**Location:**  
- `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:224–232, 354–362`
- `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift:121–129`

`FakePTYHandle` invokes `claim.matches` and `token.isCurrent()` while holding its own lock. Both can invoke external closures. `FakeTerminalPTYTransport` additionally treats epoch zero as a wildcard.

**Counterexample:** A currentness closure re-enters a lock-protected fake property, causing a nonrecursive lock deadlock. Separately, an unstamped control request can pass a fake admission check that production would reject.

**Structural fix:** Capture internal identity under lock, evaluate external currentness outside it, and validate the captured identity during the final internal update. Require actual epoch equality in the fake.

### 6. Acceptance tests do not establish several claimed behaviors

**Location:**  
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:172–199, 226, 281, 367, 467–478`
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift:10–60, 165–233`
- `App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift:103–177`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:205`

The new coverage has material gaps:

- Configuration interleavings rely on independent MainActor task scheduling.
- Wire barrier timeouts are swallowed with `try?`.
- The reconnect test treats wire submission as confirmed promotion.
- The column-159 test checks links and hit testing, but does not exercise selection or IME at that column.
- Cross-scale tests construct DEC and Kitty fixtures without asserting their rendered pixels. The Metal test checks buffer dimensions and nonemptiness, which also pass for an entirely blank render.
- The empty-scissor test does not verify zero draws or unchanged clear pixels.
- Mac tests use discrete synthetic events and omit momentum, mid-gesture demotion and consecutive pre-presentation deltas.
- The banner test exercises string helpers without verifying the takeover action.

**Structural fix:** Use deterministic admission and parser barriers that fail explicitly on timeout. Exercise the production promotion path, assert pixel locations and clipping against captured output, and test complete gesture sequences and wired takeover behavior.

### 7. The new authoritative-size test file exceeds the hard file limit

**Location:** `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:501–645`

The new file is **645 lines**, exceeding the 500-line limit. Other touched files also exceed the limit, including `TerminalEngineConfigurationTests.swift:536`, `TerminalSessionTestHelpers.swift:527`, and `ConnectionPTYReplayBoundaryTests.swift:526`.

**Structural fix:** Split the new tests by protocol splitting, admission/reconnect and Core configuration behavior. Extract shared fixtures where necessary. Obtain coordinator approval for additional files outside the frozen whitelist.

## Scope and verification

- Confirmed `HEAD` is `4b40f023`, with parents `7a330ee3` and `b79f3165`.
- **Zero TERM-size-A protected files were modified.**
- Inspected the uncommitted diff and all seven requested new files.
- The strict size decoding, capability registration, twentieth golden, replay-leg invalidation, multi-boundary splitting, hosted DECCOLM guard, 32-byte shader ABI and GPU scissor implementation appear consistent with the reviewed contract.
- The worktree also contains changes outside the frozen B whitelist, including `TerminalSessionPlugin.swift`, `LocalPTYSession.swift` and additional test files. The requested Mac behavior explains some of these changes, but the expanded ownership should be recorded explicitly.

**Verification limitation:** This was a strictly read-only static review. I did not run builds, tests, Metal captures or acceptance gates, and made no file changes.WARNING: This thread is configured to ask a human for approval. `codex exec` runs non-interactively and immediately rejects approval requests it receives.
- To review requests yourself, run this turn from the TUI.
- To change the thread's saved reviewer, pass `--config 'approvals_reviewer="auto_review"'` to `codex exec resume`.
- To disable approval prompts for this and future turns, pass `--config 'approval_policy="never"'` to `codex exec resume`.
OpenAI Codex v0.177.1
--------
workdir: /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
model: gpt-6.3-astra
provider: openai
approval: on-request
sandbox: read-only
reasoning effort: low
reasoning summaries: none
session id: 01a2ad63-cf10-71e0-ac39-0596dc0d52b7
--------
user
You are performing an adversarial code review of **TERM-size-B** in the current git worktree (`/Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7`).

IMPORTANT: You are strictly READ-ONLY. Do NOT modify any files.

## Reference Specs & Rules (read first)
1. `AGENTS.md` (especially #1–8 and the "杜绝打补丁" structural discipline)
2. `docs/refactor/cards/AGY-CODE-RULES.md`
3. `docs/refactor/cards/TERM-size-contract.md`
4. `/tmp/airtty-term-size-bc-final-specs.md` (§二 TERM-size-B spec, Codex R6 APPROVE)
# TERM-size-A · 已实现，待审查

卡片要求一个尺寸提交入口，成功后按当前输出头记录实际应用值，并沿用 `outputGeneration` 的边界切分来宣告。
实现把尺寸边界放在会话上，附着只记住自己已经宣告到哪一版。创建时的尺寸在第一条输出字节前宣告；之后的提交即使没有新字节也立刻宣告。同一偏移只留最后一次。尺寸边界与代次边界落在同一偏移时，顺序是 `outputSize`、`outputGeneration`、随后的字节。
代价是每个附着多记一个已确认的尺寸版本，以及 `Handle` 不能改时用类型断言读取实际应用值。没有做「逐字节按产生时尺寸」；契约已裁定终点线与本机终端相同。

## 唯一入口

`Session.CommitSize`（`mesh/ptyhost/size.go:159`）是会话权威尺寸的唯一修改入口。它先按平台换算，拒绝 `cols < 2` 或 `rows < 1`，在 `sizeMu` 内调用 `Resize` 或 `RefreshSize`。成功后读取句柄报告的实际值，在 `s.mu` 内写入当前 `totalBytes` 处的边界并唤醒全部附着。失败返回原错误，打 `pty size commit failed` 日志，不改边界。`ErrPTYSizeDeferred` 原样返回，不记失败日志：意图已留在句柄上，重连后的成功提交才发布。尺寸与上一边界相同仍执行 PTY 调用（刷新要发 SIGWINCH / window-change），不追加边界、不发 `outputSize`。

创建时的初始边界由 `newSession`（`create.go:263–266`）按启动器已经应用的值记在偏移 0，`sizeRevision` 从 1 开始。之后的变化只走 `CommitSize`。

提出方：`inputResize`（`attach_input.go:126–134`）在 controller 或 shared 可写附着上调用；只读旁观者只更新自己的 `a.cols` / `a.rows`。非续接的 controller 附着（`attach.go:117–122`）在打开响应前提交，硬失败则结束这次附着并返回错误。认领控制权（`arbitration.go:260–269`）先提交再发 presence。续接刷新（`pump.go:41–49`）用附着自己的有效尺寸，否则用会话尺寸，以 `refresh=true` 提交。SSH 重连（`stream_pty_ssh_open.go:259–269`）在新 shell 启动前提交，使新字节落在新尺寸之后。

## 删除与替换


hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; sed -n '26,48p' docs/refactor/dispatch/TERM-size-B-review-codex.md; rg '500' docs/refactor/cards/AGY-CODE-RULES.md; cat mesh/conn/testdata/contract/p2/pty.control.outputSize.json; cd Packages/SSHMonKit/Sources/SSHMonCore; cat Terminal/TerminalSession{AdmissionTypes,EventHandler+Size}.swift; nl -ba Terminal/TerminalSessionTransportWriter.swift | sed -n '130,350p'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:

Coordinator rulings for TERM-size-B:
- Mac readable font floor: `8.0 pt`.
- Writable TUI with mouse reporting ON: Mac horizontal scroll (`abs(deltaX) > abs(deltaY)`) + `Option + scroll` pan locally; read-only observer always pans/scrolls locally and never reports remote mouse.
- Banner copy: Observer mismatch shows `"远端尺寸 \(cols)×\(rows)（由 \(holder) 控制）"` / `"远端尺寸 \(cols)×\(rows)（只读旁观）"` + wired `"接管控制"`; constrained writable shows `"实际尺寸 \(cols)×\(rows)"`.
- Lockstep contract docs included in B: `mesh/conn/WIRE.md`, `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`, `mesh/conn/pty_contract_test.go`.

## Scope to Review
Review the ENTIRE uncommitted `TERM-size-B` change set on top of merge commit `HEAD` (`4b40f023`, which merged `TERM-size-A` `b79f3165`):
- Run `git diff HEAD` (inspect production files in full, not just stat).
- Inspect all 7 new TERM-size-B files:
  1. `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`
  2. `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift`
  3. `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift`
  4. `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionAdmissionTypes.swift`
  5. `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift`
  6. `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift`
  7. `App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift`
- Confirm ZERO TERM-size-A files were modified (`mesh/proto/*`, `mesh/ptyhost/*`, `mesh/connsvc/*`, `mesh/conn/wire_pty.go`, `mesh/conn/testdata/contract/p2-{09,11}/hello*.json`).

## Adversarial Audit Checklist
Hunt specifically for:
1. **Protocol / Wire / Splitter**: strict `outputSize` decoding (`cols >= 2`, `rows >= 1`, `<= 65535`, `atOffset` required including explicit `0`), `pty.outputSize` capability enforcement, data-before-outputSize non-retryable protocol error, multi-boundary splitting + `replayEnded` ordering, `overflow_reset` & `replay_boundary` size invalidation, zero-output exit allowed, `WIRE.md` + 20th golden + Go & Swift golden test lockstep.
- 单个 Swift 文件 ≤ 500 行（SwiftUI 视图目标 ≤ 350）；新增大块逻辑拆独立文件。
{
  "type": "outputSize",
  "cols": 94,
  "rows": 37,
  "atOffset": 0
}
import Foundation

/// Identity installed with the displayed frame. Permission itself belongs to delivered.
struct WriteAdmissionStamp: Sendable, Equatable {
    var handleID: String?
    var attachEpoch: UInt64 = 0
    var sessionID: String?
    var writableGeneration: UInt64?
    var generationEpoch: UInt64 = 0
    var permissionEpoch: UInt64 = 0
    var online = false
    var inReplay = false
    var connectionEpoch: UInt64 = 0
    /// Connection-minted replay leg carried verbatim from `.attached` (0) and `.replayLegChanged`.
    var replayLeg: UInt64 = 0

    var attachmentStamp: AttachmentIdentityStamp? {
        guard online, let sessionID, let generation = writableGeneration else { return nil }
        return AttachmentIdentityStamp(
            attachEpoch: attachEpoch,
            handleID: handleID,
            sessionID: sessionID,
            generation: generation,
            generationEpoch: generationEpoch
        )
    }
}

struct AttachmentIdentityStamp: Sendable, Equatable {
    let attachEpoch: UInt64
    let handleID: String?
    let sessionID: String
    let generation: UInt64
    let generationEpoch: UInt64
}

struct TerminalControlTarget: Sendable, Equatable {
    let sessionID: String
    let generation: UInt64
    let attachEpoch: UInt64
    let generationEpoch: UInt64
    let connectionEpoch: UInt64
    let replayLeg: UInt64
}

struct TerminalControlAdmission: Sendable, Equatable {
    let target: TerminalControlTarget
    let role: AirTTYPTYControlState.Role
    let arbitrationEpoch: UInt64
}

struct WriteAdmission: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case user, reply(generation: UInt64?), delivery, resize
    }

    let kind: Kind
    let stamp: WriteAdmissionStamp

    var sessionID: String? { stamp.sessionID }
    var generation: UInt64? { stamp.writableGeneration }
    var attachmentStamp: AttachmentIdentityStamp? { stamp.attachmentStamp }
    var immediateSessionID: String? {
        switch kind {
        case .reply, .delivery: sessionID
        case .user, .resize: nil
        }
    }
}

struct WriteAdmissionSnapshot: Sendable, Equatable {
    let isOpen: Bool
    let current: WriteAdmissionStamp
    let writable: Bool

    var permitsUnboundReservation: Bool { isOpen && current.attachEpoch == 0 }

    func capture(_ kind: WriteAdmission.Kind, from stamp: WriteAdmissionStamp) -> WriteAdmission? {
        let admission = WriteAdmission(kind: kind, stamp: stamp)
        return validate(admission) == nil ? admission : nil
    }

    var currentAttachmentStamp: AttachmentIdentityStamp? { current.attachmentStamp }

    func captureAttachmentIdentity(from stamp: WriteAdmissionStamp) -> AttachmentIdentityStamp? {
        guard let candidate = stamp.attachmentStamp, matchesAttachmentIdentity(candidate) else { return nil }
        return candidate
    }

    func matchesAttachmentIdentity(_ identity: AttachmentIdentityStamp) -> Bool {
        guard isOpen, let current = current.attachmentStamp else { return false }
        return current == identity
    }

    /// A nil rejection means valid. Only Connection decides how to queue offline input.
    func validate(_ admission: WriteAdmission) -> TerminalDeliveryRejection? {
        guard isOpen else { return .closed }
        let stamp = admission.stamp
        guard stamp.attachEpoch == current.attachEpoch, stamp.handleID == current.handleID,
              current.sessionID != nil, stamp.sessionID == current.sessionID else { return .notAttached }
        switch admission.kind {
        case .user:
            break
        case .reply, .delivery:
            guard stamp.online, current.online,
                  stamp.connectionEpoch == current.connectionEpoch else { return .notAttached }
        case .resize:
            guard !stamp.inReplay, !current.inReplay, stamp.online, current.online,
                  stamp.connectionEpoch == current.connectionEpoch,
                  stamp.replayLeg == current.replayLeg else { return .notAttached }
        }
        guard stamp.generationEpoch == current.generationEpoch,
              stamp.writableGeneration == current.writableGeneration,
              let generation = current.writableGeneration else { return .staleGeneration }
        if case .reply(let expected?) = admission.kind, expected != generation { return .staleGeneration }
        guard writable, stamp.permissionEpoch == current.permissionEpoch else { return .notWritable }
        return nil
    }
}

struct ResizeAdmissionState: Sendable, Equatable {
    let isTerminated: Bool
    let isHistoryOnly: Bool
    let parsed: WriteAdmissionStamp
    let deliveredAttachEpoch: UInt64
    let deliveredWritable: Bool
    let deliveredPermissionEpoch: UInt64
    let latestLocalLayoutSize: TerminalSize
    let localLayoutRevision: UInt64
    let lastSubmittedResizeRevision: UInt64
    let deliveredSnapshot: WriteAdmissionSnapshot
}
import Foundation
import SwiftTerm

struct TerminalSessionSnapshot: Sendable {
    let inputStamp: WriteAdmissionStamp
    let state: TerminalSessionState; let metrics: TerminalSessionMetrics
    let hostedPTYSessionID: String?
    let inputNoticeGen: UInt64; let restoreGapGen: UInt64; let shellReplacedNoticeGen: UInt64
    let restoreToken: CheckpointGrant?
    let restoreStartIntent: AirTTYTerminalOpenIntent?
}

enum TerminalSessionNoticeKind: Sendable { case inputNotice, restoreGap, shellReplacedNotice }
enum TerminalSessionSelectionComputeKind: Sendable { case word(row: Int, col: Int), line(row: Int) }
enum ParseEventOrigin: Sendable, Equatable { case remote(AirTTYTerminalOutput.Kind), remoteOutputSize, localResize, restore }

struct TerminalSessionDriverHooks: Sendable {
    let onSnapshot: @Sendable (TerminalSessionSnapshot, TerminalFeedbackBatch, (@MainActor @Sendable (Bool) -> Void)?) -> Void
    var onRevoked: (@MainActor @Sendable () -> Void)? = nil
    let onProtocolError: @Sendable (AirTTYConnError) -> Void
    let onSessionEnded: @MainActor @Sendable (Int32?, AirTTYConnError?) -> Void
}

/// Host-authoritative PTY size application, role-transition layout sync, and local resize intent routing.
/// Kept as a sibling extension so `TerminalSessionEventHandler.swift` stays strictly <= 500 lines.
extension TerminalSessionParserDriver {
    func handleOutputSizeEvent(cols: Int, rows: Int) {
        guard cols >= 2, cols <= TerminalEngineConfiguration.maxGridDimension,
              rows >= 1, rows <= TerminalEngineConfiguration.maxGridDimension else {
            triggerProtocolError("Invalid PTY outputSize dimensions \(cols)x\(rows)")
            return
        }
        let target = TerminalSize(cols: cols, rows: rows)
        guard target != currentParsedSize || state.gridSize != target else { return }

        stateGuard.resize(cols: target.cols, rows: target.rows)
        let applied = stateGuard.readContent {
            TerminalSize(cols: max(2, $0.cols), rows: max(1, $0.rows))
        }
        currentParsedSize = applied
        state.gridSize = applied
        state.scroll = stateGuard.scrollState

        let parseEvents = stateGuard.drainEvents()
        if !parseEvents.isEmpty {
            processParseEvents(parseEvents, origin: .remoteOutputSize, segmentShellGeneration: nil, consumedBytes: 0)
        }
        syncDec2026Timer()
        checkpointController.markDirty(isEnded: isEnded)
        if inputGate.canEmitLiveSideEffect {
            platformCallbacks.sizeChanged?(applied)
        }
        scheduleCoalescedPublish()
    }

    func handleControlChangedEvent(_ control: AirTTYPTYControlState) {
        let prevRole = previousConfirmedRole
        previousConfirmedRole = control.role
        state.controlState = control
        state.controlRole = (control.role == .controller) ? .controller : .observer
        if control.role == .controller {
            if prevRole == .observer {
                // Any promotion (claim_control or auto-promotion) converges via the single resize path:
                // host CommitSize is idempotent for identical sizes and updates Attachment's reconnect size.
                writer.requestControllerLayoutSync(force: true)
            } else if prevRole == nil, inputGate.hasUnsubmittedLocalLayout {
                // Initial attachment or reconnect confirmation after pre-attach / offline window resize.
                writer.requestControllerLayoutSync(force: false)
            }
        }
        scheduleCoalescedPublish()
    }

    /// Synchronously records a remote local-window layout intent on `inputGate` (immediately visible
    /// to subsequent `requestControl()`) and wakes `writer` without touching the remote grid.
    func recordRemoteLocalLayoutResize(_ target: TerminalSize) {
        if inputGate.recordLocalLayoutResizeIntent(target) {
            writer.notifyLocalLayoutChanged()
        }
    }
}
   130	        }
   131	
   132	        mutating func takeWakeups(ready: Bool) -> [CheckedContinuation<Void, Never>] {
   133	            var wakeups: [CheckedContinuation<Void, Never>] = []
   134	            if !inFlight && (closed || !ready) && !drainWaiters.isEmpty {
   135	                wakeups.append(contentsOf: drainWaiters)
   136	                drainWaiters.removeAll(keepingCapacity: true)
   137	            }
   138	            if (closed || ready), let parked = consumerWaiter {
   139	                consumerWaiter = nil
   140	                wakeups.append(parked)
   141	            }
   142	            return wakeups
   143	        }
   144	    }
   145	
   146	    private let transport: any TerminalPTYTransport
   147	    private let inputGate: TerminalSessionInputGate
   148	    let writes: TerminalSessionWriteQueue
   149	    private let resizeLock = OSAllocatedUnfairLock(initialState: ResizeQueueState())
   150	    private let detachTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
   151	    private let writeTask: Task<Void, Never>
   152	    private let resizeTask: Task<Void, Never>
   153	
   154	    init(transport: any TerminalPTYTransport, inputGate: TerminalSessionInputGate) {
   155	        self.transport = transport
   156	        self.inputGate = inputGate
   157	        let writes = TerminalSessionWriteQueue(gate: inputGate)
   158	        self.writes = writes
   159	        let resizeLock = self.resizeLock
   160	
   161	        self.writeTask = Task.detached(priority: .userInitiated) {
   162	            while let entry = await writes.next() {
   163	                let token = inputGate.token(for: entry.admission)
   164	                if let delivery = entry.delivery {
   165	                    let bound = TerminalWriteToken(
   166	                        handleID: token.handleID,
   167	                        generation: token.generation,
   168	                        replayLeg: token.replayLeg
   169	                    ) {
   170	                        writes.isActive(delivery.id) && token.isCurrent()
   171	                    }
   172	                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: bound)
   173	                    do {
   174	                        let sent = try await input.submit(to: transport)
   175	                        writes.didWrite(sent ? .written(bytes: entry.data.count) : .rejected(.notSent))
   176	                    } catch {
   177	                        let failure = error as? AirTTYConnError ?? .init(code: .internal, message: error.localizedDescription)
   178	                        writes.didWrite(.indeterminate(failure))
   179	                    }
   180	                } else {
   181	                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: token)
   182	                    // Interactive feedback comes from transport events. Replies are best effort.
   183	                    do { try await input.submit(to: transport) } catch { }
   184	                    writes.didWrite(nil)
   185	                }
   186	            }
   187	        }
   188	
   189	        self.resizeTask = Task.detached(priority: .userInitiated) {
   190	            while let request = await Self.nextResize(lock: resizeLock, inputGate: inputGate) {
   191	                let token = inputGate.token(for: request.admission)
   192	                let sent: Bool
   193	                if token.isCurrent() {
   194	                    sent = await transport.resize(request.size, token: token)
   195	                    if sent {
   196	                        inputGate.markResizeSubmitted(revision: request.layoutRevision)
   197	                    }
   198	                } else {
   199	                    sent = false
   200	                }
   201	                let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   202	                    state.inFlight = false
   203	                    if sent {
   204	                        state.lastFailed = nil
   205	                    } else {
   206	                        state.lastFailed = FailedResizeAttempt(
   207	                            layoutRevision: request.layoutRevision,
   208	                            stamp: request.admission.stamp
   209	                        )
   210	                    }
   211	                    let admissionState = inputGate.resizeAdmissionState()
   212	                    state.armIfUnsubmittedAndEligible(using: admissionState)
   213	                    let ready = state.resolve(using: admissionState) != nil
   214	                    return state.takeWakeups(ready: ready)
   215	                }
   216	                for waiter in wakeups { waiter.resume() }
   217	            }
   218	        }
   219	        inputGate.onAdmissionChanged { [weak self] in self?.reevaluatePending() }
   220	    }
   221	
   222	    @discardableResult
   223	    func enqueueWriteImmediately(_ data: Data, admission: WriteAdmission) -> Bool {
   224	        writes.enqueueReply(data, admission: admission)
   225	    }
   226	
   227	    /// Arms a resize sync for the currently attached writable identity using live `inputGate` state.
   228	    func notifyLocalLayoutChanged() {
   229	        requestControllerLayoutSync(force: false)
   230	    }
   231	
   232	    /// Requests syncing the latest local layout size to the host on the current writable attachment.
   233	    /// `force: true` is used on `observer -> controller` promotions so the host converges even if
   234	    /// `localLayoutRevision` was previously submitted on an earlier controller epoch.
   235	    func requestControllerLayoutSync(force: Bool) {
   236	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   237	            guard !state.closed else { return [] }
   238	            let admissionState = inputGate.resizeAdmissionState()
   239	            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
   240	            guard let target = LocalResizeTarget(recording: admissionState) else {
   241	                state.pending = nil
   242	                return state.takeWakeups(ready: false)
   243	            }
   244	            let mergedForce = force || (state.pending?.target == target && state.pending?.forceSync == true)
   245	            if mergedForce { state.lastFailed = nil }
   246	            state.pending = PendingLocalSync(target: target, forceSync: mergedForce)
   247	            let ready = state.resolve(using: admissionState) != nil
   248	            return state.takeWakeups(ready: ready)
   249	        }
   250	        for waiter in wakeups { waiter.resume() }
   251	    }
   252	
   253	    private func reevaluatePending() {
   254	        writes.purge()
   255	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   256	            let admissionState = inputGate.resizeAdmissionState()
   257	            state.armIfUnsubmittedAndEligible(using: admissionState)
   258	            let ready = state.resolve(using: admissionState) != nil
   259	            return state.takeWakeups(ready: ready)
   260	        }
   261	        for waiter in wakeups { waiter.resume() }
   262	    }
   263	
   264	    func closeWithoutStart() {
   265	        closeQueues()
   266	    }
   267	
   268	    func finish() {
   269	        closeQueues()
   270	    }
   271	
   272	    /// Both public detach and protocol failure join this release, independently of writes.
   273	    func detachOnce() -> Task<Void, Never> {
   274	        detachTaskLock.withLock { existing in
   275	            if let existing { return existing }
   276	            let task = Task.detached(priority: .userInitiated) { [transport] in
   277	                await transport.detach()
   278	            }
   279	            existing = task
   280	            return task
   281	        }
   282	    }
   283	
   284	    func shutdownOnDeinit() {
   285	        closeQueues()
   286	    }
   287	
   288	    private func closeQueues() {
   289	        writes.purge(close: true)
   290	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   291	            state.closed = true
   292	            state.pending = nil
   293	            return state.takeWakeups(ready: false)
   294	        }
   295	        for waiter in wakeups { waiter.resume() }
   296	    }
   297	
   298	    /// Waits until all queued & in-flight writes, admitted resizes, and any protocol-error detach complete.
   299	    func drain() async {
   300	        await writes.drain()
   301	        if writes.closed { await writeTask.value }
   302	
   303	        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
   304	            let ready = resizeLock.withLock { state -> Bool in
   305	                let hasReady = state.resolve(using: inputGate.resizeAdmissionState()) != nil
   306	                if !state.inFlight && (state.closed || !hasReady) { return true }
   307	                state.drainWaiters.append(cont)
   308	                return false
   309	            }
   310	            if ready { cont.resume() }
   311	        }
   312	        if resizeLock.withLock({ $0.closed }) {
   313	            await resizeTask.value
   314	        }
   315	
   316	        if let detachTask = detachTaskLock.withLock({ $0 }) {
   317	            await detachTask.value
   318	        }
   319	    }
   320	
   321	    private static func nextResize(
   322	        lock: OSAllocatedUnfairLock<ResizeQueueState>,
   323	        inputGate: TerminalSessionInputGate
   324	    ) async -> AdmittedResize? {
   325	        while true {
   326	            let (closed, request) = lock.withLock { state -> (Bool, AdmittedResize?) in
   327	                if state.closed { return (true, nil) }
   328	                guard let ready = state.resolve(using: inputGate.resizeAdmissionState()) else {
   329	                    return (false, nil)
   330	                }
   331	                state.pending = nil
   332	                state.inFlight = true
   333	                return (false, ready)
   334	            }
   335	            if closed || request != nil { return request }
   336	            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
   337	                let wakeNow = lock.withLock { state -> Bool in
   338	                    if state.closed { return true }
   339	                    if state.resolve(using: inputGate.resizeAdmissionState()) != nil { return true }
   340	                    state.consumerWaiter = cont
   341	                    return false
   342	                }
   343	                if wakeNow { cont.resume() }
   344	            }
   345	        }
   346	    }
   347	}

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; head -131 Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift; cd App/macOS/Terminal/TerminalView; nl -ba SSHShellView+MouseAndMenu.swift | sed -n '20,175p;295,415p'; sed -n '90,135p' SSHShellView+Viewport.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
import Foundation
import os

private extension WriteAdmissionStamp {
    static let unattachedEpoch: UInt64 = 0
    static let firstAttachmentEpoch: UInt64 = unattachedEpoch + 1

    var isUnattached: Bool { attachEpoch == Self.unattachedEpoch }
    var isFirstAttachment: Bool { attachEpoch == Self.firstAttachmentEpoch }
}

/// Bounded off-MainActor transport writer for `TerminalSessionCore`.
///
/// Separates three transport lanes so stalled writes can NEVER block lifecycle teardown or pile up
/// unbounded memory (B1, B5, Structural #4):
/// - **Writes & `.send` replies**: strictly bounded FIFO ring buffer stamped with `WriteAdmission`
///   and purged immediately on epoch invalidation or detach.
/// - **Resize**: dedicated O(1) latest-value coalesced lane owning the single-slot local layout
///   change intent bound to its target PTY identity (lock order: `resizeLock` → `inputGate.lock`).
/// - **Protocol-error detach**: dedicated detached task independent of any blocked write.
final class TerminalSessionTransportWriter: Sendable {
    static let maxQueuedBytes = 64 * 1024
    static let maxQueuedEntries = 128

    private struct AdmittedResize: Sendable {
        let size: TerminalSize
        let layoutRevision: UInt64
        let admission: WriteAdmission
    }

    private struct LocalResizeTarget: Sendable, Equatable {
        let attachEpoch: UInt64
        let handleID: String?
        let sessionID: String
        let permissionEpoch: UInt64

        init?(recording state: ResizeAdmissionState) {
            let parsed = state.parsed
            guard !parsed.isUnattached,
                  let sessionID = parsed.sessionID,
                  state.deliveredWritable,
                  state.deliveredAttachEpoch == parsed.attachEpoch,
                  state.deliveredPermissionEpoch == parsed.permissionEpoch else {
                return nil
            }
            self.attachEpoch = parsed.attachEpoch
            self.handleID = parsed.handleID
            self.sessionID = sessionID
            self.permissionEpoch = parsed.permissionEpoch
        }

        func matches(_ state: ResizeAdmissionState) -> Bool {
            let parsed = state.parsed
            return state.deliveredWritable
                && attachEpoch == parsed.attachEpoch
                && state.deliveredAttachEpoch == attachEpoch
                && handleID == parsed.handleID
                && sessionID == parsed.sessionID
                && permissionEpoch == parsed.permissionEpoch
                && permissionEpoch == state.deliveredPermissionEpoch
        }
    }

    private struct PendingLocalSync: Sendable {
        let target: LocalResizeTarget
        let forceSync: Bool
    }

    private struct FailedResizeAttempt: Sendable, Equatable {
        let layoutRevision: UInt64
        let stamp: WriteAdmissionStamp
    }

    private struct ResizeQueueState: Sendable {
        var pending: PendingLocalSync?
        var lastFailed: FailedResizeAttempt?
        var inFlight = false
        var closed = false
        var consumerWaiter: CheckedContinuation<Void, Never>?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []

        mutating func resolve(using admissionState: ResizeAdmissionState) -> AdmittedResize? {
            guard !closed, let current = pending else {
                pending = nil
                return nil
            }
            if admissionState.isTerminated || admissionState.isHistoryOnly {
                pending = nil
                return nil
            }
            guard current.target.matches(admissionState) else {
                pending = nil
                return nil
            }
            let needsSend = current.forceSync
                || (admissionState.localLayoutRevision != admissionState.lastSubmittedResizeRevision)
            guard needsSend else {
                pending = nil
                return nil
            }
            guard let admission = admissionState.deliveredSnapshot.capture(.resize, from: admissionState.parsed) else {
                return nil
            }
            if !current.forceSync,
               let failed = lastFailed,
               failed.layoutRevision == admissionState.localLayoutRevision,
               failed.stamp == admission.stamp {
                pending = nil
                return nil
            }
            return AdmittedResize(
                size: admissionState.latestLocalLayoutSize,
                layoutRevision: admissionState.localLayoutRevision,
                admission: admission
            )
        }

        mutating func armIfUnsubmittedAndEligible(using admissionState: ResizeAdmissionState) {
            guard !closed, pending == nil, !admissionState.isTerminated, !admissionState.isHistoryOnly,
                  admissionState.localLayoutRevision != admissionState.lastSubmittedResizeRevision,
                  let target = LocalResizeTarget(recording: admissionState) else {
                return
            }
            if let failed = lastFailed,
               failed.layoutRevision == admissionState.localLayoutRevision,
               failed.stamp == admissionState.parsed {
                return
            }
            pending = PendingLocalSync(target: target, forceSync: false)
        }

    20	
    21	    func handleScrollWheel(with event: NSEvent) {
    22	        let isDiscreteWheel = event.phase.isEmpty && event.momentumPhase.isEmpty
    23	        let isTrackpadBegin = event.phase == .began || event.phase == .mayBegin
    24	        let isMomentum = !event.momentumPhase.isEmpty
    25	        let momentumEnded = event.momentumPhase == .ended || event.momentumPhase == .cancelled
    26	        let interactionEnded = isDiscreteWheel || event.phase == .ended || event.phase == .cancelled || momentumEnded
    27	        let shouldClearOwnership = momentumEnded || event.phase == .cancelled || isDiscreteWheel
    28	
    29	        // Clear gesture ownership on a fresh trackpad begin or discrete wheel event.
    30	        if isTrackpadBegin || isDiscreteWheel {
    31	            momentumSuppressedUntilNextTrackpadBegin = false
    32	            activeScrollGestureDestination = nil
    33	        }
    34	
    35	        defer {
    36	            if shouldClearOwnership {
    37	                activeScrollGestureDestination = nil
    38	            }
    39	        }
    40	
    41	        if isMomentum && momentumSuppressedUntilNextTrackpadBegin {
    42	            if interactionEnded {
    43	                surfaceHost?.updateInteraction(.interactiveGesture(false))
    44	            }
    45	            return
    46	        }
    47	
    48	        // Resolve directional ownership on the first meaningful movement so zero-delta `.began`
    49	        // does not prematurely lock horizontal trackpad drags into remote mouse reporting (P1 #5).
    50	        if activeScrollGestureDestination == nil {
    51	            if !isRemoteMouseReportingActive || event.modifierFlags.contains(.option) {
    52	                activeScrollGestureDestination = .localPanOrScroll
    53	            } else {
    54	                let absX = abs(event.scrollingDeltaX)
    55	                let absY = abs(event.scrollingDeltaY)
    56	                if absX <= 1e-4 && absY <= 1e-4 {
    57	                    if interactionEnded {
    58	                        surfaceHost?.updateInteraction(.interactiveGesture(false))
    59	                    }
    60	                    return
    61	                }
    62	                // Coordinator ruling #2: horizontal-dominant scroll stays local independent of overflow.
    63	                activeScrollGestureDestination = (absX > absY) ? .localHorizontalPan : .remoteMouse
    64	            }
    65	        }
    66	
    67	        // Re-check live authorization at the remote dispatch boundary so mid-gesture demotion
    68	        // immediately revokes remote wheel ownership and routes remaining motion locally (P1 #4).
    69	        var destination = activeScrollGestureDestination ?? .localPanOrScroll
    70	        if destination == .remoteMouse && !isRemoteMouseReportingActive {
    71	            destination = .localPanOrScroll
    72	            activeScrollGestureDestination = .localPanOrScroll
    73	            activeRemoteMouseButton = nil
    74	        }
    75	
    76	        if destination == .remoteMouse {
    77	            let lines = scrollAccumulator.consume(
    78	                delta: event.scrollingDeltaY,
    79	                precise: event.hasPreciseScrollingDeltas,
    80	                rowHeight: Double(rowHeight),
    81	                began: event.phase == .began
    82	            )
    83	            emitRemoteMouseWheel(lines: lines, with: event)
    84	            return
    85	        }
    86	
    87	        let cellW = max(6.0, currentLayout.cellMetrics.widthPoints)
    88	        let rowH = Double(rowHeight)
    89	        let deltaPtX = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaX) : Double(event.scrollingDeltaX) * cellW
    90	        let deltaPtY = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY) : Double(event.scrollingDeltaY) * rowH
    91	
    92	        if destination == .localHorizontalPan {
    93	            _ = applyLocalViewportPan(
    94	                deltaPointsX: deltaPtX,
    95	                deltaPointsY: 0,
    96	                isTrackpadGesture: !isDiscreteWheel,
    97	                ended: interactionEnded
    98	            )
    99	            return
   100	        }
   101	
   102	        let panResult = applyLocalViewportPan(
   103	            deltaPointsX: deltaPtX,
   104	            deltaPointsY: deltaPtY,
   105	            isTrackpadGesture: !isDiscreteWheel,
   106	            ended: interactionEnded
   107	        )
   108	
   109	        // Local scrollback is disabled on alternate screen (viewport panning above still works).
   110	        guard !isAlternateScreen, abs(panResult.residualDeltaY) > 1e-4 else { return }
   111	
   112	        if event.hasPreciseScrollingDeltas {
   113	            let began = event.phase == .began || event.momentumPhase == .began
   114	            applySmoothScroll(
   115	                pixelDeltaY: panResult.residualDeltaY,
   116	                began: began,
   117	                ended: interactionEnded,
   118	                isMomentum: isMomentum
   119	            )
   120	            return
   121	        }
   122	
   123	        let residualDiscrete = panResult.residualDeltaY / max(1.0, rowH)
   124	        let lines = scrollAccumulator.consume(
   125	            delta: residualDiscrete,
   126	            precise: false,
   127	            rowHeight: rowH,
   128	            began: event.phase == .began
   129	        )
   130	        guard lines != 0 else { return }
   131	        if subrowOffset != 0 {
   132	            subrowOffset = 0
   133	            surfaceHost?.updateSubrowOffset(0)
   134	        }
   135	        // Positive deltaY scrolls upward into older scrollback (`driver.scroll(.lines(-lines))`).
   136	        driver?.scroll(.lines(-lines))
   137	        showScrollIndicator()
   138	        fadeScrollIndicator()
   139	        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
   140	        notifyViewport()
   141	    }
   142	
   143	    private func emitRemoteMouseWheel(lines: Int, with event: NSEvent) {
   144	        guard isRemoteMouseReportingActive, lines != 0, let driver else { return }
   145	        let action: TerminalMouseAction = lines > 0 ? .wheelUp : .wheelDown
   146	        let coords = mouseCellCoordinates(for: event)
   147	        let mods = MacTerminalEventMapper.modifiers(from: event.modifierFlags, includeOptionAsAlt: optionAsMetaKey)
   148	        for _ in 0..<abs(lines) {
   149	            driver.send(.mouse(TerminalMouseEvent(
   150	                action: action,
   151	                button: .none,
   152	                col: coords.col,
   153	                row: coords.row,
   154	                modifiers: mods,
   155	                pixelX: coords.pixelX,
   156	                pixelY: coords.pixelY
   157	            )))
   158	        }
   159	    }
   160	
   161	    func handleMouseDown(with event: NSEvent) {
   162	        if window?.firstResponder !== self {
   163	            _ = window?.makeFirstResponder(self)
   164	        }
   165	        didBecomeFirstResponder?()
   166	        cancelMomentumScrolling()
   167	
   168	        let mods = event.modifierFlags.intersection([.control, .option, .command])
   169	        if mods == [.control] && !shouldForwardRightClickToRemote(with: event) {
   170	            if let contextMenu = menu(for: event) {
   171	                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
   172	                return
   173	            }
   174	        }
   175	
   295	            _ = window?.makeFirstResponder(self)
   296	        }
   297	        didBecomeFirstResponder?()
   298	        if shouldForwardRightClickToRemote(with: event) {
   299	            activeRemoteMouseButton = .right
   300	            emitRemoteMouseEvent(action: .press, button: .right, with: event)
   301	            return
   302	        }
   303	        if let contextMenu = menu(for: event) {
   304	            NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
   305	        }
   306	    }
   307	
   308	    func handleRightMouseDragged(with event: NSEvent) {
   309	        guard activeRemoteMouseButton == .right else { return }
   310	        guard isRemoteMouseReportingActive else {
   311	            activeRemoteMouseButton = nil
   312	            return
   313	        }
   314	        if driver?.state.modes.mouseButtonMotionEnabled == true || driver?.state.modes.mouseAnyMotionEnabled == true {
   315	            emitRemoteMouseEvent(action: .drag, button: .right, with: event)
   316	        }
   317	    }
   318	
   319	    func handleRightMouseUp(with event: NSEvent) {
   320	        guard activeRemoteMouseButton == .right else { return }
   321	        activeRemoteMouseButton = nil
   322	        emitRemoteMouseEvent(action: .release, button: .right, with: event)
   323	    }
   324	
   325	    func handleOtherMouseDown(with event: NSEvent) {
   326	        guard isAlternateScreen, isRemoteMouseReportingActive, !event.modifierFlags.contains(.option) else { return }
   327	        activeRemoteMouseButton = .middle
   328	        emitRemoteMouseEvent(action: .press, button: .middle, with: event)
   329	    }
   330	
   331	    func handleOtherMouseDragged(with event: NSEvent) {
   332	        guard activeRemoteMouseButton == .middle else { return }
   333	        guard isRemoteMouseReportingActive else {
   334	            activeRemoteMouseButton = nil
   335	            return
   336	        }
   337	        if driver?.state.modes.mouseButtonMotionEnabled == true || driver?.state.modes.mouseAnyMotionEnabled == true {
   338	            emitRemoteMouseEvent(action: .drag, button: .middle, with: event)
   339	        }
   340	    }
   341	
   342	    func handleOtherMouseUp(with event: NSEvent) {
   343	        guard activeRemoteMouseButton == .middle else { return }
   344	        activeRemoteMouseButton = nil
   345	        emitRemoteMouseEvent(action: .release, button: .middle, with: event)
   346	    }
   347	
   348	    private func emitRemoteMouseEvent(action: TerminalMouseAction, button: TerminalMouseButton, with event: NSEvent) {
   349	        guard isRemoteMouseReportingActive else { return }
   350	        let coords = mouseCellCoordinates(for: event)
   351	        let mods = MacTerminalEventMapper.modifiers(from: event.modifierFlags, includeOptionAsAlt: optionAsMetaKey)
   352	        driver?.send(.mouse(TerminalMouseEvent(
   353	            action: action,
   354	            button: button,
   355	            col: coords.col,
   356	            row: coords.row,
   357	            modifiers: mods,
   358	            pixelX: coords.pixelX,
   359	            pixelY: coords.pixelY
   360	        )))
   361	    }
   362	
   363	    private func mouseCellCoordinates(for event: NSEvent) -> (col: Int, row: Int, pixelX: Int, pixelY: Int) {
   364	        let localPoint = convert(event.locationInWindow, from: nil)
   365	        let topDown = topDownPoint(fromViewPoint: localPoint)
   366	        if let snap = latestPresentedSnapshot, let coords = snap.mouseCoordinates(atViewPoint: topDown) {
   367	            return coords
   368	        }
   369	        let layout = currentLayout
   370	        let gridCols = max(1, driver?.state.gridSize.cols ?? layout.columns)
   371	        let gridRows = max(1, driver?.state.gridSize.rows ?? layout.rows)
   372	        let cellW = max(1.0, layout.cellMetrics.widthPoints)
   373	        let cellH = max(1.0, layout.cellMetrics.heightPoints)
   374	        let localX = min(Double(gridCols) * cellW, max(0.0, topDown.x - layout.contentInsets.leading))
   375	        let localY = min(Double(gridRows) * cellH, max(0.0, topDown.y - layout.contentInsets.top))
   376	        let col = max(0, min(gridCols - 1, Int(floor(localX / cellW))))
   377	        let row = max(0, min(gridRows - 1, Int(floor(localY / cellH))))
   378	        let scale = max(1.0, layout.scale)
   379	        return (col, row, max(0, Int((localX * scale).rounded())), max(0, Int((localY * scale).rounded())))
   380	    }
   381	
   382	    private func updateHoveredLink(for event: NSEvent) {
   383	        guard let match = resolveSemanticLinkMatch(at: event) else {
   384	            clearHoveredLinkIfNeeded()
   385	            return
   386	        }
   387	        let next = TerminalHoveredLink(
   388	            absoluteRow: match.absoluteRow,
   389	            columns: match.hoveredColumnsOnTargetRow,
   390	            url: match.rawLink
   391	        )
   392	        if next != hoveredLink {
   393	            hoveredLink = next
   394	            surfaceHost?.updateInteraction(.hoveredLink(next, modifierActive: commandModifierActive))
   395	        }
   396	    }
   397	
   398	    func clearHoveredLinkIfNeeded() {
   399	        guard hoveredLink != nil else { return }
   400	        hoveredLink = nil
   401	        surfaceHost?.updateInteraction(.hoveredLink(nil, modifierActive: commandModifierActive))
   402	    }
   403	}
    /// gesture end, and returns any unconsumed vertical scroll delta for scrollback continuation.
    @discardableResult
    func applyLocalViewportPan(
        deltaPointsX: Double,
        deltaPointsY: Double,
        isTrackpadGesture: Bool,
        ended: Bool
    ) -> (panned: Bool, residualDeltaY: Double) {
        let safeX = deltaPointsX.isFinite ? deltaPointsX : 0.0
        let safeY = deltaPointsY.isFinite ? deltaPointsY : 0.0
        // Positive scroll-wheel delta pans up/left (decreasing panOffset); negative pans down/right.
        let consumedPan = surfaceHost?.adjustViewportPanOffset(deltaX: -safeX, deltaY: -safeY) ?? .zero
        let moved = abs(consumedPan.x) > 1e-4 || abs(consumedPan.y) > 1e-4
        let residualDeltaY = safeY + consumedPan.y
        if ended {
            surfaceHost?.updateInteraction(.interactiveGesture(false))
        } else if isTrackpadGesture && moved {
            surfaceHost?.updateInteraction(.interactiveGesture(true))
        }
        if moved {
            notifyViewport()
        }
        return (moved, residualDeltaY)
    }

    /// 1:1 trackpad smooth scrolling maintaining zero-reshape `subrowOffset` in points and crossing
    /// whole rows via `driver.scroll(.lines(...))` with strict top/bottom clamping (Motion spec §5).
    func applySmoothScroll(
        pixelDeltaY: Double,
        began: Bool,
        ended: Bool,
        isMomentum: Bool = false
    ) {
        guard !isAlternateScreen, let driver, pixelDeltaY.isFinite else { return }
        let rowH = max(1.0, Double(rowHeight))
        if !isMomentum && began {
            momentumSuppressedUntilNextTrackpadBegin = false
        }
        if isMomentum && momentumSuppressedUntilNextTrackpadBegin {
            return
        }

        // Positive `scrollingDeltaY` on macOS scrolls upward into older history (decreases `topLine`).
        // In `TerminalLayoutSnapshot`, `rowTop = insets.top + row * cellH - subrowOffset`:
        // decreasing `subrowOffset` shifts rows downward to reveal older lines above.
        var combined = subrowOffset - pixelDeltaY

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; rg -n -A28 'func mouseCoordinates' Packages/SwiftTerm; rg -n 'pixelX|sgrPixel' Packages/SSHMonKit/Sources/SSHMonCore/Terminal; cat Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift; rg -n 'lastSubmittedResizeRevision|localLayoutRevision|onAdmissionChanged|permissionEpoch|callback' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift; rg -n 'func test|XCTFail|try\\?|sleep|waitFor|pixel|159|takeover' {Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSize*swift,App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift,Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift} --no-filename" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift:282:    public func mouseCoordinates(atViewPoint point: TerminalPoint) -> (col: Int, row: Int, pixelX: Int, pixelY: Int)? {
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-283-        guard let hit = hitTest(point: point) else { return nil }
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-284-        let scale = max(1.0, layout.scale)
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-285-        let maxX = max(clipRect.minX, clipRect.maxX - 1e-6)
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-286-        let maxY = max(clipRect.minY, clipRect.maxY - 1e-6)
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-287-        let clampedView = TerminalPoint(
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-288-            x: min(max(point.x, clipRect.minX), maxX),
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-289-            y: min(max(point.y, clipRect.minY), maxY)
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-290-        )
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-291-        let gridPoint = layout.viewportTransform.viewToGrid(clampedView)
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-292-        let gridWidthPts = Double(max(1, layout.columns)) * max(1e-4, layout.cellMetrics.widthPoints)
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-293-        let gridHeightPts = Double(max(1, layout.rows)) * max(1e-4, layout.cellMetrics.heightPoints)
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-294-        let localX = min(gridWidthPts, max(0.0, gridPoint.x - layout.contentInsets.leading))
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-295-        let localY = min(gridHeightPts, max(0.0, gridPoint.y - layout.rowTopPoints(viewportRow: 0)))
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-296-        return (
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-297-            col: max(0, min(max(0, layout.columns - 1), hit.column)),
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-298-            row: max(0, min(max(0, layout.rows - 1), hit.viewportRow)),
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-299-            pixelX: max(0, Int((localX * scale).rounded())),
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-300-            pixelY: max(0, Int((localY * scale).rounded()))
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-301-        )
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-302-    }
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-303-
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-304-    /// Constructs a history-anchored selection request from two hit-test endpoints while preserving
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-305-    /// BOTH endpoints' original `bufferGeneration`, `historyTrimBaseline`, `reflowGeneration`,
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-306-    /// mouse-down anchor coordinates, and logical-line anchors (NEVER overwriting from `self`).
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-307-    public func makeAnchoredSelectionRequest(
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-308-        from start: TerminalHitTestResult,
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-309-        to end: TerminalHitTestResult
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift-310-    ) -> TerminalAnchoredSelectionRequest {
import Foundation
import simd

/// Uniform viewport scale and 2D pan transform mapping unscaled grid-space points
/// (anchored at `usableContentRectPoints.origin`) into top-down view points.
///
/// Invariants:
/// - `scale` is strictly in `(0, 1.0]`: when the authoritative grid fits inside
///   `usableContentRectPoints`, `scale == 1.0` and `panOffset == .zero` (top-left aligned).
/// - When the authoritative grid exceeds `usableContentRectPoints`, `autoFitScale` shrinks
///   proportionally down to `minViewportScale` (readable font floor), and any remaining overflow
///   becomes 2D-pannable within `[0, maxPanOffset.x] x [0, maxPanOffset.y]`.
/// - When `manualViewportScale` is set (e.g., iOS pinch overview), it overrides `autoFitScale`
///   within `(0, 1.0]`.
public struct TerminalViewportTransform: Equatable, Hashable, Sendable {
    public var scale: Double
    public var panOffset: TerminalPoint
    public var maxPanOffset: TerminalPoint
    public var scaledContentSizePoints: TerminalRect
    public var usableContentRectPoints: TerminalRect

    public init(
        scale: Double = 1.0,
        panOffset: TerminalPoint = .zero,
        maxPanOffset: TerminalPoint = .zero,
        scaledContentSizePoints: TerminalRect = .zero,
        usableContentRectPoints: TerminalRect = .zero
    ) {
        self.scale = min(1.0, max(1e-4, scale.isFinite ? scale : 1.0))
        self.maxPanOffset = TerminalPoint(
            x: max(0, maxPanOffset.x.isFinite ? maxPanOffset.x : 0),
            y: max(0, maxPanOffset.y.isFinite ? maxPanOffset.y : 0)
        )
        self.panOffset = TerminalPoint(
            x: min(self.maxPanOffset.x, max(0, panOffset.x.isFinite ? panOffset.x : 0)),
            y: min(self.maxPanOffset.y, max(0, panOffset.y.isFinite ? panOffset.y : 0))
        )
        self.scaledContentSizePoints = scaledContentSizePoints
        self.usableContentRectPoints = usableContentRectPoints
    }

    public static let identity = TerminalViewportTransform()

    public var isIdentity: Bool {
        abs(scale - 1.0) <= 1e-6 && abs(panOffset.x) <= 1e-6 && abs(panOffset.y) <= 1e-6
    }

    public var isScaled: Bool { scale < 1.0 - 1e-6 }
    public var canPanHorizontally: Bool { maxPanOffset.x > 0.5 }
    public var canPanVertically: Bool { maxPanOffset.y > 0.5 }
    public var canPan: Bool { canPanHorizontally || canPanVertically }

    public static func compute(
        gridCols: Int,
        gridRows: Int,
        cellWidthPoints: Double,
        cellHeightPoints: Double,
        viewportBoundsPoints: TerminalRect,
        contentInsets: TerminalEdgeInsets,
        minViewportScale: Double = 0.0,
        manualViewportScale: Double? = nil,
        requestedPanOffset: TerminalPoint = .zero
    ) -> TerminalViewportTransform {
        let usableW = max(0.0, viewportBoundsPoints.width - contentInsets.horizontal)
        let usableH = max(0.0, viewportBoundsPoints.height - contentInsets.vertical)
        let usableRect = TerminalRect(
            x: contentInsets.leading,
            y: contentInsets.top,
            width: usableW,
            height: usableH
        )
        let naturalW = max(0.0, Double(max(1, gridCols)) * max(1e-4, cellWidthPoints))
        let naturalH = max(0.0, Double(max(1, gridRows)) * max(1e-4, cellHeightPoints))
        guard usableW > 1e-4, usableH > 1e-4, naturalW > 1e-4, naturalH > 1e-4 else {
            return TerminalViewportTransform(
                scale: 1.0,
                panOffset: .zero,
                maxPanOffset: .zero,
                scaledContentSizePoints: TerminalRect(x: usableRect.x, y: usableRect.y, width: naturalW, height: naturalH),
                usableContentRectPoints: usableRect
            )
        }

        let fitScale = min(1.0, min(usableW / naturalW, usableH / naturalH))
        let clampedMin = (minViewportScale.isFinite && minViewportScale > 0)
            ? min(1.0, max(1e-4, minViewportScale))
            : 0.0
        let autoFitScale = clampedMin > 0 ? min(1.0, max(clampedMin, fitScale)) : fitScale
        let rawEffective: Double
        if let manual = manualViewportScale, manual.isFinite, manual > 0 {
            rawEffective = min(1.0, max(1e-4, manual))
        } else {
            rawEffective = autoFitScale
        }
        let effectiveScale = abs(rawEffective - 1.0) <= 1e-6 ? 1.0 : rawEffective

        let scaledW = naturalW * effectiveScale
        let scaledH = naturalH * effectiveScale
        let maxPanX = max(0.0, scaledW - usableW)
        let maxPanY = max(0.0, scaledH - usableH)
        let reqX = requestedPanOffset.x.isFinite ? requestedPanOffset.x : 0.0
        let reqY = requestedPanOffset.y.isFinite ? requestedPanOffset.y : 0.0
        let clampedPan = TerminalPoint(
            x: min(maxPanX, max(0.0, reqX)),
            y: min(maxPanY, max(0.0, reqY))
        )
        return TerminalViewportTransform(
            scale: effectiveScale,
            panOffset: clampedPan,
            maxPanOffset: TerminalPoint(x: maxPanX, y: maxPanY),
            scaledContentSizePoints: TerminalRect(
                x: usableRect.x - clampedPan.x,
                y: usableRect.y - clampedPan.y,
                width: scaledW,
                height: scaledH
            ),
            usableContentRectPoints: usableRect
        )
    }

    /// Maps an unscaled grid-space top-down point to view-space top-down points.
    public func gridToView(_ point: TerminalPoint) -> TerminalPoint {
        if isIdentity { return point }
        let ax = usableContentRectPoints.x
        let ay = usableContentRectPoints.y
        return TerminalPoint(
            x: ax + (point.x - ax) * scale - panOffset.x,
            y: ay + (point.y - ay) * scale - panOffset.y
        )
    }

    /// Maps a view-space top-down point back into unscaled grid-space top-down points.
    public func viewToGrid(_ point: TerminalPoint) -> TerminalPoint {
        if isIdentity { return point }
        let ax = usableContentRectPoints.x
        let ay = usableContentRectPoints.y
        let invScale = 1.0 / max(1e-4, scale)
        return TerminalPoint(
            x: ax + (point.x - ax + panOffset.x) * invScale,
            y: ay + (point.y - ay + panOffset.y) * invScale
        )
    }

    /// Maps an unscaled grid-space top-down rect to view-space top-down points.
    public func gridToView(_ rect: TerminalRect) -> TerminalRect {
        if isIdentity { return rect }
        let origin = gridToView(TerminalPoint(x: rect.x, y: rect.y))
        return TerminalRect(
            x: origin.x,
            y: origin.y,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    /// Maps a view-space top-down rect back into unscaled grid-space top-down points.
    public func viewToGrid(_ rect: TerminalRect) -> TerminalRect {
        if isIdentity { return rect }
        let origin = viewToGrid(TerminalPoint(x: rect.x, y: rect.y))
        let invScale = 1.0 / max(1e-4, scale)
        return TerminalRect(
            x: origin.x,
            y: origin.y,
            width: rect.width * invScale,
            height: rect.height * invScale
        )
    }

    /// Computes bottom-left Metal pixel translation for `pos_screen = pos_grid * scale + translate`.
    public func metalViewportTranslate(drawableHeightPixels: Float, backingScale: Double) -> SIMD2<Float> {
        if isIdentity { return .zero }
        let s = Float(scale)
        let bs = Float(max(1.0, backingScale))
        let anchorX = Float(usableContentRectPoints.x) * bs
        let anchorY = drawableHeightPixels - Float(usableContentRectPoints.y) * bs
        let panXPx = Float(panOffset.x) * bs
        let panYPx = Float(panOffset.y) * bs
        return SIMD2<Float>(
            anchorX * (1.0 - s) - panXPx,
            anchorY * (1.0 - s) + panYPx
        )
    }
}
40:            if writable != control.canWrite { stamp.permissionEpoch &+= 1 }
75:        var onAdmissionChanged: (@Sendable () -> Void)?
79:        var localLayoutRevision: UInt64 = 0
80:        var lastSubmittedResizeRevision: UInt64 = 0
168:        lock.withLock { $0.localLayoutRevision != $0.lastSubmittedResizeRevision }
181:            state.localLayoutRevision &+= 1
188:            if revision > state.lastSubmittedResizeRevision {
189:                state.lastSubmittedResizeRevision = revision
203:                deliveredPermissionEpoch: state.delivered.stamp.permissionEpoch,
205:                localLayoutRevision: state.localLayoutRevision,
206:                lastSubmittedResizeRevision: state.lastSubmittedResizeRevision,
212:    func onAdmissionChanged(_ handler: @escaping @Sendable () -> Void) {
213:        lock.withLock { $0.onAdmissionChanged = handler }
228:                ? state.onAdmissionChanged
255:                    state.localLayoutRevision &+= 1
8:    // MARK: - 1. Authoritative Frame Columns (160x48 in 48x24 local view) + Hit-Test / Link / Selection / IME at Col 159
10:    func testAuthoritativeGrid160ColsIn48ColLocalViewPansToCol159AndPreservesZeroReshape() throws {
28:            cursor: TerminalFrameCursor(col: 159, row: 0),
29:            inputAnchor: TerminalInputAnchor(col: 159, bufferRow: 0, viewportRow: 0, isPendingWrap: false, isCursorVisible: true)
31:        frame.lines[0].hyperlinks = [155: "https://tail.example", 159: "https://tail.example"]
48:        let col159Rect = try XCTUnwrap(sceneRight.presentedSnapshot.characterRect(absoluteRow: 0, column: 159))
49:        XCTAssertGreaterThanOrEqual(col159Rect.minX, sceneRight.presentedSnapshot.clipRect.minX - 0.5)
50:        XCTAssertLessThanOrEqual(col159Rect.maxX, sceneRight.presentedSnapshot.clipRect.maxX + 0.5)
52:        // Hit-test, hyperlink, selection rect, and IME insertion/preedit geometry at col 159.
54:            point: TerminalPoint(x: col159Rect.minX + col159Rect.width * 0.5, y: col159Rect.minY + col159Rect.height * 0.5)
56:        XCTAssertEqual(hit.column, 159, "Hit-test at right-panned 160-col edge must resolve column 159")
59:        let link = try XCTUnwrap(sceneRight.presentedSnapshot.hyperlinkRects(atAbsoluteRow: 0, column: 159))
64:        XCTAssertEqual(selRect.maxX, col159Rect.maxX, accuracy: 0.5, "Selection rect must reach col 159 right edge")
68:        XCTAssertEqual(insertRect.minX, col159Rect.minX, accuracy: 0.5, "Insertion point must track col 159")
72:        // 1-col IME text at col 159 stays anchored at col 159 inside the panned right edge.
76:        XCTAssertEqual(preedit.pillRect.minX, col159Rect.minX, accuracy: 0.5, "IME pill at col 159 must align to col 159")
83:    func testSmallerGridTopLeftIdentityEmptyClipScaleBoundaryAndSGRPixelOrigin() throws {
101:        // SGR-Pixel (1016): click at first grid pixel (12pt, 10pt) with 2x scale must report (0, 0), NOT (24, 20)!
105:        XCTAssertEqual(originMouse.pixelX, 0)
106:        XCTAssertEqual(originMouse.pixelY, 0)
111:        XCTAssertEqual(cell2Row1.pixelX, 32)
112:        XCTAssertEqual(cell2Row1.pixelY, 32)
134:    func testFindBarClipPanningZeroReshapeAndIMENoDoubleTransform() throws {
178:    func testDECCOLMDisabledPreservesAuthoritativeColumnsWhileResettingScreen() {
194:    func testCrossScaleDECDWLImageAndMetalOffscreenScissorPixels() throws {
231:            // bright Kitty/DECDWL pixels render inside the scissor AND zero pixels leak outside!
258:            // Empty scissor capture gives the exact clear background pixel for comparison!
265:            // 1. Empty scissor must leave 100% of pixels identical to clear background (zero leaked draws).
273:            XCTAssertEqual(emptyLeaks, 0, "Empty scissor must produce zero drawn pixels")
275:            // 2. Inside scissor (x < 160 px): Kitty red image & DECDWL text must draw bright red/non-clear pixels!
293:            XCTAssertGreaterThan(insideRedPixels, 100, "Scaled Kitty image inside scissor must render visible red pixels")
301:    func testClearSessionScopedStateResetsPanAndManualScale() {
70:            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
87:    func testObserverMouseReportingNeverForwardsWheelAndAccumulatesConsecutivePrePresentationDeltas() throws {
115:    func testRealMacTerminalSurfaceViewAccumulatesPrePresentationPanDeltas() {
137:    func testWritableTUIZeroDeltaBeganHorizontalNoOverflowAndMidGestureDemotion() throws {
197:    func testSGRPixelMouseEventSubtractsViewportPaddingInsets() throws {
216:            return XCTFail("expected mouse input")
220:        XCTAssertEqual(mouse.pixelX, 0, "SGR-Pixel X must subtract leading inset")
221:        XCTAssertEqual(mouse.pixelY, 0, "SGR-Pixel Y must subtract top inset")
226:    func testBannerCopyAndWiredTakeoverActionInvokesRequestControl() async throws {
245:        // Wire a real SSHTerminalSession as observer with 160x48 host outputSize and verify banner primaryState + takeover action.
260:        try await waitForAirTTYTerminalState("observer received 160x48") {
271:        // Wired takeover submits control claim via session.requestControl().
19:    func testOutputSizeCodecAndSplitterStrictBoundariesAndOverflowInvalidation() throws {
100:    func testZeroOutputExitWithoutOutputSizeSucceedsCleanly() async throws {
118:            guard case .controlChanged(let initialCtrl) = try await puller.next("ctrl") else { return XCTFail("expected ctrl") }
127:    func testRemoteApplyConfigurationPreservesAuthoritativeGridAndDeterministicInterleavings() async throws {
137:        try await waitForState("authoritative grid 94x37") {
158:        try await waitForState("cfg1 recorded on inputGate") { core.driver.inputGate.latestLocalLayoutSize == TerminalSize(cols: 120, rows: 40) }
174:        try await waitForState("cfg3 recorded on inputGate") { core.driver.inputGate.latestLocalLayoutSize == TerminalSize(cols: 125, rows: 41) }
184:    func testRejectedResizeConsumesOnceWithoutRetryLoopAndRetriesOnReplayLegAdvance() async throws {
217:        try await waitForState("controller online") { core.state.canWrite }
232:        try await waitForState("leg-1 retry succeeded") {
245:    func testImmediateResizeThenRequestControlWithoutWaitUntilParserIdleCarriesLatestSize() async throws {
254:        try await waitForState("attached as observer") { core.state.controlState == Self.observer }
259:        try await waitForState("claimControl recorded with 120x40") {
269:    func testHistoryOnlyReflowsLocallyAndHostedDECCOLMAndPresenceNeverMutateGrid() async throws {
280:        try await waitForState("parsed DECCOLM and presence") {
305:        try await waitForState("historyOnly published") { historyCore.state.isHistoryOnly }
350:    private func waitForState(_ label: String, predicate: @escaping @MainActor () async -> Bool) async throws {
12:    func testOnBeforeWireWriteDemotionBlocksResizeWithoutMutatingSizeOrWritingBytes() async throws {
33:                    catch { XCTFail("parked resize barrier failed: \(error)") }
43:            guard case .controlChanged(let initialCtrl) = try await puller.next("ctrl") else { return XCTFail("expected ctrl") }
53:            guard case .controlChanged(let demotedCtrl) = try await puller.next("demoted") else { return XCTFail("expected demoted") }
71:    func testCrossLegClaimAndResizeBlockedAndNewLegDoesNotReuseOldClaimTask() async throws {
93:                        catch { XCTFail("old claim barrier failed: \(error)") }
149:    func testSameLegCrossArbitrationEpochABAWithPausedCoreRejectsStaleClaim() async throws {
176:                            catch { XCTFail("ABA barrier failed: \(error)") }
214:            guard case .controlChanged(let promo) = try await puller.next("promo") else { return XCTFail("expected promo") }
216:            guard case .controlChanged(let demote) = try await puller.next("demote") else { return XCTFail("expected demote") }
234:    func testUnconfirmedClaimDisconnectPreserves80x24WhileConfirmedPromotionSyncs120x40AcrossReconnect() async throws {
255:            try await AttachmentWireFixture.waitForLinkUp(client, epoch: e1)
308:            try await AttachmentWireFixture.waitForLinkUp(client, epoch: e1)

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; rg -n 'pixelX' Packages/SwiftTerm/Sources | grep -Ei 'mouse|event|pixelX \\+' | head -20; sed -n '250,285p' App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift; sed -n '194,299p' Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift; sed -n '280,350p' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift; which -a git; rg -n 'force|promotion|重试|晋升|升为|接管' /tmp/airtty-term-size-bc-final-specs.md | cut -c1-500" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift:6355:      sendEvent(buttonFlags: buttonFlags, x: x, y: y, pixelX: x, pixelY: y)
Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift:6364:    public func sendEvent (buttonFlags: Int, x: Int, y: Int, pixelX: Int, pixelY: Int)
Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift:6387:        sendEvent(buttonFlags: buttonFlags+32, x: x, y: y, pixelX: pixelX, pixelY: pixelY)
Packages/SwiftTerm/Sources/SwiftTerm/Terminal+MouseEncoding.swift:19:        let px = max(0, mouse.pixelX ?? col)
Packages/SwiftTerm/Sources/SwiftTerm/Terminal+MouseEncoding.swift:57:            pixelX: px,
Packages/SwiftTerm/Sources/SwiftTerm/TerminalMouseEvent.swift:31:/// `col` and `row` are 0-based viewport cell coordinates; optional `pixelX` and `pixelY`
Packages/SwiftTerm/Sources/SwiftTerm/TerminalMouseEvent.swift:39:    public var pixelX: Int?
Packages/SwiftTerm/Sources/SwiftTerm/TerminalMouseEvent.swift:48:        pixelX: Int? = nil,
Packages/SwiftTerm/Sources/SwiftTerm/TerminalMouseEvent.swift:56:        self.pixelX = pixelX
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift:282:    public func mouseCoordinates(atViewPoint point: TerminalPoint) -> (col: Int, row: Int, pixelX: Int, pixelY: Int)? {
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Pro"),
            accessScope: .owner, detachOffset: 0, exitCode: 0
        )])
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "banner", host: "127.0.0.1"),
            isDemo: false, connectionService: service, appearanceStore: makeTestAppearanceStore()
        )
        defer { session.stop() }
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        pty.emitEvent(.outputSize(cols: 160, rows: 48, atOffset: 0))
        try await waitForAirTTYTerminalState("observer received 160x48") {
            session.isObserverReadOnly && session.remoteGridSize == TerminalSize(cols: 160, rows: 48)
        }
        let banner = TerminalSessionStatusBanner(
            session: session, isDark: true,
            primaryText: .white, secondary: .secondary, mint: .green, lineSeparator: .gray
        )
        XCTAssertEqual(
            banner.primaryState,
            .observer(holder: "MacBook Pro", requesting: false, error: nil, mismatchedSize: TerminalSize(cols: 160, rows: 48))
        )
        // Wired takeover submits control claim via session.requestControl().
        let result = await session.requestControl()
        XCTAssertEqual(result, .submitted)
        XCTAssertTrue(session.isRequestingControl)
    }
}
    func testCrossScaleDECDWLImageAndMetalOffscreenScissorPixels() throws {
        let model = TerminalRowModel()
        for backingScale in [1.0, 1.5, 2.0, 3.0] {
            var presentation = TerminalRenderFixtureBuilder.makePresentation(
                cols: 20, rows: 8, scale: backingScale, cellWidthPoints: 8.0, cellHeightPoints: 16.0
            )
            presentation.transform.minViewportScale = 0.5
            presentation.transform.panOffset = TerminalPoint(x: 24.0, y: 12.0)

            var frame = TerminalRenderFixtureBuilder.makeFrame(
                lines: ["NORMAL_0123456789", "DOUBLE_WIDTH", "TOP_HALF", "BOT_HALF"] + Array(repeating: "fill", count: 16),
                cols: 40, rows: 20,
                cursor: TerminalFrameCursor(col: 4, row: 1)
            )
            frame.lines[1].renderMode = .doubleWidth
            frame.lines[2].renderMode = .doubledTop
            frame.lines[3].renderMode = .doubledDown

            let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(backingScale * 10))
            let dwRect = try XCTUnwrap(scene.presentedSnapshot.characterRect(absoluteRow: 1, column: 4))
            let hit = try XCTUnwrap(scene.presentedSnapshot.hitTest(
                point: TerminalPoint(x: dwRect.minX + dwRect.width * 0.5, y: dwRect.minY + dwRect.height * 0.5)
            ))
            XCTAssertEqual(hit.absoluteRow, 1)
            XCTAssertEqual(hit.column, 4, "DECDWL scaled+panned hit-test parity failed at backingScale=\(backingScale)")
            XCTAssertEqual(dwRect.width, 8.0 * 2.0 * scene.layout.viewportTransform.scale, accuracy: 1.0 / backingScale + 0.1)
        }

        #if canImport(Metal)
        if let device = MTLCreateSystemDefaultDevice() {
            let backend = try TerminalMetalRenderer(device: device)
            var presentation = TerminalRenderFixtureBuilder.makePresentation(
                cols: 20, rows: 8, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
            )
            presentation.transform.minViewportScale = 0.5
            presentation.transform.panOffset = .zero
            // Clip strictly to the left half (0..<80 pt = 0..<160 px in 320x256 drawable) so we can verify
            // bright Kitty/DECDWL pixels render inside the scissor AND zero pixels leak outside!
            presentation.transform.clipRect = TerminalRect(x: 0, y: 0, width: 80, height: 128)

            var frame = TerminalRenderFixtureBuilder.makeFrame(
                lines: [String(repeating: "M", count: 40), String(repeating: "W", count: 40)] + Array(repeating: String(repeating: "M", count: 40), count: 14),
                cols: 40, rows: 16, cursor: TerminalFrameCursor(col: 2, row: 0)
            )
            frame.lines[1].renderMode = .doubleWidth
            let imgKey = ImageResourceKey(sourceGeneration: 1, resourceID: 7, revision: 1)
            let imgRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(
                sourceGeneration: 1, resourceID: 7, revision: 1, width: 16, height: 16, rgba: (0xFF, 0x10, 0x10, 0xFF)
            )
            // Place a wide red Kitty image spanning cols 0..<30 (crosses the x=80pt scissor edge!).
            frame.images = TerminalFrameImages(
                visiblePlacements: [TerminalImagePlacement(
                    id: 7, kind: .kittyDirect, resourceKey: imgKey,
                    absoluteRow: 0, col: 0, cols: 30, rows: 2,
                    zIndex: 1, preserveAspectRatio: false
                )],
                resources: [imgKey: imgRes]
            )

            let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 100)
            let capture = try backend.captureOffscreen(scene: scene, cursorBlinkOn: true)
            XCTAssertEqual(capture.width, 320)
            XCTAssertEqual(capture.height, 256)

            // Empty scissor capture gives the exact clear background pixel for comparison!
            var pEmpty = presentation
            pEmpty.transform.clipRect = TerminalRect(x: 500, y: 500, width: 10, height: 10)
            let emptyScene = model.buildScene(frame: frame, presentation: pEmpty, sessionID: 1, bindingGeneration: 1, sceneRevision: 101)
            let emptyCapture = try backend.captureOffscreen(scene: emptyScene, cursorBlinkOn: true)
            let clearPixel = (emptyCapture.bgraPixels[0], emptyCapture.bgraPixels[1], emptyCapture.bgraPixels[2], emptyCapture.bgraPixels[3])

            // 1. Empty scissor must leave 100% of pixels identical to clear background (zero leaked draws).
            var emptyLeaks = 0
            for idx in stride(from: 0, to: emptyCapture.bgraPixels.count, by: 4) {
                if emptyCapture.bgraPixels[idx] != clearPixel.0 || emptyCapture.bgraPixels[idx + 1] != clearPixel.1
                    || emptyCapture.bgraPixels[idx + 2] != clearPixel.2 {
                    emptyLeaks += 1
                }
            }
            XCTAssertEqual(emptyLeaks, 0, "Empty scissor must produce zero drawn pixels")

            // 2. Inside scissor (x < 160 px): Kitty red image & DECDWL text must draw bright red/non-clear pixels!
            var insideRedPixels = 0
            var outsideLeakedPixels = 0
            for y in 0..<capture.height {
                for x in 0..<capture.width {
                    let off = (y * capture.width + x) * 4
                    let b = capture.bgraPixels[off]
                    let g = capture.bgraPixels[off + 1]
                    let r = capture.bgraPixels[off + 2]
                    if x < 160 {
                        if r > 200 && g < 80 && b < 80 { insideRedPixels += 1 }
                    } else if x >= 162 {
                        if b != clearPixel.0 || g != clearPixel.1 || r != clearPixel.2 {
                            outsideLeakedPixels += 1
                        }
                    }
                }
            }
            XCTAssertGreaterThan(insideRedPixels, 100, "Scaled Kitty image inside scissor must render visible red pixels")
            XCTAssertEqual(outsideLeakedPixels, 0, "GPU scissor must clip all glyphs & images strictly outside clipRect")
        }
        #endif
    }

    // MARK: - 6. clearSessionScopedState Resets Pan & Manual Scale
            _ = try await puller.next("end2"); _ = try await puller.next("ended")

            let reconnTicket = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            XCTAssertEqual(reconnTicket.pty?.cols, 80, "Unconfirmed claim must NOT pollute reconnect cols")
            XCTAssertEqual(reconnTicket.pty?.rows, 24, "Unconfirmed claim must NOT pollute reconnect rows")
        }

        // 4B. Full Core + real-socket Attachment: observer resizes to 120x40 -> requestControl() -> host confirms promotion
        // -> Core syncs resize(120x40) -> commits attachment.size = 120x40 -> silent disconnect -> reconnect ticket carries 120x40!
        try await withAttachmentServer { server in
            let e1 = "conf-1"; let e2 = "conf-2"
            await server.enqueue(scriptEvents, .stream(epoch: e1, try AttachmentWireFixture.sseSnapshot(epoch: e1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-c1", ticket: "tc1"))
            let head1 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-c", replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "Other"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tc1", .upgrade(head1, allowClientDisconnect: true))

            await server.enqueue(scriptEvents, .stream(epoch: e2, try AttachmentWireFixture.sseSnapshot(epoch: e2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-c2", ticket: "tc2"))
            let head2 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-c", resumed: true, replayFrom: 0, replayUntil: 0,
                role: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac", controlLease: "lease-c"
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tc2", .upgrade(head2))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: e1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24),
                term: "xterm", requestContext: .init(source: .background)
            )
            let core = TerminalSessionCore(
                transport: attachment, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            core.start()
            try await withAirTTYTestDeadline("core attached as observer", timeout: .seconds(5)) { @MainActor in
                while core.state.controlState?.role != .observer { try Task.checkCancellation(); await Task.yield() }
            }
            let pty1 = try await server.request("GET /v1/conn/stream/pty?ticket=tc1", timeout: .seconds(5))

            core.resize(TerminalSize(cols: 120, rows: 40))
            let claimResult = await core.requestControl()
            XCTAssertEqual(claimResult, .submitted)
            let (ft1, claimPayload) = try await pty1.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft1, AirTTYPTYFrame.control)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: claimPayload) as? NSDictionary,
                           ["type": "claim_control", "cols": 120, "rows": 40])

            // Host confirms promotion -> Core automatically syncs resize(120x40) -> attachment.size becomes 120x40!
            try await pty1.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac"))
            let (ft2, resizePayload) = try await pty1.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft2, AirTTYPTYFrame.resize)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: resizePayload) as? NSDictionary,
                           ["cols": 120, "rows": 40])
            try await withAirTTYTestDeadline("attachment size updated to 120x40", timeout: .seconds(5)) {
                while await attachment.size != TerminalSize(cols: 120, rows: 40) { try Task.checkCancellation(); await Task.yield() }
            }

            // Silent disconnect -> wait for daemonRestarting -> reconnect ticket carries confirmed 120x40!
            pty1.close()
            try await withAirTTYTestDeadline("core entered daemonRestarting", timeout: .seconds(5)) { @MainActor in
                while core.state.link != .daemonRestarting { try Task.checkCancellation(); await Task.yield() }
            }
            try await server.request(scriptEvents, index: 0, timeout: .seconds(5)).close()
            let reconnTicket = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            XCTAssertEqual(reconnTicket.pty?.cols, 120)
/usr/bin/git
26:   - **晋升统一走唯一 resize 路径**：任何 `observer → controller` 晋升一律调 `writer.requestControllerLayoutSync(force: true)`，经唯一路径 `writer → attachment.resize(latestLocalLayoutSize, token:) → activity.resize` 写线；宿主 `CommitSize` 对同尺寸不新增尺寸边界、不发额外 `outputSize`；写线返回 `true` 同步更新 `AirTTYTerminalAttachment.size` 与 `lastSubmittedResizeRevision`。`nil → controller` 仅在 `localLayoutRevision != lastSubmittedResizeRevision` 时补发；`observer`（含 `shared`）不在附着/重连/切主题时主动推送；未被接受的 `claim_control` 绝不修改 `AirTTYTerminalAttachment.si
62:17. `TerminalSessionTransportWriter.swift` — `LocalResizeTarget` 仅 `.attached(attachEpoch:handleID:sessionID:permissionEpoch:)`；单槽 `PendingLocalSync(target:forceSync:)` 不缓存 `size`，`resolve` 实时读 `admissionState` 最新值；`resizeTask` 仅 `sent == true` 调 `markResizeSubmitted`。
65:20. `TerminalSessionEventHandler.swift` & **新增 `TerminalSessionEventHandler+Size.swift`**（保持原文件 `<= 500` 行）— `.outputSize` 更新 `stateGuard`/`currentParsedSize`/`state.gridSize`/checkpoint；`.controlChanged` 中 `observer → controller` 调 `writer.requestControllerLayoutSync(force: true)`，`nil → controller` 仅在 `hasUnsubmittedLocalLayout` 时调 `force: false`；`.controlDenied` 直接清理 `waitingForControl`。
88:39. `App/macOS/Terminal/Session/{TerminalSessionPresentation,SSHTerminalSession+StateForwarding,MacTerminalConfigurationSync}.swift` & `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift` — 暴露 `remoteGridSize` / `localViewportCapacity`；不一致时旁观者横幅显示宿主尺寸 + 控制者名 + 已接通「接管控制」按钮，可写受限时显示「实际尺寸」。
108:   - **同 leg 跨仲裁周期且 Core 滞后**（Connection 同 leg 内完成自动晋升 1→2 与再次降权 2→3，Core 暂停未消费，释放暂停在 `onBeforeWireWrite` 与入口前的旧 `claim` → 因 `1 != 3` 零字节写线；恢复 Core 消费后新 `claim` 独立成功）。
109:   - **旁观者调窗 → 接管 → 静默断线重连**（晋升经统一 resize 更新 `attachment.size = 120×40`，重连直接带 `120×40`；未接管/失败/取消 claim 绝不污染 `attachment.size`；晋升后写线前即断线则重连自动补发 `120×40`）。
134:12. `App/iOS/Terminal/{TerminalSessionStatePresentation,TerminalSessionStateControls,TerminalSessionPage}.swift` — 不一致横幅展示宿主尺寸 + 控制者名 + 已接通「接管控制」；手动缩放覆盖时展示已接通「适应屏幕」（调 `resetViewportZoom()`，零假按钮）。
148:5. 横幅文案正确，「接管控制」与「适应屏幕」均 100% 接通，`scripts/check-unwired-hooks.sh` PASS。
156:3. **尺寸不一致横幅文案**：旁观者显示 `"远端尺寸 94×37（由 <设备名> 控制）"` + 既有「接管控制」；可写受限时显示 `"实际尺寸 94×37"`；iOS 手动捏合覆盖时额外显示「适应屏幕」。是否认可？

hook: PostToolUse
hook: PostToolUse Completed
warning: Codex could not update marketplace `claude-mem-local`: git clone marketplace source timed out after 30s: Cloning into '/Users/y/.codex/.tmp/marketplaces/.staging/marketplace-macos-lVueDX/checkout'...
fatal: early EOF
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; sed -n '1,85p;168,266p' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift; sed -n '18,29p' /tmp/airtty-term-size-bc-final-specs.md; rg -n 'canWrite' Packages/SSHMonKit/Sources/SSHMonCore/Connection/PTYControlWireTypes.swift; rg -n 'pixelX|\\.sgrPixel' Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift | head -20; rg -n 'remoteGridSize|syncDisplayedDimensions|columns =|rows =' App/macOS/Terminal/Session/SSHTerminalSession*; ls /Applications/Xcode.app/Contents/Developer/usr/bin/git" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
import Foundation
import os

private struct InputCursor: Sendable, Equatable {
    var stamp = WriteAdmissionStamp()
    var role: AirTTYPTYControlState.Role?
    var writable = false
    var arbitrationEpoch: UInt64 = 0
    var controlDeniedSeq: UInt64 = 0

    mutating func advance(_ event: AirTTYTerminalEvent) {
        switch event {
        case .attached(let info):
            stamp.attachEpoch &+= 1
            stamp.handleID = info.writeHandleID
            stamp.sessionID = info.sessionID
            stamp.writableGeneration = info.shellGeneration
            stamp.online = true
            stamp.inReplay = info.replayUntil > info.replayFrom
            stamp.replayLeg = 0
            writable = false
            role = nil
            arbitrationEpoch = 0
        case .replayLegChanged(let leg, let inReplay):
            stamp.replayLeg = leg
            stamp.inReplay = inReplay
        case .replayEnded:
            stamp.inReplay = false
        case .shellReplaced(let generation):
            stamp.writableGeneration = generation
            stamp.generationEpoch &+= 1
        case .controlChanged(let control):
            if let connectionEpoch = control.arbitrationEpoch {
                arbitrationEpoch = connectionEpoch
            } else if role != control.role {
                arbitrationEpoch &+= 1
            }
            role = control.role
            // A grant must not authorize input from an earlier read-only frame.
            if writable != control.canWrite { stamp.permissionEpoch &+= 1 }
            writable = control.canWrite
        case .controlDenied:
            controlDeniedSeq &+= 1
        case .reconnecting, .daemonRestarting:
            // The original handle still owns Q40 until replacement or end.
            if stamp.online { stamp.connectionEpoch &+= 1 }
            stamp.online = false
        case .reconnected:
            stamp.online = true
        case .ended:
            stamp.sessionID = nil
            role = nil
            writable = false
            stamp.online = false
            stamp.inReplay = false
        case .output, .outputSize, .streamGap, .routeChanged, .input, .reconnectFailed:
            break
        }
    }
}

/// Single authoritative atomic admission gate shared by `runEventReader`, `@MainActor` callers,
/// `parserQueue`, and `TerminalSessionTransportWriter` (B1, B4, Structural #4).
///
/// Tracks two epoch perspectives under one `OSAllocatedUnfairLock`:
/// - `delivered`: updated synchronously in `runEventReader` the instant `iterator.next()` returns
///   an event (BEFORE enqueueing into `TerminalOutputCoalescer`).
/// - `parsed`: updated on `parserQueue` when the corresponding barrier executes.
/// Also owns session lifecycle termination and the single configuration queue so first entry into
/// any terminal state (detaching / ended / revoked) settles pending configuration once off-lock.
final class TerminalSessionInputGate: Sendable {
    private struct State: Sendable {
        var delivered = InputCursor()
        var parsed = InputCursor()
        var onAdmissionChanged: (@Sendable () -> Void)?
        var configuration: TerminalSessionConfigurationQueue
        /// Single owner of the local view's desired layout size and monotonic revision.
        var latestLocalLayoutSize: TerminalSize
        var localLayoutRevision: UInt64 = 0
        var lastSubmittedResizeRevision: UInt64 = 0

        func snapshot(closed: Bool = false) -> WriteAdmissionSnapshot {
            WriteAdmissionSnapshot(isOpen: !closed && isWriteOpen, current: delivered.stamp,
                                   writable: delivered.writable)
        }
        lock.withLock { $0.localLayoutRevision != $0.lastSubmittedResizeRevision }
    }

    var deliveredControlDeniedSeq: UInt64 {
        lock.withLock { $0.delivered.controlDeniedSeq }
    }

    func recordLocalLayoutResizeIntent(_ size: TerminalSize) -> Bool {
        guard scope?.isLive != false else { markRevoked(); return false }
        return lock.withLock { state in
            guard !state.isTerminated, !state.isHistoryOnly else { return false }
            guard state.latestLocalLayoutSize != size else { return false }
            state.latestLocalLayoutSize = size
            state.localLayoutRevision &+= 1
            return true
        }
    }

    func markResizeSubmitted(revision: UInt64) {
        lock.withLock { state in
            if revision > state.lastSubmittedResizeRevision {
                state.lastSubmittedResizeRevision = revision
            }
        }
    }

    func resizeAdmissionState() -> ResizeAdmissionState {
        let live = scope?.isLive != false
        return lock.withLock { state in
            ResizeAdmissionState(
                isTerminated: state.isTerminated || !live,
                isHistoryOnly: state.isHistoryOnly,
                parsed: state.parsed.stamp,
                deliveredAttachEpoch: state.delivered.stamp.attachEpoch,
                deliveredWritable: state.delivered.writable,
                deliveredPermissionEpoch: state.delivered.stamp.permissionEpoch,
                latestLocalLayoutSize: state.latestLocalLayoutSize,
                localLayoutRevision: state.localLayoutRevision,
                lastSubmittedResizeRevision: state.lastSubmittedResizeRevision,
                deliveredSnapshot: state.snapshot(closed: !live)
            )
        }
    }

    func onAdmissionChanged(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { $0.onAdmissionChanged = handler }
    }

    // Queue operations take the gate lock. Notify and settle continuations only after
    // unlocking, and let the writer re-read the current snapshot even if notifications overlap.
    private func update<Result: Sendable>(_ change: @Sendable (inout State) -> Result) -> Result {
        let (result, observer, droppedConfig) = lock.withLock {
            state -> (Result, (@Sendable () -> Void)?, CheckedContinuation<TerminalConfigurationResult, Never>?) in
            let previous = state.snapshot()
            let previousParsed = state.parsed.stamp
            let wasTerminated = state.isTerminated
            let result = change(&state)
            let terminatedNow = !wasTerminated && state.isTerminated
            let dropped = terminatedNow ? state.configuration.close() : nil
            let notify = (previous != state.snapshot() || previousParsed != state.parsed.stamp || terminatedNow)
                ? state.onAdmissionChanged
                : nil
            return (result, notify, dropped)
        }
        droppedConfig?.resume(returning: .closed)
        observer?()
        return result
    }

    @discardableResult
    func submitConfiguration(
        _ configuration: TerminalEngineConfiguration,
        continuation: CheckedContinuation<TerminalConfigurationResult, Never>,
        schedule: () -> Void
    ) -> Bool {
        if scope?.isLive == false {
            markRevoked()
            continuation.resume(returning: .closed)
            return false
        }
        let (action, layoutChanged) = lock.withLock { state -> (TerminalSessionConfigurationQueue.SubmitAction, Bool) in
            let action = state.configuration.submit(configuration, continuation: continuation, isClosed: state.isTerminated)
            var changed = false
            if case .queued = action, !state.isHistoryOnly {
                let requested = TerminalSize(cols: configuration.layout.columns, rows: configuration.layout.rows)
                if state.latestLocalLayoutSize != requested {
                    state.latestLocalLayoutSize = requested
                    state.localLayoutRevision &+= 1
                    changed = true
                }
            }
            return (action, changed)
        }
        switch action {
        case .settleNow(let result):
            continuation.resume(returning: result)
        case .queued(let replaced, let shouldSchedule):
            replaced?.resume(returning: .superseded)
            if shouldSchedule { schedule() }
   - `AirTTYPTYControlState` 增加本地内部元数据 `var arbitrationEpoch: UInt64? = nil`（不参与线缆 `CodingKeys` 与线缆 `Equatable`/`Hashable`，同 `AirTTYTerminalAttachedInfo.writeHandleID` 模式）。
   - Core 的 `WriteAdmissionStamp` / `InputCursor` 原样记录 Connection 发出的 `replayLeg`（`.attached` 置 `0`，`.replayLegChanged` 置 `leg`）与 `arbitrationEpoch`（`.attached` 置 `0`，`.controlChanged` 原样采用 `control.arbitrationEpoch`；仅合成测试替身 `nil` 时兼容按角色变化回退）。`waitingForControl` UI 等待态在 `.controlDenied` 到达时直接清理，不伪造 `arbitrationEpoch` 递增。
   - **严禁在 Activity 入口重新捕获 leg / epoch**：
     - `resize` 携带 `TerminalWriteToken(handleID:generation:replayLeg:isCurrent:)`，Activity 在入口与 `send(...)`（`onBeforeWireWrite` 之后、`wire.write` 之前）直接比对 `token.replayLeg == splitter.replayLeg` + `canWrite` + `revocationSeq` + `token.isCurrent()` + 代次匹配。
     - `claimControl` 携带 `(expectedGeneration, expectedReplayLeg, expectedArbitrationEpoch, size, isCurrent)`：
       - Core `TerminalControlRequest` 持有完整 `admission: TerminalControlAdmission`（含 `target.replayLeg` 与 `arbitrationEpoch`）去重；`isCurrent` 检查 `inputGate.controlAdmission(requireParsed: false) == admission`。
       - Attachment `AirTTYTerminalAttachment.claimControl` 仅当 `pendingClaim.request` 的 `(generation, replayLeg, arbitrationEpoch)` 全匹配且 `pendingClaim.request.isCurrent()` 为真时复用；若新请求任一单调坐标更新或旧请求失效，调用 `invalidateClaim()` 建新 task；严格落后于仍有效旧请求则返回 `false`。
       - Activity `claimControl` 在入口及 `send(...)`（`onBeforeWireWrite` 之后、`wire.write` 之前）直接比对 `claim.matches(sessionID, deliveryGate.clientInstanceID, writableShellGeneration, replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch)`。
   - **晋升统一走唯一 resize 路径**：任何 `observer → controller` 晋升一律调 `writer.requestControllerLayoutSync(force: true)`，经唯一路径 `writer → attachment.resize(latestLocalLayoutSize, token:) → activity.resize` 写线；宿主 `CommitSize` 对同尺寸不新增尺寸边界、不发额外 `outputSize`；写线返回 `true` 同步更新 `AirTTYTerminalAttachment.size` 与 `lastSubmittedResizeRevision`。`nil → controller` 仅在 `localLayoutRevision != lastSubmittedResizeRevision` 时补发；`observer`（含 `shared`）不在附着/重连/切主题时主动推送；未被接受的 `claim_control` 绝不修改 `AirTTYTerminalAttachment.size` 或 `lastSubmittedResizeRevision`。
4. **GPU 统一几何与裁切**：呈现用 `TerminalLayoutSnapshot.columns/rows` 严格取权威 `frame.cols/rows`（绝不取本地视口容量）；动态视口裁切全部移出 CPU 行缓存（`TerminalRowVisualOverlaySignature` 删除 `rowLocalClipRect`），共用单一 `effectiveViewportClipRect = usableContentRectPoints.intersection(customClip ?? viewportBoundsPoints)`（GPU 硬件 `setScissorRect`、hitTest、无障碍、IME 统一使用，无 identity vs scaled 分支），保留 `template.decClipRect`（DECDHL）与 `TerminalImagePlacementBuilder` 网格空间图片裁切。

---
3779:                res = mouseProtocol == .sgrPixel ? modeSet : modeReset
4858:                mouseProtocol = .sgrPixel
6326:        pixelX: Int,
6339:        case .sgrPixel:
6341:            return cc.CSI + Array("<\(buttonFlags);\(pixelX);\(pixelY)\(m)".utf8)
6355:      sendEvent(buttonFlags: buttonFlags, x: x, y: y, pixelX: x, pixelY: y)
6364:    public func sendEvent (buttonFlags: Int, x: Int, y: Int, pixelX: Int, pixelY: Int)
6373:            pixelX: pixelX,
6385:    public func sendMotion (buttonFlags: Int, x: Int, y: Int, pixelX: Int, pixelY: Int)
6387:        sendEvent(buttonFlags: buttonFlags+32, x: x, y: y, pixelX: pixelX, pixelY: pixelY)
App/macOS/Terminal/Session/SSHTerminalSessionTypes.swift:127:        var columns = 80
App/macOS/Terminal/Session/SSHTerminalSessionTypes.swift:128:        var rows = 24
App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift:28:        set { if dimensionsState.columns != newValue { dimensionsState.columns = newValue } }
App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift:33:        set { if dimensionsState.rows != newValue { dimensionsState.rows = newValue } }
App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift:113:    var remoteGridSize: TerminalSize? {
App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift:126:        guard let remote = remoteGridSize else { return false }
App/macOS/Terminal/Session/SSHTerminalSession+Lifecycle.swift:319:                    self?.syncDisplayedDimensions()
App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:149:    /// `remoteGridSize` while attached and local viewport capacity while detached.
App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:150:    func syncDisplayedDimensions() {
App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:154:        let displayCols = remoteGridSize?.cols ?? layout.columns
App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:155:        let displayRows = remoteGridSize?.rows ?? layout.rows
App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:156:        if columns != displayCols { columns = displayCols }
App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:157:        if rows != displayRows { rows = displayRows }
App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:161:        syncDisplayedDimensions()
App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:164:                companion.syncDisplayedDimensions()
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:396:        syncDisplayedDimensions()
/Applications/Xcode.app/Contents/Developer/usr/bin/git

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export GIT_OPTIONAL_LOCKS=0; gittool=/Applications/Xcode.app/Contents/Developer/usr/bin/git; $gittool diff HEAD --name-only | grep swift | xargs wc -l | awk '"'"'$1>500'"'; "'$gittool diff HEAD -U0 | grep '"'"'^+'"' | grep -E 'arbitrationEpoch|\\.size =|currentOutputSize|pendingSize|markDirty|scrollbackChanged|claim.matches|isCurrent\\(|canWrite|requestControl\\(|liveViewport|rowTopPoints|scissor|replayLeg =='; rg -n 'var canWrite' Packages/SSHMonKit/Sources/SSHMonCore/Connection; sed -n '105,130p' App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift; sed -n '126,184p' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 7ms:
     501 Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentClosingTests.swift
     506 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionClientSocketTests.swift
     506 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBackpressureTests.swift
     502 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYFrameSplittingTests.swift
     526 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYReplayBoundaryTests.swift
     503 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYSessionsTests.swift
     526 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdFixture.swift
     536 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalEngineConfigurationTests.swift
     502 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSemanticSnapshotTests.swift
     524 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1Tests.swift
     527 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionTestHelpers.swift
    7519 Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
   46926 total
+        return isCurrent() && stateLock.withLock { $0.currentSessionID == sessionID && $0.currentGeneration == expectedGeneration }
+    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { token.isCurrent() }
+        guard started, !ended, !finished, isCurrent(),
+        guard started, !ended, !finished, token.isCurrent() else { return false }
+        return sessionID == attachedInfo.sessionID && expectedGeneration == attachedInfo.shellGeneration && isCurrent()
+    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { token.isCurrent() }
+        stampedInitial.arbitrationEpoch = 1
+              claim.matches(sessionID, deliveryGate.clientInstanceID, writableShellGeneration,
+                            replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch) else { return false }
+                      claim.matches(sessionID, deliveryGate.clientInstanceID, writableShellGeneration,
+                                    replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch)
+    private(set) var arbitrationEpoch: UInt64 = 1
+    private(set) var currentOutputSize: (cols: Int, rows: Int)?
+    private var pendingSizes: [SizeBoundary] = []
+    private var pendingSizeIndex = 0
+    private var pendingSizeCount: Int {
+        pendingSizes.count - pendingSizeIndex
+        pendingSizeIndex < pendingSizes.count ? pendingSizes[pendingSizeIndex] : nil
+        pendingSizeIndex < pendingSizes.count ? pendingSizes[pendingSizes.count - 1] : nil
+        stampedInitial.arbitrationEpoch = 1
+                pendingSizes[pendingSizes.count - 1] = SizeBoundary(atOffset: atOffset, cols: cols, rows: rows)
+                guard pendingSizeCount < Self.maxPendingSizeBoundaries else {
+                pendingSizes.append(SizeBoundary(atOffset: atOffset, cols: cols, rows: rows))
+            currentOutputSize = (cols, rows)
+        pendingSizes.append(SizeBoundary(atOffset: atOffset, cols: cols, rows: rows))
+        currentOutputSize = nil
+        pendingSizes.removeAll(keepingCapacity: true)
+        pendingSizeIndex = 0
+        currentOutputSize = nil
+            arbitrationEpoch &+= 1
+        stampedControl.arbitrationEpoch = arbitrationEpoch
+            arbitrationEpoch &+= 1
+        next.arbitrationEpoch = arbitrationEpoch
+                    arbitrationEpoch &+= 1
+                updated.arbitrationEpoch = arbitrationEpoch
+            guard currentOutputSize != nil else {
+        while pendingSizeIndex < pendingSizes.count,
+              pendingSizes[pendingSizeIndex].atOffset <= offset {
+            let boundary = pendingSizes[pendingSizeIndex]
+            currentOutputSize = (boundary.cols, boundary.rows)
+            pendingSizeIndex += 1
+        while pendingSizeIndex < pendingSizes.count,
+              pendingSizes[pendingSizeIndex].atOffset <= limitOffset {
+            pendingSizeIndex += 1
+        if pendingSizeIndex == pendingSizes.count {
+            pendingSizes.removeAll(keepingCapacity: true)
+            pendingSizeIndex = 0
+        } else if pendingSizeIndex >= 32 && pendingSizeIndex * 2 >= pendingSizes.count {
+            pendingSizes.removeFirst(pendingSizeIndex)
+            pendingSizeIndex = 0
+    let arbitrationEpoch: UInt64
+        arbitrationEpoch: UInt64,
+        self.arbitrationEpoch = arbitrationEpoch
+        arbitrationEpoch: UInt64
+            && self.replayLeg == replayLeg && self.arbitrationEpoch == arbitrationEpoch
+            && permit.whileLive() && active.withLock { $0 } && isCurrent()
+              isCurrent() else { return false }
+            let existingStillCurrent = existing.isCurrent()
+                && existing.replayLeg == expectedReplayLeg
+                && existing.arbitrationEpoch == expectedArbitrationEpoch {
+                || expectedArbitrationEpoch > existing.arbitrationEpoch
+            arbitrationEpoch: expectedArbitrationEpoch,
+        guard !Task.isCancelled, !stopped, !deliveryGate.isCancelled, canWrite,
+              auth.token.replayLeg == splitter.replayLeg,
+              auth.token.isCurrent() else { return false }
+              token.isCurrent() else { return false }
+            guard sent, handle?.clientInstanceID == target.clientInstanceID, token.isCurrent() else { return false }
+            self.size = size
+    var arbitrationEpoch: UInt64?
+        self.arbitrationEpoch = nil
+                checkpointController.markDirty(isEnded: isEnded)
+        if commit.gridChanged || commit.scrollbackChanged {
+            checkpointController.markDirty(isEnded: isEnded)
+            guard !Task.isCancelled, isCurrent() else {
+                    expectedArbitrationEpoch: admission.arbitrationEpoch,
+            arbitrationEpoch = 0
+            if let connectionEpoch = control.arbitrationEpoch {
+                arbitrationEpoch = connectionEpoch
+                arbitrationEpoch &+= 1
+                if token.isCurrent() {
+        stampedControl.arbitrationEpoch = 1
+                if let epoch = state.arbitrationEpoch {
+                arbitrationEpoch: currentArbitrationEpoch
+        return claim.matches(
+            replayLeg: snapshot.replayLeg, arbitrationEpoch: snapshot.arbitrationEpoch
+                    && token.replayLeg == currentReplayLeg,
+        guard initial.eligible, token.isCurrent() else { return false }
+    private var arbitrationEpoch: UInt64 = 0
+              replayLeg == expectedReplayLeg,
+              arbitrationEpoch > 0,
+              arbitrationEpoch == expectedArbitrationEpoch,
+              isCurrent() else { return false }
+        guard !finished, token.isCurrent() else { return false }
+            replayLeg = 0; arbitrationEpoch = 0; currentRole = nil
+            if let epoch = state.arbitrationEpoch {
+                arbitrationEpoch = epoch
+                arbitrationEpoch &+= 1
+        return sessionID == attachedInfo.sessionID && expectedGeneration == attachedInfo.shellGeneration && isCurrent()
+    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { token.isCurrent() }
+    /// Unified effective top-down clip rectangle shared by GPU scissor, hit-test, a11y, and IME
+        let localY = min(gridHeightPts, max(0.0, gridPoint.y - layout.rowTopPoints(viewportRow: 0)))
+        guard let scissorRect = resolveScissorRect(
+        encoder.setScissorRect(scissorRect)
+        // 3. Emit unscaled grid-space GPU quads & shaped preedit glyphs (GPU scissor enforces viewport clip).
+        // Dynamic viewport clipping is enforced by GPU hardware scissor.
+        // Dynamic viewport clipping is enforced by GPU hardware scissor; retain DEC row-intrinsic clip only.
+            // Dynamic viewport clipping is enforced uniformly by GPU hardware scissor.
+    public let scrollbackChanged: Bool
+    public init(gridChanged: Bool, scrollbackChanged: Bool = false, appliedCols: Int, appliedRows: Int, anythingChanged: Bool) {
+        self.gridChanged = gridChanged; self.scrollbackChanged = scrollbackChanged
+    ) -> (anythingChanged: Bool, scrollbackChanged: Bool) {
+            anythingChanged: metricsChanged || gridChanged || paletteChanged || cursorChanged || scrollbackChanged,
+            scrollbackChanged: scrollbackChanged
+        var scrollbackChanged = false
+            scrollbackChanged = outcome.scrollbackChanged
+                gridChanged: false, scrollbackChanged: scrollbackChanged,
+            scrollbackChanged = outcome.scrollbackChanged
+            scrollbackChanged: scrollbackChanged,
+    private var liveViewportTransform: TerminalViewportTransform {
+        let maxPan = liveViewportTransform.maxPanOffset
+        let transform = liveViewportTransform
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift:58:    var canWrite: Bool { splitter.controlState.canWrite }
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalEvent.swift:88:    var canWrite: Bool {
    var isObserverReadOnly: Bool {
        guard !isDemo, let state = core?.state, !state.isHistoryOnly, case .attached = state.link else {
            return false
        }
        return state.controlState?.role == .observer && !state.canWrite
    }

    /// Authoritative remote PTY grid dimensions when live-attached.
    var remoteGridSize: TerminalSize? {
        guard !isDemo, let state = core?.state, !state.isHistoryOnly, case .attached = state.link else {
            return nil
        }
        return state.gridSize
    }

    /// Current local macOS viewport cell capacity (computed from view bounds, font, and insets).
    var localViewportCapacity: TerminalSize {
        TerminalSize(cols: max(2, dimensionsState.localColumns), rows: max(1, dimensionsState.localRows))
    }

    var hasViewportSizeMismatch: Bool {
        guard let remote = remoteGridSize else { return false }
        return remote != localViewportCapacity
    }

    var connectionRoute: AirTTYRoute? {

    func testRemoteApplyConfigurationPreservesAuthoritativeGridAndDeterministicInterleavings() async throws {
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-cfg")),
            .controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "Mac")),
            .replayEnded(at: 0),
            .outputSize(cols: 94, rows: 37, atOffset: 0),
            .output(.init(bytes: Data("HOST-94x37".utf8), kind: .live, offsets: 0..<10, shellGeneration: 1))
        ])
        let core = makeCore(transport: transport, initialSize: TerminalSize(cols: 80, rows: 24))
        core.start()
        try await waitForState("authoritative grid 94x37") {
            core.state.gridSize == TerminalSize(cols: 94, rows: 37) && core.state.canWrite
        }
        await core.waitUntilParserIdle()
        let baselineResizes = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        let dirtyBeforeTheme = core.driver.checkpointController.dirtySequence

        // Theme-only change at unchanged capacity (80x24): ZERO resize, grid stays 94x37, AND checkpoint stays clean (P2 #2)!
        let themeResult = await core.applyConfiguration(makeConfig(revision: 1, cols: 80, rows: 24, themeSeed: 1))
        XCTAssertEqual(themeResult, .applied)
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.gridSize, TerminalSize(cols: 94, rows: 37))
        XCTAssertEqual(core.driver.checkpointController.dirtySequence, dirtyBeforeTheme, "Theme-only remote config must not dirty checkpoints")
        let resizesAfterTheme = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(resizesAfterTheme.count, baselineResizes.count)

        // Deterministic Interleaving #1: enqueue cfg1 (120x40), wait until inputGate records 120x40, then enqueue cfg2 (120x40 theme).
        let cfg1 = makeConfig(revision: 2, cols: 120, rows: 40, themeSeed: 1)
        let cfg2 = makeConfig(revision: 3, cols: 120, rows: 40, themeSeed: 2)
        core.driver.parserQueue.suspend()
        let t1 = Task { @MainActor in await core.applyConfiguration(cfg1) }
        try await waitForState("cfg1 recorded on inputGate") { core.driver.inputGate.latestLocalLayoutSize == TerminalSize(cols: 120, rows: 40) }
        let t2 = Task { @MainActor in await core.applyConfiguration(cfg2) }
        await Task.yield()
        core.driver.parserQueue.resume()
        let (r1, r2) = await (t1.value, t2.value)
        XCTAssertEqual(r1, .superseded)
        XCTAssertEqual(r2, .applied)
        await core.driver.writer.drain()
        let sent1 = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(sent1.last, TerminalSize(cols: 120, rows: 40))
        XCTAssertEqual(core.state.gridSize, TerminalSize(cols: 94, rows: 37))

        // Deterministic Interleaving #2: enqueue cfg3 (125x41), wait until recorded, then immediately core.resize(140x50).
        let cfg3 = makeConfig(revision: 4, cols: 125, rows: 41, themeSeed: 3)
        core.driver.parserQueue.suspend()
        let cfgTask = Task { @MainActor in await core.applyConfiguration(cfg3) }
        try await waitForState("cfg3 recorded on inputGate") { core.driver.inputGate.latestLocalLayoutSize == TerminalSize(cols: 125, rows: 41) }
        core.resize(TerminalSize(cols: 140, rows: 50))
        core.driver.parserQueue.resume()
        _ = await cfgTask.value
        await core.driver.writer.drain()
        let sent2 = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(sent2.last, TerminalSize(cols: 140, rows: 50), "Newer resize must win without regressing to 125x41")
        await core.detach()
    }

    func testRejectedResizeConsumesOnceWithoutRetryLoopAndRetriesOnReplayLegAdvance() async throws {

hook: PostToolUse
hook: PostToolUse Completed
codex
I found a shared-observer resize path that bypasses the controller check. I’m checking it against the spec and tracing whether the new tests would catch it. I also found that the banner test calls the session directly.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; gittool=/Applications/Xcode.app/Contents/Developer/usr/bin/git; sed -n '84,96p' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalEvent.swift; "'$gittool diff HEAD -- App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift App/macOS/Workbench/LocalPTYSession.swift; rg -n '"'outputSize|resize\\(' App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift; rg -n 'shared|旁观' /tmp/airtty-term-size-bc-final-specs.md | cut -c1-400; nl -ba Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift | sed -n '220,262p;353,405p'; rg -n -A15 'func applyOverflowReset' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift; rg -n 'requestControl|接管控制' App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift; "'$gittool diff HEAD --numstat | grep -E '"'ReplayBoundary|TestHelpers|EngineConfigurationTests'" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
        }
    }

    /// Writable iff the confirmed role is controller or the session write mode is shared (§2).
    var canWrite: Bool {
        role == .controller || writeMode == "shared"
    }
}

/// Immutable attachment metadata emitted once per opened PTY stream (§2).
public struct AirTTYTerminalAttachedInfo: Sendable, Equatable {
    // Local identity only. Synthetic transports use the session ID.
    var writeHandleID: String
diff --git a/App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift b/App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift
index e7c0376a..274f20ad 100644
--- a/App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift
+++ b/App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift
@@ -46,7 +46,7 @@ actor DemoTerminalPTYTransport: TerminalPTYTransport {
     private var ended = false
     private var finished = false
     private var nextOffset: UInt64 = 0
-    private var currentSize: TerminalSize?
+    private var currentSize: TerminalSize = TerminalSize(cols: 80, rows: 24)
 
     nonisolated var events: AsyncStream<AirTTYTerminalEvent> {
         AsyncStream(
@@ -138,6 +138,7 @@ actor DemoTerminalPTYTransport: TerminalPTYTransport {
             enqueue(.attached(info))
             enqueue(.controlChanged(control))
             enqueue(.replayEnded(at: 0))
+            enqueue(.outputSize(cols: currentSize.cols, rows: currentSize.rows, atOffset: 0))
             if !initialOutput.isEmpty {
                 enqueueLiveOutput(initialOutput)
             }
@@ -169,15 +170,31 @@ actor DemoTerminalPTYTransport: TerminalPTYTransport {
     func claimControl(
         forSessionID sessionID: String,
         expectedGeneration: UInt64,
-        size: TerminalSize
+        expectedReplayLeg: UInt64,
+        expectedArbitrationEpoch: UInt64,
+        size: TerminalSize,
+        isCurrent: @escaping @Sendable () -> Bool
     ) async throws -> Bool {
+        _ = (expectedReplayLeg, expectedArbitrationEpoch)
+        guard started, !ended, !finished, isCurrent(),
+              sessionID == self.sessionID, expectedGeneration == Self.shellGeneration else { return false }
+        let changed = (currentSize != size)
         currentSize = size
-        guard started, !ended, !finished else { return false }
-        return sessionID == self.sessionID && expectedGeneration == Self.shellGeneration
+        if changed {
+            enqueue(.outputSize(cols: size.cols, rows: size.rows, atOffset: nextOffset))
+        }
+        return true
     }
 
-    func resize(_ size: TerminalSize) async {
+    @discardableResult
+    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
+        guard started, !ended, !finished, token.isCurrent() else { return false }
+        let changed = (currentSize != size)
         currentSize = size
+        if changed {
+            enqueue(.outputSize(cols: size.cols, rows: size.rows, atOffset: nextOffset))
+        }
+        return true
     }
 
     /// Intentional no-op: Demo sessions are local previews and Demo session UI never provides
diff --git a/App/macOS/Workbench/LocalPTYSession.swift b/App/macOS/Workbench/LocalPTYSession.swift
index f3afbc9f..dead0f10 100644
--- a/App/macOS/Workbench/LocalPTYSession.swift
+++ b/App/macOS/Workbench/LocalPTYSession.swift
@@ -31,8 +31,18 @@ final class LocalPTYSession: Identifiable {
         let layout = surfaceView.currentLayoutSnapshot
         return TerminalSize(cols: max(2, layout.columns), rows: max(1, layout.rows))
     }
-    var columns: Int { currentTerminalSize.cols }
-    var rows: Int { currentTerminalSize.rows }
+    var remoteGridSize: TerminalSize? {
+        guard !isDemo, let state = controller.state, !state.isHistoryOnly, case .attached = state.link else {
+            return nil
+        }
+        return state.gridSize
+    }
+    var hasViewportSizeMismatch: Bool {
+        guard let remote = remoteGridSize else { return false }
+        return remote != currentTerminalSize
+    }
+    var columns: Int { remoteGridSize?.cols ?? currentTerminalSize.cols }
+    var rows: Int { remoteGridSize?.rows ?? currentTerminalSize.rows }
 
     @ObservationIgnored let terminal: SSHShellView
     @ObservationIgnored let surfaceView: MacTerminalSurfaceView
141:            enqueue(.outputSize(cols: currentSize.cols, rows: currentSize.rows, atOffset: 0))
184:            enqueue(.outputSize(cols: size.cols, rows: size.rows, atOffset: nextOffset))
190:    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
195:            enqueue(.outputSize(cols: size.cols, rows: size.rows, atOffset: nextOffset))
26:   - **晋升统一走唯一 resize 路径**：任何 `observer → controller` 晋升一律调 `writer.requestControllerLayoutSync(force: true)`，经唯一路径 `writer → attachment.resize(latestLocalLayoutSize, token:) → activity.resize` 写线；宿主 `CommitSize` 对同尺寸不新增尺寸边界、不发额外 `outputSize`；写线返回 `true` 同步更新 `AirTTYTerminalAttachment.size` 与 `lastSubmittedResizeRevision`。`nil → controller` 仅在 `localLayoutRevision != lastSubmittedResizeRevision
87:38. `App/macOS/Terminal/TerminalView/{SSHShellView,SSHShellView+LiveResize,SSHShellView+Viewport,SSHShellView+MouseAndMenu,SSHShellView+IME}.swift` — `isRemoteMouseReportingActive` 要求 `acceptsShellInput`（只读旁观者永远本地滚动/平移）；可写 TUI 鼠标模式支持水平滚轮（`abs(deltaX) > abs(deltaY)`）与 `Option + 滚轮` 本地平移；非鼠标模式先消费 `panOffset` 再衔接 scrollback。
88:39. `App/macOS/Terminal/Session/{TerminalSessionPresentation,SSHTerminalSession+StateForwarding,MacTerminalConfigurationSync}.swift` & `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift` — 暴露 `remoteGridSize` / `localViewportCapacity`；不一致时旁观者横幅显示宿主尺寸 + 控制者名 + 已接通「接管控制」按钮，可写受限时显示「实际尺寸」。
104:   - 远程 `applyConfiguration`（含 `shared` 切主题）不改权威网格、不改 checkpoint、本地容量不变时零 `resize`；配置合并交错反例 1（`120×40` 被同尺寸主题覆盖仍发出 `120×40`）与反例 2（旧 `120×40` 配置滞后于 `core.resize(140×50)` 不倒退）。
109:   - **旁观者调窗 → 接管 → 静默断线重连**（晋升经统一 resize 更新 `attachment.size = 120×40`，重连直接带 `120×40`；未接管/失败/取消 claim 绝不污染 `attachment.size`；晋升后写线前即断线则重连自动补发 `120×40`）。
112:   - 本地 `48×24` + 权威 `160×48`，平移到最右端断言 `hitTest`/超链接/选区/IME 均命中第 159 列；Find Bar 开启 + 缩放平移零 `shapeRow` 且无露空；非零 inset 下 `scale = 0.999` vs `1.0` 无裁剪跳变；空裁剪 `hitTest == nil` 且 GPU 零绘制；IME 无双重变换且平移重布局；`1.0x/1.5x/2.0x/3.0x` 含 DECDWL/DECDHL/Kitty-Sixel 像素与命中误差 `<= 1 px`；Mac 只读旁观者 TUI 鼠标模式本地平移 + 可写 TUI 水平滚轮/`Option+滚轮`本地平移 + 横幅。
124:4. `MobileTerminalView+SelectionAndSearch.swift` — `.tuiMouseDrag` 与远端滚轮严格要求 `interactionContext.isWritable`（只读旁观者永走本地 1 指平移）；新增双指平移 `twoFingerPanGesture`（`min=2, max=2`，中止惯性不触发分页，`|pinch.scale - 1| > 0.08` 让位给捏合）；远端超视口/只读模式下捏合独占调节 `manualViewportScale`（`[5.0 / fontPt, 1.0]`，零重排、零远端 resize），锚点验收语义为「合法区间 `[0, maxPan]` 保持不动点、越界夹持最近合法 pan、完全适配归零左上对齐、取消恢复起始比例与 pan」；网格与本地匹配且可写无手动比例时沿用既有 `temporaryF
146:3. 只读旁观者 + TUI 鼠标模式 1 指走本地 `.viewportPan`（零远端鼠标写入）；可写 TUI 鼠标模式 1 指走 `.tuiMouseDrag`、双指走 `.viewportPan`（取消惯性）、捏合 `|scale - 1| > 0.08` 让位；未贴边不触发 `MobileFullScreenTerminalView` 分页、贴边放行。
155:2. **可写 TUI 鼠标模式本地平移手势**：Mac 采用「水平滚动 + `Option + 滚轮`」，iOS 采用「专用双指平移（`|pinchScale - 1| > 0.08` 让位给捏合）」，只读旁观者永远走本地滚动/平移。是否认可？
156:3. **尺寸不一致横幅文案**：旁观者显示 `"远端尺寸 94×37（由 <设备名> 控制）"` + 既有「接管控制」；可写受限时显示 `"实际尺寸 94×37"`；iOS 手动捏合覆盖时额外显示「适应屏幕」。是否认可？
   220	    }
   221	
   222	    func discardInput(bytes: Int) { feedback.yield(.input(.discarded(bytes: bytes))) }
   223	
   224	    func claimControl(_ claim: AirTTYControlClaim, size: TerminalSize) throws -> Bool {
   225	        _ = try claim.payload(size)
   226	        let snapshot = lock.airttySync {
   227	            (
   228	                active: inputState == .active && !_isClosed,
   229	                generation: currentShellGeneration,
   230	                replayLeg: currentReplayLeg,
   231	                arbitrationEpoch: currentArbitrationEpoch
   232	            )
   233	        }
   234	        guard snapshot.active else { return false }
   235	        return claim.matches(
   236	            sessionID, clientInstanceID, snapshot.generation,
   237	            replayLeg: snapshot.replayLeg, arbitrationEpoch: snapshot.arbitrationEpoch
   238	        )
   239	    }
   240	
   241	    func write(_ data: Data, canQueue: Bool, forGeneration: UInt64?) async throws -> Bool {
   242	        guard !data.isEmpty else { return false }
   243	        let (sent, action) = try lock.airttySync { () -> (Bool, (@Sendable (Data) async -> Void)?) in
   244	            guard inputState != .ended, !_isClosed else { throw CancellationError() }
   245	            guard forGeneration == nil || forGeneration == currentShellGeneration else {
   246	                discardInput(bytes: data.count)
   247	                return (false, nil)
   248	            }
   249	            guard currentControl.canWrite else {
   250	                feedback.yield(.controlDenied(reason: "session write control is held by another attachment"))
   251	                return (false, nil)
   252	            }
   253	            if inputState == .awaitingReplacement || isQueueingInput {
   254	                if canQueue { queueInputLocked(data, notify: true) }
   255	                return (false, nil)
   256	            }
   257	            _writtenData.append(data)
   258	            if let error = airttyPopFirst(&writeErrors) { throw error }
   259	            return (true, writeAction)
   260	        }
   261	        await action?(data)
   262	        return sent
   353	    public func resize(_ size: TerminalSize) async throws {
   354	        try lock.airttySync {
   355	            _resizedSizes.append(size)
   356	            if let error = airttyPopFirst(&resizeErrors) { throw error }
   357	        }
   358	    }
   359	
   360	    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
   361	        let initial = lock.airttySync {
   362	            (
   363	                eligible: inputState != .ended && !_isClosed
   364	                    && token.handleID == clientInstanceID
   365	                    && token.replayLeg == currentReplayLeg,
   366	                replayLeg: currentReplayLeg
   367	            )
   368	        }
   369	        guard initial.eligible, token.isCurrent() else { return false }
   370	        return try lock.airttySync {
   371	            guard inputState != .ended, !_isClosed,
   372	                  token.handleID == clientInstanceID,
   373	                  currentReplayLeg == initial.replayLeg else { return false }
   374	            _resizedSizes.append(size)
   375	            if let error = airttyPopFirst(&resizeErrors) { throw error }
   376	            return true
   377	        }
   378	    }
   379	
   380	    func detachForTermination() async { _ = detach(preservePending: false) }
   381	    public func detach() async -> UInt64 { detach(preservePending: true) }
   382	
   383	    private func detach(preservePending: Bool) -> UInt64 {
   384	        let offset = lock.airttySync { () -> UInt64 in
   385	            _isDetached = true
   386	            _detachCount += 1
   387	            if !preservePending {
   388	                inputState = .ended
   389	                if let staged = stagedAdoptedInput {
   390	                    feedback.yield(.input(.discarded(bytes: staged.count)))
   391	                    stagedAdoptedInput = nil
   392	                }
   393	                discardInput()
   394	                feedback.finish()
   395	            } else if ptySessionID != nil && inputState == .active {
   396	                inputState = .awaitingReplacement
   397	            }
   398	            return scriptedDetachOffset ?? emittedOffset
   399	        }
   400	        buffer.finish()
   401	        return offset
   402	    }
   403	
   404	    public func waitExit() async throws -> Int32? {
   405	        try lock.airttySync {
159:    mutating func applyOverflowReset(baseOffset: UInt64, recoveryBytes: Int) throws -> [AirTTYTerminalEvent] {
160-        guard recoveryBytes >= 0 else {
161-            throw AirTTYConnectionHTTP.protocolError("Missing or invalid PTY overflow metadata")
162-        }
163-        var events: [AirTTYTerminalEvent] = []
164-        if baseOffset > offset {
165-            offset = baseOffset
166-            advancePendingGenerations()
167-            events.append(.streamGap(resumeAt: baseOffset))
168-            if let until = activeReplayUntil, offset >= until {
169-                activeReplayUntil = nil
170-                events.append(.replayEnded(at: offset))
171-            }
172-        }
173-        // Every accepted overflow reset unconditionally invalidates authoritative output size
174-        // and retires size boundaries up to the post-reset cursor so subsequent output requires a fresh `outputSize`.
181:                    actionButton(error == nil ? "接管控制" : "重新申请", systemImage: "hand.raised") {
182:                        Task { _ = await session.requestControl() }
9	0	Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYAttachmentSocketTestHelpers.swift
47	7	Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYReplayBoundaryTests.swift
75	39	Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalEngineConfigurationTests.swift
25	6	Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionTestHelpers.swift

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export GIT_OPTIONAL_LOCKS=0; gittool=/Applications/Xcode.app/Contents/Developer/usr/bin/git; $gittool diff HEAD --exit-code -- mesh/proto mesh/ptyhost mesh/connsvc mesh/conn/wire_pty.go '"'mesh/conn/testdata/contract/p2-09/hello*.json' 'mesh/conn/testdata/contract/p2-11/hello*.json'; echo protected="'$?; rg -n '"'DemoTerminalPTYTransport\\(|initialSize:|initialSize =' App/macOS/Terminal/Session App/macOS/Workbench/LocalPTYSession.swift; rg -n 'initialSize|latestLocalLayoutSize' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSession{Core,InputGate}.swift; sed -n '137,197p' App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift; rg -n 'scrollAccumulator|struct .*ScrollAccumulator' App/macOS Packages/SwiftTerm/Sources | head -20; rg -n 'func |currentOutputSize' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift; rg -n 'private var liveViewport|adjustViewportPanOffset|panOffset|currentLayoutSnapshot' Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView+Layout.swift; rg -n 'func resize|self.size|claimControl' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Input.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
protected=0
App/macOS/Workbench/LocalPTYSession.swift:79:        initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24)
App/macOS/Workbench/LocalPTYSession.swift:122:            initialSize: TerminalSize(cols: resolvedCols, rows: resolvedRows)
App/macOS/Workbench/LocalPTYSession.swift:268:        let demoTransport = DemoTerminalPTYTransport(
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:133:        let transport = DemoTerminalPTYTransport(
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:257:            initialSize: currentPTYSize,
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:78:        var latestLocalLayoutSize: TerminalSize
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:120:            latestLocalLayoutSize: initialLocalLayoutSize
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:163:    var latestLocalLayoutSize: TerminalSize {
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:164:        lock.withLock { $0.latestLocalLayoutSize }
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:179:            guard state.latestLocalLayoutSize != size else { return false }
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:180:            state.latestLocalLayoutSize = size
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:204:                latestLocalLayoutSize: state.latestLocalLayoutSize,
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:253:                if state.latestLocalLayoutSize != requested {
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:254:                    state.latestLocalLayoutSize = requested
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift:119:        initialSize: TerminalSize,
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift:133:            initialSize: initialSize,
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift:153:        initialSize: TerminalSize,
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift:170:        let clampedSize = TerminalSize(cols: max(2, initialSize.cols), rows: max(1, initialSize.rows))
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift:210:            initialSize: clampedSize,
    func testWritableTUIZeroDeltaBeganHorizontalNoOverflowAndMidGestureDemotion() throws {
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 400, height: 320))
        let surface = StubMacTerminalSurfaceHost(frame: view.bounds)
        let driver = RecordingMacTerminalSessionDriver(writable: true)
        driver.state.modes = TerminalModeSnapshot(alternateScreen: true, mouseReportingEnabled: true, mouseButtonMotionEnabled: true)
        driver.state.controlState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")
        // Non-overflowing grid (40x20 fits 1:1 in 400x320): horizontal-dominant gesture STILL must stay local (P1 #5)!
        surface.latestPresentedSnapshot = makeScaledSnapshot(gridCols: 40, gridRows: 20)
        view.bind(driver: driver, surfaceHost: surface)

        // 1. Zero-delta `.began` followed by horizontal `.changed` (-80, -4) must NOT leak into remote wheel!
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, phase: .began))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: -80, deltaY: -4, phase: .changed))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, phase: .ended))
        XCTAssertTrue(driver.sentInputs.isEmpty, "Zero-delta began + horizontal drag must not forward remote wheel")

        // 2. Now attach a scaled overflowing snapshot, start vertical remote wheel, then demote mid-momentum (P1 #4)!
        surface.latestPresentedSnapshot = makeScaledSnapshot(gridCols: 160, gridRows: 48)
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: -32, phase: .began))
        let remoteAfterBegin = driver.sentInputs.count
        XCTAssertGreaterThan(remoteAfterBegin, 0, "Controller vertical wheel must report remote mouse")

        // Demote to read-only observer mid-gesture during momentum!
        driver.state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "OtherMac")
        driver.state.controlRole = .observer
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: -25, deltaY: -40, momentumPhase: .changed))
        view.handleScrollWheel(with: try makeScrollEvent(deltaX: 0, deltaY: 0, momentumPhase: .ended))

        XCTAssertEqual(driver.sentInputs.count, remoteAfterBegin, "Demoted observer must send zero remote wheel events during momentum")
        XCTAssertGreaterThan(surface.requestedPanOffset.y, 0, "Demoted momentum must route into local panning")
        XCTAssertEqual(surface.interactionHistory.last, .interactiveGesture(false))

        // 3. Re-promote, start remote drag, demote mid-drag -> drag/release MUST send zero remote mouse events (P1 #4)!
        driver.state.controlState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")
        driver.state.controlRole = .controller
        let press = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 20, y: 300), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        view.handleMouseDown(with: press)
        let afterPress = driver.sentInputs.count
        XCTAssertGreaterThan(afterPress, remoteAfterBegin)

        driver.state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "OtherMac")
        driver.state.controlRole = .observer
        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: NSPoint(x: 40, y: 280), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 40, y: 280), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 3, clickCount: 1, pressure: 1
        ))
        view.handleMouseDragged(with: drag)
        view.handleMouseUp(with: up)
        XCTAssertEqual(driver.sentInputs.count, afterPress, "Demoted drag/release must send zero remote mouse events")
    }

    // MARK: - 4. SGR-Pixel Coordinates Subtract Content Insets (P1 #7)

    func testSGRPixelMouseEventSubtractsViewportPaddingInsets() throws {
App/macOS/MonitorPanels/Panels/DockPanel.swift:9:    private var scrollAccumulator: CGFloat = 0
App/macOS/MonitorPanels/Panels/DockPanel.swift:22:            scrollAccumulator = 0
App/macOS/MonitorPanels/Panels/DockPanel.swift:27:        scrollAccumulator += delta
App/macOS/MonitorPanels/Panels/DockPanel.swift:28:        if scrollAccumulator <= -threshold {
App/macOS/MonitorPanels/Panels/DockPanel.swift:29:            scrollAccumulator = 0
App/macOS/MonitorPanels/Panels/DockPanel.swift:31:        } else if scrollAccumulator >= threshold {
App/macOS/MonitorPanels/Panels/DockPanel.swift:32:            scrollAccumulator = 0
App/macOS/Terminal/TerminalView/SSHShellView+Viewport.swift:171:        scrollAccumulator.reset()
App/macOS/Terminal/TerminalView/SSHShellView+EventDelegate.swift:129:        scrollAccumulator.reset()
App/macOS/Terminal/TerminalView/SSHShellView+DisplayLifecycle.swift:77:        scrollAccumulator.reset()
App/macOS/Terminal/TerminalView/SSHShellView.swift:155:    var scrollAccumulator = TerminalScrollAccumulator()
App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:77:            let lines = scrollAccumulator.consume(
App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:124:        let lines = scrollAccumulator.consume(
App/macOS/Terminal/TerminalView/SSHShellView+SemanticShellAndLinks.swift:85:        scrollAccumulator.reset()
35:    private(set) var currentOutputSize: (cols: Int, rows: Int)?
82:    mutating func applyOutputSize(_ message: AirTTYPTYOutputSizeControlMessage) throws -> [AirTTYTerminalEvent] {
110:            currentOutputSize = (cols, rows)
117:    mutating func applyOutputGeneration(_ message: AirTTYPTYOutputGenerationControlMessage) throws {
159:    mutating func applyOverflowReset(baseOffset: UInt64, recoveryBytes: Int) throws -> [AirTTYTerminalEvent] {
176:        currentOutputSize = nil
181:    mutating func applyReplayBoundary(
198:        currentOutputSize = nil
223:    func applyRoute(_ route: AirTTYRoute) -> [AirTTYTerminalEvent] {
228:    mutating func applyPresenceUpdate(_ payload: AirTTYPTYControlPayload) throws -> [AirTTYTerminalEvent] {
256:    mutating func applyControlDenied(_ payload: AirTTYPTYControlPayload) throws -> [AirTTYTerminalEvent] {
306:    mutating func splitData(_ payload: Data) throws -> [AirTTYTerminalEvent] {
320:            guard currentOutputSize != nil else {
377:    private mutating func drainReadyOutputSizes(into events: inout [AirTTYTerminalEvent]) {
381:            currentOutputSize = (boundary.cols, boundary.rows)
388:    private mutating func dropPendingSizes(through limitOffset: UInt64) {
396:    private mutating func compactPendingSizes() {
406:    private mutating func advancePendingGenerations() {
22:    /// Computes viewport bounds/clamping against the surface's live requested `panOffset` so
24:    private var liveViewportTransform: TerminalViewportTransform {
35:            requestedPanOffset: presentationState.transform.panOffset
39:    public func updateViewportPanOffset(_ panOffset: TerminalPoint) {
41:        let clampedX = panOffset.x.isFinite ? min(maxPan.x, max(0.0, panOffset.x)) : 0.0
42:        let clampedY = panOffset.y.isFinite ? min(maxPan.y, max(0.0, panOffset.y)) : 0.0
44:        guard abs(presentationState.transform.panOffset.x - clamped.x) > 1e-4
45:            || abs(presentationState.transform.panOffset.y - clamped.y) > 1e-4 else { return }
46:        presentationState.transform.panOffset = clamped
54:    public func adjustViewportPanOffset(deltaX: Double, deltaY: Double) -> TerminalPoint {
56:        let current = transform.panOffset
321:        return max(1.0, currentLayoutSnapshot.scale)
49:            let type = AirTTYPTYControlType.claimControl
93:    public func claimControl(
128:        let task = Task { try await target.claimControl(claim, size: size) }
131:        // Do NOT mutate `self.size` on unconfirmed claim submission; confirmed promotion triggers
150:    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; sed -n '125,153p;244,261p' App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift; sed -n '62,105p' App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift; rg -A35 'struct TerminalScrollAccumulator' | head -38; sed -n '149,171p' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Input.swift; rg -n 'previousConfirmedRole' Packages/SSHMonKit/Sources; rg -n 'initialLocalLayoutSize|initialSize' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionParserDriver.swift; sed -n '22,70p' Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView+Layout.swift; rg -n 'initialControl|stampedInitial' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYClientPTY.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 65ms:
        )
    }

    func showPreview() {
        guard isDemo else { return }
        if core != nil, status == .preview { return }
        setHasStarted(true)
        let dir = queuedInitialDirectory ?? (compactDirectoryLabel.isEmpty ? "~" : compactDirectoryLabel)
        let transport = DemoTerminalPTYTransport(
            scenario: .remotePreview(hostDisplayName: server.displayName, initialDirectory: dir)
        )
        installAndStartCore(
            transport: transport,
            read: nil,
            intent: .new,
            restorationMode: .automatic,
            checkpointing: nil,
            hostingResolver: DemoTerminalHostingResolver()
        )
        status = .preview
    }

    var currentPTYSize: TerminalSize {
        let layout = terminal.currentLayout
        return TerminalSize(cols: max(2, layout.columns), rows: max(1, layout.rows))
    }

    private func openCore(
        read: AirTTYCheckpointRead?,
        lastObservedRouteKind = nil
        lastDeliveredQuotaHint = nil

        let nextCore = TerminalSessionCore(
            id: id.rawValue,
            transport: transport,
            appearance: appearanceStore,
            checkpoints: checkpoints,
            checkpointing: checkpointing,
            hostingResolver: hostingResolver,
            restoring: read,
            restorationMode: restorationMode,
            opening: intent,
            initialSize: currentPTYSize,
            platformCallbacks: makePlatformCallbacks()
        )
        installCore(nextCore)
        host.bind(driver: nextCore, surfaceHost: surfaceView)
            let host = Self.sanitizeInlineText(hostDisplayName, fallback: "demo-host")
            let dir = Self.sanitizeInlineText(initialDirectory, fallback: "~")
            let prompt = "\u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(host)\u{1b}[0m:\u{1b}[38;2;139;172;196m\(dir)\u{1b}[0m$ \u{1b}]133;B\u{07}"
            let banner = """
            \u{1b}[90mDEMO · 终端外观预览，未连接服务器\u{1b}[0m\r
            \r
            \u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(host)\u{1b}[0m:\u{1b}[38;2;139;172;196m~\u{1b}[0m$ \u{1b}]133;B\u{07}uptime\r
            \u{1b}]133;C\u{07} 14:42:08 up 12 days, 3:21, load average: 0.84, 0.72, 0.65\r
            \u{1b}]133;D;0\u{07}\r
            \u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(host)\u{1b}[0m:~$ \u{1b}]133;B\u{07}docker ps\r
            \u{1b}]133;C\u{07}CONTAINER ID   IMAGE         STATUS       NAMES\r
            9e2b6a71c3f0   node:22       Up 3 days    api-server\r
            42c8d6ab09e1   postgres:16   Up 12 days   postgres\r
            7a13b924de08   redis:7       Up 3 days    redis\r
            \u{1b}]133;D;0\u{07}\r
            \(prompt)
            """
            self.sessionID = "demo-remote-\(UUID().uuidString)"
            self.initialOutput = Data(banner.utf8)
            self.promptSequence = Data("\u{1b}]133;D;0\u{07}\r\n\(prompt)".utf8)

        case .localPreview(let directory, let launchCommand):
            let dir = Self.sanitizeInlineText(directory, fallback: "~")
            let cmd = Self.sanitizeInlineText(launchCommand ?? "zsh -l", fallback: "zsh -l")
            let prompt = "\u{1b}]133;A\u{07}airtty@this-mac:\(dir)% \u{1b}]133;B\u{07}"
            let banner = "\u{1b}[2m[AirTTY Demo] This Mac 本地终端预览（\(dir) · \(cmd)）— 演示模式不执行真实 Shell。\u{1b}[0m\r\n\(prompt)"
            self.sessionID = "demo-local-\(UUID().uuidString)"
            self.initialOutput = Data(banner.utf8)
            self.promptSequence = Data("\u{1b}]133;D;0\u{07}\r\n\(prompt)".utf8)

        case .custom(let sessionID, let initialOutput, let promptPrefix):
            self.sessionID = sessionID.isEmpty ? "demo-\(UUID().uuidString)" : sessionID
            self.initialOutput = Data(initialOutput.utf8)
            self.promptSequence = Data("\r\n\(promptPrefix)".utf8)
        }
    }

    @discardableResult
    func start(
        _ intent: AirTTYTerminalOpenIntent,
        permit: AirTTYTerminalStartPermit
    ) async -> AirTTYTerminalStartResult {
        _ = permit
        guard !started else { return .alreadyStarted }
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift:public struct TerminalScrollAccumulator: Sendable {
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-    private var remainder: Double = 0
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-    public init() {}
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-    public mutating func reset() { remainder = 0 }
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-    public mutating func consume(delta: Double, precise: Bool, rowHeight: Double, began: Bool = false) -> Int {
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-        guard delta.isFinite, rowHeight.isFinite, rowHeight > 0 else { return 0 }
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-        if began || delta * remainder < 0 { remainder = 0 }
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-        let rows = precise ? delta / rowHeight : delta * 3
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-        remainder += min(1_000, max(-1_000, rows))
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-        let whole = Int(remainder.rounded(.towardZero))
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-        remainder -= Double(whole)
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-        return whole
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-    }
Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift-}

    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
        guard size.cols >= 2, size.rows >= 1,
              UInt16(exactly: size.cols) != nil, UInt16(exactly: size.rows) != nil else {
            throw AirTTYConnError(code: .invalidRequest, message: "PTY dimensions must be >= 2x1 and fit in 16 bits")
        }
        let auth = ResizeAuth(revocationSeq: permissionRevocationSeq, token: token)
        guard canSendResize(auth) else { return false }
        let payload = try AirTTYConnectionJSON.makeEncoder().encode(size)
        let bytes = AirTTYStreamFrame.encode(AirTTYPTYFrame.resize, payload)
        return try await send(bytes, frameType: AirTTYPTYFrame.resize, payload: payload, resizeAuth: auth) == .sent
    }

    static func writeDeniedReason(for control: AirTTYPTYControlState) -> String {
        control.controllerDeviceName != nil
            ? "session write control is held by another attachment"
            : "attachment is in observer mode; send claim_control to write"
    }

    static func permissionDeniedError(_ reason: String) -> AirTTYConnError {
        AirTTYConnError(code: .policyDenied, message: reason, retryable: false, stage: .channel, reason: .notPermitted)
    }
}
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler.swift:317:        previousConfirmedRole = nil
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionParserDriver.swift:74:    var previousConfirmedRole: AirTTYPTYControlState.Role?
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift:57:        let prevRole = previousConfirmedRole
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift:58:        previousConfirmedRole = control.role
83:        initialSize: TerminalSize,
104:        self.currentParsedSize = initialSize
120:        initialState.gridSize = initialSize
126:            initialLocalLayoutSize: initialSize,
    /// Computes viewport bounds/clamping against the surface's live requested `panOffset` so
    /// consecutive pan deltas arriving before the next Metal draw accumulate without loss.
    private var liveViewportTransform: TerminalViewportTransform {
        let baseLayout = latestPresentedSnapshot?.layout ?? presentationState.layout.layout
        return TerminalViewportTransform.compute(
            gridCols: baseLayout.columns,
            gridRows: baseLayout.rows,
            cellWidthPoints: baseLayout.cellMetrics.widthPoints,
            cellHeightPoints: baseLayout.cellMetrics.heightPoints,
            viewportBoundsPoints: baseLayout.viewportBoundsPoints,
            contentInsets: baseLayout.contentInsets,
            minViewportScale: presentationState.transform.minViewportScale,
            manualViewportScale: presentationState.transform.manualViewportScale,
            requestedPanOffset: presentationState.transform.panOffset
        )
    }

    public func updateViewportPanOffset(_ panOffset: TerminalPoint) {
        let maxPan = liveViewportTransform.maxPanOffset
        let clampedX = panOffset.x.isFinite ? min(maxPan.x, max(0.0, panOffset.x)) : 0.0
        let clampedY = panOffset.y.isFinite ? min(maxPan.y, max(0.0, panOffset.y)) : 0.0
        let clamped = TerminalPoint(x: clampedX, y: clampedY)
        guard abs(presentationState.transform.panOffset.x - clamped.x) > 1e-4
            || abs(presentationState.transform.panOffset.y - clamped.y) > 1e-4 else { return }
        presentationState.transform.panOffset = clamped
        presentationState.transform.transformRevision &+= 1
        renderSurface.updatePresentation(presentationState)
    }

    /// Applies an incremental pan delta in view points against the live requested pan offset and
    /// returns the actually consumed `(dx, dy)` in pan-offset space.
    @discardableResult
    public func adjustViewportPanOffset(deltaX: Double, deltaY: Double) -> TerminalPoint {
        let transform = liveViewportTransform
        let current = transform.panOffset
        let safeDX = deltaX.isFinite ? deltaX : 0.0
        let safeDY = deltaY.isFinite ? deltaY : 0.0
        let targetX = transform.canPanHorizontally
            ? min(transform.maxPanOffset.x, max(0.0, current.x + safeDX))
            : current.x
        let targetY = transform.canPanVertically
            ? min(transform.maxPanOffset.y, max(0.0, current.y + safeDY))
            : current.y
        let consumed = TerminalPoint(x: targetX - current.x, y: targetY - current.y)
        updateViewportPanOffset(TerminalPoint(x: targetX, y: targetY))
        return consumed
    }

    public func resetViewportPanOffset() {
38:    let initialControl: AirTTYPTYControlState
146:        var stampedInitial = session.control
147:        stampedInitial.arbitrationEpoch = 1
148:        initialControl = stampedInitial

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; rg -n 'self.size =|func resize\\(' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift; nl -ba Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift | head -25; sed -n '306,350p' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift; rg -n 'func |if .*Changed|markDirty' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionConfiguration.swift | tail -25; sed -n '184,241p' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift; rg -n 'func hitTest|clipRect' Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift | head -15; rg -n 'controlState|currentSize' App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
56:        self.service = service; self.target = target; self.credentialSource = credentialSource; self.size = size
84:    public func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
92:            self.size = size
     1	import Foundation
     2	
     3	/// Turns trackpad points into terminal rows without the old 3/10/page jumps.
     4	public struct TerminalScrollAccumulator: Sendable {
     5	    private var remainder: Double = 0
     6	    public init() {}
     7	    public mutating func reset() { remainder = 0 }
     8	    public mutating func consume(delta: Double, precise: Bool, rowHeight: Double, began: Bool = false) -> Int {
     9	        guard delta.isFinite, rowHeight.isFinite, rowHeight > 0 else { return 0 }
    10	        if began || delta * remainder < 0 { remainder = 0 }
    11	        let rows = precise ? delta / rowHeight : delta * 3
    12	        remainder += min(1_000, max(-1_000, rows))
    13	        let whole = Int(remainder.rounded(.towardZero))
    14	        remainder -= Double(whole)
    15	        return whole
    16	    }
    17	}
    mutating func splitData(_ payload: Data) throws -> [AirTTYTerminalEvent] {
        guard !payload.isEmpty else { return [] }
        let totalSynthetic = min(recoveryBytes, payload.count)
        let totalReal = payload.count - totalSynthetic
        if totalReal > 0 {
            guard !offset.addingReportingOverflow(UInt64(totalReal)).overflow else {
                throw AirTTYConnectionHTTP.protocolError("PTY output offset overflow")
            }
        }

        var events: [AirTTYTerminalEvent] = []
        var index = payload.startIndex
        while index < payload.endIndex {
            drainReadyOutputSizes(into: &events)
            guard currentOutputSize != nil else {
                throw AirTTYConnectionHTTP.protocolError("PTY output arrived before outputSize")
            }

            if recoveryBytes > 0 {
                let count = min(recoveryBytes, payload.endIndex - index, Self.maxOutputChunkBytes)
                let chunk = Data(payload[index..<(index + count)])
                index += count
                recoveryBytes -= count
                let generation = currentOutputGeneration ?? initialShellGeneration
                events.append(.output(AirTTYTerminalOutput(
                    bytes: chunk, kind: .synthetic, offsets: offset..<offset, shellGeneration: generation
                )))
                continue
            }

            advancePendingGenerations()
            guard let generation = currentOutputGeneration else {
                throw AirTTYConnectionHTTP.protocolError("PTY output arrived before outputGeneration")
            }

            var limit = min(payload.endIndex - index, Self.maxOutputChunkBytes)
            let kind: AirTTYTerminalOutput.Kind
            if let until = activeReplayUntil, offset < until {
                kind = .replay
                let toReplayEnd = until - offset
                if toReplayEnd < UInt64(limit) { limit = Int(toReplayEnd) }
            } else {
                kind = .live
            }
            if let nextBoundary = firstPendingGeneration {
34:    mutating func submit(
60:    mutating func submitLayoutResize(_ size: TerminalSize, isClosed: Bool) -> Bool {
69:    mutating func releaseRestoreGate(isClosed: Bool) -> Bool {
78:    mutating func takeNext(isClosed: Bool) -> PendingBatch? {
89:    mutating func close() -> CheckedContinuation<TerminalConfigurationResult, Never>? {
102:    public func applyConfiguration(
122:    public func resize(_ size: TerminalSize) {
139:    func enqueueConfiguration(
146:        if layoutChanged, !inputGate.isHistoryOnly {
152:    func enqueueLayoutResize(_ target: TerminalSize) {
158:    func releaseRestoreConfigurationGate() {
165:    func releaseRestoreConfigurationGateOnParserQueue() {
171:    func drainPendingConfiguration() {
202:            if commit.anythingChanged {
203:                checkpointController.markDirty(isEnded: isEnded)
222:        if commit.gridChanged || commit.scrollbackChanged {
223:            checkpointController.markDirty(isEnded: isEnded)
225:        if commit.anythingChanged {
233:    private func applyOSC52Policy(from config: TerminalEngineConfiguration?) -> Bool {
    func testRejectedResizeConsumesOnceWithoutRetryLoopAndRetriesOnReplayLegAdvance() async throws {
        final class RejectOnceLeg0Transport: TerminalPTYTransport {
            let fake: FakeTerminalPTYTransport
            let attempts = OSAllocatedUnfairLock(initialState: [(TerminalSize, UInt64)]())
            let acceptFromLeg = OSAllocatedUnfairLock(initialState: UInt64(1))
            init(_ fake: FakeTerminalPTYTransport) { self.fake = fake }
            nonisolated var events: AsyncStream<AirTTYTerminalEvent> { fake.events }
            func start(_ i: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { await fake.start(i, permit: permit) }
            func write(_ d: Data, token: TerminalWriteToken) async { await fake.write(d, token: token) }
            func writeImmediately(_ d: Data, forSessionID s: String, token: TerminalWriteToken) async throws -> Bool { await fake.writeImmediately(d, forSessionID: s, token: token) }
            func claimControl(forSessionID s: String, expectedGeneration g: UInt64, expectedReplayLeg l: UInt64, expectedArbitrationEpoch e: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool { await fake.claimControl(forSessionID: s, expectedGeneration: g, expectedReplayLeg: l, expectedArbitrationEpoch: e, size: size, isCurrent: isCurrent) }
            @discardableResult
            func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
                attempts.withLock { $0.append((size, token.replayLeg)) }
                guard token.replayLeg >= acceptFromLeg.withLock({ $0 }) else { return false }
                return await fake.resize(size, token: token)
            }
            func reconnectNow() async { await fake.reconnectNow() }; func detach() async { await fake.detach() }; func close() async { await fake.close() }
        }

        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-rej")),
            .controlChanged(Self.controller),
            .replayEnded(at: 0)
        ])
        let transport = RejectOnceLeg0Transport(fake)
        let core = TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        core.start()
        try await waitForState("controller online") { core.state.canWrite }
        await core.waitUntilParserIdle()

        // Leg-0 resize returns false -> MUST NOT busy-loop and drain() MUST complete after exactly 1 attempt (P1 #3)!
        core.resize(TerminalSize(cols: 118, rows: 36))
        try await withAirTTYTestDeadline("writer drains after rejected resize") {
            await core.driver.writer.drain()
        }
        let afterReject = transport.attempts.withLock { $0 }
        XCTAssertEqual(afterReject.count, 1, "Rejected resize must attempt exactly once without spinning")
        XCTAssertEqual(afterReject[0].0, TerminalSize(cols: 118, rows: 36))
        XCTAssertEqual(afterReject[0].1, 0)

        // Advancing replayLeg to 1 supplies a new admission identity -> writer automatically retries once and succeeds!
        await fake.inject(.replayLegChanged(leg: 1, inReplay: false))
        try await waitForState("leg-1 retry succeeded") {
            transport.attempts.withLock { $0.count == 2 }
        }
        await core.driver.writer.drain()
        let finalAttempts = transport.attempts.withLock { $0 }
        XCTAssertEqual(finalAttempts.count, 2)
        XCTAssertEqual(finalAttempts[1].0, TerminalSize(cols: 118, rows: 36))
        XCTAssertEqual(finalAttempts[1].1, 1)
        await core.detach()
    }
91:            clipRect: lineRect
171:    public var clipRect: TerminalRect
196:        clipRect: TerminalRect? = nil
207:        self.clipRect = clipRect ?? layout.viewportBoundsPoints
229:    /// overscan, and `clipRect`). Returns `nil` when `clipRect` is empty.
230:    public func hitTest(point: TerminalPoint) -> TerminalHitTestResult? {
231:        guard !visibleLines.isEmpty, !clipRect.isEmpty else { return nil }
232:        let maxX = max(clipRect.minX, clipRect.maxX - 1e-6)
233:        let maxY = max(clipRect.minY, clipRect.maxY - 1e-6)
235:            x: min(max(point.x, clipRect.minX), maxX),
236:            y: min(max(point.y, clipRect.minY), maxY)
285:        let maxX = max(clipRect.minX, clipRect.maxX - 1e-6)
286:        let maxY = max(clipRect.minY, clipRect.maxY - 1e-6)
288:            x: min(max(point.x, clipRect.minX), maxX),
289:            y: min(max(point.y, clipRect.minY), maxY)
49:    private var currentSize: TerminalSize = TerminalSize(cols: 80, rows: 24)
141:            enqueue(.outputSize(cols: currentSize.cols, rows: currentSize.rows, atOffset: 0))
181:        let changed = (currentSize != size)
182:        currentSize = size
192:        let changed = (currentSize != size)
193:        currentSize = size

hook: PostToolUse
hook: PostToolUse Completed
codex
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 4 | P2: 5

## Round 1 verification

### P1

| # | Status | Verification |
|---|---|---|
| 1 | PASS | Unconfirmed claims no longer mutate reconnect size. Both reconnect scenarios have real-socket coverage. |
| 2 | PASS | Every accepted overflow reset invalidates `currentOutputSize` and retires pending boundaries through the cursor. |
| 3 | PARTIAL | Ordinary rejected resizes no longer spin. Failed forced promotion synchronization can still be lost. |
| 4 | PASS | Wheel, drag and release paths recheck current mouse-reporting authorization. |
| 5 | PARTIAL | Horizontal classification is corrected, but deferred classification introduces accumulator carryover. |
| 6 | PASS | Incremental pan accumulation uses live requested offsets. Vertical residual arithmetic has the correct sign. |
| 7 | PARTIAL | Padding subtraction is corrected. Pixel coordinates can still exceed the final valid pixel index. |

### P2

| # | Status | Verification |
|---|---|---|
| 1 | PASS | Initial handshake control carries arbitration epoch `1`. |
| 2 | PASS | Remote appearance changes dirty checkpoints only for grid or scrollback changes. |
| 3 | PASS | Local pan completion settles interactive rendering independently of consumed movement. |
| 4 | PASS | The competing `sizeChanged` mutation is removed. Display synchronization uses the common projection helper. |
| 5 | PARTIAL | External callbacks execute outside the fake lock and epoch-zero admission is removed. Final identity validation remains incomplete. |
| 6 | PARTIAL | Coverage is substantially improved, but configuration ordering, cross-scale rendering and banner-action verification remain incomplete. |
| 7 | PARTIAL | Both new authoritative-size test files satisfy the limit. Several modified test files still exceed 500 lines. |

## P0

None identified.

## P1

### 1. Shared observers can automatically submit outstanding layout revisions on reconnect

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:35–60, 117–130, 253–259`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:35–41, 193–208`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalEvent.swift:87–90`

`armIfUnsubmittedAndEligible` requires writable admission but does not distinguish controller confirmation from shared-observer admission.

**Counterexample**

1. A session goes offline at `80×24`.
2. Local layout changes to `120×40`, leaving an outstanding revision.
3. The replacement attachment establishes an observer role with `writeMode == "shared"`.
4. Both admission cursors become writable.
5. Admission reevaluation automatically arms and submits `120×40`.

The observer silently changes the host grid on reconnect. This contradicts the frozen specification’s explicit shared-observer exemption.

**Structural fix**

Separate explicit local resize intent from automatic reconciliation. Carry confirmed role in the resize admission snapshot and require controller confirmation for automatic reconciliation. Preserve intentional live shared-writer resizing.

Add a reconnect test with an outstanding offline revision and shared-observer confirmation.

### 2. Failed forced promotion synchronization loses its outstanding obligation

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:91–129, 189–213, 331–333`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift:61–70`

`forceSync` exists only in the pending slot. Taking the request clears that slot. After failure, automatic rearming requires unequal layout revisions.

**Counterexample**

1. A controller successfully submits `120×40`.
2. It is demoted. Another controller changes the host grid to `160×48`.
3. The original attachment is automatically promoted without changing its local layout.
4. Its forced `120×40` synchronization fails because Connection has advanced the replay leg.
5. Core subsequently observes the new leg.

The local revision already equals the last submitted revision. `armIfUnsubmittedAndEligible` therefore refuses to rearm. The promoted controller remains at the wrong host size.

The new rejection test covers an unsubmitted revision, which misses this case.

**Structural fix**

Represent a promotion synchronization obligation independently of layout revision equality. Retain it across failed attempts while suppressing repeated attempts against the same admission stamp. Retire it on successful submission or invalidation of its controller ownership.

### 3. Deferred gesture classification carries fractional remote wheel input across gestures

**Locations**

- `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:29–33, 50–60, 76–83`
- `Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift:8–15`

A zero-delta `.began` now returns before `scrollAccumulator.consume` receives `began: true`. The first meaningful `.changed` subsequently consumes the previous gesture’s remainder.

**Counterexample**

With a `16 pt` row height:

1. Gesture A contributes `12 pt`, leaving `0.75` rows.
2. Gesture A ends.
3. Gesture B begins with zero delta.
4. Gesture B contributes `4 pt` in `.changed`.

The accumulator emits a remote wheel event even though gesture B moved only one quarter of a row.

**Structural fix**

Reset the accumulator at the beginning of a new gesture, independently of directional classification. Keep ownership unresolved until meaningful movement arrives.

### 4. Demo sessions can overwrite their actual initial layout with `80×24`

**Locations**

- `App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift:49, 138–142`
- `App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:133–143, 247–258`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionParserDriver.swift:104–126`

The demo transport initializes its authoritative size to a hard-coded `80×24`, while Core initializes its grid and local layout from `currentPTYSize`.

**Counterexample**

Open a demo preview in an already laid-out `120×40` terminal. Core starts with `120×40`, then accepts the demo transport’s `80×24` announcement. The local layout remains `120×40`, so an unchanged layout submission does not advance the revision and correct the grid.

The preview can remain incorrectly sized until a subsequent window resize.

**Structural fix**

Initialize the demo transport and Core from the same resolved initial layout. Apply this to both remote and local preview construction.

## P2

### 1. SGR-Pixel upper bounds remain inclusive

**Locations**

- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift:292–300`
- `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:370–379`

Both implementations clamp to the full grid extent and then round.

**Counterexample**

An 80-column grid with `8 pt` cells at `2×` has 1,280 physical pixels. A point at `639.9 pt` produces pixel `1280`, although the zero-based final pixel is `1279`.

**Structural fix**

Centralize coordinate conversion. Convert to physical pixel indices using floor and clamp to the half-open grid extent. Exercise the last pixel, trailing padding and bottom edge in both snapshot and fallback tests.

### 2. Configuration interleaving remains scheduler-dependent

**Location**

`Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:155–177`

The first configuration now has a deterministic admission barrier. The second configuration still relies on `await Task.yield()` before resuming the parser.

**Counterexample**

The original MainActor task resumes before `t2` has submitted its configuration. The parser processes `cfg1` and returns `.applied`, violating the expected `.superseded` assertion.

Additionally, a thrown timeout while the parser queue is suspended skips `resume()`.

**Structural fix**

Wait for the second configuration’s actual admission revision before resuming the parser. Use a scoped suspension helper that guarantees queue resumption on every exit.

### 3. Fake PTY admission still accepts stale internal identity

**Locations**

`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:224–238, 360–377`

The original lock inversion is resolved. However, `claimControl` returns the external validation result without rechecking internal identity. Resize rechecks the replay leg but omits generation and current write permission.

**Counterexample**

A currentness closure causes the fake to advance arbitration or demote the attachment, then returns `true`. The claim can succeed against the captured old identity. The resize path can similarly append a resize after same-leg demotion.

**Structural fix**

Capture the relevant internal identity under lock, evaluate external authorization off-lock, then reacquire the lock and compare the complete admission identity before accepting or recording the operation.

### 4. Rendering and takeover tests still do not establish the claimed acceptance behavior

**Locations**

- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift:194–295`
- `App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift:260–275`
- `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift:181–183`

The rendering test checks geometry at four backing scales, but GPU capture runs only at `2×`. Its positive pixel assertion counts red Kitty pixels. It does not establish DEC glyph rendering, DECDHL placement, Sixel rendering or the required one-pixel accuracy across scales.

The banner test constructs the banner, checks `primaryState`, and directly calls `session.requestControl()`.

**Counterexamples**

- Removing the banner button action leaves the takeover test green.
- Breaking DECDHL rendering while preserving Kitty rendering leaves the GPU assertions green.
- Breaking GPU translation specifically at `1.5×` leaves the capture assertions green.

**Structural fix**

Exercise the actual banner action through a UI interaction or a shared action implementation used by the button. Capture independent DEC and image fixtures at every required scale, asserting expected pixel locations and clipping tolerance.

### 5. Modified test files still exceed the hard file limit

**Locations**

| File | Current lines |
|---|---:|
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYReplayBoundaryTests.swift:501–526` | 526 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalEngineConfigurationTests.swift:501–536` | 536 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionTestHelpers.swift:501–527` | 527 |

These are concrete regressions against the 500-line rule. Their HEAD lengths were 486, 500 and 508 lines respectively.

**Structural fix**

Extract cohesive fixture or scenario groups from the affected files. Coordinate any additional file ownership required by the frozen whitelist.

## Scope and verification

- **TERM-size-A protected files modified: 0.** The protected-path `git diff HEAD --exit-code` returned `0`, and the untracked-file inventory contained no protected additions.
- Reviewed the uncommitted diff and inspected all eight requested new TERM-size-B files.
- The two new authoritative-size test files satisfy the 500-line limit.
- No files were modified during this review.

**Verification limitation:** This was a strictly read-only static review. I did not execute builds, tests, Metal captures or acceptance gates. The counterexamples above are derived from source inspection.
hook: Stop
hook: Stop Completed
tokens used
66,689
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 4 | P2: 5

## Round 1 verification

### P1

| # | Status | Verification |
|---|---|---|
| 1 | PASS | Unconfirmed claims no longer mutate reconnect size. Both reconnect scenarios have real-socket coverage. |
| 2 | PASS | Every accepted overflow reset invalidates `currentOutputSize` and retires pending boundaries through the cursor. |
| 3 | PARTIAL | Ordinary rejected resizes no longer spin. Failed forced promotion synchronization can still be lost. |
| 4 | PASS | Wheel, drag and release paths recheck current mouse-reporting authorization. |
| 5 | PARTIAL | Horizontal classification is corrected, but deferred classification introduces accumulator carryover. |
| 6 | PASS | Incremental pan accumulation uses live requested offsets. Vertical residual arithmetic has the correct sign. |
| 7 | PARTIAL | Padding subtraction is corrected. Pixel coordinates can still exceed the final valid pixel index. |

### P2

| # | Status | Verification |
|---|---|---|
| 1 | PASS | Initial handshake control carries arbitration epoch `1`. |
| 2 | PASS | Remote appearance changes dirty checkpoints only for grid or scrollback changes. |
| 3 | PASS | Local pan completion settles interactive rendering independently of consumed movement. |
| 4 | PASS | The competing `sizeChanged` mutation is removed. Display synchronization uses the common projection helper. |
| 5 | PARTIAL | External callbacks execute outside the fake lock and epoch-zero admission is removed. Final identity validation remains incomplete. |
| 6 | PARTIAL | Coverage is substantially improved, but configuration ordering, cross-scale rendering and banner-action verification remain incomplete. |
| 7 | PARTIAL | Both new authoritative-size test files satisfy the limit. Several modified test files still exceed 500 lines. |

## P0

None identified.

## P1

### 1. Shared observers can automatically submit outstanding layout revisions on reconnect

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:35–60, 117–130, 253–259`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:35–41, 193–208`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalEvent.swift:87–90`

`armIfUnsubmittedAndEligible` requires writable admission but does not distinguish controller confirmation from shared-observer admission.

**Counterexample**

1. A session goes offline at `80×24`.
2. Local layout changes to `120×40`, leaving an outstanding revision.
3. The replacement attachment establishes an observer role with `writeMode == "shared"`.
4. Both admission cursors become writable.
5. Admission reevaluation automatically arms and submits `120×40`.

The observer silently changes the host grid on reconnect. This contradicts the frozen specification’s explicit shared-observer exemption.

**Structural fix**

Separate explicit local resize intent from automatic reconciliation. Carry confirmed role in the resize admission snapshot and require controller confirmation for automatic reconciliation. Preserve intentional live shared-writer resizing.

Add a reconnect test with an outstanding offline revision and shared-observer confirmation.

### 2. Failed forced promotion synchronization loses its outstanding obligation

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:91–129, 189–213, 331–333`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift:61–70`

`forceSync` exists only in the pending slot. Taking the request clears that slot. After failure, automatic rearming requires unequal layout revisions.

**Counterexample**

1. A controller successfully submits `120×40`.
2. It is demoted. Another controller changes the host grid to `160×48`.
3. The original attachment is automatically promoted without changing its local layout.
4. Its forced `120×40` synchronization fails because Connection has advanced the replay leg.
5. Core subsequently observes the new leg.

The local revision already equals the last submitted revision. `armIfUnsubmittedAndEligible` therefore refuses to rearm. The promoted controller remains at the wrong host size.

The new rejection test covers an unsubmitted revision, which misses this case.

**Structural fix**

Represent a promotion synchronization obligation independently of layout revision equality. Retain it across failed attempts while suppressing repeated attempts against the same admission stamp. Retire it on successful submission or invalidation of its controller ownership.

### 3. Deferred gesture classification carries fractional remote wheel input across gestures

**Locations**

- `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:29–33, 50–60, 76–83`
- `Packages/SSHMonKit/Sources/SSHMonCore/Layout/TerminalScrollAccumulator.swift:8–15`

A zero-delta `.began` now returns before `scrollAccumulator.consume` receives `began: true`. The first meaningful `.changed` subsequently consumes the previous gesture’s remainder.

**Counterexample**

With a `16 pt` row height:

1. Gesture A contributes `12 pt`, leaving `0.75` rows.
2. Gesture A ends.
3. Gesture B begins with zero delta.
4. Gesture B contributes `4 pt` in `.changed`.

The accumulator emits a remote wheel event even though gesture B moved only one quarter of a row.

**Structural fix**

Reset the accumulator at the beginning of a new gesture, independently of directional classification. Keep ownership unresolved until meaningful movement arrives.

### 4. Demo sessions can overwrite their actual initial layout with `80×24`

**Locations**

- `App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift:49, 138–142`
- `App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:133–143, 247–258`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionParserDriver.swift:104–126`

The demo transport initializes its authoritative size to a hard-coded `80×24`, while Core initializes its grid and local layout from `currentPTYSize`.

**Counterexample**

Open a demo preview in an already laid-out `120×40` terminal. Core starts with `120×40`, then accepts the demo transport’s `80×24` announcement. The local layout remains `120×40`, so an unchanged layout submission does not advance the revision and correct the grid.

The preview can remain incorrectly sized until a subsequent window resize.

**Structural fix**

Initialize the demo transport and Core from the same resolved initial layout. Apply this to both remote and local preview construction.

## P2

### 1. SGR-Pixel upper bounds remain inclusive

**Locations**

- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift:292–300`
- `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:370–379`

Both implementations clamp to the full grid extent and then round.

**Counterexample**

An 80-column grid with `8 pt` cells at `2×` has 1,280 physical pixels. A point at `639.9 pt` produces pixel `1280`, although the zero-based final pixel is `1279`.

**Structural fix**

Centralize coordinate conversion. Convert to physical pixel indices using floor and clamp to the half-open grid extent. Exercise the last pixel, trailing padding and bottom edge in both snapshot and fallback tests.

### 2. Configuration interleaving remains scheduler-dependent

**Location**

`Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:155–177`

The first configuration now has a deterministic admission barrier. The second configuration still relies on `await Task.yield()` before resuming the parser.

**Counterexample**

The original MainActor task resumes before `t2` has submitted its configuration. The parser processes `cfg1` and returns `.applied`, violating the expected `.superseded` assertion.

Additionally, a thrown timeout while the parser queue is suspended skips `resume()`.

**Structural fix**

Wait for the second configuration’s actual admission revision before resuming the parser. Use a scoped suspension helper that guarantees queue resumption on every exit.

### 3. Fake PTY admission still accepts stale internal identity

**Locations**

`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:224–238, 360–377`

The original lock inversion is resolved. However, `claimControl` returns the external validation result without rechecking internal identity. Resize rechecks the replay leg but omits generation and current write permission.

**Counterexample**

A currentness closure causes the fake to advance arbitration or demote the attachment, then returns `true`. The claim can succeed against the captured old identity. The resize path can similarly append a resize after same-leg demotion.

**Structural fix**

Capture the relevant internal identity under lock, evaluate external authorization off-lock, then reacquire the lock and compare the complete admission identity before accepting or recording the operation.

### 4. Rendering and takeover tests still do not establish the claimed acceptance behavior

**Locations**

- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift:194–295`
- `App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift:260–275`
- `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift:181–183`

The rendering test checks geometry at four backing scales, but GPU capture runs only at `2×`. Its positive pixel assertion counts red Kitty pixels. It does not establish DEC glyph rendering, DECDHL placement, Sixel rendering or the required one-pixel accuracy across scales.

The banner test constructs the banner, checks `primaryState`, and directly calls `session.requestControl()`.

**Counterexamples**

- Removing the banner button action leaves the takeover test green.
- Breaking DECDHL rendering while preserving Kitty rendering leaves the GPU assertions green.
- Breaking GPU translation specifically at `1.5×` leaves the capture assertions green.

**Structural fix**

Exercise the actual banner action through a UI interaction or a shared action implementation used by the button. Capture independent DEC and image fixtures at every required scale, asserting expected pixel locations and clipping tolerance.

### 5. Modified test files still exceed the hard file limit

**Locations**

| File | Current lines |
|---|---:|
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYReplayBoundaryTests.swift:501–526` | 526 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalEngineConfigurationTests.swift:501–536` | 536 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionTestHelpers.swift:501–527` | 527 |

These are concrete regressions against the 500-line rule. Their HEAD lengths were 486, 500 and 508 lines respectively.

**Structural fix**

Extract cohesive fixture or scenario groups from the affected files. Coordinate any additional file ownership required by the frozen whitelist.

## Scope and verification

- **TERM-size-A protected files modified: 0.** The protected-path `git diff HEAD --exit-code` returned `0`, and the untracked-file inventory contained no protected additions.
- Reviewed the uncommitted diff and inspected all eight requested new TERM-size-B files.
- The two new authoritative-size test files satisfy the 500-line limit.
- No files were modified during this review.

**Verification limitation:** This was a strictly read-only static review. I did not execute builds, tests, Metal captures or acceptance gates. The counterexamples above are derived from source inspection.
