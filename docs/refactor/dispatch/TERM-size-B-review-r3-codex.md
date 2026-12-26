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
session id: 01a2ad8a-ba9a-7030-b742-74df4e95a902
--------
user
You are conducting **Round 3 (re-verification) read-only adversarial code review** of **TERM-size-B** in the current working directory (`/Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7`).

Do NOT modify any files. Read-only inspection only.

## Context & Governing Specs
- Authoritative contract: `docs/refactor/cards/TERM-size-contract.md`
- Approved B spec (Codex R6 APPROVE): `/tmp/airtty-term-size-bc-final-specs.md` §二
- Coding rules: `AGENTS.md`, `docs/refactor/cards/AGY-CODE-RULES.md` (zero patches, single owner, lock rules, every production AND touched Swift file <= 500 lines, zero unwired buttons)
- Round 1 review: `docs/refactor/dispatch/TERM-size-B-review-codex.last.md`
- Round 2 review: `docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md` (`P0: 0 | P1: 4 | P2: 5`)

## Protected TERM-size-A Boundary (MUST BE 0 DIFF)
Verify via `git diff HEAD --exit-code` and untracked inventory that NONE of these TERM-size-A files were modified or added:
- `mesh/proto/`
- `mesh/ptyhost/`
- `mesh/connsvc/`
- `mesh/conn/wire_pty.go`
- `mesh/conn/testdata/contract/p2-09/hello*.json`
- `mesh/conn/testdata/contract/p2-11/hello*.json`

## New TERM-size-B Untracked Files (inspect alongside `git diff HEAD`)
1. `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`
2. `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift`
3. `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift`
4. `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionAdmissionTypes.swift`
5. `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift`
6. `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift`
7. `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift`
8. `App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift`

## Summary of Round 2 Fixes Applied Since Round 2
### Round 2 P1s
1. **R2 P1 #1 (Shared observer auto-submitting offline revision on reconnect)**:
   - Added `parsedRole` and `deliveredRole` to `ResizeAdmissionState` (`TerminalSessionAdmissionTypes.swift`, `TerminalSessionInputGate.swift`) and ensured `TerminalSessionInputGate.update` fires `onAdmissionChanged` on role changes too.
   - `TerminalSessionTransportWriter.ResizeQueueState.armControllerReconciliation(using:)` ONLY auto-arms when `parsedRole == .controller && deliveredRole == .controller`.
   - In-flight newer-revision re-arming (`admissionState.localLayoutRevision > request.layoutRevision`) requires `target == request.target` so a shared observer can NEVER cross an attachment/permission boundary to submit an offline revision, while intentional live shared-writer resizes still submit immediately.
   - Covered by `TerminalAuthoritativeSizeTests.testSharedObserverReconnectWithOfflineRevisionDoesNotAutoResizeWhileLiveResizeStillWorks`.
2. **R2 P1 #2 (Failed forced promotion sync losing its obligation)**:
   - Added monotonic `ControllerSyncObligation(id: UInt64, target: LocalResizeTarget)` (`pendingControllerObligation`) in `TerminalSessionTransportWriter.ResizeQueueState`, retained across failed attempts while `lastFailed` suppresses looping on the same `(layoutRevision, stamp)`.
   - Retired ONLY when an `AdmittedResize` carrying that exact `obligationID` succeeds (`sent == true`) or when controller ownership ends (`pruneStaleControllerObligation`).
   - Covered by `TerminalAuthoritativeSizeTests.testFailedForcedPromotionSyncRetainsObligationAcrossReplayLegAdvance`.
3. **R2 P1 #3 (Deferred gesture classification carrying fractional wheel remainder across gestures)**:
   - `SSHShellView+MouseAndMenu.swift` resets `scrollAccumulator.reset()` unconditionally inside `if isTrackpadBegin || isDiscreteWheel` BEFORE zero-delta deferral.
   - Covered by `MacTerminalViewportPanningTests.testWritableTUIZeroDeltaBeganHorizontalNoOverflowAndMidGestureDemotion`.
4. **R2 P1 #4 (Demo sessions overwriting actual initial layout with hard-coded 80x24)**:
   - Added `initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24)` to `DemoTerminalPTYTransport.init` and wired `currentPTYSize` in `SSHTerminalSession+Connection.swift` (`showPreview()`) and `currentTerminalSize` in `LocalPTYSession.swift` (`startDemoTransport()`).
   - Covered by `MacTerminalViewportPanningTests.testBannerCopyAndWiredTakeoverActionInvokesRequestControl` + `DemoTerminalPTYTransportTests`.

### Round 2 P2s
1. **R2 P2 #1 (SGR-Pixel exclusive upper bounds & centralization)**:
   - Centralized exclusive `0..<gridWidthPx` × `0..<gridHeightPx` floor clamping in `TerminalLayoutSnapshot.sgrPixelCoordinates(forGridPoint:gridColumns:gridRows:)` (`TerminalLayoutContracts.swift`), called by BOTH `TerminalPresentedSnapshot.mouseCoordinates(atViewPoint:)` and `SSHShellView+MouseAndMenu.swift` nil-snapshot fallback.
   - Covered at origin, interior, final pixel, and trailing padding in both `TerminalViewportTransformTests` and `MacTerminalViewportPanningTests`.
2. **R2 P2 #2 (Deterministic configuration interleaving & guaranteed queue resume)**:
   - Added `#if DEBUG highestSubmittedConfigRevision` on `TerminalSessionInputGate` (backed by `TerminalSessionConfigurationQueue.highestValidRevision`) and `withSuspendedParserQueue` (`defer { resume() }`) in `TerminalAuthoritativeSizeTests.swift`, waiting deterministically for revisions 2, 3, and 4.
3. **R2 P2 #3 (`FakePTYHandle` full post-lock identity re-validation)**:
   - Both `FakePTYHandle.claimControl` and `FakePTYHandle.resize(_:token:)` capture internal state under lock, evaluate external closures off-lock, and re-validate full internal identity (`inputState`, `_isClosed`, `currentControl.canWrite`, `currentShellGeneration`, `currentReplayLeg`, `currentArbitrationEpoch`) after reacquiring `lock`.
4. **R2 P2 #4 (Multi-scale independent DEC + Kitty/Sixel GPU captures & wired banner takeover action)**:
   - `TerminalViewportTransformTests.testCrossScaleDECDWLImageAndMetalOffscreenScissorPixels` runs real Metal offscreen captures at ALL 4 backing scales `[1.0, 1.5, 2.0, 3.0]` for (i) empty scissor (0 leaked pixels), (ii) independent DECDWL + DECDHL-top + DECDHL-bottom rows verified individually in their exact scaled Y bands (<= 1px tolerance) with 0 pixels outside exact GPU scissor, and (iii) independent Kitty (`.kittyDirect` red) + Sixel (`.inline` green) image placements verified in their exact scaled Y bands with 0 pixels outside exact GPU scissor.
   - `TerminalSessionStatusBanner.performTakeoverAction()` is invoked directly by the `"接管控制"` button and exercised by `MacTerminalViewportPanningTests.testBannerCopyAndWiredTakeoverActionInvokesRequestControl`.
5. **R2 P2 #5 (All touched Swift files <= 500 lines)**:
   - Verified `ConnectionPTYReplayBoundaryTests.swift` (486L), `TerminalEngineConfigurationTests.swift` (477L), `TerminalSessionTestHelpers.swift` (495L), `TerminalLayoutContracts.swift` (498L), and all other modified/new Swift files are `<= 500` lines.

## Review Output Format
1. Start with `VERDICT: APPROVE` or `VERDICT: REQUEST_CHANGES` and `P0: X | P1: Y | P2: Z`.
2. Provide a verification table for all 4 R2 P1s and all 5 R2 P2s (`PASS` / `PARTIAL` / `FAIL`).
3. List any remaining P0, P1, or P2 findings with exact `file:line`, concrete counterexample, and structural fix.
4. Confirm: TERM-size-A protected files modified = 0, every modified/new Swift file <= 500 lines, and no files modified during review.

hook: SessionStart
hook: SessionStart Completed
hook: UserPromptSubmit
hook: UserPromptSubmit
hook: UserPromptSubmit Completed
hook: UserPromptSubmit Completed
codex
I’ll check the protected paths and file inventory, then trace each Round 2 fix against the contract and its tests. I’ll keep the review read-only.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; ls -d .codegraph; head -12 docs/refactor/PLAN.md; head -10 docs/refactor/TASKS.md; git status --short | shasum; git diff HEAD --exit-code -- mesh/{proto,ptyhost,connsvc}/ mesh/conn/wire_pty.go 'mesh/conn/testdata/contract/p2-09/hello*.json' 'mesh/conn/testdata/contract/p2-11/hello*.json'; echo "'$?; git ls-files -o --exclude-standard; git diff HEAD --stat | tail -5' in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 8560ms:
ls: .codegraph: No such file or directory
# AirTTY（原 SSH Mon）分层重构方案：连接 → 终端 → Agent CLI → Bots/编排 → 页面

> 执行方：Codex 6.1（high，Go/协议侧）+ Antigravity agy Neon（xhigh，Swift/渲染/页面侧）；大脑与审查：Claude（本会话）。分工见第 3 节，功能验收见第 4 节，页面与操作设计规范见第 5 节。每个阶段结束必须过审查门（第 2 节）才能进入下一阶段。
> 基线提交：`338fd38`（2026-12-08）。本文件即执行规格，执行方不得自行扩大范围。

---

## 0. 背景（为什么重构）

12-06 至 12-08 共 107 个提交、+22.7 万行，按 `docs/AIRTTY-MASTER-PLAN.md` 一次性铺满 M0–M5。审查发现：

1. **大量功能只有界面**：Worktree 的 create/sleep/wake/close 回调从未赋值，创建只插入假路径（`App/macOS/Workbench/Worktree/WorktreeWorkbenchStore.swift:76`）；Autopilot 的 `startRunHandler/launchRaceHandler/cancelRunHandler` 未赋值，Go `autopilot.Engine` 无生产调用；DAG 只记账不启动 Agent（`mesh/dispatch/dag.go:704`）；iOS 审批收件箱无人写入（netd 从不 POST `/api/v1/events/ingest`），iOS 调用的 `/api/v1/autopilot/runs` 服务端不存在；`sshcore.ReverseHookTunnel` 无调用方。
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
git: error: couldn't create cache file '/tmp/xcrun_db-qFQ1Fewk' (errno=Operation not permitted)
2026-12-25 22:11:30.739 xcodebuild[81445:118436889]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:11:30.866 xcodebuild[81445:118436886] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-p5W7TWTx' (errno=Operation not permitted)
2026-12-25 22:11:31.443 xcodebuild[81447:118436905]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:11:31.569 xcodebuild[81447:118436904] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
90772e5603a6173bf19fec7ad418357d5bfc7f2d  -
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-ri8Xfm2S' (errno=Operation not permitted)
2026-12-25 22:11:32.841 xcodebuild[81464:118437079]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:11:32.976 xcodebuild[81464:118437077] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-DTxAa5I8' (errno=Operation not permitted)
2026-12-25 22:11:33.577 xcodebuild[81466:118437162]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:11:33.714 xcodebuild[81466:118437155] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
0
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-RGspCztc' (errno=Operation not permitted)
2026-12-25 22:11:35.026 xcodebuild[81476:118437315]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:11:35.163 xcodebuild[81476:118437312] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-IcGr8tjY' (errno=Operation not permitted)
2026-12-25 22:11:35.773 xcodebuild[81484:118437388]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:11:35.905 xcodebuild[81484:118437386] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
.agents/skills/emil-animation-vocabulary/SKILL.md
.agents/skills/emil-apple-design/SKILL.md
.agents/skills/emil-break-ui/CATALOG.md
.agents/skills/emil-break-ui/SKILL.md
.agents/skills/emil-choreograph/RECIPES.md
.agents/skills/emil-choreograph/SKILL.md
.agents/skills/emil-gestures/SKILL.md
.agents/skills/emil-interrupt-ui/SKILL.md
.agents/skills/emil-remove-animations/SKILL.md
.agents/skills/emil-review-animations/SKILL.md
.agents/skills/emil-review-animations/STANDARDS.md
.agents/skills/emil-write-swift/SKILL.md
App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionAdmissionTypes.swift
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift
Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift
docs/refactor/cards/TERM-size-contract.md
docs/refactor/dispatch/TERM-observer-size-card-codex.last.md
docs/refactor/dispatch/TERM-observer-size-card-codex.md
docs/refactor/dispatch/TERM-size-A-card-codex.last.md
docs/refactor/dispatch/TERM-size-A-card-codex.md
docs/refactor/dispatch/TERM-size-B-review-codex.last.md
docs/refactor/dispatch/TERM-size-B-review-codex.md
docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md
docs/refactor/dispatch/TERM-size-B-review-r2-codex.md
docs/refactor/dispatch/TERM-size-B-review-r3-codex.last.md
docs/refactor/dispatch/TERM-size-B-review-r3-codex.md
mesh/conn/testdata/contract/p2/pty.control.outputSize.json
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-64AAS6J9' (errno=Operation not permitted)
2026-12-25 22:11:37.195 xcodebuild[81495:118437531]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:11:37.325 xcodebuild[81495:118437530] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead
git: error: couldn't create cache file '/tmp/xcrun_db-zbjC664t' (errno=Operation not permitted)
2026-12-25 22:11:37.924 xcodebuild[81502:118437582]  DVTFilePathFSEvents: Failed to start fs event stream.
2026-12-25 22:11:38.057 xcodebuild[81502:118437575] [MT] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr(3), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error". Using NSCachesDirectory instead.
 .../TerminalRowModelReworkTests.swift              |   7 +
 .../SwiftTermTests/TerminalRowModelTests.swift     |   9 +-
 mesh/conn/WIRE.md                                  |   8 +-
 mesh/conn/pty_contract_test.go                     |  27 +-
 113 files changed, 2137 insertions(+), 1003 deletions(-)

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; sed -n '/"'^## 二/,/''^## 三/p'"' /tmp/airtty-term-size-bc-final-specs.md | head -35; grep -nEi 'resize|observer' docs/refactor/cards/TERM-size-contract.md | tail -12; for f in docs/refactor/dispatch/TERM-size-B-review*last.md docs/refactor/cards/AGY-CODE-RULES.md; do head -4 \""'$f"; done; cd Packages/SSHMonKit/Sources/SSHMonCore/Terminal; nl -ba TerminalSessionTransportWriter.swift | head -235' in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
## 二、任务卡 TERM-size-B：Swift Connection + Core + SwiftTerm + Mac 视图

### B.1 文件白名单

**Connection / Wire 层（`Packages/SSHMonKit/Sources/SSHMonCore/Connection/`）**
1. `ConnectionWireTypes.swift` — 新增 `ptyControlTypeOutputSize = "outputSize"`。
2. `PTYControlWireTypes.swift` — 新增 `AirTTYPTYControlType.outputSize`、`AirTTYPTYOutputSizeControlMessage(cols: Int, rows: Int, atOffset: UInt64)`（严格解码 `cols >= 2 && cols <= 65535`、`rows >= 1 && rows <= 65535`、`atOffset` 必填含 0；`requiredCapabilities: ["pty.outputSize"]`）、`AirTTYPTYControlMessage.outputSize(...)`。
3. `AirTTYControlProtocol.swift` — `AirTTYProtocolHandshake.baseline` 在 `"pty.outputGeneration"` 之后、`"pty.resumeIntent"` 之前插入 `"pty.outputSize"`。
4. `AirTTYTerminalEvent.swift` — `AirTTYPTYControlState` 增加本地内部 `var arbitrationEpoch: UInt64? = nil`（不入 `CodingKeys` 与线缆 `Equatable`/`Hashable`）；`AirTTYTerminalEvent` 新增 `.outputSize(cols: Int, rows: Int, atOffset: UInt64)` 与 `.replayLegChanged(leg: UInt64, inReplay: Bool)`。
5. `AirTTYStreamFrame.swift` — 为 `.outputSize` 与 `.replayLegChanged` 计入 L1/L2 预算。
6. `AirTTYPTYFrameSplitter.swift` —
   - 独占 `private(set) var replayLeg: UInt64 = 0` 与 `private(set) var arbitrationEpoch: UInt64 = 1`（`init` 盖在 `initialControl` 上，每次实际角色变化自增 `+1` 并盖在 `.controlChanged` 上）。
   - `pendingSizes`（受数量与跨度上限保护）与 `currentOutputSize: (cols: Int, rows: Int)?`。
   - `applyOutputSize`：`cols >= 2, rows >= 1, atOffset >= offset`；`atOffset == offset` 立即更新 `currentOutputSize`、丢弃同偏移旧项并立刻返回 `[.outputSize(...)]`；`atOffset > offset` 单调不减、同偏移覆盖末项、倒退抛 `protocolError`。
   - `applyOverflowReset`：清除 `atOffset <= baseOffset` 的旧边界并强制置 `currentOutputSize = nil`。
   - `applyReplayBoundary`：`replayLeg &+= 1`，清空 `pendingSizes`/`pendingSizeIndex`/`currentOutputSize = nil`，角色若变则 `arbitrationEpoch &+= 1`；设 `hasReplay = message.currentOffset > offset`；依次发射 `[.replayLegChanged(leg: replayLeg, inReplay: hasReplay), .controlChanged(stampedControl)]`，当 `!hasReplay` 追加 `.replayEnded(at: offset)`。
   - `splitData`：在处理 `recoveryBytes > 0` 与真实字节**之前**先 drain `atOffset == offset` 的 `pendingSizes` 并强制 `guard currentOutputSize != nil else { throw protocolError }`；按 `min(nextSizeOffset, nextGenerationOffset, replayUntil, chunkEnd)` 切分，块尾同步推进恰等于新 `offset` 的边界；零输出 `exit` 不要求先有 `outputSize`。
7. `AirTTYPTYActivity.swift` — `handleControl(.outputSize)` 转发 splitter；`resize(_:token:) async throws -> Bool` 在入口及写线前双重比对 `token.replayLeg == splitter.replayLeg` + `canWrite` + `revocationSeq` + `token.isCurrent()` + 代次；`claimControl(_:size:)` 在入口及写线前双重比对 `claim.matches(..., replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch)`；保留 P1 直连 `PTYHandle.resize(_:)`。
8. `AirTTYPTYHandshake.swift` — 新增 `func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool`。
9. `AirTTYClientPTY.swift` — 转发 `resize(_:token:) -> Bool` 至 `activity.resize(_:token:)`。
10. `AirTTYTerminalAttachment.swift` — 实现 `public func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool`（验权失败立即返回 `false` 不改 `self.size`；仅 `sent == true && handle?.clientInstanceID == target.clientInstanceID && token.isCurrent()` 更新 `self.size`）；删除 `:175-177` 附着后无条件 `opened.resize(size)`；`recordDelivered` 显式 `break` 新事件。
11. `AirTTYTerminalAttachment+Input.swift` — `AirTTYControlClaim` 携带 `replayLeg`、`arbitrationEpoch`、`isCurrent`；`claimControl(forSessionID:expectedGeneration:expectedReplayLeg:expectedArbitrationEpoch:size:isCurrent:)` 复用校验三元组 + `pendingClaim.request.isCurrent()`。
12. `AirTTYTerminalAttachmentObservers.swift` — 单调性跟踪器校验 `.outputSize`（`atOffset >= lastRealOffset`、`cols >= 2, rows >= 1`）与 `.replayLegChanged`。

**Core 层（`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/` 及 `Testing/`）**
13. `TerminalPTYTransport.swift` — `TerminalWriteToken` 增加 `replayLeg: UInt64 = 0`；协议直接替换为（迁移全仓全部 **15 个**实现者，零过渡桥接）：
    - `@discardableResult func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool`
    - `func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool`
14. `TerminalSessionTypes.swift` — `TerminalSessionState` 增加 `public var gridSize: TerminalSize`。
15. `TerminalEngineConfiguration.swift` — 增加 `makeGuardUpdate(preservingGridSize: TerminalSize)`。
16. `TerminalSessionInputGate.swift` — `WriteAdmissionStamp` 增加 `replayLeg: UInt64 = 0`、`arbitrationEpoch: UInt64 = 0`（原样采用 Connection 值）；`TerminalControlTarget` 增加 `replayLeg: UInt64`；`TerminalControlAdmission: Equatable`；`validate(.resize)` 移除提前 `return nil` 做全量校验；`State` 独占 `(latestLocalLayoutSize, localLayoutRevision, lastSubmittedResizeRevision)`（无 `pendingClaim`）；`submitConfiguration` 与 `recordLocalLayoutResizeIntent` 同锁原子更新；`ResizeAdmissionState` 暴露最新布局与修订号；`markResizeSubmitted` 仅写线返回 `true` 后推进。
17. `TerminalSessionTransportWriter.swift` — `LocalResizeTarget` 仅 `.attached(attachEpoch:handleID:sessionID:permissionEpoch:)`；单槽 `PendingLocalSync(target:forceSync:)` 不缓存 `size`，`resolve` 实时读 `admissionState` 最新值；`resizeTask` 仅 `sent == true` 调 `markResizeSubmitted`。
18. `TerminalSessionStreamReader.swift` — `.outputSize` 与 `.replayLegChanged` 为严格顺序 barrier。
19. `TerminalSessionParserDriver.swift` — 新增 `var previousConfirmedRole: AirTTYPTYControlState.Role?`（`handleAttached` 重置 `nil`）。
20. `TerminalSessionEventHandler.swift` & **新增 `TerminalSessionEventHandler+Size.swift`**（保持原文件 `<= 500` 行）— `.outputSize` 更新 `stateGuard`/`currentParsedSize`/`state.gridSize`/checkpoint；`.controlChanged` 中 `observer → controller` 调 `writer.requestControllerLayoutSync(force: true)`，`nil → controller` 仅在 `hasUnsubmittedLocalLayout` 时调 `force: false`；`.controlDenied` 直接清理 `waitingForControl`。
3:起因：旁观者乱码（用户跨网段实测）。Codex 审卡 `dispatch/TERM-observer-size-card-codex.last.md` 指出：尺寸必须与输出字节同序，否则回放跨越 resize 的字节会按错误尺寸解析。合入后由 Claude 并入 `P2-00-interface.md`。
10:- PTY 尺寸的唯一主人：netd 会话。只有 controller，或 shared 写模式下的写入方，可以**提出**尺寸（`resize` 帧 = 意图）。
12:- 可提出尺寸 = 可写（controller，或 shared 写模式下的任何附着）。只读旁观者的 resize 只作信息。
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 7 | P2: 7

## P0
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 4 | P2: 5

## Round 1 verification
# agy 代码要求（每次派发必读）

目标：每张卡做完，代码比之前更简单、更统一。测试全绿不等于通过，Claude 会逐段读 diff。

     1	import Foundation
     2	import os
     3	
     4	private extension WriteAdmissionStamp {
     5	    static let unattachedEpoch: UInt64 = 0
     6	    static let firstAttachmentEpoch: UInt64 = unattachedEpoch + 1
     7	
     8	    var isUnattached: Bool { attachEpoch == Self.unattachedEpoch }
     9	    var isFirstAttachment: Bool { attachEpoch == Self.firstAttachmentEpoch }
    10	}
    11	
    12	/// Bounded off-MainActor transport writer for `TerminalSessionCore`.
    13	///
    14	/// Separates three transport lanes so stalled writes can NEVER block lifecycle teardown or pile up
    15	/// unbounded memory (B1, B5, Structural #4):
    16	/// - **Writes & `.send` replies**: strictly bounded FIFO ring buffer stamped with `WriteAdmission`
    17	///   and purged immediately on epoch invalidation or detach.
    18	/// - **Resize**: dedicated O(1) latest-value coalesced lane owning the single-slot local layout
    19	///   change intent bound to its target PTY identity (lock order: `resizeLock` → `inputGate.lock`).
    20	/// - **Protocol-error detach**: dedicated detached task independent of any blocked write.
    21	final class TerminalSessionTransportWriter: Sendable {
    22	    static let maxQueuedBytes = 64 * 1024
    23	    static let maxQueuedEntries = 128
    24	
    25	    private struct AdmittedResize: Sendable {
    26	        let size: TerminalSize
    27	        let layoutRevision: UInt64
    28	        let admission: WriteAdmission
    29	        let target: LocalResizeTarget
    30	        let obligationID: UInt64?
    31	    }
    32	
    33	    private struct LocalResizeTarget: Sendable, Equatable {
    34	        let attachEpoch: UInt64
    35	        let handleID: String?
    36	        let sessionID: String
    37	        let permissionEpoch: UInt64
    38	
    39	        init?(recording state: ResizeAdmissionState) {
    40	            let parsed = state.parsed
    41	            guard !parsed.isUnattached,
    42	                  let sessionID = parsed.sessionID,
    43	                  state.deliveredWritable,
    44	                  state.deliveredAttachEpoch == parsed.attachEpoch,
    45	                  state.deliveredPermissionEpoch == parsed.permissionEpoch else {
    46	                return nil
    47	            }
    48	            self.attachEpoch = parsed.attachEpoch
    49	            self.handleID = parsed.handleID
    50	            self.sessionID = sessionID
    51	            self.permissionEpoch = parsed.permissionEpoch
    52	        }
    53	
    54	        func matches(_ state: ResizeAdmissionState) -> Bool {
    55	            let parsed = state.parsed
    56	            return state.deliveredWritable
    57	                && attachEpoch == parsed.attachEpoch
    58	                && state.deliveredAttachEpoch == attachEpoch
    59	                && handleID == parsed.handleID
    60	                && sessionID == parsed.sessionID
    61	                && permissionEpoch == parsed.permissionEpoch
    62	                && permissionEpoch == state.deliveredPermissionEpoch
    63	        }
    64	    }
    65	
    66	    private struct PendingLocalSync: Sendable {
    67	        let target: LocalResizeTarget
    68	        let forceSync: Bool
    69	    }
    70	
    71	    private struct FailedResizeAttempt: Sendable, Equatable {
    72	        let layoutRevision: UInt64
    73	        let stamp: WriteAdmissionStamp
    74	    }
    75	
    76	    private struct ControllerSyncObligation: Sendable, Equatable {
    77	        let id: UInt64
    78	        let target: LocalResizeTarget
    79	    }
    80	
    81	    private struct ResizeQueueState: Sendable {
    82	        var pending: PendingLocalSync?
    83	        var nextObligationID: UInt64 = 0
    84	        /// Retains an unfulfilled controller promotion layout-sync obligation across transient
    85	        /// failures (e.g., lagged `replayLeg`) until either that exact obligation is submitted
    86	        /// or controller ownership ends.
    87	        var pendingControllerObligation: ControllerSyncObligation?
    88	        var lastFailed: FailedResizeAttempt?
    89	        var inFlight = false
    90	        var closed = false
    91	        var consumerWaiter: CheckedContinuation<Void, Never>?
    92	        var drainWaiters: [CheckedContinuation<Void, Never>] = []
    93	
    94	        mutating func pruneStaleControllerObligation(using admissionState: ResizeAdmissionState) {
    95	            guard let obligation = pendingControllerObligation else { return }
    96	            guard !admissionState.isTerminated, !admissionState.isHistoryOnly,
    97	                  admissionState.parsedRole == .controller,
    98	                  admissionState.deliveredRole == .controller,
    99	                  obligation.target.matches(admissionState) else {
   100	                pendingControllerObligation = nil
   101	                return
   102	            }
   103	        }
   104	
   105	        mutating func resolve(using admissionState: ResizeAdmissionState) -> AdmittedResize? {
   106	            pruneStaleControllerObligation(using: admissionState)
   107	            guard !closed, let current = pending else {
   108	                pending = nil
   109	                return nil
   110	            }
   111	            if admissionState.isTerminated || admissionState.isHistoryOnly {
   112	                pending = nil
   113	                return nil
   114	            }
   115	            guard current.target.matches(admissionState) else {
   116	                pending = nil
   117	                return nil
   118	            }
   119	            let matchedObligationID = (pendingControllerObligation?.target == current.target)
   120	                ? pendingControllerObligation?.id
   121	                : nil
   122	            let hasPromotionObligation = current.forceSync || (matchedObligationID != nil)
   123	            let needsSend = hasPromotionObligation
   124	                || (admissionState.localLayoutRevision != admissionState.lastSubmittedResizeRevision)
   125	            guard needsSend else {
   126	                pending = nil
   127	                return nil
   128	            }
   129	            guard let admission = admissionState.deliveredSnapshot.capture(.resize, from: admissionState.parsed) else {
   130	                return nil
   131	            }
   132	            if let failed = lastFailed,
   133	               failed.layoutRevision == admissionState.localLayoutRevision,
   134	               failed.stamp == admission.stamp {
   135	                pending = nil
   136	                return nil
   137	            }
   138	            return AdmittedResize(
   139	                size: admissionState.latestLocalLayoutSize,
   140	                layoutRevision: admissionState.localLayoutRevision,
   141	                admission: admission,
   142	                target: current.target,
   143	                obligationID: matchedObligationID
   144	            )
   145	        }
   146	
   147	        /// Automatically reconciles pending controller obligations or unsubmitted revisions for
   148	        /// confirmed controllers ONLY (shared observers never auto-submit offline revisions on reconnect).
   149	        mutating func armControllerReconciliation(using admissionState: ResizeAdmissionState) {
   150	            pruneStaleControllerObligation(using: admissionState)
   151	            guard !closed, pending == nil, !admissionState.isTerminated, !admissionState.isHistoryOnly,
   152	                  admissionState.parsedRole == .controller,
   153	                  admissionState.deliveredRole == .controller,
   154	                  let target = LocalResizeTarget(recording: admissionState) else {
   155	                return
   156	            }
   157	            let hasPromotionObligation = (pendingControllerObligation?.target == target)
   158	            guard hasPromotionObligation || admissionState.localLayoutRevision != admissionState.lastSubmittedResizeRevision else {
   159	                return
   160	            }
   161	            if let failed = lastFailed,
   162	               failed.layoutRevision == admissionState.localLayoutRevision,
   163	               failed.stamp == admissionState.parsed {
   164	                return
   165	            }
   166	            pending = PendingLocalSync(target: target, forceSync: hasPromotionObligation)
   167	        }
   168	
   169	        mutating func takeWakeups(ready: Bool) -> [CheckedContinuation<Void, Never>] {
   170	            var wakeups: [CheckedContinuation<Void, Never>] = []
   171	            if !inFlight && (closed || !ready) && !drainWaiters.isEmpty {
   172	                wakeups.append(contentsOf: drainWaiters)
   173	                drainWaiters.removeAll(keepingCapacity: true)
   174	            }
   175	            if (closed || ready), let parked = consumerWaiter {
   176	                consumerWaiter = nil
   177	                wakeups.append(parked)
   178	            }
   179	            return wakeups
   180	        }
   181	    }
   182	
   183	    private let transport: any TerminalPTYTransport
   184	    private let inputGate: TerminalSessionInputGate
   185	    let writes: TerminalSessionWriteQueue
   186	    private let resizeLock = OSAllocatedUnfairLock(initialState: ResizeQueueState())
   187	    private let detachTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
   188	    private let writeTask: Task<Void, Never>
   189	    private let resizeTask: Task<Void, Never>
   190	
   191	    init(transport: any TerminalPTYTransport, inputGate: TerminalSessionInputGate) {
   192	        self.transport = transport
   193	        self.inputGate = inputGate
   194	        let writes = TerminalSessionWriteQueue(gate: inputGate)
   195	        self.writes = writes
   196	        let resizeLock = self.resizeLock
   197	
   198	        self.writeTask = Task.detached(priority: .userInitiated) {
   199	            while let entry = await writes.next() {
   200	                let token = inputGate.token(for: entry.admission)
   201	                if let delivery = entry.delivery {
   202	                    let bound = TerminalWriteToken(
   203	                        handleID: token.handleID,
   204	                        generation: token.generation,
   205	                        replayLeg: token.replayLeg
   206	                    ) {
   207	                        writes.isActive(delivery.id) && token.isCurrent()
   208	                    }
   209	                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: bound)
   210	                    do {
   211	                        let sent = try await input.submit(to: transport)
   212	                        writes.didWrite(sent ? .written(bytes: entry.data.count) : .rejected(.notSent))
   213	                    } catch {
   214	                        let failure = error as? AirTTYConnError ?? .init(code: .internal, message: error.localizedDescription)
   215	                        writes.didWrite(.indeterminate(failure))
   216	                    }
   217	                } else {
   218	                    let input = TerminalAdmittedInput(data: entry.data, sessionID: entry.admission.immediateSessionID, token: token)
   219	                    // Interactive feedback comes from transport events. Replies are best effort.
   220	                    do { try await input.submit(to: transport) } catch { }
   221	                    writes.didWrite(nil)
   222	                }
   223	            }
   224	        }
   225	
   226	        self.resizeTask = Task.detached(priority: .userInitiated) {
   227	            while let request = await Self.nextResize(lock: resizeLock, inputGate: inputGate) {
   228	                let token = inputGate.token(for: request.admission)
   229	                let sent: Bool
   230	                if token.isCurrent() {
   231	                    sent = await transport.resize(request.size, token: token)
   232	                    if sent {
   233	                        inputGate.markResizeSubmitted(revision: request.layoutRevision)
   234	                    }
   235	                } else {

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; cd Packages/SSHMonKit/Sources/SSHMonCore/Terminal; nl -ba TerminalSessionTransportWriter.swift | sed -n '238,359p'; cat TerminalSessionEventHandler+Size.swift; grep -nE 'Role|permissionEpoch|onAdmissionChanged|Writable' TerminalSessionInputGate.swift; cat TerminalSessionAdmissionTypes.swift | tail -75; cd - >/dev/null; tail -32 docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
   238	                let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   239	                    state.inFlight = false
   240	                    if sent {
   241	                        state.lastFailed = nil
   242	                        if let fulfilled = request.obligationID,
   243	                           state.pendingControllerObligation?.id == fulfilled {
   244	                            state.pendingControllerObligation = nil
   245	                        }
   246	                    } else {
   247	                        state.lastFailed = FailedResizeAttempt(
   248	                            layoutRevision: request.layoutRevision,
   249	                            stamp: request.admission.stamp
   250	                        )
   251	                    }
   252	                    let admissionState = inputGate.resizeAdmissionState()
   253	                    if state.pending == nil,
   254	                       admissionState.localLayoutRevision > request.layoutRevision,
   255	                       let target = LocalResizeTarget(recording: admissionState),
   256	                       target == request.target {
   257	                        // An explicit newer live local resize arrived on the same writable target while in-flight.
   258	                        state.pending = PendingLocalSync(target: target, forceSync: false)
   259	                    } else {
   260	                        state.armControllerReconciliation(using: admissionState)
   261	                    }
   262	                    let ready = state.resolve(using: admissionState) != nil
   263	                    return state.takeWakeups(ready: ready)
   264	                }
   265	                for waiter in wakeups { waiter.resume() }
   266	            }
   267	        }
   268	        inputGate.onAdmissionChanged { [weak self] in self?.reevaluatePending() }
   269	    }
   270	
   271	    @discardableResult
   272	    func enqueueWriteImmediately(_ data: Data, admission: WriteAdmission) -> Bool {
   273	        writes.enqueueReply(data, admission: admission)
   274	    }
   275	
   276	    /// Arms a resize sync for the currently attached writable identity using live `inputGate` state.
   277	    func notifyLocalLayoutChanged() {
   278	        requestControllerLayoutSync(force: false)
   279	    }
   280	
   281	    /// Requests syncing the latest local layout size to the host on the current writable attachment.
   282	    /// `force: true` is used on `observer -> controller` promotions so the host converges even if
   283	    /// `localLayoutRevision` was previously submitted on an earlier controller epoch.
   284	    func requestControllerLayoutSync(force: Bool) {
   285	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   286	            guard !state.closed else { return [] }
   287	            let admissionState = inputGate.resizeAdmissionState()
   288	            guard !admissionState.isTerminated, !admissionState.isHistoryOnly else { return [] }
   289	            guard let target = LocalResizeTarget(recording: admissionState) else {
   290	                state.pending = nil
   291	                return state.takeWakeups(ready: false)
   292	            }
   293	            let mergedForce = force || (state.pending?.target == target && state.pending?.forceSync == true)
   294	            if mergedForce {
   295	                if force || state.pendingControllerObligation?.target != target {
   296	                    state.nextObligationID &+= 1
   297	                    state.pendingControllerObligation = ControllerSyncObligation(
   298	                        id: state.nextObligationID,
   299	                        target: target
   300	                    )
   301	                }
   302	                state.lastFailed = nil
   303	            }
   304	            state.pending = PendingLocalSync(target: target, forceSync: mergedForce)
   305	            let ready = state.resolve(using: admissionState) != nil
   306	            return state.takeWakeups(ready: ready)
   307	        }
   308	        for waiter in wakeups { waiter.resume() }
   309	    }
   310	
   311	    private func reevaluatePending() {
   312	        writes.purge()
   313	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   314	            let admissionState = inputGate.resizeAdmissionState()
   315	            state.armControllerReconciliation(using: admissionState)
   316	            let ready = state.resolve(using: admissionState) != nil
   317	            return state.takeWakeups(ready: ready)
   318	        }
   319	        for waiter in wakeups { waiter.resume() }
   320	    }
   321	
   322	    func closeWithoutStart() {
   323	        closeQueues()
   324	    }
   325	
   326	    func finish() {
   327	        closeQueues()
   328	    }
   329	
   330	    /// Both public detach and protocol failure join this release, independently of writes.
   331	    func detachOnce() -> Task<Void, Never> {
   332	        detachTaskLock.withLock { existing in
   333	            if let existing { return existing }
   334	            let task = Task.detached(priority: .userInitiated) { [transport] in
   335	                await transport.detach()
   336	            }
   337	            existing = task
   338	            return task
   339	        }
   340	    }
   341	
   342	    func shutdownOnDeinit() {
   343	        closeQueues()
   344	    }
   345	
   346	    private func closeQueues() {
   347	        writes.purge(close: true)
   348	        let wakeups = resizeLock.withLock { state -> [CheckedContinuation<Void, Never>] in
   349	            state.closed = true
   350	            state.pending = nil
   351	            state.pendingControllerObligation = nil
   352	            return state.takeWakeups(ready: false)
   353	        }
   354	        for waiter in wakeups { waiter.resume() }
   355	    }
   356	
   357	    /// Waits until all queued & in-flight writes, admitted resizes, and any protocol-error detach complete.
   358	    func drain() async {
   359	        await writes.drain()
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
6:    var role: AirTTYPTYControlState.Role?
40:            if writable != control.canWrite { stamp.permissionEpoch &+= 1 }
75:        var onAdmissionChanged: (@Sendable () -> Void)?
201:                parsedRole: state.parsed.role,
203:                deliveredWritable: state.delivered.writable,
204:                deliveredRole: state.delivered.role,
205:                deliveredPermissionEpoch: state.delivered.stamp.permissionEpoch,
220:    func onAdmissionChanged(_ handler: @escaping @Sendable () -> Void) {
221:        lock.withLock { $0.onAdmissionChanged = handler }
231:            let previousDeliveredRole = state.delivered.role
232:            let previousParsedRole = state.parsed.role
237:            let roleChanged = previousDeliveredRole != state.delivered.role || previousParsedRole != state.parsed.role
239:                ? state.onAdmissionChanged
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
    let parsedRole: AirTTYPTYControlState.Role?
    let deliveredAttachEpoch: UInt64
    let deliveredWritable: Bool
    let deliveredRole: AirTTYPTYControlState.Role?
    let deliveredPermissionEpoch: UInt64
    let latestLocalLayoutSize: TerminalSize
    let localLayoutRevision: UInt64
    let lastSubmittedResizeRevision: UInt64
    let deliveredSnapshot: WriteAdmissionSnapshot
}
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
hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; cd Packages/SSHMonKit/Sources/SSHMonCore/Terminal; head -62 TerminalSessionInputGate.swift; grep -nE 'parsed|controlChanged|handleControlChanged' TerminalSessionEventHandler.swift; grep -nE 'notifyLocalLayoutChanged|submitConfiguration|recordRemoteLocal' *.swift; cd - >/dev/null; grep -nE 'offline|shared|离线|重连|晋升' /tmp/airtty-term-size-bc-final-specs.md | head -14; cat mesh/conn/testdata/contract/p2/pty.control.outputSize.json; (git diff HEAD --name-only 2>/dev/null; git ls-files -o --exclude-standard 2>/dev/null) | grep '\\.swift"'$'"' | xargs wc -l | sort -rn | head -10" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
warning: Codex could not update marketplace `claude-mem-local`: git clone marketplace source timed out after 30s: Cloning into '/Users/y/.codex/.tmp/marketplaces/.staging/marketplace-macos-utdBYE/checkout'...
fatal: early EOF
 succeeded in 4313ms:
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
162:            if hasParsedOffset && resumeAt < parsedOffset {
164:                    "streamGap resumeAt \(resumeAt) regressed below parsedOffset \(parsedOffset)"
173:            parsedOffset = resumeAt
184:            // Barrier only: does NOT modify parsedOffset, semantic generation, or live probes.
212:        case .controlChanged(let control):
213:            handleControlChangedEvent(control)
316:        // Fail-closed on every new attachment until `.controlChanged` confirms role (revised Addendum 1).
325:            parsedOffset = info.replayFrom
328:            parsedShellGeneration = nil
332:            // Preserves restored offset and parsed generation across cold restore re-attach (Structural #2).
333:            parsedOffset = baseline.streamOffset
335:            parsedShellGeneration = baseline.shellGeneration
349:            // Same PTY re-attach preserves screen, offset, and parsed shell generation.
372:            parsedOffset = info.replayFrom
375:            parsedShellGeneration = nil
384:        ptyOutputIdentity.recordAttachment(info, stamp: inputGate.parsedStamp)
TerminalSessionConfiguration.swift:132:            driver.recordRemoteLocalLayoutResize(clamped)
TerminalSessionConfiguration.swift:143:        let layoutChanged = inputGate.submitConfiguration(configuration, continuation: continuation) { [weak self] in
TerminalSessionConfiguration.swift:147:            writer.notifyLocalLayoutChanged()
TerminalSessionEventHandler+Size.swift:76:    func recordRemoteLocalLayoutResize(_ target: TerminalSize) {
TerminalSessionEventHandler+Size.swift:78:            writer.notifyLocalLayoutChanged()
TerminalSessionInputGate.swift:249:    func submitConfiguration(
TerminalSessionTransportWriter.swift:277:    func notifyLocalLayoutChanged() {
14:1. **网格唯一所有权**：远程/托管会话（`!isHistoryOnly`）的 SwiftTerm 网格（`stateGuard`、`TerminalRenderFrame.cols/rows`、`TerminalLayoutSnapshot.columns/rows`、`TerminalSessionState.gridSize`、checkpoint）唯一由宿主有序流 `.outputSize(cols:rows:atOffset:)` 驱动（冷恢复收到首条 `.outputSize` 前沿用存档尺寸）；`.historyOnly` 离线档案仍允许本地重排。`presence_update` 中的 `cols/rows` 仅供列表展示，严禁改网格。托管会话禁用 DECCOLM（`\e[?3h`/`\e[?3l`）单方面改列数。
26:   - **晋升统一走唯一 resize 路径**：任何 `observer → controller` 晋升一律调 `writer.requestControllerLayoutSync(force: true)`，经唯一路径 `writer → attachment.resize(latestLocalLayoutSize, token:) → activity.resize` 写线；宿主 `CommitSize` 对同尺寸不新增尺寸边界、不发额外 `outputSize`；写线返回 `true` 同步更新 `AirTTYTerminalAttachment.size` 与 `lastSubmittedResizeRevision`。`nil → controller` 仅在 `localLayoutRevision != lastSubmittedResizeRevision` 时补发；`observer`（含 `shared`）不在附着/重连/切主题时主动推送；未被接受的 `claim_control` 绝不修改 `AirTTYTerminalAttachment.size` 或 `lastSubmittedResizeRevision`。
104:   - 远程 `applyConfiguration`（含 `shared` 切主题）不改权威网格、不改 checkpoint、本地容量不变时零 `resize`；配置合并交错反例 1（`120×40` 被同尺寸主题覆盖仍发出 `120×40`）与反例 2（旧 `120×40` 配置滞后于 `core.resize(140×50)` 不倒退）。
108:   - **同 leg 跨仲裁周期且 Core 滞后**（Connection 同 leg 内完成自动晋升 1→2 与再次降权 2→3，Core 暂停未消费，释放暂停在 `onBeforeWireWrite` 与入口前的旧 `claim` → 因 `1 != 3` 零字节写线；恢复 Core 消费后新 `claim` 独立成功）。
109:   - **旁观者调窗 → 接管 → 静默断线重连**（晋升经统一 resize 更新 `attachment.size = 120×40`，重连直接带 `120×40`；未接管/失败/取消 claim 绝不污染 `attachment.size`；晋升后写线前即断线则重连自动补发 `120×40`）。
{
  "type": "outputSize",
  "cols": 94,
  "rows": 37,
  "atOffset": 0
}
   48824 total
    7519 Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
     526 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdFixture.swift
     524 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1Tests.swift
     506 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBackpressureTests.swift
     506 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionClientSocketTests.swift
     503 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYSessionsTests.swift
     502 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSemanticSnapshotTests.swift
     502 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYFrameSplittingTests.swift
     501 Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentClosingTests.swift

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; git diff HEAD --numstat 2>/dev/null | awk '{print "'$3}'"' | grep '\\.swift"'$'"' | xargs wc -l | awk '"'$1>500'"'; grep -nE '500|Terminal.swift' /tmp/airtty-term-size-bc-final-specs.md docs/refactor/cards/AGY-CODE-RULES.md | head -10; rg -n 'testSharedObserver|reconnecting|reconnected|testFailedForced|highestSubmitted|resume\\(' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSize*; rg -n 'performTakeoverAction|scrollAccumulator.reset|sgrPixelCoordinates|initialSize: current' App Packages/SwiftTerm/Sources; head -35 Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 2129ms:
     501 Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentClosingTests.swift
     506 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionClientSocketTests.swift
     506 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBackpressureTests.swift
     502 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYFrameSplittingTests.swift
     503 Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYSessionsTests.swift
     526 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdFixture.swift
     502 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSemanticSnapshotTests.swift
     524 Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1Tests.swift
    7519 Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift
   46907 total
/tmp/airtty-term-size-bc-final-specs.md:8:  - **500 行文件上限注意**：`MAC-restore-control` Rework 2 已将 `TerminalSessionEventHandler.swift` 推至 499 行；B 应把 `.outputSize` 与控制器布局同步逻辑拆入独立 sibling 文件 `TerminalSessionEventHandler+Size.swift`，严格满足 `<= 500` 行上限。
/tmp/airtty-term-size-bc-final-specs.md:65:20. `TerminalSessionEventHandler.swift` & **新增 `TerminalSessionEventHandler+Size.swift`**（保持原文件 `<= 500` 行）— `.outputSize` 更新 `stateGuard`/`currentParsedSize`/`state.gridSize`/checkpoint；`.controlChanged` 中 `observer → controller` 调 `writer.requestControllerLayoutSync(force: true)`，`nil → controller` 仅在 `hasUnsubmittedLocalLayout` 时调 `force: false`；`.controlDenied` 直接清理 `waitingForControl`。
/tmp/airtty-term-size-bc-final-specs.md:73:26. `Terminal.swift` & `TerminalOptions.swift` — 新增 `allowRemoteDECCOLMResize: Bool = true`（托管会话设为 `false`），禁止 DECCOLM 篡改权威列数（保留清屏/边距重置）。
docs/refactor/cards/AGY-CODE-RULES.md:28:- 单个 Swift 文件 ≤ 500 行（SwiftUI 视图目标 ≤ 350）；新增大块逻辑拆独立文件。
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift:352:            try await withAirTTYTestDeadline("reconnected stream ended cleanly", timeout: .seconds(5)) { @MainActor in
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:159:            try await waitForState("cfg1 recorded on inputGate") { core.driver.inputGate.highestSubmittedConfigRevision == 2 }
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:161:            try await waitForState("cfg2 recorded on inputGate") { core.driver.inputGate.highestSubmittedConfigRevision == 3 }
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:176:            try await waitForState("cfg3 recorded on inputGate") { core.driver.inputGate.highestSubmittedConfigRevision == 4 }
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:187:    func testSharedObserverReconnectWithOfflineRevisionDoesNotAutoResizeWhileLiveResizeStillWorks() async throws {
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:205:        try await waitForState("reconnected as shared observer") { core.state.controlState == sharedObserver }
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:219:    func testFailedForcedPromotionSyncRetainsObligationAcrossReplayLegAdvance() async throws {
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:450:        defer { core.driver.parserQueue.resume() }
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalLayoutContracts.swift:314:    public func sgrPixelCoordinates(
Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalPresentedSnapshot.swift:291:        let pixels = layout.sgrPixelCoordinates(forGridPoint: gridPoint)
App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift:299:        // Invoke the exact button action wired into `"接管控制"` (`performTakeoverAction`) and verify claim submission!
App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift:300:        banner.performTakeoverAction()
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:136:            initialSize: currentPTYSize
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:259:            initialSize: currentPTYSize,
App/macOS/Terminal/TerminalView/SSHShellView+Viewport.swift:171:        scrollAccumulator.reset()
App/macOS/Terminal/TerminalView/SSHShellView+EventDelegate.swift:129:        scrollAccumulator.reset()
App/macOS/Terminal/TerminalView/SSHShellView+SemanticShellAndLinks.swift:85:        scrollAccumulator.reset()
App/macOS/Terminal/TerminalView/SSHShellView+DisplayLifecycle.swift:77:        scrollAccumulator.reset()
App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:34:            scrollAccumulator.reset()
App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:380:        let pixels = layout.sgrPixelCoordinates(forGridPoint: topDown, gridColumns: gridCols, gridRows: gridRows)
App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift:182:                        performTakeoverAction()
App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift:225:    func performTakeoverAction() {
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

hook: PostToolUse
hook: PostToolUse Completed
codex
The protected-path diff is clean. I found nine touched Swift files over 500 lines, including `Terminal.swift`. I’m checking whether the new observer test covers a session that was already writable before disconnecting.
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; sed -n '187,253p' Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift; rg -n 'reconnecting|reconnected|\\.attached\\(' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment*; rg -n -C3 'DemoTerminalPTYTransport\\(' App | head -40; rg -n 'currentReplayLeg|currentArbitrationEpoch|isCurrent\\(' "'$(rg -l '"'class FakePTYHandle' Packages/SSHMonKit | head -1) | head -30; sed -n '314,337p' Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalLayoutContracts.swift; rg -n 'scale|Band|band|scissor' Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift | tail -28; head -54 App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
    func testSharedObserverReconnectWithOfflineRevisionDoesNotAutoResizeWhileLiveResizeStillWorks() async throws {
        let sharedObserver = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "OtherMac")
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-sh1")),
            .controlChanged(Self.controller),
            .replayEnded(at: 0),
            .daemonRestarting
        ])
        let core = makeCore(transport: transport, initialSize: TerminalSize(cols: 80, rows: 24))
        core.start()
        try await waitForState("entered daemonRestarting") { core.state.link == .daemonRestarting }

        // Local window resizes to 120x40 while offline, creating an unsubmitted offline revision.
        core.resize(TerminalSize(cols: 120, rows: 40))
        // Replacement attachment comes back as a SHARED observer: MUST NOT auto-submit 120x40 on reconnect (R2 P1 #1)!
        await transport.inject(.attached(makeAttachedInfo(sessionID: "s-sh2")))
        await transport.inject(.controlChanged(sharedObserver))
        await transport.inject(.replayEnded(at: 0))
        try await waitForState("reconnected as shared observer") { core.state.controlState == sharedObserver }
        await core.waitUntilParserIdle()
        await core.driver.writer.drain()
        let afterReconnect = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertTrue(afterReconnect.isEmpty, "Shared observer reconnect must NOT auto-submit offline layout revision")

        // Intentional live local resize by the shared writer MUST still submit!
        core.resize(TerminalSize(cols: 130, rows: 42))
        await core.driver.writer.drain()
        let afterLive = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(afterLive, [TerminalSize(cols: 130, rows: 42)])
        await core.detach()
    }

    func testFailedForcedPromotionSyncRetainsObligationAcrossReplayLegAdvance() async throws {
        final class RejectLeg0Transport: TerminalPTYTransport {
            let fake: FakeTerminalPTYTransport
            let attempts = OSAllocatedUnfairLock(initialState: [(TerminalSize, UInt64)]())
            let rejectLeg0 = OSAllocatedUnfairLock(initialState: false)
            init(_ fake: FakeTerminalPTYTransport) { self.fake = fake }
            nonisolated var events: AsyncStream<AirTTYTerminalEvent> { fake.events }
            func start(_ i: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { await fake.start(i, permit: permit) }
            func write(_ d: Data, token: TerminalWriteToken) async { await fake.write(d, token: token) }
            func writeImmediately(_ d: Data, forSessionID s: String, token: TerminalWriteToken) async throws -> Bool { await fake.writeImmediately(d, forSessionID: s, token: token) }
            func claimControl(forSessionID s: String, expectedGeneration g: UInt64, expectedReplayLeg l: UInt64, expectedArbitrationEpoch e: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool { await fake.claimControl(forSessionID: s, expectedGeneration: g, expectedReplayLeg: l, expectedArbitrationEpoch: e, size: size, isCurrent: isCurrent) }
            @discardableResult
            func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
                attempts.withLock { $0.append((size, token.replayLeg)) }
                if token.replayLeg == 0 && rejectLeg0.withLock({ $0 }) { return false }
                return await fake.resize(size, token: token)
            }
            func reconnectNow() async { await fake.reconnectNow() }; func detach() async { await fake.detach() }; func close() async { await fake.close() }
        }

        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-fp")),
            .controlChanged(Self.controller),
            .replayEnded(at: 0)
        ])
        let transport = RejectLeg0Transport(fake)
        let core = TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        core.start()
        try await waitForState("controller online") { core.state.canWrite }
        // 1. Controller submits 120x40 (now localLayoutRevision == lastSubmittedResizeRevision == 1).
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift:311:/// Derives deduplicated `.reconnecting` / `.reconnected` events for a single attached handle
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift:326:        case .reconnecting:
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift:333:            return .reconnecting(attempt: attempt, retryInSeconds: retry)
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift:338:            return .reconnected
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift:340:            // Initial `.connecting` is not a disconnect, and `.reconnecting -> .connecting -> .connected`
Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift:342:            guard try await buffer.enqueue(.attached(info), onDelivered: { attachedFlag.markDelivered() }),
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-8-@MainActor
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-9-final class DemoTerminalPTYTransportTests: XCTestCase {
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-10-    func testDemoTransportEmitsCanonicalEventSequenceAndEchoesWithContiguousOffsets() async throws {
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:11:        let transport = DemoTerminalPTYTransport(
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-12-            scenario: .remotePreview(hostDisplayName: "prod-web-01", initialDirectory: "~/app")
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-13-        )
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-14-        let permit = try XCTUnwrap(AirTTYTerminalStartPermit.standalone(.new))
--
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-111-    }
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-112-
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-113-    func testDemoTransportRestoreIntentEndsWithSessionNotFound() async throws {
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:114:        let transport = DemoTerminalPTYTransport(
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-115-            scenario: .localPreview(directory: "~/work", launchCommand: "zsh -l")
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-116-        )
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-117-        let intent = AirTTYTerminalOpenIntent.restore(
--
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-133-    }
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-134-
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-135-    func testDemoTransportLargeEchoChunksWithin64KiBBudgetWithContiguousOffsets() async throws {
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:136:        let transport = DemoTerminalPTYTransport(
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-137-            scenario: .custom(sessionID: "demo-chunk", initialOutput: "", promptPrefix: "$ ")
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-138-        )
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-139-        let permit = try XCTUnwrap(AirTTYTerminalStartPermit.standalone(.new))
--
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-190-
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-191-        let store = TerminalCheckpointStore(directory: tempDir)
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-192-        let appearance = makeTestAppearanceStore()
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:193:        let transport = DemoTerminalPTYTransport(
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-194-            scenario: .remotePreview(hostDisplayName: "demo-box", initialDirectory: "~/demo")
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-195-        )
App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift-196-        let resolver = DemoTerminalHostingResolver()
--
App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift-239-            }
App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift-240-        }
App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift-241-        let core = TerminalSessionCore(
App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift:242:            transport: DemoTerminalPTYTransport(scenario: .custom(initialOutput: "$ ")),
App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift-243-            appearance: makeTestAppearanceStore(),
App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift-244-            checkpoints: TerminalCheckpointStore(directory: dir),
App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift-245-            checkpointing: nil,
--
47:    private var currentReplayLeg: UInt64 = 0
48:    private var currentArbitrationEpoch: UInt64 = 1
172:                    currentArbitrationEpoch = epoch
174:                    currentArbitrationEpoch &+= 1
178:                currentReplayLeg = leg
230:                replayLeg: currentReplayLeg,
231:                arbitrationEpoch: currentArbitrationEpoch
242:                && currentReplayLeg == snapshot.replayLeg
243:                && currentArbitrationEpoch == snapshot.arbitrationEpoch
371:                    && token.replayLeg == currentReplayLeg
374:                replayLeg: currentReplayLeg
377:        guard initial.eligible, token.isCurrent() else { return false }
381:                  currentReplayLeg == initial.replayLeg,
    public func sgrPixelCoordinates(
        forGridPoint gridPoint: TerminalPoint,
        gridColumns: Int? = nil,
        gridRows: Int? = nil
    ) -> (pixelX: Int, pixelY: Int) {
        let cols = max(1, gridColumns ?? columns)
        let rowsCount = max(1, gridRows ?? rows)
        let gridWidthPts = Double(cols) * max(1e-4, cellMetrics.widthPoints)
        let gridHeightPts = Double(rowsCount) * max(1e-4, cellMetrics.heightPoints)
        let localX = min(gridWidthPts, max(0.0, gridPoint.x - contentInsets.leading))
        let localY = min(gridHeightPts, max(0.0, gridPoint.y - rowTopPoints(viewportRow: 0)))
        let safeScale = max(1.0, scale)
        let maxPixelX = max(0, Int(floor(gridWidthPts * safeScale)) - 1)
        let maxPixelY = max(0, Int(floor(gridHeightPts * safeScale)) - 1)
        return (
            pixelX: min(maxPixelX, max(0, Int(floor(localX * safeScale)))),
            pixelY: min(maxPixelY, max(0, Int(floor(localY * safeScale))))
        )
    }

    /// Maps a top-down point X to a clamped zero-based column (`0..<columns`).
    public func clampedColumn(atPointX x: Double) -> Int {
        let raw = Int(floor((x - contentInsets.leading) / cellMetrics.widthPoints))
        return max(0, min(columns - 1, raw))
125:        // Unified clip boundary parity between scale = 0.999 and scale = 1.0 under non-zero insets.
131:                       "Clip rect must NOT jump between identity (1.0) and scaled (0.999) under non-zero insets")
148:            cols: 40, rows: 10, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
209:                cols: 20, rows: 8, scale: backingScale, cellWidthPoints: 8.0, cellHeightPoints: 16.0
229:            XCTAssertEqual(hit.column, 4, "DECDWL scaled+panned hit-test parity failed at backingScale=\(backingScale)")
230:            XCTAssertEqual(dwRect.width, 8.0 * 2.0 * scene.layout.viewportTransform.scale, accuracy: 1.0 / backingScale + 0.1)
236:            // Verify independent DEC glyph rendering AND Kitty image rendering + GPU scissor across ALL 4 backing scales!
237:            for (scaleIdx, backingScale) in [1.0, 1.5, 2.0, 3.0].enumerated() {
239:                    cols: 20, rows: 8, scale: backingScale, cellWidthPoints: 8.0, cellHeightPoints: 16.0
243:                // Clip strictly to the left half (`0..<80 pt`) to test GPU scissor at every backing scale.
245:                let scissorRightPx = Int((80.0 * backingScale).rounded())
247:                // 1. Empty scissor establishes the exact clear pixel & verifies zero leaked draws at this scale.
259:                let emptyScene = model.buildScene(frame: decFrame, presentation: pEmpty, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(100 + scaleIdx * 10))
263:                               "Empty scissor must draw zero pixels at scale=\(backingScale)")
266:                // inside its exact scaled Y band (<= 1px tolerance) AND zero leaked pixels outside scissor!
267:                let decScene = model.buildScene(frame: decFrame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(101 + scaleIdx * 10))
273:                    let drawn = Self.countNonClearPixels(in: decCapture, clear: clearPx, xRange: 0..<scissorRightPx, yRange: y0..<y1)
274:                    XCTAssertGreaterThan(drawn, 4, "\(label) row \(rowIdx) must draw visible pixels in its scaled Y band at scale=\(backingScale)")
276:                let decOutside = Self.countNonClearPixels(in: decCapture, clear: clearPx, xRange: scissorRightPx..<decCapture.width, yRange: 0..<decCapture.height)
277:                XCTAssertEqual(decOutside, 0, "DECDWL/DECDHL glyphs must be GPU-scissored at exact clipRect boundary at scale=\(backingScale)")
280:                // green Sixel (rows 3..5) render in their exact scaled Y bands AND zero pixels leak outside scissor!
306:                let imgScene = model.buildScene(frame: imgFrame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(102 + scaleIdx * 10))
312:                let redInside = Self.countChannelDominantPixels(in: imgCapture, channel: 2, xRange: 0..<scissorRightPx, yRange: ky0..<ky1)
313:                XCTAssertGreaterThan(redInside, 20, "Kitty image must draw red pixels in its scaled Y band at scale=\(backingScale)")
319:                let greenInside = Self.countChannelDominantPixels(in: imgCapture, channel: 1, xRange: 0..<scissorRightPx, yRange: sy0..<sy1)
320:                XCTAssertGreaterThan(greenInside, 20, "Sixel image must draw green pixels in its scaled Y band at scale=\(backingScale)")
322:                let imgOutside = Self.countNonClearPixels(in: imgCapture, clear: clearPx, xRange: scissorRightPx..<imgCapture.width, yRange: 0..<imgCapture.height)
323:                XCTAssertEqual(imgOutside, 0, "Kitty and Sixel images must be GPU-scissored at exact clipRect boundary at scale=\(backingScale)")
import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - Mouse Reporting, Snapshot-Anchored Selection & Scroll Wheel

    var isRemoteMouseReportingActive: Bool {
        allowMouseReporting && acceptsShellInput && (driver?.state.modes.mouseReportingEnabled ?? false)
    }

    func shouldForwardRightClickToRemote(with event: NSEvent) -> Bool {
        allowRightClickMouseReporting
            && isAlternateScreen
            && isRemoteMouseReportingActive
            && !event.modifierFlags.contains(.shift)
            && !event.modifierFlags.contains(.option)
    }

    func handleScrollWheel(with event: NSEvent) {
        let isDiscreteWheel = event.phase.isEmpty && event.momentumPhase.isEmpty
        let isTrackpadBegin = event.phase == .began || event.phase == .mayBegin
        let isMomentum = !event.momentumPhase.isEmpty
        let momentumEnded = event.momentumPhase == .ended || event.momentumPhase == .cancelled
        let interactionEnded = isDiscreteWheel || event.phase == .ended || event.phase == .cancelled || momentumEnded
        let shouldClearOwnership = momentumEnded || event.phase == .cancelled || isDiscreteWheel

        // Clear gesture ownership and fractional wheel accumulator on every fresh gesture start,
        // BEFORE zero-delta deferral so remainder from a previous gesture can never leak across gestures (P1 #3).
        if isTrackpadBegin || isDiscreteWheel {
            momentumSuppressedUntilNextTrackpadBegin = false
            activeScrollGestureDestination = nil
            scrollAccumulator.reset()
        }

        defer {
            if shouldClearOwnership {
                activeScrollGestureDestination = nil
            }
        }

        if isMomentum && momentumSuppressedUntilNextTrackpadBegin {
            if interactionEnded {
                surfaceHost?.updateInteraction(.interactiveGesture(false))
            }
            return
        }

        // Resolve directional ownership on the first meaningful movement so zero-delta `.began`
        // does not prematurely lock horizontal trackpad drags into remote mouse reporting (P1 #5).
        if activeScrollGestureDestination == nil {
            if !isRemoteMouseReportingActive || event.modifierFlags.contains(.option) {
                activeScrollGestureDestination = .localPanOrScroll

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc 'export GIT_OPTIONAL_LOCKS=0; f=$(rg -l '"'class FakePTYHandle' Packages/SSHMonKit | head -1); echo "'$f; nl -ba "$f" | sed -n '"'218,253p;361,391p'; rg -n -C3 'DemoTerminalPTYTransport\\(' App/macOS; sed -n '240,275p' Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift; rg -n 'arbitrationEpoch|parsed.advance' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift; rg -n 'test|pixel' App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift | tail -15; git status --short 2>/dev/null | shasum" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 2349ms:
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift
   218	    public func write(_ data: Data) async throws {
   219	        _ = try await write(data, canQueue: true, forGeneration: nil)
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
   235	        guard claim.matches(
   236	            sessionID, clientInstanceID, snapshot.generation,
   237	            replayLeg: snapshot.replayLeg, arbitrationEpoch: snapshot.arbitrationEpoch
   238	        ) else { return false }
   239	        return lock.airttySync {
   240	            inputState == .active && !_isClosed
   241	                && currentShellGeneration == snapshot.generation
   242	                && currentReplayLeg == snapshot.replayLeg
   243	                && currentArbitrationEpoch == snapshot.arbitrationEpoch
   244	        }
   245	    }
   246	
   247	    func write(_ data: Data, canQueue: Bool, forGeneration: UInt64?) async throws -> Bool {
   248	        guard !data.isEmpty else { return false }
   249	        let (sent, action) = try lock.airttySync { () -> (Bool, (@Sendable (Data) async -> Void)?) in
   250	            guard inputState != .ended, !_isClosed else { throw CancellationError() }
   251	            guard forGeneration == nil || forGeneration == currentShellGeneration else {
   252	                discardInput(bytes: data.count)
   253	                return (false, nil)
   361	            _resizedSizes.append(size)
   362	            if let error = airttyPopFirst(&resizeErrors) { throw error }
   363	        }
   364	    }
   365	
   366	    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
   367	        let initial = lock.airttySync {
   368	            (
   369	                eligible: inputState != .ended && !_isClosed && currentControl.canWrite
   370	                    && token.handleID == clientInstanceID
   371	                    && token.replayLeg == currentReplayLeg
   372	                    && (token.generation == nil || token.generation == currentShellGeneration),
   373	                generation: currentShellGeneration,
   374	                replayLeg: currentReplayLeg
   375	            )
   376	        }
   377	        guard initial.eligible, token.isCurrent() else { return false }
   378	        return try lock.airttySync {
   379	            guard inputState != .ended, !_isClosed, currentControl.canWrite,
   380	                  token.handleID == clientInstanceID,
   381	                  currentReplayLeg == initial.replayLeg,
   382	                  currentShellGeneration == initial.generation else { return false }
   383	            _resizedSizes.append(size)
   384	            if let error = airttyPopFirst(&resizeErrors) { throw error }
   385	            return true
   386	        }
   387	    }
   388	
   389	    func detachForTermination() async { _ = detach(preservePending: false) }
   390	    public func detach() async -> UInt64 { detach(preservePending: true) }
   391	
App/macOS/Workbench/LocalPTYSession.swift-266-
App/macOS/Workbench/LocalPTYSession.swift-267-    private func startDemoTransport() {
App/macOS/Workbench/LocalPTYSession.swift-268-        let initialSize = currentTerminalSize
App/macOS/Workbench/LocalPTYSession.swift:269:        let demoTransport = DemoTerminalPTYTransport(
App/macOS/Workbench/LocalPTYSession.swift-270-            scenario: .localPreview(directory: directory, launchCommand: launchCommand),
App/macOS/Workbench/LocalPTYSession.swift-271-            initialSize: initialSize
App/macOS/Workbench/LocalPTYSession.swift-272-        )
--
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift-131-        setHasStarted(true)
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift-132-        let dir = queuedInitialDirectory ?? (compactDirectoryLabel.isEmpty ? "~" : compactDirectoryLabel)
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift-133-        terminal.recomputeLayoutAndCommitIfNeeded(force: false)
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:134:        let transport = DemoTerminalPTYTransport(
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift-135-            scenario: .remotePreview(hostDisplayName: server.displayName, initialDirectory: dir),
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift-136-            initialSize: currentPTYSize
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift-137-        )
                )
                presentation.transform.minViewportScale = 0.5
                presentation.transform.panOffset = TerminalPoint(x: 8.0, y: 0.0)
                // Clip strictly to the left half (`0..<80 pt`) to test GPU scissor at every backing scale.
                presentation.transform.clipRect = TerminalRect(x: 0, y: 0, width: 80, height: 128)
                let scissorRightPx = Int((80.0 * backingScale).rounded())

                // 1. Empty scissor establishes the exact clear pixel & verifies zero leaked draws at this scale.
                var pEmpty = presentation
                pEmpty.transform.clipRect = TerminalRect(x: 500, y: 500, width: 10, height: 10)
                let blank = String(repeating: " ", count: 40)
                let baseLines = [blank, String(repeating: "W", count: 40), String(repeating: "H", count: 40), String(repeating: "B", count: 40)]
                    + Array(repeating: blank, count: 12)
                var decFrame = TerminalRenderFixtureBuilder.makeFrame(
                    lines: baseLines, cols: 40, rows: 16, cursor: TerminalFrameCursor(col: 0, row: 15)
                )
                decFrame.lines[1].renderMode = .doubleWidth
                decFrame.lines[2].renderMode = .doubledTop
                decFrame.lines[3].renderMode = .doubledDown
                let emptyScene = model.buildScene(frame: decFrame, presentation: pEmpty, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(100 + scaleIdx * 10))
                let emptyCapture = try backend.captureOffscreen(scene: emptyScene, cursorBlinkOn: false)
                let clearPx = (emptyCapture.bgraPixels[0], emptyCapture.bgraPixels[1], emptyCapture.bgraPixels[2])
                XCTAssertEqual(Self.countNonClearPixels(in: emptyCapture, clear: clearPx, xRange: 0..<emptyCapture.width, yRange: 0..<emptyCapture.height), 0,
                               "Empty scissor must draw zero pixels at scale=\(backingScale)")

                // 2. Independent DECDWL + DECDHL glyph capture (NO images): verify each DEC row renders
                // inside its exact scaled Y band (<= 1px tolerance) AND zero leaked pixels outside scissor!
                let decScene = model.buildScene(frame: decFrame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(101 + scaleIdx * 10))
                let decCapture = try backend.captureOffscreen(scene: decScene, cursorBlinkOn: false)
                for (rowIdx, label) in [(1, "DECDWL"), (2, "DECDHL-top"), (3, "DECDHL-bottom")] {
                    let rowRect = try XCTUnwrap(decScene.presentedSnapshot.characterRect(absoluteRow: rowIdx, column: 2))
                    let y0 = max(0, Int(floor(rowRect.minY * backingScale)) - 1)
                    let y1 = min(decCapture.height, Int(ceil(rowRect.maxY * backingScale)) + 1)
                    let drawn = Self.countNonClearPixels(in: decCapture, clear: clearPx, xRange: 0..<scissorRightPx, yRange: y0..<y1)
                    XCTAssertGreaterThan(drawn, 4, "\(label) row \(rowIdx) must draw visible pixels in its scaled Y band at scale=\(backingScale)")
                }
8:    var arbitrationEpoch: UInt64 = 0
23:            arbitrationEpoch = 0
33:            if let connectionEpoch = control.arbitrationEpoch {
34:                arbitrationEpoch = connectionEpoch
36:                arbitrationEpoch &+= 1
334:            state.parsed.advance(event)
349:            return TerminalControlAdmission(target: target, role: role, arbitrationEpoch: cursor.arbitrationEpoch)
93:        surface.latestPresentedSnapshot = makeScaledSnapshot()
115:    func testRealMacTerminalSurfaceViewAccumulatesPrePresentationPanDeltas() {
137:    func testWritableTUIZeroDeltaBeganHorizontalNoOverflowAndMidGestureDemotion() throws {
144:        surface.latestPresentedSnapshot = makeScaledSnapshot(gridCols: 40, gridRows: 20)
164:        surface.latestPresentedSnapshot = makeScaledSnapshot(gridCols: 160, gridRows: 48)
207:    func testSGRPixelMouseEventSubtractsViewportPaddingInsets() throws {
213:        surface.latestPresentedSnapshot = makeScaledSnapshot(
230:        XCTAssertEqual(mouse.pixelX, 0, "SGR-Pixel X must subtract leading inset")
231:        XCTAssertEqual(mouse.pixelY, 0, "SGR-Pixel Y must subtract top inset")
240:        XCTAssertEqual(brMouse.pixelX, 639)
241:        XCTAssertEqual(brMouse.pixelY, 511)
244:        surface.latestPresentedSnapshot = nil
248:        XCTAssertLessThan(fbMouse.pixelX ?? Int.max, Int(floor(Double(40) * view.currentLayout.cellMetrics.widthPoints * view.currentLayout.scale)))
249:        XCTAssertLessThan(fbMouse.pixelY ?? Int.max, Int(floor(Double(16) * view.currentLayout.cellMetrics.heightPoints * view.currentLayout.scale)))
254:    func testBannerCopyAndWiredTakeoverActionInvokesRequestControl() async throws {
90772e5603a6173bf19fec7ad418357d5bfc7f2d  -

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; grep -n -A15 'FakePTYHandle' docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md | tail -20; grep -n 'inputState\\|currentControl =' Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift; sed -n '322,340p' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift; rg -n 'recordParsed|advanceParsed|handleEvent\\(' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler.swift; rg -n 'initialSize|outputSize' "'$(rg -l '"'class DemoTerminalPTYTransport|actor DemoTerminalPTYTransport' App | grep -v Tests | head -1) | head" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
172:`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:224–238, 360–377`
173-
174-The original lock inversion is resolved. However, `claimControl` returns the external validation result without rechecking internal identity. Resize rechecks the replay leg but omits generation and current write permission.
175-
176-**Counterexample**
177-
178-A currentness closure causes the fake to advance arbitration or demote the attachment, then returns `true`. The claim can succeed against the captured old identity. The resize path can similarly append a resize after same-leg demotion.
179-
180-**Structural fix**
181-
182-Capture the relevant internal identity under lock, evaluate external authorization off-lock, then reacquire the lock and compare the complete admission identity before accepting or recording the operation.
183-
184-### 4. Rendering and takeover tests still do not establish the claimed acceptance behavior
185-
186-**Locations**
187-
44:    private var inputState = InputState.active
91:        self.currentControl = stampedControl
176:                currentControl = state
198:                inputState = .awaitingReplacement
200:                inputState = .ended
228:                active: inputState == .active && !_isClosed,
240:            inputState == .active && !_isClosed
250:            guard inputState != .ended, !_isClosed else { throw CancellationError() }
259:            if inputState == .awaitingReplacement || isQueueingInput {
273:            guard inputState == .active else { return }
299:            guard inputState != .ended, !_isClosed else { return .success(.discarded(bytes: staged.count)) }
300:            if inputState == .awaitingReplacement || isQueueingInput {
322:            inputState = .ended
369:                eligible: inputState != .ended && !_isClosed && currentControl.canWrite
379:            guard inputState != .ended, !_isClosed, currentControl.canWrite,
397:                inputState = .ended
404:            } else if ptySessionID != nil && inputState == .active {
405:                inputState = .awaitingReplacement
428:            guard !_isClosed, inputState != .ended else { return (.stopped, false, false) }
456:        let shouldInterrupt: Bool = lock.airttySync { inputState != .ended }
464:            inputState = .ended
        return currentAdmissionSnapshot().capture(kind, from: stamp)
    }

    func observeDeliveredEvent(_ event: AirTTYTerminalEvent) {
        update { state in
            state.delivered.advance(event)
            if case .ended = event { state.inputClosed = true }
        }
    }

    func observeParsedEvent(_ event: AirTTYTerminalEvent) {
        update { state in
            state.parsed.advance(event)
            if case .ended = event { state.isEnded = true }
        }
    }

    func controlAdmission(requireParsed: Bool = true) -> TerminalControlAdmission? {
        guard scope?.isLive != false else { return nil }
60:        initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24),
63:        self.currentSize = TerminalSize(cols: max(2, initialSize.cols), rows: max(1, initialSize.rows))
146:            enqueue(.outputSize(cols: currentSize.cols, rows: currentSize.rows, atOffset: 0))
189:            enqueue(.outputSize(cols: size.cols, rows: size.rows, atOffset: nextOffset))
200:            enqueue(.outputSize(cols: size.cols, rows: size.rows, atOffset: nextOffset))

hook: PostToolUse
hook: PostToolUse Completed
hook: PreToolUse
hook: PreToolUse Completed
exec
/bin/zsh -lc "export GIT_OPTIONAL_LOCKS=0; sed -n '380,418p' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift; sed -n '158,202p' Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift; grep -n 'observeParsedEvent' Packages/SSHMonKit/Sources/SSHMonCore/Terminal/*.swift; grep -n 'shared\\|canWrite' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalEvent.swift" in /Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-term-size-b-f908c1d7
 succeeded in 0ms:
    private static func nextResize(
        lock: OSAllocatedUnfairLock<ResizeQueueState>,
        inputGate: TerminalSessionInputGate
    ) async -> AdmittedResize? {
        while true {
            let (closed, request) = lock.withLock { state -> (Bool, AdmittedResize?) in
                if state.closed { return (true, nil) }
                guard let ready = state.resolve(using: inputGate.resizeAdmissionState()) else {
                    return (false, nil)
                }
                state.pending = nil
                state.inFlight = true
                return (false, ready)
            }
            if closed || request != nil { return request }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let wakeNow = lock.withLock { state -> Bool in
                    if state.closed { return true }
                    if state.resolve(using: inputGate.resizeAdmissionState()) != nil { return true }
                    state.consumerWaiter = cont
                    return false
                }
                if wakeNow { cont.resume() }
            }
        }
    }
}
            ))
        }
        _ = buffer.tryEnqueue(event)
    }

    public func emitEvent(_ event: AirTTYTerminalEvent) {
        lock.airttySync {
            switch event {
            case .output(let seg) where seg.kind != .synthetic:
                emittedOffset = max(emittedOffset, seg.offsets.upperBound)
            case .streamGap(let resumeAt):
                emittedOffset = max(emittedOffset, resumeAt)
            case .controlChanged(let state):
                if let epoch = state.arbitrationEpoch {
                    currentArbitrationEpoch = epoch
                } else if currentControl.role != state.role {
                    currentArbitrationEpoch &+= 1
                }
                currentControl = state
            case .replayLegChanged(let leg, _):
                currentReplayLeg = leg
            case .shellReplaced(let gen):
                currentShellGeneration = gen
                discardInput()
            default:
                break
            }
        }
        _ = buffer.tryEnqueue(event)
    }

    public func finishOutput() {
        _ = relinquishInput(toSameSession: false, finishStream: true)
        buffer.finish()
    }

    public func interruptTransport(_ error: AirTTYConnError) {
        lock.airttySync {
            exitErrors.append(error)
            if ptySessionID != nil && error.code == .daemonUnavailable {
                inputState = .awaitingReplacement
            } else {
                inputState = .ended
                discardInput()
                feedback.finish()
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler.swift:145:        inputGate.observeParsedEvent(event)
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:332:    func observeParsedEvent(_ event: AirTTYTerminalEvent) {
64:        guard writeMode == "exclusive" || writeMode == "shared" else {
87:    /// Writable iff the confirmed role is controller or the session write mode is shared (§2).
88:    var canWrite: Bool {
89:        role == .controller || writeMode == "shared"

hook: PostToolUse
hook: PostToolUse Completed
codex
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 2 | P2: 3

## Round 2 re-verification

| Round 2 finding | Result | Assessment |
|---|---|---|
| P1 #1 Shared observer reconnect | **PARTIAL** | Replacement attachments are covered. Same-handle reconnects can still submit offline revisions. |
| P1 #2 Failed forced promotion sync | **PARTIAL** | Failed attempts retain their obligation, but demotion can leave a stale forced submission pending. |
| P1 #3 Fractional wheel remainder | **PASS** | Accumulator reset precedes zero-delta gesture deferral. |
| P1 #4 Demo initial dimensions | **PASS** | Both production demo entry points supply the actual initial layout. |
| P2 #1 SGR-Pixel bounds | **PASS** | Both coordinate paths use the centralized exclusive-bound calculation. |
| P2 #2 Configuration interleaving | **PASS** | Explicit revision barriers and deferred parser-queue resumption are present. |
| P2 #3 FakePTYHandle identity | **PARTIAL** | Claim revalidation improved. Resize still accepts an incomplete identity. |
| P2 #4 GPU and takeover evidence | **PARTIAL** | Four-scale captures and shared takeover action exist. GPU assertions remain insufficiently discriminating. |
| P2 #5 Swift file limits | **FAIL** | Nine modified Swift files exceed 500 lines. |

## P0

None identified.

## P1

### 1. Same-handle reconnect can submit a shared observer’s offline resize

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:44–49`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:39–63,129–131,277–305`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift:311–338`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:187–217`

`LocalResizeTarget` requires matching attachment and permission epochs and delivered writability. It does not require an online attachment when recording an explicit layout intent.

The reconnect cursor preserves writability. The newly added controller-only reconciliation guard does not govern an already pending explicit intent.

**Counterexample**

1. A shared observer is online and writable.
2. `.reconnecting` makes the existing handle offline.
3. The user resizes to `120×40`.
4. `notifyLocalLayoutChanged()` creates a pending target. Admission temporarily fails because the connection is offline.
5. `.reconnected` restores the same handle, attachment epoch and permission epoch.
6. The pending resize becomes admissible and sends `120×40` without a new live gesture.

The new regression test replaces the attachment. That changes the attachment epoch and misses this path.

**Structural fix**

Separate recording local capacity from creating a live shared-writer submission. Bind explicit shared-writer intents to an online connection identity when created. Let confirmed controllers exclusively reconcile offline revisions. Add a same-handle reconnect regression test.

### 2. Forced promotion submission survives demotion to shared observer

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:66–69,94–103,119–130,293–305`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:32–41`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift:56–70`

The writer stores promotion intent twice, in `pendingControllerObligation` and `PendingLocalSync.forceSync`. Pruning clears the former while leaving the latter intact.

A controller-to-shared-observer transition preserves `canWrite`, so it also preserves `permissionEpoch`.

**Counterexample**

1. A shared observer has already submitted its current layout revision.
2. During replay, it becomes controller. The writer creates a forced pending synchronization.
3. Before replay ends, it becomes a shared observer again.
4. `pruneStaleControllerObligation` clears the controller obligation.
5. The pending target still matches, and `current.forceSync` remains true.
6. Replay ends. The shared observer submits the stale promotion resize despite having no new local layout revision.

**Structural fix**

Make the controller obligation the sole owner of forced synchronization. Remove the duplicated forced bit from the pending slot. Derive forced eligibility from a currently valid controller obligation, and retire that obligation on loss of controller ownership. Add a replay-blocked promotion/demotion regression test with an unchanged submitted revision.

## P2

### 1. FakePTYHandle resize still lacks complete identity revalidation

**Location**

`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:366–385`

The resize snapshot omits `currentArbitrationEpoch`. Both checks also accept `.awaitingReplacement` through `inputState != .ended`.

**Counterexample**

During `token.isCurrent()`, emit a controller-to-shared-observer transition followed by promotion back to controller. The arbitration epoch advances while generation, replay leg and final writability remain unchanged. Returning `true` allows the fake to record the stale resize.

Likewise, `interruptTransport(.daemonUnavailable)` can move a hosted handle into `.awaitingReplacement` without satisfying either rejection condition.

**Structural fix**

Capture and compare the complete resize admission identity under lock, require active ownership, and keep external validation off-lock. Include arbitration-epoch and replacement-state transitions in the regression tests.

### 2. GPU tests establish visibility without establishing precise placement

**Location**

`Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift:247–277,306–323`

The new captures cover all four backing scales and independently render DEC and image fixtures. The takeover action is also correctly shared at `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift:182,225`.

However, the GPU assertions count matching pixels somewhere inside the expected band. They do not bound the actual rendered extent to the claimed one-pixel tolerance.

**Counterexample**

A renderer shifts a glyph or image vertically by several pixels while preserving partial overlap with the expected band. The minimum pixel-count assertions still pass. Rendering ordinary single-width glyphs in place of DECDWL can also satisfy the current visibility checks.

**Structural fix**

Use distinguishable fixtures with independently calculated expected geometry. Assert actual channel or glyph bounds, reject pixels outside the permitted bands, and verify double-width and double-height geometry explicitly.

### 3. Nine modified Swift files exceed the hard limit

The complete tracked-diff inventory produced the following counts.

| File | Lines |
|---|---:|
| `Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift:501–7519` | 7,519 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentClosingTests.swift:501` | 501 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionClientSocketTests.swift:501–506` | 506 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBackpressureTests.swift:501–506` | 506 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYFrameSplittingTests.swift:501–502` | 502 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYSessionsTests.swift:501–503` | 503 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdFixture.swift:501–526` | 526 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSemanticSnapshotTests.swift:501–502` | 502 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1Tests.swift:501–524` | 524 |

The three files specifically identified in Round 2 have been brought under the limit. The full touched-file inventory still fails the stated rule.

**Structural fix**

Extract cohesive test scenarios and fixtures into sibling files. Resolve the existing oversized `Terminal.swift` through an approved source decomposition or an explicit governing-spec exception. The supplied review criteria contain no grandfathering exception.

## Scope and verification

| Check | Result |
|---|---|
| TERM-size-A protected tracked modifications | **PASS — 0** |
| TERM-size-A protected untracked additions | **PASS — 0** |
| All eight requested new B files inspected | **PASS** |
| Every modified/new Swift file ≤ 500 lines | **FAIL — 9 violations** |
| Files modified during review | **0** |

The protected-path `git diff HEAD --exit-code` returned `0`. The untracked inventory contained no protected additions. The initial and final `git status --short` checksums matched.

**Verification limitation:** This was a read-only static review. I did not execute builds, tests, Metal captures, unwired-hook checks or acceptance gates. The counterexamples are derived from source inspection.
hook: Stop
hook: Stop Completed
tokens used
42,515
VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 2 | P2: 3

## Round 2 re-verification

| Round 2 finding | Result | Assessment |
|---|---|---|
| P1 #1 Shared observer reconnect | **PARTIAL** | Replacement attachments are covered. Same-handle reconnects can still submit offline revisions. |
| P1 #2 Failed forced promotion sync | **PARTIAL** | Failed attempts retain their obligation, but demotion can leave a stale forced submission pending. |
| P1 #3 Fractional wheel remainder | **PASS** | Accumulator reset precedes zero-delta gesture deferral. |
| P1 #4 Demo initial dimensions | **PASS** | Both production demo entry points supply the actual initial layout. |
| P2 #1 SGR-Pixel bounds | **PASS** | Both coordinate paths use the centralized exclusive-bound calculation. |
| P2 #2 Configuration interleaving | **PASS** | Explicit revision barriers and deferred parser-queue resumption are present. |
| P2 #3 FakePTYHandle identity | **PARTIAL** | Claim revalidation improved. Resize still accepts an incomplete identity. |
| P2 #4 GPU and takeover evidence | **PARTIAL** | Four-scale captures and shared takeover action exist. GPU assertions remain insufficiently discriminating. |
| P2 #5 Swift file limits | **FAIL** | Nine modified Swift files exceed 500 lines. |

## P0

None identified.

## P1

### 1. Same-handle reconnect can submit a shared observer’s offline resize

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:44–49`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:39–63,129–131,277–305`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift:311–338`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:187–217`

`LocalResizeTarget` requires matching attachment and permission epochs and delivered writability. It does not require an online attachment when recording an explicit layout intent.

The reconnect cursor preserves writability. The newly added controller-only reconciliation guard does not govern an already pending explicit intent.

**Counterexample**

1. A shared observer is online and writable.
2. `.reconnecting` makes the existing handle offline.
3. The user resizes to `120×40`.
4. `notifyLocalLayoutChanged()` creates a pending target. Admission temporarily fails because the connection is offline.
5. `.reconnected` restores the same handle, attachment epoch and permission epoch.
6. The pending resize becomes admissible and sends `120×40` without a new live gesture.

The new regression test replaces the attachment. That changes the attachment epoch and misses this path.

**Structural fix**

Separate recording local capacity from creating a live shared-writer submission. Bind explicit shared-writer intents to an online connection identity when created. Let confirmed controllers exclusively reconcile offline revisions. Add a same-handle reconnect regression test.

### 2. Forced promotion submission survives demotion to shared observer

**Locations**

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:66–69,94–103,119–130,293–305`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:32–41`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift:56–70`

The writer stores promotion intent twice, in `pendingControllerObligation` and `PendingLocalSync.forceSync`. Pruning clears the former while leaving the latter intact.

A controller-to-shared-observer transition preserves `canWrite`, so it also preserves `permissionEpoch`.

**Counterexample**

1. A shared observer has already submitted its current layout revision.
2. During replay, it becomes controller. The writer creates a forced pending synchronization.
3. Before replay ends, it becomes a shared observer again.
4. `pruneStaleControllerObligation` clears the controller obligation.
5. The pending target still matches, and `current.forceSync` remains true.
6. Replay ends. The shared observer submits the stale promotion resize despite having no new local layout revision.

**Structural fix**

Make the controller obligation the sole owner of forced synchronization. Remove the duplicated forced bit from the pending slot. Derive forced eligibility from a currently valid controller obligation, and retire that obligation on loss of controller ownership. Add a replay-blocked promotion/demotion regression test with an unchanged submitted revision.

## P2

### 1. FakePTYHandle resize still lacks complete identity revalidation

**Location**

`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:366–385`

The resize snapshot omits `currentArbitrationEpoch`. Both checks also accept `.awaitingReplacement` through `inputState != .ended`.

**Counterexample**

During `token.isCurrent()`, emit a controller-to-shared-observer transition followed by promotion back to controller. The arbitration epoch advances while generation, replay leg and final writability remain unchanged. Returning `true` allows the fake to record the stale resize.

Likewise, `interruptTransport(.daemonUnavailable)` can move a hosted handle into `.awaitingReplacement` without satisfying either rejection condition.

**Structural fix**

Capture and compare the complete resize admission identity under lock, require active ownership, and keep external validation off-lock. Include arbitration-epoch and replacement-state transitions in the regression tests.

### 2. GPU tests establish visibility without establishing precise placement

**Location**

`Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift:247–277,306–323`

The new captures cover all four backing scales and independently render DEC and image fixtures. The takeover action is also correctly shared at `App/macOS/Terminal/Views/TerminalSessionStatusBanner.swift:182,225`.

However, the GPU assertions count matching pixels somewhere inside the expected band. They do not bound the actual rendered extent to the claimed one-pixel tolerance.

**Counterexample**

A renderer shifts a glyph or image vertically by several pixels while preserving partial overlap with the expected band. The minimum pixel-count assertions still pass. Rendering ordinary single-width glyphs in place of DECDWL can also satisfy the current visibility checks.

**Structural fix**

Use distinguishable fixtures with independently calculated expected geometry. Assert actual channel or glyph bounds, reject pixels outside the permitted bands, and verify double-width and double-height geometry explicitly.

### 3. Nine modified Swift files exceed the hard limit

The complete tracked-diff inventory produced the following counts.

| File | Lines |
|---|---:|
| `Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift:501–7519` | 7,519 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYTerminalAttachmentClosingTests.swift:501` | 501 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionClientSocketTests.swift:501–506` | 506 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYBackpressureTests.swift:501–506` | 506 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYFrameSplittingTests.swift:501–502` | 502 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionPTYSessionsTests.swift:501–503` | 503 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdFixture.swift:501–526` | 526 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSemanticSnapshotTests.swift:501–502` | 502 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1Tests.swift:501–524` | 524 |

The three files specifically identified in Round 2 have been brought under the limit. The full touched-file inventory still fails the stated rule.

**Structural fix**

Extract cohesive test scenarios and fixtures into sibling files. Resolve the existing oversized `Terminal.swift` through an approved source decomposition or an explicit governing-spec exception. The supplied review criteria contain no grandfathering exception.

## Scope and verification

| Check | Result |
|---|---|
| TERM-size-A protected tracked modifications | **PASS — 0** |
| TERM-size-A protected untracked additions | **PASS — 0** |
| All eight requested new B files inspected | **PASS** |
| Every modified/new Swift file ≤ 500 lines | **FAIL — 9 violations** |
| Files modified during review | **0** |

The protected-path `git diff HEAD --exit-code` returned `0`. The untracked inventory contained no protected additions. The initial and final `git status --short` checksums matched.

**Verification limitation:** This was a read-only static review. I did not execute builds, tests, Metal captures, unwired-hook checks or acceptance gates. The counterexamples are derived from source inspection.
